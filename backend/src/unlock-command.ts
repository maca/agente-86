export interface UnlockCommandOptions {
  host: string;
  directory: string;
  entry: string;
  ttlSeconds?: number;
  /** PASS_SANDBOX_SCOPE on the host, when the scope was launched with one. */
  scopeSalt?: string;
}

function shellQuote(value: string): string {
  if (/^[A-Za-z0-9_@%+=:,./-]+$/.test(value)) return value;
  return `'${value.replaceAll("'", `'"'"'`)}'`;
}

export function validEntry(entry: string): boolean {
  if (!entry || entry.startsWith("/") || entry.startsWith("-") || entry.includes("\\") || /[\0\r\n]/.test(entry)) return false;
  return entry.split("/").every((part) => part !== "" && part !== "." && part !== "..");
}

export function sshUnlockCommand({ host, directory, entry, ttlSeconds = 900, scopeSalt = "" }: UnlockCommandOptions): string {
  if (!/^[A-Za-z0-9._@-]+$/.test(host) || host.startsWith("-")) throw new Error("invalid SSH host");
  if (!directory.startsWith("/") || /[\0\r\n]/.test(directory)) throw new Error("invalid scope directory");
  if (!validEntry(entry)) throw new Error("invalid entry name");
  if (!Number.isInteger(ttlSeconds) || ttlSeconds < 1 || ttlSeconds > 3600) throw new Error("invalid unlock TTL");
  if (!/^[A-Za-z0-9._-]*$/.test(scopeSalt)) throw new Error("invalid scope salt");

  const scope = scopeSalt ? `PASS_SANDBOX_SCOPE=${scopeSalt} ` : "";
  const remote = `cd ${shellQuote(directory)} && ${scope}pass-sandbox unlock ${shellQuote(entry)} -t ${ttlSeconds}`;
  return `ssh -t ${host} ${shellQuote(remote)}`;
}
