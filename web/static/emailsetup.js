// 🤖 The email setup modal — Rails Jelly's Google integration surface, ported:
// enter the team's shared address, MX-detect the host, and either walk the
// one-click Google OAuth connect (with a live status panel polling
// /api/google/status) or show the Postmark webhook instructions. Self-contained
// module: app.js only needs to call showEmailSetupModal() from the sidebar.

import { el, fullTime } from "./ui.js";
import { api } from "./api.js";

const POLL_MS = 3000;

// app.js's modal() is module-private, so this clones its exact DOM shape into
// the same #modal-root (scrim click and ✕ both close; focus lands on close).
function modal(title, ...content) {
  const root = document.getElementById("modal-root");
  const close = () => root.replaceChildren();
  const scrim = el("div", { class: "modal-scrim", onclick: (e) => { if (e.target === scrim) close(); } },
    el("div", { class: "modal", role: "dialog", "aria-label": title },
      el("button", { class: "ghost modal-close", "aria-label": "Close", onclick: close },
        "✕"),
      el("h2", {}, title),
      ...content.filter(Boolean)));
  root.replaceChildren(scrim);
  scrim.querySelector(".modal-close").focus();
  return close;
}

// Human wording for the server's error codes — status must never surface a
// bare code at a person.
function humanGoogleError(st) {
  if (st.needs_reauth || st.error === "needs_reauth") {
    return "Google needs you to reconnect (the authorization was revoked or expired).";
  }
  if (st.error === "pubsub_not_configured") {
    return "Server is missing GOOGLE_PUBSUB_TOPIC — inbound push can't start until an operator configures the Pub/Sub topic.";
  }
  if (st.error === "history_gap") {
    return "Gmail's change history moved past what this server has seen — disconnect and reconnect to resync.";
  }
  if (st.error) return "Google integration error: " + st.error;
  if (st.last_error?.error) return "Last Google API error: " + st.last_error.error;
  return "";
}

async function openConsentTab(status) {
  try {
    const { url } = await api.get("/api/google/connect-url");
    window.open(url, "_blank", "noopener");
    status.textContent = "Waiting for Google… finish the consent in the new tab.";
  } catch (err) {
    status.textContent = err.message;
  }
}

export function showEmailSetupModal() {
  const addr = el("input", { type: "email", placeholder: "you@yourcompany.com", "aria-label": "Your shared email address" });
  addr.style.flex = "1";
  const result = el("div", {});
  const status = el("p", { class: "inline-note", role: "status" });
  const detectBtn = el("button", { class: "primary" }, "Detect");

  detectBtn.addEventListener("click", async () => {
    const address = addr.value.trim();
    if (!address.includes("@")) {
      status.textContent = "Enter the shared address your team receives mail on.";
      return;
    }
    detectBtn.disabled = true;
    status.textContent = "Checking MX records…";
    try {
      const verdict = await api.post("/api/email-setup/detect", { address });
      status.textContent = "";
      if (verdict.provider === "google") renderGooglePanel(result, status, verdict);
      else renderPostmarkPanel(result, verdict);
    } catch (err) {
      status.textContent = "Detection failed: " + err.message;
    }
    detectBtn.disabled = false;
  });
  addr.addEventListener("keydown", (e) => { if (e.key === "Enter") detectBtn.click(); });

  modal("Email setup",
    el("p", { class: "inline-note" },
      "Where does your team's mail live? Google-hosted addresses get a one-click connection; everything else routes through the Postmark inbound webhook."),
    el("div", { class: "form-row" }, el("label", {}, "Address"), addr, detectBtn),
    result,
    status);
}

// ---- Google branch: connect button + live status panel -------------------------

function renderGooglePanel(result, status, verdict) {
  const panel = el("div", {});
  result.replaceChildren(
    el("h3", {}, "Google hosts mail for " + verdict.domain),
    verdict.google_configured
      ? null
      : el("p", { class: "inline-note" },
        "This server has no Google OAuth client yet — an operator must set GOOGLE_CLIENT_ID and GOOGLE_CLIENT_SECRET before Connect will work."),
    panel);
  startStatusPolling(panel, status, verdict.google_configured);
}

// Poll status every 3s while the panel is still in the document — closing the
// modal detaches it, which ends the loop.
function startStatusPolling(panel, status, configured) {
  const tick = async () => {
    if (!panel.isConnected) return;
    try {
      paintGoogleStatus(panel, status, await api.get("/api/google/status"), configured);
    } catch (err) {
      status.textContent = "Status check failed: " + err.message;
    }
    setTimeout(tick, POLL_MS);
  };
  tick();
}

function paintGoogleStatus(panel, status, st, configured) {
  const rows = [];
  const errText = humanGoogleError(st);

  if (!st.connected) {
    const connect = el("button", { class: "primary", onclick: () => openConsentTab(status) }, "Connect Google");
    if (!configured && !st.google_configured) connect.disabled = true;
    rows.push(
      el("p", {}, "Not connected yet. Connecting grants this server permission to read new mail (for the inbox) and send replies as your address."),
      el("div", { class: "form-row" }, connect));
  } else {
    rows.push(el("div", { class: "list-row" },
      el("span", { class: "grow" }, "Connected as ", el("strong", {}, st.email || "Google account"))));
    rows.push(el("p", { class: "inline-note" },
      st.watch_expiration
        ? "Inbound push is active — the Gmail watch renews itself and currently runs until " + fullTime(st.watch_expiration) + "."
        : "Inbound push is not set up yet — see the error below."));
    if (st.push_url) {
      const pushInput = el("input", { type: "text", readonly: "readonly", value: st.push_url, "aria-label": "Pub/Sub push URL" });
      pushInput.style.width = "100%";
      pushInput.addEventListener("focus", () => pushInput.select());
      rows.push(
        el("p", { class: "inline-note" },
          "Point your Google Cloud Pub/Sub push subscription here (shown while this server session lives — only a hash is stored):"),
        pushInput);
    }
    const buttons = [];
    if (st.needs_reauth) {
      buttons.push(el("button", { class: "primary", onclick: () => openConsentTab(status) }, "Reconnect"));
    }
    buttons.push(el("button", {
      class: "ghost danger", onclick: async () => {
        try {
          await api.post("/api/google/disconnect");
          status.textContent = "Disconnected.";
        } catch (err) {
          status.textContent = err.status === 401 ? "Only admins can disconnect Google." : "Disconnect failed: " + err.message;
        }
      },
    }, "Disconnect"));
    rows.push(el("div", { class: "form-row" }, ...buttons));
  }
  if (errText) rows.push(el("p", { class: "inline-note danger", role: "alert" }, errText));
  panel.replaceChildren(...rows);
}

// ---- non-Google branch: Postmark webhook instructions ----------------------------

function renderPostmarkPanel(result, verdict) {
  const urlInput = el("input", { type: "text", readonly: "readonly", value: verdict.webhook_url, "aria-label": "Postmark webhook URL" });
  urlInput.style.width = "100%";
  urlInput.addEventListener("focus", () => urlInput.select());
  result.replaceChildren(
    el("h3", {}, verdict.domain + " isn't Google-hosted"),
    el("p", { class: "inline-note" },
      "Route inbound mail through Postmark instead: create an inbound message stream for ", el("strong", {}, verdict.domain),
      " and set its webhook to this team's endpoint — replace the placeholder with the inbound token from provisioning (jelly add-team prints it):"),
    urlInput,
    el("p", { class: "inline-note" },
      "Outbound replies need POSTMARK_SERVER_TOKEN set in this team's environment; without it Jelly stores replies but doesn't email them."));
}
