/**
 * Browser authentication: one password, kept as a scrypt hash line, exchanged
 * at login for an opaque bearer token. Sessions live only in this process's
 * memory, so a daemon restart signs everyone out.
 *
 * Hash line: `scrypt$N$r$p$<salt base64>$<hash base64>`.
 */
import { createHash, randomBytes, scrypt, timingSafeEqual } from "node:crypto";

export const DEFAULT_IDLE_MS = 15 * 60_000;
export const DEFAULT_MAX_AGE_MS = 48 * 60 * 60_000;
const SCRYPT_N = 2 ** 17;
const SCRYPT_R = 8;
const SCRYPT_P = 1;
const KEY_BYTES = 32;
const SALT_BYTES = 16;
const MAX_PASSWORD_CHARS = 1024;

export interface PasswordHash {
  N: number;
  r: number;
  p: number;
  salt: Buffer;
  hash: Buffer;
}

function derive(password: string, salt: Buffer, N: number, r: number, p: number, length: number): Promise<Buffer> {
  return new Promise((resolveKey, reject) => {
    // scrypt needs 128 * N * r bytes; the default maxmem (32 MiB) stops at N = 2^15.
    scrypt(password.normalize("NFC"), salt, length, { N, r, p, maxmem: 128 * N * r + 1024 * 1024 }, (error, key) => {
      if (error) reject(error);
      else resolveKey(key);
    });
  });
}

export async function hashPassword(password: string, params: { N?: number; r?: number; p?: number } = {}): Promise<string> {
  const N = params.N ?? SCRYPT_N;
  const r = params.r ?? SCRYPT_R;
  const p = params.p ?? SCRYPT_P;
  const salt = randomBytes(SALT_BYTES);
  const hash = await derive(password, salt, N, r, p, KEY_BYTES);
  return `scrypt$${N}$${r}$${p}$${salt.toString("base64")}$${hash.toString("base64")}`;
}

export function parsePasswordHash(line: string): PasswordHash {
  const parts = line.trim().split("$");
  if (parts.length !== 6 || parts[0] !== "scrypt") throw new Error("password hash is not a scrypt$N$r$p$salt$hash line");
  const [N, r, p] = parts.slice(1, 4).map((value) => /^\d+$/.test(value) ? Number(value) : NaN);
  if (!Number.isSafeInteger(N) || N < 2 ** 14 || (N & (N - 1)) !== 0) throw new Error("password hash has an invalid scrypt N");
  if (!Number.isSafeInteger(r) || r < 1 || !Number.isSafeInteger(p) || p < 1) throw new Error("password hash has invalid scrypt r or p");
  const salt = Buffer.from(parts[4], "base64");
  const hash = Buffer.from(parts[5], "base64");
  if (salt.length < SALT_BYTES || hash.length < KEY_BYTES) throw new Error("password hash has a short salt or hash");
  return { N, r, p, salt, hash };
}

export async function verifyPassword(password: string, stored: PasswordHash): Promise<boolean> {
  if (password.length > MAX_PASSWORD_CHARS) return false;
  const candidate = await derive(password, stored.salt, stored.N, stored.r, stored.p, stored.hash.length);
  return timingSafeEqual(candidate, stored.hash);
}

export interface SessionOptions {
  idleMs?: number;
  maxAgeMs?: number;
  now?: () => number;
}

interface SessionRecord {
  created: number;
  lastActive: number;
}

export interface IssuedSession {
  token: string;
  expiresAt: number;
}

/**
 * Tokens are looked up by their SHA-256, so a lookup's timing can reveal
 * nothing about a live token.
 */
export class SessionTable {
  readonly idleMs: number;
  readonly maxAgeMs: number;
  private readonly now: () => number;
  private readonly records = new Map<string, SessionRecord>();

  constructor(options: SessionOptions = {}) {
    this.idleMs = options.idleMs ?? DEFAULT_IDLE_MS;
    this.maxAgeMs = options.maxAgeMs ?? DEFAULT_MAX_AGE_MS;
    if (!(this.idleMs > 0) || !(this.maxAgeMs > 0)) throw new Error("session timeouts must be positive");
    if (this.idleMs > this.maxAgeMs) throw new Error("session idle timeout must not exceed the maximum session age");
    this.now = options.now ?? (() => Date.now());
  }

  get size(): number {
    return this.records.size;
  }

  create(): IssuedSession {
    const token = randomBytes(32).toString("base64url");
    const now = this.now();
    const record = { created: now, lastActive: now };
    this.records.set(digest(token), record);
    return { token, expiresAt: this.expiry(record) };
  }

  /** The session's expiry, or undefined once it is gone; never extends it. */
  check(token: string): number | undefined {
    const key = digest(token);
    const record = this.records.get(key);
    if (!record) return undefined;
    const expiresAt = this.expiry(record);
    if (this.now() >= expiresAt) {
      this.records.delete(key);
      return undefined;
    }
    return expiresAt;
  }

  /** Marks real use: the idle clock restarts, the absolute cap stays. */
  touch(token: string): number | undefined {
    if (this.check(token) === undefined) return undefined;
    const record = this.records.get(digest(token))!;
    record.lastActive = this.now();
    return this.expiry(record);
  }

  delete(token: string): boolean {
    return this.records.delete(digest(token));
  }

  prune(): void {
    const now = this.now();
    for (const [key, record] of this.records) if (now >= this.expiry(record)) this.records.delete(key);
  }

  private expiry(record: SessionRecord): number {
    return Math.min(record.lastActive + this.idleMs, record.created + this.maxAgeMs);
  }
}

function digest(token: string): string {
  return createHash("sha256").update(token).digest("base64");
}

export interface LoginLimiterOptions {
  baseDelayMs?: number;
  maxDelayMs?: number;
  /** Quiet time after which failures are forgotten. */
  windowMs?: number;
  now?: () => number;
}

/**
 * One limiter for the whole daemon: the n-th consecutive failure locks login
 * for base * 2^(n-1), capped; a success or a quiet window resets it.
 */
export class LoginLimiter {
  private failures = 0;
  private lastFailure = 0;
  private lockedUntil = 0;
  private readonly baseDelayMs: number;
  private readonly maxDelayMs: number;
  private readonly windowMs: number;
  private readonly now: () => number;

  constructor(options: LoginLimiterOptions = {}) {
    this.baseDelayMs = options.baseDelayMs ?? 1000;
    this.maxDelayMs = options.maxDelayMs ?? 60_000;
    this.windowMs = options.windowMs ?? 15 * 60_000;
    this.now = options.now ?? (() => Date.now());
  }

  /** Milliseconds until the next attempt is allowed; 0 when it is. */
  retryAfter(): number {
    const now = this.now();
    if (this.failures > 0 && now - this.lastFailure >= this.windowMs) this.failures = 0;
    return Math.max(0, this.lockedUntil - now);
  }

  failed(): void {
    const now = this.now();
    if (now - this.lastFailure >= this.windowMs) this.failures = 0;
    this.failures += 1;
    this.lastFailure = now;
    this.lockedUntil = now + Math.min(this.maxDelayMs, this.baseDelayMs * 2 ** Math.min(this.failures - 1, 30));
  }

  succeeded(): void {
    this.failures = 0;
    this.lockedUntil = 0;
  }
}
