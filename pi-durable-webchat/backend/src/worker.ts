import { chmod, mkdir } from "node:fs/promises";
import { join } from "node:path";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import { createRegistry, Harness } from "@earendil-works/pi-durable";
import { openNodeSqliteStorage } from "@earendil-works/pi-durable/storage/sqlite/node";
import { parseWorkerArgs } from "./lib/args.ts";
import { decodeJsonl, MAX_JSONL_FRAME_BYTES } from "./lib/jsonl.ts";
import {
  decodeExtensionFrame,
  MAX_MESSAGES_PER_SESSION,
  type Command,
  type ExtensionFrame,
  type NoticeLevel,
} from "../../../pi-webchat/backend/src/protocol.ts";
import { FileService } from "../../../pi-webchat/backend/src/files.ts";
import { Control } from "./worker/control.ts";
import { createModelRuntime, fetchContextWindow, PROVIDER_ID } from "./worker/model.ts";
import { buildToolEnvironment, createExtension, ToolEnvironment } from "./worker/tools.ts";
import { branchEntries, ClassicAdapter } from "./worker/wire.ts";

interface WorkerInput {
  chatId: string;
  credential: string;
  title: string | undefined;
  model: string;
  systemPrompt: string;
  environment: Record<string, string>;
}

function asObject(value: unknown): Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown>
    : {};
}

function requiredString(record: Record<string, unknown>, key: string): string {
  const value = record[key];
  if (typeof value !== "string" || value.length === 0) throw new Error(`invalid worker input: ${key}`);
  return value;
}

function parseInput(value: unknown): WorkerInput {
  const record = asObject(value);
  const environment: Record<string, string> = {};
  if (record.environment !== undefined) {
    if (record.environment === null || typeof record.environment !== "object" || Array.isArray(record.environment)) {
      throw new Error("invalid worker input: environment");
    }
    for (const [key, item] of Object.entries(record.environment)) {
      if (typeof item !== "string") throw new Error("invalid worker input: environment");
      environment[key] = item;
    }
  }
  const systemPrompt = record.systemPrompt;
  if (typeof systemPrompt !== "string") throw new Error("invalid worker input: systemPrompt");
  const title = record.title;
  if (title !== undefined && typeof title !== "string") throw new Error("invalid worker input: title");
  return {
    chatId: requiredString(record, "chatId"),
    credential: requiredString(record, "credential"),
    title: title || undefined,
    model: requiredString(record, "model"),
    systemPrompt,
    environment,
  };
}

async function readInput(): Promise<WorkerInput> {
  const chunks: Buffer[] = [];
  let size = 0;
  for await (const chunk of process.stdin) {
    const buffer = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
    const newline = buffer.indexOf(0x0a);
    if (newline >= 0) {
      chunks.push(buffer.subarray(0, newline + 1));
      break;
    }
    chunks.push(buffer);
    size += buffer.length;
    if (size > MAX_JSONL_FRAME_BYTES) throw new Error("worker input too large");
  }
  const raw = Buffer.concat(chunks);
  if (raw.length === 0) throw new Error("missing worker input");
  return parseInput(decodeJsonl(raw));
}

function errorMessage(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

function parseOptions(): ReturnType<typeof parseWorkerArgs> {
  // The launcher sets HOME to the state directory, which homedir() then reports; hide it during validation.
  const home = process.env.HOME;
  delete process.env.HOME;
  try {
    return parseWorkerArgs(process.argv.slice(2));
  } finally {
    if (home !== undefined) process.env.HOME = home;
  }
}

async function main(): Promise<void> {
  const options = parseOptions();
  const input = await readInput();
  await mkdir(options.state, { recursive: true, mode: 0o700 });
  await mkdir(options.scratch, { recursive: true, mode: 0o700 });
  await mkdir(join(options.scratch, ".cache"), { recursive: true, mode: 0o700 });
  await chmod(options.state, 0o700);
  await chmod(options.scratch, 0o700);

  const modelSocket = join(options.sockDir, "model.sock");
  const contextWindow = await fetchContextWindow(modelSocket, input.model);
  const runtime = createModelRuntime({
    socketPath: modelSocket,
    modelId: input.model,
    contextWindow,
  });
  const toolEnvironment = buildToolEnvironment(options, input.environment);
  const adapter = new ClassicAdapter({
    chatId: input.chatId,
    title: input.title,
    root: options.root,
    modelName: `${PROVIDER_ID}/${input.model}`,
    contextWindow,
  });
  const files = new FileService(
    () => ({
      cwd: options.root,
      sessionManager: {
        getSessionId: () => input.chatId,
        getBranch: () => branchEntries(adapter.view),
      },
    }),
    (frame) => adapter.writeFrame(frame),
  );
  const extension = createExtension({
    root: options.root,
    scratch: options.scratch,
    sockDir: options.sockDir,
    systemPrompt: input.systemPrompt,
    files,
  });
  const registry = createRegistry();
  registry.install(extension);

  const storage = await openNodeSqliteStorage(join(options.state, "chat.db"));
  const harness = await Harness.open(
    storage,
    {
      models: runtime.models,
      registry,
      env: () => new ToolEnvironment(options.root, toolEnvironment),
      settings: {
        extensions: [extension],
        progress: { partialIntervalMs: 25, outputIntervalMs: 25 },
        compaction: {
          enabled: true,
          reserveTokens: 16_384,
          keepRecentTokens: 20_000,
          backgroundTokens: 32_768,
        },
      },
    },
    BACKGROUND_CONTEXT,
  );
  const agent = {
    model: { provider: PROVIDER_ID, modelId: input.model },
    cwd: options.root,
    extensions: [extension],
  };
  const conversation = await harness.root(BACKGROUND_CONTEXT, { agent });
  await conversation.configure(agent, BACKGROUND_CONTEXT);

  const watch = await conversation.watch(BACKGROUND_CONTEXT, {
    min: MAX_MESSAGES_PER_SESSION,
    max: MAX_MESSAGES_PER_SESSION,
  });
  adapter.view = watch.value;
  watch.start(async (call) => {
    if (call.kind === "value") await adapter.setView(call.value);
  });

  const sendNotice = async (level: NoticeLevel, text: string): Promise<void> => {
    try {
      await adapter.writeFrame({
        op: "event", sessionId: input.chatId, t: "notice", level, text,
      });
    } catch {
      // The socket may be between reconnects; notices are best effort.
    }
  };

  let shuttingDown = false;
  const handleCommand = async (command: Command): Promise<void> => {
    if (shuttingDown) return;
    switch (command.action) {
      case "prompt":
        await conversation.submit(
          {
            type: "input",
            content: command.text,
            whenBusy: command.mode === "steer" ? "steer" : "followUp",
          },
          BACKGROUND_CONTEXT,
        );
        break;
      case "abort":
        await conversation.abort(BACKGROUND_CONTEXT);
        break;
      case "compact":
        await conversation.compact(command.text, BACKGROUND_CONTEXT);
        break;
      case "clearQueue": {
        const inbox = asObject(adapter.view?.docs["pi.inbox"]);
        const items = Array.isArray(inbox.items) ? inbox.items : [];
        for (const raw of items) {
          const item = asObject(raw);
          if ((item.mode === "steer" || item.mode === "followUp") && typeof item.id === "number") {
            await harness.abortSubmission(
              item.id as unknown as Parameters<Harness["abortSubmission"]>[0],
              BACKGROUND_CONTEXT,
              conversation.id,
            );
          }
        }
        break;
      }
      default:
        await sendNotice("warning", `Unsupported command: ${command.action}`);
        break;
    }
  };

  let commandChain: Promise<void> = Promise.resolve();
  const enqueueCommand = (command: Command): void => {
    commandChain = commandChain.then(async () => {
      try {
        await handleCommand(command);
      } catch (error) {
        await sendNotice("error", errorMessage(error));
      }
    });
  };

  const control = new Control({
    path: join(options.sockDir, "control.sock"),
    chatId: input.chatId,
    credential: input.credential,
    onReady: () => adapter.attach((frame) => control.send(frame)),
    onDisconnected: () => adapter.detach(),
    onFrame: (value) => {
      let frame: ExtensionFrame;
      try {
        frame = decodeExtensionFrame(value);
      } catch {
        return;
      }
      if (frame.op === "command") {
        if (frame.sessionId !== input.chatId) return;
        const { op: _op, ...command } = frame;
        enqueueCommand(command as Command);
      } else if (frame.op === "fileOpen" || frame.op === "fileNext" || frame.op === "fileClose") {
        if (frame.sessionId !== input.chatId) return;
        files.handleFrame(frame);
      }
    },
  });

  const shutdown = async (): Promise<void> => {
    if (shuttingDown) return;
    shuttingDown = true;
    await watch.stop().catch(() => {});
    adapter.detach();
    control.stop();
    await files.close().catch(() => {});
    await harness.close(BACKGROUND_CONTEXT).catch((error: unknown) => {
      console.error(errorMessage(error));
    });
    process.exit(0);
  };
  process.on("SIGTERM", () => { void shutdown(); });
  process.on("SIGINT", () => { void shutdown(); });

  control.start();
  harness.resume();
}

main().catch((error: unknown) => {
  console.error(errorMessage(error));
  process.exit(1);
});
