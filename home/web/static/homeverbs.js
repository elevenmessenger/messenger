// 🤖 homeverbs.js: the home page's behaviour seam (the shellverbs.js idea,
// docs/home-modules.md). The registry starts empty; home.js fills it in one
// Object.assign right after its imports (function declarations hoist).
// Split-out modules call verbs.showVault() etc. Registration only: no logic
// lives here and nothing is imported here, so there is never an import cycle.
// When a verb's implementation later moves to its own module, its registry
// entry follows it and callers don't change.
export const verbs = {};
