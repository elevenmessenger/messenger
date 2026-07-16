// 🤖 /signin#<memberToken>.<teamPrivPkcs8> — both halves live only in the
// fragment. Store, scrub the URL, enter the app.
import { saveSession } from "./api.js";

const status = document.getElementById("signin-status");
const frag = location.hash.slice(1);
const dot = frag.indexOf(".");
if (dot < 1) {
  status.textContent = "This sign-in link is missing its credentials.";
} else {
  const token = frag.slice(0, dot);
  const priv = frag.slice(dot + 1);
  saveSession({ token, priv });
  history.replaceState(null, "", "/signin"); // drop the fragment before navigating
  location.replace("/");
}
