// 🤖 homereturns.js: the sign-in return legs on the home page, split out of
// home.js's wiring (docs/home-modules.md, slice 10). A door that leaves this
// page (Apple, Google, Microsoft, GitHub, the email magic link) comes back
// with a fragment: #siwa=, #oidc=, #oauth= or #email=. bootReturnLegs reads
// it once at boot, clears it from the address bar so a reload can't replay
// it, and hands it to the matching finish step in homedoors.js.
//
// Moved verbatim from home.js; only the function wrapper and `verbs.` are new.
import { finishHomeLoader } from "/static/bootscene.js";
import { OIDC_WEB } from "/static/homestate.js";
import { verbs } from "/static/homeverbs.js";
import {
  finishEmailLink, finishOidc, finishOidcLink, finishOidcMergeProve, finishSiwa, finishSiwaLink,
  finishSiwaMergeProve,
} from "/static/homedoors.js";

// 🤖 bootReturnLegs consumes a provider's return fragment at boot. True when
// one claimed the boot, so home.js's cold-open path stands down.
export function bootReturnLegs() {
  // The SiwA web round trip lands back here as #siwa=<id_token>&state=web.<r>
  // (siwa.go's trampoline — the fragment never reaches the server). The state
  // must match the one this tab minted before leaving for Apple; the hash is
  // cleared either way, so a reload can't replay the token.
  let siwaBooting = false; // claims the boot — the cold-open path below stands down
  {
    const m = location.hash.match(/^#siwa=([^&]*)&state=([^&]*)$/);
    if (m) {
      siwaBooting = true;
      // The pre-paint gate already put the waiting face up (html.siwa-wait) —
      // the clean card never shows.
      history.replaceState(null, "", location.pathname + location.search);
      const minted = sessionStorage.getItem("home_siwa_state") || "";
      sessionStorage.removeItem("home_siwa_state");
      // The methods step's round-trip markers (add-Apple's stashed proof, the
      // confirm-with-Apple return flag, the serialized in-progress intent) —
      // consumed exactly once, here, so a reload can't replay any of them.
      const linkMark = sessionStorage.getItem("home_siwa_link");
      const methodsReturn = !!sessionStorage.getItem("home_methods_return");
      const methodsIntent = sessionStorage.getItem("home_methods_intent") || "";
      sessionStorage.removeItem("home_siwa_link");
      sessionStorage.removeItem("home_methods_return");
      sessionStorage.removeItem("home_methods_intent");
      if (minted && decodeURIComponent(m[2]) === minted) {
        if (linkMark) finishSiwaLink(decodeURIComponent(m[1]), linkMark);
        else if (methodsIntent === "merge-apple") finishSiwaMergeProve(decodeURIComponent(m[1]));
        else finishSiwa(decodeURIComponent(m[1]), methodsReturn, methodsIntent);
      } else {
        // A state that didn't start here: straight to the signed-out card.
        finishHomeLoader({ immediate: true });
        verbs.setStatus("That Apple sign-in didn’t start here — try again.", "error");
      }
    }
  }

  // The OIDC web round trips (Google today) land as #oidc=<id_token>&state=
  // (oidc.go's provider-blind trampoline). Which door was opened — and the
  // nonce the verifier must see round-trip — rides home_oidc_state, minted
  // beside the state before departure. Same one-shot marker consumption as
  // the #siwa= leg above.
  let oidcBooting = false; // claims the boot — the cold-open path below stands down
  if (!siwaBooting) {
    const m = location.hash.match(/^#oidc=([^&]*)&state=([^&]*)$/);
    if (m) {
      oidcBooting = true;
      history.replaceState(null, "", location.pathname + location.search);
      let rec = null;
      try { rec = JSON.parse(sessionStorage.getItem("home_oidc_state") || "null"); } catch { /* mangled */ }
      sessionStorage.removeItem("home_oidc_state");
      const linkMark = sessionStorage.getItem("home_siwa_link");
      const methodsReturn = !!sessionStorage.getItem("home_methods_return");
      const methodsIntent = sessionStorage.getItem("home_methods_intent") || "";
      sessionStorage.removeItem("home_siwa_link");
      sessionStorage.removeItem("home_methods_return");
      sessionStorage.removeItem("home_methods_intent");
      if (rec && rec.state && OIDC_WEB[rec.provider] && decodeURIComponent(m[2]) === rec.state) {
        if (linkMark) finishOidcLink(rec, decodeURIComponent(m[1]), linkMark);
        else if (methodsIntent === "merge-" + rec.provider) finishOidcMergeProve(rec, decodeURIComponent(m[1]));
        else finishOidc(rec, decodeURIComponent(m[1]), methodsReturn, methodsIntent);
      } else {
        finishHomeLoader({ immediate: true });
        verbs.setStatus("That sign-in didn’t start here — try again.", "error");
      }
    }
  }

  // The code-flow return leg (GitHub) lands as #oauth=<code>&state=web.<r>
  // (github.go's GET trampoline). Same one-shot consumption; the code is
  // single-use and worthless without the server-held secret either way.
  let oauthBooting = false; // claims the boot — the cold-open path below stands down
  if (!siwaBooting && !oidcBooting) {
    const m = location.hash.match(/^#oauth=([^&]*)&state=([^&]*)$/);
    if (m) {
      oauthBooting = true;
      history.replaceState(null, "", location.pathname + location.search);
      let rec = null;
      try { rec = JSON.parse(sessionStorage.getItem("home_oidc_state") || "null"); } catch { /* mangled */ }
      sessionStorage.removeItem("home_oidc_state");
      const linkMark = sessionStorage.getItem("home_siwa_link");
      const methodsReturn = !!sessionStorage.getItem("home_methods_return");
      const methodsIntent = sessionStorage.getItem("home_methods_intent") || "";
      sessionStorage.removeItem("home_siwa_link");
      sessionStorage.removeItem("home_methods_return");
      sessionStorage.removeItem("home_methods_intent");
      if (rec && rec.state && OIDC_WEB[rec.provider] && decodeURIComponent(m[2]) === rec.state) {
        if (linkMark) finishOidcLink(rec, decodeURIComponent(m[1]), linkMark);
        else if (methodsIntent === "merge-" + rec.provider) finishOidcMergeProve(rec, decodeURIComponent(m[1]));
        else finishOidc(rec, decodeURIComponent(m[1]), methodsReturn, methodsIntent);
      } else {
        finishHomeLoader({ immediate: true });
        verbs.setStatus("That sign-in didn’t start here — try again.", "error");
      }
    }
  }

  // The mail's magic link (email.go) lands here as #email=<address>&code=<6
  // digits> — the same values the mail asks you to type, riding the fragment,
  // which never reaches any server. It runs the ordinary /api/email/verify, so
  // the code's single-use/expiry/attempt machinery is the whole story — and it
  // works in any browser, recovery-grade, exactly like typing the code. The
  // hash clears before the verify, so a reload can't rerun the (single-use
  // anyway) code.
  let emailLinkBooting = false; // claims the boot — the cold-open path below stands down
  if (!siwaBooting && !oidcBooting && !oauthBooting && location.hash.indexOf("#email=") === 0) {
    emailLinkBooting = true;
    // The pre-paint gate already put the waiting face up (html.siwa-wait) —
    // the clean card never shows.
    const m = location.hash.match(/^#email=([^&]*)&code=(\d{6})$/);
    history.replaceState(null, "", location.pathname + location.search);
    if (m) {
      finishEmailLink(decodeURIComponent(m[1]), m[2]);
    } else {
      // A mangled link (a mail client truncated it): lift to the doors.
      finishHomeLoader({ immediate: true });
      verbs.setStatus("That sign-in link didn’t work — request a fresh code.", "error");
    }
  }
  return siwaBooting || oidcBooting || oauthBooting || emailLinkBooting;
}
