// 🤖 Package homeinvite is how Eleven's admin (internal/admin) asks home to
// send a space invite: one link that lets one new person start one space.
// Home makes the invite, sends the email and keeps the daily limit
// (home/invitesend.go), so the admin holds a key that can do only that. The
// two sides share these types so they can't drift.
package homeinvite

// Path takes a POST of Request, answered with Sent; and a GET with ?id= once
// for each invite, answered with Used.
const Path = "/api/operator/space-invites"

// Limits home holds a request to, and the admin's form shows.
const (
	MaxName = 40   // characters
	MaxNote = 1000 // characters
	MaxDays = 30
	MaxIDs  = 100 // in one GET
)

type Request struct {
	Name string `json:"name"` // first name, to greet them by
	// Email is used to send this one message and is stored nowhere. Empty
	// means don't send: answer with the link instead.
	Email string `json:"email,omitempty"`
	Note  string `json:"note,omitempty"`
	From  string `json:"from"` // the operator's first name
	Days  int    `json:"days"` // how long the link works
}

type Sent struct {
	ID      string `json:"id"` // names the invite; can't be turned back into its link
	Expires int64  `json:"expires"`
	Link    string `json:"link,omitempty"` // only when there was no Email
}

type Used struct {
	Used []string `json:"used"` // of the ids asked about, those that started a space
}

// Why a POST was refused, in {"error": …}.
const (
	ErrBadRequest = "bad_request"
	ErrDailyLimit = "daily_limit" // today's invites are all used
	ErrNotSent    = "not_sent"    // the email service refused it
)
