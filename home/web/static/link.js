// The sign-in link landing page (link.html, served at /link). The secret
// rides the URL fragment and stays client-side: this script only reads
// location.hash to hand the untouched link to the app (custom scheme) or the
// clipboard. Nothing here talks to the server.
import { parseLinkFragment } from "./homelink.js";

const $ = (id) => document.getElementById(id);

const t = parseLinkFragment(location.hash);
if (!t) {
  $("actions").classList.add("hidden");
  $("nolink").classList.remove("hidden");
} else {
  $("open").addEventListener("click", () => {
    // Hand the whole fragment to the app on this machine. The scheme carries
    // the same #fragment shape the paste path parses (HomeLink in the apps).
    location.href = "elevenmessenger://home-link" + location.hash;
  });
  $("copy").addEventListener("click", async () => {
    try {
      await navigator.clipboard.writeText(location.href);
      $("copy").textContent = "Copied";
      setTimeout(() => ($("copy").textContent = "Copy link"), 1500);
    } catch {
      $("copy").textContent = "Copy failed — copy from the address bar";
    }
  });
}
