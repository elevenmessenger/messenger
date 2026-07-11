// Package slackimport orchestrates a Slack → Eleven migration: every Slack
// user becomes a real member ("ghost") whose invite the importer mints and
// redeems itself, history is backfilled with true authors and dates through
// the E2EE client (the server sees only ciphertext, as ever), and each person
// receives a one-time, expiring add-device claim link that hands them their
// account — history and all. Design + trust model: docs/slack-import.md.
package slackimport

import (
	"encoding/json"
	"fmt"
	"net/http"
	"sort"
	"strings"
	"time"

	"lchat/internal/client"
	"lchat/internal/slackexport"
)

// Synthetic ghost ids for authors who are not claimable people: Slack app/bot
// posts fold into one identity, unknown (Slack Connect) authors into another.
const (
	appsGhostID     = "_slack_apps"
	externalGhostID = "_slack_external"
)

// Options configures one import run.
type Options struct {
	Base       string // instance origin, https://…
	AdminToken string
	Export     *slackexport.Export
	Journal    *Journal
	// FetchFile returns a file's bytes (the export carries only metadata).
	// nil = don't import file bytes; every file becomes a text placeholder.
	FetchFile func(f slackexport.File) ([]byte, error)
	// ClaimExpiry bounds how long an unclaimed link stays a live credential.
	ClaimExpiry time.Duration
	Force       bool // skip the fresh-space preflight
	Logf        func(format string, args ...any)
}

// ClaimLink is one person's handover: send them the link, they own the account.
type ClaimLink struct {
	Name string
	Link string
}

// Report is what the run did — and, as important, what it did not.
type Report struct {
	Ghosts        int
	Threads       int
	Messages      int
	Reactions     int
	FilesUploaded int
	FilesSkipped  int
	ClaimLinks    []ClaimLink
	Unclaimable   []string // ghosts with no claim link (deleted users, apps, external)
	Stats         slackexport.Stats
}

type ghost struct {
	slackID string
	userID  string
	name    string
	client  *client.Client
}

// maxTextBytes keeps payload blobs under the server's 64K ciphertext cap
// with generous headroom for JSON + base64 + attachments.
const maxTextBytes = 30000

// Run performs (or resumes) the import. Fail-fast by design: any error
// returns immediately, and re-running with the same journal continues where
// it stopped.
func Run(opts Options) (*Report, error) {
	logf := opts.Logf
	if logf == nil {
		logf = func(string, ...any) {}
	}
	ex, j := opts.Export, opts.Journal
	rep := &Report{Stats: ex.Stats}

	if done := j.Meta("completed"); done == "1" {
		return nil, fmt.Errorf("slackimport: this journal already completed — the ghost sessions are signed out; start a fresh space + journal to import again")
	}
	if b := j.Meta("base"); b == "" {
		if err := j.SetMeta("base", opts.Base); err != nil {
			return nil, err
		}
	} else if b != opts.Base {
		return nil, fmt.Errorf("slackimport: journal belongs to %s, not %s", b, opts.Base)
	}

	// Fresh-space preflight (first run only — a resumed journal has ghosts).
	if j.Meta("started") == "" {
		if !opts.Force {
			if err := preflightFreshSpace(opts.Base, opts.AdminToken); err != nil {
				return nil, err
			}
		}
		if err := j.SetMeta("started", "1"); err != nil {
			return nil, err
		}
	}

	// ---- who becomes a member --------------------------------------------
	ghosts, order, err := ensureGhosts(opts, logf)
	if err != nil {
		return nil, err
	}
	rep.Ghosts = len(order)

	// ---- instance key + names --------------------------------------------
	// The first ghost bootstraps the space's instance key (fresh space: nobody
	// holds one) and grants it to the rest, so every ghost can publish its
	// Slack display name. All idempotent on resume.
	first := ghosts[order[0]]
	ikey, err := first.client.EnsureInstanceKey()
	if err != nil {
		return nil, fmt.Errorf("slackimport: instance key: %w", err)
	}
	var grants []client.MemberPub
	for _, id := range order[1:] {
		g := ghosts[id]
		grants = append(grants, client.MemberPub{UserID: g.userID, PublicKey: g.client.Session.UserPub})
	}
	if len(grants) > 0 {
		if err := first.client.GrantInstanceKey(ikey, grants); err != nil {
			return nil, fmt.Errorf("slackimport: grant instance key: %w", err)
		}
	}
	for _, id := range order {
		if err := ghosts[id].client.PublishLabel(); err != nil {
			return nil, fmt.Errorf("slackimport: label %s: %w", ghosts[id].name, err)
		}
	}
	logf("%d members minted and named", len(order))

	// ---- channels → threads, messages, reactions, files -------------------
	threadTail := map[string]int64{}          // threadID → newest created_at
	memberThreads := map[string][]string{}    // slackID → threadIDs
	for _, ch := range ex.Channels {
		tid, members, err := ensureThread(opts, ghosts, ch)
		if err != nil {
			return nil, err
		}
		if tid == "" {
			logf("#%s: empty, skipped", ch.Name)
			continue
		}
		rep.Threads++
		for _, sid := range members {
			memberThreads[sid] = append(memberThreads[sid], tid)
		}
		if err := importChannel(opts, ghosts, ch, tid, rep, threadTail, logf); err != nil {
			return nil, err
		}
	}

	// ---- read watermarks ---------------------------------------------------
	// Claimed accounts shouldn't open onto years of "unread".
	for sid, tids := range memberThreads {
		for _, tid := range tids {
			if tail := threadTail[tid]; tail > 0 {
				if err := ghosts[sid].client.SetThreadRead(tid, tail); err != nil {
					return nil, fmt.Errorf("slackimport: read mark: %w", err)
				}
			}
		}
	}

	// ---- handover ----------------------------------------------------------
	// Mint each person's claim link (journaled before signout, so a crash here
	// resumes cleanly), then revoke every importer-held session.
	expiry := int64(opts.ClaimExpiry / time.Second)
	for _, id := range order {
		g := ghosts[id]
		if !claimable(ex, id) {
			rep.Unclaimable = append(rep.Unclaimable, g.name)
			continue
		}
		link := j.claimLink(id)
		if link == "" {
			if link, err = g.client.MintAddDeviceLink(expiry); err != nil {
				return nil, fmt.Errorf("slackimport: claim link for %s: %w", g.name, err)
			}
			if err := j.setClaimLink(id, link); err != nil {
				return nil, err
			}
		}
		rep.ClaimLinks = append(rep.ClaimLinks, ClaimLink{Name: g.name, Link: link})
	}
	for _, id := range order {
		if err := ghosts[id].client.Signout(); err != nil {
			return nil, fmt.Errorf("slackimport: signout %s: %w", ghosts[id].name, err)
		}
	}
	if err := j.SetMeta("completed", "1"); err != nil {
		return nil, err
	}
	logf("import complete: %d members, %d chats, %d messages", rep.Ghosts, rep.Threads, rep.Messages)
	return rep, nil
}

// claimable: real people get claim links; deleted users, the apps identity,
// and the external identity stay unclaimed members (their history remains
// readable by everyone — removal would delete it).
func claimable(ex *slackexport.Export, slackID string) bool {
	if slackID == appsGhostID || slackID == externalGhostID {
		return false
	}
	u, ok := ex.Users[slackID]
	return ok && !u.Deleted && !u.IsBot
}

// ensureGhosts mints + redeems a member per Slack identity the import needs
// (journal-idempotent), returning them keyed by Slack id plus a stable order.
func ensureGhosts(opts Options, logf func(string, ...any)) (map[string]*ghost, []string, error) {
	ex := opts.Export

	needed := map[string]bool{}
	for _, ch := range ex.Channels {
		for _, uid := range ch.Members {
			// Slack bots listed as channel members fold into the shared apps
			// identity (never a claimable ghost of their own).
			if u, known := ex.Users[uid]; known && !u.IsBot {
				needed[uid] = true
			}
		}
		for _, m := range ch.Messages {
			switch {
			case m.UserID == "" || ex.Users[m.UserID].IsBot:
				needed[appsGhostID] = true
			case !known(ex, m.UserID):
				needed[externalGhostID] = true
			default:
				needed[m.UserID] = true
			}
			for _, r := range m.Reactions {
				for _, uid := range r.UserIDs {
					if known(ex, uid) && !ex.Users[uid].IsBot {
						needed[uid] = true
					}
				}
			}
		}
	}

	names := ghostNames(ex, needed)
	order := make([]string, 0, len(needed))
	for id := range needed {
		order = append(order, id)
	}
	sort.Strings(order)

	ghosts := map[string]*ghost{}
	for _, id := range order {
		g, err := ensureGhost(opts, id, names[id])
		if err != nil {
			return nil, nil, err
		}
		ghosts[id] = g
	}
	logf("members: %d (of which synthetic: apps=%v external=%v)",
		len(order), needed[appsGhostID], needed[externalGhostID])
	return ghosts, order, nil
}

func known(ex *slackexport.Export, uid string) bool {
	_, ok := ex.Users[uid]
	return ok
}

// ghostNames resolves display names, suffixing the Slack handle when two
// people resolve to the same name — the roster must tell them apart.
func ghostNames(ex *slackexport.Export, needed map[string]bool) map[string]string {
	byName := map[string][]string{}
	for id := range needed {
		if u, ok := ex.Users[id]; ok {
			byName[u.Name] = append(byName[u.Name], id)
		}
	}
	names := map[string]string{
		appsGhostID:     "Slack apps",
		externalGhostID: "External (Slack)",
	}
	for name, ids := range byName {
		for _, id := range ids {
			if len(ids) > 1 && ex.Users[id].Handle != "" {
				names[id] = fmt.Sprintf("%s (%s)", name, ex.Users[id].Handle)
			} else {
				names[id] = name
			}
		}
	}
	return names
}

func ensureGhost(opts Options, slackID, name string) (*ghost, error) {
	j := opts.Journal
	if userID, storedName, secrets, ok, err := j.getGhost(slackID); err != nil {
		return nil, err
	} else if ok {
		sess := &client.Session{Base: opts.Base, Token: secrets.Token, Name: storedName,
			UserPub: secrets.Pub, UserPriv: secrets.Priv}
		return &ghost{slackID: slackID, userID: userID, name: storedName,
			client: &client.Client{Base: opts.Base, Session: sess}}, nil
	}
	inv, err := client.MintMemberInvite(opts.Base, opts.AdminToken, name)
	if err != nil {
		return nil, fmt.Errorf("slackimport: mint %s: %w", name, err)
	}
	sess, _, err := client.Join(opts.Base, inv.T, name)
	if err != nil {
		return nil, fmt.Errorf("slackimport: join %s: %w", name, err)
	}
	if err := j.putGhost(slackID, inv.UserID, name,
		ghostSecrets{Token: sess.Token, Pub: sess.UserPub, Priv: sess.UserPriv}); err != nil {
		return nil, err
	}
	return &ghost{slackID: slackID, userID: inv.UserID, name: name,
		client: &client.Client{Base: opts.Base, Session: sess}}, nil
}

// ensureThread creates (or resumes) a channel's group thread, keyed to every
// ghost who belongs there: listed channel members plus everyone who actually
// wrote or reacted in it. Returns the thread id + its members' Slack ids.
func ensureThread(opts Options, ghosts map[string]*ghost, ch slackexport.Channel) (string, []string, error) {
	memberSet := map[string]bool{}
	for _, uid := range ch.Members {
		if _, ok := ghosts[uid]; ok {
			memberSet[uid] = true
		}
	}
	for _, m := range ch.Messages {
		memberSet[authorGhostID(opts.Export, m)] = true
		for _, r := range m.Reactions {
			for _, uid := range r.UserIDs {
				if _, ok := ghosts[uid]; ok {
					memberSet[uid] = true
				}
			}
		}
	}
	members := make([]string, 0, len(memberSet))
	for id := range memberSet {
		members = append(members, id)
	}
	sort.Strings(members)
	if len(members) == 0 {
		// An archived husk with no members and no messages — nothing to key a
		// thread to. Skip it rather than abort an hours-long import.
		return "", nil, nil
	}

	if tid, ok := opts.Journal.getThread(ch.ID); ok {
		return tid, members, nil
	}
	wire := make([]client.MemberPub, 0, len(members))
	for _, id := range members {
		g := ghosts[id]
		wire = append(wire, client.MemberPub{UserID: g.userID, PublicKey: g.client.Session.UserPub})
	}
	creator := ghosts[members[0]]
	tid, err := creator.client.CreateGroupThread(ch.Name, wire)
	if err != nil {
		return "", nil, fmt.Errorf("slackimport: channel #%s: %w", ch.Name, err)
	}
	if err := opts.Journal.putThread(ch.ID, tid); err != nil {
		return "", nil, err
	}
	return tid, members, nil
}

func authorGhostID(ex *slackexport.Export, m slackexport.Message) string {
	switch {
	case m.UserID == "" || ex.Users[m.UserID].IsBot:
		return appsGhostID
	case !known(ex, m.UserID):
		return externalGhostID
	default:
		return m.UserID
	}
}

// importChannel posts one channel's history: each message from its true
// author's session with its original date, files fetched + re-encrypted,
// replies wired to their thread root, reactions as their reactors.
func importChannel(opts Options, ghosts map[string]*ghost, ch slackexport.Channel,
	tid string, rep *Report, threadTail map[string]int64, logf func(string, ...any)) error {
	j, ex := opts.Journal, opts.Export
	for i, m := range ch.Messages {
		author := ghosts[authorGhostID(ex, m)]
		name := m.Name
		if name == "" {
			name = author.name
		}

		msgID, _, _, reactionsDone, posted := j.getMessage(ch.ID, m.TS)
		if !posted {
			var err error
			if msgID, err = postMessage(opts, author, ch, tid, m, name, rep); err != nil {
				return err
			}
			rep.Messages++
		}
		if tail := m.TsSeconds(); tail > threadTail[tid] {
			threadTail[tid] = tail
		}

		if !reactionsDone {
			if err := postReactions(opts, ghosts, ch, tid, m, msgID, author.userID, rep); err != nil {
				return err
			}
			if err := j.markReactionsDone(ch.ID, m.TS); err != nil {
				return err
			}
		}
		if (i+1)%200 == 0 {
			logf("#%s: %d/%d", ch.Name, i+1, len(ch.Messages))
		}
	}
	logf("#%s: %d messages", ch.Name, len(ch.Messages))
	return nil
}

func postMessage(opts Options, author *ghost, ch slackexport.Channel, tid string,
	m slackexport.Message, name string, rep *Report) (int64, error) {
	j := opts.Journal
	text := m.Text
	attachments, notes, err := importFiles(opts, author, tid, m, rep)
	if err != nil {
		return 0, err
	}
	if len(notes) > 0 {
		if text != "" {
			text += "\n"
		}
		text += strings.Join(notes, "\n")
	}

	// One payload per ~30K of text: Slack allows 40K-char messages, our
	// ciphertext cap is 64K. Attachments and the reply ride on the first part.
	parts := splitText(text, maxTextBytes)
	var firstID int64
	for pi, part := range parts {
		payload := map[string]any{
			"name": name, "text": part, "ts": m.TsMillis(), "uid": author.userID,
			"imported": map[string]any{"source": "slack", "ts": m.TS},
		}
		if m.Action {
			payload["action"] = true
		}
		if pi == 0 {
			if len(attachments) > 0 {
				payload["attachments"] = attachments
			}
			if m.ThreadTS != "" {
				if rootID, rootName, snippet, _, ok := j.getMessage(ch.ID, m.ThreadTS); ok {
					payload["replyTo"] = map[string]any{"id": rootID, "name": rootName, "snippet": snippet}
				}
			}
		}
		id, err := author.client.ImportMessage(opts.AdminToken, tid, payload, m.TsSeconds())
		if err != nil {
			return 0, fmt.Errorf("slackimport: #%s %s: %w", ch.Name, m.TS, err)
		}
		if pi == 0 {
			firstID = id
			// Journal immediately: the crash window between a stored POST and
			// this row is the only duplicate risk in the whole pipeline.
			if err := j.putMessage(ch.ID, m.TS, id, name, snippet(m.Text)); err != nil {
				return 0, err
			}
		}
	}
	return firstID, nil
}

// importFiles uploads what it can and turns the rest into honest text notes —
// nothing silently vanishes.
func importFiles(opts Options, author *ghost, tid string, m slackexport.Message,
	rep *Report) (attachments []map[string]any, notes []string, err error) {
	for _, f := range m.Files {
		switch {
		case f.External:
			rep.FilesSkipped++
			notes = append(notes, fmt.Sprintf("[file: %s — %s]", f.Name, f.URLPrivate))
		case f.Tombstoned:
			rep.FilesSkipped++
			notes = append(notes, fmt.Sprintf("[file no longer available: %s]", f.Name))
		case opts.FetchFile == nil:
			rep.FilesSkipped++
			notes = append(notes, fmt.Sprintf("[file not imported: %s]", f.Name))
		default:
			blobID, ok := opts.Journal.getBlob(f.ID)
			if !ok {
				data, ferr := opts.FetchFile(f)
				if ferr != nil {
					rep.FilesSkipped++
					notes = append(notes, fmt.Sprintf("[file couldn't be fetched: %s]", f.Name))
					continue
				}
				if blobID, err = author.client.Upload(tid, data); err != nil {
					return nil, nil, fmt.Errorf("slackimport: upload %s: %w", f.Name, err)
				}
				if err = opts.Journal.putBlob(f.ID, blobID); err != nil {
					return nil, nil, err
				}
			}
			rep.FilesUploaded++
			attachments = append(attachments, map[string]any{
				"id": blobID, "name": f.Name, "type": f.Mimetype, "size": f.Size,
			})
		}
	}
	return attachments, notes, nil
}

func postReactions(opts Options, ghosts map[string]*ghost, ch slackexport.Channel,
	tid string, m slackexport.Message, targetID int64, targetUID string, rep *Report) error {
	for _, r := range m.Reactions {
		if r.Emoji == "" {
			continue // custom emoji, counted in Stats.UnmappedEmoji
		}
		for _, uid := range r.UserIDs {
			reactor, ok := ghosts[uid]
			if !ok {
				continue
			}
			payload := map[string]any{
				"type": "reaction", "targetSid": targetID, "emoji": r.Emoji, "on": true,
				"name": reactor.name, "uid": reactor.userID, "ts": m.TsMillis() + 1,
				"targetUid": targetUID,
			}
			if _, err := reactor.client.ImportMessage(opts.AdminToken, tid, payload, m.TsSeconds()); err != nil {
				return fmt.Errorf("slackimport: reaction on %s: %w", m.TS, err)
			}
			rep.Reactions++
		}
	}
	return nil
}

// preflightFreshSpace refuses to import into a lived-in space: at most the
// setup admin may have joined. (--force overrides, eyes open.)
func preflightFreshSpace(base, adminToken string) error {
	req, err := http.NewRequest("GET", strings.TrimRight(base, "/")+"/api/admin/users", nil)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+adminToken)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("slackimport: admin auth failed (%d) — check the admin token", resp.StatusCode)
	}
	var out struct {
		Users []struct {
			IsAgent bool `json:"is_agent"`
		} `json:"users"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		return err
	}
	// Count user ROWS, not devices: members exist from the moment they're
	// invited, and a fresh space holds exactly its pre-seeded setup admin.
	people := 0
	for _, u := range out.Users {
		if !u.IsAgent {
			people++
		}
	}
	if people > 1 {
		return fmt.Errorf("slackimport: this space already has %d members — import into a fresh space (or --force if you accept the noise)", people)
	}
	return nil
}

// snippet is the reply-preview text the composer would stage: the root's
// first line, truncated.
func snippet(text string) string {
	if i := strings.IndexByte(text, '\n'); i >= 0 {
		text = text[:i]
	}
	r := []rune(text)
	if len(r) > 80 {
		return string(r[:80]) + "…"
	}
	return text
}

// splitText chunks s at rune boundaries so every part fits maxBytes. "" stays
// a single empty part (an attachment-only message still posts).
func splitText(s string, maxBytes int) []string {
	if len(s) <= maxBytes {
		return []string{s}
	}
	var parts []string
	cur := strings.Builder{}
	for _, r := range s {
		if cur.Len()+len(string(r)) > maxBytes {
			parts = append(parts, cur.String())
			cur.Reset()
		}
		cur.WriteRune(r)
	}
	if cur.Len() > 0 {
		parts = append(parts, cur.String())
	}
	return parts
}
