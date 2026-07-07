package bot

// The bot factory: how "Make me a bot" becomes a running E2EE member. A
// vetted builder bot (Eleven) proposes a create_bot consent chip; the OWNER'S
// TAP posts a builder.approve event into their DM; this file turns the
// approved draft into an identity (POST /api/agents — the one new server
// endpoint), a DM (the new bot creates it itself and wraps the key to both
// parties, the Eleven-welcomer precedent), the charter record (a silent
// charter.set event — the DM is the audit log), a hello, and a live engine.
// Nothing here runs without that tap: creation is always a human action.

import (
	"fmt"
	"strings"
	"time"

	"lchat/internal/e2ee"
)

// SelfProvision mints a member-bot identity: the keypair is generated HERE
// (the server never sees a private key), the public half rides the request,
// and the returned device token completes an ordinary member session.
func SelfProvision(base, callerToken, label, ownerID string) (*Session, error) {
	kp, err := e2ee.GenerateUserKeypair()
	if err != nil {
		return nil, err
	}
	client := newJSONClient(base)
	var out struct {
		UserID      string `json:"user_id"`
		DeviceToken string `json:"device_token"`
	}
	err = client.post("/api/agents", map[string]any{
		"token": callerToken, "label": label,
		"owner_user_id": ownerID, "public_key": kp.PublicKey,
	}, &out)
	if err != nil {
		return nil, err
	}
	return &Session{Token: out.DeviceToken, Name: label, UserPub: kp.PublicKey, UserPriv: kp.PrivateKey, Owner: ownerID}, nil
}

// Factory is the builder seam a vetted bot's runtime gets: Create is called
// from its builder.approve handler, and the Supervisor keeps the new engine
// alive (and restarts it on charter revisions).
type Factory struct {
	Supervisor *Supervisor
}

func (f *Factory) registry() *Registry {
	if f.Supervisor == nil {
		return nil
	}
	return f.Supervisor.Registry()
}

// specTools lists a spec's task tool entries (empty when it has no task).
func specTools(spec *BotSpec) []string {
	r, err := spec.Recipe()
	if err != nil {
		return nil
	}
	for _, rule := range r.Rules {
		if rule.Task != nil {
			return rule.Task.Tools
		}
	}
	return nil
}

// rosterAgent resolves an agent label to (uid, pubkey).
func (r *Runtime) rosterAgent(label string) (string, string, error) {
	var rl struct {
		Roster []struct {
			UserID    string `json:"user_id"`
			Label     string `json:"label"`
			PublicKey string `json:"public_key"`
			IsAgent   bool   `json:"is_agent"`
		} `json:"roster"`
	}
	if err := r.get("/api/roster", &rl); err != nil {
		return "", "", err
	}
	for _, e := range rl.Roster {
		if e.IsAgent && e.Label == label && e.PublicKey != "" {
			return e.UserID, e.PublicKey, nil
		}
	}
	return "", "", fmt.Errorf("agent %q not in roster", label)
}

// draft is a builder.approve / create_bot payload's meat. The bot's name
// rides as `bot` — `name` is stomped by the client transport (it injects the
// SENDER's name on every emitted event).
type draft struct {
	Bot   string `json:"bot"`
	Glyph string `json:"glyph"`
	Spec  any    `json:"spec"`
}

func validBotName(name string) bool {
	name = strings.TrimSpace(name)
	return name != "" && len(name) <= 60 && !strings.ContainsAny(name, "@\n")
}

// Create runs the whole birth sequence on the builder's runtime. threadID/key
// are the DM the approval arrived in (the builder ↔ owner conversation);
// replies land there so the person watches it happen.
func (f *Factory) Create(rt *Runtime, threadID string, key []byte, d *draft) {
	say := func(text string) { rt.postReply(threadID, key, Reply{Text: text}) }
	if !validBotName(d.Bot) {
		say("That bot name won't work — one line, up to 60 characters, no @.")
		return
	}
	spec, err := ParseSpec(d.Spec)
	if err != nil {
		say("That draft doesn't validate (" + err.Error() + ") — let's adjust it.")
		return
	}
	// Registry tools the draft names must exist NOW — a bot chartered against
	// a tool nobody provides would fail on every run.
	var providers []*Session
	seenProvider := map[string]bool{}
	for _, tool := range specTools(spec) {
		regName, isBot := botToolName(tool)
		if !isBot {
			continue
		}
		def := f.registry().Lookup(regName)
		if def == nil {
			say("No bot here provides " + regName + " — that part can't be chartered.")
			return
		}
		if def.Provider != nil && !seenProvider[def.Provider.Name] {
			seenProvider[def.Provider.Name] = true
			providers = append(providers, def.Provider)
		}
	}
	glyph := strings.TrimSpace(d.Glyph)
	if glyph == "" || len(glyph) > 16 {
		glyph = "🤖"
	}
	// The owner is the DM's other (non-agent) member — membership is the
	// authority here, not any field a payload could carry.
	ownerID, ownerPub, err := rt.dmCounterpart(threadID)
	if err != nil {
		say("I couldn't work out whose bot this should be — try again in our DM.")
		rt.logf("factory: owner: %v", err)
		return
	}

	sess, err := SelfProvision(rt.Base, rt.Session.Token, d.Bot, ownerID)
	if err != nil {
		// Surface the server's policy answer honestly (toggle off, quota,
		// name taken) — the model can't fix these, the person can.
		say("The space said no: " + err.Error())
		return
	}

	// The new bot creates its own DM with the owner: fresh thread key, wrapped
	// to both keypairs client-side (the server stores blobs it can't open).
	dmID, dmKey, err := createDM(rt.Base, sess, ownerID, ownerPub)
	if err != nil {
		say("I made " + d.Bot + " but couldn't open their chat: " + err.Error())
		rt.logf("factory: dm: %v", err)
		return
	}

	// Lane DMs with each tool provider: membership is the tool lane's scope
	// and its audit log's home (toollane.go) — no lane, no call.
	for _, p := range providers {
		providerUID, providerPub := "", p.UserPub
		if p.Name == rt.Session.Name {
			var me struct {
				UserID string `json:"user_id"`
			}
			if err := rt.get("/api/me", &me); err == nil {
				providerUID = me.UserID
			}
		} else {
			providerUID, providerPub, err = rt.rosterAgent(p.Name)
			if err != nil {
				rt.logf("factory: lane provider %s: %v", p.Name, err)
				continue
			}
		}
		if providerUID == "" {
			continue
		}
		if _, _, err := createDM(rt.Base, sess, providerUID, providerPub); err != nil {
			rt.logf("factory: lane with %s: %v", p.Name, err)
		}
	}

	// The charter goes on the record first — a silent typed event in the DM
	// (the audit log), then the hello the owner actually reads.
	client := newJSONClient(rt.Base)
	charterPayload := map[string]any{
		"type": "charter.set", "name": d.Bot, "glyph": glyph, "spec": spec,
		"ts": time.Now().UnixMilli(),
	}
	if err := postEncrypted(client, sess.Token, dmID, dmKey, charterPayload, true); err != nil {
		rt.logf("factory: charter.set: %v", err)
	}
	hello := fmt.Sprintf("%s Hi — I'm %s. %s. Ask me here to change anything.", glyph, d.Bot, spec.Summary())
	if err := postEncrypted(client, sess.Token, dmID, dmKey,
		map[string]any{"name": d.Bot, "text": hello, "ts": time.Now().UnixMilli()}, false); err != nil {
		rt.logf("factory: hello: %v", err)
	}

	if f.Supervisor != nil {
		if err := f.Supervisor.Adopt(sess, spec, glyph); err != nil {
			say("I made " + d.Bot + " but couldn't start them: " + err.Error())
			return
		}
	}
	rt.clearDraft(threadID, key) // the design is settled — fold the drafting table away
	say(fmt.Sprintf("Meet %s %s — %s. Their chat is in your sidebar; ask them directly to change anything.", d.Bot, glyph, spec.Summary()))
}

// dmCounterpart resolves the other member of a DM and their public key —
// builder bots are vetted, so the full roster is visible to them.
func (r *Runtime) dmCounterpart(threadID string) (string, string, error) {
	var tl struct {
		Threads []struct {
			ID      string   `json:"id"`
			Kind    string   `json:"kind"`
			Members []string `json:"members"`
		} `json:"threads"`
	}
	if err := r.get("/api/threads", &tl); err != nil {
		return "", "", err
	}
	var me struct {
		UserID string `json:"user_id"`
	}
	if err := r.get("/api/me", &me); err != nil {
		return "", "", err
	}
	var other string
	for _, t := range tl.Threads {
		if t.ID != threadID || t.Kind != "dm" {
			continue
		}
		for _, m := range t.Members {
			if m != me.UserID {
				other = m
			}
		}
	}
	if other == "" {
		return "", "", fmt.Errorf("not a dm I'm in")
	}
	var rl struct {
		Roster []struct {
			UserID    string `json:"user_id"`
			PublicKey string `json:"public_key"`
			IsAgent   bool   `json:"is_agent"`
		} `json:"roster"`
	}
	if err := r.get("/api/roster", &rl); err != nil {
		return "", "", err
	}
	for _, e := range rl.Roster {
		if e.UserID == other {
			if e.IsAgent {
				return "", "", fmt.Errorf("a bot cannot own bots")
			}
			if e.PublicKey == "" {
				return "", "", fmt.Errorf("owner has no key yet")
			}
			return e.UserID, e.PublicKey, nil
		}
	}
	return "", "", fmt.Errorf("owner not in my roster")
}

// createDM makes the bot↔owner DM as the NEW bot (postThread requires the
// caller among the members) — thread key generated here, wrapped to both.
func createDM(base string, sess *Session, ownerID, ownerPub string) (string, []byte, error) {
	key, err := e2ee.GenerateKey()
	if err != nil {
		return "", nil, err
	}
	keyB64 := e2ee.B64uEncode(key)
	var me struct {
		UserID string `json:"user_id"`
	}
	client := newJSONClient(base)
	if err := client.get("/api/me?token="+sess.Token, &me); err != nil {
		return "", nil, err
	}
	selfWrapped, err := e2ee.WrapThreadKey(keyB64, sess.UserPub)
	if err != nil {
		return "", nil, err
	}
	ownerWrapped, err := e2ee.WrapThreadKey(keyB64, ownerPub)
	if err != nil {
		return "", nil, err
	}
	var out struct {
		ThreadID string `json:"thread_id"`
	}
	err = client.post("/api/threads", map[string]any{
		"token": sess.Token, "kind": "dm",
		"members": []map[string]string{
			{"user_id": me.UserID, "wrapped": selfWrapped},
			{"user_id": ownerID, "wrapped": ownerWrapped},
		},
	}, &out)
	if err != nil {
		return "", nil, err
	}
	return out.ThreadID, key, nil
}

// postEncrypted posts one payload over the REST doorway (no socket needed —
// the factory acts for a bot whose engine isn't up yet).
func postEncrypted(c *jsonClient, token, threadID string, key []byte, payload map[string]any, silent bool) error {
	blob, err := e2ee.EncryptJSON(key, payload)
	if err != nil {
		return err
	}
	return c.post("/api/messages?token="+token,
		map[string]any{"thread_id": threadID, "blob": blob, "silent": silent}, nil)
}
