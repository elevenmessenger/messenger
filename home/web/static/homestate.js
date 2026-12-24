// 🤖 homestate.js — the home page's shared mutable state (docs/home-modules.md,
// slice 1). The home.js twin of web/static/shellstate.js: an ES module import
// can READ a live binding but never assign it, so the bindings that more than
// one part of the home page writes live here, each with one assignment-only
// setter. Property writes (vault.keys = …, state.token = …) need no setter.
//
// State only, never behaviour. Two deliberate exceptions, both because the
// load-time initialisers below need them: joinStores() (which storages hold a
// pending join) and the URL/storage parsing that seeds the link flags. That
// parsing runs at import time and rewrites the address bar (history.
// replaceState), exactly as it did at the top of home.js; home.js imports this
// module last so the order relative to every other module is unchanged.
//
// 🤖 It also holds the door table (DOORS, OIDC_WEB): constant boot config,
// here because the doors in home.js and Sign-in options (homemethods.js,
// homecombine.js) both read it.
//
// Moved verbatim from home.js; only `export` and the setters are new.

import { BANDS } from "/static/fx.js";
import {
  parseJoinContext, validJoinReturn, stashJoinReturn, JOIN_RETURN_KEY, peekJoinReturn,
  JOIN_EMAIL_KEY, joinEmailMatches, emailFromLinkHash, parseClaimLink,
} from "/static/joinreturn.js";

// The identity-vs-key split, applied to persistence (stay signed in, Option
// A): the link TOKEN outlives the tab — it also lives in localStorage with a
// 30-day rolling expiry, so a cold open lands signed in — but the DEK itself
// never does: it stays sessionStorage-only. 🤖 What persists instead is this
// browser's non-extractable device key (devicekey.js), which re-opens its
// own wrap of the DEK on a cold open — so a set-up browser lands unlocked,
// like the native apps' keychain. (The old "a stolen disk yields membership,
// never plaintext" line is deliberately relaxed to that native posture;
// sign-out deletes the device key and its wrap.)
export const state = {
  get token() { return sessionStorage.getItem("home_token") || ""; },
  set token(v) {
    // 🤖 A new token is a new home session: its device-session binding
    // (bindThisDevice) hasn't happened yet.
    if (v !== this.token) sessionStorage.removeItem("home_bound");
    sessionStorage.setItem("home_token", v);
  },
  get dek() { return sessionStorage.getItem("home_dek") || ""; },
  set dek(v) { sessionStorage.setItem("home_dek", v); },
  get credId() { return sessionStorage.getItem("home_cred") || ""; },
  set credId(v) { sessionStorage.setItem("home_cred", v); },
};
// { obj, keys, version, was } once unlocked. `was`: the servers as last loaded
// or saved, so a save can tell what the person changed here (savedmerge.js).
export let vault = null;
export let dekKey = null;    // the imported CryptoKey
export let device = null;    // this browser's device-key record (devicekey.js), once loaded

// Whether this home server offers self-serve space creation (set from
// /api/features). The create-a-space controls only appear when it's both
// enabled here and you're signed in.
export let spacesEnabled = false;

// 🤖 Space invites (home/spaceinvite.go; mockup flow 1). An operator sends
// <home>/s/<code>[#Name]: the one door a brand-new person has to creating a
// space (otherwise you need a space first). The code is lifted off the path
// into sessionStorage at load — so it survives a same-tab sign-in round trip
// (Apple, Google…) — and the path goes back to "/". The #Name is display-
// only and never reaches a server.
export const SPACE_INVITE_KEY = "home_space_invite";
export let spaceInvite = (() => {
  const m = /^\/s\/([A-Za-z0-9_-]+\.[A-Za-z0-9_-]+)\/?$/.exec(location.pathname);
  if (m) {
    let name = "";
    try {
      // eslint-disable-next-line no-control-regex
      name = decodeURIComponent(location.hash.slice(1)).replace(/[\u0000-\u001f\u007f]/g, "").trim().slice(0, 32);
    } catch { /* a malformed name just drops */ }
    const v = { code: m[1], name };
    try { sessionStorage.setItem(SPACE_INVITE_KEY, JSON.stringify(v)); } catch { /* this tab only */ }
    history.replaceState(null, "", "/");
    return v;
  }
  try { return JSON.parse(sessionStorage.getItem(SPACE_INVITE_KEY) || "null"); } catch { return null; }
})();
export let spaceInviteOpened = false; // the create opens once per page load

// provisioned: host → row from GET /api/spaces — which listed spaces THIS
// account created, plus their entitlement. billingEnabled mirrors the
// provisioner's flag; both drive the quiet Upgrade affordance + Supporter
// badge. null = not fetched yet (fetched lazily, once per sign-in).
export let provisioned = null;
export let billingEnabled = false;
export let billingTiers = []; // the provisioner's price book: [{key, name, label}]
// A checkout round trip lands back here with ?upgraded=<host>; consumed (once)
// by the first showVault after return.
export let upgradedHost = new URLSearchParams(location.search).get("upgraded") || "";
if (upgradedHost) history.replaceState(null, "", location.pathname + location.hash);
// A pay-first create lands back with ?paidcreate=<session>&pcregion=<region>
// (Stripe fills the session id into the template). Consumed by the first
// vault render after sign-in, which claims the space into existence; a
// localStorage marker backs it up so a closed tab can still finish later.
// A DRAIN: creating a space stopped taking payment (every space is born
// free), so nothing starts a pay-first create any more — this landing stays
// only so a checkout paid just before that change still becomes its space.
export let paidCreateSession = new URLSearchParams(location.search).get("paidcreate") || "";
export let paidCreateRegion = new URLSearchParams(location.search).get("pcregion") || "";
if (paidCreateSession) history.replaceState(null, "", location.pathname + location.hash);
// A space's own menu deep-links here as #upgrade=<host>; consumed once the
// provisioner ledger is in hand (before sign-in it just waits in the fragment).
// Optional &band=<band> and &tier=<key> ride along (the space menu and
// Eleven's "See the paid plans" chip don't send them; shared links may).
export let upgradeLinkHost = ((location.hash.match(/^#upgrade=([A-Za-z0-9.-]+)((?:&(?:band=[a-z]+|tier=[a-z0-9_-]+))*)$/) || [])[1] || "").toLowerCase();
// A link's chosen tier: highlights that card in the picker — a nudge, never
// a commitment; every card stays one tap from checkout.
export let tierLink = ((location.hash.match(/[#&]tier=([a-z0-9_-]+)/) || [])[1] || "").toLowerCase();
// A shared link pre-selects an honor band (docs/pricing-bands.md § The
// picker — "click a link, get the lower price, instantly"): #band=reduced,
// ?band=reduced, or riding an #upgrade fragment. The server honours whatever
// band arrives; this only pre-selects the picker. Unknown names are ignored.
export let bandLink = (() => {
  const m = location.hash.match(/[#&]band=([a-z]+)/) || location.search.match(/[?&]band=([a-z]+)/);
  const b = m ? m[1] : "";
  return BANDS.some((x) => x.key === b) ? b : "";
})();
// A demo space's countdown banner deep-links here as #claim=<host>; waits in
// the fragment through sign-in — a demo needs no account, so its claimant
// often has to create their sign-in first, and the claim resumes after.
// 🤖 The banner adds &jn=<the space's name> (display-only, untrusted — cleaned
// like the join card's) so this screen and the saved entry go by the name.
export let { host: claimLinkHost, name: claimLinkName } = parseClaimLink(location.hash);
// 🤖 A space's welcome sends "Make a phrase" here as #make-phrase (the phrase
// nudge — web/static/phrasenudge.js): the card opens on the first unlocked
// list render. It parks in sessionStorage too, so a sign-in round trip that
// drops the hash (Apple, Google) doesn't lose it.
export let makePhraseLink = (() => {
  if (location.hash === "#make-phrase") {
    try { sessionStorage.setItem("home_make_phrase", "1"); } catch { /* the hash alone carries it */ }
    history.replaceState(null, "", location.pathname + location.search);
    return true;
  }
  try { return sessionStorage.getItem("home_make_phrase") === "1"; } catch { return false; }
})();

// A join page sends its visitor here to sign in FIRST (#joinret=<url> — the
// signup-first join flow). The return URL parks in storage so it survives
// the anchor doors' round trips (Apple/Google leave this page and come back
// via their trampolines, dropping the hash), and the first vault render
// after sign-in sends the person straight back to finish joining instead of
// showing the space list. Guarded both ends: joinreturn.js pins the
// destination to an https /join/ path.
// 🤖 The space's name + photo ride beside it (display-only — the "Join
// <name>" heading; renderJoinCard), parked with the URL for the same reason.
// 🤖 localStorage, so the email door's magic link — which opens a NEW tab —
// still finds it (joinreturn.js § JOIN_RETURN_KEY); taken once, by
// whichever tab completes sign-in (consumeJoinReturn).
// sessionStorage: the return URL THIS tab's invite started (joinSeenHere,
// paintedJoinURL) — tab-scoped, so it survives the anchor doors' reloads.
export const JOIN_TAB_KEY = "home_join_tab";
export function joinStores() {
  const out = [];
  try { out.push(localStorage); } catch { /* storage denied */ }
  try { out.push(sessionStorage); } catch { /* storage denied */ } // a tab parked before the move
  return out;
}
{
  const jc = parseJoinContext(location.hash);
  if (jc && validJoinReturn(jc.url)) {
    try { localStorage.setItem(JOIN_RETURN_KEY, stashJoinReturn(jc.url, Date.now(), jc)); } catch { /* no storage — plain sign-in */ }
    try {
      sessionStorage.removeItem(JOIN_RETURN_KEY); // a newer invite supersedes a tab's older one
      sessionStorage.setItem(JOIN_TAB_KEY, jc.url);
    } catch { /* storage denied */ }
    history.replaceState(null, "", location.pathname + location.search);
  }
}
// 🤖 joinDeclined: "Not now" on the switch prompt — this tab stops joining
// (the pending invite stays for the tab that opened it).
export let joinDeclined = false;

// 🤖 lapsedJoin: a pending join found past its hour ({ name }), set when the
// return is taken and painted once on the list (showVault) — the person
// gets "open your invite link again", not a silent plain list.
export let lapsedJoin = null;
// 🤖 joinSeenHere: only two tabs may take a pending join — the one the
// invite itself opened (marked JOIN_TAB_KEY, tab-scoped, when it stashed),
// and one booting from the sign-in email's magic link (#email=), the new tab
// that used to lose it — and only when the join tab asked a code for that
// very address (JOIN_EMAIL_KEY; joinEmailMatches). Nothing else: a home tab left open since yesterday
// re-renders its list now and then (showVaultIfVisible), and an ordinary
// visit within the hour shouldn't be steered by a #joinret= link some other
// page opened — the worst a crafted one could then do is ride a magic-link
// sign-in to a join page the person can close (validJoinReturn's floor).
export const joinSeenHere = (() => {
  const pending = joinStores().some((st) => {
    try { return !!st.getItem(JOIN_RETURN_KEY); } catch { return false; }
  });
  if (!pending) return false;
  let thisTab = false;
  try { thisTab = !!sessionStorage.getItem(JOIN_TAB_KEY) || !!sessionStorage.getItem(JOIN_RETURN_KEY); } catch { /* storage denied */ }
  if (thisTab) return true;
  const linkEmail = emailFromLinkHash(location.hash);
  if (!linkEmail) return false;
  try { return joinEmailMatches(localStorage.getItem(JOIN_EMAIL_KEY) || "", linkEmail, Date.now()); } catch { return false; }
})();
// 🤖 paintedJoinURL: the return this tab is joining — its own invite (the
// tab marker), or for the magic link's tab whatever was pending when it
// booted. The stash is shared across tabs, so another tab's invite can
// overwrite it; every point that would follow it compares first
// (joinSwitched) and ASKS rather than sending someone who thinks they're
// joining one space into another (showJoinSwitch).
export let paintedJoinURL = (() => {
  if (!joinSeenHere) return "";
  try {
    const own = sessionStorage.getItem(JOIN_TAB_KEY) || "";
    if (own) return own;
  } catch { /* storage denied */ }
  const c = peekJoinReturn(joinStores(), Date.now());
  return c ? c.url : "";
})();

export let joinProfile = null;
export let joinNameAnon = false;

// 🤖 loginBegin: the pre-fetched sign-in ceremony options. home.js
// prefetchLogin fills it (see there for why they're fetched ahead of the tap);
// every passkey ceremony, including the archive's destroy step, reads it.
export let loginBegin = null;
// registerBegin: the pre-fetched create-a-passkey options, the same idea for
// the registration ceremony (home.js prefetchRegister; homedoors.js reads it).
export let registerBegin = null;

// 🤖 Sign-in options state, shared with the phrase code (homephrase.js); the
// comments where home.js uses them say what each holds. METHOD_SCREENS: the
// serial card screens of Sign-in options, and the step behind "Fix this"
// (homekeyfix.js). anchors: the last GET /api/anchors
// listing. pendingIntent: the change the confirm step interrupted, as data.
// passkeyFlavour: which screen "Add a passkey" was opened from.
export const METHOD_SCREENS = ["methods", "methods-confirm", "methods-email", "methods-passkey", "methods-combine", "key-fix"];
// 🤖 The sign-up step's screens (homewayin.js) and the locked-out ones
// (homelockedout.js): one shows at a time, and signing out hides them all.
export const LOCKOUT_SCREENS = ["way-in", "way-noprf", "way-skip", "way-sure", "way-beat", "no-device", "start-fresh"];
export let anchors = null;
export let pendingIntent = null;
export let passkeyFlavour = "signin";
// livePasskeys: the account's passkey credential ids (null = not known
// yet) — what unlockCount needs to ignore a removed passkey's leftover wrap.
// Kept fresh by every anchors listing (home.js noteAnchors), and fetched
// quietly when the list opens so the sole-unlock guards are right without
// visiting Sign-in options. Read by homedevices.js.
export let livePasskeys = null;

// 🤖 combine: the in-flight combine-your-accounts context, memory-only
// (homecombine.js explains it). Written by the doors in home.js, Sign-in
// options, the add steps and the combine flow itself.
export let combine = null; // { kind, email?, absorbedToken?, absorbedProof?, absorbedExpires?, absorbedBlob?, absorbedPasskeyIds? }
// passkeyAddBegin: the add-passkey step's register options, fetched with the
// proof at step open (homeaddmethod.js); Sign-in options clears it.
export let passkeyAddBegin = null;

// ---- the door table (boot config) ----------------------------------------
// 🤖 Read by the doors (home.js) and by Sign-in options (homemethods.js,
// homecombine.js). DOORS.github is lit at load from the page's meta tag.

// Which doors are LIVE on this build. Google and Microsoft ship lit;
// GitHub lights per-instance below (its flow needs a server-held client
// secret, so the page's client id is the signal). A future door slots in
// the same way: a flag here + its button in the markup — no restructuring.
export const DOORS = {
  apple: true,
  email: true,
  passkey: true,
  google: true,     // Android/ChromeOS's platform door (client id below)
  microsoft: true,  // Windows's platform door (client id below)
  github: false,    // set below — lit by the page's per-instance client id
  phrase: true,     // 🤖 the phrase field (phrase.go) — leads only as last-used
};
const GITHUB_CLIENT_ID =
  (document.querySelector('meta[name="github-client-id"]') || {}).content || "";
DOORS.github = !!GITHUB_CLIENT_ID && GITHUB_CLIENT_ID !== "__GITHUB_CLIENT_ID__";

const GOOGLE_CLIENT_ID =
  "981276018948-b4cr3ctqi6cr9e8rs2fmqouip1hmd9iq.apps.googleusercontent.com";
const MICROSOFT_CLIENT_ID = "25874cf3-213c-4124-9641-65de8a513787";
export const OIDC_WEB = {
  github: {
    display: "GitHub",
    verify: "/api/oidc/github/verify",
    // Code flow, not OIDC: no nonce; the server exchanges the code with
    // the secret it holds (github.go) and answers the same contract.
    payload: (cred) => ({ code: cred }),
    authorize: (st) => "https://github.com/login/oauth/authorize" +
      "?client_id=" + encodeURIComponent(GITHUB_CLIENT_ID) +
      "&redirect_uri=" + encodeURIComponent(location.origin + "/oidc/return") +
      "&state=" + encodeURIComponent(st),
  },
  microsoft: {
    display: "Microsoft",
    verify: "/api/oidc/microsoft/verify",
    // The "common" endpoint admits any tenant plus personal accounts —
    // oidc.go's checkIssuer handles the per-tenant iss.
    authorize: (st, nonce, sel) => "https://login.microsoftonline.com/common/oauth2/v2.0/authorize" +
      "?client_id=" + encodeURIComponent(MICROSOFT_CLIENT_ID) +
      "&redirect_uri=" + encodeURIComponent(location.origin + "/oidc/return") +
      "&response_type=id_token" +
      "&response_mode=form_post" +
      "&scope=openid" +
      "&nonce=" + encodeURIComponent(nonce) +
      "&state=" + encodeURIComponent(st) +
      (sel ? "&prompt=select_account" : ""),
  },
  google: {
    display: "Google",
    verify: "/api/oidc/google/verify",
    authorize: (st, nonce, sel) => "https://accounts.google.com/o/oauth2/v2/auth" +
      "?client_id=" + encodeURIComponent(GOOGLE_CLIENT_ID) +
      "&redirect_uri=" + encodeURIComponent(location.origin + "/oidc/return") +
      "&response_type=id_token" +
      "&response_mode=form_post" +
      "&scope=openid" +
      "&nonce=" + encodeURIComponent(nonce) +
      "&state=" + encodeURIComponent(st) +
      (sel ? "&prompt=select_account" : ""),
  },
};

// ---- setters (assignment only) -------------------------------------------

export function setVault(v) { vault = v && { was: v.obj.servers, ...v }; }
export function setDekKey(v) { dekKey = v; }
export function setDevice(v) { device = v; }
export function setSpacesEnabled(v) { spacesEnabled = v; }
export function setSpaceInvite(v) { spaceInvite = v; }
export function setSpaceInviteOpened(v) { spaceInviteOpened = v; }
export function setProvisioned(v) { provisioned = v; }
export function setBillingEnabled(v) { billingEnabled = v; }
export function setBillingTiers(v) { billingTiers = v; }
export function setUpgradedHost(v) { upgradedHost = v; }
export function setPaidCreateSession(v) { paidCreateSession = v; }
export function setPaidCreateRegion(v) { paidCreateRegion = v; }
export function setUpgradeLinkHost(v) { upgradeLinkHost = v; }
export function setTierLink(v) { tierLink = v; }
export function setBandLink(v) { bandLink = v; }
export function setClaimLinkHost(v) { claimLinkHost = v; }
export function setClaimLinkName(v) { claimLinkName = v; }
export function setMakePhraseLink(v) { makePhraseLink = v; }
export function setJoinDeclined(v) { joinDeclined = v; }
export function setLapsedJoin(v) { lapsedJoin = v; }
export function setPaintedJoinURL(v) { paintedJoinURL = v; }
export function setJoinProfile(v) { joinProfile = v; }
export function setJoinNameAnon(v) { joinNameAnon = v; }
export function setLoginBegin(v) { loginBegin = v; }
export function setAnchors(v) { anchors = v; }
export function setPendingIntent(v) { pendingIntent = v; }
export function setPasskeyFlavour(v) { passkeyFlavour = v; }
export function setLivePasskeys(v) { livePasskeys = v; }
export function setCombine(v) { combine = v; }
export function setPasskeyAddBegin(v) { passkeyAddBegin = v; }
export function setRegisterBegin(v) { registerBegin = v; }
