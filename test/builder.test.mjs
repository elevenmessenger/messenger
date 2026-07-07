// 🤖 The drafting-table app's fold contract: latest draft wins, hostile or
// malformed events fold to a no-op, builder.done clears the table.
import { app } from "../web/static/apps/builder.js";

let failures = 0;
function check(name, cond, detail) {
  if (cond) console.log("PASS ", name);
  else {
    failures++;
    console.error("FAIL ", name, detail ?? "");
  }
}

const draft = (over = {}) => ({
  type: "builder.draft",
  bot: "Dawn",
  glyph: "🌅",
  summary: "Your morning news digest · every 2h",
  spec: { every: "2h", sources: ["https://a.example/rss"] },
  sample: { text: "SAMPLE" },
  ...over,
});

let s = app.reduce(undefined, draft(), { id: 1, ts: 1 });
check("draft lands on the table", s.draft && s.draft.bot === "Dawn" && s.draft.sample.text === "SAMPLE");

s = app.reduce(s, draft({ bot: "Dusk", sample: null, sample_error: "fetch failed: 404" }), { id: 2, ts: 2 });
check("latest draft wins", s.draft.bot === "Dusk");
check("a failed test run carries its error", s.draft.sampleError.includes("404") && s.draft.sample === null);

const before = s;
s = app.reduce(s, { type: "builder.draft", bot: "", spec: null }, { id: 3, ts: 3 });
check("malformed draft is a no-op", s === before);
s = app.reduce(s, { type: "builder.draft", bot: 42, spec: {} }, { id: 4, ts: 4 });
check("non-string name is a no-op", s === before);

s = app.reduce(s, { type: "builder.done" }, { id: 5, ts: 5 });
check("done clears the table", s.draft === null);

// Long fields are bounded, not trusted.
s = app.reduce(s, draft({ bot: "x".repeat(500), summary: "y".repeat(5000) }), { id: 6, ts: 6 });
check("bounds hold", s.draft.bot.length === 60 && s.draft.summary.length === 400);

if (failures) {
  console.error(`\n${failures} failure(s)`);
  process.exit(1);
}
console.log("\nALL PASSED");
