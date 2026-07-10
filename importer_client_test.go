package main

// End-to-end test of internal/client's importer surface — the ghost-member
// lifecycle `eleven import slack` drives, against the real router: mint a
// member per imported person, redeem it as the importer, bootstrap the
// instance key + publish names, create a channel thread, backfill dated
// messages, upload an attachment, then hand the account over via an
// add-device claim link and kill the importer's own session.

import (
	"net/http"
	"testing"
	"time"

	lclient "lchat/internal/client"
)

func TestImporterGhostLifecycle(t *testing.T) {
	ts, srv := newTestServer(t)

	// Mint "Alice" with the admin token — her user row exists at mint time —
	// and redeem the invite ourselves: the ghost is a live member the importer
	// holds.
	inv, err := lclient.MintMemberInvite(ts.URL, "admintok", "Alice")
	if err != nil {
		t.Fatalf("MintMemberInvite: %v", err)
	}
	sess, res, err := lclient.Join(ts.URL, inv.T, "Alice")
	if err != nil || res.AddDevice {
		t.Fatalf("Join ghost: res=%+v err=%v", res, err)
	}
	alice := &lclient.Client{Base: ts.URL, Session: sess}
	aliceUID, err := alice.Me()
	if err != nil || aliceUID != inv.UserID {
		t.Fatalf("ghost uid: %q vs minted %q (err=%v)", aliceUID, inv.UserID, err)
	}

	// Fresh space: nobody holds an instance key, so the first ghost bootstraps
	// it and can immediately publish a name the rest of the space can read.
	ikey, err := alice.EnsureInstanceKey()
	if err != nil {
		t.Fatalf("EnsureInstanceKey (bootstrap): %v", err)
	}
	if again, err := alice.EnsureInstanceKey(); err != nil || string(again) != string(ikey) {
		t.Fatalf("EnsureInstanceKey (unwrap): mismatch or err=%v", err)
	}
	if err := alice.PublishLabel(); err != nil {
		t.Fatalf("PublishLabel: %v", err)
	}

	// Second ghost; the first grants it the instance key (no browser, no nudge).
	inv2, err := lclient.MintMemberInvite(ts.URL, "admintok", "Bob")
	if err != nil {
		t.Fatalf("MintMemberInvite bob: %v", err)
	}
	sess2, _, err := lclient.Join(ts.URL, inv2.T, "Bob")
	if err != nil {
		t.Fatalf("Join bob: %v", err)
	}
	bob := &lclient.Client{Base: ts.URL, Session: sess2}
	bobUID, _ := bob.Me()
	if err := alice.GrantInstanceKey(ikey, []lclient.MemberPub{{UserID: bobUID, PublicKey: sess2.UserPub}}); err != nil {
		t.Fatalf("GrantInstanceKey: %v", err)
	}
	if bkey, err := bob.EnsureInstanceKey(); err != nil || string(bkey) != string(ikey) {
		t.Fatalf("bob's instance key: mismatch or err=%v", err)
	}
	if err := bob.PublishLabel(); err != nil {
		t.Fatalf("bob PublishLabel: %v", err)
	}
	entries, _ := srv.db.roster()
	for _, e := range entries {
		if e.LabelBlob == "" {
			t.Fatalf("roster entry %s has no published label", e.UserID)
		}
	}

	// A channel becomes a group thread keyed to every ghost.
	tid, err := alice.CreateGroupThread("general", []lclient.MemberPub{
		{UserID: aliceUID, PublicKey: sess.UserPub},
		{UserID: bobUID, PublicKey: sess2.UserPub},
	})
	if err != nil {
		t.Fatalf("CreateGroupThread: %v", err)
	}

	// Backfill, chronological, each message from its true author's session with
	// its original date; the returned ids are the reply/reaction mapping.
	past := time.Now().Unix() - 90*24*3600
	id1, err := alice.ImportMessage("admintok", tid,
		map[string]any{"name": "Alice", "text": "hello from Slack", "ts": past * 1000, "uid": aliceUID}, past)
	if err != nil {
		t.Fatalf("ImportMessage alice: %v", err)
	}
	id2, err := bob.ImportMessage("admintok", tid,
		map[string]any{"name": "Bob", "text": "hi!", "ts": (past + 60) * 1000, "uid": bobUID}, past+60)
	if err != nil {
		t.Fatalf("ImportMessage bob: %v", err)
	}
	if id2 <= id1 {
		t.Fatalf("import ids not ascending: %d then %d", id1, id2)
	}
	history, err := bob.History(tid, 10)
	if err != nil || len(history) != 2 {
		t.Fatalf("history: %d messages, err=%v", len(history), err)
	}
	if history[0].Name != "Alice" || history[0].Ts != past*1000 || history[0].Mine {
		t.Fatalf("backfilled message 1: %+v", history[0])
	}
	if history[1].Name != "Bob" || !history[1].Mine {
		t.Fatalf("backfilled message 2: %+v", history[1])
	}

	// Attachments ride as thread-key-encrypted blobs; the id goes inside the
	// (encrypted) payload, so the server never learns names or types.
	blobID, err := alice.Upload(tid, []byte("attachment bytes"))
	if err != nil || blobID == "" {
		t.Fatalf("Upload: id=%q err=%v", blobID, err)
	}
	if r, _ := http.Get(ts.URL + "/api/blob/" + blobID + "?token=" + sess.Token); r.StatusCode != http.StatusOK {
		t.Fatalf("blob fetch: want 200, got %d", r.StatusCode)
	}

	// The importer leaves each ghost's watermark at the import tail — a claimed
	// account shouldn't open onto months of "unread".
	if err := alice.SetThreadRead(tid, past+61); err != nil {
		t.Fatalf("SetThreadRead: %v", err)
	}

	// Handover: mint Alice's claim link (expiring — an unclaimed link must not
	// stay a live credential forever), claim it as the real person, and verify
	// the identity carried over: same keypair, same uid, her history is Mine.
	link, err := alice.MintAddDeviceLink(3600)
	if err != nil {
		t.Fatalf("MintAddDeviceLink: %v", err)
	}
	parsed, err := lclient.ParseInviteLink(link)
	if err != nil || parsed.Name != "Alice" {
		t.Fatalf("claim link parse: %+v err=%v", parsed, err)
	}
	realSess, realRes, err := lclient.Join(parsed.Base, parsed.T, parsed.Name)
	if err != nil || !realRes.AddDevice {
		t.Fatalf("claim: res=%+v err=%v", realRes, err)
	}
	if realSess.UserPub != sess.UserPub {
		t.Fatalf("claimed identity has a different keypair")
	}
	realAlice := &lclient.Client{Base: ts.URL, Session: realSess}
	if uid, err := realAlice.Me(); err != nil || uid != aliceUID {
		t.Fatalf("claimed uid: %q err=%v", uid, err)
	}
	realHistory, err := realAlice.History(tid, 10)
	if err != nil || len(realHistory) != 2 || !realHistory[0].Mine {
		t.Fatalf("claimed history: %+v err=%v", realHistory, err)
	}
	// The link was single-use: a second claim is refused.
	if _, _, err := lclient.Join(parsed.Base, parsed.T, parsed.Name); err == nil {
		t.Fatalf("second claim of a device link should fail")
	}

	// The importer signs the ghost session out; its token dies, the claimed one
	// lives on.
	if err := alice.Signout(); err != nil {
		t.Fatalf("Signout: %v", err)
	}
	if _, err := alice.Threads(); err == nil {
		t.Fatalf("ghost session should be dead after signout")
	}
	if _, err := realAlice.Threads(); err != nil {
		t.Fatalf("claimed session broken after ghost signout: %v", err)
	}
}
