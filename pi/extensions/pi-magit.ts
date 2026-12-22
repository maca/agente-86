/**
 * pi-magit — a magit-inspired git status/staging buffer for pi.
 *
 * Open with `/magit` (alias: `/git-review`).
 *
 * Inside the buffer:
 *   j / k  (or ↓ / ↑)   move selection (on a hunk's header row, the whole hunk is shown selected)
	 *   ← / →               walk the tree: out from a line to its hunk, its file and its
 *                       section, and back in again — Tab and Enter open and close
 *   space               select the lines a comment will name: the first press starts the
 *                       selection on the cursor's line, ↑/↓ extend it, the second settles
 *                       it and the third drops it (the cursor stays inside the hunk)
 *   Enter               expand a hunk to a navigable row per line (again: back to its preview)
 *   TAB                 show / hide a hunk's content (shown: a compact preview; hidden: the header alone)
 *   TAB / Enter         (on sections and files) expand / collapse
 *   s                   stage (hunk / file / section)
 *   u                   unstage (hunk / file / section)
 *   K                   discard (hunk / file / section) — prompts for confirmation
 *   c                   add a comment on the selected hunk/file (CH:/CHANGE: = actionable edit)
 *   x                   remove comments on the selected hunk/file
 *   e                   open the selected file in $VISUAL / $EDITOR
 *   C                   commit the staged changes (opens editor with a suggested message)
 *   g / G               jump to top / bottom
 *   r                   refresh
 *   Enter               navigate into a submodule (also on submodule pointer-change rows in staged/unstaged); on the parent row, jump back
 *   q                   quit and send comments to the LLM now
 *   Q                   quit and queue comments for the next turn
 *   Escape              quit without sending comments
 *
 * Install: place in ~/.pi/agent/extensions/ (global) or .pi/extensions/ (project-local).
 */

import type { AgentToolResult, ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";
import { Container, Input, parseKey, Text, truncateToWidth, visibleWidth } from "@earendil-works/pi-tui";
import { spawn } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, join, relative, resolve } from "node:path";
import { Type } from "typebox";

/* ------------------------------------------------------------------ */
/* Types                                                               */
/* ------------------------------------------------------------------ */

type SectionId = "staged" | "unstaged" | "unmerged" | "untracked" | "submodules";

interface Hunk {
	id: string;
	header: string;
	lines: string[];
	patch: string;
	oldStart: number;
	oldCount: number;
	newStart: number;
	newCount: number;
	expanded: boolean;
	showPreview: boolean;
	combined?: boolean;
}

interface FileNode {
	type: "file";
	path: string;
	section: SectionId;
	fileLevelOnly?: string;
	conflictCode?: string;
	hasOurs?: boolean;
	hasTheirs?: boolean;
	hunks: Hunk[];
	expanded: boolean;
}

interface ConflictRegion {
	hunk: Hunk;
	startIdx: number;
	midIdx: number;
	endIdx: number;
}

interface SubmoduleInfo {
	path: string;
	status: string;
}

interface SectionNode {
	type: "section";
	id: SectionId;
	title: string;
	expanded: boolean;
	files: FileNode[];
	submodules?: SubmoduleInfo[];
}

interface GitState {
	branch: string;
	sections: SectionNode[];
}

type Row =
	| { kind: "section"; section: SectionNode }
	| { kind: "file"; file: FileNode; section: SectionId }
	| { kind: "hunk"; file: FileNode; hunk: Hunk; section: SectionId }
	| { kind: "line"; file: FileNode; hunk: Hunk; section: SectionId; lineIndex: number }
	| { kind: "comment"; file: FileNode; hunk?: Hunk; target: CommentTarget; index: number; section: SectionId }
	| { kind: "submodule"; sub: SubmoduleInfo }
	| { kind: "parent" };

interface Minibuffer {
	prompt: string;
	onYes?: () => void;
}

type QuitResult = { summary: string | null; mode: "now" | "queue" | "none"; rebaseStarted?: boolean };

/* ------------------------------------------------------------------ */
/* Git helpers                                                         */
/* ------------------------------------------------------------------ */

function gitGreen(t: string): string { return "\x1b[32m" + t + "\x1b[39m"; }
function gitRed(t: string): string { return "\x1b[31m" + t + "\x1b[39m"; }
function gitYellow(t: string): string { return "\x1b[33m" + t + "\x1b[39m"; }

function extractPath(line: string): string {
	const rest = line.slice(4);
	if (rest === "/dev/null") return "";
	if (rest.startsWith("a/")) return rest.slice(2);
	if (rest.startsWith("b/")) return rest.slice(2);
	return rest;
}

function pathFromDiffLine(line: string): string {
	const idx = line.indexOf(" b/");
	if (idx === -1) return "";
	return line.slice(idx + 3);
}

/**
 * Parse `git diff` / `git diff --cached` output into per-file hunks. Exported
 * for the public reviewHunks overlay and the tests; `section` only tags the
 * nodes and seeds the hunk keys, it does not change the parse.
 */
export function parseDiff(output: string, section: "staged" | "unstaged", expandFiles = true): FileNode[] {
	const files: FileNode[] = [];
	const lines = output.split("\n");
	let file: FileNode | null = null;
	let diffLine = "";
	let aLine = "";
	let bLine = "";
	let hunkHeader = "";
	let hunkLines: string[] = [];
	let fileLevelReason: string | undefined;

	const pushHunk = () => {
		if (file && hunkHeader) {
			const m = hunkHeader.match(/@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/);
			const header = hunkHeader;
			const patch = [diffLine, aLine, bLine, header, ...hunkLines].join("\n") + "\n";
			file.hunks.push({
				id: `${section}:${file.path}@@${header}`,
				header,
				lines: hunkLines,
				patch,
				oldStart: m ? parseInt(m[1], 10) : 0,
				oldCount: m && m[2] ? parseInt(m[2], 10) : 1,
				newStart: m ? parseInt(m[3], 10) : 0,
				newCount: m && m[4] ? parseInt(m[4], 10) : 1,
				expanded: false,
				showPreview: true,
			});
		}
		hunkHeader = "";
		hunkLines = [];
	};

	const pushFile = () => {
		if (file) {
			pushHunk();
			if (!file.path) file.path = pathFromDiffLine(diffLine);
			if (fileLevelReason) {
				file.fileLevelOnly = fileLevelReason;
				file.hunks = []; // handle new/deleted/rename/binary at file level only
			}
			files.push(file);
		}
		file = null;
		fileLevelReason = undefined;
	};

	for (const line of lines) {
		if (line.startsWith("diff --git ")) {
			pushFile();
			file = { type: "file", path: "", section, hunks: [], expanded: expandFiles };
			diffLine = line;
			aLine = "";
			bLine = "";
		} else if (!file) {
			continue;
		} else if (line.startsWith("new file mode")) {
			fileLevelReason = "new file";
		} else if (line.startsWith("deleted file mode")) {
			fileLevelReason = "deleted";
		} else if (
			line.startsWith("rename from") ||
			line.startsWith("rename to") ||
			line.startsWith("copy from") ||
			line.startsWith("copy to") ||
			line.startsWith("similarity index")
		) {
			fileLevelReason = "rename";
		} else if (line.startsWith("Binary files") || line.startsWith("GIT binary patch")) {
			fileLevelReason = "binary";
		} else if (line.startsWith("Submodule ")) {
			fileLevelReason = "submodule";
		} else if (line.startsWith("--- ")) {
			aLine = line;
			if (line === "--- /dev/null") fileLevelReason = fileLevelReason || "new file";
		} else if (line.startsWith("+++ ")) {
			bLine = line;
			if (line === "+++ /dev/null") {
				fileLevelReason = fileLevelReason || "deleted";
				file.path = extractPath(aLine);
			} else {
				file.path = extractPath(line);
			}
		} else if (line.startsWith("@@")) {
			pushHunk();
			hunkHeader = line;
			hunkLines = [];
		} else if (hunkHeader) {
			hunkLines.push(line);
		}
	}
	pushFile();
	return files;
}

async function listUntracked(pi: ExtensionAPI, cwd: string): Promise<FileNode[]> {
	const { stdout, code } = await pi.exec("git", ["-C", cwd, "ls-files", "--others", "--exclude-standard"]);
	if (code !== 0 || !stdout.trim()) return [];
	return stdout
		.split("\n")
		.filter((l) => l.trim().length > 0)
		.map((p) => ({ type: "file", path: p, section: "untracked", hunks: [], expanded: false }));
}

async function listSubmodules(pi: ExtensionAPI, cwd: string): Promise<SubmoduleInfo[]> {
	const { stdout, code } = await pi.exec("git", ["-C", cwd, "submodule", "status"]);
	if (code !== 0 || !stdout.trim()) return [];
	const statusLabels: Record<string, string> = {
		" ": "up to date",
		"-": "not initialized",
		"+": "different commit",
		"U": "merge conflict",
		"?": "invalid",
	};
	const subs: SubmoduleInfo[] = [];
	for (const line of stdout.split("\n")) {
		if (!line.trim()) continue;
		const statusChar = line[0];
		const body = line.slice(1);
		const spaceIdx = body.indexOf(" ");
		if (spaceIdx === -1) continue;
		const path = body.slice(spaceIdx + 1).replace(/\s+\([^)]*\)\s*$/, "").trim();
		if (!path) continue;
		subs.push({ path, status: statusLabels[statusChar] ?? statusChar });
	}
	// A submodule can be mid-merge (its own MERGE_HEAD set) while the superproject
	// records its pointer as up to date. Surface that conflict here so it is not
	// silently hidden inside a submodule the user has not yet navigated into.
	await Promise.all(subs.map(async (sub) => {
		if (sub.status === "merge conflict") return;
		const res = await pi.exec("git", ["-C", resolve(cwd, sub.path), "ls-files", "--unmerged"]);
		if (res.code === 0 && res.stdout.trim()) sub.status = "merge conflict";
	}));
	return subs;
}

/** True for the two-character `git status --porcelain` codes that denote an unmerged path. */
function isUnmergedCode(code: string): boolean {
	return /^(DD|AU|UD|UA|DU|AA|UU)$/.test(code);
}

/** Human-readable explanation for non-content (no combined diff) conflict codes. */
function unmergedReason(code: string): string {
	switch (code) {
		case "DD": return "deleted by both";
		case "DU": return "deleted by us, modified by them";
		case "UD": return "modified by us, deleted by them";
		case "AU": return "added by us";
		case "UA": return "added by them";
		default: return "merge conflict";
	}
}

/**
 * Parse `git diff --diff-filter=U` combined-diff output into unmerged FileNodes.
 * Content conflicts (UU/AA) produce combined hunks whose lines carry a two-column
 * prefix: column 1 is HEAD (ours), column 2 is the merged side (theirs). Lines with
 * a "++" prefix exist in neither parent (conflict markers / the resolution).
 */
function parseUnmergedDiff(output: string): FileNode[] {
	const files: FileNode[] = [];
	const lines = output.split("\n");
	let file: FileNode | null = null;
	let hunkHeader = "";
	let hunkLines: string[] = [];

	const pushHunk = () => {
		if (file && hunkHeader) {
			const m = hunkHeader.match(/^@@@ -(\d+)(?:,(\d+))? -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@@/);
			file.hunks.push({
				id: `unmerged:${file.path}@@${hunkHeader}`,
				header: hunkHeader,
				lines: hunkLines,
				patch: "",
				oldStart: m ? parseInt(m[1], 10) : 0,
				oldCount: m && m[2] ? parseInt(m[2], 10) : 1,
				newStart: m ? parseInt(m[5], 10) : 0,
				newCount: m && m[6] ? parseInt(m[6], 10) : 1,
				expanded: false,
				showPreview: true,
				combined: true,
			});
		}
		hunkHeader = "";
		hunkLines = [];
	};

	const pushFile = () => {
		if (file) {
			pushHunk();
			files.push(file);
		}
		file = null;
	};

	for (const line of lines) {
		if (line.startsWith("diff --cc ")) {
			pushFile();
			file = { type: "file", path: line.slice("diff --cc ".length).trim(), section: "unmerged", hunks: [], expanded: false };
		} else if (!file) {
			continue;
		} else if (line.startsWith("@@@")) {
			pushHunk();
			hunkHeader = line;
			hunkLines = [];
		} else if (hunkHeader) {
			hunkLines.push(line);
		}
	}
	pushFile();
	return files;
}

/**
 * Split a combined hunk into its individual `<<<<<<<` … `>>>>>>>` conflict regions.
 * Marker lines carry the `++` prefix (present in neither parent); the chosen side's
 * content is taken as the plain (prefix-stripped) lines between the markers.
 */
function conflictRegions(hunk: Hunk): ConflictRegion[] {
	const regions: ConflictRegion[] = [];
	let start = -1;
	let mid = -1;
	for (let i = 0; i < hunk.lines.length; i++) {
		const l = hunk.lines[i];
		if (!l.startsWith("++")) continue;
		const rest = l.slice(2);
		if (rest.startsWith("<<<<<<<")) start = i;
		else if (rest.startsWith("=======")) mid = i;
		else if (rest.startsWith(">>>>>>>")) {
			if (start >= 0 && mid > start) regions.push({ hunk, startIdx: start, midIdx: mid, endIdx: i });
			start = -1;
			mid = -1;
		}
	}
	return regions;
}

/** Unmerged paths (all conflict types), with combined-diff content where available. */
async function listUnmerged(pi: ExtensionAPI, cwd: string): Promise<FileNode[]> {
	const lsRes = await pi.exec("git", ["-C", cwd, "ls-files", "--unmerged"]);
	if (lsRes.code !== 0) return [];
	const paths = new Set<string>();
	const stages = new Map<string, { ours: boolean; theirs: boolean }>();
	for (const line of lsRes.stdout.split("\n")) {
		const tab = line.indexOf("\t");
		if (tab === -1) continue;
		const path = line.slice(tab + 1);
		if (!path) continue;
		const stage = line.slice(0, tab).trim().split(/\s+/)[2];
		const rec = stages.get(path) ?? { ours: false, theirs: false };
		if (stage === "2") rec.ours = true;
		else if (stage === "3") rec.theirs = true;
		stages.set(path, rec);
		paths.add(path);
	}
	if (paths.size === 0) return [];

	const codes = new Map<string, string>();
	const stRes = await pi.exec("git", ["-C", cwd, "status", "--porcelain", "-z"]);
	if (stRes.code === 0) {
		for (const entry of stRes.stdout.split("\0")) {
			if (entry.length < 4) continue;
			const code = entry.slice(0, 2);
			if (!isUnmergedCode(code)) continue;
			const path = entry.slice(3);
			if (path) codes.set(path, code);
		}
	}

	const diffRes = await pi.exec("git", ["-C", cwd, "diff", "--no-color", "--diff-filter=U"]);
	const contentFiles = diffRes.code === 0 ? parseUnmergedDiff(diffRes.stdout) : [];
	const byPath = new Map<string, FileNode>();
	for (const f of contentFiles) byPath.set(f.path, f);

	const result: FileNode[] = [];
	for (const path of paths) {
		const f = byPath.get(path);
		const st = stages.get(path) ?? { ours: false, theirs: false };
		if (f) {
			f.conflictCode = codes.get(path) ?? "UU";
			f.hasOurs = st.ours;
			f.hasTheirs = st.theirs;
			result.push(f);
		} else {
			const code = codes.get(path) ?? "UU";
			result.push({
				type: "file",
				path,
				section: "unmerged",
				hunks: [],
				expanded: false,
				conflictCode: code,
				hasOurs: st.ours,
				hasTheirs: st.theirs,
				fileLevelOnly: unmergedReason(code),
			});
		}
	}
	return result;
}

async function superprojectRoot(pi: ExtensionAPI, cwd: string): Promise<string | null> {
	const res = await pi.exec("git", ["-C", cwd, "rev-parse", "--show-superproject-working-tree"]);
	if (res.code !== 0 || !res.stdout.trim()) return null;
	return res.stdout.trim();
}

async function collectGitState(pi: ExtensionAPI, cwd: string): Promise<GitState> {
	const [branchRes, stagedRes, unstagedRes, untracked, unmerged, submodules] = await Promise.all([
		pi.exec("git", ["-C", cwd, "rev-parse", "--abbrev-ref", "HEAD"]),
		pi.exec("git", ["-C", cwd, "diff", "--cached", "--unified=3", "--no-color"]),
		pi.exec("git", ["-C", cwd, "diff", "--unified=3", "--no-color"]),
		listUntracked(pi, cwd),
		listUnmerged(pi, cwd),
		listSubmodules(pi, cwd),
	]);

	const branch = branchRes.stdout.trim() || "(detached HEAD)";
	const sections: SectionNode[] = [
		{ type: "section", id: "staged", title: "Staged changes", expanded: true, files: parseDiff(stagedRes.stdout, "staged", false) },
		{ type: "section", id: "unstaged", title: "Unstaged changes", expanded: true, files: parseDiff(unstagedRes.stdout, "unstaged", false) },
	];
	if (unmerged.length > 0) {
		sections.push({ type: "section", id: "unmerged", title: "Unmerged changes", expanded: true, files: unmerged });
	}
	sections.push({ type: "section", id: "untracked", title: "Untracked files", expanded: true, files: untracked });
	if (submodules.length > 0) {
		sections.push({ type: "section", id: "submodules", title: "Submodules", expanded: true, files: [], submodules });
	}
	return { branch, sections };
}

/* ------------------------------------------------------------------ */
/* Patch temp files (git apply reads patches from files, not stdin)    */
/* ------------------------------------------------------------------ */

let patchDir: string | undefined;

function writePatch(patch: string): string {
	if (!patchDir) patchDir = mkdtempSync(join(tmpdir(), "pi-magit-"));
	const f = join(patchDir, `hunk-${process.pid}-${Date.now()}-${Math.random().toString(36).slice(2)}.patch`);
	writeFileSync(f, patch, "utf8");
	return f;
}

/* ------------------------------------------------------------------ */
/* Branch worktree sandbox (history rewrite happens here, not in main) */
/* ------------------------------------------------------------------ */

function branchNameFor(base: string): string {
	const safe = (base || "detached").replace(/[^A-Za-z0-9._/-]/g, "-") || "detached";
	return `pi-magit/${safe}`;
}

async function createBranchWorktree(pi: ExtensionAPI, cwd: string, branchName: string): Promise<string> {
	// Remove any stale worktree from a previous session on this branch.
	const list = await pi.exec("git", ["-C", cwd, "worktree", "list", "--porcelain"]);
	if (list.code === 0) {
		let path = "";
		for (const line of list.stdout.split("\n")) {
			if (line.startsWith("worktree ")) path = line.slice("worktree ".length);
			else if (line.startsWith(`branch refs/heads/${branchName}`)) {
				if (path) await pi.exec("git", ["-C", cwd, "worktree", "remove", "--force", path]).catch(() => {});
			}
		}
	}
	// (Re)point the branch at the current HEAD.
	await pi.exec("git", ["-C", cwd, "update-ref", `refs/heads/${branchName}`, "HEAD"]);
	// Create the worktree on the branch.
	const path = join(tmpdir(), `pi-magit-wt-${process.pid}-${Date.now()}-${Math.random().toString(36).slice(2, 8)}`);
	const res = await pi.exec("git", ["-C", cwd, "worktree", "add", path, branchName]);
	if (res.code !== 0) {
		throw new Error(`git worktree add failed: ${(res.stderr || "").trim() || `exit ${res.code}`}`);
	}
	return path;
}

async function removeBranchWorktree(pi: ExtensionAPI, cwd: string, path: string, branchName: string, deleteBranch: boolean, force = true): Promise<void> {
	const removeArgs = ["-C", cwd, "worktree", "remove"];
	if (force) removeArgs.push("--force");
	removeArgs.push(path);
	await pi.exec("git", removeArgs).catch(() => {});
	await pi.exec("git", ["-C", cwd, "worktree", "prune"]).catch(() => {});
	if (deleteBranch) {
		await pi.exec("git", ["-C", cwd, "branch", force ? "-D" : "-d", branchName]).catch(() => {});
	}
}

/* ------------------------------------------------------------------ */
/* Comment-driven interactive rebase (shared, module-level state)      */
/* ------------------------------------------------------------------ */

/** A commit the rebase must stop at (has actionable comments or an edit commit). */
type RebaseStop = { sha: string; short: string; subject: string };

/**
 * Module-level state for an in-flight comment-driven rebase. Shared between
 * the CommitReviewComponent that started it, the RebaseStopComponent harness
 * shown at each stop, and the rebase_* guardrail tools. In-memory only (v1).
 */
type PendingRebase = {
	worktreePath: string;
	worktreeRepo: string; // the real repo root (used for finalize checkout/reset)
	branchName: string; // synthetic rebase branch
	baseBranch: string; // original branch, left untouched
	stops: RebaseStop[]; // oldest-first
	stopIndex: number; // index of the current stop
	comments: Map<string, Comment[]>; // shared with the review component
	done: boolean;
	// When the rebase targets a submodule repo (not the superproject we opened):
	submodulePath: string | null; // path relative to the superproject, e.g. "tool"
	superproject: string | null; // superproject root for the finalize pointer bump
	atConflict: boolean; // current stop is a conflict (not a clean edit stop)
};

let pendingRebase: PendingRebase | null = null;

/** Spawn git with extra env vars (pi.exec has no env option). Mirrors ExecResult shape. */
function gitWithEnv(wt: string, args: string[], env: Record<string, string>): Promise<{ code: number; stdout: string; stderr: string }> {
	return new Promise((res) => {
		const child = spawn("git", ["-C", wt, ...args], { env: { ...process.env, ...env }, shell: false });
		let stdout = "";
		let stderr = "";
		child.stdout?.on("data", (d) => (stdout += d));
		child.stderr?.on("data", (d) => (stderr += d));
		child.on("error", () => res({ code: 1, stdout, stderr: stderr || "spawn error" }));
		child.on("close", (code) => res({ code: code ?? 1, stdout, stderr }));
	});
}

/** Guardrail tool names exposed only while a comment-driven rebase is paused. */
const REBASE_TOOL_NAMES = ["rebase_continue", "rebase_abort", "rebase_view_hunks"];

function activateRebaseTools(pi: ExtensionAPI): void {
	try {
		pi.setActiveTools([...new Set([...pi.getActiveTools(), ...REBASE_TOOL_NAMES])]);
	} catch { /* best-effort */ }
}

function deactivateRebaseTools(pi: ExtensionAPI): void {
	try {
		pi.setActiveTools(pi.getActiveTools().filter((n) => !REBASE_TOOL_NAMES.includes(n)));
	} catch { /* best-effort */ }
}

/** True if the worktree currently has a rebase paused (edit stop or conflict). */
async function rebaseInProgress(pi: ExtensionAPI, wt: string): Promise<boolean> {
	const r = await pi.exec("git", ["-C", wt, "rev-parse", "--verify", "--quiet", "REBASE_HEAD"]);
	return r.code === 0;
}

/** List unmerged (conflicted) paths in the worktree, or [] when clean. */
async function unmergedFiles(pi: ExtensionAPI, wt: string): Promise<string[]> {
	const r = await pi.exec("git", ["-C", wt, "diff", "--name-only", "--diff-filter=U"]);
	if (r.code !== 0) return [];
	return r.stdout.split("\n").map((s) => s.trim()).filter(Boolean);
}

/** True if the worktree has staged or unstaged changes (dirty). */
async function worktreeDirty(pi: ExtensionAPI, wt: string): Promise<boolean> {
	const r = await pi.exec("git", ["-C", wt, "status", "--porcelain"]);
	return r.code === 0 && r.stdout.trim().length > 0;
}

/** Actionable + note comments recorded against a given commit sha. */
function commentsForSha(comments: Map<string, Comment[]>, sha: string): { action: string[]; notes: string[] } {
	const action: string[] = [];
	const notes: string[] = [];
	for (const [key, entries] of comments) {
		const parts = key.split("\u0000");
		if (parts[0] !== sha) continue;
		const kind = parts[1];
		const path = parts[2];
		const header = parts[3];
		for (const c of entries) {
			const line = commentLine(c);
			const bucket = isEditInstruction(c.text) ? action : notes;
			if (kind === "F") bucket.push(`File: ${path}`, `  - ${line}`);
			else bucket.push(`File: ${path}`, `  ${header}`, `    - ${line}`);
		}
	}
	return { action, notes };
}

/** Remove all comments recorded against a given commit sha. */
function clearCommentsForSha(comments: Map<string, Comment[]>, sha: string): void {
	for (const key of [...comments.keys()]) {
		if (key.split("\u0000")[0] === sha) comments.delete(key);
	}
}

/* ------------------------------------------------------------------ */
/* Component                                                           */
/* ------------------------------------------------------------------ */

const MAX_HUNK_LINES = 12;

/*
 * A hunk's fold state is two independent booleans — `expanded` (the body is a
 * row per diff line, navigable) and `showPreview` (folded, with a compact
 * preview) — which gives three visible states:
 *
 *   closed    !expanded && !showPreview   the header alone
 *   compact   !expanded &&  showPreview   the header and up to MAX_HUNK_LINES lines
 *   expanded   expanded                   the header and a navigable row per line
 *
 * Open/closed and compact/expanded are separate axes: Tab (Enter is "navigate"
 * in the buffers and "send" in the review overlay, which uses space instead)
 * moves along the first, and the second decides whether the body is navigable
 * line by line. Keeping the two transitions here, rather than inline in each of
 * the three components, is what lets the cycle be tested without a terminal.
 */

/**
 * Open/close a hunk. Closing drops the preview as well, so reopening lands
 * compact rather than expanded — the state a fresh hunk starts in.
 */
export function toggleHunkOpen(h: Hunk): void {
	if (h.expanded || h.showPreview) {
		h.expanded = false;
		h.showPreview = false;
	} else {
		h.expanded = false;
		h.showPreview = true;
	}
}

/**
 * Compact ↔ expanded: whether the body is a navigable row per diff line.
 * Returns whether the hunk is expanded now, so the caller can move the cursor
 * to its first line — with the marker gone from line rows, that landing is the
 * signal that the body is expanded.
 */
export function toggleHunkExpanded(h: Hunk): boolean {
	if (h.expanded) {
		h.expanded = false;
		h.showPreview = true;
		return false;
	}
	h.expanded = true;
	// Kept true so folding back to compact has its preview ready, as openAllHunks
	// (the review overlay's default) leaves it.
	h.showPreview = true;
	return true;
}

/**
 * The rows the tree walk reads: the working-tree buffer's rows and the diff rows
 * of the two review surfaces all carry a file, a hunk or a line.
 */
/**
 * What the walk needs from a row that can be opened or closed: the working-tree
 * buffer's section rows and its file rows both carry it (a `files` count lets →
 * tell an empty section from one with something to enter).
 */
export interface TreeNode {
	expanded: boolean;
	files?: readonly unknown[];
}

/**
 * The rows the tree walk reads: the working-tree buffer's rows and the diff rows
 * of the two review surfaces all carry a file, a hunk or a line. A section row
 * carries its node separately, because its `section` field is an id, not the node.
 */
export interface TreeRow {
	kind: string;
	file?: FileNode;
	hunk?: Hunk;
	node?: TreeNode;
	/** On a comment row: the target it annotates, and which of that target's comments it is. */
	target?: CommentTarget;
	index?: number;
}

/**
 * One arrow-key step. `index` is where the cursor lands in the row list *after*
 * the step's own change — opening a node puts the cursor on the child that
 * opening it revealed.
 */
export interface TreeStep {
	index: number;
	/** Open this node before moving: a file, or a section in the working tree. */
	open?: TreeNode;
	/** Expand this hunk to a row per line (never collapses). */
	expandHunk?: Hunk;
}

/**
 * ← walks out of the tree, → walks into it.
 *
 *   ←  line → its hunk → its file → its section, and no further
 *   →  a section opens onto its first file, a file opens onto its first hunk,
 *      a hunk expands onto its first line
 *
 * Navigation only. ← never closes and → never collapses — whether a hunk, a file
 * or a section is open belongs to Tab and Enter — while → does open what it walks
 * into, because a closed level has no rows to step onto.
 */
export function treeWalk(rows: readonly TreeRow[], index: number, dir: "left" | "right"): TreeStep {
	const row = rows[index];
	if (!row) return { index };

	if (dir === "left") {
		if (row.kind === "comment" && row.file) {
			// Out to what the comment annotates: its hunk's row, or the file's row when
			// it is about the file. ← always leaves a comment for its target.
			const at = row.hunk
				? rows.findIndex((r) => r.kind === "hunk" && r.hunk === row.hunk)
				: rows.findIndex((r) => r.kind === "file" && r.file === row.file);
			return { index: at >= 0 ? at : index };
		}
		if (row.kind === "line" && row.hunk) {
			const at = rows.findIndex((r) => r.kind === "hunk" && r.hunk === row.hunk);
			return { index: at >= 0 ? at : index };
		}
		if (row.kind === "hunk" && row.file) {
			const at = rows.findIndex((r) => r.kind === "file" && r.file === row.file);
			return { index: at >= 0 ? at : index };
		}
		if (row.kind === "file") {
			// Out to the section that holds it. A section's files are the rows that
			// follow it, so the section is the nearest one above — no field needed
			// for that, and the review surfaces (which have no sections) stay put.
			for (let i = index - 1; i >= 0; i--) {
				if (rows[i].kind === "section") return { index: i };
			}
		}
		// A section is the top of this tree, and a submodule is not in it.
		return { index };
	}

	// A node's children are the rows that follow it, so a node that is open steps
	// into `index + 1`; one with nothing under it stays where it is.
	if (row.kind === "section" && row.node) {
		const step = (row.node.files?.length ?? 0) > 0 ? { index: index + 1 } : { index };
		return row.node.expanded ? step : { ...step, open: row.node };
	}
	if (row.kind === "file" && row.file) {
		const step = row.file.hunks.length > 0 ? { index: index + 1 } : { index };
		return row.file.expanded ? step : { ...step, open: row.file };
	}
	if (row.kind === "hunk" && row.hunk) {
		const step = row.hunk.lines.length > 0 ? { index: index + 1 } : { index };
		return row.hunk.expanded ? step : { ...step, expandHunk: row.hunk };
	}
	return { index };
}

/**
 * Where the cursor goes after one comment is dropped: the comment that takes its
 * place at the same index, so deleting several in a row does not walk the cursor
 * away, and failing that the row those comments hang under — their hunk's, or the
 * file's when they are about the file. -1 when the row list no longer has either.
 */
export function rowAfterCommentRemoval(rows: readonly TreeRow[], target: CommentTarget, index: number): number {
	const next = rows.findIndex((r) => r.kind === "comment" && r.target?.key === target.key && r.index === index);
	if (next >= 0) return next;
	return rows.findIndex((r) => {
		if (r.kind === "comment" || !r.file || r.file.path !== target.path) return false;
		if (!target.header) return r.kind === "file";
		return r.kind === "hunk" && r.hunk?.header === target.header;
	});
}

function fileKey(f: FileNode): string {
	return `file:${f.path}`;
}

function shortHunk(h: Hunk): string {
	const m = h.header.match(/@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@/);
	if (m) return `${h.oldStart}-${h.oldStart + Math.max(h.oldCount - 1, 0)} → ${h.newStart}-${h.newStart + Math.max(h.newCount - 1, 0)}`;
	if (h.combined) return `conflict @ line ${h.newStart}`;
	return h.header;
}

/**
 * True for comments that are instructions for the LLM to actually edit code
 * (the CH:/CHANGE: prefix). Shared by the summary and the rebase stop report.
 */
export function isEditInstruction(text: string): boolean {
	return /^(?:ch|change)\s*:/i.test(text.trim());
}

/** True for any non-empty review comment; decides whether leaving magit-log runs the rebase harness. */
function isCommitReviewComment(text: string): boolean {
	return text.trim().length > 0;
}

/**
 * New-file line number of the first changed (+/-) line in a hunk.
 * The hunk header's start line includes leading context, so `newStart`
 * alone points at the context lines that precede the actual change.
 */
function firstChangedLine(h: Hunk): number {
	let line = h.newStart;
	for (const l of h.lines) {
		if (l.startsWith("+") || l.startsWith("-")) return line;
		if (l.startsWith(" ")) line++; // context advances the new-file position
		// "\" (no-newline marker) does not advance
	}
	return h.newStart;
}

/**
 * Normalize a parsed key so Shift-modified letters match their uppercase
 * binding. Under the Kitty keyboard protocol parseKey reports shift+k as
 * "shift+k", while legacy terminals report the raw character "K".
 */
function normalizeBinding(key: string): string {
	const m = key.match(/^shift\+([a-z])$/);
	if (m) return m[1].toUpperCase();
	return key;
}

/* ------------------------------------------------------------------ */
/* Comments (shared by every buffer that annotates a diff)             */
/* ------------------------------------------------------------------ */

/**
 * One commentable location in a diff: a file or a hunk. `key` is the comment
 * key (each buffer owns its key space), `path`/`header` are what the summary
 * shows, and `indent` is the column, in two-space steps, the rendered comment
 * rows sit at (2 under a file row, 3 under a hunk row).
 */
export interface CommentTarget {
	key: string;
	path: string;
	header?: string;
	indent: number;
}

/**
 * The one comment machinery behind every pi-magit buffer that lets the user
 * annotate a diff — the working-tree buffer, the commit-review buffer and the
 * public reviewHunks overlay. Diff-agnostic: each caller owns its key space and
 * passes in its own targets, while this class owns the storage, the `✎ n` mark a
 * commented row carries, the `▸ text` line each comment draws as a row of its own
 * — so comments are navigated, edited and dropped one at a time like anything
 * else in the buffer — the CH:/CHANGE: classifier and the two-section summary, so
 * all three annotate and report identically. The comment-driven rebase shares
 * `store`, grouping comments by commit through the keys.
 */
/**
 * One comment: what it says, and the file lines it was written about when it
 * came from a line selection.
 */
export interface Comment {
	text: string;
	/** The formatter's line reference, e.g. "lines 14-16". */
	ref?: string;
}

/** One comment as prose — the summary and the rebase report read the same text. */
export function commentLine(c: Comment): string {
	return c.ref ? `${c.ref}: ${c.text}` : c.text;
}

/**
 * The lines of one hunk a comment will name, and only ever one hunk's: a selection is
 * about the change in front of you, so starting one in another hunk starts over rather
 * than reaching across.
 *
 * The lines are lit from the moment a selection starts — moving the cursor extends the
 * range out from the anchor, the way a terminal's selection grows under the cursor:
 *
 *   off → start: the anchor's line, and every line between it and the cursor as it moves
 *   start → settle: the range stands, and moving no longer reshapes it
 *   settle → off: dropped
 */
export type SelectionMode = "off" | "selecting" | "selected";

export class LineSelection {
	private markedHunk: Hunk | null = null;
	private anchor = -1;
	private markedLines = new Set<number>();
	/** Settled: the range stands, so moving the cursor no longer reshapes it. */
	private settled = false;

	/** How far space has got: being made, settled, or nothing. */
	get mode(): SelectionMode {
		if (!this.markedHunk) return "off";
		return this.settled ? "selected" : "selecting";
	}

	/** The hunk the selection lives in, or null when there is none. */
	get hunk(): Hunk | null { return this.markedHunk; }

	/** The selected line indices, ascending. */
	get lines(): number[] { return [...this.markedLines].sort((a, b) => a - b); }

	has(hunk: Hunk, lineIndex: number): boolean {
		return this.markedHunk === hunk && this.markedLines.has(lineIndex);
	}

	/** Space: start a selection on this line, settle it, or drop it. */
	cycle(hunk: Hunk, lineIndex: number): SelectionMode {
		if (this.markedHunk !== hunk) {
			this.markedHunk = hunk;
			this.anchor = lineIndex;
			this.settled = false;
			this.extend(hunk, lineIndex);
			return this.mode;
		}
		if (this.settled) this.clear();
		else this.settled = true;
		return this.mode;
	}

	/**
	 * The cursor's line is the selection's other end while it is being made: every line
	 * between the anchor and here, either direction. Settling the range stops this, and
	 * so does a cursor somewhere else entirely.
	 */
	extend(hunk: Hunk, lineIndex: number): void {
		if (this.markedHunk !== hunk || this.settled) return;
		this.markedLines.clear();
		const from = Math.min(this.anchor, lineIndex);
		const to = Math.max(this.anchor, lineIndex);
		for (let i = from; i <= to; i++) this.markedLines.add(i);
	}

	clear(): void {
		this.markedHunk = null;
		this.settled = false;
		this.markedLines.clear();
	}
}

/**
 * The file lines a set of hunk-line indices refers to, named the way a review
 * comment is: "lines 14-16" for lines the new file has, "old lines 12-13" for
 * lines only the old file has, and both when the selection spans a change. A hunk
 * header anchors the rest, so the reference only has to name the lines within it.
 *
 * A combined (conflict) hunk carries two columns and no unambiguous numbering, so
 * there the selection is named by the hunk's own lines instead.
 */
export function lineRef(hunk: Hunk, indices: readonly number[]): string | undefined {
	if (indices.length === 0) return undefined;
	if (hunk.combined) {
		const from = Math.min(...indices) + 1;
		const to = Math.max(...indices) + 1;
		return from === to ? `hunk line ${from}` : `hunk lines ${from}-${to}`;
	}
	const marked = new Set(indices);
	const newNos: number[] = [];
	const oldNos: number[] = [];
	let newNo = hunk.newStart;
	let oldNo = hunk.oldStart;
	for (let i = 0; i < hunk.lines.length; i++) {
		const line = hunk.lines[i] ?? "";
		// "\ No newline at end of file" belongs to the line above it and is not one.
		if (line.startsWith("\\")) continue;
		const removed = line.startsWith("-");
		const added = line.startsWith("+");
		if (marked.has(i)) {
			if (!removed) newNos.push(newNo);
			if (!added) oldNos.push(oldNo);
		}
		if (!removed) newNo++;
		if (!added) oldNo++;
	}
	const span = (nos: number[]): string | undefined => {
		if (nos.length === 0) return undefined;
		const from = Math.min(...nos);
		const to = Math.max(...nos);
		return from === to ? `line ${from}` : `lines ${from}-${to}`;
	};
	const fresh = span(newNos);
	const old = span(oldNos);
	if (fresh && old) {
		// Context-only selections number the same on both sides.
		if (newNos.join() === oldNos.join()) return fresh;
		return `${fresh} (old ${old.replace(/^lines? /, "")})`;
	}
	if (fresh) return fresh;
	return old ? `old ${old}` : undefined;
}

export function selectionMessage(selection: LineSelection): string {
	if (selection.mode === "off") return "Selection cleared.";
	const n = selection.lines.length;
	const hunk = selection.hunk;
	const ref = hunk ? lineRef(hunk, selection.lines) : undefined;
	const lines = `${n} line${n === 1 ? "" : "s"}`;
	if (selection.mode === "selecting") return `Selecting ${ref ?? lines}: ↑/↓ extend, space selects.`;
	return ref ? `${lines} selected: ${ref}` : `${lines} selected.`;
}

/**
 * The background that marks a diff line: the cursor's own shade on the row it is on,
 * a lighter one on every line the selection covers, and the cursor's wins where the
 * two meet.
 *
 * The shade covers the line's print characters and nothing else, so a line shows
 * exactly what it says: the indent stays outside it, trailing whitespace and the
 * padding to the width do not light up, a blank line has nothing to light, and the
 * colour codes around the text — which are control codes, not print characters — stay
 * outside the shade and go on colouring it.
 */
export function lineText(text: string, marks: { cursor: boolean; marked: boolean }, theme: any): string {
	if (!marks.cursor && !marks.marked) return text;
	const span = printSpan(text);
	if (!span) return text;
	const body = theme.bg(marks.cursor ? "selectedBg" : "searchMatchBg", text.slice(span[0], span[1]));
	return text.slice(0, span[0]) + body + text.slice(span[1]);
}

const ESCAPE = /\x1b\[[0-9;]*[A-Za-z]/y;

/**
 * The stretch of a styled line from its first to its last print character, as a
 * [start, end) slice — undefined when the line prints nothing at all. Escape
 * sequences are skipped, so the slice lands on a character and not inside a colour,
 * and leading and trailing whitespace falls outside it.
 */
export function printSpan(text: string): [number, number] | undefined {
	let first = -1;
	let last = -1;
	for (let i = 0; i < text.length; ) {
		const ch = text[i] ?? "";
		if (ch === "\x1b") {
			ESCAPE.lastIndex = i;
			const m = ESCAPE.exec(text);
			i = m ? m.index + m[0].length : i + 1;
			continue;
		}
		if (!/\s/.test(ch)) {
			if (first < 0) first = i;
			last = i + 1;
		}
		i++;
	}
	return first < 0 ? undefined : [first, last];
}

/**
 * Key hints, packed onto lines: as many whole items per line as fit, on as many
 * lines as they take. A narrow terminal therefore shows fewer hints per line rather
 * than dropping the ones that ran past its edge, and each caller counts the lines it
 * gets back — a footer's height is part of that surface's layout.
 *
 * Items may carry colour codes: `visibleWidth` measures what is printed.
 */
export function packHints(items: readonly string[], width: number): string[] {
	const lines: string[] = [];
	let line = "";
	for (const item of items) {
		const next = line ? `${line} · ${item}` : item;
		if (line && visibleWidth(next) > width) {
			lines.push(line);
			line = item;
		} else line = next;
	}
	if (line) lines.push(line);
	return lines;
}

/** The same, for a hint written as one `a · b · c` string. */
export function hintLines(text: string, width: number): string[] {
	return packHints(text.split(" · "), width);
}

/**
 * Hint groups as one wrapping flow. Inside a group the items are separated by `·`,
 * between groups by `··`, so where one group ends stays visible in a flow that has
 * no label taking a column on every line.
 *
 * The flow breaks at group boundaries: a line takes as many whole groups as fit, and
 * a group that does not fit starts the next line instead of being split. Only a group
 * longer than the line itself is ever broken inside, and then only between its items.
 */
export function flowHints(groups: readonly (readonly string[])[], width: number): string[] {
	const out: string[] = [];
	let line = "";
	for (const items of groups) {
		const text = items.join(" · ");
		if (line && visibleWidth(`${line} ·· ${text}`) > width) {
			out.push(line);
			line = "";
		}
		if (!line && visibleWidth(text) > width) {
			const pieces = packHints(items, width);
			out.push(...pieces.slice(0, -1));
			line = pieces[pieces.length - 1] ?? "";
		} else line = line ? `${line} ·· ${text}` : text;
	}
	if (line) out.push(line);
	return out;
}

/**
 * The rows a hunk's lines occupy. ↑/↓ are held inside them while a selection
 * exists, so the selection cannot be left by walking out of the hunk.
 */
export function lineRowRange(rows: readonly TreeRow[], hunk: Hunk): { first: number; last: number } | undefined {
	let first = -1;
	let last = -1;
	for (let i = 0; i < rows.length; i++) {
		if (rows[i].kind !== "line" || rows[i].hunk !== hunk) continue;
		if (first === -1) first = i;
		last = i;
	}
	return first === -1 ? undefined : { first, last };
}

/** The hunk a row belongs to — its header, one of its lines, or one of its comment rows. */
function rowHunk(row: Row | DiffRow): Hunk | null {
	if (row.kind === "hunk" || row.kind === "line") return row.hunk;
	return row.kind === "comment" ? (row.hunk ?? null) : null;
}

export class HunkComments {
	private comments = new Map<string, Comment[]>();
	private theme: any;

	// A plain field assignment, not a TS parameter property: pi loads extensions
	// with node's type stripping, which erases types but cannot emit the extra
	// assignment a parameter property needs.
	constructor(theme: any) {
		this.theme = theme;
	}

	/** Commented targets; 0 means nothing was written. */
	get size(): number { return this.comments.size; }

	/** Every comment written, across all targets. */
	get total(): number {
		let n = 0;
		for (const arr of this.comments.values()) n += arr.length;
		return n;
	}

	/** The raw key → comments store, shared with the rebase machinery. */
	get store(): Map<string, Comment[]> { return this.comments; }

	/** The `✎ n` mark for a commented row, or "" when it has no comments. */
	mark(target: CommentTarget): string {
		const c = this.comments.get(target.key);
		return c && c.length ? "  " + this.theme.fg("warning", `✎ ${c.length}`) : "";
	}

	/**
	 * One comment as the `▸ text` line its own row draws, indented under the target
	 * it annotates. The cursor turns the row's glyph into the buffer's marker rather
	 * than adding one, so selecting a comment does not shift its text sideways.
	 */
	line(target: CommentTarget, index: number, width: number, selected = false): string {
		const c = this.at(target, index);
		if (!c) return "";
		const lead = c.ref ? this.theme.fg("dim", `${c.ref}: `) : "";
		return truncateToWidth("  ".repeat(target.indent) + this.theme.fg("warning", `${selected ? "▶" : "▸"} ` + lead + c.text), width);
	}

	/** How many comments a target carries. */
	count(target: CommentTarget): number {
		return this.comments.get(target.key)?.length ?? 0;
	}

	/** One comment, or undefined when the target has no such comment. */
	at(target: CommentTarget, index: number): Comment | undefined {
		return this.comments.get(target.key)?.[index];
	}

	/**
	 * Rewrite one comment's text. The lines it was written about are not the text and
	 * are left alone — editing the words does not re-point the comment.
	 */
	edit(target: CommentTarget, index: number, text: string): boolean {
		const arr = this.comments.get(target.key);
		const c = arr?.[index];
		if (!arr || !c) return false;
		arr[index] = c.ref ? { text, ref: c.ref } : { text };
		return true;
	}

	/** Drop one comment, leaving the target's others; true when it was there to drop. */
	removeAt(target: CommentTarget, index: number): boolean {
		const arr = this.comments.get(target.key);
		if (!arr || index < 0 || index >= arr.length) return false;
		arr.splice(index, 1);
		if (arr.length === 0) this.comments.delete(target.key);
		return true;
	}

	/**
	 * Record one comment (the caller has already trimmed and rejected empties).
	 * `ref` names the lines it was written about, when it came from a selection.
	 */
	add(target: CommentTarget, text: string, ref?: string): void {
		const arr = this.comments.get(target.key) ?? [];
		arr.push(ref ? { text, ref } : { text });
		this.comments.set(target.key, arr);
	}

	/** Drop every comment on a target; true when there was something to drop. */
	remove(target: CommentTarget): boolean {
		return this.comments.delete(target.key);
	}

	clear(): void { this.comments.clear(); }

	/** A target's comments, split into actionable edit instructions and review notes. */
	split(target: CommentTarget): { action: Comment[]; review: Comment[] } {
		const texts = this.comments.get(target.key) ?? [];
		return {
			action: texts.filter((c) => isEditInstruction(c.text)),
			review: texts.filter((c) => !isEditInstruction(c.text)),
		};
	}

	/**
	 * The heading of the review section, named for the diff it reviews: "the
	 * current git changes" in the working-tree buffer, "commits" in the
	 * commit-review buffer, and whatever a patch-only caller reviews. One
	 * formatter, so the wording cannot drift between the callers.
	 */
	static reviewHeading(subject: string): string {
		return `Review comments on ${subject}:`;
	}

	/**
	 * Append one target's comments to a summary bucket. `base` is the indent in
	 * two-space steps: "File:" sits at `base`, a hunk header one step deeper and
	 * a hunk's text two. `fileTextStep` is where a file-level text goes — there is
	 * no header to sit under, and the two summaries have always disagreed here:
	 * the working-tree one keeps the hunk-text step (2), the commit-review one
	 * drops the text into the header's place (1). `blank` prepends the blank
	 * separator line the working-tree summary uses.
	 */
	appendSummary(bucket: string[], base: number, blank: boolean, target: CommentTarget, comments: Comment[], fileTextStep = 2): void {
		const pad = (n: number) => "  ".repeat(base + n);
		for (const c of comments) {
			if (blank) bucket.push("");
			bucket.push(`${pad(0)}File: ${target.path}`);
			if (target.header) {
				bucket.push(`${pad(1)}${target.header}`);
				bucket.push(`${pad(2)}- ${commentLine(c)}`);
			} else {
				bucket.push(`${pad(fileTextStep)}- ${commentLine(c)}`);
			}
		}
	}

	/**
	 * The two-section summary handed to the LLM, over `targets` in target order:
	 * "Actionable changes (make these edits):" (CH:/CHANGE: comments) then
	 * "Review comments on <subject>:". `subject` defaults to the working-tree
	 * wording; a caller reviewing a proposed (not yet applied) change passes its
	 * own, so the heading never names the wrong diff. Null when nothing was
	 * commented, so an untouched buffer sends nothing.
	 */
	buildSummary(targets: CommentTarget[], subject = "the current git changes"): string | null {
		if (this.comments.size === 0) return null;
		const actionItems: string[] = [];
		const reviewItems: string[] = [];
		for (const target of targets) {
			const { action, review } = this.split(target);
			this.appendSummary(actionItems, 0, true, target, action);
			this.appendSummary(reviewItems, 0, true, target, review);
		}
		const parts: string[] = [];
		if (actionItems.length) parts.push("Actionable changes (make these edits):", ...actionItems);
		if (reviewItems.length) {
			if (parts.length) parts.push("");
			parts.push(HunkComments.reviewHeading(subject), ...reviewItems);
		}
		return parts.join("\n");
	}
}

/** A file row's comment target: indent 2, like every buffer's file rows. */
function fileTarget(f: FileNode): CommentTarget {
	return { key: fileKey(f), path: f.path, indent: 2 };
}

/** A hunk row's comment target: indent 3, carrying the header the summary shows. */
function hunkTarget(f: FileNode, h: Hunk): CommentTarget {
	return { key: h.id, path: f.path, header: h.header, indent: 3 };
}

/**
 * Every comment target in a diff, in buffer order: each file, then its hunks.
 * The keys are the diff-agnostic ones (`fileKey`/`h.id`) — the working-tree
 * buffer and the public reviewHunks overlay share them; the commit-review
 * buffer uses its own sha-scoped keys.
 */
export function diffTargets(files: FileNode[]): CommentTarget[] {
	const targets: CommentTarget[] = [];
	for (const f of files) {
		targets.push(fileTarget(f));
		for (const h of f.hunks) targets.push(hunkTarget(f, h));
	}
	return targets;
}

/**
 * Open every hunk. parseDiff leaves them folded with a one-line preview, which
 * is right for magit's buffers: you are scanning a working tree to decide what to
 * stage or commit, and a folded diff keeps that scannable. A review has the
 * opposite job — you are reading one change closely enough to comment on a hunk
 * — so the reviewHunks overlay opens them all. Magit's own default is untouched:
 * the difference is this call, in that one caller.
 */
export function openAllHunks(files: FileNode[]): FileNode[] {
	for (const f of files) for (const h of f.hunks) h.expanded = true;
	return files;
}

/**
 * Single-line text prompt rendered as an overlay, built on pi's `Input`
 * component so it gets full line editing (arrows, home/end, delete, undo, …).
 */
class PromptOverlay {
	private container: Container;
	private input: Input;
	private _focused = false;

	constructor(title: string, prefill: string, theme: any, done: (v: string | null) => void) {
		this.input = new Input();
		this.input.setValue(prefill);
		this.input.onSubmit = (v) => done(v);
		this.input.onEscape = () => done(null);
		this.container = new Container();
		this.container.addChild(new Text(theme.fg("accent", title), 1, 0));
		this.container.addChild(this.input);
	}

	// Focusable: propagate focus so Input renders its cursor.
	get focused(): boolean { return this._focused; }
	set focused(v: boolean) { this._focused = v; this.input.focused = v; }

	handleInput(data: string): void { this.input.handleInput(data); }
	render(width: number): readonly string[] { return this.container.render(width); }
	invalidate(): void { this.container.invalidate(); }
}

/** Open a single-line text prompt as an overlay (does not disturb the buffer). */
async function promptText(ctx: any, title: string, prefill = ""): Promise<string | null> {
	return ctx.ui.custom((_tui: any, theme: any, _kb: any, done: any) => {
		return new PromptOverlay(title, prefill, theme, done);
	}, { overlay: true, overlayOptions: { anchor: "bottom-center", width: "100%" } });
}

/**
 * `c` on a comment row: prompt with the comment's own words and write them back,
 * leaving the lines it was written about alone — editing the text does not re-point
 * the comment. True when something was changed, so the caller only re-renders then.
 */
async function editCommentPrompt(ctx: any, comments: HunkComments, target: CommentTarget, index: number, label: string): Promise<boolean> {
	const c = comments.at(target, index);
	if (!c) return false;
	const title = c.ref ? `Edit comment on ${c.ref} (${label}):` : `Edit comment on ${label}:`;
	const text = await promptText(ctx, title, c.text);
	if (text === null) return false;
	const t = text.trim();
	if (!t) return false;
	comments.edit(target, index, t);
	return true;
}

function repoBanner(theme: any, cwd: string, branch: string | null | undefined, width: number): string {
	const name = basename(cwd);
	const dir = cwd.slice(0, cwd.length - name.length); // includes trailing separator
	const path = theme.fg("dim", dir) + theme.bold(theme.fg("accent", name));
	const br = branch ? "  " + theme.fg("warning", " " + branch) : "";
	return truncateToWidth(path + br, width);
}

class MagitComponent {
	private pi: ExtensionAPI;
	private cwd: string;
	private theme: any;
	private tui: any;
	private done: (result: QuitResult) => void;
	private ctx: any;

	private state: GitState;
	private parentRepo: string | null;
	private comments: HunkComments;
	private selection = new LineSelection();
	private selectedIndex = 0;
	private scrollTop = 0;
	private message = "";
	private minibuffer: Minibuffer | undefined;
	private closed = false;

	// Rendering cache: body lines are expensive to rebuild, so we rebuild only
	// on structural changes (refresh/toggle/comments/width) and patch just the
	// two selection-marker lines when the cursor moves.
	private bodyVersion = 0;
	private cachedRows: Row[] | null = null;
	private cachedRowsVersion = -1;
	private bodyCache: { width: number; version: number; lines: string[]; rowLine: number[] } | null = null;
	private cachedSelectedIndex = -1;

	constructor(opts: {
		pi: ExtensionAPI;
		cwd: string;
		theme: any;
		tui: any;
		done: (result: QuitResult) => void;
		ctx: any;
		initial: GitState;
		parentRepo: string | null;
	}) {
		this.pi = opts.pi;
		this.cwd = opts.cwd;
		this.theme = opts.theme;
		this.tui = opts.tui;
		this.done = opts.done;
		this.ctx = opts.ctx;
		this.state = opts.initial;
		this.parentRepo = opts.parentRepo;
		this.comments = new HunkComments(opts.theme);
	}

	/* ---------------- model / flattening ---------------- */

	private buildRows(): Row[] {
		const rows: Row[] = [];
		if (this.parentRepo) rows.push({ kind: "parent" });
		for (const section of this.state.sections) {
			rows.push({ kind: "section", section });
			if (!section.expanded) continue;
			if (section.id === "submodules") {
				for (const sub of section.submodules ?? []) rows.push({ kind: "submodule", sub });
				continue;
			}
			for (const file of section.files) {
				rows.push({ kind: "file", file, section: section.id });
				// A comment is a row directly under what it annotates, so ↑/↓ walks them
				// and the cursor can point at one.
				const ft = fileTarget(file);
				for (let i = 0; i < this.comments.count(ft); i++) {
					rows.push({ kind: "comment", file, target: ft, index: i, section: section.id });
				}
				if (!file.expanded || file.fileLevelOnly) continue;
				for (const hunk of file.hunks) {
					rows.push({ kind: "hunk", file, hunk, section: section.id });
					const ht = hunkTarget(file, hunk);
					for (let i = 0; i < this.comments.count(ht); i++) {
						rows.push({ kind: "comment", file, hunk, target: ht, index: i, section: section.id });
					}
					if (!hunk.expanded) continue;
					for (let li = 0; li < hunk.lines.length; li++) {
						rows.push({ kind: "line", file, hunk, section: section.id, lineIndex: li });
					}
				}
			}
		}
		return rows;
	}

	private get rows(): Row[] {
		if (!this.cachedRows || this.cachedRowsVersion !== this.bodyVersion) {
			this.cachedRows = this.buildRows();
			this.cachedRowsVersion = this.bodyVersion;
		}
		return this.cachedRows;
	}

	private invalidateBody() {
		this.bodyVersion++;
		this.cachedRows = null;
		this.bodyCache = null;
	}

	private selectedRow(): Row | undefined {
		return this.rows[this.selectedIndex];
	}

	/** The hunk whose header row the cursor is on: all of it is shown as selected. */
	private selectedHunk(): Hunk | null {
		const row = this.selectedRow();
		return row?.kind === "hunk" ? row.hunk : null;
	}

	private isNavRow(row: Row): row is { kind: "submodule"; sub: SubmoduleInfo } | { kind: "parent" } {
		return row.kind === "submodule" || row.kind === "parent";
	}

	/* ---------------- rendering ---------------- */

	render(width: number): string[] {
		const head = this.buildHead(width);
		const body = this.getBody(width);

		// Constant height: always reserve the message row (blank when no message)
		// so showing/hiding a message never changes the rendered line count —
		// the TUI diff renderer corrupts output when the buffer grows/shrinks.
		// The hint wraps, so its height is counted rather than assumed: a narrow
		// terminal carries the same keys over more lines, not fewer keys.
		const hints = this.minibuffer ? [] : this.helpText(width);
		const footLines = 1 + Math.max(1, hints.length);
		const total = Math.max(12, (this.tui.terminal?.rows ?? 40) - 4);
		const viewport = Math.max(8, total - head.length - footLines);

		// keep selection visible
		const sel = this.selectedIndex;
		const selectedLine = sel >= 0 && sel < body.rowLine.length ? body.rowLine[sel] : 0;
		let top = this.scrollTop;
		if (selectedLine < top) top = selectedLine;
		else if (selectedLine >= top + viewport) top = selectedLine - viewport + 1;
		if (top < 0) top = 0;
		const maxTop = Math.max(0, body.lines.length - viewport);
		if (top > maxTop) top = maxTop;
		this.scrollTop = top;

		const bodyWindow = body.lines.slice(top, top + viewport);
		while (bodyWindow.length < viewport) bodyWindow.push("");

		const foot: string[] = [];
		foot.push(
			this.message ? truncateToWidth(this.theme.fg("warning", this.message), width) : "",
		);
		if (this.minibuffer) {
			foot.push(truncateToWidth(this.theme.fg("accent", this.minibuffer.prompt), width));
		} else {
			foot.push(...hints.map((l) => truncateToWidth(l, width)));
		}

		return [...head, ...bodyWindow, ...foot];
	}

	private buildHead(width: number): string[] {
		const counts = this.counts();
		return [
			repoBanner(this.theme, this.cwd, this.state.branch, width),
			truncateToWidth(
				gitGreen(`staged ${counts.staged}`) + " · " +
					gitRed(`unstaged ${counts.unstaged}`) + " · " +
					(counts.unmerged > 0 ? gitYellow(`unmerged ${counts.unmerged}`) + " · " : "") +
					gitRed(`untracked ${counts.untracked}`),
				width,
			),
			"",
		];
	}

	private buildBody(width: number): { lines: string[]; rowLine: number[] } {
		const lines: string[] = [];
		const rowLine: number[] = [];
		const rows = this.rows;

		if (rows.length === 0) {
			lines.push(this.theme.fg("success", "Nothing to review — working tree is clean."));
			return { lines, rowLine };
		}

		// Navigating to a hunk — its header row, not one of its lines — selects the
		// whole of it, in the same style as a selected line.
		const current = this.selectedHunk();
		for (let i = 0; i < rows.length; i++) {
			const row = rows[i];
			// Blank spacer line separating the submodules listing from the changes above.
			if (i > 0 && row.kind === "section" && row.section.id === "submodules") {
				lines.push("");
			}
			const inHunk = current !== null && rowHunk(row) === current;
			rowLine[i] = lines.length;
			lines.push(this.renderRowHeader(row, i === this.selectedIndex, width, inHunk));

			if (row.kind === "hunk") {
				const h = row.hunk;
				if (!h.expanded && h.showPreview) {
					const max = MAX_HUNK_LINES;
					for (let li = 0; li < h.lines.length && li < max; li++) {
						lines.push(truncateToWidth(this.diffLine(h.lines[li], 3, h.combined, inHunk), width));
					}
					if (h.lines.length > max) {
						lines.push(truncateToWidth("  ".repeat(3) + lineText(this.theme.fg("dim", `… ${h.lines.length - max} more lines (Enter to unfold)`), { cursor: inHunk, marked: false }, this.theme), width));
					}
				}
			}
		}
		return { lines, rowLine };
	}

	private renderRowHeader(row: Row, selected: boolean, width: number, inHunk = false): string {
		const pad = (n: number) => "  ".repeat(n);
		if (row.kind === "section") {
			const n = row.section.id === "submodules" ? (row.section.submodules?.length ?? 0) : row.section.files.length;
			const text = row.section.title + " (" + n + ")";
			return truncateToWidth(
				pad(0) + (selected ? "▶ " : "  ") +
					(selected ? this.theme.fg("accent", this.theme.bold(text)) : this.theme.bold(text)),
				width,
			);
		} else if (row.kind === "parent") {
			const text = "^ Parent repository (" + basename(this.parentRepo ?? "") + ")";
			return truncateToWidth(
				pad(0) + (selected ? "▶ " : "  ") +
					(selected ? this.theme.fg("accent", this.theme.bold(text)) : this.theme.bold(text)),
				width,
			);
		} else if (row.kind === "submodule") {
			const sub = row.sub;
			const statusText = sub.status === "merge conflict"
				? this.theme.fg("warning", "(" + sub.status + ")")
				: this.theme.fg("dim", "(" + sub.status + ")");
			const text = sub.path + "  " + statusText;
			return truncateToWidth(
				pad(1) + (selected ? "▶ " : "  ") + (selected ? this.theme.fg("accent", text) : text),
				width,
			);
		} else if (row.kind === "file") {
			const f = row.file;
			const extra = f.fileLevelOnly ? this.theme.fg("dim", ` (${f.fileLevelOnly})`) : "";
			const cmark = this.comments.mark(fileTarget(f));
			const pathColored = f.section === "staged" ? gitGreen(f.path)
				: f.section === "unmerged" ? gitYellow(f.path)
				: gitRed(f.path);
			const text = `${this.fileStatus(f)} ${pathColored}${extra}${cmark}`;
			return truncateToWidth(
				pad(1) + (selected ? "▶ " : "  ") + (selected ? this.theme.fg("accent", text) : text),
				width,
			);
		} else if (row.kind === "hunk") {
			const h = row.hunk;
			const cmark = this.comments.mark(hunkTarget(row.file, h));
			const hdr = h.header;
			// The whole hunk is shown as selected, so the cursor's row and the rest of
			// the hunk share the look.
			const text = selected || inHunk ? this.theme.fg("accent", this.theme.bold(hdr)) : hdr;
			return truncateToWidth(
				pad(2) + (selected ? "▶ " : "  ") +
					lineText(text, { cursor: selected || inHunk, marked: false }, this.theme) +
					cmark,
				width,
			);
		} else if (row.kind === "comment") {
			// The comment itself is the row: `line` owns its indent, its glyph and its text.
			const line = this.comments.line(row.target, row.index, width, selected);
			return inHunk ? lineText(line, { cursor: true, marked: false }, this.theme) : line;
		} else {
			const l = row.hunk.lines[row.lineIndex] ?? "";
			const text = this.diffColor(l, row.hunk.combined);
			// Identical to a compact preview line: same indent, no marker slot, so
			// expanding a hunk does not shift its text sideways. The selection is a
			// background over the text alone — not the indent, not padded to width —
			// and the lighter shade marks the lines space has selected.
			return truncateToWidth(
				pad(3) + lineText(text, { cursor: selected || inHunk, marked: this.selection.has(row.hunk, row.lineIndex) }, this.theme),
				width,
			);
		}
	}

	private getBody(width: number): { lines: string[]; rowLine: number[] } {
		if (!this.bodyCache || this.bodyCache.width !== width || this.bodyCache.version !== this.bodyVersion || this.cachedSelectedIndex !== this.selectedIndex) {
			const built = this.buildBody(width);
			this.bodyCache = { width, version: this.bodyVersion, lines: built.lines, rowLine: built.rowLine };
			this.cachedSelectedIndex = this.selectedIndex;
			return this.bodyCache;
		}
		return this.bodyCache;
	}

	private diffColor(line: string, combined = false): string {
		if (combined) {
			const prefix = line.slice(0, 2);
			const rest = line.slice(2);
			if (prefix === "++") {
				if (rest.startsWith("<<<<<<<")) return this.theme.fg("warning", this.theme.bold(rest)) + this.theme.fg("dim", "  (ours)");
				if (rest.startsWith(">>>>>>>")) return this.theme.fg("warning", this.theme.bold(rest)) + this.theme.fg("dim", "  (theirs)");
				return this.theme.fg("warning", this.theme.bold(rest));
			}
			if (prefix === " +") return this.theme.fg("toolDiffAdded", rest);
			if (prefix === "+ ") return this.theme.fg("toolDiffRemoved", rest);
			if (prefix === "- ") return this.theme.fg("toolDiffRemoved", rest);
			if (prefix === " -" || prefix === "--") return this.theme.fg("dim", rest);
			return this.theme.fg("toolDiffContext", rest);
		}
		if (line.startsWith("+")) return this.theme.fg("toolDiffAdded", line);
		if (line.startsWith("-")) return this.theme.fg("toolDiffRemoved", line);
		if (line.startsWith("\\")) return this.theme.fg("dim", line);
		return this.theme.fg("toolDiffContext", line);
	}

	private diffLine(line: string, indent: number, combined = false, cursor = false): string {
		return "  ".repeat(indent) + lineText(this.diffColor(line, combined), { cursor, marked: false }, this.theme);
	}

	private fileStatus(f: FileNode): string {
		if (f.section === "unmerged") return gitYellow(`${f.conflictCode ?? "UU"} `);
		const code = f.fileLevelOnly === "new file" ? "A"
			: f.fileLevelOnly === "deleted" ? "D"
			: f.fileLevelOnly === "rename" ? "R"
			: "M";
		if (f.section === "untracked") return gitRed("??");
		if (f.section === "staged") return gitGreen(`${code} `);
		return gitRed(` ${code}`);
	}

	private helpText(width: number): string[] {
		const dim = (t: string) => this.theme.fg("dim", t);
		const hl = (t: string) => this.theme.fg("accent", this.theme.bold(t));
		// Grouped by what the keys are for, navigation first: navigation (Enter, Tab,
		// ←/→), the repository (s, u, o, t, K, C, e, r), the comments on it (space, c,
		// x, q, Q), then the buffer itself (Esc). The flow wraps as one line and `··`
		// says where one group ends, which a flat run of seventeen keys cannot. Every
		// key is listed whatever the cursor is on — the two that only apply to a
		// conflict cost a little room rather than being hidden, and a list that grew
		// and shrank with the selection would move the buffer's height as the cursor
		// moves.
		const groups: Array<Array<[string, string]>> = [
			[
				["Enter", "expand/navigate"],
				["Tab", "show/hide"],
				["←/→", "tree in / out"],
			],
			[
				["s", "stage"],
				["u", "unstage"],
				["o", "ours"],
				["t", "theirs"],
				["K", "discard"],
				["C", "commit"],
				["e", "edit"],
				["r", "refresh"],
			],
			[
				["space", "select lines"],
				["c", "comment / edit it"],
				["x", "remove comment(s)"],
				["q", "send"],
				["Q", "queue"],
			],
			[["Esc", "quit"]],
		];
		/** The key is highlighted where it appears inside its own label: "s" in stage. */
		const item = ([k, text]: [string, string]) => {
			const idx = text.toLowerCase().indexOf(k.toLowerCase());
			if (idx >= 0) {
				const hit = text.slice(idx, idx + k.length);
				const shown = /[A-Z]/.test(k) ? hit.toUpperCase() : hit;
				return dim(text.slice(0, idx)) + hl(shown) + dim(text.slice(idx + k.length));
			}
			return hl(k) + dim(" " + text);
		};
		return flowHints(groups.map((entries) => entries.map(item)), width);
	}

	private counts() {
		let staged = 0, unstaged = 0, unmerged = 0, untracked = 0;
		for (const s of this.state.sections) {
			if (s.id === "staged") staged = s.files.length;
			if (s.id === "unstaged") unstaged = s.files.length;
			if (s.id === "unmerged") unmerged = s.files.length;
			if (s.id === "untracked") untracked = s.files.length;
		}
		return { staged, unstaged, unmerged, untracked };
	}

	invalidate(): void {
		// Called by the TUI on theme changes; force a full body rebuild.
		this.invalidateBody();
	}

	/* ---------------- input ---------------- */

	handleInput(data: string): void {
		const key = parseKey(data);
		if (this.minibuffer) {
			this.handleMinibuffer(key ?? "");
			return;
		}

		const k = key === undefined ? undefined : normalizeBinding(key);
		if (k === "down" || k === "j") this.move(1);
		else if (k === "up" || k === "k") this.move(-1);
		else if (k === "enter") { void this.enter(); }
		else if (k === "tab") this.cycleContent();
		else if (k === "left" || k === "right") this.treeStep(k);
		else if (k === "space") this.cycleLineSelection();
		else if (k === "shift+tab") this.cycleSections();
		else if (k === "s") this.stage();
		else if (k === "u") this.unstage();
		else if (k === "o") this.resolveConflict(true);
		else if (k === "t") this.resolveConflict(false);
		else if (k === "K") this.discard();
		else if (k === "c") { void this.comment(); }
		else if (k === "x") this.removeComments();
		else if (k === "e") { void this.openInEditor(); }
		else if (k === "C") { void this.startCommit(); }
		else if (k === "r") this.refresh();
		else if (k === "g") this.moveTo(0);
		else if (k === "G") this.moveTo(this.rows.length - 1);
		else if (k === "q") { void this.quit("now"); }
		else if (k === "Q") { void this.quit("queue"); }
		else if (k === "escape") { this.quitDiscarding(); }
	}

	private handleMinibuffer(key: string): void {
		const mb = this.minibuffer;
		if (!mb) return;
		const k = normalizeBinding(key);
		if (k === "escape" || k === "ctrl+g") {
			this.minibuffer = undefined;
			this.setMessage("Cancelled.");
			this.rerender();
			return;
		}
		if (k === "y" || k === "Y" || k === "enter") {
			const onYes = mb.onYes;
			this.minibuffer = undefined;
			if (onYes) onYes();
		} else {
			this.minibuffer = undefined;
			this.setMessage("Cancelled.");
		}
		this.rerender();
	}

	/* ---------------- actions ---------------- */

	private move(d: number) {
		const n = this.rows.length;
		if (n === 0) return;
		const next = (this.selectedIndex + d + n) % n;
		// ↑/↓ are held inside the hunk while a selection exists: the selection is
		// about this change, and walking out of it would leave it behind.
		const range = this.selection.hunk ? lineRowRange(this.rows, this.selection.hunk) : undefined;
		this.selectedIndex = range ? Math.min(range.last, Math.max(range.first, next)) : next;
		this.syncSelection();
		this.rerender();
	}

	private moveTo(i: number) {
		const n = this.rows.length;
		if (n === 0) return;
		this.selectedIndex = Math.max(0, Math.min(n - 1, i));
		this.syncSelection();
		this.rerender();
	}

	// A diff row whose path is a registered submodule is always a gitlink
	// pointer change (inner working-tree dirtiness is invisible to git diff).
	private submoduleFor(path: string): SubmoduleInfo | undefined {
		for (const s of this.state.sections)
			for (const sub of s.submodules ?? [])
				if (sub.path === path) return sub;
		return undefined;
	}

	private cycleFold() {
		const row = this.selectedRow();
		if (!row) return;

		if (row.kind === "parent") { void this.jumpToParent(); return; }
		if (row.kind === "submodule") { void this.enterSubmodule(row.sub); return; }

		if (row.kind === "file" || row.kind === "hunk" || row.kind === "line") {
			const f = row.file;
			if (f.section === "staged" || f.section === "unstaged") {
				const sub = this.submoduleFor(f.path);
				if (sub) { void this.enterSubmodule(sub); return; }
			}
		}

		if (row.kind === "section") row.section.expanded = !row.section.expanded;
		else if (row.kind === "file") row.file.expanded = !row.file.expanded;
		else if (row.kind === "hunk") {
			// Enter: compact ↔ expanded. Expanding lands the cursor on the hunk's
			// first line row, which is what says the body is now navigable.
			const expanded = toggleHunkExpanded(row.hunk);
			this.afterToggle(row, expanded ? "firstLine" : "stay");
			return;
		} else if (row.kind === "line") {
			// A line row's hunk is expanded, so this folds back to compact.
			toggleHunkExpanded(row.hunk);
		}

		this.afterToggle(row);
	}

	private cycleContent() {
		const row = this.selectedRow();
		if (!row) return;

		if (row.kind === "section") row.section.expanded = !row.section.expanded;
		else if (row.kind === "file") row.file.expanded = !row.file.expanded;
		else if (row.kind === "hunk") {
			// Tab: open/close only. Reopening lands compact, never expanded.
			toggleHunkOpen(row.hunk);
		} else if (row.kind === "line") {
			// A line row's hunk is open, so this closes it.
			toggleHunkOpen(row.hunk);
		}

		this.afterToggle(row);
	}

	/** ←/→ : walk the tree (line → hunk → file → section, and back), opening what it enters. */
	private treeStep(dir: "left" | "right") {
		const step = treeWalk(this.treeRows(), this.selectedIndex, dir);
		if (step.open) step.open.expanded = true;
		if (step.expandHunk) toggleHunkExpanded(step.expandHunk);
		if (step.open || step.expandHunk) this.invalidateBody();
		this.selectedIndex = Math.min(step.index, Math.max(0, this.rows.length - 1));
		this.rerender();
	}

	/**
	 * The rows as the tree walk reads them: a section row carries its section as
	 * an id, so it is handed its node for the walk to open, close and count.
	 */
	private treeRows(): TreeRow[] {
		return this.rows.map((row) => (row.kind === "section" ? { kind: "section", node: row.section } : row));
	}

	private cycleSections() {
		const rows = this.rows;
		if (rows.length === 0) return;
		let changeStart = -1;
		let subStart = -1;
		for (let i = 0; i < rows.length; i++) {
			const r = rows[i];
			if (r.kind === "section") {
				if (r.section.id === "submodules") subStart = i;
				else if (changeStart === -1) changeStart = i;
			}
		}
		if (changeStart === -1 || subStart === -1) return;
		this.selectedIndex = this.selectedIndex >= subStart ? changeStart : subStart;
		this.rerender();
	}

	private afterToggle(row: Row, landing: "stay" | "firstLine" = "stay") {
		this.invalidateBody();
		const rows = this.rows;
		if (row.kind === "line") {
			// The row itself is gone; its hunk's header is the nearest landmark.
			this.selectedIndex = Math.max(0, rows.findIndex((r) => r.kind === "hunk" && r.hunk === row.hunk));
		} else if (row.kind === "hunk" && landing === "firstLine") {
			// Just expanded: the first line row is the expansion's own signal.
			const first = rows.findIndex((r) => r.kind === "line" && r.hunk === row.hunk);
			const header = rows.findIndex((r) => r.kind === "hunk" && r.hunk === row.hunk);
			this.selectedIndex = first >= 0 ? first : Math.max(0, header);
		} else {
			this.selectedIndex = Math.min(this.selectedIndex, Math.max(0, rows.length - 1));
		}
		this.syncSelection();
		this.rerender();
	}

	private resolveConflict(takeOurs: boolean) {
		const row = this.selectedRow();
		if (!row) return;
		if (row.kind !== "file" && row.kind !== "hunk" && row.kind !== "line") {
			this.setMessage("Select an unmerged file to resolve (o = ours, t = theirs).");
			return;
		}
		const file = row.file;
		if (file.section !== "unmerged") {
			this.setMessage("Resolve applies to unmerged files (o = ours, t = theirs).");
			return;
		}
		const regions = file.hunks.flatMap((h) => conflictRegions(h));
		if (regions.length === 0) {
			this.resolveWholeFile(file, takeOurs);
			return;
		}
		let region: ConflictRegion | undefined;
		if (row.kind === "line") {
			region = regions.find((r) => r.hunk === row.hunk && row.lineIndex >= r.startIdx && row.lineIndex <= r.endIdx);
		} else if (row.kind === "hunk") {
			const inHunk = regions.filter((r) => r.hunk === row.hunk);
			if (inHunk.length === 1) region = inHunk[0];
		} else if (regions.length === 1) {
			region = regions[0];
		}
		if (!region) {
			this.setMessage(regions.length > 1
				? "Multiple conflicts — expand and select a line inside one (o = ours, t = theirs)."
				: "Select a line inside the conflict (o = ours, t = theirs).");
			return;
		}
		this.resolveRegion(file, region, takeOurs, regions.length);
	}

	private resolveWholeFile(file: FileNode, takeOurs: boolean) {
		const side = takeOurs ? "ours" : "theirs";
		const present = takeOurs ? file.hasOurs : file.hasTheirs;
		this.run(async () => {
			if (present) {
				const co = await this.git(["checkout", `--${side}`, "--", file.path]);
				const res = co.code === 0 ? await this.git(["add", "--", file.path]) : co;
				this.afterOp(res, `Resolved ${file.path} to ${side}.`);
			} else {
				const res = await this.git(["rm", "--", file.path]);
				this.afterOp(res, `Resolved ${file.path} to ${side}.`);
			}
		});
	}

	private resolveRegion(file: FileNode, region: ConflictRegion, takeOurs: boolean, total: number) {
		const side = takeOurs ? "ours" : "theirs";
		const lines = region.hunk.lines;
		const from = takeOurs ? region.startIdx + 1 : region.midIdx + 1;
		const to = takeOurs ? region.midIdx - 1 : region.endIdx - 1;
		const replacement = from <= to ? lines.slice(from, to + 1).map((l) => l.slice(2)) : [];
		const startLine = region.hunk.newStart + region.startIdx; // 1-based, inclusive
		const endLine = region.hunk.newStart + region.endIdx; // 1-based, inclusive
		this.run(async () => {
			const path = join(this.cwd, file.path);
			const content = readFileSync(path, "utf8");
			const fileLines = content.split("\n");
			if (startLine < 1 || endLine > fileLines.length) {
				this.setMessage("Conflict markers moved — refresh and retry.");
				return;
			}
			const resolved = [
				...fileLines.slice(0, startLine - 1),
				...replacement,
				...fileLines.slice(endLine),
			].join("\n");
			writeFileSync(path, resolved, "utf8");
			if (total <= 1) {
				const res = await this.git(["add", "--", file.path]);
				this.afterOp(res, `Resolved ${file.path} to ${side}.`);
			} else {
				await this.refresh();
				this.setMessage(`Resolved one conflict in ${file.path} to ${side} (${total - 1} remaining).`);
			}
		});
	}

	private stage() {
		const row = this.selectedRow();
		if (!row) return;
		if (this.isNavRow(row)) { this.setMessage("Use Enter to navigate to/from the submodule."); return; }
		if (row.kind === "comment") { this.setMessage("This row is a comment: select a file or hunk."); return; }
		if (row.kind === "section") this.stageSection(row.section);
		else if (row.kind === "file") this.stageFile(row.file);
		else this.stageHunk(row.hunk);
	}

	private stageSection(s: SectionNode) {
		if (s.id === "submodules") { this.setMessage("Submodules are navigated with Enter, not staged."); return; }
		if (s.id === "staged") { this.setMessage("Already staged."); return; }
		if (s.id === "unmerged") {
			if (s.files.length === 0) { this.setMessage("Nothing to stage."); return; }
			this.run(async () => {
				let last;
				for (const f of s.files) last = await this.git(["add", "--", f.path]);
				this.afterOp(last, "Staged unmerged paths (marked resolved).");
			});
		} else if (s.id === "unstaged") {
			this.run(async () => {
				const res = await this.git(["add", "-u"]);
				this.afterOp(res, "Staged all tracked changes.");
			});
		} else {
			if (s.files.length === 0) { this.setMessage("Nothing to stage."); return; }
			this.run(async () => {
				let last;
				for (const f of s.files) last = await this.git(["add", "--", f.path]);
				this.afterOp(last, "Staged untracked files.");
			});
		}
	}

	private stageFile(f: FileNode) {
		if (f.section === "staged") { this.setMessage("Already staged."); return; }
		this.run(async () => {
			const res = await this.git(["add", "--", f.path]);
			this.afterOp(res, `Staged ${f.path}`);
		});
	}

	private stageHunk(h: Hunk) {
		if (h.combined) { this.setMessage("Unmerged hunks are resolved by editing the file, then staging the file (s)."); return; }
		this.run(async () => {
			const res = await this.gitApply(["--cached"], h.patch);
			this.afterOp(res, `Staged hunk ${shortHunk(h)}`);
		});
	}

	private unstage() {
		const row = this.selectedRow();
		if (!row) return;
		if (this.isNavRow(row)) { this.setMessage("Use Enter to navigate to/from the submodule."); return; }
		if (row.kind === "comment") { this.setMessage("This row is a comment: select a file or hunk."); return; }
		if (row.kind === "section") {
			if (row.section.id !== "staged") { this.setMessage("Nothing to unstage."); return; }
			this.run(async () => {
				const res = await this.git(["reset"]);
				this.afterOp(res, "Unstaged everything.");
			});
		} else if (row.kind === "file") {
			if (row.file.section === "unmerged") { this.setMessage("Unmerged paths are resolved by staging (s), not unstaging."); return; }
			if (row.file.section !== "staged") { this.setMessage("Not staged."); return; }
			const path = row.file.path;
			this.run(async () => {
				const res = await this.git(["restore", "--staged", "--", path]);
				this.afterOp(res, `Unstaged ${path}`);
			});
		} else {
			if (row.section !== "staged") { this.setMessage("Hunk is not staged."); return; }
			const h = row.hunk;
			this.run(async () => {
				const res = await this.gitApply(["--cached", "-R"], h.patch);
				this.afterOp(res, `Unstaged hunk ${shortHunk(h)}`);
			});
		}
	}

	private discard() {
		const row = this.selectedRow();
		if (!row) return;
		if (this.isNavRow(row)) { this.setMessage("Use Enter to navigate to/from the submodule."); return; }
		if (row.kind === "comment") { this.setMessage("This row is a comment: select a file or hunk."); return; }
		if (row.kind === "section") {
			if (row.section.id === "submodules") { this.setMessage("Submodules are navigated with Enter, not discarded."); return; }
			if (row.section.id === "staged") { this.setMessage("Discard applies to unstaged/untracked changes only."); return; }
			if (row.section.id === "unmerged") { this.setMessage("Resolve conflicts individually (press e to edit)."); return; }
			const untracked = row.section.id === "untracked";
			const what = untracked ? "all untracked files" : "all unstaged changes";
			this.confirm(`Discard ${what}? (y/N)`, () => {
				this.run(async () => {
					const res = untracked ? await this.git(["clean", "-fd"]) : await this.git(["restore", "."]);
					this.afterOp(res, `Discarded ${what}.`);
				});
			});
		} else if (row.kind === "file") {
			if (row.file.section === "unmerged") { this.setMessage("Resolve the conflict (press e to edit), or use git checkout --ours/--theirs."); return; }
			if (row.file.section === "staged") { this.setMessage("Unstage instead of discarding a staged change."); return; }
			const f = row.file;
			const untracked = f.section === "untracked";
			const what = untracked ? `untracked file ${f.path}` : `changes to ${f.path}`;
			this.confirm(`Discard ${what}? (y/N)`, () => {
				this.run(async () => {
					const res = untracked
						? await this.git(["clean", "-fd", "--", f.path])
						: await this.git(["restore", "--", f.path]);
					this.afterOp(res, `Discarded ${what}.`);
				});
			});
		} else {
			if (row.section === "unmerged") { this.setMessage("Resolve the conflict (press e to edit), or use git checkout --ours/--theirs."); return; }
			if (row.section === "staged") { this.setMessage("Unstage instead of discarding a staged hunk."); return; }
			const h = row.hunk;
			this.confirm("Discard this hunk? (y/N)", () => {
				this.run(async () => {
					const res = await this.gitApply(["-R"], h.patch);
					this.afterOp(res, `Discarded hunk ${shortHunk(h)}.`);
				});
			});
		}
	}

	/** Space on a line row: arm a selection, select the lines, or drop it. */
	private cycleLineSelection() {
		const row = this.selectedRow();
		if (!row || row.kind !== "line") {
			this.setMessage("Space selects lines: Enter expands a hunk, then put the cursor on a line.");
			return;
		}
		this.selection.cycle(row.hunk, row.lineIndex);
		this.invalidateBody();
		this.setMessage(selectionMessage(this.selection));
		this.rerender();
	}

	/**
	 * The cursor is the selection's other end while it is being made, so this runs after
	 * a move: it extends the range to wherever the cursor landed, and drops the selection
	 * once it is no longer on one of that hunk's lines — another hunk, its header, a file
	 * — so the clamp in `move` can never hold the cursor inside a hunk it has already left.
	 */
	private syncSelection() {
		const hunk = this.selection.hunk;
		if (!hunk) return;
		const row = this.selectedRow();
		if (!row || row.kind !== "line" || row.hunk !== hunk) { this.selection.clear(); return; }
		this.selection.extend(hunk, row.lineIndex);
	}

	/** Enter: a comment under the cursor opens for editing; anything else folds. */
	private async enter() {
		const row = this.selectedRow();
		if (row?.kind === "comment") { await this.editCommentRow(row); return; }
		this.cycleFold();
	}

	/** A comment row's words, rewritten in place; the lines it names are left alone. */
	private async editCommentRow(row: Extract<Row, { kind: "comment" }>) {
		const label = row.hunk ? shortHunk(row.hunk) : row.file.path;
		if (!(await editCommentPrompt(this.ctx, this.comments, row.target, row.index, label))) return;
		this.invalidateBody();
		this.setMessage("Comment updated.");
		this.rerender();
	}

	private async comment() {
		const row = this.selectedRow();
		if (!row) return;
		if (row.kind === "section" || this.isNavRow(row)) { this.setMessage("Comment on a file or hunk."); return; }
		if (row.kind === "comment") { await this.editCommentRow(row); return; }
		const target = row.kind === "file" ? fileTarget(row.file) : hunkTarget(row.file, row.hunk);
		const label = row.kind === "file" ? row.file.path : shortHunk(row.hunk);
		const text = await promptText(this.ctx, `Comment on ${label} (for the LLM):`);
		if (text === null) return;
		const t = text.trim();
		if (!t) return;
		// A selection is always inside a hunk, so it only ever annotates one.
		const ref = this.selection.hunk ? lineRef(this.selection.hunk, this.selection.lines) : undefined;
		this.comments.add(target, t, ref);
		this.invalidateBody();
		this.setMessage(`Comment added to ${label}.`);
		this.rerender();
	}

	private removeComments() {
		const row = this.selectedRow();
		if (!row) return;
		if (row.kind === "section" || this.isNavRow(row)) { this.setMessage("Remove comments on a file or hunk."); return; }
		if (row.kind === "comment") {
			const { target, index } = row;
			this.comments.removeAt(target, index);
			// The row list shrinks with the comment, so rebuild it and put the cursor on
			// the comment that took its place, or back on what it annotated.
			this.invalidateBody();
			this.selectedIndex = Math.max(0, rowAfterCommentRemoval(this.rows, target, index));
			this.setMessage("Comment removed.");
			this.rerender();
			return;
		}
		const target = row.kind === "file" ? fileTarget(row.file) : hunkTarget(row.file, row.hunk);
		const removed = this.comments.remove(target);
		if (removed) this.invalidateBody();
		this.setMessage(removed ? "Comments removed." : "No comments on this item.");
		this.rerender();
	}

	private async openInEditor() {
		const row = this.selectedRow();
		if (!row || row.kind === "section" || this.isNavRow(row)) {
			this.setMessage("Select a file or hunk to open in the editor.");
			return;
		}
		const abs = resolve(this.cwd, row.file.path);
		const editorCmd = process.env.VISUAL || process.env.EDITOR;
		if (!editorCmd) {
			this.setMessage("No editor configured. Set $VISUAL or $EDITOR.");
			return;
		}

		const [editor, ...args] = editorCmd.split(" ").filter(Boolean);
		// Helix opens at a specific line via "file:line" (it has no +line flag).
		const isHelix = basename(editor) === "hx";
		const target = isHelix && row.kind === "hunk" ? `${abs}:${firstChangedLine(row.hunk)}` : abs;
		// Release the terminal to the external editor, then restore pi's TUI.
		this.tui.stop();
		process.stdout.write(`Launching external editor: ${editorCmd}\nPi will resume when the editor exits.\n`);
		try {
			await new Promise<number | null>((res) => {
				const child = spawn(editor, [...args, target], {
					stdio: "inherit",
					shell: process.platform === "win32",
				});
				child.on("error", () => res(null));
				child.on("close", (code) => res(code));
			});
		} finally {
			this.tui.start();
			// Force a full redraw; stop() leaves the render-requested flag stuck, so a
			// plain requestRender() would no-op and freeze the screen.
			this.tui.requestRender(true);
		}

		if (this.closed) return;
		// The file may have changed; refresh the diff.
		this.run(async () => {
			await this.refresh();
			this.rerender();
		});
	}

	private async startCommit() {
		const check = await this.git(["diff", "--cached", "--quiet"]);
		if (check.code === 0) { this.setMessage("Nothing staged to commit."); return; }
		const editorCmd = process.env.VISUAL || process.env.EDITOR;
		if (!editorCmd) { this.setMessage("No editor configured. Set $VISUAL or $EDITOR."); return; }

		const nameRes = await this.git(["diff", "--cached", "--name-only"]);
		const files = nameRes.stdout.split("\n").filter(Boolean);
		const suggestion = files.length === 0
			? "Update staged changes"
			: files.length === 1
				? `Update ${files[0]}`
				: `Update ${files[0]} and ${files.length - 1} more file${files.length === 2 ? "" : "s"}`;

		if (!patchDir) patchDir = mkdtempSync(join(tmpdir(), "pi-magit-"));
		const msgFile = join(patchDir, `commit-msg-${process.pid}-${Date.now()}-${Math.random().toString(36).slice(2)}.txt`);
		writeFileSync(msgFile, suggestion, "utf8");

		const [editor, ...args] = editorCmd.split(" ").filter(Boolean);
		this.tui.stop();
		process.stdout.write(`Launching external editor: ${editorCmd}\nPi will resume when the editor exits.\n`);
		try {
			await new Promise<number | null>((res) => {
				const child = spawn(editor, [...args, msgFile], { stdio: "inherit", shell: process.platform === "win32" });
				child.on("error", () => res(null));
				child.on("close", (code) => res(code));
			});
		} finally {
			this.tui.start();
			this.tui.requestRender(true);
		}

		if (this.closed) return;
		let content: string | null = null;
		try { content = readFileSync(msgFile, "utf8"); } catch { /* ignore */ }
		rmSync(msgFile, { force: true });

		const msg = (content ?? "").trim();
		if (!msg) {
			this.setMessage("Commit aborted (empty message).");
			return;
		}
		const res = await this.git(["commit", "-m", msg]);
		this.afterOp(res, "Committed.");
	}

	private quit(mode: "now" | "queue" | "none") {
		if (this.closed) return;
		this.closed = true;
		const summary = mode === "none" ? null : this.buildCommentSummary();
		this.done({ summary, mode });
	}

	/** Esc quits without sending, so ask first: that abandons every comment. */
	private quitDiscarding() {
		const n = this.comments.total;
		if (n === 0) { void this.quit("none"); return; }
		this.confirm(`Discard ${n} comment${n === 1 ? "" : "s"}? (y/N)`, () => void this.quit("none"));
	}

	/**
	 * Every commentable file/hunk in the buffer, in section order — the targets
	 * whose order the summary follows.
	 */
	private commentTargets(): CommentTarget[] {
		const targets: CommentTarget[] = [];
		for (const s of this.state.sections) targets.push(...diffTargets(s.files));
		return targets;
	}

	/** The two-section summary; see HunkComments.buildSummary. */
	private buildCommentSummary(): string | null {
		return this.comments.buildSummary(this.commentTargets());
	}

	/* ---------------- async plumbing ---------------- */

	private run(op: () => Promise<void>) {
		void op();
	}

	private async afterOp(res: { code: number; stderr?: string } | undefined, okMsg: string) {
		if (this.closed) return;
		if (!res) { this.setMessage(`git failed: no result`); this.rerender(); return; }
		if (res.code === 0) this.setMessage(okMsg);
		else this.setMessage(`git failed: ${(res.stderr || "").trim() || `exit ${res.code}`}`);
		await this.refresh();
		this.rerender();
	}

	private async refresh() {
		this.selection.clear();
		const preserveKey = this.selectionKey();
		const expanded = new Map<string, boolean>();
		const hunkExpanded = new Map<string, boolean>();
		const hunkPreview = new Map<string, boolean>();
		for (const s of this.state.sections) {
			expanded.set("section:" + s.id, s.expanded);
			for (const f of s.files) {
				expanded.set("file:" + f.path, f.expanded);
				for (const h of f.hunks) { hunkExpanded.set(h.id, h.expanded); hunkPreview.set(h.id, h.showPreview); }
			}
		}
		this.state = await collectGitState(this.pi, this.cwd);
		this.invalidateBody();
		for (const s of this.state.sections) {
			const e = expanded.get("section:" + s.id);
			if (e !== undefined) s.expanded = e;
			for (const f of s.files) {
				const fe = expanded.get("file:" + f.path);
				if (fe !== undefined) f.expanded = fe;
				for (const h of f.hunks) {
					const he = hunkExpanded.get(h.id);
					if (he !== undefined) h.expanded = he;
					const hh = hunkPreview.get(h.id);
					if (hh !== undefined) h.showPreview = hh;
				}
			}
		}
		const idx = this.findIndex(preserveKey);
		this.selectedIndex = idx;
	}

	private selectionKey(): string | undefined {
		const row = this.selectedRow();
		if (!row) return undefined;
		if (row.kind === "parent") return "parent";
		if (row.kind === "submodule") return "submodule:" + row.sub.path;
		if (row.kind === "section") return "section:" + row.section.id;
		if (row.kind === "file") return "file:" + row.section + ":" + row.file.path;
		// A comment goes back to the row it hangs under: comments are rebuilt from the
		// store, so that is the row that still exists to land on.
		if (row.kind === "comment") return row.hunk ? "hunk:" + row.hunk.id : "file:" + row.file.path;
		return "hunk:" + row.hunk.id;
	}

	private findIndex(key?: string): number {
		const rows = this.rows;
		if (!key) return 0;
		const i = rows.findIndex((r) => {
			if (r.kind === "parent") return key === "parent";
			if (r.kind === "submodule") return "submodule:" + r.sub.path === key;
			if (r.kind === "section") return "section:" + r.section.id === key;
			if (r.kind === "file") return "file:" + r.section + ":" + r.file.path === key;
			if (r.kind === "comment") return (r.hunk ? "hunk:" + r.hunk.id : "file:" + r.file.path) === key;
			return "hunk:" + r.hunk.id === key;
		});
		return i === -1 ? Math.min(this.selectedIndex, Math.max(0, rows.length - 1)) : i;
	}

	private git(args: string[]) {
		return this.pi.exec("git", ["-C", this.cwd, ...args]);
	}

	private async gitApply(flags: string[], patch: string) {
		const f = writePatch(patch);
		try {
			return await this.pi.exec("git", ["-C", this.cwd, "apply", ...flags, f]);
		} finally {
			rmSync(f, { force: true });
		}
	}

	private async repoRoot(dir: string): Promise<string | null> {
		const res = await this.pi.exec("git", ["-C", dir, "rev-parse", "--show-toplevel"]);
		return res.code === 0 && res.stdout.trim() ? res.stdout.trim() : null;
	}

	private async navigateTo(dir: string) {
		try {
			const root = await this.repoRoot(dir);
			if (!root) { this.setMessage("Not a git repository."); return; }
			// fetch before assigning so a slow load cannot clobber a newer view
			const parentRepo = await superprojectRoot(this.pi, root);
			const state = await collectGitState(this.pi, root);
			this.cwd = root;
			this.parentRepo = parentRepo;
			this.state = state;
			this.comments.clear();
			this.invalidateBody();
			this.selectedIndex = 0;
			this.scrollTop = 0;
			this.setMessage(this.parentRepo
				? "In submodule " + basename(root) + " (Enter on the parent row to return)"
				: "In " + root);
		} catch (e) {
			this.setMessage("Navigation failed: " + (e as Error).message);
		}
	}

	private async enterSubmodule(sub: SubmoduleInfo) {
		const dir = resolve(this.cwd, sub.path);
		// a deinitialized submodule dir resolves to the superproject root
		const root = await this.repoRoot(dir);
		if (!root || root === this.cwd) {
			this.setMessage("Submodule '" + sub.path + "' is not initialized (git submodule update --init).");
			return;
		}
		await this.navigateTo(dir);
	}

	private jumpToParent() {
		if (!this.parentRepo) { this.setMessage("Not inside a submodule."); return; }
		void this.navigateTo(this.parentRepo);
	}

	private confirm(prompt: string, onYes: () => void) {
		this.minibuffer = { prompt, onYes };
		this.rerender();
	}

	private setMessage(m: string) {
		this.message = m;
		this.rerender();
	}

	private rerender() {
		if (!this.closed) this.tui.requestRender();
	}
}

/* ------------------------------------------------------------------ */
/* Commit review (history)                                             */
/* ------------------------------------------------------------------ */

interface CommitInfo {
	sha: string;
	short: string;
	subject: string;
	date: string;
	refs: string;
	author: string;
}

/** A local branch of the viewed repo (internal pi-magit/* refs are filtered out). */
interface BranchInfo {
	name: string;
	current: boolean; // checked out (HEAD) in the viewed repo
	sha: string;
	short: string;
	subject: string;
}

type DiffRow =
	| { kind: "file"; file: FileNode }
	| { kind: "hunk"; file: FileNode; hunk: Hunk }
	| { kind: "line"; file: FileNode; hunk: Hunk; lineIndex: number }
	| { kind: "comment"; file: FileNode; hunk?: Hunk; target: CommentTarget; index: number };

type ListRow =
	| { kind: "parent" }
	| { kind: "commit"; commit: CommitInfo }
	| { kind: "submodule"; sub: SubmoduleInfo }
	| { kind: "branch"; branch: BranchInfo };

/** `order` is the commit's index in its repo's log, so picks can be replayed oldest-first. */
type SelectedCommit = { repo: string; sha: string; short: string; subject: string; order: number };

async function listCommits(pi: ExtensionAPI, cwd: string, n = 30): Promise<CommitInfo[]> {
	const { stdout, code } = await pi.exec("git", [
		"-C", cwd, "log", "-n", String(n), "--pretty=format:%H\t%as\t%D\t%s\t%an",
	]);
	if (code !== 0 || !stdout.trim()) return [];
	return stdout.split("\n").filter((l) => l.trim().length > 0).map((line) => {
		const parts = line.split("\t");
		const sha = parts[0] ?? "";
		return {
			sha,
			short: sha.slice(0, 7),
			date: parts[1] ?? "",
			refs: parts[2] ?? "",
			subject: parts[3] ?? "",
			author: parts[4] ?? "",
		};
	});
}

/**
 * Local branches of the repo at cwd. Internal pi-magit review/squash branches
 * are hidden; the checked-out branch is listed first, the rest alphabetically.
 */
async function listBranches(pi: ExtensionAPI, cwd: string): Promise<BranchInfo[]> {
	const { stdout, code } = await pi.exec("git", [
		"-C", cwd, "for-each-ref", "--format=%(HEAD)\t%(refname:short)\t%(objectname)\t%(subject)", "refs/heads",
	]);
	if (code !== 0 || !stdout.trim()) return [];
	return stdout
		.split("\n")
		.filter((l) => l.trim().length > 0)
		.map((line) => {
			const parts = line.split("\t");
			const sha = parts[2] ?? "";
			return {
				name: parts[1] ?? "",
				current: (parts[0] ?? "").trim() === "*",
				sha,
				short: sha.slice(0, 7),
				subject: parts.slice(3).join("\t"),
			};
		})
		.filter((b) => b.name.length > 0 && !b.name.startsWith("pi-magit"))
		.sort((a, b) => {
			if (a.current !== b.current) return a.current ? -1 : 1;
			return a.name < b.name ? -1 : a.name > b.name ? 1 : 0;
		});
}

/** Diff of a single commit against its first parent (or the empty tree for a root commit). */
async function showCommitDiff(pi: ExtensionAPI, cwd: string, sha: string): Promise<string> {
	let res = await pi.exec("git", ["-C", cwd, "diff", "--no-color", "--unified=3", `${sha}^`, sha]);
	if (res.code !== 0) {
		res = await pi.exec("git", ["-C", cwd, "show", "--format=", "--no-color", "--unified=3", sha]);
	}
	return res.code === 0 ? res.stdout : "";
}

/* ------------------------------------------------------------------ */
/* Comment-driven rebase driver                                        */
/* ------------------------------------------------------------------ */

/**
 * Ordered (oldest-first) list of commits that must become `edit` stops:
 * any commit with an actionable comment, or with a recorded edit commit.
 */
function buildRebaseStops(
	commits: CommitInfo[],
	comments: Map<string, Comment[]>,
	editCommits: Map<string, string>,
): RebaseStop[] {
	const withAction = new Set<string>();
	for (const [key, entries] of comments) {
		if (entries.some((c) => isCommitReviewComment(c.text))) withAction.add(key.split("\u0000")[0]);
	}
	for (const sha of editCommits.keys()) withAction.add(sha);
	// commits arrive newest-first; reverse for oldest-first stop order.
	return [...commits]
		.filter((c) => withAction.has(c.sha))
		.reverse()
		.map((c) => ({ sha: c.sha, short: c.short, subject: c.subject }));
}

/** Write a portable node GIT_SEQUENCE_EDITOR that marks `stops` as `edit`. */
function writeSequenceEditor(stops: RebaseStop[]): string {
	if (!patchDir) patchDir = mkdtempSync(join(tmpdir(), "pi-magit-"));
	const f = join(patchDir, `seq-editor-${process.pid}-${Date.now()}.cjs`);
	const script = `const fs=require('fs');
const file=process.argv[2];
const stops=${JSON.stringify(stops.map((s) => s.sha))};
const todo=fs.readFileSync(file,'utf8').split('\\n').map(l=>{
  const m=l.match(/^(pick|p)\\s+([0-9a-f]+)/i);
  if(m && stops.some(s=>s.startsWith(m[2]))) return 'edit'+l.slice(m[1].length);
  return l;
}).join('\\n');
fs.writeFileSync(file,todo);
`;
	writeFileSync(f, script, "utf8");
	return f;
}

/**
 * Spawn `git rebase -i` in the worktree with a generated sequence editor
 * marking the stop commits `edit`. Non-interactive (piped stdio). Resolves
 * when git pauses at the first edit stop (or the rebase errors).
 */
async function spawnCommentRebase(pi: ExtensionAPI, pr: PendingRebase): Promise<{ ok: boolean; error?: string }> {
	// Reviewing commits detaches the worktree HEAD (openCommit checks out each
	// reviewed commit). Restore the branch tip so the rebase replays from the
	// correct base; otherwise the range is empty/wrong and the rebase
	// "completes" without ever reaching an edit stop.
	const restore = await pi.exec("git", ["-C", pr.worktreePath, "checkout", pr.branchName]);
	if (restore.code !== 0) {
		return { ok: false, error: `could not restore review worktree to ${pr.branchName}: ${(restore.stderr || "").trim() || `exit ${restore.code}`}` };
	}
	// A stop commit missing from the worktree (branch rewritten since the log
	// opened) would silently fall back to --root and replay everything. Fail
	// loudly instead of a confusing "completed without a stop".
	for (const stop of pr.stops) {
		const exists = await pi.exec("git", ["-C", pr.worktreePath, "cat-file", "-e", stop.sha]);
		if (exists.code !== 0) {
			return { ok: false, error: `commit ${stop.short} no longer exists in the worktree — reopen /magit-log and re-add the comments` };
		}
	}
	const oldest = pr.stops[0];
	const parentCheck = await pi.exec("git", ["-C", pr.worktreePath, "rev-parse", "--verify", "--quiet", oldest.sha + "^"]);
	const upstream = parentCheck.code === 0 ? [oldest.sha + "^"] : ["--root"];
	const editor = writeSequenceEditor(pr.stops);
	const nodeBin = process.execPath;
	const res = await gitWithEnv(pr.worktreePath, ["rebase", "-i", ...upstream], {
		GIT_SEQUENCE_EDITOR: `"${nodeBin}" "${editor}"`,
	});
	if (await rebaseInProgress(pi, pr.worktreePath)) return { ok: true };
	if (res.code !== 0) return { ok: false, error: (res.stderr || res.stdout || "").trim() || `exit ${res.code}` };
	// Rebase ran to completion without stopping — nothing to edit reached.
	const headAfter = (await pi.exec("git", ["-C", pr.worktreePath, "rev-parse", "--short", "HEAD"])).stdout.trim();
	const gitSaid = (res.stdout || res.stderr || "").trim().split("\n")[0] || "no output";
	return { ok: false, error: `rebase completed without reaching an edit stop (HEAD=${headAfter}; git: ${gitSaid})` };
}

/**
 * Build the handoff prompt shown to the LLM at each rebase stop. This is the
 * agent's only instruction source, so it must be precise and self-contained:
 * the agent edits files in the scratch worktree, then calls rebase_continue.
 */
async function buildStopReport(pi: ExtensionAPI, pr: PendingRebase): Promise<string> {
	const stop = pr.stops[pr.stopIndex];
	const i = pr.stopIndex + 1;
	const n = pr.stops.length;
	const conflicts = await unmergedFiles(pi, pr.worktreePath);
	// Inline the actual diff each comment refers to, so the agent sees the code
	// without fetching it. Parse this commit's diff and match hunks by header.
	const parsed = parseDiff(await showCommitDiff(pi, pr.worktreeRepo, stop.sha), "unstaged");
	const hunksByHeader = new Map<string, Hunk>();
	const filesByPath = new Map<string, FileNode>();
	for (const f of parsed) {
		filesByPath.set(f.path, f);
		for (const h of f.hunks) hunksByHeader.set(`${f.path}\u0000${h.header}`, h);
	}
	const changes: string[] = [];
	for (const [key, texts] of pr.comments) {
		const parts = key.split("\u0000");
		if (parts[0] !== stop.sha) continue;
		const kind = parts[1];
		const path = parts[2];
		const header = parts[3];
		const hunk = kind === "H" && header ? hunksByHeader.get(`${path}\u0000${header}`) : undefined;
		changes.push(`File: ${path}`);
		if (hunk) {
			changes.push(`  ${hunk.header}`);
			const shown = hunk.lines.slice(0, 60);
			for (const ln of shown) changes.push(`    ${ln}`);
			if (hunk.lines.length > shown.length) changes.push(`    … ${hunk.lines.length - shown.length} more lines`);
		} else if (kind === "F") {
			const f = filesByPath.get(path);
			const lines = f ? f.hunks.flatMap((h) => h.lines) : [];
			changes.push(`  (file-level comment — ${lines.length} changed lines)`);
			for (const ln of lines.slice(0, 60)) changes.push(`    ${ln}`);
			if (lines.length > 60) changes.push(`    … ${lines.length - 60} more lines`);
		}
		for (const t of texts) changes.push(`  >> ${t}`);
	}
	const out: string[] = [];
	out.push(
		`Rebase stop ${i}/${n}: rewrite commit ${stop.short} "${stop.subject}"`,
		"",
		`Work ONLY in the scratch worktree — a disposable copy of ${pr.baseBranch}:`,
		`  worktree: ${pr.worktreePath}`,
		`  rewrite branch: ${pr.branchName}`,
		`  ${pr.baseBranch} in the main repo is the BACKUP — leave it UNTOUCHED.`,
		"",
		"All file paths below are relative to the worktree; the relevant diff is inlined",
		"under each change below. For more context, call rebase_view_hunks.",
	);
	if (conflicts.length) {
		out.push(
			"",
			`CONFLICT applying this commit — ${conflicts.length} file(s) contain <<<<<<< / ======= / >>>>>>> markers:`,
			...conflicts.map((c) => `  - ${c}`),
			"For each: keep the correct merged content, delete all three marker lines, then run: git add <file>",
		);
	}
	if (changes.length) {
		out.push("", "Requested changes for this commit (apply ALL of them):", ...changes);
	} else {
		out.push("", "No requested changes for this commit.");
	}
	out.push(
		"",
		"To proceed:",
		"  1. Edit the file(s) above in the worktree to satisfy every requested change (resolving conflicts if present).",
		"  2. If you resolved conflict markers, run: git add <each resolved file>",
		"  3. Call the rebase_continue tool (no arguments). It stages your edits, amends this commit, and advances.",
		"",
		"Tools are already registered — call them directly by name, do not search for them:",
		"  rebase_continue    amend + advance past this stop",
		"  rebase_view_hunks  re-print this commit's diff/context",
		"  rebase_abort       abandon the entire rebase (removes the worktree)",
		"",
		`Hard rules: do not run git commands except "git add" for resolved conflicts — rebase_continue does the amend and continue. Never touch ${pr.baseBranch} or anything outside this worktree.`,
	);
	return out.join("\n");
}

/** Finalize a fully-completed rebase: move the base branch onto the rewritten history. */
async function finalizeRebase(pi: ExtensionAPI, pr: PendingRebase): Promise<void> {
	await pi.exec("git", ["-C", pr.worktreeRepo, "checkout", pr.baseBranch]).catch(() => {});
	await pi.exec("git", ["-C", pr.worktreeRepo, "reset", "--hard", pr.branchName]).catch(() => {});
	if (pr.submodulePath && pr.superproject) {
		// The superproject still points at the pre-rebase submodule commit; stage
		// the rewritten tip so the user can commit the pointer bump.
		await pi.exec("git", ["-C", pr.superproject, "add", pr.submodulePath]).catch(() => {});
	}
}

/** Tear down the rebase worktree + synthetic branch and clear module state. */
async function teardownRebase(pi: ExtensionAPI, pr: PendingRebase, deleteBranch: boolean): Promise<void> {
	await removeBranchWorktree(pi, pr.worktreeRepo, pr.worktreePath, pr.branchName, deleteBranch, true);
	pr.done = true;
	if (pendingRebase === pr) pendingRebase = null;
	deactivateRebaseTools(pi);
}

type ContinueResult =
	| { kind: "advanced"; report: string }
	| { kind: "conflict"; report: string }
	| { kind: "finished"; message: string }
	| { kind: "refused"; reason: string };

/**
 * Advance the rebase past the current stop. Guardrailed: refuses only on
 * unresolved conflicts, or when review comments remain but no edits were made.
 */
async function rebaseContinue(pi: ExtensionAPI, pr: PendingRebase, dropComments: boolean): Promise<ContinueResult> {
	// The rebase may be paused on a different commit than stopIndex (a conflict
	// on the next commit does not advance it). Re-derive from REBASE_HEAD.
	const currentSha = (await pi.exec("git", ["-C", pr.worktreePath, "rev-parse", "--verify", "--quiet", "REBASE_HEAD"])).stdout.trim();
	const currentIdx = currentSha ? pr.stops.findIndex((s) => s.sha === currentSha) : -1;
	if (currentIdx >= 0) pr.stopIndex = currentIdx;
	const stop = pr.stops[pr.stopIndex];
	const conflicts = await unmergedFiles(pi, pr.worktreePath);
	if (conflicts.length) {
		return { kind: "conflict", report: await buildStopReport(pi, pr) };
	}
	const hasComments = [...pr.comments.keys()].some((k) => k.split("\u0000")[0] === stop.sha);
	const dirty = await worktreeDirty(pi, pr.worktreePath);
	if (hasComments && !dirty && !dropComments) {
		return {
			kind: "refused",
			reason:
				`Commit ${stop.short} still has review comments and the worktree has no edits yet. ` +
				`Apply the edits, or call rebase_continue with dropComments:true to skip them.`,
		};
	}
	// Clean: discard any remaining comments for this stop, then amend if dirty.
	clearCommentsForSha(pr.comments, stop.sha);
	if (await worktreeDirty(pi, pr.worktreePath)) {
		await pi.exec("git", ["-C", pr.worktreePath, "add", "-A"]);
		// Only amend at a clean EDIT stop (HEAD is the commit being rewritten).
		// At a CONFLICT stop HEAD is still the previous commit, so the resolved
		// content must be committed by `rebase --continue` itself — amending here
		// would fold the conflicted commit into the previous one.
		if (!pr.atConflict) {
			const amend = await pi.exec("git", ["-C", pr.worktreePath, "commit", "--amend", "--no-edit"]);
			if (amend.code !== 0) return { kind: "refused", reason: `commit --amend failed: ${(amend.stderr || "").trim()}` };
		}
	}
	const cont = await gitWithEnv(pr.worktreePath, ["rebase", "--continue"], { GIT_EDITOR: "true" });
	if (cont.code !== 0 && (await rebaseInProgress(pi, pr.worktreePath))) {
		pr.atConflict = true;
		// A conflict stopped the rebase on the next commit; re-derive the stop and
		// report it (with its comments) so the agent resolves AND applies edits.
		const sha = (await pi.exec("git", ["-C", pr.worktreePath, "rev-parse", "--verify", "--quiet", "REBASE_HEAD"])).stdout.trim();
		const idx = sha ? pr.stops.findIndex((s) => s.sha === sha) : -1;
		if (idx >= 0) pr.stopIndex = idx;
		return { kind: "conflict", report: await buildStopReport(pi, pr) };
	}
	pr.atConflict = false; // clean advance; next stop is a fresh edit stop
	if (await rebaseInProgress(pi, pr.worktreePath)) {
		const sha = (await pi.exec("git", ["-C", pr.worktreePath, "rev-parse", "--verify", "--quiet", "REBASE_HEAD"])).stdout.trim();
		const idx = sha ? pr.stops.findIndex((s) => s.sha === sha) : -1;
		if (idx >= 0) pr.stopIndex = idx;
		else pr.stopIndex = Math.min(pr.stopIndex + 1, pr.stops.length - 1);
		return { kind: "advanced", report: await buildStopReport(pi, pr) };
	}
	// Rebase completed.
	await finalizeRebase(pi, pr);
	const msg =
		`Rebase complete — ${pr.stops.length} stop(s) processed. ` +
		`Branch "${pr.baseBranch}" now points at the rewritten history.` +
		(pr.submodulePath
			? ` Submodule "${pr.submodulePath}" pointer staged in the superproject — commit it when ready (then \`git submodule update ${pr.submodulePath}\`).`
			: "");
	await teardownRebase(pi, pr, true);
	return { kind: "finished", message: msg };
}

/** Abort the rebase and tear down the worktree (dossier §9). */
async function rebaseAbort(pi: ExtensionAPI, pr: PendingRebase): Promise<void> {
	await pi.exec("git", ["-C", pr.worktreePath, "rebase", "--abort"]).catch(() => {});
	await teardownRebase(pi, pr, true);
}

/* ------------------------------------------------------------------ */
/* Rebase stop harness overlay (the "our interface" shown at each stop)*/
/* ------------------------------------------------------------------ */

type HarnessAction = "handoff" | "continue" | "abort" | "dismiss";

class RebaseStopComponent {
	private pi: ExtensionAPI;
	private tui: any;
	private theme: any;
	private done: (a: HarnessAction) => void;
	private pr: PendingRebase;
	private lines: string[] = [];
	private scroll = 0;
	private message = "";
	private closed = false;

	constructor(opts: { pi: ExtensionAPI; tui: any; theme: any; done: (a: HarnessAction) => void; pr: PendingRebase }) {
		this.pi = opts.pi;
		this.tui = opts.tui;
		this.theme = opts.theme;
		this.done = opts.done;
		this.pr = opts.pr;
		void this.load();
	}

	private async load() {
		const stop = this.pr.stops[this.pr.stopIndex];
		const conflicts = await unmergedFiles(this.pi, this.pr.worktreePath);
		const diff = conflicts.length
			? (await this.pi.exec("git", ["-C", this.pr.worktreePath, "diff", "--no-color"])).stdout
			: await showCommitDiff(this.pi, this.pr.worktreePath, stop.sha);
		const { action, notes } = commentsForSha(this.pr.comments, stop.sha);
		const t = this.theme;
		const body: string[] = [];
		if (conflicts.length) {
			body.push(t.fg("error", `Conflicts in: ${conflicts.join(", ")}`), "");
		}
		if (action.length) body.push(t.bold("Actionable:"), ...action.map((l) => "  " + l), "");
		if (notes.length) body.push(t.bold("Notes:"), ...notes.map((l) => "  " + l), "");
		for (const raw of diff.split("\n")) {
			let line = raw;
			if (raw.startsWith("+") && !raw.startsWith("+++") ) line = t.fg("toolDiffAdded", raw);
			else if (raw.startsWith("-") && !raw.startsWith("---")) line = t.fg("toolDiffRemoved", raw);
			else if (raw.startsWith("@@")) line = t.fg("accent", raw);
			else if (raw.startsWith("diff ") || raw.startsWith("index ")) line = t.fg("dim", raw);
			body.push(line);
		}
		this.lines = body;
		this.rerender();
	}

	private rerender() {
		if (!this.closed) this.tui.requestRender();
	}

	render(width: number): string[] {
		const t = this.theme;
		const stop = this.pr.stops[this.pr.stopIndex];
		const i = this.pr.stopIndex + 1;
		const n = this.pr.stops.length;
		const head = [
			truncateToWidth(t.bold(`Rebase stop ${i}/${n}`) + "  " + t.fg("accent", stop.short) + "  " + stop.subject, width),
			truncateToWidth(t.fg("dim", "p handoff to chat · y continue · A abort · q/Esc hide · j/k scroll"), width),
			"",
		];
		const total = Math.max(12, (this.tui.terminal?.rows ?? 40) - 4);
		const viewport = Math.max(6, total - head.length - 1);
		let top = this.scroll;
		const maxTop = Math.max(0, this.lines.length - viewport);
		if (top > maxTop) top = maxTop;
		if (top < 0) top = 0;
		this.scroll = top;
		const bodyWindow = this.lines.slice(top, top + viewport).map((l) => truncateToWidth(l, width));
		while (bodyWindow.length < viewport) bodyWindow.push("");
		const foot = truncateToWidth(this.message ? t.fg("warning", this.message) : "", width);
		return [...head, ...bodyWindow, foot];
	}

	invalidate(): void {}

	handleInput(data: string): void {
		const key = parseKey(data);
		const k = key === undefined ? undefined : normalizeBinding(key);
		if (k === "down" || k === "j") { this.scroll += 1; this.rerender(); }
		else if (k === "up" || k === "k") { this.scroll -= 1; this.rerender(); }
		else if (k === "p") this.finish("handoff");
		else if (k === "y") this.finish("continue");
		else if (k === "A") this.finish("abort");
		else if (k === "q" || k === "escape") this.finish("dismiss");
	}

	private finish(a: HarnessAction) {
		if (this.closed) return;
		this.closed = true;
		this.done(a);
	}
}

/**
 * Open the rebase-stop harness overlay for the current stop and drive the
 * resulting action. Fire-and-forget from callers; the overlay owns the
 * continue/abort/handoff loop until pendingRebase is cleared.
 */
function openRebaseHarness(ctx: any, pi: ExtensionAPI, pr: PendingRebase): void {
	if (!ctx || ctx.mode !== "tui") return;
	void ctx.ui
		.custom((tui: any, theme: any, _kb: any, done: any) => {
			return new RebaseStopComponent({ pi, tui, theme, done, pr });
		})
		.then(async (action: HarnessAction) => {
			if (pr.done || pendingRebase !== pr) return;
			if (action === "handoff") {
				const report = await buildStopReport(pi, pr);
				pi.sendUserMessage(report);
			} else if (action === "continue") {
				const res = await rebaseContinue(pi, pr, false);
				if (res.kind === "refused") {
					ctx.ui.notify(res.reason, "warning");
					openRebaseHarness(ctx, pi, pr); // reopen so the user can act
				} else if (res.kind === "advanced") {
					openRebaseHarness(ctx, pi, pr);
				} else if (res.kind === "conflict") {
					openRebaseHarness(ctx, pi, pr);
				} else {
					ctx.ui.notify(res.message, "info");
				}
			} else if (action === "abort") {
				await rebaseAbort(pi, pr);
				ctx.ui.notify("Rebase aborted; worktree removed.", "info");
			}
		})
		.catch(() => {});
}

class CommitReviewComponent {
	private pi: ExtensionAPI;
	private cwd: string;
	private theme: any;
	private tui: any;
	private done: (result: QuitResult) => void;
	private ctx: any;
	private worktreePath: string | null;
	private worktreeRepo: string;
	private branchName: string;
	private baseBranch: string;
	// branch of the viewed repo (branchName is the synthetic rebase branch)
	private branchDisplay: string;

	private commits: CommitInfo[];
	private submodules: SubmoduleInfo[];
	private branches: BranchInfo[];
	private parentRepo: string | null;
	private mode: "list" | "diff" = "list";
	private listIndex = 0;
	private listScroll = 0;

	private sha = "";
	private files: FileNode[] = [];
	private rows: DiffRow[] = [];
	private index = 0;
	private scroll = 0;

	private comments: HunkComments;
	private selection = new LineSelection();
	private editCommits = new Map<string, string>(); // target sha -> edit commit sha
	// Keyed by repo + sha: navigating into a submodule swaps the commit list, so picks
	// from different repos must not collide and must survive navigation.
	private selected = new Map<string, SelectedCommit>();
	private rebaseDone = false;
	private rebaseFromSha: string | null = null;
	private message = "";
	private closed = false;
	private minibuffer: { prompt: string; onYes: () => void } | undefined;
	private squashMessage: string | null = null;

	// Diff body cache (same patch-on-navigate strategy as the working-tree buffer).
	private bodyVersion = 0;
	private bodyCache: { width: number; version: number; lines: string[]; rowLine: number[] } | null = null;
	private cachedSelectedIndex = -1;

	constructor(opts: {
		pi: ExtensionAPI;
		cwd: string;
		theme: any;
		tui: any;
		done: (result: QuitResult) => void;
		ctx: any;
		commits: CommitInfo[];
		submodules: SubmoduleInfo[];
		branches: BranchInfo[];
		parentRepo: string | null;
		worktreePath: string | null;
		branchName: string;
		baseBranch: string;
		branchDisplay: string;
	}) {
		this.pi = opts.pi;
		this.cwd = opts.cwd;
		this.theme = opts.theme;
		this.tui = opts.tui;
		this.done = opts.done;
		this.ctx = opts.ctx;
		this.commits = opts.commits;
		this.submodules = opts.submodules;
		this.branches = opts.branches;
		this.parentRepo = opts.parentRepo;
		this.worktreePath = opts.worktreePath;
		this.worktreeRepo = opts.cwd;
		this.branchName = opts.branchName;
		this.baseBranch = opts.baseBranch;
		this.branchDisplay = opts.branchDisplay;
		this.comments = new HunkComments(opts.theme);
	}

	/* ---------------- commit list ---------------- */

	/** Superprojects (repos with submodules) list submodules above the commit log. */
	private get submodulesFirst(): boolean {
		return this.submodules.length > 0;
	}

	private get listRows(): ListRow[] {
		const rows: ListRow[] = [];
		if (this.parentRepo) rows.push({ kind: "parent" });
		if (this.submodulesFirst) {
			// Submodules section before the commit list for superprojects.
			for (const s of this.submodules) rows.push({ kind: "submodule", sub: s });
		}
		for (const c of this.commits) rows.push({ kind: "commit", commit: c });
		if (!this.submodulesFirst) {
			for (const s of this.submodules) rows.push({ kind: "submodule", sub: s });
		}
		for (const b of this.branches) rows.push({ kind: "branch", branch: b });
		return rows;
	}

	private buildListLines(width: number): string[] {
		// The hint wraps, so it contributes as many lines as the width needs.
		const hint = this.minibuffer
			? [truncateToWidth(this.theme.fg('accent', this.minibuffer.prompt), width)]
			: hintLines('j/k move · Enter open · space/s select · S squash · i rebase · ⇧Tab sections · r refresh · q send · Q queue · Esc quit', width)
				.map((l) => truncateToWidth(this.theme.fg('dim', l), width));
		const head = [
			repoBanner(this.theme, this.cwd, this.branchDisplay, width) + (this.selected.size ? this.theme.fg('accent', `  ${this.selected.size} selected`) : ''),
			...hint,
			'',
		];
		const rows = this.listRows;
		if (rows.length === 0) {
			return [...head, this.theme.fg('warning', 'No commits found.')];
		}

		const total = Math.max(12, (this.tui.terminal?.rows ?? 40) - 4);
		const viewport = Math.max(8, total - head.length - 1);
		const body = this.buildListBody(width);

		// keep the selected row visible
		const sel = this.listIndex;
		const selectedLine = sel >= 0 && sel < body.rowLine.length ? body.rowLine[sel] : 0;
		let top = this.listScroll;
		if (selectedLine < top) top = selectedLine;
		else if (selectedLine >= top + viewport) top = selectedLine - viewport + 1;
		if (top < 0) top = 0;
		const maxTop = Math.max(0, body.lines.length - viewport);
		if (top > maxTop) top = maxTop;
		this.listScroll = top;

		const bodyWindow = body.lines.slice(top, top + viewport);
		while (bodyWindow.length < viewport) bodyWindow.push('');
		return [
			...head,
			...bodyWindow,
			truncateToWidth(this.message ? this.theme.fg('warning', this.message) : '', width),
		];
	}
	private buildListBody(width: number): { lines: string[]; rowLine: number[] } {
		const lines: string[] = [];
		const rowLine: number[] = [];
		const rows = this.listRows;
		for (let i = 0; i < rows.length; i++) {
			const row = rows[i];
			// Blank separator + heading when a new listing section begins. The
			// topmost content section gets no leading blank; the commit log has
			// no heading unless submodules sit above it (superproject order).
			const sectionStart = i === 0 || rows[i - 1].kind !== row.kind;
			const heading = sectionStart
				? row.kind === "submodule"
					? `Submodules (${this.submodules.length})`
					: row.kind === "branch"
						? `Branches (${this.branches.length})`
						: row.kind === "commit" && this.submodulesFirst
							? `Commits (${this.commits.length})`
							: null
				: null;
			if (heading !== null) {
				if (i > 0) lines.push("");
				lines.push(truncateToWidth("  " + this.theme.bold(heading), width));
			}
			rowLine[i] = lines.length;
			lines.push(this.renderListRow(row, i === this.listIndex, width));
		}
		return { lines, rowLine };
	}

	private renderListRow(row: ListRow, selected: boolean, width: number): string {
		if (row.kind === "parent") {
			const text = "^ Parent repository (" + basename(this.parentRepo ?? "") + ")";
			return truncateToWidth(
				(selected ? "▶ " : "  ") + (selected ? this.theme.fg("accent", this.theme.bold(text)) : this.theme.bold(text)),
				width,
			);
		}
		if (row.kind === "submodule") {
			const text = row.sub.path + "  " + this.theme.fg("dim", "(" + row.sub.status + ")");
			return truncateToWidth(
				"  " + (selected ? "▶ " : "  ") + (selected ? this.theme.fg("accent", text) : text),
				width,
			);
		}
		if (row.kind === "branch") {
			const b = row.branch;
			// `*` marks the checked-out branch (like git branch); current is bolded.
			const star = b.current ? this.theme.fg("warning", "*") + " " : "  ";
			const name = b.current ? this.theme.bold(b.name) : b.name;
			const text =
				star +
				(selected ? this.theme.fg("accent", name) : name) +
				"  " +
				this.theme.fg("muted", b.short) +
				(b.subject ? "  " + this.theme.fg("dim", b.subject) : "");
			return truncateToWidth(
				(selected ? this.theme.fg("accent", "▶ ") : "  ") + text,
				width,
			);
		}
		const c = row.commit;
		const refs = c.refs ? this.theme.fg("toolDiffAdded", `(${c.refs})`) + " " : "";
		const picked = this.selected.has(this.pickKey(c.sha));
		const line =
			(selected ? "▶ " : "  ") +
			(picked ? this.theme.fg("accent", "● ") : this.theme.fg("dim", "* ")) +
			this.theme.fg("muted", `[${c.date}]`) +
			" " +
			this.theme.fg("accent", c.short) +
			"  " +
			refs +
			(selected ? this.theme.fg("accent", c.subject) : c.subject) +
			"  " +
			this.theme.fg("dim", `(${c.author})`);
		return truncateToWidth(line, width);
	}

	private pickKey(sha: string): string {
		return this.cwd + "\u0000" + sha;
	}

	private toggleSelect() {
		const row = this.listRows[this.listIndex];
		if (!row || row.kind !== "commit") {
			this.setMessage("Selection applies to a commit — move to one first.");
			return;
		}
		const c = row.commit;
		const key = this.pickKey(c.sha);
		if (!this.selected.delete(key)) {
			this.selected.set(key, {
				repo: this.cwd,
				sha: c.sha,
				short: c.short,
				subject: c.subject,
				order: this.commits.indexOf(c),
			});
		}
		this.setMessage(`${this.selected.size} commit(s) selected.`);
	}

	private cycleSections() {
		const rows = this.listRows;
		if (rows.length === 0) return;
		// First row of each section in visual order (commits first, unless
		// submodulesFirst puts the submodule section above the commit log).
		const starts: number[] = [];
		for (let i = 0; i < rows.length; i++) {
			const r = rows[i];
			if (r.kind === "commit" || r.kind === "submodule" || r.kind === "branch") {
				if (starts.length === 0 || rows[i - 1].kind !== r.kind) starts.push(i);
			}
		}
		if (starts.length < 2) return;
		// Section containing the cursor: the last section start at or above it.
		let cur = starts[0];
		for (const s of starts) {
			if (s <= this.listIndex) cur = s;
			else break;
		}
		this.listIndex = starts[(starts.indexOf(cur) + 1) % starts.length];
		this.rerender();
	}

	/* ---------------- diff view ---------------- */

	private flattenRows(): DiffRow[] {
		const rows: DiffRow[] = [];
		for (const file of this.files) {
			rows.push({ kind: "file", file });
			const ft = this.fTarget(file);
			for (let i = 0; i < this.comments.count(ft); i++) rows.push({ kind: "comment", file, target: ft, index: i });
			if (!file.expanded || file.fileLevelOnly) continue;
			for (const hunk of file.hunks) {
				rows.push({ kind: "hunk", file, hunk });
				const ht = this.hTarget(file, hunk);
				for (let i = 0; i < this.comments.count(ht); i++) rows.push({ kind: "comment", file, hunk, target: ht, index: i });
				if (!hunk.expanded) continue;
				for (let li = 0; li < hunk.lines.length; li++) {
					rows.push({ kind: "line", file, hunk, lineIndex: li });
				}
			}
		}
		return rows;
	}

	private fKey(f: FileNode): string {
		return `${this.sha}\u0000F\u0000${f.path}`;
	}

	private hKey(f: FileNode, h: Hunk): string {
		return `${this.sha}\u0000H\u0000${f.path}\u0000${h.header}`;
	}

	/** The hunk whose header row the cursor is on: all of it is shown as selected. */
	private selectedHunk(): Hunk | null {
		const row = this.rows[this.index];
		return row?.kind === "hunk" ? row.hunk : null;
	}

	// The sha-scoped keys the comment-driven rebase groups by; the wording and
	// the summary shape come from the shared HunkComments object.
	private fTarget(f: FileNode): CommentTarget {
		return { key: this.fKey(f), path: f.path, indent: 2 };
	}

	private hTarget(f: FileNode, h: Hunk): CommentTarget {
		return { key: this.hKey(f, h), path: f.path, header: h.header, indent: 3 };
	}

	private async openCommit(sha: string) {
		this.selection.clear();
		if (this.worktreePath) {
			await this.pi.exec("git", ["-C", this.worktreePath, "checkout", sha]).catch(() => {});
		}
		const diff = await showCommitDiff(this.pi, this.cwd, sha);
		this.sha = sha;
		this.files = parseDiff(diff, "unstaged");
		this.rows = this.flattenRows();
		this.index = 0;
		this.scroll = 0;
		this.invalidateBody();
		this.mode = "diff";
		this.rerender();
	}

	private async goBack() {
		if (this.worktreePath) {
			await this.pi.exec("git", ["-C", this.worktreePath, "checkout", this.branchName]).catch(() => {});
		}
		this.mode = "list";
		this.rerender();
	}

	private async interactiveRebase() {
		const row = this.listRows[this.listIndex];
		if (!row || row.kind !== "commit") {
			this.setMessage("Interactive rebase applies to a commit — select a commit first.");
			return;
		}
		if (!this.worktreePath) { this.setMessage("No review worktree available."); return; }
		const editorCmd = process.env.VISUAL || process.env.EDITOR;
		if (!editorCmd) { this.setMessage("No editor configured. Set $VISUAL or $EDITOR."); return; }

		const sha = row.commit.sha;
		const wt = this.worktreePath;
		const before = (await this.pi.exec("git", ["-C", wt, "rev-parse", "HEAD"])).stdout.trim();
		// Root commit has no parent — rebase with --root instead of <sha>^.
		const parentCheck = await this.pi.exec("git", ["-C", wt, "rev-parse", "--verify", "--quiet", sha + "^"]);
		const upstream = parentCheck.code === 0 ? [sha + "^"] : ["--root"];

		this.rebaseDone = true;
		this.rebaseFromSha = sha;

		this.tui.stop();
		process.stdout.write(
			"Starting interactive rebase from " + sha.slice(0, 7) + " (" + row.commit.subject + ") in:\n  " + wt + "\n" +
			"Choose squash / edit / drop / keep in the editor, then save and close.\n",
		);
		try {
			await new Promise<number | null>((res) => {
				const child = spawn("git", ["-C", wt, "rebase", "-i", ...upstream], {
					stdio: "inherit",
					shell: process.platform === "win32",
					env: { ...process.env, GIT_EDITOR: editorCmd, GIT_SEQUENCE_EDITOR: editorCmd },
				});
				child.on("error", () => res(null));
				child.on("close", (c) => res(c));
			});
		} finally {
			this.tui.start();
			this.tui.requestRender(true);
		}
		if (this.closed) return;

		const after = (await this.pi.exec("git", ["-C", wt, "rev-parse", "HEAD"])).stdout.trim();
		const inProgress = await this.pi.exec("git", ["-C", wt, "rev-parse", "--verify", "--quiet", "REBASE_HEAD"]);

		// Re-point the review to the worktree branch so the list reflects the rebase.
		this.cwd = wt;
		this.commits = await listCommits(this.pi, wt);
		this.submodules = await listSubmodules(this.pi, wt);
		this.branches = await listBranches(this.pi, wt);
		this.sha = "";
		this.files = [];
		this.rows = [];
		this.index = 0;
		this.scroll = 0;
		this.mode = "list";
		this.listIndex = 0;
		this.listScroll = 0;
		this.invalidateBody();

		if (inProgress.code === 0) {
			this.setMessage("Rebase paused (edit stop or conflict). Resolve it in the worktree (git commit --amend / git rebase --continue / --abort), then press r.");
		} else if (after !== before) {
			this.setMessage("Interactive rebase complete — new HEAD " + after.slice(0, 7) + ".");
		} else {
			this.rebaseDone = false;
			this.rebaseFromSha = null;
			this.setMessage("Interactive rebase aborted.");
		}
	}

	private async reloadCommits() {
		this.commits = await listCommits(this.pi, this.cwd);
		this.submodules = await listSubmodules(this.pi, this.cwd);
		this.branches = await listBranches(this.pi, this.cwd);
		this.listIndex = Math.min(this.listIndex, Math.max(0, this.listRows.length - 1));
		this.rerender();
	}

	private async repoRoot(dir: string): Promise<string | null> {
		const res = await this.pi.exec("git", ["-C", dir, "rev-parse", "--show-toplevel"]);
		return res.code === 0 && res.stdout.trim() ? res.stdout.trim() : null;
	}

	private async navigateTo(dir: string) {
		try {
			const root = await this.repoRoot(dir);
			if (!root) { this.setMessage("Not a git repository."); return; }
			// Fetch everything first, then swap state atomically: a straggler
			// assignment must not clobber a diff view opened while we were loading.
			const parentRepo = await superprojectRoot(this.pi, root);
			const commits = await listCommits(this.pi, root);
			const submodules = await listSubmodules(this.pi, root);
			const branches = await listBranches(this.pi, root);
			const branchRes = await this.pi.exec("git", ["-C", root, "rev-parse", "--abbrev-ref", "HEAD"]);
			const baseBranch = branchRes.stdout.trim() || "detached";
			const branchDisplay = baseBranch === "HEAD" ? "(detached HEAD)" : baseBranch;
			const branchName = branchNameFor(baseBranch);
			// Create the disposable worktree for the repo we are navigating INTO
			// before tearing down the old one, so a failure keeps the old state.
			let newWorktree: string | null = null;
			try {
				newWorktree = await createBranchWorktree(this.pi, root, branchName);
			} catch (e) {
				this.setMessage("Could not create review worktree for " + basename(root) + ": " + (e as Error).message);
				return;
			}
			if (this.worktreePath) {
				await removeBranchWorktree(this.pi, this.worktreeRepo, this.worktreePath, this.branchName, true, true);
			}
			this.cwd = root;
			this.parentRepo = parentRepo;
			this.commits = commits;
			this.submodules = submodules;
			this.branches = branches;
			this.branchDisplay = branchDisplay;
			this.worktreePath = newWorktree;
			this.worktreeRepo = root;
			this.branchName = branchName;
			this.baseBranch = baseBranch;
			this.mode = "list";
			this.listIndex = 0;
			this.listScroll = 0;
			this.setMessage(this.parentRepo
				? "In submodule " + basename(root) + " (Enter on the parent row to return)"
				: "In " + root);
		} catch (e) {
			this.setMessage("Navigation failed: " + (e as Error).message);
		}
	}

	private async enterSubmodule(sub: SubmoduleInfo) {
		const dir = resolve(this.cwd, sub.path);
		// a deinitialized submodule dir resolves to the superproject root
		const root = await this.repoRoot(dir);
		if (!root || root === this.cwd) {
			this.setMessage("Submodule '" + sub.path + "' is not initialized (git submodule update --init).");
			return;
		}
		await this.navigateTo(dir);
	}

	private jumpToParent() {
		if (!this.parentRepo) { this.setMessage("Not inside a submodule."); return; }
		void this.navigateTo(this.parentRepo);
	}

	private diffColor(line: string): string {
		if (line.startsWith("+")) return this.theme.fg("toolDiffAdded", line);
		if (line.startsWith("-")) return this.theme.fg("toolDiffRemoved", line);
		if (line.startsWith("\\")) return this.theme.fg("dim", line);
		return this.theme.fg("toolDiffContext", line);
	}

	private diffLine(line: string, indent: number, cursor = false): string {
		return "  ".repeat(indent) + lineText(this.diffColor(line), { cursor, marked: false }, this.theme);
	}

	private renderDiffHeader(row: DiffRow, selected: boolean, width: number, inHunk = false): string {
		const pad = (n: number) => "  ".repeat(n);
		if (row.kind === "file") {
			const f = row.file;
			const extra = f.fileLevelOnly ? this.theme.fg("dim", ` (${f.fileLevelOnly})`) : "";
			const cmark = this.comments.mark(this.fTarget(f));
			const text = `${this.theme.fg("accent", f.path)}${extra}${cmark}`;
			return truncateToWidth(
				pad(1) + (selected ? "▶ " : "  ") + (selected ? this.theme.fg("accent", text) : text),
				width,
			);
		} else if (row.kind === "hunk") {
			const h = row.hunk;
			const cmark = this.comments.mark(this.hTarget(row.file, h));
			const hdr = h.header;
			// Same as the working-tree buffer: the whole hunk is shown as selected.
			const text = selected || inHunk ? this.theme.fg("accent", this.theme.bold(hdr)) : hdr;
			return truncateToWidth(
				pad(2) + (selected ? "▶ " : "  ") +
					lineText(text, { cursor: selected || inHunk, marked: false }, this.theme) +
					cmark,
				width,
			);
		} else if (row.kind === "comment") {
			const line = this.comments.line(row.target, row.index, width, selected);
			return inHunk ? lineText(line, { cursor: true, marked: false }, this.theme) : line;
		} else {
			const l = row.hunk.lines[row.lineIndex] ?? "";
			const text = this.diffColor(l);
			// Same shape as the buffer's line rows: preview indent, no marker slot,
			// the cursor's background over the text alone, and the lighter shade on
			// the lines space has selected.
			return truncateToWidth(
				pad(3) + lineText(text, { cursor: selected || inHunk, marked: this.selection.has(row.hunk, row.lineIndex) }, this.theme),
				width,
			);
		}
	}

	private buildDiffBody(width: number): { lines: string[]; rowLine: number[] } {
		const lines: string[] = [];
		const rowLine: number[] = [];
		if (this.rows.length === 0) {
			lines.push(this.theme.fg("dim", "No changes in this commit (merge or empty commit)."));
			return { lines, rowLine };
		}
		const current = this.selectedHunk();
		for (let i = 0; i < this.rows.length; i++) {
			const row = this.rows[i];
			const inHunk = current !== null && rowHunk(row) === current;
			rowLine[i] = lines.length;
			lines.push(this.renderDiffHeader(row, i === this.index, width, inHunk));
			if (row.kind === "hunk") {
				const h = row.hunk;
				if (!h.expanded && h.showPreview) {
					const max = MAX_HUNK_LINES;
					for (let li = 0; li < h.lines.length && li < max; li++) {
						lines.push(truncateToWidth(this.diffLine(h.lines[li], 3, inHunk), width));
					}
					if (h.lines.length > max) {
						lines.push(truncateToWidth("  ".repeat(3) + lineText(this.theme.fg("dim", `… ${h.lines.length - max} more lines (Enter to unfold)`), { cursor: inHunk, marked: false }, this.theme), width));
					}
				}
			}
		}
		return { lines, rowLine };
	}

	private invalidateBody() {
		this.bodyVersion++;
		this.bodyCache = null;
	}

	private getDiffBody(width: number): { lines: string[]; rowLine: number[] } {
		if (!this.bodyCache || this.bodyCache.width !== width || this.bodyCache.version !== this.bodyVersion || this.cachedSelectedIndex !== this.index) {
			const built = this.buildDiffBody(width);
			this.bodyCache = { width, version: this.bodyVersion, lines: built.lines, rowLine: built.rowLine };
			this.cachedSelectedIndex = this.index;
			return this.bodyCache;
		}
		return this.bodyCache;
	}

	private buildDiffHeader(width: number): string[] {
		const c = this.commits.find((x) => x.sha === this.sha);
		const subject = c ? c.subject : this.sha.slice(0, 7);
		const meta = c ? `${c.date} · ${c.author}` : "";
		return [
			repoBanner(this.theme, this.cwd, this.branchDisplay, width),
			truncateToWidth(this.theme.bold(`commit ${this.sha.slice(0, 7)}`) + "  " + this.theme.fg("muted", subject), width),
			truncateToWidth(this.theme.fg("dim", meta), width),
			"",
		];
	}

	private helpText(): string {
		return "j/k move · ←/→ tree · space select · Enter open / edit a comment · Tab show/hide · c comment · x remove comment(s) · e edit · b/Esc back · q send · Q queue";
	}

	render(width: number): string[] {
		if (this.mode === "list") {
			return this.buildListLines(width);
		}

		const head = this.buildDiffHeader(width);
		const body = this.getDiffBody(width);
		// Constant height: always reserve the message row (blank when no
		// message) — same TUI diff-renderer guard as MagitComponent.render.
		// The hint wraps, so its height is counted rather than assumed.
		const hints = this.minibuffer ? [] : hintLines(this.helpText(), width);
		const footLines = 1 + Math.max(1, hints.length);
		const total = Math.max(12, (this.tui.terminal?.rows ?? 40) - 4);
		const viewport = Math.max(8, total - head.length - footLines);

		const sel = this.index;
		const selectedLine = sel >= 0 && sel < body.rowLine.length ? body.rowLine[sel] : 0;
		let top = this.scroll;
		if (selectedLine < top) top = selectedLine;
		else if (selectedLine >= top + viewport) top = selectedLine - viewport + 1;
		if (top < 0) top = 0;
		const maxTop = Math.max(0, body.lines.length - viewport);
		if (top > maxTop) top = maxTop;
		this.scroll = top;

		const bodyWindow = body.lines.slice(top, top + viewport);
		while (bodyWindow.length < viewport) bodyWindow.push("");
		const foot: string[] = [];
		foot.push(
			this.message ? truncateToWidth(this.theme.fg("warning", this.message), width) : "",
		);
		if (this.minibuffer) {
			foot.push(truncateToWidth(this.theme.fg('accent', this.minibuffer.prompt), width));
		} else {
			foot.push(...hints.map((l) => truncateToWidth(this.theme.fg('dim', l), width)));
		}
		return [...head, ...bodyWindow, ...foot];
	}

	invalidate(): void {
		this.invalidateBody();
	}

	handleInput(data: string): void {
		const key = parseKey(data);
		if (this.minibuffer) {
			this.handleMinibuffer(key ?? '');
			return;
		}
		if (this.mode === 'list') this.handleList(key);
		else this.handleDiff(key);
	}

	private handleMinibuffer(key: string): void {
		const mb = this.minibuffer;
		if (!mb) return;
		const k = normalizeBinding(key);
		if (k === 'escape' || k === 'ctrl+g') {
			this.minibuffer = undefined;
			this.setMessage('Cancelled.');
			this.rerender();
			return;
		}
		if (k === 'y' || k === 'Y' || k === 'enter') {
			const onYes = mb.onYes;
			this.minibuffer = undefined;
			if (onYes) onYes();
		} else {
			this.minibuffer = undefined;
			this.setMessage('Cancelled.');
		}
		this.rerender();
	}

	private confirm(prompt: string, onYes: () => void) {
		this.minibuffer = { prompt, onYes };
		this.rerender();
	}

	/** Esc quits without sending, so ask first: that abandons every comment. */
	private quitDiscarding() {
		const n = this.comments.total;
		if (n === 0) { void this.quit("none"); return; }
		this.confirm(`Discard ${n} comment${n === 1 ? "" : "s"}? (y/N)`, () => void this.quit("none"));
	}

	private handleList(key: string | undefined) {
		const k = key === undefined ? undefined : normalizeBinding(key);
		const rows = this.listRows;
		if (k === "down" || k === "j") {
			if (rows.length) { this.listIndex = (this.listIndex + 1) % rows.length; this.rerender(); }
		} else if (k === "up" || k === "k") {
			if (rows.length) { this.listIndex = (this.listIndex - 1 + rows.length) % rows.length; this.rerender(); }
		} else if (k === "enter") {
			const row = rows[this.listIndex];
			if (!row) return;
			if (row.kind === "commit") void this.openCommit(row.commit.sha);
			else if (row.kind === "submodule") this.enterSubmodule(row.sub);
			else if (row.kind === "branch") void this.openCommit(row.branch.sha);
			else if (row.kind === "parent") this.jumpToParent();
		} else if (k === "shift+tab") this.cycleSections();
		else if (k === "s" || k === "space") this.toggleSelect();
		else if (k === 'i') { void this.interactiveRebase(); }
		else if (k === 'S') { void this.squashSelected(); }
		else if (k === 'r') { void this.reloadCommits(); }
		else if (k === "g") { if (rows.length) { this.listIndex = 0; this.rerender(); } }
		else if (k === "G") { if (rows.length) { this.listIndex = rows.length - 1; this.rerender(); } }
		else if (k === "q") { void this.quitWithRebase("now"); }
		else if (k === "Q") { void this.quitWithRebase("queue"); }
		else if (k === "escape") { this.quitDiscarding(); }
	}

	private handleDiff(key: string | undefined) {
		const k = key === undefined ? undefined : normalizeBinding(key);
		if (k === "down" || k === "j") this.move(1);
		else if (k === "up" || k === "k") this.move(-1);
		else if (k === "enter") { void this.enter(); }
		else if (k === "tab") this.cycleContent();
		else if (k === "left" || k === "right") this.treeStep(k);
		else if (k === "space") this.cycleLineSelection();
		else if (k === "c") { void this.comment(); }
		else if (k === "x") this.removeComments();
		else if (k === "e") { void this.openInEditor(); }
		else if (k === "b" || k === "escape") { void this.goBack(); }
		else if (k === "r") { void this.openCommit(this.sha); }
		else if (k === "q") { void this.quitWithRebase("now"); }
		else if (k === "Q") { void this.quitWithRebase("queue"); }
	}

	private move(d: number) {
		const n = this.rows.length;
		if (n === 0) return;
		const next = (this.index + d + n) % n;
		// ↑/↓ are held inside the hunk while a selection exists: the selection is
		// about this change, and walking out of it would leave it behind.
		const range = this.selection.hunk ? lineRowRange(this.rows, this.selection.hunk) : undefined;
		this.index = range ? Math.min(range.last, Math.max(range.first, next)) : next;
		this.syncSelection();
		this.rerender();
	}

	// A diff row whose path is a registered submodule is always a gitlink
	// pointer change (inner working-tree dirtiness is invisible to git diff).
	private submoduleFor(path: string): SubmoduleInfo | undefined {
		return this.submodules.find((s) => s.path === path);
	}

	/** ←/→ : walk the tree (line → hunk → file, and back), opening what it enters. */
	private treeStep(dir: "left" | "right") {
		const step = treeWalk(this.rows, this.index, dir);
		if (step.open) step.open.expanded = true;
		if (step.expandHunk) toggleHunkExpanded(step.expandHunk);
		if (step.open || step.expandHunk) {
			this.rows = this.flattenRows();
			this.invalidateBody();
		}
		this.index = Math.min(step.index, Math.max(0, this.rows.length - 1));
		this.rerender();
	}

	private cycleFold() {
		const row = this.rows[this.index];
		if (!row) return;

		if (this.submoduleFor(row.file.path)) {
			void this.enterSubmodule({ path: row.file.path, status: "different commit" });
			return;
		}

		if (row.kind === "file") row.file.expanded = !row.file.expanded;
		else if (row.kind === "hunk") {
			// Enter: compact ↔ expanded, landing on the hunk's first line row.
			const expanded = toggleHunkExpanded(row.hunk);
			this.afterToggle(row, expanded ? "firstLine" : "stay");
			return;
		} else if (row.kind === "line") {
			// A line row's hunk is expanded, so this folds back to compact.
			toggleHunkExpanded(row.hunk);
		}

		this.afterToggle(row);
	}

	private cycleContent() {
		const row = this.rows[this.index];
		if (!row) return;

		if (row.kind === "file") row.file.expanded = !row.file.expanded;
		else if (row.kind === "hunk") {
			// Tab: open/close only. Reopening lands compact, never expanded.
			toggleHunkOpen(row.hunk);
		} else if (row.kind === "line") {
			// A line row's hunk is open, so this closes it.
			toggleHunkOpen(row.hunk);
		}

		this.afterToggle(row);
	}

	private afterToggle(row: DiffRow, landing: "stay" | "firstLine" = "stay") {
		this.rows = this.flattenRows();
		this.invalidateBody();
		if (row.kind === "line") {
			// The row itself is gone; its hunk's header is the nearest landmark.
			this.index = Math.max(0, this.rows.findIndex((r) => r.kind === "hunk" && r.hunk === row.hunk));
		} else if (row.kind === "hunk" && landing === "firstLine") {
			// Just expanded: the first line row is the expansion's own signal.
			const first = this.rows.findIndex((r) => r.kind === "line" && r.hunk === row.hunk);
			const header = this.rows.findIndex((r) => r.kind === "hunk" && r.hunk === row.hunk);
			this.index = first >= 0 ? first : Math.max(0, header);
		} else {
			this.index = Math.min(this.index, Math.max(0, this.rows.length - 1));
		}
		this.syncSelection();
		this.rerender();
	}

	/** Space on a line row: arm a selection, select the lines, or drop it. */
	private cycleLineSelection() {
		const row = this.rows[this.index];
		if (!row || row.kind !== "line") {
			this.setMessage("Space selects lines: Enter expands a hunk, then put the cursor on a line.");
			return;
		}
		this.selection.cycle(row.hunk, row.lineIndex);
		this.setMessage(selectionMessage(this.selection));
		this.rerender();
	}

	/**
	 * The cursor is the selection's other end while it is being made, so this runs after
	 * a move: it extends the range to wherever the cursor landed, and drops the selection
	 * once it is no longer on one of that hunk's lines — another hunk, its header, a file
	 * — so the clamp in `move` can never hold the cursor inside a hunk it has already left.
	 */
	private syncSelection() {
		const hunk = this.selection.hunk;
		if (!hunk) return;
		const row = this.rows[this.index];
		if (!row || row.kind !== "line" || row.hunk !== hunk) { this.selection.clear(); return; }
		this.selection.extend(hunk, row.lineIndex);
	}

	/** Enter in a commit's diff: a comment under the cursor opens for editing. */
	private async enter() {
		const row = this.rows[this.index];
		if (row?.kind === "comment") { await this.editCommentRow(row); return; }
		this.cycleFold();
	}

	/** A comment row's words, rewritten in place; the lines it names are left alone. */
	private async editCommentRow(row: Extract<DiffRow, { kind: "comment" }>) {
		const label = row.hunk ? shortHunk(row.hunk) : row.file.path;
		if (!(await editCommentPrompt(this.ctx, this.comments, row.target, row.index, label))) return;
		this.invalidateBody();
		this.setMessage("Comment updated.");
		this.rerender();
	}

	private async comment() {
		const row = this.rows[this.index];
		if (!row) return;
		if (row.kind === "comment") { await this.editCommentRow(row); return; }
		const target = row.kind === "file" ? this.fTarget(row.file) : this.hTarget(row.file, row.hunk);
		const label = row.kind === "file" ? row.file.path : shortHunk(row.hunk);
		const text = await promptText(this.ctx, `Comment on ${label} (for the LLM):`);
		if (text === null) return;
		const t = text.trim();
		if (!t) return;
		const ref = this.selection.hunk ? lineRef(this.selection.hunk, this.selection.lines) : undefined;
		this.comments.add(target, t, ref);
		this.invalidateBody();
		this.setMessage(`Comment added to ${label}.`);
		this.rerender();
	}

	private removeComments() {
		const row = this.rows[this.index];
		if (!row) return;
		if (row.kind === "comment") {
			const { target, index } = row;
			this.comments.removeAt(target, index);
			// The row list shrinks with the comment, so rebuild it and put the cursor on
			// the comment that took its place, or back on what it annotated.
			this.invalidateBody();
			this.rows = this.flattenRows();
			this.index = Math.max(0, rowAfterCommentRemoval(this.rows, target, index));
			this.setMessage("Comment removed.");
			this.rerender();
			return;
		}
		const target = row.kind === "file" ? this.fTarget(row.file) : this.hTarget(row.file, row.hunk);
		const removed = this.comments.remove(target);
		if (removed) this.invalidateBody();
		this.setMessage(removed ? "Comments removed." : "No comments on this item.");
		this.rerender();
	}

	private async openInEditor() {
		const row = this.rows[this.index];
		if (!row) return;
		if (!this.worktreePath) { this.setMessage("No review worktree available."); return; }
		const path = row.file.path;
		const abs = resolve(this.worktreePath, path);
		const editorCmd = process.env.VISUAL || process.env.EDITOR;
		if (!editorCmd) { this.setMessage("No editor configured. Set $VISUAL or $EDITOR."); return; }

		// Check out the base for editing: the latest edit commit for this sha, or the sha itself.
		const base = this.editCommits.get(this.sha) ?? this.sha;
		await this.pi.exec("git", ["-C", this.worktreePath, "checkout", base]).catch(() => {});

		const [editor, ...args] = editorCmd.split(" ").filter(Boolean);
		const isHelix = basename(editor) === "hx";
		const target = isHelix && row.kind === "hunk" ? `${abs}:${firstChangedLine(row.hunk)}` : abs;

		this.tui.stop();
		process.stdout.write(`Launching external editor: ${editorCmd}\nPi will resume when the editor exits.\n`);
		try {
			await new Promise<number | null>((res) => {
				const child = spawn(editor, [...args, target], { stdio: "inherit", shell: process.platform === "win32" });
				child.on("error", () => res(null));
				child.on("close", (code) => res(code));
			});
		} finally {
			this.tui.start();
			this.tui.requestRender(true);
		}

		if (this.closed) return;
		// Commit the edit on the (detached) HEAD so it is durable and the worktree stays clean.
		await this.pi.exec("git", ["-C", this.worktreePath, "add", "--", path]);
		const commitRes = await this.pi.exec("git", ["-C", this.worktreePath, "commit", "-m", `pi-magit edit for ${this.sha.slice(0, 7)}`]);
		if (commitRes.code === 0) {
			const headRes = await this.pi.exec("git", ["-C", this.worktreePath, "rev-parse", "HEAD"]);
			this.editCommits.set(this.sha, headRes.stdout.trim());
			this.setMessage(`Captured edit to ${path}.`);
		} else {
			this.setMessage(`No changes to ${path}.`);
		}
		this.rerender();
	}

	private hasActionables(): boolean {
		if (this.rebaseDone) return true;
		if (this.editCommits.size > 0) return true;
		for (const entries of this.comments.store.values()) {
			if (entries.some((c) => isCommitReviewComment(c.text))) return true;
		}
		return false;
	}

	/* ---------------- squash selected commits (S) ---------------- */

	private selectedInRepo(): SelectedCommit[] {
		const out: SelectedCommit[] = [];
		for (const e of this.selected.values()) if (e.repo === this.cwd) out.push(e);
		return out;
	}

	private async git(args: string[]): Promise<{ code: number; stdout: string; stderr: string }> {
		return this.pi.exec('git', ['-C', this.cwd, ...args]);
	}

	private async squashSelected() {
		if (this.closed || this.mode !== 'list') return;
		if (this.comments.size > 0 || this.editCommits.size > 0 || this.rebaseDone) {
			this.setMessage('Pending review comments/edits — send them (q) or clear them before squashing.');
			return;
		}
		if (this.worktreePath && resolve(this.cwd) === resolve(this.worktreePath)) {
			this.setMessage('Squash is disabled in the review worktree — finish the rebase flow first.');
			return;
		}
		const sel = this.selectedInRepo();
		if (sel.length < 2) {
			this.setMessage(sel.length === 0 ? 'Select 2+ commits with space or s first.' : 'Select at least 2 commits to squash.');
			return;
		}
		if (this.selected.size !== sel.length) {
			this.setMessage('Selections span multiple repositories — squash only one repo at a time.');
			return;
		}
		const branchRes = await this.pi.exec('git', ['-C', this.cwd, 'rev-parse', '--abbrev-ref', 'HEAD']);
		const branch = branchRes.stdout.trim();
		if (!branch || branch === 'HEAD') {
			this.setMessage('Squash needs a named branch (detached HEAD).');
			return;
		}
		const op = await this.inProgressOp();
		if (op) { this.setMessage('A ' + op + ' is in progress — finish or abort it first.'); return; }
		const chain = await this.firstParentChain();
		if (!chain) { this.setMessage('Could not read commit history.'); return; }
		const pos = new Map<string, number>();
		chain.forEach((s, i) => pos.set(s, i));
		for (const e of sel) {
			if (!pos.has(e.sha)) {
				this.setMessage('Commit ' + e.short + ' is not on the first-parent history of HEAD — cannot squash it here.');
				return;
			}
		}
		const idxs = sel.map((e) => pos.get(e.sha)!);
		const minI = Math.min(...idxs);
		const maxI = Math.max(...idxs);
		const contiguous = maxI - minI + 1 === sel.length;
		const merges = await this.selectedMerges(sel);
		const oldest = [...sel].sort((a, b) => b.order - a.order)[0];
		const newest = [...sel].sort((a, b) => a.order - b.order)[0];
		const range = oldest.sha.slice(0, 7) + '..' + newest.sha.slice(0, 7);
		const warnMerge = merges.length ? '  Includes merge commit(s) ' + merges.map((m) => m.slice(0, 7)).join(', ') + ' — will hand off for careful handling.' : '';
		this.confirm('Squash ' + sel.length + ' commits (' + range + ') into one?' + warnMerge + ' (y/N)', () => {
			void this.proceedSquash(sel, branch, merges, contiguous);
		});
	}

	private async proceedSquash(sel: SelectedCommit[], branch: string, merges: string[], contiguous: boolean) {
		const msg = await this.editCommitMessage(this.squashDraft(sel));
		if (msg === null) { this.setMessage('Squash aborted — no message saved (selections kept).'); return; }
		if (contiguous && merges.length === 0) {
			try { await this.plumbingSquash(sel, branch, msg); }
			catch (e) { this.setMessage('Squash failed: ' + (e as Error).message); }
		} else {
			await this.handoverSquash(sel, branch, msg, merges);
		}
	}

	private squashDraft(sel: SelectedCommit[]): string {
		// oldest first (same ordering plumbingSquash uses)
		const sorted = [...sel].sort((a, b) => b.order - a.order);
		if (sorted.length === 0) return '';
		const oldest = sorted[0];
		const newest = sorted[sorted.length - 1];
		return (
			oldest.subject + '\n' +
			'\n' +
			'     Squash ' + sorted.length + ' selected commits:\n' +
			'     - ' + oldest.subject + '\n' +
			'     - ' + newest.subject + '\n'
		);
	}

	private async editCommitMessage(draft: string): Promise<string | null> {
		const editorCmd = process.env.VISUAL || process.env.EDITOR;
		if (!editorCmd) { this.setMessage('No editor configured. Set $VISUAL or $EDITOR.'); return null; }
		if (!patchDir) patchDir = mkdtempSync(join(tmpdir(), 'pi-magit-'));
		const f = join(patchDir, 'squash-msg-' + process.pid + '-' + Date.now() + '-' + Math.random().toString(36).slice(2) + '.txt');
		writeFileSync(f, draft, 'utf8');
		const [editor, ...args] = editorCmd.split(' ').filter(Boolean);
		this.tui.stop();
		process.stdout.write('Launching external editor: ' + editorCmd + '\nSquash message — save an empty buffer to abort. Pi will resume when the editor exits.\n');
		try {
			await new Promise<number | null>((res) => {
				const child = spawn(editor, [...args, f], { stdio: 'inherit', shell: process.platform === 'win32' });
				child.on('error', () => res(null));
				child.on('close', (code) => res(code));
			});
		} finally {
			this.tui.start();
			this.tui.requestRender(true);
		}
		if (this.closed) return null;
		const text = readFileSync(f, 'utf8').trim();
		return text.length ? text : null;
	}

	private async firstParentChain(): Promise<string[] | null> {
		const res = await this.pi.exec('git', ['-C', this.cwd, 'rev-list', '--first-parent', 'HEAD']);
		if (res.code !== 0 || !res.stdout.trim()) return null;
		return res.stdout.split('\n').filter(Boolean);
	}

	private async selectedMerges(sel: SelectedCommit[]): Promise<string[]> {
		const out: string[] = [];
		for (const e of sel) {
			const res = await this.pi.exec('git', ['-C', this.cwd, 'rev-list', '--parents', '-n', '1', e.sha]);
			if (res.code === 0 && res.stdout.trim().split(/\s+/).length > 2) out.push(e.sha);
		}
		return out;
	}

	private async inProgressOp(): Promise<string | null> {
		const dir = (await this.pi.exec('git', ['-C', this.cwd, 'rev-parse', '--absolute-git-dir'])).stdout.trim();
		if (!dir) return null;
		const markers: Array<[string, string]> = [
			['MERGE_HEAD', 'merge'], ['REBASE_HEAD', 'rebase'], ['CHERRY_PICK_HEAD', 'cherry-pick'],
			['REVERT_HEAD', 'revert'], ['BISECT_LOG', 'bisect'],
		];
		for (const [name, label] of markers) if (existsSync(join(dir, name))) return label;
		if (existsSync(join(dir, 'rebase-merge')) || existsSync(join(dir, 'rebase-apply'))) return 'rebase';
		return null;
	}

	// Pure-plumbing squash for a contiguous selected run: no checkout, no stash;
	// index and working tree are never touched. Runs only after the tree gate.
	private async plumbingSquash(sel: SelectedCommit[], branch: string, msg: string): Promise<void> {
		const sorted = [...sel].sort((a, b) => b.order - a.order); // oldest first
		const A = sorted[0];
		const Z = sorted[sorted.length - 1];
		const selSet = new Set(sel.map((e) => e.sha));
		const oldHead = (await this.git(['rev-parse', 'HEAD'])).stdout.trim();
		const parentOfA = (await this.git(['rev-parse', '--verify', '--quiet', A.sha + '^'])).stdout.trim();
		const range = parentOfA ? parentOfA + '..HEAD' : 'HEAD';
		const chain = (await this.git(['rev-list', '--first-parent', range])).stdout.split('\n').filter(Boolean);
		if (!chain.includes(Z.sha)) {
			throw new Error('selection drifted from the log — refresh and retry');
		}
		const mSha = await this.commitTree(Z.sha + '^{tree}', parentOfA ? [parentOfA] : [], msg);
		let cursor = mSha;
		for (const sha of [...chain].reverse()) {
			if (selSet.has(sha)) continue;
			cursor = await this.copyCommit(sha, cursor);
		}
		const oldTree = (await this.git(['rev-parse', oldHead + '^{tree}'])).stdout.trim();
		const newTree = (await this.git(['rev-parse', cursor + '^{tree}'])).stdout.trim();
		if (oldTree !== newTree) {
			throw new Error('internal tree mismatch — nothing was changed');
		}
		await this.git(['update-ref', 'refs/heads/' + branch, cursor]);
		for (const e of [...this.selected.values()]) {
			if (e.repo === this.cwd) this.selected.delete(this.pickKey(e.sha));
		}
		await this.reloadCommits();
		this.setMessage('Squashed ' + sel.length + ' commits into ' + cursor.slice(0, 7) + ' — ' + msg.split('\n')[0].trim());
	}

	private async commitTree(tree: string, parents: string[], message: string): Promise<string> {
		const res = await this.pi.exec('git', ['-C', this.cwd, 'commit-tree', tree, ...parents.flatMap((p) => ['-p', p]), '-m', message]);
		if (res.code !== 0) throw new Error('commit-tree failed: ' + ((res.stderr || res.stdout).trim() || 'exit ' + res.code));
		return res.stdout.trim();
	}

	// Re-create a preserved commit with the same tree/message/author but a new first parent.
	private async copyCommit(src: string, newFirstParent: string): Promise<string> {
		// Message is free-form, so fetch it apart from the fixed metadata fields
		// (single-line, tab-delimited — pi.exec strips control-char separators
		// from output, so 0x1F delimiters would collapse the fields).
		const msgRes = await this.pi.exec('git', ['-C', this.cwd, 'log', '-1', '--format=%B', src]);
		const metaRes = await this.pi.exec('git', ['-C', this.cwd, 'log', '-1', '--format=%an\t%ae\t%aI\t%cn\t%ce\t%cI', src]);
		const message = msgRes.stdout;
		const p = metaRes.stdout.split('\t').map((s) => s.trim());
		const extra = (await this.pi.exec('git', ['-C', this.cwd, 'rev-list', '--parents', '-n', '1', src])).stdout.trim().split(/\s+/).slice(2);
		const env: NodeJS.ProcessEnv = { ...process.env };
		if (p.length >= 6) {
			env.GIT_AUTHOR_NAME = p[0]; env.GIT_AUTHOR_EMAIL = p[1]; env.GIT_AUTHOR_DATE = p[2];
			env.GIT_COMMITTER_NAME = p[3]; env.GIT_COMMITTER_EMAIL = p[4]; env.GIT_COMMITTER_DATE = p[5];
		}
		const res = await this.execGitEnv(['commit-tree', src + '^{tree}', '-p', newFirstParent, ...extra.flatMap((x) => ['-p', x]), '-m', message], env);
		if (res.code !== 0) throw new Error('commit-tree (preserve) failed: ' + ((res.stderr || res.stdout).trim() || 'exit ' + res.code));
		return res.stdout.trim();
	}

	private execGitEnv(args: string[], env: NodeJS.ProcessEnv): Promise<{ code: number | null; stdout: string; stderr: string }> {
		return new Promise((res) => {
			const child = spawn('git', args, { cwd: this.cwd, env, stdio: ['ignore', 'pipe', 'pipe'] });
			let stdout = ''; let stderr = '';
			child.stdout.on('data', (d) => (stdout += d));
			child.stderr.on('data', (d) => (stderr += d));
			child.on('error', () => res({ code: null, stdout, stderr }));
			child.on('close', (code) => res({ code, stdout, stderr }));
		});
	}

	private async handoverSquash(sel: SelectedCommit[], branch: string, msg: string, merges: string[]) {
		const safe = branchNameFor(branch).slice('pi-magit/'.length);
		const scratch = 'pi-magit-squash/' + safe;
		let wt: string;
		try {
			wt = await createBranchWorktree(this.pi, this.cwd, scratch);
		} catch (e) {
			this.setMessage('Could not create squash worktree: ' + (e as Error).message);
			return;
		}
		const headSha = (await this.git(['rev-parse', 'HEAD'])).stdout.trim();
		this.squashMessage = this.buildSquashHandover(sel, branch, headSha, wt, scratch, msg, merges);
		await this.quit('now');
	}

	private buildSquashHandover(sel: SelectedCommit[], branch: string, headSha: string, wt: string, scratch: string, msg: string, merges: string[]): string {
		const sorted = [...sel].sort((a, b) => b.order - a.order);
		const selLines = sorted.map((e, i) => {
			const tag = i === 0 ? '   ← oldest selected (slot where M lands)' : i === sorted.length - 1 ? '   ← newest selected' : '';
			return '  ' + e.sha + '  ' + e.subject + tag;
		}).join('\n');
		const warn = merges.length
			? '\nWARNING: the selection includes merge commit(s): ' + merges.map((m) => m.slice(0, 7)).join(', ') +
			'. Rebase would linearize them; squash to best match intent — the final tree gate is the judge.\n'
			: '';
		const msgBlock = msg.split('\n').map((l) => '      ' + l).join('\n');
		return [
			'pi-magit: squash selected commits on ' + branch + ' into one commit.',
			'',
			'Work ONLY in the scratch worktree (a disposable copy of ' + branch + ' at ' + headSha + '):',
			'  worktree: ' + wt + '   (run every git command with -C ' + wt + ')',
			'  scratch branch: ' + scratch,
			'  ' + branch + ' in the main repo is the BACKUP — leave it UNTOUCHED until the final gate passes.',
			warn,
			'Selection, oldest first — these collapse into ONE commit at the BOTTOM of the selection',
			'(the slot of the oldest selected commit); every non-selected commit keeps its original',
			'order and content ABOVE it:',
			'',
			selLines,
			'',
			'Example (A and C selected; B and D kept):        Before → After',
			'                                                     D        D       (kept)',
			'                                                     C        M       (A+C squashed)',
			'                                                     B        B       (kept)',
			'                                                     A    →   (base)',
			'                                                     (base)',
			'',
			'Goal history on ' + scratch + ': base → M → B → D, with the FINAL TREE identical to the current ' + branch + ' tip.',
			'',
			'1. Rewrite the scratch branch in the worktree with:',
			'     git -C ' + wt + ' rebase -i ' + sorted[0].sha + '^',
			'   (if that fails with “unknown revision”, the oldest selected commit is the root — retry with --root).',
			'   Build the todo yourself: the selected commits collapse into M (first selected = pick,',
			'   the rest = squash); every non-selected commit stays as pick in its original relative',
			'   order. Reorder the todo so M’s pick/squash group sits FIRST (bottom of the range).',
			'2. M’s commit message — use exactly this text (e.g. GIT_EDITOR writing it and exiting):',
			'',
			msgBlock,
			'',
			'3. Conflicts during the rewrite are expected — resolve them in the worktree however you',
			'   see fit (edit / merge tools / ours-theirs). Resolution only affects the scratch branch.',
			'4. Gate — the ONLY abort test: the scratch branch final tree must equal ' + branch + ' final tree:',
			'     git -C ' + wt + ' diff --stat ' + branch + ' HEAD',
			'   Empty → proceed. NOT empty → STOP: leave ' + branch + ' alone, report the drift diff,',
			'   then clean up from the main repo:  git worktree remove --force ' + wt + '   and   git branch -D ' + scratch + '.',
			'5. Finalize (three commands from the main repo ' + this.cwd + '):',
			'     NEW=$(git -C ' + wt + ' rev-parse HEAD)',
			'     git -C ' + this.cwd + ' update-ref refs/heads/' + branch + ' $NEW',
			'     git -C ' + this.cwd + ' log --oneline -12   (verify: base → M → preserved commits)',
			'     git -C ' + this.cwd + ' status --porcelain   (must be unchanged)',
			'   Then remove the scratch:',
			'     git -C ' + this.cwd + ' branch -D ' + scratch,
			'     git -C ' + this.cwd + ' worktree remove --force ' + wt,
			'   Report the new commit and the preserved set.',
			'',
			'Hard rules: never run git in the main repo except the finalize/cleanup commands above;',
			'never push/fetch; ' + branch + ' moves exactly once (step 5); keep the scratch until step 5 passes.',
		].join('\n');
	}
	private async quit(mode: "now" | "queue" | "none") {
		if (this.closed) return;
		this.closed = true;
		const keepWorktree = mode !== 'none' && this.hasActionables();
		const summary = mode === 'none' ? null : (this.squashMessage ?? this.buildCommentSummary());
		if (this.worktreePath && !keepWorktree) {
			await removeBranchWorktree(this.pi, this.worktreeRepo, this.worktreePath, this.branchName, true, false);
			this.worktreePath = null;
		}
		this.done({ summary, mode });
	}

	/**
	 * Quit handler for q/Q. When there are actionable comments (or edit
	 * commits) and a review worktree exists, start a comment-driven interactive
	 * rebase instead of just dumping instructions: generate the todo, spawn the
	 * rebase, pause at the first stop, then hand off to the rebase harness.
	 */
	private async quitWithRebase(mode: "now" | "queue") {
		if (this.closed) return;
		// Fall back to the legacy text dump when there is nothing actionable to
		// apply, or no worktree to rewrite in.
		if (!this.worktreePath || !this.hasActionables() || this.rebaseDone) {
			return this.quit(mode);
		}
		const stops = buildRebaseStops(this.commits, this.comments.store, this.editCommits);
		if (stops.length === 0) return this.quit(mode);

		const pr: PendingRebase = {
			worktreePath: this.worktreePath,
			worktreeRepo: this.worktreeRepo,
			branchName: this.branchName,
			baseBranch: this.baseBranch,
			stops,
			stopIndex: 0,
			comments: this.comments.store,
			done: false,
			submodulePath: this.parentRepo ? relative(this.parentRepo, this.cwd) : null,
			superproject: this.parentRepo,
			atConflict: false,
		};
		this.setMessage(`Starting rebase with ${stops.length} stop(s)…`);
		const res = await spawnCommentRebase(this.pi, pr);
		if (!res.ok) {
			this.setMessage(`Could not start rebase: ${res.error}`);
			return;
		}
		pendingRebase = pr;
		activateRebaseTools(this.pi);
		// Keep the worktree (the rebase lives there); close the review overlay and
		// let openLog open the stop harness.
		this.closed = true;
		this.worktreePath = null; // ownership moved to pendingRebase
		this.done({ summary: null, mode: "none", rebaseStarted: true });
	}

	private buildCommentSummary(): string | null {
		if (!this.rebaseDone && this.comments.size === 0 && this.editCommits.size === 0 && this.selected.size === 0) return null;
		const bySha = new Map<string, { short: string; subject: string; action: string[]; notes: string[] }>();
		const lookup = (sha: string) => this.commits.find((c) => c.sha === sha);
		for (const key of this.comments.store.keys()) {
			const parts = key.split("\u0000");
			const sha = parts[0];
			const kind = parts[1];
			const path = parts[2];
			const header = parts[3];
			let e = bySha.get(sha);
			if (!e) {
				const c = lookup(sha);
				e = { short: c?.short ?? sha.slice(0, 7), subject: c?.subject ?? "", action: [], notes: [] };
				bySha.set(sha, e);
			}
			const isFile = kind === "F";
			const target: CommentTarget = { key, path, header: isFile ? undefined : header, indent: isFile ? 2 : 3 };
			const { action, review } = this.comments.split(target);
			// fileTextStep 1: a file-level comment here indents one step less than a
			// hunk's, as it always has.
			this.comments.appendSummary(e.action, 1, false, target, action, 1);
			this.comments.appendSummary(e.notes, 1, false, target, review, 1);
		}
		const actionParts: string[] = [];
		const noteParts: string[] = [];
		for (const c of this.commits) {
			const e = bySha.get(c.sha);
			const editSha = this.editCommits.get(c.sha);
			const hasAction = (e && e.action.length > 0) || !!editSha;
			if (hasAction) {
				const short = e?.short ?? c.short;
				const subject = e?.subject ?? c.subject;
				actionParts.push("", `Commit ${short} "${subject}":`);
				if (editSha) {
					actionParts.push(`  Amend this commit with the edit commit ${editSha.slice(0, 7)}:`, `    git checkout ${editSha} -- .`);
				}
				if (e && e.action.length) actionParts.push(...e.action);
			}
			if (e && e.notes.length) noteParts.push("", `Commit ${e.short} "${e.subject}":`, ...e.notes);
		}
		const out: string[] = [];
		out.push(...this.buildSelectionLines());
		if (this.rebaseDone) {
			if (out.length) out.push("");
			const from = this.rebaseFromSha ? this.rebaseFromSha.slice(0, 7) : "?";
			out.push("Interactive rebase performed (from " + from + ") on branch \"" + this.branchName + "\".");
			out.push(
				"To apply the rebased history to \"" + this.baseBranch + "\":",
				"  git -C " + this.worktreeRepo + " checkout " + this.baseBranch,
				"  git -C " + this.worktreeRepo + " reset --hard " + this.branchName,
			);
		}
		if (actionParts.length) {
			if (out.length) out.push("");
			const header = [`Rewrite history on branch "${this.branchName}" (the original branch "${this.baseBranch}" is left untouched).`];
			if (this.worktreePath) header.push(`Work in the worktree at: ${this.worktreePath}`);
			header.push(
				"Use `git rebase -i` marking each target commit as \"edit\"; after applying changes run:",
				"  git add -A",
				"  git commit --amend --no-edit   (keep the original commit message)",
				"  git rebase --continue",
			);
			if (this.worktreePath) header.push(`When the rebase is fully complete (clean worktree), remove it: git worktree remove ${this.worktreePath}`);
			out.push(...header, "", "Changes:", ...actionParts);
		}
		if (noteParts.length) {
			if (out.length) out.push("");
			out.push(HunkComments.reviewHeading("commits"), ...noteParts);
		}
		return out.join("\n");
	}

	/** Selected commits, grouped by repository and ordered oldest-first within each. */
	private buildSelectionLines(): string[] {
		if (this.selected.size === 0) return [];
		const byRepo = new Map<string, SelectedCommit[]>();
		for (const e of this.selected.values()) {
			const list = byRepo.get(e.repo);
			if (list) list.push(e);
			else byRepo.set(e.repo, [e]);
		}
		const out = [`Selected commits (${this.selected.size}), oldest first:`];
		for (const [repo, list] of byRepo) {
			list.sort((a, b) => b.order - a.order);
			out.push("", `Repository: ${repo}`);
			for (const e of list) out.push(`  ${e.sha}  ${e.subject}`);
		}
		return out;
	}

	private setMessage(m: string) {
		this.message = m;
		this.rerender();
	}

	private rerender() {
		if (!this.closed) this.tui.requestRender();
	}
}

/* ------------------------------------------------------------------ */
/* Public API: review a patch without a repository                     */
/* ------------------------------------------------------------------ */

/*
 * The pure core of the reviewHunks overlay. It is at module level for two
 * reasons: a row's height and the lines it renders then come from one place, so
 * they cannot drift apart, and both are reachable from a test — the overlay
 * itself needs a terminal, but the arithmetic that decides what it draws does
 * not.
 *
 * That arithmetic is the point. The overlay opens every hunk (a review reads
 * hunks, where magit's buffers scan them folded), so a patch of any size is one
 * row per diff line; the terminal re-renders the focused component every frame,
 * and while the write gate waits the transcript above it is still animating. A
 * body built in full and then sliced to the window therefore re-renders the
 * whole patch at frame rate. `reviewRowHeight` exists so the window can be found
 * from `O(rows)` addition instead.
 */

/**
 * The reviewHunks overlay's height budget: it may take at most this fraction of
 * the terminal's rows. The overlay draws in the editor area under whatever else
 * is on screen, and a frame that spans from the transcript to the status line is
 * what makes it flicker while the transcript animates; a modest frame is also
 * easier to read against a moving background. `REVIEW_MIN_LINES` keeps the cap
 * from squeezing the window to nothing on a short terminal, where a small
 * overlay is still the best available.
 */
const REVIEW_HEIGHT_FRACTION = 0.6;
const REVIEW_MIN_LINES = 12;

/**
 * The rows that intersect the viewport starting at line `top` and `viewport`
 * lines tall, given each row's height in lines: `first` and `last` (exclusive)
 * bound the rows to draw, `skip` is how many of `first`'s lines fall above
 * `top`, and `padding` the blank lines to append when the rows end before the
 * viewport is full.
 *
 * Drawing `[first, last)` minus `first`'s first `skip` lines, then `padding`
 * blanks, shows exactly the lines that slicing a body built in full to
 * `[top, top + viewport)` would have shown — the visible result of the old
 * whole-body render, at `O(rows)` arithmetic plus `O(viewport)` drawing instead
 * of `O(patch)` drawing per frame. Heights of 0 are stepped over, so a body
 * block that is absent (the overlay's no-hunks message) can keep a slot in the
 * list and the callers keep one index space.
 */
export function reviewRowWindow(
	heights: number[],
	top: number,
	viewport: number,
): { first: number; last: number; skip: number; padding: number } {
	if (viewport <= 0) return { first: 0, last: 0, skip: 0, padding: 0 };
	// The row containing line `top`, and the line it starts at. `top` may sit in
	// the middle of a row: the overlay keeps a selected row whole in view by
	// scrolling to its start, but the clamp at the end of the body can land inside
	// one, and so can a selection taller than the viewport.
	let first = heights.length;
	let start = 0;
	for (let i = 0; i < heights.length; i++) {
		if (start + heights[i] > top) { first = i; break; }
		start += heights[i];
	}
	const skip = first < heights.length ? Math.max(0, top - start) : 0;
	// Then forward until the window is full. The last row may overshoot it, as the
	// slice did; the caller draws what fits.
	let filled = 0;
	let last = first;
	while (last < heights.length && filled < viewport) {
		filled += heights[last] - (last === first ? skip : 0);
		last++;
	}
	return { first, last, skip, padding: Math.max(0, viewport - filled) };
}

/** What one review row is rendered against: the shared pieces plus its position. */
export interface ReviewRowRender {
	theme: any;
	comments: HunkComments;
	selected: boolean;
	width: number;
	/** The lines space has selected in this hunk, when the review has a selection. */
	selection?: LineSelection;
	/** The hunk whose header row the cursor is on: all of it is shaded like a selected line. */
	selectedHunk?: Hunk | null;
}

/**
 * The rows of a parsed patch: one per file, then — for an expanded file — one
 * per hunk, then — for an expanded hunk — one per diff line. A folded hunk with
 * `showPreview` stays a single row and carries its preview with it.
 */
export function reviewRows(files: FileNode[], comments?: HunkComments): DiffRow[] {
	const rows: DiffRow[] = [];
	const count = (target: CommentTarget) => comments?.count(target) ?? 0;
	for (const file of files) {
		rows.push({ kind: "file", file });
		const ft = fileTarget(file);
		for (let i = 0; i < count(ft); i++) rows.push({ kind: "comment", file, target: ft, index: i });
		if (!file.expanded || file.fileLevelOnly) continue;
		for (const hunk of file.hunks) {
			rows.push({ kind: "hunk", file, hunk });
			const ht = hunkTarget(file, hunk);
			for (let i = 0; i < count(ht); i++) rows.push({ kind: "comment", file, hunk, target: ht, index: i });
			if (!hunk.expanded) continue;
			for (let i = 0; i < hunk.lines.length; i++) rows.push({ kind: "line", file, hunk, lineIndex: i });
		}
	}
	return rows;
}

/** A review row's comment target: the row's own file or hunk, or the one a comment annotates. */
function reviewTargetOf(row: DiffRow): CommentTarget {
	if (row.kind === "comment") return row.target;
	return row.kind === "file" ? fileTarget(row.file) : hunkTarget(row.file, row.hunk);
}

/**
 * One review row's lines: its header, its comments and — for a folded hunk with
 * a preview — the preview's lines and, when it is longer than that, the
 * `… n more lines` line. This and `reviewRowHeight` must agree line for line;
 * the overlay decides what to draw from the height alone, so a disagreement
 * would show as a wrong window rather than as a broken row, and the pair is
 * pinned together by a test.
 */
export function reviewRowLines(row: DiffRow, r: ReviewRowRender): string[] {
	const inHunk = r.selectedHunk != null && rowHunk(row) === r.selectedHunk;
	if (row.kind === "comment") {
		const line = r.comments.line(row.target, row.index, r.width, r.selected);
		return [inHunk ? lineText(line, { cursor: true, marked: false }, r.theme) : line];
	}
	const lines = [reviewRowHeader(row, r, inHunk)];
	if (row.kind === "hunk") {
		const h = row.hunk;
		if (!h.expanded && h.showPreview) {
			const max = MAX_HUNK_LINES;
			for (let li = 0; li < h.lines.length && li < max; li++) {
				lines.push(truncateToWidth("  ".repeat(2) + lineText(reviewDiffColor(r.theme, h.lines[li]), { cursor: inHunk, marked: false }, r.theme), r.width));
			}
			if (h.lines.length > max) {
				lines.push(truncateToWidth("  ".repeat(2) + lineText(r.theme.fg("dim", `… ${h.lines.length - max} more lines (space to unfold)`), { cursor: inHunk, marked: false }, r.theme), r.width));
			}
		}
	}
	return lines;
}

/**
 * The height of one review row, in lines, without rendering it: `1` for the row
 * itself, one per comment, and for a folded hunk with a preview the preview's
 * lines (capped at `MAX_HUNK_LINES`) plus at most one `… n more lines` line. The
 * same count as `reviewRowLines(row, r).length`, by construction.
 */
export function reviewRowHeight(row: DiffRow, comments: HunkComments): number {
	if (row.kind === "line" || row.kind === "comment") return 1; // itself and nothing under it
	let height = 1;
	if (row.kind === "hunk" && !row.hunk.expanded && row.hunk.showPreview) {
		height += Math.min(row.hunk.lines.length, MAX_HUNK_LINES);
		if (row.hunk.lines.length > MAX_HUNK_LINES) height += 1;
	}
	return height;
}

/** One review row's own line: its marker, its label and its `✎ n` mark. */
function reviewRowHeader(row: DiffRow, r: ReviewRowRender, inHunk: boolean): string {
	const pad = (n: number) => "  ".repeat(n);
	const selected = r.selected;
	if (row.kind === "file") {
		const f = row.file;
		const extra = f.fileLevelOnly ? r.theme.fg("dim", ` (${f.fileLevelOnly})`) : "";
		const text = r.theme.fg("accent", f.path) + extra + r.comments.mark(reviewTargetOf(row));
		return truncateToWidth(pad(0) + (selected ? "▶ " : "  ") + (selected ? r.theme.fg("accent", text) : text), r.width);
	}
	if (row.kind === "hunk") {
		const hdr = row.hunk.header;
		// The whole hunk is shown as selected, so the cursor's row and the rest of
		// the hunk share the look.
		const text = selected || inHunk ? r.theme.fg("accent", r.theme.bold(hdr)) : hdr;
		return truncateToWidth(
			pad(1) + (selected ? "▶ " : "  ") +
				lineText(text, { cursor: selected || inHunk, marked: false }, r.theme) +
				r.comments.mark(reviewTargetOf(row)),
			r.width,
		);
	}
	if (row.kind !== "line") return ""; // a comment row is rendered by `reviewRowLines` itself
	const text = reviewDiffColor(r.theme, row.hunk.lines[row.lineIndex] ?? "");
	// Like a preview line: preview indent, no marker slot, and the selection as a
	// background over the text alone so the indent stays unlit.
	return truncateToWidth(pad(2) + lineText(text, { cursor: selected || inHunk, marked: r.selection?.has(row.hunk, row.lineIndex) ?? false }, r.theme), r.width);
}

function reviewDiffColor(theme: any, line: string): string {
	if (line.startsWith("+")) return theme.fg("toolDiffAdded", line);
	if (line.startsWith("-")) return theme.fg("toolDiffRemoved", line);
	if (line.startsWith("\\")) return theme.fg("dim", line);
	return theme.fg("toolDiffContext", line);
}

/**
 * A review-only buffer over a single patch, for a caller that has a diff but no
 * repository to act on (the write gate's proposed change). Deliberately smaller
 * than the magit buffers: one implicit section, no staging, no discard, no
 * commit selection, no conflict handling — the hunks are there to be commented
 * on. It touches no command-context member, so a `tool_call` handler with a
 * plain ExtensionContext can open it.
 */
class HunkReviewComponent {
	private tui: any;
	private theme: any;
	private done: (result: { summary: string | null; comments: number }) => void;
	private ctx: any;
	private title: string;
	private subject: string;
	private emptyMessage: string;
	private files: FileNode[];
	private comments: HunkComments;
	private selection = new LineSelection();
	private rows: DiffRow[];
	private index = 0;
	private scroll = 0;
	private message = "";
	private closed = false;

	constructor(opts: {
		tui: any;
		theme: any;
		ctx: any;
		title: string;
		subject: string;
		emptyMessage: string;
		files: FileNode[];
		done: (result: { summary: string | null; comments: number }) => void;
	}) {
		this.tui = opts.tui;
		this.theme = opts.theme;
		this.ctx = opts.ctx;
		this.title = opts.title;
		this.subject = opts.subject;
		this.emptyMessage = opts.emptyMessage;
		this.files = opts.files;
		this.done = opts.done;
		this.comments = new HunkComments(opts.theme);
		this.rows = reviewRows(this.files, this.comments);
	}

	/* ---------------- rendering ---------------- */

	render(width: number): string[] {
		const t = this.theme;
		const head = [
			truncateToWidth(t.bold(this.title), width),
			// Enter stays "send" here, so editing a comment is `c` alone.
			...hintLines("j/k move · ←/→ tree · space select/expand · Tab close · c comment / edit · x remove · Enter/q send · Esc cancel", width)
				.map((l) => truncateToWidth(t.fg("dim", l), width)),
			"",
		];
		const termRows = this.tui.terminal?.rows ?? 40;
		const cap = Math.max(REVIEW_MIN_LINES, Math.floor(termRows * REVIEW_HEIGHT_FRACTION));
		const total = Math.max(REVIEW_MIN_LINES, Math.min(termRows - 4, cap));
		const viewport = Math.max(6, total - head.length - 1);
		// Binary, mode-only and rename patches parse to file rows with no hunks:
		// there is nothing to comment on line by line, so say so above the rows
		// rather than leaving a bare path with no explanation. It goes in as a body
		// block of its own, so the window search below sees one uniform list of
		// heights and one index space (block 0 is the message, block i + 1 is row i).
		const preamble = this.files.every((f) => f.hunks.length === 0)
			? [truncateToWidth(t.fg("dim", this.emptyMessage), width)]
			: [];
		const rowHeights = this.rows.map((row) => reviewRowHeight(row, this.comments));
		const rowStart: number[] = new Array(rowHeights.length);
		let bodyLines = preamble.length;
		for (let i = 0; i < rowHeights.length; i++) {
			rowStart[i] = bodyLines;
			bodyLines += rowHeights[i];
		}
		// keep the selected row visible
		const selectedLine = this.index >= 0 && this.index < rowStart.length ? rowStart[this.index] : 0;
		let top = this.scroll;
		if (selectedLine < top) top = selectedLine;
		else if (selectedLine >= top + viewport) top = selectedLine - viewport + 1;
		if (top < 0) top = 0;
		this.scroll = Math.min(top, Math.max(0, bodyLines - viewport));
		// Only the rows the window reaches are rendered; the rest are heights.
		const win = reviewRowWindow([preamble.length, ...rowHeights], this.scroll, viewport);
		const current = this.selectedHunk();
		const window: string[] = [];
		for (let b = win.first; b < win.last && window.length < viewport; b++) {
			const lines = b === 0
				? preamble
				: reviewRowLines(this.rows[b - 1], { theme: t, comments: this.comments, selected: b - 1 === this.index, width, selection: this.selection, selectedHunk: current });
			for (let i = b === win.first ? win.skip : 0; i < lines.length && window.length < viewport; i++) {
				window.push(lines[i]);
			}
		}
		for (let i = 0; i < win.padding && window.length < viewport; i++) window.push("");
		const foot = truncateToWidth(this.message ? t.fg("warning", this.message) : "", width);
		return [...head, ...window, foot];
	}

	/* ---------------- input ---------------- */

	handleInput(data: string): void {
		const key = parseKey(data);
		const k = key === undefined ? undefined : normalizeBinding(key);
		if (k === "down" || k === "j") this.move(1);
		else if (k === "up" || k === "k") this.move(-1);
		else if (k === "tab") this.fold();
		else if (k === "left" || k === "right") this.treeStep(k);
		else if (k === "space") this.markOrExpand();
		else if (k === "c") { void this.comment(); }
		else if (k === "x") this.removeComments();
		else if (k === "enter" || k === "q") this.finish();
		else if (k === "escape") this.cancel();
	}

	private move(d: number) {
		const n = this.rows.length;
		if (n === 0) return;
		const next = (this.index + d + n) % n;
		// ↑/↓ are held inside the hunk while a selection exists: the selection is
		// about this change, and walking out of it would leave it behind.
		const range = this.selection.hunk ? lineRowRange(this.rows, this.selection.hunk) : undefined;
		this.index = range ? Math.min(range.last, Math.max(range.first, next)) : next;
		this.syncSelection();
		this.rerender();
	}

	/** ←/→ : walk the tree (line → hunk → file, and back), opening what it enters. */
	private treeStep(dir: "left" | "right") {
		const step = treeWalk(this.rows, this.index, dir);
		if (step.open) step.open.expanded = true;
		if (step.expandHunk) toggleHunkExpanded(step.expandHunk);
		if (step.open || step.expandHunk) this.rows = reviewRows(this.files, this.comments);
		this.index = Math.min(step.index, Math.max(0, this.rows.length - 1));
		this.rerender();
	}

	/** Space on a line row: arm a selection, select the lines, or drop it. */
	private cycleLineSelection() {
		const row = this.rows[this.index];
		if (!row || row.kind !== "line") return;
		this.selection.cycle(row.hunk, row.lineIndex);
		this.setMessage(selectionMessage(this.selection));
		this.rerender();
	}

	/** Space: select lines at the cursor; anywhere else it still expands. */
	private markOrExpand() {
		const row = this.rows[this.index];
		if (row?.kind === "line") {
			this.cycleLineSelection();
			return;
		}
		this.expand();
	}

	/**
	 * The cursor is the selection's other end while it is being made, so this runs after
	 * a move: it extends the range to wherever the cursor landed, and drops the selection
	 * once it is no longer on one of that hunk's lines — another hunk, its header, a file
	 * — so the clamp in `move` can never hold the cursor inside a hunk it has already left.
	 */
	private syncSelection() {
		const hunk = this.selection.hunk;
		if (!hunk) return;
		const row = this.rows[this.index];
		if (!row || row.kind !== "line" || row.hunk !== hunk) { this.selection.clear(); return; }
		this.selection.extend(hunk, row.lineIndex);
	}

	/** Tab: open/close a file or hunk — fold it away entirely, header alone. */
	private fold() {
		const row = this.rows[this.index];
		if (!row) return;
		if (row.kind === "file") row.file.expanded = !row.file.expanded;
		else if (row.kind === "hunk") toggleHunkOpen(row.hunk);
		else return; // a comment has nothing to fold: ← steps out to what it annotates
		this.afterToggle(row);
	}

	/**
	 * space: compact ↔ expanded — the buffers' Enter, which here is "send".
	 * Expanding lands the cursor on the hunk's first line row.
	 */
	private expand() {
		const row = this.rows[this.index];
		if (!row) return;
		if (row.kind === "comment") return; // nothing to expand on a comment row
		if (row.kind === "file") {
			// Files are single-axis: only `expanded`, so this key toggles them too.
			row.file.expanded = !row.file.expanded;
		} else if (row.kind === "hunk") {
			const expanded = toggleHunkExpanded(row.hunk);
			this.afterToggle(row, expanded ? "firstLine" : "stay");
			return;
		} else {
			// A line row's hunk is expanded, so this folds back to compact.
			toggleHunkExpanded(row.hunk);
		}
		this.afterToggle(row);
	}

	private afterToggle(row: DiffRow, landing: "stay" | "firstLine" = "stay") {
		this.rows = reviewRows(this.files, this.comments);
		if (row.kind === "line") {
			// The row itself is gone; its hunk's header is the nearest landmark.
			this.index = Math.max(0, this.rows.findIndex((r) => r.kind === "hunk" && r.hunk === row.hunk));
		} else if (row.kind === "hunk" && landing === "firstLine") {
			// Just expanded: the first line row is the expansion's own signal.
			const first = this.rows.findIndex((r) => r.kind === "line" && r.hunk === row.hunk);
			const header = this.rows.findIndex((r) => r.kind === "hunk" && r.hunk === row.hunk);
			this.index = first >= 0 ? first : Math.max(0, header);
		} else {
			this.index = Math.min(this.index, Math.max(0, this.rows.length - 1));
		}
		this.syncSelection();
		this.rerender();
	}

	/**
	 * Comment on the selected file or hunk through the shared text prompt. No
	 * prefix key and no prefix convention: a comment is a comment to the agent,
	 * and whether it lands in the actionable section follows from its wording via
	 * the same classifier magit uses.
	 */
	private async comment() {
		const row = this.rows[this.index];
		if (!row) return;
		if (row.kind === "comment") {
			const label = row.hunk ? shortHunk(row.hunk) : row.file.path;
			if (await editCommentPrompt(this.ctx, this.comments, row.target, row.index, label)) this.setMessage("Comment updated.");
			return;
		}
		const target = reviewTargetOf(row);
		const label = row.kind === "file" ? row.file.path : shortHunk(row.hunk);
		const text = await promptText(this.ctx, `Comment on ${label} (for the LLM):`);
		if (text === null) return;
		const t = text.trim();
		if (!t) return;
		const ref = this.selection.hunk ? lineRef(this.selection.hunk, this.selection.lines) : undefined;
		this.comments.add(target, t, ref);
		this.setMessage(`Comment added to ${label}.`);
	}

	private removeComments() {
		const row = this.rows[this.index];
		if (!row) return;
		if (row.kind === "comment") {
			const { target, index } = row;
			this.comments.removeAt(target, index);
			// The row list shrinks with the comment, so rebuild it and put the cursor on
			// the comment that took its place, or back on what it annotated.
			this.rows = reviewRows(this.files, this.comments);
			this.index = Math.max(0, rowAfterCommentRemoval(this.rows, target, index));
			this.setMessage("Comment removed.");
			return;
		}
		const removed = this.comments.remove(reviewTargetOf(row));
		this.setMessage(removed ? "Comments removed." : "No comments on this item.");
	}

	/** Enter/q: send. A null summary when nothing was written, like the buffers. */
	private finish() {
		if (this.closed) return;
		this.closed = true;
		this.done({
			summary: this.comments.buildSummary(diffTargets(this.files), this.subject),
			comments: this.comments.size,
		});
	}

	/** Esc: leave without sending, whatever was written. */
	private cancel() {
		if (this.closed) return;
		this.closed = true;
		this.done({ summary: null, comments: 0 });
	}

	/** The hunk whose header row the cursor is on: all of it is shown as selected. */
	private selectedHunk(): Hunk | null {
		const row = this.rows[this.index];
		return row?.kind === "hunk" ? row.hunk : null;
	}

	private rerender() {
		if (!this.closed) this.tui.requestRender();
	}

	private setMessage(m: string) {
		this.message = m;
		this.rerender();
	}

	invalidate(): void { }
}

/**
 * Open a review-only overlay over a patch and return the comment summary for
 * the caller to hand to the model.
 *
 * This is the public seam for a caller that has a diff but no repository to act
 * on — the write gate's not-yet-applied change. The hunks are annotated with the
 * same machinery, and the same wording, as the magit buffers (a `CH:`/`CHANGE:`
 * comment lands in the summary's actionable section, via the shared classifier),
 * but nothing is staged, discarded or rewritten, no section/staging/conflict
 * state is rendered, and no command-context member beyond `ctx.mode` and
 * `ctx.ui.custom` is touched, so a `tool_call` handler with a plain
 * ExtensionContext can call this.
 *
 * Fails soft: returns null — never throws — without a TUI (`ctx.mode !== "tui"`
 * or no `ctx.ui`), for an empty or unparseable patch, when the overlay is
 * cancelled (Esc), and when nothing was written.
 */
export async function reviewHunks(opts: {
	ctx: ExtensionContext;
	title: string;
	patch: string;
	/**
	 * Names the reviewed diff in the "Review comments on …:" heading, e.g.
	 * "the proposed change". Defaults to the working-tree wording.
	 */
	subject?: string;
	/** Shown above the rows when the patch has no hunks (binary, rename, mode-only). */
	emptyMessage?: string;
}): Promise<{ summary: string; comments: number } | null> {
	try {
		const ctx = opts.ctx;
		if (!ctx || ctx.mode !== "tui" || !ctx.ui || typeof ctx.ui.custom !== "function") return null;
		// No staged/unstaged split here: `section` only tags the file nodes and the
		// internal hunk keys, and nothing in this overlay changes git state.
		const files = openAllHunks(parseDiff(opts.patch, "unstaged"));
		if (files.length === 0) return null; // empty or unparseable: nothing to review
		const result = await ctx.ui.custom<{ summary: string | null; comments: number }>((tui, theme, _kb, done) => {
			return new HunkReviewComponent({
				tui,
				theme,
				ctx,
				title: opts.title,
				subject: opts.subject ?? "the current git changes",
				emptyMessage: opts.emptyMessage ?? "No hunks in this patch — comment on the file instead.",
				files,
				done,
			});
		});
		// A null summary is "nothing was written": cancelled, or an empty review.
		if (!result?.summary) return null;
		return { summary: result.summary, comments: result.comments };
	} catch {
		return null;
	}
}

/* ------------------------------------------------------------------ */
/* Extension entry point                                               */
/* ------------------------------------------------------------------ */

export default function (pi: ExtensionAPI) {
	const open = async (ctx: any) => {
		if (ctx.mode !== "tui") {
			ctx.ui.notify("pi-magit only works in interactive (TUI) mode", "warning");
			return;
		}
		const cwd = ctx.cwd;
		const check = await pi.exec("git", ["-C", cwd, "rev-parse", "--is-inside-work-tree"]);
		if (check.code !== 0) {
			ctx.ui.notify("Not inside a git repository", "error");
			return;
		}
		// Run everything from the repo toplevel so diff paths stay repo-root-relative
		// (git apply resolves paths relative to its working directory).
		const rootRes = await pi.exec("git", ["-C", cwd, "rev-parse", "--show-toplevel"]);
		const root = rootRes.stdout.trim() || cwd;
		const initial = await collectGitState(pi, root);
		const parentRepo = await superprojectRoot(pi, root);

		const result = await ctx.ui.custom((tui: any, theme: any, _kb: any, done: any) => {
			return new MagitComponent({ pi, cwd: root, tui, theme, done, ctx, initial, parentRepo });
		});

		if (result.summary) {
			if (result.mode === "now") {
				pi.sendUserMessage(result.summary);
			} else if (result.mode === "queue") {
				pi.sendMessage(
					{ customType: "git-review", content: result.summary, display: true },
					{ deliverAs: "nextTurn" },
				);
				ctx.ui.notify("Comments queued for the next turn.", "info");
			}
		}
	};

	const openLog = async (ctx: any) => {
		if (ctx.mode !== "tui") {
			ctx.ui.notify("pi-magit only works in interactive (TUI) mode", "warning");
			return;
		}
		const cwd = ctx.cwd;
		const check = await pi.exec("git", ["-C", cwd, "rev-parse", "--is-inside-work-tree"]);
		if (check.code !== 0) {
			ctx.ui.notify("Not inside a git repository", "error");
			return;
		}
		const rootRes = await pi.exec("git", ["-C", cwd, "rev-parse", "--show-toplevel"]);
		const root = rootRes.stdout.trim() || cwd;
		const commits = await listCommits(pi, root);
		const submodules = await listSubmodules(pi, root);
		const branches = await listBranches(pi, root);
		const parentRepo = await superprojectRoot(pi, root);

		// Create a disposable branch worktree where the history rewrite will happen.
		const branchRes = await pi.exec("git", ["-C", root, "rev-parse", "--abbrev-ref", "HEAD"]);
		const baseBranch = branchRes.stdout.trim() || "detached";
		const branchName = branchNameFor(baseBranch);
		let worktreePath: string | null = null;
		try {
			worktreePath = await createBranchWorktree(pi, root, branchName);
		} catch (e) {
			ctx.ui.notify(`Could not create review worktree: ${(e as Error).message}`, "warning");
		}

		const result = await ctx.ui.custom((tui: any, theme: any, _kb: any, done: any) => {
			return new CommitReviewComponent({ pi, cwd: root, tui, theme, done, ctx, commits, submodules, branches, parentRepo, worktreePath, branchName, baseBranch, branchDisplay: baseBranch });
		});

		// A comment-driven rebase was started: the worktree is now owned by
		// pendingRebase (skip the safety-net cleanup) and the stop harness opens.
		if (result.rebaseStarted && pendingRebase) {
			worktreePath = null; // ownership moved to pendingRebase
			openRebaseHarness(ctx, pi, pendingRebase);
		}

		// Safety net in case the buffer was closed without a normal quit.
		if (worktreePath) {
			await removeBranchWorktree(pi, root, worktreePath, branchName, false);
		}

		if (result.summary) {
			if (result.mode === "now") {
				pi.sendUserMessage(result.summary);
			} else if (result.mode === "queue") {
				pi.sendMessage(
					{ customType: "git-review", content: result.summary, display: true },
					{ deliverAs: "nextTurn" },
				);
				ctx.ui.notify("Comments queued for the next turn.", "info");
			}
		}
	};

	pi.registerCommand("magit-log", {
		description: "Browse recent commits and review/comment on their changes",
		handler: async (_args, ctx) => openLog(ctx),
	});

	pi.registerCommand("git-log", {
		description: "Browse recent commits and review/comment on their changes",
		handler: async (_args, ctx) => openLog(ctx),
	});

	pi.registerCommand("magit", {
		description: "Open a magit-style git status/staging buffer",
		handler: async (_args, ctx) => open(ctx),
	});

	pi.registerCommand("git-review", {
		description: "Open a magit-style git status/staging buffer",
		handler: async (_args, ctx) => open(ctx),
	});

	// Render queued review comments in the transcript.
	pi.registerMessageRenderer("git-review", (message: any, _options: any, theme: any) => {
		return new Text(theme.fg("accent", "[git review] ") + message.content, 0, 0);
	});

	/* ---------------- comment-driven rebase guardrail tools ---------------- */

	pi.registerTool({
		name: "rebase_continue",
		label: "Rebase continue",
		description:
			"Advance the pi-magit comment-driven rebase past the current stop: amends the " +
			"current commit with any edits in the worktree, then runs git rebase --continue. " +
			"Refuses only when conflicts are unresolved, or when the current commit still has " +
			"review comments but no edits were made. Pass dropComments:true to skip the remaining " +
			"comments for the current commit without editing. Only usable while a pi-magit rebase is paused.",
		parameters: Type.Object({
			dropComments: Type.Optional(
				Type.Boolean({ description: "Skip the remaining review comments for the current commit and continue without applying edits. Default false." }),
			),
		}),
		executionMode: "sequential",
		async execute(_id, params, _signal, _onUpdate, ctx): Promise<AgentToolResult<any>> {
			const pr = pendingRebase;
			if (!pr || pr.done) {
				return { content: [{ type: "text" as const, text: "No pi-magit rebase is currently in progress." }], details: { error: true } };
			}
			const res = await rebaseContinue(pi, pr, !!params.dropComments);
			if (res.kind === "refused") {
				return { content: [{ type: "text" as const, text: res.reason }], details: { refused: true } };
			}
			if (res.kind === "advanced" || res.kind === "conflict") {
				openRebaseHarness(ctx, pi, pr);
				return { content: [{ type: "text" as const, text: res.report }], details: { advanced: true } };
			}
			return { content: [{ type: "text" as const, text: res.message }], details: { finished: true } };
		},
	});

	pi.registerTool({
		name: "rebase_abort",
		label: "Rebase abort",
		description: "Abort the in-progress pi-magit comment-driven rebase and remove its disposable worktree. The base branch is left untouched.",
		parameters: Type.Object({}),
		executionMode: "sequential",
		async execute(): Promise<AgentToolResult<any>> {
			const pr = pendingRebase;
			if (!pr || pr.done) {
				return { content: [{ type: "text" as const, text: "No pi-magit rebase is currently in progress." }], details: { error: true } };
			}
			await rebaseAbort(pi, pr);
			return { content: [{ type: "text" as const, text: "Rebase aborted; worktree removed; base branch untouched." }], details: { aborted: true } };
		},
	});

	pi.registerTool({
		name: "rebase_view_hunks",
		label: "Rebase view hunks",
		description: "Dump the current pi-magit rebase stop's diff (or conflict hunks) and its actionable comments as text.",
		parameters: Type.Object({}),
		executionMode: "sequential",
		async execute(): Promise<AgentToolResult<any>> {
			const pr = pendingRebase;
			if (!pr || pr.done) {
				return { content: [{ type: "text" as const, text: "No pi-magit rebase is currently in progress." }], details: { error: true } };
			}
			const stop = pr.stops[pr.stopIndex];
			const conflicts = await unmergedFiles(pi, pr.worktreePath);
			const diff = conflicts.length
				? (await pi.exec("git", ["-C", pr.worktreePath, "diff", "--no-color"])).stdout
				: await showCommitDiff(pi, pr.worktreePath, stop.sha);
			const report = await buildStopReport(pi, pr);
			const text = report + "\n\nDiff:\n" + (diff.trim() || "(no diff)");
			return { content: [{ type: "text" as const, text }], details: { stop: stop.short } };
		},
	});

	// Guardrail tools stay hidden by default; they activate only while a rebase
	// is paused (activateRebaseTools) and deactivate on teardown.
	pi.on("session_start", () => deactivateRebaseTools(pi));

	// Safety net: detect an externally-aborted/completed rebase and clear state.
	pi.on("agent_settled", async () => {
		const pr = pendingRebase;
		if (!pr || pr.done) return;
		try {
			if (!(await rebaseInProgress(pi, pr.worktreePath))) {
				await teardownRebase(pi, pr, true);
			}
		} catch { /* ignore */ }
	});

	// Clean up patch temp files when the session runtime shuts down.
	pi.on("session_shutdown", () => {
		if (patchDir) {
			try { rmSync(patchDir, { recursive: true, force: true }); } catch { /* ignore */ }
			patchDir = undefined;
		}
	});
}
