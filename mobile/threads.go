package core

import (
	"encoding/json"
	"errors"
	"lchat/internal/e2ee"
	"strings"
)

type member struct {
	ID        string `json:"user_id"`
	Label     string `json:"label"`
	LabelBlob string `json:"label_blob"`
	PublicKey string `json:"public_key"`
}

func (e *Engine) roster() ([]member, error) {
	raw, err := e.transport.request("GET", "/api/roster", nil, nil)
	if err != nil {
		return nil, err
	}
	var r struct {
		Roster []member `json:"roster"`
	}
	if json.Unmarshal([]byte(raw), &r) != nil {
		return nil, errors.New("invalid roster")
	}
	return r.Roster, nil
}
func (e *Engine) People() (string, error) {
	roster, err := e.roster()
	if err != nil {
		return "", err
	}
	raw, _ := e.transport.request("GET", "/api/instance-key", nil, nil)
	var ik struct {
		Wrapped string `json:"wrapped"`
	}
	_ = json.Unmarshal([]byte(raw), &ik)
	key, _ := Unwrap(ik.Wrapped, e.session.UserPriv)
	out := []map[string]string{}
	for _, p := range roster {
		if p.ID == e.UserID() || p.PublicKey == "" {
			continue
		}
		name := p.Label
		if p.LabelBlob != "" {
			_ = e2ee.DecryptJSON(key, p.LabelBlob, &name)
		}
		if name == "" {
			name = "Member " + p.ID[:min(8, len(p.ID))]
		}
		out = append(out, map[string]string{"id": p.ID, "name": name})
	}
	return string(mustJSON(out)), nil
}

// CreateChat creates keys on-device and wraps a separate copy to each member.
// Member identities, routing and wrapped blobs are the only server-visible data.
func (e *Engine) CreateChat(kind, title, memberIDs string) (string, error) {
	if kind != "dm" && kind != "group" && kind != "self" {
		return "", errors.New("invalid chat kind")
	}
	var ids []string
	if json.Unmarshal([]byte(memberIDs), &ids) != nil || len(ids) > 50 {
		return "", errors.New("invalid members")
	}
	raw, err := e.transport.request("GET", "/api/me", nil, nil)
	if err != nil {
		return "", err
	}
	var me struct {
		ID string `json:"user_id"`
	}
	_ = json.Unmarshal([]byte(raw), &me)
	if me.ID == "" {
		return "", errors.New("identity unavailable")
	}
	selected := map[string]bool{me.ID: true}
	for _, id := range ids {
		selected[id] = true
	}
	if (kind == "dm" && len(selected) != 2) || (kind == "self" && len(selected) != 1) {
		return "", errors.New("choose the chat's members")
	}
	roster, err := e.roster()
	if err != nil {
		return "", err
	}
	pubs := map[string]string{me.ID: e.session.UserPub}
	for _, p := range roster {
		pubs[p.ID] = p.PublicKey
	}
	key, err := e2ee.GenerateKey()
	if err != nil {
		return "", err
	}
	grants := []map[string]string{}
	for id := range selected {
		pub := pubs[id]
		if pub == "" {
			return "", errors.New("member has no encryption key")
		}
		wrapped, err := e2ee.WrapThreadKey(e2ee.B64uEncode(key), pub)
		if err != nil {
			return "", err
		}
		grants = append(grants, map[string]string{"user_id": id, "wrapped": wrapped})
	}
	nameBlob := ""
	if kind == "group" {
		title = strings.TrimSpace(title)
		if title == "" {
			return "", errors.New("enter a group name")
		}
		nameBlob, err = e2ee.EncryptJSON(key, map[string]string{"name": title})
		if err != nil {
			return "", err
		}
	}
	return e.transport.request("POST", "/api/threads", nil, map[string]any{"token": e.session.Token, "kind": kind, "name_blob": nameBlob, "members": grants})
}
