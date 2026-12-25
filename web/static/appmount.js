// 🤖 appmount — the small pieces of mounting an app's surface that apps.js
// and the lazily loaded app UIs share: the once-per-key <style> injector, the
// contained render-failure message, and lazyRender (an app UI fetched on first
// open). Split out of apps.js to keep that file within its line budget.
import { fetchFirst } from "./lazyparts.js";

// injectStyles adds a <style> once, keyed so re-registration never duplicates
// it. This is how an app ships its own CSS *inside its own file* — no edits to
// the shared stylesheet, so a mini-app is a single self-contained module. Runs
// only in the browser (guarded so apps.js stays importable in Node tests).
export function injectStyles(key, css) {
  if (!css || typeof document === "undefined") return;
  const id = "app-style-" + key;
  if (document.getElementById(id)) return;
  const el = document.createElement("style");
  el.id = id;
  el.textContent = css;
  document.head.appendChild(el);
}

export function renderFailed(name, el, e) {
  console.error(`app "${name}" render failed:`, e);
  el.textContent = "";
  const p = document.createElement("p");
  p.style.cssText = "padding:16px;color:var(--muted);font-size:13px;line-height:1.5";
  p.textContent = `This view hit an error and couldn't load (${(e && e.message) || e}). Try reopening it.`;
  el.appendChild(p);
}

// pane → the latest renderApp call into it, so a lazy render that resolves
// late can tell whether its pane has since been handed to another render.
export const paneMounts = new WeakMap();

// lazyRender builds the `render` for an app whose interface lives in a second
// module, fetched the first time the app is opened instead of at boot. Why:
// every app module self-registers on import, so the chat page used to download
// and parse the admin panel, the Vault, and the rest on every load, for a
// screen most members never open. The app's light module keeps everything the
// host needs at boot (events, commands, chatMessage, unread); `load` returns
// the heavy module, which exports `render(state, el, ctx)` and optional
// `styles`; `name` is its row in PARTS (lazyparts.js). After the first open the
// module is cached and renders stay sync.
export function lazyRender(name, load) {
  let mod = null;
  let pending = null;
  return function render(state, el, ctx) {
    if (mod) return mod.render(state, el, ctx);
    const mount = paneMounts.get(el);
    const current = () => el.isConnected && paneMounts.get(el) === mount;
    el.setAttribute("aria-busy", "true");
    // Say something only if the fetch is slow; a fast one never flashes it.
    const slow = setTimeout(() => {
      if (current() && !el.childNodes.length) {
        const p = document.createElement("p");
        p.style.cssText = "padding:16px;color:var(--muted);font-size:13px";
        p.textContent = "Loading…";
        el.appendChild(p);
      }
    }, 300);
    if (!pending) {
      pending = fetchFirst(name, load).then((m) => {
        injectStyles(name + "-ui", m.styles);
        return (mod = m);
      });
      pending.catch(() => (pending = null)); // a failed fetch retries on the next open
    }
    pending.then(
      (m) => {
        clearTimeout(slow);
        if (!current()) return;
        el.removeAttribute("aria-busy");
        el.textContent = "";
        try {
          m.render(ctx.getState() || state, el, ctx);
        } catch (e) {
          renderFailed(name, el, e);
        }
      },
      (e) => {
        clearTimeout(slow);
        if (!current()) return;
        el.removeAttribute("aria-busy");
        renderFailed(name, el, e);
      },
    );
  };
}
