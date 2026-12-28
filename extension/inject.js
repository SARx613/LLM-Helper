// Exécuté dans le contexte de la page (world: MAIN). Mesure la taille des échanges
// (prompt / réponse, ou tokens réels quand l'API les expose) des chats et sessions code web.
// Aucun contenu n'est transmis : seuls des nombres quittent la page.
(() => {
  if (window.__llmHelperInstalled) return;
  window.__llmHelperInstalled = true;

  const host = location.hostname;
  const SITE = host.includes('claude.ai') ? 'claude'
    : (host.includes('chatgpt.com') || host.includes('chat.openai.com')) ? 'openai'
    : (host.includes('gemini.google.com') || host.includes('aistudio.google.com')) ? 'gemini'
    : host.includes('mistral.ai') ? 'mistral' : null;
  if (!SITE) return;

  const matchers = {
    // Claude Code Web (/v1/sessions, /code/sessions) est synchronisé de façon dédupliquée
    // par background.js (ccw2). inject.js ne suit QUE les chats web classiques pour éviter tout doublon.
    claude: (u) => /\/chat_conversations\/[^/]+\/(completion|retry_completion)/.test(u),
    openai: (u) => /\/backend-api\/(f\/)?conversation(\?|$)/.test(u)
      || /\/backend-api\/wham\/tasks(\/[^/]+)?(\?|$)/.test(u),
    gemini: (u) => u.includes('StreamGenerate') || u.includes('GenerateContent'),
    mistral: (u) => /\/api\/chat(\/|\?|$)/.test(u) || u.includes('message.newChat') || u.includes('/api/trpc/message'),
  };

  const claudeCodeActivityMatcher = (u) =>
    SITE === 'claude' && /\/(v1\/sessions|code\/sessions|claude_code\/sessions)\/[^/]+\/events/.test(u);

  const post = (payload) => window.postMessage({ __llmHelper: true, payload }, '*');
  const uuid = () => (crypto.randomUUID ? crypto.randomUUID() : String(Date.now()) + Math.random());

  // Signale au service worker que l'utilisateur est actif sur ce site (rafraîchissement rapide des limites).
  let lastActivePing = 0;
  const notifyActive = () => {
    const now = Date.now();
    if (now - lastActivePing < 25000) return;
    lastActivePing = now;
    post({ kind: 'active', provider: SITE, ts: now });
  };
  if (typeof document !== 'undefined' && document.addEventListener) {
    document.addEventListener('visibilitychange', () => {
      if (document.visibilityState === 'visible') notifyActive();
    });
  }
  notifyActive();

  const sumStrings = (o, skip = new Set(['id', 'uuid', 'model', 'type', 'role', 'parent_message_id', 'timezone', 'locale'])) => {
    let n = 0;
    const walk = (v, key) => {
      if (typeof v === 'string') { if (!skip.has(key)) n += v.length; }
      else if (Array.isArray(v)) v.forEach((x) => walk(x, key));
      else if (v && typeof v === 'object') for (const k of Object.keys(v)) walk(v[k], k);
    };
    walk(o, '');
    return n;
  };

  const longestString = (o) => {
    let best = 0;
    const walk = (v) => {
      if (typeof v === 'string') { if (v.length > best) best = v.length; }
      else if (Array.isArray(v)) v.forEach(walk);
      else if (v && typeof v === 'object') Object.values(v).forEach(walk);
    };
    walk(o);
    return best;
  };

  async function readBody(input, init) {
    const b = init && init.body;
    if (typeof b === 'string') return b;
    if (b instanceof URLSearchParams) return b.toString();
    if (b instanceof FormData) return [...b.entries()].map(([k, v]) => typeof v === 'string' ? v : '').join('');
    if (!b && input instanceof Request) return await input.clone().text();
    return '';
  }

  function analyzeRequest(bodyText) {
    let model = '';
    let promptChars = 0;
    try {
      if (SITE === 'gemini' && host.includes('gemini.google.com')) {
        const params = new URLSearchParams(bodyText);
        const freq = JSON.parse(params.get('f.req'));
        const inner = JSON.parse(freq[1]);
        promptChars = (inner && inner[0] && typeof inner[0][0] === 'string') ? inner[0][0].length : Math.round(bodyText.length * 0.4);
      } else {
        const j = JSON.parse(bodyText);
        model = j.model || (j.agent && j.agent.model) || '';
        if (SITE === 'claude') {
          if (typeof j.prompt === 'string') {
            promptChars = j.prompt.length;
            (j.attachments || []).forEach((a) => { promptChars += (a.extracted_content || '').length; });
          } else {
            // Claude Code Web (/v1/sessions, /events…)
            promptChars = sumStrings(j);
          }
        } else if (SITE === 'openai') {
          (j.messages || []).forEach((m) => {
            const parts = (m.content && m.content.parts) || [];
            parts.forEach((p) => { if (typeof p === 'string') promptChars += p.length; else promptChars += sumStrings(p); });
          });
        } else {
          promptChars = sumStrings(j);
        }
      }
    } catch (_) {
      promptChars = Math.round(bodyText.length * 0.6);
    }
    return { model, promptChars };
  }

  function extractTokenUsage(obj, acc) {
    if (!obj || typeof obj !== 'object') return;
    if (Array.isArray(obj)) { obj.forEach((x) => extractTokenUsage(x, acc)); return; }
    // Ignore les objets de résumé cumulatif de session (évite de compter toute une session plusieurs fois)
    if (obj.type === 'result' || obj.modelUsage || obj.total_cost_usd !== undefined || obj.num_turns !== undefined) return;
    if (typeof obj.model === 'string' && !acc.model) acc.model = obj.model;
    // Format Anthropic / Claude Code
    const u = obj.usage;
    if (u && typeof u === 'object') {
      if (typeof u.input_tokens === 'number') acc.input = Math.max(acc.input, u.input_tokens);
      if (typeof u.output_tokens === 'number') acc.output = Math.max(acc.output, u.output_tokens);
      if (typeof u.cache_read_input_tokens === 'number') acc.cacheRead = Math.max(acc.cacheRead, u.cache_read_input_tokens);
      if (typeof u.cache_creation_input_tokens === 'number') acc.cacheWrite = Math.max(acc.cacheWrite, u.cache_creation_input_tokens);
    }
    // Format Gemini / AI Studio (usageMetadata)
    const gm = obj.usageMetadata;
    if (gm && typeof gm === 'object') {
      if (typeof gm.promptTokenCount === 'number') acc.input = Math.max(acc.input, gm.promptTokenCount);
      if (typeof gm.candidatesTokenCount === 'number') acc.output = Math.max(acc.output, gm.candidatesTokenCount);
      if (typeof gm.cachedContentTokenCount === 'number') acc.cacheRead = Math.max(acc.cacheRead, gm.cachedContentTokenCount);
    }
    for (const k of Object.keys(obj)) {
      if (k !== 'usage' && k !== 'usageMetadata' && typeof obj[k] === 'object') extractTokenUsage(obj[k], acc);
    }
  }

  function analyzeResponse(raw) {
    const tokens = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, model: '' };
    if (SITE === 'gemini' && host.includes('gemini.google.com')) {
      // Chaque fragment contient le texte cumulé : on prend la plus longue chaîne du dernier fragment valide.
      let best = 0;
      for (const line of raw.split('\n')) {
        if (!line.startsWith('[[')) continue;
        try {
          const arr = JSON.parse(line);
          for (const e of arr) {
            if (e[0] === 'wrb.fr' && typeof e[2] === 'string') best = Math.max(best, longestString(JSON.parse(e[2])));
          }
        } catch (_) { /* fragment incomplet */ }
      }
      return { responseChars: best || Math.round(raw.length * 0.3), tokens: null };
    }
    const keys = new Set(['text', 'thinking', 'v', 'content', 'partial_json']);
    let n = 0;
    const walk = (v, key) => {
      if (typeof v === 'string') { if (keys.has(key)) n += v.length; }
      else if (Array.isArray(v)) v.forEach((x) => walk(x, key));
      else if (v && typeof v === 'object') for (const k of Object.keys(v)) walk(v[k], k);
    };
    for (let line of raw.split('\n')) {
      line = line.trim();
      if (line.startsWith('data:')) line = line.slice(5).trim();
      if (!line || line === '[DONE]' || (line[0] !== '{' && line[0] !== '[')) continue;
      try {
        const parsed = JSON.parse(line);
        walk(parsed, '');
        extractTokenUsage(parsed, tokens);
      } catch (_) { /* ignore */ }
    }
    const hasTokens = (tokens.input + tokens.output + tokens.cacheRead + tokens.cacheWrite) > 0;
    return {
      responseChars: n || Math.round(raw.length * 0.4),
      tokens: hasTokens ? tokens : null,
    };
  }

  async function track(resp, bodyText, startedAt) {
    const { model, promptChars } = analyzeRequest(bodyText);
    let raw = '';
    try {
      const reader = resp.body.getReader();
      const dec = new TextDecoder();
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        raw += dec.decode(value, { stream: true });
      }
    } catch (_) { /* flux interrompu : on compte ce qu'on a */ }
    const { responseChars, tokens } = analyzeResponse(raw);
    const payload = {
      kind: 'usage', provider: SITE, model: model || (tokens && tokens.model) || '',
      conv: location.pathname, promptChars, responseChars, ts: startedAt, id: uuid(),
    };
    if (tokens) payload.tokens = { input: tokens.input, output: tokens.output, cacheRead: tokens.cacheRead, cacheWrite: tokens.cacheWrite };
    post(payload);
  }

  const origFetch = window.fetch;
  window.fetch = async function (input, init) {
    let url = '';
    try { url = typeof input === 'string' ? input : (input && input.url) || String(input); } catch (_) {}
    const method = ((init && init.method) || (input && input.method) || 'GET').toUpperCase();

    if (claudeCodeActivityMatcher(url)) {
      // Déclenche simplement le rafraîchissement des limites & la synchro ccw2 dédupliquée côté background.js
      notifyActive();
      return origFetch.apply(this, arguments);
    }

    if (method !== 'POST' || !matchers[SITE](url)) return origFetch.apply(this, arguments);

    notifyActive();
    let bodyText = '';
    try { bodyText = await readBody(input, init); } catch (_) {}
    const startedAt = Date.now();
    const resp = await origFetch.apply(this, arguments);
    try { if (resp.ok && resp.body) track(resp.clone(), bodyText, startedAt); } catch (_) {}
    return resp;
  };

  // Hook XMLHttpRequest pour Gemini web (gemini.google.com utilise encore XHR sur certaines requêtes StreamGenerate).
  if (SITE === 'gemini' && typeof XMLHttpRequest !== 'undefined' && XMLHttpRequest.prototype) {
    const origOpen = XMLHttpRequest.prototype.open;
    const origSend = XMLHttpRequest.prototype.send;
    XMLHttpRequest.prototype.open = function (method, url) {
      this.__llmHelperMethod = String(method || 'GET').toUpperCase();
      this.__llmHelperUrl = String(url || '');
      return origOpen.apply(this, arguments);
    };
    XMLHttpRequest.prototype.send = function (body) {
      if (this.__llmHelperMethod === 'POST' && matchers.gemini(this.__llmHelperUrl || '')) {
        notifyActive();
        const startedAt = Date.now();
        let bodyText = '';
        try {
          if (typeof body === 'string') bodyText = body;
          else if (body instanceof URLSearchParams) bodyText = body.toString();
        } catch (_) {}
        this.addEventListener('loadend', () => {
          try {
            if (this.status >= 200 && this.status < 300 && typeof this.responseText === 'string' && this.responseText.length > 0) {
              const { model, promptChars } = analyzeRequest(bodyText);
              const { responseChars, tokens } = analyzeResponse(this.responseText);
              const payload = {
                kind: 'usage', provider: SITE, model: model || (tokens && tokens.model) || '',
                conv: location.pathname, promptChars, responseChars, ts: startedAt, id: uuid(),
              };
              if (tokens) payload.tokens = { input: tokens.input, output: tokens.output, cacheRead: tokens.cacheRead, cacheWrite: tokens.cacheWrite };
              post(payload);
            }
          } catch (_) { /* ignore */ }
        });
      }
      return origSend.apply(this, arguments);
    };
  }
})();
