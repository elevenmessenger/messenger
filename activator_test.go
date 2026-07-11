package main

// Unit tests for the activator state machine (activator.go) with a fake
// backend — wake coalescing, idle→sleep, lease-lost stand-down, contention
// 503s. No AWS, no processes: the live end-to-end test (the wake/restore/
// sleep money path against real S3 + a real spawned instance) is
// TestActivatorLiveHibernation in activator_live_test.go.

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// --- fakes -------------------------------------------------------------------

type fakeRep struct {
	mu     sync.Mutex
	err    error
	closed bool
}

func (r *fakeRep) Err() error {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.err
}
func (r *fakeRep) setErr(err error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.err = err
}
func (r *fakeRep) Close(context.Context) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.closed = true
	return nil
}
func (r *fakeRep) isClosed() bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.closed
}

type fakeProc struct {
	mu      sync.Mutex
	stopped bool
	dead    bool
	// stopGate, when non-nil, blocks stop() until closed — holds an entry in
	// the stopping state so a test can poke at it.
	stopGate chan struct{}
}

func (p *fakeProc) stop(context.Context) error {
	p.mu.Lock()
	gate := p.stopGate
	p.mu.Unlock()
	if gate != nil {
		<-gate
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	p.stopped = true
	return nil
}
func (p *fakeProc) exited() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.dead
}
func (p *fakeProc) isStopped() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.stopped
}

type fakeLease struct{ rep *fakeRep }

func (l *fakeLease) replicate(context.Context, string) (actRep, error) { return l.rep, nil }
func (l *fakeLease) release(context.Context) error                     { return nil }

type fakeBackend struct {
	mu         sync.Mutex
	acquires   int
	restores   int
	starts     int
	acquireErr error
	startGate  chan struct{} // when non-nil, start() blocks until closed
	reps       []*fakeRep
	procs      []*fakeProc
}

func (b *fakeBackend) acquire(context.Context, string) (actLease, error) {
	b.mu.Lock()
	b.acquires++
	err := b.acquireErr
	rep := &fakeRep{}
	b.reps = append(b.reps, rep)
	b.mu.Unlock()
	if err != nil {
		return nil, err
	}
	return &fakeLease{rep: rep}, nil
}

func (b *fakeBackend) restore(context.Context, string, string) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.restores++
	return nil
}

func (b *fakeBackend) start(context.Context, Route) (actProc, error) {
	b.mu.Lock()
	b.starts++
	gate := b.startGate
	proc := &fakeProc{}
	b.procs = append(b.procs, proc)
	b.mu.Unlock()
	if gate != nil {
		<-gate
	}
	return proc, nil
}

func (b *fakeBackend) counts() (acquires, restores, starts int) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.acquires, b.restores, b.starts
}

func (b *fakeBackend) lastProc() *fakeProc {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.procs[len(b.procs)-1]
}

func (b *fakeBackend) lastRep() *fakeRep {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.reps[len(b.reps)-1]
}

// fakeClock is the activator's `now` seam.
type fakeClock struct {
	mu sync.Mutex
	t  time.Time
}

func (c *fakeClock) now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.t
}
func (c *fakeClock) advance(d time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.t = c.t.Add(d)
}

func testActivator(t *testing.T, idle time.Duration) (*activatorSvc, *fakeBackend, *fakeClock) {
	t.Helper()
	b := &fakeBackend{}
	clk := &fakeClock{t: time.Unix(1_700_000_000, 0)}
	a := newActivator(hibernateConfig{Bucket: "test-bucket", Idle: idle}, b)
	a.now = clk.now
	return a, b, clk
}

func testRoute(host string) Route {
	return Route{Host: host, Kind: "instance", Socket: "/tmp/nope.sock",
		DBPath: filepath.Join("/tmp", host+".db")}
}

// (waitFor — poll until a condition holds — is shared from bot_run_test.go;
// the stop path runs on its own goroutine, so tests observe its completion
// rather than assuming it.)

func (a *activatorSvc) entryCount() int {
	a.mu.Lock()
	defer a.mu.Unlock()
	return len(a.entries)
}

// --- tests ---------------------------------------------------------------------

// Many concurrent requests during a wake coalesce into exactly one wake: one
// lease claim, one restore, one spawn.
func TestActivatorWakeCoalesces(t *testing.T) {
	a, b, _ := testActivator(t, time.Minute)
	b.startGate = make(chan struct{})

	const n = 12
	var ok atomic.Int32
	var wg sync.WaitGroup
	for i := 0; i < n; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			release, err := a.beginRequest(context.Background(), testRoute("one.example.com"))
			if err != nil {
				t.Errorf("beginRequest: %v", err)
				return
			}
			ok.Add(1)
			release()
		}()
	}
	// Let the requests pile up on the gated wake, then open it.
	waitFor(t, "the wake to begin", func() bool { _, _, s := b.counts(); return s == 1 })
	time.Sleep(50 * time.Millisecond)
	close(b.startGate)
	wg.Wait()

	if got := ok.Load(); got != n {
		t.Fatalf("%d/%d requests succeeded", got, n)
	}
	acquires, restores, starts := b.counts()
	if acquires != 1 || restores != 1 || starts != 1 {
		t.Fatalf("wake did not coalesce: acquires=%d restores=%d starts=%d (want 1 each)", acquires, restores, starts)
	}
}

// After the idle window with nothing in flight, the sweeper hibernates the
// instance: process stopped, replication closed (final checkpoint + lease
// release), entry forgotten; the next request wakes it afresh.
func TestActivatorIdleSleep(t *testing.T) {
	a, b, clk := testActivator(t, 10*time.Second)

	release, err := a.beginRequest(context.Background(), testRoute("one.example.com"))
	if err != nil {
		t.Fatalf("beginRequest: %v", err)
	}
	release()

	// Not yet idle: nothing happens.
	clk.advance(9 * time.Second)
	a.sweepOnce()
	if a.entryCount() != 1 {
		t.Fatal("instance hibernated before its idle window elapsed")
	}

	clk.advance(2 * time.Second)
	a.sweepOnce()
	waitFor(t, "hibernation", func() bool { return a.entryCount() == 0 })
	if !b.lastProc().isStopped() {
		t.Fatal("idle instance's process was not stopped")
	}
	if !b.lastRep().isClosed() {
		t.Fatal("idle instance's replication was not closed (no final checkpoint/lease release)")
	}

	// A new request wakes it again — a second full wake.
	release, err = a.beginRequest(context.Background(), testRoute("one.example.com"))
	if err != nil {
		t.Fatalf("beginRequest after sleep: %v", err)
	}
	release()
	if _, _, starts := b.counts(); starts != 2 {
		t.Fatalf("starts=%d after sleep+rewake, want 2", starts)
	}
}

// An in-flight request (an open WebSocket, in production) holds the instance
// awake past the idle window; only after it finishes does the idle clock run.
func TestActivatorInflightKeepsAwake(t *testing.T) {
	a, b, clk := testActivator(t, 10*time.Second)

	release, err := a.beginRequest(context.Background(), testRoute("one.example.com"))
	if err != nil {
		t.Fatalf("beginRequest: %v", err)
	}

	clk.advance(time.Hour)
	a.sweepOnce()
	if a.entryCount() != 1 || b.lastProc().isStopped() {
		t.Fatal("instance with an in-flight request was hibernated")
	}

	release() // stamps lastActive = now
	a.sweepOnce()
	if a.entryCount() != 1 {
		t.Fatal("instance hibernated immediately after its last request finished")
	}
	clk.advance(11 * time.Second)
	a.sweepOnce()
	waitFor(t, "hibernation", func() bool { return a.entryCount() == 0 })
}

// A lost lease (failed renewal) stands the instance down immediately — no
// waiting for idle: someone else may own the S3 prefix now.
func TestActivatorLeaseLostStandsDown(t *testing.T) {
	a, b, _ := testActivator(t, time.Hour)

	release, err := a.beginRequest(context.Background(), testRoute("one.example.com"))
	if err != nil {
		t.Fatalf("beginRequest: %v", err)
	}
	release()

	b.lastRep().setErr(errors.New("lease renewal failed"))
	a.sweepOnce() // idle window is an hour away; the lost lease alone must trigger the stop
	waitFor(t, "stand-down", func() bool { return a.entryCount() == 0 })
	if !b.lastProc().isStopped() {
		t.Fatal("lease-lost instance's process was not stopped")
	}
	if !b.lastRep().isClosed() {
		t.Fatal("lease-lost instance's replication was not closed")
	}
}

// A dead child (crashed instance) is recycled by the next request: the stale
// entry is stopped and a fresh wake happens in the same beginRequest call.
func TestActivatorDeadChildRewakesOnRequest(t *testing.T) {
	a, b, _ := testActivator(t, time.Hour)

	release, err := a.beginRequest(context.Background(), testRoute("one.example.com"))
	if err != nil {
		t.Fatalf("beginRequest: %v", err)
	}
	release()

	p := b.lastProc()
	p.mu.Lock()
	p.dead = true
	p.mu.Unlock()

	release, err = a.beginRequest(context.Background(), testRoute("one.example.com"))
	if err != nil {
		t.Fatalf("beginRequest after crash: %v", err)
	}
	release()
	if _, _, starts := b.counts(); starts != 2 {
		t.Fatalf("starts=%d after crash+request, want 2 (recycle + rewake)", starts)
	}
}

// A request that arrives mid-stop waits for the stop, then wakes fresh.
func TestActivatorRequestDuringStopRewakes(t *testing.T) {
	a, b, clk := testActivator(t, 10*time.Second)

	release, err := a.beginRequest(context.Background(), testRoute("one.example.com"))
	if err != nil {
		t.Fatalf("beginRequest: %v", err)
	}
	release()

	// Hold the stop open so the entry sits in stopping.
	gate := make(chan struct{})
	p := b.lastProc()
	p.mu.Lock()
	p.stopGate = gate
	p.mu.Unlock()

	clk.advance(time.Minute)
	a.sweepOnce()

	got := make(chan error, 1)
	go func() {
		release, err := a.beginRequest(context.Background(), testRoute("one.example.com"))
		if err == nil {
			release()
		}
		got <- err
	}()
	time.Sleep(50 * time.Millisecond) // the request should now be parked on e.stopped
	close(gate)
	if err := <-got; err != nil {
		t.Fatalf("request during stop: %v", err)
	}
	if _, _, starts := b.counts(); starts != 2 {
		t.Fatalf("starts=%d, want 2 (sleep then rewake)", starts)
	}
}

// A wake that exceeds the bound turns queued requests away with errWakeTimeout
// (503 at the router) rather than piling connections up behind it.
func TestActivatorWakeTimeout(t *testing.T) {
	a, b, _ := testActivator(t, time.Minute)
	old := wakeWaitBound
	wakeWaitBound = 100 * time.Millisecond
	t.Cleanup(func() { wakeWaitBound = old })

	gate := make(chan struct{})
	b.startGate = gate
	t.Cleanup(func() { close(gate) }) // let the stuck wake finish at test end

	_, err := a.beginRequest(context.Background(), testRoute("one.example.com"))
	if !errors.Is(err, errWakeTimeout) {
		t.Fatalf("got %v, want errWakeTimeout", err)
	}
}

// Lease contention surfaces through the router as 503 + Retry-After, and a
// failed wake leaves no entry behind (the next request retries the claim).
func TestActivatorLeaseContention503(t *testing.T) {
	a, b, _ := testActivator(t, time.Minute)
	b.acquireErr = &errLeaseHeld{holder: "old-incarnation", retryAfter: 7 * time.Second}

	reg, err := openRegistry(filepath.Join(t.TempDir(), "registry.db"))
	if err != nil {
		t.Fatalf("open registry: %v", err)
	}
	if err := reg.upsert(Route{Host: "held.example.com", Kind: "instance", Socket: "/tmp/held.sock"}); err != nil {
		t.Fatalf("upsert: %v", err)
	}
	rt, err := newRouter(reg, a)
	if err != nil {
		t.Fatalf("new router: %v", err)
	}
	front := httptest.NewServer(rt)
	t.Cleanup(front.Close)

	req, _ := http.NewRequest("GET", front.URL+"/", nil)
	req.Host = "held.example.com"
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("request: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("status %d, want 503", resp.StatusCode)
	}
	if ra := resp.Header.Get("Retry-After"); ra != "8" { // 7s truncated + 1
		t.Fatalf("Retry-After %q, want 8", ra)
	}
	if a.entryCount() != 0 {
		t.Fatal("failed wake left an entry behind")
	}
}

// With hibernation on, sibling services (kind "service") are untouched: the
// router proxies them directly, no wake, no activity tracking.
func TestActivatorServiceRoutesBypass(t *testing.T) {
	sock := tmpSock(t)
	ln, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatalf("listen unix: %v", err)
	}
	backend := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.WriteString(w, "service ok")
	})}
	go backend.Serve(ln)
	t.Cleanup(func() { backend.Close() })

	a, b, _ := testActivator(t, time.Minute)
	reg, err := openRegistry(filepath.Join(t.TempDir(), "registry.db"))
	if err != nil {
		t.Fatalf("open registry: %v", err)
	}
	if err := reg.upsert(Route{Host: "svc.example.com", Kind: "service", Socket: sock}); err != nil {
		t.Fatalf("upsert: %v", err)
	}
	rt, err := newRouter(reg, a)
	if err != nil {
		t.Fatalf("new router: %v", err)
	}
	front := httptest.NewServer(rt)
	t.Cleanup(front.Close)

	req, _ := http.NewRequest("GET", front.URL+"/", nil)
	req.Host = "svc.example.com"
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("request: %v", err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != 200 || string(body) != "service ok" {
		t.Fatalf("got %d %q, want 200 service ok", resp.StatusCode, body)
	}
	if acquires, _, _ := b.counts(); acquires != 0 {
		t.Fatal("a service route touched the activator")
	}
}

// shutdown checkpoints and stops every awake child before the router exits.
func TestActivatorShutdownStopsChildren(t *testing.T) {
	a, b, _ := testActivator(t, time.Hour)
	for _, h := range []string{"one.example.com", "two.example.com"} {
		release, err := a.beginRequest(context.Background(), testRoute(h))
		if err != nil {
			t.Fatalf("beginRequest %s: %v", h, err)
		}
		release()
	}

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	a.shutdown(ctx)

	if a.entryCount() != 0 {
		t.Fatal("shutdown left entries behind")
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	for i, p := range b.procs {
		if !p.stopped {
			t.Fatalf("proc %d not stopped on shutdown", i)
		}
	}
	for i, r := range b.reps {
		if !r.closed {
			t.Fatalf("replication %d not closed on shutdown", i)
		}
	}
}

func TestHibernateConfigFromEnv(t *testing.T) {
	t.Setenv("LCHAT_HIBERNATE_BUCKET", "")
	if cfg, err := hibernateConfigFromEnv(); err != nil || cfg != nil {
		t.Fatalf("unset bucket: got %+v, %v; want nil, nil (feature off)", cfg, err)
	}

	t.Setenv("LCHAT_HIBERNATE_BUCKET", "b")
	t.Setenv("LCHAT_HIBERNATE_PREFIX", "/instances/")
	t.Setenv("LCHAT_HIBERNATE_IDLE", "90s")
	cfg, err := hibernateConfigFromEnv()
	if err != nil {
		t.Fatalf("config: %v", err)
	}
	if cfg.Bucket != "b" || cfg.Prefix != "instances" || cfg.Idle != 90*time.Second {
		t.Fatalf("got %+v", cfg)
	}
	if got := cfg.hibernatePrefix("x.example.com"); got != "instances/x.example.com" {
		t.Fatalf("prefix: %q", got)
	}

	t.Setenv("LCHAT_HIBERNATE_IDLE", "")
	cfg, err = hibernateConfigFromEnv()
	if err != nil || cfg.Idle != 15*time.Minute {
		t.Fatalf("default idle: %+v, %v", cfg, err)
	}

	t.Setenv("LCHAT_HIBERNATE_IDLE", "banana")
	if _, err := hibernateConfigFromEnv(); err == nil {
		t.Fatal("bad idle duration should error, not default silently")
	}
}
