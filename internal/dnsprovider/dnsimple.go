package dnsprovider

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	"lchat/internal/envvar"
)

// DNSimple writes DNSimple zone records. (The internal/bot DNSimple client
// is registrar/OAuth-only; the router needs record create/delete with a
// long-lived token.)
type DNSimple struct {
	base    string
	token   string
	account string // discovered via /v2/whoami on first use
}

// NewDNSimple builds the default DNS-01 backend from an account API token,
// honouring the LCHAT_DNSIMPLE_BASE override (kept here so all env reads for
// this backend live in one place).
func NewDNSimple(token string) *DNSimple {
	return &DNSimple{
		base:  envvar.Or("LCHAT_DNSIMPLE_BASE", "https://api.dnsimple.com"),
		token: token,
	}
}

// present satisfies Provider: create the challenge TXT, then hand back a
// closure that deletes it by the record id DNSimple returned. createTXT and
// deleteRecord are unchanged, so the DNSimple wire behaviour is byte-for-byte
// what it was before the seam existed.
func (d *DNSimple) Present(ctx context.Context, zone, name, value string) (func(context.Context) error, error) {
	id, err := d.createTXT(ctx, zone, name, value)
	if err != nil {
		return nil, fmt.Errorf("dnsimple: create TXT: %v", err)
	}
	return func(cctx context.Context) error { return d.deleteRecord(cctx, zone, id) }, nil
}

func (d *DNSimple) do(ctx context.Context, method, path string, body, out any) error {
	var rdr io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			return err
		}
		rdr = bytes.NewReader(raw)
	}
	req, err := http.NewRequestWithContext(ctx, method, d.base+path, rdr)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+d.token)
	req.Header.Set("Accept", "application/json")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	client := &http.Client{Timeout: 30 * time.Second}
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		msg, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return fmt.Errorf("%s %s: %s: %s", method, path, resp.Status, strings.TrimSpace(string(msg)))
	}
	if out != nil {
		return json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(out)
	}
	return nil
}

func (d *DNSimple) accountID(ctx context.Context) (string, error) {
	if d.account != "" {
		return d.account, nil
	}
	var who struct {
		Data struct {
			Account *struct {
				ID int64 `json:"id"`
			} `json:"account"`
		} `json:"data"`
	}
	if err := d.do(ctx, "GET", "/v2/whoami", nil, &who); err != nil {
		return "", err
	}
	if who.Data.Account == nil {
		return "", errors.New("whoami: token is not an account token")
	}
	d.account = fmt.Sprint(who.Data.Account.ID)
	return d.account, nil
}

func (d *DNSimple) createTXT(ctx context.Context, zone, name, content string) (int64, error) {
	acct, err := d.accountID(ctx)
	if err != nil {
		return 0, err
	}
	var created struct {
		Data struct {
			ID int64 `json:"id"`
		} `json:"data"`
	}
	err = d.do(ctx, "POST", "/v2/"+acct+"/zones/"+zone+"/records", map[string]any{
		"name": name, "type": "TXT", "content": content, "ttl": 60,
	}, &created)
	if err != nil {
		return 0, err
	}
	return created.Data.ID, nil
}

func (d *DNSimple) deleteRecord(ctx context.Context, zone string, id int64) error {
	acct, err := d.accountID(ctx)
	if err != nil {
		return err
	}
	return d.do(ctx, "DELETE", fmt.Sprintf("/v2/%s/zones/%s/records/%d", acct, zone, id), nil, nil)
}
