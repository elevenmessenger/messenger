// Text formatting helpers. Pure functions so they can be unit-tested in Node;
// the DOM rendering that consumes these lives in chat.js.

// Matches http(s):// URLs and bare www. hosts. Deliberately narrow: only these
// become links, so things like "javascript:" or "mailto:" are never linkified.
const URL_RE = /(https?:\/\/[^\s<]+|www\.[^\s<]+)/gi;

// Trailing punctuation that's almost certainly sentence punctuation, not URL.
const TRAILING = /[.,!?;:'")\]}]+$/;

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
    if (offset > last) tokens.push({ text: text.slice(last, offset) });

    let url = match;
    let trail = "";
    const tm = url.match(TRAILING);
    if (tm) {
      trail = tm[0];
      url = url.slice(0, url.length - trail.length);
    }
    const href = /^https?:\/\//i.test(url) ? url : "https://" + url;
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
