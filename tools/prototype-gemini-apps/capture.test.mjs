import assert from "node:assert/strict";
import test from "node:test";

import { bindGeminiAppsCapture, readUsagePage } from "./capture.mjs";
import { bindLocalHandoff } from "./handoff.mjs";

test("the browser action accepts only an isolated reading from the same top-level document", async () => {
  const tab = { active: true, id: 7, url: "https://gemini.google.com/usage?hl=en" };
  const injections = [];
  const completed = [];
  const result = {
    documentUrl: tab.url,
    accountScope: "local-test@example.invalid",
    observedAtMicros: 1796284800000000,
    fiveHour: { usedPercent: 0, verifiedResetAtMicros: null },
    weekly: { usedPercent: 53.25, verifiedResetAtMicros: null },
    pageText: "Unrelated page text",
  };
  let click;
  let updated;
  let frameId = 4;
  let confirmationId = "document-before";
  let navigate = false;
  bindGeminiAppsCapture({
    action: { onClicked: { addListener: (listener) => { click = listener; } } },
    tabs: {
      onUpdated: { addListener: (listener) => { updated = listener; } },
      onRemoved: { addListener: () => {} },
    },
    scripting: {
      executeScript: async (options) => {
        injections.push(options);
        if (options.target.documentIds) {
          if (navigate) updated(tab.id, { status: "loading" });
          return [{ frameId: 0, result: tab.url, documentId: confirmationId }];
        }
        return [{ frameId, result, documentId: "document-before" }];
      },
    },
  }, async (observation) => completed.push(observation));

  await click({ ...tab, url: "https://gemini.google.com/app" });
  assert.equal(injections.length, 0);
  await click(tab);
  assert.equal(completed.length, 0);
  frameId = 0;
  confirmationId = "document-after";
  await click(tab);
  assert.equal(completed.length, 0);
  confirmationId = "document-before";
  navigate = true;
  await click(tab);
  assert.equal(completed.length, 0);
  navigate = false;
  await click(tab);
  assert.deepEqual(injections.at(-2), {
    target: { tabId: 7, frameIds: [0] },
    world: "ISOLATED",
    func: readUsagePage,
  });
  assert.deepEqual(injections.at(-1).target, { tabId: 7, documentIds: ["document-before"] });
  assert.equal(injections.at(-1).world, "ISOLATED");
  assert.deepEqual(completed, [{
    connection: "google.gemini-apps.plan",
    accountScope: result.accountScope,
    observedAtMicros: result.observedAtMicros,
    fiveHour: result.fiveHour,
    weekly: result.weekly,
  }]);
});

test("only the extension result document can take the observation, once", async () => {
  let receive;
  let resultUrl;
  const report = { weekly: { usedPercent: 0 } };
  const deliver = bindLocalHandoff({
    runtime: {
      id: "prototype",
      getURL: (file) => `chrome-extension://prototype/${file}`,
      onMessage: { addListener: (listener) => { receive = listener; } },
    },
    tabs: { create: async ({ url }) => { resultUrl = url; } },
  });
  await deliver(report);
  const message = { takeGeminiAppsObservation: new URL(resultUrl).hash.slice(1) };
  const sender = { id: "prototype", url: resultUrl, frameId: 0 };
  const received = [];
  const reply = (value) => received.push(value);
  receive(message, { ...sender, url: "https://gemini.google.com/usage" }, reply);
  assert.deepEqual(received, []);
  receive(message, sender, reply);
  receive(message, sender, reply);
  assert.deepEqual(received, [report]);
});

test("visible windows preserve zero and omit hidden readings and ambiguous resets", (context) => {
  const account = (ariaLabel) => ({ ariaLabel, checkVisibility: () => true });
  const accounts = [account("Google Account: Local Test (local-test@example.invalid)")];
  const heading = (innerText, section) => ({
    innerText,
    checkVisibility: () => true,
    closest: () => section,
  });
  const section = (percent, timeText, dateTime) => {
    const windowSection = {
      readings: [{
        data: `${percent}% used`,
        parentElement: { checkVisibility: () => true },
      }],
      checkVisibility: () => true,
      contains(other) { return this === other; },
    };
    const resetLabel = {
      innerText: `Resets at ${timeText}`,
      parentElement: windowSection,
      checkVisibility: () => true,
    };
    const resetTime = {
      innerText: timeText,
      dateTime,
      parentElement: resetLabel,
      checkVisibility: () => true,
    };
    resetLabel.readings = [
      { data: "Resets at", parentElement: resetLabel },
      { data: timeText, parentElement: resetTime },
    ];
    windowSection.querySelectorAll = () => [resetTime];
    return windowSection;
  };
  const weeklyReset = "2026-12-07T08:00:00Z";
  const fiveHour = section(0, "12:00", "");
  const weekly = section(53.25, weeklyReset, weeklyReset);
  const headings = [
    heading("Usage Limits"),
    heading("5-hour limit", fiveHour),
    heading("Weekly limit", weekly),
  ];

  for (const windowSection of [fiveHour, weekly]) {
    windowSection.readings[0].parentElement.parentElement = windowSection;
  }
  const styles = new Map();
  const globals = {
    window: {},
    getComputedStyle: (element) => ({
      clip: "auto",
      clipPath: "none",
      maskImage: "none",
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
      createRange: () => ({ selectNodeContents() {}, getClientRects: () => [{ width: 20, height: 10 }] }),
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

  const observation = readUsagePage();
  assert.equal(observation.accountScope, "local-test@example.invalid");
  assert.deepEqual(observation.fiveHour, { usedPercent: 0, verifiedResetAtMicros: null });
  assert.deepEqual(observation.weekly, {
    usedPercent: 53.25,
    verifiedResetAtMicros: Date.parse(weeklyReset) * 1000,
  });
  const clipped = { clipPath: "inset(50%)" };
  styles.set(accounts[0], clipped);
  const clippedAccount = readUsagePage();
  styles.delete(accounts[0]);

  const [resetTime] = weekly.querySelectorAll();
  const resetLabel = resetTime.parentElement;
  styles.set(resetTime, clipped);
  const clippedReset = readUsagePage();
  styles.delete(resetTime);

  styles.set(resetLabel, { maskImage: "linear-gradient(transparent, transparent)" });
  const maskedReset = readUsagePage();
  styles.delete(resetLabel);

  const resetText = resetLabel.readings[1];
  resetText.parentElement = { parentElement: resetTime, checkVisibility: () => true };
  styles.set(resetText.parentElement, clipped);
  const clippedResetText = readUsagePage();
  styles.delete(resetText.parentElement);

  assert.deepEqual(
    [clippedAccount, clippedReset.weekly, maskedReset.weekly, clippedResetText.weekly],
    [null, ...Array(3).fill({ usedPercent: 53.25, verifiedResetAtMicros: null })],
  );

  weekly.readings[0].parentElement.checkVisibility = ({ checkOpacity }) => !checkOpacity;
  const unavailable = readUsagePage();
  assert.equal(unavailable.weekly.usedPercent, null);
  assert.equal(unavailable.fiveHour.usedPercent, 0);
  const readingElement = weekly.readings[0].parentElement;
  readingElement.checkVisibility = () => true;
  for (const [element, style] of [
    [readingElement, { clipPath: "inset(50%)" }],
    [weekly, { clipPath: "inset(50%)" }],
    [readingElement, { clip: "rect(0px, 0px, 0px, 0px)" }],
    [weekly, { maskImage: "linear-gradient(transparent, transparent)" }],
  ]) {
    styles.set(element, style);
    const clipped = readUsagePage();
    assert.equal(clipped.weekly.usedPercent, null);
    assert.equal(clipped.fiveHour.usedPercent, 0);
    styles.delete(element);
  }
  accounts.push(account("Google Account: Other (other@example.invalid)"));
  assert.equal(readUsagePage(), null);
});
