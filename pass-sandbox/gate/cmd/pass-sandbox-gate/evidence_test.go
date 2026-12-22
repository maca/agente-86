package main

import (
	"strings"
	"testing"

	"pass-sandbox-gate/internal/sysinfo"
)

// The evidence is the pane text: the command exactly as it was given to
// pass-sandbox-exec (quoted, so argument boundaries survive), multi-line when
// it is a wrapped script, beside the justification.
func TestEvidenceCarriesTheFullCommand(t *testing.T) {
	g, s := newGate(t)
	const rootPID = 700
	script := "for msg in one two; do\n  git commit --allow-empty -m \"$msg\"\n  break\ndone\n"
	tree := &fakeTree{procs: map[int]sysinfo.Proc{
		rootPID: {PID: rootPID, PPID: 1, Start: 5,
			Exe:  "/nix/store/x-bin/bash",
			Argv: []string{"bash", "-c", script}},
	}}
	tree.install(t)
	sess := register(t, g, s, tree, rootPID, "/nix/store/x/bin/pass-sandbox-exec",
		[]string{"bash", "-c", script})
	sess.Justify = "sign the release commit"

	ev := plain(g.evidence(sess, tree.procs[rootPID], "sign commit"))

	if !strings.Contains(ev, "command: bash -c 'for msg in one two; do\n") {
		t.Errorf("evidence did not carry the multi-line command:\n%s", ev)
	}
	if !strings.Contains(ev, "because: sign the release commit") {
		t.Errorf("evidence dropped the justification:\n%s", ev)
	}
}

// A script given with --script is shown as shell source (which is what the
// highlighter lexes), not wrapped in a quoted `bash -c` argument.
func TestEvidenceRendersAScriptAsShell(t *testing.T) {
	g, s := newGate(t)
	const rootPID = 700
	script := "for msg in one two; do\n  git commit --allow-empty -m \"$msg\"\n  break\ndone\n"
	tree := &fakeTree{procs: map[int]sysinfo.Proc{
		rootPID: {PID: rootPID, PPID: 1, Start: 5, Exe: "/nix/store/x-bin/bash",
			Argv: []string{"/nix/store/x-bin/bash", "-c", script}},
	}}
	tree.install(t)
	fields := map[string]string{}
	sess := g.register(s, rootPID, []string{"/nix/store/x-bin/bash", "-c", script}, "/work", "", script, fields)

	ev := plain(g.evidence(sess, tree.procs[rootPID], "sign commit"))
	if !strings.Contains(ev, "command: for msg in one two; do\n") {
		t.Errorf("script was not rendered as shell source:\n%s", ev)
	}
}

// Control bytes in a command must not reach the pane raw: the formatter
// re-emits token text, so an escape sequence would repaint the dialog.
func TestEvidenceEscapesControlBytes(t *testing.T) {
	g, s := newGate(t)
	const rootPID = 700
	tree := &fakeTree{procs: map[int]sysinfo.Proc{
		rootPID: {PID: rootPID, PPID: 1, Start: 5,
			Exe:  "/nix/store/x-git/bin/git",
			Argv: []string{"git", "commit", "-m", "x\x1b[2Ky"}},
	}}
	tree.install(t)
	sess := register(t, g, s, tree, rootPID, "/nix/store/x/bin/pass-sandbox-exec",
		[]string{"git", "commit", "-m", "x\x1b[2Ky"})

	ev := g.evidence(sess, tree.procs[rootPID], "sign commit")
	// The one ESC the highlighter itself emits is fine; the command's own ESC
	// must appear only as the visible \x1b text.
	if strings.Contains(plain(ev), "\x1b") {
		t.Errorf("a raw escape byte survived into the pane text:\n%q", ev)
	}
	if !strings.Contains(plain(ev), `\x1b`) {
		t.Errorf("the command's escape byte was dropped instead of shown:\n%q", plain(ev))
	}
}

// A newline inside an argument is a real newline on the pane (the bounded
// Assuan copy still escapes it; QuoteArg's test covers that side).
func TestEvidenceRendersAMultilineArgument(t *testing.T) {
	g, s := newGate(t)
	const rootPID = 700
	tree := &fakeTree{procs: map[int]sysinfo.Proc{
		rootPID: {PID: rootPID, PPID: 1, Start: 5,
			Exe:  "/nix/store/x-git/bin/git",
			Argv: []string{"git", "commit", "-m", "line one\nline two"}},
	}}
	tree.install(t)
	sess := register(t, g, s, tree, rootPID, "/nix/store/x/bin/pass-sandbox-exec",
		[]string{"git", "commit", "-m", "line one\nline two"})

	ev := plain(g.evidence(sess, tree.procs[rootPID], "sign commit"))
	if !strings.Contains(ev, "command: git commit -m 'line one\nline two'") {
		t.Errorf("multi-line argument not rendered multi-line:\n%s", ev)
	}
}
