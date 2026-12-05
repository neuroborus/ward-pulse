import { receiptLifetimeMs, serializeReceipt } from "./receipt.mjs";

const extension = globalThis.browser ?? globalThis.chrome;
const report = document.querySelector("#report");
const form = document.querySelector("#export");
const code = document.querySelector("#code");
const delivery = document.querySelector("#delivery");
const receipt = document.querySelector("#receipt");
const copy = document.querySelector("#copy");
const status = document.querySelector("#status");

function describeWindow(label, [percent, resetAtMs]) {
  const usage = percent === null ? "Unavailable" : `${percent}% used`;
  const reset = resetAtMs === null ? "" : ` (resets at ${new Date(resetAtMs).toISOString()})`;
  return `${label}: ${usage}${reset}`;
}

function showPreview(preview, requestedAt) {
  const expiresAt = preview.capturedAtMs + receiptLifetimeMs;
  // The background computes the remaining time after this request starts.
  const deadline = requestedAt + preview.remainingMs;
  const lifetime = Math.min(deadline - performance.now(), expiresAt - Date.now());
  if (lifetime <= 0) return;

  function clearReceipt() {
    delivery.hidden = true;
    receipt.value = "";
    status.textContent = "";
  }

  function expire() {
    preview = null;
    clearTimeout(timer);
    clearReceipt();
    form.hidden = true;
    code.value = "";
    report.textContent = "Reading expired";
  }

  function current() {
    if (!preview) return false;
    if (Date.now() < expiresAt && performance.now() < deadline) return true;
    expire();
    return false;
  }

  const timer = setTimeout(expire, Math.ceil(lifetime));
  window.addEventListener("pagehide", expire, { once: true });
  document.addEventListener("visibilitychange", current);
  report.textContent = [
    `Account: ${preview.accountScope}`,
    `Fingerprint: ${preview.fingerprint}`,
    `Captured: ${new Date(preview.capturedAtMs).toISOString()}`,
    describeWindow("Five-hour", preview.fiveHour),
    describeWindow("Weekly", preview.weekly),
  ].join("\n");
  form.hidden = false;
  code.addEventListener("input", clearReceipt);
  form.addEventListener("submit", (event) => {
    event.preventDefault();
    if (!current()) return;
    clearReceipt();
    try {
      const { fingerprint, capturedAtMs, fiveHour, weekly } = preview;
      receipt.value = serializeReceipt(code.value, fingerprint, capturedAtMs, fiveHour, weekly);
      delivery.hidden = false;
    } catch {
      status.textContent = "Enter the 12-character action code shown in WardPulse.";
    }
  });
  copy.addEventListener("click", async () => {
    if (!current() || !receipt.value) return;
    try {
      await navigator.clipboard.writeText(receipt.value);
      if (current()) status.textContent = "Receipt copied.";
    } catch {
      if (!current()) return;
      receipt.focus();
      receipt.select();
      status.textContent = "Copy the selected receipt.";
    }
  });
}

const ticket = location.hash.slice(1);
try {
  if (ticket) {
    const requestedAt = performance.now();
    const preview = await extension.runtime.sendMessage({ takeGeminiAppsObservation: ticket });
    if (preview) showPreview(preview, requestedAt);
  }
} catch {
  // A retired ticket or worker leaves the result unavailable.
} finally {
  history.replaceState(null, "", location.pathname);
}
