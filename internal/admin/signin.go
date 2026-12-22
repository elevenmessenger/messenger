package admin

// 🤖 Signing in. An operator's device holds a passkey, made once through an
// operator link (operatorlink.go), and signing in is Face ID, Touch ID or the
// device's own lock. There is no password and no emailed code, so there is
// nothing to guess, and no limit on attempts: a limit everyone shares would
// only let a stranger lock the operators out.
//
// Between a begin and its finish the browser holds the state, in a sealed
// cookie. A stranger's request therefore writes nothing here; only a finished
// sign-in or set-up does, and that is also when its challenge is spent.

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/go-webauthn/webauthn/protocol"
	"github.com/go-webauthn/webauthn/webauthn"

	"lchat/internal/httpjson"
)

const (
	ceremonyTTL = 5 * time.Minute
	sessionTTL  = 12 * time.Hour
)

// ---- the sealed cookie ----------------------------------------------------------

type sealer struct{ aead cipher.AEAD }

func newSealer(key []byte) (*sealer, error) {
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	aead, err := cipher.NewGCM(block)
	return &sealer{aead}, err
}

// ceremony is what a begin leaves with the browser for its finish.
type ceremony struct {
	Kind    string                `json:"k"` // "signin" or "join"
	Expires int64                 `json:"x"`
	Session *webauthn.SessionData `json:"s"`
	Link    linkClaims            `json:"l,omitzero"` // join only
}

func (s *server) beginCeremony(w http.ResponseWriter, c ceremony) error {
	c.Expires = s.now().Add(ceremonyTTL).Unix()
	raw, err := json.Marshal(c)
	if err != nil {
		return err
	}
	nonce := make([]byte, s.seal.aead.NonceSize())
	if _, err := rand.Read(nonce); err != nil {
		return err
	}
	s.setCookie(w, "ceremony", b64(s.seal.aead.Seal(nonce, nonce, raw, nil)), ceremonyTTL)
	return nil
}

var errCeremony = errors.New("no sign-in in progress")

func (s *server) openCeremony(r *http.Request, kind string) (ceremony, error) {
	var c ceremony
	raw, err := base64.RawURLEncoding.DecodeString(s.cookie(r, "ceremony"))
	n := s.seal.aead.NonceSize()
	if err != nil || len(raw) < n {
		return c, errCeremony
	}
	plain, err := s.seal.aead.Open(nil, raw[:n], raw[n:], nil)
	if err != nil || json.Unmarshal(plain, &c) != nil || c.Kind != kind || s.now().Unix() > c.Expires {
		return c, errCeremony
	}
	return c, nil
}

// cookieName: on https the __Host- prefix makes the browser refuse the cookie
// from anywhere but this exact host.
func (s *server) cookieName(name string) string {
	if strings.HasPrefix(s.origin, "https:") {
		return "__Host-" + name
	}
	return name
}

func (s *server) setCookie(w http.ResponseWriter, name, value string, ttl time.Duration) {
	c := &http.Cookie{Name: s.cookieName(name), Value: value, Path: "/", MaxAge: int(ttl.Seconds()),
		Secure: strings.HasPrefix(s.origin, "https:"), HttpOnly: true, SameSite: http.SameSiteLaxMode}
	if value == "" {
		c.MaxAge = -1
	}
	http.SetCookie(w, c)
}

func (s *server) cookie(r *http.Request, name string) string {
	c, err := r.Cookie(s.cookieName(name))
	if err != nil {
		return ""
	}
	return c.Value
}

// ---- passkeys --------------------------------------------------------------------

// waUser is an operator as the passkey library sees them. The id stored on
// their device is a hash, so the device's list doesn't carry it as an address.
type waUser struct {
	operator
	creds []webauthn.Credential
}

func userID(email string) []byte {
	h := sha256.Sum256([]byte("eleven-admin\n" + email))
	return h[:]
}

func (u *waUser) WebAuthnID() []byte                         { return userID(u.Email) }
func (u *waUser) WebAuthnName() string                       { return u.Email }
func (u *waUser) WebAuthnDisplayName() string                { return u.Name }
func (u *waUser) WebAuthnCredentials() []webauthn.Credential { return u.creds }

func (s *server) waUser(op operator) (*waUser, error) {
	creds, err := s.db.passkeys(op.Email)
	return &waUser{op, creds}, err
}

func (s *server) signinBegin(w http.ResponseWriter, _ *http.Request) {
	opts, session, err := s.wa.BeginDiscoverableLogin(webauthn.WithUserVerification(protocol.VerificationRequired))
	if err == nil {
		err = s.beginCeremony(w, ceremony{Kind: "signin", Session: session})
	}
	if err != nil {
		s.fail(w, "sign-in begin", err)
		return
	}
	httpjson.Write(w, http.StatusOK, opts)
}

func (s *server) signinFinish(w http.ResponseWriter, r *http.Request) {
	c, err := s.openCeremony(r, "signin")
	if err != nil {
		httpjson.Error(w, http.StatusBadRequest, "expired")
		return
	}
	var who operator
	cred, err := s.wa.FinishDiscoverableLogin(func(_, handle []byte) (webauthn.User, error) {
		for _, op := range s.operators {
			if string(userID(op.Email)) == string(handle) {
				who = op
				return s.waUser(op)
			}
		}
		return nil, errors.New("not an operator")
	}, *c.Session, r)
	if err == nil && cred.Authenticator.CloneWarning {
		err = errors.New("this passkey's use count went backwards: it may have been copied")
	}
	if err != nil {
		log.Printf("admin: sign-in refused: %v", err)
		httpjson.Error(w, http.StatusUnauthorized, "refused")
		return
	}
	if err := s.db.usePasskey(c.Session.Challenge, cred, s.now()); err != nil {
		if errors.Is(err, errSpent) {
			httpjson.Error(w, http.StatusBadRequest, "expired")
			return
		}
		s.fail(w, "sign-in", err)
		return
	}
	s.startSession(w, who, "signed in")
}

// joinBegin opens an operator link and starts making this device's passkey.
func (s *server) joinBegin(w http.ResponseWriter, r *http.Request) {
	var in struct {
		Code string `json:"code"`
	}
	_ = json.NewDecoder(r.Body).Decode(&in)
	link, op, err := s.openLink(in.Code)
	if err != nil {
		httpjson.Error(w, http.StatusForbidden, "link")
		return
	}
	user, err := s.waUser(op)
	if err != nil {
		s.fail(w, "set-up begin", err)
		return
	}
	reg := []webauthn.RegistrationOption{
		webauthn.WithAuthenticatorSelection(protocol.AuthenticatorSelection{UserVerification: protocol.VerificationRequired}),
		webauthn.WithResidentKeyRequirement(protocol.ResidentKeyRequirementRequired),
	}
	if !link.Replace { // a device already set up says so rather than doubling up
		var have []protocol.CredentialDescriptor
		for _, c := range user.creds {
			have = append(have, c.Descriptor())
		}
		reg = append(reg, webauthn.WithExclusions(have))
	}
	opts, session, err := s.wa.BeginRegistration(user, reg...)
	if err == nil {
		err = s.beginCeremony(w, ceremony{Kind: "join", Session: session, Link: link})
	}
	if err != nil {
		s.fail(w, "set-up begin", err)
		return
	}
	httpjson.Write(w, http.StatusOK, map[string]any{"name": op.Name, "publicKey": opts.Response})
}

func (s *server) joinFinish(w http.ResponseWriter, r *http.Request) {
	c, err := s.openCeremony(r, "join")
	op, ok := s.operator(c.Link.Email)
	if err != nil || !ok {
		httpjson.Error(w, http.StatusBadRequest, "expired")
		return
	}
	user, err := s.waUser(op)
	if err != nil {
		s.fail(w, "set-up", err)
		return
	}
	cred, err := s.wa.FinishRegistration(user, *c.Session, r)
	if err != nil {
		log.Printf("admin: set-up refused: %v", err)
		httpjson.Error(w, http.StatusUnauthorized, "refused")
		return
	}
	if err := s.db.addPasskey(c.Link, cred, s.now()); err != nil {
		if errors.Is(err, errSpent) {
			httpjson.Error(w, http.StatusForbidden, "link")
			return
		}
		s.fail(w, "set-up", err)
		return
	}
	s.startSession(w, op, "set up a device")
}

func (s *server) fail(w http.ResponseWriter, what string, err error) {
	log.Printf("admin: %s: %v", what, err)
	httpjson.Error(w, http.StatusInternalServerError, "server")
}

// ---- sessions --------------------------------------------------------------------

func (s *server) startSession(w http.ResponseWriter, op operator, did string) {
	tok, err := s.db.newSession(op.Email, s.now())
	if err != nil {
		s.fail(w, "session", err)
		return
	}
	log.Printf("admin: %s %s", op.Name, did)
	s.setCookie(w, "ceremony", "", 0)
	s.setCookie(w, "session", tok, sessionTTL)
	httpjson.Write(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *server) signout(w http.ResponseWriter, r *http.Request) {
	if err := s.db.endSession(s.cookie(r, "session")); err != nil {
		s.fail(w, "sign-out", err)
		return
	}
	s.setCookie(w, "session", "", 0)
	http.Redirect(w, r, "/signin", http.StatusSeeOther)
}

// page wraps everything that needs an operator. Someone who isn't signed in
// goes to sign in, and comes back to the page they asked for.
func (s *server) page(next func(http.ResponseWriter, *http.Request, operator)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		email, ok := s.db.sessionEmail(s.cookie(r, "session"), s.now())
		op, listed := s.operator(email)
		if !ok || !listed {
			http.Redirect(w, r, "/signin?next="+url.QueryEscape(r.URL.RequestURI()), http.StatusSeeOther)
			return
		}
		next(w, r, op)
	}
}

// localPath keeps ?next= on this site: a path, never another host.
func localPath(p string) string {
	u, err := url.Parse(p)
	if err != nil || u.IsAbs() || u.Host != "" || !strings.HasPrefix(p, "/") || strings.HasPrefix(p, "//") || strings.ContainsAny(p, "\\\r\n\t") {
		return "/"
	}
	return p
}
