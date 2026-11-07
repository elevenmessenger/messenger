// 🤖 Phrase sign-in — the two pieces of UI, as the signed-off mockups draw
// them (docs/onboarding-flows/phrase, screens B–D):
//
//   mountPhraseCard   "Make your phrase": seven word boxes → "Save your
//                     phrase" (readout, a password field a manager can save,
//                     Copy, the "I've saved my phrase" tick) → done.
//   mountPhraseEntry  the single masked field that signs in / unlocks.
//
// DOM only — no crypto, no network: the caller's onSave/onSubmit does the
// real work (phrase.js + phraseauth.js), so the same pieces serve the door,
// the sealed card, the confirm step and Ways to unlock. Every node is built
// with textContent; the only innerHTML is the static in-code icon SVGs.
// Status renders inline (never a toast) and every state is in words as well
// as colour (WCAG 2.2 AA — docs/accessibility.md).

import { t, PROBLEM_COPY } from "./phrasecopy.js";
import {
  newPhrase, rerollSlot, addRandomSlot, assemble, strength, randomWord, PHRASE_FLOOR_BITS,
} from "./phrasewords.js";
import { normalisePhrase } from "./phrase.js";

const ICON = {
  refresh: '<svg viewBox="0 0 16 16" width="14" height="14" aria-hidden="true"><path d="M13 5.5A5.5 5.5 0 1 0 13.5 9" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"/><path d="M13.6 2.2v3.6H10" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/></svg>',
  plus: '<svg viewBox="0 0 16 16" width="13" height="13" aria-hidden="true"><path d="M8 3v10M3 8h10" stroke="currentColor" stroke-width="2" stroke-linecap="round"/></svg>',
  check: '<svg viewBox="0 0 16 16" width="15" height="15" aria-hidden="true"><path d="m3.5 8.5 3 3 6-7" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/></svg>',
  warn: '<svg viewBox="0 0 16 16" width="15" height="15" aria-hidden="true"><circle cx="8" cy="8" r="6.5" fill="none" stroke="currentColor" stroke-width="1.6"/><path d="M8 4.6v4.2" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"/><circle cx="8" cy="11.3" r="1" fill="currentColor"/></svg>',
  bigcheck: '<svg viewBox="0 0 24 24" width="28" height="28" aria-hidden="true"><path d="m5 12.5 4.5 4.5L19 7.5" fill="none" stroke="currentColor" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"/></svg>',
};

let seq = 0;

function el(tag, attrs = {}, ...kids) {
  const n = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) {
    if (v === undefined || v === null || v === false) continue;
    if (k === "class") n.className = v;
    else if (k === "icon") n.innerHTML = ICON[v]; // static, in-code SVG only
    else if (k.startsWith("on")) n.addEventListener(k.slice(2), v);
    else if (v === true) n.setAttribute(k, "");
    else n.setAttribute(k, String(v));
  }
  for (const kid of kids.flat()) if (kid !== null && kid !== undefined && kid !== false) n.append(kid);
  return n;
}
const ico = (name) => el("span", { class: "pc-ico", icon: name });

// say paints a status line with an icon + words (state is never colour alone).
function say(node, kind, text, icon) {
  node.className = "status" + (kind ? " " + kind : "");
  node.replaceChildren(...(text ? [icon ? ico(icon) : null, el("span", {}, text)].filter(Boolean) : []));
}

// friendlyMessage: a thrown error's member-facing line. Callers set
// err.userMessage for anything they've already worded; the rest gets the
// plain fallback (server text is never shown raw here).
function friendlyMessage(err) {
  return (err && err.userMessage) || "Something went wrong — try again.";
}

// ---- "Make your phrase" -----------------------------------------------------

/**
 * mountPhraseCard renders the make → save → done card into `root`.
 * opts:
 *   heading   "h2" (default) or "h3" when the card sits under a screen title
 *   onSave    async (canonical) => void — derive, wrap, register; throw an
 *             Error with .userMessage to say what went wrong inline
 *   onCancel  optional — shows a Cancel beside "Use this phrase"
 *   onDone    called from the done screen's button
 *   username  the password-manager username (phrase.js phraseUsername)
 *   rand      injectable uint32 source (tests)
 * Returns { reset() }.
 */
export function mountPhraseCard(root, opts = {}) {
  const id = ++seq;
  const H = opts.heading || "h2";
  let st = newPhrase(opts.rand);
  root.classList.add("pc");

  function footer(...btns) {
    return el("div", { class: "actions pc-actions" }, ...btns);
  }

  function renderEditor(focusTitle) {
    root.replaceChildren();
    const titleId = "pc-t-" + id;
    const title = el(H, { class: "pc-title", id: titleId, tabindex: "-1" }, t("card.title"));
    const row = el("div", { class: "pc-row", role: "group", "aria-labelledby": titleId });
    const fill = el("span", { class: "pc-fill" });
    const bar = el("span", { class: "pc-meter", "aria-hidden": "true" }, fill);
    const status = el("p", { class: "status", "aria-live": "polite" });
    const hint = el("p", { class: "pc-hint", hidden: true }, t("card.typedHint"));
    const next = el("button", { type: "button", disabled: true }, t("card.continue"));
    next.addEventListener("click", () => { if (strength(st).ok) renderSave(); });
    const add = el("button", { type: "button", class: "secondary pc-add" }, ico("plus"), t("card.addWord"));
    add.addEventListener("click", () => {
      st = addRandomSlot(st, opts.rand);
      drawRow(() => focusAt(st.slots.length - 1));
    });
    const cancel = opts.onCancel
      ? el("button", { type: "button", class: "passkey-link", onclick: () => opts.onCancel() }, t("card.cancel"))
      : null;
    let inputs = [];

    function update() {
      const s = strength(st);
      fill.style.width = Math.min(100, (s.bits / PHRASE_FLOOR_BITS) * 100) + "%";
      bar.classList.toggle("ok", s.ok);
      const text = s.ok ? t("card.meter.ok") : s.problems.map((p) => t(PROBLEM_COPY[p])).join(" ");
      if (status.dataset.text !== text) {
        status.dataset.text = text;
        say(status, s.ok ? "ok" : "weak", text, s.ok ? "check" : "warn");
      }
      hint.hidden = !st.slots.some((x) => !x.random);
      next.disabled = !s.ok;
    }
    // Each box hugs its word (min 4ch) so the row reads like a sentence.
    function fit(inp) { inp.style.width = Math.max(4, [...inp.value].length + 1) + "ch"; }
    function focusAt(i) {
      const n = inputs[Math.max(0, Math.min(i, inputs.length - 1))];
      if (n) { n.focus(); n.setSelectionRange(n.value.length, n.value.length); }
    }
    // Typing over a box makes it "yours" — unless it's put back exactly as
    // drawn, in which case the random word (and its strength) stands.
    function setText(i, text) {
      const c = st.slots[i];
      if (!(c.random && c.text === text)) {
        const slots = st.slots.slice();
        slots[i] = { text, random: false };
        st = { slots, drawn: st.drawn };
      }
    }

    function drawRow(after) {
      row.replaceChildren();
      inputs = [];
      st.slots.forEach((slot, i) => {
        const n = i + 1;
        const input = el("input", {
          type: "text", class: "pc-word", autocomplete: "off", autocapitalize: "off",
          autocorrect: "off", spellcheck: "false", "aria-label": t("card.wordLabel", { n }),
        });
        input.value = slot.text;
        fit(input);
        const reroll = el("button", {
          type: "button", class: "pc-new", "aria-label": t("card.newWordFor", { n }), title: t("card.newWord"), icon: "refresh",
        });
        reroll.addEventListener("click", () => {
          st = rerollSlot(st, i, opts.rand);
          drawRow(() => row.querySelectorAll(".pc-new")[i].focus());
        });
        const box = el("span", { class: "pc-box" + (slot.random ? "" : " yours") },
          input, el("span", { class: "pc-tag" }, t("card.yours")), reroll);
        input.addEventListener("input", (e) => {
          if (e.isComposing) return;
          const v = input.value;
          if (!/\s/.test(v)) {
            setText(i, v);
            box.classList.toggle("yours", !st.slots[i].random);
            fit(input);
            update();
            return;
          }
          if (v.trim() === "") {
            input.value = "";
            setText(i, "");
            box.classList.add("yours");
            fit(input);
            update();
            return;
          }
          // A space ends a word and opens a new box: the typed words land
          // in their own boxes, around the random ones.
          const parts = v.split(/\s+/);
          const slots = st.slots.slice();
          let at = i, focusTo;
          if (parts[0] === "") { parts.shift(); slots.splice(i, 0, { text: "", random: false }); at = i + 1; focusTo = i; }
          st = { slots, drawn: st.drawn };
          const [head, ...rest] = parts;
          setText(at, head);
          const after2 = st.slots.slice();
          rest.forEach((w, j) => after2.splice(at + 1 + j, 0, { text: w, random: false }));
          st = { slots: after2, drawn: st.drawn };
          drawRow(() => focusAt(focusTo ?? at + rest.length));
        });
        input.addEventListener("keydown", (e) => {
          if (e.key === "Backspace" && input.value === "" && st.slots.length > 1) {
            e.preventDefault();
            const slots = st.slots.slice();
            slots.splice(i, 1);
            st = { slots, drawn: st.drawn };
            drawRow(() => focusAt(i - 1));
          } else if (e.key === "Enter") {
            e.preventDefault();
            if (!next.disabled) next.click();
          }
        });
        inputs.push(input);
        row.append(el("span", { class: "pc-item" },
          i ? el("span", { class: "pc-dash", "aria-hidden": "true" }, "-") : null, box));
      });
      update();
      if (after) after();
    }

    root.append(title,
      el("p", { class: "pc-why" }, t("card.why")),
      el("p", { class: "pc-intro" }, t("card.intro")),
      row, add, bar, status, hint, footer(next, cancel));
    drawRow();
    if (focusTitle) title.focus();
  }

  function renderSave() {
    root.replaceChildren();
    const phrase = normalisePhrase(assemble(st));
    const title = el(H, { class: "pc-title", tabindex: "-1" }, t("save.title"));
    const readout = el("p", { class: "pc-readout" }, phrase);
    const fid = "pc-f-" + id;
    // A real form, so a password manager notices the save and files the
    // phrase under this account's "Eleven account · K7QX" (opts.username,
    // phrase.js) for this site. The
    // value is set as a property, never written into the markup.
    const user = el("input", { type: "text", name: "username", autocomplete: "username", readonly: true, hidden: true, tabindex: "-1" });
    user.value = opts.username || t("save.username");
    const field = el("input", {
      type: "password", id: fid, name: "password", class: "pc-saved", autocomplete: "new-password",
      readonly: true, spellcheck: "false",
    });
    field.value = phrase;
    const canCopy = !!(navigator.clipboard && typeof navigator.clipboard.writeText === "function");
    const selectReadout = () => {
      const r = document.createRange();
      r.selectNodeContents(readout);
      const s = getSelection();
      s.removeAllRanges();
      s.addRange(r);
    };
    const copyBtn = el("button", { type: "button", class: "secondary pc-copy" }, t("save.copy"));
    let timer = 0;
    copyBtn.addEventListener("click", () => {
      if (!canCopy) { selectReadout(); return; }
      navigator.clipboard.writeText(phrase).then(() => {
        copyBtn.textContent = t("save.copied");
        clearTimeout(timer);
        timer = setTimeout(() => { copyBtn.textContent = t("save.copy"); }, 2000);
      }, selectReadout);
    });
    const tick = el("input", { type: "checkbox", id: fid + "-ok" });
    const status = el("p", { class: "status", "aria-live": "polite" });
    const submit = el("button", { type: "submit", disabled: true }, t("save.submit"));
    const back = el("button", { type: "button", class: "passkey-link" }, t("save.back"));
    back.addEventListener("click", () => renderEditor(true));
    tick.addEventListener("change", () => { submit.disabled = !tick.checked; });
    const form = el("form", { class: "pc-save", novalidate: true },
      user, title,
      el("p", { class: "pc-warn" }, t("save.body")),
      readout,
      el("div", { class: "pc-field" },
        el("label", { class: "pc-label", for: fid }, t("save.fieldLabel")),
        el("div", { class: "pc-field-row" }, field, copyBtn)),
      el("p", { class: "pc-note" }, t("save.pmHint")),
      el("label", { class: "pc-confirm", for: fid + "-ok" }, tick, el("span", {}, t("save.confirm"))),
      status,
      footer(submit, back));
    form.addEventListener("submit", async (e) => {
      e.preventDefault();
      if (!tick.checked || submit.disabled) return;
      submit.disabled = true; back.disabled = true; tick.disabled = true;
      submit.classList.add("loading");
      say(status, "busy", t("save.busy"));
      try {
        await opts.onSave(phrase);
      } catch (err) {
        submit.classList.remove("loading");
        submit.disabled = false; back.disabled = false; tick.disabled = false;
        say(status, "error", friendlyMessage(err), "warn");
        submit.focus();
        return;
      }
      renderDone();
    });
    root.append(form);
    title.focus({ preventScroll: true });
  }

  function renderDone() {
    root.replaceChildren();
    const done = el("button", { type: "button" }, t("save.doneBtn"));
    done.addEventListener("click", () => { if (opts.onDone) opts.onDone(); });
    root.append(
      el("div", { class: "pc-done", role: "status" },
        el("div", { class: "pc-tick", icon: "bigcheck" }),
        el("p", { class: "pc-done-title" }, t("save.done")),
        el("p", { class: "pc-intro" }, t("save.doneSub"))),
      footer(done));
    done.focus();
  }

  renderEditor(false);
  return {
    reset() { st = newPhrase(opts.rand); renderEditor(false); },
    focus() { const h = root.querySelector(".pc-title"); if (h) h.focus(); },
  };
}

// ---- the single phrase field ------------------------------------------------

const MISS_LIMIT = 5;
const MISS_WAIT_MS = 60 * 1000;

/**
 * mountPhraseEntry renders the one-field form into `root`.
 * opts:
 *   device    "browser" (the remembered line's noun)
 *   onSubmit  async (canonical) => void; throw an Error with .code
 *             "not-matched" | "rate-limited" (phraseauth.js), or one with
 *             .userMessage for anything else
 * Returns { focus(), reset(), form }.
 */
export function mountPhraseEntry(root, opts = {}) {
  const id = "pe-" + ++seq;
  let misses = 0;
  let lockedUntil = 0;
  // No username here: before sign-in we don't know whose phrase this is,
  // and managers offer every saved entry for the site to a current-password
  // field anyway.
  const input = el("input", {
    type: "password", id, name: "password", class: "pe-field", autocomplete: "current-password",
    placeholder: t("signin.placeholder"), autocapitalize: "off", autocorrect: "off",
    spellcheck: "false", "aria-describedby": id + "-s",
  });
  const reveal = el("button", { type: "button", class: "pe-reveal", "aria-label": t("signin.showLabel"), "aria-pressed": "false" }, t("signin.show"));
  reveal.addEventListener("click", () => {
    const show = input.type === "password";
    input.type = show ? "text" : "password";
    reveal.textContent = t(show ? "signin.hide" : "signin.show");
    reveal.setAttribute("aria-label", t(show ? "signin.hideLabel" : "signin.showLabel"));
    reveal.setAttribute("aria-pressed", String(show));
  });
  const status = el("p", { class: "status", id: id + "-s", "aria-live": "polite" });
  const submit = el("button", { type: "submit" }, t("signin.submit"));
  const form = el("form", { class: "pe", novalidate: true },
    el("label", { class: "pc-label", for: id }, t("signin.label")),
    el("div", { class: "pe-row" }, input, reveal),
    status, submit);
  input.addEventListener("input", () => {
    if (input.getAttribute("aria-invalid")) {
      input.removeAttribute("aria-invalid");
      say(status, "", "");
    }
  });
  form.addEventListener("submit", async (e) => {
    e.preventDefault();
    const canonical = normalisePhrase(input.value);
    if (!canonical) { input.focus(); return; }
    if (Date.now() < lockedUntil) {
      say(status, "error", t("signin.rateLimited"), "warn");
      return;
    }
    submit.disabled = true; input.disabled = true; reveal.disabled = true;
    submit.classList.add("loading");
    say(status, "busy", t("signin.busy"));
    let failed = null;
    try {
      await opts.onSubmit(canonical);
    } catch (err) {
      failed = err || new Error("failed");
    }
    submit.classList.remove("loading");
    submit.disabled = false; input.disabled = false; reveal.disabled = false;
    if (!failed) {
      misses = 0;
      // The phrase has done its job — it doesn't linger in the page.
      input.value = "";
      input.type = "password";
      say(status, "ok", t("signin.remembered", { device: opts.device || "browser" }), "check");
      return;
    }
    let text;
    if (failed.code === "rate-limited") {
      lockedUntil = Date.now() + MISS_WAIT_MS;
      text = t("signin.rateLimited");
    } else if (failed.code === "not-matched") {
      misses++;
      if (misses >= MISS_LIMIT) { lockedUntil = Date.now() + MISS_WAIT_MS; misses = 0; }
      text = Date.now() < lockedUntil ? t("signin.rateLimited") : t("signin.notMatched");
    } else {
      text = friendlyMessage(failed);
    }
    input.setAttribute("aria-invalid", "true");
    say(status, "error", text, "warn");
    input.focus();
    input.select();
  });
  root.replaceChildren(form);
  return {
    form,
    focus() { input.focus(); },
    reset() {
      input.value = "";
      input.type = "password";
      reveal.textContent = t("signin.show");
      reveal.setAttribute("aria-label", t("signin.showLabel"));
      reveal.setAttribute("aria-pressed", "false");
      input.removeAttribute("aria-invalid");
      say(status, "", "");
    },
  };
}

// Re-exported for tests that want to draw a phrase without the DOM.
export { randomWord };
