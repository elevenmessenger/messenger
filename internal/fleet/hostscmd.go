// 🤖 `lchat hosts list|unpin` — the router box's loopback pins in /etc/hosts.
//
// Why the pins exist: a router box resolves the names it serves to
// 127.0.0.1 (push, home, connect, cloud, and once its own spaces), so
// on-box callers — instances calling the push relay, home calling cloud —
// reach the local router over loopback + SNI instead of trusting external
// DNS that may lag a flip (docs/instance-router.md, the 2026-07-05
// migration). Operators placed them by hand as root.
//
// Why unpin exists: once a service (or space) moves to Carloku, the pin
// becomes a trap. Anything left on the box that calls the name keeps
// hitting the stopped local copy instead of following public DNS to its new
// home. Operators have no root shell and /etc/hosts isn't theirs to edit,
// so this is the narrow verb: it removes ONE name from the loopback lines
// and touches nothing else. It runs under the existing sudoers grant for
// /opt/lchat/lchat, so it needs no new allowlist line.
//
// It never adds a pin: re-pinning on a rollback is a deliberate act that
// stays a reviewed change (`lchat hosts pin` can follow if a rollback ever
// needs it).

package fleet

import (
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"lchat/internal/cli"
)

// hostsFile is a var so tests aim it at a temp file.
var hostsFile = "/etc/hosts"

func RunHosts(args []string) {
	if len(args) < 1 {
		cli.Die(`usage: lchat hosts list | lchat hosts unpin [-dry-run] <host>

  list   print the names this box pins to the loopback address
  unpin  drop one name from the loopback pins (as root), so callers on this
         box follow public DNS to where it lives now`)
	}
	switch args[0] {
	case "list":
		raw, err := os.ReadFile(hostsFile)
		if err != nil {
			cli.Die("hosts: %v", err)
		}
		for _, h := range loopbackPins(string(raw)) {
			fmt.Println(h)
		}
	case "unpin":
		fs := flag.NewFlagSet("hosts unpin", flag.ExitOnError)
		dry := fs.Bool("dry-run", false, "say what would change, write nothing")
		_ = fs.Parse(cli.ReorderFlagsFirst(fs, args[1:]))
		if fs.NArg() != 1 {
			cli.Die("hosts unpin: name exactly one host")
		}
		host := strings.ToLower(strings.TrimSpace(fs.Arg(0)))
		if !validPinHost(host) {
			cli.Die("hosts unpin: %q is not a hostname this verb will touch", host)
		}
		raw, err := os.ReadFile(hostsFile)
		if err != nil {
			cli.Die("hosts: %v", err)
		}
		out, removed := unpinHost(string(raw), host)
		if !removed {
			fmt.Printf("%s is not pinned — nothing to do\n", host)
			return
		}
		if *dry {
			fmt.Printf("would unpin %s from %s\n", host, hostsFile)
			return
		}
		if err := writeHostsFile(hostsFile, out); err != nil {
			cli.Die("hosts unpin: %v", err)
		}
		fmt.Printf("unpinned %s (callers on this box now follow public DNS)\n", host)
	default:
		cli.Die("hosts: unknown command %q", args[0])
	}
}

// validPinHost refuses anything that isn't a dotted public-looking name:
// localhost and the box's own name must never be unpinned by this verb.
func validPinHost(h string) bool {
	if h == "" || !strings.Contains(h, ".") || strings.HasPrefix(h, ".") || strings.HasSuffix(h, ".") {
		return false
	}
	if h == "localhost" || strings.HasPrefix(h, "localhost.") || strings.HasPrefix(h, "ip6-") {
		return false
	}
	for _, r := range h {
		if !(r >= 'a' && r <= 'z' || r >= '0' && r <= '9' || r == '.' || r == '-') {
			return false
		}
	}
	return true
}

// isLoopbackPinLine reports whether a hosts line maps names to 127.0.0.1 —
// the pins. 127.0.1.1 (the box's own hostname, Debian's convention) and the
// IPv6 lines are not pins and are never touched.
func isLoopbackPinLine(fields []string) bool { return len(fields) >= 2 && fields[0] == "127.0.0.1" }

// loopbackPins lists every name on a 127.0.0.1 line except localhost.
func loopbackPins(raw string) []string {
	var out []string
	for _, line := range strings.Split(raw, "\n") {
		body, _, _ := strings.Cut(line, "#")
		f := strings.Fields(body)
		if !isLoopbackPinLine(f) {
			continue
		}
		for _, h := range f[1:] {
			if h != "localhost" {
				out = append(out, h)
			}
		}
	}
	return out
}

// unpinHost drops host from every 127.0.0.1 line, removing a line that is
// left with no names. Every other line — comments, other addresses, the
// remaining names' order — comes back byte-for-byte.
func unpinHost(raw, host string) (string, bool) {
	lines := strings.Split(raw, "\n")
	out := make([]string, 0, len(lines))
	removed := false
	for _, line := range lines {
		body, comment, hasComment := strings.Cut(line, "#")
		f := strings.Fields(body)
		if !isLoopbackPinLine(f) {
			out = append(out, line)
			continue
		}
		keep := []string{f[0]}
		for _, h := range f[1:] {
			if strings.EqualFold(h, host) {
				removed = true
				continue
			}
			keep = append(keep, h)
		}
		if len(keep) == len(f) {
			out = append(out, line)
			continue
		}
		if len(keep) == 1 {
			continue // nothing left on this line
		}
		nl := strings.Join(keep, " ")
		if hasComment {
			nl += " #" + comment
		}
		out = append(out, nl)
	}
	return strings.Join(out, "\n"), removed
}

// writeHostsFile replaces path atomically (temp file beside it + rename), so
// a resolver never reads a half-written file, keeping the 0644 mode
// resolvers need.
func writeHostsFile(path, content string) error {
	tmp, err := os.CreateTemp(filepath.Dir(path), ".hosts.lchat-*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name()) // no-op after a successful rename
	if _, err := tmp.WriteString(content); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Chmod(0o644); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	return os.Rename(tmp.Name(), path)
}
