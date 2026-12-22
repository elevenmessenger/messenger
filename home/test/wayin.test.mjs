// 🤖 When the sign-up step "Make sure you can always get back in" is due
// (home/web/static/wayin.js).
//
//   node --test home/test/wayin.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { keyKeeper, owesWayIn, readTrip, tripRecord, TRIP_TTL_MS, wayInStep } from "../web/static/wayin.js";

const DEV = "device/AAAAAAAAAAAAAAAAAAAAAA", DEV2 = "device/BBBBBBBBBBBBBBBBBBBBBB";
const trip = { url: "https://space.example/#lchat_backup=n", name: "Northwind" };

test("a list only devices can open owes a second key; anything durable settles it", () => {
  assert.equal(owesWayIn({ [DEV]: "w" }), true);
  assert.equal(owesWayIn({ [DEV]: "w", [DEV2]: "w" }), true, "two devices are still only devices");
  assert.equal(owesWayIn({ [DEV]: "w", "phrase/v1": "w" }), false);
  assert.equal(owesWayIn({ [DEV]: "w", credA: "w" }), false);
  assert.equal(owesWayIn({ [DEV]: "w", credA: "w" }, []), true, "a removed passkey's leftover wrap opens nothing");
  assert.equal(owesWayIn({}), false, "no keys at all is a different problem");
});

test("the step is decided by the saved keys, not by having been shown", () => {
  const keys = { [DEV]: "w" };
  assert.equal(wayInStep({ trip, owed: true, saved: true, keys }), "ask");
  assert.equal(wayInStep({ trip: null, owed: true, saved: true, keys }), "ask", "the tab closed half-way: ask next time");
  assert.equal(wayInStep({ trip, owed: true, saved: true, keys: { ...keys, "phrase/v1": "w" } }), "leave");
  assert.equal(wayInStep({ trip: null, owed: true, saved: true, keys: { ...keys, "phrase/v1": "w" } }), "");
  assert.equal(wayInStep({ trip: null, owed: false, saved: true, keys }), "", "never on an ordinary visit");
  assert.equal(wayInStep({ trip: null, owed: true, saved: false, keys }), "", "nothing saved yet: home would refuse the phrase");
});

test("the trip back: https only, an hour at most, a clean name", () => {
  const now = 1_800_000_000_000;
  assert.deepEqual(readTrip(tripRecord(trip.url, " North\u0007wind ", now), now + 1000), trip);
  assert.equal(readTrip(tripRecord(trip.url, "", now), now + TRIP_TTL_MS), null);
  assert.equal(readTrip(tripRecord("javascript:alert(1)", "", now), now), null);
  assert.equal(readTrip(tripRecord("http://space.example/", "", now), now), null);
  assert.equal(readTrip(tripRecord("http://localhost:8080/", "", now), now).url, "http://localhost:8080/");
  assert.equal(readTrip(null, now), null);
  assert.equal(readTrip("{", now), null);
});

test("the first row names who keeps the key in this browser", () => {
  const k = (ua, maxTouchPoints = 0) => keyKeeper({ ua, maxTouchPoints, webauthn: true });
  const MAC = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) ";
  assert.equal(k(MAC + "Version/18.0 Safari/605.1.15"), "icloud");
  assert.equal(k(MAC + "Chrome/130.0.0.0 Safari/537.36"), "manager");
  assert.equal(k(MAC + "Chrome/130.0.0.0 Safari/537.36 Edg/130.0.0.0"), "manager");
  assert.equal(k("Mozilla/5.0 (Macintosh; Intel Mac OS X 10.15; rv:131.0) Gecko/20100101 Firefox/131.0"), "manager");
  assert.equal(k("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 CriOS/130.0 Mobile Safari/604.1"), "icloud");
  assert.equal(k(MAC + "Version/18.0 Safari/605.1.15", 5), "icloud");
  assert.equal(k("Mozilla/5.0 (Linux; Android 15) Chrome/130.0.0.0 Mobile Safari/537.36"), "manager");
  assert.equal(keyKeeper({ ua: "x", webauthn: false }), "");
});
