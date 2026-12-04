import { bindGeminiAppsCapture } from "./capture.mjs";
import { bindLocalHandoff } from "./handoff.mjs";

bindGeminiAppsCapture(browser, bindLocalHandoff(browser));
