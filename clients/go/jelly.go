// 🤖 Package jellyclient is an API-consumer client for Jelly on the Eleven
// foundation. The server stores every content field as an ECIES blob sealed
// to the team's public key and serves only ciphertext over its JSON API — it
// cannot decrypt what it stores. An API consumer therefore does what the web
// client does: it holds the team private key (delivered out-of-band with its
// bearer token) and opens blobs locally. This file is the crypto core plus a
// thin HTTP wrapper.
//
// Wire format (pinned cross-language by test/interop/seal-vector.json):
// base64url( ephPub(65, uncompressed P-256) || iv(12) || AES-256-GCM ct+tag ),
// key = HKDF-SHA256(ECDH x-coordinate, empty salt, info "jelly-seal", 32).
package jellyclient

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/hkdf"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
)

// sealInfo domain-separates Jelly's ECIES derivation — must match crypto.go
// and crypto.js.
const sealInfo = "jelly-seal"

func b64url(b []byte) string { return base64.RawURLEncoding.EncodeToString(b) }

// b64urlDecode tolerates padded/standard alphabets the way the server and
// browser decoders do, so keys copied through padding-happy tools still work.
func b64urlDecode(s string) ([]byte, error) {
	for _, enc := range []*base64.Encoding{base64.RawURLEncoding, base64.RawStdEncoding, base64.URLEncoding, base64.StdEncoding} {
		if b, err := enc.DecodeString(s); err == nil {
			return b, nil
		}
	}
	return nil, fmt.Errorf("bad base64")
}

// eciesKey derives the AES-256-GCM key for one ECDH pair. crypto/ecdh's
// ECDH() returns the shared point's X coordinate — the same bytes WebCrypto's
// deriveBits hands the browser — so every implementation feeds identical IKM
// to HKDF.
func eciesKey(priv *ecdh.PrivateKey, pub *ecdh.PublicKey) ([]byte, error) {
	secret, err := priv.ECDH(pub)
	if err != nil {
		return nil, err
	}
	return hkdf.Key(sha256.New, secret, nil, sealInfo, 32)
}

// parsePrivate accepts the form keys travel in: PKCS#8 DER, base64url.
func parsePrivate(privB64 string) (*ecdh.PrivateKey, error) {
	der, err := b64urlDecode(privB64)
	if err != nil {
		return nil, fmt.Errorf("private key: %w", err)
	}
	k, err := x509.ParsePKCS8PrivateKey(der)
	if err != nil {
		return nil, fmt.Errorf("private key: %w", err)
	}
	ec, ok := k.(*ecdsa.PrivateKey)
	if !ok {
		return nil, fmt.Errorf("private key: not an EC key")
	}
	return ec.ECDH()
}

// OpenSealed opens one sealed blob with the team private key and returns the
// plaintext bytes.
func OpenSealed(privB64, sealedB64 string) ([]byte, error) {
	buf, err := b64urlDecode(sealedB64)
	if err != nil {
		return nil, err
	}
	if len(buf) < 65+12+16 {
		return nil, fmt.Errorf("sealed blob too short")
	}
	ephPub, err := ecdh.P256().NewPublicKey(buf[:65])
	if err != nil {
		return nil, err
	}
	priv, err := parsePrivate(privB64)
	if err != nil {
		return nil, err
	}
	key, err := eciesKey(priv, ephPub)
	if err != nil {
		return nil, err
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	return gcm.Open(nil, buf[65:77], buf[77:], nil)
}

// OpenSealedJSON opens a sealed blob and parses it as JSON — the shape every
// content column stores.
func OpenSealedJSON(privB64, sealedB64 string) (any, error) {
	pt, err := OpenSealed(privB64, sealedB64)
	if err != nil {
		return nil, err
	}
	var v any
	if err := json.Unmarshal(pt, &v); err != nil {
		return nil, err
	}
	return v, nil
}

// Seal seals plaintext to the team public key (raw 65-byte point, base64url).
// Needed to POST comments and drafts, which must reach the server already
// opaque.
func Seal(pubB64 string, plaintext []byte) (string, error) {
	pubRaw, err := b64urlDecode(pubB64)
	if err != nil {
		return "", fmt.Errorf("team public key: %w", err)
	}
	pub, err := ecdh.P256().NewPublicKey(pubRaw)
	if err != nil {
		return "", fmt.Errorf("team public key: %w", err)
	}
	eph, err := ecdh.P256().GenerateKey(rand.Reader)
	if err != nil {
		return "", err
	}
	key, err := eciesKey(eph, pub)
	if err != nil {
		return "", err
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return "", err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return "", err
	}
	iv := make([]byte, 12)
	if _, err := rand.Read(iv); err != nil {
		return "", err
	}
	blob := append(eph.PublicKey().Bytes(), iv...)
	return b64url(gcm.Seal(blob, iv, plaintext, nil)), nil
}

// SealJSON seals any JSON-serialisable value.
func SealJSON(pubB64 string, v any) (string, error) {
	pt, err := json.Marshal(v)
	if err != nil {
		return "", err
	}
	return Seal(pubB64, pt)
}

// Client is the thin API wrapper. The bearer token authenticates; the team
// private key decrypts; the key is never sent anywhere.
type Client struct {
	BaseURL    string
	Token      string
	PrivateKey string // team private key, PKCS#8 DER base64url
	HTTPClient *http.Client
}

func New(baseURL, token, teamPrivateKey string) *Client {
	return &Client{BaseURL: strings.TrimRight(baseURL, "/"), Token: token, PrivateKey: teamPrivateKey}
}

func (c *Client) get(path string) (map[string]any, error) {
	req, err := http.NewRequest("GET", c.BaseURL+path, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+c.Token)
	hc := c.HTTPClient
	if hc == nil {
		hc = http.DefaultClient
	}
	resp, err := hc.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return nil, fmt.Errorf("GET %s: %s: %s", path, resp.Status, strings.TrimSpace(string(body)))
	}
	var out map[string]any
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		return nil, err
	}
	return out, nil
}

func asMap(v any) map[string]any { m, _ := v.(map[string]any); return m }

// openField opens row[sealedKey] and stores the payload's field (or, with
// field "", the whole payload) at row[plainKey]. Decrypt failures store nil —
// a consumer with the wrong key sees structure, never garbage, matching the
// web client's behaviour.
func (c *Client) openField(row map[string]any, sealedKey, plainKey, field string) {
	if row == nil {
		return
	}
	sealed, _ := row[sealedKey].(string)
	if sealed == "" {
		return
	}
	v, err := OpenSealedJSON(c.PrivateKey, sealed)
	if err != nil {
		row[plainKey] = nil
		return
	}
	switch {
	case field == "":
		row[plainKey] = v
	default:
		if m, ok := v.(map[string]any); ok {
			row[plainKey] = m[field]
		} else {
			row[plainKey] = nil
		}
	}
}

// Boot returns /api/boot — team identity (including the sealing public key),
// roster, mailboxes, labels. Nothing in it needs the private key.
func (c *Client) Boot() (map[string]any, error) { return c.get("/api/boot") }

// Conversations lists a view ("inbox" if empty; also "all", "archived",
// "spam", "trash", "snoozed", "sent"), decrypting subject, preview and
// contact name into plain fields beside their *_sealed originals.
func (c *Client) Conversations(view string) ([]map[string]any, error) {
	if view == "" {
		view = "inbox"
	}
	resp, err := c.get("/api/conversations?view=" + url.QueryEscape(view))
	if err != nil {
		return nil, err
	}
	list, _ := resp["conversations"].([]any)
	out := make([]map[string]any, 0, len(list))
	for _, item := range list {
		conv := asMap(item)
		if conv == nil {
			continue
		}
		c.openField(conv, "subject_sealed", "subject", "subject")
		c.openField(conv, "preview_sealed", "preview", "text")
		c.openField(asMap(conv["contact"]), "name_sealed", "name", "name")
		out = append(out, conv)
	}
	return out, nil
}

// Conversation fetches one conversation with its timeline decrypted:
// conversation.subject, each message's and internal note's payload under
// "body", and contact names.
func (c *Client) Conversation(id int64) (map[string]any, error) {
	resp, err := c.get(fmt.Sprintf("/api/conversations/%d", id))
	if err != nil {
		return nil, err
	}
	c.openField(asMap(resp["conversation"]), "subject_sealed", "subject", "subject")
	if msgs, ok := resp["messages"].([]any); ok {
		for _, m := range msgs {
			c.openField(asMap(m), "sealed", "body", "")
		}
	}
	if comments, ok := resp["comments"].([]any); ok {
		for _, cm := range comments {
			c.openField(asMap(cm), "sealed", "body", "")
		}
	}
	if contacts, ok := resp["contacts"].(map[string]any); ok {
		for _, ct := range contacts {
			c.openField(asMap(ct), "name_sealed", "name", "name")
		}
	}
	return resp, nil
}
