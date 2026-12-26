package client

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"
)

const secret = "s3cret+/=&token"

// nowhere is an address nothing answers at.
func nowhere() string {
	ts := httptest.NewServer(http.NotFoundHandler())
	defer ts.Close()
	return ts.URL
}

func TestTheTokenArrivesAndIsInNoError(t *testing.T) {
	var got []string
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		got = append(got, r.URL.Query().Get("token")+" "+r.URL.Query().Get("thread"))
		w.WriteHeader(http.StatusBadGateway)
	}))
	defer ts.Close()
	for _, base := range []string{ts.URL, nowhere()} {
		c := &Client{Base: base, Session: &Session{Token: secret}}
		_, ferr := c.fetchThreads()
		for what, err := range map[string]error{
			"get": c.get("/api/messages?thread=a+b", nil), "post": c.postJSON("/api/messages?"+TokenHere, nil, nil),
			"threads": ferr, "socket": c.connectOnce(context.Background()),
		} {
			if err == nil || strings.Contains(err.Error(), "s3cret") {
				t.Errorf("%s: %v", what, err)
			}
		}
	}
	if len(got) != 4 {
		t.Fatalf("%d requests arrived, want 4", len(got))
	}
	for _, g := range got {
		if !strings.HasPrefix(g, secret) {
			t.Errorf("asked as %q", g)
		}
	}
	if !strings.Contains(strings.Join(got, "\n"), secret+" a b") {
		t.Errorf("the rest of the address changed: %q", got)
	}
}

// A redirect repeats the address, and following it can fail too. Nobody else is
// ever sent the token.
func TestTheTokenAndRedirects(t *testing.T) {
	to := ""
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Location", to+r.URL.RequestURI())
		w.WriteHeader(http.StatusTemporaryRedirect)
	}))
	defer ts.Close()
	var elsewhere string
	other := httptest.NewServer(http.HandlerFunc(func(_ http.ResponseWriter, r *http.Request) { elsewhere = r.URL.RawQuery }))
	defer other.Close()
	hc := WithToken(&http.Client{Timeout: 5 * time.Second}, ts.URL, secret)

	to = nowhere()
	if _, err := hc.Get(ts.URL + "/x?" + TokenHere); err == nil || strings.Contains(err.Error(), "s3cret") {
		t.Errorf("redirected to nowhere: %v", err)
	}
	to = strings.Replace(other.URL, "127.0.0.1", "localhost", 1)
	if _, err := hc.Get(ts.URL + "/x?" + TokenHere); err != nil || elsewhere != TokenHere {
		t.Errorf("another host was sent %q (%v)", elsewhere, err)
	}
}

// Nothing here puts a token in an address itself.
func TestAddressesDoNotHaveTokens(t *testing.T) {
	inAddress := regexp.MustCompile(`[?&]token=|"token="|QueryEscape\([^)]*\bTo?k`)
	for _, pkg := range []string{"bot", "client", "hooks"} {
		files, _ := filepath.Glob("../" + pkg + "/*.go")
		if len(files) == 0 {
			t.Fatal("no files in " + pkg)
		}
		for _, f := range files {
			if strings.HasSuffix(f, "_test.go") || filepath.Base(f) == "token.go" {
				continue
			}
			src, err := os.ReadFile(f)
			if err != nil {
				t.Fatal(err)
			}
			for i, line := range strings.Split(string(src), "\n") {
				if inAddress.MatchString(line) {
					t.Error(fmt.Sprintf("%s:%d: say TokenHere (token.go): ", f, i+1) + strings.TrimSpace(line))
				}
			}
		}
	}
}
