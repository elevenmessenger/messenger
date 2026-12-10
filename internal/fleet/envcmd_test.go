package fleet

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"lchat/internal/envfile"
)

// The whole reason `env set` exists: an upsert must preserve what it doesn't
// name — above all the admin token, which wholesale env replacement loses.
func TestEnvSetOnePreservesExistingKeys(t *testing.T) {
	dir := t.TempDir()
	old := instanceDataDir
	instanceDataDir = dir
	t.Cleanup(func() { instanceDataDir = old })

	path := filepath.Join(dir, "x.example.env")
	if err := os.WriteFile(path,
		[]byte("LCHAT_ADMIN_TOKEN=keepme\nLCHAT_PUSH_RELAY_TOKEN=alsokeep\nLCHAT_FETCH_URL=https://old.example\n"),
		0o600); err != nil {
		t.Fatal(err)
	}

	if err := envSetOne("x.example", map[string]string{
		"LCHAT_FETCH_URL": "https://fetch.11ch.at", // overwrite
		"LCHAT_NEW_FLAG":  "1",                     // append
	}); err != nil {
		t.Fatalf("envSetOne: %v", err)
	}

	got, err := envfile.Read(path)
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]string{
		"LCHAT_ADMIN_TOKEN":      "keepme",
		"LCHAT_PUSH_RELAY_TOKEN": "alsokeep",
		"LCHAT_FETCH_URL":        "https://fetch.11ch.at",
		"LCHAT_NEW_FLAG":         "1",
	}
	for k, v := range want {
		if got[k] != v {
			t.Fatalf("%s = %q, want %q (full: %v)", k, got[k], v, got)
		}
	}
	if len(got) != len(want) {
		t.Fatalf("unexpected keys: %v", got)
	}
	// A missing env file is an error, never a silent create — `env set` amends
	// real instances; a typo'd host must not mint an empty env.
	if err := envSetOne("nosuch.example", map[string]string{"A": "b"}); err == nil {
		t.Fatal("envSetOne on a missing env file should fail")
	}
	if _, err := os.Stat(filepath.Join(dir, "nosuch.example.env")); !os.IsNotExist(err) {
		t.Fatal("envSetOne must not create an env file for a typo'd host")
	}
	_ = strings.TrimSpace("")
}

// env export carries the env file plus the keyfile, sorted, one line each.
func TestEnvExport(t *testing.T) {
	dir := t.TempDir()
	host := "space.example.com"
	os.WriteFile(filepath.Join(dir, host+".env"), []byte("# kept\nLCHAT_ADMIN_TOKEN=tok\nLCHAT_ENTITLEMENT=paid\n"), 0o600)
	k, _ := json.Marshal(struct{ Public, Private string }{"P", "S"})
	os.WriteFile(filepath.Join(dir, host+".vapid"), k, 0o600)

	lines, err := envExport(dir, host)
	if err != nil {
		t.Fatal(err)
	}
	want := []string{"LCHAT_ADMIN_TOKEN=tok", "LCHAT_ENTITLEMENT=paid", "LCHAT_VAPID_KEYS=P:S"}
	if strings.Join(lines, "\n") != strings.Join(want, "\n") {
		t.Errorf("got\n%s\nwant\n%s", strings.Join(lines, "\n"), strings.Join(want, "\n"))
	}
	os.WriteFile(filepath.Join(dir, "quoted.example.com.env"), []byte("LCHAT_GROUP_NAME=Paul's space\n"), 0o600)
	if _, err := envExport(dir, "quoted.example.com"); err == nil {
		t.Error("a value Carloku would refuse exported anyway")
	}
	if _, err := envExport(dir, "missing.example.com"); err == nil {
		t.Error("a host with no env file exported nothing silently")
	}
}
