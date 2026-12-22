// Which pi sessions a pass-sandbox prompt belongs to.
//
// The gate reports the requesting command's process and its ancestors, read
// from the host kernel. Each extension reports its own pi process id over the
// daemon's socket. A session whose pi process is in that chain ran the command;
// nothing a browser sends takes part. Several sessions can share one pi
// process (in-process subagents), so the match is per process, and a pid from
// another pid namespace (a Linux sandbox with its own) is never compared.

import { readlinkSync } from "node:fs";

/** How a session was linked: its pi process asked, an outer pi process did, or only its cwd is in the scope. */
export type ApprovalLink = "process" | "ancestor" | "scope";

export interface ApprovalTarget {
  session: string;
  link: ApprovalLink;
  /** Sessions sharing the pi process, when more than one. */
  shared?: number;
}

export interface LinkableSession {
  id: string;
  pid?: number;
  pidns?: string;
  cwd?: string;
  parentId?: string | null;
}

/** This process's pid namespace on Linux; undefined where there are none. */
export function pidNamespace(): string | undefined {
  try {
    return readlinkSync("/proc/self/ns/pid");
  } catch {
    return undefined;
  }
}

function inside(cwd: string, dir: string): boolean {
  return cwd === dir || cwd.startsWith(dir.endsWith("/") ? dir : `${dir}/`);
}

/**
 * Sessions to show a prompt in. Every pi process in the requester's chain is
 * linked, nearest as "process", outer ones as "ancestor", so a session cannot
 * take a prompt away from the pi that really ran the command, only add itself.
 * Within one process the card goes to the sessions whose parent is not also
 * there. With no process match, sessions working inside the scope are offered
 * it, unattributed; with none of those either, the result is empty.
 */
export function approvalTargets(prompt: { dir: string; pids: number[] }, sessions: LinkableSession[], pidns: string | undefined): ApprovalTarget[] {
  const comparable = sessions.filter((session) =>
    session.pidns === pidns && Number.isInteger(session.pid) && session.pid! > 1);
  const targets: ApprovalTarget[] = [];
  for (const pid of new Set(prompt.pids)) {
    const process = comparable.filter((session) => session.pid === pid);
    if (process.length === 0) continue;
    const ids = new Set(process.map((session) => session.id));
    const link: ApprovalLink = targets.length === 0 ? "process" : "ancestor";
    for (const session of process) {
      if (session.parentId && ids.has(session.parentId)) continue;
      targets.push({ session: session.id, link, ...(process.length > 1 ? { shared: process.length } : {}) });
    }
  }
  if (targets.length > 0) return targets;
  return sessions
    .filter((session) => session.cwd !== undefined && inside(session.cwd, prompt.dir))
    .map((session) => ({ session: session.id, link: "scope" as const }));
}
