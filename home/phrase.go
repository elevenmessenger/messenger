package main

// 🤖 Phrase sign-in — a generated word phrase as one more way into an
// account: an IDENTITY door (it signs you in and mints a ceremony proof, like
// every other door) and a KEY (its KEK wraps the vault DEK as the keys-map
// entry "phrase/v1"). Ported from Keymail's phrase sign-in with Eleven's own
// domain-separation strings. Design + threat model:
// docs/accounts-and-recovery.md § Phrase sign-in; client crypto:
// web/static/phrase.js; cross-language vectors: test/phrase.vectors.json.
//
// The browser (or app) normalises the phrase, stretches it (PBKDF2-600k) and
// HKDFs it into a lookup id, an Ed25519 sign-in key and a vault KEK. This
// server sees only the lookup id, the Ed25519 PUBLIC key, signatures over its
// own challenges, and vault ciphertext — never the phrase, the seed, the
// signing key or the KEK. A stolen database lets an attacker check phrase
// guesses against a lookup id at the full PBKDF2 cost; it lets them sign in
// as nobody and decrypt nothing.
//
//	POST /api/phrase/begin            {purpose} → {session, challenge}
//	POST /api/phrase/login?session=   {lookup_id, sig} → {token, proof, created:false}
//	POST /api/phrase/register?session= X-Ceremony-Proof + Bearer link token;
//	                                  {lookup_id, pubkey, sig, version, blob, if_match} → {version}
//	POST /api/phrase/remove           X-Ceremony-Proof + Bearer link token;
//	                                  {blob, if_match} → {version}
//
// Register and remove change BOTH the phrase row and the vault (the wrap
// lives in the blob's header) — one store call each, atomic per backend, so a
// person can never end up with a phrase that signs in but can't unlock, or
// the reverse. The blob write carries the same If-Match optimistic-version
// rule as PUT /api/blob.
//
// Registering is ADDING A WAY IN, so it takes a fresh ceremony proof — never
// a bare link token (the registerBegin rule: a stolen read/write token must
// not escalate into a permanent sign-in method that mints proofs). There is
// no phrase-only SIGN-UP: a phrase is always made by an account whose spaces
// are already open (the vault must exist to carry its wrap), so an unknown
// phrase never creates anything. An account becomes phrase-only only by
// later removing its other ways in — the last-method guard counts the phrase.
//
// Nothing here logs lookup ids or request bodies.

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"strings"
	"time"
)

const (
	// phraseVersion fixes every derivation parameter (salt, iterations, HKDF
	// infos) and names the keys-map entry ("phrase/v1"). Nothing is per-user;
	// a costlier future derivation is a new version string.
	phraseVersion = "eleven-phrase-v1"

	// phraseAuthContext domain-separates the signed message from anything
	// else an Ed25519 key might sign (and from Keymail's "keymail-phrase-auth-v1").
	phraseAuthContext = "eleven-phrase-auth-v1"

	// phraseSessionTTL is how long a begin's challenge stays good — the
	// WebAuthn session window, so every door feels the same.
	phraseSessionTTL = 5 * time.Minute

	// phraseNotMatched is the ONE answer for an unknown lookup id and a bad
	// signature alike: the response never says whether a phrase belongs to
	// any account.
	phraseNotMatched = "That phrase didn't match"
)

var phrasePurposes = map[string]bool{"register": true, "login": true}

// Store-level outcomes the handlers translate to statuses.
var (
	// errPhraseTaken: the lookup id already names a DIFFERENT account. At
	// ≥74.7 random bits that is a bug or an attack, never chance (409).
	errPhraseTaken = errors.New("phrase lookup id belongs to another account")
	// errPhraseVaultConflict: the blob moved on (or never existed) under the
	// client's If-Match; nothing changed (409 + the current ETag).
	errPhraseVaultConflict = errors.New("vault version changed")
	// errNoPhrase: remove on an account with no phrase (404).
	errNoPhrase = errors.New("no phrase on this account")
	// errLastMethod: removing the phrase would leave no way in at all (409).
	errLastMethod = errors.New("last way into the account")
)

// phraseRecord is one account's phrase — at most one per account.
type phraseRecord struct {
	LookupID  string `json:"lookup_id"` // base64url HKDF of the stretched phrase
	Pubkey    string `json:"pubkey"`    // base64url raw Ed25519 public key
	Version   string `json:"version"`   // derivation version, e.g. eleven-phrase-v1
	CreatedAt int64  `json:"created_at"`
}

// phraseAuthMsg is the exact byte string a phrase key signs:
// "eleven-phrase-auth-v1" 0x00 purpose 0x00 challenge(32 raw bytes) rpID.
// web/static/phrase.js phraseAuthMessage builds the same bytes.
func phraseAuthMsg(purpose string, challenge []byte, rpID string) []byte {
	m := make([]byte, 0, len(phraseAuthContext)+len(purpose)+len(challenge)+len(rpID)+2)
	m = append(m, phraseAuthContext...)
	m = append(m, 0)
	m = append(m, purpose...)
	m = append(m, 0)
	m = append(m, challenge...)
	return append(m, rpID...)
}

// ---- the challenge (stateless, like every other ceremony here) -------------

// phraseSession is a begin's challenge, AES-GCM sealed into ?session= with
// the same key as the WebAuthn sessions (stateless.go) — so any replica can
// finish what another began. Its kind tag keeps it from ever opening as a
// WebAuthn session (and vice versa: theirs carry no challenge).
//
// Same trade as the WebAuthn sessions: not single-use. Within the window a
// captured finish could be replayed, but its bearer already holds what that
// finish returned, and the signature is bound to this challenge + purpose +
// host, so a replay buys nothing a first read didn't.
type phraseSession struct {
	Kind      string `json:"k"` // "phrase"
	Purpose   string `json:"p"`
	Challenge []byte `json:"c"`
	Expires   int64  `json:"x"`
}

func (s *Server) openPhraseSession(token, purpose string) (phraseSession, bool) {
	raw, ok := s.keys.open(token)
	if !ok {
		return phraseSession{}, false
	}
	var ps phraseSession
	if json.Unmarshal(raw, &ps) != nil || ps.Kind != "phrase" || ps.Purpose != purpose ||
		len(ps.Challenge) != 32 || time.Now().Unix() > ps.Expires {
		return phraseSession{}, false
	}
	return ps, true
}

// ---- the brake --------------------------------------------------------------

// phraseClientIP keys the phrase limiter. Behind the router (the only public
// path in our deployments) the proxy stamps X-Forwarded-For; the RIGHTMOST
// entry is the one the router itself appended, so nothing a client sends can
// choose its bucket. IPv6 buckets per /56 (rotating inside one delegation
// buys nothing — the demo gate's rule). Direct/dev setups fall back to the
// peer address.
//
// Caveat for a self-hoster serving home on direct TCP with no proxy in
// front: X-Forwarded-For is then client-written, so a client can pick its
// own bucket. The brake is a nicety, not the boundary (see phraseGate);
// put home behind a proxy that sets the header if it matters.
func phraseClientIP(r *http.Request) string {
	raw := ""
	if xff := r.Header.Values("X-Forwarded-For"); len(xff) > 0 {
		last := xff[len(xff)-1]
		if i := strings.LastIndexByte(last, ','); i >= 0 {
			last = last[i+1:]
		}
		raw = strings.TrimSpace(last)
	}
	ip := net.ParseIP(raw)
	if ip == nil {
		host, _, err := net.SplitHostPort(r.RemoteAddr)
		if err != nil {
			host = r.RemoteAddr
		}
		if ip = net.ParseIP(host); ip == nil {
			return host
		}
	}
	if v4 := ip.To4(); v4 != nil {
		return v4.String()
	}
	return ip.Mask(net.CIDRMask(56, 128)).String() + "/56"
}

// phraseGate spends one token from route|ip's bucket, or answers 429. Online
// guessing at ≥74.7 bits is hopeless anyway (and every guess costs the
// guesser a 600k-iteration PBKDF2), so this isn't the security boundary — it
// keeps a scripted hammer out of the logs and the CPU.
func (s *Server) phraseGate(w http.ResponseWriter, r *http.Request, route string) bool {
	if s.phraseLimiter.allow(route + "|" + phraseClientIP(r)) {
		return true
	}
	w.Header().Set("Retry-After", "60")
	http.Error(w, "Too many tries", http.StatusTooManyRequests)
	return false
}

// ---- handlers -----------------------------------------------------------------

func (s *Server) phraseBegin(w http.ResponseWriter, r *http.Request) {
	if !s.phraseGate(w, r, "begin") {
		return
	}
	var req struct {
		Purpose string `json:"purpose"`
	}
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<10)).Decode(&req) != nil || !phrasePurposes[req.Purpose] {
		http.Error(w, "bad phrase ceremony", http.StatusBadRequest)
		return
	}
	challenge := make([]byte, 32)
	if _, err := rand.Read(challenge); err != nil {
		http.Error(w, "server error", http.StatusInternalServerError)
		return
	}
	b, _ := json.Marshal(phraseSession{Kind: "phrase", Purpose: req.Purpose, Challenge: challenge,
		Expires: time.Now().Add(phraseSessionTTL).Unix()})
	sid, err := s.keys.seal(b)
	if err != nil {
		http.Error(w, "server error", http.StatusInternalServerError)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"session": sid, "challenge": b64uEnc(challenge)})
}

// phraseLogin is the door: prove possession of the phrase's signing key over
// a fresh "login" challenge and get exactly what every other door answers —
// a link token plus a ceremony proof (so confirm, add-a-way and combine all
// work for a phrase-only account). An unknown lookup id and a bad signature
// get the same 401.
func (s *Server) phraseLogin(w http.ResponseWriter, r *http.Request) {
	if !s.phraseGate(w, r, "login") {
		return
	}
	ps, ok := s.openPhraseSession(r.URL.Query().Get("session"), "login")
	if !ok {
		http.Error(w, "unknown or expired session", http.StatusBadRequest)
		return
	}
	var req struct {
		LookupID string `json:"lookup_id"`
		Sig      string `json:"sig"`
	}
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<10)).Decode(&req) != nil {
		http.Error(w, "bad phrase body", http.StatusBadRequest)
		return
	}
	lookup, okL := b64uExact(req.LookupID, 32)
	sig, okS := b64uExact(req.Sig, ed25519.SignatureSize)
	if !okL || !okS {
		http.Error(w, "bad phrase body", http.StatusBadRequest)
		return
	}
	uid, rec, found, err := s.store.phraseUser(b64uEnc(lookup))
	if err != nil {
		http.Error(w, "db error", http.StatusInternalServerError)
		return
	}
	pub, okP := b64uExact(rec.Pubkey, ed25519.PublicKeySize)
	if !found || !okP || !ed25519.Verify(pub, phraseAuthMsg("login", ps.Challenge, s.rpID), sig) {
		http.Error(w, phraseNotMatched, http.StatusUnauthorized)
		return
	}
	tok, err := s.store.createLinkToken(uid)
	if err != nil {
		http.Error(w, "db error", http.StatusInternalServerError)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"token":   tok,
		"proof":   s.keys.mintCeremonyProof(uid),
		"created": false,
	})
}

// phraseAccount authenticates a phrase change: a fresh ceremony proof AND
// the caller's own link token, naming the same account. The proof is the
// "a person just confirmed it's them" gate every new way in requires; the
// token ties the blob write to the session that holds the open vault, so a
// proof for a different account can never re-key this one's spaces.
func (s *Server) phraseAccount(w http.ResponseWriter, r *http.Request) (string, bool) {
	uid, ok := s.ceremonyUser(r)
	if !ok {
		http.Error(w, "Confirm it's you first", http.StatusUnauthorized)
		return "", false
	}
	tokUID, ok := s.linkUser(r)
	if !ok {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return "", false
	}
	if tokUID != uid {
		http.Error(w, "That confirmation was for a different account", http.StatusForbidden)
		return "", false
	}
	return uid, true
}

// phraseBlob decodes the new vault the change rides in. If-Match "0" (no
// vault yet) is refused: a phrase is only ever made where the spaces are
// already open and saved — and a first blob written here would skip the
// enrolment page's creation-eligibility rule (see createPasskey in home.js).
func phraseBlob(w http.ResponseWriter, blobB64, ifMatch string) ([]byte, string, bool) {
	ifMatch = strings.Trim(ifMatch, `"`)
	blob, err := base64.RawURLEncoding.DecodeString(blobB64)
	if err != nil || len(blob) == 0 || len(blob) > maxBlobBytes || ifMatch == "" || ifMatch == "0" {
		http.Error(w, "bad phrase body", http.StatusBadRequest)
		return nil, "", false
	}
	return blob, ifMatch, true
}

// phraseBodyMax: the blob cap, base64url-inflated, plus the small fields.
const phraseBodyMax = maxBlobBytes*4/3 + 4<<10

func (s *Server) phraseRegister(w http.ResponseWriter, r *http.Request) {
	s.phraseWrite(w, r, s.store.setPhrase)
}

// phraseWrite checks a new phrase and the vault it rides in, then hands both
// to write: setPhrase here, startFresh for phraseFresh (startfresh.go).
func (s *Server) phraseWrite(w http.ResponseWriter, r *http.Request, write func(uid string, rec phraseRecord, blob []byte, ifMatch string) (string, error)) {
	uid, ok := s.phraseAccount(w, r)
	if !ok {
		return
	}
	ps, ok := s.openPhraseSession(r.URL.Query().Get("session"), "register")
	if !ok {
		http.Error(w, "unknown or expired session", http.StatusBadRequest)
		return
	}
	var req struct {
		LookupID string `json:"lookup_id"`
		Pubkey   string `json:"pubkey"`
		Sig      string `json:"sig"`
		Version  string `json:"version"`
		Blob     string `json:"blob"`
		IfMatch  string `json:"if_match"`
	}
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, phraseBodyMax)).Decode(&req) != nil {
		http.Error(w, "bad phrase body", http.StatusBadRequest)
		return
	}
	lookup, okL := b64uExact(req.LookupID, 32)
	pub, okP := b64uExact(req.Pubkey, ed25519.PublicKeySize)
	sig, okS := b64uExact(req.Sig, ed25519.SignatureSize)
	if !okL || !okP || !okS || req.Version != phraseVersion {
		http.Error(w, "bad phrase body", http.StatusBadRequest)
		return
	}
	blob, ifMatch, ok := phraseBlob(w, req.Blob, req.IfMatch)
	if !ok {
		return
	}
	// Proof of possession: whoever registers this public key holds its key.
	if !ed25519.Verify(pub, phraseAuthMsg("register", ps.Challenge, s.rpID), sig) {
		http.Error(w, "phrase signature rejected", http.StatusBadRequest)
		return
	}
	rec := phraseRecord{LookupID: b64uEnc(lookup), Pubkey: b64uEnc(pub), Version: phraseVersion, CreatedAt: time.Now().Unix()}
	version, err := write(uid, rec, blob, ifMatch)
	s.answerPhraseWrite(w, version, err)
}

// phraseRemove retires the account's phrase and its wrap together. The
// last-method guard is the store's (the phrase counts as a way in); "is
// something else still able to OPEN the spaces" is the client's check on the
// keys map it re-seals, the same rule as removing a device.
func (s *Server) phraseRemove(w http.ResponseWriter, r *http.Request) {
	uid, ok := s.phraseAccount(w, r)
	if !ok {
		return
	}
	var req struct {
		Blob    string `json:"blob"`
		IfMatch string `json:"if_match"`
	}
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, phraseBodyMax)).Decode(&req) != nil {
		http.Error(w, "bad phrase body", http.StatusBadRequest)
		return
	}
	blob, ifMatch, ok := phraseBlob(w, req.Blob, req.IfMatch)
	if !ok {
		return
	}
	version, err := s.store.removePhrase(uid, blob, ifMatch)
	s.answerPhraseWrite(w, version, err)
}

func (s *Server) answerPhraseWrite(w http.ResponseWriter, version string, err error) {
	switch {
	case errors.Is(err, errPhraseTaken):
		http.Error(w, "That phrase is already in use — make a new one", http.StatusConflict)
	case errors.Is(err, errPhraseVaultConflict):
		w.Header().Set("ETag", `"`+version+`"`)
		http.Error(w, "version conflict", http.StatusConflict)
	case errors.Is(err, errNoBlobToHold):
		http.Error(w, "nothing saved to start fresh from", http.StatusNotFound)
	case errors.Is(err, errNoPhrase):
		http.Error(w, "no phrase on this account", http.StatusNotFound)
	case errors.Is(err, errLastMethod):
		http.Error(w, "that's the last way into this account — add another way to sign in before removing it", http.StatusConflict)
	case errors.Is(err, errBadVersion):
		http.Error(w, "bad If-Match", http.StatusBadRequest)
	case err != nil:
		http.Error(w, "db error", http.StatusInternalServerError)
	default:
		w.Header().Set("ETag", `"`+version+`"`)
		writeJSON(w, http.StatusOK, map[string]any{"version": version})
	}
}

// b64uExact decodes canonical unpadded base64url of exactly n bytes. Strict
// decoding rejects non-zero trailing bits, so every byte string has one
// accepted spelling and a stored lookup id can't be aliased.
func b64uExact(s string, n int) ([]byte, bool) {
	b, err := base64.RawURLEncoding.Strict().DecodeString(s)
	if err != nil || len(b) != n {
		return nil, false
	}
	return b, true
}

func b64uEnc(b []byte) string { return base64.RawURLEncoding.EncodeToString(b) }
