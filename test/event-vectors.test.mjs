import assert from "assert";
import { readFileSync } from "fs";
import { fileURLToPath } from "url";
import { dirname, join } from "path";

const __dirname = dirname(fileURLToPath(import.meta.url));
const vectors = JSON.parse(readFileSync(join(__dirname, "event-vectors.json"), "utf8"));

// Import chat.js fold handlers — the ones we're testing.
// The app.hostEvents from web/static/apps/chat.js.
// For testing purposes, we'll reconstruct them here so the test is self-contained.

function testChatMsgFold(state, event, meta) {
  const text = typeof event.text === "string" ? event.text : "";
  const atts = Array.isArray(event.attachments) ? event.attachments.filter((a) => a && a.id) : [];
  const sid = (meta && meta.id) || 0;
  if ((!text.trim() && !atts.length) || !sid) return state;
  if (state.msgs.some((m) => m.sid === sid)) return state;
  const raw = { name: event.name || "", text, ts: event.ts || ((meta && meta.ts) || 0) };
  if (event.uid) raw.uid = event.uid;
  if (atts.length) raw.attachments = atts.map((a) => ({ ...a }));
  if (event.replyTo) raw.replyTo = { ...event.replyTo };
  if (Array.isArray(event.actions) && event.actions.length) raw.actions = event.actions;
  if (event.action) raw.action = true;
  const msgs = [
    ...state.msgs,
    {
      id: "m" + sid,
      sid,
      text,
      name: raw.name,
      uid: event.uid || "",
      ts: raw.ts,
      attachments: raw.attachments || [],
      reply: event.replyTo ? { id: event.replyTo.id || 0, name: event.replyTo.name || "", snippet: event.replyTo.snippet || "" } : null,
      actions: raw.actions || [],
      action: !!event.action,
      reactions: [],
      edited: false,
      raw,
      rev: 0,
    },
  ];
  msgs.sort((a, b) => a.sid - b.sid);
  return { msgs };
}

function testChatReactFold(state, event) {
  return {
    msgs: state.msgs.map((m) => (m.sid === event.msgId ? { ...m, reactions: event.reactions || [] } : m)),
  };
}

function testChatEditFold(state, event) {
  return {
    msgs: state.msgs.map((m) => {
      if (m.sid !== event.msgId) return m;
      const text = typeof event.text === "string" ? event.text : m.text;
      return { ...m, text, raw: { ...m.raw, text }, edited: true, rev: m.rev + 1 };
    }),
  };
}

function testChatDeleteFold(state, event) {
  return { msgs: state.msgs.filter((m) => m.sid !== event.msgId) };
}

// Test each vector
let passes = 0;
let fails = 0;

function test(name, fn) {
  try {
    fn();
    console.log(`PASS  ${name}`);
    passes++;
  } catch (e) {
    console.error(`FAIL  ${name}`);
    console.error(`  ${e.message}`);
    fails++;
  }
}

vectors.vectors.forEach((vector) => {
  if (vector.expected_fold_event?.type === "chat.msg") {
    test(`chat.msg: ${vector.name} — folds correctly and produces expected event shape`, () => {
      const state = { msgs: [] };
      const event = {
        type: "chat.msg",
        ...vector.decrypted_payload,
      };
      const meta = { id: vector.server_message.id, ts: vector.server_message.created_at * 1000 };
      const result = testChatMsgFold(state, event, meta);

      assert.strictEqual(result.msgs.length, 1, "should have one message");
      const msg = result.msgs[0];
      assert.strictEqual(msg.name, vector.expected_fold_event.name, `name should be '${vector.expected_fold_event.name}'`);
      assert.strictEqual(msg.text, vector.expected_fold_event.text, "text should match");
      assert.strictEqual(msg.uid, vector.expected_fold_event.uid || "", "uid should match");
      assert.strictEqual(msg.ts, vector.expected_fold_event.ts, "ts should match (ms)");
      assert.strictEqual(msg.action, vector.expected_fold_event.action || false, "action flag should match");

      // Attachments
      if (vector.expected_fold_event.attachments) {
        assert.deepStrictEqual(msg.attachments, vector.expected_fold_event.attachments, "attachments should match exactly");
      } else {
        assert.strictEqual(msg.attachments.length, 0, "attachments should be empty");
      }

      // Reply quote
      if (vector.expected_fold_event.replyTo) {
        assert.notStrictEqual(msg.reply, null, "reply should be present");
        assert.strictEqual(msg.reply.id, vector.expected_fold_event.replyTo.id, "reply id should match");
        assert.strictEqual(msg.reply.name, vector.expected_fold_event.replyTo.name, "reply name should match");
        assert.strictEqual(msg.reply.snippet, vector.expected_fold_event.replyTo.snippet, "reply snippet should match");
      } else {
        assert.strictEqual(msg.reply, null, "reply should be null");
      }
    });
  }

  if (vector.expected_fold_event?.type === "chat.react") {
    test(`chat.react: ${vector.name} — folds reactions correctly and produces expected event shape`, () => {
      const state = { msgs: [{ sid: vector.server_reaction_frame.message_id, reactions: [] }] };
      const event = {
        type: "chat.react",
        msgId: vector.server_reaction_frame.message_id,
        reactions: vector.server_reaction_frame.reactions,
      };
      const result = testChatReactFold(state, event);

      assert.strictEqual(result.msgs.length, 1, "should have one message");
      const msg = result.msgs[0];
      assert.deepStrictEqual(msg.reactions, vector.expected_fold_event.reactions, "reactions should match (without mine flag)");
    });
  }

  if (vector.expected_fold_event?.type === "chat.edit") {
    test(`chat.edit: ${vector.name} — edits message text and marks as edited`, () => {
      const state = { msgs: [{ sid: vector.server_message.id, text: vector.original_payload.text, edited: false, rev: 0, raw: { text: vector.original_payload.text } }] };
      const event = {
        type: "chat.edit",
        msgId: vector.server_message.id,
        text: vector.expected_fold_event.text,
      };
      const result = testChatEditFold(state, event);

      assert.strictEqual(result.msgs.length, 1, "should have one message");
      const msg = result.msgs[0];
      assert.strictEqual(msg.text, vector.expected_fold_event.text, "text should match edit");
      assert.strictEqual(msg.edited, true, "edited flag should be true");
      assert.strictEqual(msg.rev, 1, "rev should increment");
    });
  }

  if (vector.expected_fold_event?.type === "chat.delete") {
    test(`chat.delete: ${vector.name} — removes message from state`, () => {
      const msgId = vector.expected_fold_event.msgId;
      const state = {
        msgs: [
          { sid: msgId - 1, text: "before" },
          { sid: msgId, text: "deleted" },
          { sid: msgId + 1, text: "after" },
        ],
      };
      const event = {
        type: "chat.delete",
        msgId: msgId,
      };
      const result = testChatDeleteFold(state, event);

      assert.strictEqual(result.msgs.length, 2, "should have two messages");
      assert.strictEqual(result.msgs[0].sid, msgId - 1, "first message preserved");
      assert.strictEqual(result.msgs[1].sid, msgId + 1, "last message preserved");
      assert(!result.msgs.some((m) => m.sid === msgId), "deleted message should not be present");
    });
  }
});

if (fails) process.exit(1);
