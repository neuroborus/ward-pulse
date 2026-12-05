const prefix = "WPG1:";
const maxBytes = 1_024;
const codePattern = /^[0-9A-HJKMNP-TV-Z]{12}$/;
const fingerprintPattern = /^[0-9a-f]{64}$/;
// Keep the decimal text intact, including fractions that would round in binary.
const percentPattern = /^(?:(?:0|[1-9]\d?)(?:\.\d{1,13})?|100(?:\.0{1,13})?)$/;
const encoder = new TextEncoder();

export const receiptLifetimeMs = 120_000;

export async function accountFingerprint(accountScope) {
  const digest = await crypto.subtle.digest(
    "SHA-256",
    encoder.encode(`google.gemini-apps.plan\n${accountScope}`),
  );
  return Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, "0")).join("");
}

function validEpochMs(value) {
  return Number.isSafeInteger(value) && value > 0 && Number.isSafeInteger(value * 1_000);
}

export function validReceiptReadings(capturedAtMs, fiveHour, weekly) {
  function validWindow(reading) {
    if (!Array.isArray(reading) || reading.length !== 2) return false;
    const [percent, resetAtMs] = reading;
    return (percent === null || (typeof percent === "string" && percentPattern.test(percent))) &&
      (resetAtMs === null || (validEpochMs(resetAtMs) && resetAtMs > capturedAtMs));
  }

  return validEpochMs(capturedAtMs) && validWindow(fiveHour) && validWindow(weekly) &&
    (fiveHour[0] !== null || weekly[0] !== null);
}

export function serializeReceipt(code, fingerprint, capturedAtMs, fiveHour, weekly) {
  if (typeof code !== "string" || !codePattern.test(code) ||
      typeof fingerprint !== "string" || !fingerprintPattern.test(fingerprint) ||
      !validReceiptReadings(capturedAtMs, fiveHour, weekly)) {
    throw new TypeError("Invalid Gemini Apps receipt");
  }
  const receipt = prefix + JSON.stringify([
    code, fingerprint, capturedAtMs,
    [fiveHour[0], fiveHour[1]], [weekly[0], weekly[1]],
  ]);
  if (encoder.encode(receipt).length > maxBytes) throw new RangeError("Receipt exceeds byte limit");
  return receipt;
}

export function parseReceipt(receipt) {
  if (typeof receipt !== "string" || !receipt.startsWith(prefix) ||
      receipt.length > maxBytes || encoder.encode(receipt).length > maxBytes) {
    throw new TypeError("Invalid Gemini Apps receipt");
  }
  const fields = JSON.parse(receipt.slice(prefix.length));
  if (!Array.isArray(fields) || fields.length !== 5 || serializeReceipt(...fields) !== receipt) {
    throw new TypeError("Noncanonical Gemini Apps receipt");
  }
  return fields;
}
