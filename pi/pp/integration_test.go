package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

func TestHandoffAbsentAndExistingClone(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	repository := newSourceRepository(t, home)
	destination := filepath.Join(home, "destination")
	modifySource(t, repository)
	base := gitTest(t, repository, "rev-parse", "HEAD")
	makeSessions(t, filepath.Join(repository, ".pi", "sessions"), repository)
	before := snapshotTree(t, repository)
	beforeStatus := gitTest(t, repository, "status", "--porcelain=v1", "--ignored=matching", "-z")

	code, stdout, stderr := runPP(t, "local:"+repository+":feature", destination+":handoff")
	if code != 0 {
		t.Fatalf("pp failed (%d): %s", code, stderr)
	}
	worktree := filepath.Join(destination, "worktrees", "handoff")
	if stdout != "cd "+shellQuote(worktree)+" && pi --continue\n" {
		t.Fatalf("unexpected stdout: %q", stdout)
	}
	assertTransferredState(t, repository, worktree, base)
	assertSessions(t, repository, worktree, "canonical")
	assertSourceUnchanged(t, repository, before, beforeStatus)

	writeTestFile(t, filepath.Join(destination, "clone-marker"), []byte("keep me"))
	writeTestFile(t, filepath.Join(repository, "notes.txt"), []byte("updated untracked\n"))
	code, stdout, stderr = runPP(t, "local:"+repository+":feature", destination+":handoff2")
	if code != 0 {
		t.Fatalf("existing-clone pp failed (%d): %s", code, stderr)
	}
	secondWorktree := filepath.Join(destination, "worktrees", "handoff2")
	if stdout != "cd "+shellQuote(secondWorktree)+" && pi --continue\n" {
		t.Fatalf("unexpected second stdout: %q", stdout)
	}
	data, err := os.ReadFile(filepath.Join(secondWorktree, "notes.txt"))
	if err != nil || string(data) != "updated untracked\n" {
		t.Fatalf("updated untracked file missing: %q, %v", data, err)
	}
	if _, err := os.Stat(filepath.Join(destination, "clone-marker")); err != nil {
		t.Fatalf("existing clone was replaced: %v", err)
	}

	gitTest(t, destination, "branch", "handoff-2", base)
	oldOpenTTY := openTTY
	openTTY = func() (io.ReadWriteCloser, error) { return nil, errors.New("no tty") }
	defer func() { openTTY = oldOpenTTY }()
	code, stdout, stderr = runPP(t, "local:"+repository+":feature", destination+":handoff")
	if code == 0 || stdout != "" {
		t.Fatalf("collision succeeded: code=%d stdout=%q", code, stdout)
	}
	explicit := "pp " + shellQuote("local:"+repository+":feature") + " " + shellQuote(destination+":handoff-3")
	if !strings.Contains(stderr, explicit) {
		t.Fatalf("collision did not suggest %q: %s", explicit, stderr)
	}
	if pathExists(filepath.Join(destination, "worktrees", "handoff-3")) {
		t.Fatal("collision created a worktree")
	}
}

func TestDefaultBranchHierarchyAndFlatWorktree(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	repository := newSourceRepository(t, home)
	gitTest(t, repository, "branch", "-m", "feature", "feature/parser")
	makeSessions(t, filepath.Join(repository, ".pi", "sessions"), repository)
	destination := filepath.Join(home, "destination")
	if err := os.MkdirAll(destination, 0o755); err != nil {
		t.Fatal(err)
	}
	code, stdout, stderr := runPP(t, "local:"+repository+":feature/parser", destination)
	if code != 0 {
		t.Fatalf("pp failed: %s", stderr)
	}
	worktree := filepath.Join(destination, "worktrees", "local-feature-parser")
	if stdout != "cd "+shellQuote(worktree)+" && pi --continue\n" {
		t.Fatalf("unexpected stdout: %q", stdout)
	}
	if got := gitTest(t, worktree, "symbolic-ref", "--short", "HEAD"); got != "local/feature/parser" {
		t.Fatalf("destination branch = %q", got)
	}
}

func TestHandoffDefaultsToMainWorktreeBranch(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	repository := newSourceRepository(t, home)
	gitTest(t, repository, "checkout", "main")
	linked := filepath.Join(home, "linked-nondefault")
	gitTest(t, repository, "worktree", "add", linked, "feature")
	writeTestFile(t, filepath.Join(repository, "text.txt"), []byte("main worktree change\n"))
	writeTestFile(t, filepath.Join(repository, "main-only.txt"), []byte("main untracked\n"))
	writeTestFile(t, filepath.Join(linked, "text.txt"), []byte("linked nondefault change\n"))
	writeTestFile(t, filepath.Join(linked, "linked-only.txt"), []byte("linked untracked\n"))
	destination := filepath.Join(home, "destination")

	code, stdout, stderr := runPP(t, "local:"+linked, destination)
	if code != 0 {
		t.Fatalf("pp with omitted branch failed: %s", stderr)
	}
	worktree := filepath.Join(destination, "worktrees", "local-main")
	if stdout != "cd "+shellQuote(worktree)+" && pi --continue\n" {
		t.Fatalf("unexpected stdout: %q", stdout)
	}
	if got := gitTest(t, worktree, "symbolic-ref", "--short", "HEAD"); got != "local/main" {
		t.Fatalf("destination branch = %q, want local/main", got)
	}
	data, err := os.ReadFile(filepath.Join(worktree, "text.txt"))
	if err != nil || string(data) != "main worktree change\n" {
		t.Fatalf("default did not use the main worktree: %q, %v", data, err)
	}
	if _, err := os.Stat(filepath.Join(worktree, "main-only.txt")); err != nil {
		t.Fatalf("main worktree untracked file missing: %v", err)
	}
	if _, err := os.Stat(filepath.Join(worktree, "linked-only.txt")); !os.IsNotExist(err) {
		t.Fatalf("linked nondefault worktree file leaked into default handoff: %v", err)
	}
}

func TestHandoffUsesLinkedSourceWorktree(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	repository := newSourceRepository(t, home)
	linked := filepath.Join(home, "linked-worktree")
	gitTest(t, repository, "checkout", "main")
	gitTest(t, repository, "worktree", "add", linked, "feature")
	writeTestFile(t, filepath.Join(repository, "text.txt"), []byte("main worktree only\n"))
	writeTestFile(t, filepath.Join(linked, "text.txt"), []byte("linked worktree change\n"))
	writeTestFile(t, filepath.Join(linked, "from-linked.txt"), []byte("linked untracked\n"))
	makeSessions(t, filepath.Join(linked, ".pi", "sessions"), linked)
	beforeRepository := snapshotTree(t, repository)
	beforeLinked := snapshotTree(t, linked)
	beforeStatus := gitTest(t, linked, "status", "--porcelain=v1", "--ignored=matching", "-z")
	destination := filepath.Join(home, "destination")

	code, _, stderr := runPP(t, "local:"+repository+":feature", destination+":linked")
	if code != 0 {
		t.Fatalf("pp failed: %s", stderr)
	}
	worktree := filepath.Join(destination, "worktrees", "linked")
	data, err := os.ReadFile(filepath.Join(worktree, "text.txt"))
	if err != nil || string(data) != "linked worktree change\n" {
		t.Fatalf("wrong source worktree: %q, %v", data, err)
	}
	if _, err := os.Stat(filepath.Join(worktree, "from-linked.txt")); err != nil {
		t.Fatalf("linked untracked file missing: %v", err)
	}
	assertSessions(t, linked, worktree, "canonical")
	assertSourceUnchanged(t, linked, beforeLinked, beforeStatus)
	if !reflect.DeepEqual(beforeRepository, snapshotTree(t, repository)) {
		t.Fatal("main source worktree changed")
	}
}

func TestHandoffRejectsSourceBranchWithoutWorktree(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	repository := newSourceRepository(t, home)
	gitTest(t, repository, "checkout", "main")
	writeTestFile(t, filepath.Join(repository, "text.txt"), []byte("main-only change\n"))
	makeSessions(t, filepath.Join(repository, ".pi", "sessions"), repository)
	destination := filepath.Join(home, "destination")

	code, stdout, stderr := runPP(t, "local:"+repository+":feature", destination+":feature-handoff")
	if code == 0 || stdout != "" {
		t.Fatalf("handoff without a source worktree succeeded: code=%d stdout=%q", code, stdout)
	}
	if !strings.Contains(stderr, `source branch "feature" is not checked out`) || !strings.Contains(stderr, "worktree add WORKTREE_PATH") {
		t.Fatalf("error is not actionable: %s", stderr)
	}
	if pathExists(destination) {
		t.Fatal("main worktree files or sessions leaked into a feature handoff")
	}
}

func TestHandoffLegacySessions(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	repository := newSourceRepository(t, home)
	legacy := filepath.Join(home, ".pi", "agent", "sessions", legacySessionDirectory(repository))
	makeSessions(t, legacy, repository)
	destination := filepath.Join(home, "destination")
	code, _, stderr := runPP(t, "local:"+repository+":feature", destination+":legacy")
	if code != 0 {
		t.Fatalf("pp failed: %s", stderr)
	}
	worktree := filepath.Join(destination, "worktrees", "legacy")
	assertSessions(t, repository, worktree, "legacy")
}

func TestHandoffEmptyCanonicalAndLegacySessions(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	repository := newSourceRepository(t, home)
	if err := os.MkdirAll(filepath.Join(repository, ".pi", "sessions"), 0o755); err != nil {
		t.Fatal(err)
	}
	legacy := filepath.Join(home, ".pi", "agent", "sessions", legacySessionDirectory(repository))
	makeSessions(t, legacy, repository)
	destination := filepath.Join(home, "destination")
	code, _, stderr := runPP(t, "local:"+repository+":feature", destination+":legacy")
	if code != 0 {
		t.Fatalf("pp failed: %s", stderr)
	}
	assertSessions(t, repository, filepath.Join(destination, "worktrees", "legacy"), "legacy")
}

func TestHandoffMergesCanonicalAndLegacySessions(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	repository := newSourceRepository(t, home)
	legacy := filepath.Join(home, ".pi", "agent", "sessions", legacySessionDirectory(repository))
	makeSessions(t, legacy, repository)
	child, err := os.ReadFile(filepath.Join(legacy, "child.jsonl"))
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(filepath.Join(legacy, "child.jsonl")); err != nil {
		t.Fatal(err)
	}
	canonical := filepath.Join(repository, ".pi", "sessions")
	writeTestFile(t, filepath.Join(canonical, "child.jsonl"), child)
	mtime := time.Unix(1_700_000_123, 0)
	if err := os.Chtimes(filepath.Join(canonical, "child.jsonl"), mtime, mtime); err != nil {
		t.Fatal(err)
	}
	destination := filepath.Join(home, "destination")
	code, _, stderr := runPP(t, "local:"+repository+":feature", destination+":merged")
	if code != 0 {
		t.Fatalf("pp failed: %s", stderr)
	}
	assertSessions(t, repository, filepath.Join(destination, "worktrees", "merged"), "merged")
}

func TestHandoffRejectsDivergentSessionDuplicates(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	repository := newSourceRepository(t, home)
	canonical := filepath.Join(repository, ".pi", "sessions")
	legacy := filepath.Join(home, ".pi", "agent", "sessions", legacySessionDirectory(repository))
	makeSessions(t, canonical, repository)
	makeSessions(t, legacy, repository)
	destination := filepath.Join(home, "destination")
	code, stdout, stderr := runPP(t, "local:"+repository+":feature", destination+":divergent")
	if code == 0 || stdout != "" || !strings.Contains(stderr, "divergent session file child.jsonl") {
		t.Fatalf("divergent sessions did not fail explicitly: code=%d stdout=%q stderr=%s", code, stdout, stderr)
	}
	if pathExists(destination) {
		t.Fatal("incomplete clone remains after divergent session failure")
	}
}

func TestHandoffCleanup(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	repository := newSourceRepository(t, home)
	sessions := filepath.Join(repository, ".pi", "sessions")
	writeTestFile(t, filepath.Join(sessions, "broken.jsonl"), []byte("not json\n"))
	before := snapshotTree(t, repository)
	beforeStatus := gitTest(t, repository, "status", "--porcelain=v1", "--ignored=matching", "-z")
	destination := filepath.Join(home, "new-clone")
	code, stdout, stderr := runPP(t, "local:"+repository+":feature", destination+":cleanup")
	if code == 0 || stdout != "" || !strings.Contains(stderr, "read session header") {
		t.Fatalf("malformed session did not fail cleanly: code=%d stdout=%q stderr=%s", code, stdout, stderr)
	}
	if pathExists(destination) {
		t.Fatal("incomplete new clone was not removed")
	}
	assertSourceUnchanged(t, repository, before, beforeStatus)

	existing := filepath.Join(home, "existing-clone")
	gitTest(t, "", "clone", "--no-checkout", repository, existing)
	code, _, stderr = runPP(t, "local:"+repository+":feature", existing+":cleanup")
	if code == 0 || !strings.Contains(stderr, "read session header") {
		t.Fatalf("existing clone error = %d, %s", code, stderr)
	}
	if !pathExists(existing) {
		t.Fatal("existing clone was removed")
	}
	if pathExists(filepath.Join(existing, "worktrees", "cleanup")) {
		t.Fatalf("failed worktree remains: %s", stderr)
	}
	if exec.Command("git", "-C", existing, "show-ref", "--verify", "--quiet", "refs/heads/cleanup").Run() == nil {
		t.Fatal("failed worktree branch remains")
	}
}

func TestHandoffWorktreeAddFailureCleansBranch(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	repository := newSourceRepository(t, home)
	writeTestFile(t, filepath.Join(repository, ".gitattributes"), []byte("text.txt filter=fail\n"))
	gitTest(t, repository, "add", ".gitattributes")
	gitTest(t, repository, "commit", "-m", "add required filter")
	existing := filepath.Join(home, "existing-clone")
	gitTest(t, "", "clone", "--no-checkout", repository, existing)
	gitTest(t, existing, "config", "filter.fail.smudge", "false")
	gitTest(t, existing, "config", "filter.fail.clean", "cat")
	gitTest(t, existing, "config", "filter.fail.required", "true")

	code, stdout, stderr := runPP(t, "local:"+repository+":feature", existing+":smudge-failure")
	if code == 0 || stdout != "" || !strings.Contains(stderr, "filter") {
		t.Fatalf("required smudge filter did not fail: code=%d stdout=%q stderr=%s", code, stdout, stderr)
	}
	if !pathExists(existing) {
		t.Fatal("existing clone was removed")
	}
	if pathExists(filepath.Join(existing, "worktrees", "smudge-failure")) {
		t.Fatalf("failed worktree remains: %s", stderr)
	}
	if exec.Command("git", "-C", existing, "show-ref", "--verify", "--quiet", "refs/heads/smudge-failure").Run() == nil {
		t.Fatal("branch created by failed worktree add remains")
	}
}

func TestRemoteRsyncTransfers(t *testing.T) {
	root := t.TempDir()
	bin := filepath.Join(root, "bin")
	if err := os.Mkdir(bin, 0o755); err != nil {
		t.Fatal(err)
	}
	ssh := filepath.Join(bin, "ssh")
	writeTestFile(t, ssh, []byte(`#!/bin/sh
printf '%s\n' "$*" >> "$PP_RSYNC_TEST_LOG"
shift
exec /bin/sh -c "$*"
`))
	if err := os.Chmod(ssh, 0o755); err != nil {
		t.Fatal(err)
	}
	log := filepath.Join(root, "ssh.log")
	marker := filepath.Join(root, "injected")
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	t.Setenv("PP_RSYNC_TEST_LOG", log)
	t.Setenv("PP_RSYNC_INJECTION_MARKER", marker)

	for _, test := range []struct {
		name      string
		directory string
	}{
		{name: "simple", directory: "simple"},
		{name: "spaces", directory: "space name"},
		{name: "single quote", directory: "single'quote"},
		{name: "shell metacharacters", directory: "metachar;$HOME;$(touch${IFS}$PP_RSYNC_INJECTION_MARKER);\"*?[x]\\"},
	} {
		t.Run(test.name, func(t *testing.T) {
			source := filepath.Join(root, test.directory)
			writeTestFile(t, filepath.Join(source, "nested", "file name.txt"), []byte("payload\n"))
			writeTestFile(t, filepath.Join(source, "unlisted.txt"), []byte("whole tree\n"))
			for _, mode := range []string{"untracked", "sessions"} {
				t.Run(mode, func(t *testing.T) {
					destination := filepath.Join(root, "destination", test.name, mode)
					if err := os.MkdirAll(destination, 0o755); err != nil {
						t.Fatal(err)
					}
					if err := os.WriteFile(log, nil, 0o644); err != nil {
						t.Fatal(err)
					}
					r := remote{Host: "shim"}
					var err error
					if mode == "untracked" {
						err = transferFiles(r, source, destination, []byte("nested/file name.txt\x00"))
					} else {
						err = copyRemoteTree(r, source, destination)
					}
					if err != nil {
						t.Fatal(err)
					}
					data, err := os.ReadFile(filepath.Join(destination, "nested", "file name.txt"))
					if err != nil || string(data) != "payload\n" {
						t.Fatalf("transferred payload = %q, %v", data, err)
					}
					_, unlistedErr := os.Stat(filepath.Join(destination, "unlisted.txt"))
					if mode == "untracked" && !os.IsNotExist(unlistedErr) {
						t.Fatalf("unlisted file was transferred: %v", unlistedErr)
					}
					if mode == "sessions" && unlistedErr != nil {
						t.Fatalf("whole-tree file was not transferred: %v", unlistedErr)
					}
					if pathExists(marker) {
						t.Fatal("source directory caused shell injection")
					}
					commands, err := os.ReadFile(log)
					if err != nil {
						t.Fatal(err)
					}
					if !strings.Contains(string(commands), "cd $(printf ") || !strings.Contains(string(commands), "&& exec rsync") {
						t.Fatalf("remote rsync did not start in the source directory: %s", commands)
					}
					if strings.Contains(string(commands), source) || strings.Contains(string(commands), ":'/") {
						t.Fatalf("remote command used the legacy quoted source: %s", commands)
					}
				})
			}
		})
	}
}

func commitTestBase(t *testing.T, repository string) {
	t.Helper()
	writeTestFile(t, filepath.Join(repository, "base.txt"), []byte("base\n"))
	gitTest(t, repository, "add", "base.txt")
	gitTest(t, repository, "commit", "-m", "base")
}

func newSourceRepository(t *testing.T, home string) string {
	t.Helper()
	repository := filepath.Join(home, "source", "repository")
	gitTest(t, "", "init", "-b", "main", repository)
	writeTestFile(t, filepath.Join(repository, ".gitignore"), []byte("ignored.txt\n.pi/\n"))
	writeTestFile(t, filepath.Join(repository, "text.txt"), []byte("base text\n"))
	writeTestFile(t, filepath.Join(repository, "staged.txt"), []byte("base staged\n"))
	writeTestFile(t, filepath.Join(repository, "deleted.txt"), []byte("delete me\n"))
	writeTestFile(t, filepath.Join(repository, "binary.dat"), []byte{0, 1, 2, 3, 255})
	gitTest(t, repository, "add", ".")
	gitTest(t, repository, "commit", "-m", "base")
	gitTest(t, repository, "checkout", "-b", "feature")
	return repository
}

func modifySource(t *testing.T, repository string) {
	t.Helper()
	writeTestFile(t, filepath.Join(repository, "text.txt"), []byte("modified text\n"))
	writeTestFile(t, filepath.Join(repository, "staged.txt"), []byte("staged text\n"))
	gitTest(t, repository, "add", "staged.txt")
	if err := os.Remove(filepath.Join(repository, "deleted.txt")); err != nil {
		t.Fatal(err)
	}
	writeTestFile(t, filepath.Join(repository, "binary.dat"), []byte{0, 9, 0, 255, 4, 8})
	writeTestFile(t, filepath.Join(repository, "notes.txt"), []byte("untracked\n"))
	writeTestFile(t, filepath.Join(repository, "nested", "space name.txt"), []byte("spaces\n"))
	writeTestFile(t, filepath.Join(repository, "odd\nname.txt"), []byte("newlines\n"))
	writeTestFile(t, filepath.Join(repository, "ignored.txt"), []byte("do not copy\n"))
}

func makeSessions(t *testing.T, directory, cwd string) {
	t.Helper()
	parent := fmt.Sprintf("{\"type\":\"session\",\"id\":\"parent-id\",\"timestamp\":\"2024-01-01T00:00:00Z\",\"cwd\":%q}\n", cwd)
	parent += "{\"type\":\"session_info\",\"name\":\"Parent session\"}\n{\"type\":\"message\",\"entry\":1}\n"
	child := fmt.Sprintf("{\"type\":\"session\",\"id\":\"child-id\",\"timestamp\":\"2024-01-01T00:01:00Z\",\"cwd\":%q,\"parentSession\":%q}\n", cwd, filepath.Join(directory, "parent.jsonl"))
	child += "{\"type\":\"session_info\",\"name\":\"Child session\"}\n{\"type\":\"message\",\"entry\":2}\n"
	writeTestFile(t, filepath.Join(directory, "parent.jsonl"), []byte(parent))
	writeTestFile(t, filepath.Join(directory, "child.jsonl"), []byte(child))
	mtime := time.Unix(1_700_000_123, 0)
	for _, name := range []string{"parent.jsonl", "child.jsonl"} {
		if err := os.Chtimes(filepath.Join(directory, name), mtime, mtime); err != nil {
			t.Fatal(err)
		}
	}
}

func assertTransferredState(t *testing.T, source, worktree, base string) {
	t.Helper()
	if got := gitTest(t, worktree, "symbolic-ref", "--short", "HEAD"); got != "handoff" {
		t.Fatalf("destination branch = %q", got)
	}
	if got := gitTest(t, worktree, "rev-parse", "HEAD"); got != base {
		t.Fatalf("destination base = %q, want %q", got, base)
	}
	checks := map[string][]byte{
		"text.txt":              []byte("modified text\n"),
		"staged.txt":            []byte("staged text\n"),
		"binary.dat":            {0, 9, 0, 255, 4, 8},
		"notes.txt":             []byte("untracked\n"),
		"nested/space name.txt": []byte("spaces\n"),
		"odd\nname.txt":         []byte("newlines\n"),
	}
	for name, want := range checks {
		got, err := os.ReadFile(filepath.Join(worktree, name))
		if err != nil || !bytes.Equal(got, want) {
			t.Errorf("%s = %v, %v; want %v", name, got, err, want)
		}
	}
	for _, name := range []string{"deleted.txt", "ignored.txt"} {
		if _, err := os.Stat(filepath.Join(worktree, name)); !os.IsNotExist(err) {
			t.Errorf("%s should be absent, err=%v", name, err)
		}
	}
	status := gitTest(t, worktree, "status", "--porcelain=v1", "-z")
	for _, expected := range []string{"text.txt", "staged.txt", "deleted.txt", "binary.dat", "notes.txt"} {
		if !strings.Contains(status, expected) {
			t.Errorf("destination status lacks %s: %q", expected, status)
		}
	}
}

func assertSessions(t *testing.T, sourceWorktree, destinationWorktree, kind string) {
	t.Helper()
	directory := filepath.Join(destinationWorktree, ".pi", "sessions")
	for _, name := range []string{"parent.jsonl", "child.jsonl"} {
		data, err := os.ReadFile(filepath.Join(directory, name))
		if err != nil {
			t.Fatal(err)
		}
		lines := strings.Split(string(data), "\n")
		if len(lines) < 4 {
			t.Fatalf("session entries missing from %s: %q", name, data)
		}
		var header map[string]any
		if err := json.Unmarshal([]byte(lines[0]), &header); err != nil {
			t.Fatal(err)
		}
		if header["cwd"] != destinationWorktree {
			t.Errorf("session cwd = %#v", header["cwd"])
		}
		if name == "parent.jsonl" {
			if header["id"] != "parent-id" || lines[1] != "{\"type\":\"session_info\",\"name\":\"Parent session\"}" || lines[2] != "{\"type\":\"message\",\"entry\":1}" {
				t.Errorf("parent ID, name, or entries changed: %s", data)
			}
		} else {
			if header["id"] != "child-id" || header["parentSession"] != filepath.Join(directory, "parent.jsonl") || lines[1] != "{\"type\":\"session_info\",\"name\":\"Child session\"}" || lines[2] != "{\"type\":\"message\",\"entry\":2}" {
				t.Errorf("child ID, link, name, or entries changed: %s", data)
			}
		}
		info, err := os.Stat(filepath.Join(directory, name))
		if err != nil || !info.ModTime().Equal(time.Unix(1_700_000_123, 0)) {
			t.Errorf("session mtime = %v, %v", info.ModTime(), err)
		}
	}
	var settings map[string]any
	data, err := os.ReadFile(filepath.Join(destinationWorktree, ".pi", "settings.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(data, &settings); err != nil {
		t.Fatal(err)
	}
	if settings["sessionDir"] != ".pi/sessions" {
		t.Errorf("sessionDir = %#v", settings["sessionDir"])
	}
}

type fileState struct {
	Mode    fs.FileMode
	ModTime time.Time
	Hash    [32]byte
}

func snapshotTree(t *testing.T, root string) map[string]fileState {
	t.Helper()
	result := map[string]fileState{}
	err := filepath.WalkDir(root, func(name string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if entry.IsDir() && entry.Name() == ".git" {
			return filepath.SkipDir
		}
		if entry.IsDir() {
			return nil
		}
		info, err := entry.Info()
		if err != nil {
			return err
		}
		data, err := os.ReadFile(name)
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(root, name)
		if err != nil {
			return err
		}
		result[rel] = fileState{Mode: info.Mode(), ModTime: info.ModTime(), Hash: sha256.Sum256(data)}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return result
}

func assertSourceUnchanged(t *testing.T, repository string, before map[string]fileState, beforeStatus string) {
	t.Helper()
	if after := snapshotTree(t, repository); !reflect.DeepEqual(before, after) {
		t.Fatalf("source files changed:\nbefore=%#v\nafter=%#v", before, after)
	}
	if after := gitTest(t, repository, "status", "--porcelain=v1", "--ignored=matching", "-z"); beforeStatus != after {
		t.Fatalf("source Git state changed:\nbefore=%q\nafter=%q", beforeStatus, after)
	}
}

func runPP(t *testing.T, args ...string) (int, string, string) {
	t.Helper()
	var stdout, stderr bytes.Buffer
	code := run(args, &stdout, &stderr)
	t.Logf("pp %q exited %d: %s", args, code, stderr.String())
	return code, stdout.String(), stderr.String()
}

func gitTest(t *testing.T, directory string, args ...string) string {
	t.Helper()
	args = append([]string{"-c", "commit.gpgsign=false"}, args...)
	if directory != "" {
		args = append([]string{"-C", directory}, args...)
	}
	cmd := exec.Command("git", args...)
	cmd.Env = append(os.Environ(),
		"GIT_CONFIG_NOSYSTEM=1",
		"GIT_AUTHOR_NAME=PP Test",
		"GIT_AUTHOR_EMAIL=pp@example.invalid",
		"GIT_COMMITTER_NAME=PP Test",
		"GIT_COMMITTER_EMAIL=pp@example.invalid",
	)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		t.Fatalf("git %s: %v\n%s%s", strings.Join(args, " "), err, stdout.String(), stderr.String())
	}
	return strings.TrimSpace(stdout.String())
}
