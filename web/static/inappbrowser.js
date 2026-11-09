// 🤖 In-app browsers — the web views Instagram, Facebook, TikTok and friends
// open links in. Joining there goes wrong quietly (onboarding review P1-17):
// the invite secret gets parked in a cookie jar the person never sees again,
// switching to the real browser mid-sign-in loses it ("This link is missing
// its secret"), Google refuses to sign in inside embedded views, and
// passkeys often fail. So the join page spots them BEFORE touching the
// invite and asks the person to open the link in their real browser.
//
// Pure (Node-tested: test/inappbrowser.test.mjs). User-agent sniffing is
// the only signal these views give; the list is the ones that mark
// themselves. WhatsApp, iMessage and X open links in the system browser
// view on iOS (real Safari underneath), so they aren't listed.

// inAppBrowser names the app whose built-in browser this is, or "".
export function inAppBrowser(ua) {
  ua = ua || "";
  if (/Instagram/.test(ua)) return "Instagram";
  if (/\bFBAN\/|\bFBAV\/|FB_IAB|FBIOS/.test(ua)) {
    return /FBAN\/(MessengerForiOS|Orca)|Messenger/.test(ua) ? "Messenger" : "Facebook";
  }
  if (/musical_ly|BytedanceWebview|TikTok/i.test(ua)) return "TikTok";
  if (/LinkedInApp/.test(ua)) return "LinkedIn";
  if (/Snapchat/.test(ua)) return "Snapchat";
  if (/\bLine\/\d/.test(ua)) return "LINE";
  return "";
}

// realBrowser is what to send them to: the platform's own browser.
export function realBrowser(ua) {
  ua = ua || "";
  if (/iPhone|iPad|iPod/.test(ua)) return "Safari";
  if (/Android/.test(ua)) return "Chrome";
  return "your browser";
}
