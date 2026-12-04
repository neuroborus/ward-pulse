import { copyFile, mkdir } from "node:fs/promises";
import { join } from "node:path";
import { parseArgs } from "node:util";

const { values: { variant, "out-dir": outDir } } = parseArgs({
  options: {
    variant: { type: "string" },
    "out-dir": { type: "string" },
  },
});
if ((variant !== "normal" && variant !== "fixture") || !outDir) {
  throw new Error("Usage: build-firefox.mjs --variant normal|fixture --out-dir <fresh directory>");
}

const shared = [
  "background.firefox.mjs",
  "capture.mjs",
  "handoff.mjs",
  "receipt.mjs",
  "result.html",
  "result.mjs",
];
const fixture = variant === "fixture";
const sources = [
  ...shared.map((file) => [file, file]),
  [fixture ? "test/firefox/manifest.json" : "manifest.firefox.json", "manifest.json"],
  [fixture ? "test/firefox/usage-target.mjs" : "usage-target.mjs", "usage-target.mjs"],
];

await mkdir(outDir);
for (const [source, destination] of sources) {
  await copyFile(new URL(source, import.meta.url), join(outDir, destination));
}
