import { receiptLifetimeMs } from "./receipt.mjs";

/** Deliver a preview once to an extension-owned result document. */
export function bindLocalHandoff(browser) {
  const resultPage = browser.runtime.getURL("result.html");
  const pending = new Map();

  browser.runtime.onMessage.addListener((message, sender, reply) => {
    const ticket = message?.takeGeminiAppsObservation;
    if (typeof ticket !== "string" ||
        sender.id !== browser.runtime.id || sender.frameId !== 0 ||
        sender.url !== `${resultPage}#${ticket}`) return;
    const entry = pending.get(ticket);
    if (!entry) return;
    discard(ticket);
    const remainingMs = entry.remaining();
    if (remainingMs > 0) reply({ ...entry.preview, remainingMs });
  });

  function discard(ticket) {
    clearTimeout(pending.get(ticket)?.timeout);
    pending.delete(ticket);
  }

  return async (preview, deadline) => {
    const expiresAt = preview.capturedAtMs + receiptLifetimeMs;
    const remaining = () => Math.min(expiresAt - Date.now(), deadline - performance.now());
    const lifetime = remaining();
    if (!(lifetime > 0) || Date.now() < preview.capturedAtMs) return;

    const ticket = crypto.randomUUID();
    const timeout = setTimeout(() => discard(ticket), lifetime);
    pending.set(ticket, { preview, remaining, timeout });
    try {
      await browser.tabs.create({ url: `${resultPage}#${ticket}` });
    } catch {
      discard(ticket);
    }
  };
}
