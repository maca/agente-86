import { connect, type Socket } from "node:net";
import { createJsonlReader, writeJsonl } from "../lib/jsonl.ts";
import { MAX_FRAME_BYTES, type ExtensionFrame } from "../../../../pi-webchat/backend/src/protocol.ts";

export interface ControlOptions {
  path: string;
  chatId: string;
  credential: string;
  onFrame(value: unknown): void;
  onReady(): Promise<void>;
  onDisconnected(): void;
}

function connectSocket(path: string): Promise<Socket> {
  return new Promise((resolve, reject) => {
    const socket = connect(path);
    socket.once("connect", () => {
      socket.off("error", reject);
      resolve(socket);
    });
    socket.once("error", reject);
  });
}

export class Control {
  private readonly options: ControlOptions;
  private socket: Socket | undefined;
  private writeChain: Promise<void> = Promise.resolve();
  private reconnectTimer: ReturnType<typeof setTimeout> | undefined;
  private stableTimer: ReturnType<typeof setTimeout> | undefined;
  private backoffMs = 500;
  private stopped = false;
  private generation = 0;

  constructor(options: ControlOptions) {
    this.options = options;
  }

  start(): void {
    void this.connect();
  }

  stop(): void {
    this.stopped = true;
    this.generation += 1;
    if (this.reconnectTimer) clearTimeout(this.reconnectTimer);
    if (this.stableTimer) clearTimeout(this.stableTimer);
    this.reconnectTimer = undefined;
    this.stableTimer = undefined;
    const socket = this.socket;
    this.socket = undefined;
    socket?.destroy();
  }

  send(frame: ExtensionFrame): Promise<void> {
    const socket = this.socket;
    const task = this.writeChain.then(() => {
      if (this.stopped) throw new Error("worker is stopping");
      if (!socket || this.socket !== socket || socket.destroyed) throw new Error("control socket is closed");
      return writeJsonl(socket, frame, MAX_FRAME_BYTES);
    });
    this.writeChain = task.catch(() => {});
    return task;
  }

  private scheduleReconnect(): void {
    if (this.stopped || this.reconnectTimer) return;
    const delay = this.backoffMs;
    this.backoffMs = Math.min(this.backoffMs * 2, 10_000);
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = undefined;
      void this.connect();
    }, delay);
  }

  private async connect(): Promise<void> {
    if (this.stopped) return;
    const generation = ++this.generation;
    let socket: Socket;
    try {
      socket = await connectSocket(this.options.path);
    } catch {
      this.scheduleReconnect();
      return;
    }
    if (this.stopped || generation !== this.generation) {
      socket.destroy();
      return;
    }
    this.socket = socket;
    let disconnected = false;
    const onDisconnect = () => {
      if (disconnected) return;
      disconnected = true;
      if (this.stableTimer) clearTimeout(this.stableTimer);
      this.stableTimer = undefined;
      if (this.socket === socket) this.socket = undefined;
      socket.destroy();
      if (generation === this.generation && !this.stopped) {
        this.options.onDisconnected();
        this.scheduleReconnect();
      }
    };
    createJsonlReader(socket, (value) => this.options.onFrame(value), {
      maxFrameBytes: MAX_FRAME_BYTES,
      onError: onDisconnect,
      onEnd: onDisconnect,
    });
    socket.once("error", onDisconnect);
    socket.once("close", onDisconnect);
    try {
      await writeJsonl(socket, { op: "auth", chatId: this.options.chatId, credential: this.options.credential }, MAX_FRAME_BYTES);
      this.stableTimer = setTimeout(() => {
        this.stableTimer = undefined;
        this.backoffMs = 500;
      }, 5_000);
      this.stableTimer.unref();
      await this.options.onReady();
    } catch {
      onDisconnect();
    }
  }
}
