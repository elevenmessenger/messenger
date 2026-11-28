// 🤖 Package statusweb embeds the committed status-site files so the
// eleven-status app (./status) can serve them. Go's embed cannot reach a
// parent directory, so this one small file lives beside the files it
// embeds; the committed data stays where it has always been (and where the
// PR-reviewed conventions in ssh/README.md and incidents/README.md point).
//
// What the app reads from here:
//   - the legacy pages behind the "More" menu (books, economics, funding,
//     contributors, security, hardening, music, roadmap, milestones) and
//     their committed JSON;
//   - ssh/*.json, the hand-written why-entries of the access ledger;
//   - incidents/*.json, the optional hand-written notes on a problem;
//   - carbon.json, the frozen built half of the carbon tally.
package statusweb

import "embed"

//go:embed *.html *.css *.js *.json *.png ssh incidents
var FS embed.FS
