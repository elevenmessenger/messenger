// Package dnsname checks and parses hostnames.
package dnsname

import (
	"regexp"
	"strings"
)

var hostnameRe = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$`)

// Valid reports whether h is a plausible DNS hostname. It's strict because a
// host becomes a filename, a systemd instance name, and a unix socket path.
func Valid(h string) bool {
	return len(h) > 0 && len(h) <= 253 && hostnameRe.MatchString(h)
}

// SplitList parses a comma-separated domain list (LCHAT_WILDCARD_DOMAINS,
// LCHAT_MESH_DOMAINS): trimmed, lower-cased, empties dropped.
func SplitList(s string) []string {
	var out []string
	for _, d := range strings.Split(s, ",") {
		if d = strings.ToLower(strings.TrimSpace(d)); d != "" {
			out = append(out, d)
		}
	}
	return out
}
