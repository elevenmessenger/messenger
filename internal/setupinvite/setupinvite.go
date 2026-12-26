// Package setupinvite mints the setup invite: a one-time, admin-granting invite minted for a fresh
// instance's first user, so standing up a server lands its operator straight in
// the chat view (where the Eleven setup conversation takes over) instead of on
// /admin. See docs/conversational-onboarding.md.
//
// The link is /join/setup#<T>. Everything the server stores is derived from T
// exactly the way the browser does it (deriveInvite in crypto.js): the invite id
// and the claim hash via domain-separated HKDF. The minter here is the operator's
// control binary — the same trust context that already holds the admin token —
// so T never rides through anything the operator doesn't already control.
package setupinvite

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	"golang.org/x/crypto/hkdf"
)

// deriveInviteParts mirrors crypto.js deriveInvite: from the invite secret T
// (base64url), derive the invite id, the claim secret, and the claim hash the
// server stores. HKDF-SHA256 with an empty salt and domain-separated info
// strings; the wrap key (unused here — a setup invite wraps nothing) is a third
// derivation the client makes on its own.
func DeriveParts(tB64 string) (id, claimSecret, claimHash string, err error) {
	ikm, err := base64.RawURLEncoding.DecodeString(tB64)
	if err != nil {
		return "", "", "", fmt.Errorf("bad invite secret: %v", err)
	}
	derive := func(info string) (string, error) {
		out := make([]byte, 32)
		if _, err := io.ReadFull(hkdf.New(sha256.New, ikm, nil, []byte(info)), out); err != nil {
			return "", err
		}
		return base64.RawURLEncoding.EncodeToString(out), nil
	}
	if id, err = derive("lchat-invite-id"); err != nil {
		return "", "", "", err
	}
	if claimSecret, err = derive("lchat-invite-claim"); err != nil {
		return "", "", "", err
	}
	// hex SHA-256 of the claim secret string — matches the server's hashToken and
	// the browser's sha256hex.
	sum := sha256.Sum256([]byte(claimSecret))
	return id, claimSecret, hex.EncodeToString(sum[:]), nil
}

// mintSetupInvite creates a grants_admin key-invite on a running instance via
// its admin API and returns the full join link. client lets the caller reach the
// instance however it's listening (unix socket on the box, TCP locally); baseURL
// is what the printed link should start with (https://<host> in production).
func Mint(client *http.Client, apiBase, linkBase, adminToken string) (string, error) {
	t, id, claimHash, err := newSecret()
	if err != nil {
		return "", err
	}
	// An UNCLAIMED admin-granting link must not live forever — a stale one in
	// terminal scrollback or provisioning logs would mint an admin months later.
	// Seven days covers any realistic bootstrap; `lchat setup-invite` re-mints.
	if err := register(client, apiBase, adminToken, id, claimHash, 7*24*time.Hour); err != nil {
		return "", err
	}
	return linkBase + "/join/setup#" + t, nil
}

// newSecret makes a link's secret T and the two things the server is told
// about it. T is 16 random bytes, like the browser's randomSecret().
func newSecret() (t, id, claimHash string, err error) {
	var raw [16]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", "", "", err
	}
	t = base64.RawURLEncoding.EncodeToString(raw[:])
	id, _, claimHash, err = DeriveParts(t)
	return t, id, claimHash, err
}

// register tells the space about an invite that makes whoever claims it an admin.
func register(client *http.Client, apiBase, adminToken, id, claimHash string, life time.Duration) error {
	body, _ := json.Marshal(map[string]any{
		"id": id, "claim_hash": claimHash, "grants_admin": true,
		"expires": time.Now().Add(life).Unix(),
	})
	return call(client, "POST", apiBase+"/api/admin/key-invites", adminToken, body, nil)
}

// call makes one admin API request and reads the answer into out, if given.
func call(client *http.Client, method, url, adminToken string, body []byte, out any) error {
	req, err := http.NewRequest(method, url, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+adminToken)
	req.Header.Set("Content-Type", "application/json")
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		b, _ := io.ReadAll(resp.Body)
		return fmt.Errorf("%s: HTTP %d: %s", method, resp.StatusCode, strings.TrimSpace(string(b)))
	}
	if out == nil {
		return nil
	}
	return json.NewDecoder(resp.Body).Decode(out)
}
