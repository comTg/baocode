// Bundled BaoCode plugin host. Runs one approved plugin entry from a reviewed
// directory with Node's permission model, speaks JSONL v1 on stdin/stdout and
// forwards chat completions through the plugin's public OpenCode 1.x hooks.
// It never starts a server, spawns a shell or evaluates incoming code.

import { createHash } from 'node:crypto';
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
const REAL_PINS = Object.freeze({
  '0.2.108': Object.freeze([
    'a000a320dcc6e44514590f2e4864685fc7f177989935c2f6b02cdd3d33bb3fc7',
    '07cbd95565d6286d24c1472971c00bb67609a4aa9a8b46b5f3ecd40f15eb5aed',
    '56b757ca6f603867172f1270a3e21f180b5530c56438f522e13400c70b5310cd',
  ]),
  '0.2.109': Object.freeze([
    'a7080678f5c9089c9f16a9a1800deea859aa54a9dc4d8402b236a4fcbad1ac9b',
    '759d92627e66cd3d2af368e2f238a8d563f536453099a421c9ca9a3e236e6164',
    '56b757ca6f603867172f1270a3e21f180b5530c56438f522e13400c70b5310cd',
  ]),
});
const FELL_BACK = Symbol.for('magpie.fellBack');
const MAX_MODELS = 64;
const MODEL_ID_RE = /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/;
const CONTROL_RE = /[\x00-\x1f\x7f]/;
const UUID_RE =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const MAX_EPOCH = 8640000000000000;
const MAX_PINNED_ENTRY_BYTES = 64 * 1024;
const MAX_PINNED_INDEX_BYTES = 4 * 1024 * 1024;
const MAX_TOKEN_BYTES = 32 * 1024;
const MAX_IDENTIFIER_CHARS = 1024;
const MAX_IDENTIFIER_BYTES = 4096;

class HostError extends Error {
  constructor(code) {
    super(code);
    this.code = code;
  }
}

let protocolStdout = null;
let rawArgs = [];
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
let accountOpen = null;
let injected = false;
let accountHooks = null;
let started = false;
let relayTransport = false;
let relayEnabled = false;
let relayLoginFetch = null;
let relayOperationId = null;
let relaySeq = 0;
let relayCatalogProof = 0;
let pluginOption = null;
const netRelays = new Map();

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

function relayCatalogFresh() {
  return !relayTransport || relayCatalogProof === 1;
}

function netRelayKey(id, seq) {
  return `${id}\0${seq}`;
}

function installRelayFetch(loginFetch) {
  relayTransport = true;
  relayLoginFetch = loginFetch;
  const combined = (input, init) => {
    if (!relayEnabled) return relayLoginFetch(input, init);
    return relayFetch(input, init);
  };
  Object.defineProperty(globalThis, 'fetch', {
    value: combined,
    writable: false,
    configurable: false,
  });
}

function currentRelayOperation() {
  if (active) return { id: active.id, kind: 'chat' };
  if (relayOperationId !== null) return { id: relayOperationId, kind: 'models' };
  return null;
}

function relayFetch(input, init = {}) {
  return (async () => {
    const isRequest = typeof Request !== 'undefined' && input instanceof Request;
    const url =
      typeof input === 'string'
        ? input
        : input instanceof URL
          ? input.href
          : isRequest
            ? input.url
            : '';
    if (!url) throw new TypeError('fetch failed');
    const method = String(
      init?.method ?? (isRequest ? input.method : 'GET'),
    ).toUpperCase();
    const headers = [];
    const rawHeaders = init?.headers ?? (isRequest ? input.headers : undefined);
    if (rawHeaders !== undefined && rawHeaders !== null) {
      if (rawHeaders instanceof Headers) {
        for (const [name, value] of rawHeaders) headers.push([name, value]);
      } else if (Array.isArray(rawHeaders)) {
        for (const pair of rawHeaders) {
          if (!Array.isArray(pair) || pair.length !== 2) {
            throw new TypeError('fetch failed');
          }
          headers.push([String(pair[0]), String(pair[1])]);
        }
      } else if (typeof rawHeaders === 'object') {
        for (const [name, value] of Object.entries(rawHeaders)) {
          if (value === undefined) continue;
          headers.push([String(name), String(value)]);
        }
      } else {
        throw new TypeError('fetch failed');
      }
    }
    let bodyB64;
    let hasBody = false;
    const rawBody = init?.body;
    if (rawBody !== undefined && rawBody !== null) {
      let bytes;
      if (typeof rawBody === 'string') bytes = Buffer.from(rawBody, 'utf8');
      else if (Buffer.isBuffer(rawBody)) bytes = rawBody;
      else if (rawBody instanceof Uint8Array) bytes = Buffer.from(rawBody);
      else if (rawBody instanceof ArrayBuffer) {
        bytes = Buffer.from(new Uint8Array(rawBody));
      } else {
        throw new TypeError('fetch failed');
      }
      hasBody = true;
      bodyB64 = bytes.toString('base64');
    } else if (isRequest && input.body !== null && input.body !== undefined) {
      hasBody = true;
      bodyB64 = Buffer.from(await input.arrayBuffer()).toString('base64');
    }
    const op = currentRelayOperation();
    if (!op) throw new TypeError('fetch failed');
    const signal = init?.signal ?? (isRequest ? input.signal : undefined);
    if (signal?.aborted) {
      throw (
        signal.reason ??
        new DOMException('The operation was aborted', 'AbortError')
      );
    }
    const id = op.id;
    const seq = ++relaySeq;
    const key = netRelayKey(id, seq);
    return await new Promise((resolve, reject) => {
      let fetchSettled = false;
      let streamClosed = false;
      let streamCtrl = null;
      let demand = 0;
      let expectedN = 1;
      let aborted = false;
      const pending = [];
      const relay = { id, seq, headReceived: false };
      const cleanup = () => {
        netRelays.delete(key);
        if (signal) signal.removeEventListener('abort', onAbort);
      };
      const sendAck = (n) => {
        try {
          writeFrame({ type: 'net-ack', id, seq, n });
        } catch {
          // The parent is gone.
        }
      };
      const drain = () => {
        if (!streamCtrl) return;
        while (demand > 0 && pending.length > 0) {
          const item = pending.shift();
          if (item.kind === 'end') {
            streamClosed = true;
            demand = 0;
            try {
              streamCtrl.close();
            } catch {
              // Already closed.
            }
            return;
          }
          if (item.kind === 'error') {
            streamClosed = true;
            demand = 0;
            try {
              streamCtrl.error(item.error);
            } catch {
              // Already closed.
            }
            return;
          }
          demand--;
          try {
            streamCtrl.enqueue(item.bytes);
          } catch {
            streamClosed = true;
            demand = 0;
            return;
          }
          sendAck(item.n);
        }
      };
      const onAbort = () => {
        if (aborted) return;
        aborted = true;
        pending.length = 0;
        cleanup();
        const reason =
          signal?.reason ??
          new DOMException('The operation was aborted', 'AbortError');
        if (!fetchSettled) {
          fetchSettled = true;
          reject(reason);
        } else if (!streamClosed) {
          streamClosed = true;
          try {
            streamCtrl?.error(reason);
          } catch {
            // Already closed.
          }
        }
        try {
          writeFrame({ type: 'net-cancel', id, seq });
        } catch {
          // The parent is gone.
        }
      };
      const body = new ReadableStream({
        start(controller) {
          streamCtrl = controller;
        },
        pull() {
          demand++;
          drain();
        },
        cancel() {
          if (aborted) return;
          aborted = true;
          pending.length = 0;
          cleanup();
          try {
            writeFrame({ type: 'net-cancel', id, seq });
          } catch {
            // The parent is gone.
          }
        },
      });
      relay.resolveHead = (status, contentType) => {
        if (fetchSettled || aborted) return;
        fetchSettled = true;
        if (op.kind === 'models' && status === 200) relayCatalogProof++;
        const responseHeaders = {};
        if (
          typeof contentType === 'string' &&
          contentType.length > 0 &&
          contentType.length <= 4096
        ) {
          responseHeaders['content-type'] = contentType;
        }
        const nullBody = status === 204 || status === 205 || status === 304;
        try {
          resolve(
            new Response(nullBody ? null : body, {
              status,
              headers: responseHeaders,
            }),
          );
        } catch {
          cleanup();
          reject(new TypeError('fetch failed'));
        }
      };
      relay.pushChunk = (n, bytes) => {
        if (streamClosed || aborted) return;
        if (n !== expectedN) {
          failFrame(id, 'invalid_message');
          return;
        }
        expectedN++;
        pending.push({ kind: 'chunk', n, bytes });
        drain();
      };
      relay.end = () => {
        cleanup();
        if (streamClosed || aborted) return;
        pending.push({ kind: 'end' });
        drain();
      };
      relay.fail = (error) => {
        if (aborted) return;
        cleanup();
        if (!fetchSettled) {
          fetchSettled = true;
          reject(error);
          return;
        }
        if (streamClosed) return;
        pending.push({ kind: 'error', error });
        drain();
      };
      netRelays.set(key, relay);
      if (signal) signal.addEventListener('abort', onAbort, { once: true });
      const frame = { type: 'net', id, seq, method, url, headers };
      if (hasBody) frame.body = bodyB64;
      try {
        writeFrame(frame);
      } catch {
        cleanup();
        fetchSettled = true;
        reject(new TypeError('fetch failed'));
      }
    });
  })();
}

function handleNetResponse(message) {
  const id = message.id;
  const seq = message.seq;
  if (typeof id !== 'string' || !Number.isInteger(seq) || seq <= 0) {
    failFrame(undefined, 'invalid_message');
    return;
  }
  const relay = netRelays.get(netRelayKey(id, seq));
  if (!relay) return;
  switch (message.type) {
    case 'net-head': {
      if (
        relay.headReceived ||
        !Number.isInteger(message.status) ||
        message.status < 200 ||
        message.status > 599
      ) {
        failFrame(id, 'invalid_message');
        return;
      }
      const contentType = message.contentType;
      if (
        contentType !== undefined &&
        contentType !== null &&
        typeof contentType !== 'string'
      ) {
        failFrame(id, 'invalid_message');
        return;
      }
      relay.headReceived = true;
      relay.resolveHead(message.status, contentType ?? null);
      return;
    }
    case 'net-chunk': {
      if (
        !relay.headReceived ||
        !Number.isInteger(message.n) ||
        typeof message.data !== 'string'
      ) {
        failFrame(id, 'invalid_message');
        return;
      }
      const bytes = Buffer.from(message.data, 'base64');
      if (bytes.length > 16 * 1024) {
        failFrame(id, 'invalid_message');
        return;
      }
      relay.pushChunk(message.n, bytes);
      return;
    }
    case 'net-end':
      relay.end();
      return;
    case 'net-error': {
      const code =
        typeof message.code === 'string' && message.code.length <= 64
          ? message.code
          : 'failed';
      relay.fail(Object.assign(new Error('network request failed'), { code }));
      return;
    }
  }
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
    if (accountHooks) {
      const code = accountHooks.chatError(body.model, body.stream);
      if (code) throw new HostError(code);
    }
    const fetchFn = await Promise.race([resolveFetch(), state.cancelPromise]);
    if (fetchFn === CANCELLED || signal.aborted || state.cancelled) return;
    if (accountHooks) {
      const code = accountHooks.chatError(body.model, body.stream);
      if (code) throw new HostError(code);
    }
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
  relayOperationId = null;
  relaySeq = 0;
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
  const invoke = async () =>
    modelsFn.call(providerHook, providerConfig, { auth: null });
  relayOperationId = id;
  relaySeq = 0;
  relayCatalogProof = 0;
  const scheduled = accountHooks
    ? invoke()
    : Promise.resolve().then(invoke);
  scheduled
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
        // A catalog the parent could not receive cannot authorize a chat.
        accountHooks?.clearCatalog();
        throw new HostError('too_large');
      }
      protocolStdout(Buffer.from(frameText, 'utf8'));
    })
    .catch((error) => {
      if (stopping) return;
      const raw = error instanceof HostError ? error.code : 'upstream_error';
      writeFrameSafe(errorFrame(id, ERROR_CODES.has(raw) ? raw : 'upstream_error'));
    })
    .finally(() => {
      if (relayOperationId === id) relayOperationId = null;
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
    case 'net-head':
    case 'net-chunk':
    case 'net-end':
    case 'net-error':
      handleNetResponse(message);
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

function pluginError(code) {
  throw new HostError(code);
}

function validToken(value, optional = false) {
  if (value === undefined || value === '') return optional ? '' : null;
  const ok = typeof value === 'string' && Buffer.byteLength(value, 'utf8') <= MAX_TOKEN_BYTES &&
    !CONTROL_RE.test(value) && value.trim().length > 0 && !value.trim().startsWith('pt-');
  return ok ? value : null;
}

function validText(value, chars, bytes) {
  return typeof value === 'string' && value.trim().length > 0 && value.length <= chars &&
    !CONTROL_RE.test(value) && Buffer.byteLength(value, 'utf8') <= bytes;
}

function verifyPinnedPackage(dirReal, manifestBytes) {
  const pin = Object.hasOwn(REAL_PINS, versionArg) ? REAL_PINS[versionArg] : null;
  if (!pin) pluginError('invalid_package');
  const prefix = dirReal.endsWith(sep) ? dirReal : dirReal + sep;
  const hash = (bytes) => createHash('sha256').update(bytes).digest('hex');
  const verify = ([name, want, max]) => {
    const file = join(dirReal, name);
    const stat = lstatSync(file);
    if (!stat.isFile() || stat.size > max) return false;
    return resolvePath(file).startsWith(prefix) && hash(readFileSync(file)) === want;
  };
  try {
    const pairs = [[ENTRY, pin[2], MAX_PINNED_ENTRY_BYTES], ['index.mjs', pin[1], MAX_PINNED_INDEX_BYTES]];
    if (hash(manifestBytes) !== pin[0] || !pairs.every(verify)) pluginError('invalid_package');
  } catch {
    pluginError('invalid_package');
  }
}

function accountAuth(siteName, account) {
  const r = isPlainObject(account) ? account.result : null;
  const ok = isPlainObject(account) && Object.hasOwn(FACTORIES, siteName) &&
    account.site === siteName && typeof account.catalogConfirmed === 'function' &&
    isPlainObject(r) && r.type === 'success' &&
    validText(account.uid, MAX_IDENTIFIER_CHARS, MAX_IDENTIFIER_BYTES) && r.uid === account.uid;
  if (!ok) pluginError('invalid_plugin');
  const access = validToken(r.access);
  const refresh = validToken(r.refresh, true);
  const patAuth = r.patAuth === true;
  const deviceChat = r.deviceChat === true;
  const deviceToken = validToken(r.deviceToken, patAuth);
  const deviceRefresh = validToken(r.deviceRefresh, true);
  const expires = r.expires;
  const pat = typeof r.pat === 'string' && r.pat.length > 0 ? r.pat : null;
  const bad =
    [access, refresh, deviceToken, deviceRefresh].includes(null) ||
    !Number.isInteger(expires) || expires <= Date.now() || expires > MAX_EPOCH ||
    typeof r.machineId !== 'string' || !UUID_RE.test(r.machineId) ||
    (r.patAuth !== undefined && typeof r.patAuth !== 'boolean') ||
    (r.deviceChat !== undefined && typeof r.deviceChat !== 'boolean') ||
    (patAuth && (deviceToken !== '' || deviceRefresh !== '')) ||
    (pat !== null && (access === pat || refresh === pat)) ||
    (deviceChat && (patAuth || siteName !== 'qoder-cn' ||
      access !== deviceToken || refresh !== deviceRefresh));
  if (bad) pluginError('invalid_plugin');
  return {
    snapshot: Object.freeze({
      type: 'oauth', access, refresh, expires, uid: account.uid, machineId: r.machineId,
      deviceToken, deviceRefresh,
      ...(patAuth ? { patAuth: true } : {}), ...(deviceChat ? { deviceChat: true } : {}),
    }),
    expires,
    catalogConfirmed: account.catalogConfirmed,
  };
}

export function createAccountPluginHooks(sourceHooks, siteName, account) {
  let provider;
  let auth;
  let authData;
  try {
    provider = sourceHooks.provider;
    auth = sourceHooks.auth;
    if (!isPlainObject(provider) || typeof provider.models !== 'function' ||
        !isPlainObject(auth) || typeof auth.loader !== 'function')
      pluginError('invalid_plugin');
    authData = accountAuth(siteName, account);
  } catch (error) {
    if (error instanceof HostError) throw error;
    pluginError('invalid_plugin');
  }
  const { snapshot, expires, catalogConfirmed } = authData;
  let busy = false;
  let confirmedModels = null;
  const live = () => Date.now() < expires;

  async function refreshCatalog(providerConfig) {
    try {
      if (!live()) pluginError('not_logged_in');
      const empty = {};
      const input = { ...providerConfig, models: empty };
      // The trusted transport supplies a one-shot proof. Consume it even if
      // the plugin throws or returns an unusable catalog: a later cache hit
      // must never inherit proof from this request.
      let value;
      let fresh = false;
      try {
        value = await provider.models(input, { auth: snapshot });
      } finally {
        if (live()) fresh = catalogConfirmed() === true && relayCatalogFresh();
      }
      if (!live()) pluginError('not_logged_in');
      if (!fresh || value === empty || value === input || !isPlainObject(value) ||
          Object.hasOwn(value, FELL_BACK)) {
        pluginError('upstream_error');
      }
      const models = [];
      const seen = new Set();
      for (const [key, item] of Object.entries(value)) {
        const ok = isPlainObject(item) && item.id === key && typeof item.id === 'string' &&
          typeof item.name === 'string' && MODEL_ID_RE.test(item.id) &&
          validText(item.name, 128, 512) && !seen.has(item.id);
        if (!ok) pluginError('upstream_error');
        seen.add(item.id);
        models.push({ id: item.id, name: item.name });
      }
      if (models.length === 0 || models.length > MAX_MODELS) pluginError('upstream_error');
      if (!live()) pluginError('not_logged_in');
      confirmedModels = seen;
      return models;
    } catch (error) {
      if (!(error instanceof HostError)) pluginError('upstream_error');
      throw error;
    } finally {
      busy = false;
    }
  }

  return {
    provider: {
      models(providerConfig) {
        if (busy) return Promise.reject(new HostError('busy'));
        busy = true;
        confirmedModels = null;
        return refreshCatalog(providerConfig);
      },
    },
    auth: {
      async loader() {
        if (!live()) pluginError('not_logged_in');
        try { return await auth.loader.call(auth, async () => snapshot); }
        catch { pluginError('not_logged_in'); }
      },
    },
    clearCatalog() {
      confirmedModels = null;
    },
    chatError(model, stream) {
      if (!live()) return 'not_logged_in';
      const ok = stream === true && typeof model === 'string' &&
        confirmedModels !== null && confirmedModels.has(model);
      return ok ? null : 'invalid_request';
    },
  };
}

async function instantiatePlugin() {
  let entryPath;
  let dirReal;
  let manifestBytes;
  try {
    dirReal = resolvePath(packageDirArg);
    if (!statSync(dirReal).isDirectory()) throw new HostError('invalid_package');
    const packagePath = join(dirReal, 'package.json');
    const manifestStat = lstatSync(packagePath);
    if (!manifestStat.isFile() || (injected && manifestStat.size > 64 * 1024)) {
      throw new HostError('invalid_package');
    }
    manifestBytes = readFileSync(packagePath);
    const manifest = JSON.parse(manifestBytes.toString('utf8'));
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

  if (injected) verifyPinnedPackage(dirReal, manifestBytes);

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
    const input =
      typeof pluginOption === 'function'
        ? {
            magpie: {
              option: (providerId, key) => pluginOption(providerId, key),
            },
          }
        : {};
    instance = await factory(input);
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
  return { instance, config };
}

async function loadPlugin() {
  const { instance, config } = await instantiatePlugin();
  let activeHooks = instance;
  if (injected) {
    const opener = accountOpen;
    accountOpen = null;
    let account;
    try {
      account = await opener({
        site,
        version: versionArg,
        hooks: instance,
      });
      if (relayTransport) relayEnabled = true;
    } catch {
      throw new HostError('invalid_plugin');
    }
    try {
      activeHooks = createAccountPluginHooks(instance, site, account);
    } finally {
      account = null;
    }
    accountHooks = activeHooks;
  }
  hooks = activeHooks;
  pluginConfig = config;
}

function ownProcess() {
  if (started) throw new Error('model_plugin_host_already_started');
  started = true;
  protocolStdout = process.stdout.write.bind(process.stdout);
  process.stdout.write = () => true;
  for (const level of ['log', 'info', 'debug', 'warn', 'error', 'trace']) {
    console[level] = () => {};
  }
  process.on('uncaughtException', () => process.exit(1));
  process.on('unhandledRejection', () => process.exit(1));
}

// A separate one-shot entry point, never an operation of the v1 host. The
// parent owns both HTTP requests. Only opaque references, expiry and the
// confirmed identity cross the pipe, not the PAT or the exchanged tokens.
export async function startQoderPatLogin() {
  ownProcess();
  injected = true;
  try {
    const args = process.argv.slice(2);
    [packageDirArg, versionArg, site] = args;
    const check = (ok) => { if (!ok) pluginError('invalid_plugin'); };
    check(args.length === 3 && site === 'qoder' && isAbsolute(packageDirArg));
    const { createInterface } = await import('node:readline');
    const lines = createInterface({ input: process.stdin, crlfDelay: Infinity });
    const iterator = lines[Symbol.asyncIterator]();
    const read = async () => {
      const { value, done } = await iterator.next();
      check(!done && value.length <= 8192);
      return JSON.parse(value);
    };
    const { id, version } = await read();
    check(typeof id === 'string' && /^[a-f0-9]{32}$/.test(id) && version === versionArg);
    const pat = `pt-ref-${id}`;
    const token = `session-ref-${id}`;
    const ask = async (op) => {
      writeFrame({ id, op });
      const response = await read();
      check(response.id === id && response.op === op);
      return response;
    };
    let phase = 'loading';
    let uid, expires;
    const request = async (input, init) => {
      const url = input instanceof URL ? input.href : input;
      if (phase === 'exchange' && url === 'https://openapi.qoder.sh/api/v1/jobToken/exchange' &&
          init.method === 'POST' && init.body === JSON.stringify({ personal_token: pat })) {
        phase = 'exchanging';
        ({ expires } = await ask('exchange'));
        check(phase === 'exchanging' && Number.isSafeInteger(expires) && expires > Date.now());
        phase = 'identity';
        return Response.json({ token, expires_at: expires });
      }
      if (phase === 'identity' && url === 'https://openapi.qoder.sh/api/v1/userinfo' &&
          init.method === 'GET' && init.body === undefined &&
          new Headers(init.headers).get('authorization') === `Bearer ${token}`) {
        phase = 'identifying';
        ({ uid } = await ask('identity'));
        check(phase === 'identifying' && validText(uid, MAX_IDENTIFIER_CHARS, MAX_IDENTIFIER_BYTES));
        phase = 'complete';
        return Response.json({ id: uid });
      }
      phase = 'invalid';
      pluginError('invalid_request');
    };
    Object.defineProperty(globalThis, 'fetch', { value: request, writable: false, configurable: false });
    const { instance } = await instantiatePlugin();
    const methods = instance.auth.methods.filter((m) => m?.type === 'oauth' &&
      Array.isArray(m.prompts) && m.prompts.length === 1 &&
      m.prompts[0]?.key === 'pat' && m.prompts[0]?.type === 'password');
    check(phase === 'loading' && methods.length === 1);
    const login = await methods[0].authorize({ pat });
    check(phase === 'loading' && login.method === 'auto' &&
      login.url === 'https://qoder.com/account/integrations');
    phase = 'exchange';
    const result = await login.callback();
    check(phase === 'complete' && result.type === 'success' && result.patAuth === true &&
      result.uid === uid && result.access === token && result.expires === expires &&
      !result.deviceToken && !result.deviceRefresh && UUID_RE.test(result.machineId));
    protocolStdout(JSON.stringify({ id, op: 'complete', uid, expires, machineId: result.machineId }) + '\n',
      () => process.exit(0));
  } catch {
    process.exit(1);
  }
}

// pluginOption is only for test wrapper modules; product entry points never pass it.
export function startModelPluginHost({
  openAccount,
  loginFetch,
  pluginOption: option,
} = {}) {
  if (openAccount !== undefined && typeof openAccount !== 'function') {
    throw new Error('invalid_open_account');
  }
  if (loginFetch !== undefined && typeof loginFetch !== 'function') {
    throw new Error('invalid_login_fetch');
  }
  if (loginFetch !== undefined && openAccount === undefined) {
    throw new Error('invalid_login_fetch');
  }
  if (option !== undefined && typeof option !== 'function') {
    throw new Error('invalid_plugin_option');
  }
  ownProcess();
  injected = typeof openAccount === 'function';
  accountOpen = injected ? openAccount : null;
  pluginOption = option ?? null;
  rawArgs = process.argv.slice(2);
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
  if (typeof loginFetch === 'function') installRelayFetch(loginFetch);
  process.stdin.on('data', onData);
  process.stdin.on('end', () => finish(0));
  process.stdin.on('close', () => finish(0));
  process.stdin.on('error', () => finish(0));
  process.stdout.on('error', () => process.exit(0));
}

if (import.meta.main !== false) {
  startModelPluginHost();
}
