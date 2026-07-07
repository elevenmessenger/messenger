// Tests for the saved-spaces list helpers (star + independent sort), run in Node.
// Same harness style as home/test/crypto.test.mjs.
//   node home/test/serverlist.test.mjs
import assert from "node:assert/strict";
import {
  partitionServers,
  toggleStar,
  moveInGroup,
  orderServers,
  filterServers,
  fuzzyMatch,
} from "../web/static/serverlist.js";

let failures = 0;
async function test(name, fn) {
  try {
    await fn();
    console.log("PASS  " + name);
  } catch (e) {
    console.log("FAIL  " + name + "  —  " + (e && e.message));
    failures++;
  }
}

const urls = (list) => list.map((s) => s.url);

await test("partitionServers splits starred from the rest, keeping array order", () => {
  const servers = [
    { url: "a", starred: true },
    { url: "b" },
    { url: "c", starred: true },
    { url: "d" },
  ];
  const { starred, others } = partitionServers(servers);
  assert.deepEqual(urls(starred), ["a", "c"]);
  assert.deepEqual(urls(others), ["b", "d"]);
});

await test("partitionServers tolerates null/empty", () => {
  assert.deepEqual(partitionServers(null), { starred: [], others: [] });
  assert.deepEqual(partitionServers([]), { starred: [], others: [] });
});

await test("toggleStar adds then removes the flag, and doesn't mutate the input", () => {
  const servers = [{ url: "a" }, { url: "b" }];
  const on = toggleStar(servers, "a");
  assert.equal(on.find((s) => s.url === "a").starred, true);
  assert.equal(servers[0].starred, undefined, "input array/entry must be untouched");

  const off = toggleStar(on, "a");
  assert.equal("starred" in off.find((s) => s.url === "a"), false, "unstarred entry carries no flag");
});

await test("starring sends the item to the END of the Starred list", () => {
  // x, y already starred; star 'b' → it lands after them (end of Starred).
  const servers = [
    { url: "x", starred: true },
    { url: "y", starred: true },
    { url: "a" },
    { url: "b" },
    { url: "c" },
  ];
  const { starred, others } = partitionServers(toggleStar(servers, "b"));
  assert.deepEqual(urls(starred), ["x", "y", "b"], "b appended to Starred");
  assert.deepEqual(urls(others), ["a", "c"], "others keep order minus b");
});

await test("unstarring sends the item to the TOP of the rest", () => {
  // x, y starred; unstar 'x' → it becomes the FIRST of the rest.
  const servers = [
    { url: "x", starred: true },
    { url: "y", starred: true },
    { url: "a" },
    { url: "b" },
  ];
  const { starred, others } = partitionServers(toggleStar(servers, "x"));
  assert.deepEqual(urls(starred), ["y"], "x left Starred");
  assert.deepEqual(urls(others), ["x", "a", "b"], "x is now the top of the rest");
});

await test("toggleStar leaves unknown urls unchanged", () => {
  const servers = [{ url: "a", name: "A" }];
  assert.deepEqual(toggleStar(servers, "zzz"), servers);
});

await test("moveInGroup reorders within a group and never disturbs the other", () => {
  // starred: [a, c]  others: [b, d]  (interleaved in the master array)
  const servers = [
    { url: "a", starred: true },
    { url: "b" },
    { url: "c", starred: true },
    { url: "d" },
  ];
  // Move starred 'c' up: it swaps with 'a' (its nearest starred neighbour),
  // jumping over the non-starred 'b'. Others keep their order.
  const moved = moveInGroup(servers, "c", -1);
  assert.deepEqual(urls(partitionServers(moved).starred), ["c", "a"]);
  assert.deepEqual(urls(partitionServers(moved).others), ["b", "d"], "other list unchanged");
});

await test("moveInGroup down within the 'others' group skips over starred entries", () => {
  const servers = [
    { url: "b" },
    { url: "a", starred: true },
    { url: "d" },
  ];
  const moved = moveInGroup(servers, "b", +1); // b swaps with d, over starred a
  assert.deepEqual(urls(partitionServers(moved).others), ["d", "b"]);
  assert.deepEqual(urls(partitionServers(moved).starred), ["a"]);
});

await test("moveInGroup at a group boundary is a no-op", () => {
  const servers = [{ url: "a", starred: true }, { url: "b" }];
  assert.deepEqual(moveInGroup(servers, "a", -1), servers, "top of its group can't move up");
  assert.deepEqual(moveInGroup(servers, "b", +1), servers, "bottom of its group can't move down");
});

await test("orderServers reorders to match the given full order, preserving entries", () => {
  const servers = [
    { url: "a", starred: true },
    { url: "b" },
    { url: "c", starred: true },
  ];
  // A drag result: starred list became [c, a], others [b].
  const next = orderServers(servers, ["c", "a", "b"]);
  assert.deepEqual(urls(next), ["c", "a", "b"]);
  assert.equal(next[0].starred, true, "entry objects (with starred) are preserved");
  assert.equal(servers[0].url, "a", "input is not mutated");
});

await test("orderServers ignores unknown urls and keeps unlisted entries at the end", () => {
  const servers = [{ url: "a" }, { url: "b" }, { url: "c" }];
  const next = orderServers(servers, ["c", "zzz"]); // 'zzz' unknown; a,b unlisted
  assert.deepEqual(urls(next), ["c", "a", "b"]);
});

await test("fuzzyMatch is a case-insensitive subsequence match", () => {
  assert.equal(fuzzyMatch("fam", "family space"), true);
  assert.equal(fuzzyMatch("fly", "family"), true, "f-l-y appear in order");
  assert.equal(fuzzyMatch("xyz", "family"), false);
  assert.equal(fuzzyMatch("", "anything"), true, "empty query matches");
});

await test("filterServers keeps fuzzy matches over name + host, order preserved", () => {
  const servers = [
    { url: "https://family.example.com", name: "Family", starred: true },
    { url: "https://work.example.com", name: "Work" },
    { url: "https://a4f.11ch.at" },
  ];
  assert.deepEqual(urls(filterServers(servers, "fam")), ["https://family.example.com"]);
  assert.deepEqual(urls(filterServers(servers, "11ch")), ["https://a4f.11ch.at"], "matches the host");
  assert.deepEqual(urls(filterServers(servers, "")), urls(servers), "empty query = everything");
  assert.deepEqual(filterServers(servers, "zzzz"), [], "no matches");
});

console.log(failures ? `\n${failures} FAILED` : "\nALL PASSED");
process.exit(failures ? 1 : 0);
