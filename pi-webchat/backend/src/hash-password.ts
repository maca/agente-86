/**
 * pi-webchat-hash-password: reads the login password twice, without echo on a
 * terminal, and prints the hash line the daemon's --password-file holds.
 * Without a terminal it reads two lines from stdin.
 */
import { createInterface } from "node:readline";
import { pathToFileURL } from "node:url";
import { resolve } from "node:path";
import { hashPassword } from "./auth.ts";

function readHidden(prompt: string): Promise<string> {
  const input = process.stdin;
  return new Promise((resolveLine, reject) => {
    let line = "";
    process.stderr.write(prompt);
    input.setRawMode(true);
    input.resume();
    input.setEncoding("utf8");
    const finish = (error?: Error) => {
      input.setRawMode(false);
      input.pause();
      input.off("data", onData);
      process.stderr.write("\n");
      if (error) reject(error);
      else resolveLine(line);
    };
    const onData = (chunk: string) => {
      for (const char of chunk) {
        if (char === "\r" || char === "\n") return finish();
        if (char === "\u0003" || char === "\u0004") return finish(new Error("aborted"));
        if (char === "\u007f" || char === "\b") line = [...line].slice(0, -1).join("");
        else if (char >= " ") line += char;
      }
    };
    input.on("data", onData);
  });
}

async function readPiped(count: number): Promise<string[]> {
  const lines: string[] = [];
  const reader = createInterface({ input: process.stdin, terminal: false });
  for await (const line of reader) {
    lines.push(line);
    if (lines.length === count) break;
  }
  reader.close();
  return lines;
}

async function main(): Promise<void> {
  const [first, second] = process.stdin.isTTY
    ? [await readHidden("Password: "), await readHidden("Repeat: ")]
    : await readPiped(2);
  if (!first) throw new Error("empty password");
  if (first !== second) throw new Error("passwords do not match");
  process.stdout.write(`${await hashPassword(first)}\n`);
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  void main().catch((error) => {
    console.error(`pi-webchat-hash-password: ${error instanceof Error ? error.message : error}`);
    process.exitCode = 1;
  });
}
