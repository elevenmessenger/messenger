// Cross-client smoke: the actual web crypto must open messages sent through
// both native UIs. Fixtures come only from the synthetic mobile server rig.
import fs from 'node:fs';
import assert from 'node:assert/strict';
import { importKey, decrypt } from '../web/static/crypto.js';
const fixture = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
assert.equal(new URL(fixture.session.base).hostname, '127.0.0.1');
const url = new URL('/api/messages', fixture.session.base);
url.search = new URLSearchParams({ token: fixture.session.token, thread: fixture.thread, limit: '200' });
const response = await fetch(url);
assert.equal(response.status, 200);
const key = await importKey(fixture.key);
const texts = [];
for (const row of (await response.json()).messages) {
  if (!row.blob) continue;
  texts.push((await decrypt(key, row.blob)).text);
}
for (const expected of ['Sent from iOS native UI through Go', 'Sent from Android native UI']) {
  assert.ok(texts.includes(expected), 'Missing native UI message in web-decrypted server history');
}
console.log('PASS: web crypto decrypted messages sent by both native UIs');
