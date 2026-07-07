// Joiner onboarding — Eleven welcomes a NEW member the moment they arrive:
// saving their access behind a passkey FIRST (so the round-trip back from the
// ceremony lands mid-conversation with steps still to do, not on "all done"),
// then name, profile photo, and an invitation to take the tour. Chat-first,
// like the admin setup conversation (docs/conversational-onboarding.md §4):
// claiming an invite lands straight in this conversation, no name form.
//
// Like setup.js this is a CLIENT-DRIVEN script in Eleven's voice — it must work
// with no AI and no sidecar (the sidecar's welcome DM stood down in its
// favour). The "welcome" app gives the conversation a home: a chat-only solo
// thread whose events are the encrypted transcript — Eleven's lines persist as
// real bubbles (welcome.say, via makeSay) and completed steps as action lines
// (welcome.step) — and the resume points across reloads and the passkey
// round-trip. It talks to the same host bridge as setup (setSetupBridge).
import { defineApp, setupBridge, cancelAnswer, awaitAnswer, appStateFor, emitAppEvent, spaceInfo } from "../apps.js";
import { onceStep, advance, ask, makeSay, sayEvents, sayBubble } from "./eleven.js";
import { startTour } from "./tutorial.js";

export const app = defineApp({
  name: "welcome",
  title: "Eleven",
  glyph: "🕚",
  avatar: "/static/icon-192.png", // Eleven wears the app icon, not a clock glyph
  // Presents as a conversation with Eleven (BOT in the sidebar, chat-only
  // surface) — the app machinery underneath is an implementation detail.
  senderKind: "bot",
  chatIntro: "This is the start of your chat with Eleven.",
  chatOnly: true,
  // System scope: never offered in the Apps menu — the host mounts it for a
  // freshly-joined member (maybeStartWelcome in shell.js), exactly once.
  scope: "system",
  initialState: () => ({ steps: {}, said: {} }),
  events: {
    "welcome.step": (s, e) => (e.step ? { ...s, steps: { ...s.steps, [e.step]: { done: true, value: e.value || "" } } } : s),
    ...sayEvents("welcome.say"),
  },
  chatMessage(e) {
    const line = sayBubble(e, "welcome.say");
    if (line) return line;
    if (e.type !== "welcome.step" || !e.label) return null;
    return { text: e.label, action: true };
  },
});

// ---- the conversation -------------------------------------------------------

const running = new Set();
const say = makeSay("welcome", "welcome.say");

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
  // A resumed run (reload, or the round-trip back from the passkey page): the
  // history is real bubbles now, so a brief re-greeting is all that's needed —
  // the steps then skip past whatever's already done. The passkey RETURN gets
  // its own richer ack in stepAccess, so it skips the generic line here.
  const resumed = env.done("access") || env.done("name") || !!bridge.myName();
  const passkeyReturn = bridge.enrolled() && !env.done("access");
  if (resumed && !passkeyReturn) say(env, "Welcome back — let's pick up where we left off.", null, { local: true });
  spaceInfo()
    .then((info) => {
      env.space = info || {};
    })
    .catch(() => {
      env.space = {};
    })
    .finally(() => stepAccess(env, !resumed));
}

// ---- steps --------------------------------------------------------------------

// The passkey ceremony comes FIRST: it's the one thing that protects everything
// after it, and the round-trip back from the passkey page re-enters the
// conversation with the friendlier steps (name, photo) still ahead.
function stepAccess(env, greet) {
  const bridge = setupBridge();
  const space = (env.space && env.space.name) || "this space";
  if (greet) {
    // Assume nothing: say what this place IS, who runs it, and what the
    // encryption means for them — in lock-and-key terms, not jargon.
    const admin = env.adminName || "";
    const invited = env.inviterName ? `${env.inviterName} invited you to ${space}` : `You've been invited to ${space}`;
    const runBy = admin ? `run by ${admin}` : `run by one of its members`;
    say(
      env,
      `Welcome! 👋 I'm Eleven, your guide here.\n\n` +
        `${invited} — a private, invite-only chat space. It isn't a big platform with accounts and feeds: it's a small server ${runBy}, just for the people in it.\n\n` +
        `Everything here — messages, photos, even names — is locked with keys only members hold, so nobody outside a chat can ever read it. Not the server, and not whoever runs it.`,
    );
  }
  if (bridge.enrolled() || env.done("access")) {
    if (!env.done("access")) {
      // Just back from the passkey ceremony: acknowledge it worked, then move
      // on — a separate bubble, so the ack lands before the next question.
      env.record("access", "Saved your access securely with a passkey", "passkey");
      say(env, "Great — welcome back. 🔒 Now that your access is secure, let's continue.");
    }
    return stepName(env);
  }
  const go = onceStep();
  // One bubble, chips attached — context and ask together, so the opening run
  // is two messages (intro + this), not three.
  say(env, "Before anything else, let's make sure you can't lose your way in. 🔑\n\n" +
      "Your access to this space lives in a key that exists only in this browser — there's no username or password, and nobody can reset it for you. If this browser's data is cleared, your access goes with it.\n\n" +
      "Shall we save it behind a passkey now? One tap — you'll be brought straight back and we'll carry on.", [
    {
      label: "Save my access (recommended)",
      stale: () => go.taken,
      run: () => {
        bridge.savePasskey(); // web: navigates away; the welcome resumes on return
        setTimeout(() => {
          if (!setupBridge().enrolled()) go(() => stepAccessWaiting(env));
        }, 1500);
      },
    },
    advance(
      go,
      "Not now",
      async () => {
        if (bridge.deferBackupReminders) bridge.deferBackupReminders();
        await env.record("access", "Skipped the access backup for now", "skipped");
        stepName(env, "No problem — I'll nudge you again in a day or so.");
      },
      "Skipped",
    ),
  ]);
}

// The stayed-in-place passkey path (the ceremony opened elsewhere).
function stepAccessWaiting(env) {
  const go = onceStep();
  say(env, "I'll wait here while you finish saving the passkey. When you're done, tap Continue.", [
    advance(go, "Continue", async () => {
      const label = setupBridge().enrolled()
        ? "Saved your access securely with a passkey"
        : "Saved your access with a passkey (in your browser)";
      await env.record("access", label, "passkey");
      stepName(env, "Perfect — that's saved. 🔒");
    }),
    advance(
      go,
      "It didn't work — skip for now",
      async () => {
        const bridge = setupBridge();
        if (bridge.deferBackupReminders) bridge.deferBackupReminders();
        await env.record("access", "Skipped the access backup for now", "skipped");
        stepName(env, "No problem — I'll nudge you again in a day or so.");
      },
      "Skipped",
    ),
  ]);
}

function stepName(env, ack) {
  if (env.done("name") || setupBridge().myName()) return stepPhoto(env);
  const go = onceStep();
  const chips = [];
  if (env.suggested) chips.push(advance(go, `I'm ${env.suggested}`, () => acceptName(env, env.suggested)));
  say(env, (ack ? ack + "\n\n" : "") + "First things first — what should folks here call you? Reply with your name.", chips.length ? chips : undefined, {
    hint: "Type your name",
    key: "q-name",
  });
  ask(env, go, (name) => {
    if (!name) return stepName(env);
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
  if (env.done("photo")) return stepFinish(env);
  say(
    env,
    (ack ? ack + "\n\n" : "") +
      "Want to add a profile photo? Only members of this space can see it — like everything else here, it's encrypted.",
    undefined,
    { key: "q-photo" },
  );
  askPhoto(env, "Send me a photo — tap the + next to the message box, or just drag a picture into the chat, and hit send. If you type a message with it, I'll keep that as the photo's description. Or skip for now.");
}

// The photo arrives through the chat, like sending any picture. Unlike the
// admin setup's SERVER photo (public branding), a profile photo stays inside
// the encryption: the host re-encrypts it under the instance key.
function askPhoto(env, prompt) {
  const go = onceStep();
  say(
    env,
    prompt,
    [
      advance(
        go,
        "Skip for now",
        () => {
          cancelAnswer(env.threadId);
          stepFinish(env, true);
        },
        "Skipped",
      ),
    ],
    { attachHint: "Optional: describe your photo" },
  );
  const arm = () =>
    awaitAnswer(env.threadId, (text, payload) => {
      const img = ((payload && payload.attachments) || []).find((a) => a && a.type && String(a.type).startsWith("image/"));
      if (!img) {
        say(env, "Send it as a picture — tap the + next to the message box or drag one in — or tap Skip.", null, { local: true });
        return arm();
      }
      go(async () => {
        // Any text sent with the photo becomes its description (alt text) —
        // encrypted like everything else here, unlike the admin setup's public
        // branding photo, so no consent warning is needed.
        const ok = await setupBridge().adoptProfilePhoto(env.threadId, img, (text || "").trim());
        if (ok === "nokey") {
          // The instance key hasn't reached us yet — the photo is fine, we just
          // can't encrypt it. Say so honestly and let them try again shortly.
          say(env, "One sec — I'm still finishing your secure setup. Try sending it again in a moment, or skip for now.", null, { local: true });
          return askPhoto(env, "Ready when you are — send that photo again, or skip it.");
        }
        if (!ok) {
          say(env, "Hmm, I couldn't use that one — try another?", null, { local: true });
          return askPhoto(env, "Of course! Send me another one whenever you're ready — and pop a message with it if you'd like a description. 📷");
        }
        stepPhotoPreview(env);
      });
    });
  arm();
}

// Show the adopted photo back and let them swap it until it's right — recorded
// (and moved past) only on an explicit keep, like the admin setup's preview.
// The preview is a client-only notice: the photo is an encrypted blob, so its
// decrypted object URL can't ride a persisted event.
async function stepPhotoPreview(env) {
  const go = onceStep();
  let url = null;
  try {
    url = await setupBridge().myAvatarURL();
  } catch {}
  say(
    env,
    "Here's how it looks. Happy with it, or want to try another?",
    [
      advance(
        go,
        "Keep this photo",
        async () => {
          await env.record("photo", "set your profile photo");
          stepFinish(env);
        },
        "Kept",
      ),
      advance(go, "Use a different photo", () => askPhoto(env, "Of course! Send me another one whenever you're ready — and pop a message with it if you'd like a description. 📷")),
    ],
    url ? { img: url, imgAlt: "Your profile photo", imgRound: true, local: true } : { local: true },
  );
}

async function stepFinish(env, skippedPhoto) {
  const bridge = setupBridge();
  if (bridge.markWelcomeDone) bridge.markWelcomeDone();
  const st = appStateFor(env.threadId, "welcome");
  const backedUp = bridge.enrolled() || !!(st && st.steps && st.steps.access && st.steps.access.value === "passkey");
  const space = (env.space && env.space.name) || "this space";
  say(
    env,
    (skippedPhoto ? "No problem — you can add one anytime from your profile.\n\n" : "") +
      `That's it — you're all set. 🎉 Enjoy ${space}!` +
      (backedUp ? "" : "\n\nAnd do come back to that access backup soon."),
    undefined,
    { key: "q-finish" },
  );
  const chips = [];
  if (env.openPendingThread && env.inviterName) {
    chips.push({ label: `Say hi to ${env.inviterName}`, run: env.openPendingThread });
  } else if (env.openPendingThread) {
    chips.push({ label: "Open your first chat", run: env.openPendingThread });
  }
  chips.push({ label: "Take the tour", run: () => startTour(env.respond, env.typing) });
  say(env, "Where would you like to start?", chips);
  running.delete(env.threadId);
}
