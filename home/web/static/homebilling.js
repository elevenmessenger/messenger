// 🤖 homebilling.js: paying for and making spaces, split out of home.js
// (docs/home-modules.md, slice 4): upgrade a space (the tier and band picker,
// Stripe checkout and portal), keep (claim) a demo space, create a new space
// (the fader, the proof-of-work challenge), the pay-first claim that drains
// a completed checkout into a space, and the create screen's navigation.
//
// Eager for now: four of its functions run synchronously on every list render
// (tierName, pendingCreateMarker, consumeClaimLink, consumeMakePhraseLink).
// Shared state comes from homestate.js; the home.js behaviours it calls back
// into come through homeverbs.js.
import { apiJSON } from "/static/backup-core.js";
import { BANDS, bandName, bandsOffered, tierForBand, regionCurrency, approxLocal, capNote } from "/static/fx.js";
import { makePhraseAnswer } from "/static/phrase.js";
import { mountFader } from "/static/fader.js";
import { spaceName, clearTombstone, spaceHost as hostOf, spaceLabel as labelOf } from "/static/serverlist.js";
import {
  state, vault, billingTiers, tierLink, bandLink, claimLinkHost, claimLinkName, livePasskeys, makePhraseLink,
  setTierLink, setBandLink, setClaimLinkHost, setClaimLinkName, setMakePhraseLink,
  spaceInvite, setProvisioned,
} from "/static/homestate.js";
import { verbs } from "/static/homeverbs.js";

const $ = (id) => document.getElementById(id);

function spaceStatus(msg, kind) {
  const el = $("new-space-status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}

// ---- upgrade a space ----------------------------------------------------------

function upgradeStatus(msg, kind) {
  const el = $("upgrade-status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}

// tierName maps a ledger tier key to its member-facing name; spaces upgraded
// under a tier that's since left the price book still get a badge.
export function tierName(key) {
  const t = billingTiers.find((x) => x.key === key);
  return (t && t.name) || "Supporter";
}

// The picker's band + ≈ state. The band resets to base (or a deep link) per
// open; the currency override is session-only — nothing about the buyer is
// stored, matching the honor design (docs/pricing-bands.md).
let selectedBand = "base";
let approxCurrency = ""; // "" = follow the browser locale; "EUR" = hide ≈
let fxSnapshot = null; // {date, rates} once /api/fx answers; null before

// openUpgrade shows the plan picker for one space. The payment itself is
// Stripe's hosted page; this screen only chooses the plan and hands off.
// fromLink keeps the deep link's &tier= highlight; a manual open drops it.
export function openUpgrade(s, fromLink) {
  if (!fromLink) setTierLink("");
  verbs.hideVault();
  $("upgrade").classList.remove("hidden");
  $("upgrade-name").textContent = labelOf(s);
  upgradeStatus("");
  if (bandLink) {
    selectedBand = bandLink;
    setBandLink("");
    history.replaceState(null, "", location.pathname + location.search);
  }
  // The ≈ rates: one fetch per page life, rendered in when they land. The
  // picker is complete without them — an absent estimate beats a wrong one.
  if (!fxSnapshot) {
    fxSnapshot = { date: "", rates: null };
    apiJSON("/api/fx")
      .then((b) => {
        fxSnapshot = { date: b.date || "", rates: b.rates || null };
        if (!$("upgrade").classList.contains("hidden")) renderUpgrade(s);
      })
      .catch(() => { /* no rates — the EUR stickers stand alone */ });
  }
  renderUpgrade(s);
}

// renderUpgrade paints the whole picker for the selected band: the band row
// (only when the price book actually offers bands), each tier at that band's
// price with its ≈ local figure, the honor line, and the +15% review promise.
function renderUpgrade(s) {
  const offered = bandsOffered(billingTiers);
  const banded = offered.length > 1;
  if (!offered.includes(selectedBand)) selectedBand = "base";

  const row = $("upgrade-bands");
  row.textContent = "";
  row.classList.toggle("hidden", !banded);
  if (banded) {
    for (const key of offered) {
      const chip = document.createElement("button");
      chip.type = "button";
      chip.className = "band-chip" + (key === selectedBand ? " selected" : "");
      chip.setAttribute("aria-pressed", key === selectedBand ? "true" : "false");
      chip.textContent = bandName(key);
      chip.addEventListener("click", () => {
        selectedBand = key;
        renderUpgrade(s);
      });
      row.append(chip);
    }
  }
  const note = $("upgrade-band-note");
  note.textContent = banded
    ? BANDS.find((b) => b.key === selectedBand).line + " Pick the price that's right for you — no questions asked."
    : "";

  const currency = approxCurrency || regionCurrency(navigator.language);
  const rates = fxSnapshot && fxSnapshot.rates;
  const box = $("upgrade-tiers");
  box.textContent = "";
  // The listing said this space isn't paid, but its region advertised no
  // tiers to sell (billing not configured there, or momentarily unreachable)
  // — say so plainly rather than leaving a silent gap where the plan
  // buttons belong (openUpgrade only gets here once ownership + free-tier
  // are already confirmed, so the sheet itself is warranted).
  if (!billingTiers.length) {
    upgradeStatus("Upgrading isn't available for this space right now.", "error");
    $("upgrade-fx").classList.add("hidden");
    $("upgrade-cap").textContent = "";
    return;
  }
  let anyApprox = false;
  for (const t of billingTiers) {
    const view = tierForBand(t, selectedBand);
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = "tier-btn";
    const name = document.createElement("span");
    name.className = "tier-name";
    name.textContent = t.name;
    const price = document.createElement("span");
    price.className = "tier-price";
    // Business stickers are ex-VAT wherever they appear (docs/pricing-bands.md § VAT).
    price.textContent = view.label + (t.business ? " excl. VAT" : "");
    btn.append(name, price);
    const approx = currency === "EUR" ? "" : approxLocal(view.eur, currency, rates, navigator.language);
    if (approx) {
      anyApprox = true;
      const a = document.createElement("span");
      a.className = "tier-approx";
      a.textContent = approx;
      btn.append(a);
    }
    // A tier without the selected band sells at its standard price — said
    // plainly, never implied to be reduced.
    if (banded && !view.offered) {
      const std = document.createElement("span");
      std.className = "tier-band-std";
      std.textContent = "standard price";
      btn.append(std);
    }
    // The deep link's chosen tier (a shared link's &tier=): highlighted,
    // not auto-bought — checkout stays the user's tap.
    if (tierLink && tierLink === t.key) {
      btn.classList.add("selected");
      btn.setAttribute("aria-pressed", "true");
    }
    btn.addEventListener("click", () => startUpgrade(hostOf(s.url), t.key, view.band, box));
    box.append(btn);
  }

  // The ≈ attribution + currency override. Shown whenever rates exist and a
  // display currency is in play — including "EUR" (≈ hidden), or picking EUR
  // would make the override itself vanish with no way back. Euro-area locales
  // with no override see none of this: they're billed in their own currency.
  const fxNote = $("upgrade-fx");
  fxNote.textContent = "";
  const showFx = !!rates && !!currency;
  fxNote.classList.toggle("hidden", !showFx);
  if (showFx) {
    const span = document.createElement("span");
    span.textContent = anyApprox ? "Billed in euros — ≈ is an estimate in " : "Billed in euros — show ≈ in ";
    const sel = document.createElement("select");
    sel.className = "fx-currency";
    sel.setAttribute("aria-label", "Currency for the approximate figures");
    for (const c of [...Object.keys(rates), "EUR"].sort()) {
      const opt = document.createElement("option");
      opt.value = c;
      opt.textContent = c;
      if (c === currency) opt.selected = true;
      sel.append(opt);
    }
    sel.addEventListener("change", () => {
      approxCurrency = sel.value;
      renderUpgrade(s);
    });
    const tail = document.createElement("span");
    tail.textContent = anyApprox && fxSnapshot.date ? " at the ECB rate of " + fxSnapshot.date + "." : ".";
    fxNote.append(span, sel, tail);
  }

  // The +15% annual-review promise, in money (never a bare percent): the
  // first tier at the selected band is the concrete example.
  const cap = $("upgrade-cap");
  const first = billingTiers[0] && tierForBand(billingTiers[0], selectedBand);
  const example = first && first.eur ? capNote(first.eur, navigator.language) : "";
  cap.textContent = "Every price is reviewed once a year" +
    (example ? " — " + billingTiers[0].name + ": " + example : "") +
    ". Rises above 15% only ever happen with your explicit yes; decreases happen by themselves.";
}

export function closeUpgrade() {
  $("upgrade").classList.add("hidden");
  verbs.showVault();
}

// startUpgrade begins the checkout round trip for the chosen plan + band:
// home mints a Stripe Checkout link (ownership enforced by the provisioner's
// ledger) and we follow it in the same tab — Stripe brings you back here with
// ?upgraded=<host> when it's done, and Cancel comes straight back too.
async function startUpgrade(host, tier, band, box) {
  for (const b of box.querySelectorAll("button")) b.disabled = true;
  upgradeStatus("Opening checkout…", "busy");
  try {
    const res = await fetch("/api/spaces/" + encodeURIComponent(host) + "/checkout", {
      method: "POST",
      headers: { Authorization: "Bearer " + state.token, "Content-Type": "application/json" },
      body: JSON.stringify({ tier, band }),
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(body.message || body.error || `Couldn't start the upgrade (HTTP ${res.status}).`);
    if (!body.url) throw new Error("The checkout link didn't come back — try again.");
    location.href = body.url;
  } catch (e) {
    upgradeStatus(e.message || "Couldn't start the upgrade.", "error");
    for (const b of box.querySelectorAll("button")) b.disabled = false;
  }
}

// ---- keep (claim) a demo space --------------------------------------------------

function claimStatus(msg, kind) {
  const el = $("claim-status");
  el.textContent = msg || "";
  el.className = "status" + (kind ? " " + kind : "");
}

// consumeClaimLink honours a #claim=<host> deep link (the demo banner's "Keep
// this space") once signed in: opens the claim screen for that host. Cleared
// either way, so a stale fragment can't re-fire the screen on later renders.
// 🤖 consumeMakePhraseLink answers the space welcome's "Make a phrase" —
// once, and only where a phrase can be made (spaces open, saved). HOME
// decides, from its own truth (the space was told nothing): the card when
// only device keys open the list and there's no phrase; otherwise the
// short "already covered" note pointing at Ways to unlock — never a plain
// make over an existing phrase (replacing has its own honest note there).
export async function consumeMakePhraseLink() {
  if (!makePhraseLink || !verbs.canMakePhrase()) return false;
  setMakePhraseLink(false);
  try { sessionStorage.removeItem("home_make_phrase"); } catch { /* one-shot either way */ }
  await verbs.ensureAnchorsFresh();
  if (makePhraseAnswer({ serverHasPhrase: verbs.serverHasPhrase(), keys: vault.keys, livePasskeys }) === "covered") {
    $("phrase-covered").classList.remove("hidden");
    $("phrase-covered-go").focus();
    return true;
  }
  verbs.startPhrase("make", "vault");
  return true;
}

export function consumeClaimLink() {
  if (!claimLinkHost || !vault) return;
  const host = claimLinkHost;
  const name = claimLinkName;
  setClaimLinkHost("");
  setClaimLinkName("");
  history.replaceState(null, "", location.pathname + location.search);
  openClaim(host, name);
}

// openClaim shows the one-confirm claim screen. No pre-checks here — the
// provisioner's answers (quota, not-a-demo, expired) are member-facing and
// shown verbatim, so asking twice would only add a failure mode.
// 🤖 By name: the saved entry's (trusted) if this space is already on the
// list, else the banner's (display-only, never saved) — never the address.
function openClaim(host, linkName) {
  verbs.hideVault();
  $("claim").classList.remove("hidden");
  const saved = (vault.obj.servers || []).find((sv) => hostOf(sv.url).toLowerCase() === host);
  const name = (saved && spaceName(saved)) || linkName || "";
  $("claim-title").textContent = name ? "Keep " + name : "Keep your demo space";
  claimStatus("");
  const go = $("claim-go");
  go.hidden = false;
  go.disabled = false;
  go.onclick = () => doClaim(host, go);
  $("claim-open").classList.add("hidden");
}

export function closeClaim() {
  $("claim").classList.add("hidden");
  verbs.showVault();
}

// doClaim is the real call: home relays to the provisioner (ownership
// transfer, quota, expiry guard), then the space folds into this account's
// encrypted list exactly like a create — sign-in always finds the way back.
async function doClaim(host, btn) {
  btn.disabled = true;
  claimStatus("Claiming your space…", "busy");
  try {
    const res = await fetch("/api/spaces/claim", {
      method: "POST",
      headers: { Authorization: "Bearer " + state.token, "Content-Type": "application/json" },
      body: JSON.stringify({ host }),
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(body.message || body.error || `Couldn't claim this space (HTTP ${res.status}).`);
    const url = body.url || "https://" + host;
    // 🤖 Already on the list (e.g. saved from the space's own banner)? Keep
    // that entry WHOLE — its credentials, star and place. Otherwise an
    // address-only stub: the banner's name is display-only (anyone can craft
    // a #claim link), so it's never saved — enrolment brings the real one.
    if (!(vault.obj.servers || []).some((s) => s.url === url)) {
      vault.obj.servers = [...(vault.obj.servers || []), { url }];
    }
    vault.obj.removed = clearTombstone(vault.obj.removed, url); // a deliberate add wins
    try {
      await verbs.saveVault();
    } catch {
      // The claim stuck even if the vault save raced; the entry lands on the
      // next successful save.
    }
    setProvisioned(null); // the ledger now lists this space as this account's
    claimStatus("This space is yours now — the countdown is off, and it's saved to your list.", "ok");
    btn.hidden = true;
    const open = $("claim-open");
    open.href = url;
    open.classList.remove("hidden");
  } catch (e) {
    claimStatus(e.message || "Couldn't claim this space.", "error");
    btn.disabled = false;
  }
}

// openPortal hands off to Stripe's Billing Portal for one space — cancel,
// change card, invoices. Same-tab round trip; the portal's Return link comes
// back here.
export async function openPortal(host, btn) {
  btn.disabled = true;
  verbs.vaultStatus("Opening your billing page…", "busy");
  try {
    const res = await fetch("/api/spaces/" + encodeURIComponent(host) + "/portal", {
      method: "POST",
      headers: { Authorization: "Bearer " + state.token },
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(body.message || body.error || `Couldn't open the billing page (HTTP ${res.status}).`);
    if (!body.url) throw new Error("The billing link didn't come back — try again.");
    location.href = body.url;
  } catch (e) {
    verbs.vaultStatus(e.message || "Couldn't open the billing page.", "error");
    btn.disabled = false;
  }
}

// ---- create a new space -------------------------------------------------------

// requestSpace is the real create call, fired by the fader the moment it snaps
// to eleven: POST /api/spaces (link-token auth) — it returns only once the
// server has confirmed the space is live and reachable, so the fader's build
// phase IS the wait — then fold the new space into the vault so sign-in always
// finds the way back. Throws a member-facing Error for the fader's error path.
async function requestSpace() {
  if (!vault) throw new Error("Sign in first — your new space is saved into your account.");
  // The proof-of-work gate, when this home server runs one: fetch a challenge
  // and grind it out right here, during the fader's build phase — the CPU
  // burn IS the "Hold on…" moment. bits 0 = no gate, nothing to solve.
  const proof = await solveCreateChallenge();
  // No name: a space is born nameless and Eleven asks inside it (the setup
  // conversation's "group" step), where the answer is a reply in a
  // conversation instead of a form field on the way in. Home learns the name
  // when the space's key is added to this account (the enrol payload's entry).
  const body = { ...(proof || {}) };
  if (spaceInvite) body.invite = spaceInvite.code; // the operator's space invite, for a first space
  const res = await fetch("/api/spaces", {
    method: "POST",
    headers: { Authorization: "Bearer " + state.token, "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
  const reply = await res.json().catch(() => ({}));
  if (!res.ok) {
    if (reply.error === "invite_invalid") verbs.dropSpaceInvite(); // its message says what to do
    // Structured errors carry a member-facing message (at capacity, the free
    // pool paused, an operator quota) — shown as-is. None of them is ever
    // "pay to create": every space is born free.
    throw new Error(reply.message || reply.error || `Couldn't create a space (HTTP ${res.status}).`);
  }
  const url = reply.url;
  vault.obj.servers = (vault.obj.servers || []).filter((s) => s.url !== url);
  // 🤖 An address-only stub: no name yet (it's born nameless), and never the
  // address standing in for one — the list shows "Unnamed space" until the
  // enrolment entry merges the real name over it.
  // 🤖 …carrying its one-time setup link until enrolment replaces the entry
  // (serverlist.js pendingSetup), so the list can still finish setting it up.
  vault.obj.servers.push(reply.setup_link ? { url, setup: reply.setup_link, setupAt: Date.now() } : { url });
  vault.obj.removed = clearTombstone(vault.obj.removed, url); // a deliberate add wins
  try {
    await verbs.saveVault();
  } catch {
    // The space exists even if the vault save raced — still confirm it; the
    // entry lands on the next successful save.
  }
  return { setupLink: reply.setup_link };
}

// ---- the pay-first claim (a drain) ----------------------------------------------

// The localStorage marker a pay-first checkout parked before leaving for
// Stripe: {session, at}. Nothing writes it any more (creating a space never
// takes payment now); it's still READ so a tab that closed on Stripe's page
// before that change finishes its create on the next visit. Remove with the
// claim landing once the drain is done (internal/cloud/billing.go § pay-before-create).
const PENDING_CREATE_KEY = "lchat-pending-create";
export const claimedSessions = new Set(); // auto-claim once per page life; Try again drives retries

export function pendingCreateMarker() {
  try { return JSON.parse(localStorage.getItem(PENDING_CREATE_KEY) || "null"); } catch { return null; }
}
function clearPendingCreate() {
  try { localStorage.removeItem(PENDING_CREATE_KEY); } catch { /* nothing to clear */ }
}

// claimPaidCreate finishes a pay-first create: the provisioner verifies the
// session with Stripe and provisions on the spot, so the create screen's
// building beat is the honest wait. 402/404 mean the checkout never completed
// (cancelled, expired, or another account's) — drop the marker quietly and
// return to the list; the pending allocation prunes itself server-side.
export async function claimPaidCreate(session, region) {
  verbs.hideVault();
  $("create").classList.remove("hidden");
  $("create-back").classList.add("hidden");
  $("create-pitch").classList.add("hidden");
  $("new-space-result").classList.add("hidden");
  $("create-building").classList.remove("hidden");
  try {
    const res = await fetch("/api/spaces/claim-create", {
      method: "POST",
      headers: { Authorization: "Bearer " + state.token, "Content-Type": "application/json" },
      body: JSON.stringify({ session_id: session, region: region || "" }),
    });
    const reply = await res.json().catch(() => ({}));
    if (res.status === 402 || res.status === 404) {
      clearPendingCreate();
      $("create-building").classList.add("hidden");
      $("create").classList.add("hidden");
      verbs.showVault();
      return;
    }
    if (!res.ok) throw new Error(reply.message || reply.error || `Couldn't finish the setup (HTTP ${res.status}).`);
    const url = reply.url;
    vault.obj.servers = (vault.obj.servers || []).filter((x) => x.url !== url);
    vault.obj.servers.push(reply.setup_link ? { url, setup: reply.setup_link, setupAt: Date.now() } : { url }); // see requestSpace
    vault.obj.removed = clearTombstone(vault.obj.removed, url);
    try { await verbs.saveVault(); } catch { /* the space exists; the entry lands on the next save */ }
    clearPendingCreate();
    $("create-building").classList.add("hidden");
    showNewSpaceResult(reply.setup_link);
  } catch (e) {
    // Retriable (the provisioner said the payment is safe): keep the marker
    // and offer Try again right here.
    $("create-building").classList.add("hidden");
    const body = $("new-space-body");
    body.textContent = "";
    const msg = document.createElement("p");
    msg.className = "create-sub";
    msg.textContent = e.message || "The space couldn't be set up just now — your payment is safe.";
    const retry = document.createElement("button");
    retry.type = "button";
    retry.className = "secondary";
    retry.textContent = "Try again";
    retry.addEventListener("click", () => claimPaidCreate(session, region));
    body.append(msg, retry);
    $("create-back").classList.add("hidden");
    $("new-space-result").classList.remove("hidden");
  }
}

// solveCreateChallenge grinds the home server's hashcash challenge: find a
// nonce where SHA-256(challenge + ":" + nonce) clears the difficulty. Async
// digests yield to the event loop, so the fader's build animation keeps
// breathing while we work. null when the server runs no gate.
async function solveCreateChallenge() {
  const res = await fetch("/api/spaces/challenge", {
    method: "POST",
    headers: { Authorization: "Bearer " + state.token },
  });
  const c = await res.json().catch(() => ({}));
  if (!res.ok || !c.bits) return null;
  const enc = new TextEncoder();
  for (let n = 0; ; n++) {
    const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", enc.encode(c.challenge + ":" + n)));
    if (leadingZeroBits(digest) >= c.bits) return { challenge: c.challenge, nonce: String(n) };
  }
}

// tryDemo: the no-account path (POST /api/demo/challenge → grind → POST
// /api/demo). The hashcash burn IS the wait, same trade as creation; every
// outcome lands inline in #status (never a toast) — the server's messages are
// member-facing (cooldown, demos-busy) and shown verbatim. On success we go
// straight into the fresh space's setup link, same-tab like the create flow.
async function tryDemo() {
  const btn = $("try-demo");
  btn.disabled = true;
  verbs.setStatus("Preparing your demo space — a few seconds of math keeps the bots away…", "busy");
  try {
    const res = await fetch("/api/demo/challenge", { method: "POST" });
    const c = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(c.message || "Demos aren't available right now.");
    const enc = new TextEncoder();
    let nonce = null;
    for (let n = 0; ; n++) {
      const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", enc.encode(c.challenge + ":" + n)));
      if (leadingZeroBits(digest) >= c.bits) { nonce = String(n); break; }
    }
    verbs.setStatus("Building your demo space…", "busy");
    const create = await fetch("/api/demo", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ challenge: c.challenge, nonce }),
    });
    const body = await create.json().catch(() => ({}));
    if (!create.ok) throw new Error(body.message || "Couldn't create a demo space right now.");
    location.href = body.setup_link;
  } catch (err) {
    verbs.setStatus(err.message, "error");
    btn.disabled = false;
  }
}
$("try-demo").addEventListener("click", tryDemo);

function leadingZeroBits(bytes) {
  let bits = 0;
  for (const b of bytes) {
    if (b === 0) { bits += 8; continue; }
    for (let mask = 128; mask; mask >>= 1) {
      if (b & mask) return bits;
      bits++;
    }
  }
  return bits;
}

// A checkmark for the single-serve confirmation (static, in-code SVG).
const CHECK_SVG =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="3" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 13l4 4L19 7"/></svg>';

// showNewSpaceResult fills the confirmation pane inside the create screen: a
// sealed check, the new space's name, and the one-time setup link (the admin
// flow — never the bare instance URL). The Done button is static in the markup.
function showNewSpaceResult(setupLink) {
  const body = $("new-space-body");
  body.textContent = "";

  const check = document.createElement("div");
  check.className = "ok-check";
  check.innerHTML = CHECK_SVG;

  const title = document.createElement("p");
  title.className = "created-name";
  title.textContent = "Your space is ready";
  // 🤖 No address line: a new space has no name yet (Eleven asks for one in
  // the setup conversation), and its sqid address means nothing to a person.
  body.append(check, title);

  if (setupLink) {
    const a = document.createElement("a");
    a.className = "btn-link";
    // ?src=home tells the space's setup flow this person already holds an
    // Eleven sign-in, so its key step says "add to your passkey" instead of
    // pitching passkeys from scratch. Query param, not fragment: the secret
    // stays alone in the fragment. (Query never carries anything sensitive.)
    a.href = setupLink.replace("/join/setup#", "/join/setup?src=home#");
    // Same tab, not a new one: setting up a space is where you're headed next,
    // and you'll come back here (to your list) once it's done — no reason to
    // strand this page behind a second tab.
    a.textContent = "Set up your space →";
    const note = document.createElement("p");
    note.className = "sub";
    note.style.marginTop = "12px";
    note.textContent = "This one-time link is only for you. It stays in your list until the space is set up.";
    body.append(a, note);
  } else {
    // No setup link (mint failed) — deliberately not the bare instance URL, which
    // lands on a signed-out card rather than the admin flow.
    const note = document.createElement("p");
    note.className = "sub";
    note.textContent = "The setup link couldn't be created just now — head back and create again.";
    body.append(note);
  }

  $("create-back").classList.add("hidden"); // the confirmation's Done is the way out
  $("new-space-result").classList.remove("hidden");
}

// ---- create-screen navigation -------------------------------------------------

// The fader mounts once (it builds its scale + meter into the DOM) and is
// reset/started per visit; stop() parks its loop and clears the stage canvas.
let fader = null;
function ensureFader() {
  if (fader) return fader;
  fader = mountFader({
    fader: $("fader"),
    meter: $("fader-meter"),
    shakeEl: document.querySelector("main.card"),
    canvas: $("stage-dust"),
    pitch: $("create-pitch"),
    building: $("create-building"),
    // The back link hides the moment the snap fires — the create is in flight
    // and can't be cancelled; error/ready each restore a way out.
    onEleven: () => {
      $("create-back").classList.add("hidden");
      return requestSpace();
    },
    onReady: (r) => {
      showNewSpaceResult(r.setupLink);
      // 🤖 A space invite's create goes straight on into setting the space
      // up, after the "ready" beat — the one-time setup link is never left
      // sitting on a screen to be lost (review P0-2).
      if (spaceInvite && r.setupLink) {
        verbs.dropSpaceInvite();
        setTimeout(() => location.assign(r.setupLink.replace("/join/setup#", "/join/setup?src=home#")), 1200);
      }
    },
    // Every failure is a plain inline error with a way back — never a plan
    // screen: creating a space is never gated on paying. (Plans come up at
    // the END of Eleven's setup conversation, inside the new space.)
    onError: (err) => {
      $("create-back").classList.remove("hidden");
      spaceStatus((err && err.message) || String(err), "error");
    },
  });
  return fader;
}

// openCreate opens the create: the slider, and nothing before it. Nothing is
// asked on the way in — not a name (Eleven asks inside the space), not a plan
// (every space is born free, and Eleven talks the paid plans through at the
// end of its setup conversation) — so the fastest path from "I want a space"
// to having one is a single gesture.
export function openCreate() {
  verbs.clearUndo();
  verbs.hideVault();
  openCreateFader();
}

// openCreateFader opens the goes-to-eleven slider — the create's one commit.
function openCreateFader() {
  $("new-space-result").classList.add("hidden");
  $("create-back").classList.remove("hidden");
  spaceStatus("");
  $("create").classList.remove("hidden");
  const f = ensureFader();
  f.reset();
  f.start();
}

export function closeCreate() {
  fader?.stop();
  $("create").classList.add("hidden");
  verbs.showVault(); // reveals the list again, now including any newly created space
}

// ---- wiring -------------------------------------------------------------------

// 🤖 wire attaches this module's own listeners. home.js calls it once at boot,
// where these lines used to sit in its wiring section (moved verbatim).
export function wire() {
  $("open-create").addEventListener("click", openCreate);
  // Back from the slider: the list (it's the only step there is).
  $("create-back").addEventListener("click", closeCreate);
  $("create-done").addEventListener("click", closeCreate);
  // (Creating a space is the fader now — mounted in openCreate; see fader.js.)
  $("upgrade-back").addEventListener("click", closeUpgrade);
  $("claim-back").addEventListener("click", closeClaim);
}
