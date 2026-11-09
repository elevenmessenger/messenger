// 🤖 The in-app-browser sniff behind the join page's "Open this in Safari"
// card (web/static/inappbrowser.js).
import assert from "node:assert/strict";
import { inAppBrowser, realBrowser } from "../web/static/inappbrowser.js";

const IG = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 Instagram 330.0.3.20.92 (iPhone14,5; iOS 17_5; en_IE; en; scale=3.00; 1170x2532; 603108367)";
const FB = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 [FBAN/FBIOS;FBAV/470.0.0.40.98;FBBV/600000000;FBDV/iPhone14,5;FBMD/iPhone;FBSN/iOS;FBSV/17.5;FBSS/3;FBID/phone;FBLC/en_GB;FBOP/5]";
const MSGR = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 [FBAN/MessengerForiOS;FBAV/460.0.0.36.109;FBBV/1;FBDV/iPhone14,5;FBMD/iPhone;FBSN/iOS;FBSV/17.5]";
const TT = "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 Chrome/124.0.0.0 Mobile Safari/537.36 trill_340302 BytedanceWebview/d8a21c6";
const LI = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 [LinkedInApp]/9.29.8970";
const SAFARI = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1";
const CHROME = "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Mobile Safari/537.36";
const MAC = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15";

assert.equal(inAppBrowser(IG), "Instagram");
assert.equal(inAppBrowser(FB), "Facebook");
assert.equal(inAppBrowser(MSGR), "Messenger");
assert.equal(inAppBrowser(TT), "TikTok");
assert.equal(inAppBrowser(LI), "LinkedIn");
for (const ua of [SAFARI, CHROME, MAC, "", undefined]) assert.equal(inAppBrowser(ua), "", String(ua));

assert.equal(realBrowser(IG), "Safari");
assert.equal(realBrowser(TT), "Chrome");
assert.equal(realBrowser(MAC), "your browser");

console.log("inappbrowser: ALL PASSED");
