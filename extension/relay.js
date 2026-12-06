// Pont entre la page (MAIN world) et le service worker de l'extension.
window.addEventListener('message', (e) => {
  if (e.source !== window || !e.data || !e.data.__llmHelper) return;
  try { chrome.runtime.sendMessage(e.data.payload); } catch (_) { /* extension rechargée */ }
});
