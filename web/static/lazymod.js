// 🤖 lazymod: stand-ins for a module's functions that fetch the module the
// first time one is called. Why: shell.js imported every surface statically,
// so the chat page downloaded and parsed the thread ⋮ menu, the new-chat
// picker and the rest on every load, before anyone tapped anything. A
// stand-in always returns a promise, so only functions whose callers don't
// need a synchronous answer can be swapped this way. The load function must
// use an absolute "/static/…" specifier so the page's import map sends it to
// the same versioned URL the rest of the app uses. `name` is its row in PARTS.
import { fetchFirst } from "./lazyparts.js";

export function lazyFns(name, load, names) {
  let pending = null;
  const get = () => {
    if (!pending) {
      pending = fetchFirst(name, load);
      pending.catch((e) => {
        pending = null; // a failed fetch (offline) retries on the next call
        console.error("module failed to load:", e);
      });
    }
    return pending;
  };
  const out = {};
  for (const n of names) out[n] = (...args) => get().then((m) => m[n](...args));
  return out;
}
