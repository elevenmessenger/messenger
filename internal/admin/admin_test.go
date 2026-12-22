package admin

import (
	"crypto/ed25519"
	"encoding/base64"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const testOperators = "Sam Byrne <sam@example.com>, Jo Park <jo@example.com>"

func testAdmin(t *testing.T) (*httptest.Server, *server, ed25519.PrivateKey) {
	t.Helper()
	pub, priv, _ := ed25519.GenerateKey(nil)
	s, err := newServer(config{origin: "http://localhost:1751", operators: testOperators, cloudURL: testCloud(t).URL, cloudToken: "report-tok", homeURL: testHome(t).URL, inviteKey: "send-key",
		linkKey: base64.StdEncoding.EncodeToString(pub), dbPath: filepath.Join(t.TempDir(), "admin.db")})
	if err != nil {
		t.Fatal(err)
	}
	ts := httptest.NewServer(s.handler())
	t.Cleanup(ts.Close)
	return ts, s, priv
}

// linkCode mints an operator link and returns the part after the #.
func linkCode(t *testing.T, key ed25519.PrivateKey, origin string, c linkClaims) string {
	t.Helper()
	if c.Expires == 0 {
		c.Expires = time.Now().Add(time.Hour).Unix()
	}
	link, err := mintLink(key, origin, c)
	if err != nil {
		t.Fatal(err)
	}
	return strings.TrimPrefix(link, origin+"/join#")
}

func TestSetUpThenSignIn(t *testing.T) {
	ts, s, key := testAdmin(t)
	d := newDevice(t, ts, s)
	if res, _ := d.get("/overview"); res.StatusCode != http.StatusSeeOther || res.Header.Get("Location") != "/signin?next=%2Foverview" {
		t.Fatalf("a stranger: %d %s", res.StatusCode, res.Header.Get("Location"))
	}
	code := linkCode(t, key, s.origin, linkClaims{Email: "sam@example.com"})
	if st, out := d.setUp(code); st != http.StatusOK {
		t.Fatalf("set up: %d %v", st, out)
	}
	if _, body := d.get("/"); !strings.Contains(body, "Sam Byrne") || !strings.Contains(body, `rst-shell-sidebar="index"`) {
		t.Fatalf("the front page, signed in: %s", body)
	}
	if st, _ := newDevice(t, ts, s).setUp(code); st != http.StatusForbidden {
		t.Fatalf("a used link: %d", st)
	}

	res, err := d.http.Post(ts.URL+"/signout", "", nil)
	if err != nil || res.StatusCode != http.StatusSeeOther || d.signedIn() {
		t.Fatalf("signed out: %v %v", res, err)
	}
	_, opts := d.post("/api/signin/begin", nil)
	answer := d.answer(opts)
	jar := d.http.Jar.Cookies(res.Request.URL)
	if st, out := d.post("/api/signin/finish", answer); st != http.StatusOK || !d.signedIn() {
		t.Fatalf("sign in: %d %v", st, out)
	}
	// The same answer again, with the cookie it went with.
	d.http.Jar.SetCookies(res.Request.URL, jar)
	if st, _ := d.post("/api/signin/finish", answer); st != http.StatusBadRequest {
		t.Fatalf("a replayed sign-in: %d", st)
	}
	s.now = func() time.Time { return time.Now().Add(sessionTTL + time.Minute) }
	if d.signedIn() {
		t.Fatal("a session outlived its time")
	}
}

func TestLinksThatDontWork(t *testing.T) {
	ts, s, key := testAdmin(t)
	_, other, _ := ed25519.GenerateKey(nil)
	good := linkCode(t, key, s.origin, linkClaims{Email: "sam@example.com"})
	head, sig, _ := strings.Cut(good, ".")
	for name, code := range map[string]string{
		"empty":            "",
		"signed by others": linkCode(t, other, s.origin, linkClaims{Email: "sam@example.com"}),
		"for another site": linkCode(t, key, "https://other.example", linkClaims{Email: "sam@example.com"}),
		"not an operator":  linkCode(t, key, s.origin, linkClaims{Email: "eve@example.com"}),
		"expired":          linkCode(t, key, s.origin, linkClaims{Email: "sam@example.com", Expires: time.Now().Add(-time.Minute).Unix()}),
		"edited":           b64([]byte(`{"e":"jo@example.com","x":9999999999,"n":"x"}`)) + "." + sig,
		"unsigned":         head,
	} {
		if st, _ := newDevice(t, ts, s).setUp(code); st != http.StatusForbidden {
			t.Errorf("%s: %d", name, st)
		}
	}
	// Two people open one link together: only the first to finish gets in.
	a, b := newDevice(t, ts, s), newDevice(t, ts, s)
	_, optsA := a.post("/api/join/begin", map[string]string{"code": good})
	_, optsB := b.post("/api/join/begin", map[string]string{"code": good})
	if st, _ := a.finishSetUp(optsA); st != http.StatusOK {
		t.Fatalf("first: %d", st)
	}
	if st, _ := b.finishSetUp(optsB); st != http.StatusForbidden || b.signedIn() {
		t.Fatalf("second: %d", st)
	}
}

// Taking someone off the list signs them out at once, and a replacing link
// shuts out the devices that person had, and nobody else's.
func TestShuttingOut(t *testing.T) {
	ts, s, key := testAdmin(t)
	lost, fresh, jo := newDevice(t, ts, s), newDevice(t, ts, s), newDevice(t, ts, s)
	lost.setUp(linkCode(t, key, s.origin, linkClaims{Email: "sam@example.com"}))
	jo.setUp(linkCode(t, key, s.origin, linkClaims{Email: "jo@example.com"}))
	if !lost.signedIn() || !jo.signedIn() {
		t.Fatal("both should be in")
	}
	if st, out := fresh.setUp(linkCode(t, key, s.origin, linkClaims{Email: "sam@example.com", Replace: true})); st != http.StatusOK {
		t.Fatalf("replacing: %d %v", st, out)
	}
	if st, _ := lost.signIn(); st != http.StatusUnauthorized || lost.signedIn() {
		t.Fatalf("the lost device still works: %d", st)
	}
	if !fresh.signedIn() || !jo.signedIn() {
		t.Fatal("the new device and the other operator stay in")
	}
	s.operators = s.operators[:1]
	if st, _ := jo.signIn(); st != http.StatusUnauthorized || jo.signedIn() {
		t.Fatalf("taken off the list, still in: %d", st)
	}
}

func TestAnotherSiteCantPost(t *testing.T) {
	ts, s, key := testAdmin(t)
	d := newDevice(t, ts, s)
	d.setUp(linkCode(t, key, s.origin, linkClaims{Email: "sam@example.com"}))
	req, _ := http.NewRequest("POST", ts.URL+"/signout", nil)
	req.Header.Set("Sec-Fetch-Site", "cross-site")
	if res, err := d.http.Do(req); err != nil || res.StatusCode != http.StatusForbidden || !d.signedIn() {
		t.Fatalf("cross-site post: %v %v", res, err)
	}
	// A page elsewhere can't answer our challenge either.
	d.origin = "https://evil.example"
	if st, _ := d.signIn(); st != http.StatusUnauthorized {
		t.Fatalf("signed in from another origin: %d", st)
	}
}

func TestAnswersCarryTheGuard(t *testing.T) {
	ts, s, _ := testAdmin(t)
	d := newDevice(t, ts, s)
	for path, cache := range map[string]string{"/signin": "no-store", "/healthz": "no-store", "/static/admin.css": "no-cache"} {
		res, _ := d.get(path)
		if res.StatusCode != http.StatusOK || !strings.HasPrefix(res.Header.Get("Content-Security-Policy"), "default-src 'none'") || res.Header.Get("Cache-Control") != cache {
			t.Errorf("%s: %d %v", path, res.StatusCode, res.Header)
		}
	}
}

func TestLocalPath(t *testing.T) {
	for in, want := range map[string]string{
		"/teams?plan=Free": "/teams?plan=Free", "": "/", "teams": "/", "//evil.example": "/", "/\\evil.example": "/",
		"https://evil.example/": "/", "javascript:alert(1)": "/", "/\t/evil.example": "/",
	} {
		if got := localPath(in); got != want {
			t.Errorf("%q: %q", in, got)
		}
	}
}

func TestSettingsThatStopTheServer(t *testing.T) {
	pub, _, _ := ed25519.GenerateKey(nil)
	ok := config{origin: "https://admin.example.com", operators: testOperators, linkKey: base64.StdEncoding.EncodeToString(pub),
		cloudURL: "https://cloud.example", cloudToken: "t", dbPath: filepath.Join(t.TempDir(), "a.db")}
	if s, err := newServer(ok); err != nil || s.cookieName("session") != "__Host-session" {
		t.Fatalf("good settings: %v", err)
	}
	for name, change := range map[string]func(*config){
		"plain http":     func(c *config) { c.origin = "http://admin.example.com" },
		"no origin":      func(c *config) { c.origin = "" },
		"no operators":   func(c *config) { c.operators = "" },
		"nameless":       func(c *config) { c.operators = "sam@example.com" },
		"no link key":    func(c *config) { c.linkKey = "" },
		"no cloud":       func(c *config) { c.cloudURL = "" },
		"half a home":    func(c *config) { c.homeURL = "https://home.example" },
		"no cloud token": func(c *config) { c.cloudToken = "" },
		"short link key": func(c *config) { c.linkKey = "aGk=" },
	} {
		c := ok
		change(&c)
		if _, err := newServer(c); err == nil {
			t.Errorf("%s: started anyway", name)
		}
	}
}
