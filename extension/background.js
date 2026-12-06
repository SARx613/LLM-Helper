// Service worker : relaie les évènements vers l'app (127.0.0.1) et lit les limites d'abonnement
// avec TA session déjà ouverte dans le navigateur. Rien ne sort de ta machine.
const APP = 'http://127.0.0.1:47821';

let lastPollAt = 0;
let lastRefreshNonce = 0;
let polling = false;
let activeTimer = null;

function fetchWithTimeout(url, opts = {}, ms = 10000) {
  const ctrl = new AbortController();
  const id = setTimeout(() => ctrl.abort(), ms);
  return fetch(url, { ...opts, signal: ctrl.signal }).finally(() => clearTimeout(id));
}

async function send(payload) {
  try {
    const res = await fetchWithTimeout(`${APP}/event`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(payload),
    }, 4000);
    if (res.ok) {
      const j = await res.json().catch(() => null);
      if (j && typeof j.refresh === 'number' && j.refresh > lastRefreshNonce) {
        lastRefreshNonce = j.refresh;
        pollAll(true);
      }
    }
  } catch (_) { /* app fermée */ }
}

async function checkAppPing() {
  try {
    const res = await fetchWithTimeout(`${APP}/ping`, {}, 3000);
    if (!res.ok) return;
    const j = await res.json().catch(() => null);
    if (j && typeof j.refresh === 'number' && j.refresh > lastRefreshNonce) {
      lastRefreshNonce = j.refresh;
      await pollAll(true);
    }
  } catch (_) { /* app fermée */ }
}

function windowLabel(seconds) {
  if (!seconds) return 'Limite';
  const h = seconds / 3600;
  if (h <= 24) return `Session ${Math.round(h)} h`;
  if (h <= 24 * 7) return h >= 24 * 7 ? 'Semaine' : `${Math.round(h / 24)} jours`;
  return 'Mois';
}

async function claudeLimits() {
  const orgsRes = await fetchWithTimeout('https://claude.ai/api/organizations', { credentials: 'include' });
  if (!orgsRes.ok) return;
  const orgs = await orgsRes.json();
  const org = orgs.find((o) => (o.capabilities || []).includes('chat')) || orgs[0];
  if (!org) return;
  const res = await fetchWithTimeout(`https://claude.ai/api/organizations/${org.uuid}/usage`, { credentials: 'include' });
  if (!res.ok) return;
  const j = await res.json();
  const windows = [];
  const add = (obj, label) => {
    if (obj && typeof obj.utilization === 'number') windows.push({ label, usedPercent: obj.utilization, resetsAt: obj.resets_at });
  };
  add(j.five_hour, 'Session 5 h');
  add(j.seven_day, 'Semaine');
  add(j.seven_day_opus, 'Opus · semaine');
  add(j.seven_day_sonnet, 'Sonnet · semaine');
  add(j.seven_day_cowork, 'Cowork · semaine');
  add(j.seven_day_oauth_apps, 'Apps · semaine');
  const caps = org.capabilities || [];
  const plan = caps.includes('claude_max') ? 'Max' : caps.includes('claude_pro') ? 'Pro' : '';
  if (windows.length) await send({ kind: 'limits', provider: 'claude', plan, windows });
}

async function openaiLimits() {
  const sRes = await fetchWithTimeout('https://chatgpt.com/api/auth/session', { credentials: 'include' });
  if (!sRes.ok) return;
  const session = await sRes.json();
  if (!session.accessToken) return;
  const res = await fetchWithTimeout('https://chatgpt.com/backend-api/wham/usage', {
    credentials: 'include',
    headers: { Authorization: `Bearer ${session.accessToken}` },
  });
  if (!res.ok) return;
  const j = await res.json();
  const rl = j.rate_limit || {};
  const windows = [];
  for (const w of [rl.primary_window, rl.secondary_window]) {
    if (!w || typeof w.used_percent !== 'number') continue;
    const resetsAt = w.reset_at ? w.reset_at * 1000 : Date.now() + (w.reset_after_seconds || 0) * 1000;
    windows.push({ label: windowLabel(w.limit_window_seconds), usedPercent: w.used_percent, resetsAt });
  }
  if (windows.length) await send({ kind: 'limits', provider: 'openai', plan: j.plan_type || '', windows });
}

async function pollAll(force = false) {
  const now = Date.now();
  if (polling) return;
  if (!force && now - lastPollAt < 20000) return;
  polling = true;
  lastPollAt = now;
  try {
    await send({ kind: 'ping' });
    await Promise.allSettled([claudeLimits(), openaiLimits()]);
  } finally {
    polling = false;
  }
}

function scheduleActivePoll(delayMs = 3000) {
  clearTimeout(activeTimer);
  activeTimer = setTimeout(() => pollAll(true), delayMs);
}

chrome.runtime.onMessage.addListener((msg) => {
  if (!msg) return;
  if (msg.kind === 'active') {
    pollAll(false);
    // Re-vérifie 30s plus tard tant que le service worker reste vivant
    scheduleActivePoll(30000);
    return;
  }
  send(msg);
  if (msg.kind === 'usage') {
    scheduleActivePoll(3000); // met à jour les limites juste après un message
  }
});

// Rafraîchissement dès qu'on active ou recharge un onglet IA (throttlé à 20s)
if (chrome.tabs && chrome.tabs.onActivated) {
  chrome.tabs.onActivated.addListener(() => { checkAppPing(); });
}

chrome.alarms.create('poll', { periodInMinutes: 1 });
chrome.alarms.onAlarm.addListener((a) => { if (a.name === 'poll') pollAll(true); });
chrome.runtime.onInstalled.addListener(() => pollAll(true));
chrome.runtime.onStartup.addListener(() => pollAll(true));
pollAll(true);
