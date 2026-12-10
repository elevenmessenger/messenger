// Package certs obtains and caches the router's TLS certificates: the ACME
// DNS-01 wildcard for the space base domain(s), and the cache every issuance
// (wildcard and per-host autocert) goes through.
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
// inside them until the wildcard is first obtained — so a DNS-provider or ACME
// outage degrades to exactly today's behaviour, never a dead router).
//
// The DNS-01 solver is PLUGGABLE (the dnsprovider.Provider seam): DNSimple
// stays the default, fully-supported backend (LCHAT_DNSIMPLE_TOKEN), and
// Route53 is an ADDITIVE off-ramp selected by LCHAT_DNS_PROVIDER=route53 for
// boxes that would rather authenticate with an AWS IAM role than a token on
// disk (docs/multi-edge.md). Selection lives in dnsprovider.FromEnv;
// everything here is provider-blind.
//
// Off unless LCHAT_WILDCARD_DOMAINS is set and a DNS provider is configured
// (DNSimple by default, so LCHAT_DNSIMPLE_TOKEN). See
// docs/instance-router.md § Wildcard TLS.
package certs

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"errors"
	"fmt"
	"log"
	"net"
	"strings"
	"sync/atomic"
	"time"

	"golang.org/x/crypto/acme"
	"golang.org/x/crypto/acme/autocert"

	"lchat/internal/dnsprovider"
	"lchat/internal/envvar"
)

const letsEncryptDirectory = "https://acme-v02.api.letsencrypt.org/directory"

// renewBefore is how close to expiry we re-issue. LE certs live 90
// days; renewing with 30 left tolerates a month of provider outage.
const renewBefore = 30 * 24 * time.Hour

// Wildcard obtains, renews and serves one wildcard certificate per domain.
type Wildcard struct {
	domains []string
	// cache is the shared cert cache (internal/certs/cache.go) — the same backend
	// autocert uses for per-host certs, so pooled routers share the wildcard
	// too. Under the dir backend the keys land as the historical file names
	// beside autocert's certs (wildcard-<domain>.pem, wildcard-account.key).
	cache     autocert.Cache
	dns       dnsprovider.Provider
	directory string
	// One atomically-swapped cert per domain, read on every 11ch.at handshake.
	certs map[string]*atomic.Pointer[tls.Certificate]
}

func NewWildcard(domains []string, cache autocert.Cache, dns dnsprovider.Provider) *Wildcard {
	w := &Wildcard{
		domains:   domains,
		cache:     cache,
		dns:       dns,
		directory: envvar.Or("LCHAT_ACME_DIRECTORY", letsEncryptDirectory),
		certs:     map[string]*atomic.Pointer[tls.Certificate]{},
	}
	// The startup load is synchronous (fleet.RunRouter wires certFor into the TLS
	// config right after this), so bound it: a dir read is instant, but a
	// remote cache backend must degrade to "re-obtain" rather than hang boot.
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	for _, d := range domains {
		w.certs[d] = &atomic.Pointer[tls.Certificate]{}
		raw, err := w.cache.Get(ctx, pemKey(d))
		if errors.Is(err, autocert.ErrCacheMiss) {
			continue // first run for this domain — run() obtains one
		}
		if err == nil {
			var cert *tls.Certificate
			if cert, err = parsePEM(raw); err == nil {
				w.certs[d].Store(cert)
				log.Printf("router: wildcard *.%s loaded from cache (valid until %s)", d, cert.Leaf.NotAfter.Format(time.RFC3339))
				continue
			}
		}
		log.Printf("router: wildcard *.%s: cached cert unreadable (%v) — will re-obtain", d, err)
	}
	return w
}

// pemKey is the cache key for a domain's wildcard cert+key PEM. It is
// deliberately the pre-seam file name, so the dir backend reads the PEMs an
// older binary wrote to the acme cache dir with no migration.
func pemKey(domain string) string {
	return "wildcard-" + domain + ".pem"
}

// certFor returns the wildcard cert for serverName, or nil when the name isn't
// exactly one label under a configured domain (a wildcard doesn't cover the
// apex or deeper levels) or no usable cert is loaded — nil sends the handshake
// to the per-host autocert path.
func (w *Wildcard) CertFor(serverName string) *tls.Certificate {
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
func (w *Wildcard) Run() {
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

func (w *Wildcard) needsObtain(domain string, now time.Time) bool {
	cert := w.certs[domain].Load()
	return cert == nil || now.Add(renewBefore).After(cert.Leaf.NotAfter)
}

// obtain runs one full ACME DNS-01 issuance for *.domain and swaps the result in.
func (w *Wildcard) obtain(ctx context.Context, domain string) error {
	acctKey, err := w.accountKey(ctx)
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
	raw, err := encodePEM(cert, certKey)
	if err != nil {
		return fmt.Errorf("encode: %v", err)
	}
	if err := w.cache.Put(ctx, pemKey(domain), raw); err != nil {
		return fmt.Errorf("persist: %v", err)
	}
	w.certs[domain].Store(cert)
	return nil
}

// solveDNS01 answers one authorization: publish the challenge TXT record,
// wait for the CA to see it, and always clean the record up afterwards.
func (w *Wildcard) solveDNS01(ctx context.Context, client *acme.Client, domain, authzURL string) error {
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

	cleanup, err := w.dns.Present(ctx, domain, "_acme-challenge", txt)
	if err != nil {
		return fmt.Errorf("publish challenge TXT: %v", err)
	}
	// Clean up with a fresh context: the record must not outlive the attempt
	// even when ctx is already dead (stale challenge TXTs break the NEXT run).
	defer func() {
		cctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		if err := cleanup(cctx); err != nil {
			log.Printf("router: wildcard *.%s: cleanup of challenge TXT failed: %v", domain, err)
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

// accountKeyName is the ACME account key's cache key — the pre-seam
// file name, for the same no-migration reason as pemKey.
const accountKeyName = "wildcard-account.key"

// accountKey loads (or mints) the ACME account key. Separate from autocert's
// account on purpose: this flow manages its own registration lifecycle.
func (w *Wildcard) accountKey(ctx context.Context) (*ecdsa.PrivateKey, error) {
	raw, err := w.cache.Get(ctx, accountKeyName)
	if err == nil {
		block, _ := pem.Decode(raw)
		if block == nil {
			return nil, fmt.Errorf("%s: not PEM", accountKeyName)
		}
		return x509.ParseECPrivateKey(block.Bytes)
	}
	if !errors.Is(err, autocert.ErrCacheMiss) {
		// Only a genuine miss mints a key: treating a backend fault as "no key
		// yet" would register a fresh ACME account on every hiccup. Fail and
		// let obtain()'s hourly retry come back around.
		return nil, err
	}
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, err
	}
	der, err := x509.MarshalECPrivateKey(key)
	if err != nil {
		return nil, err
	}
	// Crash-safety (temp + rename, 0600) is the cache backend's contract now —
	// the dir backend inherits it from autocert.DirCache.
	raw = pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: der})
	if err := w.cache.Put(ctx, accountKeyName, raw); err != nil {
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

// ---- PEM encode/parse (key + chain in one blob; the cert cache owns
// placement, permissions, and write atomicity) ----------------------------------

func encodePEM(cert *tls.Certificate, key *ecdsa.PrivateKey) ([]byte, error) {
	var buf bytes.Buffer
	der, err := x509.MarshalECPrivateKey(key)
	if err != nil {
		return nil, err
	}
	if err := pem.Encode(&buf, &pem.Block{Type: "EC PRIVATE KEY", Bytes: der}); err != nil {
		return nil, err
	}
	for _, c := range cert.Certificate {
		if err := pem.Encode(&buf, &pem.Block{Type: "CERTIFICATE", Bytes: c}); err != nil {
			return nil, err
		}
	}
	return buf.Bytes(), nil
}

func parsePEM(raw []byte) (*tls.Certificate, error) {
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
		return nil, errors.New("missing key or certificate in PEM")
	}
	leaf, err := x509.ParseCertificate(cert.Certificate[0])
	if err != nil {
		return nil, err
	}
	cert.Leaf = leaf
	return cert, nil
}
