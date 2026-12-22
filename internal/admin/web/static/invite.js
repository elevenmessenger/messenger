// 🤖 The "Invite someone" form: the preview, sending, and the link. The words
// in the preview match the email home sends (home/invitesend.go).
const $ = (id) => document.getElementById(id);
const days = () => $("i-days").selectedOptions[0].textContent;

function preview() {
  const name = $("i-name").value.trim();
  $("p-title").textContent = name ? `${name}, you’re invited to start a space on Eleven` : "You’re invited to start a space on Eleven";
  $("p-note").textContent = $("i-note").value.trim();
  $("p-fine").textContent = `This link is just for you. It works for ${days()}. If you weren’t expecting it, you can ignore this email.`;
}

const WORDS = {
  name: "Check their first name.",
  email: "Check their email address.",
  bad_request: "Something in the form isn’t right. Check it and try again.",
  daily_limit: "That’s all of today’s invitations. Try again tomorrow.",
  not_sent: "The email couldn’t be sent. Check the address, or get a link instead.",
  unclear: "Something went wrong, and it may have been sent. Check with them before trying again.",
  offline: "Couldn’t reach Eleven admin. Check your connection and try again.",
  server: "Something went wrong. Try again.",
};

async function ask(email) {
  let res;
  try {
    res = await fetch("/api/invitations", { method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ name: $("i-name").value, email, note: $("i-note").value, days: Number($("i-days").value) }) });
  } catch {
    return { error: "offline" };
  }
  if (res.redirected) { // signed out meanwhile
    location.assign("/signin?next=/invitations/new");
    return new Promise(() => {});
  }
  return res.json().catch(() => ({ error: "server" }));
}

async function go(email, done) {
  const name = $("i-name").value.trim();
  const pressed = document.activeElement;
  $("send").disabled = $("link").disabled = true;
  $("made").hidden = true;
  $("said").textContent = "Just a moment…";
  const out = await ask(email);
  $("send").disabled = $("link").disabled = false;
  pressed.focus(); // a disabled button drops the keyboard's place
  $("said").textContent = out.error ? WORDS[out.error] ?? WORDS.server : done(out, name);
}

$("form").oninput = preview;
$("form").onsubmit = (e) => {
  e.preventDefault();
  const email = $("i-mail").value.trim();
  if (!email) {
    $("said").textContent = "Add their email address, or get a link instead.";
    $("i-mail").focus();
    return;
  }
  go(email, (_, name) => {
    $("i-name").value = $("i-mail").value = "";
    preview();
    return `${name}’s invitation is on its way.`;
  });
};
$("link").onclick = () => {
  if (!$("i-name").reportValidity()) return;
  go("", (out, name) => {
    $("made-link").value = out.link;
    $("made").hidden = false;
    return `This link is for ${name} only. You won’t see it here again.`;
  });
};
$("copy").onclick = async () => {
  $("made-link").select();
  try {
    await navigator.clipboard.writeText($("made-link").value);
    $("said").textContent = "Link copied.";
  } catch {
    $("said").textContent = "Copy the selected link.";
  }
};
preview();
