package bot

// 🤖 What a Runtime asks of its space over HTTP. A path that needs to say who's
// asking says client.TokenHere, and the token itself is put in on the way out
// (internal/client/token.go), so it's never in an error or a log.

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"

	"github.com/coder/websocket"

	"lchat/internal/client"
)

// serverError is an answer from the space that wasn't a yes.
type serverError struct {
	path string
	code int
}

func (e *serverError) Error() string { return fmt.Sprintf("%s: server %d", e.path, e.code) }

// setConn is the socket to use from now on. A build or a run in the background
// can be sending as it changes.
func (r *Runtime) setConn(conn *websocket.Conn) {
	r.wmu.Lock()
	defer r.wmu.Unlock()
	r.conn = conn
}

func (r *Runtime) post(path string, body any, out any) error {
	data, err := json.Marshal(body)
	if err != nil {
		return err
	}
	resp, err := r.client.Post(r.Base+path, "application/json", strings.NewReader(string(data)))
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("%s: server %d", path, resp.StatusCode)
	}
	if out == nil {
		return nil
	}
	return json.NewDecoder(resp.Body).Decode(out)
}

// put sends a JSON PUT (the member-bots deploy endpoint).
func (r *Runtime) put(path string, body any) error {
	data, err := json.Marshal(body)
	if err != nil {
		return err
	}
	req, err := http.NewRequest(http.MethodPut, r.Base+path, strings.NewReader(string(data)))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := r.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("%s: server %d", path, resp.StatusCode)
	}
	return nil
}

// del sends a DELETE (the path says who it's for: client.TokenHere).
func (r *Runtime) del(path string) error {
	req, err := http.NewRequest(http.MethodDelete, r.Base+path, nil)
	if err != nil {
		return err
	}
	resp, err := r.client.Do(req)
	if err != nil {
		return err
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("%s: server %d", path, resp.StatusCode)
	}
	return nil
}

func (r *Runtime) get(path string, out any) error {
	sep := "?"
	if strings.Contains(path, "?") {
		sep = "&"
	}
	resp, err := r.client.Get(r.Base + path + sep + client.TokenHere)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("%s: server %d", path, resp.StatusCode)
	}
	return json.NewDecoder(resp.Body).Decode(out)
}

// postJSON POSTs a JSON body to an instance endpoint and decodes the response
// into out (nil to ignore it). The path says who it's for: client.TokenHere.
func (r *Runtime) postJSON(path string, body []byte, out any) error {
	resp, err := r.client.Post(r.Base+path, "application/json", strings.NewReader(string(body)))
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return &serverError{path, resp.StatusCode}
	}
	if out == nil {
		return nil
	}
	return json.NewDecoder(resp.Body).Decode(out)
}

// getText fetches a plain-text (ungated) endpoint — the authoring guide.
func (r *Runtime) getText(path string) (string, error) {
	resp, err := r.client.Get(r.Base + path)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("%s: server %d", path, resp.StatusCode)
	}
	b, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return "", err
	}
	return string(b), nil
}
