import { defineApp, setupBridge } from '../apps.js';
import { renderContributeSettings, renderContributionForm, renderContributionPool } from '../contribute-ui.js';
export const app = defineApp({
  name: 'contribute', title: 'Contribute', glyph: '🤝', symbol: 'person.2',
  blurb: 'Offer time, skills or resources and coordinate help', places: ['you'],
  initialState: () => ({}), events: {}, incremental: true,
  commands: { '/contribute': { desc: 'Offer to help your community', args: '', run: (_args, ctx) => ctx.open() } },
  styles: `
.contribute-root { max-width:680px;width:100%;margin:0 auto;padding:16px;box-sizing:border-box;overflow-wrap:anywhere }
.contribute-root label {display:block;margin:12px 0}
.contribute-root input:not([type=checkbox]),.contribute-root textarea,.contribute-root select {display:block;width:100%;box-sizing:border-box;margin-top:5px}
.contribute-root input[type=checkbox] {margin-left:10px}
.contribute-root button,.contribute-root input,.contribute-root textarea,.contribute-root select {font:inherit;padding:9px;border:1px solid var(--border);border-radius:8px;background:var(--panel);color:var(--ink)}
.contribute-root button {cursor:pointer;margin:4px 8px 4px 0}
.contribute-root button:disabled {opacity:.6;cursor:default}
.contribute-root p {white-space:pre-wrap;line-height:1.5}
.contribute-card {border:1px solid var(--border);padding:16px;border-radius:12px;margin:16px 0}
`,
  render(_state, el) {
    if (el.querySelector('.contribute-root')) return;
    const root = document.createElement('div'); root.className = 'contribute-root'; el.append(root);
    const bridge = setupBridge();
    if (!bridge?.contributions) { root.textContent = 'Contribute is unavailable on this client.'; return; }
    const load = async () => {
      root.textContent = 'Loading…';
      try {
        const [config, admin] = await Promise.all([bridge.contributions(), bridge.isAdmin()]); root.textContent = '';
        if (config.enabled) renderContributionForm(root, config, bridge);
        else { const p = document.createElement('p'); p.textContent = 'Contribute is not accepting offers right now.'; root.append(p); }
        const donate = document.createElement('button'); donate.textContent = 'Donate money'; donate.type = 'button';
        const error = document.createElement('p'); error.setAttribute('role', 'status');
        donate.onclick = async () => { try { await bridge.openContributionDonate(); } catch (e) { error.textContent = e.message; } }; root.append(donate, error);
        if (admin) {
          const pool = document.createElement('div'); root.append(pool);
          const refresh = document.createElement('button'); refresh.textContent = 'Refresh offers'; refresh.onclick = () => renderContributionPool(pool, bridge); root.append(refresh);
          await renderContributionPool(pool, bridge);
          const settings = document.createElement('details'), summary = document.createElement('summary'), body = document.createElement('div'); summary.textContent = 'Configure Contribute'; settings.append(summary, body); root.append(settings);
          settings.ontoggle = () => { if (settings.open && !body.childNodes.length) renderContributeSettings(body, bridge, load); };
        }
      } catch (e) { root.textContent = e.message; }
    };
    void load();
  },
});
