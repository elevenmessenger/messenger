// Shared presentation for the Donations app and its admin settings. Payment
// policy lives on the server; name/script stay encrypted through the bridge.
export const defaultDonationPresentation = {
  name: "Donate",
  script: "Thanks for being part of this team.\n\nIf you’d like to support what we do, you can make a one-off contribution. Every contribution is appreciated, and donating is completely optional.",
};
export function donationPresentation(value) {
  return {
    name: typeof value?.name === "string" && value.name.trim() ? value.name.trim().slice(0, 64) : defaultDonationPresentation.name,
    script: typeof value?.script === "string" && value.script.trim() ? value.script.trim().slice(0, 6000) : defaultDonationPresentation.script,
  };
}
export function donationMinor(value) {
  if (!/^\d{1,6}(\.\d{1,2})?$/.test(String(value).trim())) return null;
  const [whole, fraction = ""] = String(value).trim().split(".");
  const amount = Number(whole) * 100 + Number(fraction.padEnd(2, "0"));
  return amount <= 99999999 ? amount : null;
}
export function donationMoney(amount, currency) {
  return new Intl.NumberFormat(undefined, { style: "currency", currency }).format(amount / 100);
}
function node(tag, text) {
  const el = document.createElement(tag);
  if (text) el.textContent = text;
  return el;
}
export async function renderDonationSettings(el, bridge, onSaved) {
  el.textContent = "Loading donation settings…";
  try {
    const config = await bridge.donations();
    el.textContent = "";
    const form = node("form");
    form.className = "donations-settings";
    const heading = node("h3", "Donations");
    el.append(heading, form);
    const field = (label, type, value) => {
      const wrap = node("label", label + " ");
      const input = node(type === "textarea" ? "textarea" : "input");
      if (type !== "textarea") input.type = type;
      if (type === "checkbox") input.checked = value;
      else input.value = value;
      wrap.append(input); form.append(wrap);
      return input;
    };
    const enabled = field("Enable one-off contributions", "checkbox", config.enabled);
    enabled.disabled = !config.available;
    if (!config.available) form.append(node("p", "Connect Stripe in Payments to enable donations. The payment service also needs its Stripe publishable key and separate payment site configured."));
    const name = field("App name (Donate, Tip jar, Contribute…)", "text", config.name);
    name.maxLength = 64; name.required = true;
    const script = field("Welcome script (separate messages with a blank line)", "textarea", config.script);
    script.maxLength = 6000; script.rows = 6; script.required = true;
    const currencyLabel = node("label", "Currency ");
    const currency = node("select");
    for (const cur of ["eur", "usd", "gbp"]) {
      const opt = node("option", cur.toUpperCase()); opt.value = cur; currency.append(opt);
    }
    currency.value = config.currency; currencyLabel.append(currency); form.append(currencyLabel);
    const minimum = field("Minimum amount", "number", (config.minimum_minor / 100).toFixed(2));
    const suggested = field("Default amount", "number", (config.default_minor / 100).toFixed(2));
    for (const input of [minimum, suggested]) { input.min = "1"; input.max = "999999.99"; input.step = "0.01"; input.required = true; }
    const join = field("Open after a new member finishes joining", "checkbox", config.open_on_join);
    const save = node("button", "Save donations"); save.type = "submit";
    const status = node("p"); status.setAttribute("role", "status");
    form.append(save, status);
    form.onsubmit = async (event) => {
      event.preventDefault();
      const min = donationMinor(minimum.value), amount = donationMinor(suggested.value);
      if (min === null || amount === null || min < 100 || amount < min) { status.textContent = "Set a minimum of at least 1.00 and a default at or above it."; return; }
      save.disabled = true;
      try {
        await bridge.saveDonations({ enabled: enabled.checked, open_on_join: join.checked, currency: currency.value, minimum_minor: min, default_minor: amount, name: name.value, script: script.value });
        status.textContent = "Donation settings saved.";
        if (onSaved) onSaved();
      } catch (error) { status.textContent = error.message; }
      finally { save.disabled = false; }
    };
  } catch (error) { el.textContent = error.message; }
}

export function renderDonationAmount(el, config, bridge) {
  el.textContent = "";
  const form = node("form");
  const label = node("label", `Amount (${config.currency.toUpperCase()}) `);
  const amount = node("input");
  amount.type = "number"; amount.step = "0.01"; amount.required = true;
  amount.min = (config.minimum_minor / 100).toFixed(2); amount.max = "999999.99";
  amount.value = (config.default_minor / 100).toFixed(2);
  label.append(amount);
  const minimum = node("p", `Minimum ${donationMoney(config.minimum_minor, config.currency)}. This is a one-off payment.`);
  const start = node("button", "Continue to payment"); start.type = "submit";
  const status = node("p"); status.setAttribute("role", "status");
  form.append(label, minimum, start, status); el.append(form); amount.focus();
  let requestID = crypto.randomUUID();
  amount.oninput = () => { requestID = crypto.randomUUID(); status.textContent = ""; };
  form.onsubmit = async (event) => {
    event.preventDefault();
    const minor = donationMinor(amount.value);
    if (minor === null || minor < config.minimum_minor) { status.textContent = "Enter an amount at or above the minimum."; return; }
    start.disabled = true; amount.disabled = true; status.textContent = "Preparing your payment…";
    try {
      const payment = await bridge.donationIntent(minor, requestID);
      // A real link works with popup blockers and the native external-browser
      // bridge. The fragment contains only this payment's scoped capability.
      const link = node("a", "Open secure payment");
      const paymentURL = new URL(payment.payment_url);
      if (paymentURL.protocol !== "https:" || paymentURL.origin === location.origin) throw new Error("The payment site must be separate from your chat.");
      paymentURL.hash = new URLSearchParams({ ...payment, name: config.name }).toString();
      link.href = paymentURL.href;
      link.target = "_blank"; link.rel = "noopener noreferrer";
      status.textContent = ""; status.append(link);
      start.hidden = true;
    } catch (error) { status.textContent = error.message; start.disabled = false; amount.disabled = false; }
  };
}
