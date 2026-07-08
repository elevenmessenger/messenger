package main

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"lchat/internal/bot"
	"lchat/internal/e2ee"
)

// TestServiceOpEndToEnd drives the interactive write flow of
// docs/integrations.md against the real router: Owner asks Eleven to register
// a domain → the (scripted) brain proposes a service_op chip whose label is
// the manifest's rendered confirm line → the member's "tap" seals a one-shot
// WRITE grant to Eleven's key and posts the connect.op → the sidecar's pinned
// executor runs the op against the (fake) registrar → the connect.result
// lands back in the DM. Then the negative: the same op under a READ grant is
// refused without the registrar ever seeing a second request.
func TestServiceOpEndToEnd(t *testing.T) {
	// The fake registrar records every request the executor makes.
	type regReq struct {
		method, path, auth, body string
	}
	var regMu sync.Mutex
	var regReqs []regReq
	fake := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		regMu.Lock()
		regReqs = append(regReqs, regReq{r.Method, r.URL.Path, r.Header.Get("Authorization"), string(raw)})
		regMu.Unlock()
		w.WriteHeader(http.StatusCreated)
		w.Write([]byte(`{"data":{"id":1,"name":"blip.com"}}`))
	}))
	defer fake.Close()
	t.Setenv("LCHAT_INTEGRATIONS_BASE_DNSIMPLE", fake.URL)

	claude := newScriptedAnthropic(t,
		map[string]any{"content": []map[string]any{
			{"type": "text", "text": "Here's the button — it costs real money, so it's your tap."},
			{"type": "tool_use", "id": "tu_1", "name": "service_op", "input": map[string]any{
				"service": "dnsimple", "op": "domain.register",
				"args": map[string]any{"account": "123", "domain": "blip.com", "registrant_id": "77"},
			}},
		}, "stop_reason": "tool_use"},
	)
	t.Setenv("ANTHROPIC_BASE_URL", claude.srv.URL)

	ts, s := newTestServer(t)
	owner := provisionNamed(t, ts.URL, "Owner", false)
	eleven := provisionNamed(t, ts.URL, "Eleven", true)

	// A Supervisor with an AI key arms Factory on Eleven — the full-powers
	// signal that puts service_op in the reply tools (as in TestBuilderPreview).
	dir := t.TempDir()
	if err := eleven.Save(filepath.Join(dir, "eleven.session.json")); err != nil {
		t.Fatal(err)
	}
	var mu sync.Mutex
	ready := map[string]int{}
	sv := &bot.Supervisor{Base: ts.URL, Dir: dir, AIKey: "test-key", Logf: t.Logf,
		Ready: func(name string) { mu.Lock(); ready[name]++; mu.Unlock() }}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go sv.Run(ctx)
	waitFor(t, "eleven ready", func() bool { mu.Lock(); defer mu.Unlock(); return ready["Eleven"] > 0 })

	dmID, dmKey := createThreadKind(t, ts.URL, s, "dm", owner, eleven)
	postAs(t, ts.URL, owner, dmID, dmKey, "@Eleven register blip.com on dnsimple, account 123, registrant 77")

	// The reply carries the write chip, its label the manifest's confirm line.
	var chip map[string]any
	waitFor(t, "service_op chip", func() bool {
		for _, r := range botReplies(t, s, dmID, dmKey, "Eleven") {
			for _, a := range r.Actions {
				if a["type"] == "service_op" {
					chip = a
					return true
				}
			}
		}
		return false
	})
	if chip["access"] != "write" || chip["service"] != "dnsimple" || chip["op"] != "domain.register" {
		t.Fatalf("bad chip: %+v", chip)
	}
	label, _ := chip["label"].(string)
	if !strings.Contains(label, "Register blip.com") || !strings.Contains(label, "real money") {
		t.Fatalf("chip label must be the rendered confirm line: %q", label)
	}

	// The tap, exactly as the web runner will do it: seal a short-lived grant
	// to Eleven's public key and post the connect.op into the DM.
	seal := func(access string) string {
		sealed, err := e2ee.SealForPub(eleven.UserPub, map[string]any{
			"service": "dnsimple", "token": "pat-abc",
			"exp": time.Now().UnixMilli() + 120000, "access": access,
		})
		if err != nil {
			t.Fatal(err)
		}
		return sealed
	}
	args := map[string]any{"account": "123", "domain": "blip.com", "registrant_id": "77"}
	postTypedAs(t, ts.URL, owner, dmID, dmKey, map[string]any{
		"type": "connect.op", "service": "dnsimple", "op": "domain.register",
		"args": args, "grant": seal("write"), "rid": "r1",
	})

	// results maps rid → the decrypted connect.result payload in the DM.
	results := func() map[string]map[string]any {
		out := map[string]map[string]any{}
		msgs, _ := s.db.messagesAfter(dmID, 0, 200)
		for _, m := range msgs {
			var p map[string]any
			if e2ee.DecryptJSON(dmKey, m.Blob, &p) == nil && p["type"] == "connect.result" {
				if rid, _ := p["rid"].(string); rid != "" {
					out[rid] = p
				}
			}
		}
		return out
	}
	waitFor(t, "connect.result r1", func() bool { return results()["r1"] != nil })
	r1 := results()["r1"]
	if data, _ := r1["data"].(string); data == "" || !strings.Contains(data, "blip.com") {
		t.Fatalf("connect.result must carry the registrar's data: %+v", r1)
	}

	regMu.Lock()
	got := append([]regReq{}, regReqs...)
	regMu.Unlock()
	if len(got) != 1 {
		t.Fatalf("registrar got %d requests, want 1: %+v", len(got), got)
	}
	if got[0].method != "POST" || got[0].path != "/v2/123/registrar/domains/blip.com/registrations" {
		t.Fatalf("bad registrar request: %+v", got[0])
	}
	if got[0].auth != "Bearer pat-abc" {
		t.Fatalf("bad Authorization: %q", got[0].auth)
	}
	if strings.TrimSpace(got[0].body) != `{"registrant_id":"77"}` {
		t.Fatalf("bad body: %q", got[0].body)
	}

	// The negative: a READ grant cannot run the write op, and the refusal
	// never touches the registrar.
	postTypedAs(t, ts.URL, owner, dmID, dmKey, map[string]any{
		"type": "connect.op", "service": "dnsimple", "op": "domain.register",
		"args": args, "grant": seal("read"), "rid": "r2",
	})
	waitFor(t, "connect.result r2", func() bool { return results()["r2"] != nil })
	if errMsg, _ := results()["r2"]["error"].(string); !strings.Contains(errMsg, "read-only") {
		t.Fatalf("read grant on a write op must be refused: %+v", results()["r2"])
	}
	regMu.Lock()
	n := len(regReqs)
	regMu.Unlock()
	if n != 1 {
		t.Fatalf("registrar saw %d requests after the read-grant refusal, want 1", n)
	}
}
