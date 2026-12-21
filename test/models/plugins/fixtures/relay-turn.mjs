// Test-only offline host wrapper for the parent network relay. The Dart test
// swaps the single host-import placeholder for a data URL; plugin login uses
// this fixture's fetch double and everything after login goes over the relay.

const SITES = {
  qoder: { authorize: 'https://qoder.com/account/integrations', openapi: 'https://openapi.qoder.sh', api: 'https://api3.qoder.sh', model: 'first-turn-qoder-model' },
  'qoder-cn': { authorize: 'https://qoder.cn/account/integrations', openapi: 'https://openapi.qoder.com.cn', api: 'https://gateway.qoder.com.cn', model: 'first-turn-qoder-cn-model' },
};

const PAT = 'pt-fixture-relay-turn-1';
const TOKEN = 'synthetic-relay-token-1';
const REFRESH = 'synthetic-relay-refresh-1';
const UID = 'synthetic-relay-user';
const NAME = 'Synthetic Relay Turn';
const EXPIRES = Date.now() + 24 * 60 * 60 * 1000;

const args = process.argv.slice(2);
const siteArg = args.length === 3 && SITES[args[2]] ? args[2] : '';
const versionArg = args.length === 3 ? args[1] : '';
const SITE = SITES[siteArg] ?? null;
const EXCHANGE_URL = SITE ? `${SITE.openapi}/api/v1/jobToken/exchange` : '';
const USERINFO_URL = SITE ? `${SITE.openapi}/api/v1/userinfo` : '';

class Failure extends Error {
  constructor() {
    super('invalid_message');
    this.code = 'invalid_message';
  }
}

const check = (value) => { if (!value) throw new Failure(); };
const href = (input) =>
  input instanceof URL ? input.href : typeof input === 'string' ? input : '';
const only = (headers, expected) =>
  headers && typeof headers === 'object' &&
  Object.keys(headers).length === Object.keys(expected).length &&
  Object.entries(expected).every(([key, value]) => headers[key] === value);

const state = { stage: 'idle' };

const loginFetch = async (input, init = {}) => {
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
    throw new Failure();
  } catch {
    state.stage = 'invalid';
    throw new Failure();
  }
};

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
    const safeResult = { ...result };
    delete safeResult.pat;
    return {
      site: siteArg,
      uid: UID,
      result: safeResult,
      catalogConfirmed: () => true,
    };
  } catch {
    state.stage = 'invalid';
    throw new Failure();
  }
}

const { startModelPluginHost } = await import('__BUNDLED_HOST__');
check(typeof startModelPluginHost === 'function');
await startModelPluginHost({
  openAccount,
  loginFetch,
  pluginOption: (_providerId, key) => key === 'continue_with_credits',
});
