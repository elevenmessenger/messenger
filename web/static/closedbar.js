// The banner that takes the composer's place when nothing can be sent: a closed
// DM (issue #578), or 🤖 a space that has signed this browser out
// (turnedaway.js). It occupies the composer's layout slot — inline, never
// floating over the feed. What was being typed stays in the hidden composer.
export function paintClosedState(root, threadId, host) {
  const away = (host && host.turnedAway && host.turnedAway()) || "";
  const closed = !!away || !!(host && host.dmClosed && host.dmClosed(threadId));
  // Direct children only: a docked thread pane nests its own ".composer",
  // and this paint must never grab that one by first match.
  const compose = root.querySelector(":scope > .composer");
  const float = root.querySelector(":scope > .composer-float");
  const paneCompose = root.querySelector(".chatapp-thread-composer");
  let bar = root.querySelector(":scope > .dm-closed-bar");
  if (!closed) {
    if (bar) bar.remove();
    if (compose) compose.classList.remove("hidden");
    if (float) float.classList.remove("hidden");
    if (paneCompose) paneCompose.classList.remove("hidden");
    return;
  }
  if (compose) compose.classList.add("hidden");
  if (float) float.classList.add("hidden");
  if (paneCompose) paneCompose.classList.add("hidden");
  if (bar && bar.classList.contains("signed-out") === !!away) return; // already painted; keep any inline error it shows
  if (bar) bar.remove();
  bar = document.createElement("div");
  bar.className = "dm-closed-bar";
  const text = document.createElement("span");
  if (away) {
    bar.classList.add("signed-out");
    bar.setAttribute("role", "status");
    text.textContent = away;
    bar.appendChild(text);
    root.appendChild(bar);
    return;
  }
  text.textContent = "This conversation is closed.";
  bar.appendChild(text);
  const reopen = document.createElement("button");
  reopen.type = "button";
  reopen.textContent = "Reopen";
  reopen.onclick = async () => {
    reopen.disabled = true;
    const r = host && host.reopenDM ? await host.reopenDM(threadId) : { ok: false };
    if (r && r.ok) return; // the host repaints; the banner unmounts itself
    reopen.disabled = false;
    // "dms closed" = their DM door (issue #578); anything else is transient.
    text.textContent =
      r && String(r.error).includes("dms closed")
        ? "They're not accepting direct messages right now."
        : "Couldn't reopen — try again.";
  };
  bar.appendChild(reopen);
  root.appendChild(bar);
}
