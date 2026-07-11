package main

// The activator (issue #550 Part 4 v2, Phase 2): instances hibernate. When the
// router is given an S3 bucket (LCHAT_HIBERNATE_BUCKET) it stops relying on
// systemd to keep instance processes alive and instead runs them as its own
// children, on demand — "units are for the router, instances are its
// children". A request for a host with no live process claims the per-host S3
// single-writer lease, restores the DB from S3 if the local copy is missing,
// spawns the instance, and proxies; after an idle window the instance is
// checkpointed back to S3, the lease released, and the process stopped. State
// parks in S3 as ciphertext (an instance DB is opaque blobs plus routing
// metadata the server already sees — the E2EE rule makes the bucket
// threat-model-free); processes exist only while someone's talking.
//
// Scope (this phase): ONE box. No gossip/HRW placement, no peer proxying —
// membership of one, hash picks self, leases uncontested except against a
// previous incarnation of ourselves. Explicit non-goals held for follow-ups:
//   - No bot sidecar co-spawn: a hibernating instance's sidecar isn't managed
//     (a running sidecar's WebSocket also holds the instance awake forever).
//
// Opt-in is PER HOST (routes.hibernate, registry.go): with the bucket env set,
// only flagged instances are activator-managed; the rest stay on their systemd
// units and are proxied straight. That's what makes a production canary safe —
// the env ships fleet-wide as a no-op, then `lchat hibernate <host> --on`
// (control.go) migrates exactly one instance: its unit stops, the flag flips,
// and the first request wakes it here.
//
// The due-time index (a former non-goal, now in): scheduled future-messages/
// reminders fire on time even while their instance sleeps. At sleep the stop
// path asks the instance for its earliest pending delivery (GET /api/next-due
// over the socket, admin-gated) and records it in the registry (routes.next_due
// — persisted so it survives router restarts); the sweeper wakes any sleeping
// host whose time has arrived, with no client request. Once up, the instance's
// own scheduler (miniapps.go runScheduler, a 5s tick) delivers, and the normal
// idle window puts it back to sleep — which re-records the NEXT due time, so
// the cycle maintains itself. Worst-case lateness ≈ one activator sweep
// interval (≤30s) + spawn + one scheduler tick (≤5s).

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/benbjohnson/litestream"

	"lchat/internal/activator"
)

// hibernateConfig is the router-process opt-in, read from env. Nil (bucket
// unset) keeps today's behavior byte-identical: instances run under systemd,
// the router only proxies.
type hibernateConfig struct {
	Bucket string        // LCHAT_HIBERNATE_BUCKET (required to enable)
	Region string        // LCHAT_HIBERNATE_REGION (optional; AWS default chain resolves "")
	Prefix string        // LCHAT_HIBERNATE_PREFIX (optional key prefix inside the bucket)
	Idle   time.Duration // LCHAT_HIBERNATE_IDLE (default 15m; seconds-granular, e.g. "90s")
}

func hibernateConfigFromEnv() (*hibernateConfig, error) {
	bucket := strings.TrimSpace(os.Getenv("LCHAT_HIBERNATE_BUCKET"))
	if bucket == "" {
		return nil, nil
	}
	cfg := &hibernateConfig{
		Bucket: bucket,
		Region: strings.TrimSpace(os.Getenv("LCHAT_HIBERNATE_REGION")),
		Prefix: strings.Trim(strings.TrimSpace(os.Getenv("LCHAT_HIBERNATE_PREFIX")), "/"),
		Idle:   15 * time.Minute,
	}
	if v := strings.TrimSpace(os.Getenv("LCHAT_HIBERNATE_IDLE")); v != "" {
		d, err := time.ParseDuration(v)
		if err != nil || d <= 0 {
			return nil, fmt.Errorf("LCHAT_HIBERNATE_IDLE %q: want a positive duration like 15m or 90s", v)
		}
		cfg.Idle = d
	}
	return cfg, nil
}

// hibernatePrefix is the per-instance S3 key prefix: <LCHAT_HIBERNATE_PREFIX>/<host>/
// (the lease's lock.json is colocated under it by the activator package).
func (c *hibernateConfig) hibernatePrefix(host string) string {
	return path.Join(c.Prefix, host)
}

// --- backend seam ------------------------------------------------------------
//
// The state machine's side effects (S3 lease, restore, process spawn) sit
// behind these interfaces so the machine itself is unit-testable with fakes —
// wake coalescing, idle→sleep, and lease-lost stand-down need no AWS.

type actBackend interface {
	// acquire claims the per-host single-writer lease. Contention surfaces as
	// errLeaseHeld so the router can answer 503 + Retry-After.
	acquire(ctx context.Context, host string) (actLease, error)
	// restore materializes the local DB from S3 when it's absent (a no-op when
	// the warm-cache copy is still on disk).
	restore(ctx context.Context, host, dbPath string) error
	// start spawns the instance process and waits until its socket accepts.
	start(ctx context.Context, rt Route) (actProc, error)
	// nextDue asks a running instance for its earliest pending scheduled
	// delivery (unix seconds; 0 = nothing scheduled). Queried at sleep time,
	// while the socket still answers, to feed the due-time index.
	nextDue(ctx context.Context, rt Route) (int64, error)
}

// actDueStore persists the due-time index — the registry in production
// (routes.next_due), so a sleeping host's timer survives router restarts
// instead of dying with the process.
type actDueStore interface {
	setNextDue(host string, due int64) error
	dueInstances(now int64) ([]Route, error)
}

// actLease is a held-but-not-yet-replicating lease (wake in progress).
type actLease interface {
	// replicate trades the lease for running replication of the (now present)
	// local DB; the lease handle is spent on success.
	replicate(ctx context.Context, dbPath string) (actRep, error)
	// release gives the lease up — the bail-out when a wake fails partway.
	release(ctx context.Context) error
}

// actRep is running replication coupled to the lease.
type actRep interface {
	// Err reports lost leadership (a lease renewal failed).
	Err() error
	// Close does the final checkpoint/sync and releases the lease.
	Close(ctx context.Context) error
}

// actProc is a running instance child process.
type actProc interface {
	// stop terminates gracefully (SIGTERM, bounded wait, then SIGKILL).
	stop(ctx context.Context) error
	// exited reports whether the process has died on its own.
	exited() bool
}

// --- state machine -----------------------------------------------------------

// Per-host lifecycle. An absent entry is the fourth state: asleep.
//
//	asleep --request--------------------> waking   (one wake; concurrent
//	waking --wake ok--------------------> awake     requests coalesce on it)
//	waking --wake failed----------------> asleep   (error served; next request retries)
//	awake  --idle timeout / lease lost /
//	          child died----------------> stopping (final checkpoint, release lease)
//	stopping --stop done----------------> asleep   (local DB left as a warm cache)
//
// A request that lands on waking waits (bounded) for the wake; one that lands
// on stopping waits for the stop, then re-enters as a fresh wake.
type actState int

const (
	actWaking actState = iota
	actAwake
	actStopping
)

type actEntry struct {
	host  string
	route Route
	state actState

	ready   chan struct{} // waking: closed when the wake resolves; then check err
	err     error         // waking: the wake's outcome
	stopped chan struct{} // stopping: closed when the stop completes

	// Activity tracking: an instance is idle only when nothing is in flight
	// AND the idle window has passed since the last request finished. In-flight
	// counting (not just timestamps) is what keeps an instance with one open
	// WebSocket awake — the proxy's ServeHTTP blocks for the tunnel's life.
	inflight   int
	lastActive time.Time

	rep  actRep
	proc actProc
}

// wakeWaitBound caps how long a request queues on someone else's wake or stop
// before giving up with 503 — a wedged wake must not pile up connections
// forever. A var so tests can shrink it.
var wakeWaitBound = 30 * time.Second

// errLeaseHeld: the per-host lease is held elsewhere. On one box this means a
// previous incarnation hasn't released (crashed router; lease expires within
// ~LeaseTTL) — the router answers 503 with Retry-After.
type errLeaseHeld struct {
	holder     string
	retryAfter time.Duration
}

func (e *errLeaseHeld) Error() string {
	return fmt.Sprintf("instance lease held by %q (retry in %s)", e.holder, e.retryAfter)
}

var errWakeTimeout = errors.New("timed out waiting for instance wake")

type activatorSvc struct {
	cfg     hibernateConfig
	backend actBackend
	due     actDueStore
	now     func() time.Time // a seam for the unit tests' clock

	mu      sync.Mutex
	entries map[string]*actEntry

	sweepStop chan struct{}
	sweepDone chan struct{}
}

func newActivator(cfg hibernateConfig, backend actBackend, due actDueStore) *activatorSvc {
	return &activatorSvc{
		cfg:     cfg,
		backend: backend,
		due:     due,
		now:     time.Now,
		entries: make(map[string]*actEntry),
	}
}

// beginRequest ensures the host's instance is awake and registers one in-flight
// request against it. The returned release must be called when the request
// finishes (it stamps last-activity, which starts the idle clock).
func (a *activatorSvc) beginRequest(ctx context.Context, rt Route) (release func(), err error) {
	deadline := time.NewTimer(wakeWaitBound)
	defer deadline.Stop()
	for {
		a.mu.Lock()
		e := a.entries[rt.Host]
		if e == nil {
			// Asleep → kick off ONE wake; this request and any latecomers all
			// coalesce on e.ready rather than racing a second lease claim
			// (singleflight). The wake runs detached so even its initiator is
			// held to the same bounded wait as everyone queued behind it.
			e = &actEntry{host: rt.Host, route: rt, state: actWaking, ready: make(chan struct{})}
			a.entries[rt.Host] = e
			a.mu.Unlock()
			go a.wake(e)
			continue
		}

		switch e.state {
		case actAwake:
			// Stand down synchronously-detected failure: a dead child or a
			// lost lease found at request time turns into a stop, and the
			// request waits for it then re-wakes — recovery is the routine
			// wake path.
			if repErr := e.rep.Err(); repErr != nil || e.proc.exited() {
				if repErr != nil {
					log.Printf("activator: LEASE LOST for %s (%v) — standing down", e.host, repErr)
				} else {
					log.Printf("activator: instance %s exited unexpectedly — recycling", e.host)
				}
				a.beginStopLocked(e)
				a.mu.Unlock()
				continue
			}
			e.inflight++
			a.mu.Unlock()
			return a.releaseFunc(e), nil

		case actWaking:
			ready := e.ready
			a.mu.Unlock()
			select {
			case <-ready:
				// A failed wake reports to every coalesced waiter (retrying
				// here would turn one bad wake into a storm); a successful
				// one loops to register against the now-awake entry.
				if e.err != nil {
					return nil, e.err
				}
				continue
			case <-ctx.Done():
				return nil, ctx.Err()
			case <-deadline.C:
				return nil, errWakeTimeout
			}

		case actStopping:
			stopped := e.stopped
			a.mu.Unlock()
			select {
			case <-stopped:
				continue // entry is gone; loop wakes it fresh
			case <-ctx.Done():
				return nil, ctx.Err()
			case <-deadline.C:
				return nil, errWakeTimeout
			}
		}
	}
}

func (a *activatorSvc) releaseFunc(e *actEntry) func() {
	var once sync.Once
	return func() {
		once.Do(func() {
			a.mu.Lock()
			e.inflight--
			e.lastActive = a.now()
			a.mu.Unlock()
		})
	}
}

// wake drives asleep→awake: lease, restore-if-missing, spawn, replicate. It
// runs on the first requester's goroutine but under its own generous timeout,
// detached from that request's context — queued requests still need the wake
// to finish even if the requester who started it hangs up.
func (a *activatorSvc) wake(e *actEntry) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()
	rep, proc, err := a.doWake(ctx, e.route)

	a.mu.Lock()
	if err != nil {
		e.err = err
		delete(a.entries, e.host) // next request retries from scratch
	} else {
		e.state = actAwake
		e.rep, e.proc = rep, proc
		e.lastActive = a.now()
	}
	a.mu.Unlock()
	close(e.ready)
}

func (a *activatorSvc) doWake(ctx context.Context, rt Route) (actRep, actProc, error) {
	host := rt.Host
	dbPath := rt.DBPath
	if dbPath == "" {
		dbPath = filepath.Join(instanceDataDir, host+".db")
	}

	// 1. The lease first: everything after this line is done as the prefix's
	// single writer. Contention is not retried here — on one box it means a
	// previous incarnation hasn't released; tell the client to come back after
	// the TTL instead of stalling its request.
	lease, err := a.backend.acquire(ctx, host)
	if err != nil {
		var held *errLeaseHeld
		if errors.As(err, &held) {
			log.Printf("activator: LEASE HELD for %s by %q — a previous incarnation hasn't released; refusing to wake (retry after %s)",
				host, held.holder, held.retryAfter)
		}
		return nil, nil, err
	}

	// 2. Restore the DB from S3 when the local copy is gone. When it's still
	// on disk it is the warm cache: on one box, with the lease held, the local
	// copy can only be what we ourselves checkpointed at the last sleep.
	if err := a.backend.restore(ctx, host, dbPath); err != nil {
		_ = lease.release(ctx)
		return nil, nil, fmt.Errorf("restore %s: %w", host, err)
	}

	// 3. Spawn before replication starts: a fresh instance creates its own DB
	// on boot, so waiting for the socket guarantees the file exists for
	// litestream to open. Writes that land in the gap are picked up by the
	// replica's first sync.
	proc, err := a.backend.start(ctx, rt)
	if err != nil {
		_ = lease.release(ctx)
		return nil, nil, fmt.Errorf("start %s: %w", host, err)
	}

	// 4. Trade the held lease for running replication.
	rep, err := lease.replicate(ctx, dbPath)
	if err != nil {
		stopCtx, cancel := context.WithTimeout(context.Background(), actStopTimeout)
		defer cancel()
		_ = proc.stop(stopCtx)
		_ = lease.release(ctx)
		return nil, nil, fmt.Errorf("replicate %s: %w", host, err)
	}
	return rep, proc, nil
}

// actStopTimeout bounds a graceful instance stop (the instance's own SIGTERM
// drain is 10s; leave headroom before the SIGKILL).
const actStopTimeout = 20 * time.Second

// beginStopLocked flips an awake entry to stopping and kicks the stop off; the
// caller holds a.mu. In-flight requests are not waited for — a stop is only
// initiated when the instance is idle, dead, or has lost its lease, and in the
// latter two cases open requests are already doomed.
func (a *activatorSvc) beginStopLocked(e *actEntry) {
	e.state = actStopping
	e.stopped = make(chan struct{})
	go a.stop(e)
}

// stop drives awake→asleep: stop the child (its SIGTERM drain is the final
// write), checkpoint what's on disk to S3 and release the lease, then forget
// the entry. The local DB stays in place — it's the warm cache for the next
// wake; S3 is the durable truth under the lease.
func (a *activatorSvc) stop(e *actEntry) {
	// The due-time index: ask the instance for its earliest pending scheduled
	// delivery BEFORE stopping it — the socket dies with the process. (When the
	// stop was triggered by a dead child, the query just fails fast.) Any
	// failure records 0, i.e. "sleeps until a request": a missed probe must
	// degrade to pre-index behavior, never block or crash the sleep. A due time
	// already in the past is recorded as-is and the sweeper wakes the host on
	// its next tick — there is deliberately no minimum-sleep guard beyond that,
	// because thrash is already impossible: an awake instance only sleeps after
	// a full idle window, so wake/sleep cycles can never be spaced closer than
	// cfg.Idle.
	dueCtx, cancelDue := context.WithTimeout(context.Background(), 5*time.Second)
	due, err := a.backend.nextDue(dueCtx, e.route)
	cancelDue()
	if err != nil {
		log.Printf("activator: next-due probe %s: %v — recording none (it sleeps until a request)", e.host, err)
		due = 0
	}
	if err := a.due.setNextDue(e.host, due); err != nil {
		log.Printf("activator: record next-due %s: %v", e.host, err)
	} else if due > 0 {
		log.Printf("activator: %s next scheduled delivery at %s — will wake for it", e.host, time.Unix(due, 0).UTC().Format(time.RFC3339))
	}

	// Separate budgets: a SIGTERM drain that runs long must not eat the final
	// checkpoint's time — the S3 sync is the part that makes sleep durable.
	procCtx, cancelProc := context.WithTimeout(context.Background(), actStopTimeout)
	err = e.proc.stop(procCtx)
	cancelProc()
	if err != nil {
		log.Printf("activator: stop %s: %v", e.host, err)
	}
	// Close = final sync + lease release. After a lost lease the release part
	// fails harmlessly (someone else owns the lock); the sync still preserves
	// a local checkpoint.
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	if err := e.rep.Close(ctx); err != nil {
		log.Printf("activator: final checkpoint %s: %v", e.host, err)
	}
	a.mu.Lock()
	delete(a.entries, e.host)
	a.mu.Unlock()
	close(e.stopped)
	log.Printf("activator: %s hibernated", e.host)
}

// start launches the background sweeper that puts idle instances to sleep and
// stands down lost leases/dead children between requests.
func (a *activatorSvc) start() {
	a.sweepStop = make(chan struct{})
	a.sweepDone = make(chan struct{})
	// Sweep well inside the idle window so a sleep happens promptly after it
	// elapses; clamp so second-granular test idles still sweep sanely.
	interval := a.cfg.Idle / 4
	if interval < 100*time.Millisecond {
		interval = 100 * time.Millisecond
	}
	if interval > 30*time.Second {
		interval = 30 * time.Second
	}
	go func() {
		defer close(a.sweepDone)
		t := time.NewTicker(interval)
		defer t.Stop()
		for {
			select {
			case <-a.sweepStop:
				return
			case <-t.C:
				a.sweepOnce()
			}
		}
	}()
}

// sweepOnce examines every awake instance once: idle ones hibernate; a lost
// lease or dead child stands down immediately regardless of activity. It then
// checks the due-time index and wakes any sleeping host whose scheduled
// delivery has come due.
func (a *activatorSvc) sweepOnce() {
	now := a.now()
	// The due query runs before the lock — it's a registry read, and nothing
	// under a.mu should wait on SQLite.
	dueRoutes, err := a.due.dueInstances(now.Unix())
	if err != nil {
		log.Printf("activator: due-time sweep: %v", err)
	}
	a.mu.Lock()
	for _, e := range a.entries {
		if e.state != actAwake {
			continue
		}
		if err := e.rep.Err(); err != nil {
			log.Printf("activator: LEASE LOST for %s (%v) — standing down", e.host, err)
			a.beginStopLocked(e)
			continue
		}
		if e.proc.exited() {
			log.Printf("activator: instance %s exited unexpectedly — recycling", e.host)
			a.beginStopLocked(e)
			continue
		}
		if e.inflight == 0 && now.Sub(e.lastActive) >= a.cfg.Idle {
			log.Printf("activator: %s idle %s — hibernating", e.host, now.Sub(e.lastActive).Truncate(time.Second))
			a.beginStopLocked(e)
		}
	}
	// Due-time wakes: a request-less wake through the same singleflight state
	// machine, so a client request arriving mid-wake just coalesces. Only hosts
	// with NO live entry are woken — an awake host is already serving its
	// schedule; a waking one is on its way; a stopping one will re-record its
	// next_due when the stop completes and be picked up on a later tick. The
	// registry's stale past value while the host is up is harmless for the same
	// reason. A failed due wake (e.g. a lease still held by a crashed
	// incarnation) removes the entry, and the index — only rewritten at the
	// next successful sleep — naturally retries it every tick until it works.
	for _, rt := range dueRoutes {
		if _, live := a.entries[rt.Host]; live {
			continue
		}
		log.Printf("activator: %s has a scheduled delivery due — waking it", rt.Host)
		e := &actEntry{host: rt.Host, route: rt, state: actWaking, ready: make(chan struct{})}
		a.entries[rt.Host] = e
		go a.wake(e)
	}
	a.mu.Unlock()
}

// retireExcept stops (final checkpoint + lease release) every live entry whose
// host is not in keep — the reload-time reconcile behind `lchat hibernate
// <host> --off` (and, as a bonus, route removal while awake). The flip clears
// the route's flag and SIGHUPs the router; the map swap stops routing requests
// through the activator, and this puts the child down and gives the S3 lease
// back so the host's systemd unit can bind the socket. It reuses the ordinary
// stop path — the narrowest hook that exists — so the release still records
// next_due and checkpoints to S3 like any sleep (the flip-off's caller waits
// for the socket to go quiet, not for the checkpoint; see hibernateOff).
// In-flight requests on a retired child are cut off as a deploy restart would
// cut them — the flip is a deliberate operator action.
func (a *activatorSvc) retireExcept(keep map[string]bool) {
	a.mu.Lock()
	var waking []*actEntry
	for _, e := range a.entries {
		if keep[e.host] {
			continue
		}
		switch e.state {
		case actAwake:
			log.Printf("activator: %s is no longer hibernate-managed — releasing", e.host)
			a.beginStopLocked(e)
		case actWaking:
			// A wake can't be stopped mid-flight; finish the retire once it
			// resolves (below, off-lock).
			waking = append(waking, e)
		case actStopping:
			// Already on its way out.
		}
	}
	a.mu.Unlock()
	for _, e := range waking {
		go func(e *actEntry) {
			<-e.ready
			a.mu.Lock()
			defer a.mu.Unlock()
			// Only if THIS entry is still the live one and its wake succeeded —
			// a failed wake already removed itself, and a fresh entry for the
			// same host means the route was re-flagged in the meantime.
			if a.entries[e.host] == e && e.state == actAwake {
				log.Printf("activator: %s is no longer hibernate-managed — releasing (wake finished first)", e.host)
				a.beginStopLocked(e)
			}
		}(e)
	}
}

// shutdown checkpoints and stops every child — the router going down takes its
// instances with it (they're its children; leaving them orphaned would strand
// the leases until TTL expiry and leave the sockets bound against the next
// incarnation's spawns). Blocks until all stops complete or ctx expires.
func (a *activatorSvc) shutdown(ctx context.Context) {
	if a.sweepStop != nil {
		close(a.sweepStop)
		<-a.sweepDone
	}
	a.mu.Lock()
	var waits []chan struct{}
	for _, e := range a.entries {
		switch e.state {
		case actAwake:
			a.beginStopLocked(e)
			waits = append(waits, e.stopped)
		case actStopping:
			waits = append(waits, e.stopped)
		case actWaking:
			// A mid-flight wake resolves on its own; its instance will be
			// orphaned only if it wins the race with process exit — acceptable
			// for the rare shutdown-during-wake, and the lease TTL still
			// bounds the damage.
		}
	}
	a.mu.Unlock()
	for _, w := range waits {
		select {
		case <-w:
		case <-ctx.Done():
			return
		}
	}
}

// serveHTTP answers one proxied request for a hibernating instance: wake (or
// join a wake), proxy, stamp activity. Lease contention and wake timeouts are
// 503s — "sleeping spaces are slow to wake", never a 5xx cascade of retries.
func (a *activatorSvc) serveHTTP(w http.ResponseWriter, r *http.Request, rt Route, proxy http.Handler) {
	release, err := a.beginRequest(r.Context(), rt)
	if err != nil {
		var held *errLeaseHeld
		switch {
		case errors.As(err, &held):
			retry := int(held.retryAfter/time.Second) + 1
			w.Header().Set("Retry-After", strconv.Itoa(retry))
			http.Error(w, "instance is waking elsewhere; retry shortly", http.StatusServiceUnavailable)
		case errors.Is(err, errWakeTimeout):
			w.Header().Set("Retry-After", "5")
			http.Error(w, "instance is waking; retry shortly", http.StatusServiceUnavailable)
		case errors.Is(err, context.Canceled):
			// The client hung up while queued; nothing to write.
		default:
			log.Printf("activator: wake %s: %v", rt.Host, err)
			http.Error(w, "instance failed to wake", http.StatusServiceUnavailable)
		}
		return
	}
	defer release()
	proxy.ServeHTTP(w, r)
}

// --- the real backend ---------------------------------------------------------

// s3Backend is the production actBackend: leases + restore via the
// internal/activator litestream primitives, processes via exec of the same
// versioned binary the systemd unit would run.
type s3Backend struct {
	cfg hibernateConfig
}

func (b *s3Backend) acquire(ctx context.Context, host string) (actLease, error) {
	held, err := activator.AcquireLease(ctx, b.cfg.Bucket, b.cfg.hibernatePrefix(host), b.cfg.Region)
	if err != nil {
		var lx *litestream.LeaseExistsError
		if errors.As(err, &lx) {
			retry := time.Until(lx.ExpiresAt)
			if retry < time.Second {
				retry = time.Second
			}
			return nil, &errLeaseHeld{holder: lx.Owner, retryAfter: retry}
		}
		return nil, err
	}
	return &s3Lease{held: held}, nil
}

type s3Lease struct{ held *activator.HeldLease }

func (l *s3Lease) replicate(ctx context.Context, dbPath string) (actRep, error) {
	return l.held.Replicate(ctx, dbPath)
}
func (l *s3Lease) release(ctx context.Context) error { return l.held.Release(ctx) }

func (b *s3Backend) restore(ctx context.Context, host, dbPath string) error {
	if _, err := os.Stat(dbPath); err == nil {
		return nil // warm cache — see doWake
	} else if !os.IsNotExist(err) {
		return err
	}
	// The DB is gone, so any leftover litestream sidecar state (the
	// <db>-litestream meta dir, WAL/SHM) describes a database that no longer
	// exists — litestream's own recovery guidance is to delete it. Clear it so
	// the restored copy starts a clean lineage.
	for _, p := range []string{dbPath + "-wal", dbPath + "-shm"} {
		_ = os.Remove(p)
	}
	_ = os.RemoveAll(dbPath + litestream.MetaDirSuffix)

	restored, err := activator.Restore(ctx, dbPath, b.cfg.Bucket, b.cfg.hibernatePrefix(host), b.cfg.Region)
	if err != nil {
		return err
	}
	if restored {
		log.Printf("activator: restored %s from s3://%s/%s", host, b.cfg.Bucket, b.cfg.hibernatePrefix(host))
	} else {
		// Never replicated: a brand-new space boots fresh and creates its own
		// DB — this is the future register-only create path (provisioning as a
		// metadata write) landing on its first wake.
		log.Printf("activator: no replica for %s in s3://%s/%s — booting fresh", host, b.cfg.Bucket, b.cfg.hibernatePrefix(host))
	}
	return nil
}

// nextDue asks the (still-running) instance for its earliest pending scheduled
// delivery over its socket. The endpoint is admin-gated like every instance
// data endpoint, so present the instance's own admin token — read from the same
// env file the spawn path hands the child (the activator holds it either way).
func (b *s3Backend) nextDue(ctx context.Context, rt Route) (int64, error) {
	fileEnv, err := readEnvFile(filepath.Join(instanceDataDir, rt.Host+".env"))
	if err != nil {
		return 0, fmt.Errorf("read env file: %w", err)
	}
	token := fileEnv["LCHAT_ADMIN_TOKEN"]
	if token == "" {
		return 0, errors.New("no LCHAT_ADMIN_TOKEN in env file")
	}
	req, err := http.NewRequestWithContext(ctx, "GET", "http://lchat/api/next-due", nil)
	if err != nil {
		return 0, err
	}
	req.Header.Set("Authorization", "Bearer "+token)
	resp, err := socketClient(rt.Socket).Do(req)
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return 0, fmt.Errorf("GET /api/next-due: HTTP %d", resp.StatusCode)
	}
	var body struct {
		Due int64 `json:"due"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 1<<12)).Decode(&body); err != nil {
		return 0, fmt.Errorf("decode /api/next-due: %w", err)
	}
	return body.Due, nil
}

// spawnHealthTimeout bounds how long a spawned instance may take to bind its
// socket and answer. A var so tests can shrink the failure path.
var spawnHealthTimeout = 30 * time.Second

func (b *s3Backend) start(ctx context.Context, rt Route) (actProc, error) {
	host := rt.Host
	dbPath := rt.DBPath
	if dbPath == "" {
		dbPath = filepath.Join(instanceDataDir, host+".db")
	}

	// Exec exactly what the systemd unit would: the per-instance live symlink
	// (/opt/lchat/live/<host> → a staged version), same --socket/--db flags,
	// same EnvironmentFile. If the host was registered but never materialized
	// (the future create-is-a-row flow), stage the running binary and point
	// the link, exactly as materializeInstance would have.
	bin := liveLink(host)
	if _, err := os.Stat(bin); err != nil {
		ver, err := ensureSelfStaged()
		if err != nil {
			return nil, fmt.Errorf("stage binary: %w", err)
		}
		if err := pointLive(host, ver); err != nil {
			return nil, fmt.Errorf("point live symlink: %w", err)
		}
	}

	// Environment: the unit gives an instance a clean env plus its
	// EnvironmentFile. Approximate that from inside the router: inherit the
	// process env but strip every LCHAT_* var first, so the router's own
	// config (hibernation, registry, wildcard tokens) can never leak into a
	// child; then layer the instance's env file (admin token, per-instance
	// config) on top. The env file is optional, like the unit's "-" prefix.
	env := make([]string, 0, 32)
	for _, kv := range os.Environ() {
		if strings.HasPrefix(kv, "LCHAT_") {
			continue
		}
		env = append(env, kv)
	}
	if fileEnv, err := readEnvFile(filepath.Join(instanceDataDir, host+".env")); err == nil {
		for k, v := range fileEnv {
			env = append(env, k+"="+v)
		}
	} else if !os.IsNotExist(err) {
		return nil, fmt.Errorf("read env file: %w", err)
	}

	cmd := exec.Command(bin, "--socket", rt.Socket, "--db", dbPath)
	cmd.Env = env
	// The child logs through the router's own stderr/stdout (journald under
	// systemd); there's no per-instance unit to own a log stream anymore.
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Start(); err != nil {
		return nil, err
	}

	p := &childProc{cmd: cmd, done: make(chan struct{})}
	go func() {
		p.err = cmd.Wait()
		close(p.done)
	}()

	if err := waitHealthyCtx(ctx, rt.Socket, spawnHealthTimeout); err != nil {
		stopCtx, cancel := context.WithTimeout(context.Background(), actStopTimeout)
		defer cancel()
		_ = p.stop(stopCtx)
		return nil, err
	}
	return p, nil
}

// waitHealthyCtx is waitHealthy bounded by ctx as well as its own timeout, so
// an aborted wake doesn't keep probing a socket nobody wants anymore.
func waitHealthyCtx(ctx context.Context, socket string, timeout time.Duration) error {
	done := make(chan error, 1)
	go func() { done <- waitHealthy(socket, timeout) }()
	select {
	case err := <-done:
		return err
	case <-ctx.Done():
		return ctx.Err()
	}
}

// childProc is a spawned instance: SIGTERM starts the instance's own graceful
// drain (main.go's shutdown path); SIGKILL only if it overstays.
type childProc struct {
	cmd  *exec.Cmd
	done chan struct{}
	err  error
}

func (p *childProc) exited() bool {
	select {
	case <-p.done:
		return true
	default:
		return false
	}
}

func (p *childProc) stop(ctx context.Context) error {
	if p.exited() {
		return nil
	}
	if err := p.cmd.Process.Signal(syscall.SIGTERM); err != nil {
		if errors.Is(err, os.ErrProcessDone) { // lost the race with its own exit
			<-p.done
			return nil
		}
		return err
	}
	select {
	case <-p.done:
		return nil
	case <-ctx.Done():
		_ = p.cmd.Process.Kill()
		<-p.done
		return fmt.Errorf("instance did not exit on SIGTERM; killed")
	}
}
