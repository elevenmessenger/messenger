// 🤖 perf.js — the web app's always-there performance layer: the web twin of
// the native apps' Perf.swift (docs/native-perf.md; web section in
// docs/performance.md).
//
// Three small things, and nothing ever leaves the device:
//
//   1. Spans around the seams that hurt (`begin("thread.open", 300)` →
//      `span.phase("fetch")` … `span.end()`). Each lands in the browser's own
//      User Timing as an `lchat:<name>` measure, so a DevTools Performance
//      recording shows them on the Timings track — the signpost equivalent —
//      and in a small in-memory ring for this page load.
//   2. A long-frame watcher: any frame that blocks the main thread ≥200ms is a
//      `main.longframe` entry, attributed to the script function that ran
//      longest in it where the browser says (Long Animation Frames, Chromium);
//      browsers without it (Safari, Firefox) get a heartbeat watchdog
//      (`main.hang`, the native HangWatchdog's shape).
//   3. A ledger of the SLOW ones (over budget), persisted in localStorage only
//      when this browser opts in (`lchatPerf.enable()`, or the bench) — the
//      native ledger's consent gate. Without it, slow entries live only in the
//      in-memory ring and die with the tab.
//
// Entries carry a fixed name, durations, and at most counts or a code
// location — never message content, names, ids or keys.
//
// Reading it: in the console, `lchatPerf.report()` (a table per span name:
// count, p50, p95, max, and the slowest entries' phase breakdowns);
// `lchatPerf.recent("thread.open")` for raw entries.

const OPT_KEY = "lchat_perf"; // "1" = persist the slow ledger
const LOG_KEY = "lchat_perf_log";
const RING = 300; // in-memory entries kept (all spans, this page load)
const LOG_CAP = 200; // persisted slow entries kept
const LONG_FRAME_MS = 200;

const ring = [];

const optedIn = () => {
  try {
    return localStorage.getItem(OPT_KEY) === "1";
  } catch {
    return false;
  }
};

function record(entry) {
  ring.push(entry);
  if (ring.length > RING) ring.shift();
  if (!entry.slow || !optedIn()) return;
  try {
    const log = JSON.parse(localStorage.getItem(LOG_KEY) || "[]");
    log.push(entry);
    localStorage.setItem(LOG_KEY, JSON.stringify(log.slice(-LOG_CAP)));
  } catch {
    // a full or blocked localStorage never breaks the app
  }
}

// Start a span. `slowMs` is its budget: an entry over it is "slow" (ledgered
// when opted in, flagged in report()). phase(label) closes the time since the
// previous phase (or the start) under that label, so the phases of an ended
// span add up to its total. end() and cancel() are idempotent — a superseded
// operation (a newer chat open overtook this one) cancels so it never skews
// the numbers.
export function begin(name, slowMs = 1000) {
  const t0 = performance.now();
  let last = t0;
  let done = false;
  const phases = [];
  return {
    phase(label) {
      if (done) return;
      const now = performance.now();
      phases.push([label, Math.round(now - last)]);
      last = now;
    },
    end(detail) {
      if (done) return 0;
      done = true;
      const ms = performance.now() - t0;
      try {
        performance.measure(`lchat:${name}`, { start: t0, duration: ms, detail: { phases, detail } });
      } catch {
        // older engines: the ring still has it
      }
      record({ name, ms: Math.round(ms), phases, detail, slow: ms >= slowMs, at: Date.now() });
      return ms;
    },
    cancel() {
      done = true;
    },
  };
}

// Run fn once the browser has painted what the current task produced: a rAF
// callback runs just before the next paint, and a task queued from it runs
// just after. This is "the frame that shows it" — the end of a felt operation.
export function afterPaint(fn) {
  requestAnimationFrame(() => setTimeout(fn, 0));
}

// A one-off reading measured from navigation start (performance.now()'s zero),
// e.g. the first chat painted after a load.
export function sinceLoad(name, slowMs, detail) {
  const ms = performance.now();
  record({ name, ms: Math.round(ms), phases: [], detail, slow: ms >= slowMs, at: Date.now() });
}

function watchLongFrames() {
  const supported = (typeof PerformanceObserver !== "undefined" && PerformanceObserver.supportedEntryTypes) || [];
  if (supported.includes("long-animation-frame")) {
    new PerformanceObserver((list) => {
      for (const e of list.getEntries()) {
        if (e.duration < LONG_FRAME_MS) continue;
        // The script that ran longest is the lead. Its URL is one of our own
        // static files (or a vendor one) — a code location, not content.
        let top = null;
        for (const s of e.scripts || []) if (!top || s.duration > top.duration) top = s;
        const where = top
          ? `${top.sourceFunctionName || top.invoker || "?"} ${(top.sourceURL || "").replace(/^.*\/static\//, "")}`.trim()
          : "";
        record({
          name: "main.longframe",
          ms: Math.round(e.duration),
          phases: [["script", Math.round(top ? top.duration : 0)], ["layout+style", Math.round(e.styleAndLayoutStart ? e.startTime + e.duration - e.styleAndLayoutStart : 0)]],
          detail: where,
          slow: true,
          at: Date.now(),
        });
      }
    }).observe({ type: "long-animation-frame", buffered: true });
    return;
  }
  // Heartbeat watchdog: a 100ms timer that fires late by more than the long-
  // frame bar means the main thread was wedged. Only while visible — a
  // background tab's timers are throttled by design, which isn't a hang.
  let expected = performance.now() + 100;
  setInterval(() => {
    const now = performance.now();
    const late = now - expected;
    expected = now + 100;
    if (late >= LONG_FRAME_MS && document.visibilityState === "visible") {
      record({ name: "main.hang", ms: Math.round(late), phases: [], detail: "", slow: true, at: Date.now() });
    }
  }, 100);
}

const pct = (sorted, p) => sorted[Math.min(sorted.length - 1, Math.floor((p / 100) * sorted.length))];

export const lchatPerf = {
  recent: (name) => ring.filter((e) => !name || e.name === name),
  log: () => {
    try {
      return JSON.parse(localStorage.getItem(LOG_KEY) || "[]");
    } catch {
      return [];
    }
  },
  enable(on = true) {
    try {
      if (on) localStorage.setItem(OPT_KEY, "1");
      else localStorage.removeItem(OPT_KEY);
    } catch {}
    return on;
  },
  clear() {
    ring.length = 0;
    try {
      localStorage.removeItem(LOG_KEY);
    } catch {}
  },
  // A per-name summary of this page load, plus the slowest entries' phase
  // breakdowns — what to paste into an issue.
  report() {
    const by = {};
    for (const e of ring) (by[e.name] = by[e.name] || []).push(e);
    const rows = {};
    for (const [name, es] of Object.entries(by)) {
      const ms = es.map((e) => e.ms).sort((a, b) => a - b);
      rows[name] = { count: es.length, p50: pct(ms, 50), p95: pct(ms, 95), max: ms[ms.length - 1], slow: es.filter((e) => e.slow).length };
    }
    console.table(rows);
    const worst = [...ring].sort((a, b) => b.ms - a.ms).slice(0, 8);
    for (const e of worst) {
      console.log(`${e.name} ${e.ms}ms`, e.phases.map(([l, m]) => `${l} ${m}`).join(" · "), e.detail || "");
    }
    return rows;
  },
};

try {
  if (typeof document !== "undefined") watchLongFrames(); // a page, not Node tests
} catch {
  // instrumentation must never break boot
}
if (typeof window !== "undefined") window.lchatPerf = lchatPerf;
