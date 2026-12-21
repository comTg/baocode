// Test-only offline host wrapper. The Dart test swaps the single host-import
// placeholder for a data URL; upstream responses are fixed in-memory doubles.

const SITES = {
  qoder: { authorize: 'https://qoder.com/account/integrations', openapi: 'https://openapi.qoder.sh', api: 'https://api3.qoder.sh', model: 'first-turn-qoder-model' },
  'qoder-cn': { authorize: 'https://qoder.cn/account/integrations', openapi: 'https://openapi.qoder.com.cn', api: 'https://gateway.qoder.com.cn', model: 'first-turn-qoder-cn-model' },
};

const PAT = 'pt-fixture-first-turn-1';
const TOKEN = 'synthetic-first-turn-token-1';
const REFRESH = 'synthetic-first-turn-refresh-1';
const UID = 'synthetic-first-turn-user';
const NAME = 'Synthetic First Turn';
const MODEL_NAME = 'First Turn Fixture';
const EXPIRES = Date.now() + 24 * 60 * 60 * 1000;
const FIRST = '模拟首段';
const TAIL = '，模拟结束。';

const args = process.argv.slice(2);
const siteArg = args.length === 3 && SITES[args[2]] ? args[2] : '';
const versionArg = args.length === 3 ? args[1] : '';
const SITE = SITES[siteArg] ?? null;
const EXCHANGE_URL = SITE ? `${SITE.openapi}/api/v1/jobToken/exchange` : '';
const USERINFO_URL = SITE ? `${SITE.openapi}/api/v1/userinfo` : '';
const CATALOG_URL = SITE ? `${SITE.api}/algo/api/v2/model/list?Encode=1` : '';
const CHAT_URL = SITE
  ? `${SITE.api}/algo/api/v2/service/pro/sse/agent_chat_generation?FetchKeys=llm_model_result&AgentId=agent_common&Encode=1`
  : '';

class Failure extends Error {
  constructor() { super('invalid_message'); this.code = 'invalid_message'; }
}

const check = (value) => { if (!value) throw new Failure(); };
const href = (input) =>
  input instanceof URL ? input.href : typeof input === 'string' ? input : '';
const has = (headers, expected) =>
  headers && typeof headers === 'object' &&
  Object.entries(expected).every(([key, value]) => headers[key] === value);
const only = (headers, expected) =>
  has(headers, expected) &&
  Object.keys(headers).length === Object.keys(expected).length;

const state = { stage: 'idle', evidence: false, violated: false };
const reject = () => {
  state.stage = 'invalid';
  state.evidence = false;
  state.violated = true;
  throw new Failure();
};

const event = (content, finish) =>
  `data: ${JSON.stringify({ statusCodeValue: 200, body: JSON.stringify({ choices: [{ index: 0, delta: { content }, finish_reason: finish }] }) })}\n\n`;

const fetchDouble = async (input, init = {}) => {
  try {
    check(SITE);
    const url = href(input), headers = init?.headers;
    if (state.stage === 'pat') {
      check(url === EXCHANGE_URL && init.method === 'POST' &&
        init.body === `{"personal_token":"${PAT}"}` &&
        only(headers, { Accept: 'application/json', 'Content-Type': 'application/json' }));
      state.stage = 'identity';
      return Response.json({ token: TOKEN, refresh_token: REFRESH, expires_at: EXPIRES });
    }
    if (state.stage === 'identity') {
      check(url === USERINFO_URL && init.method === 'GET' && init.body === undefined &&
        only(headers, { Accept: 'application/json', Authorization: `Bearer ${TOKEN}` }));
      state.stage = 'identified';
      return Response.json({ id: UID, user_id: UID, uid: UID, name: NAME, email: '' });
    }
    if (state.stage === 'catalog') {
      check(url === CATALOG_URL && (init.method ?? 'GET') === 'GET' && init.body === undefined &&
        has(headers, { Accept: 'application/json', 'Content-Type': 'application/json', 'Cosy-User': UID }));
      const response = Response.json({
        app: [{ key: SITE.model, display_name: MODEL_NAME, enable: true, max_input_tokens: 65536 }],
        chat: [],
      });
      state.stage = 'chat';
      state.evidence = true;
      return response;
    }
    if (state.stage === 'chat') {
      check(url === CHAT_URL && init.method === 'POST' &&
        typeof init.body === 'string' && init.body.length > 0 &&
        has(headers, {
          Accept: 'text/event-stream', 'Content-Type': 'application/json',
          'Cache-Control': 'no-cache', 'X-Model-Key': SITE.model, 'Cosy-User': UID,
        }));
      const encoder = new TextEncoder();
      const stream = new ReadableStream({
        start(controller) {
          for (const text of [
            event(FIRST, null),
            event(TAIL, 'stop'),
            `data: ${JSON.stringify({ statusCodeValue: 200, body: '[DONE]' })}\n\n`,
          ]) controller.enqueue(encoder.encode(text));
          controller.close();
        },
      });
      const response = new Response(stream, {
        status: 200,
        headers: { 'content-type': 'text/event-stream', 'cache-control': 'no-cache' },
      });
      state.stage = 'done';
      return response;
    }
    throw new Failure();
  } catch {
    reject();
  }
};

Object.defineProperty(globalThis, 'fetch', {
  value: fetchDouble, writable: false, configurable: false,
});

const selectPatMethod = (auth) => {
  const methods = auth?.methods;
  check(Array.isArray(methods));
  const found = methods.filter((method) =>
    method?.type === 'oauth' && typeof method.authorize === 'function' &&
    Array.isArray(method.prompts) && method.prompts.length === 1 &&
    method.prompts[0]?.type === 'password' && method.prompts[0]?.key === 'pat');
  check(found.length === 1);
  return found[0];
};

async function openAccount(request) {
  try {
    check(state.stage === 'idle' && siteArg !== '' && versionArg !== '' &&
      request?.site === siteArg && request?.version === versionArg && request?.hooks);
    const method = selectPatMethod(request.hooks?.auth);
    const started = await method.authorize({ pat: PAT });
    check(started?.method === 'auto' && typeof started.callback === 'function' &&
      started.url === SITE.authorize);
    state.stage = 'pat';
    const result = await started.callback();
    check(state.stage === 'identified' && result?.type === 'success' &&
      result.uid === UID && result.access === TOKEN && result.refresh === REFRESH &&
      result.expires === EXPIRES && typeof result.machineId === 'string' &&
      result.machineId.length > 0 && result.name === NAME && result.email === '' &&
      result.patAuth === true && result.pat === PAT &&
      result.deviceToken === '' && result.deviceRefresh === '');
    state.stage = 'catalog';
    const safeResult = { ...result };
    delete safeResult.pat;
    return {
      site: siteArg,
      uid: UID,
      result: safeResult,
      catalogConfirmed: () => {
        const confirmed = state.evidence && !state.violated;
        state.evidence = false;
        return confirmed;
      },
    };
  } catch {
    reject();
  }
}

const { startModelPluginHost } = await import('__BUNDLED_HOST__');
check(typeof startModelPluginHost === 'function');
await startModelPluginHost({ openAccount });
