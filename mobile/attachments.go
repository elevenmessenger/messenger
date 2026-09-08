package core

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"lchat/internal/e2ee"
	"net/http"
	"net/url"
	"strings"
)

const maxAttachment = 20 * 1024 * 1024

// Upload seals bytes before HTTP; filename/MIME only ride in the encrypted
// message's descriptor, never in upload headers or server metadata.
func (e *Engine) Upload(thread, name, mime string, plain []byte) (string, error) {
	if len(plain) > maxAttachment {
		return "", errors.New("attachment exceeds 20 MB")
	}
	key, err := e.key(thread)
	if err != nil {
		return "", err
	}
	sealed, err := Seal(key, plain)
	if err != nil {
		return "", err
	}
	raw, err := e.transport.binary("POST", "/api/upload", url.Values{"thread": {thread}}, sealed)
	if err != nil {
		return "", err
	}
	var result struct {
		ID string `json:"id"`
	}
	if json.Unmarshal(raw, &result) != nil || result.ID == "" {
		return "", errors.New("invalid upload response")
	}
	return string(mustJSON(map[string]any{"id": result.ID, "name": name, "type": mime, "size": len(plain)})), nil
}
func (e *Engine) Download(thread, id string) ([]byte, error) {
	if id == "" || strings.ContainsAny(id, "/.?%#\\") {
		return nil, errors.New("invalid attachment")
	}
	key, err := e.key(thread)
	if err != nil {
		return nil, err
	}
	sealed, err := e.transport.binary("GET", "/api/blob/"+url.PathEscape(id), nil, nil)
	if err != nil {
		return nil, err
	}
	return e2ee.DecryptBytes(key, sealed)
}
func (t *Transport) binary(method, path string, q url.Values, body []byte) ([]byte, error) {
	if q == nil {
		q = url.Values{}
	}
	q.Set("token", t.token)
	req, err := http.NewRequest(method, t.base+path+"?"+q.Encode(), bytes.NewReader(body))
	if err != nil {
		return nil, errors.New("invalid attachment request")
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/octet-stream")
	}
	resp, err := t.http.Do(req)
	if err != nil {
		return nil, errors.New("attachment transfer failed")
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, fmt.Errorf("attachment transfer: HTTP %d", resp.StatusCode)
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxAttachment+29))
	if err != nil || len(data) > maxAttachment+28 {
		return nil, errors.New("attachment exceeds 20 MB")
	}
	return data, nil
}
