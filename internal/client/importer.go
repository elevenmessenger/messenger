package client

// Importer-facing primitives: what `eleven import slack` (and any future
// history migrator) drives. A migrator mints a member per imported person,
// redeems each invite itself (so it temporarily holds each member's session),
// backfills their messages with their original timestamps, then hands each
// person their account via an add-device claim link. Every flow here is the
// Go mirror of something the web client already does — nothing new reaches
// the server in plaintext.

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"strings"

	"lchat/internal/e2ee"
)

// MemberPub identifies a member by id + roster public key — what thread and
// instance keys get wrapped to.
type MemberPub struct {
	UserID    string
	PublicKey string
}

// MintedInvite is a freshly-minted member invite. The server stores only the
// derived id + claim hash and creates the user row at mint time; the secret T
// stays with the minter (Join takes it to redeem).
type MintedInvite struct {
	UserID string
	T      string // the invite secret (base64url)
	Link   string // full /join link carrying the fragment
}

// BuildInviteFragment mirrors web/static/invite.js buildInviteFragment:
// "e1.<T>" or "e1.<T>~<encoded name>". PathEscape's output is within what
// the web's decodeURIComponent round-trips.
func BuildInviteFragment(t, name string) string {
	frag := invitePrefix + t
	if name != "" {
		frag += "~" + url.PathEscape(name)
	}
	return frag
}

// MintMemberInvite mints a fresh-person invite with the admin token — the
// migrator's way of creating one member per imported person. The returned T
// redeems the invite (Join) and rides only in the link fragment.
func MintMemberInvite(base, adminToken, name string) (MintedInvite, error) {
	base = strings.TrimRight(base, "/")
	t, err := e2ee.RandomSecret()
	if err != nil {
		return MintedInvite{}, err
	}
	inv, err := e2ee.DeriveInvite(t)
	if err != nil {
		return MintedInvite{}, err
	}
	var out struct {
		OK     bool   `json:"ok"`
		UserID string `json:"user_id"`
	}
	err = postBearerJSON(base+"/api/admin/key-invites", adminToken,
		map[string]any{"id": inv.ID, "claim_hash": inv.ClaimHash}, &out)
	if err != nil {
		return MintedInvite{}, err
	}
	if !out.OK || out.UserID == "" {
		return MintedInvite{}, fmt.Errorf("client: invite mint refused")
	}
	return MintedInvite{
		UserID: out.UserID,
		T:      t,
		Link:   base + "/join/join#" + BuildInviteFragment(t, name),
	}, nil
}

// CreateGroupThread generates a fresh thread key, wraps it to every member
// (this session's user must be in the set — the server enforces it), and
// creates the group with its name encrypted under the thread key. The key is
// cached, so the client can post and upload to the new thread immediately.
func (c *Client) CreateGroupThread(name string, members []MemberPub) (string, error) {
	c.init()
	key, err := e2ee.GenerateKey()
	if err != nil {
		return "", err
	}
	keyB64 := e2ee.B64uEncode(key)
	wire := make([]map[string]string, 0, len(members))
	for _, m := range members {
		wrapped, err := e2ee.WrapThreadKey(keyB64, m.PublicKey)
		if err != nil {
			return "", fmt.Errorf("client: wrap for %s: %w", m.UserID, err)
		}
		wire = append(wire, map[string]string{"user_id": m.UserID, "wrapped": wrapped})
	}
	nameBlob := ""
	if name != "" {
		if nameBlob, err = e2ee.EncryptJSON(key, map[string]string{"name": name}); err != nil {
			return "", err
		}
	}
	body, err := json.Marshal(map[string]any{
		"token": c.Session.Token, "kind": "group", "name_blob": nameBlob, "members": wire,
	})
	if err != nil {
		return "", err
	}
	var out struct {
		ThreadID string `json:"thread_id"`
	}
	if err := c.postJSON("/api/threads", body, &out); err != nil {
		return "", err
	}
	if out.ThreadID == "" {
		return "", fmt.Errorf("client: thread create refused")
	}
	c.mu.Lock()
	c.keys[out.ThreadID] = keyEntry{key: key, kind: "group"}
	c.mu.Unlock()
	return out.ThreadID, nil
}

// ImportMessage backfills one already-dated message: the payload is encrypted
// under the thread key exactly like Send, but posted to the doubly-gated
// /api/import/messages (this member's token AND the admin bearer) with its
// original created_at (epoch seconds; must be in the past). No broadcast, no
// push — backfill is not new activity. Returns the stored id, which importers
// record to wire source replies and reactions to their targets.
func (c *Client) ImportMessage(adminToken, threadID string, payload any, createdAt int64) (int64, error) {
	key, err := c.threadKey(threadID)
	if err != nil {
		return 0, err
	}
	blob, err := e2ee.EncryptJSON(key, payload)
	if err != nil {
		return 0, err
	}
	body, err := json.Marshal(map[string]any{"thread_id": threadID, "blob": blob, "created_at": createdAt})
	if err != nil {
		return 0, err
	}
	req, err := http.NewRequest("POST",
		c.Base+"/api/import/messages?token="+url.QueryEscape(c.Session.Token), bytes.NewReader(body))
	if err != nil {
		return 0, err
	}
	req.Header.Set("Authorization", "Bearer "+adminToken)
	req.Header.Set("Content-Type", "application/json")
	resp, err := c.hc.Do(req)
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return 0, fmt.Errorf("client: import: server %d", resp.StatusCode)
	}
	var stored struct {
		ID int64 `json:"id"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&stored); err != nil {
		return 0, err
	}
	return stored.ID, nil
}

// Upload encrypts raw bytes under the thread's key (crypto.js encryptBytes
// wire shape) and uploads them; the returned blob id is what a message
// payload's attachments[] references. The thread id tags the blob for GC only
// — the server stores ciphertext bytes it cannot open.
func (c *Client) Upload(threadID string, data []byte) (string, error) {
	key, err := c.threadKey(threadID)
	if err != nil {
		return "", err
	}
	sealed, err := e2ee.EncryptBytes(key, data)
	if err != nil {
		return "", err
	}
	u := c.Base + "/api/upload?token=" + url.QueryEscape(c.Session.Token) +
		"&thread=" + url.QueryEscape(threadID)
	resp, err := c.hc.Post(u, "application/octet-stream", bytes.NewReader(sealed))
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("client: upload: server %d", resp.StatusCode)
	}
	var out struct {
		ID string `json:"id"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		return "", err
	}
	return out.ID, nil
}

// MintAddDeviceLink mints a one-time sign-in link carrying this member's own
// keypair (the web's "Add a device" flow): the keypair is encrypted to a key
// derived from a fresh secret T and stored server-side; T rides only in the
// returned link's fragment. expiresIn is seconds until the unclaimed link
// dies (0 = never — right for a member's own backup; migrators minting claim
// links for others should always set it).
func (c *Client) MintAddDeviceLink(expiresIn int64) (string, error) {
	c.init()
	t, err := e2ee.RandomSecret()
	if err != nil {
		return "", err
	}
	inv, err := e2ee.DeriveInvite(t)
	if err != nil {
		return "", err
	}
	wrapped, err := e2ee.EncryptJSON(inv.WrapKey, map[string]string{
		"pub": c.Session.UserPub, "priv": c.Session.UserPriv,
	})
	if err != nil {
		return "", err
	}
	body, err := json.Marshal(map[string]any{
		"token": c.Session.Token, "id": inv.ID, "wrapped": wrapped,
		"claim_hash": inv.ClaimHash, "expires_in": expiresIn,
	})
	if err != nil {
		return "", err
	}
	if err := c.postJSON("/api/device-invites", body, nil); err != nil {
		return "", err
	}
	return c.Base + "/join/join#" + BuildInviteFragment(t, c.Session.Name), nil
}

// EnsureInstanceKey returns this member's instance key, bootstrapping the
// space's key when nobody holds one yet (a fresh, never-booted space — the
// migrator's case, mirroring shell.js setupInstanceKey). When other members
// already hold a key this session can't unwrap, it fails rather than
// split-braining the space with a second key; a grant must then come from a
// holder (the web's nudge flow).
func (c *Client) EnsureInstanceKey() ([]byte, error) {
	c.init()
	var ik struct {
		Wrapped string   `json:"wrapped"`
		Have    []string `json:"have"`
	}
	if err := c.get("/api/instance-key", &ik); err != nil {
		return nil, err
	}
	if ik.Wrapped != "" {
		keyB64, err := e2ee.UnwrapThreadKey(ik.Wrapped, c.Session.UserPriv)
		if err != nil {
			return nil, err
		}
		return e2ee.ImportKey(keyB64)
	}
	if len(ik.Have) > 0 {
		return nil, fmt.Errorf("client: the instance key is held by other members — a holder must grant it (or import before the space's first boot)")
	}
	key, err := e2ee.GenerateKey()
	if err != nil {
		return nil, err
	}
	me, err := c.Me()
	if err != nil {
		return nil, err
	}
	if err := c.GrantInstanceKey(key, []MemberPub{{UserID: me, PublicKey: c.Session.UserPub}}); err != nil {
		return nil, err
	}
	return key, nil
}

// GrantInstanceKey wraps the given instance key to each member and stores the
// (server-blind) grants — how a fresh member's published name becomes readable
// to everyone, and how a migrator lets each imported member self-label.
func (c *Client) GrantInstanceKey(key []byte, members []MemberPub) error {
	keyB64 := e2ee.B64uEncode(key)
	grants := make([]map[string]string, 0, len(members))
	for _, m := range members {
		wrapped, err := e2ee.WrapThreadKey(keyB64, m.PublicKey)
		if err != nil {
			return fmt.Errorf("client: wrap for %s: %w", m.UserID, err)
		}
		grants = append(grants, map[string]string{"user_id": m.UserID, "wrapped": wrapped})
	}
	body, err := json.Marshal(map[string]any{"token": c.Session.Token, "grants": grants})
	if err != nil {
		return err
	}
	return c.postJSON("/api/instance-key", body, nil)
}

// SetThreadRead advances this member's read watermark. lastReadAt is epoch
// SECONDS — it is compared against messages.created_at. A migrator sets each
// imported member's watermark to the import tail, so nobody's first sign-in
// opens onto years of "unread".
func (c *Client) SetThreadRead(threadID string, lastReadAt int64) error {
	body, err := json.Marshal(map[string]any{"token": c.Session.Token, "last_read_at": lastReadAt})
	if err != nil {
		return err
	}
	return c.postJSON("/api/threads/"+url.PathEscape(threadID)+"/read", body, nil)
}

// Signout revokes this session's device token server-side (push subscriptions
// too; the user's keys and any pending invites survive, so a minted claim
// link still works). A migrator calls it per imported member once their claim
// link exists — the importer's own credential for that member dies with it.
func (c *Client) Signout() error {
	body, err := json.Marshal(map[string]string{"token": c.Session.Token})
	if err != nil {
		return err
	}
	return c.postJSON("/api/device/signout", body, nil)
}

// postBearerJSON is postJSON with an Authorization bearer — the admin-gated
// endpoints a migrator drives before any member session exists.
func postBearerJSON(url, bearer string, in, out any) error {
	raw, err := json.Marshal(in)
	if err != nil {
		return err
	}
	req, err := http.NewRequest("POST", url, bytes.NewReader(raw))
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+bearer)
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("client: %s: server %d", url, resp.StatusCode)
	}
	if out == nil {
		return nil
	}
	return json.NewDecoder(resp.Body).Decode(out)
}
