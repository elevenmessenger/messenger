package messenger

import (
	"database/sql"
	"encoding/json"
	"io"
	"net/http"
	"time"

	"lchat/internal/httpjson"
)

// 🤖 The admin's list of people, and the one answer to "has this person
// joined?".
//
// Joining leaves two marks: a device token and, a moment later, a public key.
// The token goes when they sign out; the key stays for as long as they're a
// member. So counting tokens alone mistakes a member who signed out everywhere
// for an invite nobody used, and cancelling that "invite" deletes the member
// and every message they wrote.
//
// A token on its own can also be a join that was cut short: the browser never
// got the answer, or was closed before it sent the key. That isn't joining, so
// another link may start it again (inviteuse.go).

type User struct {
	ID        string `json:"id"`
	Label     string `json:"label"`
	CreatedAt int64  `json:"created_at"`
	// Devices is how many devices they use (inUseSQL, owntoken.go). 0 is not
	// "never joined": someone can sign out everywhere and still be a member.
	Devices int `json:"devices"`
	// Joined is whether they ever came in. Ask this, never Devices.
	Joined bool `json:"joined"`
	// JoinedAt is when they first came in (nil until they do). Not their oldest
	// device: signing out and in again leaves only a new one. Members from
	// before joins were journalled get the day they were added.
	JoinedAt *int64 `json:"joined_at,omitempty"`
	// Pending is true while an unused, unexpired invite link is still out there.
	Pending bool `json:"pending"`
	// PendingDM is true when that pending invite drops them into a DM (a member's
	// in-app invite), vs a bare admin invite. Still true of one that was used by a
	// join that was cut short. The admin doesn't re-send DM invites —
	// the inviting member does, in-app.
	PendingDM bool `json:"pending_dm"`
	// IsAgent marks a bot, so the console can badge it and offer "Edit bot".
	IsAgent bool `json:"is_agent,omitempty"`
	// Kind is "ai" or "bot" for agents (drives the admin AI/BOT badge); "" for people.
	Kind string `json:"kind,omitempty"`
	// Role is 'admin' | 'moderator' | 'member' (authorisation only, no keys).
	Role string `json:"role"`

	// 🤖 The rest is for Admin's People page, which lists the whole space. The
	// member list the chats use (connections) only has people you share a chat
	// with. LabelBlob and Avatar are sealed under the instance key, as they are
	// there: an admin's own browser opens them, and the server can't.
	LabelBlob string `json:"label_blob,omitempty"`
	Avatar    string `json:"avatar,omitempty"`
	PublicKey string `json:"public_key,omitempty"` // to start a chat with them
	// InvitedBy is a member's id, JoinedVia the label of the join link they used.
	InvitedBy string `json:"invited_by,omitempty"`
	JoinedVia string `json:"joined_via,omitempty"`
	// JoinsAsAdmin is true of an invite nobody has used that makes them an admin.
	JoinsAsAdmin bool `json:"joins_as_admin,omitempty"`
	// NamedIn counts every report about them, open or closed.
	NamedIn int `json:"named_in,omitempty"`
}

// joinTime is how long a browser gets to register its key after claiming a
// link. The two calls run back to back, so past this the join was cut short.
const joinTime = 2 * time.Minute

func joiningSince() int64 { return time.Now().Add(-joinTime).Unix() }

// inSQL is true for someone, users u, who has ever come in: they have a key, or
// a token that has connected, is in a saved list, or was made since ?
// (joiningSince). One who has written anything is in, whatever else is missing:
// taking them for an unused invite would delete it. idx_messages_author keeps
// that quick, as it's asked of everyone who hasn't joined.
const inSQL = `(COALESCE(u.public_key, '') <> ''
	OR EXISTS (SELECT 1 FROM device_tokens d WHERE d.user_id = u.id
		AND (d.last_seen > 0 OR d.saved = 1 OR d.created_at > ?))
	OR EXISTS (SELECT 1 FROM messages m WHERE m.author_hash = u.id))`

const joinedSQL = "SELECT " + inSQL + " FROM users u WHERE u.id = ?"

func hasJoinedTx(tx *sql.Tx, userID string) (bool, error) {
	var joined bool
	err := tx.QueryRow(joinedSQL, joiningSince(), userID).Scan(&joined)
	if err == sql.ErrNoRows {
		return false, nil
	}
	return joined, err
}

// hasJoined answers true when the read fails: every caller is about to do
// something that must not happen to a member.
func (db *DB) hasJoined(userID string) bool {
	var joined bool
	err := db.sql.QueryRow(joinedSQL, joiningSince(), userID).Scan(&joined)
	if err == sql.ErrNoRows {
		return false
	}
	return err != nil || joined
}

// journalJoinsIndex finds when someone came in without reading the whole
// journal, which has a row for every message.
const journalJoinsIndex = `
CREATE INDEX IF NOT EXISTS idx_journal_joins ON event_journal(thread_id, ts) WHERE kind = 'join';`

func (db *DB) listUsers() ([]User, error) {
	now := time.Now()
	rows, err := db.sql.Query(`
		SELECT u.id, u.label, u.created_at, COALESCE(u.is_agent, 0), COALESCE(u.role, 'member'),
		  (SELECT COUNT(*) FROM device_tokens d WHERE d.user_id = u.id AND `+inUseSQL+`),
		  `+inSQL+`,
		  (SELECT MIN(j.ts) FROM event_journal j WHERE j.kind = 'join' AND j.thread_id = u.id),
		  (SELECT COUNT(*) FROM key_invites k WHERE k.user_id = u.id
		     AND k.used_at IS NULL AND (k.expires_at IS NULL OR k.expires_at > ?)),
		  (SELECT COUNT(*) FROM key_invites k WHERE k.user_id = u.id
		     AND k.thread_id IS NOT NULL AND (k.used_at IS NULL OR COALESCE(u.public_key, '') = '')),
		  COALESCE((SELECT kind FROM bot_configs b WHERE b.user_id = u.id), 'ai'),
		  COALESCE(u.public_key, ''), COALESCE(u.label_blob, ''), COALESCE(u.avatar_blob, ''),
		  COALESCE(u.invited_by, ''),
		  COALESCE((SELECT l.label FROM join_links l WHERE l.id = u.joined_via), ''),
		  (SELECT COUNT(*) FROM reports r WHERE r.reported_id = u.id),
		  EXISTS (SELECT 1 FROM key_invites k WHERE k.user_id = u.id AND k.used_at IS NULL AND k.grants_admin = 1)
		FROM users u ORDER BY u.created_at DESC`, idleSince(now), joiningSince(), now.Unix())
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []User{}
	for rows.Next() {
		var u User
		var joinedAt sql.NullInt64
		var pending, pendingDM, isAgent int
		var kind string
		if err := rows.Scan(&u.ID, &u.Label, &u.CreatedAt, &isAgent, &u.Role, &u.Devices, &u.Joined, &joinedAt, &pending, &pendingDM, &kind,
			&u.PublicKey, &u.LabelBlob, &u.Avatar, &u.InvitedBy, &u.JoinedVia, &u.NamedIn, &u.JoinsAsAdmin); err != nil {
			return nil, err
		}
		if u.Joined {
			at := u.CreatedAt
			if joinedAt.Valid {
				at = joinedAt.Int64
			}
			u.JoinedAt = &at
		}
		// An expired link counts, as the next one made for them gives the same. So
		// does the role itself, left by a join that was cut short.
		u.JoinsAsAdmin = !u.Joined && (u.JoinsAsAdmin || u.Role == "admin")
		u.Pending = pending > 0
		u.PendingDM = pendingDM > 0
		u.IsAgent = isAgent != 0
		if u.IsAgent {
			u.Kind = kind
		}
		out = append(out, u)
	}
	return out, rows.Err()
}

// joinedPerson is hasJoined for people only. A bot is run by the admin, who may
// re-mint its invite or remove it whether or not it has ever connected.
func (s *Server) joinedPerson(userID string) bool {
	return !s.db.isAgent(userID) && s.db.hasJoined(userID)
}

// refuseJoined answers 409 and reports true when an invite call is aimed at
// someone who has already joined.
func (s *Server) refuseJoined(w http.ResponseWriter, userID string) bool {
	if !s.joinedPerson(userID) {
		return false
	}
	httpjson.Error(w, http.StatusConflict, "already joined")
	return true
}

// fromConsole reports whether an admin call that doesn't say who it's for came
// from the web console (web/static/admin.js) rather than an app.
//
// The console signs in with the admin token and the apps with a member's own
// device token. But the console takes whatever token its link carries, and an
// admin's device token opens it too. So its shape counts as well: a browser
// (they always send Origin on a POST) that sent no Content-Type. The web app
// always sends one, and the native apps send no Origin.
func (s *Server) fromConsole(r *http.Request) bool {
	if s.adminActor(r) == "console" {
		return true
	}
	return r.Header.Get("Origin") != "" && r.Header.Get("Content-Type") == ""
}

// removeUser deletes a person from the instance (admin roster management).
//
// One call serves two buttons: "Remove" on an unused invite in the console, and
// "Remove" on a member's profile in the apps. Only the second may delete someone
// who has joined, and their messages with them, so callers say which they mean:
// {"member": true} or {"member": false}. Released apps say neither and must keep
// working, so a call that doesn't say is told apart by fromConsole.
func (s *Server) removeUser(w http.ResponseWriter, r *http.Request) {
	if !s.requireAdmin(w, r) {
		return
	}
	var body struct {
		Member *bool `json:"member"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil && err != io.EOF {
		httpjson.Error(w, http.StatusBadRequest, "bad request")
		return
	}
	cancelOnly := s.fromConsole(r)
	if body.Member != nil {
		cancelOnly = !*body.Member
	}
	if cancelOnly && s.refuseJoined(w, r.PathValue("id")) {
		return
	}
	if !s.removeMember(w, r.PathValue("id")) {
		return
	}
	// Removal is a moderation action — it lands in the audit log (issue #578).
	s.db.addAudit(s.adminActor(r), "member.removed", r.PathValue("id"), "", "", "")
	httpjson.Write(w, http.StatusOK, map[string]any{"ok": true})
}

// removeMember takes someone out of the space and closes what they have open.
// When it can't, it answers the request and returns false.
func (s *Server) removeMember(w http.ResponseWriter, id string) bool {
	switch err := s.leaving(func() error { return s.db.removeUser(id) }); err {
	case nil:
		s.hub.dropUser(id)
		return true
	case errLastAdmin:
		httpjson.Error(w, http.StatusConflict, "last admin")
	default:
		httpjson.Error(w, http.StatusInternalServerError, "db error")
	}
	return false
}
