// 🤖 warnonce.js: an admin's warning about a report goes once, however often
// "Send" has to be pressed. Sending it, writing down that it was sent, and
// closing the report are three requests, and any of them can fail on its own.
// Pure, so it can be tested (test/warnonce.test.mjs); peoplebridge.js has the
// requests.
//
// What's kept is for this tab, and outlasts a reload: for each report, the
// person, the chat, the sealed message, and how far it got. Never the words.
const KEPT = "lchat_warned";

// send(note) resolves to "sent", "refused" (it certainly wasn't stored) or
// "unknown" (no answer came back). there(note) says whether that very message
// is in the chat: true, false, or null when that couldn't be read.
export function createWarnOnce({ storage, seal, send, there, record }) {
  let memory = {}; // when the tab can't store anything
  const all = () => {
    try { return JSON.parse(storage.getItem(KEPT) || "null") || memory; } catch { return memory; }
  };
  const keep = (id, note) => {
    memory = { ...all(), [id]: note };
    if (!note) delete memory[id];
    try { storage.setItem(KEPT, JSON.stringify(memory)); } catch {}
  };

  async function run(report, uid, words) {
    let note = all()[report];
    if (note && !note.sent) {
      const found = await there(note);
      if (found === null) return false;
      note = found ? { ...note, sent: true } : null;
      keep(report, note);
    }
    if (!note) {
      const sealed = await seal(uid, words); // { thread, blob }
      if (!sealed) return false;
      note = { uid, ...sealed };
      keep(report, note); // first, so a reload meanwhile knows of it
      const how = await send(note);
      if (how !== "sent") {
        if (how === "refused") keep(report, null);
        return false;
      }
      keep(report, (note = { ...note, sent: true }));
    }
    if (!note.recorded) {
      if (!(await record(uid, report))) return false;
      keep(report, { ...note, recorded: true });
    }
    return true;
  }

  const running = new Map(); // Admin's page and its chat can both be asked
  return {
    // warn is true once it has gone and been written down. Once it has gone,
    // asking again sends nothing, even with other words.
    warn: (uid, words, report) => {
      if (!running.has(report)) running.set(report, run(report, uid, words).catch(() => false).finally(() => running.delete(report)));
      return running.get(report);
    },
    sent: (report) => !!all()[report]?.sent,
    // finish is for a report that's being closed another way after its warning
    // went: one more try at writing it down.
    finish: async (report) => {
      const note = all()[report];
      if (note?.sent && !note.recorded && (await record(note.uid, report).catch(() => false))) keep(report, { ...note, recorded: true });
    },
    closed: (report) => { if (all()[report]) keep(report, null); },
  };
}
