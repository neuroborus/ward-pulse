/** Deliver normalized data once to an extension-owned result document. */
export function bindLocalHandoff(browser) {
  const resultPage = browser.runtime.getURL("result.html");
  const pending = new Map();

  browser.runtime.onMessage.addListener((message, sender, reply) => {
    const ticket = message?.takeGeminiAppsObservation;
    if (typeof ticket !== "string" ||
        sender.id !== browser.runtime.id || sender.frameId !== 0 ||
        sender.url !== `${resultPage}#${ticket}`) return;
    const entry = pending.get(ticket);
    discard(ticket);
    if (entry && performance.now() <= entry.deadline) reply(entry.observation);
  });

  function discard(ticket) {
    clearTimeout(pending.get(ticket)?.timeout);
    pending.delete(ticket);
  }

  return async (observation) => {
    const ticket = crypto.randomUUID();
    const lifetime = 30_000;
    const timeout = setTimeout(() => discard(ticket), lifetime);
    pending.set(ticket, { observation, deadline: performance.now() + lifetime, timeout });
    try {
      await browser.tabs.create({ url: `${resultPage}#${ticket}` });
    } catch {
      discard(ticket);
    }
  };
}
