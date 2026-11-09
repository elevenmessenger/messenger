// 🤖 The /enroll page's WebAuthn gate, as pure decisions (Node-tested:
// home/test/enrollgate.test.mjs). No DOM, no storage.
//
// Why it exists: /enroll used to refuse any browser without
// PublicKeyCredential up front ("This browser can't sign you in — try
// another browser") — before its live-session fast path ever ran. But that
// path (session reuse, the device-held key) needs no WebAuthn at all, and
// in-app browsers (Gmail's, Instagram's…) often lack it. A joiner who had
// just signed in at home in that very browser hit the refusal, and the
// join's silent save quietly never happened. So: try the session first;
// say "this browser can't" only when a ceremony is genuinely the next step.

// NO_WEBAUTHN_LINE: what /enroll says when nothing left can work here.
export const NO_WEBAUTHN_LINE =
  "This browser can’t sign you in to Eleven, so this space isn’t saved yet — go back to your chat and try again from Safari or Chrome.";

// afterReuse: the next step once the live-session fast path couldn't
// complete the save. webauthn = this browser has PublicKeyCredential;
// sealed = signed in with a saved list this browser can't open yet.
//   "ceremony"       — the ordinary sign-in/create buttons can do it;
//   "unlock-at-home" — no ceremony here, but the person IS signed in: point
//                      them at home, where approving from a device or a
//                      phrase opens the list (never offer a second account);
//   "no-webauthn"    — nothing on this page can finish it: say so plainly.
export function afterReuse({ webauthn, sealed }) {
  if (webauthn) return "ceremony";
  return sealed ? "unlock-at-home" : "no-webauthn";
}

// bootShowsCard: whether /enroll paints its card at once. Only the join's
// hands-free save (payload.auto) keeps the one-moment face up while it tries
// the session — with or without WebAuthn, since that try needs none.
export function bootShowsCard({ hasPayload, auto }) {
  return !(hasPayload && auto);
}
