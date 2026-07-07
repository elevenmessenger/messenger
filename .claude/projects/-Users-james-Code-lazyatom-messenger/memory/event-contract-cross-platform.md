---
name: event-contract-cross-platform
description: Web (chat.js) and native apps (iOS/Mac) must stay in sync on message/reaction/edit/delete event schemas; validated via shared test vectors.
metadata:
  type: project
---

## Event contract: web ↔ native sync

**Problem:** chat.js (web) folds events into app state; native (iOS/Mac) deserializes them. Without a spec, both implementations could drift.

**Solution:** Shared vectors in `test/event-vectors.json` + tests on both sides.

**Files:**
- `test/event-vectors.json` — authoritative event spec (all message types, reactions, edits, deletes, plus expected fold/decode shapes)
- `test/event-vectors.test.mjs` — web: validates chat.js fold handlers produce `expected_fold_event`
- `ios/.../EventVectorTests.swift` — native: validates MessagePayload deserialization matches expected native fields

**When to update:**
- Modify `chat.msg` / `chat.react` / `chat.edit` / `chat.delete` handlers in web/static/apps/chat.js → run npm test, update vectors if handler output changed
- Modify MessagePayload / Reaction in ios/LChatCore/Sources/LChatCore/Models.swift → run iOS tests, fix implementations if they don't match vectors
- Add new message feature (new payload field) → add vector, test both sides

**What tests catch:** timestamp mismatch, reaction mine-flag drift, edited flag semantics, uid fallbacks (legacy uid-less messages), attachment handling.

**Key insight:** Vectors are the spec, not snapshots. If tests fail, both platforms are out of sync — fix the code, not the spec.

**Why this matters:** Cross-platform parity is non-negotiable for a 1-to-1 messaging app. Different rendering on different clients destroys trust (message appeared on iOS but not web? Reaction didn't sync? Edit lost?). These tests prevent silent mismatches.
