// 🤖 Carrying a member's ML-KEM seed (`credentials.userPqPriv`) through a
// re-save without losing it — step 3 of the post-quantum key-wrap migration
// (docs/pq-key-wrap.md). Pure, so test/pqcarry.test.mjs can pin it.
//
// The seed is optional and newer than every client: a device that hasn't
// learned about it re-enrols with the same P-256 identity and no seed. A plain
// upsert would then wipe the seed a newer device saved, and the member's other
// devices could never fill it in. So an incoming entry for the SAME identity
// keeps the saved seed when it brings none.

function creds(entry) {
  return (entry && entry.credentials) || {};
}

// sameIdentity: both entries hold the same P-256 keypair. Not the token:
// each of a member's devices signs in with its own, and the saved entry
// carries whichever device saved last.
export function sameIdentity(a, b) {
  const x = creds(a), y = creds(b);
  return !!x.userPriv && x.userPub === y.userPub && x.userPriv === y.userPriv;
}

// keepSavedSeed returns `incoming`, with the saved entry's seed copied in when
// both are the same identity and only the saved one has a seed. Never mutates
// its arguments.
export function keepSavedSeed(saved, incoming) {
  const seed = creds(saved).userPqPriv;
  if (!seed || creds(incoming).userPqPriv || !sameIdentity(saved, incoming)) return incoming;
  return { ...incoming, credentials: { ...creds(incoming), userPqPriv: seed } };
}

// seedConflict: both entries carry a seed and they differ. Treated like any
// other credential change (an explicit replace confirmation), since a wrong
// seed would leave the member unable to open hybrid wraps.
export function seedConflict(saved, incoming) {
  const a = creds(saved).userPqPriv, b = creds(incoming).userPqPriv;
  return !!a && !!b && a !== b;
}

// sameKeys: both entries open exactly the same things. The same keypair, and
// the same seed or none on either side: one that only one copy has is a
// difference.
export function sameKeys(a, b) {
  return sameIdentity(a, b) && (creds(a).userPqPriv || "") === (creds(b).userPqPriv || "");
}
