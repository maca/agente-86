package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

func TestParseSource(t *testing.T) {
	s, err := parseSource("alice@example.com:work/repo:feature/topic")
	if err != nil {
		t.Fatal(err)
	}
	want := source{User: "alice", Host: "example.com", Path: "work/repo", Branch: "feature/topic", raw: "alice@example.com:work/repo:feature/topic"}
	if !reflect.DeepEqual(s, want) {
		t.Fatalf("got %#v, want %#v", s, want)
	}
	s, err = parseSource("host:/tmp/a:b:main")
	if err != nil || s.Path != "/tmp/a:b" || s.Branch != "main" {
		t.Fatalf("colon in path was not preserved: %#v, %v", s, err)
	}
	s, err = parseSource("air:/Users/maca/Code/elm-automerge")
	want = source{Host: "air", Path: "/Users/maca/Code/elm-automerge", raw: "air:/Users/maca/Code/elm-automerge"}
	if err != nil || !reflect.DeepEqual(s, want) {
		t.Fatalf("omitted branch = %#v, %v; want %#v", s, err, want)
	}
	for _, value := range []string{"", "host::main", ":repo:main", "host:repo:", "@host:repo:main", "user@:repo:main", "host:repo:bad\nbranch"} {
		if _, err := parseSource(value); err == nil {
			t.Errorf("parseSource(%q) succeeded", value)
		}
	}
	if _, err := parseSource("host:repo:"); err == nil || !strings.Contains(err.Error(), "REMOTE_PATH[:BRANCH]") {
		t.Fatalf("source syntax error does not show optional branch: %v", err)
	}
}

func TestDestinationDefaults(t *testing.T) {
	s, err := parseSource("server:work/repo:feature/topic")
	if err != nil {
		t.Fatal(err)
	}
	d, err := resolveDestination(s, nil, "/home/alice", "/Users/bob")
	if err != nil {
		t.Fatal(err)
	}
	if d.Path != "/Users/bob/work/repo" || d.Name != "server/feature/topic" || worktreeName(d.Name) != "server-feature-topic" {
		t.Fatalf("unexpected defaults: %#v", d)
	}

	s.Path = "/home/alice/absolute/repo"
	explicit := "/tmp/local copy:chosen"
	d, err = resolveDestination(s, &explicit, "/home/alice", "/Users/bob")
	if err != nil {
		t.Fatal(err)
	}
	if d.Path != "/tmp/local copy" || d.Name != "chosen" {
		t.Fatalf("unexpected explicit destination: %#v", d)
	}

	nameOnly := ":chosen"
	d, err = resolveDestination(s, &nameOnly, "/home/alice", "/Users/bob")
	if err != nil {
		t.Fatal(err)
	}
	if d.Path != "/Users/bob/absolute/repo" || d.Name != "chosen" {
		t.Fatalf("unexpected name-only destination: %#v", d)
	}

	s.Path = "/outside/repo"
	if _, err := resolveDestination(s, nil, "/home/alice", "/Users/bob"); err == nil {
		t.Fatal("mirroring a path outside the remote home succeeded")
	}
	s.Path = "/home/alice/absolute/repo"
	hierarchical := ":team/feature/parser"
	d, err = resolveDestination(s, &hierarchical, "/home/alice", "/Users/bob")
	if err != nil || d.Name != "team/feature/parser" || worktreeName(d.Name) != "team-feature-parser" {
		t.Fatalf("hierarchical destination = %#v, %v", d, err)
	}
	bad := "/tmp/repo:bad//name"
	if _, err := resolveDestination(s, &bad, "/home/alice", "/Users/bob"); err == nil {
		t.Fatal("unsafe destination name succeeded")
	}
}

func TestNormalizeName(t *testing.T) {
	for input, want := range map[string]string{
		"host-feature/a b": "host-feature-a-b",
		"host...weird":     "host-weird",
		"...///":           "handoff",
		"host-x.lock":      "host-x-lock",
		"host-@{bad}":      "host-bad",
	} {
		if got := normalizeName(input); got != want {
			t.Errorf("normalizeName(%q) = %q, want %q", input, got, want)
		}
	}
}

func TestShellQuote(t *testing.T) {
	input := "/tmp/a'b && echo nope"
	quoted := shellQuote(input)
	if quoted != `'/tmp/a'\''b && echo nope'` {
		t.Fatalf("unexpected quote %s", quoted)
	}
}

func TestRemoteRsyncArguments(t *testing.T) {
	r := remote{User: "alice", Host: "air"}
	source := "/tmp/a'b $HOME;$(touch should-not-exist)"
	for _, test := range []struct {
		name    string
		options []string
	}{
		{name: "untracked files", options: []string{"-a", "--from0", "--files-from=-"}},
		{name: "sessions", options: []string{"-a"}},
	} {
		t.Run(test.name, func(t *testing.T) {
			args := rsyncArguments(r, source, "/tmp/local destination", test.options...)
			want := append(append([]string{}, test.options...), "-e", "ssh", "--rsync-path", remoteRsyncPath(source), "alice@air:.", "/tmp/local destination/")
			if !reflect.DeepEqual(args, want) {
				t.Fatalf("rsync arguments = %q, want %q", args, want)
			}
			for _, arg := range args {
				if arg == "--protect-args" || strings.Contains(arg, "air:'/") {
					t.Fatalf("openrsync-incompatible remote argument: %q", args)
				}
			}
		})
	}

	local := rsyncArguments(remote{Host: "local"}, source, "/tmp/local destination", "-a")
	wantLocal := []string{"-a", source + "/", "/tmp/local destination/"}
	if !reflect.DeepEqual(local, wantLocal) {
		t.Fatalf("local rsync arguments changed: %q, want %q", local, wantLocal)
	}
}

func TestLegacySessionDirectory(t *testing.T) {
	if got := legacySessionDirectory(`/Users/a/a:b\repo`); got != "--Users-a-a-b-repo--" {
		t.Fatalf("unexpected legacy directory %s", got)
	}
}

func TestCompletionSSHIsNonInteractive(t *testing.T) {
	oldCommandContext := commandContext
	defer func() { commandContext = oldCommandContext }()
	var ctx context.Context
	var name string
	var args []string
	commandContext = func(gotContext context.Context, gotName string, gotArgs ...string) *exec.Cmd {
		ctx = gotContext
		name = gotName
		args = gotArgs
		return exec.Command("true")
	}
	r := remote{User: "alice", Host: "example.com", completion: true}
	_, cancel := r.command("git", "status")
	defer cancel()
	wantArgs := []string{
		"-o", "BatchMode=yes",
		"-o", "ConnectionAttempts=1",
		"-o", "ConnectTimeout=" + completionConnectTimeout,
		"alice@example.com", "'git' 'status'",
	}
	if name != "ssh" || !reflect.DeepEqual(args, wantArgs) {
		t.Fatalf("completion command = %s %q, want ssh %q", name, args, wantArgs)
	}
	deadline, ok := ctx.Deadline()
	if !ok || time.Until(deadline) <= 0 || time.Until(deadline) > completionOverallTimeout {
		t.Fatalf("completion deadline = %v, %v", deadline, ok)
	}

	normal, normalCancel := (remote{Host: "example.com"}).command("git", "status")
	defer normalCancel()
	if !reflect.DeepEqual(normal.Args, []string{"ssh", "example.com", "'git' 'status'"}) {
		t.Fatalf("normal handoff SSH became noninteractive: %q", normal.Args)
	}
}

type fakeTTY struct {
	*bytes.Buffer
	closed bool
}

func (f *fakeTTY) Close() error {
	f.closed = true
	return nil
}

func TestCollisionPromptAndNoTTY(t *testing.T) {
	repository := t.TempDir()
	gitTest(t, "", "init", repository)
	commitTestBase(t, repository)
	gitTest(t, repository, "branch", "air/feature/parser")
	if err := os.MkdirAll(filepath.Join(repository, "worktrees", "air-feature-parser-2"), 0o755); err != nil {
		t.Fatal(err)
	}
	s := source{raw: "air:/source:feature/parser"}
	d := destination{Path: repository, Name: "air/feature/parser"}
	oldOpenTTY := openTTY
	defer func() { openTTY = oldOpenTTY }()
	tty := &fakeTTY{Buffer: bytes.NewBufferString("yes\n")}
	openTTY = func() (io.ReadWriteCloser, error) { return tty, nil }
	var stderr bytes.Buffer
	name, err := chooseDestinationName(s, d, &stderr)
	if err != nil || name != "air/feature/parser-3" || worktreeName(name) != "air-feature-parser-3" {
		t.Fatalf("chooseDestinationName = %q, %v", name, err)
	}
	if !strings.Contains(tty.String(), "use air/feature/parser-3 instead?") || !tty.closed {
		t.Fatalf("prompt or close missing: %q, closed=%v", tty.String(), tty.closed)
	}

	openTTY = func() (io.ReadWriteCloser, error) { return nil, errors.New("no tty") }
	_, err = chooseDestinationName(s, d, &stderr)
	if err == nil || !strings.Contains(err.Error(), "pp 'air:/source:feature/parser' '"+repository+":air/feature/parser-3'") {
		t.Fatalf("missing explicit no-TTY command: %v", err)
	}
}

func TestRehomeSessionsAndSettings(t *testing.T) {
	root := t.TempDir()
	staging := filepath.Join(root, "staging")
	destination := filepath.Join(root, "worktree")
	sourceDirectory := "/source/.pi/sessions"
	if err := os.MkdirAll(staging, 0o755); err != nil {
		t.Fatal(err)
	}
	parentHeader := `{"type":"session","id":"parent","cwd":"/source","name":"Parent"}`
	childHeader := `{"type":"session","id":"child","cwd":"/source","parentSession":"/source/.pi/sessions/parent.jsonl"}`
	parentEntries := "{\"type\":\"session_info\",\"name\":\"Kept name\"}\n{\"type\":\"message\",\"text\":\"unchanged\"}\n"
	writeTestFile(t, filepath.Join(staging, "parent.jsonl"), []byte(parentHeader+"\n"+parentEntries))
	writeTestFile(t, filepath.Join(staging, "child.jsonl"), []byte(childHeader+"\n"+parentEntries))
	mtime := time.Unix(1_700_000_123, 0)
	for _, name := range []string{"parent.jsonl", "child.jsonl"} {
		if err := os.Chtimes(filepath.Join(staging, name), mtime, mtime); err != nil {
			t.Fatal(err)
		}
	}
	writeTestFile(t, filepath.Join(destination, ".pi", "settings.json"), []byte(`{"theme":"dark","sessionDir":"old"}`))
	destinationSessions := filepath.Join(destination, ".pi", "sessions")
	origins := map[string][]string{
		"parent.jsonl": {sourceDirectory},
		"child.jsonl":  {sourceDirectory},
	}
	if err := rehomeSessions(staging, destinationSessions, destination, origins); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"parent.jsonl", "child.jsonl"} {
		data, err := os.ReadFile(filepath.Join(destinationSessions, name))
		if err != nil {
			t.Fatal(err)
		}
		lines := strings.Split(string(data), "\n")
		var header map[string]any
		if err := json.Unmarshal([]byte(lines[0]), &header); err != nil {
			t.Fatal(err)
		}
		if header["cwd"] != destination || !strings.Contains(string(data), parentEntries[:len(parentEntries)-1]) {
			t.Fatalf("header or entries changed: %s", data)
		}
		if name == "parent.jsonl" && header["id"] != "parent" {
			t.Fatalf("ID changed: %#v", header)
		}
		if name == "child.jsonl" && header["parentSession"] != filepath.Join(destinationSessions, "parent.jsonl") {
			t.Fatalf("parent link not rehomed: %#v", header)
		}
		info, err := os.Stat(filepath.Join(destinationSessions, name))
		if err != nil {
			t.Fatal(err)
		}
		if !info.ModTime().Equal(mtime) {
			t.Fatalf("mtime changed: %v", info.ModTime())
		}
	}
	if err := ensureSessionSetting(destination); err != nil {
		t.Fatal(err)
	}
	var settings map[string]string
	data, err := os.ReadFile(filepath.Join(destination, ".pi", "settings.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(data, &settings); err != nil {
		t.Fatal(err)
	}
	if settings["sessionDir"] != ".pi/sessions" || settings["theme"] != "dark" {
		t.Fatalf("unexpected settings: %#v", settings)
	}
}

func TestLocalCompletionHelpers(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	if err := os.MkdirAll(filepath.Join(home, ".ssh"), 0o755); err != nil {
		t.Fatal(err)
	}
	writeTestFile(t, filepath.Join(home, ".ssh", "config"), []byte("Host zeta alpha\nHost wildcard-*\n"))
	var out bytes.Buffer
	if err := complete([]string{"hosts"}, &out); err != nil {
		t.Fatal(err)
	}
	if out.String() != "alpha\nlocal\nzeta\n" {
		t.Fatalf("unexpected hosts: %q", out.String())
	}
	if err := os.MkdirAll(filepath.Join(home, "work", "one"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(home, "work", "two"), 0o755); err != nil {
		t.Fatal(err)
	}
	out.Reset()
	if err := complete([]string{"remote-dirs", "", "local", "work/o"}, &out); err != nil {
		t.Fatal(err)
	}
	if out.String() != "work/one/\n" {
		t.Fatalf("unexpected directories: %q", out.String())
	}

	repository := filepath.Join(home, "repository")
	gitTest(t, "", "init", repository)
	commitTestBase(t, repository)
	gitTest(t, repository, "branch", "feature")
	gitTest(t, repository, "branch", "local/feature")
	out.Reset()
	if err := complete([]string{"branches", "", "local", repository}, &out); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out.String(), "feature\n") {
		t.Fatalf("unexpected branches: %q", out.String())
	}
	out.Reset()
	if err := complete([]string{"destination-names", "local:" + repository + ":feature", repository}, &out); err != nil {
		t.Fatal(err)
	}
	if out.String() != "local/feature-2\n" {
		t.Fatalf("unexpected destination name: %q", out.String())
	}
}

func writeTestFile(t *testing.T, name string, data []byte) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(name), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(name, data, 0o644); err != nil {
		t.Fatal(err)
	}
}
