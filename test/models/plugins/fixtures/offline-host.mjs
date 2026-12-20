// Self-written offline v2 host fixture for the Baocode offline channel tests.
// It uses only Node built-ins, performs no network or filesystem access and
// never loads a real plugin or package. The Dart parent enforces strict frame
// limits on both directions; this fixture only checks received line sizes and
// exits after the parent closes stdin or kills it.

import { createInterface } from 'node:readline';

const PROTOCOL = 'baocode-model-plugin';
const VERSION = 2;
const PACKAGE = '@magpie-community/opencode-qoder-auth';
const SITES = new Set(['qoder', 'qoder-cn']);
const VERSION_RE = /^(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)$/;
const HEX_ID = /^[0-9a-f]{32}$/;
const DIGEST = /^[0-9a-f]{64}$/;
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
const CATALOG_KEYS = new Set(BASE_KEYS);
const RESPONSE_KEYS = new Set(['type', 'id', 'seq', 'data']);
const RESPONSE_DATA = {
  poll: new Set(['status']),
  exchange: new Set(['uid', 'expiresAtMillis', 'syntheticToken']),
  identity: new Set(['uid', 'label']),
  catalog: new Set(['models']),
  model: new Set(['id', 'name']),
};

const isObject = (value) =>
  value !== null && typeof value === 'object' && !Array.isArray(value);
const hasExactKeys = (value, keys) =>
  isObject(value) &&
  Object.keys(value).length === keys.size &&
  Object.keys(value).every((key) => keys.has(key));

class Failure extends Error {
  constructor(code) {
    super(code);
    this.code = code;
  }
}

let hello = null;
let inboundMax = 64 * 1024;
let nextSeq = 0;
let waiter = null;
let stopped = false;
let done = false;

const write = (frame) => process.stdout.write(`${JSON.stringify(frame)}\n`);

function fail(id, code) {
  if (stopped) return;
  stopped = true;
  write({ type: 'error', id, code });
}

function currentId() {
  return hello?.id ?? '';
}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

function request(op) {
  if (waiter) throw new Failure('invalid_message');
  const seq = ++nextSeq;
  return new Promise((resolve) => {
    waiter = { seq, resolve };
    write({ type: 'request', id: hello.id, seq, op });
  });
}

function complete(result) {
  done = true;
  write({ type: 'complete', id: hello.id, seq: ++nextSeq, result });
}

async function runAuth() {
  let approved = false;
  for (let index = 0; index < hello.maxPolls && !approved; index++) {
    if (index > 0) await sleep(hello.pollIntervalMillis + 5);
    const data = await request('auth.poll');
    if (!hasExactKeys(data, RESPONSE_DATA.poll)) {
      throw new Failure('invalid_message');
    }
    if (data.status === 'approved') {
      approved = true;
    } else if (data.status !== 'pending') {
      const code =
        data.status === 'denied'
          ? 'denied'
          : data.status === 'expired'
            ? 'expired'
            : 'invalid_message';
      throw new Failure(code);
    }
  }
  if (!approved) throw new Failure('expired');

  const exchange = await request('auth.exchange');
  if (
    !hasExactKeys(exchange, RESPONSE_DATA.exchange) ||
    typeof exchange.uid !== 'string' ||
    !Number.isInteger(exchange.expiresAtMillis) ||
    typeof exchange.syntheticToken !== 'string'
  ) {
    throw new Failure('invalid_message');
  }
  const identity = await request('auth.identity');
  if (
    !hasExactKeys(identity, RESPONSE_DATA.identity) ||
    identity.uid !== exchange.uid ||
    typeof identity.label !== 'string'
  ) {
    throw new Failure('invalid_message');
  }
  complete({
    uid: exchange.uid,
    expiresAtMillis: exchange.expiresAtMillis,
    syntheticToken: exchange.syntheticToken,
    identity: { uid: identity.uid, label: identity.label },
  });
}

async function runCatalog() {
  const data = await request('catalog');
  if (
    !hasExactKeys(data, RESPONSE_DATA.catalog) ||
    !Array.isArray(data.models) ||
    data.models.length > 64
  ) {
    throw new Failure('invalid_message');
  }
  const models = data.models.map((model) => {
    if (
      !hasExactKeys(model, RESPONSE_DATA.model) ||
      typeof model.id !== 'string' ||
      typeof model.name !== 'string'
    ) {
      throw new Failure('invalid_message');
    }
    return { id: model.id, name: model.name };
  });
  complete({ models });
}

function onHello(message) {
  const id = typeof message.id === 'string' ? message.id : '';
  if (message.type !== 'hello') return fail(id, 'invalid_message');
  if (message.protocol !== PROTOCOL || message.protocolVersion !== VERSION) {
    return fail(id, 'version_mismatch');
  }
  const keys =
    message.purpose === 'simulated-auth'
      ? AUTH_KEYS
      : message.purpose === 'simulated-catalog'
        ? CATALOG_KEYS
        : null;
  if (!keys || !hasExactKeys(message, keys)) {
    return fail(id, 'invalid_handshake');
  }
  if (
    !HEX_ID.test(message.id) ||
    !HEX_ID.test(message.generation) ||
    !SITES.has(message.site) ||
    message.package !== PACKAGE ||
    typeof message.packageVersion !== 'string' ||
    !VERSION_RE.test(message.packageVersion) ||
    typeof message.packageDigest !== 'string' ||
    !DIGEST.test(message.packageDigest) ||
    !Number.isInteger(message.maxFrameBytes) ||
    message.maxFrameBytes < 1024 ||
    message.maxFrameBytes > 256 * 1024
  ) {
    return fail(message.id, 'invalid_handshake');
  }
  if (
    message.purpose === 'simulated-auth' &&
    (!Number.isInteger(message.maxPolls) ||
      message.maxPolls < 1 ||
      message.maxPolls > 16 ||
      !Number.isInteger(message.pollIntervalMillis) ||
      message.pollIntervalMillis < 1 ||
      message.pollIntervalMillis > 60000)
  ) {
    return fail(message.id, 'invalid_handshake');
  }
  hello = message;
  inboundMax = message.maxFrameBytes;
  write({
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
  const run = hello.purpose === 'simulated-auth' ? runAuth : runCatalog;
  void run().catch((error) =>
    fail(hello.id, error instanceof Failure ? error.code : 'invalid_message'),
  );
}

function onLine(line) {
  if (stopped) return;
  if (line.length === 0) return fail(currentId(), 'invalid_message');
  if (Buffer.byteLength(line) > inboundMax) {
    return fail(currentId(), 'too_large');
  }
  let message;
  try {
    message = JSON.parse(line);
  } catch {
    return fail(currentId(), 'invalid_message');
  }
  if (!isObject(message)) return fail(currentId(), 'invalid_message');
  if (!hello) return onHello(message);
  if (
    done ||
    !hasExactKeys(message, RESPONSE_KEYS) ||
    message.type !== 'response' ||
    message.id !== hello.id ||
    !Number.isInteger(message.seq) ||
    !waiter ||
    message.seq !== waiter.seq ||
    !isObject(message.data)
  ) {
    return fail(hello.id, 'invalid_message');
  }
  const pending = waiter;
  waiter = null;
  pending.resolve(message.data);
}

process.stderr.write('offline fixture stderr is not protocol data\n');
const rl = createInterface({
  input: process.stdin,
  crlfDelay: Infinity,
  terminal: false,
});
rl.on('line', onLine);
rl.on('close', () => process.exit(0));
process.stdin.on('error', () => process.exit(0));
process.stdout.on('error', () => process.exit(0));
