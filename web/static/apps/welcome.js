// Joiner onboarding — Eleven welcomes a NEW member the moment they arrive:
// saving their access behind a passkey FIRST (so the round-trip back from the
// ceremony lands mid-conversation with steps still to do, not on "all done"),
// then name, profile photo, and an invitation to take the tour. Chat-first,
// like the admin setup conversation (docs/conversational-onboarding.md §4):
// claiming an invite lands straight in this conversation, no name form.
//
// The conversation itself is DATA: welcome.flow.js, interpreted by the flow
// engine (flow.js — docs/conversation-scripts.md). This file is the app shell
// + the host binding: the bridge-verb table and the io wiring the engine to
// eleven.js's feel and shell.js's setup bridge. Like setup it must work with
// no AI and no sidecar (the sidecar's welcome DM stood down in its favour).
import { defineApp, setupBridge, awaitAnswer, cancelAnswer, appStateFor, emitAppEvent, spaceInfo, registerFloorCommand } from "../apps.js";
import { makeSay, makeLiveSay, sayEvents, sayBubble } from "./eleven.js";
import { runFlow } from "./flow.js";
import WELCOME_FLOW from "./welcome.flow.js";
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

// ---- the host binding -------------------------------------------------------

const running = new Set();
// Live envs by thread, so /skip can reach a running flow to abort it and
// un-mute the real Eleven (skipWelcome below).
const runningEnvs = new Map();
const say = makeSay("welcome", "welcome.say");

// skipWelcome bails out of onboarding: abort every running welcome flow (its
// engine guards on env.aborted, its say queue stops, its answer waiter is
// dropped), hand a live-mode thread back to the real Eleven (un-mute), and
// mark welcome done so a reload doesn't restart it. Returns whether a flow
// was actually running. Idempotent — a second /skip is a harmless no-op.
export function skipWelcome() {
  let stopped = false;
  for (const [threadId, env] of runningEnvs) {
    stopped = true;
    env.aborted = true;
    if (env.live) env.live.flowState(false); // the brain has the floor again
    cancelAnswer(threadId);
    running.delete(threadId);
  }
  runningEnvs.clear();
  const bridge = setupBridge();
  if (bridge && bridge.markWelcomeDone) bridge.markWelcomeDone();
  return stopped;
}

// /skip ends Eleven's onboarding conversation from anywhere and drops you into
// a normal chat with her. Client-answered (a private confirmation), like /help.
registerFloorCommand("/skip", {
  desc: "Skip Eleven's onboarding and chat normally",
  args: "",
  run: (_args, _threadId, reply) => {
    const stopped = skipWelcome();
    reply({
      text: stopped
        ? "Onboarding skipped — you're chatting with Eleven directly now. Ask her anything."
        : "Nothing to skip — you're already chatting with Eleven directly.",
    });
  },
});

const stepState = (threadId, step) => {
  const st = appStateFor(threadId, "welcome");
  return (st && st.steps && st.steps[step]) || null;
};

// The bridge-verb table: the CLOSED set of side effects the welcome flow may
// name (docs/conversation-scripts.md § interpreter contract).
function makeVerb(env) {
  return function verb(name, args) {
    const bridge = setupBridge();
    switch (name) {
      case "setMyName":
        // The same cap the profile rename applies — enforced here so the
        // suggested-name chip and the typed path can't diverge.
        return bridge.setMyName(String(args[0]).slice(0, 32));
      case "adoptProfilePhoto":
        return bridge.adoptProfilePhoto(env.threadId, args[0], args[1]);
      case "savePasskey":
        return bridge.savePasskey();
      case "deferBackupReminders":
        return bridge.deferBackupReminders && bridge.deferBackupReminders();
      case "markWelcomeDone":
        return bridge.markWelcomeDone && bridge.markWelcomeDone();
      case "openPendingThread":
        return env.openPendingThread && env.openPendingThread();
      case "startTour":
        return startTour(env.respond, env.typing);
      default:
        throw new Error(`welcome: unknown verb ${name}`);
    }
  };
}

// startWelcome(env): env = { threadId, respond, typing, suggested, inviterName,
// adminName, openPendingThread } — the host supplies the notice sink, the
// typing beat, the inviter's suggested name (from the invite fragment, never
// the server), who invited them (decrypted roster label, "" if unknown), and a
// callback opening the DM the invite created (null if none).
// One-Eleven mode: when env.live is supplied (the roster has a real agent
// Eleven), the flow runs INSIDE that agent's DM — scripted lines persist as
// ordinary "Eleven" chat messages, and env.live.flowState mutes the sidecar
// brain for the duration so the script and the model never talk over each
// other. Without env.live (no sidecar — a fresh instance), the app-thread
// fallback below is unchanged: onboarding never depends on a bot existing.
export function startWelcome(env) {
  const bridge = setupBridge();
  if (!bridge || running.has(env.threadId)) return;
  running.add(env.threadId);
  runningEnvs.set(env.threadId, env); // so /skip can reach + abort this run
  env.sender = { name: "Eleven", kind: "bot" };
  env.bridge = { myName: () => setupBridge().myName(), enrolled: () => setupBridge().enrolled() };
  env.hasPendingThread = !!env.openPendingThread;
  // Backed-up is real state, not run-local memory: enrolled now, or the access
  // step recorded a passkey in an earlier session.
  env.accessBackedUp = () => {
    const s = stepState(env.threadId, "access");
    return setupBridge().enrolled() || !!(s && s.value === "passkey");
  };
  env.onEnd = () => {
    running.delete(env.threadId);
    runningEnvs.delete(env.threadId);
    if (env.live) env.live.flowState(false); // un-mute the real Eleven
  };
  if (env.live) env.live.flowState(true); // the script has the floor
  const io = {
    say: env.live ? makeLiveSay(env.live) : say,
    ask: awaitAnswer,
    cancelAnswer,
    verb: makeVerb(env),
    record: (step, label, value) => emitAppEvent(env.threadId, { type: "welcome.step", step, label, value: value || "" }),
    done: (step) => {
      const s = stepState(env.threadId, step);
      return !!(s && s.done);
    },
    imgSource: (token) => (token === "$myAvatar" ? setupBridge().myAvatarURL().catch(() => null) : token),
    delay: (ms, fn) => setTimeout(fn, ms),
  };
  spaceInfo()
    .then((info) => {
      env.space = info || {};
    })
    .catch(() => {
      env.space = {};
    })
    .finally(() => runFlow(WELCOME_FLOW, env, io));
}
