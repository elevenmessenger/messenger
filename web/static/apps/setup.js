// First-run setup — Eleven walks a fresh instance's admin through naming
// themselves and the space, contact email, server photo, member invites, and —
// most importantly — backing up their key. Chat-first: the whole thing is a
// conversation (chips + typed answers), not a console. See
// docs/conversational-onboarding.md.
//
// Like /tutorial, this is a CLIENT-DRIVEN script in Eleven's voice — it must
// work with no AI and no bot at all (a fresh instance has neither, and "enable
// AI?" will itself be a setup question). Unlike a mini-app it writes real
// instance settings, so it talks to a host bridge (setSetupBridge in shell.js)
// — the small "setup" app defined here exists only to give the conversation a
// home: a personal thread whose chat view is the surface, whose `setup.step`
// events make completed steps part of the encrypted transcript (the ✓ action
// lines you see after a reload), and whose Interface view is a progress card.
import { defineApp, setupBridge, awaitAnswer, cancelAnswer, appStateFor, emitAppEvent, spaceInfo, openAppThread } from "../apps.js";
import { startTour } from "./tutorial.js";

export const app = defineApp({
  name: "setup",
  title: "Eleven",
  glyph: "🕚",
  // The sidebar badges this thread BOT, not APP — it presents as a conversation
  // with Eleven, and the app machinery underneath is an implementation detail.
  senderKind: "bot",
  // Chat-only: the conversation IS the thread — no Interface view, no toggle.
  // (The old setup progress card was superseded by the Admin panel.)
  chatOnly: true,
  // System scope: never offered in the Apps menu — the host mounts it for the
  // admin on first run (maybeStartSetup in shell.js), and only for them.
  scope: "system",
  initialState: () => ({ steps: {} }),
  events: {
    // A completed step. `label` is the human line the chat view shows; `value`
    // (optional) remembers the answer, for steps that resume on it.
    "setup.step": (s, e) => (e.step ? { steps: { ...s.steps, [e.step]: { done: true, value: e.value || "" } } } : s),
  },
  // Completed steps project into the chat view as /me-style action lines, so the
  // transcript survives reloads even though the questions (local notices) don't.
  chatMessage(e) {
    if (e.type !== "setup.step" || !e.label) return null;
    return { text: e.label, action: true };
  },
});

// ---- the conversation -----------------------------------------------------

// One live run per thread (a reload starts a fresh one; onceStep guards within).
const running = new Set();

// startSetup(env): env = { threadId, respond } — respond appends one Eleven
// notice to the setup thread's feed. The host guarantees we're the admin and
// setup isn't complete before calling.
export function startSetup(env) {
  const bridge = setupBridge();
  if (!bridge || running.has(env.threadId)) return;
  running.add(env.threadId);
  env.sender = { name: "Eleven", kind: "bot" };
  env.done = (step) => {
    const st = appStateFor(env.threadId, "setup");
    return !!(st && st.steps && st.steps[step] && st.steps[step].done);
  };
  env.record = (step, label, value) => emitAppEvent(env.threadId, { type: "setup.step", step, label, value: value || "" });
  // A resumed run (reload, or the round-trip to the passkey page) gets a brief
  // re-greeting instead of the full hello; the steps then skip what's done.
  const resumed = !!bridge.myName();
  if (resumed) say(env, "Welcome back — let's pick up where we left off.");
  spaceInfo()
    .then((info) => {
      env.space = info || {};
    })
    .catch(() => {
      env.space = {};
    })
    .finally(() => stepName(env, !resumed));
}

// Replies play through a queue with a brief "Eleven is typing…" beat first —
// instant answers read as canned, a beat reads as conversation. The beat scales
// with the reply's length (capped) and the host provides the indicator hook.
function sleep(ms) {
  return new Promise((r) => setTimeout(r, ms));
}
let sayQueue = Promise.resolve();
let firstSay = true; // the opener greets faster — you just arrived, Eleven was expecting you
function say(env, text, actions, extra) {
  const opener = firstSay;
  firstSay = false;
  sayQueue = sayQueue.then(async () => {
    if (env.typing) {
      // A beat of "thinking" before the indicator, then typing scaled to the
      // reply's length, with a little jitter — quick enough not to drag, uneven
      // enough to read as natural rather than mechanical.
      await sleep(opener ? 150 : 300 + Math.random() * 250);
      env.typing(true);
      const ms = Math.min(2000, (opener ? 350 : 600) + text.length * 4);
      await sleep(ms * (0.85 + Math.random() * 0.3));
      env.typing(false);
    }
    env.respond({ sender: env.sender, text, actions, ...(extra || {}) });
  });
  return sayQueue;
}

// The same per-step tap guard as the tour: first advancing tap wins. `taken`
// is readable so a step's chips can render themselves spent once it resolves.
function onceStep() {
  const go = (fn) => {
    if (go.taken) return;
    go.taken = true;
    fn();
  };
  go.taken = false;
  return go;
}
// An advancing chip: consumes the step; `done` is its past-tense label once
// tapped ("Skipped"), and stale ties its liveness to the step guard.
const advance = (go, label, fn, done) => ({ label, done, stale: () => go.taken, run: () => go(fn) });

// Ask a typed question: the next composer message in this thread is the answer.
// Chips stay live alongside (Keep / Skip), and whichever wins cancels the other.
function ask(env, go, onText) {
  awaitAnswer(env.threadId, (text) => go(() => onText(text.trim())));
}

// ---- steps ------------------------------------------------------------------

function stepName(env, greet) {
  // A name already exists (set on a previous run) — don't re-ask.
  if (env.done("name") || setupBridge().myName()) return stepGroup(env);
  const go = onceStep();
  // Context first, then the request — two bubbles, so the scene-setting never
  // buries what's being asked.
  if (greet) {
    say(
      env,
      "Hi — I'm Eleven! 👋 This is your space now: everything in it is end-to-end encrypted, and you're its administrator.\n\n" +
        "Let's take two minutes to set things up.",
    );
  }
  say(env, "First — what should everyone here call you? Reply with your name.", undefined, { hint: "Type your name" });
  ask(env, go, async (name) => {
    if (!name) return stepName(env, false);
    name = name.slice(0, 32); // the same cap the profile rename applies
    await setupBridge().setMyName(name);
    await env.record("name", `noted: you're ${name}`, name);
    stepGroup(env, `Lovely to meet you, ${name}! 🤝`);
  });
}

// Each step is two bubbles: a (multi-line) CONTEXT message, then a single-line
// QUESTION. `ack` folds the previous step's acknowledgement into the context so
// steps hand over in one breath, not three bubbles.
function stepGroup(env, ack) {
  if (env.done("group")) return stepEmail(env);
  const go = onceStep();
  // Offer "keep the current name" only when an admin explicitly chose one (a
  // re-run) — a fresh instance's compiled-in default is not worth keeping.
  const current = env.space && env.space.nameSet ? env.space.name || "" : "";
  const chips = [];
  if (current) chips.push(advance(go, `Keep “${current}”`, () => stepEmail(env), "Kept"));
  say(
    env,
    (ack ? ack + "\n\n" : "") +
      "Next, this space needs a name. It's the one everyone sees — on the sign-in page, in invites, on the app icon.",
  );
  say(
    env,
    current ? `It's currently “${current}” — keep that, or reply with a new name.` : "What should we call it? Reply with a name.",
    chips.length ? chips : undefined,
    { hint: "Type a name for this space" },
  );
  ask(env, go, async (name) => {
    if (!name) return stepGroup(env);
    const result = await setupBridge().setGroupName(name);
    if (result !== "ok") {
      // Be honest about which failure this is — a rejected value re-asks, but a
      // save that broke for other reasons (auth, network) shouldn't blame the name.
      say(
        env,
        result === "invalid"
          ? "Hmm, that name didn't stick — it needs to be 1–60 characters. Try another?"
          : "Something went wrong saving that — it's not the name's fault. Give it another go in a moment.",
      );
      return stepGroup(env);
    }
    env.space.name = name;
    await env.record("group", `named this space “${name}”`, name);
    stepEmail(env);
  });
}

function stepEmail(env) {
  if (env.done("email")) return stepPhoto(env);
  say(env, "Your contact email is shared with members — useful if someone's locked out, or something needs a human. It's optional.");
  askEmail(env, "How can people here reach you outside the chat? Reply with an email address, or skip it.");
}

// One bubble per attempt: a rejected address re-asks in place, not the whole
// question again.
function askEmail(env, text) {
  const go = onceStep();
  say(env, text, [advance(go, "Skip for now", () => stepPhoto(env), "Skipped")], { hint: "Type a contact email" });
  ask(env, go, async (email) => {
    const result = await setupBridge().setContactEmail(email);
    if (result !== "ok") {
      return askEmail(
        env,
        result === "invalid"
          ? "That doesn't look like an email address — try again, or skip it."
          : "Something went wrong saving that — try again in a moment, or skip it.",
      );
    }
    await env.record("email", `noted a contact email`, email);
    stepPhoto(env);
  });
}

function stepPhoto(env) {
  if (env.done("photo")) return stepInvites(env);
  say(env, "Want to give this space a face? The photo shows on the welcome page and when people join — you can always change it later.");
  askPhoto(env, "Send me a photo — tap the + next to the message box and hit send. Type a message with it if you want to include alt text.");
}

// The photo arrives THROUGH THE CHAT, like sending any picture: the next
// message with an image attachment is the answer (it's an ordinary encrypted
// attachment; the host re-posts its bytes as the plaintext branding photo).
function askPhoto(env, prompt) {
  const go = onceStep();
  // Skipping must disarm the photo waiter, or the next thing typed (steps from
  // here on are chip-only) would still be treated as a photo attempt.
  say(
    env,
    prompt,
    [
      advance(
        go,
        "Skip for now",
        () => {
          cancelAnswer(env.threadId);
          stepInvites(env);
        },
        "Skipped",
      ),
    ],
    { hint: "Optional: type alt text for the photo" },
  );
  const arm = () =>
    awaitAnswer(env.threadId, (text, payload) => {
      const img = ((payload && payload.attachments) || []).find((a) => a && a.type && String(a.type).startsWith("image/"));
      if (!img) {
        say(env, "Send it as a picture — tap the + next to the message box — or tap Skip.");
        return arm();
      }
      // The adopt runs INSIDE the step guard: if Skip won the race, the sent
      // photo is never installed as branding behind the admin's back.
      go(async () => {
        // Any text sent along with the photo becomes its alt text (screen
        // readers, and anywhere the image can't render) — the preview step
        // shows it back verbatim before it's kept, because it's published as
        // PLAINTEXT branding, unlike the chat message it arrived in.
        env.photoAlt = (text || "").trim();
        const ok = await setupBridge().adoptServerPhoto(env.threadId, img, env.photoAlt);
        if (!ok) {
          say(env, "Hmm, I couldn't use that one — try another?");
          return askPhoto(env, "Send another photo when you're ready, or skip it.");
        }
        stepPhotoPreview(env);
      });
    });
  arm();
}

// Show the adopted photo back and let them swap it until it's right.
// Recorded (and moved past) only on an explicit keep. The alt text is echoed
// VERBATIM with a plain warning: it left the encrypted chat and is now public
// branding — the admin must see exactly what got published before keeping it.
function stepPhotoPreview(env) {
  const go = onceStep();
  say(
    env,
    "Here's how it looks." +
      (env.photoAlt
        ? `\n\nIts alt text is the message you sent — “${env.photoAlt}” — and like the photo itself it's PUBLIC: anyone with an invite link can see both.`
        : "") +
      "\n\nHappy with it, or want to try another?",
    [
      advance(
        go,
        "Keep this photo",
        async () => {
          await env.record("photo", "set the space photo", env.photoAlt || "");
          stepInvites(env);
        },
        "Kept",
      ),
      advance(go, "Use a different photo", () => askPhoto(env, "Send me another photo, then — with a message for its alt text, if you like.")),
    ],
    { img: "/api/server-avatar?t=" + Date.now(), imgAlt: env.photoAlt || "The space photo" },
  );
}

function stepInvites(env) {
  if (env.done("invites")) return stepKeys(env);
  const go = onceStep();
  say(
    env,
    "Who gets to bring people in? You can always invite people. The question is whether members can too, or whether new faces only arrive through you.",
    [
      advance(go, "Members can invite people", async () => {
        await setupBridge().setUserInvites(true);
        await env.record("invites", "decided members can invite people", "members");
        stepKeys(env);
      }),
      advance(go, "Only me", async () => {
        await setupBridge().setUserInvites(false);
        await env.record("invites", "decided only the admin invites people", "admin only");
        stepKeys(env);
      }),
    ],
  );
}

function stepKeys(env) {
  const bridge = setupBridge();
  if (bridge.enrolled()) {
    if (!env.done("keys")) {
      env.record("keys", "Saved your credentials securely with a passkey", "passkey");
      say(env, "Your key is safely backed up behind your passkey. ✅");
    }
    return stepFinish(env, true);
  }
  const go = onceStep();
  say(
    env,
    "Now the most important thing of all. 🔑\n\n" +
      "Everything here is locked with a key that exists only on your devices. There's no password reset and no support desk — not even whoever runs the server can read your messages or recover that key. That's not a flaw; it's the whole point.\n\n" +
      "But it means: right now, this browser holds the only key to your space. If it's lost — cleared, broken, stolen — your space is gone with it, and nobody can get it back.",
  );
  say(
    env,
    "Shall we save a copy behind a passkey now? One tap — you'll be brought straight back.",
    [
      {
        label: "Save a passkey (recommended)",
        stale: () => go.taken,
        run: () => {
          // On the web this navigates away and setup RESUMES here on return.
          // In the native app the ceremony opens in the system browser and this
          // page stays put — so if we're still here in a moment, offer the way
          // to continue once they're done over there.
          bridge.savePasskey();
          setTimeout(() => {
            if (!setupBridge().enrolled()) go(() => stepKeysWaiting(env));
          }, 1500);
        },
      },
      advance(go, "Not now", () => stepKeysConfirm(env), "Skipped"),
    ],
  );
}

// The stayed-in-place passkey path (native / system browser): wait for them to
// finish elsewhere, then continue on their say-so. When the ceremony happened in
// THIS browser we can verify; when it happened in another, we can't — take their
// word, and the sidebar reminder stays honest either way (it reads real state).
function stepKeysWaiting(env) {
  const go = onceStep();
  say(env, "I'll wait here while you finish saving the passkey. When you're done, tap Continue.", [
    advance(go, "Continue", async () => {
      const label = setupBridge().enrolled()
        ? "Saved your credentials securely with a passkey"
        : "Saved your credentials with a passkey (in your browser)";
      await env.record("keys", label, "passkey");
      stepFinish(env, true);
    }),
    advance(
      go,
      "It didn't work — skip for now",
      async () => {
        await env.record("keys", "Skipped the credentials backup for now", "skipped");
        stepFinish(env, false);
      },
      "Skipped",
    ),
  ]);
}

function stepKeysConfirm(env) {
  const go = onceStep();
  say(
    env,
    "I have to be straight with you: without a backup, one lost or cleared browser means this space and everything in it is gone — permanently, for everyone, and no one can help. I'll remind you again in a day or so.",
    [
      {
        label: "Go back and save it",
        stale: () => go.taken,
        run: () => {
          setupBridge().savePasskey();
          setTimeout(() => {
            if (!setupBridge().enrolled()) go(() => stepKeysWaiting(env));
          }, 1500);
        },
      },
      advance(
        go,
        "I understand the risk",
        async () => {
          await env.record("keys", "Skipped the credentials backup for now", "skipped");
          stepFinish(env, false);
        },
        "Understood",
      ),
    ],
  );
}

async function stepFinish(env, backedUp) {
  const bridge = setupBridge();
  // A skipped key backup hands the reminding over to the sidebar banner — on
  // the gentle escalating schedule, not immediately (Eleven just said its piece).
  if (!backedUp && bridge.deferBackupReminders) bridge.deferBackupReminders();
  await bridge.markSetupComplete();
  const name = (env.space && env.space.name) || "your space";
  say(
    env,
    `That's it — ${name} is ready! 🎉\n\n` +
      `Everything we just set up lives in your Admin panel — invite links, the space's name and photo, who can invite. Type \`/admin\` anywhere to open it; it's yours alone as this space's admin.` +
      (backedUp ? "" : `\n\nAnd do come back to that key backup soon.`),
  );
  say(env, "Where would you like to start?", [
    { label: "Open admin", run: () => openAppThread("admin") },
    { label: "Take the tour", run: () => startTour(env.respond) },
  ]);
  running.delete(env.threadId);
}
