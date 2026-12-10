// Package dnsprovider writes the DNS records the router box needs: ACME
// DNS-01 challenge TXTs for the wildcard certs (internal/certs) and, where a
// backend supports it, the A-record move of a relocation.
package dnsprovider

import (
	"context"
	"fmt"
	"os"
	"strings"
)

// Provider is the DNS-01 seam. It publishes the ACME challenge TXT and hands
// back a closure that removes it — a closure so each backend keeps its own
// teardown detail private (DNSimple deletes by the numeric record id it minted;
// Route53 re-submits the record set). The wildcard issuer only ever calls
// Present, so it never learns which backend is in use.
//
// Implementations: DNSimple (the default, dnsimple.go) and Route53
// (route53.go, the additive off-ramp). Choose with FromEnv.
type Provider interface {
	// Present creates a TXT record named name under zone (e.g.
	// "_acme-challenge" under "11ch.at") holding value, returning a cleanup that
	// deletes it. cleanup runs on its own context (the issuer defers it) so it
	// still fires after the issuance context is dead.
	Present(ctx context.Context, zone, name, value string) (cleanup func(context.Context) error, err error)
}

// FromEnv selects the DNS-01 backend, keeping DNSimple the DEFAULT
// with its trigger unchanged:
//
//   - unset / LCHAT_DNS_PROVIDER=dnsimple → DNSimple, exactly as before — needs
//     LCHAT_DNSIMPLE_TOKEN (an account API token); a missing token leaves the
//     wildcard off (per-host issuance continues), the historical behaviour.
//   - LCHAT_DNS_PROVIDER=route53 → Route53 (the multi-edge off-ramp), authed by
//     the standard AWS credential chain (env vars / EC2-or-container IAM role) —
//     no DNS token on disk. The dev boxes use their zone-scoped role for
//     *.dev.11ch.at (docs/multi-edge.md).
//
// Returns (nil, reason) when nothing is configured, so the caller logs the human
// reason and falls back to per-host issuance rather than failing to boot.
func FromEnv() (Provider, string) {
	switch strings.ToLower(strings.TrimSpace(os.Getenv("LCHAT_DNS_PROVIDER"))) {
	case "route53":
		r53, err := NewRoute53(context.Background())
		if err != nil {
			return nil, fmt.Sprintf("LCHAT_DNS_PROVIDER=route53 but AWS config load failed: %v", err)
		}
		return r53, ""
	case "", "dnsimple":
		token := os.Getenv("LCHAT_DNSIMPLE_TOKEN")
		if token == "" {
			return nil, "LCHAT_DNSIMPLE_TOKEN missing"
		}
		return NewDNSimple(token), ""
	default:
		return nil, fmt.Sprintf("unknown LCHAT_DNS_PROVIDER %q (want dnsimple or route53)", os.Getenv("LCHAT_DNS_PROVIDER"))
	}
}

// AUpserter is the OPTIONAL A-record half of relocation — a sibling to the
// Provider seam, kept separate so the ACME-TXT path stays untouched and a
// provider can support DNS-01 without supporting A moves. Route53
// implements it; DNSimple does not yet, so --move-dns
// refuses on DNSimple with a clear message. Relocation is correct WITHOUT it
// (the wildcard + proxy route to the new owner), so this is never on the MVP's
// critical path.
type AUpserter interface {
	UpsertA(ctx context.Context, zone, host, ipv4 string) error
}
