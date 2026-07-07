// The flow engine + setup flow, driven end-to-end in Node with a fake io —
// the whole conversation (bubbles, chips, typed answers, photo, validation
// branches, the passkey probe) without a browser. This is the transcript-level
// proof that the flow-as-data refactor preserved setup.js's behaviour, and the
// fixture discipline the Swift interpreter will inherit.
import assert from "node:assert/strict";
import { test } from "node:test";
import { runFlow, renderText, evalCond } from "../web/static/apps/flow.js";
import SETUP_FLOW from "../web/static/apps/setup.flow.js";

const tick = () => new Promise((r) => setImmediate(r));

// A fake io that mirrors the real engine surface: say dedupes by key||text
// (like eleven.js) but always re-arms chips; verbs return scripted results.
function harness({ verbs = {}, done = {}, enrolled = false, myName = "" } = {}) {
  const h = {
    transcript: [], // { text, chips: [labels], extra }
    verbLog: [],
    records: [],
    said: new Set(),
    lastChips: null,
    pendingAsk: null,
    pendingDelays: [],
    doneSteps: { ...done },
    enrolled,
    myName,
  };
  h.env = {
    threadId: "T",
    respond: () => {},
    typing: null,
    sender: { name: "Eleven", kind: "bot" },
    bridge: { myName: () => h.myName, enrolled: () => h.enrolled },
    space: { name: "Old Name", nameSet: false },
    onEnd: () => (h.ended = true),
  };
  h.io = {
    say: (env, text, chips, extra) => {
      const key = (extra && extra.key) || text;
      if (!(extra && extra.local) && h.said.has(key)) {
        if (chips) h.lastChips = chips;
        return;
      }
      if (!(extra && extra.local)) h.said.add(key);
      h.transcript.push({ text, chips: (chips || []).map((c) => c.label), extra: extra || {} });
      if (chips) h.lastChips = chips;
    },
    ask: (threadId, cb) => (h.pendingAsk = cb),
    cancelAnswer: () => {
      h.cancelled = (h.cancelled || 0) + 1;
      h.pendingAsk = null;
    },
    verb: (name, args) => {
      h.verbLog.push([name, ...args]);
      const r = verbs[name];
      return typeof r === "function" ? r(...args) : r;
    },
    record: (step, label, value) => {
      h.records.push({ step, label, value });
      h.doneSteps[step] = true;
    },
    done: (step) => !!h.doneSteps[step],
    imgSource: (t) => `IMG(${t})`,
    delay: (ms, fn) => h.pendingDelays.push({ ms, fn }),
  };
  h.answer = async (text, payload) => {
    const cb = h.pendingAsk;
    h.pendingAsk = null;
    cb(text, payload);
    await tick();
    await tick();
  };
  h.tap = async (label) => {
    const chip = (h.lastChips || []).find((c) => c.label === label);
    assert.ok(chip, `chip "${label}" not offered (have: ${(h.lastChips || []).map((c) => c.label).join(", ")})`);
    chip.run();
    await tick();
    await tick();
  };
  h.lastText = () => h.transcript[h.transcript.length - 1].text;
  return h;
}

await test("setup flow is pure JSON — shippable to native interpreters", () => {
  assert.deepStrictEqual(JSON.parse(JSON.stringify(SETUP_FLOW)), SETUP_FLOW);
  assert.equal(SETUP_FLOW.schema, 1);
  // Every goto/skipTo/probe target names a real step.
  const ids = new Set(SETUP_FLOW.steps.map((s) => s.id));
  const targets = JSON.stringify(SETUP_FLOW).match(/"(?:goto|skipTo|step)":"([^"]+)"/g) || [];
  for (const t of targets) {
    const id = t.split(":")[1].replaceAll('"', "");
    assert.ok(ids.has(id), `dangling target ${id}`);
  }
});

await test("setup: the full first-run transcript, happy path with detours", async () => {
  const h = harness({
    verbs: {
      setGroupName: (name) => (name === "X" ? "invalid" : "ok"),
      setContactEmail: (e) => (e.includes("@") ? "ok" : "invalid"),
      adoptServerPhoto: () => true,
    },
  });
  runFlow(SETUP_FLOW, h.env, h.io);
  await tick();

  // Greeting + name question (fresh run: not resumed, no "Welcome back").
  assert.match(h.transcript[0].text, /^Hi — I'm Eleven! 👋/);
  assert.equal(h.transcript[1].extra.hint, "Type your name");
  assert.equal(h.transcript.some((t) => /Welcome back/.test(t.text)), false);

  // Name: 40 chars caps to 32 (the profile-rename cap).
  await h.answer("A".repeat(40));
  assert.deepEqual(h.verbLog[0], ["setMyName", "A".repeat(32)]);
  assert.equal(h.records[0].step, "name");

  // Group: ack folded into the context bubble; no Keep chip (nameSet=false).
  const group = h.transcript.find((t) => t.extra.key === "q-group");
  assert.match(group.text, /^Lovely to meet you, A{32}! 🤝\n\nNext, this space needs a name/);
  assert.equal(h.lastChips, null, "no Keep chip on a fresh instance");

  // Rejected name says the honest error and re-asks; accepted name records.
  await h.answer("X");
  assert.match(h.lastText(), /didn't stick — it needs to be 1–60/);
  await h.answer("Team Awesome");
  assert.equal(h.env.space.name, "Team Awesome");
  assert.deepEqual(h.records[1], { step: "group", label: "named this space “Team Awesome”", value: "Team Awesome" });

  // Email: invalid re-asks in place with the Skip chip still live.
  await h.answer("not-an-email");
  assert.match(h.lastText(), /doesn't look like an email address/);
  assert.ok(h.lastChips.find((c) => c.label === "Skip for now"));
  await h.answer("paul@example.com");
  assert.equal(h.records[2].label, "noted a contact email");

  // Photo: a text-only reply is rejected and the waiter re-arms.
  await h.answer("here you go", { attachments: [] });
  assert.match(h.lastText(), /Send it as a picture/);
  await h.answer("Our logo", { attachments: [{ type: "image/jpeg", id: "img1" }] });
  const adopt = h.verbLog.find((v) => v[0] === "adoptServerPhoto");
  assert.equal(adopt[2], "Our logo", "message text rides as alt text");

  // Preview: alt-text publicity warning verbatim, image bubble, Keep records.
  assert.match(h.lastText(), /“Our logo” — and like the photo itself it's PUBLIC/);
  assert.equal(h.transcript[h.transcript.length - 1].extra.img, "IMG($serverAvatar)");
  await h.tap("Keep this photo");
  assert.deepEqual(h.records[3], { step: "photo", label: "set the space photo", value: "Our logo" });

  // Invites → keys: the warning speaks, passkey chip launches the ceremony.
  await h.tap("Only me");
  assert.ok(h.verbLog.find((v) => v[0] === "setUserInvites" && v[1] === false));
  assert.ok(h.transcript.find((t) => /Now the most important thing of all/.test(t.text)));
  await h.tap("Save a passkey (recommended)");
  assert.ok(h.verbLog.find((v) => v[0] === "savePasskey"));

  // The probe fires with no enrolment → the stayed-in-place waiting step.
  assert.equal(h.pendingDelays[0].ms, 1500);
  h.pendingDelays[0].fn();
  await tick();
  assert.match(h.lastText(), /I'll wait here while you finish/);

  // They finish the ceremony elsewhere; Continue records the verified label.
  h.enrolled = true;
  await h.tap("Continue");
  assert.deepEqual(h.records.at(-1), { step: "keys", label: "Saved your credentials securely with a passkey", value: "passkey" });

  // Finish: complete marked, no reminder deferral (backed up), no nag line.
  assert.ok(h.verbLog.find((v) => v[0] === "markSetupComplete"));
  assert.equal(h.verbLog.some((v) => v[0] === "deferBackupReminders"), false);
  const fin = h.transcript.find((t) => /Team Awesome is ready! 🎉/.test(t.text));
  assert.equal(/come back to that key backup/.test(fin.text), false);
  await h.tap("Open admin");
  assert.ok(h.verbLog.find((v) => v[0] === "openAdmin"));
  assert.ok(h.ended, "flow signalled completion");
});

await test("setup: resumed run — skips, Keep chip, skip-everything path", async () => {
  const h = harness({ myName: "Paul", verbs: { setContactEmail: () => "ok" } });
  h.env.space = { name: "Old Name", nameSet: true };
  runFlow(SETUP_FLOW, h.env, h.io);
  await tick();

  // Resumed: brief local re-greeting, name step skipped entirely.
  assert.match(h.transcript[0].text, /^Welcome back/);
  assert.equal(h.transcript[0].extra.local, true);
  assert.equal(h.transcript.some((t) => /what should everyone here call you/.test(t.text)), false);

  // Group offers keeping the explicitly-set current name.
  assert.match(h.transcript.find((t) => t.extra.key === "q-group").text, /^Next, this space needs a name/);
  await h.tap("Keep “Old Name”");
  assert.equal(h.verbLog.some((v) => v[0] === "setGroupName"), false, "Keep never re-saves the name");

  await h.tap("Skip for now"); // email
  await h.tap("Skip for now"); // photo — must disarm the waiter
  assert.equal(h.cancelled, 1, "photo skip cancels the pending answer");
  await h.tap("Members can invite people");

  // Keys: decline twice through the plain-words confirm.
  await h.tap("Not now");
  assert.match(h.lastText(), /I have to be straight with you/);
  await h.tap("I understand the risk");
  assert.deepEqual(h.records.at(-1), { step: "keys", label: "Skipped the credentials backup for now", value: "skipped" });

  // Finish without a backup: reminders deferred, the nag line present.
  assert.ok(h.verbLog.find((v) => v[0] === "deferBackupReminders"));
  assert.ok(h.verbLog.find((v) => v[0] === "markSetupComplete"));
  assert.ok(h.transcript.find((t) => /come back to that key backup soon/.test(t.text)));
  assert.ok(h.transcript.find((t) => /Old Name is ready! 🎉/.test(t.text)));
});

await test("setup: already enrolled — keys short-circuits with the once-only ack", async () => {
  const h = harness({
    myName: "Paul",
    enrolled: true,
    done: { name: true, group: true, email: true, photo: true, invites: true },
  });
  runFlow(SETUP_FLOW, h.env, h.io);
  await tick();
  assert.deepEqual(h.records[0], { step: "keys", label: "Saved your credentials securely with a passkey", value: "passkey" });
  assert.ok(h.transcript.find((t) => /safely backed up behind your passkey. ✅/.test(t.text)));
  assert.equal(h.verbLog.some((v) => v[0] === "deferBackupReminders"), false);
  assert.ok(h.verbLog.find((v) => v[0] === "markSetupComplete"));

  // Second entry with keys done: no duplicate record, straight to finish.
  const h2 = harness({ myName: "Paul", enrolled: true, done: { name: true, group: true, email: true, photo: true, invites: true, keys: true } });
  runFlow(SETUP_FLOW, h2.env, h2.io);
  await tick();
  assert.equal(h2.records.length, 0);
  assert.equal(h2.transcript.some((t) => /safely backed up/.test(t.text)), false);
});

await test("engine: template + condition mini-language", () => {
  const env = { vars: { x: "hi" }, space: { name: "" }, __ack: "A" };
  assert.equal(renderText(env, "{vars.x} {space.name|fallback}"), "hi fallback");
  assert.equal(renderText(env, "{ack?}rest"), "A\n\nrest");
  assert.equal(renderText(env, "{ack?}rest"), "rest", "ack is consumed");
  assert.equal(renderText(env, ["a", { if: "vars.x", text: "-b" }, { if: "vars.missing", text: "-c" }]), "a-b");
  assert.equal(renderText(env, { if: "vars.missing", then: "T", else: "E" }), "E");
  assert.equal(evalCond(env, "!vars.missing"), true);
});
