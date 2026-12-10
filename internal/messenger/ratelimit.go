package messenger

// Content-blind spam brakes (issue #578): per-user token buckets on the few
// endpoints a flood abuses — messages, new DMs, invites. The server enforces
// them without reading anything (pure metadata), admins are exempt, and the
// ceilings are far above any human pace so a legitimate member never meets
// them. Ported from home/main.go's per-IP limiter, keyed by user id here.

import (
	"time"

	"lchat/internal/ratelimit"
)

// The suite's brakes. Ceilings, not budgets: bursts absorb honest spikes
// (pasting a few lines, inviting a family), the refill rates are what a flood
// runs into.
type modBrakes struct {
	// messages: burst 30, ~30/min sustained — chatty humans never notice;
	// a script spraying a group does.
	messages *ratelimit.Limiter
	// new DMs opened: burst 8, ~10/hour — the mass-DM spam pattern.
	dms *ratelimit.Limiter
	// fresh members get a tighter DM bucket for their first day (probation):
	// burst 3, ~3/hour. The classic spam-join opens DMs immediately.
	dmsNew *ratelimit.Limiter
	// member invites minted: burst 10, ~20/day.
	invites *ratelimit.Limiter
	// open-join-link knocks (joinlinks.go), keyed by IP bucket: burst 5,
	// ~5/hour — a person knocks once; a script knocks all day.
	knocksIP *ratelimit.Limiter
	// …and keyed by link: burst 30, ~60/hour, so a botnet spread across IPs
	// still can't bury one link's queue.
	knocksLink *ratelimit.Limiter
}

func newModBrakes() *modBrakes {
	return &modBrakes{
		messages: ratelimit.New(30, 0.5),
		dms:      ratelimit.New(8, 10.0/3600),
		dmsNew:   ratelimit.New(3, 3.0/3600),
		invites:  ratelimit.New(10, 20.0/86400),

		knocksIP:   ratelimit.New(5, 5.0/3600),
		knocksLink: ratelimit.New(30, 60.0/3600),
	}
}

// probationWindow is how long a fresh member gets the tighter DM bucket.
const probationWindow = 24 * time.Hour

// allowDM picks the probation bucket for members younger than a day.
func (s *Server) allowDM(uid string, createdAt int64) bool {
	if time.Since(time.Unix(createdAt, 0)) < probationWindow {
		return s.brake().dmsNew.Allow(uid)
	}
	return s.brake().dms.Allow(uid)
}
