// 🤖 Package lchat holds the files the server binary carries inside it. Go's
// embed cannot reach a parent directory, so the embeds live here at the
// module root, beside web/, changelog/, docs/ and tools/; the code that
// serves them is internal/messenger, and the command is cmd/lchat.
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
