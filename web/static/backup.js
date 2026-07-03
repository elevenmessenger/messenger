// Passkey backup enrolment (the messenger side of the cross-origin handoff).
//
// Passkeys are bound to the HOME origin, so this instance can't run the WebAuthn
// ceremony itself — it navigates (same tab) to the home server's /enroll page,
// handing over the current session in the URL *fragment* (fragments never reach
// any server, same model as invite secrets). /enroll runs the ceremony as a
// plain top-level page — Safari blocks WebAuthn in a cross-origin-opened popup —
// then redirects back here with a one-time nonce we can verify. No secret ever
// returns; only the nonce marker.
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
const PENDING_KEY = "lchat_home_enrol_pending"; // nonce for the in-flight enrolment
const RETURN_MARK = "lchat_backup"; // return fragment key: #lchat_backup=<nonce>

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
  // If we've just returned from the home server's /enroll page, record the
  // backup (and scrub the marker) before deciding whether to nudge.
  checkEnrolReturn();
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
  title.textContent = "Save your chat securely";

  const body = document.createElement("div");
  body.className = "backup-banner-body";
  body.textContent =
    "Saving lets you get back to your chats later and on your other devices. It's protected by a passkey — nothing to remember.";

  const cta = document.createElement("button");
  cta.className = "backup-banner-cta";
  cta.textContent = "Save securely";
  cta.addEventListener("click", () => launchEnrol(session));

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

// launchEnrol hands off to the home server's /enroll page via a SAME-TAB
// navigation, with the session in the URL fragment (never sent to a server).
//
// Why same-tab and not a popup: Safari blocks WebAuthn in a window opened by a
// cross-origin page (the popup's create() aborts with NotAllowedError the
// instant it opens). A same-tab navigation makes /enroll a plain top-level page
// — the context where the ceremony works — and the home server redirects back
// here on success. A one-time nonce (stored locally, echoed in the return
// fragment) makes that return signal unforgeable: another site can't send you
// back with a fake success marker to suppress the backup reminder.
export function launchEnrol(session) {
  const home = window.__homeOrigin;
  if (!home) return;
  const native = isNativeWrapper();
  const nonce = randomNonce();
  localStorage.setItem(PENDING_KEY, nonce);
  const payload = {
    v: 1,
    nonce, // echoed back in the return fragment to prove the redirect is genuine
    ret: location.origin, // where /enroll sends the user back to (web only)
    native, // native wrapper: /enroll ends on a "done" screen, no redirect back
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
  const url = `${home}/enroll#${encoded}`; // payload rides in the #fragment — never sent to a server
  if (native) {
    // In the native wrapper (Mac app), the passkey ceremony can't run in the
    // WKWebView, and navigating the instance's own webview cross-origin trips the
    // app's join fallback. Open the system browser instead (the app routes
    // window.open there), where passkeys work. Snooze the nudge so it doesn't nag
    // while the user finishes in the browser. (Native auto-clear on return is a
    // follow-up — needs a deep-link handshake back into the app.)
    localStorage.setItem(SNOOZE_KEY, String(Date.now() + SNOOZE_MS));
    removeBanner();
    window.open(url, "_blank");
  } else {
    location.assign(url); // same-tab redirect: Safari blocks WebAuthn in a popup
  }
}

function isNativeWrapper() {
  return document.documentElement.classList.contains("native");
}

function randomNonce() {
  const b = new Uint8Array(16);
  crypto.getRandomValues(b);
  return bytesToB64url(b);
}

// parseReturnNonce pulls our nonce out of a return fragment like
// "#lchat_backup=<nonce>" (pure, so it's unit-testable). Returns "" if absent.
export function parseReturnNonce(hash) {
  const m = new RegExp("(?:^#|[#&])" + RETURN_MARK + "=([^&]+)").exec(hash || "");
  return m ? decodeURIComponent(m[1]) : "";
}

// checkEnrolReturn runs on load: if we've come back from /enroll with a nonce
// that matches the one we stored before leaving, record enrolment and scrub the
// marker from the URL. A mismatched/forged marker is ignored (but still scrubbed).
export function checkEnrolReturn() {
  const got = parseReturnNonce(location.hash);
  if (!got) return false;
  const pending = localStorage.getItem(PENDING_KEY);
  const ok = !!pending && got === pending;
  if (ok) {
    localStorage.setItem(ENROLLED_KEY, "1");
    localStorage.removeItem(PENDING_KEY);
  }
  // Drop the marker fragment either way (the return URL carries only our marker).
  try { history.replaceState(null, "", location.pathname + location.search); } catch {}
  return ok;
}
