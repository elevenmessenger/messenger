package envfile

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestRoundTrip(t *testing.T) {
	path := filepath.Join(t.TempDir(), "chat.example.com.env")
	in := map[string]string{"LCHAT_ADMIN_TOKEN": "tok-123", "LCHAT_HOME_ORIGIN": "https://home.example.com"}
	if err := Write(path, in); err != nil {
		t.Fatalf("write: %v", err)
	}
	fi, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if fi.Mode().Perm() != 0o600 {
		t.Errorf("perms = %v, want -rw-------", fi.Mode().Perm())
	}
	out, err := Read(path)
	if err != nil {
		t.Fatalf("read: %v", err)
	}
	for k, v := range in {
		if out[k] != v {
			t.Errorf("Read[%q] = %q, want %q", k, out[k], v)
		}
	}
}

func TestReadSkipsCommentsAndBlanks(t *testing.T) {
	path := filepath.Join(t.TempDir(), "x.env")
	os.WriteFile(path, []byte("# note\n\nA = 1\nB=two=parts\nnot a pair\n"), 0o600)
	got, err := Read(path)
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 2 || got["A"] != "1" || got["B"] != "two=parts" {
		t.Errorf("Read = %v", got)
	}
}

func TestSafeName(t *testing.T) {
	long := strings.Repeat("é", 40) // 80 bytes — the cap must cut on a rune boundary
	cases := []struct{ in, want string }{
		{"  The Campbells  ", "The Campbells"},
		{"Line\nBREAK=1\ninjection", "LineBREAK=1injection"}, // env-line injection defused
		{"tabs\tand\rreturns", "tabsandreturns"},
		{long, strings.Repeat("é", 30)},
		{"\n\t ", ""},
	}
	for _, c := range cases {
		if got := SafeName(c.in); got != c.want {
			t.Errorf("SafeName(%q) = %q, want %q", c.in, got, c.want)
		}
	}
}
