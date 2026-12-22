// 🤖 The Teams page's search and plan filter. Without this the page is the
// whole list.
const $ = (id) => document.getElementById(id);
const rows = [...$("team-table").tBodies[0].rows];

function draw() {
  const q = $("find").value.trim().toLowerCase(), plan = $("plan").value;
  let n = 0;
  for (const r of rows) {
    r.hidden = !(r.cells[0].textContent.toLowerCase().includes(q) && (!plan || r.cells[1].textContent === plan));
    if (!r.hidden) n++;
  }
  $("team-count").textContent = n || !rows.length ? `${n.toLocaleString("en")} ${n === 1 ? "team" : "teams"}` : "No teams match.";
}
$("find").oninput = $("plan").onchange = draw;
draw(); // a browser going back keeps what was typed
