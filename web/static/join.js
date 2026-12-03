// The join page (see docs/threads-and-dms.md). An invite link is /join/<label>#<T>
// (optionally #<T>~<name> for an add-device link). The fragment is never sent to
// the server. Joining sets up the user's keypair — generated fresh for a new
// person, or unwrapped from the link for an added device — registers the public
// key in the roster, claims a device token, and stores the session.
import {
  decrypt,
  decryptBytes,
  deriveBrandingKey,
  b64urlToBytes,
  generateUserKeypair,
  deriveInvite,
  bindMac,
  wrapThreadKey,
  bytesToB64url,
  sealForPub,
} from "/static/crypto.js";
import { parseInviteFragment } from "/static/invite.js";
import {
  parseJoinLinkFragment, joinLinkClosedMessage, knockPollDelay, knockStash, readKnockStash, KNOCK_STASH_KEY,
} from "/static/knock.js";
import { appSchemeFrom, appOfferFor, APP_DOWNLOADS } from "/static/ui.js";
import {
  PREJOIN_STASH_KEY, offerPrejoin, claimOnReturn, prejoinStash, readPrejoinReturn, homeSigninURL, autoEnrolOnClaim,
  homeSupportsSigninFirst, prejoinLostMessage, homeSupportsJoinProfile, readReturnProfile,
} from "/static/prejoin.js";
import { INVITER_HINT_KEY, inviterHintStash } from "/static/invitehint.js";
import { launchEnrol, shrinkToDataURI, setSpaceName, markSaveOwed } from "/static/backup.js";
import { homeOrigin, rememberHomeOrigin, validHomeOrigin } from "/static/homeorigin.js";
import { noteHomeReturn } from "/static/phrasenudge.js";
import { inAppBrowser, realBrowser } from "/static/inappbrowser.js";

const SESSION_KEY = "lchat_session";
const card = document.getElementById("card");
const loader = document.getElementById("app-loading");

// Which app scheme "Open in the app" fires — ui.js's appSchemeFrom (the
// dev-alt override rides localStorage.lchat_app_scheme; see that helper).
function appScheme() {
  try {
    return appSchemeFrom(localStorage.getItem("lchat_app_scheme") || "");
  } catch {
    return "elevenmessenger"; // no storage — the shipped app
  }
}

// The ONE loading state: the same full-screen loader the app uses. It covers
// the page until a card has real content, and again while a claim is in
// flight — the card and the loader are never shown together.
function showLoader() {
  if (loader) loader.classList.remove("hidden");
  card.classList.add("hidden");
}
function showCard() {
  if (loader) loader.classList.add("hidden");
  card.classList.remove("hidden");
}
const isStandalone =
  window.matchMedia("(display-mode: standalone)").matches || window.navigator.standalone === true;

// The pre-join sign-in round trip returns here as /join/<label>?su=<nonce>
// with NO fragment — the invite secret parked in this origin's localStorage
// before leaving (it never travels to the home origin). Verify the nonce,
// recover the fragment (restoring it to the URL so "Open in the app" still
// hands over a complete link), and scrub the marker.
// 🤖 A signed-in return also names the home it came from (home=<origin>):
// remembered for this space, so the save that follows — and every later
// "Sign in" — goes to the home this person actually uses ("Sign in
// somewhere else"), not blindly to the configured default.
// 🤖 The name step's answer (home's "How should <space> see you?") rides the
// return fragment as #jp=…: read it BEFORE the invite fragment is restored
// over it, and only behind the matched nonce.
let returnProfile = null;
const prejoin = (() => {
  let stored = "";
  try { stored = localStorage.getItem(PREJOIN_STASH_KEY) || ""; } catch {}
  const r = readPrejoinReturn({ search: location.search, storedJSON: stored, now: Date.now() });
  if (r.returned) {
    try { localStorage.removeItem(PREJOIN_STASH_KEY); } catch {}
    returnProfile = readReturnProfile(location.hash);
    try {
      if ((!location.hash || returnProfile) && r.frag) history.replaceState(null, "", location.pathname + "#" + r.frag);
    } catch {}
    if (r.home) rememberHomeOrigin(r.home);
    // 🤖 Back from home signed in with the key ready — the welcome's phrase
    // nudge offers itself (phrasenudge.js); home decides the rest.
    noteHomeReturn(localStorage, r.signedUp && r.keyReady);
  }
  // 🤖 A stash past its hour can never finish anything — drop it (the page
  // says what to do instead; see init).
  if (r.lost === "expired") { try { localStorage.removeItem(PREJOIN_STASH_KEY); } catch {} }
  return r;
})();
// fragName / fragB are `let`: a short link (docs/short-links.md) leaves them
// out of the fragment, and start() fills them from the sealed payload instead.
let { T, name: fragName, b: fragB } = parseInviteFragment(location.hash.slice(1) || prejoin.frag);

// ?src=home marks a link opened from the person's Eleven sign-in page (the
// create-a-space flow). Two jobs, neither of them access: it stands the
// signup-first lead card down (they signed in one tap ago — offerPrejoin), and
// it's remembered on this origin so the setup conversation's key step can say
// "add to your account" instead of pitching a sign-in from scratch.
const fromHome = new URLSearchParams(location.search).get("src") === "home";
if (fromHome) {
  try { localStorage.setItem("lchat_from_home", "1"); } catch { /* storage denied: the generic copy shows */ }
}

// Single-fire guard for the claim: whatever path calls it (button, double tap,
// Enter), only the first attempt proceeds; the rest are ignored.
let claimStarted = false;
function onceOnly(fn) {
  return (...a) => {
    if (claimStarted) return;
    claimStarted = true;
    return fn(...a);
  };
}

init();

function init() {
  // Already installed? The link in this URL is likely spent — go to the app,
  // which signs in via paste-to-join.
  if (isStandalone && !window.__lchatEmbed) return location.replace("/");
  // 🤖 An open join link (/ask#l=<L>) asks to join rather than claiming —
  // its own flow below, before the single-use invite's "missing secret" check.
  const open = parseJoinLinkFragment(location.hash.slice(1));
  if (!open && !T && prejoin.lost) return lostReturn();
  if (!open && !T) return showError("This link is missing its secret.", { signin: true });
  // 🤖 Opened inside Instagram/Facebook/TikTok's own browser: say so before
  // anything touches the invite (inappbrowser.js has the why). A join link
  // posted in a bio is the likeliest way in, so it gets the same warning.
  const go = open ? () => startKnock(open.L, open.b) : start;
  const iab = window.__lchatEmbed ? "" : inAppBrowser(navigator.userAgent);
  if (iab) return showInApp(iab, go);
  if (open) return go();
  if (prejoin.app && !window.__lchatEmbed) return showAppHandoff();
  start();
}

// 🤖 showAppHandoff: back from the home join card's "Use the Eleven app
// instead" (prejoin app=1). The invite's secret lives only on this page, so
// this is where it's handed over: copied (the click is the gesture the
// clipboard needs) on the way to the download — the app's first screen has a
// Paste button that picks it up — or straight into an installed app through
// its scheme. Joining here in the browser stays one tap away.
function showAppHandoff() {
  const offer = appOfferFor({
    ua: navigator.userAgent, platform: navigator.platform || "",
    touchPoints: navigator.maxTouchPoints || 0,
  });
  const download = offer ? APP_DOWNLOADS[offer.kind] : "";
  card.classList.remove("status");
  card.classList.add("onboard");
  card.innerHTML = "";
  card.appendChild(document.getElementById("handoff-tpl").content.cloneNode(true));
  card.querySelector("#handoff-sub").textContent = download
    ? "We'll copy your invite, then take you to the app. When it opens, tap Paste and you're in."
    : "Copy your invite, then paste it into the Eleven app when it opens.";
  const status = card.querySelector("#handoff-status");
  const getBtn = card.querySelector("#handoff-get");
  if (!download) getBtn.textContent = "Copy invite";
  getBtn.onclick = async () => {
    let copied = false;
    try { await navigator.clipboard.writeText(location.href); copied = true; } catch { /* say so below */ }
    if (!copied) {
      status.textContent = "Couldn't copy it here. Press and hold the address at the top, copy it, then open the app.";
      return;
    }
    status.textContent = download
      ? "Invite copied. When the app opens, tap Paste."
      : "Invite copied. Paste it into the Eleven app.";
    // Same tab, after a beat to read the line: a window.open after the
    // clipboard await is a popup the browser blocks (the gesture is spent).
    // On iPhone the TestFlight link hands off to its app anyway.
    if (download) setTimeout(() => location.assign(download), 900);
  };
  card.querySelector("#handoff-open").onclick = () => {
    location.href = appScheme() + "://add?url=" + encodeURIComponent(location.href);
  };
  card.querySelector("#handoff-web").onclick = () => { showLoader(); start(); };
  showCard();
  getBtn.focus();
}

// 🤖 lostReturn: back from the home sign-in, but this browser no longer
// holds the invite it parked (past its hour, or never here). Someone already
// in this space — a second tab finishing the same join, say — just goes to
// the chat; anyone else hears the fix (open the invite link again), not "this
// link is missing its secret", which blamed a link that was fine.
async function lostReturn() {
  const existing = window.__lchatEmbed ? null : await liveSession();
  if (existing) return location.replace("/");
  showError(prejoinLostMessage(prejoin.lost));
}

// showInApp asks someone in an app's built-in browser to open the link in
// their real one. "Continue here anyway" stays — a person who can't switch
// (or doesn't want to) can still join; we only make the risk plain.
function showInApp(appName, onHere = start) {
  const browser = realBrowser(navigator.userAgent);
  card.classList.remove("status");
  card.classList.add("onboard");
  card.innerHTML = "";
  card.appendChild(document.getElementById("inapp-tpl").content.cloneNode(true));
  card.querySelector("#inapp-title").textContent = `Open this in ${browser} to join`;
  card.querySelector("#inapp-sub").textContent =
    `${appName}'s built-in browser can't keep you signed in, so joining here could lose your place. ` +
    `Tap the ••• menu and choose to open it in ${browser}, or copy the link and paste it there.`;
  const status = card.querySelector("#inapp-status");
  card.querySelector("#inapp-copy").onclick = async () => {
    try {
      await navigator.clipboard.writeText(location.href);
      status.textContent = `Copied. Paste it into ${browser}'s address bar.`;
    } catch {
      status.textContent = "Couldn't copy it here. Press and hold the address at the top instead.";
    }
  };
  card.querySelector("#inapp-here").onclick = () => { showLoader(); onHere(); };
  showCard();
  card.querySelector("#inapp-copy").focus();
}

// The claim secret derived from T (proves knowledge of the invite secret when
// claiming/adopting). Set once in start(); read by finish()/adoptExisting().
let inviteClaimSecret = "";
// The key-transparency binding key derived from T (#573): the joiner MACs its
// published public key under it so the inviter (a T-holder) can verify the
// roster key wasn't substituted. Set in start(), read by finish().
let inviteBindKey = "";
// The inviter's display name from the sealed payload (#1436), stashed at claim
// time so the app labels them before the instance key arrives. Set in start().
let inviterFrom = "";

// Whether this instance has a branding photo. Fetched in start() and shown on
// the onboarding cards in place of the generic emoji. On a sealed instance
// (docs/no-plaintext.md) the photo is ciphertext: serverPhotoURL becomes a
// decrypted blob: URL when the link carries the branding key, else the photo
// (and the readable name/description) simply doesn't show — the link still
// claims fine. See docs/onboarding-and-home-server.md.
let serverHasAvatar = false;
let serverAvatarAlt = "";
let serverPhotoURL = "/api/server-avatar";
// The sealed branding name, when this link's fragment can open it — the lead
// card's h1 was server-baked with the generic fallback and needs the real name.
let brandingName = "";

async function start() {
  let id, wrapKey, info;
  try {
    const derived = await deriveInvite(T);
    id = derived.id;
    wrapKey = derived.wrapKey;
    inviteClaimSecret = derived.claimSecret;
    inviteBindKey = derived.bindKey;
    info = await (await fetch(`/api/key-invite/${encodeURIComponent(id)}`)).json();
  } catch {
    return showError("Couldn't reach the server. Try again.");
  }
  if (!info.ok) {
    // A dead link in an existing member's hands is just a stale bookmark —
    // they're already in, so go to the chat instead of an error card telling
    // them to ask for an invite they don't need. liveSession (not a raw
    // localStorage read) so a token from a reset instance still falls through
    // to the honest error. Embed keeps the error: the native add-chat webview
    // owns navigation, and its shell expects a join, not a redirect.
    const existing = window.__lchatEmbed ? null : await liveSession();
    if (existing) return location.replace("/");
    return showError("This invite has been used or is no longer valid. Ask for a new one.", { signin: true });
  }

  // The wrapped payload (when present) is opened up front: besides deciding
  // what continuing means, it carries the hints a short link leaves out of
  // its fragment — the suggested name and the branding key (shell.js
  // dmInvitePayload). A long link's fragment still wins; the payload only
  // fills a gap. Both are only ever as trustworthy as the inviter who sealed
  // them, exactly like the fragment.
  let payload = null;
  if (info.wrapped) {
    try {
      payload = await decrypt(wrapKey, info.wrapped);
    } catch {
      return showError("Couldn't unlock this link (wrong or corrupt secret).", { signin: true });
    }
  }
  if (payload && !fragName && typeof payload.name === "string") fragName = payload.name.trim().slice(0, 64);
  if (payload && !fragB && typeof payload.b === "string" && /^[a-z2-7]{8,32}$/.test(payload.b)) fragB = payload.b;

  // A cohort invite names the access level the joiner lands in (plaintext by
  // design, like the description — served to link-holders only).
  cohortName = typeof info.tier_name === "string" ? info.tier_name : "";
  const spaceDesc = await applyBranding(info, fragB);

  // Everything below only *decides* what continuing means for this link — the
  // claim itself waits for an explicit choice on the welcome card. Claiming on
  // page-load burned the one-time secret in whatever context rendered the link
  // first (a hidden webview, a second tab) — see docs/onboarding-and-home-server.md.
  if (payload && payload.priv) {
    // Add-device link: it carries this user's keypair (and name) — signing in
    // is the only possible action, but it still waits for the click.
    return showWelcome("device", () => {
      showStatus("Signing you in…");
      finish(id, fragName || "Me", payload.pub, payload.priv, "", payload.pqPriv);
    });
  }
  if (payload && payload.threadKey) {
    // The inviter's display name rides the sealed payload (#1436): remember it
    // so the app's first paint can label them before the instance key lands.
    inviterFrom = typeof payload.from === "string" ? payload.from.trim().slice(0, 64) : "";
    // User invite: it drops the joiner into a DM with the person who invited them.
    // In the native embed the shell owns identities (Keychain) — never adopt a
    // stray webview session; always run the fresh-person flow and hand back.
    const existing = window.__lchatEmbed ? null : await liveSession();
    if (existing && existing.token && existing.userPub && existing.userPriv) {
      // Already a member on this device → join that DM as your existing self.
      return showWelcome("adopt", () => {
        showStatus("Opening your chat…");
        adoptExisting(id, payload.threadKey, existing);
      });
    }
    // New person: chat-first — claim nameless and let Eleven's welcome
    // conversation ask the name in-chat (the inviter's suggestion rides along
    // in the pending marker). The native add-chat webview keeps the form: it
    // hands a NAMED identity straight back to the shell.
    if (window.__lchatEmbed) {
      return showWelcome(
        "join",
        () =>
          showForm(fragName, async (name) => {
            showStatus("Setting up…");
            const kp = await generateUserKeypair();
            const wrappedSelf = await wrapThreadKey(payload.threadKey, kp.publicKey);
            finish(id, name, kp.publicKey, kp.privateKey, wrappedSelf);
          }),
        spaceDesc,
      );
    }
    return showWelcome(
      "join",
      async () => {
        showStatus("Setting up…");
        const kp = await generateUserKeypair();
        const wrappedSelf = await wrapThreadKey(payload.threadKey, kp.publicKey);
        markWelcomePending(fragName);
        finish(id, joinedName(), kp.publicKey, kp.privateKey, wrappedSelf);
      },
      spaceDesc,
    );
  }

  // Setup invite (admin-granting): if already logged in, promote the existing
  // account. Otherwise, create a new admin account.
  if (info.grants_admin) {
    const existing = window.__lchatEmbed ? null : await liveSession();
    if (existing && existing.token && existing.userPub && existing.userPriv) {
      // Already a member: promote to admin on existing account.
      return showWelcome("adopt-admin", () => {
        showStatus("Promoting to admin…");
        adoptAdminExisting(id, existing);
      });
    }
    // New person becoming admin: check if this instance's setup is already complete.
    // If so, skip the "setup" flow label and just proceed normally — the app won't
    // trigger setup conversation if setup_complete is true.
    let setupNeeded = true;
    try {
      const me = await (await fetch("/api/me")).json();
      setupNeeded = !me.setup_complete;
    } catch {}
    const setupLabel = setupNeeded ? "setup" : "join";
    return showWelcome(setupLabel, async () => {
      showStatus("Setting up…");
      const kp = await generateUserKeypair();
      finish(id, "", kp.publicKey, kp.privateKey);
    });
  }

  // New person (or unknown payload shape): if already logged in, adopt this
  // invite as your existing self. Otherwise, start a new account.
  const existing = window.__lchatEmbed ? null : await liveSession();
  if (existing && existing.token && existing.userPub && existing.userPriv) {
    // Already a member: adopt this invite as your existing self (no wrapped key needed).
    return showWelcome("adopt", () => {
      showStatus("Opening your chat…");
      adoptInviteExisting(id, existing);
    });
  }
  // New person: same chat-first dance — the name is Eleven's first question,
  // not a form (native add-chat keeps its form).
  if (window.__lchatEmbed) {
    return showWelcome(
      "join",
      () =>
        showForm(fragName, async (name) => {
          showStatus("Setting up…");
          const kp = await generateUserKeypair();
          finish(id, name, kp.publicKey, kp.privateKey);
        }),
      spaceDesc,
    );
  }
  showWelcome(
    "join",
    async () => {
      showStatus("Setting up…");
      const kp = await generateUserKeypair();
      markWelcomePending(fragName);
      finish(id, joinedName(), kp.publicKey, kp.privateKey);
    },
    spaceDesc,
  );
}

// The space's look on the welcome card: the description (served on the link
// lookup to holders of a valid link only, never on the public read), the
// photo flag, and — on a sealed space whose link carries the branding key —
// the real name, description and photo, decrypted here. Shared by single-use
// invites and open join links. Returns the description to show.
async function applyBranding(info, fragB) {
  let spaceDesc = typeof info.description === "string" ? info.description : "";

  // Note whether this instance has a branding photo (a public flag), so the
  // onboarding cards below can show it instead of the placeholder emoji.
  let groupInfo = {};
  try {
    groupInfo = await (await fetch("/api/group")).json();
    serverHasAvatar = !!groupInfo.avatar;
    serverAvatarAlt = groupInfo.avatar_alt || "";
    // 🤖 Only an admin-chosen name counts (name_set): an unnamed space's
    // /api/group name is the compiled-in default, which must never become a
    // saved entry's name or the home join card's "Join <name>".
    if (!groupInfo.sealed && groupInfo.name_set && typeof groupInfo.name === "string") {
      brandingName = groupInfo.name;
    }
  } catch {}

  // Sealed branding: this link's fragment carries the branding key, so open
  // the blob and render the real name/description/photo in place of the
  // defaults. A link without the key (minted before sealing) still claims —
  // the card just stays generic. Decrypt failures are treated the same way.
  if (info.branding_blob && info.branding_salt && fragB) {
    try {
      const bKey = await deriveBrandingKey(fragB, info.branding_salt);
      const branding = await decrypt(bKey, info.branding_blob);
      if (branding.name) {
        brandingName = branding.name;
        document.title = branding.name;
        // The h1 was server-baked with the generic fallback (the server can't
        // read the sealed name); the standard join card never re-sets it, so
        // fill it here. The device/adopt/admin kinds overwrite it later.
        const h1 = document.querySelector("#welcome-title");
        if (h1) h1.textContent = `You're invited to ${branding.name}`;
      }
      if (branding.description) spaceDesc = branding.description;
      serverAvatarAlt = branding.avatar_alt || serverAvatarAlt;
      // Post-claim, the app bootstraps the branding key from here (it also
      // has the instance-key-sealed copy as a fallback). Stash it before the
      // photo work below: a failed photo decrypt must not cost the handoff.
      try { localStorage.setItem("lchat_branding_b", fragB); } catch {}
      if (serverHasAvatar && groupInfo.sealed) {
        try {
          const sealedBytes = await (await fetch("/api/server-avatar")).text();
          const photo = await decryptBytes(bKey, b64urlToBytes(sealedBytes));
          serverPhotoURL = URL.createObjectURL(new Blob([photo], { type: branding.avatar_mime || "image/jpeg" }));
        } catch {
          serverHasAvatar = false; // ciphertext isn't an image — show the placeholder
        }
      }
    } catch { /* stay generic */ }
  } else if (groupInfo.sealed && serverHasAvatar) {
    // Sealed photo but no key in this link: the ciphertext isn't an image.
    serverHasAvatar = false;
  }
  return spaceDesc;
}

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

async function startKnock(L, fragB) {
  // The native add-chat webview hands a joined identity straight back to the
  // shell; a request that waits on an admin doesn't fit that yet (slice 3).
  if (window.__lchatEmbed) return showError("Open this link in a browser to ask to join.");
  // A request already in flight from this browser: resume the wait rather
  // than knock again with a fresh keypair.
  const pending = loadKnockStash(L);
  if (pending) {
    // The photo flag first: the waiting card shows it. (This also keeps the
    // resume path from touching the module's branding state before init()'s
    // synchronous start has let those declarations run.)
    await applyBranding({}, fragB);
    return waitForApproval(pending);
  }
  // Already a member here: nothing to ask.
  if (await liveSession()) return location.replace("/");
  let info;
  try {
    info = await (await fetch(`/api/join-link/${encodeURIComponent(L)}`)).json();
  } catch {
    return showError("Couldn't reach the server. Try again.");
  }
  if (!info.ok) return showError(joinLinkClosedMessage(info.reason));
  const spaceDesc = await applyBranding(info, fragB);
  const admins = info.admins || [];
  // Back from home's door with the name step answered (onboarding flow 2's
  // shared screen, with the note for the admins): ask straight away.
  if (prejoin.returned && returnProfile) {
    showLoader();
    const sent = await sendKnock(L, admins, returnProfile.name, returnProfile.note);
    if (sent.error) {
      // Let them see and fix it on the page's own form, name already in.
      return showKnockForm(L, admins, { name: returnProfile.name, note: returnProfile.note, error: sent.error });
    }
    return;
  }
  // Sign in first on home (its name step asks the name and note), where home
  // speaks that contract; otherwise — self-hosted, no home — this page's own
  // form asks instead (goSignInFirst falls back to the card).
  showWelcome("knock", () => showKnockForm(L, admins), spaceDesc);
}

// sendKnock seals the joiner's name and note to each admin in this browser,
// asks to join, and on success parks the request and shows the waiting card.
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
  if (r.status === 410) { showError(joinLinkClosedMessage("closed")); return {}; }
  if (!r.ok || !out.token) return { error: "Your request didn't go through. Try again." };
  const stash = { link: L, token: out.token, pub: kp.publicKey, priv: kp.privateKey, name, at: Date.now() };
  try { localStorage.setItem(KNOCK_STASH_KEY, knockStash({ ...stash, now: stash.at })); } catch {}
  waitForApproval(stash);
  return {};
}

function showKnockForm(L, admins, prefill = {}) {
  card.classList.remove("onboard", "status");
  card.innerHTML = "";
  card.appendChild(document.getElementById("knock-tpl").content.cloneNode(true));
  showCard();
  applyServerPhoto(card);
  const nameIn = card.querySelector("#knock-name");
  const noteIn = card.querySelector("#knock-note");
  const err = card.querySelector("#knock-error");
  const send = card.querySelector("#knock-send");
  if (prefill.name) nameIn.value = prefill.name;
  if (prefill.note) noteIn.value = prefill.note;
  const fail = (msg) => {
    err.textContent = msg;
    err.classList.remove("hidden");
    send.disabled = false;
  };
  if (prefill.error) fail(prefill.error);
  nameIn.focus();
  card.querySelector("#knock-form").onsubmit = async (e) => {
    e.preventDefault();
    const name = nameIn.value.trim();
    if (!name) return nameIn.focus();
    send.disabled = true;
    err.classList.add("hidden");
    const sent = await sendKnock(L, admins, name, noteIn.value.trim());
    if (sent.error) fail(sent.error);
  };
}

async function waitForApproval(stash) {
  card.classList.add("onboard");
  card.classList.remove("status");
  card.innerHTML = "";
  card.appendChild(document.getElementById("waiting-tpl").content.cloneNode(true));
  applyServerPhoto(card);
  showCard();
  const status = card.querySelector("#waiting-status");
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
      return showError("This request has expired. Open the link again to ask once more.");
    }
    if (out.status === "declined") {
      clearKnockStash();
      return showError("Your request wasn't approved.");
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
      localStorage.setItem(SESSION_KEY, JSON.stringify(session));
      try {
        localStorage.setItem("lchat_welcome_pending", JSON.stringify({ suggested: stash.name || "", named: !!stash.name }));
      } catch {}
      // Signed in on the way here (this same page load): save the space to
      // their account hands-free, exactly as a claimed invite does.
      if (autoEnrolOnClaim({
        signedUp: prejoin.signedUp, keyReady: prejoin.keyReady, fromHome,
        homeOrigin: homeOrigin(), embed: !!window.__lchatEmbed,
      })) {
        return launchEnrol(session, { auto: true });
      }
      showLoader();
      await plugIn();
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

// The pending marker hands the joiner to Eleven's welcome conversation on the
// app's first load (shell.js maybeStartWelcome), carrying the inviter's
// suggested name. Local-only — the name suggestion never touches the server.
// A new invite pasted into an already-open join tab changes only the URL
// fragment — a same-document navigation, so nothing re-runs and the old
// card (or error) just sits there. Reload to process the new link.
addEventListener("hashchange", () => location.reload());

function markWelcomePending(suggested) {
  try {
    // named: the joiner already answered home's name step, so the session
    // carries their name and the welcome skips its question without
    // greeting them as if they were coming back (welcome.flow.js resumedIf).
    localStorage.setItem("lchat_welcome_pending", JSON.stringify({ suggested: suggested || "", named: !!joinedName() }));
  } catch {}
}

// The name the joiner gave on home's shared step, or "" (Eleven asks in chat).
function joinedName() {
  return (returnProfile && returnProfile.name) || "";
}

// The welcome card: the invite is inspected (a non-consuming GET) but nothing is
// claimed until a button is pressed. In the native add-chat flow (__lchatEmbed)
// the person already chose explicitly in the app, so continue straight on.
let cohortName = ""; // cohort invite: the level the joiner will be part of

// `spaceDesc` is the space's admin-set description (from the invite lookup).
function showWelcome(kind, onContinue, spaceDesc = "", opts = {}) {
  if (window.__lchatEmbed) return onContinue();
  // 🤖 Back from the home sign-in page — signed in, or having chosen
  // "Continue without signing in" there: the choice is made, so claim now and
  // go straight into the chat, where Eleven's welcome conversation takes over.
  // An app handoff (app=1) chose neither — "Join here in the browser
  // instead" starts the ordinary sign-in-first path over.
  const decided = prejoin.returned && !prejoin.app;
  if (claimOnReturn({ kind, returned: decided })) return onceOnly(onContinue)();
  // Sign-in first: a fresh joiner goes straight to the home sign-in page — no
  // card here in between (established identities and native contexts never
  // do). Joining without an account lives behind that page's "…" menu.
  if (!opts.skipPrejoin && offerPrejoin({
    kind,
    // The configured home, not a remembered alternative: it's the one this
    // page's CSP lets goSignInFirst probe (and a fresh joiner has no
    // remembered choice for this space anyway — its "…" menu offers one).
    homeOrigin: validHomeOrigin(window.__homeOrigin || ""),
    embed: !!window.__lchatEmbed,
    native: document.documentElement.classList.contains("native"),
    signedUp: decided,
    fromHome, // came straight from a signed-in home page — don't ask twice
  })) {
    return goSignInFirst(kind, onContinue, spaceDesc);
  }
  card.classList.add("onboard");
  card.classList.remove("status");
  card.innerHTML = "";
  showCard();
  const tpl = document.getElementById("welcome-tpl");
  card.appendChild(tpl.content.cloneNode(true));
  applyServerPhoto(card);
  if (spaceDesc) {
    const d = card.querySelector("#welcome-desc");
    d.textContent = spaceDesc.slice(0, 600);
    d.classList.remove("hidden");
  }
  if (cohortName && kind !== "device") {
    // The cohort line sits under the subtitle: arriving somewhere and being
    // told which circle you're joining is half the welcome.
    const c = document.createElement("p");
    c.className = "sub";
    c.textContent = `You'll be part of ${cohortName}.`.slice(0, 120);
    const sub = card.querySelector("#welcome-sub");
    if (sub) sub.after(c);
  }
  if (kind === "device") {
    // document.title carries the substituted group name.
    card.querySelector("#welcome-title").textContent = `Sign in to ${document.title} on this device`;
    card.querySelector("#welcome-sub").textContent = "This link signs this device in as you.";
    card.querySelector("#welcome-caveat").remove();
    card.querySelector("#welcome-web").textContent = "Sign in here in the browser";
  } else if (kind === "adopt") {
    const groupName = document.title.replace("You're invited to ", "");
    card.querySelector("#welcome-title").textContent = `You're already in ${groupName}`;
    card.querySelector("#welcome-sub").textContent =
      "Continue to open the new conversation on this device.";
    card.querySelector("#welcome-caveat").remove();
    card.querySelector("#welcome-web").textContent = "Continue";
  } else if (kind === "adopt-admin") {
    card.querySelector("#welcome-title").textContent = "Become admin";
    card.querySelector("#welcome-sub").textContent =
      "You're already a member on this device. Continue to accept the admin role.";
    card.querySelector("#welcome-caveat").remove();
    card.querySelector("#welcome-web").textContent = "Accept";
  } else if (kind === "knock") {
    card.querySelector("#welcome-title").textContent = `Ask to join ${brandingName || document.title}`;
    card.querySelector("#welcome-sub").textContent =
      "Private, end-to-end encrypted chat. Send a request and an admin will let you in.";
    card.querySelector("#welcome-web").textContent = "Ask to join";
    // The apps can't knock yet (docs/open-join-links.md § Slices): the
    // request happens here in the browser, so the app buttons would strand it.
    card.querySelector("#welcome-app").closest(".row").remove();
    card.querySelector("#welcome-store").closest(".row").remove();
  } else if (kind === "setup") {
    card.querySelector("#welcome-title").textContent = "Welcome to your new space";
    card.querySelector("#welcome-sub").textContent =
      "This one-time link makes you its administrator. Continue, and we'll set things up together.";
    card.querySelector("#welcome-caveat").remove();
    card.querySelector("#welcome-web").textContent = "Let's get started";
  }
  // "Open in the app" hands the full link — fragment included — to the installed
  // app via its scheme; the scheme URL never reaches any server. There's no way
  // to detect the app from here: if nothing claims the scheme this is a no-op
  // and the other buttons stand. Inside the Mac app's own webview it's noise.
  const appBtn = card.querySelector("#welcome-app");
  if (!appBtn) {
    // This kind already dropped the app buttons (knock).
  } else if (document.documentElement.classList.contains("native")) {
    appBtn.closest(".row").remove();
  } else {
    appBtn.onclick = () => {
      location.href = appScheme() + "://add?url=" + encodeURIComponent(location.href);
    };
  }
  // "Get the app" is per-instance config (LCHAT_APP_STORE_URL); hidden until set.
  const storeURL = tpl.dataset.storeUrl || "";
  const storeBtn = card.querySelector("#welcome-store");
  if (!storeBtn) {
    // Dropped above, with the app button.
  } else if (storeURL) storeBtn.onclick = () => window.open(storeURL, "_blank", "noopener");
  else storeBtn.closest(".row").remove();
  const webBtn = card.querySelector("#welcome-web");
  const go = onceOnly(onContinue);
  webBtn.onclick = () => {
    webBtn.disabled = true; // instant feedback — no dead-feeling first tap
    go();
  };
}

// 🤖 Sign in first: park the invite fragment (and a fresh nonce) on THIS
// origin, then hand the whole page to the home sign-in page — no card here in
// between. Home shows "Join <name>" with its one-door rule and returns to
// /join/<label>?su=<nonce> (signed in, or with &anon=1 from its "…" menu).
// location.replace, so Back from home can't land on this page and bounce
// straight back — the stash, not the history entry, carries the invite.
// The space's name and photo ride along display-only (never the secret,
// never the description).
async function goSignInFirst(kind, onContinue, spaceDesc) {
  showLoader();
  const home = validHomeOrigin(window.__homeOrigin || "");
  // Handing over with no card here is only safe if home speaks this
  // contract — an older (or unreachable) home would strand the joiner with no
  // way back and no way to join without an account. Probe it; anything but a
  // clear yes gets the classic welcome card.
  let features = null;
  try {
    const r = await fetch(home + "/api/features", { credentials: "omit", signal: AbortSignal.timeout(3000) });
    if (r.ok) features = await r.json();
  } catch { /* unreachable, slow, or blocked — the classic card */ }
  if (!homeSupportsSigninFirst(features)) return showWelcome(kind, onContinue, spaceDesc, { skipPrejoin: true });
  // 🤖 A fresh joiner names themselves on home's shared step (onboarding
  // flow 2), once — where home speaks that contract. A setup link's admin
  // is asked in the setup conversation instead.
  const askName = (kind === "join" || kind === "knock") && homeSupportsJoinProfile(features);
  // A join-link request NEEDS the name step (it's what the admins see); a
  // home that can't run it gets this page's own form instead.
  if (kind === "knock" && !askName) return showWelcome(kind, onContinue, spaceDesc, { skipPrejoin: true });
  const b = new Uint8Array(16);
  crypto.getRandomValues(b);
  const nonce = bytesToB64url(b);
  try {
    localStorage.setItem(PREJOIN_STASH_KEY, prejoinStash({ frag: location.hash.slice(1), nonce, now: Date.now() }));
  } catch {
    // No storage: the fragment can't survive the round trip — fall back to
    // the classic card rather than strand the secret.
    return showWelcome(kind, onContinue, spaceDesc, { skipPrejoin: true });
  }
  // A setup link's space has no name yet (the setup conversation names it).
  const name = kind === "setup" ? "" : brandingName; // chosen names only — see the /api/group read
  let icon = "";
  if (serverHasAvatar) {
    try {
      icon = (await shrinkToDataURI(await (await fetch(serverPhotoURL)).blob(), 96)) || "";
    } catch { /* no photo — home shows the name alone */ }
  }
  location.replace(homeSigninURL(home, location.origin, location.pathname, nonce, { name, icon, askName, askNote: kind === "knock" }));
}

async function finish(id, name, pub, priv, wrappedSelf = "", pqPriv = undefined) {
  let claim;
  try {
    claim = await (
      await fetch(`/api/key-invite/${encodeURIComponent(id)}/claim`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        // The screen name is never sent to the server — it's published encrypted
        // (POST /api/label) once the app loads and has the instance key.
        body: JSON.stringify({ wrapped: wrappedSelf, claim_secret: inviteClaimSecret }),
      })
    ).json();
  } catch {
    localStorage.removeItem("lchat_welcome_pending"); // the claim didn't take — drop the marker
    return showError("Couldn't reach the server. Try again.");
  }
  if (!claim.ok || !claim.token) {
    localStorage.removeItem("lchat_welcome_pending");
    return showError("This invite was just used. Ask for a new one.");
  }
  // Key transparency (#573): MAC our public key under the T-derived bind key so
  // the inviter can verify it's the key WE published. Computed OUTSIDE the
  // publish try — a bind-MAC hiccup must never skip the load-bearing pubkey
  // registration (that would leave a claimed-but-keyless broken join).
  let bindMacVal = "";
  try {
    if (inviteBindKey) bindMacVal = await bindMac(inviteBindKey, pub);
  } catch {}
  try {
    await fetch("/api/pubkey", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token: claim.token, public_key: pub, bind_mac: bindMacVal }),
    });
  } catch {}
  if (!window.__lchatEmbed) {
    localStorage.setItem(SESSION_KEY, JSON.stringify({ token: claim.token, name, userPub: pub, userPriv: priv, userPqPriv: pqPriv }));
    // Land straight in the DM this invite created (the app opens it on boot).
    if (claim.thread_id) localStorage.setItem("lchat_open_thread", claim.thread_id);
    // First-paint label for the inviter (#1436) — provisional until their real
    // label decrypts; shell.js applies and clears it.
    if (claim.thread_id && inviterFrom) {
      try {
        localStorage.setItem(INVITER_HINT_KEY, inviterHintStash({ thread: claim.thread_id, name: inviterFrom, now: Date.now() }));
      } catch {}
    }
  }
  if (window.__lchatEmbed) {
    // Native add-instance flow: hand the resolved identity back to the shell, which
    // moves the private key into the Keychain. Don't navigate — the shell tears the
    // one-shot join webview down once it has this.
    try {
      window.webkit.messageHandlers.lchat.postMessage({
        joined: { token: claim.token, name, userPub: pub, userPriv: priv, userPqPriv: pqPriv },
      });
    } catch {}
    return;
  }
  // Already signed in on the way here: save this brand-new session to the
  // account NOW, via the /enroll round trip. Two arrivals qualify — the
  // signup-first joiner (prejoin), and someone who created this space from
  // their Eleven page (?src=home). Either way the home-tab session from
  // minutes ago is still live, so enrolment completes hands-free
  // (payload.auto) and lands back at "/" with the standard nonce marker.
  //
  // Doing it HERE is what makes signing in a once-per-space act. The
  // from-home creator used to be asked again at the end of the setup
  // conversation (keys-home) — and, until it was answered, home's list held
  // only the address-only stub the create saved, with none of this space's
  // key. One automatic enrolment at claim time settles both: the key is in
  // the account before Eleven says hello, so the conversation's key step
  // sees bridge.enrolled and simply confirms it.
  //
  // If the session has gone stale, /enroll's own card stands (enroll.js
  // never runs a ceremony unprompted) — one honest ask, in one place.
  // 🤖 The signup-first joiner qualifies only with home's key=1 (the home tab
  // holds the key that opens their list); signed in without one — the key
  // step skipped — they go straight to the chat and Eleven asks later.
  if (autoEnrolOnClaim({
    signedUp: prejoin.signedUp, keyReady: prejoin.keyReady, fromHome,
    homeOrigin: homeOrigin(), embed: !!window.__lchatEmbed,
  })) {
    setSpaceName(brandingName); // the saved entry's name: chosen names only
    return launchEnrol({ token: claim.token, name, userPub: pub, userPriv: priv, userPqPriv: pqPriv }, { auto: true });
  }
  // 🤖 Signed in at home, but without the key that makes the silent save
  // possible: the space isn't in their account, and they just signed in —
  // so Eleven and the banner say so plainly ("isn't saved yet" + Retry)
  // instead of pitching a sign-in they've already done.
  if (prejoin.signedUp && !window.__lchatEmbed) markSaveOwed();
  await plugIn();
  location.href = "/"; // drop the fragment from the URL bar
}

// adoptExisting joins the invite's pending DM as the member already signed in on
// this device (rather than creating a new person). We wrap the DM key to our
// existing public key and let the server swap us in for the placeholder.
async function adoptExisting(id, threadKeyB64, existing) {
  try {
    const wrapped = await wrapThreadKey(threadKeyB64, existing.userPub);
    const r = await (
      await fetch(`/api/key-invite/${encodeURIComponent(id)}/adopt`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token: existing.token, wrapped, claim_secret: inviteClaimSecret }),
      })
    ).json();
    if (!r.ok) {
      return showError("This invite has been used or is no longer valid. Ask for a new one.");
    }
    if (r.thread_id) localStorage.setItem("lchat_open_thread", r.thread_id);
    await plugIn();
    location.href = "/";
  } catch {
    showError("Couldn't reach the server. Try again.");
  }
}

// adoptAdminExisting claims an admin-granting invite on an existing account,
// promoting the existing member to admin without creating a new user account.
async function adoptAdminExisting(id, existing) {
  try {
    const r = await (
      await fetch(`/api/key-invite/${encodeURIComponent(id)}/adopt`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token: existing.token, wrapped: "", claim_secret: inviteClaimSecret }),
      })
    ).json();
    if (!r.ok) {
      return showError("This invite has been used or is no longer valid. Ask for a new one.");
    }
    // Token stays the same (existing session is preserved). Just redirect back to app.
    await plugIn();
    location.href = "/";
  } catch {
    showError("Couldn't reach the server. Try again.");
  }
}

// adoptInviteExisting claims a generic invite (no wrapped payload) on an existing
// account, letting them adopt it as their existing self without creating a new user.
async function adoptInviteExisting(id, existing) {
  try {
    const r = await (
      await fetch(`/api/key-invite/${encodeURIComponent(id)}/adopt`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token: existing.token, wrapped: "", claim_secret: inviteClaimSecret }),
      })
    ).json();
    if (!r.ok) {
      return showError("This invite has been used or is no longer valid. Ask for a new one.");
    }
    if (r.thread_id) localStorage.setItem("lchat_open_thread", r.thread_id);
    await plugIn();
    location.href = "/";
  } catch {
    showError("Couldn't reach the server. Try again.");
  }
}

// liveSession: loadSession, but verified against the server. A stored session
// can outlive its account — an instance reset (or this device's removal)
// leaves a token the server no longer knows, and trusting it routes a fresh
// invite down the "you're already in" adopt path, which then dies with a
// misleading "invite no longer valid". Drop the dead session and fall through
// to the fresh-person flow ONLY on a definitive 403 — a network failure keeps
// the session (dropping keys because wifi blipped would be catastrophic for a
// real member), and the adopt path then fails loudly as before.
async function liveSession() {
  const existing = loadSession();
  if (!existing || !existing.token || !existing.userPub || !existing.userPriv) return null;
  try {
    const r = await fetch(`/api/me?token=${encodeURIComponent(existing.token)}`);
    if (r.status === 403) {
      localStorage.removeItem(SESSION_KEY);
      return null;
    }
  } catch {}
  return existing;
}

function loadSession() {
  try {
    return JSON.parse(localStorage.getItem(SESSION_KEY) || "null");
  } catch {
    return null;
  }
}

// ---- views --------------------------------------------------------------

// Reveal the instance branding photo on a freshly-rendered onboarding card (and
// hide the placeholder emoji) when one is set. The <img> src is our own
// same-origin endpoint — never fragment or user input.
function applyServerPhoto(root) {
  if (!serverHasAvatar) return;
  const img = root.querySelector(".onboard-photo");
  if (!img) return;
  img.src = serverPhotoURL; // same-origin endpoint, or a decrypted blob: URL when sealed
  img.alt = serverAvatarAlt; // the admin's alt text travels with the photo
  img.classList.remove("hidden");
  const emoji = root.querySelector(".onboard-icon");
  if (emoji) emoji.classList.add("hidden");
}

function showForm(defaultName, onSubmit) {
  card.classList.remove("onboard", "status");
  card.innerHTML = "";
  card.appendChild(document.getElementById("form-tpl").content.cloneNode(true));
  showCard();
  applyServerPhoto(card);
  const input = card.querySelector("#name");
  if (defaultName) input.value = defaultName;
  input.focus();
  input.select();
  card.querySelector("#join-form").onsubmit = (e) => {
    e.preventDefault();
    const name = input.value.trim();
    if (name) onSubmit(name);
  };
}

// In-flight states ("Setting up…", "Signing you in…") all render as the one
// full-screen loader — the message argument is accepted for call-site clarity
// but the loader speaks for itself.
function showStatus(_msg) {
  showLoader();
}

// The beat between "claimed" and the app: flash "Plugging in…" under the
// spinner, fade it out, then navigate — the amp knob fades in on the far side.
async function plugIn() {
  if (!loader) return;
  const msg = document.createElement("div");
  msg.className = "plugging-in";
  msg.textContent = "Plugging in…";
  loader.appendChild(msg);
  requestAnimationFrame(() => msg.classList.add("show"));
  await new Promise((r) => setTimeout(r, 1000));
  msg.classList.remove("show");
  await new Promise((r) => setTimeout(r, 300));
}

function showError(msg, opts = {}) {
  card.classList.remove("onboard", "status");
  card.innerHTML = "";
  card.appendChild(document.getElementById("error-tpl").content.cloneNode(true));
  card.querySelector("#error-msg").textContent = msg;
  // A dead invite can be a returning member's stale bookmark on a device whose
  // session is gone — they don't need a new invite, they need the sign-in door
  // (their account restores their spaces from home). Opt-in per call site so
  // unrelated errors ("couldn't reach the server") don't grow a misleading CTA.
  // The startsWith guard also covers a dev page served without substitution.
  const home = homeOrigin();
  if (opts.signin && !window.__lchatEmbed && home.startsWith("http")) {
    const btn = card.querySelector("#error-signin");
    btn.classList.remove("hidden");
    btn.onclick = () => { location.href = home; };
  }
  showCard();
}

