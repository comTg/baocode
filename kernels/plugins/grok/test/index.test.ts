import { describe, expect, test } from "bun:test";
import { existsSync, readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import type { KernelHostContext } from "@baocode/kernel-sdk";
import plugin, { GROK_CAPABILITIES, launchArgs } from "../src/index.ts";

const DIR = resolve(import.meta.dir, "..");
const host = (config: Record<string, unknown> = {}) =>
  ({ config, secrets: {}, env: { ...process.env }, log() {} }) as unknown as KernelHostContext;

describe("grok", () => {
  test("its manifest says what it can do", () => {
    const pkg = JSON.parse(readFileSync(join(DIR, "package.json"), "utf8"));
    expect(pkg.baocode.id).toBe("grok");
    expect(pkg.baocode.capabilities).toEqual([...GROK_CAPABILITIES]);
    expect(pkg.baocode.configSchema.permissionMode.default).toBe("default");
    expect(existsSync(join(DIR, pkg.baocode.entry))).toBe(true);
  });

  test("it asks unless told otherwise, the mode before `agent`", () => {
    const asks = ["--permission-mode", "default", "agent", "--no-leader", "stdio"];
    expect(launchArgs(host())).toEqual(asks);
    expect(launchArgs(host({ permissionMode: "anything" }))).toEqual(asks);
    expect(launchArgs(host({ permissionMode: "bypassPermissions" }))[1]).toBe("bypassPermissions");
    expect(launchArgs(host({ extraArgs: "--debug" }))).toEqual([...asks, "--debug"]);
  });

  test("a path set that is not there is told of", async () => {
    const health = await plugin.checkHealth!(host({ binaryPath: join(DIR, "none") }));
    expect(health.status).toBe("failed");
  });
});
