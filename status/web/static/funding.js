// 🤖 The Investing page's simulator. It imports the published algorithm,
// /waterfall.js, the same file the page links as "the code this page runs",
// so the simulator is that algorithm, never a copy. Only the scenario
// around it is modelled here: one series, flat costs, compounding revenue.
// Everything is built with createElement / textContent; nothing becomes
// markup from a string.
import { applyQuarter, DEFAULT_SEASONING_MONTHS, RESERVE_MONTHS, CAP_RANGE, DEFAULT_CAP_MULTIPLE } from "/waterfall.js";

const $ = (id) => document.getElementById(id);
const NS = "http://www.w3.org/2000/svg";
const eur = new Intl.NumberFormat("en-IE", { style: "currency", currency: "EUR", maximumFractionDigits: 0 });
const eurCents = (c) => eur.format(Math.round(c / 100));
const HORIZON_QUARTERS = 60; // 15 years
const QENDS = ["03-31", "06-30", "09-30", "12-31"];

function simulate(p) {
  const cents = (e) => Math.round(e * 100);
  let ledger = {
    series: [{ id: "S1", closedAt: "2027-01-01", capMultiple: p.capMultiple, seasoningMonths: DEFAULT_SEASONING_MONTHS }],
    notes: [{ id: "S1-001", series: "S1", principal: cents(p.raise), remainingCap: Math.round(cents(p.raise) * p.capMultiple) }],
    quarters: [],
  };
  // The raise sits in the treasury; the floor is RESERVE_MONTHS of costs.
  let treasury = cents(p.raise);
  const floor = Math.round(cents(p.costs) * (RESERVE_MONTHS / 3));
  const rows = [];
  let cumI = 0, cumT = 0, cumC = 0, brokeAt = -1;
  for (let q = 0; q < HORIZON_QUARTERS; q++) {
    const year = 2027 + Math.floor(q / 4), qi = q % 4;
    const revenue = Math.round(cents(p.revenue0) * Math.pow(1 + p.growthPct / 100, q));
    const costs = cents(p.costs);
    const reserveTopUp = Math.max(0, Math.min(Math.max(0, revenue - costs), floor - treasury));
    const step = applyQuarter(ledger, {
      id: year + "-Q" + (qi + 1), asOf: year + "-" + QENDS[qi],
      revenue, costs, reserveTopUp, floorMet: false,
    });
    const r = step.result;
    const paid = r.payments.reduce((s, x) => s + x.amount, 0);
    const out = r.distributed ? paid + r.teamPool + r.commonsPool - r.retained : 0;
    treasury += revenue - costs - out;
    // floorMet is a fact about the treasury at quarter end, and the
    // algorithm only reads it from earlier quarters, so setting it on the
    // fresh record is sound.
    step.ledger.quarters[step.ledger.quarters.length - 1].floorMet = treasury >= floor;
    ledger = step.ledger;
    if (treasury < 0 && brokeAt < 0) brokeAt = q;
    cumI += paid; cumT += r.distributed ? r.teamPool : 0; cumC += r.distributed ? r.commonsPool : 0;
    rows.push({ q, label: "Q" + (qi + 1) + " " + year, yearEnd: qi === 3 ? year : 0, revenue, paid, cumI, cumT, cumC, remainingCap: ledger.notes[0].remainingCap });
  }
  return {
    rows, brokeAt, capTotal: Math.round(cents(p.raise) * p.capMultiple),
    firstAt: rows.findIndex((r) => r.paid > 0),
    repaidAt: rows.findIndex((r) => r.remainingCap === 0),
  };
}

const CTLS = [
  { id: "c-raise", out: "o-raise", key: "raise", fmt: (v) => eur.format(v) },
  { id: "c-cap", out: "o-cap", key: "capMultiple", fmt: (v) => v.toLocaleString(undefined, { minimumFractionDigits: 1 }) + "×" },
  { id: "c-rev", out: "o-rev", key: "revenue0", fmt: (v) => eur.format(v) },
  { id: "c-growth", out: "o-growth", key: "growthPct", fmt: (v) => v.toLocaleString() + "% a quarter" },
  { id: "c-costs", out: "o-costs", key: "costs", fmt: (v) => eur.format(v) },
];

function params() {
  const p = {};
  for (const c of CTLS) {
    const v = Number($(c.id).value);
    p[c.key] = v;
    $(c.out).textContent = c.fmt(v);
  }
  return p;
}

function yearsWord(q) {
  const r = Math.round(((q + 1) / 4) * 2) / 2;
  return r === 1 ? "1 year" : r.toLocaleString() + " years";
}

let sim = null, tipIdx = -1;

function drawChart() {
  const svg = $("chart");
  svg.replaceChildren();
  // Focus the chart on the payback story when the cap fills; the table
  // always carries the whole horizon.
  const lastQ = sim.repaidAt >= 0 ? Math.min(sim.rows.length - 1, sim.repaidAt + 8) : sim.rows.length - 1;
  const rows = sim.rows.slice(0, lastQ + 1);
  $("chart-window-note").textContent = lastQ < sim.rows.length - 1 ? " The chart runs to two years after repayment; the table runs the whole horizon." : "";
  const W = 720, H = 260, m = { l: 56, r: 118, t: 14, b: 26 };
  const x = (q) => m.l + (W - m.l - m.r) * (q / (rows.length - 1));
  const top = Math.max(1, ...rows.map((r) => Math.max(r.remainingCap, r.cumI, r.cumT, r.cumC)));
  let step = 1;
  for (const s of [1, 2, 5, 10, 20, 50, 100, 200, 500, 1000, 2000, 5000]) {
    if (top / 100000 / s <= 4) { step = s; break; }
  }
  const yMax = Math.max(step, Math.ceil(top / 100000 / step) * step) * 100000;
  const y = (c) => H - m.b - (H - m.b - m.t) * (c / yMax);
  const el = (name, attrs, text) => {
    const n = document.createElementNS(NS, name);
    for (const [k, v] of Object.entries(attrs)) n.setAttribute(k, v);
    if (text !== undefined) n.textContent = text;
    svg.append(n);
    return n;
  };
  for (let v = 0; v <= yMax; v += step * 100000) {
    el("line", { class: v === 0 ? "grid axis" : "grid", x1: m.l, x2: W - m.r, y1: y(v), y2: y(v) });
    el("text", { class: "tick", x: m.l - 8, y: y(v) + 4, "text-anchor": "end" }, v === 0 ? "€0" : "€" + (v / 100000).toLocaleString() + "k");
  }
  const yearEnds = rows.filter((r) => r.yearEnd);
  const yStep = Math.max(1, Math.ceil(yearEnds.length / 6));
  yearEnds.forEach((r, i) => {
    if (i % yStep === yStep - 1) el("text", { class: "tick", x: x(r.q), y: H - 8, "text-anchor": "middle" }, String(r.yearEnd));
  });
  const path = (pick) => rows.map((r, i) => (i ? "L" : "M") + x(r.q).toFixed(1) + " " + y(pick(r)).toFixed(1)).join(" ");
  el("path", { class: "line cap", d: "M" + x(0) + " " + y(sim.capTotal) + " " + path((r) => r.remainingCap).slice(1) });
  el("path", { class: "line p1", d: path((r) => r.cumI) });
  el("path", { class: "line p2", d: path((r) => r.cumT) });
  el("path", { class: "line p3", d: path((r) => r.cumC) });

  // Direct labels at the right edge, so a line is never known by colour alone.
  const end = rows[rows.length - 1];
  const band = [m.t + 8, H - m.b - 4];
  const labels = [
    { y: y(end.remainingCap), text: "cap still owed" },
    { y: y(end.cumI), text: "noteholders" },
    { y: y(end.cumT), text: "team" },
    { y: y(end.cumC), text: "commons" },
  ].map((L) => ({ ...L, y: Math.min(band[1], Math.max(band[0], L.y)) })).sort((a, b) => a.y - b.y);
  for (let i = 1; i < labels.length; i++) if (labels[i].y - labels[i - 1].y < 14) labels[i].y = labels[i - 1].y + 14;
  const over = labels[labels.length - 1].y - band[1];
  if (over > 0) for (const L of labels) L.y -= over;
  for (const L of labels) el("text", { class: "tick", x: W - m.r + 8, y: L.y + 4 }, L.text);

  const horizon = yearsWord(rows.length - 1);
  svg.setAttribute("aria-label", "Simulated payments over " + horizon + ": " + eurCents(end.cumI) + " to noteholders, " +
    eurCents(end.cumT) + " to the team, " + eurCents(end.cumC) + " to the commons. " +
    (sim.repaidAt >= 0 ? "The cap fills in " + yearsWord(sim.repaidAt) + "." : "The cap does not fill within " + horizon + "."));

  const hair = el("line", { class: "grid", y1: m.t, y2: H - m.b, visibility: "hidden" });
  const tip = $("tip");
  const show = (i) => {
    tipIdx = i;
    const r = rows[i];
    hair.setAttribute("x1", x(r.q)); hair.setAttribute("x2", x(r.q));
    hair.setAttribute("visibility", "visible");
    tip.replaceChildren();
    const head = document.createElement("b");
    head.textContent = r.label;
    tip.append(head);
    for (const [label, v] of [["Noteholders", r.cumI], ["Team", r.cumT], ["Commons", r.cumC], ["Cap still owed", r.remainingCap]]) {
      const d = document.createElement("span");
      d.textContent = label + ": " + eurCents(v);
      tip.append(d);
    }
    tip.hidden = false;
    const box = svg.getBoundingClientRect();
    const px = (x(r.q) / W) * box.width;
    tip.style.left = Math.min(Math.max(0, px - 70), box.width - tip.offsetWidth - 4) + "px";
    tip.style.top = Math.max(0, (y(r.cumI) / H) * box.height - tip.offsetHeight - 14) + "px";
  };
  const hide = () => { tipIdx = -1; hair.setAttribute("visibility", "hidden"); tip.hidden = true; };
  svg.onpointermove = (ev) => {
    const box = svg.getBoundingClientRect();
    const mx = ((ev.clientX - box.left) / box.width) * W;
    let best = 0;
    for (const r of rows) if (Math.abs(x(r.q) - mx) < Math.abs(x(best) - mx)) best = r.q;
    show(best);
  };
  svg.onpointerleave = hide;
  svg.onblur = hide;
  svg.onkeydown = (ev) => {
    if (ev.key === "ArrowRight" || ev.key === "ArrowLeft") {
      ev.preventDefault();
      const d = ev.key === "ArrowRight" ? 1 : -1;
      show(tipIdx < 0 ? (d > 0 ? 0 : rows.length - 1) : Math.min(rows.length - 1, Math.max(0, tipIdx + d)));
    } else if (ev.key === "Escape") hide();
  };
}

function render() {
  sim = simulate(params());
  const horizon = yearsWord(HORIZON_QUARTERS - 1);
  if (sim.firstAt >= 0) {
    $("t-first").textContent = sim.rows[sim.firstAt].label;
    $("t-first-sub").textContent = "After " + yearsWord(sim.firstAt) + ": seasoning, then the reserve";
  } else {
    $("t-first").textContent = "Not within " + horizon;
    $("t-first-sub").textContent = "This scenario never clears seasoning and the reserve";
  }
  if (sim.repaidAt >= 0) {
    $("t-repaid").textContent = sim.rows[sim.repaidAt].label;
    $("t-repaid-sub").textContent = eurCents(sim.capTotal) + " paid, every note ended after " + yearsWord(sim.repaidAt);
  } else {
    $("t-repaid").textContent = "Not within " + horizon;
    $("t-repaid-sub").textContent = eurCents(sim.rows[sim.rows.length - 1].cumI) + " of " + eurCents(sim.capTotal) + " paid by then. Patient money, by design.";
  }
  const upTo = sim.repaidAt >= 0 ? sim.repaidAt : sim.rows.length - 1;
  $("t-commons").textContent = eurCents(sim.rows[upTo].cumC);
  $("t-commons-sub").textContent = "By " + sim.rows[upTo].label + ". The team by then: " + eurCents(sim.rows[upTo].cumT);
  $("sim-note").textContent = sim.brokeAt >= 0
    ? "In this scenario the money runs out in " + sim.rows[sim.brokeAt].label + ": costs outrun revenue and the raise. Nothing is paid from a treasury that cannot cover running costs."
    : "";
  const tbody = $("sim-table").querySelector("tbody");
  tbody.replaceChildren();
  for (const r of sim.rows) {
    if (!r.yearEnd) continue;
    const tr = document.createElement("tr");
    const th = document.createElement("th");
    th.scope = "row";
    th.textContent = String(r.yearEnd);
    tr.append(th);
    for (const v of [r.revenue, r.cumI, r.cumT, r.cumC, r.remainingCap]) {
      const td = document.createElement("td");
      td.className = "num";
      td.textContent = eurCents(v);
      tr.append(td);
    }
    tbody.append(tr);
  }
  drawChart();
}

const cap = $("c-cap");
if (cap) {
  cap.min = CAP_RANGE[0]; cap.max = CAP_RANGE[1]; cap.value = DEFAULT_CAP_MULTIPLE;
  for (const c of CTLS) $(c.id).addEventListener("input", render);
  $("sim-form").addEventListener("submit", (e) => e.preventDefault());
  $("sim").hidden = false;
  render();
}
