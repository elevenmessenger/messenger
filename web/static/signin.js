// 🤖 /signin#<memberToken>.<teamPrivPkcs8> — both halves live only in the
// fragment. Store, scrub the URL, enter the app.
//
// With no fragment, try the dev-logins picker (the Rails app's
// sessions/_dev_logins affordance): demo servers started with
// JELLY_DEV_LOGINS=1 serve their members' fragments for one-click sign-in.
// Production teams 404 here and fall back to the ask-for-a-link message.
import { saveSession } from "./api.js";
import { openWithPassword } from "./crypto.js";

const status = document.getElementById("signin-status");

function enter(session) {
  saveSession(session);
  history.replaceState(null, "", "/signin"); // drop any fragment before navigating
  // Return to the deep link that bounced us here, if any.
  const next = sessionStorage.getItem("jelly_next") || "/";
  sessionStorage.removeItem("jelly_next");
  location.replace(next.startsWith("/") && !next.startsWith("//") ? next : "/");
}

function signInWith(frag) {
  const dot = frag.indexOf(".");
  if (dot < 1) {
    // Token-only link: server-key mode, where /api/boot hands authenticated
    // members the team key instead of the fragment carrying it.
    if (frag.length < 16) return false;
    enter({ token: frag, priv: "" });
    return true;
  }
  enter({ token: frag.slice(0, dot), priv: frag.slice(dot + 1) });
  return true;
}

// Email + password: fetch the wrapped credential blob, unwrap it HERE — the
// password never leaves this page, a wrong one just fails the GCM tag.
const pwForm = document.getElementById("pw-form");
pwForm.addEventListener("submit", async (e) => {
  e.preventDefault();
  const btn = pwForm.querySelector("button");
  btn.disabled = true;
  const fail = (msg) => { status.textContent = msg; btn.disabled = false; };
  try {
    const resp = await fetch("/api/signin/password", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ email: document.getElementById("pw-email").value.trim() }),
    });
    if (!resp.ok) {
      fail(resp.status === 404
        ? "No password sign-in for that address — use a sign-in link (and set a password under Profile)."
        : (await resp.text()).trim());
      return;
    }
    const { wrapped } = await resp.json();
    let creds;
    try {
      creds = await openWithPassword(document.getElementById("pw-password").value, wrapped);
    } catch {
      fail("Wrong password.");
      return;
    }
    enter({ token: creds.token, priv: creds.priv });
  } catch (err) {
    fail("Sign-in failed: " + err.message);
  }
});

async function offerDevLogins() {
  let data;
  try {
    const resp = await fetch("/api/dev/logins");
    if (!resp.ok) return false;
    data = await resp.json();
  } catch {
    return false;
  }
  if (!data.logins?.length) return false;
  status.textContent = "";
  const box = document.getElementById("dev-logins");
  box.hidden = false;
  const h = document.createElement("h2");
  h.textContent = "Dev logins";
  const team = document.createElement("p");
  team.className = "fine";
  team.textContent = `${data.team} — demo team, one click each. Not available outside dev.`;
  box.append(h, team);
  for (const l of data.logins) {
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = "dev-login";
    const name = document.createElement("strong");
    name.textContent = (l.role === "owner" ? "👑 " : "") + l.name;
    const detail = document.createElement("span");
    detail.textContent = ` ${l.email} · ${l.role}`;
    btn.append(name, detail);
    btn.addEventListener("click", () => signInWith(l.fragment));
    box.append(btn);
  }
  return true;
}

const frag = location.hash.slice(1);
if (frag) {
  if (!signInWith(frag)) status.textContent = "This sign-in link is missing its credentials.";
} else {
  pwForm.hidden = false;
  status.textContent = "Checking for dev logins…";
  offerDevLogins().then((shown) => {
    if (!shown) status.textContent = "Sign in below, or use a sign-in link.";
  });
}
