// 🤖 lockedscreen.js: what a locked browser shows (mockup 11), as pure
// functions. One message, one button, one quiet link; everything else is in the
// sheet behind the link (homelockedout.js). homedevices.js paints it. The apps
// follow the same rules in LChatCore's LockedScreen.swift (all but `tried`, so
// far), and home/test/lockedscreen.test.mjs is LockedScreenTests.swift's twin.
import { lt } from "./lockoutcopy.js";

// The button: retry | passkey | device | askAgain | phrase | codesMatch.
// The link: phraseOrOther | otherWays | noDevice | lostPhrase | codesDontMatch.
export const MAIN_WORDS = {
  retry: "Try again",
  passkey: "Unlock with your passkey",
  device: "Unlock from another device",
  askAgain: "Ask again",
  phrase: lt("out.phrase"),
  codesMatch: "They match",
};
export const LINK_WORDS = {
  phraseOrOther: lt("locked.phrase"),
  otherWays: "Other ways to unlock",
  noDevice: lt("out.link"),
  lostPhrase: lt("out.lost"),
  codesDontMatch: "They don’t match",
};
const LOCKED_LINE = "Your spaces are locked in this browser. Unlock them once and it’ll remember.";
const TRIED_LINE = { noKey: lt("locked.why.noKey"), wrongKey: lt("locked.why.wrongKey") };
const CHECKING = "Checking your spaces…";
const FAILED = "Eleven couldn’t check your spaces just now. You may be offline.";

// `ways` is waysBack's answer (lockedout.js). All false means the read didn't
// answer, or there's a key this page is too old to know: never "no way in".
const unread = (w) => !w.phrase && !w.passkey && !w.device && !w.fresh && !w.lost;

// lead: the best way in this account has. A saved key (one tap), then another
// device, then a phrase. With nothing known, another device: every account
// starts with one. `tried`: a saved key was used here and couldn't open the list,
// because it has no key to it ("noKey") or one that doesn't work here
// ("wrongKey"). That one isn't led with again. It stays in the sheet.
export function lead(ways, tried = "") {
  return ways.passkey && tried !== "wrongKey" ? "passkey" : ways.phrase && !ways.device ? "phrase" : "device";
}

// The link answers the button: when the button needs another device, it says
// what to do without one, and names the phrase when there is one ("Unlock from
// another device" alone read as the only way in: David, 2026-12).
function linkFor(main, ways) {
  if (main === "phrase") return ways.passkey ? "otherWays" : "lostPhrase";
  if (main === "passkey" || unread(ways)) return "otherWays"; // a failed read never hides a way in
  return ways.phrase ? "phraseOrOther" : ways.passkey ? "otherWays" : "noDevice";
}

// lockedScreen: `ways` is null while they're being read, `failed` when the list
// couldn't be fetched, `tried` as in lead, `nd` the request to another device (approvals.js
// newDeviceStep) and `words` its heading and line (requesterCopy). `hinted`: a
// minute has gone by with no answer.
export function lockedScreen({ ways = null, failed = false, tried = "", nd = { phase: "idle" }, words = { title: "", line: "" }, hinted = false }) {
  const s = { title: lt("locked.title"), line: "", code: "", waiting: false, main: "", link: "" };
  const known = ways || {};
  switch (nd.phase) {
    case "waiting":
      // One message at a time: after a minute the hint takes the line's place.
      return { ...s, title: words.title, line: hinted ? lt("out.hint") : words.line, waiting: true, link: linkFor("device", known) };
    case "comparing":
      return nd.confirmed
        ? { ...s, title: words.title, line: words.line, code: nd.code, waiting: true, link: linkFor("device", known) }
        : { ...s, title: words.title, line: words.line, code: nd.code, main: "codesMatch", link: "codesDontMatch" };
    case "claiming": // a second or two, and nothing to choose
      return { ...s, line: words.title, waiting: true };
    default:
  }
  // Nothing works without a connection, so there's no link: it would only lead
  // somewhere else that can't.
  if (failed) return { ...s, line: FAILED, main: "retry" };
  if (!ways) return { ...s, line: CHECKING, waiting: true };
  // The last request's closing line ("said no", "ran out"), and Ask again.
  if (words.line) return { ...s, line: words.line, main: "askAgain", link: linkFor("device", ways) };
  const main = lead(ways, tried);
  return { ...s, line: TRIED_LINE[tried] || LOCKED_LINE, main, link: linkFor(main, ways) };
}

// otherWays: what the sheet lists for this account. `main` is the way already
// on the button, so it isn't listed again; `note` is said at the top when
// nothing here opens the spaces.
export function otherWays(ways, main) {
  const w = ways || {}, all = unread(w);
  const o = {
    phrase: (!!w.phrase || all) && main !== "phrase",
    passkey: (!!w.passkey || all) && main !== "passkey",
    device: !!w.device && main !== "device" && main !== "askAgain",
    fresh: !!(w.fresh || w.lost),
    note: "",
  };
  if (!o.phrase && !o.passkey && !o.device && main !== "passkey") {
    o.note = lt(main === "phrase" ? "ways.sub.phrase" : "out.sub");
  }
  return o;
}
