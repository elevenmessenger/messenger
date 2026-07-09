package bot

import (
	"os"
	"time"

	"lchat/integrations"
	"lchat/internal/e2ee"
)

// Connected-services capability ops (docs/connected-services.md): the Go port
// of runtime.mjs's handleConnect / handleOAuthExchange. These are protocol
// plumbing, not chat behaviour — they run regardless of the bot's recipe or
// whether it has a model brain, so the runtime routes connect.* payloads here
// directly (before the recipe Handler ever sees them).
//
// The trust story is the whole point: a member seals a time-boxed grant to
// THIS bot's public key; we open it with our own private key (a grant sealed
// to a different bot won't open, so we stay silent), act once, and drop the
// token. The lchat server only ever relays the sealed blobs.

// connectConfig is read from the same env the Node sidecar uses. The broker
// holds DNSimple's client_secret; unset, the OAuth exchange can't run (but
// grant-based ops still can, since those carry their own token).
type connectConfig struct {
	brokerURL   string
	brokerToken string
	dnsimple    *dnsimpleClient
}

// defaultBrokerURL is the shared connect broker; an instance sets only its
// per-instance LCHAT_CONNECT_BROKER_TOKEN, so the URL defaults here (matching
// the Node runtime, which defaults it inline). Override with
// LCHAT_CONNECT_BROKER_URL for a self-hosted broker.
const defaultBrokerURL = "https://connect.elevenmessenger.com"

// maxOpResultBytes caps one registry-op result: it must fit inside a single
// encrypted message (maxBlobBytes, 64 KB ciphertext), and base64 costs 4/3 —
// 40 KB of result is ~54 KB encrypted, leaving envelope headroom. Manifests
// keep real results below this via `pick` (a 100-repo GitHub page projects to
// ~26 KB).
const maxOpResultBytes = 40 << 10

func loadConnectConfig() *connectConfig {
	brokerURL := os.Getenv("LCHAT_CONNECT_BROKER_URL")
	if brokerURL == "" {
		brokerURL = defaultBrokerURL
	}
	return &connectConfig{
		brokerURL:   brokerURL,
		brokerToken: os.Getenv("LCHAT_CONNECT_BROKER_TOKEN"),
		dnsimple:    newDNSimpleClient(os.Getenv("LCHAT_DNSIMPLE_BASE")),
	}
}

// connectPayload is the decrypted shape of a connect.op / connect.oauth message.
type connectPayload struct {
	Type    string            `json:"type"`
	Service string            `json:"service"`
	Op      string            `json:"op"`
	Domain  string            `json:"domain"`
	Args    map[string]string `json:"args"`  // registry-op arguments (integrations.Execute validates them)
	Grant   string            `json:"grant"` // sealed to this bot: {service, token, exp, access}
	RID     string            `json:"rid"`   // request id for a requestData round-trip
	Code    string            `json:"code"`  // OAuth
	State   string            `json:"state"` // OAuth
	UID     string            `json:"uid"`   // sender's user id (to seal the token back)
	Name    string            `json:"name"`
}

// grant is what a member sealed to the bot for one capability op.
type grant struct {
	Service string `json:"service"`
	Token   string `json:"token"`
	Exp     int64  `json:"exp"`    // unix millis; 0 = no expiry
	Access  string `json:"access"` // "read" | "write"; empty = legacy grant, read-only
}

// handleConnect runs a capability op against a sealed grant. It replies ONLY
// with a non-rendering connect.result (matched by rid) — the DNSimple app
// renders the data itself, so a capability op is never visible as a bot chat
// message. A rid-less op (fire-and-forget) gets no reply.
func (r *Runtime) handleConnect(threadID string, key []byte, p *connectPayload) {
	var g grant
	if e2ee.OpenSealed(p.Grant, r.Session.UserPriv, &g) != nil {
		return // not sealed to us — silently ignore (it isn't ours)
	}
	reply := func(result map[string]any) {
		if p.RID == "" {
			return
		}
		out := map[string]any{"type": "connect.result", "service": p.Service, "op": p.Op, "rid": p.RID, "ts": time.Now().UnixMilli()}
		for k, v := range result {
			out[k] = v
		}
		if err := r.sendPayload(threadID, key, out); err != nil {
			r.logf("connect.result: %v", err)
		}
	}
	if g.Exp != 0 && g.Exp < time.Now().UnixMilli() {
		reply(map[string]any{"error": "That authorization expired — try again."})
		return
	}
	// Registry-driven path: any service/op pair the integrations registry
	// declares runs through the pinned executor. Anything else falls through
	// to the legacy dnsimple-only path below — deliberately including the
	// legacy op id "list", which the dnsimple manifest does NOT declare (its
	// op is "domains.list"), so existing DNSimple-app clients keep working.
	if m := integrations.MustRegistry().Get(p.Service); m != nil {
		if op := m.Op(p.Op); op != nil {
			if g.Service != p.Service {
				reply(map[string]any{"error": "That authorization is for \"" + g.Service + "\", not " + p.Service + "."})
				return
			}
			// A read grant cannot run a write op: the member scoped what they
			// consented to, and an empty access is a legacy (read) grant.
			if op.Access == "write" && g.Access != "write" {
				reply(map[string]any{"error": "That authorization is read-only."})
				return
			}
			data, err := integrations.Execute(m, p.Op, p.Args, g.Token)
			if err != nil {
				reply(map[string]any{"error": err.Error()})
				return
			}
			// An op result rides inside ONE encrypted message (64 KB blob cap,
			// hub.go), so cap what one op can push into a thread. Truncating
			// would hand the app broken JSON — refuse honestly instead; ops
			// bound their responses with the manifest's `pick` projection.
			if len(data) > maxOpResultBytes {
				reply(map[string]any{"error": "That result is too large to bring into the chat — narrow the request."})
				return
			}
			reply(map[string]any{"data": data})
			return
		}
	}
	if g.Service != "dnsimple" {
		reply(map[string]any{"error": "Can't act on \"" + g.Service + "\" yet."})
		return
	}
	if p.Op != "list" {
		reply(map[string]any{"error": "Unknown action \"" + p.Op + "\"."})
		return
	}
	domains, err := r.connect.dnsimple.listDomains(g.Token)
	if err != nil {
		reply(map[string]any{"error": err.Error()})
		return
	}
	reply(map[string]any{"domains": domains})
}

// handleOAuthExchange finishes the confidential OAuth dance for any service
// the broker has an app for: run the broker exchange (no secret on this
// host), seal the token to the MEMBER's public key so only they can open it,
// hand it straight back, and keep no copy. The service must be a registry
// service (or legacy dnsimple) — the broker refuses anything it has no app
// for regardless.
func (r *Runtime) handleOAuthExchange(threadID string, key []byte, p *connectPayload) {
	if p.Service == "" {
		return
	}
	name := p.Service
	if m := integrations.MustRegistry().Get(p.Service); m != nil {
		name = m.Name
	} else if p.Service != "dnsimple" {
		return // not a service we know — stay silent (it isn't ours)
	}
	token, err := exchangeViaBroker(p.Service, p.Code, p.State, r.connect.brokerURL, r.connect.brokerToken)
	if err != nil {
		r.logf("connect: %s exchange failed: %v", p.Service, err)
		r.postReply(threadID, key, Reply{Text: "Couldn't finish connecting " + name + ": " + err.Error()})
		return
	}
	pub := r.senderPublicKey(p.UID)
	if pub == "" {
		r.postReply(threadID, key, Reply{Text: "Connected, but I couldn't find your key to hand it back — try again."})
		return
	}
	sealed, err := e2ee.SealForPub(pub, map[string]string{"secret": token})
	if err != nil {
		r.logf("connect: seal token: %v", err)
		return
	}
	if err := r.sendPayload(threadID, key, map[string]any{
		"type": "connect.token", "service": p.Service, "sealed": sealed, "name": r.Session.Name, "ts": time.Now().UnixMilli(),
	}); err != nil {
		r.logf("connect.token: %v", err)
	}
}

// senderPublicKey looks up a roster member's public key by user id (to seal the
// OAuth token back to them).
func (r *Runtime) senderPublicKey(uid string) string {
	if uid == "" {
		return ""
	}
	var rl struct {
		Roster []struct {
			UserID    string `json:"user_id"`
			PublicKey string `json:"public_key"`
		} `json:"roster"`
	}
	if err := r.get("/api/roster", &rl); err != nil {
		r.logf("connect: roster: %v", err)
		return ""
	}
	for _, e := range rl.Roster {
		if e.UserID == uid {
			return e.PublicKey
		}
	}
	return ""
}
