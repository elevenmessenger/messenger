// The UI icon set — every piece of interface chrome, one module. Inline,
// static, stroke-drawn SVGs in the Feather/Lucide idiom (24x24 viewBox,
// currentColor, round caps), injected only via innerHTML with these in-code
// strings — never user content. The mapping to native SF Symbols, the emoji
// policy (emoji are CONTENT — a member bot's chosen glyph, a reaction —
// never chrome), and how to add an icon: docs/icons.md.
//
// The newer icons are vendored from Lucide (https://lucide.dev, ISC); the
// originals predate the adoption and are hand-drawn in the same style.

// Curved reply arrow (hover affordance, swipe icon, composer banner).
export const ICON_REPLY =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<polyline points="9 17 4 12 9 7"></polyline>' +
  '<path d="M20 18v-2a4 4 0 0 0-4-4H4"></path></svg>';
// Optically-centered close cross (the reply banner's cancel button).
export const ICON_X =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" ' +
  'stroke-linecap="round" aria-hidden="true">' +
  '<line x1="6" y1="6" x2="18" y2="18"></line>' +
  '<line x1="18" y1="6" x2="6" y2="18"></line></svg>';
// Pencil, for the desktop hover edit affordance on your own messages.
export const ICON_EDIT =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<path d="M12 20h9"></path>' +
  '<path d="M16.5 3.5a2.1 2.1 0 0 1 3 3L7 19l-4 1 1-4Z"></path></svg>';
// Smiley, for the desktop hover "react" affordance (opens the emoji picker).
export const ICON_REACT =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<circle cx="12" cy="12" r="9"></circle>' +
  '<path d="M8 14s1.5 2 4 2 4-2 4-2"></path>' +
  '<line x1="9" y1="9" x2="9.01" y2="9"></line>' +
  '<line x1="15" y1="9" x2="15.01" y2="9"></line></svg>';
// Trash, for the "Delete" action in the message picker.
export const ICON_TRASH =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<polyline points="3 6 5 6 21 6"></polyline>' +
  '<path d="M19 6l-1 14a2 2 0 0 1-2 2H8a2 2 0 0 1-2-2L5 6m3 0V4a2 2 0 0 1 2-2h4a2 2 0 0 1 2 2v2"></path></svg>';
// Filled play triangle, for the click-to-play YouTube card.
export const ICON_PLAY =
  '<svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">' +
  '<path d="M8 5.5v13a1 1 0 0 0 1.53.85l10.2-6.5a1 1 0 0 0 0-1.7L9.53 4.65A1 1 0 0 0 8 5.5z"></path></svg>';
// Filled pushpin marking pinned chats in the thread list — solid so it stays
// crisp at ~12px, tilted via CSS for the classic "tacked on" look.
export const ICON_PIN =
  '<svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">' +
  '<path d="M16 9V4h1c.55 0 1-.45 1-1s-.45-1-1-1H7c-.55 0-1 .45-1 1s.45 1 1 1h1v5c0 1.66-1.34 ' +
  '3-3 3v2h5.97v7l1 1 1-1v-7H19v-2c-1.66 0-3-1.34-3-3z"></path></svg>';
// Slashed bell marking muted chats in the thread list — outline stroke like
// ICON_COPY so the slash reads clearly at ~12px.
export const ICON_MUTE =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<path d="M13.73 21a2 2 0 0 1-3.46 0"></path>' +
  '<path d="M18.63 13A17.9 17.9 0 0 1 18 8"></path>' +
  '<path d="M6.26 6.26A5.86 5.86 0 0 0 6 8c0 7-3 9-3 9h14"></path>' +
  '<path d="M18 8a6 6 0 0 0-9.33-5"></path>' +
  '<line x1="1" y1="1" x2="23" y2="23"></line></svg>';
// A flag, for reporting a message or a person to the space's admins.
export const ICON_REPORT =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<path d="M4 15s1-1 4-1 5 2 8 2 4-1 4-1V3s-1 1-4 1-5-2-8-2-4 1-4 1z"></path>' +
  '<line x1="4" y1="22" x2="4" y2="15"></line></svg>';
// Overlapping pages, for the "Copy" action in the mobile long-press menu.
export const ICON_COPY =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<rect x="9" y="9" width="12" height="12" rx="2"></rect>' +
  '<path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"></path></svg>';
// Two speech bubbles, the second budding out from behind the first — "Reply in
// thread". Deliberately NOT a second reply arrow: it sits immediately beside
// Reply in the desktop hover strip, and two arrows a few pixels apart read as
// one control drawn twice. Bubble-begets-bubble says "a conversation branching
// off this message" before the tooltip has to. (Lucide: messages-square)
export const ICON_THREAD =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<path d="M16 10a2 2 0 0 1-2 2H6.828a2 2 0 0 0-1.414.586l-2.202 2.202A.71.71 0 0 1 2 14.286V4a2 2 0 0 1 2-2h10a2 2 0 0 1 2 2z"></path>' +
  '<path d="M20 9a2 2 0 0 1 2 2v10.286a.71.71 0 0 1-1.212.502l-2.202-2.202A2 2 0 0 0 17.172 19H10a2 2 0 0 1-2-2v-1"></path></svg>';
// Arrows folding in toward a line — "Convert to thread": take the reply chain
// stacked under this message and collapse it out of the transcript. NOT the
// thread glyph again: that verb is about where the NEXT reply goes, this one is
// about tidying replies that already happened, and the picker's rows are
// icon-only. (Lucide: fold-vertical)
export const ICON_FOLD_IN =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<path d="M12 22v-6"></path><path d="M12 8V2"></path>' +
  '<path d="M4 12H2"></path><path d="M10 12H8"></path>' +
  '<path d="M16 12h-2"></path><path d="M22 12h-2"></path>' +
  '<path d="m15 19-3-3-3 3"></path><path d="m15 5-3 3-3-3"></path></svg>';
// Chain link, for the "Copy link" message-permalink action (issue #893).
export const ICON_LINK =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<path d="M9 17H7A5 5 0 0 1 7 7h2"></path>' +
  '<path d="M15 7h2a5 5 0 1 1 0 10h-2"></path>' +
  '<line x1="8" y1="12" x2="16" y2="12"></line></svg>';

// Dropdown caret (the Views button). (Lucide: chevron-down)
export const ICON_CHEVRON_DOWN =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<path d="m6 9 6 6 6-6"></path></svg>';
// Back (mobile thread header). (Lucide: chevron-left)
export const ICON_CHEVRON_LEFT =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<path d="m15 18-6-6 6-6"></path></svg>';
// The thread-header kebab. (Lucide: ellipsis-vertical)
export const ICON_MORE_VERTICAL =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<circle cx="12" cy="12" r="1"></circle><circle cx="12" cy="5" r="1"></circle><circle cx="12" cy="19" r="1"></circle></svg>';
// Memory — the AI scratchpad (dropdown row + the memory app's mark). (Lucide: brain)
export const ICON_BRAIN =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<path d="M12 5a3 3 0 1 0-5.997.125 4 4 0 0 0-2.526 5.77 4 4 0 0 0 .556 6.588A4 4 0 1 0 12 18Z"></path><path d="M12 5a3 3 0 1 1 5.997.125 4 4 0 0 1 2.526 5.77 4 4 0 0 1-.556 6.588A4 4 0 1 1 12 18Z"></path><path d="M15 13a4.5 4.5 0 0 1-3-4 4.5 4.5 0 0 1-3 4"></path><path d="M17.599 6.5a3 3 0 0 0 .399-1.375"></path><path d="M6.003 5.125A3 3 0 0 0 6.401 6.5"></path><path d="M3.477 10.896a4 4 0 0 1 .585-.396"></path><path d="M19.938 10.5a4 4 0 0 1 .585.396"></path><path d="M6 18a4 4 0 0 1-1.967-.516"></path><path d="M19.967 17.484A4 4 0 0 1 18 18"></path></svg>';
// To-do's mark. (Lucide: square-check)
export const ICON_SQUARE_CHECK =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<rect width="18" height="18" x="3" y="3" rx="2"></rect><path d="m9 12 2 2 4-4"></path></svg>';
// Reminders' mark. (Lucide: alarm-clock)
export const ICON_ALARM_CLOCK =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<circle cx="12" cy="13" r="8"></circle><path d="M12 9v4l2 2"></path><path d="M5 3 2 6"></path><path d="m22 6-3-3"></path><path d="M6.38 18.7 4 21"></path><path d="M17.64 18.67 20 21"></path></svg>';
// Bookmarks' mark. (Lucide: bookmark)
export const ICON_BOOKMARK =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<path d="m19 21-7-4-7 4V5a2 2 0 0 1 2-2h10a2 2 0 0 1 2 2v16z"></path></svg>';
// Poll's mark. (Lucide: chart-column)
export const ICON_CHART_COLUMN =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<path d="M3 3v16a2 2 0 0 0 2 2h16"></path><path d="M18 17V9"></path><path d="M13 17V5"></path><path d="M8 17v-3"></path></svg>';
// Board's mark. (Lucide: presentation)
export const ICON_PRESENTATION =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<path d="M2 3h20"></path><path d="M21 3v11a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V3"></path><path d="m7 21 5-5 5 5"></path></svg>';
// Vault's mark. (Lucide: lock)
export const ICON_LOCK =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<rect width="18" height="11" x="3" y="11" rx="2" ry="2"></rect><path d="M7 11V7a5 5 0 0 1 10 0v4"></path></svg>';
// Emoji picker app's mark. (Lucide: smile)
export const ICON_SMILE =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<circle cx="12" cy="12" r="10"></circle><path d="M8 14s1.5 2 4 2 4-2 4-2"></path><line x1="9" x2="9.01" y1="9" y2="9"></line><line x1="15" x2="15.01" y1="9" y2="9"></line></svg>';
// GIF app's mark. (Lucide: film)
export const ICON_FILM =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<rect width="18" height="18" x="3" y="3" rx="2"></rect><path d="M7 3v18"></path><path d="M3 7.5h4"></path><path d="M3 12h18"></path><path d="M3 16.5h4"></path><path d="M17 3v18"></path><path d="M17 7.5h4"></path><path d="M17 16.5h4"></path></svg>';
// Admin's mark. (Lucide: wrench)
export const ICON_WRENCH =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<path d="M14.7 6.3a1 1 0 0 0 0 1.4l1.6 1.6a1 1 0 0 0 1.4 0l3.77-3.77a6 6 0 0 1-7.94 7.94l-6.91 6.91a2.12 2.12 0 0 1-3-3l6.91-6.91a6 6 0 0 1 7.94-7.94l-3.76 3.76z"></path></svg>';
// The view toggle's Chat mark. (Lucide: message-circle)
export const ICON_MESSAGE_CIRCLE =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<path d="M7.9 20A9 9 0 1 0 4 16.1L2 22Z"></path></svg>';
// The view toggle's Split mark — two panes side by side. (Lucide: columns-2)
export const ICON_COLUMNS =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<rect width="18" height="18" x="3" y="3" rx="2"></rect><path d="M12 3v18"></path></svg>';
// Agents' mark — a shell prompt, matching its native SF Symbol "terminal".
// (Lucide: square-terminal)
export const ICON_TERMINAL_SQUARE =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<path d="m7 11 2-2-2-2"></path><path d="M11 13h4"></path>' +
  '<rect width="18" height="18" x="3" y="3" rx="2" ry="2"></rect></svg>';
// App Studio's mark. (Lucide: puzzle)
export const ICON_PUZZLE =
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" ' +
  'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
  '<path d="M15.39 4.39a1 1 0 0 0 1.68-.474 2.5 2.5 0 1 1 3.014 3.015 1 1 0 0 0-.474 1.68l1.683 1.682a2.414 2.414 0 0 1 0 3.414L19.61 15.39a1 1 0 0 1-1.68-.474 2.5 2.5 0 1 0-3.014 3.015 1 1 0 0 1 .474 1.68l-1.683 1.682a2.414 2.414 0 0 1-3.414 0L8.61 19.61a1 1 0 0 0-1.68.474 2.5 2.5 0 1 1-3.014-3.015 1 1 0 0 0 .474-1.68l-1.683-1.682a2.414 2.414 0 0 1 0-3.414L4.39 8.61a1 1 0 0 1 1.68.474 2.5 2.5 0 1 0 3.014-3.015 1 1 0 0 1-.474-1.68l1.683-1.682a2.414 2.414 0 0 1 3.414 0z"></path></svg>';
