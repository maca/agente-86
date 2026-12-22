// Makes @mipsel64/pi-remote-control's /rc work inside a sandbox.
//
// prc reads its endpoint and token from ~/.config/prc, which a sandbox cannot
// open, and reports the EPERM as "configuration invalid". Here a config that is
// absent or denied means "not configured": the endpoint falls back to loopback
// and the token is read from the pass store when /rc runs, so the gate prompts
// only for a session being attached.
//
// Each anchor must match exactly once, so an upstream rewrite fails the build
// instead of leaving /rc unable to authenticate.
import { readFileSync, writeFileSync } from "node:fs";

const file = "node_modules/@mipsel64/pi-remote-control/extensions/remote-control.ts";

const helper = `// Fallbacks for a pi that cannot read ~/.config/prc; 8787 is prc's default port.
const LOOPBACK_AGENT_URL = 'ws://127.0.0.1:8787/agent';

function passToken(): string | undefined {
  const entry = process.env.PI_RC_TOKEN_ENTRY || 'pi/rc-agent-token';
  try {
    const value = execFileSync('pass-sandbox', ['show', entry], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
      env: { ...process.env, PASS_SANDBOX_JUSTIFY: \`prc: read \${entry} to attach this session to remote control\` },
    }).trim();
    return value || undefined;
  } catch (error) {
    const stderr = String((error as { stderr?: string }).stderr || '').trim();
    throw new Error(\`Remote control token unavailable: \${stderr || (error as Error).message}\`);
  }
}

`;

const edits = [
  [
    "    catch (error) { if ((error as NodeJS.ErrnoException).code === 'ENOENT') return false; throw error; }",
    "    catch (error) { const code = (error as NodeJS.ErrnoException).code; if (code === 'ENOENT' || code === 'EPERM' || code === 'EACCES') return false; throw error; }",
  ],
  [
    "    if ((error as NodeJS.ErrnoException).code === 'ENOENT') return {};",
    "    const code = (error as NodeJS.ErrnoException).code;\n    if (code === 'ENOENT' || code === 'EPERM' || code === 'EACCES') return {};",
  ],
  [
    "function connectionSettings(): { url?: string; token?: string; urlSource: string; tokenSource: string } {",
    helper + "function connectionSettings(): { url?: string; token?: string; urlSource: string; tokenSource: string } {",
  ],
  [
    "  const url = local.url === undefined ? derivedUrl : local.url;",
    "  const url = local.url === undefined ? (derivedUrl ?? LOOPBACK_AGENT_URL) : local.url;",
  ],
  [
    "  const token = local.token === undefined ? config.agentToken : local.token;",
    "  const token = local.token === undefined ? (config.agentToken ?? passToken()) : local.token;",
  ],
  [
    "    urlSource: local.url === undefined ? 'server config' : 'client.json',",
    "    urlSource: local.url === undefined ? (derivedUrl === undefined ? 'loopback default' : 'server config') : 'client.json',",
  ],
  [
    "    tokenSource: local.token === undefined ? 'server config' : 'client.json' };",
    "    tokenSource: local.token === undefined ? (config.agentToken === undefined ? 'pass-sandbox' : 'server config') : 'client.json' };",
  ],
  // A failed token read must reach the user with its reason, not the generic text.
  [
    "          current.ui.notify(error instanceof Error && error.message.startsWith('Legacy private config found') ? error.message : 'Remote control setup invalid or could not save private client config; check URL, config permissions, and PI_RC_* overrides', 'error');",
    "          current.ui.notify(error instanceof Error ? error.message : 'Remote control setup invalid; check the URL and PI_RC_* overrides', 'error');",
  ],
  [
    "        current.ui.notify(error instanceof Error && error.message.startsWith('Legacy private config found') ? error.message : 'Remote control configuration invalid; check private config or both PI_RC_URL and PI_RC_AGENT_TOKEN', 'error');",
    "        current.ui.notify(error instanceof Error ? error.message : 'Remote control configuration invalid; check the URL, PI_RC_* overrides, and the pass-sandbox entry', 'error');",
  ],
];

let source = readFileSync(file, "utf8");
for (const [from, to] of edits) {
  const at = source.indexOf(from);
  if (at === -1) throw new Error(`${file}: anchor gone: ${from.trim().slice(0, 60)}`);
  if (source.indexOf(from, at + 1) !== -1) throw new Error(`${file}: anchor ambiguous: ${from.trim().slice(0, 60)}`);
  source = source.slice(0, at) + to + source.slice(at + from.length);
}
writeFileSync(file, source);
