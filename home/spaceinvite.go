package main

// 🤖 Space invites (mockup flow 1, "Create with a code"; onboarding review
// P0-1). Creating a space is gated to people who already have one
// (createSpaceHandler's not_eligible) — which leaves a brand-new person with
// no way in at all. A space invite is the operator's door through that gate:
// a link (`<home>/s/<code>`) that lets ONE new account create ONE space.
// A shared invite (a "side door", minted with -uses N) lets up to N new
// accounts each create one: a link for a meetup, a class, a newsletter.
//
// The code is a signed token, not a stored row — so minting needs no server
// round trip, no admin endpoint, and no new place to keep secrets:
//
//	code = b64url( version(1) | expires(4, unix seconds BE) | nonce(9) ) "." b64url( mac(16) )
//	v2   = b64url( version(1)=2 | expires(4) | uses(1) | nonce(9) ) "." b64url( mac(16) )
//	mac  = HMAC-SHA256(LCHAT_HOME_SPACE_INVITE_KEY, payload)[:16]
//
// Whoever holds the key mints (`home space-invite` — an operator's machine,
// never a browser). The server only VERIFIES (signature + expiry), and
// enforces single use with a write-once record per nonce: the first account
// to create a space with it owns it. The SAME account may retry (a create
// that failed, a tab closed mid-way) — the invite is theirs now — and once
// they hold a space the ordinary gate lets them through anyway.
//
// A shared invite is N such seats under keys nonce, nonce.1 … nonce.N-1,
// claimed in order with the same write-once record (redeemSpaceInviteFor).
// So the stores need nothing new, a single-use code is exactly seat 0, and
// the count is signed into the code: nobody can raise it.
//
// Nothing personal rides the code. The recipient's name, when the operator
// wants the landing page to greet them, goes in the #fragment, which never
// reaches any server.

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"flag"
	"fmt"
	"net/http"
	"os"
	"strings"
	"time"
)

const (
	spaceInviteVersion   = 1
	spaceInviteShared    = 2  // the version that carries a use count
	spaceInviteMaxUses   = 50 // a seat is one store write per create; keep the walk short
	spaceInviteNonceLen  = 9
	spaceInviteMACLen    = 16
	spaceInviteDefaultTT = 14 * 24 * time.Hour
)

var (
	errSpaceInviteInvalid = errors.New("space invite: invalid")
	errSpaceInviteExpired = errors.New("space invite: expired")
)

type spaceInviteSigner struct{ key []byte }

// newSpaceInviteSigner reads the key (base64 or base64url, ≥32 bytes). Empty
// means the feature is off: nil signer, and every invite is simply invalid.
func newSpaceInviteSigner(raw string) (*spaceInviteSigner, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return nil, nil
	}
	var key []byte
	var err error
	for _, enc := range []*base64.Encoding{base64.StdEncoding, base64.RawStdEncoding, base64.URLEncoding, base64.RawURLEncoding} {
		if key, err = enc.DecodeString(raw); err == nil {
			break
		}
	}
	if err != nil || len(key) < 32 {
		return nil, errors.New("LCHAT_HOME_SPACE_INVITE_KEY must be at least 32 bytes, base64")
	}
	return &spaceInviteSigner{key: key}, nil
}

func (s *spaceInviteSigner) mac(payload []byte) []byte {
	h := hmac.New(sha256.New, s.key)
	h.Write(payload)
	return h.Sum(nil)[:spaceInviteMACLen]
}

// mint returns a fresh single-use code valid until expires.
func (s *spaceInviteSigner) mint(expires time.Time) (string, error) {
	return s.mintUses(expires, 1)
}

// mintUses returns a code that up to uses accounts can each make a space
// with. One use mints the original v1 shape, so a single-use code reads
// exactly as it always has.
func (s *spaceInviteSigner) mintUses(expires time.Time, uses int) (string, error) {
	if uses < 1 || uses > spaceInviteMaxUses {
		return "", fmt.Errorf("uses must be 1–%d", spaceInviteMaxUses)
	}
	payload := []byte{spaceInviteVersion, 0, 0, 0, 0}
	if uses > 1 {
		payload = []byte{spaceInviteShared, 0, 0, 0, 0, byte(uses)}
	}
	binary.BigEndian.PutUint32(payload[1:5], uint32(expires.Unix()))
	nonce := make([]byte, spaceInviteNonceLen)
	if _, err := rand.Read(nonce); err != nil {
		return "", err
	}
	payload = append(payload, nonce...)
	enc := base64.RawURLEncoding
	return enc.EncodeToString(payload) + "." + enc.EncodeToString(s.mac(payload)), nil
}

// verify checks the signature and expiry and returns the nonce (the
// seat key), the expiry, and how many accounts the code admits.
func (s *spaceInviteSigner) verify(code string, now time.Time) (nonce string, expires time.Time, uses int, err error) {
	if s == nil {
		return "", time.Time{}, 0, errSpaceInviteInvalid
	}
	head, tail, ok := strings.Cut(strings.TrimSpace(code), ".")
	if !ok || len(code) > 128 {
		return "", time.Time{}, 0, errSpaceInviteInvalid
	}
	enc := base64.RawURLEncoding
	payload, err1 := enc.DecodeString(head)
	mac, err2 := enc.DecodeString(tail)
	if err1 != nil || err2 != nil || len(payload) < 1 {
		return "", time.Time{}, 0, errSpaceInviteInvalid
	}
	uses = 1
	switch {
	case payload[0] == spaceInviteVersion && len(payload) == 1+4+spaceInviteNonceLen:
	case payload[0] == spaceInviteShared && len(payload) == 1+4+1+spaceInviteNonceLen:
		uses = int(payload[5])
	default:
		return "", time.Time{}, 0, errSpaceInviteInvalid
	}
	if !hmac.Equal(mac, s.mac(payload)) || uses < 1 || uses > spaceInviteMaxUses {
		return "", time.Time{}, 0, errSpaceInviteInvalid
	}
	expires = time.Unix(int64(binary.BigEndian.Uint32(payload[1:5])), 0)
	if now.After(expires) {
		return "", expires, uses, errSpaceInviteExpired
	}
	return enc.EncodeToString(payload[len(payload)-spaceInviteNonceLen:]), expires, uses, nil
}

// spaceInviteCheckHandler: GET /api/space-invites/{code} — the landing page's
// "is this still good?" before it asks anyone to sign in. Public and
// credential-free: it says only valid/expired/invalid (never who, if anyone,
// has used it — single use is enforced at create).
func (s *Server) spaceInviteCheckHandler(w http.ResponseWriter, r *http.Request) {
	if s.spaceInvites == nil || s.cloud == nil {
		writeJSON(w, http.StatusOK, map[string]any{"ok": false, "reason": "unavailable"})
		return
	}
	_, expires, _, err := s.spaceInvites.verify(r.PathValue("code"), time.Now())
	switch {
	case errors.Is(err, errSpaceInviteExpired):
		writeJSON(w, http.StatusOK, map[string]any{"ok": false, "reason": "expired"})
	case err != nil:
		writeJSON(w, http.StatusOK, map[string]any{"ok": false, "reason": "invalid"})
	default:
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "expires": expires.Unix()})
	}
}

// redeemSpaceInviteFor is createSpaceHandler's gate for an account with no
// space yet: "" when the invite lets uid create, else a member-facing reason.
func (s *Server) redeemSpaceInviteFor(code, uid string) string {
	nonce, _, uses, err := s.spaceInvites.verify(code, time.Now())
	if errors.Is(err, errSpaceInviteExpired) {
		return "This space invite has expired. Ask whoever sent it for a new one."
	}
	if err != nil {
		return "That space invite isn't valid. Ask whoever sent it for a new one."
	}
	// Walk the seats in order. Seats fill from the front, so an account that
	// already holds one meets it before any free seat: a retry never takes a
	// second.
	for seat := 0; seat < uses; seat++ {
		key := nonce
		if seat > 0 {
			key = fmt.Sprintf("%s.%d", nonce, seat)
		}
		owner, err := s.store.redeemSpaceInvite(key, uid)
		if err != nil {
			return "Couldn't check your space invite just now. Try again in a moment."
		}
		if owner == uid {
			return ""
		}
	}
	if uses > 1 {
		return "Everyone this space invite was for has used it. Ask whoever sent it for a new one."
	}
	return "This space invite has already been used. Ask whoever sent it for a new one."
}

// runSpaceInviteCmd: `home space-invite [-days 14] [-for Maya] [-uses N]` — mint a code
// with LCHAT_HOME_SPACE_INVITE_KEY from the environment and print the link.
// Runs anywhere the key is; it never talks to a server.
func runSpaceInviteCmd(args []string) {
	fs := flag.NewFlagSet("space-invite", flag.ExitOnError)
	days := fs.Int("days", int(spaceInviteDefaultTT/(24*time.Hour)), "days until the invite expires")
	forName := fs.String("for", "", "optional first name to greet them by (rides the #fragment, never sent to a server)")
	uses := fs.Int("uses", 1, fmt.Sprintf("how many people can each make one space with it (1–%d)", spaceInviteMaxUses))
	origin := fs.String("origin", envOr("LCHAT_HOME_ORIGIN", "https://home.elevenmessenger.com"), "the home server's public origin")
	_ = fs.Parse(args)
	signer, err := newSpaceInviteSigner(os.Getenv("LCHAT_HOME_SPACE_INVITE_KEY"))
	if err != nil || signer == nil {
		fmt.Fprintln(os.Stderr, "space-invite: set LCHAT_HOME_SPACE_INVITE_KEY (the same key the home server runs with)")
		os.Exit(2)
	}
	if *days < 1 || *days > 90 {
		fmt.Fprintln(os.Stderr, "space-invite: -days must be 1–90")
		os.Exit(2)
	}
	if *uses < 1 || *uses > spaceInviteMaxUses {
		fmt.Fprintf(os.Stderr, "space-invite: -uses must be 1–%d\n", spaceInviteMaxUses)
		os.Exit(2)
	}
	// A shared link reaches people the operator hasn't named; greeting them
	// all as one person would be wrong, so the page says "You're invited".
	if *uses > 1 && strings.TrimSpace(*forName) != "" {
		fmt.Fprintln(os.Stderr, "space-invite: a shared invite (-uses > 1) greets nobody by name; drop -for")
		os.Exit(2)
	}
	expires := time.Now().Add(time.Duration(*days) * 24 * time.Hour)
	code, err := signer.mintUses(expires, *uses)
	if err != nil {
		fmt.Fprintln(os.Stderr, "space-invite:", err)
		os.Exit(1)
	}
	link := strings.TrimRight(*origin, "/") + "/s/" + code
	if name := strings.TrimSpace(*forName); name != "" {
		link += "#" + urlFragmentEscape(name)
	}
	fmt.Println(link)
	if *uses > 1 {
		fmt.Fprintf(os.Stderr, "up to %d people can each make one space; expires %s\n", *uses, expires.Format("2 January 2006"))
	} else {
		fmt.Fprintf(os.Stderr, "makes one space; expires %s\n", expires.Format("2 January 2006"))
	}
}

func urlFragmentEscape(s string) string {
	var b strings.Builder
	for _, r := range s {
		if r < 0x80 && (r == '-' || r == '_' || r == '.' || r == '~' ||
			(r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9')) {
			b.WriteRune(r)
			continue
		}
		for _, c := range []byte(string(r)) {
			fmt.Fprintf(&b, "%%%02X", c)
		}
	}
	return b.String()
}
