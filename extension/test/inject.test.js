// Test local (node) de inject.js avec des réponses simulées au format de chaque site.
// Usage : node extension/test/inject.test.js
const fs = require('fs');
const path = require('path');
const assert = require('assert');

// Polyfills minimaux (Node < 18 n'a ni fetch ni Response).
const { TextEncoder, TextDecoder } = require('util');
class FakeResponse {
  constructor(text, init) { this._t = text; this.status = (init && init.status) || 200; this.ok = this.status < 300; this.body = this; }
  clone() { return new FakeResponse(this._t, { status: this.status }); }
  getReader() { let done = false; const bytes = new TextEncoder().encode(this._t);
    return { read: async () => { if (done) return { done: true }; done = true; return { done: false, value: bytes }; } }; }
}
const Response = FakeResponse;
const FormData = class {}; const Request = class {};
const { URLSearchParams } = require('url');
const crypto = { randomUUID: () => 'id-' + Math.random() };

const code = fs.readFileSync(path.join(__dirname, '..', 'inject.js'), 'utf8');

async function run(host, pathname, url, reqBody, responseText) {
  const posted = [];
  const win = {
    postMessage: (m) => posted.push(m.payload),
    fetch: async () => new Response(responseText, { status: 200 }),
  };
  const loc = { hostname: host, pathname };
  new Function('window', 'location', 'crypto', 'Response', 'TextDecoder', 'URLSearchParams', 'FormData', 'Request', code)(
    win, loc, crypto, Response, TextDecoder, URLSearchParams, FormData, Request);
  await win.fetch(url, { method: 'POST', body: reqBody });
  await new Promise((r) => setTimeout(r, 50));
  return posted.find((p) => p.kind === 'usage');
}

(async () => {
  // Claude : SSE avec content_block_delta
  const claudeSSE = [
    'event: content_block_delta', 'data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Bonjour, "}}', '',
    'event: content_block_delta', 'data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"voici la réponse."}}', '',
    'event: message_stop', 'data: {"type":"message_stop"}', '',
  ].join('\n');
  let r = await run('claude.ai', '/chat/abc', 'https://claude.ai/api/organizations/o1/chat_conversations/c1/completion',
    JSON.stringify({ prompt: 'x'.repeat(350), model: 'claude-sonnet-4-5', attachments: [] }), claudeSSE);
  assert.strictEqual(r.provider, 'claude'); assert.strictEqual(r.model, 'claude-sonnet-4-5');
  assert.strictEqual(r.promptChars, 350); assert.strictEqual(r.responseChars, 'Bonjour, voici la réponse.'.length);
  console.log('claude  OK', r.promptChars, r.responseChars);

  // ChatGPT : deltas v1
  const gptSSE = [
    'data: {"v":{"message":{"id":"m","content":{"content_type":"text","parts":[""]}}}}', '',
    'data: {"p":"/message/content/parts/0","o":"append","v":"Salut "}', '',
    'data: {"v":"tout le monde"}', '',
    'data: [DONE]', '',
  ].join('\n');
  r = await run('chatgpt.com', '/c/1', 'https://chatgpt.com/backend-api/f/conversation',
    JSON.stringify({ model: 'gpt-5', messages: [{ id: '1', content: { parts: ['hello world'] } }] }), gptSSE);
  assert.strictEqual(r.provider, 'openai'); assert.strictEqual(r.model, 'gpt-5');
  assert.strictEqual(r.promptChars, 11); assert.strictEqual(r.responseChars, 'Salut tout le monde'.length);
  console.log('openai  OK', r.promptChars, r.responseChars);

  // Gemini : fragments cumulatifs wrb.fr
  const inner = (t) => JSON.stringify([null, ['c_1', 'r_1'], null, null, [['rc_1', [t]]]]);
  const frag = (t) => JSON.stringify([['wrb.fr', null, inner(t)]]);
  const gemRaw = ")]}'\n\n" + 10 + '\n' + frag('Hello') + '\n' + 20 + '\n' + frag('Hello world, long answer') + '\n';
  const freq = JSON.stringify([null, JSON.stringify([['Pose-moi une question', 0]])]);
  r = await run('gemini.google.com', '/app/1', 'https://gemini.google.com/_/BardChatUi/data/assistant.lamda.BardFrontendService/StreamGenerate?bl=x',
    new URLSearchParams({ 'f.req': freq }).toString(), gemRaw);
  assert.strictEqual(r.provider, 'gemini'); assert.strictEqual(r.promptChars, 'Pose-moi une question'.length);
  assert.strictEqual(r.responseChars, 'Hello world, long answer'.length);
  console.log('gemini  OK', r.promptChars, r.responseChars);

  // Mistral : JSON générique
  r = await run('chat.mistral.ai', '/chat/1', 'https://chat.mistral.ai/api/chat',
    JSON.stringify({ model: 'mistral-large-latest', content: 'bonjour' }), 'data: {"text":"Salut !"}\n');
  assert.strictEqual(r.provider, 'mistral'); assert.strictEqual(r.responseChars, 'Salut !'.length);
  console.log('mistral OK', r.promptChars, r.responseChars);

  // Claude Code Web (/v1/sessions) avec tokens exacts dans le flux SSE
  const ccSSE = [
    'data: {"type":"message_delta","model":"claude-sonnet-5-5","usage":{"input_tokens":1200,"output_tokens":340,"cache_read_input_tokens":5000}}', '',
  ].join('\n');
  r = await run('claude.ai', '/code/sess_1', 'https://claude.ai/v1/sessions/sess_1/events',
    JSON.stringify({ type: 'user.message', content: [{ type: 'text', text: 'Fix bug' }] }), ccSSE);
  assert.strictEqual(r.provider, 'claude'); assert.strictEqual(r.model, 'claude-sonnet-5-5');
  assert.strictEqual(r.tokens.input, 1200); assert.strictEqual(r.tokens.output, 340); assert.strictEqual(r.tokens.cacheRead, 5000);
  console.log('claude-code-web OK', r.tokens);

  // Google AI Studio avec usageMetadata
  const aistudioResp = 'data: {"usageMetadata":{"promptTokenCount":450,"candidatesTokenCount":120,"cachedContentTokenCount":800},"text":"ok"}\n';
  r = await run('aistudio.google.com', '/prompts/1', 'https://aistudio.google.com/v1/models/gemini-4-neon:streamGenerateContent',
    JSON.stringify({ contents: [{ parts: [{ text: 'hello' }] }] }), aistudioResp);
  assert.strictEqual(r.provider, 'gemini');
  assert.strictEqual(r.tokens.input, 450); assert.strictEqual(r.tokens.output, 120); assert.strictEqual(r.tokens.cacheRead, 800);
  console.log('aistudio OK', r.tokens);

  console.log('Tous les tests passent');
})().catch((e) => { console.error('ÉCHEC', e); process.exit(1); });
