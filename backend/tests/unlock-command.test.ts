import test from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { sshUnlockCommand } from "../src/unlock-command.ts";

/** Runs a command line with every program it names stubbed to print its argv. */
function stubbedArgv(command: string, programs: string[]): string[] {
  const stubs = programs.map((name) => `${name}() { printf '%s\\0' ${name} "$@"; }; `).join("");
  const out = execFileSync("bash", ["-c", stubs + command], { encoding: "utf8" });
  return out.split("\0").slice(0, -1);
}

test("SSH unlock commands are deterministic and scoped to one entry", () => {
  const options = { host: "coatlicue.tail.internal", directory: "/Users/maca/nix", entry: "pi/rc-agent-token" };
  const expected = "ssh -t coatlicue.tail.internal 'cd /Users/maca/nix && pass-sandbox unlock pi/rc-agent-token -t 900'";
  assert.equal(sshUnlockCommand(options), expected);
  assert.equal(sshUnlockCommand(options), expected);
});

test("SSH unlock commands quote every remote value in code", () => {
  const command = sshUnlockCommand({
    host: "coatlicue.tail.internal",
    directory: "/Users/maca/a directory",
    entry: "provider/it's-here",
    ttlSeconds: 60,
  });
  const [ssh, flag, host, remote, ...rest] = stubbedArgv(command, ["ssh"]);
  assert.deepEqual([ssh, flag, host, rest], ["ssh", "-t", "coatlicue.tail.internal", []]);
  assert.deepEqual(
    stubbedArgv(remote, ["cd", "pass-sandbox"]),
    ["cd", "/Users/maca/a directory", "pass-sandbox", "unlock", "provider/it's-here", "-t", "60"],
  );
});

test("a scope salt is passed to the remote pass-sandbox", () => {
  assert.equal(
    sshUnlockCommand({ host: "coatlicue.tail.internal", directory: "/Users/maca/nix", entry: "pi/token", scopeSalt: "alt" }),
    "ssh -t coatlicue.tail.internal 'cd /Users/maca/nix && PASS_SANDBOX_SCOPE=alt pass-sandbox unlock pi/token -t 900'",
  );
});

test("SSH unlock commands reject values outside the fixed contract", () => {
  const valid = { host: "coatlicue.tail.internal", directory: "/Users/maca/nix", entry: "pi/token" };
  for (const options of [
    { ...valid, host: "host; rm -rf /" },
    { ...valid, host: "-oProxyCommand=x" },
    { ...valid, directory: "relative/path" },
    { ...valid, directory: "/tmp/\nreboot" },
    { ...valid, entry: "/etc/passwd" },
    { ...valid, entry: "../vault" },
    { ...valid, entry: "a//b" },
    { ...valid, entry: "a\\b" },
    { ...valid, entry: "a\nb" },
    { ...valid, entry: "-t" },
    { ...valid, ttlSeconds: 0 },
    { ...valid, ttlSeconds: 3601 },
    { ...valid, ttlSeconds: 1.5 },
    { ...valid, scopeSalt: "a b" },
    { ...valid, scopeSalt: "$(id)" },
  ]) {
    assert.throws(() => sshUnlockCommand(options), JSON.stringify(options));
  }
});
