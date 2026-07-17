// tools/waterfall.mjs — the documented Node-side path for the funding
// waterfall (docs/funding.md). The implementation lives in
// web/status/waterfall.js so the public Investing page serves and runs the
// very module it publishes — an audit is a re-execution, in the reader's own
// browser. One copy; this file only re-exports it.
export * from "../web/status/waterfall.js";
