import assert from 'node:assert/strict';
import { test } from 'node:test';
import { contributionChoices } from '../web/static/contribute-ui.js';
import { contributionBridge } from '../web/static/contribute-bridge.js';
import { generateUserKeypair, openSealed } from '../web/static/crypto.js';

test('Other always exists, old offers remain editable, IDs are deduplicated', () => {
  assert.deepEqual(contributionChoices({ choices: [{ id: 'dev', label: 'Development' }, { id: 'other', label: 'Wrong' }] }, { choices: [{ id: 'dev', label: 'Old name' }, { id: 'retired', label: 'Equipment' }] }), [
    { id: 'dev', label: 'Development' }, { id: 'retired', label: 'Equipment' }, { id: 'other', label: 'Other' },
  ]);
});
test('offers encrypt for self and admins; follow-up encrypts only for admins; navigation waits for successful join', async () => {
  const helper = await generateUserKeypair(), admin = await generateUserKeypair(), outsider = await generateUserKeypair();
  let sent, opened = false, fail = false;
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async (path, options) => {
    sent = { path, body: options?.body && JSON.parse(options.body) };
    return new Response(fail ? 'Group unavailable' : '{}', { status: fail ? 403 : 200 });
  };
  try {
    const bridge = contributionBridge({ session: () => ({ token: 'token' }), uid: () => 'helper', loadRoster: async () => {},
      roster: () => [{ user_id: 'helper', role: 'member', public_key: helper.publicKey }, { user_id: 'admin', role: 'admin', public_key: admin.publicKey }, { user_id: 'outsider', role: 'member', public_key: outsider.publicKey }],
      openGroup: async () => { opened = true; },
    });
    const offer = { choices: [{ id: 'other', label: 'Other' }], details: 'I can lend a van' };
    await bridge.saveContribution(offer);
    assert.deepEqual(Object.keys(sent.body.blobs).sort(), ['admin', 'helper']);
    assert.deepEqual(await openSealed(sent.body.blobs.admin, admin.privateKey), offer);
    assert.deepEqual(await openSealed(sent.body.blobs.helper, helper.privateKey), offer);
    await assert.rejects(openSealed(sent.body.blobs.admin, outsider.privateKey));
    assert.ok(!JSON.stringify(sent).includes('lend a van'));
    await bridge.saveContributionFollowup('helper', { notes: 'Contacted' });
    assert.deepEqual(Object.keys(sent.body.blobs), ['admin']);
    fail = true;
    await assert.rejects(bridge.openContributionGroup('group'), /Group unavailable/);
    assert.equal(opened, false);
    fail = false;
    await bridge.openContributionGroup('group');
    assert.equal(sent.path, '/api/threads/group/join');
    assert.equal(opened, true);
  } finally { globalThis.fetch = originalFetch; }
});

test('member form saves successfully before offering the support chat, and preserves retry after failure', async () => {
  // Like the real DOM: appended strings and textContent become text nodes,
  // and textContent reads back the concatenated text of the subtree.
  const text = c => typeof c === 'string' ? { tag: '#text', children: [], textContent: c } : c;
  function element(tag) {
    return { nodeType: 1, tag, children: [], value: '', checked: false, append(...children) { this.children.push(...children.map(text)); }, setAttribute() {},
      set textContent(value) { this.children = value === '' ? [] : [text(String(value))]; }, get textContent() { return this.children.map(c => c.textContent).join(''); } };
  }
  const previous = globalThis.document;
  globalThis.document = { createElement: element };
  try {
    const { renderContributionForm } = await import('../web/static/contribute-ui.js');
    const root = element('div'); let release, saved, opened = false;
    let fail = true;
    renderContributionForm(root, { choices: [], group: 'support' }, {
      saveContribution: async value => { saved = value; if (fail) throw new Error('Save failed'); await new Promise(resolve => { release = resolve; }); },
      openContributionGroup: async () => { opened = true; },
    });
    const all = e => [e, ...e.children.flatMap(all)];
    const form = root.children[0];
    all(form).find(e => e.tag === 'input' && e.type === 'checkbox').checked = true;
    all(form).find(e => e.tag === 'textarea').value = 'I can shop for groceries';
    await form.onsubmit({ preventDefault() {} });
    assert.ok(all(form).some(e => e.textContent === 'Save failed'));
    assert.ok(!all(form).some(e => e.textContent === 'Open support group'));
    fail = false;
    const saving = form.onsubmit({ preventDefault() {} });
    assert.ok(!all(form).some(e => e.textContent === 'Open support group'));
    release(); await saving;
    assert.equal(saved.choices[0].id, 'other');
    assert.equal(saved.details, 'I can shop for groceries');
    assert.equal(opened, false);
    await all(form).find(e => e.tag === 'button' && e.textContent === 'Open support group').onclick();
    assert.equal(opened, true);
  } finally { globalThis.document = previous; }
});

test('native reads never attempt web private-key decryption', async () => {
  const { contributionNativeReader } = await import('../web/static/contribute-native.js');
  const target = {}; const operations = [];
  const read = contributionNativeReader(({ contributeRead: request }) => {
    operations.push(request.operation);
    queueMicrotask(() => target.contributeNativeReply(request.id, request.operation === 'own' ? { offer: { details: 'Native offer' } } : { offers: [{ member_id: 'helper', offer: { details: 'Native offer' }, followup: {} }] }));
  }, target);
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async () => new Response(JSON.stringify({ settings: { enabled: true }, blob: 'native-only-ciphertext' }));
  try {
    const bridge = contributionBridge({ nativeRead: read, session: () => ({ token: 't' }), label: () => 'Helper' });
    assert.equal((await bridge.contributions()).offer.details, 'Native offer');
    assert.equal((await bridge.contributionPool())[0].name, 'Helper');
    assert.deepEqual(operations, ['own', 'pool']);
  } finally { globalThis.fetch = originalFetch; }
});
