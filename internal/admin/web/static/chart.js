// 🤖 Draws the Overview's line from the table under it, so the two can't
// disagree. One series, so no legend: the heading names it.
const rows = [...document.getElementById("chart-table").tBodies[0].rows];
const weeks = rows.map((r) => r.cells[0].textContent), people = rows.map((r) => Number(r.cells[1].dataset.n));
// A week nobody counted has no row: its gap stays a gap.
const place = rows.map((r) => Number(r.cells[1].dataset.at));
const box = document.getElementById("chart");
if (box) {
  // Drawn at the size it's shown, so the labels are readable on a phone.
  let drawn = 0;
  new ResizeObserver(() => {
    const w = Math.round(box.clientWidth);
    if (w && w !== drawn) draw(drawn = w);
  }).observe(box);
}

// niceStep picks a round gap for about three gridlines.
function niceStep(max) {
  const raw = Math.max(max, 1) / 3, p = 10 ** Math.floor(Math.log10(raw));
  return Math.max(1, [1, 2, 5, 10].find((m) => m * p >= raw) * p);
}

function draw(W) {
  const H = 210, L = 44, R = 52, T = 12, B = 26, last = people.length - 1;
  const step = niceStep(Math.max(...people)), max = step * Math.max(1, Math.ceil(Math.max(...people) / step));
  const span = place[last] - place[0];
  const x = (i) => L + (place[i] - place[0]) * (W - L - R) / span, y = (v) => T + (H - T - B) * (1 - v / max);
  const el = (tag, at, text) => {
    const n = document.createElementNS("http://www.w3.org/2000/svg", tag);
    for (const k in at) n.setAttribute(k, at[k]);
    if (text) n.textContent = text;
    return n;
  };
  const n = (v) => v.toLocaleString("en");
  const svg = el("svg", { viewBox: `0 0 ${W} ${H}`, role: "img", tabindex: 0,
    "aria-label": `People, from ${n(people[0])} in the week of ${weeks[0]} to ${n(people[last])} in the week of ${weeks[last]}` });
  for (let v = 0; v <= max; v += step) {
    svg.append(el("line", { x1: L, x2: W - R, y1: y(v), y2: y(v), stroke: "var(--rst-line)" }), el("text", { x: L - 7, y: y(v) + 4, "text-anchor": "end" }, n(v)));
  }
  let named = Infinity;
  for (let i = last; i >= 0; i--) if (named - x(i) > 110) named = x(i), svg.append(el("text", { x: x(i), y: H - 6, "text-anchor": "middle" }, weeks[i]));
  const line = el("line", { y1: T, y2: H - B, stroke: "var(--rst-text-muted)", visibility: "hidden" });
  const dot = el("circle", { r: 4.5, fill: "var(--rst-accent)", stroke: "var(--rst-surface)", "stroke-width": 2 });
  svg.append(el("polyline", { points: people.map((v, i) => `${x(i)},${y(v)}`).join(" "), fill: "none", stroke: "var(--rst-accent)", "stroke-width": 2, "stroke-linejoin": "round" }),
    line, dot, el("text", { x: x(last) + 9, y: y(people[last]) + 4, class: "now" }, n(people[last])));
  const tip = document.createElement("div");
  tip.className = "tip";
  tip.hidden = true;
  box.replaceChildren(svg, tip);

  let at = last;
  const put = (i, on) => {
    at = Math.max(0, Math.min(last, i));
    dot.setAttribute("cx", x(at));
    dot.setAttribute("cy", y(people[at]));
    line.setAttribute("x1", x(at));
    line.setAttribute("x2", x(at));
    line.setAttribute("visibility", on ? "visible" : "hidden");
    tip.hidden = !on;
    tip.textContent = `${weeks[at]}: ${n(people[at])} ${people[at] === 1 ? "person" : "people"}`;
    tip.style.left = x(at) / W * 100 + "%";
    tip.style.top = y(people[at]) / H * 100 + "%";
  };
  put(last, false);
  svg.onpointermove = (e) => {
    const b = svg.getBoundingClientRect();
    const at = (e.clientX - b.left) / b.width * W;
    put(people.reduce((best, _, i) => (Math.abs(x(i) - at) < Math.abs(x(best) - at) ? i : best), 0), true);
  };
  svg.onpointerleave = svg.onblur = () => put(last, false);
  svg.onfocus = () => put(at, true);
  svg.onkeydown = (e) => {
    const move = { ArrowLeft: -1, ArrowRight: 1 }[e.key];
    if (move) { e.preventDefault(); put(at + move, true); }
  };
}
