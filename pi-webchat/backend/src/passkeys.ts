/**
 * WebAuthn passkeys for the single browser account, verified with Node's
 * crypto primitives. Only ES256 platform credentials are accepted.
 */
import { createHash, createPublicKey, randomBytes, verify as verifySignature, type JsonWebKey } from "node:crypto";
import { chmod, mkdir, readFile, rename, writeFile } from "node:fs/promises";
import { userInfo } from "node:os";
import { dirname } from "node:path";

export interface PasskeyCredential {
  id: string;
  publicKey: JsonWebKey;
  alg: number;
  signCount: number;
  transports: string[];
  backupEligible: boolean;
  backupState: boolean;
  name: string;
  createdAt: number;
  lastUsedAt?: number;
}

export interface PasskeyServiceOptions {
  file?: string;
  now?: () => number;
  challengeTtlMs?: number;
  rpName?: string;
  userName?: string;
}

type Cbor = number | string | boolean | null | Buffer | Cbor[] | Map<Cbor, Cbor>;

interface PendingChallenge {
  kind: "register" | "login";
  challenge: string;
  origin: string;
  rpId: string;
  expiresAt: number;
}

interface ClientData {
  type: string;
  challenge: string;
  origin: string;
}

interface AuthData {
  rpIdHash: Buffer;
  flags: number;
  signCount: number;
}

function decodeCbor(buffer: Buffer, start = 0): { value: Cbor; offset: number } {
  if (start >= buffer.length) throw new Error("truncated CBOR");
  const initial = buffer[start];
  const major = initial >> 5;
  const additional = initial & 0x1f;
  let offset = start + 1;
  function length(): number {
    if (additional < 24) return additional;
    if (additional === 24) {
      if (offset + 1 > buffer.length) throw new Error("truncated CBOR");
      const value = buffer[offset];
      offset += 1;
      return value;
    }
    if (additional === 25) {
      if (offset + 2 > buffer.length) throw new Error("truncated CBOR");
      const value = buffer.readUInt16BE(offset);
      offset += 2;
      return value;
    }
    if (additional === 26) {
      if (offset + 4 > buffer.length) throw new Error("truncated CBOR");
      const value = buffer.readUInt32BE(offset);
      offset += 4;
      return value;
    }
    if (additional === 27) {
      if (offset + 8 > buffer.length) throw new Error("truncated CBOR");
      const value = Number(buffer.readBigUInt64BE(offset));
      offset += 8;
      if (!Number.isSafeInteger(value)) throw new Error("CBOR length too large");
      return value;
    }
    throw new Error("indefinite CBOR is not supported");
  }
  if (major === 0) return { value: length(), offset };
  if (major === 1) return { value: -1 - length(), offset };
  if (major === 2) {
    const size = length();
    if (offset + size > buffer.length) throw new Error("truncated CBOR bytes");
    const value = buffer.subarray(offset, offset + size);
    return { value, offset: offset + size };
  }
  if (major === 3) {
    const size = length();
    if (offset + size > buffer.length) throw new Error("truncated CBOR text");
    const value = buffer.subarray(offset, offset + size).toString("utf8");
    return { value, offset: offset + size };
  }
  if (major === 4) {
    const size = length();
    const value: Cbor[] = [];
    for (let index = 0; index < size; index += 1) {
      const item = decodeCbor(buffer, offset);
      offset = item.offset;
      value.push(item.value);
    }
    return { value, offset };
  }
  if (major === 5) {
    const size = length();
    const value = new Map<Cbor, Cbor>();
    for (let index = 0; index < size; index += 1) {
      const key = decodeCbor(buffer, offset);
      offset = key.offset;
      const item = decodeCbor(buffer, offset);
      offset = item.offset;
      value.set(key.value, item.value);
    }
    return { value, offset };
  }
  if (major === 6) {
    const tag = decodeCbor(buffer, offset);
    offset = tag.offset;
    const item = decodeCbor(buffer, offset);
    return { value: item.value, offset: item.offset };
  }
  if (major === 7) {
    if (additional === 20) return { value: false, offset };
    if (additional === 21) return { value: true, offset };
    if (additional === 22 || additional === 23) return { value: null, offset };
    if (additional === 25) {
      if (offset + 2 > buffer.length) throw new Error("truncated CBOR float");
      return { value: 0, offset: offset + 2 };
    }
    if (additional === 26) {
      if (offset + 4 > buffer.length) throw new Error("truncated CBOR float");
      return { value: buffer.readFloatBE(offset), offset: offset + 4 };
    }
    if (additional === 27) {
      if (offset + 8 > buffer.length) throw new Error("truncated CBOR double");
      return { value: buffer.readDoubleBE(offset), offset: offset + 8 };
    }
    throw new Error("unsupported CBOR simple value");
  }
  throw new Error("invalid CBOR");
}

function b64(value: unknown, field: string): Buffer {
  if (typeof value !== "string" || !/^[A-Za-z0-9_-]+={0,2}$/.test(value)) {
    throw new Error(`${field} is not base64url`);
  }
  return Buffer.from(value, "base64url");
}

function parseClientData(encoded: unknown): { raw: Buffer; data: ClientData } {
  const raw = b64(encoded, "clientDataJSON");
  let parsed: unknown;
  try {
    parsed = JSON.parse(raw.toString("utf8"));
  } catch {
    throw new Error("invalid clientDataJSON");
  }
  if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) {
    throw new Error("invalid clientDataJSON");
  }
  const input = parsed as Record<string, unknown>;
  if (typeof input.type !== "string" || typeof input.challenge !== "string" || typeof input.origin !== "string") {
    throw new Error("invalid clientDataJSON");
  }
  return { raw, data: { type: input.type, challenge: input.challenge, origin: input.origin } };
}

function parseAuthData(buffer: Buffer): AuthData {
  if (buffer.length < 37) throw new Error("truncated authenticator data");
  return {
    rpIdHash: buffer.subarray(0, 32),
    flags: buffer[32],
    signCount: buffer.readUInt32BE(33),
  };
}

function coseToJwk(value: Cbor): { publicKey: JsonWebKey; alg: number } {
  if (!(value instanceof Map)) throw new Error("invalid credential public key");
  if (value.get(1) !== 2 || value.get(3) !== -7 || value.get(-1) !== 1) {
    throw new Error("unsupported credential public key");
  }
  const x = value.get(-2);
  const y = value.get(-3);
  if (!Buffer.isBuffer(x) || !Buffer.isBuffer(y) || x.length !== 32 || y.length !== 32) {
    throw new Error("invalid EC public key");
  }
  const publicKey: JsonWebKey = {
    kty: "EC",
    crv: "P-256",
    x: x.toString("base64url"),
    y: y.toString("base64url"),
  };
  createPublicKey({ key: publicKey, format: "jwk" });
  return { publicKey, alg: -7 };
}

function registrationPublicKey(authData: Buffer): { id: string; publicKey: JsonWebKey; alg: number } {
  if ((authData[32] & 0x40) === 0) throw new Error("registration has no attested credential");
  if (authData.length < 37 + 16 + 2) throw new Error("truncated attested credential");
  const idLength = authData.readUInt16BE(53);
  if (authData.length < 55 + idLength) throw new Error("truncated credential id");
  const credentialId = authData.subarray(55, 55 + idLength);
  const key = decodeCbor(authData, 55 + idLength);
  const converted = coseToJwk(key.value);
  return { id: credentialId.toString("base64url"), ...converted };
}

function credentialInput(value: unknown): { id: string; response: Record<string, unknown> } {
  if (value === null || typeof value !== "object" || Array.isArray(value)) throw new Error("invalid credential");
  const input = value as Record<string, unknown>;
  if (input.type !== undefined && input.type !== "public-key") throw new Error("invalid credential type");
  if (input.response === null || typeof input.response !== "object" || Array.isArray(input.response)) {
    throw new Error("invalid credential response");
  }
  const raw = b64(input.rawId ?? input.id, "credential id");
  if (input.rawId !== undefined && input.id !== undefined) {
    const other = b64(input.id, "credential id");
    if (!raw.equals(other)) throw new Error("credential id mismatch");
  }
  return { id: raw.toString("base64url"), response: input.response as Record<string, unknown> };
}

export class PasskeyService {
  readonly file?: string;
  private readonly now: () => number;
  private readonly challengeTtlMs: number;
  private readonly rpName: string;
  private readonly userName: string;
  private readonly challenges = new Map<string, PendingChallenge>();
  private credentials: PasskeyCredential[] = [];

  constructor(options: PasskeyServiceOptions = {}) {
    this.file = options.file;
    this.now = options.now ?? (() => Date.now());
    this.challengeTtlMs = options.challengeTtlMs ?? 5 * 60_000;
    this.rpName = options.rpName ?? "pi-webchat";
    this.userName = options.userName ?? (() => {
      try { return userInfo().username; } catch { return "owner"; }
    })();
  }

  static async open(options: PasskeyServiceOptions = {}): Promise<PasskeyService> {
    const service = new PasskeyService(options);
    if (options.file) {
      try {
        const raw = await readFile(options.file, "utf8");
        const parsed: unknown = JSON.parse(raw);
        const list = Array.isArray(parsed) ? parsed : (parsed as { credentials?: unknown } | null)?.credentials;
        if (!Array.isArray(list)) throw new Error("passkey file must hold a credential list");
        service.credentials = list.map((item) => {
          if (item === null || typeof item !== "object") throw new Error("invalid passkey credential");
          return item as PasskeyCredential;
        });
      } catch (error) {
        if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
      }
    }
    return service;
  }

  list(): PasskeyCredential[] {
    return this.credentials.map((credential) => ({ ...credential }));
  }

  hasCredentials(): boolean {
    return this.credentials.length > 0;
  }

  private async save(): Promise<void> {
    if (!this.file) return;
    await mkdir(dirname(this.file), { recursive: true, mode: 0o700 });
    const temporary = `${this.file}.${process.pid}.${randomBytes(6).toString("hex")}.tmp`;
    const data = `${JSON.stringify({ credentials: this.credentials }, null, 2)}\n`;
    await writeFile(temporary, data, { encoding: "utf8", mode: 0o600 });
    await chmod(temporary, 0o600);
    await rename(temporary, this.file);
  }

  private prune(): void {
    const now = this.now();
    for (const [key, pending] of this.challenges) {
      if (pending.expiresAt <= now) this.challenges.delete(key);
    }
  }

  private issue(kind: "register" | "login", origin: string): PendingChallenge {
    this.prune();
    if (this.challenges.size > 256) throw new Error("too many pending passkey challenges");
    let hostname: string;
    try {
      hostname = new URL(origin).hostname;
    } catch {
      throw new Error("invalid request origin");
    }
    if (!hostname) throw new Error("invalid request origin");
    const challenge = randomBytes(32).toString("base64url");
    const pending: PendingChallenge = {
      kind,
      challenge,
      origin,
      rpId: hostname,
      expiresAt: this.now() + this.challengeTtlMs,
    };
    this.challenges.set(challenge, pending);
    return pending;
  }

  private take(challenge: string, kind: "register" | "login", origin: string): PendingChallenge {
    const pending = this.challenges.get(challenge);
    if (!pending) throw new Error("unknown or expired challenge");
    this.challenges.delete(challenge);
    if (pending.expiresAt <= this.now() || pending.kind !== kind || pending.origin !== origin) {
      throw new Error("unknown or expired challenge");
    }
    return pending;
  }

  registrationOptions(origin: string): Record<string, unknown> {
    const pending = this.issue("register", origin);
    const userId = createHash("sha256").update(`pi-webchat:${pending.rpId}`).digest().subarray(0, 16).toString("base64url");
    return {
      challenge: pending.challenge,
      rp: { id: pending.rpId, name: this.rpName },
      user: { id: userId, name: this.userName, displayName: this.userName },
      pubKeyCredParams: [{ type: "public-key", alg: -7 }],
      timeout: 120_000,
      attestation: "none",
      authenticatorSelection: {
        authenticatorAttachment: "platform",
        residentKey: "required",
        requireResidentKey: true,
        userVerification: "required",
      },
      excludeCredentials: this.credentials.map((credential) => ({
        type: "public-key",
        id: credential.id,
        transports: credential.transports,
      })),
    };
  }

  async finishRegistration(origin: string, value: unknown, name = "Android device"): Promise<PasskeyCredential> {
    const credential = credentialInput(value);
    const client = parseClientData(credential.response.clientDataJSON);
    const pending = this.take(client.data.challenge, "register", origin);
    if (client.data.type !== "webauthn.create" || client.data.origin !== pending.origin) {
      throw new Error("registration origin mismatch");
    }
    const attestation = decodeCbor(b64(credential.response.attestationObject, "attestationObject"));
    if (!(attestation.value instanceof Map)) throw new Error("invalid attestation object");
    const authDataBuffer = attestation.value.get("authData");
    if (!Buffer.isBuffer(authDataBuffer)) throw new Error("invalid attestation object");
    const authData = parseAuthData(authDataBuffer);
    if (!authData.rpIdHash.equals(createHash("sha256").update(pending.rpId).digest())) {
      throw new Error("registration relying party mismatch");
    }
    if ((authData.flags & 0x01) === 0 || (authData.flags & 0x04) === 0) {
      throw new Error("registration lacked user verification");
    }
    const key = registrationPublicKey(authDataBuffer);
    if (key.id !== credential.id) throw new Error("credential id mismatch");
    if (this.credentials.some((existing) => existing.id === key.id)) {
      throw new Error("credential is already registered");
    }
    const record: PasskeyCredential = {
      id: key.id,
      publicKey: key.publicKey,
      alg: key.alg,
      signCount: authData.signCount,
      transports: Array.isArray(credential.response.transports)
        ? credential.response.transports.filter((item): item is string => typeof item === "string").slice(0, 8)
        : [],
      backupEligible: (authData.flags & 0x08) !== 0,
      backupState: (authData.flags & 0x10) !== 0,
      name: typeof name === "string" && name.trim() ? name.trim().slice(0, 120) : "Android device",
      createdAt: this.now(),
    };
    this.credentials.push(record);
    await this.save();
    return { ...record };
  }

  loginOptions(origin: string): Record<string, unknown> {
    const pending = this.issue("login", origin);
    return {
      challenge: pending.challenge,
      rpId: pending.rpId,
      timeout: 120_000,
      userVerification: "required",
      allowCredentials: this.credentials.map((credential) => ({
        type: "public-key",
        id: credential.id,
        transports: credential.transports,
      })),
    };
  }

  async finishLogin(origin: string, value: unknown): Promise<PasskeyCredential> {
    const credential = credentialInput(value);
    const client = parseClientData(credential.response.clientDataJSON);
    const pending = this.take(client.data.challenge, "login", origin);
    if (client.data.type !== "webauthn.get" || client.data.origin !== pending.origin) {
      throw new Error("authentication origin mismatch");
    }
    const record = this.credentials.find((item) => item.id === credential.id);
    if (!record) throw new Error("unknown credential");
    const authDataBuffer = b64(credential.response.authenticatorData, "authenticatorData");
    const authData = parseAuthData(authDataBuffer);
    if (!authData.rpIdHash.equals(createHash("sha256").update(pending.rpId).digest())) {
      throw new Error("authentication relying party mismatch");
    }
    if ((authData.flags & 0x01) === 0 || (authData.flags & 0x04) === 0) {
      throw new Error("authentication lacked user verification");
    }
    if (record.signCount > 0 || authData.signCount > 0) {
      if (authData.signCount <= record.signCount) throw new Error("authenticator counter did not advance");
      record.signCount = authData.signCount;
    }
    const signature = b64(credential.response.signature, "signature");
    const signed = Buffer.concat([
      authDataBuffer,
      createHash("sha256").update(client.raw).digest(),
    ]);
    const publicKey = createPublicKey({ key: record.publicKey, format: "jwk" });
    let valid = false;
    try {
      valid = verifySignature("sha256", signed, publicKey, signature);
    } catch {
      valid = false;
    }
    if (!valid && signature.length === 64) {
      try {
        valid = verifySignature("sha256", signed, { key: publicKey, dsaEncoding: "ieee-p1363" }, signature);
      } catch {
        valid = false;
      }
    }
    if (!valid) throw new Error("invalid assertion signature");
    record.lastUsedAt = this.now();
    await this.save();
    return { ...record };
  }
}
