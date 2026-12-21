import test from 'node:test';
import assert from 'node:assert/strict';
import {
  createAccountPluginHooks,
  startModelPluginHost,
} from '../../../../assets/model_plugins/host.mjs';

const FELL_BACK = Symbol.for('magpie.fellBack');
const UID = 'user-1';
const MACHINE_ID = '11111111-1111-4111-8111-111111111111';
const FORBIDDEN = ['pat', 'email', 'name', 'url', 'enterpriseUrl', 'accountId', 'extra'];

const futureExpiry = () => Date.now() + 60 * 60 * 1000;
const baseResult = () => ({
  type: 'success',
  expires: futureExpiry(),
  uid: UID,
  email: 'private@example.invalid',
  name: 'Private Name',
  accountId: 'private@example.invalid',
  url: 'https://private.invalid/login',
  enterpriseUrl: 'https://enterprise.invalid',
  extra: 'drop-me',
  machineId: MACHINE_ID,
});
const browser = (overrides = {}) => ({
  ...baseResult(),
  access: 'access-token-1',
  refresh: 'refresh-token-1',
  deviceToken: 'device-token-1',
  deviceRefresh: 'device-refresh-1',
  ...overrides,
});
const pat = (overrides = {}) => ({
  ...baseResult(),
  access: 'access-token-2',
  refresh: 'refresh-token-2',
  patAuth: true,
  pat: 'pt-fixture-secret',
  deviceToken: '',
  deviceRefresh: '',
  ...overrides,
});

const accountWith = (result = browser(), overrides = {}) => ({
  site: 'qoder',
  uid: result?.uid ?? UID,
  result,
  catalogConfirmed: () => true,
  ...overrides,
});

function catalogMap(ids) {
  return Object.fromEntries(
    ids.map((id) => [id, { id, name: `Model ${id}`, extra: 'drop-me' }]),
  );
}

function makeHooks({ catalog, loader } = {}) {
  const calls = { models: [], loaders: [] };
  const hooks = {
    provider: {
      id: 'qoder',
      models(providerConfig, options) {
        calls.models.push({ thisArg: this, providerConfig, options });
        if (typeof catalog === 'function') {
          return catalog(providerConfig, options, calls.models.length);
        }
        return catalog === undefined ? catalogMap(['m1']) : catalog;
      },
    },
    auth: {
      id: 'auth',
      loader(getAuth) {
        calls.loaders.push({ thisArg: this, getAuth });
        if (typeof loader === 'function') return loader(getAuth);
        return (async () => ({ fetch: 'mock-fetch', auth: await getAuth() }))();
      },
    },
  };
  return { hooks, calls };
}

function wrappedFor({
  site = 'qoder',
  result = browser(),
  catalog,
  loader,
  catalogConfirmed = () => true,
} = {}) {
  const harness = makeHooks({ catalog, loader });
  const wrapped = createAccountPluginHooks(
    harness.hooks,
    site,
    accountWith(result, { site, catalogConfirmed }),
  );
  return { wrapped, hooks: harness.hooks, calls: harness.calls, result };
}

function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

const flush = () => new Promise((resolve) => setTimeout(resolve, 0));
const throwingGetter = (target, key) =>
  Object.defineProperty(target, key, {
    get() {
      throw new Error('secret getter');
    },
  });
const rejectsInvalidPlugin = (name) => (error) => {
  assert.equal(error.code, 'invalid_plugin', name);
  assert.equal(error.message, 'invalid_plugin', name);
  return true;
};

test('module import exposes trusted entries without side effects', async () => {
  const state = () => ({
    log: console.log,
    write: process.stdout.write,
    exit: process.exit,
    listeners: ['uncaughtException', 'unhandledRejection'].map((event) =>
      process.listenerCount(event),
    ),
    stdin: process.stdin.listenerCount('data'),
    stdout: process.stdout.listenerCount('error'),
  });
  const before = state();
  const probe = await import(
    `${new URL('../../../../assets/model_plugins/host.mjs', import.meta.url).href}?probe`
  );
  assert.equal(typeof startModelPluginHost, 'function');
  assert.equal(typeof createAccountPluginHooks, 'function');
  assert.equal(typeof probe.startModelPluginHost, 'function');
  assert.deepEqual(state(), before);
});

test('browser snapshot is frozen, minimal and shared with loader', async () => {
  const result = browser();
  const harness = makeHooks({
    catalog: {
      m1: { id: 'm1', name: 'Model 1', providerID: 'qoder', extra: 'drop-me' },
      'm_2.a-b': { id: 'm_2.a-b', name: 'Model 2', extra: 'drop-me' },
    },
  });
  const wrapped = createAccountPluginHooks(harness.hooks, 'qoder', accountWith(result));
  const config = {
    name: 'Qoder',
    models: { existing: { id: 'existing', name: 'Existing' } },
  };
  const models = await wrapped.provider.models(config, {
    auth: { type: 'oauth', access: 'attacker' },
  });
  assert.deepEqual(models, [
    { id: 'm1', name: 'Model 1' },
    { id: 'm_2.a-b', name: 'Model 2' },
  ]);
  for (const model of models) assert.deepEqual(Object.keys(model).sort(), ['id', 'name']);
  const call = harness.calls.models[0];
  assert.equal(call.thisArg, harness.hooks.provider);
  assert.notEqual(call.providerConfig, config);
  assert.notEqual(call.providerConfig.models, config.models);
  assert.deepEqual(call.providerConfig.models, {});
  assert.equal(call.providerConfig.name, 'Qoder');
  assert.deepEqual(config, {
    name: 'Qoder',
    models: { existing: { id: 'existing', name: 'Existing' } },
  });
  assert.deepEqual(Object.keys(call.options), ['auth']);
  const snapshot = call.options.auth;
  assert.ok(Object.isFrozen(snapshot));
  assert.deepEqual(snapshot, {
    type: 'oauth',
    access: result.access,
    refresh: result.refresh,
    expires: result.expires,
    uid: result.uid,
    machineId: result.machineId,
    deviceToken: result.deviceToken,
    deviceRefresh: result.deviceRefresh,
  });
  for (const key of [...FORBIDDEN, 'patAuth', 'deviceChat']) {
    assert.equal(Object.hasOwn(snapshot, key), false, key);
  }
  assert.throws(() => {
    snapshot.access = 'mutated';
  }, TypeError);
  result.access = 'mutated';
  result.refresh = 'mutated';
  assert.equal(snapshot.access, 'access-token-1');
  assert.equal(snapshot.refresh, 'refresh-token-1');

  const attacker = async () => ({ type: 'oauth', access: 'attacker' });
  const loaded = await wrapped.auth.loader(attacker);
  const loader = harness.calls.loaders[0];
  assert.equal(loader.thisArg, harness.hooks.auth);
  assert.notEqual(loader.getAuth, attacker);
  assert.equal(await loader.getAuth(), snapshot);
  assert.equal(loaded.auth, snapshot);
});

test('normalizes optional credentials and ignores raw pat', async () => {
  const cases = [
    ['missing refresh/deviceRefresh', 'qoder', browser({ refresh: undefined, deviceRefresh: undefined }), {}],
    ['empty refresh/deviceRefresh', 'qoder', browser({ refresh: '', deviceRefresh: '' }), {}],
    ['unrelated raw pat', 'qoder', browser({ pat: 'pt-fixture-secret' }), {}],
    ['non-string raw pat', 'qoder', browser({ pat: { secret: 1 } }), {}],
    ['pat without raw pat', 'qoder', pat({ pat: undefined }), { patAuth: true }],
    ['pat with empty raw pat', 'qoder', pat({ pat: '' }), { patAuth: true }],
    ['pat with numeric raw pat', 'qoder', pat({ pat: 7 }), { patAuth: true }],
    ['pat without device fields', 'qoder', pat({ deviceRefresh: undefined, deviceToken: undefined }), { patAuth: true }],
    [
      'deviceChat matching browser',
      'qoder-cn',
      browser({ deviceChat: true, access: 'same', refresh: 'same-r', deviceToken: 'same', deviceRefresh: 'same-r' }),
      { deviceChat: true },
    ],
    [
      'deviceChat without refresh',
      'qoder-cn',
      browser({ deviceChat: true, access: 'same', refresh: '', deviceToken: 'same', deviceRefresh: undefined }),
      { deviceChat: true },
    ],
  ];
  for (const [name, site, result, extra] of cases) {
    const { wrapped, calls } = wrappedFor({ site, result });
    await wrapped.provider.models({ name: 'Qoder' });
    const snapshot = calls.models[0].options.auth;
    assert.ok(Object.isFrozen(snapshot), name);
    assert.deepEqual(
      snapshot,
      {
        type: 'oauth',
        access: result.access,
        refresh: result.refresh ?? '',
        expires: result.expires,
        uid: result.uid,
        machineId: result.machineId,
        deviceToken: result.deviceToken ?? '',
        deviceRefresh: result.deviceRefresh ?? '',
        ...extra,
      },
      name,
    );
    for (const key of FORBIDDEN) assert.equal(Object.hasOwn(snapshot, key), false, name);
  }
});

test('rejects invalid injected accounts and hook shapes', () => {
  const accountCases = [
    ['account null', null],
    ['account array', []],
    ['site mismatch', accountWith(browser(), { site: 'qoder-cn' })],
    ['uid mismatch', accountWith(browser(), { uid: 'other' })],
    ['confirm missing', accountWith(browser(), { catalogConfirmed: undefined })],
    ['confirm not function', accountWith(browser(), { catalogConfirmed: true })],
    ['result getter throws', throwingGetter(accountWith(), 'result')],
    ['unknown site', accountWith(), 'elsewhere'],
  ];
  for (const [name, result] of [
    ['result null', null],
    ['result array', []],
    ['result string', 'result'],
    ['wrong type', { type: 'oauth' }],
    ['uid control', browser({ uid: 'bad\nuid' })],
    ['uid too long', browser({ uid: 'u'.repeat(1025) })],
    ['uid wrong type', browser({ uid: 123 })],
    ['expires past', browser({ expires: Date.now() - 1 })],
    ['expires zero', browser({ expires: 0 })],
    ['expires float', browser({ expires: futureExpiry() + 0.5 })],
    ['expires string', browser({ expires: String(futureExpiry()) })],
    ['expires huge', browser({ expires: 8640000000000001 })],
    ['expires NaN', browser({ expires: Number.NaN })],
    ['access missing', browser({ access: undefined })],
    ['access empty', browser({ access: '' })],
    ['access blank', browser({ access: '   ' })],
    ['access control', browser({ access: 'bad\naccess' })],
    ['access too long', browser({ access: 'a'.repeat(32769) })],
    ['access pt prefix', browser({ access: 'pt-leak' })],
    ['refresh control', browser({ refresh: 'bad\u0000refresh' })],
    ['refresh too long', browser({ refresh: 'r'.repeat(32769) })],
    ['refresh null', browser({ refresh: null })],
    ['refresh number', browser({ refresh: 7 })],
    ['refresh object', browser({ refresh: {} })],
    ['refresh array', browser({ refresh: [] })],
    ['refresh pt prefix', browser({ refresh: 'pt-leak' })],
    ['raw pat equals access', browser({ access: 'shared', pat: 'shared' })],
    ['raw pat equals refresh', browser({ refresh: 'shared', pat: 'shared' })],
    ['machine missing', browser({ machineId: undefined })],
    ['machine invalid', browser({ machineId: 'not-a-uuid' })],
    ['patAuth not boolean', browser({ patAuth: 'true' })],
    ['deviceToken control', browser({ deviceToken: 'bad\ndevice' })],
    ['deviceToken missing', browser({ deviceToken: undefined })],
    ['deviceToken empty', browser({ deviceToken: '' })],
    ['deviceToken wrong type', browser({ deviceToken: 7 })],
    ['deviceToken pt prefix', browser({ deviceToken: 'pt-leak' })],
    ['deviceRefresh wrong type', browser({ deviceRefresh: 7 })],
    ['deviceRefresh null', browser({ deviceRefresh: null })],
    ['deviceRefresh control', browser({ deviceRefresh: 'bad\ndevice' })],
    ['deviceRefresh too long', browser({ deviceRefresh: 'd'.repeat(32769) })],
    ['deviceRefresh pt prefix', browser({ deviceRefresh: 'pt-leak' })],
    ['deviceChat not boolean', browser({ deviceChat: 'yes' })],
    ['deviceChat global site', browser({ deviceChat: true, access: 'same', refresh: 'same-r', deviceToken: 'same', deviceRefresh: 'same-r' })],
    ['pat device token', pat({ deviceToken: 'nonempty' })],
    ['pat device refresh', pat({ deviceRefresh: 'nonempty' })],
    ['pat deviceToken type', pat({ deviceToken: 7 })],
    ['pat deviceRefresh type', pat({ deviceRefresh: 7 })],
    ['pat raw pat equals access', pat({ pat: 'shared', access: 'shared' })],
    ['pat raw pat equals refresh', pat({ pat: 'shared', refresh: 'shared' })],
  ]) {
    accountCases.push([name, accountWith(result)]);
  }
  for (const [name, site, result] of [
    ['deviceChat mismatch', 'qoder-cn', browser({ deviceChat: true })],
    ['deviceChat with pat', 'qoder-cn', pat({ deviceChat: true })],
  ]) {
    accountCases.push([name, accountWith(result, { site }), site]);
  }
  for (const [name, acc, site = 'qoder'] of accountCases) {
    assert.throws(
      () => createAccountPluginHooks(makeHooks().hooks, site, acc),
      rejectsInvalidPlugin(name),
      name,
    );
  }
  const hooksCases = [
    ['hooks null', null],
    ['hooks array', []],
    ['hooks getter throws', throwingGetter({}, 'provider')],
    ['missing models', { provider: {}, auth: { loader() {} } }],
    ['missing loader', { provider: { models() {} }, auth: {} }],
    ['non-function models', { provider: { models: 1 }, auth: { loader() {} } }],
    ['non-function loader', { provider: { models() {} }, auth: { loader: 1 } }],
  ];
  for (const [name, hooks] of hooksCases) {
    assert.throws(
      () => createAccountPluginHooks(hooks, 'qoder', accountWith()),
      rejectsInvalidPlugin(name),
      name,
    );
  }
});

test('rejects fallback, unconfirmed, malformed and oversized catalogs', async () => {
  const tooMany = catalogMap(Array.from({ length: 65 }, (_, i) => `m${i}`));
  const fellBack = catalogMap(['m1']);
  Object.defineProperty(fellBack, FELL_BACK, { value: true });
  const throwingItem = throwingGetter({}, 'm1');
  const cases = [
    ['null', { catalog: null }],
    ['undefined', { catalog: () => undefined }],
    ['array', { catalog: [] }],
    ['string', { catalog: 'm1' }],
    ['number', { catalog: 7 }],
    ['empty', { catalog: {} }],
    ['original empty models', { catalog: (cfg) => cfg.models }],
    ['original input', { catalog: (cfg) => cfg }],
    ['fellBack symbol', { catalog: fellBack }],
    ['enumerable fellBack', { catalog: { [FELL_BACK]: true, m1: { id: 'm1', name: 'Model' } } }],
    ['throwing item', { catalog: () => throwingItem }],
    ['id mismatch', { catalog: { m1: { id: 'm2', name: 'Model' } } }],
    ['id wrong type', { catalog: { m1: { id: 1, name: 'Model' } } }],
    ['empty id', { catalog: { '': { id: '', name: 'Model' } } }],
    ['id characters', { catalog: { 'bad id': { id: 'bad id', name: 'Model' } } }],
    ['leading underscore', { catalog: { _m1: { id: '_m1', name: 'Model' } } }],
    ['leading dash', { catalog: { '-m1': { id: '-m1', name: 'Model' } } }],
    ['overlong id', { catalog: { ['m'.repeat(129)]: { id: 'm'.repeat(129), name: 'Model' } } }],
    ['null model', { catalog: { m1: null } }],
    ['string model', { catalog: { m1: 'model' } }],
    ['array model', { catalog: { m1: [] } }],
    ['blank name', { catalog: { m1: { id: 'm1', name: '   ' } } }],
    ['missing name', { catalog: { m1: { id: 'm1', name: undefined } } }],
    ['numeric name', { catalog: { m1: { id: 'm1', name: 7 } } }],
    ['control name', { catalog: { m1: { id: 'm1', name: 'bad\nname' } } }],
    ['overlong name', { catalog: { m1: { id: 'm1', name: 'n'.repeat(129) } } }],
    ['too many', { catalog: tooMany }],
    ['confirm false', { catalogConfirmed: () => false }],
    ['confirm undefined', { catalogConfirmed: () => undefined }],
    ['confirm number', { catalogConfirmed: () => 1 }],
    ['confirm promise', { catalogConfirmed: () => Promise.resolve(true) }],
    ['confirm throws', { catalogConfirmed: () => { throw new Error('secret confirm failure'); } }],
  ];
  for (const [name, options] of cases) {
    const { wrapped } = wrappedFor(options);
    await assert.rejects(
      () => wrapped.provider.models({ name: 'Qoder' }),
      (error) => {
        assert.equal(error.code, 'upstream_error', name);
        assert.ok(!error.message.includes('secret'), name);
        return true;
      },
      name,
    );
    assert.equal(wrapped.chatError('m1', true), 'invalid_request', name);
  }
});

test('accepts the maximum of 64 models in order', async () => {
  const ids = Array.from({ length: 64 }, (_, i) => `m${i}`);
  const { wrapped } = wrappedFor({ catalog: catalogMap(ids) });
  const models = await wrapped.provider.models({ name: 'Qoder' });
  assert.equal(models.length, 64);
  assert.deepEqual(models[0], { id: 'm0', name: 'Model m0' });
  assert.deepEqual(models[63], { id: 'm63', name: 'Model m63' });
  for (const model of models) assert.deepEqual(Object.keys(model).sort(), ['id', 'name']);
  assert.equal(wrapped.chatError('m63', true), null);
});

test('requires fresh synchronous confirmation for every listing', async () => {
  let proof = true;
  let args = null;
  let confirms = 0;
  const { wrapped } = wrappedFor({
    catalog: catalogMap(['m1']),
    catalogConfirmed(...received) {
      confirms += 1;
      args = received;
      const ok = proof;
      proof = false;
      return ok;
    },
  });
  await wrapped.provider.models({ name: 'Qoder' });
  assert.equal(confirms, 1);
  assert.deepEqual(args, []);
  assert.equal(wrapped.chatError('m1', true), null);

  await assert.rejects(
    () => wrapped.provider.models({ name: 'Qoder' }),
    (error) => error.code === 'upstream_error',
  );
  assert.equal(confirms, 2);
  assert.equal(wrapped.chatError('m1', true), 'invalid_request');

  proof = true;
  await wrapped.provider.models({ name: 'Qoder' });
  assert.equal(confirms, 3);
  assert.equal(wrapped.chatError('m1', true), null);
});

test('a failed listing cannot lend its proof to a later cache hit', async () => {
  for (const failed of [() => ({}), () => { throw new Error('failed listing'); }]) {
    let proof = false;
    const { wrapped } = wrappedFor({
      catalog(_input, _options, attempt) {
        if (attempt > 1) return catalogMap(['cached']);
        proof = true;
        return failed();
      },
      catalogConfirmed() {
        const current = proof;
        proof = false;
        return current;
      },
    });
    await assert.rejects(wrapped.provider.models({}), { code: 'upstream_error' });
    await assert.rejects(wrapped.provider.models({}), { code: 'upstream_error' });
    assert.equal(wrapped.chatError('cached', true), 'invalid_request');
  }
});

test('invalidates immediately on refresh and never restores a failed catalog', async () => {
  const gate = deferred();
  let current = catalogMap(['m1']);
  let useGate = false;
  const { wrapped } = wrappedFor({
    catalog() {
      return useGate ? gate.promise : current;
    },
  });
  await wrapped.provider.models({ name: 'Qoder' });
  assert.equal(wrapped.chatError('m1', true), null);
  assert.equal(wrapped.chatError('m1', false), 'invalid_request');
  assert.equal(wrapped.chatError('other', true), 'invalid_request');

  useGate = true;
  const refreshed = wrapped.provider.models({ name: 'Qoder' });
  assert.equal(wrapped.chatError('m1', true), 'invalid_request');
  gate.reject(new Error('secret upstream failure'));
  await assert.rejects(refreshed, (error) => {
    assert.equal(error.code, 'upstream_error');
    assert.ok(!error.message.includes('secret'));
    return true;
  });
  assert.equal(wrapped.chatError('m1', true), 'invalid_request');

  useGate = false;
  current = catalogMap(['m2']);
  await wrapped.provider.models({ name: 'Qoder' });
  assert.equal(wrapped.chatError('m1', true), 'invalid_request');
  assert.equal(wrapped.chatError('m2', true), null);
});

test('allows one active catalog operation and rejects reentry', async () => {
  const gate = deferred();
  let calls = 0;
  const { wrapped, calls: recorded } = wrappedFor({
    catalog() {
      calls += 1;
      return calls === 1 ? gate.promise : catalogMap(['m2']);
    },
  });
  const first = wrapped.provider.models({ name: 'Qoder' });
  const second = wrapped.provider.models({ name: 'Qoder' });
  await assert.rejects(second, (error) => error.code === 'busy');
  await flush();
  assert.equal(recorded.models.length, 1);
  assert.equal(wrapped.chatError('m1', true), 'invalid_request');

  gate.resolve(catalogMap(['m1']));
  assert.deepEqual(await first, [{ id: 'm1', name: 'Model m1' }]);
  assert.equal(recorded.models.length, 1);
  assert.equal(wrapped.chatError('m1', true), null);
  await flush();
  assert.equal(recorded.models.length, 1);

  assert.deepEqual(await wrapped.provider.models({ name: 'Qoder' }), [
    { id: 'm2', name: 'Model m2' },
  ]);
  assert.equal(recorded.models.length, 2);
  assert.equal(wrapped.chatError('m1', true), 'invalid_request');
  assert.equal(wrapped.chatError('m2', true), null);
});

test('rechecks expiry before, during and after asynchronous work', async () => {
  const realNow = Date.now;
  let now = realNow();
  Date.now = () => now;
  try {
    const before = wrappedFor({ result: browser({ expires: now + 1000 }) });
    now += 2000;
    assert.equal(before.wrapped.chatError('m1', true), 'not_logged_in');
    await assert.rejects(
      () => before.wrapped.provider.models({ name: 'Qoder' }),
      (error) => error.code === 'not_logged_in',
    );
    assert.equal(before.calls.models.length, 0);
    await assert.rejects(
      () => before.wrapped.auth.loader(async () => null),
      (error) => error.code === 'not_logged_in',
    );
    assert.equal(before.calls.loaders.length, 0);

    now = realNow();
    const gate = deferred();
    let confirms = 0;
    const during = wrappedFor({
      result: browser({ expires: now + 1000 }),
      catalog: () => gate.promise,
      catalogConfirmed() {
        confirms += 1;
        return true;
      },
    });
    const pending = during.wrapped.provider.models({ name: 'Qoder' });
    assert.equal(during.calls.models.length, 1);
    now += 2000;
    gate.resolve(catalogMap(['m1']));
    await assert.rejects(pending, (error) => error.code === 'not_logged_in');
    assert.equal(confirms, 0);
    assert.equal(during.wrapped.chatError('m1', true), 'not_logged_in');

    now = realNow();
    let afterConfirms = 0;
    const after = wrappedFor({
      result: browser({ expires: now + 1000 }),
      catalogConfirmed() {
        afterConfirms += 1;
        now += 2000;
        return true;
      },
    });
    await assert.rejects(
      () => after.wrapped.provider.models({ name: 'Qoder' }),
      (error) => error.code === 'not_logged_in',
    );
    assert.equal(afterConfirms, 1);
    assert.equal(after.wrapped.chatError('m1', true), 'not_logged_in');
  } finally {
    Date.now = realNow;
  }
});

test('sanitizes hook failures without leaking authorization material', async () => {
  const result = browser();
  const harness = makeHooks({
    catalog() {
      throw new Error(`secret ${result.access} ${result.refresh}`);
    },
    loader() {
      return Promise.reject(new Error(`secret ${result.access}`));
    },
  });
  const wrapped = createAccountPluginHooks(harness.hooks, 'qoder', accountWith(result));
  await assert.rejects(
    () => wrapped.provider.models({ name: 'Qoder' }),
    (error) => {
      assert.equal(error.code, 'upstream_error');
      assert.ok(!error.message.includes('secret'));
      assert.ok(!error.message.includes(result.access));
      assert.ok(!error.message.includes(result.refresh));
      return true;
    },
  );
  await assert.rejects(
    () => wrapped.auth.loader(async () => null),
    (error) => {
      assert.equal(error.code, 'not_logged_in');
      assert.ok(!error.message.includes('secret'));
      assert.ok(!error.message.includes(result.access));
      return true;
    },
  );
});
