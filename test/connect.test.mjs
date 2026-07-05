// Connected-services core (docs/connected-services.md): the capability-grant
// crypto (sealForPub/openSealed) and the DNSimple client's read-only checks.
import http from "node:http";
import { generateUserKeypair, sealForPub, openSealed } from "../web/static/crypto.js";

function assert(cond, msg) {
  if (!cond) {
    console.error("FAIL:", msg);
    process.exit(1);
  }
}

// A grant round-trips WITH its metadata, and only the bot it was sealed to can
// open it — the whole basis for handing a bot a time-boxed capability.
async function testGrant() {
  const bot = await generateUserKeypair();
  const other = await generateUserKeypair();
  const grant = { service: "dnsimple", token: "dnsimple_scoped_abc", exp: 1893456000000 };

  const sealed = await sealForPub(bot.publicKey, grant);
  const opened = await openSealed(sealed, bot.privateKey);
  assert(
    opened.token === grant.token && opened.service === "dnsimple" && opened.exp === grant.exp,
    "grant seals/opens with its metadata intact",
  );

  let threw = false;
  try {
    await openSealed(sealed, other.privateKey);
  } catch {
    threw = true;
  }
  assert(threw, "a grant sealed to one bot can't be opened by another key");
}

// A fake DNSimple so the bot's read-only availability check is exercised without
// a real account (LCHAT_DNSIMPLE_BASE is read at import time, so import late).
function startMock() {
  const server = http.createServer((req, res) => {
    const send = (obj, code = 200) => {
      res.writeHead(code, { "content-type": "application/json" });
      res.end(JSON.stringify(obj));
    };
    if (!/^Bearer scoped_/.test(req.headers.authorization || "")) return send({ message: "Authentication failed" }, 401);
    if (req.url === "/v2/whoami") return send({ data: { account: { id: 4242 } } });
    if (req.url.startsWith("/v2/4242/domains")) return send({ data: [{ name: "one.example" }, { name: "two.example" }] });
    const m = req.url.match(/^\/v2\/4242\/registrar\/domains\/([^/]+)\/check$/);
    if (m) {
      const d = decodeURIComponent(m[1]);
      return send({ data: { domain: d, available: d === "free.example", premium: false } });
    }
    send({ message: "not found" }, 404);
  });
  return new Promise((resolve) => server.listen(0, () => resolve(server)));
}

async function testDnsimple() {
  const server = await startMock();
  process.env.LCHAT_DNSIMPLE_BASE = `http://127.0.0.1:${server.address().port}`;
  const { checkAvailability, listDomains } = await import("../agent/dnsimple.mjs");

  // /list — the wired, read-only command.
  const domains = await listDomains("scoped_tok");
  assert(domains.length === 2 && domains.includes("one.example"), "listDomains returns the account's domain names");

  const free = await checkAvailability("free.example", "scoped_tok");
  assert(free.available === true, "an unregistered domain reports available");
  const taken = await checkAvailability("taken.example", "scoped_tok");
  assert(taken.available === false, "a registered domain reports taken");

  let authThrew = false;
  try {
    await checkAvailability("free.example", "rejected");
  } catch {
    authThrew = true;
  }
  assert(authThrew, "a rejected token surfaces an error");

  let badDomain = false;
  try {
    await checkAvailability("not a domain", "scoped_tok");
  } catch {
    badDomain = true;
  }
  assert(badDomain, "a malformed domain is refused before any network call");

  server.close();
}

await testGrant();
await testDnsimple();
console.log("connect.test.mjs OK");
