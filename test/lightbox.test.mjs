// Collection-swipe decision logic for the lightbox (web/static/lightbox.js).
import assert from "node:assert/strict";
import { stepIndex, dragIntent } from "../web/static/lightbox.js";

let failures = 0;
function test(name, fn) {
  try { fn(); console.log("PASS  " + name); } catch (e) { console.log("FAIL  " + name + "  —  " + e.message); failures++; }
}

test("stepIndex clamps at both ends, no wrap", () => {
  assert.equal(stepIndex(0, -1, 5), 0);
  assert.equal(stepIndex(4, 1, 5), 4);
  assert.equal(stepIndex(2, 1, 5), 3);
});

test("a mostly-horizontal committed drag navigates against the drag direction", () => {
  assert.equal(dragIntent(-120, 10, -0.8, 0), "nav-next"); // dragged left → next
  assert.equal(dragIntent(120, -10, 0.8, 0), "nav-prev");
});

test("a fast horizontal flick navigates even at small distance", () => {
  assert.equal(dragIntent(-40, 5, -0.7, 0), "nav-next");
});

test("a mostly-vertical drag still dismisses; a small slow drag settles", () => {
  assert.equal(dragIntent(20, 200, 0, 0.9), "dismiss");
  assert.equal(dragIntent(10, 8, 0.01, 0.01), "settle");
});

process.exit(failures ? 1 : 0);
