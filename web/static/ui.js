// Small, framework-free UI helpers, kept here so they can be unit-tested in Node.

// shouldSend decides whether a keydown in the composer should send the message.
//
// Desktop (precise pointer): Enter sends, Shift+Enter inserts a newline.
// Mobile/touch (coarse pointer): Enter always inserts a newline; you send with
// the on-screen button instead. `coarse` is matchMedia('(pointer: coarse)').
export function shouldSend(e, coarse) {
  return e.key === "Enter" && !e.shiftKey && !coarse;
}
