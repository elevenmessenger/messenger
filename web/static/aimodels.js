// 🤖 The admin console's model picker, as data (docs/ai-providers.md). The
// space's bot sidecar reports its provider's catalog; this turns it into the
// <select> options, so the picker lists the models the provider actually
// serves instead of a fixed set of Claude models. Pure, so it's Node-tested
// (test/aimodels.test.mjs).

// modelOptions returns [value, label] pairs: "" (the provider's default) first,
// then the catalog. `saved` is the bot's current choice: kept as an option even
// when the catalog doesn't list it (an older provider's model), so opening and
// saving the editor never changes it silently.
export function modelOptions(catalog, saved = "") {
  const models = (catalog && Array.isArray(catalog.models)) ? catalog.models : [];
  const def = models.find((m) => m.id === catalog.default);
  const out = [["", def ? `Default model (${def.label})` : "Default model"]];
  for (const m of models) out.push([m.id, m.label || m.id]);
  if (saved && !models.some((m) => m.id === saved)) {
    out.push([saved, `${saved} (not offered by ${catalog?.provider || "this provider"})`]);
  }
  return out;
}

// fillModelSelect replaces a <select>'s options (textContent only: the labels
// come from the sidecar, so they're never parsed as HTML).
export function fillModelSelect(select, catalog, saved = "") {
  select.replaceChildren();
  for (const [value, label] of modelOptions(catalog, saved)) {
    const o = document.createElement("option");
    o.value = value;
    o.textContent = label;
    select.appendChild(o);
  }
  select.value = saved || "";
}
