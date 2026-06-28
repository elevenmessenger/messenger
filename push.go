package main

import (
	"encoding/json"
	"io"
	"log"
	"net/http"
	"time"

	webpush "github.com/SherClockHolmes/webpush-go"
)

// PushSub is a stored Web Push subscription, tied to the invite token that made it.
type PushSub struct {
	Endpoint string
	Token    string
	P256dh   string
	Auth     string
}

func (db *DB) addSubscription(s PushSub) error {
	_, err := db.sql.Exec(
		`INSERT INTO push_subscriptions(endpoint, token, p256dh, auth, created_at)
		 VALUES(?, ?, ?, ?, ?)
		 ON CONFLICT(endpoint) DO UPDATE SET
		   token=excluded.token, p256dh=excluded.p256dh, auth=excluded.auth`,
		s.Endpoint, s.Token, s.P256dh, s.Auth, time.Now().Unix(),
	)
	return err
}

func (db *DB) listSubscriptions() ([]PushSub, error) {
	rows, err := db.sql.Query("SELECT endpoint, token, p256dh, auth FROM push_subscriptions")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []PushSub{}
	for rows.Next() {
		var s PushSub
		if err := rows.Scan(&s.Endpoint, &s.Token, &s.P256dh, &s.Auth); err != nil {
			return nil, err
		}
		out = append(out, s)
	}
	return out, rows.Err()
}

func (db *DB) deleteSubscription(endpoint string) error {
	_, err := db.sql.Exec("DELETE FROM push_subscriptions WHERE endpoint = ?", endpoint)
	return err
}

func (db *DB) deleteSubscriptionsForToken(token string) error {
	_, err := db.sql.Exec("DELETE FROM push_subscriptions WHERE token = ?", token)
	return err
}

// ensureVAPID returns the server's VAPID keypair, generating and persisting one on
// first use. VAPID lets the server authenticate itself to the browser push services
// with no third-party account — it is unrelated to message encryption.
func (db *DB) ensureVAPID() (pub, priv string, err error) {
	pub, okPub, _ := db.getConfig("vapid_public")
	priv, okPriv, _ := db.getConfig("vapid_private")
	if okPub && okPriv {
		return pub, priv, nil
	}
	priv, pub, err = webpush.GenerateVAPIDKeys()
	if err != nil {
		return "", "", err
	}
	if err = db.setConfig("vapid_public", pub); err != nil {
		return "", "", err
	}
	if err = db.setConfig("vapid_private", priv); err != nil {
		return "", "", err
	}
	return pub, priv, nil
}

// pushNewMessage delivers the ciphertext blob to every subscription. The server
// never sees plaintext: the payload IS the same ciphertext stored in the DB, and
// the service worker decrypts it locally with the group key. Expired subscriptions
// (404/410) are pruned. Best-effort; runs in its own goroutine.
// pushNewMessage notifies everyone except the sender — you don't want a push on
// your own devices for a message you just sent. The sender is identified by the
// invite token from their WebSocket (their subscriptions carry the same token).
func (s *Server) pushNewMessage(blob, senderToken string) {
	payload, _ := json.Marshal(map[string]string{"blob": blob})
	s.sendToAll(payload, "msg", senderToken)
}

// sendTestPush delivers a generic "it works" notification to every subscriber,
// bypassing the message flow. Returns the number of successful sends.
func (s *Server) sendTestPush() int {
	payload, _ := json.Marshal(map[string]bool{"test": true})
	return s.sendToAll(payload, "test", "")
}

// sendToAll delivers a payload to every subscription (skipping any whose token
// equals exceptToken), pruning dead ones (404/410). Returns successful sends.
func (s *Server) sendToAll(payload []byte, kind, exceptToken string) int {
	subs, err := s.db.listSubscriptions()
	if err != nil {
		log.Println("push: list subs:", err)
		return 0
	}
	log.Printf("push[%s]: %d subscription(s)", kind, len(subs))
	sent := 0
	for _, sub := range subs {
		if exceptToken != "" && sub.Token == exceptToken {
			continue // don't notify the sender's own devices
		}
		resp, err := webpush.SendNotification(payload, &webpush.Subscription{
			Endpoint: sub.Endpoint,
			Keys:     webpush.Keys{P256dh: sub.P256dh, Auth: sub.Auth},
		}, &webpush.Options{
			// Pass the bare e-mail: webpush-go prepends "mailto:" itself. Passing
			// "mailto:…" yields "mailto:mailto:…", which Apple rejects (BadJwtToken).
			Subscriber:      "admin@luan.chat",
			VAPIDPublicKey:  s.vapidPub,
			VAPIDPrivateKey: s.vapidPriv,
			TTL:             60,
			Urgency:         webpush.UrgencyHigh,
		})
		if err != nil {
			log.Printf("push[%s]: send error: %v", kind, err)
			continue
		}
		if resp.StatusCode >= 200 && resp.StatusCode < 300 {
			sent++
			resp.Body.Close()
			log.Printf("push[%s]: status %d (%.45s…)", kind, resp.StatusCode, sub.Endpoint)
			continue
		}
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 400))
		resp.Body.Close()
		log.Printf("push[%s]: status %d body=%q (%.45s…)", kind, resp.StatusCode, string(body), sub.Endpoint)
		if resp.StatusCode == http.StatusNotFound || resp.StatusCode == http.StatusGone {
			_ = s.db.deleteSubscription(sub.Endpoint)
		}
	}
	return sent
}
