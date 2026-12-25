// The `lchat bot` subcommand family: the Go bot sidecar (docs/bots.md §
// Direction: a Go sidecar). Distinct from `add-bot` (a router-box control
// command that stands up the Node sidecar): `lchat bot ...` IS the sidecar,
// run wherever the operator wants the bot's keys to live — which need not be
// the server box, since it only ever dials out.

package bot

import (
	"context"
	"flag"
	"fmt"
	"log"
	"os"
	"strings"

	"lchat/internal/buildinfo"
	"lchat/internal/cli"
	"lchat/internal/envvar"
)

func RunCmd(args []string) {
	if len(args) < 1 {
		fmt.Fprintln(os.Stderr, `usage: lchat bot <command>

commands:
  provision   claim an agent invite and write the bot's session file
  invite      mint an agent invite for Claude or Eleven, from anywhere (prints T)
  run         run the live sidecar: connect each identity and follow its recipe
              (command floor + model + connected-services; the standard pair zero-config)`)
		os.Exit(2)
	}
	switch args[0] {
	case "provision":
		runProvision(args[1:])
	case "invite":
		runInvite(args[1:])
	case "announce":
		// Retired: the server announces its own changelog now (internal/messenger/announce.go) —
		// admins get a push and read the notes in the Admin app's update stream.
		cli.Die("bot announce: retired — the server announces release notes itself; see docs/bots.md")
	case "run":
		runSidecar(args[1:])
	default:
		cli.Die("bot: unknown command %q", args[0])
	}
}

// runBotInvite mints one agent invite against an instance's admin API and
// prints the bare invite secret T (what LCHAT_INVITE / LCHAT_ELEVEN_INVITE
// hold) on stdout — nothing else goes to stdout, so it pipes straight into a
// secret store. `add-bot` does the same minting on a router box, where it can
// read the admin token from the instance's env file; this is the off-box
// door, for hosts with no box to stand on (a CARLOS sidecar is configured
// entirely through `carlos env`/`carlos secrets` — deploy/ops-carloku.sh).
// The admin token comes from the environment, never a flag (process table).
func runInvite(args []string) {
	fs := flag.NewFlagSet("bot invite", flag.ExitOnError)
	base := fs.String("base", envvar.Or("LCHAT_BASE", ""), "instance URL (env: LCHAT_BASE)")
	model := fs.String("model", "", "LCHAT_MODEL the bot advertises (optional)")
	_ = fs.Parse(cli.ReorderFlagsFirst(fs, args))
	admin := strings.TrimSpace(os.Getenv("LCHAT_ADMIN_TOKEN"))
	if *base == "" || admin == "" {
		cli.Die("bot invite: set -base (or LCHAT_BASE) and LCHAT_ADMIN_TOKEN")
	}
	var spec IdentitySpec
	switch fs.Arg(0) {
	case "Eleven":
		spec = ElevenIdentity
	case "Claude":
		cli.Die("bot invite: the Claude bot is retired; Eleven is the stock bot now (docs/bots.md § Retired identities)")
	default:
		cli.Die("bot invite: name the identity — Eleven")
	}
	t, err := MintAgentInvite(strings.TrimRight(*base, "/"), admin, spec.Label, spec.Desc, *model)
	if err != nil {
		cli.Die("bot invite: %v", err)
	}
	fmt.Println(t)
}

// runBotRun is the live runtime (agent/runtime.mjs's core in Go): connect over
// WebSocket as one or more provisioned identities and run each one's recipe
// (docs/bot-recipes.md) — behaviour as data from a bounded trigger→action
// palette. A bot with no recipe file gets the default: answer the
// deterministic command floor when addressed, exactly what the Node sidecar
// does with no ANTHROPIC_API_KEY. The model layer plugs into the same seam
// next (docs/bots.md).
//
// One process, many bots: each session file on the command line becomes one
// identity with its own connection and recipe (<session>.recipe.json), so a
// single `lchat bot run` replaces a whole sidecar's worth of Node.
func runSidecar(args []string) {
	fs := flag.NewFlagSet("bot run", flag.ExitOnError)
	base := fs.String("base", envvar.Or("LCHAT_BASE", ""), "instance URL (env: LCHAT_BASE)")
	_ = fs.Parse(cli.ReorderFlagsFirst(fs, args))

	// A CARLOS sidecar of the shared bots app works out its own space from its
	// name (sidecar_carlos.go); explicit env still wins.
	sc, isSidecar := carlosSidecarDefaults(os.Getenv)
	if isSidecar && *base == "" {
		*base = sc.base
	}
	if *base == "" {
		cli.Die("bot run: set -base (or LCHAT_BASE) to your instance URL")
	}
	// 🤖 `ops carloku deploy` reads this to tell which release a bot is running:
	// a sidecar has no address to ask (deploy/ops-carloku.sh, sidecar_build).
	log.Printf("bot run: build %s", buildinfo.Version)
	ids := identities(fs.Args(), os.Getenv, sc)
	// A bad provider config drops to the deterministic floor rather than exiting:
	// welcomes and commands keep working, and this line says why replies stopped.
	aiKey, aiErr := AIKeyFromEnv()
	if aiErr != nil {
		log.Printf("bot: model replies off: %v", aiErr)
	} else if aiKey != "" {
		log.Printf("bot: model provider %s", AIProviderSummary())
	}
	var engines []*Engine
	for _, id := range ids {
		sess, err := EnsureSession(strings.TrimRight(*base, "/"), id.path, id.invite, id.name, log.Printf)
		if err != nil {
			cli.Die("bot run: %v", err)
		}
		if sess == nil && id.optional {
			log.Printf("bot run: no %s session and no invite for it — this space doesn't have that bot; skipping", id.name)
			continue
		}
		if sess == nil {
			cli.Die("bot run: no session at %s — provision it first (lchat bot provision, or set the matching invite env var)", id.path)
		}
		path := id.path
		if sess.Name == "Announcer" {
			// The Announcer is retired (the server announces its own changelog —
			// internal/messenger/announce.go). Running this identity under the default message recipe
			// would turn the old write-only bot into a responder, so skip it; the
			// operator should remove the member from the roster when convenient.
			log.Printf("bot run: %s: the Announcer is retired — skipping this identity (remove it from the roster; see docs/bots.md)", path)
			continue
		}
		if id.stock && sess.Name == "Claude" {
			// The stock Claude bot is retired: Eleven answers general questions
			// too, on whichever model provider the sidecar uses. Its member stays
			// on the roster, inert, until an admin removes it (that deletes its
			// messages, so it's the admin's call) — docs/bots.md § Retired
			// identities. A session named on the command line still runs: that's
			// an operator's own bot, whatever it's called.
			log.Printf("bot run: %s: the Claude bot is retired — skipping this identity (docs/bots.md § Retired identities)", path)
			continue
		}
		// A broken recipe stops the bot (fail closed) — silently falling back
		// to the default would run behaviour the operator didn't write.
		recipe, err := LoadRecipe(RecipePathFor(path))
		if err != nil {
			cli.Die("bot run: %v", err)
		}
		if recipe == nil {
			// No recipe file → the built-in default, so the standard pair
			// (Claude / Eleven) deploys with zero config.
			recipe = DefaultRecipe()
		} else {
			log.Printf("bot run: %s follows %s%s", sess.Name, RecipePathFor(path),
				map[bool]string{true: " (watches every message)", false: ""}[recipe.Watches()])
		}
		eng := &Engine{
			Base:        strings.TrimRight(*base, "/"),
			Session:     sess,
			SessionPath: path,
			Recipe:      recipe,
			// With a key the bots upgrade to conversational AI (and badge AI);
			// without one they run the deterministic floor and badge BOT.
			AIKey: aiKey,
			Logf:  log.Printf,
		}
		engines = append(engines, eng)
	}
	// Elect the CHARTER HOST — the one identity that runs member bots
	// (docs/member-bots.md). Exactly one per sidecar, or every charter would
	// fire once per identity. Eleven when present (the builder members
	// already ask for things); otherwise the first identity.
	host := 0
	for i, eng := range engines {
		if eng.Session.Name == "Eleven" {
			host = i
			break
		}
	}
	for i, eng := range engines {
		eng.Charters = i == host
		if eng.Charters {
			log.Printf("bot run: %s hosts member bots", eng.Session.Name)
		}
		go func(eng *Engine) {
			if err := eng.Run(context.Background()); err != nil {
				log.Printf("bot run: %s: %v", eng.Session.Name, err)
			}
		}(eng)
	}
	if len(engines) == 0 {
		cli.Die("bot run: no identity to run at %s — no session and no invite for any of them (retired identities don't count)", *base)
	}
	log.Printf("bot run: %d identity(ies) connecting to %s", len(engines), *base)
	select {} // run until killed; each runtime reconnects on its own
}

// Each identity pairs a session path with the one-time invite that can
// mint it: a fresh sidecar self-provisions on first boot (#806) instead of
// crash-looping until an operator runs `bot provision` by hand — the
// behavior add-bot and the activator co-spawn were written to rely on.
type identity struct {
	path   string
	invite string // one-time agent invite; consulted only when the session is absent
	name   string // identity name stamped into a self-provisioned session
	// optional: the path came from a CARLOS sidecar's own derivation,
	// which always names both identities. One with neither a session nor
	// an invite is simply not this space's (an AI opt-in provisions
	// Eleven alone), so it is skipped rather than fatal.
	optional bool
	// stock: sourced from the sidecar's env slots rather than the command
	// line, so a retired stock identity found there (the Claude bot) is skipped.
	stock bool
}

// agentNameOr is a hand-run bot's name: LCHAT_AGENT_NAME, else a generic one.
func agentNameOr(getenv func(string) string) string {
	if n := strings.TrimSpace(getenv("LCHAT_AGENT_NAME")); n != "" {
		return n
	}
	return "Assistant"
}

// botIdentities works out which identities a `bot run` hosts: the sessions on
// its command line, else the stock slots of the sidecar's env (or a CARLOS
// sidecar's own derivation, sc). Pure, so the retirement rules are testable.
func identities(args []string, getenv func(string) string, sc carlosSidecar) []identity {
	var ids []identity
	if len(args) > 0 {
		for _, p := range args {
			ids = append(ids, identity{path: p})
		}
		if len(ids) == 1 {
			// A lone hand-run session may still self-provision, matching the
			// Node reference sidecar (it redeems LCHAT_INVITE on first boot).
			ids[0].invite = getenv("LCHAT_INVITE")
			ids[0].name = agentNameOr(getenv)
		}
	} else {
		// No sessions on the command line: source them from the env the sidecar
		// unit provides, running whichever identities are set — so the generic
		// lchat-bot@.service template needs no per-host args, and a full pair or an
		// Eleven-only box both work. Falls back to a lone session.json for a
		// hand-run bot with nothing set. (LCHAT_SESSION was the stock Claude
		// bot's slot; it now holds a bot of the operator's own, named by
		// LCHAT_AGENT_NAME, and a Claude session found there is skipped by name
		// below. LCHAT_ANNOUNCER_SESSION stays listed so a pre-retirement
		// EnvironmentFile still resolves; that session is skipped by name too,
		// and never self-provisioned. A CARLOS sidecar derives Eleven alone.)
		for _, src := range []struct{ session, invite, name, scSession, scInvite string }{
			{"LCHAT_SESSION", "LCHAT_INVITE", agentNameOr(getenv), "", ""},
			{"LCHAT_ELEVEN_SESSION", "LCHAT_ELEVEN_INVITE", "Eleven", sc.elevenSes, sc.elevenInv},
			{"LCHAT_ANNOUNCER_SESSION", "", "Announcer", "", ""},
		} {
			p := strings.TrimSpace(getenv(src.session))
			optional := false
			if p == "" {
				p = src.scSession // a CARLOS sidecar's own database (sidecar_carlos.go)
				optional = p != ""
			}
			if p != "" {
				var invite string
				if src.invite != "" {
					invite = getenv(src.invite)
				}
				if invite == "" {
					invite = src.scInvite
				}
				ids = append(ids, identity{path: p, invite: invite, name: src.name, optional: optional, stock: true})
			}
		}
		if len(ids) == 0 {
			ids = []identity{{path: "session.json", invite: getenv("LCHAT_INVITE"), name: agentNameOr(getenv)}}
		}
	}
	return ids
}

func runProvision(args []string) {
	fs := flag.NewFlagSet("bot provision", flag.ExitOnError)
	base := fs.String("base", envvar.Or("LCHAT_BASE", ""), "instance URL, e.g. https://chat.example.com (env: LCHAT_BASE)")
	session := fs.String("session", envvar.Or("LCHAT_SESSION", "session.json"), "session file to write (env: LCHAT_SESSION)")
	name := fs.String("name", envvar.Or("LCHAT_AGENT_NAME", "Assistant"), "bot name for the session file (env: LCHAT_AGENT_NAME)")
	_ = fs.Parse(cli.ReorderFlagsFirst(fs, args))

	if *base == "" {
		cli.Die("bot provision: set -base (or LCHAT_BASE) to your instance URL")
	}
	// The invite fragment is a secret, so read it from the environment only (a
	// flag would leak it into the process table + shell history) — same rule as
	// ANTHROPIC_API_KEY in add-bot.
	fragment := strings.TrimSpace(os.Getenv("LCHAT_INVITE"))
	if fragment == "" {
		cli.Die("bot provision: set LCHAT_INVITE to the #fragment of a /join/... link (mint an agent invite in the admin console)")
	}
	if existing, err := LoadSession(*session); err != nil {
		cli.Die("bot provision: %v", err)
	} else if existing != nil {
		cli.Die("bot provision: already provisioned (%s) — delete it to re-provision", *session)
	}

	s, err := Provision(*base, fragment, *name)
	if err != nil {
		cli.Die("bot provision: %v", err)
	}
	if err := s.Save(*session); err != nil {
		cli.Die("bot provision: %v", err)
	}
	fmt.Printf("Provisioned %q. Session written to %s — it holds the bot's private key; keep it secret, back it up.\n", *name, *session)
	fmt.Println("Now add the bot to a group, or start a DM with it from the app.")
}
