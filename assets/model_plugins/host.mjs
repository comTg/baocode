// Bundled BaoCode plugin host. Runs one approved plugin entry from a reviewed
// directory with Node's permission model, speaks JSONL v1 on stdin/stdout and
// forwards chat completions through the plugin's public OpenCode 1.x hooks.
// It never starts a server, spawns a shell or evaluates incoming code.

import { lstatSync, readFileSync, realpathSync, statSync } from 'node:fs';
import { isAbsolute, join, sep } from 'node:path';
import { pathToFileURL } from 'node:url';

// Windows AppContainer launches keep symlink paths intact and use the native
// resolver so checking the reviewed copy never walks parent directories.
const resolvePath =
  process.platform === 'win32' ? realpathSync.native : realpathSync;

const PROTOCOL = 'baocode-model-plugin';
const PROTOCOL_VERSION = 1;
const PACKAGE_NAME = '@magpie-community/opencode-qoder-auth';
const ENTRY = 'opencode.mjs';
const ALLOWED_MAIN = new Set([ENTRY, `./${ENTRY}`]);
const FACTORIES = { qoder: 'QoderAuthPlugin', 'qoder-cn': 'QoderCNAuthPlugin' };
// Plugin loaders parse the request URL with `new URL(...)`, so it must be
// absolute. It is a fixed placeholder and never comes from chat input.
const CHAT_COMPLETIONS_URL = 'https://fixture.invalid/v1/chat/completions';
const CANCELLED = Symbol('cancelled');
const INITIAL_MAX_FRAME_BYTES = 1024 * 1024;
const HARD_MAX_FRAME_BYTES = 4 * 1024 * 1024;
const MIN_FRAME_BYTES = 1024;
const ERROR_CODES = new Set([
  'invalid_request',
  'not_logged_in',
  'rate_limited',
  'upstream_error',
  'unsupported',
  'busy',
  'cancelled',
  'too_large',
]);

// Keep the protocol stream private to this host; plugin output must not corrupt
// the JSONL channel or reach the user.
const protocolStdout = process.stdout.write.bind(process.stdout);
process.stdout.write = () => true;
for (const level of ['log', 'info', 'debug', 'warn', 'error', 'trace']) {
  console[level] = () => {};
}
process.on('uncaughtException', () => process.exit(1));
process.on('unhandledRejection', () => process.exit(1));

class HostError extends Error {
  constructor(code) {
    super(code);
    this.code = code;
  }
}

const rawArgs = process.argv.slice(2);
let site = '';
let versionArg = '';
let packageDirArg = '';
let inboundMax = INITIAL_MAX_FRAME_BYTES;
let stopping = false;
let phase = 'hello';
let ready = false;
let helloId = null;
let hooks = null;
let pluginConfig = null;
let active = null;
let partial = Buffer.alloc(0);

function isPlainObject(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function errorFrame(id, code) {
  const frame = { type: 'error', code };
  if (typeof id === 'string' && id.length > 0) frame.id = id;
  return frame;
}

function failFrame(id, code) {
  if (stopping) return;
  stopping = true;
  const buf = Buffer.from(JSON.stringify(errorFrame(id, code)) + '\n', 'utf8');
  const timer = setTimeout(() => process.exit(1), 1000);
  if (typeof timer.unref === 'function') timer.unref();
  protocolStdout(buf, () => process.exit(1));
}

function writeFrame(frame) {
  const buf = Buffer.from(JSON.stringify(frame) + '\n', 'utf8');
  if (buf.length > inboundMax) throw new HostError('too_large');
  protocolStdout(buf);
}

function writeFrameSafe(frame) {
  try {
    writeFrame(frame);
  } catch {
    // The peer is gone or the frame does not fit.
  }
}

function cancelBody(body) {
  if (!body || typeof body.cancel !== 'function') return;
  try {
    Promise.resolve(body.cancel()).catch(() => {});
  } catch {
    // Ignore a body that cannot be cancelled.
  }
}

function cancelReader(state) {
  const reader = state.reader;
  state.reader = null;
  if (!reader) return;
  try {
    Promise.resolve(reader.cancel()).catch(() => {});
  } catch {
    // Ignore a reader that is already closed.
  }
}

function createChatState(id, body) {
  let resolveCancel = () => {};
  const cancelPromise = new Promise((resolve) => {
    resolveCancel = resolve;
  });
  return {
    id,
    body,
    controller: new AbortController(),
    cancelled: false,
    ack: null,
    reader: null,
    cancelPromise,
    resolveCancel,
  };
}

function cancelState(state) {
  if (state.cancelled) return;
  state.cancelled = true;
  try {
    state.controller.abort();
  } catch {
    // AbortController.abort is synchronous and does not throw.
  }
  if (state.ack) {
    const waiter = state.ack;
    state.ack = null;
    waiter.resolve(false);
  }
  state.resolveCancel(CANCELLED);
  cancelReader(state);
}

function abortActive() {
  const state = active;
  active = null;
  if (state) cancelState(state);
}

function finish(code) {
  if (stopping) return;
  stopping = true;
  abortActive();
  process.exit(code);
}

function maxChunkRaw(id) {
  const overhead =
    Buffer.byteLength(
      `{"type":"chunk","id":${JSON.stringify(id)},"seq":1,"b64":""}\n`,
      'utf8',
    ) + 16;
  const budget = inboundMax - overhead;
  if (budget < 8) return 1;
  return Math.max(1, Math.min(64 * 1024, Math.floor(budget / 4) * 3));
}

function sendChunk(state, seq, piece) {
  return new Promise((resolve) => {
    if (state.cancelled || state.controller.signal.aborted) {
      resolve(false);
      return;
    }
    let settled = false;
    const waiter = {
      seq,
      resolve: (acked) => {
        if (settled) return;
        settled = true;
        if (state.ack === waiter) state.ack = null;
        resolve(acked);
      },
    };
    state.ack = waiter;
    try {
      writeFrame({
        type: 'chunk',
        id: state.id,
        seq,
        b64: piece.toString('base64'),
      });
    } catch {
      if (state.ack === waiter) state.ack = null;
      resolve(false);
    }
  });
}

async function resolveFetch() {
  if (!hooks || !hooks.auth || typeof hooks.auth.loader !== 'function') {
    throw new HostError('not_logged_in');
  }
  let loaded;
  try {
    loaded = await hooks.auth.loader(async () => null);
  } catch {
    throw new HostError('not_logged_in');
  }
  let fetchFn = null;
  if (typeof loaded === 'function') {
    fetchFn = loaded;
  } else if (loaded && typeof loaded.fetch === 'function') {
    fetchFn = loaded.fetch.bind(loaded);
  }
  if (!fetchFn) throw new HostError('not_logged_in');
  return fetchFn;
}

async function runChat(state) {
  const { id, body, controller } = state;
  const signal = controller.signal;
  let reader = null;
  try {
    const fetchFn = await Promise.race([resolveFetch(), state.cancelPromise]);
    if (fetchFn === CANCELLED || signal.aborted || state.cancelled) return;
    const fetchPromise = Promise.resolve()
      .then(() =>
        fetchFn(CHAT_COMPLETIONS_URL, {
          method: 'POST',
          headers: {
            'content-type': 'application/json',
            accept: 'text/event-stream',
          },
          body: JSON.stringify(body),
          signal,
        }),
      )
      .then((response) => {
        if (signal.aborted || state.cancelled) {
          if (response && typeof response === 'object') {
            cancelBody(response.body);
          }
          return CANCELLED;
        }
        return response;
      });
    const response = await Promise.race([fetchPromise, state.cancelPromise]);
    if (response === CANCELLED || signal.aborted || state.cancelled) {
      if (response && response !== CANCELLED && typeof response === 'object') {
        cancelBody(response.body);
      }
      return;
    }
    if (!response || typeof response !== 'object') {
      throw new HostError('upstream_error');
    }
    if (!response.ok) {
      const status = typeof response.status === 'number' ? response.status : 0;
      const code =
        status === 401 || status === 403
          ? 'not_logged_in'
          : status === 429
            ? 'rate_limited'
            : 'upstream_error';
      cancelBody(response.body);
      if (active === state) active = null;
      writeFrameSafe({ type: 'error', id, code });
      return;
    }
    if (!response.body || typeof response.body.getReader !== 'function') {
      throw new HostError('upstream_error');
    }
    reader = response.body.getReader();
    state.reader = reader;
    if (signal.aborted || state.cancelled) {
      cancelReader(state);
      return;
    }
    let seq = 0;
    let stopped = false;
    while (!stopped) {
      if (signal.aborted || state.cancelled) break;
      const read = await Promise.race([reader.read(), state.cancelPromise]);
      if (read === CANCELLED || signal.aborted || state.cancelled) break;
      const { done, value } = read;
      if (done) break;
      if (value == null) continue;
      const chunk = Buffer.isBuffer(value)
        ? value
        : Buffer.from(value.buffer, value.byteOffset, value.byteLength);
      if (chunk.length === 0) continue;
      const maxRaw = maxChunkRaw(id);
      for (let offset = 0; offset < chunk.length; offset += maxRaw) {
        if (signal.aborted || state.cancelled) {
          stopped = true;
          break;
        }
        seq += 1;
        const piece = chunk.subarray(
          offset,
          Math.min(offset + maxRaw, chunk.length),
        );
        const sent = await sendChunk(state, seq, piece);
        if (!sent) {
          if (!signal.aborted && !state.cancelled) {
            throw new HostError('upstream_error');
          }
          stopped = true;
          break;
        }
      }
    }
    if (signal.aborted || state.cancelled) {
      cancelReader(state);
      return;
    }
    state.reader = null;
    if (active === state) active = null;
    writeFrameSafe({ type: 'end', id });
  } catch (error) {
    if (signal.aborted || state.cancelled) {
      cancelReader(state);
      return;
    }
    if (active === state) active = null;
    cancelReader(state);
    const raw = error instanceof HostError ? error.code : 'upstream_error';
    writeFrameSafe({
      type: 'error',
      id,
      code: ERROR_CODES.has(raw) ? raw : 'upstream_error',
    });
  }
}

function handleChat(frame) {
  const id = frame.id;
  if (typeof id !== 'string' || id.length === 0 || id.length > 128) {
    writeFrameSafe(errorFrame(undefined, 'invalid_request'));
    return;
  }
  if (!isPlainObject(frame.body)) {
    writeFrameSafe({ type: 'error', id, code: 'invalid_request' });
    return;
  }
  if (active) {
    writeFrameSafe({ type: 'error', id, code: 'busy' });
    return;
  }
  const state = createChatState(id, frame.body);
  active = state;
  void runChat(state);
}

function handleModels(frame) {
  const id = frame.id;
  if (typeof id !== 'string' || id.length === 0 || id.length > 128) {
    writeFrameSafe(errorFrame(undefined, 'invalid_request'));
    return;
  }
  if (active) {
    writeFrameSafe({ type: 'error', id, code: 'busy' });
    return;
  }
  const providerHook = hooks && hooks.provider;
  const modelsFn =
    providerHook && typeof providerHook.models === 'function'
      ? providerHook.models
      : null;
  if (!modelsFn) {
    writeFrameSafe({ type: 'error', id, code: 'unsupported' });
    return;
  }
  const providerConfig =
    pluginConfig && isPlainObject(pluginConfig.provider) && isPlainObject(pluginConfig.provider[site])
      ? pluginConfig.provider[site]
      : {};
  Promise.resolve()
    .then(() => modelsFn.call(providerHook, providerConfig, { auth: null }))
    .then((value) => {
      if (stopping) return;
      let text;
      try {
        text = JSON.stringify(value === undefined ? null : value);
      } catch {
        throw new HostError('upstream_error');
      }
      if (typeof text !== 'string') throw new HostError('upstream_error');
      const frameText = `{"type":"result","id":${JSON.stringify(id)},"value":${text}}\n`;
      if (Buffer.byteLength(frameText, 'utf8') > inboundMax) {
        throw new HostError('too_large');
      }
      protocolStdout(Buffer.from(frameText, 'utf8'));
    })
    .catch((error) => {
      if (stopping) return;
      const raw = error instanceof HostError ? error.code : 'upstream_error';
      writeFrameSafe(errorFrame(id, ERROR_CODES.has(raw) ? raw : 'upstream_error'));
    });
}

function handleAck(frame) {
  if (!active || frame.id !== active.id) return;
  if (active.ack && active.ack.seq === frame.seq) active.ack.resolve(true);
}

function handleCancel(frame) {
  const state = active;
  if (!state || frame.id !== state.id) return;
  active = null;
  cancelState(state);
  writeFrameSafe({ type: 'cancelled', id: state.id });
}

function handleShutdown() {
  if (stopping) return;
  stopping = true;
  abortActive();
  process.exit(0);
}

function handleMessage(message) {
  const type = message.type;
  if (!ready) {
    if (type !== 'hello' || phase !== 'hello') {
      failFrame(
        typeof message.id === 'string' ? message.id : undefined,
        'invalid_handshake',
      );
      return;
    }
    if (phase === 'loading') {
      failFrame(undefined, 'invalid_handshake');
      return;
    }
    if (
      typeof message.id !== 'string' ||
      message.id.length === 0 ||
      message.id.length > 128
    ) {
      failFrame(undefined, 'invalid_handshake');
      return;
    }
    if (
      message.protocol !== PROTOCOL ||
      message.protocolVersion !== PROTOCOL_VERSION
    ) {
      failFrame(message.id, 'version_mismatch');
      return;
    }
    if (message.site !== site) {
      failFrame(message.id, 'site_mismatch');
      return;
    }
    if (
      typeof message.account !== 'string' ||
      message.account.length > 256
    ) {
      failFrame(message.id, 'invalid_handshake');
      return;
    }
    if (
      !Number.isInteger(message.maxFrameBytes) ||
      message.maxFrameBytes < MIN_FRAME_BYTES ||
      message.maxFrameBytes > HARD_MAX_FRAME_BYTES
    ) {
      failFrame(message.id, 'invalid_handshake');
      return;
    }
    inboundMax = message.maxFrameBytes;
    helloId = message.id;
    phase = 'loading';
    process.stdin.pause();
    loadPlugin()
      .then(() => {
        if (stopping) return;
        ready = true;
        phase = 'ready';
        try {
          writeFrame({
            type: 'ready',
            id: helloId,
            protocol: PROTOCOL,
            protocolVersion: PROTOCOL_VERSION,
            site,
            package: PACKAGE_NAME,
            packageVersion: versionArg,
          });
        } catch {
          failFrame(helloId, 'too_large');
          return;
        }
        process.stdin.resume();
      })
      .catch((error) => {
        if (stopping) return;
        const code = error instanceof HostError ? error.code : 'invalid_plugin';
        failFrame(helloId, code);
      });
    return;
  }
  if (!isPlainObject(message) || typeof type !== 'string') {
    failFrame(undefined, 'invalid_message');
    return;
  }
  switch (type) {
    case 'chat':
      handleChat(message);
      break;
    case 'models':
      handleModels(message);
      break;
    case 'ack':
      handleAck(message);
      break;
    case 'cancel':
      handleCancel(message);
      break;
    case 'shutdown':
      handleShutdown();
      break;
    default:
      failFrame(typeof message.id === 'string' ? message.id : undefined, 'invalid_message');
  }
}

function handleLineBytes(line) {
  let message;
  try {
    message = JSON.parse(line.toString('utf8'));
  } catch {
    failFrame(undefined, 'invalid_message');
    return;
  }
  if (!isPlainObject(message)) {
    failFrame(undefined, 'invalid_message');
    return;
  }
  handleMessage(message);
}

function onData(chunk) {
  if (stopping) return;
  let start = 0;
  for (let i = 0; i < chunk.length; i++) {
    if (chunk[i] === 0x0a) {
      const segment = i - start;
      if (partial.length + segment > inboundMax) {
        failFrame(undefined, 'frame_too_large');
        return;
      }
      let line;
      if (partial.length === 0) {
        line = chunk.subarray(start, i);
      } else if (segment === 0) {
        line = partial;
      } else {
        line = Buffer.concat([partial, chunk.subarray(start, i)]);
      }
      partial = Buffer.alloc(0);
      start = i + 1;
      if (line.length > 0 && line[line.length - 1] === 0x0d) {
        line = line.subarray(0, line.length - 1);
      }
      if (line.length > 0) handleLineBytes(line);
      if (stopping) return;
    } else if (partial.length + (i - start) + 1 > inboundMax) {
      failFrame(undefined, 'frame_too_large');
      return;
    }
  }
  if (start < chunk.length) {
    const tail = chunk.subarray(start);
    if (partial.length === 0) {
      partial = Buffer.from(tail);
    } else {
      partial = Buffer.concat([partial, tail]);
    }
  }
}

async function loadPlugin() {
  let entryPath;
  try {
    const dirReal = resolvePath(packageDirArg);
    if (!statSync(dirReal).isDirectory()) throw new HostError('invalid_package');
    const packagePath = join(dirReal, 'package.json');
    if (!lstatSync(packagePath).isFile()) throw new HostError('invalid_package');
    const manifest = JSON.parse(readFileSync(packagePath, 'utf8'));
    if (!isPlainObject(manifest)) throw new HostError('invalid_package');
    if (
      manifest.name !== PACKAGE_NAME ||
      manifest.version !== versionArg ||
      !ALLOWED_MAIN.has(manifest.main)
    ) {
      throw new HostError('invalid_package');
    }
    entryPath = join(dirReal, ENTRY);
    if (!lstatSync(entryPath).isFile()) throw new HostError('invalid_package');
    const entryReal = resolvePath(entryPath);
    const prefix = dirReal.endsWith(sep) ? dirReal : dirReal + sep;
    if (!entryReal.startsWith(prefix)) throw new HostError('invalid_package');
  } catch (error) {
    if (error instanceof HostError) throw error;
    throw new HostError('invalid_package');
  }

  let module;
  try {
    module = await import(pathToFileURL(entryPath).href);
  } catch {
    throw new HostError('invalid_plugin');
  }
  const factory = module ? module[FACTORIES[site]] : null;
  if (typeof factory !== 'function') throw new HostError('invalid_plugin');
  let instance;
  try {
    instance = await factory({});
  } catch {
    throw new HostError('invalid_plugin');
  }
  if (!isPlainObject(instance)) throw new HostError('invalid_plugin');
  if (!instance.auth || typeof instance.auth.loader !== 'function') {
    throw new HostError('invalid_plugin');
  }
  const config = { provider: { [site]: {} } };
  if (typeof instance.config === 'function') {
    try {
      await instance.config(config);
    } catch {
      throw new HostError('invalid_plugin');
    }
  }
  hooks = instance;
  pluginConfig = config;
}

function main() {
  if (rawArgs.length !== 3) {
    failFrame(undefined, 'invalid_arguments');
    return;
  }
  [packageDirArg, versionArg, site] = rawArgs;
  if (!Object.prototype.hasOwnProperty.call(FACTORIES, site)) {
    failFrame(undefined, 'invalid_site');
    return;
  }
  if (!/^(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)$/.test(versionArg)) {
    failFrame(undefined, 'invalid_version');
    return;
  }
  if (!isAbsolute(packageDirArg)) {
    failFrame(undefined, 'invalid_package');
    return;
  }
  process.stdin.on('data', onData);
  process.stdin.on('end', () => finish(0));
  process.stdin.on('close', () => finish(0));
  process.stdin.on('error', () => finish(0));
  process.stdout.on('error', () => process.exit(0));
}

main();
