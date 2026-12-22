/**
 * write-gate — two permission models, and nothing else.
 *
 *   gate            a write to disk asks first. The dialog names the file (or
 *                   the command) and takes the decision; the change itself is
 *                   read in the transcript above, where pi already renders it —
 *                   a coloured diff for an edit, the file's first ten lines
 *                   (ctrl+o for all of it) for a write, the command for bash.
 *                   You approve once, approve that tool for the rest of the
 *                   session, deny, or deny with a comment — the comment becomes
 *                   the block reason, so the model reads it and can adjust
 *                   instead of guessing why it was refused.
 *
 *                   A write or an edit can also be *reviewed*: magit's hunk
 *                   commenter opens over the pending change (hunks open, since
 *                   the point is to read it), and what you write is handed to
 *                   the model — as the block reason when denied, or as a
 *                   follow-up message when the change lands. Comments need no
 *                   prefix: a question and a change request are both just text
 *                   for the agent. Writing nothing is a no-op, and reviewing
 *                   never decides for you.
 *
 *                   For a write or an edit the dialog also says what the change
 *                   amounts to — hunks and added/removed lines — because the
 *                   dialog shows no content, and without it two attempts at the
 *                   same path are indistinguishable. An edit that no longer
 *                   matches the file is called out there: it cannot apply, and
 *                   pi would only report that after being approved.
 *   yolo (default)  pi's normal behaviour: everything runs, nothing prompts.
 *
 * The gate is off until it is asked for — `--gate` at startup, or `/gate on` once
 * running. `--yolo` still says off explicitly and wins if both are given, so a
 * launcher can force it quiet.
 *
 * Which mode a session is in shows in the footer as a `hud:50:gate` segment —
 * statusline.ts composes `hud:<order>:<id>` keys — and is absent in yolo, so an
 * ungated session says nothing about it. When the gate is on the segment also
 * names the tools granted for the whole session: a silent session-wide grant is
 * how a `git commit` goes ungated without anyone noticing.
 *
 * Every decision is appended as a custom entry: visible in the transcript, never
 * sent to the model, so the audit trail costs no context.
 *
 * ## bash writes
 *
 * The write/edit tools are not the only way to write — `echo x > f`, `sed -i`,
 * `tee`, heredocs, `git checkout`, `python -c "open(f,'w')…"` all do it through
 * bash. So bash is inspected too, but only *asked about when it looks like a
 * write*: redirection, in-place editors, filesystem mutation, git state changes,
 * package installs. Reads (`ls`, `grep`, `cat`, `git status|diff|log`) pass
 * silently, which is the whole point of not gating bash wholesale.
 *
 * Anything that hides the real command — `bash -c`, `eval`, `xargs`,
 * `find -exec`, `sudo`, an inline interpreter — can't be classified, so it asks.
 * Being asked about something harmless is the acceptable price of not passing a
 * write silently; the dialog says *why* it flagged, so a false positive is
 * obvious and cheap to approve.
 *
 * `--gate-bash=off|writes|all` (default `writes`) tunes this when the gate is on:
 * `off` never asks about commands, `all` asks about every one.
 *
 * ## What this is not
 *
 * A speed bump, not a boundary. It catches the common forms; it cannot catch
 * everything (`make`, `npm run build`, a script that writes, a command built
 * from variables). The backstop for "what actually changed" is git: review the
 * diff, or run the work in a worktree (SubagentWorkflow supports worktree
 * isolation) so nothing lands in your checkout unreviewed.
 *
 * Deliberately not a permission system: no rules, no path policy, no bash
 * grammar, no config file.
 *
 * Headless runs (-p, --mode json/rpc, and subagents, which have no dialog to
 * answer) pass through and are recorded as `auto (no UI)`. That is the honest
 * behaviour: approving delegated work belongs at dispatch time, in the tool
 * allowlist of the agent you dispatch, not in a prompt nobody can see.
 */

import { readFileSync } from "node:fs";
import { isAbsolute, join } from "node:path";
import { generateUnifiedPatch, type ExtensionAPI, type ExtensionContext, type ToolCallEvent } from "@earendil-works/pi-coding-agent";
import { reviewHunks } from "./pi-magit.ts";

const STATUS_KEY = "hud:50:gate";

type Decision = "approve" | "approve-session" | "deny" | "deny-comment" | "auto (no UI)";
type BashPolicy = "off" | "writes" | "all";

/** bash constructs that write, with the reason shown in the dialog. */
const BASH_WRITES: Array<{ re: RegExp; why: string }> = [
  { re: /(^|[^&])>>?(?!&)/, why: "redirection" },
  { re: /&>/, why: "redirection" },
  { re: /\btee\b/, why: "tee" },
  { re: /\b(sed|perl)\b[^|;]*\s-[A-Za-z]*i\b/, why: "in-place edit (-i)" },
  { re: /\b(truncate|dd|patch|ed)\b/, why: "file rewrite" },
  { re: /\b(touch|mkdir|rmdir|rm|mv|cp|ln|install|rsync|unzip|chmod|chown)\b/, why: "filesystem change" },
  { re: /\bgit\s+(commit|checkout|reset|restore|apply|stash|clean|add|merge|rebase|cherry-pick|revert|rm|mv|switch|init|clone)\b/, why: "git state change" },
  { re: /\b(npm|pnpm|yarn|bun)\s+(i|install|ci|uninstall|add|remove|update)\b/, why: "package install" },
  { re: /\b(pip|pip3|uv)\s+(install|add|sync)/, why: "package install" },
  { re: /\bnix\s+(flake\s+update|profile|store\s+gc|develop)/, why: "nix state change" },
];

/** constructs that hide the real command, so the answer is "can't tell" -> ask. */
const BASH_OPAQUE: Array<{ re: RegExp; why: string }> = [
  { re: /\b(sh|bash|zsh|dash)\s+-c\b/, why: "shell wrapper" },
  { re: /\b(eval|xargs|sudo)\b/, why: "indirection" },
  { re: /\bfind\b[^|;]*\s-(exec|execdir|delete|ok)\b/, why: "find -exec/-delete" },
  { re: /\b(python|python3|node|ruby|perl)\s+-(c|e)\b/, why: "inline interpreter" },
];

function clip(text: string, max: number): string {
  return text.length <= max ? text : `${text.slice(0, max)}\n… (+${text.length - max} more chars)`;
}

/**
 * Why a bash command needs a look, or undefined when it reads only.
 *
 * Enumerating what writes is undecidable in general, so this is a heuristic over
 * the forms that actually occur. The two redirections that do NOT write are
 * scrubbed first — `2>&1` (duplicating a descriptor) and `>/dev/null` — because
 * they are everywhere in read-only commands and flagging them would train the
 * reader to approve without looking.
 */
export function bashWriteReason(command: string): string | undefined {
  const scrubbed = command
    .replace(/[0-9]?&?>>?\s*\/dev\/null/g, " ")
    .replace(/[0-9]?>&[0-9]/g, " ");
  for (const { re, why } of BASH_OPAQUE) if (re.test(scrubbed)) return `can't tell (${why})`;
  for (const { re, why } of BASH_WRITES) if (re.test(scrubbed)) return why;
  return undefined;
}

/**
 * CustomToolCallEvent carries an arbitrary toolName/input, so the union never
 * narrows to a specific built-in's input type — read fields defensively.
 */
function inputOf(event: ToolCallEvent): Record<string, unknown> {
  return event.input as unknown as Record<string, unknown>;
}

function asString(value: unknown): string {
  return typeof value === "string" ? value : "";
}

/**
 * The dialog's heading. The change is deliberately absent: pi renders the tool
 * call in the transcript above — a coloured diff for an edit, the file's first
 * ten lines (ctrl+o for all of it) for a write, the command for a bash call —
 * and a second, plainer copy in the dialog competes with what is already there.
 * The dialog's job is to say what it is about and take the decision.
 */
export function dialogTitle(event: ToolCallEvent, why: string): string {
  const path = asString(inputOf(event).path);
  const note = why ? `  (${why})` : "";

  if (event.toolName === "write") return `write  ${path}`;
  if (event.toolName === "edit") return `edit  ${path}`;
  if (event.toolName === "bash") return `bash${note}`;
  return path ? `${event.toolName}  ${path}${note}` : `${event.toolName}${note}`;
}

/* ------------------------------------------------------------------ */
/* Reviewing a proposed change: magit's hunk comments, over a patch     */
/* ------------------------------------------------------------------ */

interface PendingEdit {
  oldText: string;
  newText: string;
}

/**
 * Only a change that has hunks can be commented on. bash is out: a command is
 * not a diff, and there would be nothing to attach a comment to.
 */
export function canReview(event: ToolCallEvent): boolean {
  return event.toolName === "write" || event.toolName === "edit";
}

function editsOf(event: ToolCallEvent): PendingEdit[] {
  const raw = inputOf(event).edits;
  if (!Array.isArray(raw)) return [];
  return raw.map((entry) => {
    const edit = entry as Record<string, unknown>;
    return { oldText: asString(edit.oldText), newText: asString(edit.newText) };
  });
}

/**
 * Apply the edits the way pi's edit tool will, as far as a *preview* needs it:
 * every oldText matches exactly once. A stale or ambiguous match returns null
 * rather than guessing, and the caller shows the proposed hunks instead.
 *
 * This is deliberately not pi's implementation — no line-ending or BOM
 * normalisation, no error text — because all it decides is whether a faithful
 * diff of the file can be composed. pi remains the one that performs the edit.
 */
export function applyEdits(base: string, edits: PendingEdit[]): string | null {
  let text = base;
  for (const { oldText, newText } of edits) {
    if (!oldText) return null;
    const at = text.indexOf(oldText);
    if (at === -1 || text.indexOf(oldText, at + 1) !== -1) return null;
    text = text.slice(0, at) + newText + text.slice(at + oldText.length);
  }
  return text;
}

/**
 * git's patch shape, which is what every consumer here expects: magit's parser
 * starts a file on `diff --git` and reads the path after ` b/`, and the review is
 * read by a human who expects what `git diff` writes. jsdiff emits only
 * `--- <path>` / `+++ <path>` with no prefix and no header, so the three header
 * lines are replaced and the hunk bodies are left exactly as jsdiff wrote them.
 * Only the leading pair can match: a body line always carries a ` `, `+` or `-`
 * prefix in front of them.
 */
export function asGitPatch(path: string, patch: string): string {
  const lines = patch.split("\n");
  const jsdiffHeader = lines[0]?.startsWith("--- ") && lines[1]?.startsWith("+++ ") ? 2 : 0;
  return [`diff --git a/${path} b/${path}`, `--- a/${path}`, `+++ b/${path}`, ...lines.slice(jsdiffHeader)].join("\n");
}

/**
 * The patch a review shows for an edit. With the file's current content the diff
 * is composed against it — real context lines and line numbers, i.e. what the
 * edit will actually do. Without it (a stale oldText, an unreadable file) the
 * fallback is the hunks as the model proposed them: still commentable, but it is
 * the proposal rather than a diff of the file, and `composed` says which.
 */
export function editPatch(
  path: string,
  base: string | null,
  edits: PendingEdit[],
): { patch: string; composed: boolean } {
  if (base !== null) {
    const next = applyEdits(base, edits);
    if (next !== null) {
      return { patch: asGitPatch(path, generateUnifiedPatch(path, base, next)), composed: true };
    }
  }
  return {
    patch: edits
      .map((e) => asGitPatch(path, generateUnifiedPatch(path, e.oldText, e.newText)))
      .join("\n"),
    composed: false,
  };
}

/**
 * A write is a whole-file change: diff against what is on disk, or against
 * nothing when the file is new, which makes every line an addition.
 */
export function writePatch(path: string, base: string | null, content: string): string {
  return asGitPatch(path, generateUnifiedPatch(path, base ?? "", content));
}

/**
 * The patch for a pending write/edit, read from disk when possible. `stale` says
 * the edits no longer match the file, so the change cannot apply as it stands.
 * `note` is the caveat the caller surfaces when the patch is not a diff of the
 * file on disk: the edit no longer matches it, or the file could not be read.
 */
export interface PendingPatch {
  patch: string;
  stale?: boolean;
  note?: string;
}

export function patchFor(event: ToolCallEvent, cwd: string): PendingPatch {
  const path = asString(inputOf(event).path);
  let base: string | null = null;
  let unreadable = false;
  try {
    base = readFileSync(isAbsolute(path) ? path : join(cwd, path), "utf8");
  } catch (err) {
    unreadable = (err as NodeJS.ErrnoException).code !== "ENOENT";
  }

  if (event.toolName === "edit") {
    const composed = editPatch(path, base, editsOf(event));
    // Only claim staleness when the file was actually read and compared: an
    // unreadable file is a different problem with a different fix.
    const stale = !composed.composed && base !== null;
    return {
      patch: composed.patch,
      stale,
      note: composed.composed
        ? undefined
        : stale
          ? "the file no longer matches this edit — showing the proposed hunks"
          : "the file could not be read — showing the proposed hunks",
    };
  }
  return {
    patch: writePatch(path, base, asString(inputOf(event).content)),
    note: unreadable ? "the file could not be read — showing it as if it were new" : undefined,
  };
}

/**
 * What the dialog can say about a change it does not show: its size, and whether
 * it can still apply. The gate shows no content, so this is what tells one
 * attempt to a path from the next — the reason it exists.
 */
export function changeSummary(pending: PendingPatch): string {
  const lines = pending.patch.split("\n");
  const hunks = lines.filter((line) => line.startsWith("@@")).length;
  const added = lines.filter((line) => line.startsWith("+") && !line.startsWith("+++")).length;
  const removed = lines.filter((line) => line.startsWith("-") && !line.startsWith("---")).length;
  const shape = `${hunks} hunk${hunks === 1 ? "" : "s"} · +${added} −${removed}`;
  return pending.stale ? `${shape}\n⚠ the file no longer matches this edit` : shape;
}

/**
 * What the model is told when an edit that cannot apply is refused: the finding
 * is about its edit, not about the refusal. pi would report the same thing when
 * the tool runs, which is exactly why the prompt is not worth a second approval.
 */
export const STALE_DENIAL =
  "denied by the user: the file no longer matches this edit, so it cannot apply — read the file and propose it again";

/**
 * The block reason on a denial: your typed comment first, then the review's, so
 * a remark about a hunk is never hidden behind a one-line note. Undefined when
 * there is nothing to say, which leaves the plain "denied by the user".
 */
export function denyReason(typed: string | undefined, review: string | null): string | undefined {
  const parts = [typed?.trim(), review?.trim()].filter((part): part is string => Boolean(part));
  return parts.length > 0 ? parts.join("\n\n") : undefined;
}

/**
 * The footer segment: the mode, plus what has been granted for the rest of the
 * session. `gate: on` alone reads as a bare tick after an "Approve all … this
 * session", and a silent session-wide grant is how a `git commit` goes ungated
 * without anyone noticing — so the tick names its tools. Sorted, because a set's
 * iteration order is insertion order and the footer should not reshuffle.
 */
export function gateStatus(yolo: boolean, approved: Set<string>): string | undefined {
  if (yolo) return undefined;
  if (approved.size === 0) return "gate: on";
  return `gate: on · ✓ ${[...approved].sort().join(", ")}`;
}

export default function writeGate(pi: ExtensionAPI): void {
  // The gate is off unless a session asks for it. `--yolo` says so explicitly and
  // wins over `--gate`, so a launcher that wants it quiet is never overruled by a
  // default someone else set.
  let yolo = pi.getFlag("yolo") === true || pi.getFlag("gate") !== true;
  const bashFlag = pi.getFlag("gate-bash");
  let bashPolicy: BashPolicy = bashFlag === "off" || bashFlag === "all" ? bashFlag : "writes";
  const approvedForSession = new Set<string>();

  /** The dialog label, or undefined when this call is not gated. */
  function gateLabel(event: ToolCallEvent): string | undefined {
    if (event.toolName === "write" || event.toolName === "edit") return "";
    if (event.toolName !== "bash" || bashPolicy === "off") return undefined;
    if (bashPolicy === "all") return "every command";
    const reason = bashWriteReason(asString(inputOf(event).command));
    return reason ? `looks like a write: ${reason}` : undefined;
  }

  function paint(ctx: ExtensionContext): void {
    // Cleared in yolo, so the footer only ever shows the gate when it is on.
    ctx.ui.setStatus(STATUS_KEY, gateStatus(yolo, approvedForSession));
  }

  function record(event: ToolCallEvent, decision: Decision, comment?: string): void {
    const input = inputOf(event);
    pi.appendEntry("write-gate", {
      tool: event.toolName,
      target: clip(asString(input.path) || asString(input.command), 160),
      decision,
      ...(comment ? { comment } : {}),
    });
  }

  function setMode(next: boolean, ctx: ExtensionContext): void {
    yolo = next;
    approvedForSession.clear();
    paint(ctx);
    ctx.ui.notify(
      yolo ? "write gate off — yolo, writes run unprompted" : "write gate on — writes ask first",
      "info",
    );
  }

  pi.registerFlag("gate", {
    description: "Ask before writes, edits and write-looking commands (write-gate); off by default",
    type: "boolean",
    default: false,
  });
  pi.registerFlag("yolo", {
    description: "Run without asking before writes (write-gate); the default, and overrides --gate",
    type: "boolean",
    default: false,
  });
  pi.registerFlag("gate-bash", {
    description: "Bash gate: off | writes | all (default: writes — only write-looking commands ask)",
    type: "string",
    default: "writes",
  });

  pi.registerCommand("gate", {
    description: "Write gate: /gate on|off|status (default: off — writes run unprompted)",
    handler: async (args, ctx) => {
      const arg = args.trim().toLowerCase();
      if (arg === "on") setMode(false, ctx);
      else if (arg === "off" || arg === "yolo") setMode(true, ctx);
      else if (arg === "") setMode(!yolo, ctx);
      else if (arg === "status") {
        paint(ctx);
        ctx.ui.notify(
          yolo ? "write gate: off (yolo)" : `write gate: on — writes ask first (bash: ${bashPolicy})`,
          "info",
        );
      } else if (arg === "bash off" || arg === "bash writes" || arg === "bash all") {
        bashPolicy = arg.slice(5) as BashPolicy;
        approvedForSession.clear();
        ctx.ui.notify(`write gate: bash policy ${bashPolicy}`, "info");
      } else ctx.ui.notify("usage: /gate [on|off|status|bash off|writes|all]", "warning");
    },
  });

  // No keyboard shortcut: a global key is a claim on every session, and twice now the
  // claim landed on a key something else already had — pi's own alt-screen search,
  // then pi-web-access's binding. `/gate` is the way in, and it reports the mode
  // rather than toggling blind.

  pi.on("session_start", async (_event, ctx) => {
    approvedForSession.clear();
    paint(ctx);
  });

  pi.on("session_shutdown", async (_event, ctx) => {
    ctx.ui.setStatus(STATUS_KEY, undefined);
  });

  /**
   * Open magit's hunk commenter over the pending change. Null means cancelled or
   * nothing written.
   */
  const reviewChange = async (
    event: ToolCallEvent,
    why: string,
    ctx: ExtensionContext,
    pending: PendingPatch,
  ) => {
    const path = asString(inputOf(event).path);
    // Surfaced before the overlay opens: the note describes what the review shows.
    if (pending.note) ctx.ui.notify(`Reviewing the proposed change — ${pending.note}.`, "warning");
    return reviewHunks({
      ctx,
      title: dialogTitle(event, why),
      patch: pending.patch,
      subject: `the proposed change to ${path}`,
      emptyMessage: "This change has no hunks to comment on.",
    });
  };

  pi.on("tool_call", async (event, ctx) => {
    if (yolo) return;
    const why = gateLabel(event);
    if (why === undefined) return;
    if (approvedForSession.has(event.toolName)) return;

    if (!ctx.hasUI) {
      record(event, "auto (no UI)");
      return;
    }

    // Reviewing collects comments and comes back here: the decision is still
    // pending, whatever was written stays attached to it, and an empty review
    // changes nothing.
    let review: string | null = null;
    let commented = 0;
    const reviewable = canReview(event);
    // Read once for both the heading's shape line and the review: they have to
    // describe the same change.
    const pending = reviewable ? patchFor(event, ctx.cwd) : null;

    for (;;) {
      const heading = pending ? `${dialogTitle(event, why)}\n${changeSummary(pending)}` : dialogTitle(event, why);
      const reviewOption =
        commented > 0
          ? `Review the change… (${commented} comment${commented === 1 ? "" : "s"})`
          : "Review the change…";
      const choice = await ctx.ui.select(heading, [
        "Approve once",
        `Approve all ${event.toolName} this session`,
        "Deny",
        "Deny with a comment…",
        ...(reviewable ? [reviewOption] : []),
      ]);

      if (reviewable && choice === reviewOption) {
        const result = await reviewChange(event, why, ctx, pending!);
        if (result) {
          review = result.summary;
          commented = result.comments;
        }
        continue;
      }

      if (choice === `Approve all ${event.toolName} this session`) {
        approvedForSession.add(event.toolName);
        record(event, "approve-session", review ?? undefined);
        paint(ctx);
        // The change lands now; the comments follow as a message so the agent
        // answers or acts on them without this turn being interrupted.
        if (review) pi.sendUserMessage(review, { deliverAs: "followUp" });
        return;
      }

      if (choice === "Approve once") {
        record(event, "approve", review ?? undefined);
        if (review) pi.sendUserMessage(review, { deliverAs: "followUp" });
        return;
      }

      if (choice === "Deny with a comment…") {
        const typed = await ctx.ui.input("Comment for the model", "what to change, or why not");
        const reason = denyReason(typed, review);
        record(event, "deny-comment", reason);
        return { block: true, reason: reason ?? (pending?.stale ? STALE_DENIAL : "denied by the user") };
      }

      // "Deny", or the dialog was dismissed.
      record(event, "deny", review ?? undefined);
      return { block: true, reason: review ?? (pending?.stale ? STALE_DENIAL : "denied by the user") };
    }
  });
}
