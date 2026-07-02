package main

import "testing"

// A person's display name is stored only as an opaque blob (encrypted client-side
// under the instance key); the plaintext label column is empty. Bots keep their
// admin-authored plaintext name and are never overwritten by the blob path.
func TestUserLabelsEncryptedAtRest(t *testing.T) {
	db := newTestDB(t)

	// A person: nameless in plaintext, name lives in label_blob.
	alice, _ := db.createUser("")
	db.setUserPublicKey(alice, "pub-alice")
	if err := db.setUserLabelBlob(alice, "ENC(alice)"); err != nil {
		t.Fatalf("setUserLabelBlob: %v", err)
	}
	var label, blob string
	if err := db.sql.QueryRow("SELECT label, COALESCE(label_blob, '') FROM users WHERE id = ?", alice).
		Scan(&label, &blob); err != nil {
		t.Fatalf("read user: %v", err)
	}
	if label != "" || blob != "ENC(alice)" {
		t.Fatalf("person row: label=%q blob=%q; want empty label + the blob", label, blob)
	}

	// The roster serves the blob, not a readable name.
	find := func(uid string) *RosterEntry {
		r, _ := db.roster()
		for i := range r {
			if r[i].UserID == uid {
				return &r[i]
			}
		}
		return nil
	}
	if e := find(alice); e == nil || e.Label != "" || e.LabelBlob != "ENC(alice)" {
		t.Fatalf("roster entry for person: %+v", e)
	}

	// A bot keeps its plaintext name and is NOT overwritten by the label-blob path
	// (setUserLabelBlob only touches non-agents), so an accidental/hostile call
	// can't blank a bot's name.
	bot, _ := db.createUser("Sunny")
	db.setUserPublicKey(bot, "pub-bot")
	if err := db.setUserAgent(bot); err != nil {
		t.Fatalf("setUserAgent: %v", err)
	}
	if err := db.setUserLabelBlob(bot, "ENC(hijack)"); err != nil {
		t.Fatalf("setUserLabelBlob(bot): %v", err)
	}
	if e := find(bot); e == nil || e.Label != "Sunny" || e.LabelBlob != "" {
		t.Fatalf("bot label should stay plaintext + untouched: %+v", e)
	}
}
