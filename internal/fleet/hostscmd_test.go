package fleet

import (
	"os"
	"path/filepath"
	"reflect"
	"testing"
)

// The shape of elevenbox's /etc/hosts (2026-11-24): cloud-init's header, the
// box's own 127.0.1.1 line, IPv6 lines, then the lchat pins — several names
// on one line, one name on others.
const sampleHosts = `# Your system has configured 'manage_etc_hosts' as True.
127.0.1.1 eleven-starter eleven-starter
127.0.0.1 localhost

::1 localhost ip6-localhost ip6-loopback

# lchat-local-services (resolve this box's own hosts to the router)
127.0.0.1 family.luan.chat chat.paulca.com push.elevenmessenger.com home.elevenmessenger.com
127.0.0.1 connect.elevenmessenger.com
127.0.0.1 cloud.elevenmessenger.com # provisioner
`

func TestLoopbackPins(t *testing.T) {
	got := loopbackPins(sampleHosts)
	want := []string{"family.luan.chat", "chat.paulca.com", "push.elevenmessenger.com",
		"home.elevenmessenger.com", "connect.elevenmessenger.com", "cloud.elevenmessenger.com"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("pins = %v, want %v", got, want)
	}
}

func TestUnpinHostFromSharedLine(t *testing.T) {
	out, ok := unpinHost(sampleHosts, "push.elevenmessenger.com")
	if !ok {
		t.Fatal("push was pinned")
	}
	want := `# Your system has configured 'manage_etc_hosts' as True.
127.0.1.1 eleven-starter eleven-starter
127.0.0.1 localhost

::1 localhost ip6-localhost ip6-loopback

# lchat-local-services (resolve this box's own hosts to the router)
127.0.0.1 family.luan.chat chat.paulca.com home.elevenmessenger.com
127.0.0.1 connect.elevenmessenger.com
127.0.0.1 cloud.elevenmessenger.com # provisioner
`
	if out != want {
		t.Fatalf("got:\n%s\nwant:\n%s", out, want)
	}
}

func TestUnpinHostDropsEmptiedLineAndKeepsComment(t *testing.T) {
	out, ok := unpinHost(sampleHosts, "connect.elevenmessenger.com")
	if !ok || contains(loopbackPins(out), "connect.elevenmessenger.com") {
		t.Fatal("connect should be gone")
	}
	if want := len(splitLines(sampleHosts)) - 1; len(splitLines(out)) != want {
		t.Fatalf("expected the emptied line removed: %d lines, want %d", len(splitLines(out)), want)
	}
	out, _ = unpinHost(sampleHosts, "cloud.elevenmessenger.com")
	if contains(loopbackPins(out), "cloud.elevenmessenger.com") {
		t.Fatal("cloud should be gone")
	}
}

func TestUnpinHostAbsentAndNeverTouchesOtherAddresses(t *testing.T) {
	if out, ok := unpinHost(sampleHosts, "fetch.11ch.at"); ok || out != sampleHosts {
		t.Fatal("an unpinned name must leave the file byte-identical")
	}
	// eleven-starter sits on 127.0.1.1, never a pin.
	if _, ok := unpinHost(sampleHosts, "eleven-starter"); ok {
		t.Fatal("127.0.1.1 lines are not pins")
	}
}

func TestValidPinHost(t *testing.T) {
	for _, h := range []string{"push.elevenmessenger.com", "11ch.at", "m8d.11ch.at"} {
		if !validPinHost(h) {
			t.Errorf("%q should be accepted", h)
		}
	}
	for _, h := range []string{"", "localhost", "eleven-starter", ".x.com", "x.com.", "a b.com", "a/b.com", "ip6-localhost", "localhost.localdomain"} {
		if validPinHost(h) {
			t.Errorf("%q should be refused", h)
		}
	}
}

func TestWriteHostsFileAtomicAndMode(t *testing.T) {
	p := filepath.Join(t.TempDir(), "hosts")
	if err := os.WriteFile(p, []byte(sampleHosts), 0o600); err != nil {
		t.Fatal(err)
	}
	out, _ := unpinHost(sampleHosts, "home.elevenmessenger.com")
	if err := writeHostsFile(p, out); err != nil {
		t.Fatal(err)
	}
	b, _ := os.ReadFile(p)
	if string(b) != out {
		t.Fatal("content mismatch")
	}
	st, _ := os.Stat(p)
	if st.Mode().Perm() != 0o644 {
		t.Fatalf("mode %v, want 0644", st.Mode().Perm())
	}
	ents, _ := os.ReadDir(filepath.Dir(p))
	if len(ents) != 1 {
		t.Fatalf("temp file left behind: %v", ents)
	}
}

func contains(xs []string, s string) bool {
	for _, x := range xs {
		if x == s {
			return true
		}
	}
	return false
}

func splitLines(s string) []string {
	var out []string
	start := 0
	for i := range s {
		if s[i] == '\n' {
			out = append(out, s[start:i])
			start = i + 1
		}
	}
	return out
}
