package messenger

// Member-built mini-apps: apps written BY members (usually by asking a bot —
// see docs/member-apps.md), as opposed to the admin-installed custom_apps.
// The two tiers differ in trust, and everything here follows from that:
//
//   - custom_apps are CODE the admin chose to ship: plaintext, served as ES
//     modules, run in the page with full trust (customapps.go).
//   - member_apps are USER CONTENT: the { source, manifest } document is
//     encrypted under the instance key before it reaches us, stored as an
//     opaque blob under a random id, and NEVER served as an executable. The
//     client decrypts it and runs it only inside an opaque-origin sandboxed
//     iframe (web/static/sandbox.js) — the code can't touch keys, tokens,
//     the page DOM, or the network.
//
// So the server learns nothing about a member app beyond (random id, author,
// owner, size, times) — the same class of metadata a message row leaks; owner is
// the member id the app belongs to, so the app is manageable by the person it was
// built for. Deploying and listing are member-token-gated; overwriting is
// author-or-owner (or an agent acting for that same recorded owner); deleting
// is author-or-owner-or-admin, the moderation lever
// ("an admin can pull any member app without being able to read it").

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"regexp"
	"strings"
	"sync"

	"lchat"
	"lchat/internal/httpjson"
)

// memberAppID is the deploy slug: client-minted, random, and meaningless by
// design (an app's real name lives inside the encrypted blob). The pattern is
// strict enough to double as an injection/path guard.
var memberAppID = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{5,47}$`)

const (
	// maxMemberAppBytes caps one encrypted { source, manifest } blob. Mini-apps
	// are single files (the largest compiled-in one is ~100 KB); base64 plus
	// encryption overhead still fits comfortably in 1 MB.
	maxMemberAppBytes = 1 << 20
	// maxMemberApps bounds the table so the endpoint can't be used as bulk
	// storage. Generous: it's a cap per *instance*, and instances are small
	// groups.
	maxMemberApps = 200
	// maxMemberAppsPerAuthor keeps one member from occupying the whole global
	// cap and locking everyone else out — a fairness bound within the global one.
	maxMemberAppsPerAuthor = 40
)

// listMemberAppsHandler returns every deployed member app, encrypted blobs
// included — clients decrypt with the instance key and register each app in
// the sandbox at boot. Member-token-gated: unlike the custom-app manifest
// (plaintext names ≈ branding), these blobs are member content, so only
// members may fetch them, exactly like messages.
func (s *Server) listMemberAppsHandler(w http.ResponseWriter, r *http.Request) {
	if !s.tokenOK(r.URL.Query().Get("token")) {
		httpjson.Error(w, http.StatusForbidden, "invalid token")
		return
	}
	apps, err := s.db.listMemberApps()
	if err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	httpjson.Write(w, http.StatusOK, map[string]any{"apps": apps})
}

// putMemberAppHandler deploys (or updates) a member app. Any member may deploy a
// new id; only the app's author, its owner, or an agent asserting that same
// owner may overwrite an existing one — an app someone relies on can't be
// swapped out from under them by a third party. (Admins moderate by deletion,
// not by overwrite: they can't author content they can't read.)
//
// owner_id lets a deploy record who the app belongs to. A regular member can only
// deploy apps owned by themselves (no spoofing); an AGENT may set it to the
// member it's building for, so a bot-built app is owned+manageable by that member
// even though the bot deployed it. Ownership is set at creation and preserved
// across updates (it never transfers via an overwrite).
func (s *Server) putMemberAppHandler(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if !memberAppID.MatchString(id) {
		httpjson.Error(w, http.StatusBadRequest, "app id must be 6-48 lowercase letters, digits, and dashes")
		return
	}
	var body struct {
		Token   string `json:"token"`
		Blob    string `json:"blob"`
		OwnerID string `json:"owner_id"`
		BasedOn int    `json:"based_on"` // on a revert: the version this code came from
	}
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, maxMemberAppBytes+4096)).Decode(&body) != nil {
		httpjson.Error(w, http.StatusBadRequest, "bad request")
		return
	}
	uid, ok := s.db.deviceTokenUser(body.Token)
	if !ok {
		httpjson.Error(w, http.StatusForbidden, "invalid token")
		return
	}
	// The apps gates stop new deploys (and edits); already-deployed apps keep
	// serving — their threads and state live on miniapps.go, which isn't gated.
	// member_apps_enabled is the narrower switch: the admin keeps built-in apps
	// but turns off members building/installing their own.
	if !s.db.appsEnabled() {
		httpjson.Error(w, http.StatusForbidden, "apps are turned off for this space")
		return
	}
	if !s.db.memberAppsEnabled() {
		httpjson.Error(w, http.StatusForbidden, "making your own apps is turned off for this space")
		return
	}
	if strings.TrimSpace(body.Blob) == "" || len(body.Blob) > maxMemberAppBytes {
		httpjson.Error(w, http.StatusBadRequest, "blob missing or too large")
		return
	}
	// Resolve the owner: a member owns what they deploy; only an agent may deploy
	// on someone else's behalf (and only for a real user).
	owner := uid
	if body.OwnerID != "" && body.OwnerID != uid {
		if s.db.isAgent(uid) && s.db.userExists(body.OwnerID) {
			owner = body.OwnerID
		}
	}
	existing, exists, err := s.db.getMemberApp(id)
	if err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	version := 1
	if exists {
		// Author or owner may overwrite. An AGENT that is neither may also
		// overwrite ON THE OWNER'S BEHALF when it asserts that same owner: the
		// sidecar has already checked, against the decrypted manifest, that
		// the member asking IS the recorded owner — the server can't read the
		// blob, so the asserted owner_id is that check's visible half. This is
		// what lets a bot fix an app the member wrote in App Studio (author =
		// owner = member) or one a different bot built for them. Ownership
		// still never transfers via an overwrite, and owner-less legacy rows
		// stay closed to agents.
		agentForOwner := existing.OwnerID != "" && owner == existing.OwnerID && s.db.isAgent(uid)
		if existing.AuthorID != uid && existing.OwnerID != uid && !agentForOwner {
			httpjson.Error(w, http.StatusForbidden, "only the app's author or owner may update it")
			return
		}
		if version, err = s.db.putMemberApp(id, body.Blob, uid, body.BasedOn); err != nil {
			httpjson.Error(w, http.StatusInternalServerError, "db error")
			return
		}
	} else {
		// New app: the cap check + insert are one atomic transaction so
		// concurrent deploys can't race past the bounds.
		switch err := s.db.createMemberApp(id, body.Blob, uid, owner, maxMemberApps, maxMemberAppsPerAuthor); {
		case err == ErrMemberAppLimit:
			httpjson.Error(w, http.StatusForbidden, "member app limit reached")
			return
		case err == ErrMemberAppAuthorLimit:
			httpjson.Error(w, http.StatusForbidden, "you've reached your member app limit — retire one first")
			return
		case err != nil:
			httpjson.Error(w, http.StatusInternalServerError, "db error")
			return
		}
	}
	// Same signal the admin console's installs use: connected clients reload
	// and re-fetch both app tiers.
	kind := "created"
	if exists {
		kind = "updated"
	}
	s.broadcastAppsChanged(kind)
	// The version lets the deployer verify (and tell the member) exactly which
	// version this deploy produced — the bot sidecar reads it back before it
	// announces a build as done.
	httpjson.Write(w, http.StatusOK, map[string]any{"ok": true, "id": id, "version": version})
}

// deleteMemberAppHandler removes a member app: its author or owner retiring their
// own, or an admin moderating one they can't read. Token rides in the query (like
// the other member DELETEs); admin auth rides the Authorization header (like
// every admin route).
func (s *Server) deleteMemberAppHandler(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	app, exists, err := s.db.getMemberApp(id)
	if err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	uid, member := s.db.deviceTokenUser(r.URL.Query().Get("token"))
	authorised := member && exists && (app.AuthorID == uid || app.OwnerID == uid)
	if !authorised && !s.adminBearer(r) {
		httpjson.Error(w, http.StatusForbidden, "author or admin required")
		return
	}
	if !exists {
		httpjson.Error(w, http.StatusNotFound, "no such app")
		return
	}
	if _, err := s.db.deleteMemberApp(id); err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	s.broadcastAppsChanged("removed")
	httpjson.Write(w, http.StatusOK, map[string]any{"ok": true})
}

// memberAppVersionsHandler lists an app's version history (blobs included — only
// clients can open them). Gated to the app's author or owner: it's a management
// view (App Studio's "History"). Restoring is not a separate route — the client
// re-deploys the chosen version's source through the normal PUT, which records it
// as a new version, so a restore is non-destructive.
func (s *Server) memberAppVersionsHandler(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	app, exists, err := s.db.getMemberApp(id)
	if err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	if !exists {
		httpjson.Error(w, http.StatusNotFound, "no such app")
		return
	}
	uid, member := s.db.deviceTokenUser(r.URL.Query().Get("token"))
	if !member || (app.AuthorID != uid && app.OwnerID != uid) {
		httpjson.Error(w, http.StatusForbidden, "author or owner required")
		return
	}
	versions, err := s.db.listMemberAppVersions(id)
	if err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "db error")
		return
	}
	httpjson.Write(w, http.StatusOK, map[string]any{"current": app.Version, "versions": versions})
}

// serveAppSandbox serves the sandbox frame document — the cage member-app
// code runs in. The chat page embeds it as
// <iframe src="/app-sandbox" sandbox="allow-scripts">, which gives the
// document an OPAQUE origin: no cookies, no storage, no reach into the parent
// page. This handler supplies the second half of the containment, the
// document's own CSP:
//
//   - default-src/connect-src 'none' — no fetch/XHR/WebSocket/beacon to
//     anywhere, so nothing the app computes can leave (its only channel is
//     the audited postMessage bridge to the host page);
//   - script-src '<sha256 of the runtime>' 'unsafe-eval' — a HASH, not a
//     nonce, deliberately. A nonce is readable by same-document JS
//     (`document.querySelector('script').nonce`), and a nonced `<script src>`
//     bypasses the host allow-list — so hostile app code could read the nonce
//     and pull remote code / exfiltrate to any origin despite connect-src
//     'none'. A hash authorises EXACTLY the one inline runtime and nothing
//     the app can mint: with no nonce and no host in script-src, every
//     `<script src>` (and every other inline script) is refused. 'unsafe-eval'
//     lets the runtime eval the member app's source (that's the only eval);
//   - img-src data: blob: / style-src 'unsafe-inline' — apps draw freely from
//     data they already have, but can't load remote subresources.
//
// The page must be embeddable by the chat page (and only by it), so it
// overrides the global X-Frame-Options: DENY with SAMEORIGIN and pins
// frame-ancestors 'self'. It is served ungated like the rest of the static
// shell — it contains only the runtime, never app code or member data; those
// arrive over postMessage from a client that already holds the keys.
func (s *Server) serveAppSandbox(w http.ResponseWriter, r *http.Request) {
	runtime, err := sandboxBundle()
	if err != nil {
		httpjson.Error(w, http.StatusInternalServerError, "sandbox runtime missing")
		return
	}
	// The CSP hash is over the exact inline script CONTENT (the bytes between
	// the <script> tags), which is precisely `runtime`.
	sum := sha256.Sum256(runtime)
	hash := "'sha256-" + base64.StdEncoding.EncodeToString(sum[:]) + "'"
	w.Header().Set("Content-Security-Policy",
		"default-src 'none'; "+
			"script-src "+hash+" 'unsafe-eval'; "+
			"style-src 'unsafe-inline'; "+
			"img-src data: blob:; "+
			"font-src data:; "+
			"media-src data: blob:; "+
			"connect-src 'none'; "+
			"frame-src 'none'; object-src 'none'; base-uri 'none'; "+
			"form-action 'none'; frame-ancestors 'self'")
	w.Header().Set("X-Frame-Options", "SAMEORIGIN") // override the global DENY
	w.Header().Set("X-DNS-Prefetch-Control", "off")
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-cache")
	// The runtime is inlined (not <script src>) so the whole document is one
	// response and an opaque-origin frame needs no cross-origin module fetch.
	// sandbox-frame.js must never contain the literal "</script" (pinned by
	// TestSandboxFrameInlinable), and its bytes must match the hash above.
	// The app pane sits inside the thread view (.tt { background: var(--panel) }),
	// so the frame's document defaults to --panel to match the chat panel it's
	// embedded in — NOT --bg (the page/sidebar colour). applyTheme forwards
	// --panel/--ink and color-scheme (so the light-dark() resolves right); with no
	// theme yet it falls back to transparent, never the black UA canvas.
	// box-sizing matches the parent app's global reset (style.css) — app CSS is
	// written against that environment, and under content-box a common idiom
	// like `height:100%; padding:16px` overflows the frame by its padding.
	w.Write([]byte(`<!doctype html><html><head><meta charset="utf-8">` +
		`<meta name="referrer" content="no-referrer">` +
		`<style>*,*::before,*::after{box-sizing:border-box}` +
		`html,body{margin:0;padding:0;height:100%;background:var(--panel);color:var(--ink)}</style></head><body>` +
		`<script type="module">` + string(runtime) +
		`</script></body></html>`))
}

// sandboxFmtImport matches sandbox-frame.js's `import { … } from "./format.js"`
// line, which the browser bundle drops (format.js is prepended instead).
var sandboxFmtImport = regexp.MustCompile(`(?s)import\s*\{[^}]*\}\s*from\s*"\./format\.js";`)

var (
	sandboxBundleOnce  sync.Once
	sandboxBundleBytes []byte
	sandboxBundleErr   error
)

// sandboxBundle builds the single module script inlined into /app-sandbox:
// format.js VERBATIM (its pure text helpers, which member apps may import),
// followed by sandbox-frame.js with its own `import … from "./format.js"`
// removed — so the frame's references resolve to format.js's top-level
// definitions in one self-contained module (an opaque-origin frame can't fetch
// a second module). Computed once; the bytes are static. Both files are pinned
// not to contain "</script" (TestSandboxFrameInlinable), and the concatenation
// has no top-level name collisions (TestSandboxBundle).
func sandboxBundle() ([]byte, error) {
	sandboxBundleOnce.Do(func() {
		fmtSrc, err := lchat.Web.ReadFile("web/static/format.js")
		if err != nil {
			sandboxBundleErr = err
			return
		}
		frame, err := lchat.Web.ReadFile("web/static/sandbox-frame.js")
		if err != nil {
			sandboxBundleErr = err
			return
		}
		frame = sandboxFmtImport.ReplaceAll(frame, []byte("/* format.js bundled above */"))
		sandboxBundleBytes = append(append(append([]byte{}, fmtSrc...), '\n'), frame...)
	})
	return sandboxBundleBytes, sandboxBundleErr
}

// adminBearer is requireAdmin's check without the error write, for handlers
// where admin is one of several ways in rather than the gate.
func (s *Server) adminBearer(r *http.Request) bool {
	const p = "Bearer "
	h := r.Header.Get("Authorization")
	if !strings.HasPrefix(h, p) {
		return false
	}
	bearer := strings.TrimSpace(strings.TrimPrefix(h, p))
	if s.db.checkAdmin(bearer) {
		return true
	}
	uid, ok := s.db.deviceTokenUser(bearer)
	return ok && s.db.userRole(uid) == "admin"
}
