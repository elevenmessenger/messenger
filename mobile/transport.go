package core

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/coder/websocket"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Listener callbacks run on Go threads. Native adapters dispatch to their UI
// executor. A ready event means resync history: a socket isn't durable storage.
type Listener interface{ OnEvent(event string) }
type Transport struct {
	base   string
	token  string
	http   *http.Client
	mu     sync.Mutex
	cancel context.CancelFunc
	conn   *websocket.Conn
}

func NewTransport(base, token string) (*Transport, error) {
	u, err := url.Parse(base)
	if err != nil || u.Host == "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" || (u.Path != "" && u.Path != "/") {
		return nil, errors.New("invalid server origin")
	}
	// Local HTTP is for automated rigs / developer servers only. Never downgrade TLS.
	if u.Scheme != "https" && !(u.Scheme == "http" && (u.Hostname() == "localhost" || u.Hostname() == "127.0.0.1" || u.Hostname() == "10.0.2.2" || u.Hostname() == "::1")) {
		return nil, errors.New("server requires HTTPS")
	}
	if token == "" {
		return nil, errors.New("missing session")
	}
	return &Transport{base: strings.TrimRight(base, "/"), token: token, http: &http.Client{Timeout: 30 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}}, nil
}
func (t *Transport) request(method, path string, q url.Values, body any) (string, error) {
	if q == nil {
		q = url.Values{}
	}
	q.Set("token", t.token)
	var data []byte
	var err error
	if body != nil {
		data, err = json.Marshal(body)
		if err != nil {
			return "", err
		}
	}
	req, err := http.NewRequest(method, t.base+path+"?"+q.Encode(), bytes.NewReader(data))
	if err != nil {
		return "", errors.New("invalid request")
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := t.http.Do(req)
	// URL-bearing net errors include the token: never expose them to logs/UI.
	if err != nil {
		return "", errors.New("cannot reach server")
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return "", fmt.Errorf("server returned HTTP %d", resp.StatusCode)
	}
	data, err = io.ReadAll(io.LimitReader(resp.Body, 16*1024*1024+1))
	if err != nil || len(data) > 16*1024*1024 {
		return "", errors.New("invalid server response")
	}
	return string(data), nil
}

// Messages retains the original wire envelope and every payload kind.
func (t *Transport) Messages(thread string, after, before int64, limit int) (string, error) {
	if thread == "" || after < 0 || before < 0 || (after > 0 && before > 0) {
		return "", errors.New("invalid history cursor")
	}
	q := url.Values{"thread": {thread}}
	if after > 0 {
		q.Set("after", strconv.FormatInt(after, 10))
	}
	if before > 0 {
		q.Set("before", strconv.FormatInt(before, 10))
	}
	if limit > 0 {
		q.Set("limit", strconv.Itoa(min(limit, 1000)))
	}
	return t.request("GET", "/api/messages", q, nil)
}
func (t *Transport) PostMessage(thread, blob string) (string, error) {
	if thread == "" || blob == "" {
		return "", errors.New("empty message")
	}
	return t.request("POST", "/api/messages", nil, map[string]string{"thread_id": thread, "blob": blob})
}

// Start replaces the previous connection. Native adapters also gate queued
// callbacks by session epoch so sign-out cannot publish stale events.
func (t *Transport) Start(listener Listener) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.cancel != nil {
		t.cancel()
		t.conn = nil
	}
	if listener == nil {
		t.cancel = nil
		return
	}
	ctx, cancel := context.WithCancel(context.Background())
	t.cancel = cancel
	go t.listen(ctx, listener)
}
func (t *Transport) Stop() {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.cancel != nil {
		t.cancel()
		t.cancel = nil
		t.conn = nil
	}
}
func (t *Transport) listen(ctx context.Context, listener Listener) {
	delay := time.Second
	emit := func(s string) {
		if ctx.Err() == nil {
			listener.OnEvent(s)
		}
	}
	for ctx.Err() == nil {
		u, _ := url.Parse(t.base)
		if u.Scheme == "https" {
			u.Scheme = "wss"
		} else {
			u.Scheme = "ws"
		}
		u.Path = "/ws"
		u.RawQuery = url.Values{"token": {t.token}}.Encode()
		conn, _, err := websocket.Dial(ctx, u.String(), &websocket.DialOptions{HTTPClient: t.http})
		if err == nil {
			conn.SetReadLimit(256 * 1024)
			t.mu.Lock()
			if ctx.Err() != nil {
				t.mu.Unlock()
				conn.CloseNow()
				return
			}
			t.conn = conn
			t.mu.Unlock()
			emit(`{"type":"ready"}`)
			pingCtx, cancel := context.WithCancel(ctx)
			go func() {
				ticker := time.NewTicker(25 * time.Second)
				defer ticker.Stop()
				for {
					select {
					case <-pingCtx.Done():
						return
					case <-ticker.C:
						wctx, done := context.WithTimeout(pingCtx, 5*time.Second)
						_ = conn.Write(wctx, websocket.MessageText, []byte(`{"type":"ping"}`))
						done()
					}
				}
			}()
			started := time.Now()
			for ctx.Err() == nil {
				_, data, e := conn.Read(ctx)
				if e != nil {
					break
				}
				if json.Valid(data) {
					emit(string(data))
				}
			}
			cancel()
			t.mu.Lock()
			if t.conn == conn {
				t.conn = nil
			}
			t.mu.Unlock()
			conn.CloseNow()
			if time.Since(started) > time.Minute {
				delay = time.Second
			}
		}
		emit(`{"type":"disconnected"}`)
		select {
		case <-ctx.Done():
			return
		case <-time.After(delay):
		}
		delay = min(delay*2, 30*time.Second)
	}
}

// Send writes an already encrypted protocol frame; success means written to the
// socket, not accepted by the server. The server echo is the acknowledgement.
func (t *Transport) Send(frame string) error {
	if !json.Valid([]byte(frame)) {
		return errors.New("invalid frame")
	}
	t.mu.Lock()
	conn := t.conn
	t.mu.Unlock()
	if conn == nil {
		return errors.New("not connected")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if conn.Write(ctx, websocket.MessageText, []byte(frame)) != nil {
		return errors.New("message was not sent")
	}
	return nil
}

func (t *Transport) Connected() bool { t.mu.Lock(); defer t.mu.Unlock(); return t.conn != nil }
