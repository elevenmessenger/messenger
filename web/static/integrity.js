// 🤖 integrity.js — client-side tamper-evidence: verify the instance's signed
// checkpoint chain and gossip chain heads between members inside E2EE traffic
// (docs/tamper-evidence.md, #573 slice 2).
//
// The shell polls GET /api/checkpoints, verifies each new checkpoint (Ed25519
// signature where WebCrypto supports it, chain-hash recomputation and linkage
// always), and remembers the verified head. Outgoing messages carry that head
// as a tiny `_ckpt` field inside the encrypted payload — the host can't read
// it, so it can't strip it selectively. Incoming gossip is compared against
// our own view: same seq with a different chain is a FORK (the host showed two
// members different histories); a head newer than anything the server will
// show us within a grace period is WITHHOLDING. Detection only in this slice —
// alerts are recorded and surfaced via /integrity, never a scary banner (that
// UX needs its own design pass).
//
// Pure functions up top (unit-tested in Node, test/integrity.test.mjs); the
// stateful monitor below takes storage/fetch as plain objects so tests can
// inject fakes. Wire-format constants mirror checkpoint.go — the Go test
// vectors pin them on both sides.

const CHAIN_DOMAIN = "lchat-ckpt-chain\n";

// How long a gossiped head may stay ahead of everything the server shows us
// before we call it withholding. Generous: the sweep runs every 5 minutes.
export const AHEAD_GRACE_MS = 15 * 60 * 1000;

const HIST_KEEP = 64; // (seqTo -> chain) pairs kept for comparing old gossip
const ALERTS_KEEP = 20;

async function sha256hex(str) {
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(str));
  return [...new Uint8Array(d)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

// chainHashHex mirrors checkpoint.go's chainHash — a checkpoint's commitment
// to its predecessor. prev is "" for the genesis checkpoint.
export function chainHashHex(prev, root, seqTo) {
  return sha256hex(CHAIN_DOMAIN + prev + "\n" + root + "\n" + String(seqTo));
}

function stdB64ToBytes(b64) {
  const bin = atob(b64);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

// ed25519Verifier returns a verify(payloadStr, sigB64) function, or null when
// this browser's WebCrypto has no Ed25519 — hash and linkage checks still run,
// signatures are just recorded as unverified (see /integrity's report).
export async function ed25519Verifier(pubB64) {
  try {
    const key = await crypto.subtle.importKey("raw", stdB64ToBytes(pubB64), { name: "Ed25519" }, false, ["verify"]);
    return async (payloadStr, sigB64) =>
      crypto.subtle.verify("Ed25519", key, stdB64ToBytes(sigB64), new TextEncoder().encode(payloadStr));
  } catch {
    return null;
  }
}

// verifyCheckpointPage walks one page of served checkpoints, extending prior
// (the last verified head, or null on first sync). Returns the new head, the
// (seqTo -> chain) pairs verified, and any alerts. Verification stops at the
// first bad checkpoint — nothing after a broken link can be trusted.
export async function verifyCheckpointPage({ checkpoints, publicKey, prior, verify }) {
  const alerts = [];
  const hist = [];
  let head = prior || null;
  for (const cp of checkpoints) {
    let wrapper, payload;
    try {
      wrapper = JSON.parse(cp.signed);
      payload = JSON.parse(new TextDecoder().decode(stdB64ToBytes(wrapper.payload)));
    } catch {
      alerts.push({ kind: "malformed", id: cp.id });
      break;
    }
    if (verify && !(await verify(wrapper.payload, wrapper.sig))) {
      alerts.push({ kind: "bad-signature", id: cp.id });
      break;
    }
    if (payload.pub !== publicKey) {
      // A key change is a legitimate-but-investigable event (restore from a
      // pre-key backup, deliberate rotation) — never advance past it silently.
      alerts.push({ kind: "key-change", id: cp.id, seqTo: payload.seq_to });
      break;
    }
    if ((await chainHashHex(payload.prev_chain, payload.root, payload.seq_to)) !== payload.chain) {
      alerts.push({ kind: "bad-chain-hash", id: cp.id });
      break;
    }
    if (payload.prev_chain !== (head ? head.chain : "")) {
      alerts.push({ kind: "broken-link", id: cp.id, seqTo: payload.seq_to });
      break;
    }
    if (head && payload.seq_from !== head.seqTo + 1) {
      alerts.push({ kind: "gap", id: cp.id, seqFrom: payload.seq_from, after: head.seqTo });
      break;
    }
    if (cp.seq_to !== payload.seq_to || cp.chain !== payload.chain) {
      alerts.push({ kind: "row-drift", id: cp.id });
      break;
    }
    head = { id: cp.id, seqTo: payload.seq_to, chain: payload.chain };
    hist.push([payload.seq_to, payload.chain]);
  }
  return { head, hist, alerts };
}

// gossipVerdict compares a peer's gossiped head [seqTo, chain] against our
// verified head + bounded history. "fork" is the alarm: the host showed the
// peer a different history for a range we've verified.
export function gossipVerdict(head, hist, gossip) {
  if (!Array.isArray(gossip) || gossip.length !== 2) return "none";
  const [s, c] = gossip;
  if (!head || typeof s !== "number" || typeof c !== "string") return head ? "none" : "no-head";
  if (s === head.seqTo) return c === head.chain ? "match" : "fork";
  if (s > head.seqTo) return "ahead";
  const ours = hist.find((h) => h[0] === s);
  if (!ours) return "unknown-old"; // beyond our kept window — no verdict
  return ours[1] === c ? "match" : "fork";
}

// createIntegrity wires the pure core to storage + network. `store` is any
// object with getItem/setItem (localStorage in the shell, a Map-backed fake in
// tests); `fetchPage(afterID)` returns the parsed /api/checkpoints response;
// `now()` defaults to Date.now. The shell calls poll() on connect + a slow
// interval, gossipOut() when sending, gossipIn() when receiving.
export function createIntegrity({ store, fetchPage, now = () => Date.now(), key = "lchat_ckpt" }) {
  const load = () => {
    try {
      return JSON.parse(store.getItem(key) || "null") || { v: 1, head: null, hist: [], alerts: [], stats: {} };
    } catch {
      return { v: 1, head: null, hist: [], alerts: [], stats: {} };
    }
  };
  const save = (st) => store.setItem(key, JSON.stringify(st));
  const addAlert = (st, a) => {
    // One alert per (kind, seqTo/id) — a persistent condition must not spam.
    if (st.alerts.some((x) => x.kind === a.kind && x.seqTo === a.seqTo && x.id === a.id)) return;
    st.alerts = st.alerts.slice(-(ALERTS_KEEP - 1)).concat([{ ...a, at: now() }]);
    console.warn("integrity:", a.kind, a);
  };

  return {
    // poll fetches everything past our head and verifies it. The first page
    // re-fetches the head row itself (after = head.id - 1) so a served chain
    // that no longer contains our verified head — a rollback — is caught, not
    // mistaken for silence. Network failures are silent (next poll retries);
    // verification failures alert and stop.
    async poll() {
      const st = load();
      let pages = 0;
      let first = true;
      try {
        while (pages++ < 50) {
          let r;
          try {
            r = await fetchPage(st.head ? st.head.id - (first ? 1 : 0) : 0);
          } catch {
            return; // offline — nothing to conclude
          }
          if (!r || !Array.isArray(r.checkpoints)) return;
          const rawLen = r.checkpoints.length;
          let cps = r.checkpoints;
          if (st.head && first) {
            const mine = cps.find((c) => c.id === st.head.id);
            if (!mine || mine.seq_to !== st.head.seqTo || mine.chain !== st.head.chain) {
              addAlert(st, { kind: "rollback", id: st.head.id, seqTo: st.head.seqTo });
              return;
            }
            cps = cps.filter((c) => c.id > st.head.id);
          }
          first = false;
          if (st.pub && r.public_key && r.public_key !== st.pub) {
            addAlert(st, { kind: "key-change", id: 0 });
            return;
          }
          if (!st.pub && r.public_key) st.pub = r.public_key;
          if (st.sigOk === undefined && st.pub) st.sigOk = !!(await ed25519Verifier(st.pub));
          if (cps.length) {
            const verify = st.sigOk ? await ed25519Verifier(st.pub) : null;
            const out = await verifyCheckpointPage({
              checkpoints: cps, publicKey: st.pub, prior: st.head, verify,
            });
            for (const a of out.alerts) addAlert(st, a);
            if (out.head) st.head = out.head;
            st.hist = st.hist.concat(out.hist).slice(-HIST_KEEP);
            if (out.alerts.length) return;
          }
          if (rawLen < 100) break; // server page size — a full page may have more
        }
        // A pending "ahead" gossip resolves once our verified head reaches its
        // seq (matching or forking); past the grace window unresolved, the
        // server is withholding from us what a peer already verified.
        if (st.pending && st.head && st.head.seqTo >= st.pending.s) {
          const ours = st.hist.find((h) => h[0] === st.pending.s);
          if (ours && ours[1] !== st.pending.c) addAlert(st, { kind: "gossip-fork", seqTo: st.pending.s });
          st.pending = null;
        } else if (st.pending && now() - st.pending.at > AHEAD_GRACE_MS) {
          addAlert(st, { kind: "withheld", seqTo: st.pending.s });
          st.pending = null;
        }
        st.stats.lastPollAt = now();
      } finally {
        save(st);
      }
    },

    // gossipOut returns the `_ckpt` value for an outgoing payload (or null
    // before the first verified head).
    gossipOut() {
      const st = load();
      return st.head ? [st.head.seqTo, st.head.chain] : null;
    },

    // gossipIn folds a peer's `_ckpt` from a decrypted incoming payload.
    gossipIn(gossip) {
      const st = load();
      const v = gossipVerdict(st.head, st.hist, gossip);
      st.stats.gossipSeen = (st.stats.gossipSeen || 0) + 1;
      if (v === "match") st.stats.gossipMatch = (st.stats.gossipMatch || 0) + 1;
      if (v === "fork") addAlert(st, { kind: "gossip-fork", seqTo: gossip[0] });
      if (v === "ahead" && !st.pending) st.pending = { s: gossip[0], c: gossip[1], at: now() };
      save(st);
      return v;
    },

    // state powers the /integrity command's private reply.
    state() {
      return load();
    },
  };
}
