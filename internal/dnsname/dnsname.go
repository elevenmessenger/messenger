// Package dnsname checks hostnames.
package dnsname

import "regexp"

var hostnameRe = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$`)

// Valid reports whether h is a plausible DNS hostname. It's strict because a
// host becomes a filename, a systemd instance name, and a unix socket path.
func Valid(h string) bool {
	return len(h) > 0 && len(h) <= 253 && hostnameRe.MatchString(h)
}
