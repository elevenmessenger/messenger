package main

// 🤖 Tests for the approve-from-another-device relay (approvals.go): auth,
// the one-way state machine, per-role views, single-use claim, TTL, caps,
// size/shape limits, and the per-account rate limit on opening a request.

import (
	"bytes"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"os"
	"slices"
	"strings"
	"testing"
	"time"
)

var b64 = base64.RawURLEncoding

func randB(n int) []byte {
	b := make([]byte, n)
	rand.Read(b)
	return b
}

func p256Pub(t *testing.T) []byte {
	t.Helper()
	k, err := ecdh.P256().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return k.PublicKey().Bytes()
}

// secondDevice mints another link token on the same account — the approver.
func secondDevice(t *testing.T, s *Server, uid string) string {
	t.Helper()
	tok, err := s.store.createLinkToken(uid)
	if err != nil {
		t.Fatal(err)
	}
	return tok
}

func jsonReq(t *testing.T, method, url, tok string, v any) (int, map[string]any) {
	t.Helper()
	var body []byte
	if v != nil {
		body, _ = json.Marshal(v)
	}
	r := do(t, method, url, tok, map[string]string{"Content-Type": "application/json"}, body)
	defer r.Body.Close()
	raw, _ := io.ReadAll(r.Body)
	out := map[string]any{}
	json.Unmarshal(raw, &out)
	return r.StatusCode, out
}

// newRequest opens a request as the new device; returns id + the opening.
func newRequest(t *testing.T, url, tok string) (id string, pubN, nonceN []byte) {
	t.Helper()
	pubN, nonceN = p256Pub(t), randB(32)
	code, out := jsonReq(t, "POST", url+"/api/approvals", tok,
		map[string]string{"commit": b64.EncodeToString(approvalCommit(pubN, nonceN))})
	if code != http.StatusCreated {
		t.Fatalf("create: %d %v", code, out)
	}
	return out["id"].(string), pubN, nonceN
}

func fakeLabel() string { return b64.EncodeToString(randB(65 + 12 + 16 + 12)) }

func TestApprovalHappyPath(t *testing.T) {
	ts, s := newTestServer(t)
	uid, tokN := seedUser(t, s)
	tokA := secondDevice(t, s, uid)
	u := ts.URL

	id, pubN, nonceN := newRequest(t, u, tokN)

	// The approver's inbox shows it; the new device's own doesn't.
	_, list := jsonReq(t, "GET", u+"/api/approvals", tokA, nil)
	if items := list["approvals"].([]any); len(items) != 1 || items[0].(map[string]any)["id"] != id {
		t.Fatalf("approver list: %v", list)
	}
	if _, own := jsonReq(t, "GET", u+"/api/approvals", tokN, nil); len(own["approvals"].([]any)) != 0 {
		t.Fatalf("a device must not see its own request in the inbox: %v", own)
	}

	pubA, nonceA := p256Pub(t), randB(32)
	if code, out := jsonReq(t, "POST", u+"/api/approvals/"+id+"/contribute", tokA,
		map[string]string{"pub": b64.EncodeToString(pubA), "nonce": b64.EncodeToString(nonceA)}); code != 200 {
		t.Fatalf("contribute: %d %v", code, out)
	}
	// The new device now sees the approver's contribution…
	_, v := jsonReq(t, "GET", u+"/api/approvals/"+id, tokN, nil)
	if v["state"] != stContributed || v["pub_a"] != b64.EncodeToString(pubA) || v["nonce_a"] != b64.EncodeToString(nonceA) {
		t.Fatalf("new device view: %v", v)
	}
	// …and the approver sees nothing of the new device's opening yet.
	_, va := jsonReq(t, "GET", u+"/api/approvals/"+id, tokA, nil)
	if _, has := va["pub_n"]; has {
		t.Fatalf("pub_n leaked before reveal: %v", va)
	}

	label := fakeLabel()
	if code, out := jsonReq(t, "POST", u+"/api/approvals/"+id+"/reveal", tokN,
		map[string]string{"pub": b64.EncodeToString(pubN), "nonce": b64.EncodeToString(nonceN), "label": label}); code != 200 {
		t.Fatalf("reveal: %d %v", code, out)
	}
	_, va = jsonReq(t, "GET", u+"/api/approvals/"+id, tokA, nil)
	if va["pub_n"] != b64.EncodeToString(pubN) || va["nonce_n"] != b64.EncodeToString(nonceN) || va["label"] != label {
		t.Fatalf("approver view after reveal: %v", va)
	}

	wrap := append(append([]byte{}, pubA...), randB(12+32+16)...)
	if code, out := jsonReq(t, "POST", u+"/api/approvals/"+id+"/approve", tokA,
		map[string]string{"wrap": b64.EncodeToString(wrap)}); code != 200 {
		t.Fatalf("approve: %d %v", code, out)
	}
	code, out := jsonReq(t, "POST", u+"/api/approvals/"+id+"/claim", tokN, nil)
	if code != 200 || out["wrap"] != b64.EncodeToString(wrap) {
		t.Fatalf("claim: %d %v", code, out)
	}
	// Single-use: the request is gone.
	if code, _ := jsonReq(t, "POST", u+"/api/approvals/"+id+"/claim", tokN, nil); code != http.StatusNotFound {
		t.Fatalf("second claim: want 404, got %d", code)
	}
	if code, _ := jsonReq(t, "GET", u+"/api/approvals/"+id, tokN, nil); code != http.StatusNotFound {
		t.Fatalf("after claim: want 404, got %d", code)
	}
}

func TestApprovalAuthAndAccountIsolation(t *testing.T) {
	ts, s := newTestServer(t)
	_, tokN := seedUser(t, s)
	_, other := seedUser(t, s)
	u := ts.URL
	id, _, _ := newRequest(t, u, tokN)

	for _, c := range []struct{ method, path string }{
		{"POST", "/api/approvals"}, {"GET", "/api/approvals"}, {"GET", "/api/approvals/" + id},
		{"POST", "/api/approvals/" + id + "/contribute"}, {"POST", "/api/approvals/" + id + "/reveal"},
		{"POST", "/api/approvals/" + id + "/approve"}, {"POST", "/api/approvals/" + id + "/claim"},
		{"DELETE", "/api/approvals/" + id},
	} {
		if code, _ := jsonReq(t, c.method, u+c.path, "", map[string]string{}); code != http.StatusUnauthorized {
			t.Errorf("%s %s without a token: want 401, got %d", c.method, c.path, code)
		}
		if code, _ := jsonReq(t, c.method, u+c.path, "not-a-token", map[string]string{}); code != http.StatusUnauthorized {
			t.Errorf("%s %s with a bad token: want 401, got %d", c.method, c.path, code)
		}
	}
	// Another account sees nothing and can touch nothing.
	if _, l := jsonReq(t, "GET", u+"/api/approvals", other, nil); len(l["approvals"].([]any)) != 0 {
		t.Fatalf("another account's inbox shows our request: %v", l)
	}
	if code, _ := jsonReq(t, "GET", u+"/api/approvals/"+id, other, nil); code != http.StatusNotFound {
		t.Fatalf("cross-account GET: want 404, got %d", code)
	}
	pub := b64.EncodeToString(p256Pub(t))
	if code, _ := jsonReq(t, "POST", u+"/api/approvals/"+id+"/contribute", other,
		map[string]string{"pub": pub, "nonce": b64.EncodeToString(randB(32))}); code != http.StatusNotFound {
		t.Fatalf("cross-account contribute: want 404, got %d", code)
	}
	if code, _ := jsonReq(t, "DELETE", u+"/api/approvals/"+id, other, nil); code != http.StatusNotFound {
		t.Fatalf("cross-account delete: want 404, got %d", code)
	}
}

func TestApprovalStateMachineRefusals(t *testing.T) {
	ts, s := newTestServer(t)
	uid, tokN := seedUser(t, s)
	tokA := secondDevice(t, s, uid)
	tokC := secondDevice(t, s, uid)
	u := ts.URL
	id, pubN, nonceN := newRequest(t, u, tokN)
	contribute := func(tok string) int {
		code, _ := jsonReq(t, "POST", u+"/api/approvals/"+id+"/contribute", tok,
			map[string]string{"pub": b64.EncodeToString(p256Pub(t)), "nonce": b64.EncodeToString(randB(32))})
		return code
	}
	reveal := func(tok string, pub, nonce []byte) int {
		code, _ := jsonReq(t, "POST", u+"/api/approvals/"+id+"/reveal", tok,
			map[string]string{"pub": b64.EncodeToString(pub), "nonce": b64.EncodeToString(nonce), "label": fakeLabel()})
		return code
	}

	if code := reveal(tokN, pubN, nonceN); code != http.StatusConflict {
		t.Fatalf("reveal before contribute: want 409, got %d", code)
	}
	if code := contribute(tokN); code != http.StatusConflict {
		t.Fatalf("self-approval: want 409, got %d", code)
	}
	if code := contribute(tokA); code != 200 {
		t.Fatalf("contribute: %d", code)
	}
	if code := contribute(tokC); code != http.StatusConflict {
		t.Fatalf("second approver: want 409, got %d", code)
	}
	if code := reveal(tokA, pubN, nonceN); code != http.StatusNotFound {
		t.Fatalf("reveal by the approver: want 404, got %d", code)
	}
	if code := reveal(tokN, p256Pub(t), nonceN); code != http.StatusBadRequest {
		t.Fatalf("reveal of a different key than committed: want 400, got %d", code)
	}
	if code, _ := jsonReq(t, "POST", u+"/api/approvals/"+id+"/claim", tokN, nil); code != http.StatusConflict {
		t.Fatalf("claim before approval: want 409, got %d", code)
	}
	if code := reveal(tokN, pubN, nonceN); code != 200 {
		t.Fatalf("reveal: %d", code)
	}
	// Only the contributing device approves, and only with a wrap made from
	// its committed key.
	good := func() []byte {
		_, v := jsonReq(t, "GET", u+"/api/approvals/"+id, tokN, nil)
		pubA, _ := b64.DecodeString(v["pub_a"].(string))
		return append(append([]byte{}, pubA...), randB(12+32+16)...)
	}()
	if code, _ := jsonReq(t, "POST", u+"/api/approvals/"+id+"/approve", tokC,
		map[string]string{"wrap": b64.EncodeToString(good)}); code != http.StatusNotFound {
		t.Fatalf("approve by a non-contributor: want 404, got %d", code)
	}
	forged := append(p256Pub(t), randB(12+32+16)...)
	if code, _ := jsonReq(t, "POST", u+"/api/approvals/"+id+"/approve", tokA,
		map[string]string{"wrap": b64.EncodeToString(forged)}); code != http.StatusBadRequest {
		t.Fatalf("wrap from another key: want 400, got %d", code)
	}
	if code, _ := jsonReq(t, "POST", u+"/api/approvals/"+id+"/approve", tokA,
		map[string]string{"wrap": b64.EncodeToString(good[:100])}); code != http.StatusBadRequest {
		t.Fatalf("short wrap: want 400, got %d", code)
	}
	// A third device can't decline mid-approval; the approver can.
	if code, _ := jsonReq(t, "DELETE", u+"/api/approvals/"+id, tokC, nil); code != http.StatusConflict {
		t.Fatalf("bystander decline: want 409, got %d", code)
	}
	if code, _ := jsonReq(t, "DELETE", u+"/api/approvals/"+id, tokA, nil); code != http.StatusNoContent {
		t.Fatalf("approver decline: want 204, got %d", code)
	}
	if _, v := jsonReq(t, "GET", u+"/api/approvals/"+id, tokN, nil); v["state"] != stDeclined {
		t.Fatalf("new device should see declined: %v", v)
	}
	if code, _ := jsonReq(t, "POST", u+"/api/approvals/"+id+"/approve", tokA,
		map[string]string{"wrap": b64.EncodeToString(good)}); code != http.StatusConflict {
		t.Fatalf("approve after decline: want 409, got %d", code)
	}
	// The new device withdrawing deletes outright.
	if code, _ := jsonReq(t, "DELETE", u+"/api/approvals/"+id, tokN, nil); code != http.StatusNoContent {
		t.Fatalf("withdraw: want 204, got %d", code)
	}
	if code, _ := jsonReq(t, "GET", u+"/api/approvals/"+id, tokN, nil); code != http.StatusNotFound {
		t.Fatalf("withdrawn request: want 404, got %d", code)
	}
}

func TestApprovalTTL(t *testing.T) {
	ts, s := newTestServer(t)
	_, tokN := seedUser(t, s)
	now := time.Now()
	s.approvals.now = func() time.Time { return now }
	id, _, _ := newRequest(t, ts.URL, tokN)
	now = now.Add(approvalTTL - time.Second)
	if code, _ := jsonReq(t, "GET", ts.URL+"/api/approvals/"+id, tokN, nil); code != 200 {
		t.Fatalf("inside the TTL: want 200, got %d", code)
	}
	now = now.Add(2 * time.Second)
	if code, _ := jsonReq(t, "GET", ts.URL+"/api/approvals/"+id, tokN, nil); code != http.StatusNotFound {
		t.Fatalf("past the TTL: want 404, got %d", code)
	}
}

func TestApprovalPerAccountCapAndShapes(t *testing.T) {
	ts, s := newTestServer(t)
	uid, tokN := seedUser(t, s)
	u := ts.URL
	for i := 0; i < approvalPerAccount; i++ {
		newRequest(t, u, secondDevice(t, s, uid)) // one each: a device's retry replaces its own
	}
	if code, _ := jsonReq(t, "POST", u+"/api/approvals", tokN,
		map[string]string{"commit": b64.EncodeToString(randB(32))}); code != http.StatusTooManyRequests {
		t.Fatalf("over the per-account cap: want 429, got %d", code)
	}

	ts2, s2 := newTestServer(t)
	uid2, tok2 := seedUser(t, s2)
	tokA := secondDevice(t, s2, uid2)
	for _, bad := range []string{"", "short", b64.EncodeToString(randB(31)), b64.EncodeToString(randB(33)), "!!!"} {
		if code, _ := jsonReq(t, "POST", ts2.URL+"/api/approvals", tok2, map[string]string{"commit": bad}); code != http.StatusBadRequest {
			t.Errorf("commit %q: want 400, got %d", bad, code)
		}
	}
	// Oversize bodies are refused before they're parsed.
	huge := `{"commit":"` + strings.Repeat("a", approvalBodyMax) + `"}`
	if r := do(t, "POST", ts2.URL+"/api/approvals", tok2, nil, []byte(huge)); r.StatusCode != http.StatusBadRequest {
		t.Fatalf("oversize body: want 400, got %d", r.StatusCode)
	}
	id, pubN, nonceN := newRequest(t, ts2.URL, tok2)
	offCurve := append([]byte{4}, bytes.Repeat([]byte{1}, 64)...)
	if code, _ := jsonReq(t, "POST", ts2.URL+"/api/approvals/"+id+"/contribute", tokA,
		map[string]string{"pub": b64.EncodeToString(offCurve), "nonce": b64.EncodeToString(randB(32))}); code != http.StatusBadRequest {
		t.Fatalf("off-curve key: want 400, got %d", code)
	}
	jsonReq(t, "POST", ts2.URL+"/api/approvals/"+id+"/contribute", tokA,
		map[string]string{"pub": b64.EncodeToString(p256Pub(t)), "nonce": b64.EncodeToString(randB(32))})
	if code, _ := jsonReq(t, "POST", ts2.URL+"/api/approvals/"+id+"/reveal", tok2,
		map[string]string{"pub": b64.EncodeToString(pubN), "nonce": b64.EncodeToString(nonceN), "label": b64.EncodeToString(randB(approvalLabelMax))}); code != http.StatusBadRequest {
		t.Fatalf("oversize label: want 400, got %d", code)
	}
	if code, _ := jsonReq(t, "POST", ts2.URL+"/api/approvals/"+id+"/reveal", tok2,
		map[string]string{"pub": b64.EncodeToString(pubN), "nonce": b64.EncodeToString(nonceN), "label": b64.EncodeToString(randB(10))}); code != http.StatusBadRequest {
		t.Fatalf("too-short label: want 400, got %d", code)
	}
}

// inboxIDs is what an approver sees, in order.
func inboxIDs(t *testing.T, url, tok string) []string {
	t.Helper()
	code, out := jsonReq(t, "GET", url+"/api/approvals", tok, nil)
	if code != 200 {
		t.Fatalf("inbox: %d", code)
	}
	ids := []string{}
	for _, x := range out["approvals"].([]any) {
		ids = append(ids, x.(map[string]any)["id"].(string))
	}
	return ids
}

func TestApprovalInboxIsNewestFirst(t *testing.T) {
	ts, s := newTestServer(t)
	uid, tokA := seedUser(t, s)
	// All in the same instant: the order comes from opening, not the clock.
	now := time.Now()
	s.approvals.now = func() time.Time { return now }
	want := []string{}
	for i := 0; i < approvalPerAccount; i++ {
		id, _, _ := newRequest(t, ts.URL, secondDevice(t, s, uid))
		want = append([]string{id}, want...)
	}
	for i := 0; i < 20; i++ { // a map's order would show within a few reads
		if got := inboxIDs(t, ts.URL, tokA); !slices.Equal(got, want) {
			t.Fatalf("inbox order: got %v, want %v", got, want)
		}
	}
}

func TestApprovalRetryReplacesThisDevicesRequest(t *testing.T) {
	ts, s := newTestServer(t)
	uid, tokN := seedUser(t, s)
	tokA, tokOther := secondDevice(t, s, uid), secondDevice(t, s, uid)
	other, _, _ := newRequest(t, ts.URL, tokOther)
	first, _, _ := newRequest(t, ts.URL, tokN)
	// The approver had already picked the first one up when the page reloaded.
	jsonReq(t, "POST", ts.URL+"/api/approvals/"+first+"/contribute", tokA,
		map[string]string{"pub": b64.EncodeToString(p256Pub(t)), "nonce": b64.EncodeToString(randB(32))})
	second, _, _ := newRequest(t, ts.URL, tokN)
	if code, _ := jsonReq(t, "GET", ts.URL+"/api/approvals/"+first, tokA, nil); code != http.StatusNotFound {
		t.Fatalf("replaced request: want 404 for its approver, got %d", code)
	}
	if got := inboxIDs(t, ts.URL, tokA); !slices.Equal(got, []string{second, other}) {
		t.Fatalf("inbox after a retry: got %v, want %v", got, []string{second, other})
	}
	// Retrying past the cap still works: only one of these is ever open.
	for i := 0; i < approvalPerAccount; i++ {
		s.approvals.limiter = newRateLimiter(5, 0.0001)
		newRequest(t, ts.URL, tokN)
	}
}

func TestApprovalCapIgnoresDeclinedAndAbandoned(t *testing.T) {
	ts, s := newTestServer(t)
	uid, tokA := seedUser(t, s)
	s.approvals.limiter = newRateLimiter(100, 1)
	now := time.Now()
	s.approvals.now = func() time.Time { return now }
	ask := func(tok string) int {
		code, _ := jsonReq(t, "POST", ts.URL+"/api/approvals", tok,
			map[string]string{"commit": b64.EncodeToString(randB(32))})
		return code
	}
	toks, ids := []string{}, []string{}
	for i := 0; i < approvalPerAccount; i++ {
		tok := secondDevice(t, s, uid)
		id, _, _ := newRequest(t, ts.URL, tok)
		toks, ids = append(toks, tok), append(ids, id)
	}
	if code := ask(secondDevice(t, s, uid)); code != http.StatusTooManyRequests {
		t.Fatalf("all in play: want 429, got %d", code)
	}
	// A declined one frees its place.
	jsonReq(t, "DELETE", ts.URL+"/api/approvals/"+ids[0], tokA, nil)
	if code := ask(secondDevice(t, s, uid)); code != http.StatusCreated {
		t.Fatalf("after a decline: want 201, got %d", code)
	}
	// Two keep asking and one goes quiet, which frees that place too.
	now = now.Add(approvalQuiet)
	for i := 1; i < approvalPerAccount; i++ {
		jsonReq(t, "GET", ts.URL+"/api/approvals/"+ids[i], toks[i], nil)
	}
	if code := ask(secondDevice(t, s, uid)); code != http.StatusCreated {
		t.Fatalf("after one went quiet: want 201, got %d", code)
	}
	if code := ask(secondDevice(t, s, uid)); code != http.StatusTooManyRequests {
		t.Fatalf("three in play again: want 429, got %d", code)
	}
	// Quiet isn't gone: a phone's browser is frozen while its owner allows it
	// from the app, so the approver still sees it.
	now = now.Add(approvalQuiet)
	if got := inboxIDs(t, ts.URL, tokA); !slices.Contains(got, ids[1]) {
		t.Fatalf("a quiet request left the inbox: %v", got)
	}
}

func TestApprovalCreateIsRateLimited(t *testing.T) {
	ts, s := newTestServer(t)
	_, tok := seedUser(t, s)
	s.approvals.limiter = newRateLimiter(2, 0.0001) // two opens, then this account's bucket is dry
	for i := 0; i < 2; i++ {
		id, _, _ := newRequest(t, ts.URL, tok)
		jsonReq(t, "DELETE", ts.URL+"/api/approvals/"+id, tok, nil)
	}
	if code, _ := jsonReq(t, "POST", ts.URL+"/api/approvals", tok,
		map[string]string{"commit": b64.EncodeToString(randB(32))}); code != http.StatusTooManyRequests {
		t.Fatalf("third open: want 429, got %d", code)
	}
	// Per ACCOUNT: another account on the same address still opens fine.
	_, other := seedUser(t, s)
	newRequest(t, ts.URL, other)
	// Polls ride outside every limiter.
	for i := 0; i < 20; i++ {
		if code, _ := jsonReq(t, "GET", ts.URL+"/api/approvals", tok, nil); code != 200 {
			t.Fatalf("poll %d: %d", i, code)
		}
	}
}

func TestApprovalRevokedTokenWritesFailAtOnce(t *testing.T) {
	ts, s := newTestServer(t)
	uid, tokN := seedUser(t, s)
	tokA := secondDevice(t, s, uid)
	id, _, _ := newRequest(t, ts.URL, tokN)
	jsonReq(t, "GET", ts.URL+"/api/approvals", tokA, nil) // warm the poll cache
	devID := s.store.linkTokenID(hashToken(tokA))
	if ok, err := s.store.deleteDevice(uid, devID); !ok || err != nil {
		t.Fatalf("revoke: %v %v", ok, err)
	}
	if code, _ := jsonReq(t, "POST", ts.URL+"/api/approvals/"+id+"/contribute", tokA,
		map[string]string{"pub": b64.EncodeToString(p256Pub(t)), "nonce": b64.EncodeToString(randB(32))}); code != http.StatusUnauthorized {
		t.Fatalf("revoked token write: want 401, got %d", code)
	}
}

// The relay's commitment check must agree byte-for-byte with the clients'
// (approvals.js / the native follow-up) — the shared vector pins it.
func TestApprovalCommitMatchesSharedVector(t *testing.T) {
	raw, err := os.ReadFile("test/approve.vectors.json")
	if err != nil {
		t.Fatal(err)
	}
	var v struct {
		Fixture struct{ PubN, NonceN, Commit string } `json:"fixture"`
	}
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	pub, _ := b64.DecodeString(v.Fixture.PubN)
	nonce, _ := b64.DecodeString(v.Fixture.NonceN)
	if got := b64.EncodeToString(approvalCommit(pub, nonce)); got != v.Fixture.Commit {
		t.Fatalf("commit: got %s, vector says %s", got, v.Fixture.Commit)
	}
	if !validP256(v.Fixture.PubN) {
		t.Fatal("vector pubN should be a valid P-256 point")
	}
}
