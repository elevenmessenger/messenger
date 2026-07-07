package main

import (
	"flag"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestFlagsAfterPositional(t *testing.T) {
	fs := flag.NewFlagSet("t", flag.ContinueOnError)
	socket := fs.String("socket", "", "")
	all := fs.Bool("all", false, "")
	// host BEFORE the flags — the natural order that the stdlib parser drops.
	if err := fs.Parse(reorderFlagsFirst(fs, []string{"chat.example.com", "--socket", "/x.sock", "--all"})); err != nil {
		t.Fatalf("parse: %v", err)
	}
	if *socket != "/x.sock" {
		t.Errorf("socket = %q, want /x.sock", *socket)
	}
	if !*all {
		t.Error("all = false, want true")
	}
	if fs.Arg(0) != "chat.example.com" {
		t.Errorf("Arg(0) = %q, want chat.example.com", fs.Arg(0))
	}
}

func TestReorderDoesNotPullFlagAsValue(t *testing.T) {
	fs := flag.NewFlagSet("t", flag.ContinueOnError)
	fs.String("socket", "", "")
	fs.String("router-unit", "", "")
	// --socket is given no value (next token is another flag); reorder must not
	// swallow --router-unit as --socket's value.
	out := reorderFlagsFirst(fs, []string{"host", "--socket", "--router-unit", "foo"})
	if !strings.Contains(strings.Join(out, " "), "--router-unit foo") {
		t.Errorf("reorder paired a flag as a value: %v", out)
	}
}

func TestValidHost(t *testing.T) {
	ok := []string{"chat.example.com", "rtr-test.example.com", "a.b", "x1.y2.example.com"}
	bad := []string{"", "nodots", "-bad.example.com", "bad-.example.com", "has space.com", "Chat.Example.com", "a/b.com", "a..b"}
	for _, h := range ok {
		if !validHost(h) {
			t.Errorf("validHost(%q) = false, want true", h)
		}
	}
	for _, h := range bad {
		if validHost(h) {
			t.Errorf("validHost(%q) = true, want false", h)
		}
	}
}

func TestCheckSocketLen(t *testing.T) {
	if err := checkSocketLen("/run/lchat/chat.example.com.sock"); err != nil {
		t.Errorf("short path: unexpected error %v", err)
	}
	long := "/run/lchat/" + strings.Repeat("a", 120) + ".sock"
	if err := checkSocketLen(long); err == nil {
		t.Error("long path: expected error, got nil")
	}
}

func TestEnvFileRoundTrip(t *testing.T) {
	path := filepath.Join(t.TempDir(), "chat.example.com.env")
	in := map[string]string{"LCHAT_ADMIN_TOKEN": "tok-123", "LCHAT_HOME_ORIGIN": "https://home.example.com"}
	if err := writeEnvFile(path, in); err != nil {
		t.Fatalf("write: %v", err)
	}
	fi, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if fi.Mode().Perm() != 0o600 {
		t.Errorf("perms = %v, want -rw-------", fi.Mode().Perm())
	}
	out, err := readEnvFile(path)
	if err != nil {
		t.Fatalf("read: %v", err)
	}
	for k, v := range in {
		if out[k] != v {
			t.Errorf("readEnvFile[%q] = %q, want %q", k, out[k], v)
		}
	}
}

func TestRegistryGet(t *testing.T) {
	reg, err := openRegistry(filepath.Join(t.TempDir(), "reg.db"))
	if err != nil {
		t.Fatal(err)
	}
	if got, err := reg.get("missing.example.com"); err != nil || got != nil {
		t.Fatalf("get(missing) = %v, %v; want nil, nil", got, err)
	}
	if err := reg.upsert(Route{Host: "chat.example.com", Kind: "instance", Socket: "/run/lchat/chat.example.com.sock", Status: "ready"}); err != nil {
		t.Fatal(err)
	}
	got, err := reg.get("chat.example.com")
	if err != nil || got == nil {
		t.Fatalf("get(existing) = %v, %v", got, err)
	}
	if got.Socket != "/run/lchat/chat.example.com.sock" || got.Status != "ready" || got.Kind != "instance" {
		t.Errorf("get returned %+v", *got)
	}

	// delete stops routing the host.
	if err := reg.delete("chat.example.com"); err != nil {
		t.Fatalf("delete: %v", err)
	}
	if got, err := reg.get("chat.example.com"); err != nil || got != nil {
		t.Fatalf("after delete, get = %v, %v; want nil, nil", got, err)
	}
}
