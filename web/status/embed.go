// 🤖 Package statusweb embeds the committed status-site files so the
// eleven-status app (./status) can serve them. Go's embed cannot reach a
// parent directory, so this one small file lives beside the files it
// embeds; the committed data stays where it has always been (and where the
// PR-reviewed conventions in ssh/README.md and incidents/README.md point).
//
// What the app reads from here (the old *.html pages and status.css stay
// in this directory for the old bucket publisher, embedded separately as
// Pages; the app draws every page itself):
//   - the committed JSON behind its pages (economics, funding, security,
//     contributors, music), and waterfall.js, which the Investing page's
//     simulator imports;
//   - ssh/*.json, the hand-written why-entries of the access ledger;
//   - incidents/*.json, the optional hand-written notes on a problem;
//   - carbon.json, the frozen built half of the carbon tally.
package statusweb

import "embed"

//go:embed waterfall.js *.json *.png ssh incidents
var FS embed.FS

// Pages carries the static status viewer pages the box collectors upload
// (`lchat bootstrap` installs them, internal/fleet): the .html, the shared
// status.css, and the static page scripts: the shared masthead+nav builder
// (status-nav.js — every page mounts it; forgetting it here renders the whole
// family navless, hence the bootstrap test) and the funding page's normative
// waterfall.js.
// The JSON those pages fetch (fleet, carbon, ssh, hardening, contributors, …)
// is collector- and operator-generated and lives mutably on the box, so it is
// deliberately NOT embedded: baking it in would clobber live data with a stale
// snapshot on every deploy.
//
//go:embed *.html status.css status-nav.js waterfall.js
var Pages embed.FS
