import test from "node:test";
import assert from "node:assert/strict";
import { createHash, generateKeyPairSync, randomBytes, sign as cryptoSign } from "node:crypto";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { join } from "node:path";
import { startDaemon, type Daemon } from "../src/daemon.ts";
import { hashPassword } from "../src/auth.ts";

const PASSWORD = "correct horse battery staple";
const HASH = await hashPassword(PASSWORD, { N: 2 ** 14 });

type CborValue = number | string | Buffer | CborValue[] | Map<CborValue, CborValue>;

function cborHead(major: number, length: number): Buffer {
  if (length < 24) return Buffer.from([(major << 5) | length]);
  if (length < 256) return Buffer.from([(major << 5) | 24, length]);
  if (length < 65536) {
    const out = Buffer.alloc(3);
    out[0] = (major << 5) | 25;
    out.writeUInt16BE(length, 1);
    return out;
  }
  const out = Buffer.alloc(5);
  out[0] = (major << 5) | 26;
  out.writeUInt32BE(length, 1);
  return out;
}

function cbor(value: CborValue): Buffer {
  if (typeof value === "number") {
    return value >= 0 ? cborHead(0, value) : cborHead(1, -1 - value);
  }
  if (typeof value === "string") {
    const data = Buffer.from(value, "utf8");
    return Buffer.concat([cborHead(3, data.length), data]);
  }
  if (Buffer.isBuffer(value)) return Buffer.concat([cborHead(2, value.length), value]);
  if (Array.isArray(value)) return Buffer.concat([cborHead(4, value.length), ...value.map(cbor)]);
  const entries = [...value.entries()];
  return Buffer.concat([cborHead(5, entries.length), ...entries.flatMap(([key, item]) => [cbor(key), cbor(item)])]);
}

function b64(buffer: Buffer): string {
  return buffer.toString("base64url");
}

async function fixture(options: { port?: number; passkeysFile?: string; dir?: string } = {}): Promise<{ daemon: Daemon; base: string; dir: string; passkeysFile: string; cleanup(): Promise<void> }> {
  const dir = options.dir ?? await mkdtemp(join(process.cwd(), ".pi-webchat-passkey-test-"));
  const passkeysFile = options.passkeysFile ?? join(dir, "passkeys.json");
  const daemon = await startDaemon({
    port: 0,
    sockPath: join(dir, "daemon.sock"),
    staticDir: join(dir, "static"),
    passwordHash: HASH,
    passkeysFile,
    loginBackoffMs: 10,
  });
  return {
    daemon,
    base: `http://127.0.0.1:${daemon.port}`,
    dir,
    passkeysFile,
    async cleanup() {
      await daemon.close();
      if (!options.dir) await rm(dir, { recursive: true, force: true });
    },
  };
}

function post(base: string, path: string, payload: unknown, token?: string): Promise<Response> {
  const headers: Record<string, string> = {
    "content-type": "application/json",
    origin: base,
  };
  if (token) headers.authorization = `Bearer ${token}`;
  return fetch(`${base}${path}`, { method: "POST", headers, body: JSON.stringify(payload) });
}

async function passwordToken(base: string): Promise<string> {
  const response = await fetch(`${base}/api/login`, {
    method: "POST",
    headers: { "content-type": "application/json", origin: base },
    body: JSON.stringify({ password: PASSWORD }),
  });
  assert.equal(response.status, 200);
  return ((await response.json()) as { token: string }).token;
}

function makeAuthenticator() {
  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const jwk = publicKey.export({ format: "jwk" }) as { x: string; y: string };
  const credentialId = randomBytes(24);
  const coseKey = new Map<CborValue, CborValue>([
    [1, 2], [3, -7], [-1, 1], [-2, Buffer.from(jwk.x, "base64url")], [-3, Buffer.from(jwk.y, "base64url")],
  ]);
  function authData(originHost: string, flags: number, signCount: number): Buffer {
    const rpIdHash = createHash("sha256").update(originHost).digest();
    const header = Buffer.alloc(37);
    rpIdHash.copy(header, 0);
    header[32] = flags;
    header.writeUInt32BE(signCount, 33);
    if ((flags & 0x40) === 0) return header;
    const rest = Buffer.alloc(16 + 2 + credentialId.length);
    rest.writeUInt16BE(credentialId.length, 16);
    credentialId.copy(rest, 18);
    return Buffer.concat([header, rest, cbor(coseKey)]);
  }
  function clientData(type: string, challenge: string, origin: string): string {
    return b64(Buffer.from(JSON.stringify({ type, challenge, origin }), "utf8"));
  }
  return {
    credentialId,
    privateKey,
    registration(origin: string, challenge: string, rpId: string) {
      const data = clientData("webauthn.create", challenge, origin);
      const auth = authData(rpId, 0x45, 0);
      const attestation = cbor(new Map<CborValue, CborValue>([
        ["fmt", "none"],
        ["attStmt", new Map()],
        ["authData", auth],
      ]));
      return {
        id: b64(credentialId),
        rawId: b64(credentialId),
        type: "public-key",
        response: {
          clientDataJSON: data,
          attestationObject: b64(attestation),
          transports: ["internal"],
        },
      };
    },
    assertion(origin: string, challenge: string, rpId: string, signCount: number) {
      const data = clientData("webauthn.get", challenge, origin);
      const auth = authData(rpId, 0x05, signCount);
      const signed = Buffer.concat([auth, createHash("sha256").update(Buffer.from(data, "base64url")).digest()]);
      const signature = cryptoSign("sha256", signed, privateKey);
      return {
        id: b64(credentialId),
        rawId: b64(credentialId),
        type: "public-key",
        response: {
          clientDataJSON: data,
          authenticatorData: b64(auth),
          signature: b64(signature),
          userHandle: null,
        },
      };
    },
  };
}

test("passkeys register, persist, and log in without a password", async () => {
  const f = await fixture();
  try {
    const statusBefore = (await (await fetch(`${f.base}/api/passkey/status`)).json()) as { enabled: boolean; registered: boolean };
    assert.deepEqual(statusBefore, { enabled: true, registered: false });

    const token = await passwordToken(f.base);
    const authenticator = makeAuthenticator();
    const origin = f.base;
    const rpId = new URL(origin).hostname;
    const begin = await post(f.base, "/api/passkey/register/begin", {}, token);
    assert.equal(begin.status, 200);
    const options = await begin.json() as { challenge: string; rp: { id: string }; authenticatorSelection: Record<string, unknown> };
    assert.equal(options.rp.id, rpId);
    assert.equal(options.authenticatorSelection.userVerification, "required");
    const finished = await post(f.base, "/api/passkey/register/finish", {
      credential: authenticator.registration(origin, options.challenge, rpId),
      name: "Pixel",
    }, token);
    assert.equal(finished.status, 200);
    const saved = JSON.parse(await readFile(f.passkeysFile, "utf8")) as { credentials: { id: string; name: string }[] };
    assert.equal(saved.credentials.length, 1);
    assert.equal(saved.credentials[0].name, "Pixel");

    const statusAfter = (await (await fetch(`${f.base}/api/passkey/status`)).json()) as { enabled: boolean; registered: boolean };
    assert.deepEqual(statusAfter, { enabled: true, registered: true });

    const loginBegin = await post(f.base, "/api/passkey/login/begin", {});
    assert.equal(loginBegin.status, 200);
    const request = await loginBegin.json() as { challenge: string; rpId: string; userVerification: string };
    assert.equal(request.rpId, rpId);
    assert.equal(request.userVerification, "required");
    const loginFinish = await post(f.base, "/api/passkey/login/finish", {
      credential: authenticator.assertion(origin, request.challenge, rpId, 1),
    });
    assert.equal(loginFinish.status, 200);
    const session = await loginFinish.json() as { token: string };
    assert.match(session.token, /^[A-Za-z0-9_-]{43}$/);
    const snapshot = await fetch(`${f.base}/api/snapshot?session=missing`, { headers: { authorization: `Bearer ${session.token}` } });
    assert.equal(snapshot.status, 404);

    const replay = await post(f.base, "/api/passkey/login/finish", {
      credential: authenticator.assertion(origin, request.challenge, rpId, 2),
    });
    assert.equal(replay.status, 401);
  } finally {
    await f.cleanup();
  }
});

test("the registered passkey survives a daemon restart", async () => {
  const dir = await mkdtemp(join(process.cwd(), ".pi-webchat-passkey-restart-"));
  const passkeysFile = join(dir, "passkeys.json");
  const first = await fixture({ dir, passkeysFile });
  const authenticator = makeAuthenticator();
  const rpId = new URL(first.base).hostname;
  try {
    const token = await passwordToken(first.base);
    const begin = await post(first.base, "/api/passkey/register/begin", {}, token);
    const options = await begin.json() as { challenge: string };
    const finished = await post(first.base, "/api/passkey/register/finish", {
      credential: authenticator.registration(first.base, options.challenge, rpId),
    }, token);
    assert.equal(finished.status, 200);
  } finally {
    await first.daemon.close();
  }
  const second = await fixture({ dir, passkeysFile });
  try {
    const loginBegin = await post(second.base, "/api/passkey/login/begin", {});
    assert.equal(loginBegin.status, 200);
    const request = await loginBegin.json() as { challenge: string };
    const loginFinish = await post(second.base, "/api/passkey/login/finish", {
      credential: authenticator.assertion(second.base, request.challenge, rpId, 1),
    });
    assert.equal(loginFinish.status, 200);
  } finally {
    await second.daemon.close();
    await rm(dir, { recursive: true, force: true });
  }
});

test("a tampered assertion is refused and counts as a failed login", async () => {
  const f = await fixture();
  try {
    const token = await passwordToken(f.base);
    const authenticator = makeAuthenticator();
    const rpId = new URL(f.base).hostname;
    const begin = await post(f.base, "/api/passkey/register/begin", {}, token);
    const options = await begin.json() as { challenge: string };
    assert.equal((await post(f.base, "/api/passkey/register/finish", {
      credential: authenticator.registration(f.base, options.challenge, rpId),
    }, token)).status, 200);
    const loginBegin = await post(f.base, "/api/passkey/login/begin", {});
    const request = await loginBegin.json() as { challenge: string };
    const assertion = authenticator.assertion(f.base, request.challenge, rpId, 1);
    assertion.response.signature = b64(Buffer.from("broken"));
    const response = await post(f.base, "/api/passkey/login/finish", { credential: assertion });
    assert.equal(response.status, 401);
  } finally {
    await f.cleanup();
  }
});
