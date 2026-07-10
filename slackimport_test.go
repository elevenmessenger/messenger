package main

// End-to-end test of the Slack migrator against the real router: a small
// export (people, a bot, a thread, a reaction, files in all three states)
// imports into a fresh space; the claim link then proves the whole point —
// the person who opens it owns their history.

import (
	"encoding/json"
	"net/http"
	"strings"
	"testing"
	"testing/fstest"
	"time"

	lclient "lchat/internal/client"
	"lchat/internal/e2ee"
	"lchat/internal/slackexport"
	"lchat/internal/slackimport"
)

func importFixture() fstest.MapFS {
	return fstest.MapFS{
		"users.json": {Data: []byte(`[
			{"id":"U1","name":"alice","profile":{"display_name":"Alice"}},
			{"id":"U2","name":"bob","profile":{"display_name":"Bob"}},
			{"id":"UBOT","name":"deploybot","is_bot":true,"profile":{"display_name":"DeployBot"}}
		]`)},
		"channels.json": {Data: []byte(`[
			{"id":"C1","name":"general","members":["U1","U2","UBOT"]}
		]`)},
		"general/2023-11-14.json": {Data: []byte(`[
			{"type":"message","user":"U1","text":"hello team","ts":"1700000000.100000",
			 "reactions":[{"name":"+1","users":["U2"]}],
			 "files":[{"id":"F1","name":"pic.png","mimetype":"image/png","size":9,"url_private":"https://files.slack.example/f1"},
			          {"id":"F2","name":"gone.png","mode":"tombstone"}]},
			{"type":"message","user":"U2","text":"replying to you","ts":"1700000060.200000","thread_ts":"1700000000.100000"},
			{"type":"message","subtype":"bot_message","bot_id":"B9","username":"GitHub","text":"build passed","ts":"1700000120.300000"},
			{"type":"message","subtype":"me_message","user":"U1","text":"waves","ts":"1700000180.400000"}
		]`)},
	}
}

func TestSlackImportEndToEnd(t *testing.T) {
	ts, srv := newTestServer(t)
	ex, err := slackexport.Parse(importFixture())
	if err != nil {
		t.Fatalf("parse: %v", err)
	}
	journal, err := slackimport.OpenJournal(t.TempDir()+"/journal.db", "admintok")
	if err != nil {
		t.Fatalf("journal: %v", err)
	}
	defer journal.Close()

	fetched := 0
	rep, err := slackimport.Run(slackimport.Options{
		Base: ts.URL, AdminToken: "admintok", Export: ex, Journal: journal,
		FetchFile: func(f slackexport.File) ([]byte, error) {
			fetched++
			return []byte("png-bytes"), nil
		},
		ClaimExpiry: 14 * 24 * time.Hour,
	})
	if err != nil {
		t.Fatalf("Run: %v", err)
	}

	// Alice, Bob, and the folded "Slack apps" identity (DeployBot never gets
	// a ghost of its own); only the two people get claim links.
	if rep.Ghosts != 3 || rep.Threads != 1 || rep.Messages != 4 || rep.Reactions != 1 {
		t.Fatalf("report: %+v", rep)
	}
	if rep.FilesUploaded != 1 || rep.FilesSkipped != 1 || fetched != 1 {
		t.Fatalf("files: %+v fetched=%d", rep, fetched)
	}
	if len(rep.ClaimLinks) != 2 || len(rep.Unclaimable) != 1 {
		t.Fatalf("links: %+v", rep)
	}

	// Every ghost published an encrypted display name.
	entries, _ := srv.db.roster()
	if len(entries) != 3 {
		t.Fatalf("roster: %d entries", len(entries))
	}
	for _, e := range entries {
		if e.LabelBlob == "" {
			t.Fatalf("unlabelled ghost %s", e.UserID)
		}
	}

	// Alice claims her link and owns her history.
	var aliceLink string
	for _, cl := range rep.ClaimLinks {
		if cl.Name == "Alice" {
			aliceLink = cl.Link
		}
	}
	parsed, err := lclient.ParseInviteLink(aliceLink)
	if err != nil || parsed.Name != "Alice" {
		t.Fatalf("claim link: %+v err=%v", parsed, err)
	}
	sess, res, err := lclient.Join(parsed.Base, parsed.T, parsed.Name)
	if err != nil || !res.AddDevice {
		t.Fatalf("claim: %+v err=%v", res, err)
	}
	alice := &lclient.Client{Base: ts.URL, Session: sess}
	threads, err := alice.Threads()
	if err != nil || len(threads) != 1 || threads[0].Name != "general" {
		t.Fatalf("threads: %+v err=%v", threads, err)
	}
	history, err := alice.History(threads[0].ID, 20)
	if err != nil || len(history) != 4 {
		t.Fatalf("history: %d err=%v", len(history), err)
	}
	if history[0].Name != "Alice" || !history[0].Mine || history[0].Ts != 1700000000100 {
		t.Fatalf("first message: %+v", history[0])
	}
	if history[1].Name != "Bob" || history[1].Mine {
		t.Fatalf("reply: %+v", history[1])
	}
	if history[2].Name != "GitHub" || history[3].Name != "Alice" || !history[3].Action {
		t.Fatalf("bot/me: %+v / %+v", history[2], history[3])
	}

	// Raw payload checks — decrypt with the thread key like any member device:
	// backdated created_at, the reply targeting the root, the reaction event,
	// attachments + placeholder note, and the provenance marker.
	tid := threads[0].ID
	var tl struct {
		Threads []struct {
			ID         string `json:"id"`
			Wrapped    string `json:"wrapped"`
			LastReadAt int64  `json:"last_read_at"`
		} `json:"threads"`
	}
	getJSONT(t, ts.URL+"/api/threads?token="+sess.Token, &tl)
	keyB64, err := e2ee.UnwrapThreadKey(tl.Threads[0].Wrapped, sess.UserPriv)
	if err != nil {
		t.Fatalf("unwrap: %v", err)
	}
	key, _ := e2ee.ImportKey(keyB64)
	var ml struct {
		Messages []struct {
			ID        int64  `json:"id"`
			CreatedAt int64  `json:"created_at"`
			Blob      string `json:"blob"`
		} `json:"messages"`
	}
	getJSONT(t, ts.URL+"/api/messages?token="+sess.Token+"&thread="+tid, &ml)
	if len(ml.Messages) != 5 { // 4 chat lines + 1 reaction event
		t.Fatalf("raw messages: %d", len(ml.Messages))
	}
	if ml.Messages[0].CreatedAt != 1700000000 {
		t.Fatalf("created_at not backdated: %d", ml.Messages[0].CreatedAt)
	}
	rootID := ml.Messages[0].ID
	sawReaction, sawReply := false, false
	for _, rm := range ml.Messages {
		var p map[string]any
		if e2ee.DecryptJSON(key, rm.Blob, &p) != nil {
			t.Fatalf("decrypt %d", rm.ID)
		}
		switch {
		case p["type"] == "reaction":
			sawReaction = true
			if p["emoji"] != "👍" || p["name"] != "Bob" || int64(p["targetSid"].(float64)) != rootID {
				t.Fatalf("reaction payload: %+v", p)
			}
		case p["replyTo"] != nil:
			sawReply = true
			rt := p["replyTo"].(map[string]any)
			if int64(rt["id"].(float64)) != rootID || rt["name"] != "Alice" || rt["snippet"] != "hello team" {
				t.Fatalf("replyTo: %+v", rt)
			}
		}
		if rm.ID == rootID {
			atts := p["attachments"].([]any)
			if len(atts) != 1 || atts[0].(map[string]any)["name"] != "pic.png" {
				t.Fatalf("attachments: %+v", p["attachments"])
			}
			if !strings.Contains(p["text"].(string), "[file no longer available: gone.png]") {
				t.Fatalf("tombstone note missing: %q", p["text"])
			}
			if p["imported"].(map[string]any)["source"] != "slack" {
				t.Fatalf("provenance marker missing: %+v", p)
			}
		}
	}
	if !sawReaction || !sawReply {
		t.Fatalf("reaction=%v reply=%v", sawReaction, sawReply)
	}

	// Read watermark sits at the import tail for the claimed account.
	if tl.Threads[0].LastReadAt < 1700000180 {
		t.Fatalf("read watermark: %d", tl.Threads[0].LastReadAt)
	}

	// A completed journal refuses to run again (the ghost sessions are dead).
	if _, err := slackimport.Run(slackimport.Options{
		Base: ts.URL, AdminToken: "admintok", Export: ex, Journal: journal,
		ClaimExpiry: time.Hour,
	}); err == nil || !strings.Contains(err.Error(), "already completed") {
		t.Fatalf("re-run of completed journal: %v", err)
	}

	// And a second import into the now lived-in space fails the preflight.
	j2, _ := slackimport.OpenJournal(t.TempDir()+"/j2.db", "admintok")
	defer j2.Close()
	if _, err := slackimport.Run(slackimport.Options{
		Base: ts.URL, AdminToken: "admintok", Export: ex, Journal: j2,
		ClaimExpiry: time.Hour,
	}); err == nil || !strings.Contains(err.Error(), "members") {
		t.Fatalf("preflight: %v", err)
	}
}

// A run that dies late (here: claim-link minting fails on a bad expiry)
// resumes from its journal without re-posting anything — the server can't
// dedupe re-encrypted blobs, so the journal is the only thing standing
// between a flaky import and 40k duplicates.
func TestSlackImportResume(t *testing.T) {
	ts, _ := newTestServer(t)
	ex, err := slackexport.Parse(importFixture())
	if err != nil {
		t.Fatalf("parse: %v", err)
	}
	journal, err := slackimport.OpenJournal(t.TempDir()+"/journal.db", "admintok")
	if err != nil {
		t.Fatalf("journal: %v", err)
	}
	defer journal.Close()

	opts := slackimport.Options{
		Base: ts.URL, AdminToken: "admintok", Export: ex, Journal: journal,
		ClaimExpiry: -time.Hour, // the server rejects a negative expires_in
	}
	if _, err := slackimport.Run(opts); err == nil || !strings.Contains(err.Error(), "claim link") {
		t.Fatalf("want claim-link failure, got %v", err)
	}

	opts.ClaimExpiry = time.Hour
	rep, err := slackimport.Run(opts)
	if err != nil {
		t.Fatalf("resume: %v", err)
	}
	// Everything content-shaped was already journaled: the resume mints links
	// and signs out, but posts nothing again.
	if rep.Messages != 0 || rep.Reactions != 0 || rep.Threads != 1 || rep.Ghosts != 3 {
		t.Fatalf("resume re-posted: %+v", rep)
	}
	if len(rep.ClaimLinks) != 2 {
		t.Fatalf("resume links: %+v", rep.ClaimLinks)
	}

	// The space holds exactly one copy of the history.
	parsed, _ := lclient.ParseInviteLink(rep.ClaimLinks[0].Link)
	sess, _, err := lclient.Join(parsed.Base, parsed.T, parsed.Name)
	if err != nil {
		t.Fatalf("claim after resume: %v", err)
	}
	var tl struct {
		Threads []struct {
			ID string `json:"id"`
		} `json:"threads"`
	}
	getJSONT(t, ts.URL+"/api/threads?token="+sess.Token, &tl)
	var ml struct {
		Messages []struct {
			ID int64 `json:"id"`
		} `json:"messages"`
	}
	getJSONT(t, ts.URL+"/api/messages?token="+sess.Token+"&thread="+tl.Threads[0].ID, &ml)
	if len(ml.Messages) != 5 { // 4 chat lines + 1 reaction, no duplicates
		t.Fatalf("after resume: %d raw messages", len(ml.Messages))
	}
}

func getJSONT(t *testing.T, url string, out any) {
	t.Helper()
	resp, err := http.Get(url)
	if err != nil {
		t.Fatalf("GET %s: %v", url, err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET %s: %d", url, resp.StatusCode)
	}
	if err := json.NewDecoder(resp.Body).Decode(out); err != nil {
		t.Fatalf("GET %s: %v", url, err)
	}
}
