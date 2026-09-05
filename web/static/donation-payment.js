// Served only on the dedicated payment origin: no application modules,
// member tokens or chat keys. No chat/auth routes exist on this host.
(async () => {
  const status = document.getElementById("status");
  const form = document.getElementById("payment-form");
  const button = document.getElementById("pay");
  try {
    const params = new URLSearchParams(location.hash.slice(1));
    const key = params.get("publishable_key"), secret = params.get("client_secret");
    if (!key?.startsWith("pk_") || !secret?.startsWith("pi_")) throw new Error("Open a new payment from your team’s donation app.");
    const account = params.get("account");
    const stripe = Stripe(key, account ? { stripeAccount: account } : {});
    document.getElementById("title").textContent = params.get("name") || "Contribute";
    const showStatus = (intent) => {
      if (intent.status === "succeeded") { status.textContent = "Thank you! Your contribution has been received."; form.hidden = true; return true; }
      if (intent.status === "processing") { status.textContent = "Your payment is processing. Please don’t pay again while it completes."; form.hidden = true; return true; }
      return false;
    };
    // Read the actual intent, including on redirect/reload; URL flags never
    // establish success and a completed intent cannot be paid a second time.
    const result = await stripe.retrievePaymentIntent(secret);
    if (result.error) throw new Error(result.error.message);
    const intent = result.paymentIntent;
    document.getElementById("amount").textContent = new Intl.NumberFormat(undefined, { style: "currency", currency: intent.currency }).format(intent.amount / 100);
    if (showStatus(intent)) return;
    if (intent.status === "canceled") throw new Error("This payment was canceled. Open a new payment from your team.");
    const elements = stripe.elements({ clientSecret: secret });
    elements.create("payment").mount("#payment-element");
    status.textContent = ""; form.hidden = false;
    form.onsubmit = async (event) => {
      event.preventDefault(); button.disabled = true; status.textContent = "Confirming payment…";
      try {
        const result = await stripe.confirmPayment({ elements, confirmParams: { return_url: location.origin + location.pathname + location.hash }, redirect: "if_required" });
        if (result.error) throw new Error(result.error.message);
        if (!showStatus(result.paymentIntent)) status.textContent = "Payment hasn’t completed. Please check your payment details.";
      } catch (error) { status.textContent = error.message || "Couldn’t confirm payment. Please try again."; }
      finally { button.disabled = false; }
    };
  } catch (error) { status.textContent = error.message || "Couldn’t load payment. Please try again."; }
})();
