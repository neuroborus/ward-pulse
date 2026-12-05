import { accountFingerprint, receiptLifetimeMs, validReceiptReadings } from "./receipt.mjs";
import { usagePageUrl } from "./usage-target.mjs";

const usagePage = new URL(usagePageUrl);

function isUsagePage(url) {
  try {
    const page = new URL(url);
    return page.origin === usagePage.origin && page.pathname === usagePage.pathname &&
      page.username === "" && page.password === "";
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
  browser.tabs.onReplaced?.addListener((addedTabId, removedTabId) => active.delete(removedTabId));
  browser.action.onClicked.addListener(async (tab) => {
    if (!tab.active || tab.id == null || !isUsagePage(tab.url) || active.has(tab.id)) return;
    const request = {};
    active.set(tab.id, request);
    // The first injection can only observe the page after this point.
    const deadline = performance.now() + receiptLifetimeMs;
    try {
      const results = await browser.scripting.executeScript({
        target: { tabId: tab.id, frameIds: [0] },
        world: "ISOLATED",
        func: readUsagePage,
        args: [tab.url],
      });
      const [frame] = results;
      const reading = frame?.result;
      if (active.get(tab.id) !== request || results.length !== 1 ||
          frame?.frameId !== 0 || typeof frame.documentId !== "string" || !frame.documentId ||
          reading?.documentUrl !== tab.url || typeof reading.accountScope !== "string" ||
          !reading.accountScope ||
          !validReceiptReadings(reading.capturedAtMs, reading.fiveHour, reading.weekly)) return;

      const { accountScope, capturedAtMs, fiveHour, weekly } = reading;
      const fingerprint = await accountFingerprint(accountScope);
      if (active.get(tab.id) !== request || performance.now() >= deadline) return;
      const confirmations = await browser.scripting.executeScript({
        target: { tabId: tab.id, documentIds: [frame.documentId] },
        world: "ISOLATED",
        func: readUsagePage,
        args: [tab.url, true],
      });
      const [confirmed] = confirmations;
      if (active.get(tab.id) !== request || confirmations.length !== 1 ||
          confirmed?.frameId !== 0 || confirmed.documentId !== frame.documentId ||
          confirmed.result?.documentUrl !== tab.url ||
          confirmed.result.accountScope !== accountScope) return;
      const currentTab = await browser.tabs.get(tab.id);
      if (active.get(tab.id) !== request || !currentTab.active || currentTab.url !== tab.url ||
          performance.now() >= deadline) return;

      active.delete(tab.id);
      await deliver({ accountScope, fingerprint, capturedAtMs, fiveHour, weekly }, deadline);
    } catch {
      // Navigation, denied injection or a retired handoff leaves data unavailable.
    } finally {
      if (active.get(tab.id) === request) active.delete(tab.id);
    }
  });
}

// Serialized by scripting.executeScript. Keep the collector self-contained.
export function readUsagePage(expectedUrl, confirmOnly = false) {
  if (window.top !== window || document.visibilityState !== "visible" ||
      location.href !== expectedUrl) return null;

  function visibleEvidence(element) {
    if (!element.checkVisibility({
      checkOpacity: true,
      checkVisibilityCSS: true,
      contentVisibilityAuto: true,
    })) return false;
    // Layout bounds survive clipping. Qualify the element and its ancestors.
    for (let ancestor = element; ancestor; ancestor = ancestor.parentElement) {
      const style = getComputedStyle(ancestor);
      const mask = style.maskImage ?? style.webkitMaskImage;
      if (style.clip !== "auto" || style.clipPath !== "none" ||
          (mask && mask !== "none")) return false;
    }
    return true;
  }

  function viewportScale(element) {
    let x = 1;
    let y = 1;
    for (let box = element; box; box = box.parentElement) {
      const { transform, scale, rotate, perspective, zoom } = getComputedStyle(box);
      // Only map clipping boxes whose edges stay aligned with the viewport axes.
      if ((scale && scale !== "none") || (rotate && rotate !== "none") ||
          (perspective && perspective !== "none") ||
          (zoom && zoom !== "normal" && Number(zoom) !== 1)) return null;
      if (!transform || transform === "none") continue;
      const { is2D, a, b, c, d } = new DOMMatrixReadOnly(transform);
      if (!is2D || b !== 0 || c !== 0 || !(a > 0) || !(d > 0)) return null;
      x *= a;
      y *= d;
    }
    return Number.isFinite(x) && Number.isFinite(y) && x > 0 && y > 0 ? [x, y] : null;
  }

  function hasVisibleRect(rects, ancestor, { requireComplete = false, allowScroll = true } = {}) {
    function clipAxis(start, end, edge, size, overflow, offset, scrollSize, reversed) {
      if (overflow === "visible") return [start, end];
      if (allowScroll && (overflow === "auto" || overflow === "scroll")) {
        const distance = Math.max(0, scrollSize - size);
        const first = reversed ? -distance : 0;
        const last = reversed ? 0 : distance;
        // Move the interval through positions reachable by ordinary scrolling.
        start += offset - last;
        end += offset - first;
      }
      return [Math.max(start, edge), Math.min(end, edge + size)];
    }

    function visibleRect(rect) {
      let { left, right, top, bottom } = rect;
      const width = right - left;
      const height = bottom - top;
      for (let box = ancestor; box && left < right && top < bottom; box = box.parentElement) {
        const style = getComputedStyle(box);
        if ((style.overflowX === "visible" && style.overflowY === "visible") ||
            style.display === "inline" || style.display === "contents") continue;
        const root = box === document.scrollingElement;
        const scale = root ? [1, 1] : viewportScale(box);
        if (!scale) return false;
        const [scaleX, scaleY] = scale;
        const bounds = root ? { left: 0, top: 0 } : box.getBoundingClientRect();
        const x = bounds.left + box.clientLeft * scaleX;
        const y = bounds.top + box.clientTop * scaleY;
        [left, right] = clipAxis(left, right, x, box.clientWidth * scaleX, style.overflowX,
          box.scrollLeft * scaleX, box.scrollWidth * scaleX, style.direction === "rtl");
        [top, bottom] = clipAxis(top, bottom, y, box.clientHeight * scaleY, style.overflowY,
          box.scrollTop * scaleY, box.scrollHeight * scaleY, style.flexDirection === "column-reverse");
        // Each scrollport must be able to show the full text at one position.
        if (requireComplete && (right - left < width || bottom - top < height)) return false;
      }
      return left < right && top < bottom;
    }

    const laidOut = [...rects].filter(({ left, right, top, bottom }) => left < right && top < bottom);
    return requireComplete ? laidOut.length > 0 && laidOut.every(visibleRect) : laidOut.some(visibleRect);
  }

  function* textNodes(element) {
    const walker = document.createTreeWalker(element, NodeFilter.SHOW_TEXT);
    for (let node = walker.nextNode(); node; node = walker.nextNode()) yield node;
  }

  function visibleText(node, range, options) {
    if (!visibleEvidence(node.parentElement)) return false;
    range.selectNodeContents(node);
    const rects = options?.requireComplete ? [range.getBoundingClientRect()] : range.getClientRects();
    return hasVisibleRect(rects, node.parentElement, options);
  }

  function visibleControl(element) {
    return visibleEvidence(element) &&
      hasVisibleRect(element.getClientRects(), element.parentElement);
  }

  // Qualify these deliberately narrow English UI markers on Android before use.
  const accounts = [...document.querySelectorAll('button[aria-label^="Google Account:"], a[aria-label^="Google Account:"]')]
    .filter(visibleControl)
    .map((element) => /\(([^\s()]+@[^\s()]+)\)\s*$/.exec(element.ariaLabel)?.[1]);
  if (accounts.length !== 1 || !accounts[0]) return null;
  const documentUrl = location.href;
  const [accountScope] = accounts;
  if (confirmOnly) return { documentUrl, accountScope };

  const capturedAtMs = Date.now();
  const range = document.createRange();
  function visibleLabel(element, options) {
    if (!visibleEvidence(element)) return null;
    for (const node of textNodes(element)) {
      if (node.data.trim() && !visibleText(node, range, options)) return null;
    }
    return element.innerText.trim();
  }
  const headings = [...document.querySelectorAll("h1, h2, h3, [role=heading]")]
    .map((element) => ({ element, label: visibleLabel(element) }));
  if (!headings.some(({ label }) => label === "Usage Limits")) return null;

  function verifiedReset(section) {
    const times = [...section.querySelectorAll("time[datetime]")].filter(visibleControl);
    if (times.length !== 1) return null;
    const time = times[0];
    // The full timestamp and its reset label must be visible, including the offset.
    const evidence = { requireComplete: true, allowScroll: false };
    const text = visibleLabel(time, evidence);
    if (!text || visibleLabel(time.parentElement, evidence) !== `Resets at ${text}` ||
        text !== time.dateTime) return null;
    const timestamp = /^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(\.\d{3})?(Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)$/.exec(text);
    if (!timestamp || timestamp[3] === "-00:00") return null;
    const local = `${timestamp[1]}${timestamp[2] ?? ".000"}Z`;
    const wallTime = Date.parse(local);
    const epoch = Date.parse(text);
    if (!(epoch > capturedAtMs) || !Number.isFinite(wallTime) ||
        new Date(wallTime).toISOString() !== local) return null;
    return epoch;
  }

  function windowReading(labels) {
    const matches = headings.filter(({ label }) => labels.includes(label));
    if (matches.length !== 1) return null;
    const section = matches[0].element.closest("section, [role=region]");
    if (!section || !visibleEvidence(section)) return null;

    let usedPercent = null;
    for (const node of textNodes(section)) {
      const reading = /^(\S+)% used$/.exec(node.data.trim());
      if (!reading || !visibleText(node, range, { requireComplete: true })) continue;
      if (usedPercent !== null) return null;
      usedPercent = reading[1];
    }
    return { section, reading: [usedPercent, verifiedReset(section)] };
  }

  const fiveHour = windowReading(["5-hour limit", "Five-hour limit"]);
  const weekly = windowReading(["Weekly limit"]);
  if (!fiveHour || !weekly || fiveHour.section.contains(weekly.section) ||
      weekly.section.contains(fiveHour.section)) return null;
  if (fiveHour.reading[0] === null && weekly.reading[0] === null) return null;
  return { documentUrl, accountScope, capturedAtMs, fiveHour: fiveHour.reading, weekly: weekly.reading };
}
