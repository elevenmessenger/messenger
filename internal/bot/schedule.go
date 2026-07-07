package bot

// Schedule rules (recipe schema v2, docs/bot-recipes.md): a bot that acts on
// its own clock, without any new server surface. The server's existing
// scheduled-message queue is the alarm: the sidecar encrypts a bot.tick event
// under its own self-thread key and asks the server to deliver it at the due
// moment (miniapps.go). Delivery arrives as an ordinary msg frame, the rule
// fires, and the scheduler re-arms the next occurrence. Because the queue is
// server-side, alarms survive sidecar restarts for free — every connect
// reconciles rules against pending ticks (onConnected). The server learns
// only (thread, time), which it already learns for every reminder.

import (
	"fmt"
	"regexp"
	"time"

	"lchat/internal/e2ee"
)

// tickPayload is the decrypted shape of one alarm. Rule identifies which
// schedule rule to fire (an index into the recipe's schedule rules, in order).
type tickPayload struct {
	Type string `json:"type"` // "bot.tick"
	Rule int    `json:"rule"`
	Name string `json:"name"` // the bot's name, for log/debug reading only
	TS   int64  `json:"ts"`
}

var atRe = regexp.MustCompile(`^([01]?\d|2[0-3]):([0-5]\d)$`)

// minEvery floors interval schedules. Prototype-low so tests can tick in
// seconds; a production governance dial would raise this (design: 15m).
const minEvery = time.Second

// validateScheduleRule enforces the schedule palette on one rule: exactly one
// of `at` (daily wall-clock time, with optional tz) or `every` (interval), and
// an action that can run without an inbound message.
func validateScheduleRule(i int, rule *Rule) error {
	switch rule.Action {
	case "reply":
		if rule.Text == "" {
			return fmt.Errorf("rule %d: reply needs text", i)
		}
		if rule.Task != nil {
			return fmt.Errorf("rule %d: task config belongs to task actions", i)
		}
	case "task":
		if rule.Text != "" {
			return fmt.Errorf("rule %d: task takes no text (the prompt lives in task.prompt)", i)
		}
		if err := validateTaskSpec(i, rule.Task); err != nil {
			return err
		}
	default:
		return fmt.Errorf("rule %d: unknown schedule action %q", i, rule.Action)
	}
	if rule.Match != "" || rule.Keyword != "" || rule.Regex != "" {
		return fmt.Errorf("rule %d: schedule rules take no message filters", i)
	}
	if (rule.At == "") == (rule.Every == "") {
		return fmt.Errorf("rule %d: schedule needs exactly one of at / every", i)
	}
	if rule.At != "" {
		if !atRe.MatchString(rule.At) {
			return fmt.Errorf("rule %d: bad at %q (want HH:MM)", i, rule.At)
		}
		switch rule.Repeat {
		case "", "daily":
		default:
			return fmt.Errorf("rule %d: unknown repeat %q", i, rule.Repeat)
		}
		loc := time.UTC
		if rule.TZ != "" {
			l, err := time.LoadLocation(rule.TZ)
			if err != nil {
				return fmt.Errorf("rule %d: bad tz %q", i, rule.TZ)
			}
			loc = l
		}
		rule.loc = loc
	} else {
		if rule.Repeat != "" || rule.TZ != "" {
			return fmt.Errorf("rule %d: repeat/tz belong to at-schedules", i)
		}
		d, err := time.ParseDuration(rule.Every)
		if err != nil || d < minEvery {
			return fmt.Errorf("rule %d: bad every %q", i, rule.Every)
		}
		rule.every = d
	}
	return nil
}

// nextOccurrence computes when a schedule rule should fire next, strictly
// after now. Pure — the clock is a parameter, so tests pin the maths.
func nextOccurrence(rule *Rule, now time.Time) time.Time {
	if rule.At != "" {
		var h, m int
		fmt.Sscanf(rule.At, "%d:%d", &h, &m)
		local := now.In(rule.loc)
		next := time.Date(local.Year(), local.Month(), local.Day(), h, m, 0, 0, rule.loc)
		if !next.After(now) {
			next = next.AddDate(0, 0, 1)
		}
		return next
	}
	return now.Add(rule.every)
}

// scheduler owns a bot's schedule rules: it keeps one pending server-side tick
// per rule and fires the rule's action when a tick is delivered. All calls run
// on the runtime's single frame/connect goroutine — no locking needed.
type scheduler struct {
	rt *Runtime
	// rules maps a stable rule index (the tick's Rule field) to the recipe rule.
	// Indexed by position among the recipe's schedule rules, in order — edits
	// that reorder rules may fire a stale tick into the wrong rule once; the
	// reconcile pass then re-arms everything correctly.
	rules []*Rule
}

// onConnected reconciles rules against pending ticks: every schedule rule must
// have exactly one alarm pending in the self-thread. Runs on every connect, so
// a tick lost to a crash between delivery and re-arm heals itself.
func (sc *scheduler) onConnected() {
	selfID, key, err := sc.rt.ensureSelfThread()
	if err != nil {
		sc.rt.logf("scheduler: self thread: %v", err)
		return
	}
	pending, err := sc.rt.listSchedules(selfID)
	if err != nil {
		sc.rt.logf("scheduler: list: %v", err)
		return
	}
	armed := map[int]bool{}
	for _, e := range pending {
		var tp tickPayload
		if e2ee.DecryptJSON(key, e.Blob, &tp) != nil || tp.Type != "bot.tick" {
			continue
		}
		if armed[tp.Rule] {
			// A duplicate alarm (a crash re-armed twice): drop the extra.
			_ = sc.rt.unschedule(e.ID)
			continue
		}
		armed[tp.Rule] = true
	}
	now := time.Now()
	for i, rule := range sc.rules {
		if armed[i] {
			continue
		}
		sc.arm(selfID, key, i, nextOccurrence(rule, now))
	}
}

// onTick fires one delivered alarm: run the rule's action, then arm the next
// occurrence. Runtime guarantees ticks only arrive from the self-thread.
func (sc *scheduler) onTick(threadID string, key []byte, tp *tickPayload) {
	if tp.Rule < 0 || tp.Rule >= len(sc.rules) {
		return // a stale tick from an edited recipe — reconcile re-arms
	}
	rule := sc.rules[tp.Rule]
	sc.fire(rule)
	sc.arm(threadID, key, tp.Rule, nextOccurrence(rule, time.Now()))
}

func (sc *scheduler) arm(selfID string, key []byte, ruleIdx int, when time.Time) {
	payload := map[string]any{"type": "bot.tick", "rule": ruleIdx, "name": sc.rt.Session.Name, "ts": time.Now().UnixMilli()}
	if _, err := sc.rt.schedule(selfID, key, payload, when); err != nil {
		sc.rt.logf("scheduler: arm rule %d: %v", ruleIdx, err)
	}
}

// fire runs a schedule rule's action. "reply" posts the rule's text into every
// DM the bot is in — the pre-charter placeholder for "speak to your person"
// (stage 5 narrows the target to the owner DM). "task" runs the bounded model
// loop (task.go).
func (sc *scheduler) fire(rule *Rule) {
	switch rule.Action {
	case "reply":
		for _, id := range sc.rt.dmThreads() {
			key, ok := sc.rt.threadKey(id)
			if !ok {
				continue
			}
			sc.rt.postReply(id, key, Reply{Text: rule.Text})
		}
	case "task":
		sc.rt.runTask(rule)
	}
}
