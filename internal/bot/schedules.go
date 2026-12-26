package bot

// 🤖 The mini-app "future message" primitive as the bot uses it (internal/messenger/miniapps.go
// on the server): schedule, cancel and list. Moved verbatim out of runtime.go.

import (
	"net/url"
	"time"

	"lchat/internal/client"
	"lchat/internal/e2ee"
)

// ScheduleEntry is one pending server-side schedule ({id, deliver_at, blob}).
type ScheduleEntry struct {
	ID        string `json:"id"`
	DeliverAt int64  `json:"deliver_at"`
	Blob      string `json:"blob"`
}

// schedule encrypts payload under the thread key NOW and asks the server to
// deliver it into the thread at deliverAt — the mini-app "future message"
// primitive (internal/messenger/miniapps.go). The server learns only (thread, time).
func (r *Runtime) schedule(threadID string, key []byte, payload map[string]any, deliverAt time.Time) (string, error) {
	blob, err := e2ee.EncryptJSON(key, payload)
	if err != nil {
		return "", err
	}
	var out struct {
		ID string `json:"id"`
	}
	err = r.post("/api/schedule", map[string]any{
		"token": r.Session.Token, "thread_id": threadID,
		"deliver_at": deliverAt.Unix(), "blob": blob,
	}, &out)
	return out.ID, err
}

// unschedule cancels a pending schedule. Cancelling one that already fired
// succeeds quietly (races are by design, matching the server's semantics).
func (r *Runtime) unschedule(id string) error {
	return r.del("/api/schedule/" + url.PathEscape(id) + "?" + client.TokenHere)
}

// listSchedules returns a thread's pending schedules.
func (r *Runtime) listSchedules(threadID string) ([]ScheduleEntry, error) {
	var out struct {
		Schedules []ScheduleEntry `json:"schedules"`
	}
	err := r.get("/api/schedule?thread="+url.QueryEscape(threadID), &out)
	return out.Schedules, err
}
