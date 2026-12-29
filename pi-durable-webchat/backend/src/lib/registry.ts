import { randomBytes, randomUUID, timingSafeEqual } from "node:crypto";
import { chmod, lstat, mkdir, open, rename, unlink } from "node:fs/promises";
import { isAbsolute, join, resolve } from "node:path";

export interface ChatRecord {
  id: string;
  title: string;
  research: boolean;
  resumeRequired: boolean;
}

export interface CreatedChat {
  record: ChatRecord;
  credential: string;
}

interface StoredChat extends ChatRecord { credential: string }
interface RegistryFile { version: 1; chats: StoredChat[] }

function copy(record: StoredChat): ChatRecord {
  return { id: record.id, title: record.title, research: record.research, resumeRequired: record.resumeRequired };
}

function validTitle(value: unknown, allowEmpty: boolean): value is string {
  return typeof value === "string" && value.length <= 200 && (allowEmpty || value.trim().length > 0);
}

function validId(value: unknown): value is string {
  return typeof value === "string" && /^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$/.test(value);
}

export class ChatRegistry {
  readonly stateDirectory: string;
  readonly registryPath: string;
  #chats = new Map<string, StoredChat>();
  #tail: Promise<void> = Promise.resolve();

  private constructor(stateDirectory: string) {
    this.stateDirectory = resolve(stateDirectory);
    this.registryPath = join(this.stateDirectory, "daemon", "registry.json");
  }

  static async open(stateDirectory: string): Promise<ChatRegistry> {
    if (!isAbsolute(stateDirectory) || stateDirectory.includes("\0")) throw new Error("state directory must be absolute");
    const registry = new ChatRegistry(stateDirectory);
    for (const name of ["", "daemon", "chats", "scratch"]) {
      const path = name ? join(registry.stateDirectory, name) : registry.stateDirectory;
      await mkdir(path, { recursive: true, mode: 0o700 });
      await chmod(path, 0o700);
    }

    let parsed: unknown;
    try {
      const stat = await lstat(registry.registryPath);
      if (!stat.isFile() || stat.isSymbolicLink()) throw new Error("registry must be a regular file, not a symlink");
      const handle = await open(registry.registryPath, "r");
      try { parsed = JSON.parse(await handle.readFile({ encoding: "utf8" })); } finally { await handle.close(); }
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === "ENOENT") parsed = { version: 1, chats: [] };
      else if (error instanceof SyntaxError) throw new Error("registry contains invalid JSON");
      else throw error;
    }
    registry.#load(parsed);
    if (!(await registry.#exists())) await registry.#write();
    return registry;
  }

  async #exists(): Promise<boolean> {
    try { await lstat(this.registryPath); return true; } catch (error) {
      if ((error as NodeJS.ErrnoException).code === "ENOENT") return false;
      throw error;
    }
  }

  #load(value: unknown): void {
    if (typeof value !== "object" || value === null || Array.isArray(value)) throw new Error("invalid registry");
    const file = value as Partial<RegistryFile>;
    if (file.version !== 1 || !Array.isArray(file.chats)) throw new Error("unsupported registry");
    for (const chat of file.chats as unknown[]) {
      if (typeof chat !== "object" || chat === null || Array.isArray(chat)) throw new Error("invalid chat registry entry");
      const entry = chat as Record<string, unknown>;
      if (!validId(entry.id) || this.#chats.has(entry.id) ||
          !validTitle(entry.title, true) || typeof entry.research !== "boolean" ||
          typeof entry.resumeRequired !== "boolean" ||
          typeof entry.credential !== "string" || !/^[A-Za-z0-9_-]{43}$/.test(entry.credential)) {
        throw new Error("invalid chat registry entry");
      }
      this.#chats.set(entry.id, {
        id: entry.id, title: entry.title, research: entry.research,
        resumeRequired: entry.resumeRequired, credential: entry.credential,
      });
    }
  }

  async #write(): Promise<void> {
    const data: RegistryFile = { version: 1, chats: [...this.#chats.values()] };
    const temporary = `${this.registryPath}.${process.pid}.${randomBytes(6).toString("hex")}.tmp`;
    const handle = await open(temporary, "wx", 0o600);
    try {
      await handle.writeFile(`${JSON.stringify(data, null, 2)}\n`, "utf8");
      await handle.sync();
    } finally {
      await handle.close();
    }
    await chmod(temporary, 0o600);
    try { await rename(temporary, this.registryPath); } catch (error) {
      await unlink(temporary).catch(() => {});
      throw error;
    }
  }

  #mutate<T>(operation: () => T | Promise<T>): Promise<T> {
    const result = this.#tail.then(operation, operation);
    this.#tail = result.then(() => {}, () => {});
    return result;
  }

  create(title = ""): Promise<CreatedChat> {
    if (!validTitle(title, true)) return Promise.reject(new Error("invalid chat title"));
    return this.#mutate(async () => {
      const id = randomUUID();
      const chat: StoredChat = {
        id, title, research: false, resumeRequired: false,
        credential: randomBytes(32).toString("base64url"),
      };
      this.#chats.set(id, chat);
      try { await this.#write(); } catch (error) { this.#chats.delete(id); throw error; }
      return { record: copy(chat), credential: chat.credential };
    });
  }

  list(): ChatRecord[] {
    return [...this.#chats.values()].map(copy);
  }

  get(id: string): ChatRecord | undefined {
    const chat = this.#chats.get(id);
    return chat ? copy(chat) : undefined;
  }

  getCredential(id: string): string | undefined { return this.#chats.get(id)?.credential; }

  authenticate(id: string, credential: string): boolean {
    const expected = this.#chats.get(id)?.credential;
    if (!expected || typeof credential !== "string") return false;
    const actualBytes = Buffer.from(credential);
    const expectedBytes = Buffer.from(expected);
    return actualBytes.length === expectedBytes.length && timingSafeEqual(actualBytes, expectedBytes);
  }

  rename(id: string, title: string): Promise<ChatRecord> {
    if (!validTitle(title, false)) return Promise.reject(new Error("invalid chat title"));
    return this.#update(id, (chat) => { chat.title = title; });
  }

  setResearch(id: string, enabled: boolean): Promise<ChatRecord> {
    if (typeof enabled !== "boolean") return Promise.reject(new Error("research must be boolean"));
    return this.#update(id, (chat) => { chat.research = enabled; });
  }

  setResumeRequired(id: string, required: boolean): Promise<ChatRecord> {
    if (typeof required !== "boolean") return Promise.reject(new Error("resumeRequired must be boolean"));
    return this.#update(id, (chat) => { chat.resumeRequired = required; });
  }

  markResumed(id: string): Promise<ChatRecord> {
    return this.setResumeRequired(id, false);
  }

  #update(id: string, update: (chat: StoredChat) => void): Promise<ChatRecord> {
    return this.#mutate(async () => {
      const chat = this.#chats.get(id);
      if (!chat) throw new Error("chat not found");
      const previous = structuredClone(chat);
      update(chat);
      try { await this.#write(); } catch (error) { this.#chats.set(id, previous); throw error; }
      return copy(chat);
    });
  }

  delete(id: string): Promise<boolean> {
    return this.#mutate(async () => {
      const chat = this.#chats.get(id);
      if (!chat) return false;
      this.#chats.delete(id);
      try { await this.#write(); } catch (error) { this.#chats.set(id, chat); throw error; }
      return true;
    });
  }
}
