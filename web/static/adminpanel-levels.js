// 🤖 The Admin panel's "Access levels" section (paid and named member tiers),
// split out of adminpanel.js along its section seam. render() there hands
// in the shared section kit; the shell does all the crypto behind bridge.*.
import { renderDonationSettings } from "./donations-ui.js";
import { renderContributeSettings } from "./contribute-ui.js";

// The one live billing-changed hook — each render swaps its own closure in,
// so the OAuth return leg repaints the CURRENT payments row, never a stale one.
let billingHook = null;

export function levelsSection({ bridge, section, statusLine, flash }) {
  // ---- Access levels ---------------------------------------------------------
  // Tiers server-side: named member sets, each with its own key held only by
  // its members (the shell does all crypto — this section is pure UI).
  const levelsSec = section("Access levels", "levels");
  const levelsDesc = document.createElement("p");
  levelsDesc.style.cssText = "font-size:13px;color:var(--muted);margin:0 0 8px";
  levelsDesc.textContent =
    "Named sets of members — Coaches, Family, Founders. A group can be limited to an access level: only its members can find and join it.";
  levelsSec.appendChild(levelsDesc);
  // The one constraint worth stating: gating a group means wrapping its key
  // under the level's key, which only that level's members hold — so you
  // must be in a level to make a group limited to it (an admin who curates
  // a level without joining it can't read what it gates, by design).
  const levelsNote = document.createElement("p");
  levelsNote.style.cssText = "font-size:13px;color:var(--muted);margin:0 0 12px";
  levelsNote.textContent =
    "To make a group limited to a level, you need to be a member of that level yourself.";
  levelsSec.appendChild(levelsNote);
  // Payments: whether members can be charged for a level here. When the
  // platform supports it but this space hasn't linked a Stripe account, offer
  // to link one; when it's linked, levels get a "Set a price" control (below).
  // billingReady gates the per-level price UI in buildLevelBox.
  const contributeSec = document.createElement("details");
  const contributeSummary = document.createElement("summary");
  contributeSummary.textContent = "Contribute — time, skills and resources";
  const contributeBody = document.createElement("div");
  contributeSec.append(contributeSummary, contributeBody);
  levelsSec.appendChild(contributeSec);
  contributeSec.ontoggle = () => {
    if (contributeSec.open && !contributeBody.childNodes.length) renderContributeSettings(contributeBody, bridge);
  };
  const donationSec = document.createElement("details");
  const donationSummary = document.createElement("summary");
  donationSummary.textContent = "Donations — one-off contributions";
  const donationBody = document.createElement("div");
  donationSec.append(donationSummary, donationBody);
  levelsSec.appendChild(donationSec);
  donationSec.ontoggle = () => {
    if (donationSec.open && !donationBody.childNodes.length) renderDonationSettings(donationBody, bridge);
  };
  let billingReady = false;
  const paySec = document.createElement("div");
  paySec.style.cssText = "margin:0 0 12px";
  levelsSec.appendChild(paySec);
  const refreshPay = async () => {
    const st = await bridge.billingStatus();
    billingReady = !!(st && st.available);
    paySec.textContent = "";
    if (!st || !st.platform) return; // payments not offered on this box — say nothing
    const row = document.createElement("div");
    row.style.cssText = "display:flex;align-items:center;gap:8px;flex-wrap:wrap;font-size:13px;color:var(--muted)";
    const txt = document.createElement("span");
    txt.textContent = billingReady
      ? `Paid access levels are on — members pay your Stripe account${st.account_id ? ` (${st.account_id})` : ""}; we take 5.5%.`
      : "Charge for access levels: connect your Stripe account to start.";
    row.appendChild(txt);
    // Linking goes through Stripe's own consent page (OAuth) — never a
    // pasted account id. No broker/OAuth on this platform → say so instead.
    if (await bridge.billingOAuthReady()) {
      const link = document.createElement("button");
      link.className = "linkish";
      link.textContent = billingReady ? "Change Stripe account" : "Connect Stripe account";
      link.onclick = async () => {
        link.disabled = true;
        const res = await bridge.startBillingConnect();
        if (!res || !res.ok) {
          flash((res && res.error) || "Stripe connect isn't available right now");
          link.disabled = false;
        } // on ok the whole tab is on its way to Stripe
      };
      row.appendChild(link);
    } else if (!billingReady) {
      txt.textContent = "Charge for access levels: Stripe connection isn't configured on this platform yet.";
    }
    paySec.appendChild(row);
  };
  // The OAuth return leg (completeOAuthReturn in the shell) links the account
  // in the background and announces itself — repaint and surface the word.
  if (billingHook) window.removeEventListener("lchat:billing-changed", billingHook);
  billingHook = (e) => {
    refreshPay();
    if (e.detail && e.detail.text) flash(e.detail.text);
  };
  window.addEventListener("lchat:billing-changed", billingHook);

  const levelsList = document.createElement("div");
  levelsSec.appendChild(levelsList);
  const levelAddRow = document.createElement("div");
  levelAddRow.className = "admin-row";
  const levelName = document.createElement("input");
  levelName.type = "text";
  levelName.maxLength = 60;
  levelName.placeholder = "New level name — e.g. Coach, VIP, MVP";
  levelName.setAttribute("aria-label", "New access level name");
  const levelAddBtn = document.createElement("button");
  levelAddBtn.textContent = "Add level";
  levelName.addEventListener("keydown", (e) => {
    // The row isn't a <form> (the app builds plain DOM), so give the input
    // the form behavior people expect: Return creates the level.
    if (e.key === "Enter") {
      e.preventDefault();
      levelAddBtn.click();
    }
  });
  levelAddRow.append(levelName, levelAddBtn);
  levelsSec.appendChild(levelAddRow);
  const levelsStatus = statusLine(levelsSec);

  // In-place list management — add appends, delete removes, saving members
  // swaps one box. A full repaint (initial load only) rebuilds everything;
  // doing that after every action flashed the whole section blank.
  let people = bridge.levelMembers();
  const emptyNote = document.createElement("p");
  emptyNote.style.cssText = "font-size:13px;color:var(--muted);margin:0 0 8px";
  emptyNote.textContent = "No access levels yet.";
  const syncEmptyNote = () => {
    if (!levelsList.querySelector("[data-level]")) levelsList.appendChild(emptyNote);
    else emptyNote.remove();
  };

  const buildLevelBox = (level) => {
    const box = document.createElement("div");
    box.className = "admin-row";
    box.dataset.level = level.id;
    box.style.cssText = "display:block;padding:10px 0";
    const head = document.createElement("div");
    // wrap + a shrinkable name: a long level name used to make this row
    // unshrinkable, which forced the whole page wider than a phone pane.
    head.style.cssText = "display:flex;align-items:center;gap:8px;flex-wrap:wrap";
    const name = document.createElement("strong");
    name.style.cssText = "min-width:0;overflow-wrap:anywhere";
    name.textContent = level.name;
    const count = document.createElement("span");
    count.style.cssText = "font-size:13px;color:var(--muted)";
    const n = (level.members || []).length;
    count.textContent = n === 1 ? "1 member" : `${n} members`;
    const spacer = document.createElement("span");
    spacer.style.flex = "1";
    const editBtn = document.createElement("button");
    editBtn.className = "linkish";
    editBtn.textContent = "Members";
    editBtn.setAttribute("aria-expanded", "false");
    const delBtn = document.createElement("button");
    delBtn.className = "linkish danger";
    delBtn.textContent = "Delete";
    head.append(name, count, spacer, editBtn, delBtn);
    box.appendChild(head);

    // Who can see who's in this level. "Members choose" hands each member
    // the toggle in their own profile. All three hide the roster only from
    // NON-members — a level's members share its key, so they always know
    // each other.
    const visRow = document.createElement("div");
    visRow.style.cssText = "display:flex;align-items:center;gap:8px;margin-top:6px";
    const visLabel = document.createElement("span");
    visLabel.style.cssText = "font-size:12px;color:var(--muted)";
    visLabel.textContent = "Shown on profiles:";
    const visSel = document.createElement("select");
    visSel.setAttribute("aria-label", `Who sees who's in ${level.name}`);
    for (const [val, text] of [
      ["shown", "Everyone"],
      ["hidden", "Only its members"],
      ["user", "Members choose"],
    ]) {
      const o = document.createElement("option");
      o.value = val;
      o.textContent = text;
      visSel.appendChild(o);
    }
    visSel.value = level.visibility || "shown";
    visSel.onchange = async () => {
      const prev = level.visibility || "shown";
      const want = visSel.value;
      visSel.disabled = true;
      const ok = await bridge.setTierPolicy(level.id, want);
      visSel.disabled = false;
      if (ok) {
        level.visibility = want;
        flash(levelsStatus, "Saved.");
      } else {
        visSel.value = prev;
        flash(levelsStatus, "Couldn't save — try again.");
      }
    };
    visRow.append(visLabel, visSel);
    box.appendChild(visRow);

    // Price: make a level sellable so members can subscribe. Only shown once
    // payments are set up for the space (billingReady); otherwise a level is
    // admin/invite-assigned only. Members pay the admin's Stripe account; the
    // platform takes a 5.5% fee.
    if (billingReady) {
      const priceRow = document.createElement("div");
      priceRow.style.cssText = "display:flex;align-items:center;gap:8px;margin-top:6px;flex-wrap:wrap";
      const priceLabel = document.createElement("span");
      priceLabel.style.cssText = "font-size:12px;color:var(--muted)";
      priceLabel.textContent = "Members can subscribe:";
      const cur = level.price_cents
        ? `${(level.price_cents / 100).toFixed(level.price_cents % 100 ? 2 : 0)} ${(level.currency || "").toUpperCase()} / ${level.interval || "month"}`
        : "Not for sale";
      const priceVal = document.createElement("strong");
      priceVal.style.fontSize = "13px";
      priceVal.textContent = cur;
      const setBtn = document.createElement("button");
      setBtn.className = "linkish";
      setBtn.textContent = level.price_cents ? "Change" : "Set a price";
      setBtn.onclick = () => editLevelPrice(level, () => paintLevels());
      priceRow.append(priceLabel, priceVal, setBtn);
      if (level.price_cents) {
        const clr = document.createElement("button");
        clr.className = "linkish danger";
        clr.textContent = "Stop selling";
        clr.onclick = async () => {
          clr.disabled = true;
          const ok = await bridge.setTierPrice(level.id, { cents: 0 });
          flash(levelsStatus, ok ? "No longer for sale." : "Couldn't update — try again.");
          await paintLevels();
        };
        priceRow.appendChild(clr);
      }
      box.appendChild(priceRow);
    }

    if (level.key_lost) {
      // Minted once, every holder gone — unrecoverable by design (keys
      // never re-mint under groups wrapped to the old one). Say so.
      const lost = document.createElement("div");
      lost.style.cssText = "font-size:12px;color:var(--danger);margin-top:4px";
      lost.textContent =
        "This level's key was lost when its last member left. Delete it and create a new one.";
      box.appendChild(lost);
    }
    // Members whose key copy hasn't landed yet: honest inline status, the
    // same "on its way" register as photo syncing (never a toast).
    const missing = (level.members || []).filter((uid) => !(level.have || []).includes(uid));
    if (!level.key_lost && missing.length) {
      const wait = document.createElement("div");
      wait.style.cssText = "font-size:12px;color:var(--muted);margin-top:4px";
      wait.textContent =
        missing.length === 1
          ? "1 member's key is on its way — it arrives when a key holder is online."
          : `${missing.length} members' keys are on their way — they arrive when a key holder is online.`;
      box.appendChild(wait);
    }

    // Refresh just this box from the server's rows (post-save): the box
    // swaps in place, the rest of the list never repaints.
    const refreshBox = async () => {
      const fresh = (await bridge.tiers()).find((t) => t.id === level.id);
      if (fresh) box.replaceWith(buildLevelBox(fresh));
    };

    let editor = null;
    editBtn.onclick = () => {
      if (editor) {
        editor.remove();
        editor = null;
        editBtn.setAttribute("aria-expanded", "false");
        return;
      }
      editBtn.setAttribute("aria-expanded", "true");
      people = bridge.levelMembers(); // fresh roster snapshot for the picker
      editor = document.createElement("div");
      editor.style.cssText = "margin:8px 0 4px;padding-left:4px";
      const selected = new Set(level.members || []);
      for (const p of people) {
        const row = document.createElement("label");
        row.style.cssText = "display:flex;align-items:center;gap:8px;padding:4px 0;cursor:pointer";
        const cb = document.createElement("input");
        cb.type = "checkbox";
        // Escape the app-wide `input { width:100% }` rule, which would make the
        // checkbox a full-width flex item and shove the name to the far edge.
        cb.style.cssText = "width:18px;height:18px;flex:none;margin:0";
        cb.checked = selected.has(p.user_id);
        cb.onchange = () => (cb.checked ? selected.add(p.user_id) : selected.delete(p.user_id));
        const l = document.createElement("span");
        l.textContent = p.label;
        row.append(cb, l);
        editor.appendChild(row);
      }
      const foot = document.createElement("div");
      foot.style.cssText = "display:flex;gap:8px;margin-top:6px";
      const save = document.createElement("button");
      save.textContent = "Save members";
      save.onclick = async () => {
        save.disabled = true;
        flash(levelsStatus, "Saving…");
        const ok = await bridge.setTierMembers(level.id, [...selected]);
        flash(levelsStatus, ok ? "Saved." : "Couldn't save — try again.");
        await refreshBox();
      };
      const cancel = document.createElement("button");
      cancel.className = "secondary";
      cancel.textContent = "Cancel";
      cancel.onclick = () => {
        editor.remove();
        editor = null;
        editBtn.setAttribute("aria-expanded", "false");
      };
      foot.append(save, cancel);
      editor.appendChild(foot);
      box.appendChild(editor);
    };
    delBtn.onclick = async () => {
      if (!confirm(`Delete the "${level.name}" access level?`)) return;
      delBtn.disabled = true;
      const status = await bridge.deleteTier(level.id);
      if (status === 200) {
        box.remove();
        syncEmptyNote();
        flash(levelsStatus, "Deleted.");
        return;
      }
      delBtn.disabled = false;
      flash(
        levelsStatus,
        status === 409 ? "Can't delete — groups are still limited to this level." : "Couldn't delete — try again.",
      );
    };
    return box;
  };

  // A minimal admin modal (its own backdrop, like showInviteModal) for the
  // two billing config flows. onSave(value) returns truthy to close.
  const configModal = (title, fields, onSave) => {
    const backdrop = document.createElement("div");
    backdrop.style.cssText =
      "position:fixed;inset:0;background:rgba(0,0,0,0.5);display:flex;align-items:center;justify-content:center;z-index:9999;padding:20px";
    const cardEl = document.createElement("div");
    cardEl.style.cssText = "background:var(--panel);border-radius:14px;padding:22px;max-width:340px;width:100%;box-shadow:0 10px 40px rgba(0,0,0,0.3)";
    const hh = document.createElement("h3");
    hh.textContent = title;
    hh.style.cssText = "margin:0 0 14px;font-size:17px;font-weight:700";
    cardEl.appendChild(hh);
    const inputs = {};
    for (const f of fields) {
      const lab = document.createElement("label");
      lab.className = "field-label";
      lab.textContent = f.label;
      cardEl.appendChild(lab);
      let el;
      if (f.options) {
        el = document.createElement("select");
        for (const o of f.options) {
          const opt = document.createElement("option");
          opt.value = o.value;
          opt.textContent = o.label;
          el.appendChild(opt);
        }
      } else {
        el = document.createElement("input");
        el.type = f.type || "text";
        if (f.placeholder) el.placeholder = f.placeholder;
      }
      if (f.value != null) el.value = f.value;
      el.style.cssText = "width:100%;margin-bottom:10px";
      cardEl.appendChild(el);
      inputs[f.key] = el;
    }
    const st = statusLine(cardEl);
    const foot = document.createElement("div");
    foot.style.cssText = "display:flex;gap:8px;justify-content:flex-end;margin-top:8px";
    const cancel = document.createElement("button");
    cancel.className = "secondary";
    cancel.textContent = "Cancel";
    cancel.onclick = () => backdrop.remove();
    const save = document.createElement("button");
    save.textContent = "Save";
    save.onclick = async () => {
      save.disabled = true;
      const vals = {};
      for (const k of Object.keys(inputs)) vals[k] = inputs[k].value.trim();
      const ok = await onSave(vals);
      if (ok) backdrop.remove();
      else {
        save.disabled = false;
        flash(st, "Couldn't save — check the values and try again.");
      }
    };
    foot.append(cancel, save);
    cardEl.appendChild(foot);
    backdrop.appendChild(cardEl);
    backdrop.addEventListener("click", (e) => e.target === backdrop && backdrop.remove());
    document.body.appendChild(backdrop);
    const first = cardEl.querySelector("input,select");
    if (first) first.focus();
  };

  const editLevelPrice = (level, done) =>
    configModal(
      `Price for ${level.name}`,
      [
        { key: "amount", label: "Amount", type: "number", value: level.price_cents ? level.price_cents / 100 : "" },
        {
          key: "currency",
          label: "Currency",
          options: [
            { value: "eur", label: "EUR (€)" },
            { value: "usd", label: "USD ($)" },
            { value: "gbp", label: "GBP (£)" },
          ],
        },
        {
          key: "interval",
          label: "Billed",
          options: [
            { value: "month", label: "Monthly" },
            { value: "year", label: "Yearly" },
          ],
        },
      ],
      async (v) => {
        const cents = Math.round(parseFloat(v.amount) * 100);
        if (!(cents > 0)) return false;
        const ok = await bridge.setTierPrice(level.id, { cents, currency: v.currency, interval: v.interval });
        if (ok) await done();
        return ok;
      },
    );

  const paintLevels = async () => {
    await refreshPay();
    const levels = await bridge.tiers();
    people = bridge.levelMembers();
    levelsList.textContent = "";
    for (const level of levels) levelsList.appendChild(buildLevelBox(level));
    syncEmptyNote();
  };
  levelAddBtn.onclick = async () => {
    const name = levelName.value.trim();
    if (!name) return;
    levelAddBtn.disabled = true;
    const id = await bridge.createTier(name);
    levelAddBtn.disabled = false;
    if (!id) {
      flash(levelsStatus, "Couldn't create — try again.");
      return;
    }
    levelName.value = "";
    flash(levelsStatus, `"${name}" created — now add its members.`);
    // Appears in place — a full repaint here flashed the whole section.
    levelsList.appendChild(buildLevelBox({ id, name, members: [], have: [] }));
    syncEmptyNote();
  };
  paintLevels();
}
