const ticket = location.hash.slice(1);
try {
  const report = await chrome.runtime.sendMessage({ takeGeminiAppsObservation: ticket });
  if (report) document.querySelector("#report").textContent = JSON.stringify(report, null, 2);
} catch {
  // A retired ticket or worker leaves the result unavailable.
} finally {
  history.replaceState(null, "", location.pathname);
}
