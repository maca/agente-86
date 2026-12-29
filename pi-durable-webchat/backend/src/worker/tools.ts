import { readFile } from "node:fs/promises";
import { join } from "node:path";
import type { Context } from "@earendil-works/chord/context";
import { defineExtension, defineTool, section, type Extension } from "@earendil-works/pi-durable";
import { NodeExecutionEnv } from "@earendil-works/pi-durable/env/node";
import type { ShellExecOptions } from "@earendil-works/pi-durable/env";
import { createBashTool, createEditTool, createReadTool, createWriteTool } from "@earendil-works/pi-durable/tools";
import { int, obj, opt, str } from "@earendil-works/pi-schema";
import type { FileService } from "../../../../pi-webchat/backend/src/files.ts";
import { unixFetch } from "./unix-fetch.ts";
import { formatLocalNow } from "./time.ts";

const RESEARCH_OFF = "Research is off. Ask the user to switch it on beside the message box.";

export class ToolEnvironment extends NodeExecutionEnv {
  private readonly baseEnv: Record<string, string>;

  constructor(cwd: string, baseEnv: Record<string, string>) {
    super({ cwd, shellEnv: baseEnv });
    this.baseEnv = baseEnv;
  }

  override async exec(command: string | readonly string[], options: ShellExecOptions | undefined, context: Context) {
    return super.exec(
      command,
      { ...options, env: { ...this.baseEnv, ...(options?.env ?? {}) }, inheritEnv: false },
      context,
    );
  }
}

export function buildToolEnvironment(
  options: { state: string; scratch: string; sockDir: string },
  inputEnvironment: Record<string, string>,
): Record<string, string> {
  const env: Record<string, string> = {};
  for (const key of ["HOME", "TMPDIR", "PATH", "LANG"]) {
    const value = process.env[key];
    if (value !== undefined) env[key] = value;
  }
  env.HOME ??= options.state;
  env.TMPDIR ??= options.state;
  env.PATH ??= "/usr/bin:/bin";
  env.LANG ??= "C.UTF-8";
  Object.assign(env, inputEnvironment);
  env.SCRATCH = options.scratch;
  env.OPENAI_BASE_URL = `unix://${join(options.sockDir, "model.sock")}`;
  env.XDG_CACHE_HOME = join(options.scratch, ".cache");
  return env;
}

function output(text: string, isError = false) {
  return { output: [{ type: "text" as const, text }], isError };
}

async function research(
  socketPath: string,
  path: "/search" | "/fetch",
  payload: unknown,
  signal: AbortSignal | undefined,
): Promise<ReturnType<typeof output>> {
  let response: Response;
  try {
    response = await unixFetch(socketPath)(`http://research${path}`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(payload),
      signal,
    });
  } catch (error) {
    if (signal?.aborted) throw error;
    return output(RESEARCH_OFF);
  }
  let data: unknown;
  try {
    data = await response.json();
  } catch {
    data = { error: `research returned ${response.status}` };
  }
  const record = typeof data === "object" && data !== null ? data as Record<string, unknown> : {};
  if (!response.ok || typeof record.error === "string") {
    const message = typeof record.error === "string" ? record.error : `research returned ${response.status}`;
    return output(`Research failed: ${message}`, true);
  }
  return output(JSON.stringify(data));
}

export function createExtension(input: {
  root: string;
  scratch: string;
  sockDir: string;
  systemPrompt: string;
  files: FileService;
}): Extension {
  const researchSocket = join(input.sockDir, "research.sock");
  const webSearch = defineTool({
    name: "web_search",
    description: "Search the web. Works only while the user has enabled research for this chat.",
    parameters: obj({
      query: str({ description: "Search query" }),
      maxResults: opt(int({ description: "Maximum results, 1 to 10", minimum: 1, maximum: 10 })),
    }),
    replay: "safe",
    async execute(args, _api, context) {
      const payload = args.maxResults === undefined
        ? { query: args.query }
        : { query: args.query, maxResults: args.maxResults };
      return research(researchSocket, "/search", payload, context.abortSignal);
    },
  });
  const webFetch = defineTool({
    name: "web_fetch",
    description: "Fetch a public web page as readable text. Works only while the user has enabled research for this chat.",
    parameters: obj({ url: str({ description: "Public http or https URL" }) }),
    replay: "safe",
    async execute(args, _api, context) {
      return research(researchSocket, "/fetch", { url: args.url }, context.abortSignal);
    },
  });
  const shareFile = defineTool({
    name: "share_file",
    description: "Offer a file to the user in the web chat to view or download. The file must stay in place because it is read when opened.",
    parameters: obj({ path: str({ description: "File path, relative to the working directory unless absolute", minLength: 1 }) }),
    replay: "safe",
    async execute(args) {
      const shared = await input.files.share({ path: args.path }, input.root);
      return { output: shared.content, details: shared.details };
    },
  });

  const promptSection = section("prompt", () => {
    const now = formatLocalNow(new Date());
    return input.systemPrompt
      .replaceAll("{now}", now)
      .replaceAll("{date}", now)
      .replaceAll("{scratch}", input.scratch);
  }, { tag: false });
  const agentsSection = section("agents", async () => {
    try {
      return await readFile(join(input.root, "AGENTS.md"), "utf8");
    } catch (error) {
      const code = (error as NodeJS.ErrnoException).code;
      if (code === "ENOENT" || code === "ENOTDIR") return undefined;
      throw error;
    }
  }, { tag: false });

  return defineExtension({
    name: "durable-webchat",
    sections: [promptSection, agentsSection],
    tools: [
      createReadTool(),
      createWriteTool(),
      createEditTool(),
      createBashTool(),
      webSearch,
      webFetch,
      shareFile,
    ],
  });
}
