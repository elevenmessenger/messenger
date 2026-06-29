package main

import (
	"context"
	"encoding/json"
	"log"
	"net/http"
	"time"

	"github.com/coder/websocket"
)

// maxBlobBytes caps a single ciphertext payload. Plenty for a chat line plus
// AES-GCM overhead; keeps a misbehaving client from flooding the DB.
const maxBlobBytes = 64 * 1024

// client is one connected browser. send is the per-client outbound queue; the
// hub never blocks on a slow client — it drops them instead.
type client struct {
	send chan []byte
}

// Hub fans out ciphertext blobs to every connected client. It only ever
// handles opaque bytes — it cannot read message contents.
type Hub struct {
	register   chan *client
	unregister chan *client
	broadcast  chan []byte
	clients    map[*client]bool
}

func newHub() *Hub {
	return &Hub{
		register:   make(chan *client),
		unregister: make(chan *client),
		broadcast:  make(chan []byte, 256),
		clients:    make(map[*client]bool),
	}
}

func (h *Hub) run() {
	for {
		select {
		case c := <-h.register:
			h.clients[c] = true
		case c := <-h.unregister:
			if h.clients[c] {
				delete(h.clients, c)
				close(c.send)
			}
		case b := <-h.broadcast:
			for c := range h.clients {
				select {
				case c.send <- b:
				default:
					// Backed-up client: drop it. Its read loop will clean up.
					delete(h.clients, c)
					close(c.send)
				}
			}
		}
	}
}

type wsIn struct {
	Type      string `json:"type"`
	Blob      string `json:"blob"`
	MessageID int64  `json:"message_id"`
	Emoji     string `json:"emoji"`
}

type wsOut struct {
	Type      string `json:"type"`
	ID        int64  `json:"id"`
	CreatedAt int64  `json:"created_at,omitempty"`
	Blob      string `json:"blob"`
	EditedAt  int64  `json:"edited_at,omitempty"`
}

// editWindow is how long after sending a message its author may still edit it.
// Enforced server-side against the message's created_at (see editMessage).
const editWindow = 15 * time.Minute

// activeWindow: a token counts as "active" (open + focused on some device) if it
// signalled within this window. New messages skip push to active tokens, so a
// chat you're reading on one device doesn't also notify your others.
const activeWindow = 45 * time.Second

func (s *Server) markActive(token string) {
	s.active.Store(token, time.Now().Unix())
}

func (s *Server) isActive(token string) bool {
	if v, ok := s.active.Load(token); ok {
		return time.Since(time.Unix(v.(int64), 0)) < activeWindow
	}
	return false
}

type wsReactionOut struct {
	Type      string          `json:"type"`
	MessageID int64           `json:"message_id"`
	Reactions []ReactionCount `json:"reactions"`
}

// wsTypingOut relays a typing indicator. Like everything else it carries only an
// opaque blob (the sender's name + expiry ride encrypted inside) — the server
// never stores it and never pushes it; it's a transient presence hint.
type wsTypingOut struct {
	Type string `json:"type"`
	Blob string `json:"blob"`
}

// allowedReactions is the fixed emoji set the UI offers. Restricting it keeps
// the (plaintext) emoji column to known values — no arbitrary strings.
var allowedReactions = map[string]bool{
	"👍": true, "❤️": true, "😂": true, "😮": true, "😢": true, "🎉": true,
}

func (s *Server) handleWS(w http.ResponseWriter, r *http.Request) {
	token := r.URL.Query().Get("token")
	exists, revoked, err := s.db.inviteStatus(token)
	if err != nil || !exists || revoked {
		http.Error(w, "invalid invite", http.StatusForbidden)
		return
	}

	conn, err := websocket.Accept(w, r, nil) // same-origin check is on by default
	if err != nil {
		return
	}
	conn.SetReadLimit(maxBlobBytes + 1024)

	cl := &client{send: make(chan []byte, 32)}
	s.hub.register <- cl

	ctx := r.Context()

	// Writer: drains this client's queue. Closing send (by the hub) ends it.
	go func() {
		defer conn.CloseNow()
		for b := range cl.send {
			wctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
			err := conn.Write(wctx, websocket.MessageText, b)
			cancel()
			if err != nil {
				return
			}
		}
	}()

	// Reader: accepts new ciphertext, stores it, and broadcasts to everyone.
	defer func() {
		s.hub.unregister <- cl
		conn.CloseNow()
	}()
	for {
		_, data, err := conn.Read(ctx)
		if err != nil {
			return
		}
		var in wsIn
		if json.Unmarshal(data, &in) != nil {
			continue
		}
		if in.Type == "active" {
			s.markActive(token) // this device is open + focused; mute its siblings' push
			continue
		}
		if in.Type != "msg" && in.Type != "edit" && in.Type != "react" && in.Type != "unreact" && in.Type != "typing" {
			continue
		}
		// Re-check revocation so a revoked client can't keep posting or reacting.
		if _, rev, err := s.db.inviteStatus(token); err != nil || rev {
			return
		}

		switch in.Type {
		case "typing":
			// Transient presence hint: relay the opaque blob to everyone (the
			// sender ignores its own echo) without storing or pushing it. The
			// receiver decrypts the name + expiry and shows it briefly.
			//
			// This is a dedicated relay-only frame, like "active"/"ping" — typing
			// isn't message-shaped (no id, created_at, reactions). If more
			// ephemeral kinds appear later, consider generalising to a plaintext
			// `ephemeral` flag on the frame (read by the server to skip storage —
			// it must live on the envelope, not the ciphertext, which stays E2E).
			if in.Blob == "" || len(in.Blob) > maxBlobBytes {
				continue
			}
			out, _ := json.Marshal(wsTypingOut{Type: "typing", Blob: in.Blob})
			s.hub.broadcast <- out

		case "msg":
			if in.Blob == "" || len(in.Blob) > maxBlobBytes {
				continue
			}
			m, err := s.db.insertMessage(in.Blob, hashToken(token))
			if err != nil {
				log.Println("insert message:", err)
				continue
			}
			out, _ := json.Marshal(wsOut{Type: "msg", ID: m.ID, CreatedAt: m.CreatedAt, Blob: m.Blob})
			s.hub.broadcast <- out
			// Notify others (not the sender), best-effort, async.
			go s.pushNewMessage(m.Blob, token)

		case "edit":
			if in.MessageID <= 0 || in.Blob == "" || len(in.Blob) > maxBlobBytes {
				continue
			}
			m, ok, err := s.db.editMessage(in.MessageID, in.Blob, hashToken(token), editWindow)
			if err != nil {
				log.Println("edit message:", err)
				continue
			}
			if !ok {
				continue // wrong author, too old, or unknown id — silently ignore
			}
			out, _ := json.Marshal(wsOut{Type: "edit", ID: m.ID, Blob: m.Blob, EditedAt: m.EditedAt})
			s.hub.broadcast <- out

		case "react", "unreact":
			if in.MessageID <= 0 || !allowedReactions[in.Emoji] {
				continue
			}
			if in.Type == "react" {
				err = s.db.addReaction(in.MessageID, token, in.Emoji)
			} else {
				err = s.db.removeReaction(in.MessageID, token, in.Emoji)
			}
			if err != nil {
				log.Println("reaction:", err)
				continue
			}
			counts, err := s.db.reactionCounts(in.MessageID)
			if err != nil {
				continue
			}
			out, _ := json.Marshal(wsReactionOut{Type: "reaction", MessageID: in.MessageID, Reactions: counts})
			s.hub.broadcast <- out
		}
	}
}
