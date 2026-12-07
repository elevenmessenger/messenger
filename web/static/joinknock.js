// 🤖 Open join links on the join page: ask (or, on an "anyone with the link"
// link, just join), then wait (docs/open-join-links.md). Split out of join.js
// along its section seam; join.js hands in the page's shared pieces as `host`
// (the card, its painters, branding and the sign-in-first state).
import { generateUserKeypair, sealForPub } from "/static/crypto.js";
import { joinLinkClosedMessage, knockPollDelay, knockStash, readKnockStash, KNOCK_STASH_KEY } from "/static/knock.js";
import { autoEnrolOnClaim } from "/static/prejoin.js";
import { launchEnrol } from "/static/backup.js";
import { homeOrigin } from "/static/homeorigin.js";

let h = null; // the join page's host pieces (see startKnock)

// How the current join link lets people in: "ask" (an admin decides),
// "auto" (anyone with the link, straight in) or "full" (an instant link whose
// paid seats are taken, so an admin decides after all). join.js reads it to
// word its welcome card and home's name step.
export let linkMode = "ask";

// ---- open join links: ask, then wait (docs/open-join-links.md) -----------
// A reusable link grants the right to ASK, never a key. The joiner makes their
// keypair here, seals their name and note to each admin, and waits; once an
// admin approves, the pending token they already hold becomes their device
// token and the space key reaches them like any new member's.

function loadKnockStash(L) {
  try {
    return readKnockStash(localStorage.getItem(KNOCK_STASH_KEY), L, Date.now());
  } catch {
    return null;
  }
}
function clearKnockStash() {
  try { localStorage.removeItem(KNOCK_STASH_KEY); } catch {}
}

export async function startKnock(L, fragB, host) {
  h = host;
  // The native add-chat webview hands a joined identity straight back to the
  // shell; a request that waits on an admin doesn't fit that yet (slice 3).
  if (window.__lchatEmbed) return h.showError("Open this link in a browser to ask to join.");
  // A request already in flight from this browser: resume the wait rather
  // than knock again with a fresh keypair.
  const pending = loadKnockStash(L);
  if (pending) {
    // The photo flag first: the waiting h.card shows it. (This also keeps the
    // resume path from touching the module's branding state before init()'s
    // synchronous start has let those declarations run.)
    await h.applyBranding({}, fragB);
    return waitForApproval(pending);
  }
  // Already a member here: nothing to ask.
  if (await h.liveSession()) return location.replace("/");
  let info;
  try {
    info = await (await fetch(`/api/join-link/${encodeURIComponent(L)}`)).json();
  } catch {
    return h.showError("Couldn't reach the server. Try again.");
  }
  if (!info.ok) return h.showError(joinLinkClosedMessage(info.reason));
  const spaceDesc = await h.applyBranding(info, fragB);
  const admins = info.admins || [];
  // "Anyone with the link" (instant) or ask first; a full per-seat space
  // turns an instant link into an asking one, and says so.
  linkMode = info.approval === "auto" ? "auto" : info.seats_full ? "full" : "ask";
  // Back from home's door with the name step answered (onboarding flow 2's
  // shared screen, with the note for the admins): ask straight away.
  if (h.prejoin.returned && h.returnProfile) {
    h.showLoader();
    const sent = await sendKnock(L, admins, h.returnProfile.name, h.returnProfile.note);
    if (sent.error) {
      // Let them see and fix it on the page's own form, name already in.
      return showKnockForm(L, admins, { name: h.returnProfile.name, note: h.returnProfile.note, error: sent.error });
    }
    return;
  }
  // Sign in first on home (its name step asks the name and note), where home
  // speaks that contract; otherwise — self-hosted, no home — this page's own
  // form asks instead (goSignInFirst falls back to the h.card).
  h.showWelcome("knock", () => showKnockForm(L, admins), spaceDesc);
}

// sendKnock seals the joiner's name and note to each admin in this browser,
// asks to join, and on success parks the request and shows the waiting h.card.
// Returns { error } with words for the person when it didn't go through.
async function sendKnock(L, admins, name, note) {
  let kp, blobs;
  try {
    kp = await generateUserKeypair();
    // Sealed per admin in this browser: the server stores blobs it can't open.
    const intro = { v: 1, name: name.slice(0, 32), note: (note || "").slice(0, 280) };
    blobs = await Promise.all(
      admins.map(async (a) => ({ admin_id: a.user_id, blob: await sealForPub(a.public_key, intro) })),
    );
  } catch {
    return { error: "Something went wrong preparing your request. Try again." };
  }
  let r, out;
  try {
    r = await fetch(`/api/join-link/${encodeURIComponent(L)}/knock`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ public_key: kp.publicKey, blobs }),
    });
    out = await r.json().catch(() => ({}));
  } catch {
    return { error: "Couldn't reach the server. Try again." };
  }
  if (r.status === 429) return { error: "Lots of requests right now. Try again in a little while." };
  if (r.status === 410) { h.showError(joinLinkClosedMessage("closed")); return {}; }
  if (!r.ok || !out.token) return { error: "Your request didn't go through. Try again." };
  const stash = { link: L, token: out.token, pub: kp.publicKey, priv: kp.privateKey, name, at: Date.now() };
  try { localStorage.setItem(KNOCK_STASH_KEY, knockStash({ ...stash, now: stash.at })); } catch {}
  // An instant link answered "approved" already: skip the waiting h.card.
  waitForApproval(stash, { instant: out.status === "approved" });
  return {};
}

function showKnockForm(L, admins, prefill = {}) {
  h.card.classList.remove("onboard", "status");
  h.card.innerHTML = "";
  h.card.appendChild(document.getElementById("knock-tpl").content.cloneNode(true));
  h.showCard();
  h.applyServerPhoto(h.card);
  const nameIn = h.card.querySelector("#knock-name");
  const noteIn = h.card.querySelector("#knock-note");
  const err = h.card.querySelector("#knock-error");
  const send = h.card.querySelector("#knock-send");
  if (linkMode === "auto") {
    // Nobody to write a note to: the form is just the name.
    h.card.querySelector("h1").textContent = `Join ${h.brandingName || document.title}`;
    h.card.querySelector("h1 + p").textContent = "Only members see your name. You can change it any time.";
    noteIn.previousElementSibling.remove();
    noteIn.remove();
    send.textContent = "Join";
  } else if (linkMode === "full") {
    h.card.querySelector("h1 + p").textContent = "The space is full right now, so an admin will let you in.";
  }
  if (prefill.name) nameIn.value = prefill.name;
  if (prefill.note) noteIn.value = prefill.note;
  const fail = (msg) => {
    err.textContent = msg;
    err.classList.remove("hidden");
    send.disabled = false;
  };
  if (prefill.error) fail(prefill.error);
  nameIn.focus();
  h.card.querySelector("#knock-form").onsubmit = async (e) => {
    e.preventDefault();
    const name = nameIn.value.trim();
    if (!name) return nameIn.focus();
    send.disabled = true;
    err.classList.add("hidden");
    const sent = await sendKnock(L, admins, name, noteIn.isConnected ? noteIn.value.trim() : "");
    if (sent.error) fail(sent.error);
  };
}

async function waitForApproval(stash, { instant = false } = {}) {
  h.card.classList.add("onboard");
  h.card.classList.remove("status");
  h.card.innerHTML = "";
  if (instant) {
    h.showLoader(); // already in: straight on to the space
  } else {
    h.card.appendChild(document.getElementById("waiting-tpl").content.cloneNode(true));
    h.applyServerPhoto(h.card);
    h.showCard();
  }
  const status = h.card.querySelector("#waiting-status") || { textContent: "" };
  const started = Date.now();
  let timer = 0;
  const check = async () => {
    clearTimeout(timer);
    let r, out;
    try {
      r = await fetch(`/api/join-request?token=${encodeURIComponent(stash.token)}`);
      out = await r.json().catch(() => ({}));
    } catch {
      status.textContent = "Can't reach the server. Still trying…";
      timer = setTimeout(check, knockPollDelay(Date.now() - started));
      return;
    }
    if (r.status === 404) {
      clearKnockStash();
      return h.showError("This request has expired. Open the link again to ask once more.");
    }
    if (out.status === "declined") {
      clearKnockStash();
      return h.showError("Your request wasn't approved.");
    }
    if (out.status === "approved") {
      clearKnockStash();
      document.removeEventListener("visibilitychange", onVisible);
      // The same token is now this member's device token, and the server
      // registered their public key at approval. They already told us their
      // name (home's name step, or this page's form), so it goes into the
      // session — published locked once the space key arrives — and Eleven's
      // welcome skips its name question (named: welcome.flow.js resumedIf).
      const session = { token: stash.token, name: stash.name || "", userPub: stash.pub, userPriv: stash.priv, userPqPriv: stash.pqPriv };
      localStorage.setItem(h.SESSION_KEY, JSON.stringify(session));
      try {
        localStorage.setItem("lchat_welcome_pending", JSON.stringify({ suggested: stash.name || "", named: !!stash.name }));
      } catch {}
      // Signed in on the way here (this same page load): save the space to
      // their account hands-free, exactly as a claimed invite does.
      if (autoEnrolOnClaim({
        signedUp: h.prejoin.signedUp, keyReady: h.prejoin.keyReady, fromHome: h.fromHome,
        homeOrigin: homeOrigin(), embed: !!window.__lchatEmbed,
      })) {
        return launchEnrol(session, { auto: true });
      }
      h.showLoader();
      await h.plugIn();
      location.href = "/";
      return;
    }
    status.textContent = "Waiting for an admin…";
    timer = setTimeout(check, knockPollDelay(Date.now() - started));
  };
  // Coming back to the tab checks at once rather than at the next tick.
  const onVisible = () => { if (document.visibilityState === "visible") check(); };
  document.addEventListener("visibilitychange", onVisible);
  check();
}

