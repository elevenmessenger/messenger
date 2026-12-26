package client

import (
	"net/http"
	"net/url"
	"strings"
)

// The space takes a member's token in the address, and an address gets about: a
// request that fails puts its own in the error, and errors go in logs. So the
// addresses this code makes only say TokenHere, and the token is put in on the
// way out, below anything that writes an error.

// TokenHere goes in an address where the token would.
const TokenHere = "token=" + standIn

const standIn = "me"

// WithToken is hc, asking base as whoever the token belongs to.
func WithToken(hc *http.Client, base, token string) *http.Client {
	out := *hc
	t := &tokenTransport{token: token, next: hc.Transport}
	if u, err := url.Parse(base); err == nil {
		t.host = u.Hostname()
	}
	if t.next == nil {
		t.next = http.DefaultTransport
	}
	out.Transport = t
	return &out
}

type tokenTransport struct {
	host, token string
	next        http.RoundTripper
}

func (t *tokenTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	q := req.URL.Query()
	if q.Get("token") != standIn || req.URL.Hostname() != t.host {
		return t.next.RoundTrip(req)
	}
	q.Set("token", t.token)
	req = req.Clone(req.Context())
	req.URL.RawQuery = q.Encode()
	resp, err := t.next.RoundTrip(req)
	if err == nil {
		// A redirect repeats the address it was asked for.
		if to := resp.Header.Get("Location"); to != "" {
			resp.Header.Set("Location", strings.ReplaceAll(to, "token="+url.QueryEscape(t.token), TokenHere))
		}
	}
	return resp, err
}
