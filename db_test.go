package main

import (
	"fmt"
	"testing"
	"time"
)

func newTestDB(t *testing.T) *DB {
	t.Helper()
	db, err := openDB(t.TempDir() + "/test.db")
	if err != nil {
		t.Fatalf("openDB: %v", err)
	}
	return db
}

func TestInviteLifecycle(t *testing.T) {
	db := newTestDB(t)

	inv, err := db.createInvite("Sophie")
	if err != nil || inv.Token == "" {
		t.Fatalf("createInvite: %v token=%q", err, inv.Token)
	}

	exists, revoked, err := db.inviteStatus(inv.Token)
	if err != nil || !exists || revoked {
		t.Fatalf("fresh invite: exists=%v revoked=%v err=%v", exists, revoked, err)
	}

	if label, _ := db.inviteLabel(inv.Token); label != "Sophie" {
		t.Fatalf("inviteLabel = %q, want Sophie", label)
	}

	if err := db.claimInvite(inv.Token); err != nil {
		t.Fatalf("claimInvite: %v", err)
	}

	if err := db.revokeInvite(inv.Token); err != nil {
		t.Fatalf("revokeInvite: %v", err)
	}
	if _, revoked, _ := db.inviteStatus(inv.Token); !revoked {
		t.Fatal("invite should be revoked")
	}

	if exists, _, _ := db.inviteStatus("does-not-exist"); exists {
		t.Fatal("unknown token should not exist")
	}
}

func TestAdminToken(t *testing.T) {
	db := newTestDB(t)
	if _, err := db.ensureAdminToken("s3cret"); err != nil {
		t.Fatalf("ensureAdminToken: %v", err)
	}
	if !db.checkAdmin("s3cret") {
		t.Fatal("correct token rejected")
	}
	if db.checkAdmin("wrong") || db.checkAdmin("") {
		t.Fatal("bad token accepted")
	}
}

func TestMessages(t *testing.T) {
	db := newTestDB(t)
	m1, err := db.insertMessage("t1", "blob1", "author-a")
	if err != nil || m1.ID == 0 {
		t.Fatalf("insertMessage: %v id=%d", err, m1.ID)
	}
	db.insertMessage("t1", "blob2", "author-a")

	all, err := db.messagesAfter("t1", 0, 100)
	if err != nil || len(all) != 2 {
		t.Fatalf("messagesAfter(0): %v len=%d", err, len(all))
	}
	after, _ := db.messagesAfter("t1", m1.ID, 100)
	if len(after) != 1 || after[0].Blob != "blob2" {
		t.Fatalf("messagesAfter(id): %+v", after)
	}
}

func TestDeleteMessage(t *testing.T) {
	db := newTestDB(t)
	m1, _ := db.insertMessage("t1", "blob1", "author-a")
	db.insertMessage("t1", "blob2", "author-b")

	// A non-author can't delete it.
	if ok, err := db.deleteMessage(m1.ID, "author-b"); err != nil || ok {
		t.Fatalf("non-author delete: ok=%v err=%v (want ok=false)", ok, err)
	}
	if all, _ := db.messagesAfter("t1", 0, 100); len(all) != 2 {
		t.Fatalf("message wrongly deleted by a non-author")
	}
	// The author can delete it; the other message survives.
	if ok, err := db.deleteMessage(m1.ID, "author-a"); err != nil || !ok {
		t.Fatalf("author delete: ok=%v err=%v (want ok=true)", ok, err)
	}
	all, _ := db.messagesAfter("t1", 0, 100)
	if len(all) != 1 || all[0].Blob != "blob2" {
		t.Fatalf("after delete: %+v (want only blob2)", all)
	}
}

func TestMessagesPagination(t *testing.T) {
	db := newTestDB(t)
	ids := make([]int64, 0, 5)
	for i := 0; i < 5; i++ {
		m, _ := db.insertMessage("t1", "b", "author-a")
		ids = append(ids, m.ID)
	}

	// after==0 returns the most recent `limit`, ascending.
	last2, _ := db.messagesAfter("t1", 0, 2)
	if len(last2) != 2 || last2[0].ID != ids[3] || last2[1].ID != ids[4] {
		t.Fatalf("messagesAfter(0,2): %+v", last2)
	}

	// before returns the `limit` messages just older than the cursor, ascending.
	before, _ := db.messagesBefore("t1", ids[3], 2)
	if len(before) != 2 || before[0].ID != ids[1] || before[1].ID != ids[2] {
		t.Fatalf("messagesBefore(ids[3],2): %+v", before)
	}

	// Fewer than `limit` near the start signals no more older messages.
	head, _ := db.messagesBefore("t1", ids[1], 5)
	if len(head) != 1 || head[0].ID != ids[0] {
		t.Fatalf("messagesBefore(ids[1],5): %+v", head)
	}
}

func TestEditMessage(t *testing.T) {
	db := newTestDB(t)
	m, err := db.insertMessage("t1", "orig", "author-a")
	if err != nil {
		t.Fatalf("insertMessage: %v", err)
	}

	// Wrong author can't edit, even within the window.
	if _, ok, err := db.editMessage(m.ID, "hacked", "author-b", time.Hour); err != nil || ok {
		t.Fatalf("edit by wrong author should fail: ok=%v err=%v", ok, err)
	}

	// Right author within the window succeeds and stamps edited_at.
	edited, ok, err := db.editMessage(m.ID, "fixed", "author-a", time.Hour)
	if err != nil || !ok || edited.Blob != "fixed" || edited.EditedAt == 0 {
		t.Fatalf("edit by author should succeed: ok=%v err=%v m=%+v", ok, err, edited)
	}
	got, _ := db.messagesAfter("t1", 0, 100)
	if len(got) != 1 || got[0].Blob != "fixed" || got[0].EditedAt == 0 {
		t.Fatalf("edit not persisted: %+v", got)
	}

	// Past the window the author is still refused. Backdate created_at so the
	// real window logic is exercised (a fresh insert is always "now").
	old, _ := db.insertMessage("t1", "old", "author-a")
	if _, err := db.sql.Exec(
		"UPDATE messages SET created_at = ? WHERE id = ?", time.Now().Add(-time.Hour).Unix(), old.ID,
	); err != nil {
		t.Fatalf("backdate: %v", err)
	}
	if _, ok, err := db.editMessage(old.ID, "toolate", "author-a", 15*time.Minute); err != nil || ok {
		t.Fatalf("edit past window should fail: ok=%v err=%v", ok, err)
	}
}

func TestPushSubscriptions(t *testing.T) {
	db := newTestDB(t)
	inv, _ := db.createInvite("x")

	db.addSubscription(PushSub{Endpoint: "https://e/1", Token: inv.Token, P256dh: "p", Auth: "a"})
	db.addSubscription(PushSub{Endpoint: "https://e/2", Token: inv.Token, P256dh: "p", Auth: "a"})
	if subs, _ := db.listSubscriptions(); len(subs) != 2 {
		t.Fatalf("expected 2 subs, got %d", len(subs))
	}

	// Same endpoint upserts, not duplicates.
	db.addSubscription(PushSub{Endpoint: "https://e/1", Token: inv.Token, P256dh: "p2", Auth: "a2"})
	if subs, _ := db.listSubscriptions(); len(subs) != 2 {
		t.Fatalf("upsert duplicated: %d", len(subs))
	}

	db.deleteSubscription("https://e/1")
	if subs, _ := db.listSubscriptions(); len(subs) != 1 {
		t.Fatalf("after delete: %d", len(subs))
	}
	db.deleteSubscriptionsForToken(inv.Token)
	if subs, _ := db.listSubscriptions(); len(subs) != 0 {
		t.Fatalf("after token delete: %d", len(subs))
	}
}

// A message must never push to any of the sender's own devices — not just the
// one it was sent from. Each device carries its own token now, so excluding by
// the exact sending token alone let the sender's *other* devices buzz for their
// own message (the reported regression).
func TestSelectRecipientsExcludesAllSenderDevices(t *testing.T) {
	db := newTestDB(t)
	s := &Server{db: db}

	mkDevice := func(id, user string) string {
		if err := db.createKeyInvite(id, user, "w", 0); err != nil {
			t.Fatalf("createKeyInvite %s: %v", id, err)
		}
		tok, ok, err := db.claimKeyInvite(id, "dev", "")
		if err != nil || !ok {
			t.Fatalf("claimKeyInvite %s: ok=%v err=%v", id, ok, err)
		}
		return tok
	}
	aliceLaptop := mkDevice("a1", "alice")
	alicePhone := mkDevice("a2", "alice")
	bobPhone := mkDevice("b1", "bob")
	bobLaptop := mkDevice("b2", "bob")

	for i, tok := range []string{aliceLaptop, alicePhone, bobPhone, bobLaptop} {
		db.addSubscription(PushSub{Endpoint: fmt.Sprintf("https://e/%d", i), Token: tok, P256dh: "p", Auth: "a"})
	}
	subs, _ := db.listSubscriptions()

	// Alice sends from her laptop → both of Bob's devices are notified; neither of
	// Alice's own devices is (per-user sender exclusion).
	got := s.selectRecipients(subs, aliceLaptop, true, nil)
	if len(got) != 2 {
		t.Fatalf("expected Bob's two devices, got %d: %+v", len(got), got)
	}
	for _, g := range got {
		if g.Token == aliceLaptop || g.Token == alicePhone {
			t.Fatalf("a sender device was included: %+v", got)
		}
	}

	// Bob starts reading on his laptop → NONE of Bob's devices get pushed, not just
	// the laptop (per-user active suppression — the reported requirement).
	s.markActive(bobLaptop)
	if got := s.selectRecipients(subs, aliceLaptop, true, nil); len(got) != 0 {
		t.Fatalf("all of an active user's devices should be skipped, got %d: %+v", len(got), got)
	}
}

func TestReactions(t *testing.T) {
	db := newTestDB(t)
	m, _ := db.insertMessage("t1", "blob", "author-a")

	// Two people add 👍; one adds ❤️.
	db.addReaction(m.ID, "tokA", "👍")
	db.addReaction(m.ID, "tokB", "👍")
	db.addReaction(m.ID, "tokA", "❤️")

	// Duplicate add is a no-op (composite PK).
	db.addReaction(m.ID, "tokA", "👍")

	counts, _ := db.reactionCounts(m.ID)
	got := map[string]int{}
	for _, c := range counts {
		got[c.Emoji] = c.Count
	}
	if got["👍"] != 2 || got["❤️"] != 1 {
		t.Fatalf("counts = %+v", got)
	}

	// "mine" is computed per-token.
	views, _ := db.reactionsForMessages([]int64{m.ID}, "tokB")
	for _, v := range views[m.ID] {
		if v.Emoji == "👍" && !v.Mine {
			t.Fatal("tokB should own 👍")
		}
		if v.Emoji == "❤️" && v.Mine {
			t.Fatal("tokB should NOT own ❤️")
		}
	}

	// Removing toggles it off.
	db.removeReaction(m.ID, "tokB", "👍")
	counts, _ = db.reactionCounts(m.ID)
	for _, c := range counts {
		if c.Emoji == "👍" && c.Count != 1 {
			t.Fatalf("after remove, 👍 count = %d", c.Count)
		}
	}
}

func TestGroupName(t *testing.T) {
	db := newTestDB(t)
	if got := db.getGroupName(); got != defaultGroupName {
		t.Fatalf("default group name = %q", got)
	}
	if err := db.setGroupName("Family Chat"); err != nil {
		t.Fatalf("setGroupName: %v", err)
	}
	if got := db.getGroupName(); got != "Family Chat" {
		t.Fatalf("group name = %q", got)
	}
}

func TestVAPIDPersists(t *testing.T) {
	db := newTestDB(t)
	pub, priv, err := db.ensureVAPID()
	if err != nil || pub == "" || priv == "" {
		t.Fatalf("ensureVAPID: %v pub=%q", err, pub)
	}
	pub2, priv2, _ := db.ensureVAPID()
	if pub != pub2 || priv != priv2 {
		t.Fatal("VAPID keys should persist across calls")
	}
}

func findUser(t *testing.T, users []User, id string) User {
	t.Helper()
	for _, u := range users {
		if u.ID == id {
			return u
		}
	}
	t.Fatalf("user %s not in list", id)
	return User{}
}

func TestUserStatus(t *testing.T) {
	db := newTestDB(t)

	uid, err := db.createUser("Tester")
	if err != nil {
		t.Fatalf("createUser: %v", err)
	}
	if err := db.createKeyInvite("inv1", uid, "wrapped", 0); err != nil {
		t.Fatalf("createKeyInvite: %v", err)
	}

	// Invited but not joined: no devices, no join time, link still outstanding.
	users, err := db.listUsers()
	if err != nil {
		t.Fatalf("listUsers: %v", err)
	}
	if u := findUser(t, users, uid); u.Devices != 0 || u.JoinedAt != nil || !u.Pending {
		t.Fatalf("invited: got devices=%d joinedAt=%v pending=%v", u.Devices, u.JoinedAt, u.Pending)
	}

	// Claim it: now joined on one device, no longer pending.
	if _, ok, err := db.claimKeyInvite("inv1", "phone", ""); err != nil || !ok {
		t.Fatalf("claim inv1: ok=%v err=%v", ok, err)
	}
	users, _ = db.listUsers()
	if u := findUser(t, users, uid); u.Devices != 1 || u.JoinedAt == nil || u.Pending {
		t.Fatalf("joined: got devices=%d joinedAt=%v pending=%v", u.Devices, u.JoinedAt, u.Pending)
	}

	// A second device link, claimed → two devices.
	if err := db.createKeyInvite("inv2", uid, "wrapped", 0); err != nil {
		t.Fatalf("createKeyInvite inv2: %v", err)
	}
	if _, ok, err := db.claimKeyInvite("inv2", "laptop", ""); err != nil || !ok {
		t.Fatalf("claim inv2: ok=%v err=%v", ok, err)
	}
	users, _ = db.listUsers()
	if u := findUser(t, users, uid); u.Devices != 2 || u.Pending {
		t.Fatalf("two devices: got devices=%d pending=%v", u.Devices, u.Pending)
	}
}

func TestClaimFillsEmptyLabel(t *testing.T) {
	db := newTestDB(t)

	// Admin invites create a label-less user; the joiner picks their screen name
	// at claim time, and it must land on the user row (it's what the roster shows).
	anon, err := db.createUser("")
	if err != nil {
		t.Fatalf("createUser: %v", err)
	}
	if err := db.createKeyInvite("inv-anon", anon, "", 0); err != nil {
		t.Fatalf("createKeyInvite: %v", err)
	}
	if _, ok, err := db.claimKeyInvite("inv-anon", "bob", ""); err != nil || !ok {
		t.Fatalf("claim: ok=%v err=%v", ok, err)
	}
	users, _ := db.listUsers()
	if u := findUser(t, users, anon); u.Label != "bob" {
		t.Fatalf("label after claim: got %q, want %q", u.Label, "bob")
	}

	// A user invite's label was chosen by the inviter — the claim must not clobber it.
	named, err := db.createUser("Grandma")
	if err != nil {
		t.Fatalf("createUser named: %v", err)
	}
	if err := db.createKeyInvite("inv-named", named, "", 0); err != nil {
		t.Fatalf("createKeyInvite named: %v", err)
	}
	if _, ok, err := db.claimKeyInvite("inv-named", "gran's phone", ""); err != nil || !ok {
		t.Fatalf("claim named: ok=%v err=%v", ok, err)
	}
	users, _ = db.listUsers()
	if u := findUser(t, users, named); u.Label != "Grandma" {
		t.Fatalf("label after named claim: got %q, want %q", u.Label, "Grandma")
	}
}

func TestThreadsAndRoster(t *testing.T) {
	db := newTestDB(t)

	// Three users join (register a public key) → they appear in the roster.
	ids := map[string]string{}
	for _, name := range []string{"Paul", "Wife", "Kid1"} {
		id, err := db.createUser(name)
		if err != nil {
			t.Fatalf("createUser %s: %v", name, err)
		}
		if err := db.setUserPublicKey(id, "pub-"+name); err != nil {
			t.Fatalf("setUserPublicKey: %v", err)
		}
		ids[name] = id
	}
	// A user with no public key is not yet in the roster.
	if _, err := db.createUser("Invited"); err != nil {
		t.Fatalf("createUser Invited: %v", err)
	}
	r, err := db.roster()
	if err != nil {
		t.Fatalf("roster: %v", err)
	}
	if len(r) != 3 {
		t.Fatalf("roster: want 3 joined users, got %d", len(r))
	}

	// A DM between Paul and Wife: each gets the key wrapped to them.
	dm, err := db.createThread("dm", "", []ThreadMemberKey{
		{UserID: ids["Paul"], Wrapped: "wrap-paul"},
		{UserID: ids["Wife"], Wrapped: "wrap-wife"},
	})
	if err != nil {
		t.Fatalf("createThread dm: %v", err)
	}
	if err := db.recordDMPair(ids["Paul"], ids["Wife"], dm); err != nil {
		t.Fatalf("recordDMPair: %v", err)
	}

	// Membership gate + per-member wrapped key.
	if !db.threadMember(dm, ids["Paul"]) || !db.threadMember(dm, ids["Wife"]) {
		t.Fatal("both DM members should pass the membership gate")
	}
	if db.threadMember(dm, ids["Kid1"]) {
		t.Fatal("a non-member must not pass the gate")
	}
	if w, ok, _ := db.wrappedKeyFor(dm, ids["Wife"]); !ok || w != "wrap-wife" {
		t.Fatalf("wrappedKeyFor: got %q ok=%v", w, ok)
	}

	// DM dedupe: the pair resolves back to the same thread, order-independent.
	if got, ok, _ := db.dmThreadFor(ids["Wife"], ids["Paul"]); !ok || got != dm {
		t.Fatalf("dmThreadFor: got %q ok=%v want %q", got, ok, dm)
	}

	// A group of all three, then add nobody new but verify listing.
	grp, err := db.createThread("group", "name-blob", []ThreadMemberKey{
		{UserID: ids["Paul"], Wrapped: "g-paul"},
		{UserID: ids["Wife"], Wrapped: "g-wife"},
		{UserID: ids["Kid1"], Wrapped: "g-kid1"},
	})
	if err != nil {
		t.Fatalf("createThread group: %v", err)
	}
	// Paul is in both threads; Kid1 only in the group.
	if ts, _ := db.threadsForUser(ids["Paul"]); len(ts) != 2 {
		t.Fatalf("Paul threads: want 2, got %d", len(ts))
	}
	if ts, _ := db.threadsForUser(ids["Kid1"]); len(ts) != 1 || ts[0].ID != grp {
		t.Fatalf("Kid1 threads: want [group], got %v", ts)
	}
	if m, _ := db.memberUserIDs(grp); len(m) != 3 {
		t.Fatalf("group members: want 3, got %d", len(m))
	}
}
