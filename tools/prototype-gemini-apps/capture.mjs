const usageOrigin = "https://gemini.google.com";

function isUsagePage(url) {
  try {
    const page = new URL(url);
    return page.origin === usageOrigin &&
      page.username === "" && page.password === "" && page.pathname === "/usage";
  } catch {
    return false;
  }
}

/** Bind a single browser action to the top-level document that supplied its readings. */
export function bindGeminiAppsCapture(browser, deliver) {
  const active = new Map();
  browser.tabs.onUpdated.addListener((tabId, change) => {
    if (change.status === "loading" || change.url !== undefined) active.delete(tabId);
  });
  browser.tabs.onRemoved.addListener((tabId) => active.delete(tabId));
  browser.action.onClicked.addListener(async (tab) => {
    if (!tab.active || tab.id == null || !isUsagePage(tab.url) || active.has(tab.id)) return;
    const request = {};
    active.set(tab.id, request);
    try {
      const results = await browser.scripting.executeScript({
        target: { tabId: tab.id, frameIds: [0] },
        world: "ISOLATED",
        func: readUsagePage,
      });
      const [frame] = results;
      if (active.get(tab.id) !== request || results.length !== 1 ||
          frame?.frameId !== 0 || !frame.documentId ||
          frame.result?.documentUrl !== tab.url) return;

      const confirmed = await browser.scripting.executeScript({
        target: { tabId: tab.id, documentIds: [frame.documentId] },
        world: "ISOLATED",
        func: currentUsageDocument,
      });
      if (active.get(tab.id) !== request || confirmed.length !== 1 ||
          confirmed[0].frameId !== 0 || confirmed[0].documentId !== frame.documentId ||
          confirmed[0].result !== tab.url) return;

      active.delete(tab.id);
      const { accountScope, observedAtMicros, fiveHour, weekly } = frame.result;
      await deliver({
        connection: "google.gemini-apps.plan",
        accountScope,
        observedAtMicros,
        fiveHour,
        weekly,
      });
    } catch {
      // Navigation, denied injection or a retired handoff leaves data unavailable.
    } finally {
      if (active.get(tab.id) === request) active.delete(tab.id);
    }
  });
}

// Serialized by scripting.executeScript.
function currentUsageDocument() {
  return window.top === window && document.visibilityState === "visible" ? location.href : null;
}

// Serialized by scripting.executeScript. Keep the collector self-contained.
export function readUsagePage() {
  if (window.top !== window || document.visibilityState !== "visible" ||
      location.origin !== "https://gemini.google.com" ||
      location.pathname !== "/usage") return null;

  function visible(element) {
    return element.checkVisibility({
      checkOpacity: true,
      checkVisibilityCSS: true,
      contentVisibilityAuto: true,
    });
  }

  function visibleEvidence(element) {
    if (!visible(element)) return false;
    // Layout bounds survive clipping. Qualify the element and its ancestors.
    for (let ancestor = element; ancestor; ancestor = ancestor.parentElement) {
      const style = getComputedStyle(ancestor);
      const mask = style.maskImage ?? style.webkitMaskImage;
      if (style.clip !== "auto" || style.clipPath !== "none" ||
          (mask && mask !== "none")) return false;
    }
    return true;
  }

  // Qualify these deliberately narrow English UI markers on Android before use.
  const accounts = [...document.querySelectorAll('button[aria-label^="Google Account:"], a[aria-label^="Google Account:"]')]
    .filter(visibleEvidence)
    .map((element) => /\(([^\s()]+@[^\s()]+)\)\s*$/.exec(element.ariaLabel)?.[1]);
  if (accounts.length !== 1 || !accounts[0]) return null;

  const headings = [...document.querySelectorAll("h1, h2, h3, [role=heading]")]
    .filter(visibleEvidence);
  if (!headings.some((heading) => heading.innerText.trim() === "Usage Limits")) return null;

  function verifiedReset(section) {
    const times = [...section.querySelectorAll("time[datetime]")].filter(visibleEvidence);
    if (times.length !== 1) return null;
    const time = times[0];
    const resetLabel = time.parentElement;
    // innerText alone can include clipped descendants of the reset label.
    const walker = document.createTreeWalker(resetLabel, NodeFilter.SHOW_TEXT);
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      if (node.data.trim() && !visibleEvidence(node.parentElement)) return null;
    }
    const label = resetLabel.innerText.trim();
    const text = time.innerText.trim();
    // Require a visible, unambiguous UTC timestamp tied to a reset label.
    if (!text || label !== `Resets at ${text}` || text !== time.dateTime ||
        !/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{3})?Z$/.test(text)) return null;
    const epoch = Date.parse(text);
    const canonical = text.includes(".") ? text : text.replace("Z", ".000Z");
    if (!Number.isFinite(epoch) || new Date(epoch).toISOString() !== canonical) {
      return null;
    }
    return epoch * 1000;
  }

  function windowReading(labels) {
    const matches = headings.filter((heading) => labels.includes(heading.innerText.trim()));
    if (matches.length !== 1) return null;
    const section = matches[0].closest("section, [role=region]");
    if (!section || !visible(section)) return null;

    let usedPercent = null;
    const walker = document.createTreeWalker(section, NodeFilter.SHOW_TEXT);
    const range = document.createRange();
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      const reading = /^(\d{1,3}(?:\.\d+)?)% used$/.exec(node.data.trim());
      if (!reading || !visibleEvidence(node.parentElement)) continue;
      range.selectNodeContents(node);
      if (![...range.getClientRects()].some(({ width, height }) => width > 0 && height > 0)) {
        continue;
      }
      if (usedPercent !== null || Number(reading[1]) > 100) return null;
      usedPercent = Number(reading[1]);
    }
    return { section, reading: { usedPercent, verifiedResetAtMicros: verifiedReset(section) } };
  }

  const fiveHour = windowReading(["5-hour limit", "Five-hour limit"]);
  const weekly = windowReading(["Weekly limit"]);
  if (!fiveHour || !weekly || fiveHour.section.contains(weekly.section) ||
      weekly.section.contains(fiveHour.section)) return null;
  return {
    documentUrl: location.href,
    accountScope: accounts[0],
    observedAtMicros: Date.now() * 1000,
    fiveHour: fiveHour.reading,
    weekly: weekly.reading,
  };
}
