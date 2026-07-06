// Joiner onboarding — Eleven welcomes a NEW member the moment they arrive:
// name, a profile photo, saving their profile behind a passkey, and an
// invitation to take the tour. Chat-first, like the admin setup conversation
// (docs/conversational-onboarding.md §4): claiming an invite lands straight in
// this conversation, no name form, no overlays.
//
// Like setup.js this is a CLIENT-DRIVEN script in Eleven's voice — it must work
// with no AI and no sidecar (the sidecar's welcome DM stood down in its
// favour). The tiny "welcome" app exists to give the conversation a home: a
// chat-only solo thread whose `welcome.step` events are the encrypted
// transcript and the resume points across reloads and the passkey round-trip.
// It talks to the same host bridge as setup (setSetupBridge in shell.js).
import { defineApp, setupBridge, awaitAnswer, cancelAnswer, appStateFor, emitAppEvent, spaceInfo } from "../apps.js";
import { startTour } from "./tutorial.js";

export const app = defineApp({
  name: "welcome",
  title: "Eleven",
  glyph: "🕚",
  // Presents as a conversation with Eleven (BOT in the sidebar, chat-only
  // surface) — the app machinery underneath is an implementation detail.
  senderKind: "bot",
  chatOnly: true,
  // System scope: never offered in the Apps menu — the host mounts it for a
  // freshly-joined member (maybeStartWelcome in shell.js), exactly once.
  scope: "system",
  initialState: () => ({ steps: {} }),
  events: {
    "welcome.step": (s, e) => (e.step ? { steps: { ...s.steps, [e.step]: { done: true, value: e.value || "" } } } : s),
  },
  chatMessage(e) {
    if (e.type !== "welcome.step" || !e.label) return null;
    return { text: e.label, action: true };
  },
});

// ---- the conversation -------------------------------------------------------

const running = new Set();

// startWelcome(env): env = { threadId, respond, typing, suggested, inviterName,
// openPendingThread } — the host supplies the notice sink, the typing beat, the
// inviter's suggested name (from the invite fragment, never the server), who
// invited them (decrypted roster label, "" if unknown), and a callback opening
// the DM the invite created (null if none).
export function startWelcome(env) {
  const bridge = setupBridge();
  if (!bridge || running.has(env.threadId)) return;
  running.add(env.threadId);
  env.sender = { name: "Eleven", kind: "bot" };
  env.done = (step) => {
    const st = appStateFor(env.threadId, "welcome");
    return !!(st && st.steps && st.steps[step] && st.steps[step].done);
  };
  env.record = (step, label, value) => emitAppEvent(env.threadId, { type: "welcome.step", step, label, value: value || "" });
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

// The same paced reply queue as setup: a thinking beat, a typing beat scaled to
// the reply (with jitter), first message quickest.
function sleep(ms) {
  return new Promise((r) => setTimeout(r, ms));
}
let sayQueue = Promise.resolve();
let firstSay = true;
function say(env, text, actions, extra) {
  const opener = firstSay;
  firstSay = false;
  sayQueue = sayQueue.then(async () => {
    if (env.typing) {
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

// `taken` is readable so a step's chips render themselves spent once it resolves.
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

function ask(env, go, onText) {
  awaitAnswer(env.threadId, (text) => go(() => onText(text.trim())));
}

// ---- steps --------------------------------------------------------------------

function stepName(env, greet) {
  if (env.done("name") || setupBridge().myName()) return stepPhoto(env);
  const go = onceStep();
  const space = (env.space && env.space.name) || "this space";
  if (greet) {
    // Assume nothing: say what this place IS, who runs it, and what the
    // encryption means for them — in lock-and-key terms, not jargon.
    const admin = (env.space && env.space.adminName) || "";
    const invited = env.inviterName ? `${env.inviterName} invited you to ${space}` : `You've been invited to ${space}`;
    const runBy = admin ? `run by ${admin}` : `run by one of its members`;
    say(
      env,
      `Welcome! 👋 I'm Eleven, your guide here.\n\n` +
        `${invited} — a private, invite-only chat space. It isn't a big platform with accounts and feeds: it's a small server ${runBy}, just for the people in it.\n\n` +
        `Everything here — messages, photos, even names — is locked with keys only members hold, so nobody outside a chat can ever read it. Not the server, and not whoever runs it.`,
    );
  }
  const chips = [];
  if (env.suggested) chips.push(advance(go, `I'm ${env.suggested}`, () => acceptName(env, env.suggested)));
  say(env, "First things first — what should everyone here call you? Reply with your name.", chips.length ? chips : undefined, { hint: "Type your name" });
  ask(env, go, (name) => {
    if (!name) return stepName(env, false);
    acceptName(env, name);
  });
}

async function acceptName(env, name) {
  name = name.slice(0, 32); // the same cap the profile rename applies
  await setupBridge().setMyName(name);
  await env.record("name", `noted: you're ${name}`, name);
  stepPhoto(env, `Lovely to meet you, ${name}! 🤝`);
}

function stepPhoto(env, ack) {
  if (env.done("photo")) return stepProfile(env);
  say(
    env,
    (ack ? ack + "\n\n" : "") +
      "Want to add a profile photo? Only members of this space can see it — like everything else here, it's encrypted.",
  );
  askPhoto(env, "Send me a photo — tap the + next to the message box and hit send. If you type a message with it, I\u2019ll keep that as the photo\u2019s description. Or skip for now.");
}

// The photo arrives through the chat, like sending any picture. Unlike the
// admin setup's SERVER photo (public branding), a profile photo stays inside
// the encryption: the host re-encrypts it under the instance key.
function askPhoto(env, prompt) {
  const go = onceStep();
  say(env, prompt, [
    advance(
      go,
      "Skip for now",
      () => {
        cancelAnswer(env.threadId);
        stepProfile(env);
      },
      "Skipped",
    ),
  ], { hint: "Optional: describe your photo" });
  const arm = () =>
    awaitAnswer(env.threadId, (text, payload) => {
      const img = ((payload && payload.attachments) || []).find((a) => a && a.type && String(a.type).startsWith("image/"));
      if (!img) {
        say(env, "Send it as a picture — tap the + next to the message box — or tap Skip.");
        return arm();
      }
      go(async () => {
        // Any text sent with the photo becomes its description (alt text) —
        // encrypted like everything else here, unlike the admin setup's public
        // branding photo, so no consent warning is needed.
        const ok = await setupBridge().adoptProfilePhoto(env.threadId, img, (text || "").trim());
        if (!ok) {
          say(env, "Hmm, I couldn't use that one — try another?");
          return askPhoto(env, "Send another photo when you're ready, or skip it.");
        }
        await env.record("photo", "set your profile photo");
        stepProfile(env);
      });
    });
  arm();
}

function stepProfile(env) {
  const bridge = setupBridge();
  if (bridge.enrolled()) {
    if (!env.done("profile")) env.record("profile", "Saved your profile securely with a passkey", "passkey");
    return stepFinish(env, true);
  }
  const go = onceStep();
  say(
    env,
    "One important thing before you dive in. 🔑\n\n" +
      "Your access to this space lives in a key that exists only in this browser — there's no username or password, and nobody can reset it for you. If this browser's data is cleared, your access goes with it.",
  );
  say(env, "Shall we save your profile behind a passkey now? One tap — you'll be brought straight back.", [
    {
      label: "Save my profile (recommended)",
      stale: () => go.taken,
      run: () => {
        bridge.savePasskey(); // web: navigates away; welcome resumes on return
        setTimeout(() => {
          if (!setupBridge().enrolled()) go(() => stepProfileWaiting(env));
        }, 1500);
      },
    },
    advance(
      go,
      "Not now",
      async () => {
        if (bridge.deferBackupReminders) bridge.deferBackupReminders();
        await env.record("profile", "Skipped the profile backup for now", "skipped");
        stepFinish(env, false);
      },
      "Skipped",
    ),
  ]);
}

// The stayed-in-place passkey path (the ceremony opened elsewhere).
function stepProfileWaiting(env) {
  const go = onceStep();
  say(env, "I'll wait here while you finish saving the passkey. When you're done, tap Continue.", [
    advance(go, "Continue", async () => {
      const label = setupBridge().enrolled()
        ? "Saved your profile securely with a passkey"
        : "Saved your profile with a passkey (in your browser)";
      await env.record("profile", label, "passkey");
      stepFinish(env, true);
    }),
    advance(
      go,
      "It didn't work — skip for now",
      async () => {
        const bridge = setupBridge();
        if (bridge.deferBackupReminders) bridge.deferBackupReminders();
        await env.record("profile", "Skipped the profile backup for now", "skipped");
        stepFinish(env, false);
      },
      "Skipped",
    ),
  ]);
}

async function stepFinish(env, backedUp) {
  const bridge = setupBridge();
  if (bridge.markWelcomeDone) bridge.markWelcomeDone();
  const space = (env.space && env.space.name) || "this space";
  say(
    env,
    `That's it — you're all set. 🎉 Enjoy ${space}!` + (backedUp ? "" : "\n\nAnd do come back to that profile backup soon."),
  );
  const chips = [];
  if (env.openPendingThread && env.inviterName) {
    chips.push({ label: `Say hi to ${env.inviterName}`, run: env.openPendingThread });
  } else if (env.openPendingThread) {
    chips.push({ label: "Open your first chat", run: env.openPendingThread });
  }
  chips.push({ label: "Take the tour", run: () => startTour(env.respond) });
  say(env, "Where would you like to start?", chips);
  running.delete(env.threadId);
}
