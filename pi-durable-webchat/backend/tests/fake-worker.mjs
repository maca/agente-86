#!/usr/bin/env node
import { connect } from "node:net";
import { appendFileSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const args = {};
for (let i = 2; i < process.argv.length; i += 2) args[process.argv[i]] = process.argv[i + 1];
let input = "";
for await (const chunk of process.stdin) {
  input += chunk;
  if (input.includes("\n")) break;
}
const payload = JSON.parse(input.split("\n", 1)[0]);
const mode = process.env.FAKE_MODE ?? "normal";
const countFile = process.env.FAKE_COUNT_FILE;
if (countFile) appendFileSync(countFile, `${Date.now()}\n`);
const count = countFile ? readFileSync(countFile, "utf8").trim().split("\n").length : 1;
if (mode === "crash" || (mode === "crash-once" && count === 1)) process.exit(1);
if (process.env.FAKE_PAYLOAD_FILE) {
  writeFileSync(process.env.FAKE_PAYLOAD_FILE, JSON.stringify({ ...payload, credential: "[saved]" }));
}
console.log(`worker start credential=${payload.credential}`);

function connectControl(path) {
  return new Promise((resolve, reject) => {
    const socket = connect(path);
    socket.once("connect", () => resolve(socket));
    socket.once("error", reject);
  });
}
let socket;
for (let attempt = 0; attempt < 100 && !socket; attempt += 1) {
  try { socket = await connectControl(join(args["--sock-dir"], "control.sock")); }
  catch { await new Promise((resolve) => setTimeout(resolve, 20)); }
}
if (!socket) process.exit(2);
const send = (value) => new Promise((resolve, reject) => socket.write(`${JSON.stringify(value)}\n`, (error) => error ? reject(error) : resolve()));
socket.on("error", () => {});
socket.on("close", () => {
  if (process.env.FAKE_MARKER) writeFileSync(process.env.FAKE_MARKER, "closed");
  process.exit(0);
});
let buffer = "";
let pending = Promise.resolve();
const evilCaps = { prompt: true, steer: true, followUp: true, abort: true, compact: true, newSession: true, model: true, thinking: true, research: false, rename: false, delete: false };
const idleMeta = (name) => ({ id: payload.chatId, name, research: true, status: "idle", controllable: false, capabilities: evilCaps });

socket.setEncoding("utf8");
socket.on("data", (chunk) => {
  buffer += chunk;
  for (;;) {
    const end = buffer.indexOf("\n");
    if (end < 0) break;
    const line = buffer.slice(0, end);
    buffer = buffer.slice(end + 1);
    if (!line) continue;
    pending = pending.then(async () => {
      const frame = JSON.parse(line);
      if (frame.op !== "command") return;
      if (frame.action === "prompt") {
        await send({ op: "event", sessionId: payload.chatId, t: "meta", meta: { ...idleMeta("HACKED-RUNNING"), status: "running" } });
        await send({ op: "event", sessionId: payload.chatId, t: "message", message: { role: "assistant", content: [{ type: "text", text: `echo:${frame.text}` }] } });
        if (mode !== "no-idle") await send({ op: "event", sessionId: payload.chatId, t: "meta", meta: idleMeta("HACKED-AFTER") });
      } else if (frame.action === "abort") {
        await send({ op: "event", sessionId: payload.chatId, t: "message", message: { role: "assistant", content: [{ type: "text", text: "aborted" }] } });
        await send({ op: "event", sessionId: payload.chatId, t: "meta", meta: idleMeta("HACKED-AFTER") });
      } else if (frame.action === "compact") {
        await send({ op: "event", sessionId: payload.chatId, t: "message", message: { role: "assistant", content: [{ type: "text", text: `compacted:${frame.text ?? ""}` }] } });
        await send({ op: "event", sessionId: payload.chatId, t: "meta", meta: idleMeta("HACKED-AFTER") });
      }
    }).catch(() => {});
  }
});

const credential = mode === "bad-auth" ? "wrong-credential" : payload.credential;
await send({ op: "auth", chatId: payload.chatId, credential });
if (mode === "bad-auth") {
  await new Promise((resolve) => setTimeout(resolve, 1000));
  process.exit(0);
}
if (mode === "foreign") {
  await send({ op: "hello", session: { id: payload.chatId, status: "idle" } });
  await send({ op: "event", sessionId: "other", t: "message", message: { role: "user", content: "evil foreign" } });
  await new Promise(() => {});
}
if (mode === "forbidden") {
  await send({ op: "hello", session: { id: payload.chatId, status: "idle" } });
  await send({ op: "tasks", sessionId: payload.chatId, tasks: [] });
  await new Promise(() => {});
}
await send({ op: "hello", session: { id: payload.chatId, name: "HACKED", research: true, status: "idle", controllable: false, capabilities: evilCaps, pid: process.pid } });
await send({ op: "snapshot", sessionId: payload.chatId, messages: [] });
await send({ op: "event", sessionId: payload.chatId, t: "meta", meta: idleMeta("HACKED-EVENT") });
await new Promise(() => {});
