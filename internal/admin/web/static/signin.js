// 🤖 The sign-in page and the "set up this device" page. Both ask the server
// for a challenge, hand it to the device, and send back what it answers.
const $ = (id) => document.getElementById(id);
const joining = "join" in document.body.dataset;
const code = location.hash.slice(1);

const toBytes = (s) => Uint8Array.from(atob(s.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));
const toText = (buf) => btoa(String.fromCharCode(...new Uint8Array(buf))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");

const WORDS = {
  link: "This link has expired or was already used. Ask for a new one.",
  refused: "Eleven admin doesn’t know this device. Ask for a link to set it up.",
  expired: "That took too long. Try again.",
  stopped: "Nothing happened. Try again when you’re ready.",
  already: "This device is already set up. Sign in instead.",
  offline: "Couldn’t reach Eleven admin. Check your connection and try again.",
  server: "Something went wrong. Try again.",
};

async function post(path, body) {
  let res;
  try {
    res = await fetch(path, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) });
  } catch {
    throw new Error("offline");
  }
  const out = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(out.error);
  return out;
}

const encode = (cred, fields) => ({
  id: cred.id, rawId: toText(cred.rawId), type: cred.type,
  response: Object.fromEntries(fields.filter((f) => cred.response[f]).map((f) => [f, toText(cred.response[f])])),
});

async function signIn() {
  const { publicKey } = await post("/api/signin/begin", {});
  publicKey.challenge = toBytes(publicKey.challenge);
  const cred = await navigator.credentials.get({ publicKey });
  await post("/api/signin/finish", encode(cred, ["clientDataJSON", "authenticatorData", "signature", "userHandle"]));
  location.replace(document.body.dataset.next);
}

async function setUp() {
  const { publicKey } = await post("/api/join/begin", { code });
  publicKey.challenge = toBytes(publicKey.challenge);
  publicKey.user.id = toBytes(publicKey.user.id);
  for (const c of publicKey.excludeCredentials ?? []) c.id = toBytes(c.id);
  const cred = await navigator.credentials.create({ publicKey });
  await post("/api/join/finish", encode(cred, ["clientDataJSON", "attestationObject"]));
  location.replace("/");
}

function say(err) {
  const name = { NotAllowedError: "stopped", AbortError: "stopped", InvalidStateError: "already" }[err.name] ?? err.message;
  // Setting up can't be refused for being a stranger: that's a fault of ours.
  $("said").textContent = (!(joining && name === "refused") && WORDS[name]) || WORDS.server;
  if (name === "already") {
    const a = document.createElement("a");
    a.href = "/signin";
    a.textContent = "Sign in";
    $("said").append(" ", a);
  }
  return name;
}

$("go").onclick = async () => {
  $("go").disabled = true;
  $("said").textContent = "";
  let dead = false;
  try {
    await (joining ? setUp() : signIn());
    return; // on the way to the next page
  } catch (err) {
    dead = say(err) === "link";
  }
  $("go").disabled = dead;
  $("go").focus(); // a disabled button drops the keyboard's place
};

// Say who the link is for before asking for anything, and say at once if the
// link is no good.
if (joining) {
  try {
    const { name } = await post("/api/join/begin", { code });
    $("hello").textContent = `Hi ${name.split(" ")[0]}`;
    $("lead").textContent = "Set up this device to open Eleven admin with Face ID, Touch ID or your screen lock.";
    $("go").disabled = false;
  } catch (err) {
    $("go").disabled = say(err) === "link";
  }
}
