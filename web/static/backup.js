// Passkey backup enrolment (the messenger side of the cross-origin contract).
//
// Passkeys are bound to the HOME origin, so this instance can't run the WebAuthn
// ceremony itself — it opens the home server's /enroll page as a user-initiated
// popup, handing over the current session in the URL *fragment* (fragments never
// reach any server, same model as invite secrets). The popup posts back only a
// boolean result; it never returns any secret. See enroll-contract.md.
//
// A small inline banner in the sidebar nudges un-backed-up users to enrol. It
// occupies layout space — never a floating toast (see CLAUDE.md).

// Relative specifier (not /static/) so this module resolves both in the browser
// — where it loads as /static/backup.js, making ./crypto.js == /static/crypto.js
// — and in Node unit tests that import it from web/static/.
import { bytesToB64url } from "./crypto.js";

// localStorage keys. localStorage is already per-origin, so "enrolled" naturally
// means "this instance is backed up" without us keying by origin ourselves.
const ENROLLED_KEY = "lchat_home_enrolled"; // "1" once the home server confirms
const SNOOZE_KEY = "lchat_backup_snooze"; // unix-ms timestamp the snooze expires at
const DISMISSED_KEY = "lchat_backup_dismissed"; // "1" = opted out for good

const SNOOZE_MS = 7 * 24 * 60 * 60 * 1000; // "remind me later" = ~7 days

// backupBannerState is the PURE visibility rule (no DOM, no storage), so it's
// unit-testable. Enrolment and a permanent dismissal hide it forever; a live
// snooze hides it until it expires; otherwise we nudge.
export function backupBannerState({ enrolled, dismissed, snoozedUntil, now }) {
  if (enrolled) return "hidden";
  if (dismissed) return "hidden";
  if (snoozedUntil && now < snoozedUntil) return "hidden";
  return "show";
}

// isEnrolled reads the local record set once the home server confirms a backup.
export function isEnrolled() {
  return localStorage.getItem(ENROLLED_KEY) === "1";
}

function isDismissed() {
  return localStorage.getItem(DISMISSED_KEY) === "1";
}

// Snooze expiry as unix-ms (0 when unset / unparseable → treated as not snoozed).
function snoozedUntil() {
  const n = parseInt(localStorage.getItem(SNOOZE_KEY) || "", 10);
  return Number.isFinite(n) ? n : 0;
}

// The group name rides along for the home server's confirmation UI. chat.js puts
// the (substituted) group name in the page title; fall back to the host.
function groupName() {
  const t = (document.title || "").trim();
  return t || location.host;
}

function bannerEl() {
  return document.getElementById("backup-banner");
}

function removeBanner() {
  const el = bannerEl();
  if (!el) return;
  el.textContent = "";
  el.classList.add("hidden");
}

// initBackupBanner renders the inline nudge into #backup-banner when the state
// rule says to show it. opts.now lets a caller pin "now" (defaults to real time).
export function initBackupBanner(session, opts = {}) {
  if (!session || !session.token) return; // nothing to back up
  const el = bannerEl();
  if (!el) return;
  const state = backupBannerState({
    enrolled: isEnrolled(),
    dismissed: isDismissed(),
    snoozedUntil: snoozedUntil(),
    now: opts.now ?? Date.now(),
  });
  if (state !== "show") return; // leaves it .hidden
  renderBanner(el, session);
}

function renderBanner(el, session) {
  el.textContent = "";

  const title = document.createElement("div");
  title.className = "backup-banner-title";
  title.textContent = "Back up your access";

  const body = document.createElement("div");
  body.className = "backup-banner-body";
  body.textContent =
    "Save a passkey so you don't lose your chats if you lose this device or browser.";

  const cta = document.createElement("button");
  cta.className = "backup-banner-cta";
  cta.textContent = "Back up with a passkey";
  cta.addEventListener("click", () => {
    launchEnrol(session).catch(() => {});
  });

  // Double-dismiss: the first click snoozes for a week and escalates the label to
  // spell out the consequence; a second click on the escalated control opts out
  // for good. This makes "I never want this" a deliberate, informed choice.
  const dismiss = document.createElement("button");
  dismiss.className = "backup-banner-dismiss linkish";
  dismiss.textContent = "Remind me later";
  let escalated = false;
  dismiss.addEventListener("click", () => {
    if (!escalated) {
      localStorage.setItem(SNOOZE_KEY, String(Date.now() + SNOOZE_MS));
      dismiss.textContent = "I understand — I can lose access to this chat";
      dismiss.classList.add("danger");
      escalated = true;
    } else {
      localStorage.setItem(DISMISSED_KEY, "1");
      removeBanner();
    }
  });

  el.append(title, body, cta, dismiss);
  el.classList.remove("hidden");
}

// launchEnrol opens the home server's /enroll popup with the session in the URL
// fragment and waits for the boolean result. Must be called from a user gesture
// (the CTA click) so the popup isn't blocked. Resolves true on a confirmed backup.
export function launchEnrol(session) {
  return new Promise((resolve) => {
    const home = window.__homeOrigin;
    if (!home) {
      resolve(false);
      return;
    }
    const payload = {
      v: 1,
      entry: {
        url: location.origin, // the instance being enrolled
        name: groupName(), // best-effort, for the confirmation UI
        credentials: {
          token: session.token,
          userPub: session.userPub,
          userPriv: session.userPriv,
          name: session.name,
        },
      },
    };
    const encoded = bytesToB64url(new TextEncoder().encode(JSON.stringify(payload)));
    // The payload rides in the #fragment — it never reaches the home server; the
    // popup reads its own location.hash. So there's no inbound secret to receive.
    const popup = window.open(`${home}/enroll#${encoded}`, "eleven-enroll");
    if (!popup) {
      resolve(false); // popup blocked
      return;
    }

    let done = false;
    const cleanup = () => {
      done = true;
      window.removeEventListener("message", onMessage);
      clearInterval(poll);
    };
    // Accept a result ONLY from the home origin, from the popup we opened, of the
    // agreed type — the home server posts back just { ok }, never any secret.
    const onMessage = (e) => {
      if (e.origin !== home || e.source !== popup) return;
      const data = e.data;
      if (!data || data.type !== "eleven-enroll-result") return;
      cleanup();
      if (data.ok) {
        localStorage.setItem(ENROLLED_KEY, "1");
        removeBanner();
        resolve(true);
      } else {
        resolve(false);
      }
    };
    window.addEventListener("message", onMessage);
    // If the user just closes the popup (no result posted), tear down so we don't
    // leak the listener or leave this promise pending forever.
    const poll = setInterval(() => {
      if (done) return;
      if (popup.closed) {
        cleanup();
        resolve(false);
      }
    }, 500);
  });
}
