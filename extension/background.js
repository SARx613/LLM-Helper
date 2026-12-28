// Service worker : relaie les évènements vers l'app (127.0.0.1), lit les limites d'abonnement
// et synchronise les sessions Claude Code Web & ChatGPT Codex Web avec TA session navigateur.
// Rien ne sort de ta machine.
const APP = 'http://127.0.0.1:47821';
const EXT_VERSION = (chrome.runtime && chrome.runtime.getManifest) ? chrome.runtime.getManifest().version : '1.2.0';

let lastPollAt = 0;
let lastSyncAt = 0;
let lastRefreshNonce = 0;
let polling = false;
let activeTimer = null;

// Cache mémoire des sessions déjà synchronisées (id -> updated_at) pour éviter de re-télécharger inutilement
const syncedSessions = new Map();

function fetchWithTimeout(url, opts = {}, ms = 12000) {
  const ctrl = new AbortController();
  const id = setTimeout(() => ctrl.abort(), ms);
  return fetch(url, { ...opts, signal: ctrl.signal }).finally(() => clearTimeout(id));
}

async function send(payload) {
  try {
    const res = await fetchWithTimeout(`${APP}/event`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ ...payload, extVersion: EXT_VERSION }),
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

function parseTimestampMs(val) {
  if (typeof val === 'number') return val > 1e12 ? val : val * 1000;
  if (typeof val === 'string') {
    const t = Date.parse(val);
    if (!Number.isNaN(t)) return t;
  }
  return Date.now();
}

function extractUsageFromEvent(ev) {
  if (!ev || typeof ev !== 'object') return null;
  // Exclut les résumés cumulatifs de fin de tour / session (qui comptent tous les tours précédents en une fois !)
  if (ev.type === 'result' || ev.type === 'session.status_idle' || ev.modelUsage || ev.total_cost_usd !== undefined || ev.num_turns !== undefined) {
    return null;
  }
  const msg = ev && typeof ev.message === 'object' ? ev.message : ev;
  if (msg && (msg.type === 'result' || msg.modelUsage || msg.total_cost_usd !== undefined)) return null;
  const u = (msg && msg.usage) || (ev && ev.usage);
  if (!u || typeof u !== 'object') return null;
  const input = Number(u.input_tokens || 0);
  const output = Number(u.output_tokens || 0);
  const cacheRead = Number(u.cache_read_input_tokens || 0);
  const cwTotal = Number(u.cache_creation_input_tokens || 0);
  const cw1h = Number((u.cache_creation && u.cache_creation.ephemeral_1h_input_tokens) || 0);
  const cacheWrite = Math.max(cwTotal - cw1h, 0);
  if (input + output + cacheRead + cacheWrite + cw1h <= 0) return null;
  // Garde-fou supplémentaire contre un éventuel agrégat déguisé
  if (cacheRead > 1_500_000 || output > 200_000) return null;
  return {
    model: (msg && msg.model) || (ev && ev.model) || '',
    tokens: { input, output, cacheRead, cacheWrite, cacheWrite1h: cw1h },
  };
}

function sumTextLen(obj) {
  let n = 0;
  const walk = (v) => {
    if (typeof v === 'string') n += v.length;
    else if (Array.isArray(v)) v.forEach(walk);
    else if (v && typeof v === 'object') {
      for (const k of ['text', 'thinking', 'content', 'prompt', 'diff', 'output', 'parts']) {
        if (v[k] !== undefined) walk(v[k]);
      }
    }
  };
  walk(obj);
  return n;
}

// Synchronise les sessions Claude Code Web (passées, archivées et en cours, jusqu'à 30 jours)
async function syncClaudeCodeSessions(org) {
  const headerSets = [
    { 'anthropic-version': '2023-06-01', 'anthropic-beta': 'ccr-byoc-2025-07-29', 'x-organization-uuid': org.uuid },
    { 'anthropic-version': '2023-06-01', 'anthropic-beta': 'managed-agents-2026-04-01', 'x-organization-uuid': org.uuid },
    { 'x-organization-uuid': org.uuid },
  ];
  const listBases = [
    'https://claude.ai/v1/sessions',
    `https://claude.ai/api/organizations/${org.uuid}/code/sessions`,
    `https://claude.ai/api/organizations/${org.uuid}/sessions`,
  ];

  let workingBase = null;
  let workingHeaders = null;
  const sessionMap = new Map();

  outer: for (const base of listBases) {
    for (const headers of headerSets) {
      try {
        const r = await fetchWithTimeout(`${base}?limit=50`, { credentials: 'include', headers }, 8000);
        if (!r.ok) continue;
        const j = await r.json();
        const arr = Array.isArray(j) ? j : (j.data || j.sessions || j.items);
        if (Array.isArray(arr)) {
          workingBase = base;
          workingHeaders = headers;
          for (const s of arr) { const id = s.id || s.uuid || s.session_id; if (id) sessionMap.set(id, s); }
          // Récupère aussi la page suivante + les sessions archivées (ex. sessions terminées hier)
          if (j.has_more && j.last_id) {
            try {
              const r2 = await fetchWithTimeout(`${base}?limit=50&after_id=${encodeURIComponent(j.last_id)}`, { credentials: 'include', headers }, 8000);
              if (r2.ok) {
                const j2 = await r2.json();
                for (const s of (j2.data || j2.sessions || j2.items || [])) {
                  const id = s.id || s.uuid || s.session_id; if (id) sessionMap.set(id, s);
                }
              }
            } catch (_) {}
          }
          for (const qs of ['include_archived=true', 'archived=true', 'status=archived']) {
            try {
              const ra = await fetchWithTimeout(`${base}?limit=50&${qs}`, { credentials: 'include', headers }, 8000);
              if (ra.ok) {
                const ja = await ra.json();
                for (const s of (ja.data || ja.sessions || ja.items || [])) {
                  const id = s.id || s.uuid || s.session_id; if (id) sessionMap.set(id, s);
                }
              }
            } catch (_) {}
          }
          break outer;
        }
      } catch (_) { /* essaie le suivant */ }
    }
  }
  const sessions = [...sessionMap.values()];
  if (!sessions.length) return;

  // Trier des plus récentes aux plus anciennes
  sessions.sort((a, b) => parseTimestampMs(b.updated_at || b.created_at) - parseTimestampMs(a.updated_at || a.created_at));

  const cutoff = Date.now() - 30 * 86400 * 1000;
  for (const s of sessions.slice(0, 40)) {
    const sid = s.id || s.uuid || s.session_id;
    if (!sid) continue;
    const updatedStr = s.updated_at || s.created_at || '';
    const updatedMs = parseTimestampMs(updatedStr);
    if (updatedMs < cutoff) continue;
    if (syncedSessions.get('c:' + sid) === updatedStr) continue;

    // Récupère les évènements de la session (jusqu'à 30 pages) et déduplique par message.id
    // pour ne pas compter plusieurs fois les fragments streaming d'un même tour.
    let page = null;
    const dedup = new Map();
    const sessionModel = (s.session_context && s.session_context.model) || s.model || '';
    for (let p = 0; p < 30; p++) {
      const evUrl = `${workingBase}/${encodeURIComponent(sid)}/events` + (page ? `?after_id=${encodeURIComponent(page)}` : '');
      let evJson;
      try {
        const er = await fetchWithTimeout(evUrl, { credentials: 'include', headers: workingHeaders }, 10000);
        if (!er.ok) break;
        evJson = await er.json();
      } catch (_) { break; }

      const list = Array.isArray(evJson) ? evJson : (evJson.data || evJson.events || []);
      if (!Array.isArray(list) || !list.length) break;

      for (let i = 0; i < list.length; i++) {
        const ev = list[i];
        const msgId = (ev.message && ev.message.id) || ev.request_id || ev.id || ev.uuid || `${p}_${i}`;
        const ts = parseTimestampMs(ev.timestamp || ev.created_at || (ev.message && ev.message.created_at) || updatedStr);
        const exact = extractUsageFromEvent(ev);
        if (exact) {
          const prev = dedup.get(msgId);
          // Garde le fragment final (celui avec le plus de tokens de sortie)
          if (!prev || exact.tokens.output >= prev.tokens.output) {
            dedup.set(msgId, {
              kind: 'usage',
              provider: 'claude',
              source: 'remote',
              model: exact.model || sessionModel || 'claude-sonnet-5-5',
              conv: '/code/' + sid,
              tokens: exact.tokens,
              promptChars: 0,
              responseChars: 0,
              ts,
              id: `ccw2:${sid}:${msgId}`,
            });
          }
        } else if ((ev.type === 'assistant' || ev.type === 'agent.message') && !dedup.has(msgId)) {
          const chars = sumTextLen(ev);
          if (chars > 20) {
            dedup.set(msgId, {
              kind: 'usage',
              provider: 'claude',
              source: 'remote',
              model: ev.model || sessionModel || 'claude-sonnet-5-5',
              conv: '/code/' + sid,
              promptChars: 0,
              responseChars: chars,
              ts,
              id: `ccw2:${sid}:${msgId}`,
            });
          }
        }
      }
      if (evJson.has_more && evJson.last_id) page = evJson.last_id;
      else break;
    }

    for (const payload of dedup.values()) {
      await send(payload);
    }

    if (dedup.size > 0 || updatedMs < Date.now() - 3600 * 1000) {
      syncedSessions.set('c:' + sid, updatedStr);
    }
  }
}

// Synchronise les tâches ChatGPT Codex Web (chatgpt.com/codex)
async function syncCodexWebTasks(accessToken) {
  const headers = { Authorization: `Bearer ${accessToken}` };
  let items = [];
  for (const filter of ['current', 'archived']) {
    try {
      const r = await fetchWithTimeout(
        `https://chatgpt.com/backend-api/wham/tasks/list?limit=20&task_filter=${filter}`,
        { credentials: 'include', headers },
        8000,
      );
      if (!r.ok) continue;
      const j = await r.json();
      if (Array.isArray(j.items)) items.push(...j.items);
    } catch (_) { /* ignore */ }
  }
  if (!items.length) return;

  const cutoff = Date.now() - 30 * 86400 * 1000;
  for (const t of items.slice(0, 20)) {
    const tid = t.id;
    if (!tid) continue;
    const upd = String(t.updated_at || t.created_at || '');
    const updMs = parseTimestampMs(t.updated_at || t.created_at);
    if (updMs < cutoff) continue;
    if (syncedSessions.get('x:' + tid) === upd) continue;

    try {
      const dr = await fetchWithTimeout(`https://chatgpt.com/backend-api/wham/tasks/${encodeURIComponent(tid)}`, { credentials: 'include', headers }, 8000);
      if (!dr.ok) continue;
      const detail = await dr.json();
      const turns = detail.turns || (detail.current_assistant_turn ? [detail.current_assistant_turn] : []);
      for (const turn of turns) {
        const turnId = turn.id || '0';
        const ts = parseTimestampMs(turn.created_at || t.updated_at || t.created_at);
        const chars = sumTextLen(turn);
        if (chars > 20) {
          await send({
            kind: 'usage',
            provider: 'openai',
            source: 'remote',
            model: turn.model || detail.model || 'gpt-5-codex',
            conv: '/codex/' + tid,
            promptChars: Math.round(chars * 0.6),
            responseChars: Math.round(chars * 0.4),
            ts,
            id: `codexw:${tid}:${turnId}`,
          });
        }
      }
      syncedSessions.set('x:' + tid, upd);
    } catch (_) { /* ignore */ }
  }
}

async function claudeLimits(doSync) {
  const orgsRes = await fetchWithTimeout('https://claude.ai/api/organizations', { credentials: 'include' });
  if (!orgsRes.ok) return;
  const orgs = await orgsRes.json();
  const org = orgs.find((o) => (o.capabilities || []).includes('chat')) || orgs[0];
  if (!org) return;
  const res = await fetchWithTimeout(`https://claude.ai/api/organizations/${org.uuid}/usage`, { credentials: 'include' });
  if (res.ok) {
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
  if (doSync) {
    try { await syncClaudeCodeSessions(org); } catch (_) { /* ignore */ }
  }
}

async function openaiLimits(doSync) {
  const sRes = await fetchWithTimeout('https://chatgpt.com/api/auth/session', { credentials: 'include' });
  if (!sRes.ok) return;
  const session = await sRes.json();
  if (!session.accessToken) return;
  const res = await fetchWithTimeout('https://chatgpt.com/backend-api/wham/usage', {
    credentials: 'include',
    headers: { Authorization: `Bearer ${session.accessToken}` },
  });
  if (res.ok) {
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
  if (doSync) {
    try { await syncCodexWebTasks(session.accessToken); } catch (_) { /* ignore */ }
  }
}

async function pollAll(force = false) {
  const now = Date.now();
  if (polling) return;
  if (!force && now - lastPollAt < 20000) return;
  polling = true;
  lastPollAt = now;
  const doSync = force || (now - lastSyncAt > 120000);
  if (doSync) lastSyncAt = now;
  try {
    await send({ kind: 'ping' });
    await Promise.allSettled([claudeLimits(doSync), openaiLimits(doSync)]);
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
    scheduleActivePoll(30000);
    return;
  }
  send(msg);
  if (msg.kind === 'usage') {
    scheduleActivePoll(3000);
  }
});

if (chrome.tabs && chrome.tabs.onActivated) {
  chrome.tabs.onActivated.addListener(() => { checkAppPing(); });
}

chrome.alarms.create('poll', { periodInMinutes: 1 });
chrome.alarms.onAlarm.addListener((a) => { if (a.name === 'poll') pollAll(true); });
chrome.runtime.onInstalled.addListener(() => pollAll(true));
chrome.runtime.onStartup.addListener(() => pollAll(true));
pollAll(true);
