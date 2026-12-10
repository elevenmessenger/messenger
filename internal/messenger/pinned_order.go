package messenger

import (
	"encoding/json"
	"errors"
	"net/http"

	"lchat/internal/httpjson"
)

var errInvalidPinnedOrder = errors.New("order contains duplicate, unpinned, or inaccessible chats")

// Reorder only the submitted pins in their existing slots. A device may not
// hold keys for every chat, and filtered lists must not displace omitted pins.
func (db *DB) setPinnedOrder(userID string, ids []string) error {
	tx, err := db.sql.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	rows, err := tx.Query(`SELECT p.thread_id FROM pinned_threads p
        JOIN thread_members m ON m.thread_id=p.thread_id AND m.user_id=p.user_id
        JOIN threads t ON t.id=p.thread_id
        WHERE p.user_id=?
        ORDER BY p.position IS NULL, p.position,
          COALESCE((SELECT MAX(created_at) FROM messages WHERE thread_id=t.id AND tombstone_of IS NULL), t.created_at) DESC,
          COALESCE((SELECT MAX(id) FROM messages WHERE thread_id=t.id AND tombstone_of IS NULL), 0) DESC,
          t.created_at DESC, t.id`, userID)
	if err != nil {
		return err
	}
	current := []string{}
	members := map[string]bool{}
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			rows.Close()
			return err
		}
		current = append(current, id)
		members[id] = true
	}
	err = rows.Err()
	rows.Close()
	if err != nil {
		return err
	}
	submitted := map[string]bool{}
	for _, id := range ids {
		if !members[id] || submitted[id] {
			return errInvalidPinnedOrder
		}
		submitted[id] = true
	}
	next := 0
	for i, id := range current {
		if submitted[id] {
			current[i] = ids[next]
			next++
		}
	}
	for i, id := range current {
		if _, err := tx.Exec("UPDATE pinned_threads SET position=? WHERE user_id=? AND thread_id=?", i, userID, id); err != nil {
			return err
		}
	}
	return tx.Commit()
}

func (s *Server) broadcastPinnedChanged(uid string) {
	s.hub.broadcast <- outbound{members: map[string]bool{uid: true}, data: []byte(`{"type":"pinned_changed"}`)}
}

func (s *Server) postPinnedOrder(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Token string   `json:"token"`
		IDs   []string `json:"thread_ids"`
	}
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, 128<<10)).Decode(&body) != nil || len(body.IDs) < 2 || len(body.IDs) > 1000 {
		httpjson.Error(w, http.StatusBadRequest, "provide 2 to 1000 pinned chats")
		return
	}
	if !s.tokenOK(body.Token) {
		httpjson.Error(w, http.StatusForbidden, "not a member")
		return
	}
	uid, ok := s.db.deviceTokenUser(body.Token)
	if !ok {
		httpjson.Error(w, http.StatusForbidden, "no user for token")
		return
	}
	if err := s.db.setPinnedOrder(uid, body.IDs); err != nil {
		if errors.Is(err, errInvalidPinnedOrder) {
			httpjson.Error(w, http.StatusConflict, "pinned chats changed; refresh and try again")
		} else {
			httpjson.Error(w, http.StatusInternalServerError, "couldn't save pinned order")
		}
		return
	}
	s.broadcastPinnedChanged(uid)
	httpjson.Write(w, http.StatusOK, map[string]any{"ok": true})
}
