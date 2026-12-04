import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFile } from "node:fs/promises";
import test from "node:test";

import { bindGeminiAppsCapture, readUsagePage } from "./capture.mjs";
import { bindLocalHandoff } from "./handoff.mjs";
import { accountFingerprint, parseReceipt, receiptLifetimeMs, serializeReceipt } from "./receipt.mjs";
import { usagePageUrl as fixtureUrl } from "./test/firefox/usage-target.mjs";

const accountScope = "local-test@example.invalid";
const capturedAtMs = Date.parse("2026-12-03T08:00:00Z");
const resetAtMs = Date.parse("2026-12-07T08:00:00Z");
const code = "0123456789AB";

test("the browser action accepts only an isolated reading from the same top-level document", async (context) => {
  let elapsed = 0;
  let now = capturedAtMs + 500;
  context.mock.method(performance, "now", () => elapsed);
  context.mock.method(Date, "now", () => now);
  const tab = { active: true, id: 7, url: "https://gemini.google.com/usage?hl=en" };
  const injections = [];
  const completed = [];
  const result = {
    documentUrl: tab.url,
    accountScope,
    capturedAtMs,
    fiveHour: ["0", null],
    weekly: [null, resetAtMs],
    pageText: "Unrelated page text",
  };
  let click;
  let updated;
  let replaced;
  let scenario = {};
  bindGeminiAppsCapture({
    action: { onClicked: { addListener: (listener) => { click = listener; } } },
    tabs: {
      onUpdated: { addListener: (listener) => { updated = listener; } },
      onRemoved: { addListener: () => {} },
      onReplaced: { addListener: (listener) => { replaced = listener; } },
      get: async (tabId) => {
        scenario.lookups?.push(tabId);
        scenario.duringGet?.();
        return { ...tab, ...scenario.currentTab };
      },
    },
    scripting: {
      executeScript: async (options) => {
        injections.push(options);
        if (options.target.documentIds) {
          scenario.duringConfirmation?.();
          return [{
            frameId: 0,
            result: { documentUrl: tab.url, accountScope },
            documentId: "document-before",
            ...scenario.confirmation,
          }];
        }
        return [{ frameId: 0, result, documentId: "document-before", ...scenario.capture }];
      },
    },
  }, async (observation, deadline) => completed.push({ observation, deadline }));

  await click({ ...tab, url: "https://gemini.google.com/app" });
  await click({ ...tab, url: fixtureUrl });
  await click({ ...tab, active: false });
  assert.equal(injections.length, 0);
  for (const [description, rejection] of [
    ["subframe", { capture: { frameId: 4 } }],
    ["missing document ID on capture", { capture: { documentId: undefined }, maxInjections: 1 }],
    ["missing document ID on confirmation", { confirmation: { documentId: undefined } }],
    ["document ID changed", { confirmation: { documentId: "document-after" } }],
    ["document changed URL", { confirmation: { result: { documentUrl: fixtureUrl, accountScope } } }],
    ["document became hidden", { confirmation: { result: null } }],
    ["account changed", {
      confirmation: { result: { documentUrl: tab.url, accountScope: "other@example.invalid" } },
    }],
    ["navigation during confirmation", {
      duringConfirmation: () => updated(tab.id, { status: "loading" }),
    }],
    ["tab replacement during final lookup", { duringGet: () => replaced(8, tab.id) }],
    ["inactive tab at final lookup", { currentTab: { active: false } }],
    ["changed tab URL at final lookup", { currentTab: { url: fixtureUrl } }],
    ["two unknown windows", { capture: { result: { ...result, fiveHour: [null, null] } } }],
    ["confirmation outlasted the receipt despite wall-clock rollback", {
      duringConfirmation: () => {
        elapsed += receiptLifetimeMs + 1;
        now -= 250;
      },
    }],
  ]) {
    scenario = rejection;
    const before = injections.length;
    await click(tab);
    assert.equal(completed.length, 0, description);
    if (scenario.maxInjections !== undefined) {
      assert.equal(injections.length - before, scenario.maxInjections, description);
    }
  }
  scenario = { lookups: [] };
  await click(tab);
  assert.deepEqual(injections.at(-2), {
    target: { tabId: 7, frameIds: [0] },
    world: "ISOLATED",
    func: readUsagePage,
    args: [tab.url],
  });
  assert.deepEqual(injections.at(-1), {
    target: { tabId: 7, documentIds: ["document-before"] },
    world: "ISOLATED",
    func: readUsagePage,
    args: [tab.url, true],
  });
  assert.deepEqual(scenario.lookups, [tab.id]);
  assert.deepEqual(completed, [{
    deadline: elapsed + receiptLifetimeMs,
    observation: {
      accountScope,
      fingerprint: await accountFingerprint(accountScope),
      capturedAtMs,
      fiveHour: result.fiveHour,
      weekly: result.weekly,
    },
  }]);
});

test("only the private result document can take a preview, once and before expiry", async (context) => {
  let now = capturedAtMs + 500;
  let elapsed = 500;
  context.mock.method(performance, "now", () => elapsed);
  context.mock.method(Date, "now", () => now);
  context.mock.timers.enable({ apis: ["setTimeout"] });
  let receive;
  const opened = [];
  const report = {
    accountScope,
    fingerprint: await accountFingerprint(accountScope),
    capturedAtMs,
    fiveHour: ["0", null],
    weekly: [null, resetAtMs],
  };
  const deliver = bindLocalHandoff({
    runtime: {
      id: "prototype",
      getURL: (file) => `moz-extension://prototype/${file}`,
      onMessage: { addListener: (listener) => { receive = listener; } },
    },
    tabs: { create: async ({ url }) => { opened.push(url); } },
  });
  const received = [];
  const reply = (value) => received.push(value);
  function take(resultUrl, senderOverrides = {}) {
    const message = { takeGeminiAppsObservation: new URL(resultUrl).hash.slice(1) };
    const sender = { id: "prototype", url: resultUrl, frameId: 0, ...senderOverrides };
    receive(message, sender, reply);
  }

  await deliver(report, receiptLifetimeMs);
  const [resultUrl] = opened;
  take(resultUrl, { url: "https://gemini.google.com/usage" });
  take(resultUrl, { frameId: 1 });
  take(resultUrl, { id: "other" });
  assert.deepEqual(received, []);
  take(resultUrl);
  take(resultUrl);
  assert.equal(received.length, 1);
  const { remainingMs, ...preview } = received[0];
  assert.ok(remainingMs > 0 && remainingMs <= receiptLifetimeMs - 500);
  assert.deepEqual(preview, report);

  await deliver(report, receiptLifetimeMs);
  elapsed = receiptLifetimeMs;
  now -= 250;
  take(opened[1]);
  assert.equal(received.length, 1);
  await deliver(report, receiptLifetimeMs);
  assert.equal(opened.length, 2);

  now = capturedAtMs + receiptLifetimeMs;
  await deliver(report, elapsed + receiptLifetimeMs);
  assert.equal(opened.length, 2);
});

test("canonical receipts preserve exact decimal text and match the tool-local fixture", async () => {
  const fingerprint = await accountFingerprint(accountScope);
  const expectedFingerprint = createHash("sha256")
    .update(`google.gemini-apps.plan\n${accountScope}`)
    .digest("hex");
  assert.equal(fingerprint, expectedFingerprint);
  const fields = [code, fingerprint, capturedAtMs, ["99.9999999999999", null], ["100", resetAtMs]];
  const receipt = serializeReceipt(...fields);
  const golden = await readFile(new URL("test/receipt-v1.txt", import.meta.url));
  assert.deepEqual(Buffer.from(receipt, "utf8"), golden);
  assert.deepEqual(parseReceipt(receipt), fields);
  const partial = [code, fingerprint, capturedAtMs, ["0.000", null], [null, resetAtMs]];
  assert.deepEqual(parseReceipt(serializeReceipt(...partial)), partial);

  for (const percent of [
    "100.0000000000001", "99.999999999999999", "100.0000000000000001",
    "0.00000000000000", "01", "1e1", "+1", "-0", "1.", "101", 100,
  ]) {
    assert.throws(() => serializeReceipt(code, fingerprint, capturedAtMs, [percent, null], [null, null]));
  }

  for (const invalidFields of [
    ["0123456789AI", ...fields.slice(1)],
    [code, fingerprint.toUpperCase(), ...fields.slice(2)],
    [code, fingerprint, 0, ...fields.slice(3)],
    [code, fingerprint, capturedAtMs + 0.1, ...fields.slice(3)],
    [code, fingerprint, Math.floor(Number.MAX_SAFE_INTEGER / 1000) + 1, ...fields.slice(3)],
    [...fields.slice(0, 3), ["1", capturedAtMs], fields[4]],
    [...fields.slice(0, 3), [null, null], [null, resetAtMs]],
    [...fields.slice(0, 3), ["1", null, 0], fields[4]],
    [...fields, null],
  ]) {
    assert.throws(() => parseReceipt(`WPG1:${JSON.stringify(invalidFields)}`));
  }
  for (const invalid of [
    receipt.replace("WPG1:", "WPG2:"),
    receipt.replace("[", "[ "),
    receipt.replace(code, `\\u0030${code.slice(1)}`),
    receipt.replace(String(capturedAtMs), `${capturedAtMs}.0`),
    `${receipt}\n`,
    "WPG1:" + "é".repeat(510),
    `${receipt},[]`,
  ]) {
    assert.throws(() => parseReceipt(invalid));
  }
});

test("visible windows preserve zero and omit hidden readings and ambiguous resets", (context) => {
  context.mock.method(Date, "now", () => capturedAtMs);
  const rects = () => [{ left: 0, right: 20, top: 10, bottom: 20 }];
  function element(innerText, parentElement) {
    const node = { innerText, parentElement, checkVisibility: () => true, getClientRects: rects };
    node.readings = [{ data: innerText, parentElement: node }];
    return node;
  }
  function account(ariaLabel) {
    return { ...element("Account"), ariaLabel };
  }
  function section(label, percent, timeText, dateTime) {
    const windowSection = element("");
    windowSection.contains = (other) => windowSection === other;
    const heading = element(label, windowSection);
    heading.closest = () => windowSection;
    const reading = element(`${percent}% used`, windowSection);
    const resetLabel = element(`Resets at ${timeText}`, windowSection);
    const time = element(timeText, resetLabel);
    time.dateTime = dateTime;
    resetLabel.readings = [
      { data: "Resets at", parentElement: resetLabel },
      ...time.readings,
    ];
    windowSection.readings = [...heading.readings, ...reading.readings, ...resetLabel.readings];
    windowSection.querySelectorAll = () => [time];
    return { windowSection, heading, reading, time, resetLabel };
  }

  const accounts = [account(`Google Account: Local Test (${accountScope})`)];
  const weeklyReset = "2026-12-07T09:00:00+01:00";
  const fiveHour = section("5-hour limit", "0", "12:00", "");
  const weekly = section("Weekly limit", "53.2500", weeklyReset, weeklyReset);
  const headings = [element("Usage Limits"), fiveHour.heading, weekly.heading];
  const styles = new Map();
  const globals = {
    window: {},
    DOMMatrixReadOnly: class {
      constructor(transform) {
        this.is2D = transform.startsWith("matrix(");
        [this.a, this.b, this.c, this.d] = transform.slice(7, -1).split(",").map(Number);
      }
    },
    getComputedStyle: (element) => ({
      clip: "auto",
      clipPath: "none",
      maskImage: "none",
      overflowX: "visible",
      overflowY: "visible",
      ...styles.get(element),
    }),
    location: new URL("https://gemini.google.com/usage"),
    NodeFilter: { SHOW_TEXT: 4 },
    document: {
      visibilityState: "visible",
      querySelectorAll: (selector) => selector.startsWith("button") ? accounts : headings,
      createTreeWalker: ({ readings }) => {
        const nodes = readings.values();
        return { nextNode: () => nodes.next().value };
      },
      createRange: () => {
        let selected;
        return {
          selectNodeContents(node) { selected = node; },
          getClientRects() { return selected.parentElement.getClientRects(); },
          getBoundingClientRect() { return selected.parentElement.getClientRects()[0]; },
        };
      },
    },
  };
  globals.window.top = globals.window;
  for (const [key, value] of Object.entries(globals)) {
    const original = Object.getOwnPropertyDescriptor(globalThis, key);
    Object.defineProperty(globalThis, key, { configurable: true, value });
    context.after(() => {
      if (original) Object.defineProperty(globalThis, key, original);
      else delete globalThis[key];
    });
  }

  const read = () => readUsagePage(globals.location.href);
  assert.deepEqual(read(), {
    documentUrl: globals.location.href,
    accountScope,
    capturedAtMs,
    fiveHour: ["0", null],
    weekly: ["53.2500", resetAtMs],
  });
  assert.deepEqual(readUsagePage(globals.location.href, true), {
    documentUrl: globals.location.href,
    accountScope,
  });
  assert.equal(readUsagePage(fixtureUrl), null);
  globals.document.visibilityState = "hidden";
  assert.equal(read(), null);
  assert.equal(readUsagePage(globals.location.href, true), null);
  globals.document.visibilityState = "visible";

  const clipped = { clipPath: "inset(50%)" };
  styles.set(accounts[0], clipped);
  assert.equal(read(), null);
  styles.delete(accounts[0]);

  const resetText = weekly.time.readings[0];
  const clippedText = element(weeklyReset, weekly.time);
  resetText.parentElement = clippedText;
  for (const [element, style] of [
    [clippedText, clipped],
    [weekly.time, clipped],
    [weekly.resetLabel, { maskImage: "linear-gradient(transparent, transparent)" }],
  ]) {
    styles.set(element, style);
    assert.deepEqual(read().weekly, ["53.2500", null]);
    styles.delete(element);
  }

  weekly.reading.checkVisibility = ({ checkOpacity }) => !checkOpacity;
  assert.deepEqual(read().weekly, [null, resetAtMs]);
  assert.deepEqual(read().fiveHour, ["0", null]);
  fiveHour.reading.checkVisibility = () => false;
  assert.equal(read(), null);
  fiveHour.reading.checkVisibility = () => true;
  weekly.reading.checkVisibility = () => true;
  for (const [element, style] of [
    [weekly.reading, clipped],
    [weekly.reading, { clip: "rect(0px, 0px, 0px, 0px)" }],
    [weekly.reading, { maskImage: "linear-gradient(transparent, transparent)" }],
  ]) {
    styles.set(element, style);
    const clippedReading = read();
    assert.deepEqual(clippedReading.weekly, [null, resetAtMs]);
    assert.deepEqual(clippedReading.fiveHour, ["0", null]);
    styles.delete(element);
  }
  styles.set(weekly.windowSection, clipped);
  assert.equal(read(), null);
  styles.delete(weekly.windowSection);

  const container = element("", weekly.windowSection);
  Object.assign(container, {
    clientTop: 0,
    clientHeight: 0,
    scrollTop: 0,
    scrollHeight: 30,
    getBoundingClientRect: () => ({ top: 0, left: 0 }),
  });
  const hiddenReading = element("44% used", container);
  const hiddenHeading = element("Weekly limit", container);
  const hiddenAccount = account("Google Account: Other (other@example.invalid)");
  hiddenAccount.parentElement = container;
  weekly.windowSection.readings.push(...hiddenReading.readings);
  headings.push(hiddenHeading);
  accounts.push(hiddenAccount);
  styles.set(container, { overflowY: "hidden" });
  assert.deepEqual(read().weekly, ["53.2500", resetAtMs]);
  headings.pop();
  accounts.pop();
  weekly.reading.parentElement = container;
  weekly.time.parentElement = container;
  assert.deepEqual(read().weekly, [null, null]);
  assert.deepEqual(read().fiveHour, ["0", null]);
  weekly.windowSection.readings.pop();
  weekly.time.parentElement = weekly.resetLabel;
  weekly.reading.getClientRects = () => [{ left: 0, right: 20, top: 20, bottom: 30 }];
  container.clientHeight = 10;
  assert.deepEqual(read().weekly, [null, resetAtMs]);
  styles.set(container, { overflowY: "auto" });
  assert.deepEqual(read().weekly, ["53.2500", resetAtMs]);

  container.clientHeight = 100;
  container.getBoundingClientRect = () => ({ top: 0, left: 0, bottom: 50, right: 100 });
  weekly.reading.getClientRects = () => [{ left: 0, right: 20, top: 60, bottom: 70 }];
  const scale = "matrix(0.5, 0, 0, 0.5, 0, 0)";
  styles.set(container, { overflowY: "hidden", transform: scale });
  assert.deepEqual(read().weekly, [null, resetAtMs]);
  styles.set(container, { overflowY: "hidden" });
  styles.set(weekly.windowSection, { transform: scale });
  assert.deepEqual(read().weekly, [null, resetAtMs]);
  styles.delete(weekly.windowSection);
  styles.set(container, { overflowY: "hidden", transform: scale });
  weekly.reading.getClientRects = rects;
  assert.deepEqual(read().weekly, ["53.2500", resetAtMs]);
  styles.set(container, { overflowY: "hidden", transform: "matrix(0, 1, -1, 0, 0, 0)" });
  assert.deepEqual(read().weekly, [null, resetAtMs]);

  Object.assign(container, { clientLeft: 0, clientWidth: 22, scrollLeft: 0, scrollWidth: 100 });
  weekly.reading.getClientRects = () => [{ left: 10, right: 100, top: 10, bottom: 20 }];
  for (const overflowX of ["hidden", "auto"]) {
    styles.set(container, { overflowX });
    const reading = read();
    assert.deepEqual(reading.weekly, [null, resetAtMs]);
    assert.deepEqual(reading.fiveHour, ["0", null]);
  }
  weekly.reading.parentElement = weekly.windowSection;

  // The range covers the timestamp and its offset, but only the timestamp fits.
  const timestampLeft = 10;
  const characterWidth = 8;
  const offsetStart = timestampLeft + weeklyReset.indexOf("+") * characterWidth;
  const timestampRight = timestampLeft + weeklyReset.length * characterWidth;
  Object.assign(weekly.resetLabel, {
    clientLeft: 0,
    clientWidth: offsetStart,
    getBoundingClientRect: () => ({ top: 0, left: 0 }),
  });
  weekly.time.getClientRects = () => [{
    left: timestampLeft, right: timestampRight, top: 10, bottom: 20,
  }];
  clippedText.getClientRects = weekly.time.getClientRects;
  styles.set(weekly.resetLabel, { overflowX: "hidden" });
  assert.deepEqual(read().weekly, ["53.2500", null]);
  weekly.resetLabel.clientWidth = timestampRight;
  assert.deepEqual(read().weekly, ["53.2500", resetAtMs]);

  weekly.heading.closest = () => fiveHour.windowSection;
  assert.equal(read(), null);
  weekly.heading.closest = () => weekly.windowSection;
  accounts.push(account("Google Account: Other (other@example.invalid)"));
  assert.equal(read(), null);
  assert.equal(readUsagePage(globals.location.href, true), null);
});
