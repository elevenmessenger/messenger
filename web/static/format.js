// Text formatting helpers. Pure functions so they can be unit-tested in Node;
// the DOM rendering that consumes these lives in chat.js.

// Matches http(s):// URLs, bare www. hosts, and scheme-less "host.tld" domains.
// The bare case is validated against a TLD allowlist (see linkHref) so file names
// and abbreviations (node.js, index.html, e.g., main.go) aren't turned into links.
const URL_RE = /https?:\/\/[^\s<]+|www\.[^\s<]+|[a-z0-9][a-z0-9-]*(?:\.[a-z0-9-]+)+(?:\/[^\s<]*)?/gi;

// Trailing punctuation that's almost certainly sentence punctuation, not URL.
const TRAILING = /[.,!?;:'")\]}]+$/;

const SCHEME_RE = /^https?:\/\//i;
const WWW_RE = /^www\./i;
// TLDs we treat a scheme-less "host.tld" as a link for: common gTLDs + ccTLDs.
// File extensions (js, html, css, py, go, md, sh, so, txt, json…) are deliberately
// excluded so "node.js" / "index.html" don't become links.
const BARE_TLDS = new Set(
  ("com org net edu gov int io ie co dev app ai me tv fm gg news info biz xyz " +
    "eu uk us ca au nz de fr es it nl se no fi dk pl pt be ch at gr jp kr cn in " +
    "br mx za ru").split(" ")
);

// The http(s) href for a matched token, or null if it isn't really a link.
function linkHref(token) {
  if (SCHEME_RE.test(token)) return token;
  if (WWW_RE.test(token)) return "https://" + token;
  const host = token.split(/[/?#]/)[0];
  const labels = host.split(".");
  if (labels.length >= 2 && BARE_TLDS.has(labels[labels.length - 1].toLowerCase())) {
    return "https://" + token;
  }
  return null;
}

// tokenizeText splits a message into an ordered list of tokens:
//   { text }            → plain text (render as a text node)
//   { text, href }      → a link (render as an <a>, href is always http(s)://)
// Splitting (rather than building HTML) keeps rendering XSS-safe: callers only
// ever create text nodes and anchors with a validated href.
export function tokenizeText(text) {
  text = text == null ? "" : String(text);
  const tokens = [];
  let last = 0;
  for (const m of text.matchAll(URL_RE)) {
    const match = m[0];
    const offset = m.index;
    let url = match;
    let trail = "";
    const tm = url.match(TRAILING);
    if (tm) {
      trail = tm[0];
      url = url.slice(0, url.length - trail.length);
    }
    const bare = !SCHEME_RE.test(url) && !WWW_RE.test(url);
    // A scheme-less candidate glued to a preceding word char or '@' is mid-word or
    // an email's domain — leave it as plain text.
    if (bare && offset > 0 && /[\w@.]/.test(text[offset - 1])) continue;
    const href = linkHref(url);
    if (!href) continue; // e.g. "node.js" / "index.html" — not a link
    if (offset > last) tokens.push({ text: text.slice(last, offset) });
    tokens.push({ text: url, href });
    if (trail) tokens.push({ text: trail });
    last = offset + match.length;
  }
  if (last < text.length) tokens.push({ text: text.slice(last) });
  if (tokens.length === 0) tokens.push({ text: "" });
  return tokens;
}

// Inline formatting markers (single level, no nesting):
//   `code`   **bold**   *italic*   _italic_   ~strike~
// Underscore italics require word boundaries so file_names don't italicize.
// (Hyphens are deliberately NOT a marker — they appear too often in normal text,
// e.g. dates and "well-known", to be a safe delimiter.)
const FORMAT_RE = /`([^`\n]+)`|\*\*([^*\n]+)\*\*|\*([^*\n]+)\*|(?<![\w])_([^_\n]+)_(?![\w])|~([^~\n]+)~/g;

function formatSegment(text, out) {
  let last = 0;
  for (const m of text.matchAll(FORMAT_RE)) {
    if (m.index > last) out.push({ text: text.slice(last, m.index) });
    let mark, content;
    if (m[1] != null) [mark, content] = ["code", m[1]];
    else if (m[2] != null) [mark, content] = ["b", m[2]];
    else if (m[3] != null) [mark, content] = ["i", m[3]];
    else if (m[4] != null) [mark, content] = ["i", m[4]];
    else [mark, content] = ["s", m[5]];
    out.push({ text: content, mark });
    last = m.index + m[0].length;
  }
  if (last < text.length) out.push({ text: text.slice(last) });
}

// richTokens splits a message into ordered render tokens, combining links and
// inline formatting:
//   { text }              → plain text
//   { text, href }        → a link (http(s):// only) — never formatted inside
//   { text, mark }        → formatted run; mark ∈ b | i | s | code
// Links take precedence (we don't format inside a URL). Pure + flat (no nesting)
// so chat.js builds DOM with text nodes + a single wrapper element each — no
// innerHTML, so it stays XSS-safe.
export function richTokens(text) {
  const tokens = [];
  for (const t of tokenizeText(text)) {
    if (t.href) tokens.push(t);
    else formatSegment(t.text, tokens);
  }
  return tokens.filter((t) => t.text !== "" || t.href);
}

// Build a short, plain-text preview of a message for a reply quote. Collapses
// whitespace and truncates long text; when a message has no text (e.g. a photo
// only), falls back to a label for its first attachment so the quote still says
// something. Pure so the reply UI in chat.js stays testable.
export function replySnippet(payload, max = 140) {
  const clamp = (s) => (s.length > max ? s.slice(0, max - 1).trimEnd() + "…" : s);
  const text = (payload && payload.text ? String(payload.text) : "").replace(/\s+/g, " ").trim();
  if (text) return clamp(text);
  const atts = payload && Array.isArray(payload.attachments) ? payload.attachments : [];
  if (atts.length) {
    const a = atts[0] || {};
    if (a.type && a.type.startsWith("image/")) return "📷 Photo";
    return clamp("📎 " + (a.name || "Attachment"));
  }
  return "";
}

// Counts the emoji in a message whose only content is emoji (plus whitespace),
// returning 0 for anything else. Used to render short all-emoji messages large
// and bubble-less (à la Messages). Grapheme-segmented so ZWJ families (👨‍👩‍👧‍👦),
// skin-tone modifiers (👍🏽) and flags (🇬🇧) each count as one. Any non-emoji,
// non-whitespace grapheme (a letter, a digit, punctuation) means it's normal
// text, not pure emoji. Pure so the render path in chat.js stays testable.
const EMOJI_GRAPHEME = /\p{Extended_Pictographic}|\p{Regional_Indicator}/u;
export function emojiOnlyCount(text) {
  const s = (text == null ? "" : String(text)).trim();
  if (!s) return 0;
  let count = 0;
  for (const { segment } of new Intl.Segmenter(undefined, { granularity: "grapheme" }).segment(s)) {
    if (/^\s+$/u.test(segment)) continue; // whitespace between emoji is allowed
    if (!EMOJI_GRAPHEME.test(segment)) return 0; // a non-emoji grapheme → it's text
    if (++count > 3) return 0; // more than 3 → render as a normal message
  }
  return count;
}

// Summarise who's currently typing into a subtle one-liner. Past two names it
// collapses to "Several people…" so the line never grows unbounded. Pure so the
// presence UI in chat.js stays testable; the caller renders it with textContent
// (the names are attacker-controlled).
export function typingSummary(names) {
  const list = Array.isArray(names) ? names.filter(Boolean) : [];
  if (list.length === 0) return "";
  if (list.length === 1) return `${list[0]} is typing…`;
  if (list.length === 2) return `${list[0]} and ${list[1]} are typing…`;
  return "Several people are typing…";
}

// Auto-title for a group with no explicit name: the member names (pass the
// OTHER members — the viewer excludes themselves), joined naturally and
// collapsed past three into "A, B & N more" so the header never grows unbounded:
//   []                    → "Group"   (fallback: just you / unknown)
//   [A]                   → "A"
//   [A, B]                → "A & B"
//   [A, B, C]             → "A, B & C"
//   [A, B, C, D, …]       → "A, B & N more"   (N = names.length - 2)
// Pure so the header/list rendering in chat.js stays testable.
export function autoGroupTitle(names) {
  const list = Array.isArray(names) ? names.filter(Boolean) : [];
  const n = list.length;
  if (n === 0) return "Group";
  if (n === 1) return list[0];
  if (n === 2) return `${list[0]} & ${list[1]}`;
  if (n === 3) return `${list[0]}, ${list[1]} & ${list[2]}`;
  return `${list[0]}, ${list[1]} & ${n - 2} more`;
}

// Human-readable file size, e.g. 1536 → "1.5 KB".
export function formatBytes(n) {
  if (!Number.isFinite(n) || n < 0) return "";
  if (n < 1024) return n + " B";
  const units = ["KB", "MB", "GB"];
  let v = n / 1024;
  let i = 0;
  while (v >= 1024 && i < units.length - 1) {
    v /= 1024;
    i++;
  }
  return (v < 10 ? v.toFixed(1) : Math.round(v)) + " " + units[i];
}
