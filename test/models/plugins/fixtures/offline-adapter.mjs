// Offline v2 test host adapter. This file is self-contained, uses only Node
// built-ins, and may be passed as host.mjs to the offline sandbox. It loads
// only the reviewed package factories or the self-written fixture, disables
// real fetch before plugin code runs, and keeps all credentials synthetic.

import { createHash } from 'node:crypto';
import { lstatSync, readFileSync, realpathSync } from 'node:fs';
import { isAbsolute, join, sep } from 'node:path';
import { pathToFileURL } from 'node:url';

const PROTOCOL = 'baocode-model-plugin';
const VERSION = 2;
const PACKAGE = '@magpie-community/opencode-qoder-auth';
const FIXTURE_PACKAGE = '@baocode-fixture/offline-adapter-plugin';
const REAL_PINS = Object.freeze({
  '0.2.108': Object.freeze({
    index: '07cbd95565d6286d24c1472971c00bb67609a4aa9a8b46b5f3ecd40f15eb5aed',
    entry: '56b757ca6f603867172f1270a3e21f180b5530c56438f522e13400c70b5310cd',
  }),
  '0.2.109': Object.freeze({
    index: '759d92627e66cd3d2af368e2f238a8d563f536453099a421c9ca9a3e236e6164',
    entry: '56b757ca6f603867172f1270a3e21f180b5530c56438f522e13400c70b5310cd',
  }),
});
const FIXTURE_PINS = Object.freeze({
  index: '8b0b9e4e97aee345d8d2473d829fb3108a6884fc885d1fb72de0af5cae1f2505',
  entry: 'd0a8235fcc40e7381d042b340c1be79d2b53b1bde97c1c7f2ea58c871793eafe',
});
const SUPPORTED_VERSIONS = new Set(['0.2.108', '0.2.109']);
const ENTRY = 'opencode.mjs';
const ALLOWED_MAIN = new Set([ENTRY, `./${ENTRY}`]);
const FACTORIES = Object.freeze({
  qoder: 'QoderAuthPlugin',
  'qoder-cn': 'QoderCNAuthPlugin',
});
const SITES = Object.freeze({
  qoder: {
    webHost: 'qoder.com',
    openapi: 'https://openapi.qoder.sh',
    clientId: '732aef47-9cf2-46a2-95fe-4cebb5d0d1fa',
  },
  'qoder-cn': {
    webHost: 'qoder.cn',
    openapi: 'https://openapi.qoder.com.cn',
    clientId: 'e883ade2-e6e3-4d6d-adf7-f92ceff5fdcb',
  },
});

const DEVICE_TOKEN = 'synthetic-device-token-1';
const DEVICE_REFRESH = 'synthetic-device-refresh-1';
const DEVICE_UID = 'synthetic-device-user';
const CHAT_REFRESH = 'synthetic-chat-refresh-1';
const FIXTURE_PAT = 'pt-fixture-offline-pat-1';
const CATALOG_FIXTURE_URL = 'https://fixture.invalid/catalog';
const FELL_BACK = Symbol.for('magpie.fellBack');

const HEX_ID = /^[0-9a-f]{32}$/;
const DIGEST_RE = /^[0-9a-f]{64}$/;
const VERSION_RE = /^(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)$/;
const UID_RE = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/;
const TOKEN_RE = /^synthetic-[A-Za-z0-9][A-Za-z0-9._-]{0,199}$/;
const MODEL_ID_RE = /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/;
const CHALLENGE_RE = /^[A-Za-z0-9_-]{43}$/;
const VERIFIER_RE = /^[A-Za-z0-9_-]{43,128}$/;
const SIMPLE_ID_RE = /^[A-Za-z0-9._-]{8,128}$/;
const UUID_RE =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const CONTROL_RE = /[\x00-\x1f\x7f]/;
const MAX_EPOCH = 8640000000000000;
const MAX_MODELS = 64;
const MIN_FRAME = 1024;
const MAX_FRAME = 256 * 1024;
const INITIAL_MAX = 64 * 1024;
const MAX_POLLS = 16;
const MAX_POLL_INTERVAL = 60_000;
const PROTOCOL_TIMEOUT_MS = 1_000;
const MAX_MANIFEST_BYTES = 64 * 1024;
const MAX_ENTRY_BYTES = 64 * 1024;
const MAX_INDEX_BYTES = 4 * 1024 * 1024;

const BASE_KEYS = [
  'type',
  'id',
  'protocol',
  'protocolVersion',
  'site',
  'package',
  'packageVersion',
  'packageDigest',
  'purpose',
  'generation',
  'maxFrameBytes',
];
const AUTH_KEYS = new Set([...BASE_KEYS, 'maxPolls', 'pollIntervalMillis']);
const PAT_KEYS = new Set(BASE_KEYS);
const CATALOG_KEYS = new Set(BASE_KEYS);
const RESPONSE_KEYS = new Set(['type', 'id', 'seq', 'data']);
const ERROR_KEYS = new Set(['type', 'id', 'code']);
const POLL_DATA_KEYS = new Set(['status']);
const EXCHANGE_DATA_KEYS = new Set(['uid', 'expiresAtMillis', 'syntheticToken']);
const IDENTITY_DATA_KEYS = new Set(['uid', 'label']);
const CATALOG_DATA_KEYS = new Set(['models']);
const MODEL_KEYS = new Set(['id', 'name']);
const ALLOWED_INIT_KEYS = new Set(['method', 'headers', 'body', 'signal']);
const POLL_QUERY_KEYS = ['nonce', 'verifier', 'challenge_method'];
const AUTHORIZE_QUERY_KEYS = [
  'challenge',
  'challenge_method',
  'nonce',
  'machine_id',
  'client_id',
];

const protocolStdout = process.stdout.write.bind(process.stdout);
process.stdout.write = () => true;
process.stderr.write = () => true;
for (const level of ['log', 'info', 'debug', 'warn', 'error', 'trace']) {
  console[level] = () => {};
}
process.on('uncaughtException', () => process.exit(1));
process.on('unhandledRejection', () => process.exit(1));

const resolvePath =
  process.platform === 'win32' ? realpathSync.native : realpathSync;
const decoder = new TextDecoder('utf-8', { fatal: true });
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

const isObject = (value) =>
  value !== null && typeof value === 'object' && !Array.isArray(value);
const hasExactKeys = (value, keys) =>
  isObject(value) &&
  Object.keys(value).length === keys.size &&
  Object.keys(value).every((key) => keys.has(key));

class HostError extends Error {
  constructor(code) {
    super(code);
    this.code = code;
  }
}

let packageDirArg = '';
let versionArg = '';
let siteArg = '';
let hello = null;
let hooks = null;
let pluginConfig = null;
let packageIsFixture = false;
let inboundMax = INITIAL_MAX;
let partial = Buffer.alloc(0);
let nextSeq = 0;
let waiter = null;
let ready = false;
let done = false;
let stopping = false;
let fetchHandler = async () => {
  throw new Error('offline');
};

globalThis.fetch = (input, init) => fetchHandler(input, init);

function currentId() {
  return hello?.id ?? '';
}

function fail(id, code) {
  if (stopping) return;
  stopping = true;
  const frame = { type: 'error', id: typeof id === 'string' ? id : '', code };
  const buffer = Buffer.from(`${JSON.stringify(frame)}\n`, 'utf8');
  const timer = setTimeout(
    () => process.exit(1),
    PROTOCOL_TIMEOUT_MS,
  );
  if (typeof timer.unref === 'function') timer.unref();
  if (waiter) {
    const pending = waiter;
    waiter = null;
    pending.reject(new HostError(code));
  }
  try {
    protocolStdout(buffer, () => process.exit(1));
  } catch {
    process.exit(1);
  }
}

function writeFrame(frame) {
  const text = JSON.stringify(frame);
  if (Buffer.byteLength(text, 'utf8') > inboundMax) {
    throw new HostError('too_large');
  }
  protocolStdout(`${text}\n`);
}

function sendComplete(result) {
  const frame = {
    type: 'complete',
    id: hello.id,
    seq: ++nextSeq,
    result,
  };
  writeFrame(frame);
  done = true;
}

function requestFrame(op) {
  if (stopping || done || waiter) {
    throw new HostError('invalid_message');
  }
  const seq = ++nextSeq;
  const promise = new Promise((resolve, reject) => {
    waiter = { seq, resolve, reject };
  });
  try {
    writeFrame({ type: 'request', id: hello.id, seq, op });
  } catch (error) {
    waiter = null;
    throw error;
  }
  return promise;
}

function packagePolicy(name, version) {
  if (!SUPPORTED_VERSIONS.has(version)) return null;
  if (name === FIXTURE_PACKAGE) {
    return { fixture: true, ...FIXTURE_PINS };
  }
  if (name === PACKAGE && Object.hasOwn(REAL_PINS, version)) {
    return { fixture: false, ...REAL_PINS[version] };
  }
  return null;
}

function readPinnedFile(dirReal, prefix, name, maxBytes) {
  const path = join(dirReal, name);
  const stat = lstatSync(path);
  if (!stat.isFile() || stat.size > maxBytes) {
    throw new HostError('invalid_handshake');
  }
  if (!resolvePath(path).startsWith(prefix)) {
    throw new HostError('invalid_handshake');
  }
  return readFileSync(path);
}

function sha256Hex(bytes) {
  return createHash('sha256').update(bytes).digest('hex');
}

async function loadPlugin() {
  let entryPath;
  try {
    if (!isAbsolute(packageDirArg)) {
      throw new HostError('invalid_handshake');
    }
    if (!lstatSync(packageDirArg).isDirectory()) {
      throw new HostError('invalid_handshake');
    }
    const dirReal = resolvePath(packageDirArg);
    const prefix = dirReal.endsWith(sep) ? dirReal : `${dirReal}${sep}`;
    let manifest;
    try {
      manifest = JSON.parse(
        readPinnedFile(
          dirReal,
          prefix,
          'package.json',
          MAX_MANIFEST_BYTES,
        ).toString('utf8'),
      );
    } catch (error) {
      if (error instanceof HostError) throw error;
      throw new HostError('invalid_handshake');
    }
    if (
      !isObject(manifest) ||
      manifest.name !== hello.package ||
      manifest.version !== hello.packageVersion ||
      !ALLOWED_MAIN.has(manifest.main)
    ) {
      throw new HostError('invalid_handshake');
    }
    const policy = packagePolicy(manifest.name, manifest.version);
    if (!policy) throw new HostError('invalid_handshake');
    const entryBytes = readPinnedFile(
      dirReal,
      prefix,
      ENTRY,
      MAX_ENTRY_BYTES,
    );
    const indexBytes = readPinnedFile(
      dirReal,
      prefix,
      'index.mjs',
      MAX_INDEX_BYTES,
    );
    if (
      sha256Hex(entryBytes) !== policy.entry ||
      sha256Hex(indexBytes) !== policy.index
    ) {
      throw new HostError('invalid_handshake');
    }
    entryPath = join(dirReal, ENTRY);
  } catch (error) {
    if (error instanceof HostError) throw error;
    throw new HostError('invalid_handshake');
  }

  let module;
  try {
    module = await import(pathToFileURL(entryPath).href);
  } catch {
    throw new HostError('invalid_handshake');
  }
  const factory = module ? module[FACTORIES[siteArg]] : null;
  if (typeof factory !== 'function') {
    throw new HostError('invalid_handshake');
  }
  let instance;
  try {
    instance = await factory({});
  } catch {
    throw new HostError('invalid_handshake');
  }
  if (!isObject(instance)) {
    throw new HostError('invalid_handshake');
  }
  if (
    hello.purpose === 'simulated-auth' ||
    hello.purpose === 'simulated-pat'
  ) {
    if (!isObject(instance.auth) || !Array.isArray(instance.auth.methods)) {
      throw new HostError('invalid_handshake');
    }
  } else if (
    !isObject(instance.provider) ||
    typeof instance.provider.models !== 'function'
  ) {
    throw new HostError('invalid_handshake');
  }
  const config = { provider: { [siteArg]: {} } };
  if (typeof instance.config === 'function') {
    try {
      await instance.config(config);
    } catch {
      throw new HostError('invalid_handshake');
    }
  }
  hooks = instance;
  pluginConfig = config;
}

function selectAuthMethod(auth, matches) {
  const methods = auth?.methods;
  if (!Array.isArray(methods)) throw new HostError('unavailable');
  const candidates = methods.filter((method) => {
    if (
      !isObject(method) ||
      method.type !== 'oauth' ||
      typeof method.authorize !== 'function' ||
      typeof method.label !== 'string' ||
      method.label.trim().length === 0 ||
      CONTROL_RE.test(method.label)
    ) {
      return false;
    }
    return matches(method.prompts);
  });
  if (candidates.length !== 1) throw new HostError('unavailable');
  return candidates[0];
}

function selectBrowserMethod(auth) {
  return selectAuthMethod(
    auth,
    (prompts) =>
      prompts === undefined ||
      (Array.isArray(prompts) && prompts.length === 0),
  );
}

function selectPatMethod(auth) {
  return selectAuthMethod(
    auth,
    (prompts) =>
      Array.isArray(prompts) &&
      prompts.length === 1 &&
      isObject(prompts[0]) &&
      prompts[0].type === 'password' &&
      prompts[0].key === 'pat',
  );
}

function validatePatAuthorizeUrl(value, site) {
  const spec = SITES[site];
  if (typeof value !== 'string' || value.length > 2048) {
    throw new HostError('invalid_message');
  }
  let url;
  try {
    url = new URL(value);
  } catch {
    throw new HostError('invalid_message');
  }
  if (
    url.protocol !== 'https:' ||
    url.username !== '' ||
    url.password !== '' ||
    url.port !== '' ||
    url.hash !== '' ||
    url.search !== '' ||
    url.hostname !== spec.webHost ||
    url.pathname !== '/account/integrations'
  ) {
    throw new HostError('invalid_message');
  }
}

function validateAuthorizeUrl(value, site) {
  const spec = SITES[site];
  if (typeof value !== 'string' || value.length > 2048) {
    throw new HostError('invalid_message');
  }
  let url;
  try {
    url = new URL(value);
  } catch {
    throw new HostError('invalid_message');
  }
  if (
    url.protocol !== 'https:' ||
    url.username !== '' ||
    url.password !== '' ||
    url.port !== '' ||
    url.hash !== '' ||
    url.hostname !== spec.webHost ||
    url.pathname !== '/device/selectAccounts'
  ) {
    throw new HostError('invalid_message');
  }
  const seen = new Set();
  let challenge = '';
  let nonce = '';
  let clientId = '';
  let machineId = '';
  for (const [key, val] of url.searchParams) {
    if (
      !AUTHORIZE_QUERY_KEYS.includes(key) ||
      seen.has(key) ||
      val.length === 0 ||
      val.length > 256
    ) {
      throw new HostError('invalid_message');
    }
    seen.add(key);
    if (key === 'challenge') challenge = val;
    if (key === 'nonce') nonce = val;
    if (key === 'client_id') clientId = val;
    if (key === 'machine_id') machineId = val;
  }
  if (
    seen.size !== AUTHORIZE_QUERY_KEYS.length ||
    url.searchParams.get('challenge_method') !== 'S256' ||
    !CHALLENGE_RE.test(challenge) ||
    !SIMPLE_ID_RE.test(nonce) ||
    !SIMPLE_ID_RE.test(machineId) ||
    clientId !== spec.clientId
  ) {
    throw new HostError('invalid_message');
  }
  return { challenge, nonce, clientId, machineId };
}

function parseInit(init) {
  if (init === undefined) {
    return { method: 'GET', headers: new Map(), body: undefined };
  }
  if (!isObject(init)) throw new HostError('invalid_message');
  for (const key of Object.keys(init)) {
    if (!ALLOWED_INIT_KEYS.has(key)) {
      throw new HostError('invalid_message');
    }
  }
  const rawMethod = init.method === undefined ? 'GET' : init.method;
  if (rawMethod !== 'GET' && rawMethod !== 'POST') {
    throw new HostError('invalid_message');
  }
  let headers = new Map();
  if (init.headers !== undefined && init.headers !== null) {
    if (typeof Headers !== 'undefined' && init.headers instanceof Headers) {
      headers = new Map();
      for (const [key, value] of init.headers) {
        headers.set(key.toLowerCase(), value);
      }
    } else if (isObject(init.headers)) {
      for (const [key, value] of Object.entries(init.headers)) {
        if (typeof value !== 'string') {
          throw new HostError('invalid_message');
        }
        headers.set(key.toLowerCase(), value);
      }
    } else {
      throw new HostError('invalid_message');
    }
  }
  const body = init.body === null ? undefined : init.body;
  if (body !== undefined && typeof body !== 'string') {
    throw new HostError('invalid_message');
  }
  if (body !== undefined && body.length > 1024) {
    throw new HostError('invalid_message');
  }
  return { method: rawMethod, headers, body };
}

function checkSearch(url, expectedKeys) {
  const seen = new Set();
  for (const [key, value] of url.searchParams) {
    if (
      !expectedKeys.includes(key) ||
      seen.has(key) ||
      value.length === 0 ||
      value.length > 256
    ) {
      throw new HostError('invalid_message');
    }
    seen.add(key);
  }
  if (seen.size !== expectedKeys.length) {
    throw new HostError('invalid_message');
  }
}

function checkOpenApiUrl(url, site, path) {
  if (
    url.protocol !== 'https:' ||
    url.origin !== SITES[site].openapi ||
    url.username !== '' ||
    url.password !== '' ||
    url.port !== '' ||
    url.hash !== '' ||
    url.pathname !== path
  ) {
    throw new HostError('invalid_message');
  }
}

function checkHeaders(headers, expected) {
  if (headers.size !== expected.size) {
    throw new HostError('invalid_message');
  }
  for (const [key, value] of expected) {
    if (headers.get(key) !== value) {
      throw new HostError('invalid_message');
    }
  }
}

function validLabel(value) {
  return (
    typeof value === 'string' &&
    value.trim().length > 0 &&
    value.length <= 128 &&
    !CONTROL_RE.test(value) &&
    Buffer.byteLength(value, 'utf8') <= 512
  );
}

function validateExchangeData(data) {
  if (
    !hasExactKeys(data, EXCHANGE_DATA_KEYS) ||
    typeof data.uid !== 'string' ||
    !UID_RE.test(data.uid) ||
    !Number.isInteger(data.expiresAtMillis) ||
    data.expiresAtMillis <= 0 ||
    data.expiresAtMillis > MAX_EPOCH ||
    typeof data.syntheticToken !== 'string' ||
    !TOKEN_RE.test(data.syntheticToken)
  ) {
    throw new HostError('invalid_message');
  }
}

function validateIdentityData(data, session) {
  if (
    !hasExactKeys(data, IDENTITY_DATA_KEYS) ||
    typeof data.uid !== 'string' ||
    data.uid !== session.uid ||
    !validLabel(data.label)
  ) {
    throw new HostError('invalid_message');
  }
}

function validateCatalogData(data) {
  if (
    !hasExactKeys(data, CATALOG_DATA_KEYS) ||
    !Array.isArray(data.models) ||
    data.models.length > MAX_MODELS
  ) {
    throw new HostError('invalid_message');
  }
  const seen = new Set();
  for (const model of data.models) {
    if (
      !hasExactKeys(model, MODEL_KEYS) ||
      typeof model.id !== 'string' ||
      typeof model.name !== 'string' ||
      !MODEL_ID_RE.test(model.id) ||
      !validLabel(model.name) ||
      seen.has(model.id)
    ) {
      throw new HostError('invalid_message');
    }
    seen.add(model.id);
  }
}

function createSiteFetch(site, routes) {
  const spec = SITES[site];
  return async (input, init) => {
    try {
      let url;
      if (input instanceof URL) {
        url = input;
      } else if (typeof input === 'string') {
        url = new URL(input);
      } else {
        throw new HostError('invalid_message');
      }
      if (url.origin !== spec.openapi) {
        throw new HostError('invalid_message');
      }
      const route = routes[url.pathname];
      if (!route) throw new HostError('invalid_message');
      return await route(url, parseInit(init));
    } catch (error) {
      const failure =
        error instanceof HostError
          ? error
          : new HostError('invalid_message');
      if (!stopping) fail(currentId(), failure.code);
      throw failure;
    }
  };
}

function createAuthFetch(site, helloFrame, state) {
  const poll = async (url, req) => {
    if (state.stage !== 'polling') throw new HostError('invalid_message');
    checkOpenApiUrl(url, site, '/api/v1/deviceToken/poll');
    checkSearch(url, POLL_QUERY_KEYS);
    if (req.method !== 'GET' || req.body !== undefined) {
      throw new HostError('invalid_message');
    }
    checkHeaders(
      req.headers,
      new Map([['accept', 'application/json']]),
    );
    const nonce = url.searchParams.get('nonce') ?? '';
    const verifier = url.searchParams.get('verifier') ?? '';
    if (
      nonce !== state.nonce ||
      url.searchParams.get('challenge_method') !== 'S256' ||
      !VERIFIER_RE.test(verifier) ||
      createHash('sha256').update(verifier).digest('base64url') !==
        state.challenge
    ) {
      throw new HostError('invalid_message');
    }
    if (state.pollCount >= helloFrame.maxPolls) {
      throw new HostError('expired');
    }
    if (state.pollCount > 0) {
      const elapsed = Date.now() - state.lastPollAt;
      const wait = helloFrame.pollIntervalMillis + 2 - elapsed;
      if (wait > 0) await sleep(wait);
    }
    state.pollCount += 1;
    state.lastPollAt = Date.now();
    const data = await requestFrame('auth.poll');
    if (stopping) throw new HostError('unavailable');
    if (!hasExactKeys(data, POLL_DATA_KEYS) || typeof data.status !== 'string') {
      throw new HostError('invalid_message');
    }
    if (data.status === 'pending') {
      if (state.pollCount >= helloFrame.maxPolls) {
        throw new HostError('expired');
      }
      return Response.json({}, { status: 200 });
    }
    if (data.status === 'approved') {
      state.stage = 'approved';
      return Response.json(
        {
          token: DEVICE_TOKEN,
          refresh_token: DEVICE_REFRESH,
          user_id: DEVICE_UID,
          expires_in: 3600,
        },
        { status: 200 },
      );
    }
    if (data.status === 'denied') throw new HostError('denied');
    if (data.status === 'expired') throw new HostError('expired');
    throw new HostError('invalid_message');
  };

  const exchange = async (url, req) => {
    if (state.stage !== 'approved' || state.exchanged) {
      throw new HostError('invalid_message');
    }
    checkOpenApiUrl(url, site, '/api/v1/me/jobToken');
    checkSearch(url, []);
    if (req.method !== 'POST' || typeof req.body !== 'string') {
      throw new HostError('invalid_message');
    }
    checkHeaders(
      req.headers,
      new Map([
        ['accept', 'application/json'],
        ['content-type', 'application/json'],
        ['authorization', `Bearer ${DEVICE_TOKEN}`],
      ]),
    );
    let body;
    try {
      body = JSON.parse(req.body);
    } catch {
      throw new HostError('invalid_message');
    }
    if (
      !hasExactKeys(body, new Set(['clientId'])) ||
      body.clientId !== state.clientId
    ) {
      throw new HostError('invalid_message');
    }
    state.exchanged = true;
    const data = await requestFrame('auth.exchange');
    if (stopping) throw new HostError('unavailable');
    validateExchangeData(data);
    state.session = {
      uid: data.uid,
      expiresAtMillis: data.expiresAtMillis,
      syntheticToken: data.syntheticToken,
    };
    state.stage = 'exchanged';
    return Response.json(
      {
        token: state.session.syntheticToken,
        refresh_token: CHAT_REFRESH,
        expire_time: state.session.expiresAtMillis,
      },
      { status: 200 },
    );
  };

  const identity = async (url, req) => {
    if (state.stage !== 'exchanged' || state.identity) {
      throw new HostError('invalid_message');
    }
    checkOpenApiUrl(url, site, '/api/v1/userinfo');
    checkSearch(url, []);
    if (req.method !== 'GET' || req.body !== undefined) {
      throw new HostError('invalid_message');
    }
    checkHeaders(
      req.headers,
      new Map([
        ['accept', 'application/json'],
        ['authorization', `Bearer ${DEVICE_TOKEN}`],
      ]),
    );
    const data = await requestFrame('auth.identity');
    if (stopping) throw new HostError('unavailable');
    validateIdentityData(data, state.session);
    state.identity = { uid: data.uid, label: data.label };
    state.stage = 'identity';
    return Response.json(
      {
        id: state.identity.uid,
        user_id: state.identity.uid,
        uid: state.identity.uid,
        name: state.identity.label,
        email: '',
      },
      { status: 200 },
    );
  };

  return createSiteFetch(site, {
    '/api/v1/deviceToken/poll': poll,
    '/api/v1/me/jobToken': exchange,
    '/api/v1/userinfo': identity,
  });
}

function createPatFetch(site, state) {
  const exchange = async (url, req) => {
    if (state.stage !== 'patStart') throw new HostError('invalid_message');
    checkOpenApiUrl(url, site, '/api/v1/jobToken/exchange');
    checkSearch(url, []);
    if (req.method !== 'POST' || typeof req.body !== 'string') {
      throw new HostError('invalid_message');
    }
    const expectedHeaders = new Map([
      ['accept', 'application/json'],
      ['content-type', 'application/json'],
    ]);
    if (req.headers.has('authorization')) {
      expectedHeaders.set('authorization', `Bearer ${FIXTURE_PAT}`);
    }
    checkHeaders(req.headers, expectedHeaders);
    let body;
    try {
      body = JSON.parse(req.body);
    } catch {
      throw new HostError('invalid_message');
    }
    if (
      !hasExactKeys(body, new Set(['personal_token'])) ||
      body.personal_token !== FIXTURE_PAT
    ) {
      throw new HostError('invalid_message');
    }
    state.stage = 'patExchanging';
    const data = await requestFrame('auth.exchange');
    if (stopping) throw new HostError('unavailable');
    validateExchangeData(data);
    state.session = {
      uid: data.uid,
      expiresAtMillis: data.expiresAtMillis,
      syntheticToken: data.syntheticToken,
    };
    state.stage = 'patExchanged';
    return Response.json(
      {
        token: state.session.syntheticToken,
        refresh_token: CHAT_REFRESH,
        expires_at: state.session.expiresAtMillis,
      },
      { status: 200 },
    );
  };

  const identity = async (url, req) => {
    if (state.stage !== 'patExchanged' || state.identity) {
      throw new HostError('invalid_message');
    }
    checkOpenApiUrl(url, site, '/api/v1/userinfo');
    checkSearch(url, []);
    if (req.method !== 'GET' || req.body !== undefined) {
      throw new HostError('invalid_message');
    }
    checkHeaders(
      req.headers,
      new Map([
        ['accept', 'application/json'],
        ['authorization', `Bearer ${state.session.syntheticToken}`],
      ]),
    );
    state.stage = 'patIdentifying';
    const data = await requestFrame('auth.identity');
    if (stopping) throw new HostError('unavailable');
    validateIdentityData(data, state.session);
    state.identity = { uid: data.uid, label: data.label };
    state.stage = 'patIdentity';
    return Response.json(
      {
        id: state.identity.uid,
        user_id: state.identity.uid,
        uid: state.identity.uid,
        name: state.identity.label,
        email: '',
      },
      { status: 200 },
    );
  };

  return createSiteFetch(site, {
    '/api/v1/jobToken/exchange': exchange,
    '/api/v1/userinfo': identity,
  });
}

function validateAuthResult(value, state) {
  if (
    !isObject(value) ||
    state.stage !== 'identity' ||
    !state.session ||
    !state.identity ||
    value.type !== 'success' ||
    value.access !== state.session.syntheticToken ||
    value.refresh !== CHAT_REFRESH ||
    value.expires !== state.session.expiresAtMillis ||
    value.uid !== DEVICE_UID ||
    value.email !== '' ||
    value.name !== state.identity.label ||
    typeof value.machineId !== 'string' ||
    !UUID_RE.test(value.machineId) ||
    value.machineId !== state.machineId ||
    value.deviceToken !== DEVICE_TOKEN ||
    value.deviceRefresh !== DEVICE_REFRESH
  ) {
    throw new HostError('invalid_message');
  }
}

async function runAuth() {
  const method = selectBrowserMethod(hooks.auth);
  let started;
  try {
    started = await method.authorize();
  } catch (error) {
    if (error instanceof HostError) throw error;
    throw new HostError('unavailable');
  }
  if (
    !isObject(started) ||
    started.method !== 'auto' ||
    typeof started.callback !== 'function'
  ) {
    throw new HostError('invalid_message');
  }
  const parsed = validateAuthorizeUrl(started.url, siteArg);
  const state = {
    stage: 'polling',
    nonce: parsed.nonce,
    challenge: parsed.challenge,
    clientId: parsed.clientId,
    machineId: parsed.machineId,
    pollCount: 0,
    lastPollAt: 0,
    exchanged: false,
    session: null,
    identity: null,
  };
  fetchHandler = createAuthFetch(siteArg, hello, state);
  let result;
  try {
    result = await started.callback();
  } catch (error) {
    if (stopping) return;
    if (error instanceof HostError) throw error;
    throw new HostError('unavailable');
  }
  if (stopping) return;
  validateAuthResult(result, state);
  sendComplete({
    uid: state.session.uid,
    expiresAtMillis: state.session.expiresAtMillis,
    syntheticToken: state.session.syntheticToken,
    identity: { uid: state.identity.uid, label: state.identity.label },
  });
}

function validatePatAuthResult(value, state) {
  if (
    !isObject(value) ||
    state.stage !== 'patIdentity' ||
    !state.session ||
    !state.identity ||
    value.type !== 'success' ||
    value.access !== state.session.syntheticToken ||
    value.refresh !== CHAT_REFRESH ||
    value.expires !== state.session.expiresAtMillis ||
    value.uid !== state.identity.uid ||
    typeof value.machineId !== 'string' ||
    !UUID_RE.test(value.machineId) ||
    value.patAuth !== true ||
    value.pat !== FIXTURE_PAT ||
    value.deviceToken !== '' ||
    value.deviceRefresh !== ''
  ) {
    throw new HostError('invalid_message');
  }
}

async function runPat() {
  const method = selectPatMethod(hooks.auth);
  let started;
  try {
    started = await method.authorize({ pat: FIXTURE_PAT });
  } catch (error) {
    if (error instanceof HostError) throw error;
    throw new HostError('unavailable');
  }
  if (
    !isObject(started) ||
    started.method !== 'auto' ||
    typeof started.callback !== 'function'
  ) {
    throw new HostError('invalid_message');
  }
  validatePatAuthorizeUrl(started.url, siteArg);
  const state = { stage: 'patStart', session: null, identity: null };
  fetchHandler = createPatFetch(siteArg, state);
  let result;
  try {
    result = await started.callback();
  } catch (error) {
    if (stopping) return;
    if (error instanceof HostError) throw error;
    throw new HostError('unavailable');
  }
  if (stopping) return;
  validatePatAuthResult(result, state);
  sendComplete({
    uid: state.session.uid,
    expiresAtMillis: state.session.expiresAtMillis,
    syntheticToken: state.session.syntheticToken,
    identity: { uid: state.identity.uid, label: state.identity.label },
  });
}

function syntheticCatalogAuth() {
  return {
    type: 'oauth',
    access: 'synthetic-catalog-token-1',
    refresh: 'synthetic-catalog-refresh-1',
    expires: Date.now() + 24 * 60 * 60 * 1000,
    uid: 'synthetic-catalog-user',
    machineId: 'synthetic-catalog-machine',
    deviceToken: 'synthetic-catalog-device-1',
    deviceRefresh: 'synthetic-catalog-device-refresh-1',
  };
}

function createFixtureCatalogFetch(models) {
  return async (input, init) => {
    try {
      let url;
      if (input instanceof URL) {
        url = input;
      } else if (typeof input === 'string') {
        url = new URL(input);
      } else {
        throw new HostError('invalid_message');
      }
      const req = parseInit(init);
      if (
        url.href !== CATALOG_FIXTURE_URL ||
        req.method !== 'GET' ||
        req.body !== undefined
      ) {
        throw new HostError('invalid_message');
      }
      checkHeaders(
        req.headers,
        new Map([['accept', 'application/json']]),
      );
      return Response.json({
        models: models.map((model) => ({
          id: model.id,
          name: model.name,
        })),
      });
    } catch (error) {
      const failure =
        error instanceof HostError
          ? error
          : new HostError('invalid_message');
      if (!stopping) fail(currentId(), failure.code);
      throw failure;
    }
  };
}

function isCatalogFallback(result, providerInput, emptyModels) {
  if (
    result === null ||
    result === undefined ||
    result === emptyModels ||
    result === providerInput
  ) {
    return true;
  }
  return (
    isObject(result) &&
    Object.prototype.hasOwnProperty.call(result, FELL_BACK)
  );
}

function extractCatalogModels(result, serviceModels) {
  if (!isObject(result)) throw new HostError('invalid_message');
  const entries = [];
  const seen = new Set();
  for (const key of Object.keys(result)) {
    const value = result[key];
    if (
      !isObject(value) ||
      typeof value.id !== 'string' ||
      typeof value.name !== 'string' ||
      value.id !== key ||
      !MODEL_ID_RE.test(value.id) ||
      !validLabel(value.name) ||
      seen.has(value.id)
    ) {
      throw new HostError('invalid_message');
    }
    seen.add(value.id);
    entries.push({ id: value.id, name: value.name });
  }
  if (
    entries.length > MAX_MODELS ||
    entries.length !== serviceModels.length
  ) {
    throw new HostError('invalid_message');
  }
  for (let index = 0; index < entries.length; index += 1) {
    if (
      entries[index].id !== serviceModels[index].id ||
      entries[index].name !== serviceModels[index].name
    ) {
      throw new HostError('invalid_message');
    }
  }
  return entries;
}

async function runCatalog() {
  const data = await requestFrame('catalog');
  validateCatalogData(data);
  const serviceModels = data.models.map((model) => ({
    id: model.id,
    name: model.name,
  }));
  const emptyModels = {};
  const configured =
    pluginConfig &&
    isObject(pluginConfig.provider) &&
    isObject(pluginConfig.provider[siteArg])
      ? pluginConfig.provider[siteArg]
      : {};
  const providerInput = { ...configured, models: emptyModels };
  const auth = syntheticCatalogAuth();
  if (packageIsFixture) {
    fetchHandler = createFixtureCatalogFetch(serviceModels);
  } else {
    fetchHandler = async () => {
      throw new Error('offline');
    };
  }
  let result;
  try {
    result = await hooks.provider.models.call(hooks.provider, providerInput, {
      auth,
    });
  } catch {
    if (stopping) return;
    throw new HostError('catalog_unavailable');
  }
  if (stopping) return;
  if (isCatalogFallback(result, providerInput, emptyModels)) {
    throw new HostError('catalog_unavailable');
  }
  const models = extractCatalogModels(result, serviceModels);
  sendComplete({
    models: models.map((model) => ({ id: model.id, name: model.name })),
  });
}

function onParentFrame(message) {
  if (message.type === 'error') {
    if (
      !hasExactKeys(message, ERROR_KEYS) ||
      message.id !== hello.id ||
      typeof message.code !== 'string'
    ) {
      fail(currentId(), 'invalid_message');
      return;
    }
    stopping = true;
    if (waiter) {
      const pending = waiter;
      waiter = null;
      pending.reject(new HostError(message.code));
    }
    process.exit(1);
  }
  if (
    !hasExactKeys(message, RESPONSE_KEYS) ||
    message.type !== 'response' ||
    message.id !== hello.id ||
    !Number.isInteger(message.seq) ||
    !waiter ||
    message.seq !== waiter.seq ||
    !isObject(message.data)
  ) {
    fail(currentId(), 'invalid_message');
    return;
  }
  const pending = waiter;
  waiter = null;
  pending.resolve(message.data);
}

function onHello(message) {
  const id = typeof message.id === 'string' ? message.id : '';
  if (message.type !== 'hello') {
    fail(id, 'invalid_message');
    return;
  }
  if (message.protocol !== PROTOCOL || message.protocolVersion !== VERSION) {
    fail(id, 'version_mismatch');
    return;
  }
  const keys =
    message.purpose === 'simulated-auth'
      ? AUTH_KEYS
      : message.purpose === 'simulated-pat'
        ? PAT_KEYS
        : message.purpose === 'simulated-catalog'
          ? CATALOG_KEYS
          : null;
  if (!keys || !hasExactKeys(message, keys)) {
    fail(id, 'invalid_handshake');
    return;
  }
  if (!HEX_ID.test(message.id) || !HEX_ID.test(message.generation)) {
    fail(message.id, 'invalid_handshake');
    return;
  }
  if (message.site !== siteArg) {
    fail(message.id, 'site_mismatch');
    return;
  }
  if (
    typeof message.package !== 'string' ||
    typeof message.packageVersion !== 'string' ||
    !VERSION_RE.test(message.packageVersion) ||
    message.packageVersion !== versionArg ||
    typeof message.packageDigest !== 'string' ||
    !DIGEST_RE.test(message.packageDigest) ||
    !Number.isInteger(message.maxFrameBytes) ||
    message.maxFrameBytes < MIN_FRAME ||
    message.maxFrameBytes > MAX_FRAME
  ) {
    fail(message.id, 'invalid_handshake');
    return;
  }
  if (message.purpose === 'simulated-auth') {
    if (
      !Number.isInteger(message.maxPolls) ||
      message.maxPolls < 1 ||
      message.maxPolls > MAX_POLLS ||
      !Number.isInteger(message.pollIntervalMillis) ||
      message.pollIntervalMillis < 1 ||
      message.pollIntervalMillis > MAX_POLL_INTERVAL
    ) {
      fail(message.id, 'invalid_handshake');
      return;
    }
  }
  const policy = packagePolicy(message.package, message.packageVersion);
  if (!policy || message.packageDigest !== policy.index) {
    fail(message.id, 'invalid_handshake');
    return;
  }
  hello = message;
  packageIsFixture = policy.fixture;
  inboundMax = message.maxFrameBytes;
  process.stdin.pause();
  loadPlugin()
    .then(() => {
      if (stopping) return;
      ready = true;
      try {
        writeFrame({
          type: 'ready',
          id: hello.id,
          protocol: PROTOCOL,
          protocolVersion: VERSION,
          site: hello.site,
          package: hello.package,
          packageVersion: hello.packageVersion,
          packageDigest: hello.packageDigest,
          purpose: hello.purpose,
          generation: hello.generation,
        });
      } catch (error) {
        fail(
          hello.id,
          error instanceof HostError ? error.code : 'invalid_handshake',
        );
        return;
      }
      process.stdin.resume();
      const runner =
        hello.purpose === 'simulated-auth'
          ? runAuth
          : hello.purpose === 'simulated-pat'
            ? runPat
            : runCatalog;
      void runner().catch((error) => {
        if (!stopping) {
          fail(
            hello.id,
            error instanceof HostError ? error.code : 'unavailable',
          );
        }
      });
    })
    .catch((error) => {
      if (!stopping) {
        fail(
          hello.id,
          error instanceof HostError ? error.code : 'invalid_handshake',
        );
      }
    });
}

function handleLine(line) {
  let text;
  try {
    text = decoder.decode(line);
  } catch {
    fail(currentId(), 'invalid_message');
    return;
  }
  let message;
  try {
    message = JSON.parse(text);
  } catch {
    fail(currentId(), 'invalid_message');
    return;
  }
  if (!isObject(message)) {
    fail(currentId(), 'invalid_message');
    return;
  }
  if (!hello) {
    onHello(message);
    return;
  }
  if (!ready) {
    fail(hello.id, 'invalid_message');
    return;
  }
  if (done) return;
  onParentFrame(message);
}

function onData(chunk) {
  if (stopping) return;
  let start = 0;
  for (let index = 0; index < chunk.length; index += 1) {
    if (chunk[index] !== 0x0a) continue;
    const segment = chunk.subarray(start, index);
    if (partial.length + segment.length > inboundMax) {
      fail(currentId(), 'too_large');
      return;
    }
    let line =
      partial.length === 0
        ? segment
        : Buffer.concat([partial, segment]);
    partial = Buffer.alloc(0);
    start = index + 1;
    if (line.length > 0 && line[line.length - 1] === 0x0d) {
      line = line.subarray(0, line.length - 1);
    }
    if (line.length === 0) {
      fail(currentId(), 'invalid_message');
      return;
    }
    handleLine(line);
    if (stopping) return;
  }
  if (start < chunk.length) {
    const tail = chunk.subarray(start);
    if (partial.length + tail.length > inboundMax) {
      fail(currentId(), 'too_large');
      return;
    }
    partial =
      partial.length === 0 ? Buffer.from(tail) : Buffer.concat([partial, tail]);
  }
}

function main() {
  const args = process.argv.slice(2);
  if (args.length !== 3) {
    fail('', 'invalid_handshake');
    return;
  }
  [packageDirArg, versionArg, siteArg] = args;
  if (
    !isAbsolute(packageDirArg) ||
    !SUPPORTED_VERSIONS.has(versionArg) ||
    !Object.hasOwn(FACTORIES, siteArg)
  ) {
    fail('', 'invalid_handshake');
    return;
  }
  process.stdout.on('error', () => process.exit(0));
  process.stdin.on('error', () => process.exit(0));
  process.stdin.on('end', () => process.exit(0));
  process.stdin.on('close', () => process.exit(0));
  process.stdin.on('data', onData);
}

main();
