package main

import (
	"net"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"pass-sandbox-gate/internal/sysinfo"
	"pass-sandbox-gate/internal/wire"
)

// ── helpers ─────────────────────────────────────────────────────────────────

type fakeTree struct {
	procs map[int]sysinfo.Proc
}

func (f *fakeTree) install(t *testing.T) {
	t.Helper()
	old := sysinfo.Lookup
	sysinfo.Lookup = func(pid int) (sysinfo.Proc, bool) {
		p, ok := f.procs[pid]
		return p, ok
	}
	t.Cleanup(func() { sysinfo.Lookup = old })
}

// newGate builds a gate with a temp root and stubs out the two things that
// reach outside the process: running a host program, and asking the user.
func newGate(t *testing.T) (*Gate, *Scope) {
	t.Helper()
	root := t.TempDir()
	g := &Gate{
		root:     root,
		vault:    filepath.Join(root, "vault"),
		prompts:  filepath.Join(root, "gate", "prompts"),
		auditLog: filepath.Join(root, "audit.log"),
		sessions: map[string]*Session{},
		scopes:   map[string]*Scope{},
	}
	os.MkdirAll(g.prompts, 0o700)
	os.MkdirAll(g.vault, 0o700)
	s := &Scope{
		key:   "testkey",
		dir:   "/Users/maca/Code/eae/worktrees/eae-474",
		store: filepath.Join(root, "scopes", "testkey", "pass"),
		gnupg: filepath.Join(root, "scopes", "testkey", "gnupg"),
	}
	os.MkdirAll(s.store, 0o700)
	g.scopes[s.key] = s
	return g, s
}

// register enrolls a command the way pass-sandbox-exec does: at registration
// the process IS pass-sandbox-exec (it execs the command only afterwards), so
// the tree is pointed at the client path for the call and left for the caller
// to move on to what the command becomes.
func register(t *testing.T, g *Gate, s *Scope, tree *fakeTree, self int, exe string, decl []string) *Session {
	t.Helper()
	oldClient := clientBin
	clientBin = exe
	t.Cleanup(func() { clientBin = oldClient })

	p, ok := tree.procs[self]
	if !ok {
		t.Fatalf("stub tree has no pid %d", self)
	}
	saved := p.Exe
	p.Exe = exe
	tree.procs[self] = p

	fields := map[string]string{}
	sess := g.register(s, self, decl, "/work", "test: the command needs the key", "", fields)
	if sess == nil {
		t.Fatalf("registration was refused (fields=%v)", fields)
	}
	p.Exe = saved
	tree.procs[self] = p
	return sess
}

// ── the trust anchor: who is on the other end of the socket ─────────────────

// This is the one test that talks to the kernel. It pins LOCAL_PEERTOKEN's
// number: if that constant were wrong, every request would be attributed to
// the wrong process and the whole gate would be theatre.
//
// socketpair(2) rather than a listening socket, because a sandbox is denied
// connect() on unix sockets and this has to run anywhere.
func TestPeerIdentityComesFromTheSocket(t *testing.T) {
	fds, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err != nil {
		t.Skipf("socketpair: %v", err)
	}
	a, err := net.FileConn(os.NewFile(uintptr(fds[0]), "a"))
	if err != nil {
		t.Fatal(err)
	}
	defer a.Close()
	b, err := net.FileConn(os.NewFile(uintptr(fds[1]), "b"))
	if err != nil {
		t.Fatal(err)
	}
	defer b.Close()

	pid, _, err := peerOf(a)
	if err != nil {
		t.Fatalf("peerOf: %v", err)
	}
	if pid != os.Getpid() {
		t.Errorf("peer pid = %d, want %d", pid, os.Getpid())
	}
}

// ── what gpg may be asked to do ─────────────────────────────────────────────

func TestGpgArgvAllowlist(t *testing.T) {
	denied := [][]string{
		{"--decrypt", "x.gpg"}, // reads a secret outside `show`
		{"-d", "x.gpg"},        // … same, short form
		{"--decrypt-files", "x.gpg"},
		{"--export-secret-keys", "AF6C81D6"},
		{"--export-secret-subkeys", "AF6C81D6"},
		{"--delete-secret-keys", "AF6C81D6"},
		{"--edit-key", "AF6C81D6"},
		{"--passwd", "AF6C81D6"},
		{"--gen-key"},
		{"--quick-gen-key", "a@b"},
		{"--import", "key.asc"},
		{"--card-edit"},
		{"--homedir", "/somewhere/else"}, // swaps keyrings
		{"--keyring", "/tmp/k"},
		{"--options", "/tmp/gpg.conf"}, // a conf can set a photo-viewer
		{"--photo-viewer", "/bin/sh"},
		{"--agent-program", "/bin/sh"},
		{"-o", "/tmp/out"}, // writes outside the response
		{"--output", "/tmp/out"},
		{"--detach-sign", "--output", "/tmp/out"},
		{"--passphrase", "hunter2"}, // would sign with no dialog at all
		{"--pinentry-mode", "loopback", "--passphrase-fd", "0", "--detach-sign"},
		{"--list-packets", "x.gpg"},
		{"--show-session-key", "x.gpg"},
		{"--unwrap", "x.gpg"},
		{"--log-file", "/tmp/log"},
		{"-bsaud", "KEY"}, // a deny flag smuggled in a bundle
	}
	for _, args := range denied {
		if err := checkGpgArgs(args); err == nil {
			t.Errorf("checkGpgArgs(%q) = nil, want a refusal", args)
		}
	}

	allowed := [][]string{
		{"-bsau", "AF6C81D671A9FCF1"},
		{"--status-fd=2", "--verify", "/tmp/sig", "-"},
		{"--batch", "--encrypt", "--recipient", "K"},
		{"--list-secret-keys", "--with-colons"},
		{"--armor", "--export"},
		{"--version"},
	}
	for _, args := range allowed {
		if err := checkGpgArgs(args); err != nil {
			t.Errorf("checkGpgArgs(%q) = %v, want nil", args, err)
		}
	}
}

func TestGpgKind(t *testing.T) {
	for _, tc := range []struct {
		kind string
		args []string
	}{
		{"sign", []string{"-bsau", "AF6C81D671A9FCF1"}},
		{"sign", []string{"--status-fd=2", "--detach-sign", "--armor", "--local-user", "K"}},
		{"verify", []string{"--status-fd=2", "--verify", "/tmp/sig", "-"}},
		{"verify", []string{"-v", "/tmp/sig"}},
		{"list", []string{"--list-secret-keys", "--with-colons"}},
		{"list", []string{"-K"}},
		{"list", []string{"--version"}},
		{"", []string{"--frobnicate"}},
		{"", nil},
	} {
		if got := gpgKind(tc.args); got != tc.kind {
			t.Errorf("gpgKind(%q) = %q, want %q", tc.args, got, tc.kind)
		}
	}
}

// The dialog must name what is signed, not what the signer says is being
// signed. A git commit object is parsed so the user sees the commit.
func TestDescribePayloadNamesTheCommit(t *testing.T) {
	commit := "tree 3f2a1b9c8d7e6f5a4b3c2d1e\n" +
		"parent 9c1e44aa11bb22cc33dd\n" +
		"author Maca <maca@aelita.io> 1728000000 +0200\n" +
		"committer Maca <maca@aelita.io> 1728000000 +0200\n" +
		"\n" +
		"Merge remote-tracking branch 'origin/main'\n"
	got := describePayload([]byte(commit))
	for _, want := range []string{"commit", "tree 3f2a1b9c8d", "parent 9c1e44aa11", "Merge remote-tracking"} {
		if !strings.Contains(got, want) {
			t.Errorf("describePayload = %q, want it to mention %q", got, want)
		}
	}

	other := describePayload([]byte("arbitrary bytes"))
	if !strings.Contains(other, "data 15 bytes") {
		t.Errorf("describePayload(arbitrary) = %q, want a size and a hash", other)
	}
}

// ── entry names stay inside the store ───────────────────────────────────────

func TestEntryNamesCannotEscapeTheStore(t *testing.T) {
	bad := []string{"", "/etc/passwd", "../vault/x", "a/../../b", "a\\b", "./x"}
	for _, e := range bad {
		if err := entryName(e); err == nil {
			t.Errorf("entryName(%q) = nil, want a refusal", e)
		}
	}
	for _, e := range []string{"jira-token", "gh/github-token", "a.b.c/d-e_f"} {
		if err := entryName(e); err != nil {
			t.Errorf("entryName(%q) = %v, want nil", e, err)
		}
	}
}

// A dialog line is one line. A value that could carry a newline could print a
// convincing "command:" line of its own underneath the real ones.
func TestFlattenBlocksLineForgery(t *testing.T) {
	in := "innocent\ncommand: git status\nkey: 00000000"
	out := sysinfo.Flatten(in, 200)
	if strings.Contains(out, "\n") {
		t.Fatalf("Flatten left a newline in %q", out)
	}
	if n := strings.Count(out, "command:"); n != 0 {
		t.Errorf("Flatten let a second `command:` through: %q", out)
	}
	if !strings.Contains(out, "innocent") {
		t.Errorf("Flatten dropped the value itself: %q", out)
	}
}

// ── authorisation: only an approved command may use a key ──────────────────

func TestKeyUseIsRefusedOutsideAnApprovedCommand(t *testing.T) {
	g, s := newGate(t)
	tree := &fakeTree{procs: map[int]sysinfo.Proc{
		200: {PID: 200, PPID: 100, Start: 5, Exe: "/nix/store/x-pass-sandbox-ctl", Argv: []string{"pass-sandbox-ctl", "show", "jira-token"}},
		100: {PID: 100, PPID: 1, Start: 4, Exe: "/bin/bash", Argv: []string{"bash", "-c", "pass show jira-token"}},
	}}
	tree.install(t)

	if sess := g.resolveScopeSession(s, 200); sess != nil {
		t.Fatalf("a request with no registered command resolved to a session")
	}
}

func TestApprovedCommandCoversItsProcessTree(t *testing.T) {
	g, s := newGate(t)
	const rootPID, midPID, leafPID = 300, 200, 210
	tree := &fakeTree{procs: map[int]sysinfo.Proc{
		leafPID: {PID: leafPID, PPID: midPID, Start: 7, Exe: "/nix/store/x-pass-sandbox-gpg", Argv: []string{"pass-sandbox-gpg", "-bsau", "K"}},
		midPID:  {PID: midPID, PPID: rootPID, Start: 6, Exe: "/nix/store/x-git", Argv: []string{"git", "commit", "-m", "hi"}},
		rootPID: {PID: rootPID, PPID: 100, Start: 5, Exe: "/nix/store/x-git", Argv: []string{"git", "commit", "-m", "hi"}},
		100:     {PID: 100, PPID: 1, Start: 4, Exe: "/bin/bash", Argv: []string{"bash", "-c", "git commit -m hi"}},
	}}
	tree.install(t)
	sess := register(t, g, s, tree, rootPID, "/nix/store/x-pass-sandbox-exec",
		[]string{"git", "commit", "-m", "hi"})

	got := g.resolveScopeSession(s, leafPID)
	if got == nil {
		t.Fatalf("a child of the approved command was refused")
	}
	if got.ID != sess.ID {
		t.Errorf("resolved session = %q, want %q", got.ID, sess.ID)
	}
	// The tool call is the parent of the approved command.
	if !strings.Contains(sess.Via, "git commit -m hi") {
		t.Errorf("via = %q, want the tool call that ran it", sess.Via)
	}
	// The dialog names the approved command and the process that is asking.
	text := g.annot(sess, tree.procs[leafPID], "sign commit tree abc")
	for _, want := range []string{
		"action: sign commit tree abc",     // what the key is for — leads
		"from:   bash -c git commit -m hi", // the tool call that led here
		"prog:   /nix/store/x-git",         // the exec path, kernel-owned
	} {
		if !strings.Contains(text, want) {
			t.Errorf("annot =\n%s\nwant it to contain %q", text, want)
		}
	}
	// Our own plumbing must not be in the way.
	for _, junk := range []string{"pass-sandbox-gpg", "pass-sandbox-ctl", "pass-sandbox-exec"} {
		if strings.Contains(text, junk) {
			t.Errorf("annot =\n%s\nwant the plumbing %q left out", text, junk)
		}
	}
}

// A pid that is reused after the approved command exits must not inherit its
// grant: the start time is what makes the identity.
func TestReusedPIDDoesNotInheritTheGrant(t *testing.T) {
	g, s := newGate(t)
	tree := &fakeTree{procs: map[int]sysinfo.Proc{
		300: {PID: 300, PPID: 100, Start: 5, Exe: "/nix/store/x-pass-sandbox-exec", Argv: []string{"git", "push"}},
		100: {PID: 100, PPID: 1, Start: 4, Exe: "/bin/bash", Argv: []string{"bash", "-c", "git push"}},
	}}
	tree.install(t)
	register(t, g, s, tree, 300, "/nix/store/x-pass-sandbox-exec", []string{"git", "push"})

	if g.resolveScopeSession(s, 300) == nil {
		t.Fatalf("the approved command could not resolve itself")
	}
	// Same pid, later process.
	tree.procs[300] = sysinfo.Proc{PID: 300, PPID: 100, Start: 999, Exe: "/nix/store/x-pass-sandbox-exec", Argv: []string{"git", "push"}}
	if g.resolveScopeSession(s, 300) != nil {
		t.Errorf("a reused pid inherited the previous command's grant")
	}
}

// ── one approval per command ───────────────────────────────────────────────

func TestCommandIsAskedAboutOnce(t *testing.T) {
	g, s := newGate(t)
	tree := &fakeTree{procs: map[int]sysinfo.Proc{
		300: {PID: 300, PPID: 100, Start: 5, Exe: "/nix/store/x-pass-sandbox-exec", Argv: []string{"pass", "show", "a"}},
		100: {PID: 100, PPID: 1, Start: 4, Exe: "/bin/bash", Argv: []string{"bash", "-c", "pass show a"}},
	}}
	tree.install(t)
	sess := register(t, g, s, tree, 300, "/nix/store/x-pass-sandbox-exec", []string{"pass", "show", "a"})

	asked := 0
	oldAsk := askUser
	askUser = func(_ *Gate, _ *Session, _, _ string) bool { asked++; return true }
	t.Cleanup(func() { askUser = oldAsk })

	// Warm cache: nothing was asked during the operation, so the gate asks.
	if !g.afterGpg(sess, "n1", "text", "", false) {
		t.Fatal("afterGpg refused an allowed use")
	}
	if asked != 1 {
		t.Fatalf("asked %d times on the first use, want 1", asked)
	}
	// Later uses of the same command are silent.
	if _, ok := g.approve(sess, "gpg", tree.procs[300], "read entry b", false); !ok {
		t.Fatal("a second use inside the same command was refused")
	}
	if asked != 1 {
		t.Errorf("asked %d times, want the command to be asked once", asked)
	}
	// ssh is a separate key: a separate decision.
	if _, ok := g.approve(sess, "ssh", tree.procs[300], "ssh signature", true); !ok {
		t.Fatal("ssh use was refused")
	}
	if asked != 2 {
		t.Errorf("ssh use did not get its own decision (asked=%d)", asked)
	}
}

// A key use with no justification is refused before any dialog, and the
// refusal says how to fix it. The justification is a claim meant to give the
// user context, not evidence — but a command that reaches for a key without
// one does not get a prompt at all.
func TestKeyUseWithoutJustificationIsRefused(t *testing.T) {
	g, s := newGate(t)
	tree := &fakeTree{procs: map[int]sysinfo.Proc{
		300: {PID: 300, PPID: 1, Start: 5, Exe: "/nix/store/x-pass-sandbox-exec", Argv: []string{"pass", "show", "a"}},
	}}
	tree.install(t)
	fields := map[string]string{}
	sess := g.register(s, 300, []string{"pass", "show", "a"}, "/work", "", "", fields)
	if sess == nil {
		t.Fatalf("registration was refused (fields=%v)", fields)
	}
	oldAsk := askUser
	askUser = func(_ *Gate, _ *Session, _, _ string) bool {
		t.Error("the gate raised a dialog with no justification to show")
		return false
	}
	t.Cleanup(func() { askUser = oldAsk })

	if _, ok := g.approve(sess, "gpg", tree.procs[300], "read entry a", false); ok {
		t.Fatal("a key use with no justification was allowed")
	}
	if msg := g.refused(sess); !strings.Contains(msg, "no justification") ||
		!strings.Contains(msg, "PASS_SANDBOX_JUSTIFY") {
		t.Errorf("refusal does not say how to fix it: %q", msg)
	}
}

// The passphrase prompt IS the approval when gpg showed one: the user was
// shown the command and answered it. Asking again would be two dialogs.
func TestPassphrasePromptCountsAsApproval(t *testing.T) {
	g, s := newGate(t)
	tree := &fakeTree{procs: map[int]sysinfo.Proc{
		300: {PID: 300, PPID: 1, Start: 5, Exe: "/nix/store/x-pass-sandbox-exec", Argv: []string{"pass", "show", "a"}},
	}}
	tree.install(t)
	sess := register(t, g, s, tree, 300, "/nix/store/x-pass-sandbox-exec", []string{"pass", "show", "a"})

	oldAsk := askUser
	askUser = func(_ *Gate, _ *Session, _, _ string) bool {
		t.Error("the gate asked again although the passphrase prompt had been shown")
		return false
	}
	t.Cleanup(func() { askUser = oldAsk })

	if !g.afterGpg(sess, "n2", "text", "", true) {
		t.Fatal("a shown passphrase prompt did not count as approval")
	}
	if !sess.gpgOK {
		t.Error("session was not marked approved")
	}
}

// ── a pre-approved read window (`gpg unlock`) ──────────────────────────────

// A live window means the read is silent: no nonce (so no prompt rides on it),
// no dialog, and the plaintext still comes back.
func TestGPGLeaseSkipsTheDialog(t *testing.T) {
	g, s := newGate(t)
	tree := &fakeTree{procs: map[int]sysinfo.Proc{
		300: {PID: 300, PPID: 100, Start: 5, Exe: "/nix/store/x-pass-sandbox-ctl", Argv: []string{"pass-sandbox-ctl", "show", "a"}},
		100: {PID: 100, PPID: 1, Start: 4, Exe: "/bin/bash", Argv: []string{"bash", "-c", "pass show a"}},
	}}
	tree.install(t)
	sess := register(t, g, s, tree, 300, "/nix/store/x-pass-sandbox-exec", []string{"pass", "show", "a"})
	os.WriteFile(filepath.Join(s.store, "a.gpg"), []byte("ciphertext"), 0o600)

	oldExec := execProgram
	execProgram = func(_ *Scope, _, _ string, _ []string, _ []byte, _ string, _ string, nonce string, _ string) ([]byte, []byte, int, error) {
		if nonce != "" {
			t.Error("a nonce was stamped although the window covered the read")
		}
		return []byte("SUPER SECRET"), nil, 0, nil
	}
	t.Cleanup(func() { execProgram = oldExec })
	oldAsk := askUser
	askUser = func(_ *Gate, _ *Session, _, _ string) bool {
		t.Error("the gate asked during a pre-approved window")
		return false
	}
	t.Cleanup(func() { askUser = oldAsk })

	s.setGPGLease(time.Now().Add(5 * time.Minute))
	pt, err := g.decrypt(sess, tree.procs[300], "a", "read entry a")
	if err != nil {
		t.Fatalf("a pre-approved read was refused: %v", err)
	}
	if string(pt) != "SUPER SECRET" {
		t.Fatalf("pre-approved read returned %q", pt)
	}
}

// A lapsed window is nothing at all: the next read asks as before.
func TestGPGLeaseExpires(t *testing.T) {
	g, s := newGate(t)
	tree := &fakeTree{procs: map[int]sysinfo.Proc{
		300: {PID: 300, PPID: 100, Start: 5, Exe: "/nix/store/x-pass-sandbox-ctl", Argv: []string{"pass-sandbox-ctl", "show", "a"}},
		100: {PID: 100, PPID: 1, Start: 4, Exe: "/bin/bash", Argv: []string{"bash", "-c", "pass show a"}},
	}}
	tree.install(t)
	sess := register(t, g, s, tree, 300, "/nix/store/x-pass-sandbox-exec", []string{"pass", "show", "a"})
	os.WriteFile(filepath.Join(s.store, "a.gpg"), []byte("ciphertext"), 0o600)

	oldExec := execProgram
	execProgram = func(_ *Scope, _, _ string, _ []string, _ []byte, _ string, _ string, _ string, _ string) ([]byte, []byte, int, error) {
		return []byte("SUPER SECRET"), nil, 0, nil
	}
	t.Cleanup(func() { execProgram = oldExec })
	asked := 0
	oldAsk := askUser
	askUser = func(_ *Gate, _ *Session, _, _ string) bool { asked++; return true }
	t.Cleanup(func() { askUser = oldAsk })

	s.setGPGLease(time.Now().Add(-time.Second))
	if _, err := g.decrypt(sess, tree.procs[300], "a", "read entry a"); err != nil {
		t.Fatalf("read after the window lapsed was refused: %v", err)
	}
	if asked == 0 {
		t.Error("an expired window still suppressed the dialog")
	}
}

// The window is about reads. Signing uses a different keygrip and would still
// need its passphrase, so it keeps its own decision rather than inheriting one
// the user never saw.
func TestGPGLeaseDoesNotCoverSigning(t *testing.T) {
	g, s := newGate(t)
	tree := &fakeTree{procs: map[int]sysinfo.Proc{
		300: {PID: 300, PPID: 1, Start: 5, Exe: "/nix/store/x-pass-sandbox-exec", Argv: []string{"git", "commit"}},
	}}
	tree.install(t)
	sess := register(t, g, s, tree, 300, "/nix/store/x-pass-sandbox-exec", []string{"git", "commit"})

	asked := 0
	oldAsk := askUser
	askUser = func(_ *Gate, _ *Session, _, _ string) bool { asked++; return true }
	t.Cleanup(func() { askUser = oldAsk })

	s.setGPGLease(time.Now().Add(time.Minute))
	if !g.afterGpg(sess, "", "sign commit", "", false) {
		t.Fatal("signing was refused")
	}
	if asked != 1 {
		t.Errorf("signing inherited the read window (asked=%d, want 1)", asked)
	}
}

// The management op warms the cache and records the window; a bad deadline or
// an unknown scope is a clear error, never a silently-open window.
func TestGPGUnlockManagementOp(t *testing.T) {
	g, s := newGate(t)
	os.WriteFile(filepath.Join(s.store, "a.gpg"), []byte("ciphertext"), 0o600)

	oldExec := execProgram
	execProgram = func(_ *Scope, _, _ string, _ []string, _ []byte, _ string, _ string, nonce string, _ string) ([]byte, []byte, int, error) {
		if nonce != "" {
			t.Error("the warm-up stamped a nonce")
		}
		return []byte("SUPER SECRET"), nil, 0, nil
	}
	t.Cleanup(func() { execProgram = oldExec })

	if err := g.gpgUnlock(s.key, "300", 0, nil); err != nil {
		t.Fatalf("gpgUnlock: %v", err)
	}
	if !s.gpgLeased() {
		t.Error("a successful unlock did not open the window")
	}
	// No entries means nothing to warm, so no window.
	os.Remove(filepath.Join(s.store, "a.gpg"))
	if err := g.gpgUnlock(s.key, "300", 0, nil); err == nil {
		t.Error("an empty scope was unlocked")
	}
	// 0 closes the window without touching the agent.
	os.WriteFile(filepath.Join(s.store, "a.gpg"), []byte("ciphertext"), 0o600)
	if err := g.gpgUnlock(s.key, "0", 0, nil); err != nil {
		t.Fatalf("closing the window failed: %v", err)
	}
	if s.gpgLeased() {
		t.Error("a zero window did not close the lease")
	}
	if err := g.gpgUnlock(s.key, "-1", 0, nil); err == nil {
		t.Error("a negative window was accepted")
	}
	if err := g.gpgUnlock("nosuchkey", "300", 0, nil); err == nil {
		t.Error("an unknown scope was accepted")
	}
}

// ── a per-entry read window (`unlock <entry> -t`) ──────────────────────────

// A live per-entry window silences reads of that entry only: the covered read
// asks nothing, and a read of any other entry still raises the dialog.
func TestEntryLeaseCoversOnlyThatEntry(t *testing.T) {
	g, s := newGate(t)
	tree := &fakeTree{procs: map[int]sysinfo.Proc{
		300: {PID: 300, PPID: 100, Start: 5, Exe: "/nix/store/x-pass-sandbox-ctl", Argv: []string{"pass-sandbox-ctl", "show", "a"}},
		100: {PID: 100, PPID: 1, Start: 4, Exe: "/bin/bash", Argv: []string{"bash", "-c", "pass show a"}},
	}}
	tree.install(t)
	sess := register(t, g, s, tree, 300, "/nix/store/x-pass-sandbox-exec", []string{"pass", "show", "a"})
	os.WriteFile(filepath.Join(s.store, "a.gpg"), []byte("ciphertext"), 0o600)
	os.WriteFile(filepath.Join(s.store, "b.gpg"), []byte("ciphertext"), 0o600)

	oldExec := execProgram
	execProgram = func(_ *Scope, _, _ string, _ []string, _ []byte, _ string, _ string, _ string, _ string) ([]byte, []byte, int, error) {
		return []byte("SUPER SECRET"), nil, 0, nil
	}
	t.Cleanup(func() { execProgram = oldExec })
	asked := 0
	oldAsk := askUser
	askUser = func(_ *Gate, _ *Session, _, _ string) bool { asked++; return true }
	t.Cleanup(func() { askUser = oldAsk })

	s.setReadLease("a", time.Now().Add(5*time.Minute))
	if _, err := g.decrypt(sess, tree.procs[300], "a", "read entry a"); err != nil {
		t.Fatalf("a pre-approved read was refused: %v", err)
	}
	if asked != 0 {
		t.Error("the windowed entry still raised a dialog")
	}
	if _, err := g.decrypt(sess, tree.procs[300], "b", "read entry b"); err != nil {
		t.Fatalf("a read of another entry was refused: %v", err)
	}
	if asked != 1 {
		t.Errorf("the window leaked onto another entry (asked=%d, want 1)", asked)
	}
}

// A lapsed or cleared window is nothing at all.
func TestEntryLeaseExpiry(t *testing.T) {
	_, s := newGate(t)
	s.setReadLease("a", time.Now().Add(-time.Second))
	if s.readLeased("a") {
		t.Error("an expired window still covered the entry")
	}
	s.setReadLease("a", time.Now().Add(time.Minute))
	s.setReadLease("a", time.Time{})
	if s.readLeased("a") {
		t.Error("a cleared window still covered the entry")
	}
	if s.readLeased("never-granted") {
		t.Error("an entry with no window read as leased")
	}
}

// The management op warms the cache and records the window; a bad deadline, a
// bad name, an ungranted entry or an unknown scope is a clear error, never a
// silently-open window.
func TestEntryUnlockManagementOp(t *testing.T) {
	g, s := newGate(t)
	os.WriteFile(filepath.Join(s.store, "a.gpg"), []byte("ciphertext"), 0o600)

	oldExec := execProgram
	execProgram = func(_ *Scope, _, _ string, _ []string, _ []byte, _ string, _ string, nonce string, _ string) ([]byte, []byte, int, error) {
		if nonce != "" {
			t.Error("the warm-up stamped a nonce")
		}
		return []byte("SUPER SECRET"), nil, 0, nil
	}
	t.Cleanup(func() { execProgram = oldExec })

	if err := g.entryUnlock(s.key, "a", "300", 0, nil); err != nil {
		t.Fatalf("entryUnlock: %v", err)
	}
	if !s.readLeased("a") {
		t.Error("a successful unlock did not open the entry's window")
	}
	if err := g.entryUnlock(s.key, "b", "300", 0, nil); err == nil {
		t.Error("an ungranted entry was given a window")
	}
	if err := g.entryUnlock(s.key, "../vault", "300", 0, nil); err == nil {
		t.Error("a name that walks out of the store was accepted")
	}
	if err := g.entryUnlock(s.key, "a", "-1", 0, nil); err == nil {
		t.Error("a negative window was accepted")
	}
	if err := g.entryUnlock("nosuchkey", "a", "300", 0, nil); err == nil {
		t.Error("an unknown scope was accepted")
	}
	if err := g.entryUnlock(s.key, "a", "0", 0, nil); err != nil {
		t.Fatalf("closing the window failed: %v", err)
	}
	if s.readLeased("a") {
		t.Error("a zero window did not close the entry's lease")
	}
	// `gpg lock` closes per-entry windows along with the scope-wide one.
	if err := g.entryUnlock(s.key, "a", "300", 0, nil); err != nil {
		t.Fatalf("entryUnlock: %v", err)
	}
	if err := g.gpgUnlock(s.key, "0", 0, nil); err != nil {
		t.Fatalf("gpg lock failed: %v", err)
	}
	if s.readLeased("a") {
		t.Error("gpg lock left the entry's window open")
	}
}

// ── the secret is withheld unless the user allows it ───────────────────────

func TestSecretWithheldOnDenial(t *testing.T) {
	g, s := newGate(t)
	tree := &fakeTree{procs: map[int]sysinfo.Proc{
		300: {PID: 300, PPID: 100, Start: 5, Exe: "/nix/store/x-pass-sandbox-ctl", Argv: []string{"pass-sandbox-ctl", "show", "a"}},
		100: {PID: 100, PPID: 1, Start: 4, Exe: "/bin/bash", Argv: []string{"bash", "-c", "pass show a"}},
	}}
	tree.install(t)
	sess := register(t, g, s, tree, 300, "/nix/store/x-pass-sandbox-exec", []string{"pass", "show", "a"})
	os.WriteFile(filepath.Join(s.store, "a.gpg"), []byte("ciphertext"), 0o600)

	oldExec := execProgram
	execProgram = func(_ *Scope, _, _ string, _ []string, _ []byte, _ string, _ string, _ string, _ string) ([]byte, []byte, int, error) {
		return []byte("SUPER SECRET"), nil, 0, nil
	}
	t.Cleanup(func() { execProgram = oldExec })

	oldAsk := askUser
	askUser = func(_ *Gate, _ *Session, _, _ string) bool { return false }
	t.Cleanup(func() { askUser = oldAsk })

	pt, err := g.decrypt(sess, tree.procs[300], "a", "read entry a")
	if err == nil {
		t.Fatalf("denial still returned plaintext %q", pt)
	}
	if strings.Contains(err.Error(), "SUPER SECRET") {
		t.Errorf("the refusal leaked the secret: %v", err)
	}
}

func TestSecretReturnedOnAllow(t *testing.T) {
	g, s := newGate(t)
	tree := &fakeTree{procs: map[int]sysinfo.Proc{
		300: {PID: 300, PPID: 100, Start: 5, Exe: "/nix/store/x-pass-sandbox-ctl", Argv: []string{"pass-sandbox-ctl", "show", "a"}},
		100: {PID: 100, PPID: 1, Start: 4, Exe: "/bin/bash", Argv: []string{"bash", "-c", "pass show a"}},
	}}
	tree.install(t)
	sess := register(t, g, s, tree, 300, "/nix/store/x-pass-sandbox-exec", []string{"pass", "show", "a"})
	os.WriteFile(filepath.Join(s.store, "a.gpg"), []byte("ciphertext"), 0o600)

	oldExec := execProgram
	execProgram = func(_ *Scope, _, _ string, _ []string, _ []byte, _ string, _ string, _ string, _ string) ([]byte, []byte, int, error) {
		return []byte("SUPER SECRET"), nil, 0, nil
	}
	t.Cleanup(func() { execProgram = oldExec })
	oldAsk := askUser
	askUser = func(_ *Gate, _ *Session, _, _ string) bool { return true }
	t.Cleanup(func() { askUser = oldAsk })

	pt, err := g.decrypt(sess, tree.procs[300], "a", "read entry a")
	if err != nil {
		t.Fatalf("allowed use was refused: %v", err)
	}
	if string(pt) != "SUPER SECRET" {
		t.Errorf("plaintext = %q", pt)
	}
}

// ── what is listed needs no key ────────────────────────────────────────────

func TestListingNeedsNoKey(t *testing.T) {
	_, s := newGate(t)
	for _, e := range []string{"jira-token", "gh/github-token", "mail/app"} {
		p := filepath.Join(s.store, e+".gpg")
		os.MkdirAll(filepath.Dir(p), 0o700)
		os.WriteFile(p, []byte("x"), 0o600)
	}
	all, err := s.list("")
	if err != nil || len(all) != 3 {
		t.Fatalf("list = %v, %v", all, err)
	}
	found, _ := s.grep("jira")
	if len(found) != 1 || found[0] != "jira-token" {
		t.Errorf("grep(jira) = %v", found)
	}
	globbed, _ := s.list("gh/*")
	if len(globbed) != 1 {
		t.Errorf("list(gh/*) = %v", globbed)
	}
}

// ── every store op rides on an approved command ─────────────────────────────

func TestStoreOpsNeedACommand(t *testing.T) {
	g, s := newGate(t)
	os.WriteFile(filepath.Join(s.store, "a.gpg"), []byte("ciphertext"), 0o600)
	for _, req := range []wire.Request{
		{Op: "list"},
		{Op: "find", Args: []string{"a"}},
		{Op: "grep", Args: []string{"a"}},
		{Op: "locked"},
		{Op: "rm", Args: []string{"a"}},
		{Op: "mv", Args: []string{"a", "b"}},
	} {
		resp, _ := roundTrip(t, g, s, req, nil)
		if resp.OK {
			t.Errorf("%s outside an approved command succeeded", req.Op)
		}
		if !strings.Contains(resp.Error, "pass-sandbox-exec") {
			t.Errorf("%s refusal did not say how to run the command: %q", req.Op, resp.Error)
		}
	}
	// What describes the wiring, not the store, answers for anyone.
	if resp, _ := roundTrip(t, g, s, wire.Request{Op: "whoami"}, nil); !resp.OK {
		t.Errorf("whoami outside a command was refused: %s", resp.Error)
	}
}

// ── the vault may be named but never read ──────────────────────────────────

// A link planted in the store would make an ungranted vault entry readable
// under a granted name — the ciphertext is byte-identical, one key — so the
// read path follows nothing: not the file name, not a directory on the way.
func TestPlantedLinkIntoTheVaultIsRefused(t *testing.T) {
	g, s := newGate(t)
	tree := &fakeTree{procs: map[int]sysinfo.Proc{
		300: {PID: 300, PPID: 100, Start: 5, Exe: "/nix/store/x-pass-sandbox-ctl", Argv: []string{"pass-sandbox-ctl", "show", "a"}},
		100: {PID: 100, PPID: 1, Start: 4, Exe: "/bin/bash", Argv: []string{"bash", "-c", "pass show a"}},
	}}
	tree.install(t)
	sess := register(t, g, s, tree, 300, "/nix/store/x-pass-sandbox-exec", []string{"pass", "show", "a"})
	os.WriteFile(filepath.Join(g.vault, "prod-root.gpg"), []byte("vault ciphertext"), 0o600)

	oldExec := execProgram
	execProgram = func(_ *Scope, _, _ string, _ []string, _ []byte, _ string, _ string, _ string, _ string) ([]byte, []byte, int, error) {
		t.Error("gpg was run on a planted link")
		return nil, nil, 0, nil
	}
	t.Cleanup(func() { execProgram = oldExec })
	oldAsk := askUser
	askUser = func(_ *Gate, _ *Session, _, _ string) bool {
		t.Error("a dialog was raised for an unreadable entry")
		return true
	}
	t.Cleanup(func() { askUser = oldAsk })

	// The file name is the link.
	if err := os.Symlink(filepath.Join(g.vault, "prod-root.gpg"), filepath.Join(s.store, "a.gpg")); err != nil {
		t.Fatal(err)
	}
	if pt, err := g.decrypt(sess, tree.procs[300], "a", "read entry a"); err == nil {
		t.Fatalf("a planted link decrypted to %q", pt)
	}

	// The directory on the way is the link.
	os.Remove(filepath.Join(s.store, "a.gpg"))
	if err := os.Symlink(g.vault, filepath.Join(s.store, "sub")); err != nil {
		t.Fatal(err)
	}
	if pt, err := g.decrypt(sess, tree.procs[300], "sub/prod-root", "read entry sub/prod-root"); err == nil {
		t.Fatalf("a planted directory decrypted to %q", pt)
	}
}

// Unreadable names say which remedy applies: sealed in the vault needs an
// unlock here, nowhere at all needs an import first. Neither raises a dialog.
func TestUnreadableEntryNamesTheRemedy(t *testing.T) {
	g, s := newGate(t)
	tree := &fakeTree{procs: map[int]sysinfo.Proc{
		300: {PID: 300, PPID: 100, Start: 5, Exe: "/nix/store/x-pass-sandbox-ctl", Argv: []string{"pass-sandbox-ctl", "show", "prod-root"}},
		100: {PID: 100, PPID: 1, Start: 4, Exe: "/bin/bash", Argv: []string{"bash", "-c", "pass show prod-root"}},
	}}
	tree.install(t)
	sess := register(t, g, s, tree, 300, "/nix/store/x-pass-sandbox-exec", []string{"pass", "show", "prod-root"})
	os.WriteFile(filepath.Join(g.vault, "prod-root.gpg"), []byte("vault ciphertext"), 0o600)

	oldAsk := askUser
	askUser = func(_ *Gate, _ *Session, _, _ string) bool {
		t.Error("a dialog was raised for an unreadable entry")
		return true
	}
	t.Cleanup(func() { askUser = oldAsk })

	_, err := g.decrypt(sess, tree.procs[300], "prod-root", "read entry prod-root")
	if err == nil || !strings.Contains(err.Error(), "pass-sandbox unlock prod-root") {
		t.Errorf("a vault entry's refusal did not name the unlock: %v", err)
	}
	_, err = g.decrypt(sess, tree.procs[300], "nowhere", "read entry nowhere")
	if err == nil || !strings.Contains(err.Error(), "pass-sandbox copy nowhere") {
		t.Errorf("an unknown entry's refusal did not name the import: %v", err)
	}
}

// The catalog listing is names: `locked` reports what the vault holds, `list`
// what this directory holds, and a body never carries contents.
func TestCatalogListsNamesOnly(t *testing.T) {
	g, s := newGate(t)
	self := os.Getpid()
	tree := &fakeTree{procs: map[int]sysinfo.Proc{
		self: {PID: self, PPID: 999, Start: 5, Exe: "/nix/store/x-pass-sandbox-ctl", Argv: []string{"pass-sandbox-ctl", "locked"}},
		999:  {PID: 999, PPID: 1, Start: 4, Exe: "/nix/store/x-pi", Argv: []string{"pi"}},
	}}
	tree.install(t)
	register(t, g, s, tree, self, "/nix/store/x-pass-sandbox-exec", []string{"pass-sandbox", "locked"})
	os.WriteFile(filepath.Join(s.store, "a.gpg"), []byte("granted ciphertext"), 0o600)
	for _, e := range []string{"prod-root", "gh/github-token"} {
		p := filepath.Join(g.vault, e+".gpg")
		os.MkdirAll(filepath.Dir(p), 0o700)
		os.WriteFile(p, []byte("vault ciphertext"), 0o600)
	}

	resp, out := roundTrip(t, g, s, wire.Request{Op: "locked"}, nil)
	if !resp.OK || len(resp.Entries) != 2 {
		t.Fatalf("locked: ok=%v entries=%v err=%s", resp.OK, resp.Entries, resp.Error)
	}
	if strings.Contains(string(out), "ciphertext") {
		t.Error("the catalog listing carried contents")
	}
	resp, _ = roundTrip(t, g, s, wire.Request{Op: "list"}, nil)
	if !resp.OK || len(resp.Entries) != 1 || resp.Entries[0] != "a" {
		t.Fatalf("list: ok=%v entries=%v err=%s", resp.OK, resp.Entries, resp.Error)
	}
}

// ── the control protocol, end to end ───────────────────────────────────────

// roundTrip drives one request through the real handler over a real socket
// pair, so framing, peer identification and dispatch are all exercised.
func roundTrip(t *testing.T, g *Gate, s *Scope, req wire.Request, body []byte) (wire.Response, []byte) {
	t.Helper()
	fds, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err != nil {
		t.Skipf("socketpair: %v", err)
	}
	srv, err := net.FileConn(os.NewFile(uintptr(fds[0]), "srv"))
	if err != nil {
		t.Fatal(err)
	}
	defer srv.Close()
	cli, err := net.FileConn(os.NewFile(uintptr(fds[1]), "cli"))
	if err != nil {
		t.Fatal(err)
	}
	defer cli.Close()

	done := make(chan struct{})
	go func() { defer close(done); g.handleCtl(s, srv) }()

	if err := wire.WriteReq(cli, req, body); err != nil {
		t.Fatal(err)
	}
	resp, out, _, err := wire.ReadResp(cli)
	if err != nil {
		t.Fatal(err)
	}
	<-done
	return resp, out
}

func TestControlProtocolEndToEnd(t *testing.T) {
	g, s := newGate(t)
	self := os.Getpid()
	const parent = 999
	tree := &fakeTree{procs: map[int]sysinfo.Proc{
		self:   {PID: self, PPID: parent, Start: 5, Exe: "/bin/sh", Argv: []string{"sh", "-c", "pass show a"}},
		parent: {PID: parent, PPID: 1, Start: 4, Exe: "/nix/store/x-pi", Argv: []string{"pi"}},
	}}
	tree.install(t)
	os.WriteFile(filepath.Join(s.store, "a.gpg"), []byte("ciphertext"), 0o600)

	oldExec := execProgram
	execProgram = func(_ *Scope, _, _ string, _ []string, _ []byte, _ string, _ string, nonce string, _ string) ([]byte, []byte, int, error) {
		// Simulate gpg having popped the passphrase dialog: the proxy leaves a
		// marker, and the gate then treats that as the approval.
		if nonce != "" {
			os.WriteFile(filepath.Join(g.prompts, nonce), nil, 0o600)
		}
		return []byte("SUPER SECRET"), nil, 0, nil
	}
	t.Cleanup(func() { execProgram = oldExec })
	oldAsk := askUser
	askUser = func(_ *Gate, _ *Session, _, _ string) bool {
		t.Error("a second dialog was shown for a command that had already been asked")
		return false
	}
	t.Cleanup(func() { askUser = oldAsk })

	clientPath := "/nix/store/x/bin/pass-sandbox-exec"
	oldClient := clientBin
	clientBin = clientPath
	t.Cleanup(func() { clientBin = oldClient })

	// Listing needs no key — but it is still a store op, so it rides on an
	// approved command like every other one.
	resp, _ := roundTrip(t, g, s, wire.Request{Op: "list"}, nil)
	if resp.OK {
		t.Fatal("listing outside an approved command succeeded")
	}
	if !strings.Contains(resp.Error, "pass-sandbox-exec") {
		t.Errorf("refusal did not say how to run the command: %q", resp.Error)
	}

	// A read with no approved command is refused, and names how to do it.
	resp, _ = roundTrip(t, g, s, wire.Request{Op: "show", Args: []string{"a"}}, nil)
	if resp.OK {
		t.Fatal("a read outside an approved command succeeded")
	}
	if !strings.Contains(resp.Error, "pass-sandbox-exec") {
		t.Errorf("refusal did not say how to run the command: %q", resp.Error)
	}

	// gpg argv is checked before anything else: no session can make this work.
	for _, args := range [][]string{
		{"--decrypt", "x.gpg"},
		{"--export-secret-keys", "K"},
		{"--pinentry-mode", "loopback", "--passphrase", "x", "--detach-sign"},
	} {
		resp, _ := roundTrip(t, g, s, wire.Request{Op: "gpg", Args: args}, nil)
		if resp.OK {
			t.Errorf("gpg %v was allowed", args)
		}
	}

	// Register the command, then read: one dialog's worth of approval covers it.
	p := tree.procs[self]
	p.Exe = clientPath
	tree.procs[self] = p
	resp, _ = roundTrip(t, g, s, wire.Request{
		Op: "session", Decl: []string{"pass", "show", "a"}, Cwd: "/work",
		Justify: "e2e: the test reads a granted entry",
	}, nil)
	if !resp.OK {
		t.Fatalf("registration refused: %s", resp.Error)
	}

	// A second registration from inside the command joins it rather than
	// getting a second approval.
	p.Exe = "/bin/sh"
	tree.procs[self] = p
	joined, _ := roundTrip(t, g, s, wire.Request{
		Op: "session", Decl: []string{"pass", "show", "b"}, Cwd: "/work",
	}, nil)
	if !joined.OK || joined.Fields["joined"] != "1" {
		t.Fatalf("a nested registration did not join: ok=%v fields=%v err=%s", joined.OK, joined.Fields, joined.Error)
	}

	resp, out := roundTrip(t, g, s, wire.Request{Op: "show", Args: []string{"a"}}, nil)
	if !resp.OK {
		t.Fatalf("a read inside the approved command was refused: %s", resp.Error)
	}
	if string(out) != "SUPER SECRET" {
		t.Errorf("plaintext = %q", out)
	}

	// Inside the command the catalog answers too: granted names here, the
	// vault's sealed names there.
	resp, _ = roundTrip(t, g, s, wire.Request{Op: "list"}, nil)
	if !resp.OK || len(resp.Entries) != 1 || resp.Entries[0] != "a" {
		t.Fatalf("list: ok=%v entries=%v err=%s", resp.OK, resp.Entries, resp.Error)
	}
	resp, _ = roundTrip(t, g, s, wire.Request{Op: "locked"}, nil)
	if !resp.OK || len(resp.Entries) != 0 {
		t.Fatalf("locked: ok=%v entries=%v err=%s", resp.OK, resp.Entries, resp.Error)
	}

	// An entry this directory is not granted stays unreadable even in a session.
	resp, _ = roundTrip(t, g, s, wire.Request{Op: "show", Args: []string{"vault/other"}}, nil)
	if resp.OK {
		t.Error("an entry outside this directory's grants was read")
	}
}

// A daemon that comes up fresh must open the sockets every existing scope
// already points at. Without this a restart strands every running sandbox on a
// socket with nobody behind it — connect(2) answers "connection refused".
func TestAdoptHeals(t *testing.T) {
	root := t.TempDir()
	g := &Gate{
		root:     root,
		prompts:  filepath.Join(root, "gate", "prompts"),
		auditLog: filepath.Join(root, "audit.log"),
		sessions: map[string]*Session{},
		scopes:   map[string]*Scope{},
	}
	os.MkdirAll(g.prompts, 0o700)
	// A scope the PREVIOUS daemon served: manifest in place, socket file left
	// behind by the dead process.
	key := "k1"
	base := filepath.Join(root, "scopes", key)
	os.MkdirAll(filepath.Join(base, "gate"), 0o700)
	os.WriteFile(filepath.Join(base, "manifest"),
		[]byte("dir\t/Users/maca/Code/eae\nentry\tsome/thing\n"), 0o600)
	// A stale socket file, exactly what connect(2) reports as "refused".
	os.WriteFile(filepath.Join(base, "gate", "ctl.sock"), []byte(""), 0o600)

	g.adoptScopes()

	s, ok := g.scopes[key]
	if !ok {
		t.Fatalf("adoptScopes did not pick up the existing scope %q", key)
	}
	if s.dir != "/Users/maca/Code/eae" {
		t.Errorf("scope dir = %q, want the directory from its manifest", s.dir)
	}
	if _, err := os.Stat(filepath.Join(base, "gate", "ctl.sock")); err != nil {
		t.Fatalf("ctl.sock was not recreated: %v", err)
	}
	// It must be a live listener now, not the leftover file.
	if s.ctl == nil {
		t.Fatal("no listener for the adopted scope")
	}
	s.ctl.Close()
}

// A scope the running gate still holds can lose its sockets under it — the CLI's
// `clear` removes the files, and if the gate was not told, `prepare` used to
// hand back the dead scope and leave every later key use on a missing ctl.sock.
func TestPrepareHealsDeletedSockets(t *testing.T) {
	// A unix socket path is bounded (about 100 bytes), and t.TempDir under a Nix
	// build's TMPDIR is far longer than that, so take a short one.
	root, err := os.MkdirTemp("/tmp", "gate-heal")
	if err != nil {
		t.Skipf("no short tmp dir for a unix socket: %v", err)
	}
	defer os.RemoveAll(root)
	g := &Gate{
		root:     root,
		prompts:  filepath.Join(root, "gate", "prompts"),
		auditLog: filepath.Join(root, "audit.log"),
		sessions: map[string]*Session{},
		scopes:   map[string]*Scope{},
	}
	os.MkdirAll(g.prompts, 0o700)

	if _, err := g.prepare("k1", "/Users/maca/nix"); err != nil {
		t.Fatalf("prepare: %v", err)
	}
	ctl := filepath.Join(root, "scopes", "k1", "gate", "ctl.sock")
	if _, err := os.Stat(ctl); err != nil {
		t.Fatalf("ctl.sock missing after prepare: %v", err)
	}
	os.Remove(ctl)

	s, err := g.prepare("k1", "/Users/maca/nix")
	if err != nil {
		t.Fatalf("prepare with the socket gone: %v", err)
	}
	if _, err := os.Stat(ctl); err != nil {
		t.Fatalf("ctl.sock was not recreated: %v", err)
	}
	if s.ctl == nil {
		t.Fatal("no live listener for the reopened scope")
	}
	s.ctl.Close()
	s.ssh.Close()
}

// Rebuilding the gate must not invalidate every running session. The gate
// trusts its own client exactly, plus any store binary `scope prepare` vouched
// for from host side — and nothing else, so a forged one still gets nowhere.

// The dialog's command line must come from the kernel at request time, not
// from anything a caller declared. What a process says about itself is only
// "as started"; the exec path beside it is the part the kernel owns.
func TestDialogLeadsWithTheCommand(t *testing.T) {
	g, s := newGate(t)
	const rootPID, parent = 700, 600
	tree := &fakeTree{procs: map[int]sysinfo.Proc{
		rootPID: {PID: rootPID, PPID: parent, Start: 5,
			Exe:  "/nix/store/x-git/bin/git",
			Argv: []string{"git", "commit", "-m", "real message"}},
		parent: {PID: parent, PPID: 1, Start: 4, Exe: "/bin/bash", Argv: []string{"bash", "-c", "git commit -m 'real message'"}},
	}}
	tree.install(t)
	// Registered with a DECLARATION that does not match what will run.
	sess := register(t, g, s, tree, rootPID, "/nix/store/x/bin/pass-sandbox-exec",
		[]string{"git", "status"})

	// The process has since exec'd: argv and exec path are the kernel's.
	tree.procs[rootPID] = sysinfo.Proc{PID: rootPID, PPID: parent, Start: 5,
		Exe: "/nix/store/x-git/bin/git", Argv: []string{"git", "commit", "-m", "real message"}}

	text := g.annot(sess, tree.procs[rootPID], "read secret jev/token")
	// The command leads; the action follows and is computed, not claimed.
	if !strings.HasPrefix(text, "command: ") {
		t.Errorf("annot did not lead with the command:\n%s", text)
	}
	if !strings.Contains(text, "action: read secret jev/token") {
		t.Errorf("annot did not carry what the key is for:\n%s", text)
	}
	// The exec path is the kernel's and is always shown.
	if !strings.Contains(text, "prog:   /nix/store/x-git/bin/git") {
		t.Errorf("annot omitted the exec path, the one unforgeable part:\n%s", text)
	}
}
