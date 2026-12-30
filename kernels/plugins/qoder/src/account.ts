import {
  killProcessTreeBestEffort,
  resolveSpawnCommand,
  spawnProcessTree,
  type PluginQuotaGroup,
  type PluginQuotaSnapshot,
} from "@baocode/kernel-sdk";

const TIMEOUT_MS = 15_000;

/** The CLI's SDK daemon, apart from ACP: no session or prompt is opened. */
const DAEMON_ARGS = ["--sdk", "--tools", "", "--strict-mcp-config"];

type Json = Record<string, unknown>;

/**
 * The account's usage as the daemon's `get_usage_info` gives it; null where
 * the CLI does not speak this version of the daemon's protocol, or is late.
 */
export async function readUsage(
  command: string,
  env: Record<string, string | undefined>,
  opts: { cwd: string; token?: string; timeoutMs?: number },
): Promise<Json | null> {
  const run = resolveSpawnCommand(command, DAEMON_ARGS, { env });
  const child = spawnProcessTree([run.command, ...run.args], {
    cwd: opts.cwd,
    env: { ...env, QODER_AGENT_SDK_DAEMON: "1" },
    stdin: "pipe",
    stdout: "pipe",
    stderr: "ignore",
  });
  const waiting = new Map<string, (body: Json | null) => void>();
  let over = false;
  const giveUp = () => {
    over = true;
    for (const settle of waiting.values()) settle(null);
    waiting.clear();
  };
  const take = (line: string) => {
    let message: Json;
    try {
      message = JSON.parse(line) as Json;
    } catch {
      return;
    }
    if (message?.type !== "control_response") return;
    const response = message.response as Json | undefined;
    const id = String(response?.request_id);
    const settle = waiting.get(id);
    waiting.delete(id);
    settle?.(response?.subtype === "success" ? (response.response as Json) : null);
  };
  void (async () => {
    const decoder = new TextDecoder();
    let rest = "";
    for await (const chunk of child.stdout as ReadableStream<Uint8Array>) {
      const lines = (rest + decoder.decode(chunk, { stream: true })).split("\n");
      rest = lines.pop() ?? "";
      for (const line of lines) if (line.trim()) take(line);
    }
  })().then(giveUp, giveUp);
  const timer = setTimeout(giveUp, opts.timeoutMs ?? TIMEOUT_MS);

  const stdin = child.stdin as { write(text: string): unknown; flush(): unknown };
  const request = (operation: string, args: Json = {}) =>
    new Promise<Json | null>((settle) => {
      if (over) return settle(null);
      waiting.set(operation, settle);
      stdin.write(
        `${JSON.stringify({
          type: "control_request",
          request_id: operation,
          request: { type: `daemon.${operation}`, ...args },
        })}\n`,
      );
      stdin.flush();
    });

  try {
    const hello = await request("initialize", {
      daemon_protocol_version: 2,
      sdk_version: "1.0.61",
      capabilities: ["multi_session_v2"],
      auth: opts.token
        ? { type: "accessToken", accessToken: opts.token }
        : { type: "qodercli" },
    });
    const can = Array.isArray(hello?.capabilities) ? hello.capabilities : [];
    if (hello?.daemon_protocol_version !== 2 || !can.includes("daemon_queries_v1")) {
      return null;
    }
    const answer = await request("get_usage_info");
    return (answer?.usage as Json | undefined) ?? null;
  } finally {
    clearTimeout(timer);
    giveUp();
    killProcessTreeBestEffort(child, { signal: "SIGTERM" });
  }
}

const PACKS = [
  ["userQuota", { en: "Plan Credits", zh: "套餐 Credits", vi: "Credits của gói" }],
  ["addOnQuota", { en: "Add-on Credits", zh: "加购 Credits", vi: "Credits mua thêm" }],
  ["orgResourcePackage", { en: "Team Credits", zh: "团队 Credits", vi: "Credits của nhóm" }],
] as const;

const count = (value: unknown): number | undefined =>
  typeof value === "number" && Number.isFinite(value) && value >= 0
    ? value
    : undefined;

/** What is left of each pack of Credits the account has. */
export function quotaOf(usage: Json | null): PluginQuotaSnapshot {
  const buckets: PluginQuotaGroup["buckets"] = [];
  const resets = count(usage?.expiresAt);
  for (const [id, name] of PACKS) {
    const pack = usage?.[id] as Json | undefined;
    const left = count(pack?.remaining);
    const total = count(pack?.total) ?? count(pack?.cap);
    // An account without a team's pack is told of one that holds nothing.
    if (left === undefined || !total || pack?.available === false) continue;
    buckets.push({
      id,
      window: "billing",
      name,
      remainingFraction: Math.min(1, left / total),
      description: `${left} / ${total}`,
      ...(id === "userQuota" && resets
        ? { resetTime: new Date(resets).toISOString() }
        : {}),
    });
  }
  return {
    updatedAt: Date.now(),
    groups: buckets.length ? [{ name: "Qoder", buckets }] : [],
  };
}
