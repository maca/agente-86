import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { createConnection } from "node:net";
import { join, resolve } from "node:path";
import { startDaemon } from "../src/daemon.ts";
import type { ExtensionFrame, FileReplyFrame } from "../src/protocol.ts";

async function run(command: string, args: string[]): Promise<string> {
  return new Promise((resolveRun, reject) => {
    const child = spawn(command, args, { stdio: ["ignore", "pipe", "pipe"] });
    let stdout = "";
    let stderr = "";
    child.stdout.setEncoding("utf8");
    child.stderr.setEncoding("utf8");
    child.stdout.on("data", (data: string) => { stdout += data; });
    child.stderr.on("data", (data: string) => { stderr += data; });
    const timer = setTimeout(() => child.kill(), 30_000);
    child.on("error", (error) => {
      clearTimeout(timer);
      reject(error);
    });
    child.on("close", (status) => {
      clearTimeout(timer);
      if (status === 0) resolveRun(stdout.trim());
      else reject(new Error(`${command} ${args.join(" ")}\n${stdout}\n${stderr}`));
    });
  });
}

interface NativeDownload {
  guid: string;
  suggestedFilename: string;
  url: string;
  state: string;
  path: string;
}

class DownloadMonitor {
  private readonly socket: WebSocket;
  private readonly directory: string;
  private readonly pending = new Map<number, { resolve(value: unknown): void; reject(error: Error): void }>();
  private readonly downloads = new Map<string, NativeDownload>();
  private readonly waiters = new Set<(download?: NativeDownload) => void>();
  private nextId = 1;

  private constructor(socket: WebSocket, directory: string) {
    this.socket = socket;
    this.directory = directory;
    socket.addEventListener("message", (event) => {
      const message = JSON.parse(String(event.data)) as {
        id?: number;
        result?: unknown;
        error?: { message: string };
        method?: string;
        params?: Record<string, string>;
      };
      if (message.id !== undefined) {
        const request = this.pending.get(message.id);
        this.pending.delete(message.id);
        if (message.error) request?.reject(new Error(message.error.message));
        else request?.resolve(message.result);
        return;
      }
      const params = message.params;
      if (!params) return;
      if (message.method === "Browser.downloadWillBegin") {
        this.downloads.set(params.guid, {
          guid: params.guid,
          suggestedFilename: params.suggestedFilename,
          url: params.url,
          state: "inProgress",
          path: join(this.directory, params.guid),
        });
      } else if (message.method === "Browser.downloadProgress") {
        const download = this.downloads.get(params.guid);
        if (download) download.state = params.state;
      }
      this.publish();
    });
  }

  static async start(url: string, directory: string): Promise<DownloadMonitor> {
    const socket = new WebSocket(url);
    await new Promise<void>((resolveOpen, reject) => {
      socket.addEventListener("open", () => resolveOpen(), { once: true });
      socket.addEventListener("error", () => reject(new Error("CDP download monitor failed to connect")), { once: true });
    });
    const monitor = new DownloadMonitor(socket, directory);
    await monitor.call("Browser.setDownloadBehavior", { behavior: "allowAndName", downloadPath: directory, eventsEnabled: true });
    return monitor;
  }

  waitFor(suggestedFilename: string): Promise<NativeDownload> {
    return new Promise((resolveDownload, reject) => {
      const timer = setTimeout(() => {
        this.waiters.delete(check);
        reject(new Error(`Chrome did not complete ${suggestedFilename}`));
      }, 10_000);
      const check = (download?: NativeDownload) => {
        if (download?.suggestedFilename !== suggestedFilename) return;
        if (download.state === "canceled") {
          clearTimeout(timer);
          this.waiters.delete(check);
          reject(new Error(`Chrome canceled ${suggestedFilename}`));
        } else if (download.state === "completed") {
          clearTimeout(timer);
          this.waiters.delete(check);
          this.downloads.delete(download.guid);
          resolveDownload(download);
        }
      };
      this.waiters.add(check);
      this.publish();
    });
  }

  close(): void {
    this.socket.close();
  }

  private call(method: string, params: Record<string, unknown>): Promise<unknown> {
    const id = this.nextId++;
    return new Promise((resolveCall, reject) => {
      this.pending.set(id, { resolve: resolveCall, reject });
      this.socket.send(JSON.stringify({ id, method, params }));
    });
  }

  private publish(): void {
    for (const check of [...this.waiters]) {
      for (const download of this.downloads.values()) check(download);
      check();
    }
  }
}

async function evaluate(expression: string): Promise<string> {
  return run("agent-browser", ["eval", expression]);
}

async function waitFor(predicate: () => boolean, message: string): Promise<void> {
  const deadline = Date.now() + 2000;
  while (!predicate()) {
    if (Date.now() > deadline) throw new Error(message);
    await new Promise((resolveWait) => setTimeout(resolveWait, 5));
  }
}

const dir = await mkdtemp(join(process.cwd(), ".pi-webchat-browser-test-"));
const daemon = await startDaemon({
  port: 0,
  sockPath: join(dir, "daemon.sock"),
  staticDir: resolve("frontend/static"),
  fileTimeoutMs: 2000,
});
const socket = createConnection(daemon.sockPath);
let chromeStarted = false;
let monitor: DownloadMonitor | undefined;
const frames: ExtensionFrame[] = [];
const offsets = new Map<string, number>();
const files = {
  "call-text": { name: "notes.txt", mimeType: "text/plain", data: Buffer.from("Hello from the native viewer download.\n") },
  "call-bin": { name: "payload.bin", mimeType: "application/octet-stream", data: Buffer.from([0, 1, 2, 3, 254, 255]) },
  "call-pdf": { name: "paper.pdf", mimeType: "application/pdf", data: Buffer.from("%PDF-1.4\n%%EOF\n") },
};
const requests = new Map<string, keyof typeof files>();

function send(frame: FileReplyFrame): void {
  socket.write(`${JSON.stringify(frame)}\n`);
}

socket.setEncoding("utf8");
let input = "";
socket.on("data", (data: string) => {
  input += data;
  let newline = input.indexOf("\n");
  while (newline >= 0) {
    const line = input.slice(0, newline);
    input = input.slice(newline + 1);
    if (line) {
      const frame = JSON.parse(line) as ExtensionFrame;
      frames.push(frame);
      if (frame.op === "fileOpen") {
        const file = files[frame.fileId as keyof typeof files];
        offsets.set(frame.requestId, 0);
        requests.set(frame.requestId, frame.fileId as keyof typeof files);
        if (!file) {
          send({ op: "fileError", sessionId: frame.sessionId, requestId: frame.requestId, code: "not_found", message: "missing" });
        } else {
          send({
            op: "fileMeta", sessionId: frame.sessionId, requestId: frame.requestId,
            name: file.name, mimeType: file.mimeType, size: file.data.length, changed: false,
          });
        }
      } else if (frame.op === "fileNext") {
        const fileId = requests.get(frame.requestId);
        const file = fileId ? files[fileId] : undefined;
        const offset = offsets.get(frame.requestId) ?? 0;
        if (file && offset < file.data.length) {
          offsets.set(frame.requestId, file.data.length);
          send({ op: "fileChunk", sessionId: frame.sessionId, requestId: frame.requestId, data: file.data.toString("base64") });
        } else {
          offsets.delete(frame.requestId);
          requests.delete(frame.requestId);
          send({ op: "fileEnd", sessionId: frame.sessionId, requestId: frame.requestId });
        }
      }
    }
    newline = input.indexOf("\n");
  }
});

try {
  await once(socket, "connect");
  socket.write(`${JSON.stringify({ op: "hello", session: { id: "s", status: "idle", name: "Browser files" } })}\n`);
  await waitFor(() => daemon.sessions.has("s"), "extension did not attach");
  const messages = Object.entries(files).flatMap(([toolCallId, file]) => [
    { role: "assistant", content: [{ type: "toolCall", id: toolCallId, name: "share_file", arguments: { path: file.name } }] },
    {
      role: "toolResult", toolCallId, toolName: "share_file", isError: false,
      content: [{ type: "text", text: `Offered ${file.name}` }],
      details: { file: {
        path: join(dir, file.name), name: file.name, title: toolCallId === "call-text" ? "A very long shared-file title that must wrap without pushing the mobile card beyond the viewport" : undefined,
        mimeType: file.mimeType, size: file.data.length, sha256: "a".repeat(64),
      } },
    },
  ]);
  daemon.hub.setMessages("s", messages);
  const launched = JSON.parse(await run("chrome-ctl", ["start"])) as { reused?: boolean };
  chromeStarted = launched.reused !== true;
  const base = `http://127.0.0.1:${daemon.port}`;
  await run("agent-browser", ["set", "viewport", "390", "844"]);
  monitor = await DownloadMonitor.start(await run("agent-browser", ["get", "cdp-url"]), dir);
  await run("agent-browser", ["open", `${base}/?session=s`]);
  await run("agent-browser", ["wait", ".file-card[data-file-id='call-text'] .file-view"]);

  assert.equal(await run("agent-browser", ["get", "count", ".file-card[data-file-id='call-text'] .file-card-actions button"]), "1");
  assert.equal(await run("agent-browser", ["get", "text", ".file-card[data-file-id='call-text'] .file-view"]), "View");
  assert.equal(await run("agent-browser", ["get", "count", ".file-card[data-file-id='call-bin'] .file-card-actions button"]), "1");
  assert.equal(await run("agent-browser", ["get", "text", ".file-card[data-file-id='call-bin'] .file-download"]), "Download");
  const pdfAction = JSON.parse(await evaluate("navigator.pdfViewerEnabled === true ? 'View' : 'Download'")) as string;
  assert.equal(await run("agent-browser", ["get", "text", ".file-card[data-file-id='call-pdf'] .file-card-actions button"]), pdfAction);
  assert.equal(await run("agent-browser", ["get", "count", ".file-card[data-file-id='call-pdf'] .file-card-actions button"]), "1");
  assert.equal(await evaluate("document.documentElement.scrollWidth <= window.innerWidth"), "true");
  assert.equal(await evaluate("document.querySelector('.file-save') === null && !document.body.innerText.includes('Discard')"), "true");

  const cardWait = monitor.waitFor("payload.bin");
  await run("agent-browser", ["click", ".file-card[data-file-id='call-bin'] .file-download"]);
  const cardDownload = await cardWait;
  assert.equal(new URL(cardDownload.url).pathname, "/api/file/download");
  assert.deepEqual(await readFile(cardDownload.path), files["call-bin"].data);

  await run("agent-browser", ["click", ".file-card[data-file-id='call-text'] .file-view"]);
  await run("agent-browser", ["wait", "#file-viewer-dialog"]);
  assert.equal(await run("agent-browser", ["get", "text", ".file-viewer-code"]), "Hello from the native viewer download.");
  const firstWait = monitor.waitFor("notes.txt");
  await run("agent-browser", ["click", ".file-viewer-download"]);
  const firstViewerDownload = await firstWait;
  assert.deepEqual(await readFile(firstViewerDownload.path), files["call-text"].data);
  assert.equal(await run("agent-browser", ["is", "visible", "#file-viewer-dialog"]), "true");
  const secondWait = monitor.waitFor("notes.txt");
  await run("agent-browser", ["click", ".file-viewer-download"]);
  const secondViewerDownload = await secondWait;
  assert.notEqual(secondViewerDownload.guid, firstViewerDownload.guid);
  assert.deepEqual(await readFile(secondViewerDownload.path), files["call-text"].data);
  assert.equal(await run("agent-browser", ["is", "visible", "#file-viewer-dialog"]), "true");
  assert.equal(await evaluate("document.documentElement.scrollWidth <= window.innerWidth && document.querySelector('#file-viewer-dialog').getBoundingClientRect().right <= window.innerWidth"), "true");
  assert.equal(await evaluate("document.querySelector('.file-save') === null && !document.body.innerText.includes('Discard')"), "true");
  assert.equal(frames.filter((frame) => frame.op === "fileOpen").length, 4, "preview plus three native downloads");
  await run("agent-browser", ["click", ".file-viewer-close"]);
  console.log(`Browser file checks passed (PDF action: ${pdfAction}; 3 native downloads; mobile width 390px).`);
} finally {
  monitor?.close();
  socket.destroy();
  await daemon.close();
  if (chromeStarted) await run("chrome-ctl", ["stop"]);
  await rm(dir, { recursive: true, force: true });
}
