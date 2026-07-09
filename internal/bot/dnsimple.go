package bot

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"
)

// The Go port of agent/dnsimple.mjs: a tiny DNSimple client for the
// connected-services prototype (docs/connected-services.md). The access token
// arrives inside a time-boxed, sealed capability grant, is held only for the
// duration of one call, and is never persisted on this host.

// dnsimpleClient talks to the DNSimple API (base overridable for tests via
// LCHAT_DNSIMPLE_BASE) and to the connect broker for the confidential OAuth
// exchange (the broker holds the client_secret; this sidecar never does).
type dnsimpleClient struct {
	base string
	http *http.Client
}

func newDNSimpleClient(base string) *dnsimpleClient {
	if base == "" {
		base = "https://api.dnsimple.com"
	}
	return &dnsimpleClient{base: strings.TrimRight(base, "/"), http: &http.Client{Timeout: 30 * time.Second}}
}

// apiGet does an authorized GET and decodes JSON, surfacing DNSimple's error
// message on a non-2xx (matching the Node client's error text).
func (c *dnsimpleClient) apiGet(token, path string, out any) error {
	req, err := http.NewRequest("GET", c.base+path, nil)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("Accept", "application/json")
	resp, err := c.http.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode/100 != 2 {
		if msg := jsonMessage(body); msg != "" {
			return fmt.Errorf("%s", msg)
		}
		return fmt.Errorf("DNSimple %d", resp.StatusCode)
	}
	if out != nil {
		return json.Unmarshal(body, out)
	}
	return nil
}

// jsonMessage pulls a {"message": "..."} field out of an error body, if present.
func jsonMessage(body []byte) string {
	var e struct {
		Message string `json:"message"`
	}
	_ = json.Unmarshal(body, &e)
	return e.Message
}

// whoami resolves the single account the token acts for. A user token spanning
// several accounts has no single account id — we refuse it, since registrar
// calls are account-scoped and we won't guess which account to spend from.
func (c *dnsimpleClient) whoami(token string) (int64, error) {
	var d struct {
		Data struct {
			Account struct {
				ID int64 `json:"id"`
			} `json:"account"`
		} `json:"data"`
	}
	if err := c.apiGet(token, "/v2/whoami", &d); err != nil {
		return 0, err
	}
	if d.Data.Account.ID == 0 {
		return 0, fmt.Errorf("that token isn't scoped to a single account — create an account access token")
	}
	return d.Data.Account.ID, nil
}

// Domain is one row for the DNSimple app's table.
type Domain struct {
	Name      string   `json:"name"`
	State     string   `json:"state"`
	AutoRenew bool     `json:"auto_renew"`
	ExpiresOn string   `json:"expires_on"`
	AccountID int64    `json:"account_id"`
	Price     *float64 `json:"price,omitempty"`
}

// listDomains returns the account's domains with best-effort per-domain renewal
// pricing (bounded concurrency — the list payload omits price). A pricing
// failure leaves that row's price nil ("—" in the app), never fails the list.
func (c *dnsimpleClient) listDomains(token string) ([]Domain, error) {
	account, err := c.whoami(token)
	if err != nil {
		return nil, err
	}
	var d struct {
		Data []struct {
			Name      string `json:"name"`
			State     string `json:"state"`
			AutoRenew bool   `json:"auto_renew"`
			ExpiresOn string `json:"expires_on"`
			AccountID int64  `json:"account_id"`
		} `json:"data"`
	}
	if err := c.apiGet(token, fmt.Sprintf("/v2/%d/domains?per_page=100", account), &d); err != nil {
		return nil, err
	}
	rows := make([]Domain, 0, len(d.Data))
	for _, r := range d.Data {
		if r.Name == "" {
			continue
		}
		acct := r.AccountID
		if acct == 0 {
			acct = account
		}
		rows = append(rows, Domain{Name: r.Name, State: r.State, AutoRenew: r.AutoRenew, ExpiresOn: r.ExpiresOn, AccountID: acct})
	}
	// Fetch renewal prices with at most 8 requests in flight.
	sem := make(chan struct{}, 8)
	var wg sync.WaitGroup
	for i := range rows {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			sem <- struct{}{}
			defer func() { <-sem }()
			var p struct {
				Data struct {
					RenewalPrice      *float64 `json:"renewal_price"`
					RegistrationPrice *float64 `json:"registration_price"`
				} `json:"data"`
			}
			path := fmt.Sprintf("/v2/%d/registrar/domains/%s/prices", account, url.PathEscape(rows[i].Name))
			if c.apiGet(token, path, &p) != nil {
				return // pricing is best-effort
			}
			if p.Data.RenewalPrice != nil {
				rows[i].Price = p.Data.RenewalPrice
			} else if p.Data.RegistrationPrice != nil {
				rows[i].Price = p.Data.RegistrationPrice
			}
		}(i)
	}
	wg.Wait()
	return rows, nil
}

// exchangeViaBroker swaps an authorization code for an access token via the
// connect broker (docs/connected-services.md), for any service the broker has
// an OAuth app for. These providers are confidential clients — the exchange
// needs the client_secret, which lives ONLY on the broker; this sidecar
// authenticates with a per-instance bearer token and gets back just the
// user's access token (which the caller seals to the member and drops).
func exchangeViaBroker(service, code, state, brokerURL, brokerToken string) (string, error) {
	if brokerURL == "" || brokerToken == "" {
		return "", fmt.Errorf("connect broker not configured on this sidecar (set LCHAT_CONNECT_BROKER_URL/_TOKEN)")
	}
	body, _ := json.Marshal(map[string]string{"service": service, "code": code, "state": state})
	req, err := http.NewRequest("POST", strings.TrimRight(brokerURL, "/")+"/api/exchange", bytes.NewReader(body))
	if err != nil {
		return "", err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+brokerToken)
	resp, err := (&http.Client{Timeout: 30 * time.Second}).Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	var d struct {
		AccessToken string `json:"access_token"`
		Message     string `json:"message"`
	}
	_ = json.Unmarshal(raw, &d)
	if resp.StatusCode/100 != 2 || d.AccessToken == "" {
		if d.Message != "" {
			return "", fmt.Errorf("%s", d.Message)
		}
		return "", fmt.Errorf("broker exchange %d", resp.StatusCode)
	}
	return d.AccessToken, nil
}
