/**
 * The bash half of write-gate: which commands ask, and which pass.
 *
 * Why this is tested: the whole point of gating `write`/`edit` is that a write
 * cannot happen silently. bash is the way around that, so either the classifier
 * catches the common writing forms, or the gate is theatre. The two errors are
 * not symmetric either — a false negative writes without asking, while a false
 * positive just costs a keypress. So the read cases below are the ones to be
 * most careful with, and the last group pins the false positives that would
 * otherwise fire on almost every command (`2>&1`, `>/dev/null`).
 *
 * Run via: nix build .#checks.aarch64-darwin.pi-extensions
 *
 * The dialog's heading is covered here too: it names the target and carries no
 * content, because the change is read in the transcript rather than the dialog.
 * The footer segment is pinned as well — it is the only place a session-wide
 * grant is visible, so it has to say *what* was granted, not just that
 * something was.
 */
import { bashWriteReason, dialogTitle, canReview, applyEdits, editPatch, writePatch, denyReason, changeSummary, gateStatus } from "../write-gate.ts";
import { parseDiff } from "../pi-magit.ts";

let failed = 0;
const expect = (name, actual, wanted) => {
  if (Object.is(actual, wanted)) {
    console.log(`  ok   ${name}`);
    return;
  }
  failed++;
  console.log(`  FAIL ${name}\n        expected ${JSON.stringify(wanted)}, got ${JSON.stringify(actual)}`);
};
const check = (command, expectWrite) => {
  const reason = bashWriteReason(command);
  const isWrite = reason !== undefined;
  if (isWrite !== expectWrite) {
    failed++;
    console.log(`  FAIL  ${JSON.stringify(command)}\n        expected ${expectWrite ? "ask" : "pass"}, got ${isWrite ? `ask (${reason})` : "pass"}`);
  }
};

console.log("--- reads must pass silently");
for (const command of [
  "ls -la",
  "cat README.md",
  "rg -n 'foo' src/",
  "grep -rn bar .",
  "find . -name '*.ts' -type f",
  "git status --porcelain",
  "git diff --stat HEAD~1",
  "git log --oneline -5",
  "git show HEAD:flake.nix",
  "jq -r '.version' package.json",
  "wc -l < file.txt",
  "test -f flake.nix && echo present",
  "nix build .#pi-sandbox",
  "npm test -- --run",
  "cd src && ls",
]) {
  check(command, false);
}

console.log("--- writes must ask");
for (const command of [
  "echo hi > file.txt",
  "echo hi >> file.txt",
  "printf '%s' x > out.json",
  "cat > file.txt <<'EOF'\nhello\nEOF",
  "sed -i '' 's/a/b/' file.txt",
  "perl -pi -e 's/a/b/' file.txt",
  "tee /tmp/log.txt",
  "touch new-file",
  "mkdir -p a/b",
  "rm -rf dist",
  "rm file.txt",
  "mv a b",
  "cp -r a b",
  "ln -s a b",
  "chmod +x script.sh",
  "truncate -s 0 log.txt",
  "dd if=/dev/zero of=disk.img bs=1m count=1",
  "patch -p1 < fix.patch",
  "git add -A",
  "git commit -m 'x'",
  "git checkout -- .",
  "git reset --hard",
  "git apply fix.patch",
  "git stash",
  "git clean -fd",
  "npm install left-pad",
  "pnpm add zod",
  "yarn remove lodash",
  "pip install requests",
  "uv add tyro",
  "nix flake update",
  "2> errors.log",
  "&> combined.log",
]) {
  check(command, true);
}

console.log("--- hidden commands must ask (can't tell)");
for (const command of [
  "bash -c 'echo x > y'",
  "sh -c \"rm -rf /tmp/x\"",
  "eval \"$cmd\"",
  "xargs rm < files.txt",
  "find . -name '*.log' -exec rm {} +",
  "find . -name '*.tmp' -delete",
  "python -c \"open('f','w').write('x')\"",
  "node -e \"require('fs').writeFileSync('f','')\"",
  "sudo rm /etc/hosts",
]) {
  check(command, true);
}

console.log("--- the false positives that would make this unusable");
for (const command of [
  "curl -s url 2>&1",
  "curl -sf url > /dev/null",
  "npm run build > /dev/null 2>&1",
  "rg foo src/ 2>/dev/null | head",
  "git diff 2>&1 | cat",
]) {
  check(command, false);
}

console.log("--- the dialog shows a heading, not the change");

// The change is read in the transcript above, where pi renders it properly: a
// coloured diff for an edit, ten highlighted lines plus ctrl+o for a write, the
// command for bash. A second copy in the dialog was strictly worse, so the
// heading names the target and nothing else follows it.
expect(
  "a write names its file",
  dialogTitle({ toolName: "write", input: { path: "pi/agent/.gitignore" } }, ""),
  "write  pi/agent/.gitignore",
);
expect(
  "an edit names its file",
  dialogTitle({ toolName: "edit", input: { path: "flake.nix" } }, ""),
  "edit  flake.nix",
);
expect(
  "a flagged bash command carries the reason",
  dialogTitle({ toolName: "bash", input: { command: "rm -rf dist" } }, "looks like a write: filesystem change"),
  "bash  (looks like a write: filesystem change)",
);
expect(
  "an unknown tool names its target",
  dialogTitle({ toolName: "frobnicate", input: { path: "x/y" } }, ""),
  "frobnicate  x/y",
);
expect("an unknown tool without a target is still named", dialogTitle({ toolName: "frobnicate", input: {} }, ""), "frobnicate");

// Nothing to leak into: the heading must not carry the file's text or the
// command, which is what a reintroduced preview would start doing.
expect(
  "the heading carries no content",
  dialogTitle({ toolName: "write", input: { path: "a.ts", content: "const SECRET = 1;\n" } }, "").includes("SECRET"),
  false,
);
expect(
  "the heading does not echo the command",
  dialogTitle({ toolName: "bash", input: { command: "rm -rf SECRETDIR" } }, "filesystem change").includes("SECRETDIR"),
  false,
);

console.log("--- reviewing a proposed change");

// Only tools whose change has hunks. A command is not a diff.
expect("a write can be reviewed", canReview({ toolName: "write", input: {} }), true);
expect("an edit can be reviewed", canReview({ toolName: "edit", input: {} }), true);
expect("a bash command cannot", canReview({ toolName: "bash", input: { command: "rm -rf dist" } }), false);
expect("an unknown tool cannot", canReview({ toolName: "frobnicate", input: {} }), false);

// pi's generated patch is what magit's parser consumes — the contract the whole
// review rests on, so it is asserted rather than assumed.
const generated = writePatch("src/new.ts", null, "const a = 1;\nconst b = 2;\n");
const parsedNew = parseDiff(generated, "unstaged");
expect("a generated patch parses to one file", parsedNew.length, 1);
expect("with the path on disk", parsedNew[0].path, "src/new.ts");
expect("and a hunk to comment on", parsedNew[0].hunks.length > 0, true);
expect(
  "a new file is all additions",
  parsedNew[0].hunks.every((h) => h.lines.every((l) => !l.startsWith("-"))),
  true,
);

// An overwrite is diffed against what is on disk, so the review shows the real
// change with context rather than the whole file as added.
const overwrite = parseDiff(writePatch("a.ts", "keep\nold\nkeep2\n", "keep\nnew\nkeep2\n"), "unstaged");
expect("an overwrite keeps the unchanged lines", overwrite[0].hunks[0].lines.includes(" keep"), true);
expect("and shows the change", overwrite[0].hunks[0].lines.includes("-old"), true);

// Applying the edits mirror pi's requirement: each oldText exactly once.
expect("edits apply in sequence", applyEdits("a\nb\nc\n", [{ oldText: "b", newText: "B" }, { oldText: "c", newText: "C" }]), "a\nB\nC\n");
expect("a stale oldText does not apply", applyEdits("a\n", [{ oldText: "gone", newText: "x" }]), null);
expect("an ambiguous oldText does not apply", applyEdits("x x\n", [{ oldText: "x", newText: "y" }]), null);
expect("an empty oldText does not apply", applyEdits("a\n", [{ oldText: "", newText: "y" }]), null);

// The composed patch is a diff of the file; the fallback is the proposal.
const composed = editPatch("a.ts", "one\ntwo\nthree\n", [{ oldText: "two", newText: "TWO" }]);
expect("a matching edit composes against the file", composed.composed, true);
expect("and shows context", parseDiff(composed.patch, "unstaged")[0].hunks[0].lines.includes(" one"), true);
const stale = editPatch("a.ts", "one\nthree\n", [{ oldText: "two", newText: "TWO" }]);
expect("a stale edit falls back to the hunks", stale.composed, false);
expect("which still parse", parseDiff(stale.patch, "unstaged").length, 1);
const noFile = editPatch("a.ts", null, [{ oldText: "one", newText: "ONE" }]);
expect("without the file it is the proposal too", noFile.composed, false);

// The denial reason: typed text first, then the review, so a hunk comment is
// never hidden behind a one-line note.
expect("no comment at all leaves the plain reason", denyReason(undefined, null), undefined);
expect("a blank typed comment is not a reason", denyReason("   ", null), undefined);
expect("the typed comment alone", denyReason(" too broad ", null), "too broad");
expect("the review alone", denyReason(undefined, "Review comments on x:\n  - a"), "Review comments on x:\n  - a");
expect("typed first, then the review", denyReason("also", "review"), "also\n\nreview");

// What the dialog can say about a change it does not show. The gate shows no
// content, so the shape is what distinguishes one attempt to a path from the
// next — and a change that cannot apply is worth saying out loud.
const shape = (patch, stale) => changeSummary({ patch, stale });
expect("one hunk, counted", shape("diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n"), "1 hunk · +1 −1");
expect(
  "several hunks add up",
  shape("diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n@@ -9 +9 @@\n-c\n+d\n"),
  "2 hunks · +2 −2",
);
expect(
  "a new file is all additions",
  shape("diff --git a/n b/n\n--- a/n\n+++ b/n\n@@ -0,0 +1,2 @@\n+a\n+b\n"),
  "1 hunk · +2 −0",
);
expect("no change at all is honest about it", shape("diff --git a/x b/x\n--- a/x\n+++ b/x\n"), "0 hunks · +0 −0");
expect("a stale edit says so", shape("diff --git a/x b/x\n@@ -1 +1 @@\n-a\n+b\n", true).includes("the file no longer matches this edit"), true);
expect("and still reports its shape", shape("diff --git a/x b/x\n@@ -1 +1 @@\n-a\n+b\n", true).startsWith("1 hunk · +1 −1"), true);
expect("a fresh edit carries no warning", shape("diff --git a/x b/x\n@@ -1 +1 @@\n-a\n+b\n").includes("no longer matches"), false);

console.log("--- the footer names what is approved");

// A session-wide grant is invisible everywhere else: the audit entry scrolls
// away, and the footer used to collapse it to a bare tick. So the segment names
// the tools, which is what makes "bash was granted an hour ago" legible at the
// moment a `git commit` sails through.
expect("yolo shows nothing at all", gateStatus(true, new Set()), undefined);
expect("yolo shows nothing even with grants", gateStatus(true, new Set(["bash"])), undefined);
expect("the plain gate with nothing approved", gateStatus(false, new Set()), "gate: on");
expect("one approved tool is named", gateStatus(false, new Set(["bash"])), "gate: on · ✓ bash");
expect(
  "several are named and sorted",
  gateStatus(false, new Set(["write", "bash", "edit"])),
  "gate: on · ✓ bash, edit, write",
);
expect(
  "insertion order does not matter",
  gateStatus(false, new Set(["edit", "bash", "write"])),
  "gate: on · ✓ bash, edit, write",
);

if (failed > 0) {
  console.log(`\n${failed} case(s) wrong`);
  process.exit(1);
}
console.log("\nall write-gate cases as expected");
