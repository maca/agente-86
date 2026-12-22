/**
 * pi-magit's comment machinery and the review window's arithmetic: the parts
 * that need no terminal.
 *
 * Why this is tested: the working-tree buffer, the commit-review buffer and the
 * new public reviewHunks overlay all delegate to one HunkComments object, so a
 * drift in the wording — the CH:/CHANGE: classifier, the "File:" / hunk-header
 * summary shape, the `▸` rows and the `📝 n` mark — would silently change what
 * the model is told, in three places at once. These checks pin that wording.
 *
 * What is NOT covered, deliberately: the interactive overlays themselves
 * (MagitComponent, CommitReviewComponent, HunkReviewComponent). They render
 * through a real TUI and are driven by a human pressing keys, and a fake
 * terminal driving them would test the fake. HunkReviewComponent's pure core is
 * the exception: the row heights, the row lines, the window search that picks
 * which rows are drawn, and the two hunk-fold transitions shared by all three
 * surfaces live at module level, and they are covered below — a window computed
 * from a height that disagrees with its row is a wrong screen, not a malformed
 * row, so the agreement is worth pinning without a terminal.
 * reviewHunks' fail-soft path is exercised for real (that is what a headless
 * caller sees); its summary is covered through the exact composition its
 * component uses — parseDiff → diffTargets → buildSummary(subject) — because
 * reaching the component's finish() would mean faking the overlay.
 *
 * Run via: nix build .#checks.aarch64-darwin.pi-extensions
 */
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const HERE = dirname(fileURLToPath(import.meta.url));

import { parseDiff, diffTargets, openAllHunks, isEditInstruction, HunkComments, reviewHunks, reviewRowWindow, reviewRows, reviewRowHeight, reviewRowLines, toggleHunkOpen, toggleHunkExpanded, treeWalk, rowAfterCommentRemoval, lineRef, lineText, lineRowRange, LineSelection, commentLine, selectionMessage, printSpan, packHints, hintLines, flowHints } from "../pi-magit.ts";

// A marker check, because an earlier /tmp harness once validated a stale COPY of
// an extension. Both markers are in the code paths exercised below.
for (const marker of ["Actionable changes (make these edits):", "export async function reviewHunks"]) {
  if (!readFileSync(join(HERE, "../pi-magit.ts"), "utf8").includes(marker)) {
    throw new Error(`../pi-magit.ts is not the file under test (missing ${JSON.stringify(marker)})`);
  }
}
console.log("guard: ../pi-magit.ts is the file under test");

const failures = [];
const check = (label, got, want) => {
  const ok = Object.is(got, want);
  console.log(`  ${ok ? "ok  " : "FAIL"} ${label}`);
  if (!ok) failures.push(`${label}: got ${JSON.stringify(got)}, want ${JSON.stringify(want)}`);
};
const checkLines = (label, got, want) => {
  const ok = Array.isArray(got) && got.length === want.length && got.every((l, i) => l === want[i]);
  console.log(`  ${ok ? "ok  " : "FAIL"} ${label}`);
  if (!ok) failures.push(`${label}:\n        got  ${JSON.stringify(got)}\n        want ${JSON.stringify(want)}`);
};

/* ── a hand-written `git diff`: two files, two hunks in the first ───────── */

// The hunk headers carry counts; parseDiff records what the header says rather
// than recounting, which is what makes `git apply` round-trips possible.
const PATCH = [
  "diff --git a/src/a.ts b/src/a.ts",
  "index 1111111..2222222 100644",
  "--- a/src/a.ts",
  "+++ b/src/a.ts",
  "@@ -1,4 +1,5 @@",
  " context before",
  "-old line",
  "+new line",
  "+added line",
  " context after",
  "@@ -20,2 +21,3 @@ function tail() {",
  " a",
  "-b",
  "+c",
  "+d",
  "diff --git a/README.md b/README.md",
  "--- a/README.md",
  "+++ b/README.md",
  "@@ -1 +1 @@",
  "-old title",
  "+new title",
].join("\n");

console.log("\n=== parseDiff: files, hunks, headers, counts ===");
{
  const files = parseDiff(PATCH, "unstaged");
  check("files found", files.length, 2);
  check("first path", files[0].path, "src/a.ts");
  check("second path", files[1].path, "README.md");
  check("files start expanded", files[0].expanded, true);
  check("no file-level reason for a content diff", files[0].fileLevelOnly, undefined);
  check("hunks in file 1", files[0].hunks.length, 2);
  check("hunks in file 2", files[1].hunks.length, 1);

  const h0 = files[0].hunks[0];
  check("hunk header", h0.header, "@@ -1,4 +1,5 @@");
  check("hunk id is section-scoped", h0.id, "unstaged:src/a.ts@@@@ -1,4 +1,5 @@");
  checkLines("hunk lines verbatim", h0.lines, [
    " context before",
    "-old line",
    "+new line",
    "+added line",
    " context after",
  ]);
  // The patch carries what `git apply` needs for a working-tree apply: the
  // diff/---/+++ preamble, the header and the body. The `index` line is not
  // carried (nothing here applies to the index), so it is absent — as before.
  check(
    "hunk patch is re-appliable (preamble, header, body)",
    h0.patch,
    [
      "diff --git a/src/a.ts b/src/a.ts",
      "--- a/src/a.ts",
      "+++ b/src/a.ts",
      "@@ -1,4 +1,5 @@",
      " context before",
      "-old line",
      "+new line",
      "+added line",
      " context after",
      "",
    ].join("\n"),
  );
  check("oldStart/oldCount parsed", `${h0.oldStart},${h0.oldCount}`, "1,4");
  check("newStart/newCount parsed", `${h0.newStart},${h0.newCount}`, "1,5");
  check("hunks start folded with a preview", `${h0.expanded},${h0.showPreview}`, "false,true");

  const h1 = files[0].hunks[1];
  check("second hunk keeps its context header text", h1.header, "@@ -20,2 +21,3 @@ function tail() {");
  check("second hunk counts", `${h1.oldStart},${h1.oldCount},${h1.newStart},${h1.newCount}`, "20,2,21,3");
  checkLines("second hunk lines", h1.lines, [" a", "-b", "+c", "+d"]);

  const h2 = files[1].hunks[0];
  check("counts default to 1 when the header omits them", `${h2.oldCount},${h2.newCount}`, "1,1");
  check("a new path parses from +++ when there is no index line", files[1].path, "README.md");
}

console.log("\n=== parseDiff: nothing to parse fails soft ===");
check("empty patch", parseDiff("", "unstaged").length, 0);
check("prose is not a diff", parseDiff("hello\nworld\n", "unstaged").length, 0);
check("a bare ---/+++ pair without a diff header is ignored", parseDiff("--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n", "unstaged").length, 0);

console.log("\n=== diffTargets: file-then-hunks order, and the keys both magit and reviewHunks use ===");
{
  const files = parseDiff(PATCH, "unstaged");
  const targets = diffTargets(files);
  check("target count (2 files + 3 hunks)", targets.length, 5);
  checkLines("paths in order", targets.map((t) => t.path), [
    "src/a.ts", "src/a.ts", "src/a.ts", "README.md", "README.md",
  ]);
  checkLines("kinds in order (header present = hunk row)", targets.map((t) => (t.header ? "hunk" : "file")), [
    "file", "hunk", "hunk", "file", "hunk",
  ]);
  checkLines("keys: file: / <section>:path@@header", targets.map((t) => t.key), [
    "file:src/a.ts",
    "unstaged:src/a.ts@@@@ -1,4 +1,5 @@",
    "unstaged:src/a.ts@@@@ -20,2 +21,3 @@ function tail() {",
    "file:README.md",
    "unstaged:README.md@@@@ -1 +1 @@",
  ]);
  checkLines("comment rows indent under their row (file 2, hunk 3)", targets.map((t) => t.indent), [2, 3, 3, 2, 3]);
  check("hunk targets carry their header for the summary", targets[1].header, "@@ -1,4 +1,5 @@");
}

console.log("\n=== the review opens the hunks magit leaves folded ===");
{
  const folded = parseDiff(PATCH, "unstaged");
  check(
    "magit's default: every hunk folded",
    folded.every((f) => f.hunks.every((h) => !h.expanded)),
    true,
  );
  check(
    "...with the preview line standing in for the body",
    folded.every((f) => f.hunks.every((h) => h.showPreview)),
    true,
  );

  const opened = openAllHunks(parseDiff(PATCH, "unstaged"));
  check(
    "the review's default: every hunk open",
    opened.every((f) => f.hunks.every((h) => h.expanded)),
    true,
  );
  check("opening changes nothing else", opened.length, folded.length);
  checkLines(
    "the hunk bodies are untouched",
    opened[0].hunks[0].lines,
    folded[0].hunks[0].lines,
  );
  check("and the keys are unchanged", opened[0].hunks[0].id, folded[0].hunks[0].id);
}

console.log("\n=== the two fold axes: open/closed (Tab) and compact/expanded (Enter) ===");
{
  // A hunk's fold state is two booleans — `expanded` and `showPreview` — giving
  // three visible states. The axes are decoupled: Tab says whether the hunk is
  // open, Enter says how much of it to read. `toggleHunkOpen` and
  // `toggleHunkExpanded` are what all three surfaces call, so pinning them here
  // pins the interaction everywhere. `toggleHunkExpanded` reports the new
  // expanded state because the caller moves the cursor to the first line row
  // when it is true.
  const stateOf = (h) => (h.expanded ? "expanded" : h.showPreview ? "compact" : "closed");
  const fresh = () => parseDiff(PATCH, "unstaged")[0].hunks[0];

  check("a fresh hunk starts compact", stateOf(fresh()), "compact");

  // Tab: open/closed only. Six presses alternate closed/compact and never reach
  // expanded — the axis Tab is responsible for is a clean two-state toggle.
  {
    const h = fresh();
    const seen = [];
    for (let i = 0; i < 6; i++) {
      toggleHunkOpen(h);
      seen.push(stateOf(h));
    }
    checkLines("six Tabs alternate closed/compact, never expanded", seen, [
      "closed", "compact", "closed", "compact", "closed", "compact",
    ]);
    check("...and the preview is what makes it compact", h.showPreview, true);
    check("...while the body stays folded", h.expanded, false);
  }

  // Reopening is always compact: from expanded, one Tab closes and the next
  // reopens compact rather than restoring the old expanded state.
  {
    const h = fresh();
    check("Enter expands from compact", toggleHunkExpanded(h), true);
    check("...reaching expanded", stateOf(h), "expanded");
    toggleHunkOpen(h);
    check("Tab closes an expanded hunk", stateOf(h), "closed");
    check("...clearing both axes", `${h.expanded},${h.showPreview}`, "false,false");
    toggleHunkOpen(h);
    check("reopening after a close lands compact", stateOf(h), "compact");
  }

  // Enter: compact ↔ expanded, reported both ways.
  {
    const h = fresh();
    check("Enter expands", toggleHunkExpanded(h), true);
    check("...reported as expanded", stateOf(h), "expanded");
    check("Enter folds back", toggleHunkExpanded(h), false);
    check("...reported as compact", stateOf(h), "compact");
  }

  // A closed hunk may open straight to expanded, and folding back from there
  // lands compact rather than closed.
  {
    const h = fresh();
    toggleHunkOpen(h); // compact → closed
    check("a closed hunk opens straight to expanded", toggleHunkExpanded(h), true);
    check("...state", stateOf(h), "expanded");
    check("folding an expanded hunk lands compact", toggleHunkExpanded(h), false);
    check("...state", stateOf(h), "compact");
  }
}

console.log("\n=== isEditInstruction: the CH:/CHANGE: classifier ===");
for (const [text, want] of [
  ["CH: rename this", true],
  ["ch: rename this", true],
  ["Ch: rename this", true],
  ["CHANGE: rename this", true],
  ["change: rename this", true],
  ["change : rename this", true],
  [" Ch : rename this", true], // leading space is trimmed before matching
  ["\tCH :\trename this", true], // spaces/tabs between the word and the colon
  ["CH:", true],
  ["note: rename this", false],
  ["check: rename this", false], // `ch` then more letters is NOT a prefix match
  ["changelog: rename this", false],
  ["chch: rename this", false],
  ["rename this, change: maybe", false], // anchored at the start
  ["", false],
  ["   ", false],
]) {
  check(`${JSON.stringify(text)} → ${want ? "actionable" : "review"}`, isEditInstruction(text), want);
}

console.log("\n=== the mark and the ▸ rows (a fake theme shows the colour slot) ===");
{
  const target = { key: "unstaged:src/a.ts@@@@ -1,4 +1,5 @@", path: "src/a.ts", header: "@@ -1,4 +1,5 @@", indent: 3 };
  const T = { fg: (c, text) => `${c}:${text}`, bold: (text) => text };
  const comments = new HunkComments(T);

  check("uncommented rows carry no mark", comments.mark(target), "");
  check("size ignores uncommented targets", comments.size, 0);

  comments.add(target, "why not const?");
  check("mark shows the warning count", comments.mark(target), "  warning:✎ 1");
  comments.add(target, "and this");
  check("mark counts every comment", comments.mark(target), "  warning:✎ 2");
  check("size counts commented targets, not comments", comments.size, 1);
  check("total counts the comments themselves", comments.total, 2);

  const lines = [0, 1].map((i) => comments.line(target, i, 200));
  checkLines("comments render as ▸ rows at the target's indent", lines, [
    "      warning:▸ why not const?",
    "      warning:▸ and this",
  ]);
  check("the comment under the cursor turns the glyph into the marker", comments.line(target, 0, 200, true), "      warning:▶ why not const?");
  check("...and leaves the words where they were", comments.line(target, 0, 200, true).replace("▶", "▸"), comments.line(target, 0, 200));

  check("remove reports what it dropped", comments.remove(target), true);
  check("remove on a clean target reports nothing to drop", comments.remove(target), false);
  check("mark is gone after removal", comments.mark(target), "");
  check("size drops with the last comment", comments.size, 0);

  comments.add(target, "x");
  check("total follows the store", comments.total, 1);
  comments.clear();
  check("clear empties the store", comments.size, 0);
  check("...and its count", comments.total, 0);
  check("store is the raw key → texts map", comments.store instanceof Map, true);

  /* one comment at a time: what the cursor on a comment row edits and drops */
  comments.add(target, "first");
  comments.add(target, "second");
  check("a comment's own words", comments.at(target, 1)?.text, "second");
  check("a comment that is not there", comments.at(target, 9), undefined);
  check("editing rewrites the words", comments.edit(target, 0, "first, reworded"), true);
  check("...and the row follows", comments.line(target, 0, 200), "      warning:▸ first, reworded");
  check("...leaving the other", comments.at(target, 1)?.text, "second");
  check("editing a comment that is not there", comments.edit(target, 9, "x"), false);
  check("dropping one leaves the others", comments.removeAt(target, 0), true);
  check("...the count", comments.count(target), 1);
  check("...the surviving words", comments.at(target, 0)?.text, "second");
  check("dropping one that is not there", comments.removeAt(target, 4), false);
  comments.removeAt(target, 0);
  check("dropping the last one clears the target", comments.mark(target), "");
  check("...and its store entry", comments.size, 0);

  const refd = new HunkComments(T);
  refd.add(target, "rename this", "lines 5-8");
  check("a comment's row carries the lines it was written about", refd.line(target, 0, 200), "      warning:▸ dim:lines 5-8: rename this");
  refd.edit(target, 0, "rename it");
  check("editing rewrites the words and keeps the lines it names", [refd.at(target, 0)?.text, refd.at(target, 0)?.ref].join(" | "), "rename it | lines 5-8");
}

/* ── the summary shape ─────────────────────────────────────────────────── */

const TG = { fg: (c, text) => `${c}:${text}`, bold: (text) => text };
const files = parseDiff(PATCH, "unstaged");
const targets = diffTargets(files);
const fileTarget = targets[0]; // file:src/a.ts
const hunkTarget = targets[1]; // src/a.ts, @@ -1,4 +1,5 @@

console.log("\n=== the two-section summary (working-tree wording, byte for byte) ===");
{
  const comments = new HunkComments(TG);
  comments.add(fileTarget, "CH: split this module");
  comments.add(fileTarget, "consider renaming");
  comments.add(hunkTarget, "change: use the helper");
  comments.add(hunkTarget, "why not const?");

  // Actionable first, then review; per target: "File:" then the indented hunk
  // header then "- text"; a blank line before every entry.
  checkLines("both sections, in that order", String(comments.buildSummary(targets)).split("\n"), [
    "Actionable changes (make these edits):",
    "",
    "File: src/a.ts",
    "    - CH: split this module",
    "",
    "File: src/a.ts",
    "  @@ -1,4 +1,5 @@",
    "    - change: use the helper",
    "",
    "Review comments on the current git changes:",
    "",
    "File: src/a.ts",
    "    - consider renaming",
    "",
    "File: src/a.ts",
    "  @@ -1,4 +1,5 @@",
    "    - why not const?",
  ]);
}

console.log("\n=== one section alone, and the caller's subject ===");
{
  const reviewOnly = new HunkComments(TG);
  reviewOnly.add(hunkTarget, "why not const?");
  checkLines("review only: the heading leads, no blank above it", String(reviewOnly.buildSummary(targets)).split("\n"), [
    "Review comments on the current git changes:",
    "",
    "File: src/a.ts",
    "  @@ -1,4 +1,5 @@",
    "    - why not const?",
  ]);

  const actionOnly = new HunkComments(TG);
  actionOnly.add(fileTarget, "CH: split this module");
  checkLines("actionable only: no review heading at all", String(actionOnly.buildSummary(targets)).split("\n"), [
    "Actionable changes (make these edits):",
    "",
    "File: src/a.ts",
    "    - CH: split this module",
  ]);

  actionOnly.remove(fileTarget);
  check("nothing commented → no summary at all", actionOnly.buildSummary(targets), null);

  const proposed = new HunkComments(TG);
  proposed.add(hunkTarget, "why not const?");
  checkLines(
    "subject names a proposed change (what reviewHunks passes)",
    String(proposed.buildSummary(targets, "the proposed change")).split("\n"),
    [
      "Review comments on the proposed change:",
      "",
      "File: src/a.ts",
      "  @@ -1,4 +1,5 @@",
      "    - why not const?",
    ],
  );
}

console.log("\n=== the commit-review flow's pieces (its heading says commits, its indent is one step deeper) ===");
{
  // The commit-review summary is grouped per commit, so it composes the shared
  // pieces itself: `split` for the buckets, `appendSummary` at base 1, and this
  // heading. All three are pinned here because the component that calls them
  // needs a TUI.
  check("working-tree heading default", HunkComments.reviewHeading("the current git changes"), "Review comments on the current git changes:");
  check("commit-review heading", HunkComments.reviewHeading("commits"), "Review comments on commits:");

  const comments = new HunkComments(TG);
  comments.add(hunkTarget, "CH: make it const");
  comments.add(hunkTarget, "why not const?");
  const { action, review } = comments.split(hunkTarget);
  checkLines("split: actionable bucket", action.map((c) => c.text), ["CH: make it const"]);
  checkLines("split: review bucket", review.map((c) => c.text), ["why not const?"]);

  const actionBucket = [];
  const noteBucket = [];
  comments.appendSummary(actionBucket, 1, false, hunkTarget, action, 1);
  comments.appendSummary(noteBucket, 1, false, hunkTarget, review, 1);
  checkLines("action bucket lines", actionBucket, ["  File: src/a.ts", "    @@ -1,4 +1,5 @@", "      - CH: make it const"]);
  checkLines("note bucket lines", noteBucket, ["  File: src/a.ts", "    @@ -1,4 +1,5 @@", "      - why not const?"]);

  // The tie-breaker between the two summaries: a FILE-level comment here sits at
  // the header's indent (fileTextStep 1), not the hunk text's (2) that the
  // working-tree summary uses. A differential run against the pre-refactor code
  // is what surfaced this, so it is pinned explicitly.
  const fileComments = new HunkComments(TG);
  fileComments.add(fileTarget, "CH: split this module");
  const commitFileBucket = [];
  fileComments.appendSummary(commitFileBucket, 1, false, fileTarget, fileComments.split(fileTarget).action, 1);
  checkLines("commit-review file-level comment indent", commitFileBucket, ["  File: src/a.ts", "    - CH: split this module"]);

  const magitFileBucket = [];
  fileComments.appendSummary(magitFileBucket, 0, true, fileTarget, fileComments.split(fileTarget).action);
  checkLines("working-tree file-level comment indent", magitFileBucket, ["", "File: src/a.ts", "    - CH: split this module"]);
}

console.log("\n=== reviewHunks: the fail-soft paths a headless caller hits ===");
{
  const neverCalled = {
    custom: () => {
      throw new Error("the overlay must not open");
    },
    notify: () => {},
  };
  const tuiCtx = { mode: "tui", hasUI: true, ui: neverCalled };

  check("non-TUI mode → null, overlay not opened", await reviewHunks({ ctx: { mode: "print", hasUI: false, ui: neverCalled }, title: "t", patch: PATCH }), null);
  check("no ui → null", await reviewHunks({ ctx: { mode: "tui", hasUI: true }, title: "t", patch: PATCH }), null);
  check("ui without custom → null", await reviewHunks({ ctx: { mode: "tui", hasUI: true, ui: {} }, title: "t", patch: PATCH }), null);
  check("empty patch → null, overlay not opened", await reviewHunks({ ctx: tuiCtx, title: "t", patch: "" }), null);
  check("whitespace patch → null", await reviewHunks({ ctx: tuiCtx, title: "t", patch: "  \n\n" }), null);
  check("unparseable patch → null", await reviewHunks({ ctx: tuiCtx, title: "t", patch: "not a diff at all" }), null);

  // A ui.custom that throws stands in for any overlay failure: the caller must
  // get null rather than an exception inside a tool_call hook.
  const throwing = { mode: "tui", hasUI: true, ui: { custom: () => { throw new Error("boom"); }, notify: () => {} } };
  check("a throwing overlay → null, never throws", await reviewHunks({ ctx: throwing, title: "t", patch: PATCH }), null);
}

console.log("\n=== reviewHunks: the summary its component returns, via the same composition ===");
{
  // reviewHunks parses the patch, builds the targets and hands both to the
  // component's HunkComments; the component's finish() then calls exactly this.
  // The keys that drive the overlay are not exercised (that needs a human).
  const sessionTargets = diffTargets(parseDiff(PATCH, "unstaged"));
  const session = new HunkComments(TG);
  session.add(sessionTargets[1], "change: use the helper");
  session.add(sessionTargets[0], "consider splitting this file");
  const summary = String(session.buildSummary(sessionTargets, "the proposed change"));
  checkLines("summary for a file + a hunk comment", summary.split("\n"), [
    "Actionable changes (make these edits):",
    "",
    "File: src/a.ts",
    "  @@ -1,4 +1,5 @@",
    "    - change: use the helper",
    "",
    "Review comments on the proposed change:",
    "",
    "File: src/a.ts",
    "    - consider splitting this file",
  ]);
  // Ordering comes from the target list the buffer passes, not from the order
  // the comments happened to be written in.
  const ordered = new HunkComments(TG);
  ordered.add(sessionTargets[3], "review the README");
  ordered.add(sessionTargets[0], "review the source");
  checkLines("entries follow target order, not insertion order", String(ordered.buildSummary(sessionTargets, "the proposed change")).split("\n"), [
    "Review comments on the proposed change:",
    "",
    "File: src/a.ts",
    "    - review the source",
    "",
    "File: README.md",
    "    - review the README",
  ]);
}

console.log("\n=== reviewRowWindow: the rows a viewport reaches ===");
{
  // The overlay builds only the rows this picks out, so `first`/`last`, `skip`
  // and `padding` are what its screen is made of: a fencepost here is a shifted
  // or half-blank review, not a broken row.
  const win = (heights, top, viewport) => {
    const w = reviewRowWindow(heights, top, viewport);
    return `[${w.first},${w.last},${w.skip},${w.padding}]`;
  };
  check("empty height list", win([], 0, 5), "[0,0,0,5]");
  check("top past the end of the body", win([3, 3], 10, 4), "[2,2,0,4]");
  check("top exactly at the end of the body", win([3, 3], 6, 4), "[2,2,0,4]");
  check("viewport taller than the body", win([2, 2], 0, 10), "[0,2,0,6]");
  check("one row taller than the viewport starts at its top", win([20], 0, 5), "[0,1,0,0]");
  check("one row taller than the viewport, scrolled into", win([20], 4, 5), "[0,1,4,0]");
  check("top on a row boundary", win([2, 3, 4], 2, 4), "[1,3,0,0]");
  check("top inside a row", win([2, 3, 4], 3, 2), "[1,2,1,0]");
  check("zero-height blocks are stepped over", win([0, 1, 0, 2], 0, 2), "[1,4,0,0]");
  check("a zero-height viewport draws nothing", win([5], 0, 0), "[0,0,0,0]");

  // The property behind those examples: drawn as the overlay draws it, the
  // picked rows are the lines a full body sliced to [top, top + viewport) showed
  // before — the visible result that must not change. Asserted over a spread of
  // shapes and offsets so an example cannot hide a fencepost.
  const body = (heights) => heights.flatMap((h, i) => Array.from({ length: h }, (_, j) => `${i}:${j}`));
  const naive = (heights, top, viewport) => {
    const out = body(heights).slice(top, top + viewport);
    while (out.length < viewport) out.push("");
    return out;
  };
  const drawn = (heights, top, viewport) => {
    const w = reviewRowWindow(heights, top, viewport);
    const out = [];
    for (let b = w.first; b < w.last && out.length < viewport; b++) {
      for (let i = b === w.first ? w.skip : 0; i < heights[b] && out.length < viewport; i++) out.push(`${b}:${i}`);
    }
    for (let i = 0; i < w.padding && out.length < viewport; i++) out.push("");
    return out;
  };
  let mismatches = 0;
  for (const heights of [[], [1], [20], [3, 3, 3], [1, 12, 1, 5], [0, 4, 0, 2], [7, 1, 9, 2, 1]]) {
    const total = heights.reduce((a, b) => a + b, 0);
    for (let top = 0; top <= total + 2; top++) {
      for (const viewport of [0, 1, 5, 12, 40]) {
        if (JSON.stringify(naive(heights, top, viewport)) !== JSON.stringify(drawn(heights, top, viewport))) mismatches++;
      }
    }
  }
  check("the drawn window equals the old full-body slice, over every shape and offset", mismatches, 0);
}

console.log("\n=== reviewRowHeight agrees with reviewRowLines, row for row ===");
{
  // The overlay decides what to draw from a row's height alone, so a height that
  // disagrees with the row's lines is a wrong window. One fixture carries all
  // four shapes: an expanded hunk (a row per diff line), a folded hunk whose
  // preview is longer than MAX_HUNK_LINES (12 preview lines plus the "… n more
  // lines" line), a hunk with two comments, and a file-level comment.
  const BIG = [
    "diff --git a/src/big.ts b/src/big.ts",
    "--- a/src/big.ts",
    "+++ b/src/big.ts",
    "@@ -1,3 +1,3 @@",
    " ctx",
    "-old",
    "+new",
    "@@ -20,2 +20,20 @@",
    ...Array.from({ length: 20 }, (_, i) => `+line ${i}`),
    "diff --git a/src/small.ts b/src/small.ts",
    "--- a/src/small.ts",
    "+++ b/src/small.ts",
    "@@ -1 +1 @@",
    "-before",
    "+after",
  ].join("\n");

  const files = openAllHunks(parseDiff(BIG, "unstaged"));
  // Fold two of the three hunks back: the first file's second one keeps a preview
  // longer than MAX_HUNK_LINES, the second file's is short, and the first file's
  // first hunk stays open (a row per diff line).
  files[0].hunks[1].expanded = false;
  files[1].hunks[0].expanded = false;
  const targets = diffTargets(files);
  const comments = new HunkComments(TG);
  comments.add(targets[0], "CH: split this file"); // the file row
  comments.add(targets[1], "why not const?"); // the first hunk, two comments
  comments.add(targets[1], "and this");
  const rows = reviewRows(files, comments);
  const render = (row) => reviewRowLines(row, { theme: TG, comments, selected: false, width: 200 });

  // A comment is a row of its own, directly under what it annotates.
  checkLines("the rows, in order", rows.map((r) => r.kind), ["file", "comment", "hunk", "comment", "comment", "line", "line", "line", "hunk", "file", "hunk"]);
  check("an expanded hunk is one row per diff line", rows.filter((r) => r.kind === "line").length, 3);
  check("a file row is its header alone", reviewRowHeight(rows[0], comments), 1);
  check("its comment: a row of its own", reviewRowHeight(rows[1], comments), 1);
  checkLines("at the comment indent, in the target's words", render(rows[1]), ["    warning:▸ CH: split this file"]);
  check("a hunk row is its header alone", reviewRowHeight(rows[2], comments), 1);
  check("a comment under it is one row each", [rows[3], rows[4]].map((r) => reviewRowHeight(r, comments)).join(","), "1,1");
  check("line row: itself only", reviewRowHeight(rows[5], comments), 1);
  check("folded hunk: header + 12 preview lines + the '… n more lines' line", reviewRowHeight(rows[8], comments), 14);
  check("folded hunk, short preview: header + its lines, no '… n' line", reviewRowHeight(rows[10], comments), 3);
  check("the folded preview names the lines it hides", render(rows[8]).at(-1).includes("8 more lines (space to unfold)"), true);

  const disagreement = rows
    .map((row, i) => ({ i, kind: row.kind, height: reviewRowHeight(row, comments), lines: render(row).length }))
    .filter((r) => r.height !== r.lines);
  checkLines(
    `every row's height equals its rendered line count (${rows.length} rows)`,
    disagreement.map((r) => `row ${r.i} (${r.kind}): height ${r.height}, lines ${r.lines}`),
    [],
  );
  const total = rows.reduce((sum, row) => sum + reviewRowHeight(row, comments), 0);
  check("the body is the sum of its rows", total, 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 14 + 1 + 3);
}

console.log("\n=== the review's line rows: preview indent, no marker, background on the text ===");
{
  // A line row reads like the preview line in its place, so expanding a hunk does
  // not shift its text sideways: same indent, no `▶ ` marker slot. The selection
  // is a background over the text alone — from its first printable character to
  // its last — not over the indent and not padded to the terminal width.
  const T = { fg: (c, text) => `<${c}>${text}</>`, bold: (text) => `<b>${text}</b>`, bg: (c, text) => `<bg:${c}>${text}</bg>` };

  // The same patch twice: expanded, for the line row; folded, for the preview
  // line its shape has to match.
  const openFiles = openAllHunks(parseDiff(PATCH, "unstaged"));
  const lineRow = reviewRows(openFiles).find((r) => r.kind === "line");
  const foldedFiles = parseDiff(PATCH, "unstaged");
  const hunkRow = reviewRows(foldedFiles).find((r) => r.kind === "hunk");
  const comments = new HunkComments(T);
  const render = (row, selected) => reviewRowLines(row, { theme: T, comments, selected, width: 200 });
  const previewLine = render(hunkRow, false)[1]; // [0] is the hunk header
  const previewIndent = "    "; // the review's previews indent two steps

  check("a line row is still one line tall", reviewRowHeight(lineRow, comments), 1);

  const unselected = render(lineRow, false)[0];
  check("unselected: byte-identical to the preview line it stands in for", unselected, previewLine);
  check("unselected: no background", unselected.includes("<bg:"), false);
  check("unselected: no marker", unselected.includes("▶"), false);
  check("unselected: the preview indent", unselected.startsWith(previewIndent), true);

  const selected = render(lineRow, true)[0];
  check("selected: the text carries the background", selected.includes("<bg:selectedBg>"), true);
  check("selected: no marker either", selected.includes("▶"), false);
  check(
    "selected: the background spans the text only, indent outside it",
    selected,
    previewIndent + "<bg:selectedBg>" + unselected.slice(previewIndent.length) + "</bg>",
  );
  check("selected: nothing is padded past the text", selected.endsWith("</bg>"), true);

  // Navigating to a hunk — its header row, not one of its lines — selects the whole
  // of it: the header, its comments and its diff lines all wear the background a
  // selected line wears. A line row selected on its own selects no hunk.
  const lines = (row, opts) => reviewRowLines(row, { theme: T, comments, width: 200, ...opts });
  const hunkHeader = (opts) => lines(hunkRow, opts)[0];
  // Every line of the row as one string: the shading is a substring check.
  const shade = (row, opts) => lines(row, opts).join("\n");
  check("hunk header, not selected: no marker, no background", hunkHeader({ selected: false }), previewIndent + "@@ -1,4 +1,5 @@");
  const onHead = { selected: true, selectedHunk: hunkRow.hunk };
  const cursorOnHead = hunkHeader(onHead);
  check("hunk header, selected: the row keeps its indent and marker", cursorOnHead.startsWith("  ▶ "), true);
  check("hunk header, selected: the marker stays outside the background", cursorOnHead.includes("▶ <bg:selectedBg>"), true);
  check(
    "hunk header, selected: the header text is what carries it",
    cursorOnHead.includes("<bg:selectedBg>") && cursorOnHead.includes("@@ -1,4 +1,5 @@") && cursorOnHead.endsWith("</bg>"),
    true,
  );
  // ...and the span is the text alone against real colour codes too, leaving the accent/bold codes and the marker outside.
  const ansi = { fg: (c, text) => `\x1b[38;5;2m${text}\x1b[39m`, bold: (t) => `\x1b[1m${t}\x1b[22m`, bg: (slot, text) => `<${slot}>${text}</>` };
  check(
    "hunk header, selected: it is the same span against real codes",
    reviewRowLines(hunkRow, { theme: ansi, comments, selected: true, width: 200 })[0],
    "  ▶ \x1b[38;5;2m\x1b[1m<selectedBg>@@ -1,4 +1,5 @@</>\x1b[22m\x1b[39m",
  );
  check("the selected hunk's preview lines wear it too", lines(hunkRow, onHead)[1].includes("<bg:selectedBg>"), true);

  // The same over an expanded hunk's line rows, and for a line space has selected.
  const openRows = reviewRows(openFiles, comments);
  const [first, second] = openFiles[0].hunks;
  const lineIn = (hunk) => openRows.find((r) => r.kind === "line" && r.hunk === hunk);
  check("a line of the selected hunk wears it too", shade(lineIn(first), { selected: false, selectedHunk: first }).includes("<bg:selectedBg>"), true);
  check("a line of another hunk wears nothing", shade(lineIn(second), { selected: false, selectedHunk: first }).includes("<bg:"), false);
  check("a line selected on its own wears it", shade(lineIn(first), { selected: true }).includes("<bg:selectedBg>"), true);
  check("...and selects no hunk around it", hunkHeader({ selected: false }), previewIndent + "@@ -1,4 +1,5 @@");
  const markedLines = new LineSelection();
  markedLines.cycle(first, lineIn(first).lineIndex);
  check(
    "a line space selected keeps its own shade",
    shade(lineIn(first), { selected: false, selection: markedLines }).includes("<bg:searchMatchBg>"), true,
  );
  const noted = new HunkComments(T);
  noted.add({ key: first.id, path: openFiles[0].path, header: first.header, indent: 3 }, "why?");
  const commentRow = reviewRows(openFiles, noted).find((r) => r.kind === "comment" && r.hunk === first);
  check("the selected hunk's comment row wears it too", shade(commentRow, { selected: false, selectedHunk: first, comments: noted }).includes("<bg:selectedBg>"), true);
}

console.log("\n=== ←/→ walk the tree ===");

// The fixture is built by reviewRows, so these are the rows the surfaces see.
// A step's index is post-change, so the assertions apply it first and then look
// at where the cursor landed — which is the only way to catch an off-by-one
// introduced by opening a node (that is what makes the index move).
const hunkOf = (id, lines, extra = {}) => ({
  id,
  header: "@@ -1 +1 @@",
  lines,
  patch: "",
  oldStart: 1,
  oldCount: 1,
  newStart: 1,
  newCount: 1,
  expanded: false,
  showPreview: true,
  ...extra,
});
const fileOf = (path, hunks, expanded = true) => ({ type: "file", path, section: "unstaged", hunks, expanded });

const at = (files, pred) => reviewRows(files).findIndex(pred);
const fileRow = (f) => (r) => r.kind === "file" && r.file === f;
const hunkRow = (h) => (r) => r.kind === "hunk" && r.hunk === h;
const lineRow = (h, i) => (r) => r.kind === "line" && r.hunk === h && r.lineIndex === i;

/** Apply a step the way the surfaces do, then say where the cursor landed. */
const walk = (files, index, dir) => {
  const step = treeWalk(reviewRows(files), index, dir);
  if (step.open) step.open.expanded = true;
  if (step.expandHunk) toggleHunkExpanded(step.expandHunk);
  const rows = reviewRows(files);
  return { row: rows[step.index], index: step.index };
};

{
  const a = fileOf("a.ts", [hunkOf("h1", [" one", "+two"]), hunkOf("h2", [" three"])]);
  const b = fileOf("b.ts", [hunkOf("h3", [" four"])], false);
  const files = [a, b];

  check(
    "the fixture is two files, the second closed",
    reviewRows(files).map((r) => r.kind).join(","),
    "file,hunk,hunk,file",
  );

  // ← out of the tree, touching nothing: ←/→ navigate, Tab and Enter close
  check("← from a hunk goes to its file", walk(files, at(files, hunkRow(a.hunks[1])), "left").row.kind, "file");
  check("← from a hunk does not fold it", a.hunks[1].expanded, false);

  const outOfFile = walk(files, at(files, fileRow(a)), "left");
  check("← leaves a file open on the way out", a.expanded, true);
  check("...and with no section above it stays", outOfFile.row.kind, "file");

  const fromClosed = walk(files, at(files, fileRow(b)), "left");
  check("← from a closed file with no section stays too", fromClosed.index, at(files, fileRow(b)));
  check("...and does not open it", b.expanded, false);

  // → into the tree
  const opens = walk(files, at(files, fileRow(b)), "right");
  check("→ from a closed file opens it", b.expanded, true);
  check("...and lands on its first hunk", opens.row.hunk, b.hunks[0]);

  const intoHunks = walk(files, at(files, fileRow(a)), "right");
  check("→ from an open file lands on its first hunk", intoHunks.row.hunk, a.hunks[0]);

  const expands = walk(files, at(files, hunkRow(a.hunks[0])), "right");
  check("→ from a hunk expands it", a.hunks[0].expanded, true);
  check("...and lands on its first line", expands.row.lineIndex, 0);
  check("...which is a line row", expands.row.kind, "line");

  const again = walk(files, at(files, hunkRow(a.hunks[0])), "right");
  check("→ on an expanded hunk steps into it", again.row.kind, "line");
  check("→ never folds a hunk", a.hunks[0].expanded, true);

  check("← from a line goes to its hunk", walk(files, at(files, lineRow(a.hunks[0], 1)), "left").row.kind, "hunk");
  check("→ from a line has nothing under it", walk(files, at(files, lineRow(a.hunks[0], 1)), "right").row.kind, "line");

  // Rows that carry no tree at all
  const empty = fileOf("empty.bin", [], false);
  const openEmpty = treeWalk(reviewRows([empty]), 0, "right");
  check("a file with no hunks opens and stays", openEmpty.open, empty);
  check("...at its own row", openEmpty.index, 0);
  check("an empty row list is a no-op", treeWalk([], 0, "right").index, 0);
  check("an index past the end is a no-op", treeWalk(reviewRows(files), 99, "left").index, 99);
  check("a row kind with no tree is a no-op", treeWalk([{ kind: "section" }], 0, "right").index, 0);
  check("...and so is ← on it", treeWalk([{ kind: "section" }], 0, "left").index, 0);
}

{
  // Sections are a level of the working-tree tree alone — the review surfaces
  // have none — and a collapsed one's files are not rows until it opens, so the
  // landing index below is the child that opening reveals.
  const a = fileOf("a.ts", [hunkOf("s1", [" one"])]);
  const section = { expanded: true, files: [a] };
  const rows = [{ kind: "section", node: section }, { kind: "file", file: a }];

  check("← from a file steps out to its section", treeWalk(rows, 1, "left").index, 0);
  check("...leaving the file open", a.expanded, true);

  const atTop = treeWalk(rows, 0, "left");
  check("← on a section has nowhere further to go", atTop.index, 0);
  check("...and does not collapse it", section.expanded, true);

  const closedSection = { expanded: false, files: [a] };
  const enters = treeWalk([{ kind: "section", node: closedSection }], 0, "right");
  check("→ on a collapsed section opens it", enters.open, closedSection);
  check("...and lands on the file it revealed", enters.index, 1);

  const intoOpen = treeWalk(rows, 0, "right");
  check("→ on an open section lands on its first file", intoOpen.index, 1);
  check("...without reopening it", intoOpen.open, undefined);

  const emptySection = { expanded: false, files: [] };
  const nothing = treeWalk([{ kind: "section", node: emptySection }], 0, "right");
  check("→ on an empty section opens it and stays", nothing.index, 0);
  check("...rather than skipping past it", nothing.open, emptySection);

  // Comments are rows in the same tree: ← leaves one for what it annotates.
  const commented = new HunkComments(TG);
  const cTargets = diffTargets(files);
  commented.add(cTargets[0], "about the file");
  commented.add(cTargets[1], "about the hunk");
  const cRows = reviewRows(files, commented);
  const cAt = (pred) => cRows.findIndex(pred);
  const fileComment = cAt((r) => r.kind === "comment" && !r.hunk);
  const hunkComment = cAt((r) => r.kind === "comment" && !!r.hunk);
  check("a file comment sits under its file row", cRows[fileComment - 1].kind, "file");
  check("a hunk comment sits under its hunk row", cRows[hunkComment - 1].kind, "hunk");
  check("← from a file comment goes to the file", cRows[treeWalk(cRows, fileComment, "left").index].kind, "file");
  check("← from a hunk comment goes to its own hunk", cRows[treeWalk(cRows, hunkComment, "left").index].hunk, cRows[hunkComment].hunk);
  check("→ from a comment has nothing under it", treeWalk(cRows, fileComment, "right").index, fileComment);

  // After one is dropped the row list is shorter, so the cursor follows the comment
  // that took its place — or goes back to what the comments hang under.
  const twoOnOneHunk = new HunkComments(TG);
  twoOnOneHunk.add(cTargets[1], "first");
  twoOnOneHunk.add(cTargets[1], "second");
  const withTwo = reviewRows(files, twoOnOneHunk);
  const firstOfTwo = withTwo.findIndex((r) => r.kind === "comment" && r.index === 0);
  twoOnOneHunk.removeAt(cTargets[1], 0);
  const afterOne = reviewRows(files, twoOnOneHunk);
  check("...lands on the comment that takes its place", rowAfterCommentRemoval(afterOne, cTargets[1], 0), firstOfTwo);
  check("...which is the other one", afterOne[firstOfTwo].index, 0);
  twoOnOneHunk.removeAt(cTargets[1], 0);
  const afterBoth = reviewRows(files, twoOnOneHunk);
  check("...and with none left, on the hunk they were on", afterBoth[rowAfterCommentRemoval(afterBoth, cTargets[1], 0)].kind, "hunk");
  const stranger = { key: "elsewhere", path: "src/a.ts", header: "@@ -99,1 +99,1 @@", indent: 3 };
  check("a target that is not in these rows gives nothing", rowAfterCommentRemoval(afterBoth, stranger, 0), -1);
}

console.log("\n=== space starts a selection, the arrows extend it, space settles it ===");
{
  // newStart/oldStart are 5 and the hunk is: context, a deletion, the addition
  // that replaces it, then two context lines — so the two sides agree on the
  // line numbers except across that change.
  const numbered = hunkOf("n1", [" one", "-two", "+TWO", " three", " four"], {
    newStart: 5, oldStart: 5, newCount: 4, oldCount: 4,
  });
  const marker = hunkOf("n2", [" a", "\\ No newline at end of file"], { newStart: 1, oldStart: 1 });

  check("a line of context", lineRef(numbered, [0]), "line 5");
  check("a removed line", lineRef(numbered, [1]), "old line 6");
  check("an added line", lineRef(numbered, [2]), "line 6");
  check("the pair that replaced it", lineRef(numbered, [1, 2]), "line 6");
  check("across the change, both sides are named", lineRef(numbered, [0, 1]), "line 5 (old 5-6)");
  check("a run of context", lineRef(numbered, [0, 3]), "lines 5-7");
  check("every line of the hunk", lineRef(numbered, [0, 1, 2, 3, 4]), "lines 5-8");
  check("nothing selected, nothing to name", lineRef(numbered, []), undefined);
  check("the no-newline marker is not a line", lineRef(marker, [1]), undefined);
  check("a combined hunk falls back to its own lines", lineRef(hunkOf("c1", ["+a", "+b"], { combined: true }), [0, 1]), "hunk lines 1-2");
  check("...a single one too", lineRef(hunkOf("c1", ["+a"], { combined: true }), [0]), "hunk line 1");

  const sel = new LineSelection();
  check("nothing selected to start", sel.mode, "off");
  check("...and no hunk to hold a cursor in", sel.hunk, null);
  sel.cycle(numbered, 2);
  check("the first space starts a selection", sel.mode, "selecting");
  check("...on the cursor's line alone", sel.lines.join(","), "2");
  check("...which lights up from the start", sel.has(numbered, 2), true);
  check("...and the hunk holds the cursor from here", sel.hunk === numbered, true);
  sel.extend(numbered, 4);
  check("moving extends the range under the cursor", sel.lines.join(","), "2,3,4");
  check("...and every line in it lights up", [0, 1, 2, 3, 4].map((i) => sel.has(numbered, i)).join(","), "false,false,true,true,true");
  sel.extend(numbered, 0);
  check("moving back shrinks it, and past the anchor flips sides", sel.lines.join(","), "0,1,2");
  sel.cycle(numbered, 0);
  check("the second space settles it", sel.mode, "selected");
  check("...on the range it had", sel.lines.join(","), "0,1,2");
  sel.extend(numbered, 4);
  check("...and moving no longer reshapes it", sel.lines.join(","), "0,1,2");
  sel.cycle(numbered, 4);
  check("the third space drops it", sel.mode, "off");
  check("...leaving nothing selected", sel.lines.length, 0);

  const upward = new LineSelection();
  upward.cycle(numbered, 3);
  upward.extend(numbered, 1);
  check("the range runs from the anchor either way", upward.lines.join(","), "1,2,3");
  check("...and a range over context alone needs one number", lineRef(numbered, upward.lines), "lines 6-7");

  // A selection is about the change in front of you, so starting one in another hunk
  // starts over rather than reaching across.
  const other = hunkOf("n3", [" x"]);
  const crossing = new LineSelection();
  crossing.cycle(numbered, 1);
  crossing.cycle(other, 0);
  check("starting one in another hunk starts over", crossing.mode, "selecting");
  check("...in that hunk", crossing.hunk === other, true);
  check("...forgetting the first", crossing.has(numbered, 1), false);
  crossing.extend(numbered, 2);
  check("a cursor in another hunk cannot extend it", crossing.lines.join(","), "0");
  crossing.clear();
  check("clear drops the selection", crossing.mode, "off");

  const spoken = new LineSelection();
  check("nothing selected reads as nothing", selectionMessage(spoken), "Selection cleared.");
  spoken.cycle(numbered, 0);
  check("a selection being made names its line", selectionMessage(spoken), "Selecting line 5: ↑/↓ extend, space selects.");
  spoken.extend(numbered, 3);
  check("...and follows the range as it grows", selectionMessage(spoken), "Selecting lines 5-7: ↑/↓ extend, space selects.");
  spoken.cycle(numbered, 3);
  check("a settled selection names its lines", selectionMessage(spoken), "4 lines selected: lines 5-7");
  spoken.cycle(numbered, 3);
  check("...and dropping it says so", selectionMessage(spoken), "Selection cleared.");
  const onlyMarker = new LineSelection();
  onlyMarker.cycle(marker, 1);
  check("a selection with no numbers to name still counts", selectionMessage(onlyMarker), "Selecting 1 line: ↑/↓ extend, space selects.");
  onlyMarker.cycle(marker, 1);
  check("...and once settled too", selectionMessage(onlyMarker), "1 line selected.");

  const spread = fileOf("a.ts", [
    hunkOf("r1", [" one", "+two"], { expanded: true }),
    hunkOf("r2", [" x", "+y"], { expanded: true }),
  ]);
  const rows = reviewRows([spread]);
  check("the rows a selection can live in", rows.map((r) => r.kind).join(","), "file,hunk,line,line,hunk,line,line");
  check("the first hunk's lines", JSON.stringify(lineRowRange(rows, spread.hunks[0])), '{"first":2,"last":3}');
  check("the second hunk's lines", JSON.stringify(lineRowRange(rows, spread.hunks[1])), '{"first":5,"last":6}');
  const folded = fileOf("b.ts", [hunkOf("r3", [" z"])]);
  check("a folded hunk has no line rows", lineRowRange(reviewRows([folded]), folded.hunks[0]), undefined);

  // The shade runs from the first print character to the last, so the colour codes
  // around the text (control codes, not print characters) stay outside it and go on
  // colouring it, and the whitespace either side of the text stays unlit.
  const shade = { bg: (slot, text) => `<${slot}>${text}</>` };
  const green = (text) => `\x1b[38;5;2m${text}\x1b[39m`;
  check("an added line keeps its marker, loses the padding", lineText(green("+  foo  "), { cursor: false, marked: true }, shade), "\x1b[38;5;2m<searchMatchBg>+  foo</>  \x1b[39m");
  check("a context line starts at its first word", lineText(green("     if (x)   "), { cursor: false, marked: true }, shade), "\x1b[38;5;2m     <searchMatchBg>if (x)</>   \x1b[39m");
  check("the cursor's shade covers the same", lineText(green("  +foo  "), { cursor: true, marked: false }, shade), "\x1b[38;5;2m  <selectedBg>+foo</>  \x1b[39m");
  check("the cursor wins where the two meet", lineText("+foo", { cursor: true, marked: true }, shade), "<selectedBg>+foo</>");
  check("a blank line has nothing to light", lineText(green("   "), { cursor: false, marked: true }, shade), green("   "));
  check("an empty line neither", lineText("", { cursor: true, marked: true }, shade), "");
  check("an unmarked line is left exactly as it was", lineText(green(" +foo "), { cursor: false, marked: false }, shade), green(" +foo "));
  check("the span of a styled line", JSON.stringify(printSpan("\x1b[1m  +x  \x1b[0m")), "[6,8]");
  check("a line of nothing but whitespace has no span", printSpan("\x1b[1m   \x1b[0m"), undefined);
  check("and neither has an empty one", printSpan(""), undefined);
  check("no escapes at all still trims", JSON.stringify(printSpan("  hi  ")), "[2,4]");

  check("a comment without a reference", commentLine({ text: "hi" }), "hi");
  check("a comment with one", commentLine({ text: "hi", ref: "lines 3-4" }), "lines 3-4: hi");

  const withRef = new HunkComments(TG);
  withRef.add(hunkTarget, "rename this", "lines 5-8");
  withRef.add(hunkTarget, "and this");
  checkLines("the summary names the lines, and leaves plain comments alone", String(withRef.buildSummary(targets)).split("\n"), [
    "Review comments on the current git changes:",
    "",
    "File: src/a.ts",
    "  @@ -1,4 +1,5 @@",
    "    - lines 5-8: rename this",
    "",
    "File: src/a.ts",
    "  @@ -1,4 +1,5 @@",
    "    - and this",
  ]);
}

console.log("\n=== key hints wrap to the width, whole items per line ===");
{
  const items = ["a one", "b two", "c three", "d four"];
  checkLines("everything on one line when it fits", packHints(items, 200), ["a one · b two · c three · d four"]);
  checkLines("a narrow line takes what fits", packHints(items, 16), ["a one · b two", "c three · d four"]);
  checkLines("and an item is never split to make it fit", packHints(["aaaa", "bbbb", "cccc"], 11), ["aaaa · bbbb", "cccc"]);
  checkLines("an item wider than the line keeps one to itself", packHints(["aa", "a very long item", "bb"], 8), ["aa", "a very long item", "bb"]);
  checkLines("a hint written as one string splits on its separator", hintLines("j/k move · c comment · q send", 20), ["j/k move · c comment", "q send"]);
  checkLines("nothing to hint, nothing to draw", packHints([], 40), []);
  check("colour codes are not width", packHints(["\u001b[2maaaa\u001b[0m", "\u001b[2mbbbb\u001b[0m"], 11).length, 1);
  check("...even when they are what makes it too wide", packHints(["\u001b[2maaaa\u001b[0m", "\u001b[2mbbbb\u001b[0m"], 10).length, 2);
}

console.log("\n=== hint groups flow as one line, splitting at the group ===");
{
  const groups = [
    ["a1", "a2"],
    ["b1", "b2", "b3"],
  ];
  checkLines("one flowing line when it all fits", flowHints(groups, 200), ["a1 · a2 ·· b1 · b2 · b3"]);
  checkLines("a group that does not fit starts the next line", flowHints(groups, 16), [
    "a1 · a2",
    "b1 · b2 · b3",
  ]);
  checkLines("groups are marked by an extra dot", flowHints([["a1"], ["b1"]], 200), ["a1 ·· b1"]);
  checkLines("a group longer than the line is the only thing split inside", flowHints([["aa", "bb", "cc"]], 9), ["aa · bb", "cc"]);
  checkLines("no groups, no lines", flowHints([], 40), []);
  checkLines("colour codes are not width", flowHints([["\u001b[2maa\u001b[0m", "\u001b[2mbb\u001b[0m"], ["\u001b[2mcc\u001b[0m"]], 11), [
    "\u001b[2maa\u001b[0m · \u001b[2mbb\u001b[0m",
    "\u001b[2mcc\u001b[0m",
  ]);
}

console.log();
if (failures.length) {
  console.log(`${failures.length} FAILURE(S):`);
  for (const f of failures) console.log(`  - ${f}`);
  process.exit(1);
}
console.log("pi-magit comment machinery verified");
