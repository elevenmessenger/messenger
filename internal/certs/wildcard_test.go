package certs

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"math/big"
	"os"
	"path/filepath"
	"testing"
	"time"

	"golang.org/x/crypto/acme/autocert"

	"lchat/internal/dnsprovider"
)

// selfSigned mints a throwaway *.domain cert for dispatch tests.
func selfSigned(t *testing.T, domain string, notAfter time.Time) (*tls.Certificate, *ecdsa.PrivateKey) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject:      pkix.Name{CommonName: "*." + domain},
		DNSNames:     []string{"*." + domain},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     notAfter,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	leaf, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}
	return &tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key, Leaf: leaf}, key
}

func TestCertForMatchesExactlyOneLabel(t *testing.T) {
	w := NewWildcard([]string{"11ch.at"}, autocert.DirCache(t.TempDir()), dnsprovider.NewDNSimple("tok"))

	// Nothing loaded yet: every host falls through to autocert.
	if w.CertFor("abc.11ch.at") != nil {
		t.Fatal("cert served before any was loaded")
	}

	cert, _ := selfSigned(t, "11ch.at", time.Now().Add(60*24*time.Hour))
	w.certs["11ch.at"].Store(cert)

	for _, host := range []string{"abc.11ch.at", "ABC.11ch.at", "y9h.11ch.at."} {
		if w.CertFor(host) != cert {
			t.Errorf("%s: wildcard not served", host)
		}
	}
	for _, host := range []string{
		"11ch.at",            // apex isn't covered by *.11ch.at
		"a.b.11ch.at",        // deeper level isn't either
		"chat.example.com",   // other domains take the autocert path
		"evil-11ch.at",       // suffix must be a label boundary
		"x.11ch.at.evil.com", // not our domain at all
	} {
		if w.CertFor(host) != nil {
			t.Errorf("%s: wildcard wrongly served", host)
		}
	}

	// A cert past its real expiry must NOT be served — fall back to per-host
	// issuance instead of hard-failing every space handshake (the sustained-
	// renewal-outage case).
	expired, _ := selfSigned(t, "11ch.at", time.Now().Add(-time.Hour))
	w.certs["11ch.at"].Store(expired)
	if w.CertFor("abc.11ch.at") != nil {
		t.Fatal("expired wildcard cert still served")
	}
}

func TestWrappedGetCertificateFallsThrough(t *testing.T) {
	w := NewWildcard([]string{"11ch.at"}, autocert.DirCache(t.TempDir()), dnsprovider.NewDNSimple("tok"))
	cert, _ := selfSigned(t, "11ch.at", time.Now().Add(60*24*time.Hour))
	w.certs["11ch.at"].Store(cert)

	fallthroughCert, _ := selfSigned(t, "other.example", time.Now().Add(time.Hour))
	inner := func(h *tls.ClientHelloInfo) (*tls.Certificate, error) { return fallthroughCert, nil }
	// The exact wrapper fleet.RunRouter installs.
	get := func(h *tls.ClientHelloInfo) (*tls.Certificate, error) {
		if c := w.CertFor(h.ServerName); c != nil {
			return c, nil
		}
		return inner(h)
	}

	if got, _ := get(&tls.ClientHelloInfo{ServerName: "space.11ch.at"}); got != cert {
		t.Fatal("wildcard host didn't get the wildcard cert")
	}
	if got, _ := get(&tls.ClientHelloInfo{ServerName: "chat.example.com"}); got != fallthroughCert {
		t.Fatal("non-wildcard host didn't fall through to autocert")
	}
}

func TestWildcardPEMRoundTripAndRenewDecision(t *testing.T) {
	dir := t.TempDir()
	cache := autocert.DirCache(dir)
	w := NewWildcard([]string{"11ch.at"}, cache, dnsprovider.NewDNSimple("tok"))

	if !w.needsObtain("11ch.at", time.Now()) {
		t.Fatal("no cert loaded but needsObtain is false")
	}

	cert, key := selfSigned(t, "11ch.at", time.Now().Add(60*24*time.Hour))
	raw, err := encodePEM(cert, key)
	if err != nil {
		t.Fatal(err)
	}
	if err := cache.Put(context.Background(), pemKey("11ch.at"), raw); err != nil {
		t.Fatal(err)
	}
	// The dir backend must keep the pre-seam on-disk contract: the historical
	// file name inside the acme cache dir, key material 0600.
	pemPath := filepath.Join(dir, "wildcard-11ch.at.pem")
	if fi, err := os.Stat(pemPath); err != nil || fi.Mode().Perm() != 0o600 {
		t.Fatalf("pem mode = %v, err %v (key material must be 0600)", fi.Mode(), err)
	}

	// A fresh manager picks the persisted cert up at startup (the restart path).
	w2 := NewWildcard([]string{"11ch.at"}, cache, dnsprovider.NewDNSimple("tok"))
	loaded := w2.certs["11ch.at"].Load()
	if loaded == nil || !loaded.Leaf.NotAfter.Equal(cert.Leaf.NotAfter) {
		t.Fatal("cached cert not loaded on startup")
	}
	if w2.needsObtain("11ch.at", time.Now()) {
		t.Fatal("60-day cert flagged for renewal")
	}
	// Inside the 30-day window it renews; a garbage file reads as missing.
	if !w2.needsObtain("11ch.at", cert.Leaf.NotAfter.Add(-10*24*time.Hour)) {
		t.Fatal("cert 10 days from expiry not flagged for renewal")
	}
	os.WriteFile(filepath.Join(dir, "wildcard-bad.example.pem"), []byte("junk"), 0o600)
	w3 := NewWildcard([]string{"bad.example"}, cache, dnsprovider.NewDNSimple("tok"))
	if w3.certs["bad.example"].Load() != nil {
		t.Fatal("junk pem loaded as a cert")
	}

	// The no-migration guarantee, from the other side: a PEM a pre-seam binary
	// wrote with plain file I/O at the historical path is loaded through the
	// cache unchanged (/data/acme must survive the upgrade + a restart).
	if err := os.WriteFile(filepath.Join(dir, "wildcard-old.example.pem"), raw, 0o600); err != nil {
		t.Fatal(err)
	}
	w4 := NewWildcard([]string{"old.example"}, cache, dnsprovider.NewDNSimple("tok"))
	if w4.certs["old.example"].Load() == nil {
		t.Fatal("pre-seam pem file not loaded via the cache")
	}
}

// The ACME account key must round-trip through the cache: minting a fresh key
// per issuance would register a new ACME account every renewal.
func TestWildcardAccountKeyStableAcrossManagers(t *testing.T) {
	cache := autocert.DirCache(t.TempDir())
	ctx := context.Background()
	k1, err := NewWildcard([]string{"11ch.at"}, cache, dnsprovider.NewDNSimple("tok")).accountKey(ctx)
	if err != nil {
		t.Fatal(err)
	}
	k2, err := NewWildcard([]string{"11ch.at"}, cache, dnsprovider.NewDNSimple("tok")).accountKey(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if !k1.Equal(k2) {
		t.Fatal("account key not persisted across managers")
	}
}
