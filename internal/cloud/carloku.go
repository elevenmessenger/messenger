package cloud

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
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"

	"lchat/internal/envvar"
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
		base: strings.TrimRight(envvar.Or("LCHAT_CARLOKU_CONSOLE", "https://console.carloku.com"), "/"),
		// The account's SQID, not its name: the console resolves a service
		// credential's account segment by sqid only (apicli.go,
		// PrincipalService: seg != acct.Sqid answers the same 404 as "no such
		// app"), so "eleven" 404'd every bundle read and write. Eleven's
		// account is bdr.
		account: envvar.Or("LCHAT_CARLOKU_ACCOUNT", "bdr"),
		app:     envvar.Or("LCHAT_CARLOKU_APP", "eleven"),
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

// carlokuError is a refusal from the console: its status and message, so
// callers can tell "already exists" or "no capacity" from a failure.
type carlokuError struct {
	Method string
	Status int
	Msg    string
	Code   string
}

func (e *carlokuError) Error() string {
	return fmt.Sprintf("carloku %s: HTTP %d %s", e.Method, e.Status, e.Msg)
}

func carlokuStatus(err error) int {
	var ce *carlokuError
	if errors.As(err, &ce) {
		return ce.Status
	}
	return 0
}

func (c *carlokuClient) do(method, u string, body any, out any) error {
	return c.doMsg(method, u, "", body, out)
}

// doMsg is do with an activity message, which the console records beside the
// change (a delete takes it as a header; a body carries its own).
func (c *carlokuClient) doMsg(method, u, message string, body any, out any) error {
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
	if message != "" {
		req.Header.Set("X-Carlos-Message", message)
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	// Any 2xx: a create answers 201, a delete on a claims console 202.
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		var e struct {
			Error string `json:"error"`
			Code  string `json:"code"`
		}
		_ = json.Unmarshal(raw, &e)
		return &carlokuError{Method: method, Status: resp.StatusCode, Msg: e.Error, Code: e.Code}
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
	// The key secrets for this app are sealed to, and the account sqid they
	// are bound to (present = seal v2). Public material: it only encrypts.
	SecretsPubkey  string `json:"secrets_pubkey"`
	SecretsAccount string `json:"secrets_account"`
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
	return c.setVars(environment, ifVersion, "cloud: plan update", vars, nil)
}

// ---- create and delete (docs/cloud-on-carloku.md § Create and delete) -----

// errCarlokuBundleExists: a create found the bundle name already taken (a
// sqid equal to a custom label). The caller burns the id and tries another.
var errCarlokuBundleExists = errors.New("carloku: a settings bundle with that name already exists")

// errCarlokuNoCapacity: the platform has no room (503) or the account's plan
// cap is reached (409 code "cap"). Answered to home as at_capacity.
var errCarlokuNoCapacity = errors.New("carloku: no capacity for another instance")

// sealer reads the app's sealing key from the default bundle's GET. One per
// create: the key can be replaced on the console, and a stale one would seal
// values no box opens (the console refuses those anyway, by sealed_to).
func (c *carlokuClient) sealer() (*carlokuSealer, error) {
	var cfg carlokuConfig
	if err := c.do("GET", c.configURL(""), nil, &cfg); err != nil {
		return nil, err
	}
	if cfg.SecretsPubkey == "" {
		return nil, errors.New("carloku: the console serves no secrets key for this app (is its fleet keyless?)")
	}
	return newCarlokuSealer(cfg.SecretsPubkey, cfg.SecretsAccount, c.app)
}

// setVars writes plain values and sealed secrets into one bundle in one CAS
// write: ifVersion "none" creates it (and fails closed if it exists), a
// version updates it only if unchanged, "" writes unconditionally. Secrets
// arrive in plaintext and are sealed here; nothing plaintext is sent.
func (c *carlokuClient) setVars(environment, ifVersion, message string, plain, secrets map[string]string) error {
	set := make(map[string]map[string]string, len(plain)+len(secrets))
	for k, v := range plain {
		set[k] = map[string]string{"kind": "env", "value": v}
	}
	if len(secrets) > 0 {
		sl, err := c.sealer()
		if err != nil {
			return err
		}
		fp := sl.fingerprint()
		for k, v := range secrets {
			env, err := sl.seal(v)
			if err != nil {
				return fmt.Errorf("seal %s: %w", k, err)
			}
			set[k] = map[string]string{"kind": "secret", "envelope": env, "sealed_to": fp}
		}
	}
	body := map[string]any{"environment": environment, "set": set, "message": message}
	if ifVersion != "" {
		body["if_version"] = ifVersion
	}
	err := c.do("PUT", c.configURL(""), body, nil)
	if ifVersion == "none" && carlokuStatus(err) == http.StatusPreconditionFailed {
		return errCarlokuBundleExists
	}
	return err
}

// createBundle makes a new space's bundle; errCarlokuBundleExists if taken.
func (c *carlokuClient) createBundle(environment string, plain, secrets map[string]string) error {
	return c.setVars(environment, "none", "cloud: new space", plain, secrets)
}

// clearBundle unsets every key in one bundle. Carloku has no door to delete
// a bundle, so an emptied one is what's left. An absent or empty bundle is
// already clear.
func (c *carlokuClient) clearBundle(environment string) error {
	if environment == "" {
		return errors.New("carloku: refusing to clear the default bundle")
	}
	cfg, err := c.bundle(environment)
	if err != nil {
		return err
	}
	if len(cfg.Vars) == 0 {
		return nil
	}
	keys := make([]string, 0, len(cfg.Vars))
	for _, v := range cfg.Vars {
		keys = append(keys, v.Key)
	}
	return c.do("PUT", c.configURL(""), map[string]any{
		"environment": environment, "unset": keys,
		"if_version": cfg.Version, "message": "cloud: space deleted",
	}, nil)
}

func (c *carlokuClient) instancesURL(host string) string {
	u := c.base + "/api/cli/apps/" + url.PathEscape(c.account) + "/" + url.PathEscape(c.app) + "/instances"
	if host != "" {
		u += "/" + url.PathEscape(host)
	}
	return u
}

// createInstance writes the instance record bound to its bundle, the same
// call `carlos instances create --environment` makes.
func (c *carlokuClient) createInstance(host, environment, channel string) error {
	err := c.do("POST", c.instancesURL(""), map[string]any{
		"host": host, "channel": channel, "environment": environment,
		"message": "cloud: new space",
	}, nil)
	var ce *carlokuError
	if errors.As(err, &ce) && (ce.Status == http.StatusServiceUnavailable || (ce.Status == http.StatusConflict && ce.Code == "cap")) {
		return errCarlokuNoCapacity
	}
	return err
}

// instanceExists reads one instance record.
func (c *carlokuClient) instanceExists(host string) (bool, error) {
	err := c.do("GET", c.instancesURL(host), nil, nil)
	if carlokuStatus(err) == http.StatusNotFound {
		return false, nil
	}
	return err == nil, err
}

// deleteInstance retires the record; the box stops serving it and keeps its
// parked copy. Already gone is success (the door is idempotent anyway).
func (c *carlokuClient) deleteInstance(host string) error {
	err := c.doMsg("DELETE", c.instancesURL(host), "cloud: space deleted", nil, nil)
	if carlokuStatus(err) == http.StatusNotFound {
		return nil
	}
	return err
}

// carlokuLabel is the bundle a space would have: its host's first label.
func carlokuLabel(host string) string {
	label, _, _ := strings.Cut(strings.ToLower(host), ".")
	return label
}

// carlokuBundles is one listing per sweep; nil when the feature is off or
// Carloku can't be reached (every space then keeps the controld path, which
// for a moved space fails and is retried, as today).
func (s *server) carlokuBundles() map[string]bool {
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
func (s *server) planVars(entitlement, tier string, people, seats int) map[string]string {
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
func (s *server) pushPlanCarloku(id int64, host, label, entitlement, tier string, people, seats int) bool {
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
