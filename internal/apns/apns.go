// Package apns holds the one authoritative APNs provider client: it parses the
// Apple .p8 auth key, signs the ES256 provider JWT, builds the alert envelope,
// and posts to Apple. It exists as its own importable package (not package main)
// so BOTH the messenger (direct mode, apns.go) and the push relay (push/) share
// exactly one copy.
//
// The aps envelope BuildPayload produces is a load-bearing E2E contract: the
// iOS Notification Service Extension mirrors it field-for-field to decrypt the
// ciphertext blob on-device. Apple only ever relays that ciphertext — the p8 is
// Apple *auth*, never a message-decryption key — so routing it through a relay
// does not weaken end-to-end encryption.
package apns

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// ErrGone means Apple will never deliver to this device token through this
// client: it's dead (HTTP 410 or a BadDeviceToken reason), or it belongs to
// another app (DeviceTokenNotForTopic, see post). Callers should prune the token.
var ErrGone = errors.New("apns: token gone")

// ParseKey turns the .p8 auth key — PEM, or base64 of the PEM (easier to pass
// as an env var) — into an ECDSA private key.
func ParseKey(raw string) (*ecdsa.PrivateKey, error) {
	if !strings.Contains(raw, "BEGIN") { // base64-packed PEM
		if dec, err := base64.StdEncoding.DecodeString(raw); err == nil {
			raw = string(dec)
		}
	}
	block, _ := pem.Decode([]byte(raw))
	if block == nil {
		return nil, errors.New("apns: key is not PEM")
	}
	parsed, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		return nil, fmt.Errorf("apns: bad key: %w", err)
	}
	ec, ok := parsed.(*ecdsa.PrivateKey)
	if !ok {
		return nil, errors.New("apns: key is not ECDSA")
	}
	return ec, nil
}

// ValidDeviceToken reports whether t looks like an APNs device token: hex,
// 1..200 chars. Rejecting non-hex is load-bearing, not cosmetic: the token is
// interpolated into the request URL path to Apple (/3/device/<token>), so a
// '/', '.', '?', or CR/LF could rewrite that path or smuggle a header. APNs
// tokens are hex, so this is lossless. Send enforces it; callers should too, at
// the point they accept a token, for a clearer error.
func ValidDeviceToken(t string) bool {
	if t == "" || len(t) > 200 {
		return false
	}
	for i := 0; i < len(t); i++ {
		c := t[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) {
			return false
		}
	}
	return true
}

// Client signs and sends. Safe for concurrent use.
type Client struct {
	key    *ecdsa.PrivateKey
	keyID  string
	teamID string
	topic  string
	http   *http.Client

	// APNs gateways, overridable in tests so a stub can stand in for Apple.
	prodHost    string
	sandboxHost string

	mu     sync.Mutex
	jwt    string
	jwtAge time.Time

	// 🤖 Apple has taken a push from this client, so its topic is right.
	accepted atomic.Bool
}

// New builds a Client from the raw key material + identifiers. It returns an
// error (never a silent nil) so each caller decides whether APNs is optional
// (the messenger falls back to Web Push) or fatal (the relay exits).
func New(rawKey, keyID, teamID, topic string) (*Client, error) {
	if rawKey == "" || keyID == "" || teamID == "" || topic == "" {
		return nil, errors.New("apns: incomplete config (need key, key id, team id, topic)")
	}
	key, err := ParseKey(rawKey)
	if err != nil {
		return nil, err
	}
	return &Client{
		key: key, keyID: keyID, teamID: teamID, topic: topic,
		http:        &http.Client{Timeout: 15 * time.Second},
		prodHost:    "https://api.push.apple.com",
		sandboxHost: "https://api.sandbox.push.apple.com",
	}, nil
}

// Topic is the app bundle id this client signs for.
func (c *Client) Topic() string { return c.topic }

// SetHosts overrides the APNs gateways. Tests only — it lets an httptest server
// stand in for Apple.
func (c *Client) SetHosts(prod, sandbox string) { c.prodHost, c.sandboxHost = prod, sandbox }

// bearer returns a cached provider JWT, re-signed when older than ~50 minutes
// (Apple accepts 20–60; a stale token gets ExpiredProviderToken).
func (c *Client) bearer() (string, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.jwt != "" && time.Since(c.jwtAge) < 50*time.Minute {
		return c.jwt, nil
	}
	b64 := func(b []byte) string { return base64.RawURLEncoding.EncodeToString(b) }
	header, _ := json.Marshal(map[string]string{"alg": "ES256", "kid": c.keyID})
	claims, _ := json.Marshal(map[string]any{"iss": c.teamID, "iat": time.Now().Unix()})
	signing := b64(header) + "." + b64(claims)
	digest := sha256.Sum256([]byte(signing))
	r, s, err := ecdsa.Sign(rand.Reader, c.key, digest[:])
	if err != nil {
		return "", err
	}
	// JOSE wants the raw fixed-width r||s, not ASN.1.
	sig := make([]byte, 64)
	r.FillBytes(sig[:32])
	s.FillBytes(sig[32:])
	c.jwt = signing + "." + b64(sig)
	c.jwtAge = time.Now()
	return c.jwt, nil
}

// BuildPayload builds the aps envelope. Exported so it can be pinned by a test
// (the NSE mirrors these exact keys — mutable-content lets the app decrypt and
// rewrite the placeholder title; thread/blob mirror the Web Push payload).
//
// id/at are the message's server id + created_at (seconds) — routing metadata
// the server already stores beside the ciphertext, added so the NSE can ingest
// the decrypted message into the device's local store at push time (the chat is
// already caught up when the notification is tapped). Still no content: Apple
// sees an integer sequence number and a timestamp it could infer from delivery
// anyway. Zero values are omitted (the test push has no message).
func BuildPayload(threadID, blob string, id, at int64) []byte {
	m := map[string]any{
		"aps": map[string]any{
			"alert":           map[string]string{"title": "New message"},
			"mutable-content": 1,
			"sound":           "default",
			"thread-id":       threadID,
		},
		"thread": threadID,
		"blob":   blob,
	}
	if id > 0 {
		m["id"] = id
		m["at"] = at
	}
	payload, _ := json.Marshal(m)
	return payload
}

// BuildAlertPayload builds the aps envelope for a PLAINTEXT banner — the
// changelog announcement to admins (internal/messenger/announce.go). Unlike
// BuildPayload there is no mutable-content and no ciphertext: the words are
// branding-class plaintext (the changelog ships in the binary and is announced
// publicly, never user content), so the system shows title/body as-is and the
// NSE never runs — which is also why the banner works on app builds that
// predate it. The `changelog` marker lets a tap route to the Admin app.
// Every banner to an admin carries it, not only release notes, so apps already
// out there keep opening Admin; `kind` is what tells them apart.
// Exported so the messenger and the relay can't drift (same rule as
// BuildPayload).
func BuildAlertPayload(a Alert) []byte {
	m := map[string]any{
		"aps": map[string]any{
			"alert": map[string]string{"title": a.Title, "body": a.Body},
			"sound": "default",
		},
		"changelog": true,
	}
	for k, v := range map[string]string{"kind": a.Kind, "space": a.Space, "note": a.Note} {
		if v != "" {
			m[k] = v
		}
	}
	payload, _ := json.Marshal(m)
	return payload
}

// 🤖 Alert is one plaintext banner to an admin. The last three only steer a
// tap, and each is left out when empty.
type Alert struct {
	Title, Body string
	Kind        string // KindNotes, KindReport, KindJoin or KindRelease
	Space       string // SpaceMark of the receiving device: which space this is
	Note        string // the first release note it tells of (KindNotes)
	Notes       []Note // every one it tells of, oldest first: for the relay, never sent to Apple
}

// Note is one release note in a banner. The relay uses the list to tell each
// phone of a note once, however many of its spaces announce it (push/told.go).
type Note struct {
	ID   string `json:"id"`
	Text string `json:"text"`
}

// CutBody keeps a banner's text inside Apple's 4 KB for the whole payload.
func CutBody(s string) string {
	if r := []rune(s); len(r) > maxBody {
		return string(r[:maxBody]) + "…"
	}
	return s
}

const maxBody = 800

const (
	KindNotes   = "notes"
	KindReport  = "report"
	KindJoin    = "join"
	KindRelease = "release"
)

// SpaceMark tells a phone in several spaces which one a banner came from: the
// start of the hash of the token that phone holds for the space. The space
// doesn't know its own address, and this way neither Apple nor the relay is
// told it. The app hashes its own tokens and looks for the match
// (AdminBanner.swift).
func SpaceMark(tokenHash string) string {
	if len(tokenHash) < 16 {
		return ""
	}
	return tokenHash[:16]
}

// 🤖 The approval banner (home/approvalpush.go): "a new device is asking to
// open your spaces" on the person's OTHER devices. The words are FIXED here
// — the caller sends none — so the push carries no device name, no code and
// nothing a caller chose, and a leaked relay token can't put its own text on
// a phone through this path. No mutable-content (nothing to decrypt; the NSE
// never runs). The `approval` marker routes a tap to the approval inbox.
const (
	ApprovalTitle = "A device wants to open your spaces"
	ApprovalBody  = "Only allow it if you’re setting it up right now."
)

// BuildApprovalPayload builds the approval banner's envelope. Exported so a
// test pins it (the app routes on the `approval` key).
func BuildApprovalPayload() []byte {
	payload, _ := json.Marshal(map[string]any{
		"aps": map[string]any{
			"alert":     map[string]string{"title": ApprovalTitle, "body": ApprovalBody},
			"sound":     "default",
			"thread-id": "eleven-approval",
		},
		"approval": true,
	})
	return payload
}

// SendApproval posts the fixed approval banner to one device. Same
// ErrGone/prune contract as Send.
func (c *Client) SendApproval(deviceToken string, sandbox bool) error {
	return c.post(deviceToken, sandbox, BuildApprovalPayload())
}

// Send posts one alert to one device, returning ErrGone when Apple says the
// token is dead so the caller can prune it.
func (c *Client) Send(deviceToken string, sandbox bool, threadID, blob string, id, at int64) error {
	return c.post(deviceToken, sandbox, BuildPayload(threadID, blob, id, at))
}

// SendAlert posts a plaintext banner (BuildAlertPayload) to one device. Same
// ErrGone/prune contract as Send.
func (c *Client) SendAlert(deviceToken string, sandbox bool, a Alert) error {
	return c.post(deviceToken, sandbox, BuildAlertPayload(a))
}

func (c *Client) post(deviceToken string, sandbox bool, payload []byte) error {
	if !ValidDeviceToken(deviceToken) {
		return errors.New("apns: invalid device token") // never ErrGone — not a prune signal
	}
	host := c.prodHost
	if sandbox {
		host = c.sandboxHost
	}
	req, err := http.NewRequest("POST", host+"/3/device/"+deviceToken, bytes.NewReader(payload))
	if err != nil {
		return err
	}
	token, err := c.bearer()
	if err != nil {
		return err
	}
	req.Header.Set("authorization", "bearer "+token)
	req.Header.Set("apns-topic", c.topic)
	req.Header.Set("apns-push-type", "alert")
	req.Header.Set("apns-priority", "10")
	resp, err := c.http.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 200 && resp.StatusCode < 300 {
		c.accepted.Store(true)
		return nil
	}
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 400))
	if resp.StatusCode == http.StatusGone || bytes.Contains(body, []byte("BadDeviceToken")) {
		return ErrGone
	}
	// 🤖 The token was issued to an app with another bundle id: a build someone
	// signed themselves, or one from before the app's id changed. It will never
	// work here. But a mistyped topic gets the same answer for EVERY token, and
	// pruning on that would empty the list, so it only counts once Apple has
	// taken a push from this client. Until then it's an ordinary error.
	if bytes.Contains(body, []byte("DeviceTokenNotForTopic")) && c.accepted.Load() {
		return ErrGone
	}
	return fmt.Errorf("apns: status %d body=%q", resp.StatusCode, body)
}
