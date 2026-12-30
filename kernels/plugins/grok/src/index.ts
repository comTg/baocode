import { createAcpKernel } from "@baocode/kernel-acp";
import {
  findExecutable,
  parseCliArgs,
  type KernelHostContext,
} from "@baocode/kernel-sdk";
import { homedir } from "node:os";
import { join } from "node:path";

const BINARY = "grok";
const PERMISSION_MODES = ["default", "acceptEdits", "auto", "bypassPermissions"];

export const GROK_CAPABILITIES = [
  "model",
  "effort",
  "commands",
  "context",
  "usage",
  "images",
  "watchEdits",
  "mcpServers",
  "catalog",
] as const;

const text = (value: unknown): string | undefined =>
  typeof value === "string" && value.trim() ? value.trim() : undefined;

/** On PATH, else where its installer puts it. */
function executable(ctx: KernelHostContext): string {
  const configuredPath = text(ctx.config.binaryPath);
  const home = text(ctx.env.HOME) ?? text(ctx.env.USERPROFILE) ?? homedir();
  const installed = join(home, ".grok", "bin", BINARY);
  const found =
    findExecutable(BINARY, { configuredPath, env: ctx.env }) ??
    (configuredPath
      ? null
      : findExecutable(BINARY, { configuredPath: installed, env: ctx.env }) ??
        findExecutable(BINARY, {
          configuredPath: `${installed}.exe`,
          env: ctx.env,
        }));
  if (!found) throw new Error(`${configuredPath ?? BINARY} not found.`);
  return found;
}

/**
 * The permission mode goes before `agent`: without it Grok can make edits
 * without asking (`session/request_permission`). Over ACP it takes no change
 * of mode, so it is the plugin's setting, for conversations opened after.
 */
export function launchArgs(ctx: KernelHostContext): string[] {
  const mode = text(ctx.config.permissionMode) ?? "default";
  return [
    "--permission-mode",
    PERMISSION_MODES.includes(mode) ? mode : "default",
    "agent",
    "--no-leader",
    "stdio",
    ...parseCliArgs(text(ctx.config.extraArgs)),
  ];
}

export default createAcpKernel({
  id: "grok",
  binary: BINARY,
  loginHint: "Run `grok login` in a terminal.",
  homepage: "https://x.ai",
  capabilities: [...GROK_CAPABILITIES],
  resolveLaunch: (ctx, cwd) => ({
    command: executable(ctx),
    args: launchArgs(ctx),
    cwd,
  }),
});
