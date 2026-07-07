// The `lchat bot` subcommand family: the Go bot sidecar (docs/bots.md §
// Direction: a Go sidecar). Distinct from `add-bot` (a router-box control
// command that stands up the Node sidecar): `lchat bot ...` IS the sidecar,
// run wherever the operator wants the bot's keys to live — which need not be
// the server box, since it only ever dials out.
package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"os"
	"strings"

	"lchat/internal/bot"
)

func runBotCmd(args []string) {
	if len(args) < 1 {
		fmt.Fprintln(os.Stderr, `usage: lchat bot <command>

commands:
  provision   claim an agent invite and write the bot's session file
  announce    post new changelog entries to the bot's threads (the Announcer)
  run         run the live sidecar: connect each identity and follow its recipe
              (command floor + model + connected-services; the standard trio zero-config)`)
		os.Exit(2)
	}
	switch args[0] {
	case "provision":
		runBotProvision(args[1:])
	case "announce":
		runBotAnnounce(args[1:])
	case "run":
		runBotRun(args[1:])
	default:
		die("bot: unknown command %q", args[0])
	}
}

// runBotAnnounce is the Announcer (agent/announcer.mjs in Go): one tick by
// default (cron-friendly), a poll loop with -poll. Env names match the Node
// sidecar's so a systemd unit can swap implementations without edits; the
// session, state file, and invite flow are all Node-compatible too, so the Go
// announcer takes over an existing one's identity and memory in place.
func runBotAnnounce(args []string) {
	fs := flag.NewFlagSet("bot announce", flag.ExitOnError)
	base := fs.String("base", envOr("LCHAT_BASE", ""), "instance URL (env: LCHAT_BASE)")
	session := fs.String("session", envOr("LCHAT_ANNOUNCER_SESSION", "announcer-session.json"), "session file (env: LCHAT_ANNOUNCER_SESSION)")
	name := fs.String("name", envOr("LCHAT_ANNOUNCER_NAME", "Announcer"), "bot name (env: LCHAT_ANNOUNCER_NAME)")
	poll := fs.Duration("poll", 0, "poll interval, e.g. 5m; 0 runs exactly one tick and exits")
	_ = fs.Parse(reorderFlagsFirst(fs, args))

	if *base == "" {
		die("bot announce: set -base (or LCHAT_BASE) to your instance URL")
	}
	sess, err := bot.LoadSession(*session)
	if err != nil {
		die("bot announce: %v", err)
	}
	if sess == nil {
		// First boot: self-provision from the announcer's invite, like the Node
		// sidecar. Env-only for the same secrecy reason as `bot provision`.
		fragment := strings.TrimSpace(os.Getenv("LCHAT_ANNOUNCER_INVITE"))
		if fragment == "" {
			die("bot announce: no session at %s and no LCHAT_ANNOUNCER_INVITE set", *session)
		}
		if sess, err = bot.Provision(*base, fragment, *name); err != nil {
			die("bot announce: %v", err)
		}
		if err := sess.Save(*session); err != nil {
			die("bot announce: %v", err)
		}
		log.Printf("announcer: provisioned %q (session %s)", *name, *session)
	}

	a := &bot.Announcer{
		Base:      strings.TrimRight(*base, "/"),
		Session:   sess,
		StatePath: bot.StatePathFor(*session),
		Logf:      log.Printf,
	}
	if *poll <= 0 {
		if err := a.Tick(); err != nil {
			die("bot announce: %v", err)
		}
		return
	}
	a.Run(context.Background(), *poll)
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
func runBotRun(args []string) {
	fs := flag.NewFlagSet("bot run", flag.ExitOnError)
	base := fs.String("base", envOr("LCHAT_BASE", ""), "instance URL (env: LCHAT_BASE)")
	dir := fs.String("dir", envOr("LCHAT_BOT_DIR", ""), "run every *.session.json in a directory and watch for new ones — member-made bots land here (env: LCHAT_BOT_DIR)")
	_ = fs.Parse(reorderFlagsFirst(fs, args))

	if *base == "" {
		die("bot run: set -base (or LCHAT_BASE) to your instance URL")
	}
	// Directory mode: the supervisor owns the fleet — the standard identities
	// get the builder (member bots are created by dropping session files here),
	// member bots run their charters, and charter revisions restart engines in
	// place. One process, however many bots the members dream up.
	if *dir != "" {
		if len(fs.Args()) > 0 {
			die("bot run: -dir and explicit session files are mutually exclusive")
		}
		sv := &bot.Supervisor{
			Base:  strings.TrimRight(*base, "/"),
			Dir:   *dir,
			AIKey: strings.TrimSpace(os.Getenv("ANTHROPIC_API_KEY")),
			Logf:  log.Printf,
		}
		log.Printf("bot run: supervising %s against %s", *dir, *base)
		if err := sv.Run(context.Background()); err != nil && err != context.Canceled {
			die("bot run: %v", err)
		}
		return
	}
	paths := fs.Args()
	if len(paths) == 0 {
		paths = []string{envOr("LCHAT_SESSION", "session.json")}
	}
	for _, path := range paths {
		sess, err := bot.LoadSession(path)
		if err != nil {
			die("bot run: %v", err)
		}
		if sess == nil {
			die("bot run: no session at %s — provision it first (lchat bot provision)", path)
		}
		// A broken recipe stops the bot (fail closed) — silently falling back
		// to the default would run behaviour the operator didn't write.
		recipe, err := bot.LoadRecipe(bot.RecipePathFor(path))
		if err != nil {
			die("bot run: %v", err)
		}
		if recipe == nil {
			// No recipe file → the built-in for this identity, so the standard
			// trio (Claude / Eleven / Announcer) deploys with zero config.
			recipe = bot.DefaultRecipeFor(sess.Name)
		} else {
			log.Printf("bot run: %s follows %s%s", sess.Name, bot.RecipePathFor(path),
				map[bool]string{true: " (watches every message)", false: ""}[recipe.Watches()])
		}
		eng := &bot.Engine{
			Base:        strings.TrimRight(*base, "/"),
			Session:     sess,
			SessionPath: path,
			Recipe:      recipe,
			// With a key the bots upgrade to conversational AI (and badge AI);
			// without one they run the deterministic floor and badge BOT.
			AIKey: strings.TrimSpace(os.Getenv("ANTHROPIC_API_KEY")),
			Logf:  log.Printf,
		}
		go func() {
			if err := eng.Run(context.Background()); err != nil {
				log.Printf("bot run: %s: %v", sess.Name, err)
			}
		}()
	}
	log.Printf("bot run: %d identity(ies) connecting to %s", len(paths), *base)
	select {} // run until killed; each runtime reconnects on its own
}

func runBotProvision(args []string) {
	fs := flag.NewFlagSet("bot provision", flag.ExitOnError)
	base := fs.String("base", envOr("LCHAT_BASE", ""), "instance URL, e.g. https://chat.example.com (env: LCHAT_BASE)")
	session := fs.String("session", envOr("LCHAT_SESSION", "session.json"), "session file to write (env: LCHAT_SESSION)")
	name := fs.String("name", envOr("LCHAT_AGENT_NAME", "Claude"), "bot name for the session file (env: LCHAT_AGENT_NAME)")
	_ = fs.Parse(reorderFlagsFirst(fs, args))

	if *base == "" {
		die("bot provision: set -base (or LCHAT_BASE) to your instance URL")
	}
	// The invite fragment is a secret, so read it from the environment only (a
	// flag would leak it into the process table + shell history) — same rule as
	// ANTHROPIC_API_KEY in add-bot.
	fragment := strings.TrimSpace(os.Getenv("LCHAT_INVITE"))
	if fragment == "" {
		die("bot provision: set LCHAT_INVITE to the #fragment of a /join/... link (mint an agent invite in the admin console)")
	}
	if existing, err := bot.LoadSession(*session); err != nil {
		die("bot provision: %v", err)
	} else if existing != nil {
		die("bot provision: already provisioned (%s) — delete it to re-provision", *session)
	}

	s, err := bot.Provision(*base, fragment, *name)
	if err != nil {
		die("bot provision: %v", err)
	}
	if err := s.Save(*session); err != nil {
		die("bot provision: %v", err)
	}
	fmt.Printf("Provisioned %q. Session written to %s — it holds the bot's private key; keep it secret, back it up.\n", *name, *session)
	fmt.Println("Now add the bot to a group, or start a DM with it from the app.")
}
