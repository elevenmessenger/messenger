// OAuth redirect landing (docs/connected-services.md). The provider redirects
// here with a one-time ?code (and ?state). We hand it back to the app window that
// started the flow — which alone holds the PKCE verifier — via postMessage, then
// close. This page holds no secret and never does the token exchange.
(function () {
  var q = new URLSearchParams(location.search);
  var msg = { source: "lchat-oauth", code: q.get("code"), state: q.get("state"), error: q.get("error") };
  try {
    if (window.opener) window.opener.postMessage(msg, location.origin);
  } catch (e) {}
  window.close();
})();
