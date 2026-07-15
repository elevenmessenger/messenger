// GIF search: `/gif [search]` opens a COMMAND PANEL of Giphy results — tap one
// and it posts into the chat as a normal encrypted image message, from you.
// The app never fetches: all Giphy traffic goes through the host's scoped
// doorway (ctx.host.gif — search, bytes, upload), and what lands in the thread
// is an ordinary attachment blob, encrypted client-side to the thread key. The
// server never sees the search, the pick, or the bytes; Giphy sees the query
// from YOUR client (the one deliberate trade-off — see CLAUDE.md, next to
// unfurl's), authenticated with YOUR OWN free Giphy key — asked for on first
// launch, kept in this device's localStorage, never sent to the lchat server.
// Posting is direct — tap = send, like Slack's /giphy — so the same
// flow works in the native shells' command-host webview, where there is no web
// composer to stage into.
import { defineApp } from "../apps.js";
import { ICON_FILM } from "../icons.js";

// The largest GIF we'll post. Giphy's "downsized" rendition targets ~2 MB;
// this cap is the backstop when only bigger renditions exist.
export const GIF_MAX_BYTES = 8 * 1024 * 1024;

// renditionCandidates lists the POSTABLE renditions of a Giphy result, best
// first: downsized → fixed_height → original, skipping metadata-oversize ones
// (sizes arrive as strings, sometimes "0"/absent — the byte fetch re-checks
// the real length, so an unknown size stays in). The panel walks the list on
// post, so one failing URL doesn't kill the send. Pure, unit-testable.
export function renditionCandidates(images, maxBytes = GIF_MAX_BYTES) {
  const out = [];
  for (const name of ["downsized", "fixed_height", "original"]) {
    const r = images && images[name];
    if (!r || !r.url) continue;
    const size = parseInt(r.size, 10) || 0;
    if (size > maxBytes) continue;
    if (out.some((c) => c.url === r.url)) continue;
    out.push({ url: r.url, w: parseInt(r.width, 10) || 0, h: parseInt(r.height, 10) || 0 });
  }
  return out;
}

// The best single choice — candidates' head (kept for gifItems' usability gate).
export function pickRendition(images, maxBytes = GIF_MAX_BYTES) {
  return renditionCandidates(images, maxBytes)[0] || null;
}

// gifItems maps a raw Giphy data[] page to what the panel renders: a preview
// (small, fixed-height for an even grid) plus the full images map for
// pickRendition at post time. Results without a usable preview or post
// rendition are dropped. Pure, testable.
export function gifItems(data) {
  const out = [];
  for (const g of data || []) {
    if (!g || !g.images) continue;
    const p = g.images.fixed_height_small || g.images.fixed_height;
    if (!p || !p.url || !pickRendition(g.images)) continue;
    out.push({
      id: g.id || "",
      title: g.title || "GIF",
      preview: { url: p.url, w: parseInt(p.width, 10) || 0, h: parseInt(p.height, 10) || 0 },
      images: g.images,
    });
  }
  return out;
}

export const app = defineApp({
  name: "gif",
  title: "GIFs",
  glyph: "🎞️",
  logo: ICON_FILM,
  // Command-only, like /emoji: no personal thread, nothing to instantiate —
  // the command acts in the chat you typed it in.
  places: [], // command-only utility — acts where you type, lives nowhere
  initialState: () => ({}),
  events: {},

  commands: {
    "/gif": {
      desc: "find a GIF — tap one to send it here",
      args: "[search]",
      run(args, ctx) {
        const gifHost = ctx.host && ctx.host.gif;
        if (!gifHost) {
          ctx.reply({ text: "GIF search isn't available here." });
          return;
        }
        const q = (args || "").trim();
        const opened = ctx.panel({
          title: q ? `GIFs matching “${q}”` : "GIFs — tap one to send it",
          render(el, panel) {
            buildGifPanel(el, panel, ctx, gifHost, q);
          },
        });
        if (!opened) ctx.reply({ text: "Open a chat to use /gif." });
      },
    },
  },

  styles: `
.gif-search {
  width: 100%; box-sizing: border-box; margin: 0 0 8px;
  padding: 6px 10px; font: inherit; font-size: 13px; color: var(--ink);
  background: var(--bubble-them); border: 1px solid var(--border); border-radius: 8px;
}
.gif-search:focus { outline: none; border-color: var(--accent); }
.gif-grid { display: flex; flex-wrap: wrap; gap: 6px; align-items: flex-start; }
.gif-tile {
  border: none; background: var(--bubble-them); padding: 0; cursor: pointer;
  border-radius: 8px; overflow: hidden; height: 100px; position: relative;
}
.gif-tile img { display: block; height: 100px; width: auto; }
.gif-tile:hover { outline: 2px solid var(--accent); }
.gif-tile--busy::after {
  content: "Sending…"; position: absolute; inset: 0; display: flex;
  align-items: center; justify-content: center; font-size: 12px; font-weight: 600;
  color: #fff; background: rgba(0, 0, 0, 0.55);
}
.gif-status { font-size: 12px; color: var(--muted); padding: 6px 2px; }
.gif-credit { font-size: 10px; color: var(--muted); text-align: right; padding-top: 6px; }
.gif-keylink { border: none; background: none; padding: 0; font: inherit; color: var(--link); cursor: pointer; }
.gif-keyform { display: flex; flex-direction: column; gap: 8px; max-width: 46ch; padding: 4px 0 8px; }
.gif-keyintro { margin: 0; font-size: 13px; color: var(--ink); line-height: 1.45; }
.gif-keyform a { font-size: 12px; color: var(--link); }
.gif-keyrow { display: flex; gap: 6px; }
.gif-keyrow .gif-search { margin: 0; flex: 1 1 auto; }
.gif-keysave {
  flex: 0 0 auto; border: none; border-radius: 8px; padding: 6px 14px;
  font: inherit; font-size: 13px; font-weight: 600; cursor: pointer;
  background: var(--accent); color: var(--accent-ink, #fff);
}
`,
});

// The panel: a refine-search box, the result grid, a status line, and the
// attribution Giphy's terms ask for. All Giphy I/O rides the host doorway.
function buildGifPanel(el, panel, ctx, gifHost, initialQuery) {
  let posting = false;
  let searchSeq = 0;

  const search = document.createElement("input");
  search.className = "gif-search";
  search.type = "search";
  search.placeholder = "Search GIFs…";
  search.value = initialQuery;

  const grid = document.createElement("div");
  grid.className = "gif-grid";
  const status = document.createElement("div");
  status.className = "gif-status";
  const credit = document.createElement("div");
  credit.className = "gif-credit";
  credit.append("Powered by GIPHY · ");
  const keyLink = document.createElement("button");
  keyLink.type = "button";
  keyLink.className = "gif-keylink";
  keyLink.textContent = "API key…";
  keyLink.onclick = () => showKeyForm("");
  credit.appendChild(keyLink);
  // Status sits ABOVE the grid: the panel scrolls, and an error appended
  // below a tall grid would land out of view exactly when it matters.
  el.append(search, status, grid, credit);

  const setStatus = (text) => {
    status.textContent = text || "";
    status.style.display = text ? "" : "none";
  };

  // First-launch setup (and the recovery path for a rejected key): /gif uses
  // YOUR OWN free Giphy key, stored on this device only — never sent to the
  // lchat server. The form replaces the grid until a key is saved.
  const showKeyForm = (problem) => {
    grid.replaceChildren();
    setStatus("");
    const box = document.createElement("div");
    box.className = "gif-keyform";
    const intro = document.createElement("p");
    intro.className = "gif-keyintro";
    intro.textContent = problem ||
      "GIF search uses your own (free) Giphy API key — it stays on this device and is only ever sent to Giphy.";
    const how = document.createElement("a");
    how.href = "https://developers.giphy.com/dashboard/";
    how.target = "_blank";
    how.rel = "noopener noreferrer";
    how.textContent = "Get a key at developers.giphy.com";
    const row = document.createElement("div");
    row.className = "gif-keyrow";
    const input = document.createElement("input");
    input.className = "gif-search";
    input.type = "text";
    input.placeholder = "Paste your Giphy API key";
    input.autocomplete = "off";
    input.spellcheck = false;
    const save = document.createElement("button");
    save.type = "button";
    save.className = "gif-keysave";
    save.textContent = "Save";
    const submit = () => {
      const key = gifHost.setKey(input.value);
      if (!key) return;
      box.remove();
      load(search.value.trim());
    };
    save.onclick = submit;
    input.onkeydown = (e) => {
      if (e.key === "Enter") {
        e.preventDefault();
        submit();
      }
    };
    row.append(input, save);
    box.append(intro, how, row);
    grid.appendChild(box);
    input.focus();
  };

  const post = async (item, tile) => {
    if (posting) return;
    posting = true;
    tile.classList.add("gif-tile--busy");
    setStatus("");
    try {
      // Walk the acceptable renditions: a single oversize/failed download
      // falls back to the next size instead of failing the whole send.
      let r = null;
      let bytes = null;
      for (const cand of renditionCandidates(item.images)) {
        bytes = await gifHost.bytes(cand.url, GIF_MAX_BYTES);
        if (bytes) {
          r = cand;
          break;
        }
      }
      if (!bytes) throw new Error("fetch");
      const name = (item.title || "gif").toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "").slice(0, 40) || "gif";
      const att = await gifHost.upload(ctx.threadId, bytes, { name: name + ".gif", type: "image/gif", w: r.w, h: r.h });
      if (!att) throw new Error("upload");
      const sent = await ctx.emit({ text: "", attachments: [att] });
      if (!sent) throw new Error("send");
      panel.close(); // posted — the message in the feed is the result
    } catch (e) {
      console.error("gif post failed at", (e && e.message) || e);
      tile.classList.remove("gif-tile--busy");
      posting = false;
      setStatus("Couldn't send that one — try another.");
    }
  };

  const show = (items) => {
    grid.replaceChildren();
    for (const item of items) {
      const tile = document.createElement("button");
      tile.type = "button";
      tile.className = "gif-tile";
      tile.setAttribute("aria-label", "Send: " + item.title);
      const img = document.createElement("img");
      img.src = item.preview.url; // https-only Giphy CDN — allowed by img-src
      img.alt = item.title;
      img.loading = "lazy";
      tile.appendChild(img);
      tile.onclick = () => post(item, tile);
      grid.appendChild(tile);
    }
  };

  const load = async (q) => {
    const seq = ++searchSeq;
    setStatus("Searching…");
    const data = await gifHost.search(q);
    if (seq !== searchSeq) return; // a newer search superseded this one
    if (data === "key") {
      show([]);
      return showKeyForm("");
    }
    if (data === "auth") {
      show([]);
      return showKeyForm("Giphy rejected that API key — check it and save again.");
    }
    if (!data) {
      show([]);
      setStatus("Couldn't reach Giphy — check your connection and try again.");
      return;
    }
    const items = gifItems(data);
    show(items);
    setStatus(items.length ? "" : `Nothing for “${q}”. Try another search.`);
  };

  // Refining re-searches (debounced); Enter searches immediately. Escape
  // bubbles to the pane's handler, which closes the panel.
  let debounce = 0;
  search.oninput = () => {
    clearTimeout(debounce);
    debounce = setTimeout(() => load(search.value.trim()), 350);
  };
  search.onkeydown = (e) => {
    if (e.key === "Enter") {
      e.preventDefault();
      clearTimeout(debounce);
      load(search.value.trim());
    }
  };

  load(initialQuery);
}
