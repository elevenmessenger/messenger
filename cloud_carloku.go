package main

// 🤖 Cloud writes a moved space's plan into its Carloku settings bundle
// (docs/cloud-on-carloku.md § Plan out). Controld can't reach a space on
// Carloku, so for those spaces this replaces controlSetQuota and the
// replication push. Carloku re-renders the space's environment and restarts
// it itself when a value changed; a sleeping space reads it on its next wake.
//
// Which spaces are on Carloku is read from Carloku: a space whose label (the
// first DNS label of its host, e.g. "win" for win.11ch.at) has a settings
// bundle on app eleven. The move verbs create that bundle, so nothing extra
// has to be recorded.
//
// The credential is a Carloku service credential with role `operate`, bound
// to the one app (`carlos services create --role operate --app eleven …`):
// the narrowest role that may write a bundle. It can't read releases, logs
// beyond the app, or any other app.

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"
)

type carlokuClient struct {
	base    string // console origin, e.g. https://console.carloku.com
	account string // account sqid or name, as the CLI's --account
	app     string
	token   string
	http    *http.Client
}

// newCarlokuFromEnv returns nil (feature off) unless a token is configured.
func newCarlokuFromEnv() *carlokuClient {
	tok := strings.TrimSpace(os.Getenv("LCHAT_CARLOKU_TOKEN"))
	if tok == "" {
		return nil
	}
	return &carlokuClient{
		base:    strings.TrimRight(envOr("LCHAT_CARLOKU_CONSOLE", "https://console.carloku.com"), "/"),
		account: envOr("LCHAT_CARLOKU_ACCOUNT", "eleven"),
		app:     envOr("LCHAT_CARLOKU_APP", "eleven"),
		token:   tok,
		http:    &http.Client{Timeout: 20 * time.Second},
	}
}

func (c *carlokuClient) configURL(environment string) string {
	u := c.base + "/api/cli/apps/" + url.PathEscape(c.account) + "/" + url.PathEscape(c.app) + "/config"
	if environment != "" {
		u += "?environment=" + url.QueryEscape(environment)
	}
	return u
}

func (c *carlokuClient) do(method, u string, body any, out any) error {
	var rd io.Reader
	if body != nil {
		b, _ := json.Marshal(body)
		rd = bytes.NewReader(b)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, method, u, rd)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+c.token)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode != http.StatusOK {
		var e struct {
			Error string `json:"error"`
		}
		_ = json.Unmarshal(raw, &e)
		return fmt.Errorf("carloku %s: HTTP %d %s", method, resp.StatusCode, e.Error)
	}
	if out != nil {
		return json.Unmarshal(raw, out)
	}
	return nil
}

type carlokuVar struct {
	Key   string `json:"key"`
	Kind  string `json:"kind"`
	Value string `json:"value"`
}

type carlokuConfig struct {
	Version      string       `json:"version"`
	Environments []string     `json:"environments"`
	Vars         []carlokuVar `json:"vars"`
}

// bundles lists the app's named settings bundles (the default bundle's GET
// carries the list).
func (c *carlokuClient) bundles() (map[string]bool, error) {
	var cfg carlokuConfig
	if err := c.do("GET", c.configURL(""), nil, &cfg); err != nil {
		return nil, err
	}
	out := make(map[string]bool, len(cfg.Environments))
	for _, e := range cfg.Environments {
		out[e] = true
	}
	return out, nil
}

func (c *carlokuClient) bundle(environment string) (carlokuConfig, error) {
	var cfg carlokuConfig
	err := c.do("GET", c.configURL(environment), nil, &cfg)
	return cfg, err
}

// setPlain writes plain variables into one bundle, only if it is still at
// ifVersion (Carloku answers 412 otherwise, and nothing is written). A plain
// set replaces a sealed secret of the same name in the same write.
func (c *carlokuClient) setPlain(environment, ifVersion string, vars map[string]string) error {
	set := make(map[string]map[string]string, len(vars))
	for k, v := range vars {
		set[k] = map[string]string{"kind": "env", "value": v}
	}
	body := map[string]any{
		"environment": environment,
		"set":         set,
		"message":     "cloud: plan update",
	}
	if ifVersion != "" {
		body["if_version"] = ifVersion
	}
	return c.do("PUT", c.configURL(""), body, nil)
}

// carlokuLabel is the bundle a space would have: its host's first label.
func carlokuLabel(host string) string {
	label, _, _ := strings.Cut(strings.ToLower(host), ".")
	return label
}

// carlokuBundles is one listing per sweep; nil when the feature is off or
// Carloku can't be reached (every space then keeps the controld path, which
// for a moved space fails and is retried, as today).
func (s *cloudServer) carlokuBundles() map[string]bool {
	if s.carloku == nil {
		return nil
	}
	b, err := s.carloku.bundles()
	if err != nil {
		log.Printf("cloud: carloku: list bundles: %v", err)
		return nil
	}
	return b
}

// planVars is what a space's bundle should hold for its plan. Seats are
// the per-seat subscription's billed quantity, and 0 (no limit) on any other
// plan.
func (s *cloudServer) planVars(entitlement, tier string, people, seats int) map[string]string {
	vars := map[string]string{}
	if entitlement != "" {
		vars["LCHAT_ENTITLEMENT"] = entitlement
	}
	if cap := s.capFor(entitlement, tier, people); cap > 0 {
		vars["LCHAT_BLOB_QUOTA_BYTES"] = strconv.FormatInt(cap, 10)
	}
	if _, perSeat := s.seatCaps[tier]; !perSeat || entitlement != entPaid {
		seats = 0
	}
	vars["LCHAT_PAID_SEATS"] = strconv.Itoa(seats)
	return vars
}

// pushPlanCarloku brings one space's bundle up to its plan, writing only
// what differs. Returns whether it wrote.
func (s *cloudServer) pushPlanCarloku(id int64, host, label, entitlement, tier string, people, seats int) bool {
	want := s.planVars(entitlement, tier, people, seats)
	cfg, err := s.carloku.bundle(label)
	if err != nil {
		log.Printf("cloud: carloku plan %s: read bundle: %v (sweep will retry)", host, err)
		return false
	}
	have := map[string]carlokuVar{}
	for _, v := range cfg.Vars {
		have[v.Key] = v
	}
	diff := map[string]string{}
	for k, v := range want {
		// A sealed value (the move seals the whole env) can't be compared, so
		// it counts as different: the first push turns it plain.
		if h, ok := have[k]; !ok || h.Kind != "env" || h.Value != v {
			diff[k] = v
		}
	}
	if len(diff) == 0 {
		return false
	}
	if err := s.carloku.setPlain(label, cfg.Version, diff); err != nil {
		log.Printf("cloud: carloku plan %s: %v (sweep will retry)", host, err)
		return false
	}
	if q, err := strconv.ParseInt(want["LCHAT_BLOB_QUOTA_BYTES"], 10, 64); err == nil {
		_ = s.db.setQuotaBytes(id, q)
	}
	log.Printf("cloud: carloku plan %s → %s", host, entitlementLabel(entitlement, tier))
	return true
}
