package main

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
	"log"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"
)

// APNs support for the native iOS app ("Eleven"). Mirrors the Web Push path:
// the payload carries only the ciphertext blob + thread id — the app's
// Notification Service Extension decrypts on-device with keys from the
// Keychain, so the E2EE rule holds end to end (Apple relays ciphertext).
//
// Configured entirely by env; with no key configured the whole transport is a
// no-op, so instances without an APNs key behave exactly as before.
//
//	LCHAT_APNS_KEY      — the .p8 auth key (PEM), or base64 of it
//	LCHAT_APNS_KEY_ID   — the 10-char key id
//	LCHAT_APNS_TEAM_ID  — the Apple team id
//	LCHAT_APNS_TOPIC    — the app's bundle id
//
// Tokens are stored per device-session token (like Web Push subscriptions), so
// the same sender/active-user suppression rules apply. A token registered from
// a debug build sets sandbox=1 and is delivered via Apple's sandbox gateway.

// APNsToken is one registered iOS device, tied to the session token that made it.
// Only a hash of that token is persisted (it's a live credential); Token is the
// raw value on the way in, TokenHash is what comes back out and is matched on.
type APNsToken struct {
	APNsToken string
	Token     string // raw session token — input to addAPNsToken only, never stored
	TokenHash string // hashToken(Token); the persisted, matched-on value
	Sandbox   bool
}

func (db *DB) addAPNsToken(t APNsToken) error {
	sandbox := 0
	if t.Sandbox {
		sandbox = 1
	}
	// Persist only the token hash; the plaintext `token` column stays empty.
	_, err := db.sql.Exec(
		`INSERT INTO apns_tokens(apns_token, token, token_hash, sandbox, created_at)
		 VALUES(?, '', ?, ?, ?)
		 ON CONFLICT(apns_token) DO UPDATE SET token='', token_hash=excluded.token_hash, sandbox=excluded.sandbox`,
		t.APNsToken, hashToken(t.Token), sandbox, time.Now().Unix(),
	)
	return err
}

func (db *DB) listAPNsTokens() ([]APNsToken, error) {
	rows, err := db.sql.Query("SELECT apns_token, COALESCE(token_hash, ''), sandbox FROM apns_tokens")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []APNsToken{}
	for rows.Next() {
		var t APNsToken
		var sandbox int
		if err := rows.Scan(&t.APNsToken, &t.TokenHash, &sandbox); err != nil {
			return nil, err
		}
		t.Sandbox = sandbox == 1
		out = append(out, t)
	}
	return out, rows.Err()
}

func (db *DB) deleteAPNsToken(apnsToken string) error {
	_, err := db.sql.Exec("DELETE FROM apns_tokens WHERE apns_token = ?", apnsToken)
	return err
}

func (db *DB) deleteAPNsTokensForToken(token string) error {
	_, err := db.sql.Exec("DELETE FROM apns_tokens WHERE token_hash = ?", hashToken(token))
	return err
}

// apnsClient signs and sends. nil when unconfigured (transport disabled).
type apnsClient struct {
	key    *ecdsa.PrivateKey
	keyID  string
	teamID string
	topic  string
	http   *http.Client

	mu     sync.Mutex
	jwt    string
	jwtAge time.Time
}

// newAPNsClient reads the env config; returns nil (and logs why) when absent.
func newAPNsClient() *apnsClient {
	raw := os.Getenv("LCHAT_APNS_KEY")
	keyID := os.Getenv("LCHAT_APNS_KEY_ID")
	teamID := os.Getenv("LCHAT_APNS_TEAM_ID")
	topic := os.Getenv("LCHAT_APNS_TOPIC")
	if raw == "" || keyID == "" || teamID == "" || topic == "" {
		return nil // not configured — Web Push only
	}
	if !strings.Contains(raw, "BEGIN") { // base64-packed PEM (easier to pass as env)
		if dec, err := base64.StdEncoding.DecodeString(raw); err == nil {
			raw = string(dec)
		}
	}
	block, _ := pem.Decode([]byte(raw))
	if block == nil {
		log.Println("apns: LCHAT_APNS_KEY is not PEM; APNs disabled")
		return nil
	}
	parsed, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		log.Println("apns: bad key:", err, "— APNs disabled")
		return nil
	}
	ec, ok := parsed.(*ecdsa.PrivateKey)
	if !ok {
		log.Println("apns: key is not ECDSA; APNs disabled")
		return nil
	}
	log.Printf("apns: configured (team %s, key %s, topic %s)", teamID, keyID, topic)
	return &apnsClient{
		key: ec, keyID: keyID, teamID: teamID, topic: topic,
		http: &http.Client{Timeout: 15 * time.Second},
	}
}

// bearer returns a cached provider JWT, re-signed when older than ~50 minutes
// (Apple accepts 20–60; a stale token gets ExpiredProviderToken).
func (c *apnsClient) bearer() (string, error) {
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

var errAPNsGone = errors.New("apns: token gone")

// send posts one alert to one device. mutable-content lets the app's
// notification extension decrypt and rewrite the placeholder text.
func (c *apnsClient) send(deviceToken string, sandbox bool, threadID, blob string) error {
	payload, _ := json.Marshal(map[string]any{
		"aps": map[string]any{
			"alert":           map[string]string{"title": "New message"},
			"mutable-content": 1,
			"sound":           "default",
			"thread-id":       threadID,
		},
		// Same keys as the Web Push payload (sw.js) — the NSE mirrors it.
		"thread": threadID,
		"blob":   blob,
	})
	host := "https://api.push.apple.com"
	if sandbox {
		host = "https://api.sandbox.push.apple.com"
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
		return nil
	}
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 400))
	if resp.StatusCode == http.StatusGone || bytes.Contains(body, []byte("BadDeviceToken")) {
		return errAPNsGone
	}
	return fmt.Errorf("apns: status %d body=%q", resp.StatusCode, body)
}

// apnsFanOut applies the selectRecipients rules to APNs tokens (keep the filter
// in lockstep with push.go's selectRecipients) and sends concurrently. No-op
// when APNs isn't configured.
func (s *Server) apnsFanOut(threadID, blob, exceptToken string, skipActive bool, recipients map[string]bool) int {
	if s.apns == nil {
		return 0
	}
	tokens, err := s.db.listAPNsTokens()
	if err != nil {
		log.Println("apns: list tokens:", err)
		return 0
	}
	senderUser := ""
	exceptHash := ""
	if exceptToken != "" {
		exceptHash = hashToken(exceptToken)
		senderUser, _ = s.db.deviceTokenUser(exceptToken)
	}
	sem := make(chan struct{}, maxPushConcurrency)
	var wg sync.WaitGroup
	sent := 0
	selected := 0
	var mu sync.Mutex
	for _, t := range tokens {
		if exceptHash != "" && t.TokenHash == exceptHash {
			continue
		}
		uid, known := s.db.deviceTokenUserByHash(t.TokenHash)
		if senderUser != "" && known && uid == senderUser {
			continue
		}
		if skipActive && s.isUserActive(uid) {
			continue
		}
		if recipients != nil && (!known || !recipients[uid]) {
			continue
		}
		selected++
		wg.Add(1)
		sem <- struct{}{}
		go func(t APNsToken) {
			defer wg.Done()
			defer func() { <-sem }()
			err := s.apns.send(t.APNsToken, t.Sandbox, threadID, blob)
			switch {
			case err == nil:
				mu.Lock()
				sent++
				mu.Unlock()
			case errors.Is(err, errAPNsGone):
				_ = s.db.deleteAPNsToken(t.APNsToken)
			default:
				log.Println("apns:", err)
			}
		}(t)
	}
	wg.Wait()
	// Mirror push.go's summary line — silence here is indistinguishable from
	// "no registered iPhones", which makes push failures undebuggable.
	log.Printf("apns[msg]: %d token(s), %d after exclusions, %d sent", len(tokens), selected, sent)
	return sent
}
