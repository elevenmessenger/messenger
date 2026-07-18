package main

// 🤖 Sign in with Apple — the identity-anchor front door (issue #1089; design:
// docs/accounts-and-recovery.md § "Sign in with Apple, precisely").
//
// SiwA is an IDENTITY anchor: it authenticates a person to home and hands back
// the same things a passkey ceremony does — a device link token and a fresh
// ceremony proof — and nothing else. It can never decrypt: the vault stays a
// sealed blob, and the DEK that opens it lives client-side (a synced-keychain
// item on Apple platforms, gated behind a fresh SiwA assertion — job 1 gates
// job 2). Instances never see any of this; membership stays anonymous.
//
// One verification path serves every platform: iOS's native sheet and the
// Mac/web ASWebAuthenticationSession flow both yield the same Apple identity
// token (an RS256 JWT), POSTed to /api/siwa/verify. The web flow's form_post
// lands on /siwa/return, a dumb trampoline that bounces the token to the app —
// deliberately without verifying anything, so there is exactly one verifier.
//
// The account key is HMAC(pepper, sub) — nothing mailable, nothing to leak;
// Apple's stable team-scoped sub never touches the store in the clear. The
// pepper (LCHAT_HOME_SIWA_PEPPER) must be DURABLE: unlike the session key it
// keys accounts, so there is no ephemeral fallback — unset means SiwA is off.
// Verification is hand-rolled (split/decode/RSA-verify, the apns.go style)
// rather than a JWT dependency: ~sixty lines a person can read whole.

import (
	"crypto"
	"crypto/hmac"
	"crypto/rsa"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"math/big"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"
)

const (
	appleJWKSURL = "https://appleid.apple.com/auth/keys"
	appleIssuer  = "https://appleid.apple.com"
	// siwaReturnScheme is where the web-flow trampoline bounces the token —
	// the same custom scheme family as the browser-assisted passkey handoff
	// (restore.js's elevenmessenger://home-session).
	siwaReturnScheme = "elevenmessenger://home-siwa"
)

var siwaHTTP = &http.Client{Timeout: 10 * time.Second}

// jwksCache holds Apple's signing keys by kid. Unknown kids trigger a
// refetch (key rotation), floored at one fetch a minute so a garbage kid
// can't become a fetch amplifier.
type jwksCache struct {
	url string

	mu      sync.Mutex
	keys    map[string]*rsa.PublicKey
	fetched time.Time
}

func (c *jwksCache) key(kid string) (*rsa.PublicKey, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if k, ok := c.keys[kid]; ok {
		return k, nil
	}
	if c.keys != nil && time.Since(c.fetched) < time.Minute {
		return nil, errors.New("unknown key id")
	}
	resp, err := siwaHTTP.Get(c.url)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, errors.New("jwks fetch failed")
	}
	var doc struct {
		Keys []struct {
			Kty string `json:"kty"`
			Kid string `json:"kid"`
			N   string `json:"n"`
			E   string `json:"e"`
		} `json:"keys"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(nil, resp.Body, 64<<10)).Decode(&doc); err != nil {
		return nil, err
	}
	keys := make(map[string]*rsa.PublicKey, len(doc.Keys))
	for _, k := range doc.Keys {
		if k.Kty != "RSA" {
			continue
		}
		nb, err := base64.RawURLEncoding.DecodeString(k.N)
		if err != nil {
			continue
		}
		eb, err := base64.RawURLEncoding.DecodeString(k.E)
		if err != nil {
			continue
		}
		keys[k.Kid] = &rsa.PublicKey{
			N: new(big.Int).SetBytes(nb),
			E: int(new(big.Int).SetBytes(eb).Int64()),
		}
	}
	c.keys, c.fetched = keys, time.Now()
	if k, ok := keys[kid]; ok {
		return k, nil
	}
	return nil, errors.New("unknown key id")
}

// verifySiwaToken checks an Apple identity token end to end — signature
// against Apple's JWKS, then issuer, audience (one of our client ids: the
// iOS bundle id or the web Services ID), expiry, and the nonce when the
// caller bound one — and returns Apple's stable `sub`.
func verifySiwaToken(jwks *jwksCache, token string, clientIDs []string, nonce string, now time.Time) (string, error) {
	parts := strings.Split(token, ".")
	if len(parts) != 3 {
		return "", errors.New("malformed token")
	}
	headB, err := base64.RawURLEncoding.DecodeString(parts[0])
	if err != nil {
		return "", errors.New("malformed header")
	}
	var head struct {
		Alg string `json:"alg"`
		Kid string `json:"kid"`
	}
	if err := json.Unmarshal(headB, &head); err != nil || head.Alg != "RS256" {
		return "", errors.New("unsupported algorithm")
	}
	key, err := jwks.key(head.Kid)
	if err != nil {
		return "", err
	}
	sig, err := base64.RawURLEncoding.DecodeString(parts[2])
	if err != nil {
		return "", errors.New("malformed signature")
	}
	digest := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	if err := rsa.VerifyPKCS1v15(key, crypto.SHA256, digest[:], sig); err != nil {
		return "", errors.New("bad signature")
	}
	claimsB, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return "", errors.New("malformed claims")
	}
	var claims struct {
		Iss   string          `json:"iss"`
		Aud   json.RawMessage `json:"aud"` // string or []string, per RFC 7519
		Exp   int64           `json:"exp"`
		Sub   string          `json:"sub"`
		Nonce string          `json:"nonce"`
	}
	if err := json.Unmarshal(claimsB, &claims); err != nil {
		return "", errors.New("malformed claims")
	}
	if claims.Iss != appleIssuer {
		return "", errors.New("wrong issuer")
	}
	if now.Unix() >= claims.Exp {
		return "", errors.New("expired")
	}
	var auds []string
	var one string
	if json.Unmarshal(claims.Aud, &one) == nil {
		auds = []string{one}
	} else if json.Unmarshal(claims.Aud, &auds) != nil {
		return "", errors.New("malformed audience")
	}
	okAud := false
	for _, a := range auds {
		for _, c := range clientIDs {
			if a == c {
				okAud = true
			}
		}
	}
	if !okAud {
		return "", errors.New("wrong audience")
	}
	if nonce != "" && claims.Nonce != nonce {
		return "", errors.New("nonce mismatch")
	}
	if claims.Sub == "" {
		return "", errors.New("no subject")
	}
	return claims.Sub, nil
}

func (s *Server) siwaEnabled() bool {
	return len(s.siwaClientIDs) > 0 && len(s.siwaPepper) > 0
}

func (s *Server) siwaSubHash(sub string) string {
	m := hmac.New(sha256.New, s.siwaPepper)
	m.Write([]byte(sub))
	return hex.EncodeToString(m.Sum(nil))
}

// siwaVerify is POST /api/siwa/verify — the one verifier for every platform.
// Sign-in (default): resolve-or-create the account behind the hashed sub and
// answer exactly like finishCeremony (token + proof; a fresh Apple assertion
// is the same "I just proved it's me" moment as a passkey ceremony — job 1).
// Link (`"link":true` + X-Ceremony-Proof): attach the Apple anchor to the
// proof's existing account instead, the same freshness bar as adding a
// passkey.
func (s *Server) siwaVerify(w http.ResponseWriter, r *http.Request) {
	if !s.siwaEnabled() {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	var req struct {
		IdentityToken string `json:"identity_token"`
		Nonce         string `json:"nonce"`
		Link          bool   `json:"link"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10)).Decode(&req); err != nil {
		http.Error(w, "bad request", http.StatusBadRequest)
		return
	}
	sub, err := verifySiwaToken(s.siwa, req.IdentityToken, s.siwaClientIDs, req.Nonce, time.Now())
	if err != nil {
		http.Error(w, "that sign-in couldn't be confirmed", http.StatusUnauthorized)
		return
	}
	subHash := s.siwaSubHash(sub)

	if req.Link {
		uid, ok := s.ceremonyUser(r)
		if !ok {
			http.Error(w, "confirm it's you first", http.StatusUnauthorized)
			return
		}
		conflict, err := s.store.insertSiwaAnchor(uid, subHash)
		if err != nil {
			http.Error(w, "db error", http.StatusInternalServerError)
			return
		}
		if conflict {
			http.Error(w, "that Apple ID already signs in somewhere else", http.StatusConflict)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"linked": true})
		return
	}

	uid, ok := s.store.siwaUser(subHash)
	created := false
	if !ok {
		// The seamless front door: an unknown Apple ID becomes a fresh
		// account on the spot — no separate registration ceremony. The vault
		// starts empty; the client builds and PUTs the first sealed blob.
		id, err := randToken()
		if err != nil {
			http.Error(w, "db error", http.StatusInternalServerError)
			return
		}
		if err := s.store.createUser(id); err != nil {
			http.Error(w, "db error", http.StatusInternalServerError)
			return
		}
		if _, err := s.store.insertSiwaAnchor(id, subHash); err != nil {
			http.Error(w, "db error", http.StatusInternalServerError)
			return
		}
		uid, created = id, true
	}
	tok, err := s.store.createLinkToken(uid)
	if err != nil {
		http.Error(w, "db error", http.StatusInternalServerError)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"token":   tok,
		"proof":   s.keys.mintCeremonyProof(uid),
		"created": created,
	})
}

// siwaReturn is POST /siwa/return — where Apple's web flow form_posts. It is
// a TRAMPOLINE, nothing more: bounce the fields to the app over the custom
// scheme (ASWebAuthenticationSession intercepts it) and let the app POST the
// token to /api/siwa/verify like every other caller. Verifying here would
// mean two verifiers; the fragment keeps the token out of request logs.
func (s *Server) siwaReturn(w http.ResponseWriter, r *http.Request) {
	if !s.siwaEnabled() {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, 64<<10)
	if err := r.ParseForm(); err != nil {
		http.Error(w, "bad request", http.StatusBadRequest)
		return
	}
	idToken := r.PostFormValue("id_token")
	state := r.PostFormValue("state")
	if idToken == "" || len(idToken) > 8192 || len(state) > 512 {
		http.Error(w, "bad request", http.StatusBadRequest)
		return
	}
	// A "web."-prefixed state was minted by the home page itself (home.js):
	// bounce back to the page — a relative redirect, same origin — and it
	// picks the fragment up on load. Every other state is a native app's
	// ASWebAuthenticationSession, which intercepts the custom scheme.
	if strings.HasPrefix(state, "web.") {
		http.Redirect(w, r, "/#siwa="+url.QueryEscape(idToken)+
			"&state="+url.QueryEscape(state), http.StatusSeeOther)
		return
	}
	http.Redirect(w, r, siwaReturnScheme+"#state="+url.QueryEscape(state)+
		"&id_token="+url.QueryEscape(idToken), http.StatusSeeOther)
}
