import { bindGeminiAppsCapture } from "./capture.mjs";
import { bindLocalHandoff } from "./handoff.mjs";

bindGeminiAppsCapture(chrome, bindLocalHandoff(chrome));
