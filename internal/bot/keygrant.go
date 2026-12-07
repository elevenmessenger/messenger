package bot

// 🤖 Handing the space key to a new member (docs/open-join-links.md).
//
// A member who holds no copy of the instance key asks for one
// (POST /api/instance-key/nudge); the server tells every connected socket, and
// any holder wraps the key to that member. Members' browsers do this, but only
// for people in their own roster (connections), and only while they're open.
// The space's bot is online all the time and, as a vetted agent, sees the
// whole roster, so it can hand the key to someone who shares no thread with
// anyone yet: the joiner an "anyone with the link" join link let in while no
// admin was around.
//
// The trust rule is the browser's (shell.js instance_key_nudge): never wrap to
// a key carried in the frame. The frame only names WHO; the key wrapped to is
// the one the server has published for that member on the roster.

import (
	"time"

	"lchat/internal/e2ee"
)

// keyGrantRepeat stops a member who nudges repeatedly (a reload loop, several
// tabs) from making the bot rewrap the same key over and over.
const keyGrantRepeat = time.Minute

func (r *Runtime) onKeyNudge(uid string) {
	if uid == "" {
		return
	}
	now := time.Now()
	if t, ok := r.granted[uid]; ok && now.Sub(t) < keyGrantRepeat {
		return
	}
	var ik struct {
		Wrapped string   `json:"wrapped"`
		Have    []string `json:"have"`
	}
	if err := r.get("/api/instance-key", &ik); err != nil || ik.Wrapped == "" {
		return // we don't hold it either
	}
	for _, h := range ik.Have {
		if h == uid {
			return // already has a copy (another holder got there first)
		}
	}
	var rl struct {
		Roster []struct {
			UserID    string `json:"user_id"`
			PublicKey string `json:"public_key"`
		} `json:"roster"`
	}
	if err := r.get("/api/roster", &rl); err != nil {
		r.logf("key grant: roster: %v", err)
		return
	}
	pub := ""
	for _, e := range rl.Roster {
		if e.UserID == uid {
			pub = e.PublicKey
			break
		}
	}
	if pub == "" {
		return // not on our roster, or not keyed yet: nothing to wrap to
	}
	keyB64, err := e2ee.UnwrapThreadKey(ik.Wrapped, r.Session.UserPriv)
	if err != nil {
		r.logf("key grant: unwrap: %v", err)
		return
	}
	wrapped, err := e2ee.WrapThreadKey(keyB64, pub)
	if err != nil {
		r.logf("key grant: wrap: %v", err)
		return
	}
	body := map[string]any{
		"token":  r.Session.Token,
		"grants": []map[string]string{{"user_id": uid, "wrapped": wrapped}},
	}
	if err := r.post("/api/instance-key", body, nil); err != nil {
		r.logf("key grant: %v", err)
		return
	}
	if r.granted == nil {
		r.granted = map[string]time.Time{}
	}
	r.granted[uid] = now
	r.logf("key grant: handed the space key to a new member")
}
