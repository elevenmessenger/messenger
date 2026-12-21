// 🤖 The operator's support lookup: when a member writes in saying they can't
// get back in, the operator needs to know which ways in their account
// actually has before advising them. This answers that, for one account,
// with counts and kinds only:
//
//   - how many wraps the vault header holds, by kind (device, passkey, the
//     phrase, kinds this build doesn't know), and how many of the passkey
//     wraps still have a live credential;
//   - the sign-in anchors by kind (apple, email, google, …), counted;
//   - signed-in browsers and apps (link tokens) and when the newest was last
//     seen, to the day;
//   - live approval requests.
//
// Never a wrap's bytes, an anchor's id, an email, a token or a device label.
// The header's key NAMES are already plaintext to this server (they're how a
// browser finds its own wrap), so counting them tells the operator nothing
// the server didn't already hold. E2EE is untouched: no key moves.
//
// Off unless LCHAT_HOME_SUPPORT_KEY_SHA256 is set (hex SHA-256 of the
// operator's key). Home stores only that hash, never the key, the same rule
// as admin tokens; the key itself lives in the operator's Bitwarden and is
// used by `./deploy/ops homesupport account <code>`. Unset, the route 404s
// like any unknown path. The code a member reads out is their account id,
// which their own anchors listing returns ("account").

package main

import (
	"crypto/sha256"
	"crypto/subtle"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"regexp"
	"strings"
)

const supportKeyEnv = "LCHAT_HOME_SUPPORT_KEY_SHA256"

// The vault header's key names, as devicekey.js and phrase.js write them.
const (
	vaultDevicePrefix = "device/"
	vaultPhraseEntry  = "phrase/v1"
)

var (
	vaultDeviceIDRe = regexp.MustCompile(`^[A-Za-z0-9_-]{22}$`)
	vaultCredIDRe   = regexp.MustCompile(`^[A-Za-z0-9_-]+$`)
	supportCodeRe   = regexp.MustCompile(`^[A-Za-z0-9_-]{8,128}$`)
)

type supportKeys struct {
	Readable     bool `json:"readable"` // false: a blob home couldn't parse
	Devices      int  `json:"devices"`
	Passkeys     int  `json:"passkeys"`
	PasskeysLive int  `json:"passkeys_live"`
	Phrase       bool `json:"phrase"`
	Unknown      int  `json:"unknown"`
}

type supportSummary struct {
	Account        string         `json:"account"`
	Exists         bool           `json:"exists"`
	Blob           bool           `json:"blob"`
	BlobVersions   int            `json:"blob_versions"`
	Keys           supportKeys    `json:"keys"`
	Anchors        map[string]int `json:"anchors"`
	SignedIn       int            `json:"signed_in"`
	NewestSeen     int64          `json:"newest_seen,omitempty"`
	ApprovalsLive  int            `json:"approvals_live"`
	DevicesOnly    bool           `json:"devices_only"`
	NothingUnlocks bool           `json:"nothing_unlocks"`
}

// vaultKeyNames reads the key names from a home blob's clear header
// ("EHB1", a big-endian uint32 length, then {"keys":{…}}), the same layout
// crypto.js unpackBlob reads. ok=false for anything else.
func vaultKeyNames(b []byte) ([]string, bool) {
	if len(b) < 8 || string(b[:4]) != "EHB1" {
		return nil, false
	}
	n := binary.BigEndian.Uint32(b[4:8])
	if uint64(n) > uint64(len(b)-8) {
		return nil, false
	}
	var h struct {
		Keys map[string]json.RawMessage `json:"keys"`
	}
	if err := json.Unmarshal(b[8:8+n], &h); err != nil {
		return nil, false
	}
	names := make([]string, 0, len(h.Keys))
	for k := range h.Keys {
		names = append(names, k)
	}
	return names, true
}

// countVaultKeys sorts key names into kinds, devicekey.js keyEntryKind's
// rules. live holds the account's passkey credential ids.
func countVaultKeys(names []string, live map[string]bool) supportKeys {
	k := supportKeys{Readable: true}
	for _, name := range names {
		switch {
		case name == vaultPhraseEntry:
			k.Phrase = true
		case strings.HasPrefix(name, vaultDevicePrefix):
			if vaultDeviceIDRe.MatchString(strings.TrimPrefix(name, vaultDevicePrefix)) {
				k.Devices++
			} else {
				k.Unknown++
			}
		case vaultCredIDRe.MatchString(name):
			k.Passkeys++
			if live[name] {
				k.PasskeysLive++
			}
		default:
			k.Unknown++
		}
	}
	return k
}

// supportKeyOK checks the bearer against the configured hash in constant
// time. An unset hash means the lookup is off.
func (s *Server) supportKeyOK(r *http.Request) bool {
	want := s.supportKeyHash
	if len(want) != sha256.Size {
		return false
	}
	tok := bearerToken(r)
	if tok == "" {
		return false
	}
	got := sha256.Sum256([]byte(tok))
	return subtle.ConstantTimeCompare(got[:], want) == 1
}

// parseSupportKeyHash decodes the env's hex hash; "" (or junk) = off.
func parseSupportKeyHash(v string) []byte {
	b, err := hex.DecodeString(strings.TrimSpace(v))
	if err != nil || len(b) != sha256.Size {
		return nil
	}
	return b
}

// supportLookupHandler is GET /api/support/account/{code}.
func (s *Server) supportLookupHandler(w http.ResponseWriter, r *http.Request) {
	if len(s.supportKeyHash) != sha256.Size {
		http.NotFound(w, r)
		return
	}
	if !s.supportKeyOK(r) {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	uid := r.PathValue("code")
	if !supportCodeRe.MatchString(uid) {
		http.Error(w, "bad code", http.StatusBadRequest)
		return
	}
	out := supportSummary{Account: uid, Anchors: map[string]int{}}

	anchors, err := s.accountAnchors(uid)
	if err != nil {
		http.Error(w, "db error", http.StatusInternalServerError)
		return
	}
	live := map[string]bool{}
	for _, a := range anchors {
		out.Anchors[a.Kind]++
		if a.Kind == "passkey" {
			live[a.ID] = true
		}
	}
	devices, err := s.store.listDevices(uid)
	if err != nil {
		http.Error(w, "db error", http.StatusInternalServerError)
		return
	}
	out.SignedIn = len(devices)
	for _, d := range devices {
		if d.LastSeen > out.NewestSeen {
			out.NewestSeen = d.LastSeen
		}
	}
	data, _, found, err := s.store.getBlob(uid)
	if err != nil {
		http.Error(w, "db error", http.StatusInternalServerError)
		return
	}
	if found {
		out.Blob = true
		if vs, err := s.store.listBlobVersions(uid); err == nil {
			out.BlobVersions = len(vs)
		}
		if names, ok := vaultKeyNames(data); ok {
			out.Keys = countVaultKeys(names, live)
		}
	}
	out.Exists = len(anchors) > 0 || found || len(devices) > 0
	if s.approvals != nil {
		out.ApprovalsLive = s.approvals.liveFor(uid)
	}
	k := out.Keys
	if out.Blob && k.Readable {
		beyond := k.Phrase || k.PasskeysLive > 0 || k.Unknown > 0
		out.DevicesOnly = !beyond && k.Devices > 0
		out.NothingUnlocks = !beyond && k.Devices == 0
	}
	writeJSON(w, http.StatusOK, out)
}
