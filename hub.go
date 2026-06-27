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
	CreatedAt int64  `json:"created_at"`
	Blob      string `json:"blob"`
}

type wsReactionOut struct {
	Type      string          `json:"type"`
	MessageID int64           `json:"message_id"`
	Reactions []ReactionCount `json:"reactions"`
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
		if in.Type != "msg" && in.Type != "react" && in.Type != "unreact" {
			continue
		}
		// Re-check revocation so a revoked client can't keep posting or reacting.
		if _, rev, err := s.db.inviteStatus(token); err != nil || rev {
			return
		}

		switch in.Type {
		case "msg":
			if in.Blob == "" || len(in.Blob) > maxBlobBytes {
				continue
			}
			m, err := s.db.insertMessage(in.Blob)
			if err != nil {
				log.Println("insert message:", err)
				continue
			}
			out, _ := json.Marshal(wsOut{Type: "msg", ID: m.ID, CreatedAt: m.CreatedAt, Blob: m.Blob})
			s.hub.broadcast <- out
			// Notify subscribers who don't have the app open (best-effort, async).
			go s.pushNewMessage(m.Blob)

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
