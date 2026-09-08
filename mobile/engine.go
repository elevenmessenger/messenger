package core

import (
	"encoding/json"
	"errors"
	"lchat/internal/client"
	"lchat/internal/e2ee"

	"strings"
	"sync"
	"time"
)

// Join claims an invite locally. The returned session contains private keys:
// native hosts MUST store it in Keychain/Keystore-protected storage, never logs.
func Join(link, name string) (string, error) {
	invite, err := client.ParseInviteLink(link)
	if err != nil {
		return "", errors.New("copy the complete invite link including its secret")
	}
	if _, err = NewTransport(invite.Base, "validate"); err != nil {
		return "", err
	}
	name = strings.TrimSpace(name)
	if name == "" {
		name = invite.Name
	}
	if name == "" {
		return "", errors.New("enter your display name")
	}
	session, _, err := client.Join(invite.Base, invite.T, name)
	if err != nil {
		return "", errors.New("could not join; check your connection and use a fresh invite")
	}
	data, err := json.Marshal(session)
	return string(data), err
}

type Engine struct {
	transport      *Transport
	session        client.Session
	mu             sync.Mutex
	keys           map[string][]byte
	uid            string
	labelPublished bool
}

func NewEngine(sessionJSON string) (*Engine, error) {
	var s client.Session
	if json.Unmarshal([]byte(sessionJSON), &s) != nil || s.UserPriv == "" || s.Name == "" {
		return nil, errors.New("invalid saved session")
	}
	t, err := NewTransport(s.Base, s.Token)
	if err != nil {
		return nil, err
	}
	return &Engine{transport: t, session: s, keys: map[string][]byte{}}, nil
}
func (e *Engine) Start(listener Listener) { e.transport.Start(listener) }
func (e *Engine) Stop()                   { e.transport.Stop() }
func (e *Engine) Threads() (string, error) {
	raw, err := e.transport.request("GET", "/api/threads", nil, nil)
	if err != nil {
		return "", err
	}
	var result struct {
		Threads []map[string]any `json:"threads"`
	}
	if json.Unmarshal([]byte(raw), &result) != nil {
		return "", errors.New("invalid thread list")
	}
	// Labels and thread keys never leave this process after decryption.
	labels := map[string]string{}
	ikRaw, ikErr := e.transport.request("GET", "/api/instance-key", nil, nil)
	var ik struct {
		Wrapped string `json:"wrapped"`
	}
	var instanceKey []byte
	if ikErr == nil && json.Unmarshal([]byte(ikRaw), &ik) == nil {
		instanceKey, _ = Unwrap(ik.Wrapped, e.session.UserPriv)
	}
	rosterRaw, _ := e.transport.request("GET", "/api/roster", nil, nil)
	var roster struct {
		Roster []struct {
			ID    string `json:"user_id"`
			Label string `json:"label_blob"`
		} `json:"roster"`
	}
	if json.Unmarshal([]byte(rosterRaw), &roster) == nil && len(instanceKey) > 0 {
		for _, p := range roster.Roster {
			var name string
			if e2ee.DecryptJSON(instanceKey, p.Label, &name) == nil {
				labels[p.ID] = name
			}
		}
	}
	meRaw, _ := e.transport.request("GET", "/api/me", nil, nil)
	var me struct {
		ID string `json:"user_id"`
	}
	_ = json.Unmarshal([]byte(meRaw), &me)
	e.mu.Lock()
	e.uid = me.ID
	e.mu.Unlock()
	out := []map[string]any{}
	for _, t := range result.Threads {
		if t["hidden"] == true || t["kind"] == "space" {
			continue
		}
		id, _ := t["id"].(string)
		wrapped, _ := t["wrapped"].(string)
		key, _ := Unwrap(wrapped, e.session.UserPriv)
		title := "Chat"
		kind, _ := t["kind"].(string)
		if kind == "self" {
			title = "Notes"
		}
		if kind == "dm" {
			if members, ok := t["members"].([]any); ok {
				for _, m := range members {
					s, _ := m.(string)
					if s != me.ID && labels[s] != "" {
						title = labels[s]
					}
				}
			}
		}
		if len(key) > 0 {
			e.mu.Lock()
			e.keys[id] = key
			e.mu.Unlock()
			var n struct {
				Name  string `json:"name"`
				Title string `json:"title"`
				App   string `json:"app"`
			}
			blob, _ := t["name_blob"].(string)
			if e2ee.DecryptJSON(key, blob, &n) == nil {
				if n.Name != "" {
					title = n.Name
				} else if n.Title != "" {
					title = n.Title
				} else if n.App != "" {
					title = n.App
				}
			}
		}
		out = append(out, map[string]any{"id": id, "title": title, "kind": kind, "locked": len(key) == 0, "last_at": t["last_at"]})
	}
	e.mu.Lock()
	published := e.labelPublished
	e.mu.Unlock()
	if len(instanceKey) > 0 && !published {
		blob, _ := e2ee.EncryptJSON(instanceKey, e.session.Name)
		if _, err := e.transport.request("POST", "/api/label", nil, map[string]string{"token": e.session.Token, "label_blob": blob}); err == nil {
			e.mu.Lock()
			e.labelPublished = true
			e.mu.Unlock()
		}
	}
	data, err := json.Marshal(out)
	return string(data), err
}
func (e *Engine) key(thread string) ([]byte, error) {
	e.mu.Lock()
	key := e.keys[thread]
	e.mu.Unlock()
	if len(key) == 0 {
		return nil, errors.New("waiting for a member to share this chat’s key")
	}
	return key, nil
}

// History returns decrypted payloads with their original IDs, preserving edits,
// replies, attachments and app events for the native renderer.
func (e *Engine) History(thread string, before int64) (string, error) {
	key, err := e.key(thread)
	if err != nil {
		return "", err
	}
	raw, err := e.transport.Messages(thread, 0, before, 100)
	if err != nil {
		return "", err
	}
	var page struct {
		Messages []map[string]any `json:"messages"`
	}
	if json.Unmarshal([]byte(raw), &page) != nil {
		return "", errors.New("invalid history")
	}
	out := []map[string]any{}
	for _, m := range page.Messages {
		if target, ok := m["tombstone_of"].(float64); ok && target > 0 {
			delete(m, "blob")
			out = append(out, m)
			continue
		}
		blob, _ := m["blob"].(string)
		var p map[string]any
		if e2ee.DecryptJSON(key, blob, &p) != nil {
			m["unreadable"] = true
		} else {
			m["payload"] = p
		}
		delete(m, "blob")
		out = append(out, m)
	}
	data, err := json.Marshal(out)
	return string(data), err
}
func (e *Engine) Send(thread, text string) (string, error) {
	if strings.TrimSpace(text) == "" {
		return "", errors.New("enter a message")
	}
	return e.SendPayload(thread, string(mustJSON(map[string]any{"name": e.session.Name, "text": text, "ts": time.Now().UnixMilli()})))
}
func mustJSON(v any) []byte { b, _ := json.Marshal(v); return b }
func (e *Engine) SendPayload(thread, payload string) (string, error) {
	key, err := e.key(thread)
	if err != nil {
		return "", err
	}
	var p map[string]any
	if json.Unmarshal([]byte(payload), &p) != nil {
		return "", errors.New("invalid message")
	}
	p["name"] = e.session.Name
	e.mu.Lock()
	uid := e.uid
	e.mu.Unlock()
	if uid != "" {
		p["uid"] = uid
	}
	blob, err := e2ee.EncryptJSON(key, p)
	if err != nil {
		return "", err
	}
	return e.transport.PostMessage(thread, blob)
}
func (e *Engine) OpenFrame(frame string) (string, error) {
	var f map[string]any
	if json.Unmarshal([]byte(frame), &f) != nil {
		return "", errors.New("invalid event")
	}
	blob, _ := f["blob"].(string)
	if blob != "" {
		thread, _ := f["thread_id"].(string)
		key, err := e.key(thread)
		if err != nil {
			return "", err
		}
		var p map[string]any
		if err = e2ee.DecryptJSON(key, blob, &p); err != nil {
			return "", errors.New("cannot decrypt message")
		}
		f["payload"] = p
		delete(f, "blob")
	}
	return string(mustJSON(f)), nil
}

// Edit preserves the full original payload (attachments/replies included).
func (e *Engine) Edit(thread string, id int64, payload string) error {
	key, err := e.key(thread)
	if err != nil {
		return err
	}
	var p map[string]any
	if json.Unmarshal([]byte(payload), &p) != nil {
		return errors.New("invalid message")
	}
	p["name"] = e.session.Name
	e.mu.Lock()
	uid := e.uid
	e.mu.Unlock()
	if uid != "" {
		p["uid"] = uid
	}
	blob, err := e2ee.EncryptJSON(key, p)
	if err != nil {
		return err
	}
	return e.transport.Send(string(mustJSON(map[string]any{"type": "edit", "thread_id": thread, "message_id": id, "blob": blob})))
}
func (e *Engine) Delete(thread string, id int64) error {
	return e.transport.Send(string(mustJSON(map[string]any{"type": "delete", "thread_id": thread, "message_id": id})))
}

func (e *Engine) UserID() string { e.mu.Lock(); defer e.mu.Unlock(); return e.uid }
