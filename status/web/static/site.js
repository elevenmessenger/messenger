// 🤖 eleven-status: the little the pages do in the browser. Every page works
// without it: filters are plain GET forms with a Show button, and this only
// makes a changed select or checkbox apply at once (hiding the button), the
// carbon units switch, and the "More" menu close on Escape or an outside
// click. No content is ever built from strings here.
(function () {
  "use strict";
  document.documentElement.classList.add("js");

  // The old prompts page addressed a session as prompts.html#s=<id>. The
  // redirect keeps the fragment, so send it on to the session's own page.
  if (location.pathname === "/prompts") {
    var m = /^#s=([A-Za-z0-9._-]{1,80})$/.exec(location.hash);
    if (m) location.replace("/prompts/s/" + encodeURIComponent(m[1]));
  }

  document.addEventListener("DOMContentLoaded", function () {
    document.querySelectorAll("form.filters [data-autosubmit]").forEach(function (el) {
      el.addEventListener("change", function () { el.form.requestSubmit(); });
    });

    var units = document.getElementById("units");
    if (units) {
      var apply = function (u) {
        units.querySelectorAll("button").forEach(function (b) { b.setAttribute("aria-pressed", String(b.dataset.u === u)); });
        document.documentElement.classList.toggle("imperial", u === "i");
        try { localStorage.setItem("status-units", u); } catch (e) { /* private mode */ }
      };
      units.addEventListener("click", function (e) {
        var b = e.target.closest("button");
        if (b) apply(b.dataset.u);
      });
      var saved = null;
      try { saved = localStorage.getItem("status-units"); } catch (e) { /* private mode */ }
      if (saved === "i") apply("i");
    }

    var more = document.querySelector(".site details");
    if (more) {
      document.addEventListener("keydown", function (e) {
        if (e.key === "Escape" && more.open) { more.open = false; more.querySelector("summary").focus(); }
      });
      document.addEventListener("click", function (e) {
        if (more.open && !more.contains(e.target)) more.open = false;
      });
    }
  });
})();
