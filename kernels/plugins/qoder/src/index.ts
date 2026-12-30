import { createAcpKernel } from "@baocode/kernel-acp";
import {
  defineKernel,
  findExecutable,
  parseCliArgs,
  type KernelHostContext,
} from "@baocode/kernel-sdk";
import { quotaOf, readUsage } from "./account.ts";

const BINARY = "qoder";
const ALTERNATES = ["qodercli"];
const INSTALL_COMMAND = "npm install -g @qoder-ai/qodercli";
const TOKEN = "QODER_PERSONAL_ACCESS_TOKEN";
const USAGE = "QODER_EXPOSE_TOKEN_USAGE";

export const QODER_CAPABILITIES = [
  "model",
  "mode",
  "commands",
  "context",
  "usage",
  "quota",
  "images",
  "watchEdits",
  "mcpServers",
  "catalog",
] as const;

const text = (value: unknown): string | undefined =>
  typeof value === "string" && value.trim() ? value.trim() : undefined;

/**
 * Its token when one is set here, and each turn's tokens told unless the user
 * set that variable. The China edition's variables are another account's.
 */
export function environment(
  ctx: KernelHostContext,
): Record<string, string | undefined> {
  const token = text(ctx.secrets.accessToken);
  return {
    QODERCN_PERSONAL_ACCESS_TOKEN: undefined,
    QODERCN_EXPOSE_TOKEN_USAGE: undefined,
    [USAGE]: ctx.env[USAGE] ?? "1",
    ...(token ? { [TOKEN]: token } : {}),
  };
}

function executable(ctx: KernelHostContext): string {
  const configuredPath = text(ctx.config.binaryPath);
  const found = findExecutable(BINARY, {
    configuredPath,
    alternates: ALTERNATES,
    env: ctx.env,
  });
  if (!found) {
    throw new Error(
      `${configuredPath ?? BINARY} not found. Install with: ${INSTALL_COMMAND}`,
    );
  }
  return found;
}

const acp = createAcpKernel({
  id: "qoder",
  binary: BINARY,
  alternateBinaries: ALTERNATES,
  installCommand: INSTALL_COMMAND,
  loginHint: "Run `qoder` in a terminal and sign in with /login.",
  homepage: "https://docs.qoder.com/cli/acp",
  capabilities: [...QODER_CAPABILITIES],
  env: environment,
  resolveLaunch: (ctx, cwd) => ({
    command: executable(ctx),
    // Every conversation starts in the mode that asks, whatever the CLI's own
    // settings say; another is chosen in the composer.
    args: [
      "--acp",
      "--permission-mode",
      "default",
      ...parseCliArgs(text(ctx.config.extraArgs)),
    ],
    cwd,
    env: environment(ctx),
  }),
});

export default defineKernel({
  ...acp,
  async getQuota(ctx) {
    const env = { ...ctx.env, ...environment(ctx) };
    const usage = await readUsage(executable(ctx), env, {
      cwd: ctx.pluginDataDir,
      token: env[TOKEN],
    });
    return quotaOf(usage);
  },
});
