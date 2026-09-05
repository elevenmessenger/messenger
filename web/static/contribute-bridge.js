// Auth, encryption and navigation stay in the host, outside the mini-app.
import { encrypt, decrypt, sealForPub, openSealed } from './crypto.js';
export function contributionBridge(host) {
  async function request(path, body) {
    const session = host.session();
    const response = await fetch(path + (body ? '' : '?token=' + encodeURIComponent(session.token)), body ? {
      method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ ...body, token: session.token }),
    } : {});
    if (!response.ok) throw new Error(await response.text() || 'Couldn’t save or load Contribute.');
    return response.json();
  }
  async function seal(value, includeSelf) {
    await host.loadRoster();
    const recipients = host.roster().filter(p => p.role === 'admin' || (includeSelf && p.user_id === host.uid()));
    if (!recipients.some(p => p.role === 'admin')) throw new Error('No organiser is available. Try again later.');
    const blobs = {};
    for (const p of recipients) {
      if (!p.public_key) throw new Error('An organiser’s encryption key is still syncing. Try again shortly.');
      blobs[p.user_id] = await sealForPub(p.public_key, value);
    }
    return blobs;
  }
  return {
    contributions: async () => {
      const result = await request('/api/contribute');
      const config = result.settings.blob ? await decrypt(host.key(), result.settings.blob) : { choices: [], group: '' };
      return { ...config, enabled: result.settings.enabled, offer: host.nativeRead ? (await host.nativeRead('own')).offer : result.blob ? await openSealed(result.blob, host.session().userPriv) : null };
    },
    saveContributeConfig: async ({ enabled, ...config }) => {
      if (!host.key()) throw new Error('Your team’s encryption key is still syncing.');
      return request('/api/admin/contribute', { enabled, blob: await encrypt(host.key(), config) });
    },
    saveContribution: async offer => request('/api/contribute', { blobs: await seal(offer, true) }),
    contributionPool: async () => {
      if (host.nativeRead) {
        const { offers } = await host.nativeRead('pool');
        return offers.map(row => ({ ...row, member: row.member_id, name: host.label(row.member_id) }));
      }
      const { offers } = await request('/api/admin/contribute/offers');
      return Promise.all(offers.map(async row => {
        try {
          return { member: row.member_id, name: host.label(row.member_id), offer: await openSealed(row.blob, host.session().userPriv),
            followup: row.notes ? await openSealed(row.notes, host.session().userPriv) : {} };
        } catch { return { member: row.member_id, name: host.label(row.member_id), unavailable: true }; }
      }));
    },
    saveContributionFollowup: async (member, followup) => request('/api/admin/contribute/notes', { member_id: member, blobs: await seal(followup, false) }),
    contributionGroups: host.groups,
    contributionAdmins: () => host.roster().filter(p => p.role === 'admin').map(p => ({ id: p.user_id, name: host.label(p.user_id) })),
    openContributionGroup: async id => {
      await request('/api/threads/' + encodeURIComponent(id) + '/join', {});
      await host.openGroup(id);
    },
    openContributionMember: host.openMember,
    openContributionDonate: host.openDonate,
  };
}
