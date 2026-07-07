package bot

// Supervisor: one process, a directory of bots. `lchat bot run -dir <dir>`
// loads every session file it finds, spawns an Engine per identity, watches
// for new arrivals (the factory drops a session file when a member creates a
// bot), and restarts an engine when its charter is revised — a member-made
// bot is a row of data, never a deploy.
//
// File layout per bot, all beside the session (the existing sidecar
// convention): <name>.session.json (identity), <name>.session.json.charter.json
// (the latest ACCEPTED spec — a cache of the DM's charter.set log, so boot
// doesn't depend on refolding the DM), plus the usual .recipe.json for
// operator-authored trio bots.

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

// CharterPathFor mirrors RecipePathFor: the accepted-spec cache rides next to
// the session file it configures.
func CharterPathFor(sessionPath string) string { return sessionPath + ".charter.json" }

type charterFile struct {
	Name  string   `json:"name"`
	Glyph string   `json:"glyph,omitempty"`
	Spec  *BotSpec `json:"spec"`
}

type Supervisor struct {
	Base  string
	Dir   string
	AIKey string
	Logf  func(format string, args ...any)
	// Ready, if set, is forwarded to every engine (tests await the fleet).
	Ready func(name string)

	mu       sync.Mutex
	running  map[string]context.CancelFunc // session path → stop
	ctx      context.Context
	wg       sync.WaitGroup
	registry *Registry // the sidecar-wide tool catalog (toollane.go)
}

// Registry exposes the tool catalog (the factory validates drafts against it).
func (sv *Supervisor) Registry() *Registry { return sv.registry }

// Run scans the directory, spawns everything, and keeps watching for new
// session files until ctx ends.
func (sv *Supervisor) Run(ctx context.Context) error {
	sv.ctx = ctx
	sv.running = map[string]context.CancelFunc{}
	sv.registry = NewRegistry()
	sv.scan()
	t := time.NewTicker(2 * time.Second)
	defer t.Stop()
	for {
		select {
		case <-t.C:
			sv.scan()
		case <-ctx.Done():
			sv.wg.Wait()
			return ctx.Err()
		}
	}
}

func (sv *Supervisor) scan() {
	entries, err := os.ReadDir(sv.Dir)
	if err != nil {
		sv.logf("supervisor: scan: %v", err)
		return
	}
	for _, e := range entries {
		if e.IsDir() || !strings.HasSuffix(e.Name(), ".session.json") {
			continue
		}
		path := filepath.Join(sv.Dir, e.Name())
		sv.mu.Lock()
		_, up := sv.running[path]
		sv.mu.Unlock()
		if !up {
			sv.spawn(path)
		}
	}
}

// Adopt registers a factory-fresh bot: persist its session + charter beside
// the others and spawn its engine now (the scan would find it anyway; this
// just closes the gap so the hello and the first reply come from one process).
func (sv *Supervisor) Adopt(sess *Session, spec *BotSpec, glyph string) error {
	base := strings.ToLower(strings.Map(func(r rune) rune {
		if r >= 'a' && r <= 'z' || r >= '0' && r <= '9' {
			return r
		}
		if r >= 'A' && r <= 'Z' {
			return r + 32
		}
		return '-'
	}, sess.Name))
	path := filepath.Join(sv.Dir, base+".session.json")
	if err := sess.Save(path); err != nil {
		return err
	}
	if err := writeCharter(CharterPathFor(path), &charterFile{Name: sess.Name, Glyph: glyph, Spec: spec}); err != nil {
		return err
	}
	sv.spawn(path)
	return nil
}

// writeCharter persists the accepted-spec cache (charterPath is the
// .charter.json path itself).
func writeCharter(charterPath string, c *charterFile) error {
	raw, err := json.MarshalIndent(c, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(charterPath, raw, 0o600)
}

// spawn runs one bot's engine until the supervisor stops — or the bot's
// charter is revised, which cancels and relaunches it with the new spec.
func (sv *Supervisor) spawn(path string) {
	sess, err := LoadSession(path)
	if err != nil || sess == nil {
		sv.logf("supervisor: %s: %v", path, err)
		return
	}
	engCtx, cancel := context.WithCancel(sv.ctx)
	sv.mu.Lock()
	sv.running[path] = cancel
	sv.mu.Unlock()

	sv.wg.Add(1)
	go func() {
		defer sv.wg.Done()
		for {
			eng, err := sv.buildEngine(path, sess)
			if err != nil {
				sv.logf("supervisor: %s: %v", path, err)
				return
			}
			restart := make(chan struct{}, 1)
			eng.Restart = func() {
				select {
				case restart <- struct{}{}:
				default:
				}
			}
			runCtx, stop := context.WithCancel(engCtx)
			done := make(chan error, 1)
			go func() { done <- eng.Run(runCtx) }()
			select {
			case <-restart:
				stop()
				<-done
				sess, _ = LoadSession(path) // pick up anything the revision wrote
				continue
			case <-done:
				stop()
				if engCtx.Err() != nil {
					return
				}
				// Engine.Run only returns on ctx cancellation, so this is the
				// supervisor shutting down — nothing to relaunch.
				return
			}
		}
	}()
}

// buildEngine assembles one identity's engine. Member-made bots (session has
// an Owner) run their charter; the standard identities run their recipe file
// or per-name default, and — with a brain — get the builder (Factory), since
// they're exactly the vetted agents the server will let mint.
func (sv *Supervisor) buildEngine(path string, sess *Session) (*Engine, error) {
	eng := &Engine{Base: sv.Base, Session: sess, SessionPath: path, AIKey: sv.AIKey,
		Tools: sv.registry, Logf: sv.Logf}
	if sv.Ready != nil {
		name := sess.Name
		eng.Ready = func() { sv.Ready(name) }
	}
	if sess.Owner != "" {
		var c charterFile
		raw, err := os.ReadFile(CharterPathFor(path))
		if err != nil {
			return nil, err
		}
		if err := json.Unmarshal(raw, &c); err != nil {
			return nil, err
		}
		spec, err := ParseSpec(c.Spec)
		if err != nil {
			// Fail closed but with a voice: run a bare conversational engine
			// whose first duty is telling its owner the charter is broken.
			sv.logf("supervisor: %s charter invalid: %v", sess.Name, err)
			spec = &BotSpec{}
		}
		recipe, err := spec.Recipe()
		if err != nil {
			recipe = DefaultRecipe()
		}
		eng.Recipe = recipe
		eng.Spec = spec
		eng.CharterPath = CharterPathFor(path)
		eng.Glyph = c.Glyph
		return eng, nil
	}
	recipe, err := LoadRecipe(RecipePathFor(path))
	if err != nil {
		return nil, err
	}
	if recipe == nil {
		recipe = DefaultRecipeFor(sess.Name)
	}
	eng.Recipe = recipe
	if sv.AIKey != "" {
		eng.Factory = &Factory{Supervisor: sv}
	}
	// The standard identities provide the registry's tools — deterministic
	// capabilities other bots may use through the lane. (The trio is what an
	// operator runs here; member bots never provide, only use.)
	if sess.Name == "Eleven" || sess.Name == "Claude" {
		cl := ChangelogTool(sv.Base, sess)
		sv.registry.Register(cl)
		eng.Provides = []*ToolDef{cl}
	}
	return eng, nil
}

func (sv *Supervisor) logf(format string, args ...any) {
	if sv.Logf != nil {
		sv.Logf(format, args...)
	}
}
