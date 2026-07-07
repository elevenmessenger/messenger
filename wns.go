package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"os"
	"sync"
	"time"
)

// WNS (Windows Push Notification Service) support for the native Windows app
// ("Eleven", see windows/). Mirrors the APNs path (apns.go) exactly: the raw
// notification carries only the ciphertext blob + thread id — the app's background
// task decrypts on-device with a key from the Credential Locker (windows/Eleven
// PushManager), so the E2EE rule holds end to end. WNS, like Apple, only ever
// relays the sealed bytes.
//
// Configured entirely by env; with no credentials the transport is a no-op, so
// instances without WNS behave exactly as before.
//
//	LCHAT_WNS_SID    — the app's Package SID (the WNS client_id; "ms-app://…")
//	LCHAT_WNS_SECRET — the app's client secret (from Partner Center)
//
// Like the APNs .p8, these are *auth*, not a decryption key. Channel URIs are
// stored per device-session token (only a hash persisted), so the same
// sender/active-user suppression rules as Web Push and APNs apply.

// WNSToken is one registered Windows device (its WNS channel URI), tied to the
// session token that made it. Only a hash of that token is persisted.
type WNSToken struct {
	ChannelURI string
	Token      string // raw session token — input to addWNSToken only, never stored
	TokenHash  string // hashToken(Token); the persisted, matched-on value
}

func (db *DB) addWNSToken(t WNSToken) error {
	_, err := db.sql.Exec(
		`INSERT INTO wns_tokens(channel_uri, token_hash, created_at)
		 VALUES(?, ?, ?)
		 ON CONFLICT(channel_uri) DO UPDATE SET token_hash=excluded.token_hash`,
		t.ChannelURI, hashToken(t.Token), time.Now().Unix(),
	)
	return err
}

func (db *DB) listWNSTokens() ([]WNSToken, error) {
	rows, err := db.sql.Query("SELECT channel_uri, COALESCE(token_hash, '') FROM wns_tokens")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []WNSToken{}
	for rows.Next() {
		var t WNSToken
		if err := rows.Scan(&t.ChannelURI, &t.TokenHash); err != nil {
			return nil, err
		}
		out = append(out, t)
	}
	return out, rows.Err()
}

func (db *DB) deleteWNSToken(channelURI string) error {
	_, err := db.sql.Exec("DELETE FROM wns_tokens WHERE channel_uri = ?", channelURI)
	return err
}

func (db *DB) deleteWNSTokensForToken(token string) error {
	_, err := db.sql.Exec("DELETE FROM wns_tokens WHERE token_hash = ?", hashToken(token))
	return err
}

// errWNSGone maps WNS's channel-expired responses (404/410) to the same prune
// signal apnsFanOut uses for Apple's ErrGone.
var errWNSGone = errors.New("wns: channel gone")

// wnsSender abstracts "deliver this ciphertext blob to this channel". nil means WNS
// is disabled (other transports unaffected), exactly like a missing APNs key.
type wnsSender interface {
	send(channelURI, threadID, blob string) error
}

// wnsClient holds the Package SID + secret and gets/caches an OAuth access token
// from login.live.com (valid ~24h), then POSTs raw notifications to a channel URI.
type wnsClient struct {
	sid    string
	secret string
	http   *http.Client

	mu    sync.Mutex
	token string
	exp   time.Time
}

func newWNSClient() wnsSender {
	sid := os.Getenv("LCHAT_WNS_SID")
	secret := os.Getenv("LCHAT_WNS_SECRET")
	if sid == "" || secret == "" {
		if sid != "" || secret != "" {
			log.Println("wns: LCHAT_WNS_SID/LCHAT_WNS_SECRET incomplete — WNS disabled")
		}
		return nil
	}
	log.Println("wns: configured")
	return &wnsClient{sid: sid, secret: secret, http: &http.Client{Timeout: 20 * time.Second}}
}

// accessToken returns a cached token or fetches a fresh one via the client-
// credentials grant. WNS scope is the fixed "notify.windows.com".
func (c *wnsClient) accessToken() (string, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.token != "" && time.Now().Before(c.exp) {
		return c.token, nil
	}
	resp, err := c.http.PostForm("https://login.live.com/accesstoken.srf", url.Values{
		"grant_type":    {"client_credentials"},
		"client_id":     {c.sid},
		"client_secret": {c.secret},
		"scope":         {"notify.windows.com"},
	})
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("wns: oauth status %d", resp.StatusCode)
	}
	var out struct {
		AccessToken string `json:"access_token"`
		ExpiresIn   int    `json:"expires_in"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		return "", err
	}
	if out.AccessToken == "" {
		return "", errors.New("wns: empty access token")
	}
	ttl := out.ExpiresIn
	if ttl <= 0 {
		ttl = 3600
	}
	c.token = out.AccessToken
	c.exp = time.Now().Add(time.Duration(ttl-60) * time.Second) // refresh a minute early
	return c.token, nil
}

func (c *wnsClient) send(channelURI, threadID, blob string) error {
	tok, err := c.accessToken()
	if err != nil {
		return err
	}
	// The raw payload is the same sealed {thread, blob} the client's background task
	// decrypts. WNS never sees plaintext.
	body, _ := json.Marshal(map[string]string{"thread": threadID, "blob": blob})
	req, err := http.NewRequest("POST", channelURI, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+tok)
	req.Header.Set("Content-Type", "application/octet-stream")
	req.Header.Set("X-WNS-Type", "wns/raw")
	resp, err := c.http.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 512)) // drain for reuse
	switch {
	case resp.StatusCode >= 200 && resp.StatusCode < 300:
		return nil
	case resp.StatusCode == http.StatusGone || resp.StatusCode == http.StatusNotFound:
		return errWNSGone
	default:
		return fmt.Errorf("wns: status %d", resp.StatusCode)
	}
}

// wnsFanOut applies the selectRecipients rules to WNS channels (keep the filter in
// lockstep with push.go's selectRecipients and apns.go's apnsFanOut) and sends
// concurrently. No-op when WNS isn't configured.
func (s *Server) wnsFanOut(threadID, blob, exceptToken string, skipActive bool, recipients map[string]bool) int {
	if s.wns == nil {
		return 0
	}
	tokens, err := s.db.listWNSTokens()
	if err != nil {
		log.Println("wns: list tokens:", err)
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
		go func(t WNSToken) {
			defer wg.Done()
			defer func() { <-sem }()
			switch err := s.wns.send(t.ChannelURI, threadID, blob); {
			case err == nil:
				mu.Lock()
				sent++
				mu.Unlock()
			case errors.Is(err, errWNSGone):
				_ = s.db.deleteWNSToken(t.ChannelURI)
			default:
				log.Println("wns:", err)
			}
		}(t)
	}
	wg.Wait()
	log.Printf("wns[msg]: %d channel(s), %d after exclusions, %d sent", len(tokens), selected, sent)
	return sent
}
