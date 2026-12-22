package main

import (
	"reflect"
	"testing"
)

func TestWithServiceMode(t *testing.T) {
	carlos := []string{"lchat", "--socket", "/run/x.sock", "--db", "/data/x.db"}
	for _, c := range []struct {
		name    string
		args    []string
		service string
		want    []string
	}{
		{"unset: unchanged", carlos, "", carlos},
		{"fetch", carlos, "fetch", []string{"lchat", "fetch", "run", "--socket", "/run/x.sock", "--db", "/data/x.db"}},
		{"admin", carlos, "admin", []string{"lchat", "admin", "run", "--socket", "/run/x.sock", "--db", "/data/x.db"}},
		{"links", carlos, "links", []string{"lchat", "links", "run", "--socket", "/run/x.sock", "--db", "/data/x.db"}},
		{"cloud", carlos, " cloud ", []string{"lchat", "cloud", "--socket", "/run/x.sock", "--db", "/data/x.db"}},
		{"tunnel", carlos, "tunnel", []string{"lchat", "tunnel", "serve", "--socket", "/run/x.sock", "--db", "/data/x.db"}},
		{"bare binary", []string{"lchat"}, "links", []string{"lchat", "links", "run"}},
		{"explicit subcommand wins", []string{"lchat", "router", "--registry", "r.db"}, "fetch", []string{"lchat", "router", "--registry", "r.db"}},
	} {
		if got := withServiceMode(c.args, c.service); !reflect.DeepEqual(got, c.want) {
			t.Errorf("%s: got %q, want %q", c.name, got, c.want)
		}
	}
}
