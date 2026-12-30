import { afterAll, describe, expect, test } from "bun:test";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import type { KernelHostContext } from "@baocode/kernel-sdk";
import { quotaOf, readUsage } from "../src/account.ts";
import plugin, { environment, QODER_CAPABILITIES } from "../src/index.ts";

const DIR = resolve(import.meta.dir, "..");
const scratch = mkdtempSync(join(tmpdir(), "baocode-qoder-"));
// A daemon let go of may hold the folder for a moment more, on Windows.
afterAll(async () => {
  for (let left = 40; ; left--) {
    try {
      return rmSync(scratch, { recursive: true, force: true });
    } catch (error) {
      if (left === 0) throw error;
      await Bun.sleep(50);
    }
  }
});

const host = (over: Partial<KernelHostContext> = {}) =>
  ({ config: {}, secrets: {}, env: { ...process.env }, pluginDataDir: scratch, log() {}, ...over }) as KernelHostContext;

/** A daemon that answers as Qoder's does, from [answers] by operation. */
function daemon(answers: Record<string, unknown>): string {
  const file = join(scratch, `daemon-${Object.keys(answers).length}.ts`);
  writeFileSync(
    file,
    `const answers = ${JSON.stringify(answers)};
for await (const line of console) {
  const { request_id: id, request } = JSON.parse(line);
  const response = answers[request.type.replace("daemon.", "")];
  if (response) console.log(JSON.stringify({ type: "control_response", response: { subtype: "success", request_id: id, response } }));
}`,
  );
  if (process.platform === "win32") {
    writeFileSync(`${file}.cmd`, `@echo off\r\n"${process.execPath}" "${file}" %*\r\n`);
    return `${file}.cmd`;
  }
  writeFileSync(`${file}.sh`, `#!/bin/sh\nexec "${process.execPath}" "${file}" "$@"\n`, { mode: 0o755 });
  return `${file}.sh`;
}

describe("qoder", () => {
  test("its manifest says what it can do", () => {
    const pkg = JSON.parse(readFileSync(join(DIR, "package.json"), "utf8"));
    expect(pkg.baocode.id).toBe("qoder");
    expect(pkg.baocode.capabilities).toEqual([...QODER_CAPABILITIES]);
    expect(pkg.baocode.configSchema.accessToken.secret).toBe(true);
    expect(existsSync(join(DIR, pkg.baocode.entry))).toBe(true);
    expect(existsSync(join(DIR, pkg.baocode.icon.svg))).toBe(true);
  });

  test("the China edition's account is kept out, and tokens are told", () => {
    const env = environment(host({ env: { QODERCN_PERSONAL_ACCESS_TOKEN: "cn" }, secrets: { accessToken: " pat " } }));
    expect(env.QODERCN_PERSONAL_ACCESS_TOKEN).toBeUndefined();
    expect(env.QODER_PERSONAL_ACCESS_TOKEN).toBe("pat");
    expect(env.QODER_EXPOSE_TOKEN_USAGE).toBe("1");
    expect(environment(host({ env: { QODER_EXPOSE_TOKEN_USAGE: "0" } })).QODER_EXPOSE_TOKEN_USAGE).toBe("0");
  });

  test("a missing CLI is told of, with how to install it", async () => {
    const health = await plugin.checkHealth!(host({ config: { binaryPath: join(scratch, "none") } }));
    expect(health.status).toBe("failed");
    expect(health.installCommand).toContain("@qoder-ai/qodercli");
  });

  test("the packs of Credits an account has, and only those", () => {
    const { groups } = quotaOf({
      expiresAt: 1800261072000,
      userQuota: { total: 3000, used: 1460, remaining: 1540 },
      addOnQuota: { total: 200, remaining: 0 },
      orgResourcePackage: { cap: -1, remaining: 0, available: false },
    });
    expect(groups).toHaveLength(1);
    expect(groups[0].buckets.map((b) => [b.id, b.remainingFraction])).toEqual([
      ["userQuota", 1540 / 3000],
      ["addOnQuota", 0],
    ]);
    expect(groups[0].buckets[0].resetTime).toStartWith("2027-01-");
    expect(quotaOf(null).groups).toEqual([]);
  });

  test("the daemon is asked for the usage", async () => {
    const usage = { userQuota: { total: 10, remaining: 4 } };
    const command = daemon({
      initialize: { daemon_protocol_version: 2, capabilities: ["multi_session_v2", "daemon_queries_v1"] },
      get_usage_info: { usage },
    });
    expect(await readUsage(command, process.env, { cwd: scratch })).toEqual(usage);
  });

  test("another version of the daemon, and one that says nothing, give none", async () => {
    const old = daemon({ initialize: { daemon_protocol_version: 1, capabilities: [] } });
    expect(await readUsage(old, process.env, { cwd: scratch })).toBeNull();
    expect(await readUsage(daemon({}), process.env, { cwd: scratch, timeoutMs: 300 })).toBeNull();
  });
});
