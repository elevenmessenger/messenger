// The /board mini-app: a shared whiteboard drawn together in the current chat.
// A stroke is a list of points a member drags out with the pen; on release it's
// emitted whole as one board.stroke event and folded into the shared drawing —
// every device converges on the same picture because the fold is just "append
// the stroke", same as todo/poll's list model. The server only ever sees
// ciphertext: never a line, a color, or who drew what.
//
// The ink itself is rendered with perfect-freehand (tldraw's stroke engine): a
// stroke is drawn as a FILLED tapered outline, not a constant-width polyline, so
// fast drags thin out and slow ones swell — a real marker feel. That's purely a
// render concern; the wire format is still a plain list of [x, y] points, so old
// strokes and old clients keep working and the reducer stays trivially testable.
//
// Relative imports (not "/static/…") so the reducer + geometry are exercisable in
// Node tests while still resolving under /static/ in the browser.
import { defineApp, addItem, removeItem } from "../apps.js";
import { getStroke } from "../vendor/perfect-freehand.js";

// Points are stored in a fixed logical canvas size, not normalized — every
// device draws the same picture at the same coordinates regardless of its own
// panel width (the DOM canvas is scaled to fit via CSS, pointer positions are
// converted back into this space on the way in). The backing store is rendered
// at SCALE× that logical size so the ink stays crisp when CSS stretches it.
const CANVAS_W = 640;
const CANVAS_H = 320;
const SCALE = 2;
const COLORS = ["#2a211b", "#c2410c", "#2c6fb0", "#2f8f5b", "#c9932e"];
const WIDTHS = [4, 8, 16];
const MAX_POINTS_PER_STROKE = 2000;

// perfect-freehand tuning, shared by the committed picture and the live overlay so
// an in-progress line looks exactly like it will once committed. `simulatePressure`
// derives width from drawing speed (no pen hardware needed), giving every device —
// mouse or finger — the tapered marker look.
const INK_OPTS = { thinning: 0.6, smoothing: 0.5, streamline: 0.5, simulatePressure: true };

// sanitizePoints turns whatever a hostile or stale client sent into a clean
// [[x,y], …] array clamped to the canvas, or null if it's not a usable stroke.
// Exported so the fold's validation is directly testable.
export function sanitizePoints(points) {
  if (!Array.isArray(points)) return null;
  const out = [];
  for (const p of points) {
    if (!Array.isArray(p) || p.length !== 2) continue;
    const [x, y] = p;
    if (typeof x !== "number" || typeof y !== "number" || !Number.isFinite(x) || !Number.isFinite(y)) continue;
    out.push([Math.min(CANVAS_W, Math.max(0, x)), Math.min(CANVAS_H, Math.max(0, y))]);
    if (out.length >= MAX_POINTS_PER_STROKE) break;
  }
  return out.length >= 2 ? out : null;
}

// strokeOutline turns a list of points into the filled polygon perfect-freehand
// draws for that stroke, at the given brush size. Exported so the geometry is
// testable in Node without a canvas (a real stroke yields a non-empty ring).
export function strokeOutline(points, size) {
  return getStroke(points, { ...INK_OPTS, size, last: true });
}

// State is { open, strokes: [{ id, points, color, width }] }. `open` gates the
// panel: a shared app renders nothing when empty (see poll.js), but an empty
// canvas IS the useful starting state here, so /board explicitly opts a thread
// in with board.open. `open` is the ONLY thing that gates visibility — Close
// (board.close) flips it back off without touching the drawing, so reopening
// with /board picks up right where the group left off; Clear (board.clear)
// is the destructive one, wiping strokes but leaving the panel open. Undo
// (board.undo) drops a single stroke by id — anyone may, exactly as anyone may
// Clear (this is a shared canvas, not per-author state).
export const app = defineApp({
  name: "board",
  title: "Whiteboard",
  glyph: "🎨",
  scope: "shared",
  initialState: () => ({ open: false, strokes: [] }),
  events: {
    "board.open": (s) => (s.open ? s : { ...s, open: true }),
    "board.close": (s) => (s.open ? { ...s, open: false } : s),
    "board.stroke": (s, e) => {
      const points = sanitizePoints(e.points);
      if (!e.id || !points) return s;
      const color = COLORS.includes(e.color) ? e.color : COLORS[0];
      const width = WIDTHS.includes(e.width) ? e.width : WIDTHS[1];
      return { ...s, strokes: addItem(s.strokes, { id: e.id, points, color, width }) };
    },
    "board.undo": (s, e) => (e.id ? { ...s, strokes: removeItem(s.strokes, e.id) } : s),
    "board.clear": (s) => (s.strokes.length ? { ...s, strokes: [] } : s),
  },
  commands: {
    // /board opens the whiteboard panel; /board clear wipes it; /board close hides it.
    "/board": (args, ctx) => {
      const a = args.trim().toLowerCase();
      if (a === "clear") ctx.emit({ type: "board.clear" });
      else if (a === "close") ctx.emit({ type: "board.close" });
      else ctx.emit({ type: "board.open" });
    },
  },

  // Sidebar presence: opening is worth surfacing, like poll's create; strokes
  // (and closing) stay quiet — the panel updates live anyway.
  preview: (e) => (e.type === "board.open" ? "🎨 opened the whiteboard" : null),
  unread: (e) => e.type === "board.open",

  // This app's CSS travels with it — the framework injects it once. It reads the
  // theme's CSS variables (var(--accent) etc.) so it follows the chosen theme.
  styles: `
.board-header { display: flex; align-items: center; gap: 8px; margin-bottom: 8px; }
.board-title { font-size: 13px; font-weight: 600; color: var(--ink); }
.board-min, .board-close-btn {
  border: 1px solid var(--border); background: transparent; color: var(--ink);
  border-radius: 8px; font: inherit; font-size: 12px; padding: 3px 8px; cursor: var(--ui-cursor, pointer);
}
.board-min { padding: 3px 10px; }
.board-wrap.minimized .board-body { display: none; }
.board-body { display: flex; flex-direction: column; }
.board-toolbar { display: flex; align-items: center; gap: 6px; flex-wrap: wrap; margin-bottom: 8px; }
.board-swatch {
  width: 22px; height: 22px; border-radius: 50%; border: 2px solid transparent;
  padding: 0; cursor: var(--ui-cursor, pointer);
}
.board-swatch.selected { border-color: var(--ink); }
.board-size {
  display: flex; align-items: center; justify-content: center; width: 26px; height: 26px;
  border-radius: 8px; border: 1px solid var(--border); background: transparent; padding: 0;
  cursor: var(--ui-cursor, pointer);
}
.board-size.selected { border-color: var(--accent); background: var(--bubble-them); }
.board-size-dot { border-radius: 50%; background: var(--ink); display: block; }
.board-spacer { flex: 1 1 auto; }
.board-undo, .board-clear {
  border: none; background: transparent; padding: 0; font: inherit; font-size: 12px;
  color: var(--link); cursor: var(--ui-cursor, pointer); text-decoration: underline;
  text-underline-offset: 2px;
}
.board-undo[disabled] { color: var(--muted); text-decoration: none; cursor: default; }
.board-stage {
  position: relative; width: 100%; aspect-ratio: ${CANVAS_W} / ${CANVAS_H};
  border-radius: 10px; overflow: hidden; border: 1px solid var(--border); background: var(--panel);
}
.board-base, .board-live {
  position: absolute; inset: 0; width: 100%; height: 100%; touch-action: none;
}
.board-live { cursor: crosshair; }
`,

  // Panel surface: renders nothing until someone runs /board (or after /board
  // close), so the panel collapses like poll's. Incremental: the canvas + toolbar
  // are built ONCE per thread and kept — rebuilding them on every fold would tear
  // the DOM out from under anyone mid-stroke the moment another member's line
  // lands, and would wipe the in-progress local stroke on the overlay canvas.
  //
  // #app-surface (the mount every shared app renders into) is ONE persistent
  // element reused across every thread the host switches to — it's not torn
  // down and rebuilt per-thread. So a `.board-wrap` built while thread A was
  // active can still be sitting there when the host later renders thread B.
  // Three things guard against that: the wrap is removed outright whenever the
  // CURRENT thread's `open` is false (so a thread that never ran /board can't
  // show another thread's drawing); `ctx` — which is fresh every render — is
  // stashed on the wrap and re-read by the pointer handlers at draw time, so a
  // stroke always emits into whichever thread is actually active right now; and
  // when the wrap is reused for a DIFFERENT thread its local-only scratch state
  // (the optimistic pending strokes and this-device undo stack) is reset, so one
  // chat's in-flight ink can never bleed into another's.
  incremental: true,
  render(state, el, ctx) {
    const s = state || {};
    let wrap = el.querySelector(".board-wrap");
    if (!s.open) {
      if (wrap) wrap.remove();
      return;
    }
    if (!wrap) {
      wrap = buildBoard();
      el.appendChild(wrap);
    }
    if (wrap.dataset.tid !== ctx.threadId) {
      wrap.dataset.tid = ctx.threadId; // a different thread's board starts expanded…
      wrap.classList.remove("minimized");
      resetScratch(wrap); // …and can't inherit the previous thread's in-flight ink
    }
    wrap._ctx = ctx;
    repaint(wrap, s.strokes || []);
  },
});

// ---- optimistic local rendering -----------------------------------------
// A stroke only becomes shared once the server echoes it back (chat.js's emit
// transport has no local fold — see setEmitTransport). Waiting for that round
// trip before painting made a finished line vanish on pointer-up and reappear a
// beat later — the board felt broken on any real network. So we paint locally
// the instant a stroke finishes and reconcile when the echo lands:
//   - `_pending`  strokes drawn here but not yet seen in folded state,
//   - `_removed`  ids undone here but whose removal hasn't folded yet,
//   - `_mine`     ids this device drew, newest last — the Undo stack.
// mergedStrokes overlays these onto the authoritative folded list and prunes each
// the moment folded state agrees, so the optimistic layer self-heals and can
// never double-draw (addItem/removeItem are idempotent by id anyway).
function resetScratch(wrap) {
  wrap._pending = [];
  wrap._removed = new Set();
  wrap._mine = [];
}

function mergedStrokes(wrap, committed) {
  const ids = new Set(committed.map((s) => s.id));
  // Drop any pending stroke the fold has caught up on.
  wrap._pending = wrap._pending.filter((s) => !ids.has(s.id));
  const all = committed.concat(wrap._pending);
  const present = new Set(all.map((s) => s.id));
  // Keep a pending removal only while the stroke it hides is still around; once
  // the delete has folded (the id is gone from committed AND pending) it's spent.
  wrap._removed = new Set([...wrap._removed].filter((id) => present.has(id)));
  return all.filter((s) => !wrap._removed.has(s.id));
}

// repaint draws the committed picture (folded state ∪ local optimistic layer) and
// refreshes the Undo button's enabled state. Always a full clear + redraw — a
// session's stroke count is small enough that this is cheap, and it's the
// simplest thing that's always correct. The in-progress local stroke lives on a
// separate overlay canvas this never touches, so another member's stroke landing
// mid-drag can't erase what you're currently drawing.
function repaint(wrap, committed) {
  const merged = mergedStrokes(wrap, committed);
  paintStrokes(wrap.querySelector(".board-base"), merged);
  const undo = wrap.querySelector(".board-undo");
  if (undo) undo.disabled = !hasUndoable(wrap, merged);
}

function hasUndoable(wrap, merged) {
  const visible = new Set(merged.map((s) => s.id));
  return wrap._mine.some((id) => visible.has(id));
}

// paintStrokes clears the canvas (accounting for the SCALE× backing store) and
// fills every stroke's perfect-freehand outline.
function paintStrokes(canvas, strokes) {
  const g = canvas.getContext("2d");
  g.setTransform(SCALE, 0, 0, SCALE, 0, 0);
  g.clearRect(0, 0, CANVAS_W, CANVAS_H);
  for (const stroke of strokes) fillStroke(g, stroke.points, stroke.color, stroke.width, true);
}

// fillStroke renders one stroke as a filled tapered polygon. `last` closes the
// end cap for a committed stroke; the live overlay passes false so the trailing
// end stays open while the pointer is still moving.
function fillStroke(g, points, color, width, last) {
  if (!points || points.length < 2) return;
  const outline = getStroke(points, { ...INK_OPTS, size: width, last });
  if (!outline.length) return;
  g.fillStyle = color;
  g.beginPath();
  g.moveTo(outline[0][0], outline[0][1]);
  for (let i = 1; i < outline.length; i++) g.lineTo(outline[i][0], outline[i][1]);
  g.closePath();
  g.fill();
}

// buildBoard constructs the header + toolbar + two-canvas stage once per thread.
// Color/brush-size choice and the minimized flag are local UI state — never
// shared or persisted, exactly like which emoji is "armed" on a picker. Handlers
// read `wrap._ctx` (refreshed every render, see above) rather than closing over a
// ctx captured at build time, so they always target whichever thread is actually
// active when the user actually draws/undoes/clears/closes.
function buildBoard() {
  const wrap = document.createElement("div");
  wrap.className = "board-wrap";
  resetScratch(wrap);

  const header = document.createElement("div");
  header.className = "board-header";
  const title = document.createElement("span");
  title.className = "board-title";
  title.textContent = "🎨 Whiteboard";
  header.appendChild(title);
  header.appendChild(Object.assign(document.createElement("div"), { className: "board-spacer" }));

  const minBtn = document.createElement("button");
  minBtn.type = "button";
  minBtn.className = "board-min";
  const setMinLabel = () => {
    const min = wrap.classList.contains("minimized");
    minBtn.textContent = min ? "Expand" : "Minimize";
    minBtn.setAttribute("aria-label", min ? "Expand whiteboard" : "Minimize whiteboard");
  };
  minBtn.onclick = () => {
    wrap.classList.toggle("minimized");
    setMinLabel();
  };
  setMinLabel();
  header.appendChild(minBtn);

  const closeBtn = document.createElement("button");
  closeBtn.type = "button";
  closeBtn.className = "board-close-btn";
  closeBtn.textContent = "Close";
  closeBtn.setAttribute("aria-label", "Close whiteboard");
  // Non-destructive: hides the panel (board.close), but the drawing is still
  // there — /board reopens it exactly as it was. Nothing to confirm.
  closeBtn.onclick = () => wrap._ctx.emit({ type: "board.close" });
  header.appendChild(closeBtn);

  wrap.appendChild(header);

  const body = document.createElement("div");
  body.className = "board-body";
  wrap.appendChild(body);

  const toolbar = document.createElement("div");
  toolbar.className = "board-toolbar";

  let color = COLORS[0];
  let width = WIDTHS[1];

  const swatches = COLORS.map((c, i) => {
    const b = document.createElement("button");
    b.type = "button";
    b.className = "board-swatch" + (i === 0 ? " selected" : "");
    b.style.background = c;
    b.setAttribute("aria-label", "Color " + c);
    b.onclick = () => {
      color = c;
      for (const sw of swatches) sw.classList.toggle("selected", sw === b);
    };
    toolbar.appendChild(b);
    return b;
  });

  const sizeLabels = ["Thin", "Medium", "Thick"];
  const sizes = WIDTHS.map((w, i) => {
    const b = document.createElement("button");
    b.type = "button";
    b.className = "board-size" + (i === 1 ? " selected" : "");
    const dot = document.createElement("span");
    dot.className = "board-size-dot";
    dot.style.width = dot.style.height = 4 + i * 4 + "px";
    b.appendChild(dot);
    b.setAttribute("aria-label", sizeLabels[i] + " brush");
    b.onclick = () => {
      width = w;
      for (const sz of sizes) sz.classList.toggle("selected", sz === b);
    };
    toolbar.appendChild(b);
    return b;
  });

  toolbar.appendChild(Object.assign(document.createElement("div"), { className: "board-spacer" }));

  // Undo removes THIS device's most recent still-present stroke — the familiar
  // whiteboard gesture. Optimistic like drawing: hide it here immediately, emit
  // board.undo, let the fold confirm. Disabled (updated in repaint) when this
  // device has nothing of its own left on the board.
  const undo = document.createElement("button");
  undo.type = "button";
  undo.className = "board-undo";
  undo.textContent = "Undo";
  undo.setAttribute("aria-label", "Undo my last stroke");
  undo.onclick = async () => {
    const ctx = wrap._ctx;
    const committed = (ctx.getState() || {}).strokes || [];
    const visible = new Set(mergedStrokes(wrap, committed).map((s) => s.id));
    let id = null;
    // Pop off my stack any ids already gone (undone elsewhere / cleared), then the
    // newest that's still on the board.
    while (wrap._mine.length) {
      const cand = wrap._mine[wrap._mine.length - 1];
      if (visible.has(cand)) {
        id = cand;
        break;
      }
      wrap._mine.pop();
    }
    if (!id) return;
    wrap._mine.pop();
    const idx = wrap._pending.findIndex((s) => s.id === id);
    const removedPending = idx >= 0 ? wrap._pending.splice(idx, 1)[0] : null;
    wrap._removed.add(id);
    repaint(wrap, (ctx.getState() || {}).strokes || []);
    // Optimistic like drawing — and it rolls back the same way if the socket is
    // down, so a stroke doesn't silently un-disappear as saved-then-not.
    const sent = await ctx.emit({ type: "board.undo", id });
    if (!sent) {
      wrap._removed.delete(id);
      wrap._mine.push(id);
      if (removedPending) wrap._pending.push(removedPending);
      if (wrap.isConnected) repaint(wrap, (ctx.getState() || {}).strokes || []);
    }
  };
  toolbar.appendChild(undo);

  const clear = document.createElement("button");
  clear.type = "button";
  clear.className = "board-clear";
  clear.textContent = "Clear";
  // Two-step inline confirm (see poll.js's Close poll) rather than confirm():
  // embedded webviews have no confirm panel, so the dialog would silently
  // answer false and the click would look dead.
  clear.onclick = () => {
    if (!clear.dataset.armed) {
      clear.dataset.armed = "1";
      clear.textContent = "Clear for everyone?";
      setTimeout(() => {
        delete clear.dataset.armed;
        if (clear.isConnected) clear.textContent = "Clear";
      }, 4000);
      return;
    }
    delete clear.dataset.armed;
    clear.textContent = "Clear";
    // Everything's gone locally too, so drop the optimistic layer with it.
    resetScratch(wrap);
    wrap._ctx.emit({ type: "board.clear" });
  };
  toolbar.appendChild(clear);
  body.appendChild(toolbar);

  const stage = document.createElement("div");
  stage.className = "board-stage";
  const base = document.createElement("canvas");
  base.className = "board-base";
  base.width = CANVAS_W * SCALE;
  base.height = CANVAS_H * SCALE;
  const live = document.createElement("canvas");
  live.className = "board-live";
  live.width = CANVAS_W * SCALE;
  live.height = CANVAS_H * SCALE;
  stage.append(base, live);
  body.appendChild(stage);

  const toCanvasPoint = (ev) => {
    const rect = live.getBoundingClientRect();
    const x = ((ev.clientX - rect.left) / rect.width) * CANVAS_W;
    const y = ((ev.clientY - rect.top) / rect.height) * CANVAS_H;
    return [Math.min(CANVAS_W, Math.max(0, x)), Math.min(CANVAS_H, Math.max(0, y))];
  };

  // The live overlay redraws the whole in-progress stroke each move so its taper
  // matches the committed look. A stroke is short, so a full re-outline per move
  // is cheap; coalesced pointer events keep fast drags smooth.
  const paintLive = (points) => {
    const g = live.getContext("2d");
    g.setTransform(SCALE, 0, 0, SCALE, 0, 0);
    g.clearRect(0, 0, CANVAS_W, CANVAS_H);
    fillStroke(g, points, color, width, false);
  };

  let drawing = null; // { points } while a pointer is down
  live.addEventListener("pointerdown", (ev) => {
    live.setPointerCapture(ev.pointerId);
    drawing = { points: [toCanvasPoint(ev)] };
  });
  live.addEventListener("pointermove", (ev) => {
    if (!drawing) return;
    const evs = ev.getCoalescedEvents ? ev.getCoalescedEvents() : [];
    if (evs.length) for (const e of evs) drawing.points.push(toCanvasPoint(e));
    else drawing.points.push(toCanvasPoint(ev));
    paintLive(drawing.points);
  });
  const finishStroke = async () => {
    if (!drawing) return;
    const points = drawing.points;
    drawing = null;
    live.getContext("2d").clearRect(0, 0, live.width, live.height);
    if (points.length < 2) return;
    const ctx = wrap._ctx;
    const stroke = { id: ctx.id(), points, color, width };
    // Optimistic: show it and remember it as mine, THEN emit — so a slow echo
    // never makes a finished line flicker out. But the emit CAN fail: chat.js's
    // transport drops sends while the socket is reconnecting (returns false). If
    // it does, roll the stroke back so a line that was never actually sent can't
    // masquerade as saved — honest failure beats silent loss.
    wrap._pending.push(stroke);
    wrap._mine.push(stroke.id);
    repaint(wrap, (ctx.getState() || {}).strokes || []);
    const sent = await ctx.emit({ type: "board.stroke", id: stroke.id, points, color, width });
    if (!sent) {
      wrap._pending = wrap._pending.filter((s) => s.id !== stroke.id);
      wrap._mine = wrap._mine.filter((id) => id !== stroke.id);
      if (wrap.isConnected) repaint(wrap, (ctx.getState() || {}).strokes || []);
    }
  };
  live.addEventListener("pointerup", finishStroke);
  live.addEventListener("pointercancel", finishStroke);
  live.addEventListener("pointerleave", (ev) => {
    if (drawing && ev.buttons === 0) finishStroke();
  });

  return wrap;
}
