package main

import (
	"errors"

	"github.com/go-webauthn/webauthn/webauthn"
)

// blobKeepVersions is how many blob versions the store retains per user —
// overwrite protection against a stolen link token trashing the backup (the
// token can write, but the previous versions survive until pushed out).
const blobKeepVersions = 5

// lastSeenGranularity is how stale a link token's last_seen must be before a
// lookup rewrites it (seconds). Day-coarse keeps the devices list honest while
// sparing an object-store backend a write per authenticated read.
const lastSeenGranularity = int64(24 * 60 * 60)

// errBadVersion reports an If-Match version string the store cannot even
// interpret (as opposed to one that merely mismatches, which is a conflict).
// The handler maps it to 400; a mismatch maps to 409.
var errBadVersion = errors.New("bad version")

// vaultStore is home's persistence seam. Its method shapes deliberately mirror
// an object store — point reads by key, conditional writes (CAS on an opaque
// version), keep-last-N versioning, prefix deletes, and write-once pointers —
// so that a bucket can implement it directly (issue #550: blobs/<uid> for the
// vault, users/<uid> for metadata, creds/<credId> and tokens/<sha256> as
// pointers back to the uid). SQLite is implementation #1 and the zero-config
// default; the interface exists so an s3Store can be implementation #2 without
// the handlers changing.
//
// Versions are OPAQUE STRINGS at this boundary. The wire contract is already
// ETag-opaque; a backend may use integers, ETags, or generation numbers
// internally, but callers only ever echo a version they were handed — plus the
// one universal sentinel "0", meaning "no blob yet" (create-only).
//
// Pointers are never authoritative: a backend resolving a credential id or
// token hash must verify the target user still lists it, so a stale pointer
// left behind by a revocation denies by construction. In SQLite that falls out
// of single-table deletes; an object store must uphold it explicitly.
type vaultStore interface {
	// ---- the vault blob (blobs/<uid>, versioned, CAS) ----

	// getBlob is a point read of the latest version. found=false when the user
	// has no blob.
	getBlob(uid string) (data []byte, version string, found bool, err error)
	// putBlob writes a new version iff ifMatch names the current one ("0" =
	// create-only, i.e. no blob may exist yet). On mismatch it reports
	// conflict=true and returns the CURRENT version ("0" when none exists) so
	// the caller can 409 + ETag; the client merges and retries. Only the last
	// blobKeepVersions versions are retained. An ifMatch the store cannot
	// interpret at all returns errBadVersion.
	putBlob(uid string, data []byte, ifMatch string) (version string, conflict bool, err error)
	// listBlobVersions returns the retained version identifiers, newest first —
	// the observable face of the keep-last-N contract.
	listBlobVersions(uid string) ([]string, error)
	// deleteBlob is the prefix delete: every retained version goes, history
	// included — that's the point of the ceremony gate in front of it.
	deleteBlob(uid string) error

	// ---- user metadata (users/<uid>) ----

	createUser(uid string) error
	// credentialsFor returns the user's WebAuthn credentials in enrolment order.
	credentialsFor(uid string) ([]webauthn.Credential, error)
	// insertCredential stores a verified credential and the creds/<credId>
	// pointer back to its user.
	insertCredential(uid string, cred *webauthn.Credential) error
	// updateCredential persists post-ceremony state (sign count, backup flags),
	// located by credential id.
	updateCredential(cred *webauthn.Credential) error
	// deleteCredential removes one passkey. It refuses to remove the LAST one
	// (last=true, nothing deleted): the blob would be orphaned while staying
	// live — the explicit wind-down path is the ceremony-gated blob delete.
	// deleted=false with last=false means the id is unknown (or someone else's).
	deleteCredential(uid, credID string) (deleted, last bool, err error)
	// credentialUser resolves the creds/<credId> pointer: which user enrolled
	// this credential. ok=false for an unknown (or revoked) id.
	credentialUser(credID string) (uid string, ok bool)

	// ---- device link tokens (tokens/<sha256> pointers) ----

	// createLinkToken mints a bearer token for a user and returns the plaintext
	// (shown/stored client-side once; only the hash persists in the store).
	createLinkToken(uid string) (token string, err error)
	// linkTokenUser resolves a token HASH to its user, bumping last_seen at
	// most once per lastSeenGranularity (day-coarse — the devices list doesn't
	// need better, and an object store shouldn't pay a write per read).
	// Callers hash the presented plaintext (hashToken) — the store is keyed by
	// hash and never sees a live token after minting.
	linkTokenUser(tokenHash string) (uid string, ok bool)
	// linkTokenID returns the device id behind a token hash, so the devices
	// list can mark "this device". "" when unknown.
	linkTokenID(tokenHash string) string
	listDevices(uid string) ([]Device, error)
	// deleteDevice revokes one of the user's link tokens. ok=false when the id
	// doesn't exist or belongs to someone else.
	deleteDevice(uid, id string) (ok bool, err error)

	// ---- Sign in with Apple anchors (siwa/<subHash> pointers) ----

	// siwaUser resolves a hashed Apple sub (HMAC(pepper, sub), hex) to its
	// user. ok=false when no account carries that anchor.
	siwaUser(subHash string) (uid string, ok bool)
	// insertSiwaAnchor stores the siwa/<subHash> pointer. Idempotent for the
	// same user; conflict=true (nothing written) when the sub is already
	// anchored to a DIFFERENT user — an Apple ID signs into one account.
	insertSiwaAnchor(uid, subHash string) (conflict bool, err error)

	// ---- email anchors (emails/<blind index> pointers) ----

	// emailUser resolves an address's blind index (HMAC(pepper,
	// lowercase(email)), hex) to its user. ok=false when unanchored.
	emailUser(index string) (uid string, ok bool)
	// insertEmailAnchor stores the emails/<index> pointer. Idempotent for the
	// same user; conflict=true (nothing written) when the address is already
	// anchored to a DIFFERENT user.
	insertEmailAnchor(uid, index string) (conflict bool, err error)

	// Ceremony proofs are deliberately NOT here: they became stateless HMAC
	// tokens (stateless.go) — a store that persists nothing needs no methods.
}

// Device is link-token metadata for the devices list — ids and timestamps
// only, never token values (or anything derived from them).
type Device struct {
	ID        string `json:"id"`
	CreatedAt int64  `json:"created_at"`
	LastSeen  int64  `json:"last_seen"`
	Current   bool   `json:"current,omitempty"`
}
