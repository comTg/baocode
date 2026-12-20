// Self-written test-only fixture. The package name and version are synthetic
// placeholders for the plugin host checks; this is not the reviewed/approved
// package. It has no account, credentials, network, file access or tool
// execution, and only returns synthetic catalogs, SSE text and one synthetic
// tool proposal.

const SITES = {
  qoder: { id: "qoder", name: "Qoder", model: "fixture-chat" },
  "qoder-cn": { id: "qoder-cn", name: "Qoder CN", model: "fixture-cn-chat" },
};

const CHAT_URL = "https://fixture.invalid/v1/chat/completions";
const PREVIEW_TOOL_SENTINEL = "__preview_tool__";
const TOOL_CALL_ID = "call_preview_1";
const TOOL_FALLBACK_NAME = "preview_echo";
const FIRST_SEGMENT = "模拟首段";
const SECOND_SEGMENT = "，模拟结束。";
const TOOL_SUCCESS_TEXT = "模拟工具成功";
const TOOL_ARGUMENTS_FIRST = '{"input":"模拟';
const TOOL_ARGUMENTS_SECOND = '工具参数"}';

function abortError() {
  const error = new Error("aborted");
  error.name = "AbortError";
  return error;
}

function delay(ms, signal) {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      reject(abortError());
      return;
    }
    const onAbort = () => {
      clearTimeout(timer);
      reject(abortError());
    };
    const timer = setTimeout(() => {
      signal?.removeEventListener?.("abort", onAbort);
      resolve();
    }, ms);
    signal?.addEventListener?.("abort", onAbort, { once: true });
  });
}

function chunk(model, delta, { finishReason = null, choices, usage } = {}) {
  const event = {
    id: "chatcmpl-preview",
    object: "chat.completion.chunk",
    created: 1,
    model,
    choices: choices ?? [
      { index: 0, delta, finish_reason: finishReason },
    ],
  };
  if (usage !== undefined) event.usage = usage;
  return event;
}

function sse(event) {
  return `data: ${JSON.stringify(event)}\n\n`;
}

function splitInside(buffer, needle) {
  const at = buffer.indexOf(Buffer.from(needle, "utf8"));
  if (at < 0 || at + 2 >= buffer.length) return [buffer];
  return [
    buffer.subarray(0, at + 1),
    buffer.subarray(at + 1, at + 2),
    buffer.subarray(at + 2),
  ];
}

function stepsForNormal(model) {
  const first = Buffer.from(
    sse(chunk(model, { role: "assistant", content: FIRST_SEGMENT })),
    "utf8",
  );
  const second = Buffer.from(
    sse(chunk(model, { content: SECOND_SEGMENT })),
    "utf8",
  );
  const finish = Buffer.from(
    sse(chunk(model, {}, { finishReason: "stop" })),
    "utf8",
  );
  const usage = Buffer.from(
    sse(
      chunk(model, {}, {
        choices: [],
        usage: { prompt_tokens: 20, completion_tokens: 8, total_tokens: 28 },
      }),
    ),
    "utf8",
  );
  const steps = [];
  for (const bytes of splitInside(first, FIRST_SEGMENT[0])) {
    steps.push({ bytes, delay: 0 });
  }
  let delayNext = 100;
  for (const bytes of splitInside(second, SECOND_SEGMENT[0])) {
    steps.push({ bytes, delay: delayNext });
    delayNext = 0;
  }
  steps.push({ bytes: finish, delay: 0 });
  steps.push({ bytes: usage, delay: 0 });
  steps.push({ bytes: Buffer.from("data: [DONE]\n\n", "utf8"), delay: 0 });
  return steps;
}

function stepsForToolProposal(model, toolName) {
  const first = Buffer.from(
    sse(
      chunk(model, {
        role: "assistant",
        tool_calls: [
          {
            index: 0,
            id: TOOL_CALL_ID,
            type: "function",
            function: { name: toolName, arguments: TOOL_ARGUMENTS_FIRST },
          },
        ],
      }),
    ),
    "utf8",
  );
  const second = Buffer.from(
    sse(
      chunk(model, {
        tool_calls: [
          {
            index: 0,
            function: { arguments: TOOL_ARGUMENTS_SECOND },
          },
        ],
      }),
    ),
    "utf8",
  );
  const finish = Buffer.from(
    sse(chunk(model, {}, { finishReason: "tool_calls" })),
    "utf8",
  );
  const usage = Buffer.from(
    sse(
      chunk(model, {}, {
        choices: [],
        usage: { prompt_tokens: 24, completion_tokens: 10, total_tokens: 34 },
      }),
    ),
    "utf8",
  );
  const steps = [];
  for (const bytes of splitInside(first, "模")) {
    steps.push({ bytes, delay: 0 });
  }
  steps.push({ bytes: second, delay: 0 });
  steps.push({ bytes: finish, delay: 0 });
  steps.push({ bytes: usage, delay: 0 });
  steps.push({ bytes: Buffer.from("data: [DONE]\n\n", "utf8"), delay: 0 });
  return steps;
}

function stepsForToolSuccess(model) {
  return [
    {
      bytes: Buffer.from(
        sse(
          chunk(model, { role: "assistant", content: TOOL_SUCCESS_TEXT }),
        ),
        "utf8",
      ),
      delay: 0,
    },
    {
      bytes: Buffer.from(
        sse(chunk(model, {}, { finishReason: "stop" })),
        "utf8",
      ),
      delay: 0,
    },
    {
      bytes: Buffer.from(
        sse(
          chunk(model, {}, {
            choices: [],
            usage: {
              prompt_tokens: 32,
              completion_tokens: 6,
              total_tokens: 38,
            },
          }),
        ),
        "utf8",
      ),
      delay: 0,
    },
    { bytes: Buffer.from("data: [DONE]\n\n", "utf8"), delay: 0 },
  ];
}

function stepsResponse(steps, signal) {
  let index = 0;
  let cancelled = false;
  const stopped = () => cancelled || signal?.aborted === true;
  return new Response(
    new ReadableStream({
      async pull(controller) {
        if (stopped()) {
          controller.error(abortError());
          return;
        }
        if (index >= steps.length) {
          controller.close();
          return;
        }
        const step = steps[index];
        index += 1;
        if (step.delay > 0) {
          try {
            await delay(step.delay, signal);
          } catch {
            controller.error(abortError());
            return;
          }
        }
        if (stopped()) {
          controller.error(abortError());
          return;
        }
        controller.enqueue(step.bytes);
      },
      cancel() {
        cancelled = true;
      },
    }),
    { status: 200, headers: { "content-type": "text/event-stream" } },
  );
}

function contentText(message) {
  const content = message?.content;
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content
    .map((part) => {
      if (typeof part === "string") return part;
      return part && typeof part.text === "string" ? part.text : "";
    })
    .join("");
}

function lastUserText(messages) {
  for (let index = messages.length - 1; index >= 0; index -= 1) {
    if (messages[index]?.role === "user") {
      return contentText(messages[index]);
    }
  }
  return "";
}

function currentTurnMessages(messages) {
  for (let index = messages.length - 1; index >= 0; index -= 1) {
    if (messages[index]?.role === "user") {
      return messages.slice(index + 1);
    }
  }
  return [];
}

function hasMatchingToolResult(messages) {
  let pendingIds = new Set();
  let matched = false;
  for (const message of currentTurnMessages(messages)) {
    if (message?.role === "assistant" && Array.isArray(message.tool_calls)) {
      pendingIds = new Set(
        message.tool_calls
          .map((call) => call?.id)
          .filter((id) => typeof id === "string" && id.length > 0),
      );
      matched = false;
      continue;
    }
    if (message?.role !== "tool") continue;
    const id = message?.tool_call_id;
    if (
      typeof id === "string" &&
      pendingIds.has(id) &&
      id === TOOL_CALL_ID &&
      typeof message?.content === "string"
    ) {
      matched = true;
      pendingIds.delete(id);
    }
  }
  return matched;
}

function pickToolName(body) {
  const tools = Array.isArray(body?.tools) ? body.tools : [];
  for (const tool of tools) {
    const name = tool?.function?.name ?? tool?.name;
    if (typeof name === "string" && name.length > 0) return name;
  }
  return TOOL_FALLBACK_NAME;
}

function createHooks(site) {
  const mockFetch = async (url, init = {}) => {
    if (url !== CHAT_URL) throw new Error("fixture: unexpected url");
    if (init.method !== "POST") throw new Error("fixture: unexpected method");
    const body = init.body ? JSON.parse(init.body) : {};
    const messages = Array.isArray(body.messages) ? body.messages : [];
    const model = typeof body.model === "string" ? body.model : site.model;
    const signal = init.signal;
    if (lastUserText(messages) === PREVIEW_TOOL_SENTINEL) {
      if (hasMatchingToolResult(messages)) {
        return stepsResponse(stepsForToolSuccess(model), signal);
      }
      return stepsResponse(
        stepsForToolProposal(model, pickToolName(body)),
        signal,
      );
    }
    return stepsResponse(stepsForNormal(model), signal);
  };

  return {
    config(config) {
      if (
        config &&
        typeof config === "object" &&
        config.provider &&
        typeof config.provider === "object"
      ) {
        const provider = config.provider[site.id] ?? {};
        config.provider[site.id] = {
          ...provider,
          name: site.name,
          models: {
            ...(provider.models ?? {}),
            [site.model]: { id: site.model, name: site.model },
          },
        };
      }
    },
    provider: {
      async models(providerConfig, options) {
        if (!options || !("auth" in options) || options.auth !== null) {
          throw new Error("fixture: provider.models expects no credentials");
        }
        return [
          {
            id: site.model,
            object: "model",
            owned_by: site.id,
            configName:
              providerConfig && typeof providerConfig.name === "string"
                ? providerConfig.name
                : site.id,
          },
        ];
      },
    },
    auth: {
      async loader(getAuth) {
        const auth = await getAuth();
        if (auth !== null) throw new Error("fixture: unexpected credentials");
        return { fetch: mockFetch };
      },
    },
  };
}

export function QoderAuthPlugin(_context) {
  return createHooks(SITES.qoder);
}

export function QoderCNAuthPlugin(_context) {
  return createHooks(SITES["qoder-cn"]);
}
