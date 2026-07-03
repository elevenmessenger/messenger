// Invite-link fragment codec (see docs/onboarding-and-home-server.md).
// New links carry a versioned fingerprint — /join/join#e1.<T> or #e1.<T>~<name> —
// so clients (web paste-to-join, the iOS and Mac apps) can recognise an Eleven
// invite deterministically and offline, and future format changes can bump the
// version. Old unprefixed #<T> links parse identically. Pure and framework-free
// so it's unit-testable in Node (test/invite.test.mjs).

export const INVITE_PREFIX = "e1.";

// parseInviteFragment("e1.<T>~<name>") -> { T, name }, name URL-decoded ("" if
// absent or undecodable). Accepts unprefixed legacy fragments.
export function parseInviteFragment(frag) {
  let f = frag || "";
  if (f.startsWith(INVITE_PREFIX)) f = f.slice(INVITE_PREFIX.length);
  const tilde = f.indexOf("~");
  const T = tilde < 0 ? f : f.slice(0, tilde);
  const name = tilde < 0 ? "" : safeDecode(f.slice(tilde + 1));
  return { T, name };
}

// buildInviteFragment(T, name?) -> "e1.<T>" or "e1.<T>~<encoded name>". All
// minters use this, so every new link carries the fingerprint.
export function buildInviteFragment(T, name = "") {
  return INVITE_PREFIX + T + (name ? "~" + encodeURIComponent(name) : "");
}

// True when the fragment carries the versioned fingerprint — the deterministic
// "this is an Eleven invite" signal (an arbitrary URL with /join/ in it isn't).
export function hasInviteFingerprint(frag) {
  return (frag || "").startsWith(INVITE_PREFIX);
}

function safeDecode(s) {
  try {
    return decodeURIComponent(s);
  } catch {
    return "";
  }
}
