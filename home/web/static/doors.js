// 🤖 doors.js — the sign-in door vocabulary shared by the home page (home.js)
// and the enroll card (enroll.js): the provider client ids (public
// identifiers), the authorize-URL builders for the navigating doors, and the
// which-door-leads choice. One copy, so the two cards can't drift — the page
// that imports this owns everything stateful (markers, finishers, UI).
//
// State prefixes: a state minted here starts "web." (home page) or
// "web-enroll." (the enroll card) — home's /siwa/return and /oidc/return
// trampolines route the return fragment to the matching page (webReturnPage
// in oidc.go); anything else bounces to the native apps' custom scheme.

// Like Apple's client id, a provider's is a public identifier and lives here
// in code. GitHub's is per-instance (separate OAuth apps per home server), so
// it rides each page as a meta tag instead.
export const GOOGLE_CLIENT_ID =
  "981276018948-b4cr3ctqi6cr9e8rs2fmqouip1hmd9iq.apps.googleusercontent.com";
export const MICROSOFT_CLIENT_ID = "25874cf3-213c-4124-9641-65de8a513787";

// The per-instance GitHub client id from the page's meta tag; empty when the
// door is dark (no tag, or the placeholder an unconfigured server leaves).
export function githubClientId() {
  const c = (document.querySelector('meta[name="github-client-id"]') || {}).content || "";
  return c && c !== "__GITHUB_CLIENT_ID__" ? c : "";
}

// platformDefault picks the door for a browser with no last-used marker: the
// OS vendor's account, since that's the one a person most likely holds.
// userAgentData.platform where it exists (Chromium); navigator.platform + UA
// as the fallback (Safari/Firefox — iPadOS reports "MacIntel", which still
// reads apple). A platform whose door is dark falls through to email-first.
export function platformDefault(doors) {
  const hints = ((navigator.userAgentData && navigator.userAgentData.platform) ||
    navigator.platform || "") + " " + navigator.userAgent;
  const door =
    /Mac|iPhone|iPad|iPod|iOS/i.test(hints) ? "apple" :
    /Android|CrOS|Chrome OS/i.test(hints) ? "google" :
    /Windows|Win32|Win64/i.test(hints) ? "microsoft" : // never bare /Win/ — "Darwin" contains it
    "email";
  return doors[door] ? door : "email";
}

// primaryDoor: last-used wins, else the platform default. The marker only
// counts when it names a LIVE door — a value from a newer build must not
// compose a door that isn't here.
export function primaryDoor(doors) {
  let last = "";
  try { last = localStorage.getItem("home_last_signin") || ""; } catch { /* no storage — platform default */ }
  return doors[last] ? last : platformDefault(doors);
}

// The Apple web flow's authorize URL (the Services ID — home.js and the Mac
// app use the same). No scopes: we want no name and no email; home only
// needs the token's subject. The web flow carries no nonce binding, so
// verify posts an empty nonce (server-optional).
export function appleAuthorizeURL(state) {
  return "https://appleid.apple.com/auth/authorize" +
    "?client_id=com.elevenmessenger.signin" +
    "&redirect_uri=" + encodeURIComponent(location.origin + "/siwa/return") +
    "&response_type=code%20id_token" +
    "&response_mode=form_post" +
    "&state=" + encodeURIComponent(state);
}

// The web-flow provider table: everything that differs between the three
// navigating non-Apple doors — display copy, the verify endpoint, and the
// authorize URL. Google/Microsoft run the OIDC id_token form_post flow;
// GitHub is the code-exchange flow (no nonce; the server holds the secret
// and answers the same contract — github.go).
export const OIDC_WEB = {
  github: {
    display: "GitHub",
    verify: "/api/oidc/github/verify",
    // Code flow, not OIDC: no nonce; the server exchanges the code with
    // the secret it holds (github.go) and answers the same contract.
    payload: (cred) => ({ code: cred }),
    authorize: (st) => "https://github.com/login/oauth/authorize" +
      "?client_id=" + encodeURIComponent(githubClientId()) +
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
