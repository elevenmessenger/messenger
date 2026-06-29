#!/usr/bin/env node
// lchat-post — post a message to an lchat instance from outside the browser
// (bots, cron, CI, webhooks) while keeping the server blind.
//
// The encryption happens HERE, in the caller's trust domain: we hold the group
// key (carried in a secret link's #fragment), AES-GCM-encrypt the payload with
// the exact same crypto.js the browser uses, and POST only the ciphertext blob
// to POST /api/messages. The group key never reaches the server, so the
// end-to-end guarantee — "compromise the server, get nothing" — is preserved.
//
// Usage:
//   lchat-post --link "https://chat.example.com/join/TOKEN#k=KEY" "hello"
//   echo "deploy finished" | lchat-post --link "$LCHAT_LINK" --name CI
//   LCHAT_LINK=… lchat-post "hello"                 # link via env
//   lchat-post --host https://h --token T --key K "hi"   # split form
//
// Config (flags win over env):
//   --link  / LCHAT_LINK    full secret link: <origin>/join/<token>#k=<key>
//   --host  / LCHAT_HOST    instance origin (split form)
//   --token / LCHAT_TOKEN   invite token  (split form)
//   --key   / LCHAT_KEY     base64url AES key (split form)
//   --name  / LCHAT_NAME    screen name shown in chat (default: "bot")
//   --type  / LCHAT_TYPE    payload kind (default: "chat"); a client only
//                           renders kinds it accepts — see web/static/message.js
//
// Text comes from the positional args, or from stdin if none are given.

import { importKey, encrypt } from "../web/static/crypto.js";
import { MESSAGE_TYPE_CHAT } from "../web/static/message.js";

function parseArgs(argv) {
  const opts = {};
  const rest = [];
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--link" || a === "--host" || a === "--token" || a === "--key" || a === "--name" || a === "--type") {
      opts[a.slice(2)] = argv[++i];
    } else if (a === "-h" || a === "--help") {
      opts.help = true;
    } else {
      rest.push(a);
    }
  }
  return { opts, rest };
}

// A secret link packs everything we need: origin (where to POST), the token
// (path), and the key (#fragment). Pull them apart the way the browser does.
function fromLink(link) {
  const u = new URL(link);
  const token = u.pathname.replace(/^\/join\//, "").replace(/\/$/, "");
  const key = new URLSearchParams(u.hash.replace(/^#/, "")).get("k");
  return { host: u.origin, token, key };
}

async function readStdin() {
  const chunks = [];
  for await (const c of process.stdin) chunks.push(c);
  return Buffer.concat(chunks).toString("utf8");
}

async function main() {
  const { opts, rest } = parseArgs(process.argv.slice(2));
  if (opts.help) {
    process.stdout.write(
      "lchat-post — post an encrypted message to an lchat instance\n" +
      "  lchat-post --link <secret-link> [--name NAME] [--type KIND] [text]\n" +
      "  echo text | lchat-post --link <secret-link>\n"
    );
    return;
  }

  let host = opts.host || process.env.LCHAT_HOST;
  let token = opts.token || process.env.LCHAT_TOKEN;
  let key = opts.key || process.env.LCHAT_KEY;
  const link = opts.link || process.env.LCHAT_LINK;
  if (link) ({ host, token, key } = fromLink(link));
  const name = opts.name || process.env.LCHAT_NAME || "bot";
  const type = opts.type || process.env.LCHAT_TYPE || MESSAGE_TYPE_CHAT;

  if (!host || !token || !key) {
    throw new Error("need a --link, or all of --host/--token/--key (or the LCHAT_* env vars)");
  }

  const text = (rest.length ? rest.join(" ") : await readStdin()).trim();
  if (!text) throw new Error("nothing to post (empty text)");

  // Identical shape and crypto to the browser composer. `type` defaults to
  // "chat" so other clients render it normally; override it to emit a different
  // payload kind (a client only renders kinds it accepts — see message.js). ts
  // is the local clock in ms.
  const payload = { type, name, text, ts: Date.now() };
  const cryptoKey = await importKey(key);
  const blob = await encrypt(cryptoKey, payload);

  const url = `${host.replace(/\/$/, "")}/api/messages?token=${encodeURIComponent(token)}`;
  const res = await fetch(url, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ blob }),
  });
  if (!res.ok) {
    const detail = await res.text().catch(() => "");
    throw new Error(`server returned ${res.status}: ${detail.trim() || res.statusText}`);
  }
  const { id } = await res.json();
  process.stderr.write(`posted message #${id}\n`);
}

main().catch((e) => {
  process.stderr.write(`lchat-post: ${e.message}\n`);
  process.exit(1);
});
