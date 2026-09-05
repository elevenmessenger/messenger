// A bounded native read keeps the member's private key outside the webview.
export function contributionNativeReader(post, target = window) {
  const pending = new Map();
  target.contributeNativeReply = (id, result) => {
    const entry = pending.get(id); if (!entry) return;
    pending.delete(id); clearTimeout(entry.timer);
    if (result.error) entry.reject(new Error(result.error)); else entry.resolve(result);
  };
  return operation => new Promise((resolve, reject) => {
    const id = crypto.randomUUID();
    const timer = setTimeout(() => { pending.delete(id); reject(new Error('Native Contribute is unavailable. Update the app and try again.')); }, 15000);
    pending.set(id, { resolve, reject, timer });
    post({ contributeRead: { id, operation } });
  });
}
