// 🤖 Package lchat holds the files the server binary carries inside it. Go's
// embed cannot reach a parent directory, so the embeds live here at the
// module root, beside web/, changelog/, docs/, tools/ and deploy/. The
// messenger (internal/messenger) serves the web app, changelog and app
// guide; `lchat bootstrap` (internal/fleet) installs the units, scripts and
// status pages. The command is cmd/lchat.
package lchat

import "embed"

// Web is the browser app: the HTML pages and every static file.
//
//go:embed web/pages/*.html web/static/*
var Web embed.FS

// Changelog ships inside the binary: one short, user-facing entry per file,
// named <date>-<slug>.md so filename order is announcement order. The deploy
// announcer bot (agent/announcer.mjs) polls /api/changelog and posts entries it
// hasn't seen — "what just shipped" needs no external service, no repo
// credential, and no operator machine: it travels with the deploy itself.
//
//go:embed changelog/*.md
var Changelog embed.FS

// AppGuide is the mini-app authoring guide, served as plain markdown at
// /api/app-guide — so a member can point any LLM at that URL and have it
// learn how to build an app for this instance, with no repo checkout. The
// static checker the guide's delivery step points at rides along the same
// way (GET /api/check-app.mjs), so an author without the repo can still run it.
//
//go:embed docs/building-apps.md docs/building-member-apps.md tools/check-app.mjs
var AppGuide embed.FS

// The systemd units ship inside the binary (source of truth: deploy/systemd), so
// `lchat bootstrap` can provision a fresh box with no separate files to copy.
//
//go:embed deploy/systemd/lchat-router.service
var UnitRouter string

//go:embed deploy/systemd/lchat@.service
var UnitInstance string

//go:embed deploy/systemd/lchat-bot@.service
var UnitBot string

// The webhook-ingest sidecar (incoming webhooks, docs/webhooks.md). Installs
// everywhere like the bot template; a host only runs one after `add-hooks`
// stages its /data/<host>-hooks.env and enables the unit.
//
//go:embed deploy/systemd/lchat-hooks@.service
var UnitHooks string

// The push relay + home server are optional sibling services (one each per box).
// Their units install alongside the rest but stay inert until enabled with a
// /data/{push,home}.env present, so a box that runs neither is unaffected.
//
//go:embed deploy/systemd/lchat-push.service
var UnitPush string

//go:embed deploy/systemd/lchat-home.service
var UnitHome string

// The connect broker (OAuth relay, docs/integrations.md) is the third sibling
// service; like push/home it installs everywhere and stays inert until an
// operator stages /data/connect.env and enables it. This unit was hand-made on
// the box before it lived here — keep the two in step.
//
//go:embed deploy/systemd/lchat-connect.service
var UnitConnect string

// The links redirector (11ch.at short links, issue #905) is also a sibling
// service, but unlike push/home it's a subcommand of this same binary, not a
// separate one, and holds no secrets or database. The unit installs
// everywhere; only the box declared the short-link apex actually RUNS it
// (`bootstrap --links-apex <host>`, converged from the registry thereafter —
// see syncLinks). Exactly one box in a fleet is the apex, so every other box
// keeps the unit written and disabled.
//
//go:embed deploy/systemd/lchat-links.service
var UnitLinks string

// The control daemon + cloud provisioner (self-serve space creation — see
// docs/cloud-provisioner.md). Like push/home they install everywhere but stay
// inert: controld needs an operator enable (its token file is minted below);
// cloud additionally needs /data/cloud.env.
//
//go:embed deploy/systemd/lchat-control.service
var UnitControl string

//go:embed deploy/systemd/lchat-cloud.service
var UnitCloud string

// The trial-tunnel gateway (`lchat try` — see docs/tunnel-try.md). Installs
// everywhere, stays inert until enabled; it only matters on a box that fronts
// a wildcard domain.
//
//go:embed deploy/systemd/lchat-tunnel.service
var UnitTunnel string

// The public-web fetch service (`lchat fetch run` — see docs/fetch.md). Installs
// everywhere, stays inert until an operator enables it and fronts it with
// `add-service`; instances opt in by pointing LCHAT_FETCH_URL at that route.
//
//go:embed deploy/systemd/lchat-fetch.service
var UnitFetch string

// The auto-updater (internal/fleet/updater.go): a root oneshot fired hourly by its timer.
// Enabled by bootstrap — a pass with no reachable release feed is a no-op, so
// it's safe everywhere, and a box provisioned tomorrow auto-updates without a
// runbook step anyone has to remember.
//
//go:embed deploy/systemd/lchat-update.service
var UnitUpdate string

//go:embed deploy/systemd/lchat-update.timer
var UnitUpdateTimer string

// 🤖 ServerSemver is the human version of this build, the one the release feed
// stamps beside its id (deploy/release-server.sh). A space that stays on its
// major version needs to know which that is.
//
//go:embed deploy/SERVER_SEMVER
var ServerSemver string

// The public status collectors (docs/status.md): two root oneshots, each fired
// by a 5-minute timer — the SSH access ledger and the fleet hardening posture.
// They ride the binary (source: deploy/) for the same reason the units do:
// with the fleet hardened (operator SSH over WireGuard only, root login off,
// /opt/lchat + /etc/systemd/system root-owned) there's no root shell to scp
// them onto a box, so the binary must place them itself. See installCollectors.
//
//go:embed deploy/ssh-ledger-collect.sh
var ScriptSSHLedger string

//go:embed deploy/hardening-posture.sh
var ScriptHardening string

// The main publish collector (fleet + books + the viewer-page uploads) rides
// the binary too, for the same no-root-scp reason — so its per-page upload set
// stays reconciled with main on every `bootstrap --collectors-only`, instead of
// drifting stale on the box (which is how funding/roadmap uploads went missing).
// Only the SCRIPT is embedded; its 5-minute timer is installed separately by the
// script's own `install` verb (docs/status.md), which bootstrap leaves alone.
//
//go:embed deploy/status-publish.sh
var ScriptStatusPublish string

//go:embed deploy/systemd/lchat-ssh-ledger.service
var UnitSSHLedger string

//go:embed deploy/systemd/lchat-ssh-ledger.timer
var UnitSSHLedgerTimer string

//go:embed deploy/systemd/lchat-hardening.service
var UnitHardening string

//go:embed deploy/systemd/lchat-hardening.timer
var UnitHardeningTimer string

// StatusPages carries the static status viewer pages the box collectors
// upload: the .html, the shared status.css, and the static page scripts: the
// shared masthead+nav builder (status-nav.js — every page mounts it;
// forgetting it here renders the whole family navless, hence the bootstrap
// test) and the funding page's normative waterfall.js.
// The JSON those pages fetch (fleet, carbon, ssh, hardening, contributors, …)
// is collector- and operator-generated and lives mutably on the box, so it is
// deliberately NOT embedded: baking it in would clobber live data with a stale
// snapshot on every deploy.
//
//go:embed web/status/*.html web/status/status.css web/status/status-nav.js web/status/waterfall.js
var StatusPages embed.FS
