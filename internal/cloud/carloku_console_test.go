package cloud

import (
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"testing"

	"lchat/internal/httpjson"
)

// 🤖 consoleFake stands in for the Carloku console's config and instance
// doors, as far as cloud uses them: one app with a default bundle, named
// bundles (conditional writes, "none" creates, set and unset), sealed vars
// (envelope + sealed_to checked the way a fleet app's door checks them), and
// instance records. Tokens are role-checked like routedecls.go: the config
// write needs the operate token, the instance doors the instance token.
type consoleFake struct {
	mu        sync.Mutex
	priv      *ecdh.PrivateKey
	account   string // the sqid secrets bind to
	bundles   map[string]map[string]carlokuVar
	envelopes map[string]map[string]string // bundle → key → envelope
	versions  map[string]int
	instances map[string]string // host → environment
	sidecars  map[string]bool   // sidecar name → exists
	taken     map[string]bool   // sidecar names that hold a deleted one's data
	full      bool              // instance and sidecar creates answer 503
	app       string
	opTok     string
	instTok   string
	log       []string
}

func newConsoleFake(t *testing.T) (*consoleFake, *httptest.Server) {
	t.Helper()
	return newConsoleFakeApp(t, "eleven")
}

// newConsoleFakeApp is the fake for another app of the same account (the
// bots app, for the AI opt-in).
func newConsoleFakeApp(t *testing.T, app string) (*consoleFake, *httptest.Server) {
	t.Helper()
	priv, err := ecdh.P256().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	f := &consoleFake{priv: priv, account: "bdr", bundles: map[string]map[string]carlokuVar{},
		envelopes: map[string]map[string]string{}, versions: map[string]int{},
		instances: map[string]string{}, sidecars: map[string]bool{}, taken: map[string]bool{},
		opTok: "op-tok", instTok: "inst-tok", app: app}
	base := "/api/cli/apps/bdr/" + app
	mux := http.NewServeMux()
	mux.HandleFunc("GET "+base+"/config", func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		defer f.mu.Unlock()
		if !f.auth(w, r, f.opTok) {
			return
		}
		env := r.URL.Query().Get("environment")
		vars := []carlokuVar{}
		for _, v := range f.bundles[env] {
			vars = append(vars, carlokuVar{Key: v.Key, Kind: v.Kind, Value: v.Value})
		}
		out := map[string]any{"version": f.ver(env), "vars": vars,
			"secrets_pubkey":  base64.StdEncoding.EncodeToString(f.priv.PublicKey().Bytes()),
			"secrets_account": f.account}
		if env == "" {
			names := []string{}
			for n := range f.bundles {
				if n != "" {
					names = append(names, n)
				}
			}
			out["environments"] = names
		}
		httpjson.Write(w, http.StatusOK, out)
	})
	mux.HandleFunc("PUT "+base+"/config", func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		defer f.mu.Unlock()
		if !f.auth(w, r, f.opTok) {
			return
		}
		var body struct {
			Environment string                       `json:"environment"`
			Set         map[string]map[string]string `json:"set"`
			Unset       []string                     `json:"unset"`
			IfVersion   string                       `json:"if_version"`
		}
		json.NewDecoder(r.Body).Decode(&body)
		env := body.Environment
		if body.IfVersion != "" && body.IfVersion != f.ver(env) {
			httpjson.Write(w, http.StatusPreconditionFailed, map[string]any{"error": "bundle moved", "version": f.ver(env)})
			return
		}
		sealer, _ := newCarlokuSealer(base64.StdEncoding.EncodeToString(f.priv.PublicKey().Bytes()), f.account, f.app)
		for k, v := range body.Set {
			if v["kind"] == "secret" && (v["sealed_to"] != sealer.fingerprint() || v["value"] != "") {
				httpjson.Write(w, http.StatusBadRequest, map[string]any{"error": k + " sealed wrong"})
				return
			}
		}
		if f.bundles[env] == nil {
			f.bundles[env] = map[string]carlokuVar{}
			f.envelopes[env] = map[string]string{}
		}
		for _, k := range body.Unset {
			delete(f.bundles[env], k)
			delete(f.envelopes[env], k)
		}
		for k, v := range body.Set {
			f.bundles[env][k] = carlokuVar{Key: k, Kind: v["kind"], Value: v["value"]}
			if v["kind"] == "secret" {
				f.envelopes[env][k] = v["envelope"]
			}
		}
		f.versions[env]++
		f.log = append(f.log, "put "+env+" if="+body.IfVersion)
		httpjson.Write(w, http.StatusOK, map[string]any{"result": "ok"})
	})
	mux.HandleFunc("POST "+base+"/instances", func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		defer f.mu.Unlock()
		if !f.auth(w, r, f.instTok) {
			return
		}
		var body struct{ Host, Channel, Environment string }
		json.NewDecoder(r.Body).Decode(&body)
		switch {
		case f.full:
			httpjson.Write(w, http.StatusServiceUnavailable, map[string]any{"error": "no capacity"})
		case f.instances[body.Host] != "":
			httpjson.Write(w, http.StatusConflict, map[string]any{"error": "instance " + body.Host + " already exists"})
		default:
			f.instances[body.Host] = body.Environment
			f.log = append(f.log, "create "+body.Host+" env="+body.Environment+" ch="+body.Channel)
			httpjson.Write(w, http.StatusCreated, map[string]any{"host": body.Host})
		}
	})
	mux.HandleFunc("GET "+base+"/instances/{host}", func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		defer f.mu.Unlock()
		if !f.auth(w, r, f.instTok) {
			return
		}
		if f.instances[r.PathValue("host")] == "" {
			http.NotFound(w, r)
			return
		}
		httpjson.Write(w, http.StatusOK, map[string]any{"host": r.PathValue("host")})
	})
	mux.HandleFunc("DELETE "+base+"/instances/{host}", func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		defer f.mu.Unlock()
		if !f.auth(w, r, f.instTok) {
			return
		}
		delete(f.instances, r.PathValue("host"))
		f.log = append(f.log, "delete "+r.PathValue("host"))
		httpjson.Write(w, http.StatusOK, map[string]any{"result": "deleted"})
	})
	// The sidecar doors (apisidecars.go): instance role, create-only.
	mux.HandleFunc("GET "+base+"/sidecars/{name}", func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		defer f.mu.Unlock()
		if !f.auth(w, r, f.instTok) {
			return
		}
		if !f.sidecars[r.PathValue("name")] {
			http.NotFound(w, r)
			return
		}
		httpjson.Write(w, http.StatusOK, map[string]any{"name": r.PathValue("name")})
	})
	mux.HandleFunc("POST "+base+"/sidecars", func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		defer f.mu.Unlock()
		if !f.auth(w, r, f.instTok) {
			return
		}
		var body struct{ Name, Channel, Region string }
		json.NewDecoder(r.Body).Decode(&body)
		switch {
		case f.full:
			httpjson.Write(w, http.StatusConflict, map[string]any{"error": "plan cap", "code": "cap"})
		case f.sidecars[body.Name]:
			httpjson.Write(w, http.StatusConflict, map[string]any{"error": "sidecar " + body.Name + " already exists"})
		case f.taken[body.Name]:
			httpjson.Write(w, http.StatusConflict, map[string]any{"error": "the name " + body.Name + " still holds data from a deleted sidecar"})
		default:
			f.sidecars[body.Name] = true
			f.log = append(f.log, "sidecar "+body.Name+" ch="+body.Channel)
			httpjson.Write(w, http.StatusCreated, map[string]any{"name": body.Name})
		}
	})
	mux.HandleFunc("DELETE "+base+"/sidecars/{name}", func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		defer f.mu.Unlock()
		if !f.auth(w, r, f.instTok) {
			return
		}
		if !f.sidecars[r.PathValue("name")] {
			http.NotFound(w, r)
			return
		}
		delete(f.sidecars, r.PathValue("name"))
		f.log = append(f.log, "unsidecar "+r.PathValue("name"))
		httpjson.Write(w, http.StatusOK, map[string]any{"result": "deleted"})
	})
	ts := httptest.NewServer(mux)
	t.Cleanup(ts.Close)
	return f, ts
}

func (f *consoleFake) auth(w http.ResponseWriter, r *http.Request, want string) bool {
	if r.Header.Get("Authorization") != "Bearer "+want {
		http.NotFound(w, r) // the console's byte-identical 404 for a wrong role
		return false
	}
	return true
}

func (f *consoleFake) ver(env string) string {
	if _, ok := f.bundles[env]; !ok && env != "" {
		return "none"
	}
	return "v" + strconv.Itoa(f.versions[env])
}

// opened is the plaintext a box would render for one sealed var.
func (f *consoleFake) opened(t *testing.T, env, key string) string {
	t.Helper()
	f.mu.Lock()
	e := f.envelopes[env][key]
	f.mu.Unlock()
	if e == "" {
		t.Fatalf("%s has no sealed %s", env, key)
	}
	return openTestEnvelope(t, f.priv, f.account, f.app, e)
}

func (f *consoleFake) clients(ts *httptest.Server) (op, inst *carlokuClient) {
	mk := func(tok string) *carlokuClient {
		return &carlokuClient{base: ts.URL, account: "bdr", app: f.app, token: tok, http: ts.Client()}
	}
	return mk(f.opTok), mk(f.instTok)
}

func (f *consoleFake) has(entry string) bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	for _, l := range f.log {
		if strings.HasPrefix(l, entry) {
			return true
		}
	}
	return false
}

// The bundle create: plain and sealed values in one write, made only if the
// name is free; a second create of the same name fails closed.
func TestCarlokuCreateBundle(t *testing.T) {
	f, ts := newConsoleFake(t)
	op, _ := f.clients(ts)
	err := op.createBundle("k3x", map[string]string{"LCHAT_ENTITLEMENT": "free"},
		map[string]string{"LCHAT_ADMIN_TOKEN": "adm-1"})
	if err != nil {
		t.Fatal(err)
	}
	if got := f.bundles["k3x"]["LCHAT_ENTITLEMENT"]; got.Kind != "env" || got.Value != "free" {
		t.Fatalf("plain var: %+v", got)
	}
	if f.bundles["k3x"]["LCHAT_ADMIN_TOKEN"].Value != "" {
		t.Fatal("a secret's plaintext reached the console")
	}
	if got := f.opened(t, "k3x", "LCHAT_ADMIN_TOKEN"); got != "adm-1" {
		t.Fatalf("sealed admin token opened as %q", got)
	}
	if !f.has("put k3x if=none") {
		t.Fatalf("not a create-only write: %v", f.log)
	}
	if err := op.createBundle("k3x", map[string]string{"X": "1"}, nil); err != errCarlokuBundleExists {
		t.Fatalf("second create: %v", err)
	}
}

// clearBundle empties a bundle and leaves an absent one alone; it never
// touches the default bundle.
func TestCarlokuClearBundle(t *testing.T) {
	f, ts := newConsoleFake(t)
	op, _ := f.clients(ts)
	if err := op.createBundle("k3x", map[string]string{"A": "1"}, map[string]string{"B": "2"}); err != nil {
		t.Fatal(err)
	}
	if err := op.clearBundle("k3x"); err != nil {
		t.Fatal(err)
	}
	if len(f.bundles["k3x"]) != 0 {
		t.Fatalf("left behind: %v", f.bundles["k3x"])
	}
	if err := op.clearBundle("nope"); err != nil {
		t.Fatalf("absent bundle: %v", err)
	}
	if err := op.clearBundle(""); err == nil {
		t.Fatal("cleared the default bundle")
	}
}

// The instance doors: create bound to its bundle, read, delete (twice is
// fine), and a full platform reads as no capacity. The operate token can't
// reach them.
func TestCarlokuInstanceDoors(t *testing.T) {
	f, ts := newConsoleFake(t)
	op, inst := f.clients(ts)
	if err := inst.createInstance("k3x.11ch.at", "k3x", "edge"); err != nil {
		t.Fatal(err)
	}
	if !f.has("create k3x.11ch.at env=k3x ch=edge") {
		t.Fatalf("create: %v", f.log)
	}
	if ok, err := inst.instanceExists("k3x.11ch.at"); !ok || err != nil {
		t.Fatalf("exists: %v %v", ok, err)
	}
	if err := inst.createInstance("k3x.11ch.at", "k3x", "edge"); carlokuStatus(err) != http.StatusConflict {
		t.Fatalf("duplicate create: %v", err)
	}
	if err := op.createInstance("other.11ch.at", "other", "edge"); err == nil {
		t.Fatal("the operate token created an instance")
	}
	for i := 0; i < 2; i++ {
		if err := inst.deleteInstance("k3x.11ch.at"); err != nil {
			t.Fatalf("delete %d: %v", i, err)
		}
	}
	if ok, _ := inst.instanceExists("k3x.11ch.at"); ok {
		t.Fatal("still there")
	}
	f.full = true
	if err := inst.createInstance("z.11ch.at", "z", "edge"); err != errCarlokuNoCapacity {
		t.Fatalf("full: %v", err)
	}
}
