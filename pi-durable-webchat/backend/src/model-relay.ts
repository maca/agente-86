import { createServer, type IncomingMessage, type Server, type ServerResponse } from "node:http";
import { chmod, lstat, mkdir, readFile, rm } from "node:fs/promises";
import { dirname } from "node:path";

/** Origin only: llm.baseUrl may already end in /v1, and the incoming path has it too. */
function upstreamOrigin(baseUrl: string): string {
  const url = new URL(baseUrl);
  return url.origin;
}

const MAX_BODY = 16 * 1024 * 1024;

export interface ModelRelayOptions {
  socketPath: string;
  baseUrl: string;
  apiKeyFile: string;
  chatModel: string;
  embeddingModel: string;
}

async function body(request: IncomingMessage): Promise<Buffer> {
  const chunks: Buffer[] = [];
  let size = 0;
  for await (const chunk of request) {
    size += chunk.length;
    if (size > MAX_BODY) throw new Error("request body too large");
    chunks.push(chunk);
  }
  return Buffer.concat(chunks);
}

function json(response: ServerResponse, status: number, value: unknown): void {
  const data = JSON.stringify(value);
  response.writeHead(status, { "content-type": "application/json", "content-length": Buffer.byteLength(data) });
  response.end(data);
}

export class ModelRelay {
  readonly server: Server;
  readonly options: ModelRelayOptions;
  private readonly upstream: string;
  private key = "";

  constructor(options: ModelRelayOptions) {
    this.options = options;
    this.upstream = upstreamOrigin(options.baseUrl);
    this.server = createServer((request, response) => {
      void this.handle(request, response).catch((error: unknown) => {
        if (!response.headersSent) json(response, 502, { error: { message: error instanceof Error ? error.message : String(error) } });
        else response.destroy(error instanceof Error ? error : undefined);
      });
    });
  }

  async listen(): Promise<void> {
    this.key = (await readFile(this.options.apiKeyFile, "utf8")).trim();
    if (!this.key) throw new Error("empty oMLX API key");
    await mkdir(dirname(this.options.socketPath), { recursive: true, mode: 0o700 });
    await chmod(dirname(this.options.socketPath), 0o700);
    try {
      const info = await lstat(this.options.socketPath);
      if (!info.isSocket()) throw new Error(`refusing to replace non-socket ${this.options.socketPath}`);
      await rm(this.options.socketPath);
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
    }
    await new Promise<void>((resolve, reject) => {
      this.server.once("error", reject);
      this.server.listen(this.options.socketPath, () => {
        this.server.off("error", reject);
        resolve();
      });
    });
    await chmod(this.options.socketPath, 0o600);
  }

  async close(): Promise<void> {
    this.server.closeAllConnections();
    if (this.server.listening) await new Promise<void>((resolve) => this.server.close(() => resolve()));
    await rm(this.options.socketPath, { force: true });
  }

  private async handle(request: IncomingMessage, response: ServerResponse): Promise<void> {
    const path = request.url?.split("?", 1)[0];
    if (request.method === "GET" && path === "/v1/models") {
      json(response, 200, {
        object: "list",
        data: [this.options.chatModel, this.options.embeddingModel].map((id) => ({ id, object: "model", owned_by: "omlx" })),
      });
      return;
    }
    const route = path === "/v1/chat/completions" ? this.options.chatModel
      : path === "/v1/embeddings" ? this.options.embeddingModel : undefined;
    if (request.method !== "POST" || route === undefined) {
      json(response, 404, { error: { message: "route not available to chats" } });
      return;
    }
    const input = await body(request);
    let payload: { model?: unknown };
    try {
      payload = JSON.parse(input.toString("utf8"));
    } catch {
      json(response, 400, { error: { message: "invalid JSON" } });
      return;
    }
    if (payload.model !== route) {
      json(response, 403, { error: { message: "model not allowed" } });
      return;
    }
    const controller = new AbortController();
    response.on("close", () => controller.abort());
    const result = await fetch(this.upstream + path, {
      method: "POST",
      headers: { "content-type": "application/json", authorization: `Bearer ${this.key}` },
      body: input,
      signal: controller.signal,
    });
    response.writeHead(result.status, {
      "content-type": result.headers.get("content-type") ?? "application/json",
      "cache-control": "no-store",
    });
    if (!result.body) {
      response.end();
      return;
    }
    try {
      for await (const chunk of result.body) response.write(chunk);
      response.end();
    } catch (error) {
      response.destroy(error instanceof Error ? error : undefined);
    }
  }
}
