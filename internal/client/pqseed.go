package client

// 🤖 The ML-KEM seed (Session.UserPqPriv) is optional and newer than most
// copies of a member's credentials (docs/pq-key-wrap.md § Rollout step 3).
// A copy written before the seed existed — an old vault entry, a session
// file from an older build — has the same P-256 identity and no seed, so a
// plain overwrite with it would silently drop the seed this device holds.

// KeepSeed copies prev's ML-KEM seed into next when both hold the same P-256
// identity and only prev has a seed. It returns next for chaining; a nil prev
// or a different identity leaves next untouched.
func KeepSeed(prev, next *Session) *Session {
	if prev == nil || next == nil || prev.UserPqPriv == "" || next.UserPqPriv != "" {
		return next
	}
	// Same keypair, not same token: each of a member's devices has its own
	// token, and a vault entry carries whichever device saved last.
	if prev.UserPub != next.UserPub || prev.UserPriv != next.UserPriv {
		return next
	}
	next.UserPqPriv = prev.UserPqPriv
	return next
}
