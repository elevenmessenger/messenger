import { h } from './dom.js';

export function contributionChoices(config, offer) {
  const choices = new Map();
  for (const choice of [...(config.choices || []), ...(offer?.choices || [])]) {
    if (typeof choice?.id === 'string' && typeof choice.label === 'string' && choice.id !== 'other' && !choices.has(choice.id)) choices.set(choice.id, choice);
  }
  choices.set('other', { id: 'other', label: 'Other' });
  return [...choices.values()];
}
function button(text, action) { const b = h('button', null, text); b.type = 'button'; b.onclick = action; return b; }
function field(form, title, type, value = '') {
  const label = h('label', null, title); const input = h(type === 'textarea' ? 'textarea' : 'input');
  if (type !== 'textarea') input.type = type;
  if (type === 'checkbox') input.checked = !!value; else input.value = value;
  label.append(input); form.append(label); return input;
}
function select(form, title, options, value) {
  const label = h('label', null, title), input = h('select');
  for (const [id, text] of options) { const o = h('option', null, text); o.value = id; input.append(o); }
  input.value = value || ''; label.append(input); form.append(label); return input;
}
function submit(form, title, action) {
  const b = h('button', null, title); b.type = 'submit'; const status = h('p'); status.setAttribute('role', 'status'); form.append(b, status);
  form.onsubmit = async event => { event.preventDefault(); b.disabled = true; status.textContent = 'Saving…'; try { await action(status); } catch (e) { status.textContent = e.message; } finally { b.disabled = false; } };
}
export async function renderContributeSettings(el, bridge, saved = () => {}) {
  el.textContent = 'Loading…';
  try {
    const config = await bridge.contributions(); const groups = await bridge.contributionGroups(); el.textContent = '';
    const form = h('form'); form.className = 'contribute-root'; el.append(form);
    const enabled = field(form, 'Enable Contribute', 'checkbox', config.enabled);
    const choices = field(form, 'Ways to help (one per line)', 'textarea', (config.choices || []).map(c => c.label).join('\n')); choices.rows = 5; choices.maxLength = 3000;
    form.append(h('p', null, 'Other and Donate money are always included.'));
    const group = select(form, 'Support chat group', [['', 'Choose a group'], ...groups.map(g => [g.id, g.title])], config.group);
    form.append(h('p', null, 'Choose an open group that every member can access.'));
    submit(form, 'Save Contribute settings', async status => {
      if (enabled.checked && !group.value) throw new Error('Choose a support group before enabling Contribute.');
      const labels = [...new Set(choices.value.split('\n').map(s => s.trim()).filter(Boolean))];
      if (labels.length > 30 || labels.some(s => s.length > 80)) throw new Error('Use up to 30 choices, each at most 80 characters.');
      const items = labels.filter(s => !['other', 'donate money'].includes(s.toLowerCase())).map(label => ({ id: (config.choices || []).find(c => c.label === label)?.id || crypto.randomUUID(), label }));
      await bridge.saveContributeConfig({ enabled: enabled.checked, choices: items, group: group.value }); status.textContent = 'Contribute settings saved.'; saved();
    });
  } catch (e) { el.textContent = e.message; }
}
export function renderContributionForm(el, config, bridge) {
  const offer = config.offer || {}; const form = h('form'); el.append(form);
  form.append(h('h2', null, 'How would you like to help?'), h('p', null, 'Offer your time, skills or resources. Your offer is shared with the current admins. You can update or pause it here.'));
  const checks = contributionChoices(config, offer).map(choice => ({ choice, input: field(form, choice.label, 'checkbox', offer.choices?.some(c => c.id === choice.id)) }));
  const details = field(form, 'What can you offer?', 'textarea', offer.details || ''); details.maxLength = 3000; details.rows = 4;
  const availability = field(form, 'Availability (optional)', 'text', offer.availability || ''); availability.maxLength = 200;
  const paused = field(form, 'Pause my offer', 'checkbox', offer.paused);
  const next = h('div');
  submit(form, offer.choices?.length ? 'Update my offer' : 'Offer to help', async status => {
    const choices = checks.filter(c => c.input.checked).map(c => c.choice);
    if (!choices.length) throw new Error('Choose a way to help, or Other.');
    if (choices.some(c => c.id === 'other') && !details.value.trim()) throw new Error('Describe what you’d like to contribute.');
    await bridge.saveContribution({ choices, details: details.value.trim(), availability: availability.value.trim(), paused: paused.checked });
    next.textContent = ''; status.textContent = paused.checked ? 'Your offer is paused.' : 'Your offer has been shared with the organisers.';
    if (!paused.checked && config.group) next.append(button('Open support group', async () => { try { await bridge.openContributionGroup(config.group); } catch (e) { status.textContent = e.message; } }));
  });
  form.append(next);
}
export async function renderContributionPool(el, bridge) {
  el.textContent = 'Loading offers…';
  try {
    const rows = await bridge.contributionPool(), admins = bridge.contributionAdmins(); el.textContent = '';
    el.append(h('h3', null, 'People offering to help'), h('p', null, 'Offers are shared with admins at the time they are saved. Newly appointed admins see them after the member saves again.'));
    const filter = select(el, 'Filter by contribution', [['', 'All contributions'], ...[...new Map(rows.flatMap(r => (r.offer?.choices || []).map(c => [c.id, c.label])))]]);
    const list = h('div'); el.append(list);
    const draw = () => {
      list.textContent = '';
      const visible = rows.filter(r => !filter.value || r.offer?.choices?.some(c => c.id === filter.value));
      if (!visible.length) list.append(h('p', null, 'No offers yet.'));
      for (const row of visible) {
        const card = h('form'); card.className = 'contribute-card'; list.append(card);
        card.append(h('h4', null, row.name || 'Member'));
        if (row.unavailable) { card.append(h('p', null, 'This offer could not be decrypted.')); continue; }
        card.append(h('p', null, row.offer.details), h('p', null, row.offer.availability ? 'Availability: ' + row.offer.availability : 'Availability not specified'));
        if (row.offer.paused) card.append(h('strong', null, 'Member has paused this offer'));
        const statuses = (row.offer.choices || []).map(c => ({ id: c.id, input: select(card, c.label, ['New', 'Contacted', 'Helping', 'Paused'].map(s => [s, s]), row.followup.statuses?.[c.id] || 'New') }));
        const owner = select(card, 'Assigned organiser', [['', 'Unassigned'], ...admins.map(a => [a.id, a.name])], row.followup.owner);
        const notes = field(card, 'Organiser notes (admins only)', 'textarea', row.followup.notes || ''); notes.maxLength = 3000;
        card.append(button('View member / message', () => bridge.openContributionMember(row.member)));
        submit(card, 'Save follow-up', async status => {
          const followup = { statuses: Object.fromEntries(statuses.map(s => [s.id, s.input.value])), owner: owner.value, notes: notes.value };
          await bridge.saveContributionFollowup(row.member, followup); row.followup = followup; status.textContent = 'Follow-up saved.';
        });
      }
    };
    filter.onchange = draw; draw();
  } catch (e) { el.textContent = e.message; }
}
