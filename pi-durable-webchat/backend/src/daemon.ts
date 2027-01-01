import { readFile } from "node:fs/promises";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { startDaemon, type Daemon } from "../../../pi-webchat/backend/src/daemon.ts";
import { parseDaemonArgs, type DaemonArgs } from "./lib/args.ts";
import { ChatRegistry } from "./lib/registry.ts";
import { Supervisor } from "./supervisor.ts";

async function loadChatEnvironment(path: string): Promise<Record<string, string>> {
  let parsed: unknown;
  try { parsed = JSON.parse(await readFile(path, "utf8")); } catch (error) {
    throw new Error(`cannot read --chat-env-file ${path}: ${error instanceof Error ? error.message : String(error)}`);
  }
  if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) {
    throw new Error("--chat-env-file must contain a JSON object of strings");
  }
  const result: Record<string, string> = {};
  for (const [key, value] of Object.entries(parsed as Record<string, unknown>)) {
    if (typeof value !== "string") throw new Error("--chat-env-file must contain a JSON object of strings");
    result[key] = value;
  }
  return result;
}

export interface DurableDaemon {
  daemon: Daemon;
  supervisor: Supervisor;
  close(): Promise<void>;
}

export async function startDurableDaemon(args: DaemonArgs, options: { uploadDir?: string } = {}): Promise<DurableDaemon> {
  const basePrompt = await readFile(new URL("../../prompts/base.md", import.meta.url), "utf8");
  const instancePrompt = await readFile(args.prompt, "utf8");
  const systemPrompt = `${basePrompt.trimEnd()}\n\n${instancePrompt}`;
  const environment = await loadChatEnvironment(args.chatEnvFile);
  const registry = await ChatRegistry.open(args.state);
  let supervisor: Supervisor | undefined;
  const daemon = await startDaemon({
    listenSocket: args.listenSocket,
    host: args.host,
    port: args.port,
    sockPath: join(args.state, "daemon", "agent.sock"),
    staticDir: args.staticDir,
    passwordFile: args.passwordFile,
    uploadDir: options.uploadDir,
    extraRoutes: (request, response, url) => {
      if (!supervisor) {
        response.writeHead(503, { "content-type": "application/json" });
        response.end('{"error":"supervisor is not ready"}');
        return true;
      }
      return supervisor.handleHttp(request, response, url);
    },
  });
  try {
    supervisor = new Supervisor({
      name: args.name,
      stateDir: args.state,
      directory: args.directory,
      launcher: args.launcher,
      model: args.model,
      embeddingModel: args.embeddingModel,
      llmBaseUrl: args.llmBaseUrl,
      llmKeyFile: args.llmKeyFile,
      searxngUrl: args.searxngUrl,
      systemPrompt,
      environment,
      registry,
      daemon,
    });
    await supervisor.start();
  } catch (error) {
    await daemon.close().catch(() => {});
    throw error;
  }
  return {
    daemon,
    supervisor,
    async close() {
      await supervisor.close();
      await daemon.close();
    },
  };
}

async function main(): Promise<void> {
  const running = await startDurableDaemon(parseDaemonArgs(process.argv.slice(2)));
  console.log(`pi-durable-webchat listening on ${running.daemon.listenSocket ?? `port ${running.daemon.port}`}`);
  let closing = false;
  const shutdown = () => {
    if (closing) return;
    closing = true;
    void running.close().finally(() => process.exit(0));
  };
  process.once("SIGINT", shutdown);
  process.once("SIGTERM", shutdown);
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  void main().catch((error) => {
    console.error(error instanceof Error ? error.message : error);
    process.exitCode = 1;
  });
}
