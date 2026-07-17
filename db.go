package main

// 🤖 One SQLite database per team — the same shape as Eleven's one-DB-per-space
// (see .claude/memory/sqlite-choice.md for why modernc.org/sqlite). Migrations
// are additive CREATE TABLE IF NOT EXISTS so new code over old data is safe.
//
// The encryption line (docs/jelly-on-eleven.md § What the server can see):
// every *content* column stores an opaque ECIES blob sealed to the team public
// key — subjects, bodies, contact names, comments, signatures, attachment
// bytes. What stays plaintext is operational structure the server needs to
// route, thread, and authorise: email addresses (contacts, account addresses),
// Message-IDs, timestamps, statuses, label names (the rules engine acts on
// them), rule definitions (evaluated at ingest), and member identities.

import (
	"database/sql"
	"fmt"
	"strings"
	"time"

	_ "modernc.org/sqlite"
)

func openDB(path string) (*sql.DB, error) {
	// _pragma via DSN so every pooled connection gets WAL + FK enforcement.
	dsn := fmt.Sprintf("file:%s?_pragma=journal_mode(WAL)&_pragma=busy_timeout(5000)&_pragma=foreign_keys(ON)", path)
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, err
	}
	// Single writer keeps WAL happy and avoids "database is locked" under
	// concurrent handlers — same choice as Eleven's db.go.
	db.SetMaxOpenConns(1)
	if err := migrate(db); err != nil {
		db.Close()
		return nil, err
	}
	return db, nil
}

func migrate(db *sql.DB) error {
	stmts := []string{
		// team-level settings: name, team_pub, inbound webhook token hash,
		// change counter for client polling.
		`CREATE TABLE IF NOT EXISTS config (
			key TEXT PRIMARY KEY,
			value TEXT NOT NULL
		)`,
		`CREATE TABLE IF NOT EXISTS members (
			id INTEGER PRIMARY KEY,
			name TEXT NOT NULL,
			email TEXT NOT NULL UNIQUE COLLATE NOCASE,
			role TEXT NOT NULL DEFAULT 'member', -- member | admin | owner
			token_hash TEXT NOT NULL UNIQUE,
			signature_sealed TEXT NOT NULL DEFAULT '',
			active INTEGER NOT NULL DEFAULT 1,
			created_at INTEGER NOT NULL
		)`,
		// Invite links for membership management: the server stores only the
		// hash; the secret (plus the team private key) rides the link fragment.
		`CREATE TABLE IF NOT EXISTS invites (
			id INTEGER PRIMARY KEY,
			token_hash TEXT NOT NULL UNIQUE,
			email TEXT NOT NULL DEFAULT '',
			role TEXT NOT NULL DEFAULT 'member',
			created_by INTEGER REFERENCES members(id),
			created_at INTEGER NOT NULL,
			claimed_at INTEGER
		)`,
		// The outward-facing From identities (sales@, support@ …).
		`CREATE TABLE IF NOT EXISTS account_addresses (
			id INTEGER PRIMARY KEY,
			email TEXT NOT NULL UNIQUE COLLATE NOCASE,
			name TEXT NOT NULL DEFAULT ''
		)`,
		`CREATE TABLE IF NOT EXISTS mailboxes (
			id INTEGER PRIMARY KEY,
			name TEXT NOT NULL,
			slug TEXT NOT NULL UNIQUE,
			is_default INTEGER NOT NULL DEFAULT 0
		)`,
		`CREATE TABLE IF NOT EXISTS mailbox_memberships (
			mailbox_id INTEGER NOT NULL REFERENCES mailboxes(id) ON DELETE CASCADE,
			member_id INTEGER NOT NULL REFERENCES members(id) ON DELETE CASCADE,
			PRIMARY KEY (mailbox_id, member_id)
		)`,
		// Contact email addresses are the one piece of correspondent identity
		// the server keeps readable: ingest must find-or-create by sender
		// address. Names are sealed.
		`CREATE TABLE IF NOT EXISTS contacts (
			id INTEGER PRIMARY KEY,
			email TEXT NOT NULL UNIQUE COLLATE NOCASE,
			name_sealed TEXT NOT NULL DEFAULT '',
			last_message_at INTEGER,
			created_at INTEGER NOT NULL
		)`,
		`CREATE TABLE IF NOT EXISTS labels (
			id INTEGER PRIMARY KEY,
			name TEXT NOT NULL,
			color TEXT NOT NULL DEFAULT 'gray',
			deleted INTEGER NOT NULL DEFAULT 0
		)`,
		`CREATE TABLE IF NOT EXISTS conversations (
			id INTEGER PRIMARY KEY,
			subject_sealed TEXT NOT NULL DEFAULT '',
			status TEXT NOT NULL DEFAULT 'open', -- open | archived | trash | spam
			status_changed_at INTEGER,
			preview_sealed TEXT NOT NULL DEFAULT '',
			last_message_at INTEGER,
			last_message_inbound INTEGER NOT NULL DEFAULT 0,
			messages_count INTEGER NOT NULL DEFAULT 0,
			created_at INTEGER NOT NULL
		)`,
		`CREATE TABLE IF NOT EXISTS conversation_mailboxes (
			conversation_id INTEGER NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
			mailbox_id INTEGER NOT NULL REFERENCES mailboxes(id) ON DELETE CASCADE,
			PRIMARY KEY (conversation_id, mailbox_id)
		)`,
		`CREATE TABLE IF NOT EXISTS conversation_labels (
			conversation_id INTEGER NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
			label_id INTEGER NOT NULL REFERENCES labels(id) ON DELETE CASCADE,
			PRIMARY KEY (conversation_id, label_id)
		)`,
		`CREATE TABLE IF NOT EXISTS assignments (
			conversation_id INTEGER NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
			member_id INTEGER NOT NULL REFERENCES members(id) ON DELETE CASCADE,
			created_at INTEGER NOT NULL,
			PRIMARY KEY (conversation_id, member_id)
		)`,
		// "Not mine" — Jelly's ignore: unassigned conversations a member has
		// ignored move from their Brand new section to Unassigned.
		`CREATE TABLE IF NOT EXISTS ignores (
			conversation_id INTEGER NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
			member_id INTEGER NOT NULL REFERENCES members(id) ON DELETE CASCADE,
			created_at INTEGER NOT NULL,
			PRIMARY KEY (conversation_id, member_id)
		)`,
		// message_id / previous_message_id are plaintext because they ARE the
		// threading machinery (In-Reply-To / References matching at ingest).
		// Everything human-readable is inside sealed.
		`CREATE TABLE IF NOT EXISTS messages (
			id INTEGER PRIMARY KEY,
			conversation_id INTEGER NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
			inbound INTEGER NOT NULL,
			message_id TEXT NOT NULL DEFAULT '',
			previous_message_id INTEGER REFERENCES messages(id),
			contact_id INTEGER REFERENCES contacts(id),
			member_id INTEGER REFERENCES members(id),
			sealed TEXT NOT NULL, -- {subject, from:{email,name}, to:[], cc:[], html, text, attachments:[{id,name,mime,size}]}
			sent_at INTEGER NOT NULL,
			created_at INTEGER NOT NULL
		)`,
		`CREATE INDEX IF NOT EXISTS idx_messages_message_id ON messages(message_id)`,
		`CREATE INDEX IF NOT EXISTS idx_messages_conversation ON messages(conversation_id, sent_at)`,
		// Internal team notes on a conversation. Sealed client-side before
		// upload — comment text never transits the server in plaintext.
		`CREATE TABLE IF NOT EXISTS comments (
			id INTEGER PRIMARY KEY,
			conversation_id INTEGER NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
			member_id INTEGER NOT NULL REFERENCES members(id),
			sealed TEXT NOT NULL, -- {body}
			created_at INTEGER NOT NULL
		)`,
		// The conversation activity trail (assigned, labeled, archived …).
		// Structural by design: actors and objects are ids, never content.
		`CREATE TABLE IF NOT EXISTS activities (
			id INTEGER PRIMARY KEY,
			conversation_id INTEGER NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
			kind TEXT NOT NULL,
			actor_member_id INTEGER REFERENCES members(id),
			object_id INTEGER,
			meta TEXT NOT NULL DEFAULT '{}',
			created_at INTEGER NOT NULL
		)`,
		`CREATE TABLE IF NOT EXISTS rules (
			id INTEGER PRIMARY KEY,
			description TEXT NOT NULL DEFAULT '',
			condition_operator TEXT NOT NULL DEFAULT 'all_conditions', -- all_conditions | any_conditions
			active INTEGER NOT NULL DEFAULT 1,
			action_add_label_id INTEGER REFERENCES labels(id),
			action_mailbox_id INTEGER REFERENCES mailboxes(id),
			replace_default_mailbox INTEGER NOT NULL DEFAULT 0,
			action_assign_member_id INTEGER REFERENCES members(id),
			action_archive INTEGER NOT NULL DEFAULT 0,
			action_mark_spam INTEGER NOT NULL DEFAULT 0,
			created_at INTEGER NOT NULL
		)`,
		`CREATE TABLE IF NOT EXISTS rule_conditions (
			id INTEGER PRIMARY KEY,
			rule_id INTEGER NOT NULL REFERENCES rules(id) ON DELETE CASCADE,
			criteria_type TEXT NOT NULL, -- from_address | to_address | cc_bcc_address | any_address | subject_contains | body_contains | anywhere_contains
			criteria_value TEXT NOT NULL DEFAULT '',
			match_mode TEXT NOT NULL DEFAULT 'contains' -- contains | regex
		)`,
		// Read state: unread iff last_seen_at <= conversations.last_message_at
		// (Jelly's acts_as_readable semantics).
		`CREATE TABLE IF NOT EXISTS reads (
			conversation_id INTEGER NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
			member_id INTEGER NOT NULL REFERENCES members(id) ON DELETE CASCADE,
			last_seen_at INTEGER NOT NULL,
			PRIMARY KEY (conversation_id, member_id)
		)`,
		// Attachment bytes, sealed to the team key. Metadata (filename, MIME
		// type, size) rides inside the owning message's sealed payload.
		`CREATE TABLE IF NOT EXISTS attachments (
			id INTEGER PRIMARY KEY,
			message_id INTEGER REFERENCES messages(id) ON DELETE CASCADE,
			sealed_bytes BLOB NOT NULL,
			created_at INTEGER NOT NULL
		)`,
		// One private draft per member per conversation, sealed IN THE BROWSER
		// before upload — like internal notes, draft text never transits the
		// server in plaintext. Cleared on send.
		`CREATE TABLE IF NOT EXISTS drafts (
			conversation_id INTEGER NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
			member_id INTEGER NOT NULL REFERENCES members(id) ON DELETE CASCADE,
			sealed TEXT NOT NULL,
			updated_at INTEGER NOT NULL,
			PRIMARY KEY (conversation_id, member_id)
		)`,
		// Member avatars, sealed in the browser like any content; and the
		// gravatar check cache (image NULL = known miss, so we don't re-ask
		// gravatar on every paint).
		`CREATE TABLE IF NOT EXISTS avatars (
			member_id INTEGER PRIMARY KEY REFERENCES members(id) ON DELETE CASCADE,
			sealed_bytes BLOB NOT NULL,
			updated_at INTEGER NOT NULL
		)`,
		`CREATE TABLE IF NOT EXISTS gravatar_cache (
			email TEXT PRIMARY KEY COLLATE NOCASE,
			image BLOB,
			checked_at INTEGER NOT NULL
		)`,
		// The change log the client polls: each mutation records its scope so
		// clients reload only what moved (a conversation id, or 'boot' for
		// roster/labels/mailboxes/settings shifts) instead of everything.
		`CREATE TABLE IF NOT EXISTS changes (
			seq INTEGER PRIMARY KEY AUTOINCREMENT,
			scope TEXT NOT NULL,           -- 'conv' | 'boot'
			conversation_id INTEGER,
			at INTEGER NOT NULL
		)`,
		// Support share grants (support.go): one conversation's messages,
		// re-sealed IN THE BROWSER to the vendor's support public key. Opaque
		// to this server like everything else; the expiry is duplicated inside
		// the sealed bundle so the server can't extend a grant.
		`CREATE TABLE IF NOT EXISTS support_shares (
			id INTEGER PRIMARY KEY,
			conversation_id INTEGER NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
			member_id INTEGER NOT NULL REFERENCES members(id),
			sealed TEXT NOT NULL,
			created_at INTEGER NOT NULL,
			expires_at INTEGER NOT NULL
		)`,
	}
	for _, s := range stmts {
		if _, err := db.Exec(s); err != nil {
			return fmt.Errorf("migrate: %w\n%s", err, s)
		}
	}
	// Additive column migrations, Eleven's pattern: run after the CREATE set
	// so new code deploys safely over an existing team database. A duplicate-
	// column error just means the column already landed — ignored.
	for _, a := range []string{
		`ALTER TABLE conversations ADD COLUMN snoozed_until INTEGER`,
		`ALTER TABLE contacts ADD COLUMN blocked INTEGER NOT NULL DEFAULT 0`,
		`ALTER TABLE contacts ADD COLUMN last_autoresponse_at INTEGER`,
		`ALTER TABLE rules ADD COLUMN forward_to TEXT NOT NULL DEFAULT ''`,
		`ALTER TABLE rules ADD COLUMN block_contact INTEGER NOT NULL DEFAULT 0`,
		`ALTER TABLE messages ADD COLUMN autoresponse INTEGER NOT NULL DEFAULT 0`,
		// Password sign-in: the member's {token, key} wrapped in their browser
		// under a password-derived key (crypto.js wrapWithPassword). Ciphertext
		// to the server — it never sees the password.
		`ALTER TABLE members ADD COLUMN password_wrapped TEXT NOT NULL DEFAULT ''`,
		// API tokens are member rows with kind='api': same auth path, same
		// member-grade access, hidden from rosters and assignment pickers.
		`ALTER TABLE members ADD COLUMN kind TEXT NOT NULL DEFAULT 'person'`,
	} {
		db.Exec(a)
	}
	return nil
}

// ---- config ---------------------------------------------------------------

func (s *Server) getConfig(key string) string {
	var v string
	s.db.QueryRow(`SELECT value FROM config WHERE key=?`, key).Scan(&v)
	return v
}

func (s *Server) setConfig(key, value string) error {
	_, err := s.db.Exec(`INSERT INTO config(key,value) VALUES(?,?)
		ON CONFLICT(key) DO UPDATE SET value=excluded.value`, key, value)
	return err
}

// bumpConv records that one conversation changed; bumpBoot that team-level
// structure (roster, labels, mailboxes, settings) did. Clients poll
// /api/updates?since= and reload only the scopes that moved. bump() is the
// legacy coarse form, kept for call sites where no better scope exists.
func (s *Server) bumpConv(convID int64) {
	s.db.Exec(`INSERT INTO changes(scope,conversation_id,at) VALUES('conv',?,?)`, convID, now())
	s.pruneChanges()
}

func (s *Server) bumpBoot() {
	s.db.Exec(`INSERT INTO changes(scope,at) VALUES('boot',?)`, now())
	s.pruneChanges()
}

func (s *Server) bump() { s.bumpBoot() }

func (s *Server) pruneChanges() {
	s.db.Exec(`DELETE FROM changes WHERE seq < (SELECT COALESCE(MAX(seq),0) FROM changes) - 500`)
}

// changeSeq is the newest change id — what /api/boot hands the client to poll
// from.
func (s *Server) changeSeq() int64 {
	var seq int64
	s.db.QueryRow(`SELECT COALESCE(MAX(seq),0) FROM changes`).Scan(&seq)
	return seq
}

func now() int64 { return time.Now().UnixMilli() }

// ---- members & auth --------------------------------------------------------

type Member struct {
	ID              int64  `json:"id"`
	Name            string `json:"name"`
	Email           string `json:"email"`
	Role            string `json:"role"`
	Kind            string `json:"kind"` // person | api
	Active          bool   `json:"active"`
	SignatureSealed string `json:"signature_sealed,omitempty"`
}

func (s *Server) memberByToken(tok string) (*Member, bool) {
	if tok == "" {
		return nil, false
	}
	m := &Member{}
	var active int
	err := s.db.QueryRow(`SELECT id,name,email,role,kind,active,signature_sealed FROM members WHERE token_hash=?`,
		hashToken(tok)).Scan(&m.ID, &m.Name, &m.Email, &m.Role, &m.Kind, &active, &m.SignatureSealed)
	if err != nil || active == 0 {
		return nil, false
	}
	m.Active = true
	return m, true
}

func (s *Server) createMember(name, email, role, token string, createdAt int64) (int64, error) {
	res, err := s.db.Exec(`INSERT INTO members(name,email,role,token_hash,created_at) VALUES(?,?,?,?,?)`,
		name, email, role, hashToken(token), createdAt)
	if err != nil {
		return 0, err
	}
	return res.LastInsertId()
}

func (s *Server) members() []Member {
	rows, err := s.db.Query(`SELECT id,name,email,role,kind,active,signature_sealed FROM members ORDER BY id`)
	if err != nil {
		return nil
	}
	defer rows.Close()
	var out []Member
	for rows.Next() {
		var m Member
		var active int
		rows.Scan(&m.ID, &m.Name, &m.Email, &m.Role, &m.Kind, &active, &m.SignatureSealed)
		m.Active = active == 1
		out = append(out, m)
	}
	return out
}

// ---- contacts ---------------------------------------------------------------

// findOrCreateContact resolves a correspondent by address, sealing the display
// name on first sight. Names never overwrite silently: first write wins (the
// server can't compare sealed names, so it can't tell "same" from "changed").
func (s *Server) findOrCreateContact(email, name string) (int64, error) {
	email = strings.ToLower(strings.TrimSpace(email))
	var id int64
	err := s.db.QueryRow(`SELECT id FROM contacts WHERE email=?`, email).Scan(&id)
	if err == nil {
		return id, nil
	}
	nameSealed := ""
	if name != "" {
		if sealed, err := sealJSON(s.teamPub(), map[string]string{"name": name}); err == nil {
			nameSealed = sealed
		}
	}
	res, err := s.db.Exec(`INSERT INTO contacts(email,name_sealed,created_at) VALUES(?,?,?)`,
		email, nameSealed, now())
	if err != nil {
		// Lost a race with a concurrent insert of the same address.
		if err2 := s.db.QueryRow(`SELECT id FROM contacts WHERE email=?`, email).Scan(&id); err2 == nil {
			return id, nil
		}
		return 0, err
	}
	return res.LastInsertId()
}

func (s *Server) teamPub() string { return s.getConfig("team_pub") }

// ---- misc lookups -----------------------------------------------------------

func (s *Server) defaultMailboxID() int64 {
	var id int64
	s.db.QueryRow(`SELECT id FROM mailboxes WHERE is_default=1 LIMIT 1`).Scan(&id)
	return id
}

func (s *Server) memberIDByEmail(email string) int64 {
	var id int64
	s.db.QueryRow(`SELECT id FROM members WHERE email=?`, email).Scan(&id)
	return id
}

func (s *Server) accountAddressID(email string) int64 {
	var id int64
	s.db.QueryRow(`SELECT id FROM account_addresses WHERE email=?`, email).Scan(&id)
	return id
}

// isTeamAddress reports whether an address belongs to the team itself (an
// account address or a member) — such recipients never become contacts.
func (s *Server) isTeamAddress(email string) bool {
	email = strings.ToLower(strings.TrimSpace(email))
	var n int
	s.db.QueryRow(`SELECT COUNT(*) FROM account_addresses WHERE email=?`, email).Scan(&n)
	if n > 0 {
		return true
	}
	s.db.QueryRow(`SELECT COUNT(*) FROM members WHERE email=?`, email).Scan(&n)
	return n > 0
}

func (s *Server) logActivity(convID int64, kind string, actor int64, objectID int64, meta string, at int64) {
	if meta == "" {
		meta = "{}"
	}
	var actorPtr, objPtr any
	if actor > 0 {
		actorPtr = actor
	}
	if objectID > 0 {
		objPtr = objectID
	}
	s.db.Exec(`INSERT INTO activities(conversation_id,kind,actor_member_id,object_id,meta,created_at)
		VALUES(?,?,?,?,?,?)`, convID, kind, actorPtr, objPtr, meta, at)
}
