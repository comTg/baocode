// Test-only fixture for the plugin host. It implements the public OpenCode
// 1.x hook surface with no account, no credentials, no network and no file
// access. The mock fetch answers a fixed synthetic SSE stream.

const SLOW_FIRST_CHUNK =
  'data: {"id":"slow","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"first"}}]}\n\n';

let stalledReads = 0;
let stalledReaderCancelled = false;

function abortError() {
  const error = new Error('aborted');
  error.name = 'AbortError';
  return error;
}

function waitForAbort(signal) {
  return new Promise((_, reject) => {
    if (signal?.aborted) {
      reject(abortError());
      return;
    }
    signal?.addEventListener('abort', () => reject(abortError()), { once: true });
  });
}

function splitPoints(buffer) {
  const text = buffer.toString('utf8');
  const chineseIndex = text.indexOf('你');
  const chineseOffset =
    chineseIndex >= 0 ? Buffer.byteLength(text.slice(0, chineseIndex), 'utf8') : -1;
  const cuts = new Set([0, buffer.length]);
  for (let offset = 23; offset < buffer.length; offset += 23) cuts.add(offset);
  if (chineseOffset >= 0) {
    cuts.add(chineseOffset + 1);
    cuts.add(chineseOffset + 2);
  }
  return [...cuts].sort((a, b) => a - b);
}

function streamEvents(payload, signal) {
  const all = Buffer.from(payload, 'utf8');
  const cuts = splitPoints(all);
  let index = 0;
  return new Response(
    new ReadableStream({
      async pull(controller) {
        if (signal?.aborted) {
          controller.error(abortError());
          return;
        }
        if (index + 1 >= cuts.length) {
          controller.close();
          return;
        }
        const piece = all.subarray(cuts[index], cuts[index + 1]);
        index += 1;
        await new Promise((resolve) => setTimeout(resolve, 1));
        if (signal?.aborted) {
          controller.error(abortError());
          return;
        }
        controller.enqueue(piece);
      },
    }),
    { status: 200, headers: { 'content-type': 'text/event-stream' } },
  );
}

function ssePayload(model) {
  const events = [
    {
      id: 'chatcmpl-fixture',
      object: 'chat.completion.chunk',
      created: 1,
      model,
      choices: [
        {
          index: 0,
          delta: { role: 'assistant', content: '你好，' },
          finish_reason: null,
        },
      ],
    },
    {
      id: 'chatcmpl-fixture',
      object: 'chat.completion.chunk',
      created: 1,
      model,
      choices: [
        {
          index: 0,
          delta: { content: '世界！' },
          finish_reason: null,
        },
      ],
    },
    {
      id: 'chatcmpl-fixture',
      object: 'chat.completion.chunk',
      created: 1,
      model,
      choices: [
        {
          index: 0,
          delta: {
            tool_calls: [
              {
                index: 0,
                id: 'call_fixture',
                type: 'function',
                function: {
                  name: 'read_file',
                  arguments: '{"path":"notes.txt"}',
                },
              },
            ],
          },
          finish_reason: null,
        },
      ],
    },
    {
      id: 'chatcmpl-fixture',
      object: 'chat.completion.chunk',
      created: 1,
      model,
      choices: [{ index: 0, delta: {}, finish_reason: 'tool_calls' }],
    },
  ];
  let payload = '';
  for (const event of events) payload += `data: ${JSON.stringify(event)}\n\n`;
  return `${payload}data: [DONE]\n\n`;
}

function slowResponse(signal) {
  let sentFirst = false;
  return new Response(
    new ReadableStream({
      async pull(controller) {
        if (signal?.aborted) {
          controller.error(abortError());
          return;
        }
        if (!sentFirst) {
          sentFirst = true;
          controller.enqueue(Buffer.from(SLOW_FIRST_CHUNK, 'utf8'));
          return;
        }
        try {
          await waitForAbort(signal);
        } catch (error) {
          controller.error(error);
        }
      },
    }),
    { status: 200, headers: { 'content-type': 'text/event-stream' } },
  );
}

function stalledReaderResponse() {
  let sendFirst = true;
  let pendingRead = null;
  const reader = {
    read() {
      stalledReads += 1;
      if (sendFirst) {
        sendFirst = false;
        return Promise.resolve({
          done: false,
          value: Buffer.from(SLOW_FIRST_CHUNK, 'utf8'),
        });
      }
      return new Promise((resolve) => {
        pendingRead = resolve;
      });
    },
    cancel() {
      stalledReaderCancelled = true;
      if (pendingRead) {
        const resolve = pendingRead;
        pendingRead = null;
        resolve({ done: true, value: undefined });
      }
      return Promise.resolve();
    },
  };
  return {
    ok: true,
    status: 200,
    body: { getReader: () => reader },
  };
}

function cancelStatusResponse() {
  const content = `${stalledReaderCancelled}:${stalledReads}`;
  const event = {
    id: 'chatcmpl-cancel',
    object: 'chat.completion.chunk',
    created: 1,
    model: 'fixture',
    choices: [
      {
        index: 0,
        delta: { content },
        finish_reason: 'stop',
      },
    ],
  };
  return new Response(`data: ${JSON.stringify(event)}\n\ndata: [DONE]\n\n`, {
    status: 200,
    headers: { 'content-type': 'text/event-stream' },
  });
}

function failingStreamResponse() {
  let sent = false;
  return new Response(
    new ReadableStream({
      pull(controller) {
        if (!sent) {
          sent = true;
          controller.enqueue(Buffer.from(SLOW_FIRST_CHUNK, 'utf8'));
          return;
        }
        controller.error(new Error('fixture upstream stream exploded'));
      },
    }),
    { status: 200, headers: { 'content-type': 'text/event-stream' } },
  );
}

function createHooks(site) {
  const mockFetch = async (url, init = {}) => {
    let parsedUrl;
    try {
      parsedUrl = new URL(url);
    } catch {
      throw new Error('fixture: unexpected url');
    }
    if (
      parsedUrl.pathname !== '/v1/chat/completions' ||
      url !== 'https://fixture.invalid/v1/chat/completions'
    ) {
      throw new Error('fixture: unexpected url');
    }
    if (init.method !== 'POST') {
      throw new Error('fixture: unexpected method');
    }
    const body = init.body ? JSON.parse(init.body) : {};
    const messages = Array.isArray(body.messages) ? body.messages : [];
    const last = messages.length > 0 ? messages[messages.length - 1] : null;
    const content = typeof last?.content === 'string' ? last.content : '';
    const signal = init.signal;

    if (content.includes('__exit__')) {
      process.exit(7);
    }
    if (content.includes('__error_401__')) {
      return new Response(
        '{"error":{"message":"secret upstream body for fixture-user-text"}}',
        { status: 401, headers: { 'content-type': 'application/json' } },
      );
    }
    if (content.includes('__rate_429__')) {
      return new Response('{"error":"slow down"}', { status: 429 });
    }
    if (content.includes('__hang__')) {
      await waitForAbort(signal);
      return new Response('', { status: 500 });
    }
    if (content.includes('__slow__')) {
      return slowResponse(signal);
    }
    if (content.includes('__stall_ignore_abort__')) {
      return stalledReaderResponse();
    }
    if (content.includes('__cancel_status__')) {
      return cancelStatusResponse();
    }
    if (content.includes('__stream_error__')) {
      return failingStreamResponse();
    }
    const model = typeof body.model === 'string' ? body.model : 'fixture';
    return streamEvents(ssePayload(model), signal);
  };

  return {
    config(config) {
      if (
        config &&
        typeof config === 'object' &&
        config.provider &&
        config.provider[site]
      ) {
        config.provider[site].name = site;
      }
    },
    provider: {
      async models(providerConfig, options) {
        if (!options || !('auth' in options) || options.auth !== null) {
          throw new Error('fixture: provider.models expects no credentials');
        }
        return [
          {
            id: `${site}-fixture-model`,
            object: 'model',
            owned_by: site,
            configName:
              providerConfig && typeof providerConfig.name === 'string'
                ? providerConfig.name
                : null,
          },
        ];
      },
    },
    auth: {
      async loader(getAuth) {
        const auth = await getAuth();
        if (auth !== null) throw new Error('fixture: unexpected credentials');
        return { fetch: mockFetch };
      },
    },
  };
}

export function QoderAuthPlugin(_context) {
  console.log('fixture stdout noise that must not reach the protocol');
  process.stderr.write('fixture stderr noise\n');
  return createHooks('qoder');
}

export function QoderCNAuthPlugin(_context) {
  console.log('fixture stdout noise that must not reach the protocol');
  process.stderr.write('fixture stderr noise\n');
  return createHooks('qoder-cn');
}
