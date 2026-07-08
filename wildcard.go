package main

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"time"

	"golang.org/x/crypto/acme"
)

// Wildcard TLS (ACME DNS-01) for the space base domain(s).
//
// Every new space at <sqid>.11ch.at used to mint its own per-host certificate
// (autocert HTTP-01), which has a hard Let's Encrypt ceiling (~50 new certs a
// week per registered domain) and means a never-served subdomain fails the TLS
// handshake outright. A single wildcard cert for *.<domain>, obtained over
// DNS-01 (a TXT record at _acme-challenge.<domain> via the DNSimple API),
// covers every space instantly and forever-many of them.
//
// The wildcard only changes how a handshake GETS a certificate: routing and
// the autocert HostPolicy are untouched, and per-host HTTP-01 remains the path
// for every host outside the wildcard domains (and the fallback for hosts
// inside them until the wildcard is first obtained — so a DNSimple or ACME
// outage degrades to exactly today's behaviour, never a dead router).
//
// Off unless LCHAT_WILDCARD_DOMAINS and LCHAT_DNSIMPLE_TOKEN are both set.
// See docs/instance-router.md § Wildcard TLS.

const letsEncryptDirectory = "https://acme-v02.api.letsencrypt.org/directory"

// wildcardRenewBefore is how close to expiry we re-issue. LE certs live 90
// days; renewing with 30 left tolerates a month of provider outage.
const wildcardRenewBefore = 30 * 24 * time.Hour

type wildcardManager struct {
	domains   []string
	cacheDir  string // the autocert cache dir; our PEMs live alongside
	dns       *dnsimpleDNS
	directory string
	// One atomically-swapped cert per domain, read on every 11ch.at handshake.
	certs map[string]*atomic.Pointer[tls.Certificate]
}

func newWildcardManager(domains []string, cacheDir, dnsToken string) *wildcardManager {
	w := &wildcardManager{
		domains:  domains,
		cacheDir: cacheDir,
		dns: &dnsimpleDNS{
			base:  envOr("LCHAT_DNSIMPLE_BASE", "https://api.dnsimple.com"),
			token: dnsToken,
		},
		directory: envOr("LCHAT_ACME_DIRECTORY", letsEncryptDirectory),
		certs:     map[string]*atomic.Pointer[tls.Certificate]{},
	}
	for _, d := range domains {
		w.certs[d] = &atomic.Pointer[tls.Certificate]{}
		if cert, err := loadWildcardPEM(w.pemPath(d)); err == nil {
			w.certs[d].Store(cert)
			log.Printf("router: wildcard *.%s loaded from cache (valid until %s)", d, cert.Leaf.NotAfter.Format(time.RFC3339))
		} else if !os.IsNotExist(err) {
			log.Printf("router: wildcard *.%s: cached cert unreadable (%v) — will re-obtain", d, err)
		}
	}
	return w
}

func (w *wildcardManager) pemPath(domain string) string {
	return filepath.Join(w.cacheDir, "wildcard-"+domain+".pem")
}

// certFor returns the wildcard cert for serverName, or nil when the name isn't
// exactly one label under a configured domain (a wildcard doesn't cover the
// apex or deeper levels) or no usable cert is loaded — nil sends the handshake
// to the per-host autocert path.
func (w *wildcardManager) certFor(serverName string) *tls.Certificate {
	sn := strings.ToLower(strings.TrimSuffix(serverName, "."))
	for _, d := range w.domains {
		sub, ok := strings.CutSuffix(sn, "."+d)
		if !ok || sub == "" || strings.Contains(sub, ".") {
			continue
		}
		cert := w.certs[d].Load()
		if cert == nil || time.Now().After(cert.Leaf.NotAfter) {
			// Never serve a dead cert: a wildcard whose renewal has been broken
			// past its actual expiry falls back to per-host issuance (today's
			// behaviour) instead of hard-failing every space handshake.
			return nil
		}
		return cert
	}
	return nil
}

// run keeps the wildcard certs current: an immediate check at startup (first
// issuance), then every 12h, dropping to hourly retries after a failure.
func (w *wildcardManager) run() {
	for {
		delay := 12 * time.Hour
		for _, d := range w.domains {
			if !w.needsObtain(d, time.Now()) {
				continue
			}
			ctx, cancel := context.WithTimeout(context.Background(), 10*time.Minute)
			err := w.obtain(ctx, d)
			cancel()
			if err != nil {
				log.Printf("router: wildcard *.%s: %v — per-host issuance keeps covering; retrying in 1h", d, err)
				delay = time.Hour
				continue
			}
			cert := w.certs[d].Load()
			log.Printf("router: wildcard *.%s obtained (valid until %s)", d, cert.Leaf.NotAfter.Format(time.RFC3339))
		}
		time.Sleep(delay)
	}
}

func (w *wildcardManager) needsObtain(domain string, now time.Time) bool {
	cert := w.certs[domain].Load()
	return cert == nil || now.Add(wildcardRenewBefore).After(cert.Leaf.NotAfter)
}

// obtain runs one full ACME DNS-01 issuance for *.domain and swaps the result in.
func (w *wildcardManager) obtain(ctx context.Context, domain string) error {
	acctKey, err := w.accountKey()
	if err != nil {
		return fmt.Errorf("account key: %v", err)
	}
	client := &acme.Client{Key: acctKey, DirectoryURL: w.directory}
	if _, err := client.Register(ctx, &acme.Account{}, acme.AcceptTOS); err != nil && err != acme.ErrAccountAlreadyExists {
		return fmt.Errorf("acme register: %v", err)
	}

	order, err := client.AuthorizeOrder(ctx, []acme.AuthzID{{Type: "dns", Value: "*." + domain}})
	if err != nil {
		return fmt.Errorf("authorize order: %v", err)
	}
	for _, zurl := range order.AuthzURLs {
		if err := w.solveDNS01(ctx, client, domain, zurl); err != nil {
			return err
		}
	}

	certKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return err
	}
	csr, err := x509.CreateCertificateRequest(rand.Reader, &x509.CertificateRequest{
		Subject:  pkix.Name{CommonName: "*." + domain},
		DNSNames: []string{"*." + domain},
	}, certKey)
	if err != nil {
		return fmt.Errorf("csr: %v", err)
	}
	ders, _, err := client.CreateOrderCert(ctx, order.FinalizeURL, csr, true)
	if err != nil {
		return fmt.Errorf("finalize: %v", err)
	}
	leaf, err := x509.ParseCertificate(ders[0])
	if err != nil {
		return fmt.Errorf("parse issued cert: %v", err)
	}
	cert := &tls.Certificate{Certificate: ders, PrivateKey: certKey, Leaf: leaf}
	if err := saveWildcardPEM(w.pemPath(domain), cert, certKey); err != nil {
		return fmt.Errorf("persist: %v", err)
	}
	w.certs[domain].Store(cert)
	return nil
}

// solveDNS01 answers one authorization: publish the challenge TXT record,
// wait for the CA to see it, and always clean the record up afterwards.
func (w *wildcardManager) solveDNS01(ctx context.Context, client *acme.Client, domain, authzURL string) error {
	authz, err := client.GetAuthorization(ctx, authzURL)
	if err != nil {
		return fmt.Errorf("get authorization: %v", err)
	}
	if authz.Status == acme.StatusValid {
		return nil // a recent order already proved this name
	}
	var chal *acme.Challenge
	for _, c := range authz.Challenges {
		if c.Type == "dns-01" {
			chal = c
			break
		}
	}
	if chal == nil {
		return errors.New("CA offered no dns-01 challenge")
	}
	txt, err := client.DNS01ChallengeRecord(chal.Token)
	if err != nil {
		return err
	}

	recID, err := w.dns.createTXT(ctx, domain, "_acme-challenge", txt)
	if err != nil {
		return fmt.Errorf("dnsimple: create TXT: %v", err)
	}
	// Clean up with a fresh context: the record must not outlive the attempt
	// even when ctx is already dead (stale challenge TXTs break the NEXT run).
	defer func() {
		cctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		if err := w.dns.deleteRecord(cctx, domain, recID); err != nil {
			log.Printf("router: wildcard *.%s: cleanup of challenge TXT %d failed: %v", domain, recID, err)
		}
	}()

	// Best-effort: give the record a moment to reach the authoritative NS
	// before telling the CA to look. Proceed on timeout — the CA does its own
	// retries, and a hard failure just comes back through the retry loop.
	waitForTXT(ctx, "_acme-challenge."+domain, txt, time.Minute)

	if _, err := client.Accept(ctx, chal); err != nil {
		return fmt.Errorf("accept challenge: %v", err)
	}
	if _, err := client.WaitAuthorization(ctx, authz.URI); err != nil {
		return fmt.Errorf("authorization: %v", err)
	}
	return nil
}

// accountKey loads (or mints) the ACME account key. Separate from autocert's
// account on purpose: this flow manages its own registration lifecycle.
func (w *wildcardManager) accountKey() (*ecdsa.PrivateKey, error) {
	path := filepath.Join(w.cacheDir, "wildcard-account.key")
	if raw, err := os.ReadFile(path); err == nil {
		block, _ := pem.Decode(raw)
		if block == nil {
			return nil, fmt.Errorf("%s: not PEM", path)
		}
		return x509.ParseECPrivateKey(block.Bytes)
	}
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, err
	}
	der, err := x509.MarshalECPrivateKey(key)
	if err != nil {
		return nil, err
	}
	if err := os.MkdirAll(w.cacheDir, 0o700); err != nil {
		return nil, err
	}
	raw := pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: der})
	// Temp + rename, like the cert PEM: a crash mid-write must not leave a
	// corrupt account key that reads fine but never works.
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, raw, 0o600); err != nil {
		return nil, err
	}
	if err := os.Rename(tmp, path); err != nil {
		return nil, err
	}
	return key, nil
}

// waitForTXT polls DNS until name resolves to a TXT containing value, or the
// deadline passes (best-effort — see caller).
func waitForTXT(ctx context.Context, name, value string, timeout time.Duration) {
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) && ctx.Err() == nil {
		if txts, err := net.DefaultResolver.LookupTXT(ctx, name); err == nil {
			for _, t := range txts {
				if t == value {
					return
				}
			}
		}
		time.Sleep(3 * time.Second)
	}
}

// ---- PEM persistence (key + chain in one 0600 file, like the autocert cache) --

func saveWildcardPEM(path string, cert *tls.Certificate, key *ecdsa.PrivateKey) error {
	var buf bytes.Buffer
	der, err := x509.MarshalECPrivateKey(key)
	if err != nil {
		return err
	}
	if err := pem.Encode(&buf, &pem.Block{Type: "EC PRIVATE KEY", Bytes: der}); err != nil {
		return err
	}
	for _, c := range cert.Certificate {
		if err := pem.Encode(&buf, &pem.Block{Type: "CERTIFICATE", Bytes: c}); err != nil {
			return err
		}
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	// Temp + rename so a crash never leaves a half-written cert for load to trip on.
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, buf.Bytes(), 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

func loadWildcardPEM(path string) (*tls.Certificate, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	cert := &tls.Certificate{}
	for {
		var block *pem.Block
		block, raw = pem.Decode(raw)
		if block == nil {
			break
		}
		switch block.Type {
		case "EC PRIVATE KEY":
			key, err := x509.ParseECPrivateKey(block.Bytes)
			if err != nil {
				return nil, err
			}
			cert.PrivateKey = key
		case "CERTIFICATE":
			cert.Certificate = append(cert.Certificate, block.Bytes)
		}
	}
	if cert.PrivateKey == nil || len(cert.Certificate) == 0 {
		return nil, fmt.Errorf("%s: missing key or certificate", path)
	}
	leaf, err := x509.ParseCertificate(cert.Certificate[0])
	if err != nil {
		return nil, err
	}
	cert.Leaf = leaf
	return cert, nil
}

// ---- DNSimple zone records (the existing internal/bot client is registrar/
// OAuth-only; the router needs record create/delete with a long-lived token) --

type dnsimpleDNS struct {
	base    string
	token   string
	account string // discovered via /v2/whoami on first use
}

func (d *dnsimpleDNS) do(ctx context.Context, method, path string, body, out any) error {
	var rdr io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			return err
		}
		rdr = bytes.NewReader(raw)
	}
	req, err := http.NewRequestWithContext(ctx, method, d.base+path, rdr)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+d.token)
	req.Header.Set("Accept", "application/json")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	client := &http.Client{Timeout: 30 * time.Second}
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		msg, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return fmt.Errorf("%s %s: %s: %s", method, path, resp.Status, strings.TrimSpace(string(msg)))
	}
	if out != nil {
		return json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(out)
	}
	return nil
}

func (d *dnsimpleDNS) accountID(ctx context.Context) (string, error) {
	if d.account != "" {
		return d.account, nil
	}
	var who struct {
		Data struct {
			Account *struct {
				ID int64 `json:"id"`
			} `json:"account"`
		} `json:"data"`
	}
	if err := d.do(ctx, "GET", "/v2/whoami", nil, &who); err != nil {
		return "", err
	}
	if who.Data.Account == nil {
		return "", errors.New("whoami: token is not an account token")
	}
	d.account = fmt.Sprint(who.Data.Account.ID)
	return d.account, nil
}

func (d *dnsimpleDNS) createTXT(ctx context.Context, zone, name, content string) (int64, error) {
	acct, err := d.accountID(ctx)
	if err != nil {
		return 0, err
	}
	var created struct {
		Data struct {
			ID int64 `json:"id"`
		} `json:"data"`
	}
	err = d.do(ctx, "POST", "/v2/"+acct+"/zones/"+zone+"/records", map[string]any{
		"name": name, "type": "TXT", "content": content, "ttl": 60,
	}, &created)
	if err != nil {
		return 0, err
	}
	return created.Data.ID, nil
}

func (d *dnsimpleDNS) deleteRecord(ctx context.Context, zone string, id int64) error {
	acct, err := d.accountID(ctx)
	if err != nil {
		return err
	}
	return d.do(ctx, "DELETE", fmt.Sprintf("/v2/%s/zones/%s/records/%d", acct, zone, id), nil, nil)
}

// splitDomains parses the LCHAT_WILDCARD_DOMAINS comma list.
func splitDomains(s string) []string {
	var out []string
	for _, d := range strings.Split(s, ",") {
		if d = strings.ToLower(strings.TrimSpace(d)); d != "" {
			out = append(out, d)
		}
	}
	return out
}
