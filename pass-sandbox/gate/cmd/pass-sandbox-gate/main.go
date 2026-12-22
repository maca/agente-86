// Command pass-sandbox-gate is the one host-side process that can reach the
// sandbox keys. Sandboxes never see a key socket again; they see this.
//
// The whole design rests on one property: the gate decides what to put in the
// dialog from the kernel, never from what the asking process says about
// itself. Concretely:
//
//   - A key may only be used by a process whose parent chain reaches a live
//     command that the genuine pass-sandbox-exec binary registered. That
//     registration carries the command line pass-sandbox-exec was given, and
//     because pass-sandbox-exec is a read-only store binary that does exactly
//     "register argv-after---, then exec it", the declared command and the
//     command that runs are the same thing by construction.
//   - Every request is attributed to the process that made it (audit token
//     from the socket) and to the tool call that led to it (the parent of the
//     registered command), both read from the kernel.
//   - Grants are re-checked on every use, against files a sandbox cannot
//     write, so `pass-sandbox lock` takes effect at once.
//
// The dialog is therefore host-derived throughout. Text a sandbox supplies is
// never rendered: pass-sandbox-exec forwards argv verbatim and the gate
// renders what it read from the kernel.
package main

import (
	"crypto/rand"
	"encoding/hex"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"pass-sandbox-gate/internal/sysinfo"
	"pass-sandbox-gate/internal/wire"
)

// Baked in at build time so nothing in the gate's environment can redirect it
// at a program of someone else's choosing.
var (
	gpgBin        = "/usr/bin/gpg"
	passBin       = "/usr/bin/pass"
	sallyportBin  = "/usr/bin/false"
	sallyportPort = "10086"
	pinentry      = "/usr/bin/pinentry-mac"
	pinentryTty   = "" // terminal pinentry, set via ldflags; used when the asking pane's tty is known
	guiFirst      = "" // "1" (macOS): pinentry's dialog before any pane, set via ldflags
)

// clientBin is not baked in: it sits next to the daemon in the same read-only
// store directory, so deriving it from our own exec path gives a path nobody
// can rearrange — and it keeps working for a build run out of a tree.
var clientBin = "/usr/bin/false"

// passSandboxBin is the pass-sandbox CLI, given by the supervisor (launchd,
// systemd) with -pass-sandbox. The gate runs its `scope forget --key` to clear
// a scope whose last session ended; without it leases are not kept at all.
// It cannot be baked in: the CLI is built with this binary's path in it.
var passSandboxBin = ""

func resolveClientBin() {
	self, err := os.Executable()
	if err != nil {
		return
	}
	cand := filepath.Join(filepath.Dir(self), "pass-sandbox-exec")
	if st, err := os.Stat(cand); err == nil && st.Mode().IsRegular() {
		clientBin = cand
	}
	if ra, err := filepath.EvalSymlinks(cand); err == nil {
		clientReal = ra
	}
}

const (
	// A session ends when its command exits. Requests are attributed by
	// walking live parents, so a command that outlives its parent loses
	// access automatically — there is nothing to expire.
	chainDepth = 48
	// How long the user has to answer a dialog before it counts as a denial.
	dialogTimeout = 4 * time.Hour // the user may be away for hours when a prompt lands
)

func main() {
	debug := flag.Bool("debug", false, "also log every request to stderr")
	flag.StringVar(&passSandboxBin, "pass-sandbox", "", "the pass-sandbox CLI, to clear a scope when its last session ends")
	flag.StringVar(&sallyportPort, "sallyport-port", "10086", "loopback port for the visible-browser Sallyport broker")
	flag.Parse()
	resolveClientBin()

	root := filepath.Join(os.Getenv("HOME"), ".pass-sandbox")
	g := &Gate{
		root:     root,
		vault:    filepath.Join(root, "vault"),
		scopes:   map[string]*Scope{},
		sessions: map[string]*Session{},
		prompts:  filepath.Join(root, "gate", "prompts"),
		auditLog: filepath.Join(root, "audit.log"),
	}
	if err := os.MkdirAll(g.prompts, 0o700); err != nil {
		log.Fatalln("gate:", err)
	}
	os.Chmod(filepath.Join(root, "gate"), 0o700)

	// launchd gives the daemon no console, so it keeps its own trace. Only
	// failures and lifecycle events go here; the audit log is the record of
	// key use.
	lf, err := os.OpenFile(filepath.Join(root, "gate.log"), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err == nil {
		defer lf.Close()
		log.SetOutput(io.MultiWriter(lf, stderrOf(*debug)))
	}

	mgmt := filepath.Join(root, "gate.sock")
	os.Remove(mgmt)
	ln, err := net.Listen("unix", mgmt)
	if err != nil {
		log.Fatalln("gate: management socket:", err)
	}
	os.Chmod(mgmt, 0o600)
	log.Println("gate: listening on", mgmt)

	go g.reapLoop()
	g.adoptScopes()
	if passSandboxBin != "" {
		g.leases = newLeaseBook(filepath.Join(root, "gate", "leases"), g.forgetScope)
		g.leases.load()
		go g.leases.loop()
	} else {
		log.Println("gate: no -pass-sandbox: scopes are kept after their last session")
	}
	g.serve(ln, g.handleMgmt)
}

// adoptScopes opens the gate's sockets for every scope that already exists.
// `scope prepare` normally does that, and it runs at every sandbox launch — but
// a daemon that comes up fresh (a rebuild, a crash, a logout) would otherwise
// leave every already-running sandbox pointing at a socket with nobody behind
// it: the file is there, so connect(2) answers "connection refused" instead of
// "no such file". Opening them here makes a restart self-healing instead of
// something each session has to be restarted to recover from.
func (g *Gate) adoptScopes() {
	base := filepath.Join(g.root, "scopes")
	ents, err := os.ReadDir(base)
	if err != nil {
		return
	}
	for _, e := range ents {
		if !e.IsDir() {
			continue
		}
		key := e.Name()
		dir := scopeDir(filepath.Join(base, key))
		if dir == "" {
			dir = "(directory unknown)"
		}
		if _, err := g.prepare(key, dir); err != nil {
			log.Println("gate: could not adopt scope", key, "-", err)
		}
	}
}

func scopeDir(base string) string {
	if b, err := os.ReadFile(filepath.Join(base, "manifest")); err == nil {
		for _, line := range strings.Split(string(b), "\n") {
			if k, v, ok := strings.Cut(line, "\t"); ok && k == "dir" && v != "" {
				return v
			}
		}
	}
	if b, err := os.ReadFile(filepath.Join(base, "where")); err == nil {
		return strings.TrimSpace(string(b))
	}
	return ""
}

type io_Discard struct{}

func (io_Discard) Write(p []byte) (int, error) { return len(p), nil }

func stderrOf(debug bool) io.Writer {
	if debug {
		return os.Stderr
	}
	return io_Discard{}
}

// Gate owns every scope, session and dialog.
type Gate struct {
	root     string
	vault    string // the sealed catalog: every scope may name it, none may read it
	prompts  string
	auditLog string
	scopes   map[string]*Scope
	sessions map[string]*Session
	mu       sync.Mutex
	leases   *leaseBook // nil: scopes outlive their sessions (see leases.go)
}

// Scope is one launch directory: its grants, its store, its gpg-agent and its
// ssh-agent, plus the two sockets its sandbox may reach.
type Scope struct {
	key  string
	role string // the pinentry role directory named after this scope
	dir  string
	ctl  net.Listener
	ssh  net.Listener
	stop chan struct{}

	store    string // scopes/<key>/pass   (host only)
	gnupg    string // scopes/<key>/gnupg (host only)
	sshAgent string // scopes/<key>/ssh-agent/agent.sock (host only)

	mu       sync.Mutex
	sessions map[string]*Session

	// leaseMu guards the two read windows: gpgLeaseUntil is a `gpg unlock`
	// window, during which any read needs no dialog; readUntil is the
	// per-entry form (`unlock <entry> -t`). Both are set only from the
	// management socket (see gpgUnlock and entryUnlock).
	leaseMu       sync.Mutex
	gpgLeaseUntil time.Time
	readUntil     map[string]time.Time

	browserMu         sync.Mutex
	browserLeaseUntil time.Time
	browserTimer      *time.Timer
	browser           *browserClient

	webOnce sync.Once
	web     *scopeWeb
}

// setGPGLease pre-approves reads in this scope until t; zero clears the window.
func (s *Scope) setGPGLease(t time.Time) {
	s.leaseMu.Lock()
	s.gpgLeaseUntil = t
	s.leaseMu.Unlock()
}

// gpgLeased reports whether a read right now is inside the window.
func (s *Scope) gpgLeased() bool {
	s.leaseMu.Lock()
	defer s.leaseMu.Unlock()
	return !s.gpgLeaseUntil.IsZero() && time.Now().Before(s.gpgLeaseUntil)
}

// Zero t clears the entry's window.
func (s *Scope) setReadLease(entry string, t time.Time) {
	s.leaseMu.Lock()
	defer s.leaseMu.Unlock()
	if t.IsZero() {
		delete(s.readUntil, entry)
		return
	}
	if s.readUntil == nil {
		s.readUntil = map[string]time.Time{}
	}
	s.readUntil[entry] = t
}

func (s *Scope) readLeased(entry string) bool {
	s.leaseMu.Lock()
	defer s.leaseMu.Unlock()
	until, ok := s.readUntil[entry]
	if !ok {
		return false
	}
	if !time.Now().Before(until) {
		delete(s.readUntil, entry)
		return false
	}
	return true
}

// `gpg lock` closes every per-entry window along with the scope-wide one.
func (s *Scope) clearReadLeases() {
	s.leaseMu.Lock()
	s.readUntil = nil
	s.leaseMu.Unlock()
}

// Session is one approved command.
type Session struct {
	ID      string
	Scope   *Scope
	Root    sysinfo.Proc // identity of pass-sandbox-exec's pid at registration
	Decl    []string
	Script  string // the shell program, when one was given instead of argv
	Display string
	Via     string
	Cwd     string
	Justify string // the agent's reason for the key use; a claim, shown to the user
	Created time.Time

	mu    sync.Mutex
	gpgOK bool   // the user has approved gpg key use for this command
	sshOK bool   // ... and ssh key use
	tty   string // the asking pane's controlling terminal (kernel-derived), for in-pane prompts
}

func (g *Gate) serve(ln net.Listener, h func(net.Conn)) {
	for {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		go func() {
			defer c.Close()
			h(c)
		}()
	}
}

// ── management (host side only; the sandbox profile never grants this socket) ─

func (g *Gate) handleMgmt(c net.Conn) {
	req, _, err := wire.ReadReq(c)
	if err != nil {
		return
	}
	switch req.Op {
	case "prepare":
		if len(req.Args) < 2 {
			fail(c, "prepare: needs <scope-key> <dir>")
			return
		}
		s, err := g.prepare(req.Args[0], req.Args[1])
		if err != nil {
			fail(c, err.Error())
			return
		}
		ok(c, wire.Response{Fields: map[string]string{
			"ctl": filepath.Join(g.root, "scopes", s.key, "gate", "ctl.sock"),
			"ssh": filepath.Join(g.root, "scopes", s.key, "gate", "ssh.sock"),
		}}, nil)
	case "lease":
		peer, _, err := peerOf(c)
		if err == nil {
			err = g.lease(peer, req.Args)
		}
		if err != nil {
			fail(c, err.Error())
			return
		}
		ok(c, wire.Response{}, nil)
	case "gpgunlock":
		if len(req.Args) < 2 {
			fail(c, "gpgunlock: needs <scope-key> <seconds>")
			return
		}
		pid, _, perr := peerOf(c)
		if err := g.gpgUnlock(req.Args[0], req.Args[1], pid, perr); err != nil {
			fail(c, err.Error())
			return
		}
		ok(c, wire.Response{}, nil)
	case "entryunlock":
		if len(req.Args) < 3 {
			fail(c, "entryunlock: needs <scope-key> <entry> <seconds>")
			return
		}
		pid, _, perr := peerOf(c)
		if err := g.entryUnlock(req.Args[0], req.Args[1], req.Args[2], pid, perr); err != nil {
			fail(c, err.Error())
			return
		}
		ok(c, wire.Response{}, nil)
	case "weblisten":
		if len(req.Args) != 1 {
			fail(c, "weblisten: needs <scope-key>")
			return
		}
		g.webListen(req.Args[0], c)
	case "webdecide":
		if len(req.Args) != 3 {
			fail(c, "webdecide: needs <scope-key> <prompt-id> <allow|deny>")
			return
		}
		if err := g.webDecide(req.Args[0], req.Args[1], req.Args[2]); err != nil {
			fail(c, err.Error())
			return
		}
		ok(c, wire.Response{}, nil)
	case "browserunlock":
		if len(req.Args) != 2 {
			fail(c, "browserunlock: needs <scope-key> <seconds>")
			return
		}
		if err := g.browserUnlock(req.Args[0], req.Args[1]); err != nil {
			fail(c, err.Error())
			return
		}
		ok(c, wire.Response{}, nil)
	case "browserlock":
		if len(req.Args) != 1 {
			fail(c, "browserlock: needs <scope-key>")
			return
		}
		g.mu.Lock()
		s := g.scopes[req.Args[0]]
		g.mu.Unlock()
		if s != nil {
			s.lockBrowser(g)
		}
		ok(c, wire.Response{}, nil)
	case "browserstatus":
		if len(req.Args) != 1 {
			fail(c, "browserstatus: needs <scope-key>")
			return
		}
		g.mu.Lock()
		s := g.scopes[req.Args[0]]
		g.mu.Unlock()
		if s == nil {
			fail(c, "browserstatus: unknown scope")
			return
		}
		ok(c, wire.Response{Fields: s.browserStatus()}, nil)
	case "clear":
		if len(req.Args) < 1 {
			fail(c, "clear: needs <scope-key>")
			return
		}
		g.clear(req.Args[0])
		ok(c, wire.Response{}, nil)
	case "status":
		var names []string
		g.mu.Lock()
		for k := range g.scopes {
			names = append(names, k)
		}
		g.mu.Unlock()
		ok(c, wire.Response{Entries: names}, nil)
	default:
		fail(c, "unknown management op: "+req.Op)
	}
}

// prepare opens (or re-opens) a scope's sockets. Idempotent: every sandbox
// launch runs it, and it must be safe while the scope is in use.
func (g *Gate) prepare(key, dir string) (*Scope, error) {
	if key == "" || strings.ContainsAny(key, "/\\") {
		return nil, fmt.Errorf("bad scope key %q", key)
	}
	g.mu.Lock()
	if s, ok := g.scopes[key]; ok {
		if dir != "" && (s.dir == "" || s.dir == "(directory unknown)") {
			s.dir = dir
		}
		// A scope can be in memory while its sockets are gone: the CLI's `clear`
		// deletes the files, and if it did not reach the gate the stale listener
		// is still here. Reopen rather than hand back a dead scope.
		if _, err := os.Stat(filepath.Join(g.root, "scopes", key, "gate", "ctl.sock")); err == nil {
			g.mu.Unlock()
			return s, nil
		}
		g.mu.Unlock()
		g.clear(key)
	} else {
		g.mu.Unlock()
	}

	base := filepath.Join(g.root, "scopes", key)
	gateDir := filepath.Join(base, "gate")
	if err := os.MkdirAll(gateDir, 0o700); err != nil {
		return nil, err
	}
	ctlPath := filepath.Join(gateDir, "ctl.sock")
	sshPath := filepath.Join(gateDir, "ssh.sock")
	for _, p := range []string{ctlPath, sshPath} {
		os.Remove(p)
	}
	ctlLn, err := net.Listen("unix", ctlPath)
	if err != nil {
		return nil, err
	}
	sshLn, err := net.Listen("unix", sshPath)
	if err != nil {
		ctlLn.Close()
		return nil, err
	}
	// 0600: only the owning user, and only via connect(2) — the sandbox is
	// granted exactly these two paths and nothing else under ~/.pass-sandbox.
	os.Chmod(ctlPath, 0o600)
	os.Chmod(sshPath, 0o600)

	s := &Scope{
		key:      key,
		role:     key,
		dir:      dir,
		ctl:      ctlLn,
		ssh:      sshLn,
		stop:     make(chan struct{}),
		store:    filepath.Join(base, "pass"),
		gnupg:    filepath.Join(base, "gnupg"),
		sshAgent: filepath.Join(base, "ssh-agent", "agent.sock"),
		sessions: map[string]*Session{},
	}
	g.mu.Lock()
	g.scopes[key] = s
	g.mu.Unlock()

	go g.serve(ctlLn, func(c net.Conn) { g.handleCtl(s, c) })
	go g.serve(sshLn, func(c net.Conn) { g.handleSSH(s, c) })
	log.Println("gate: scope", key, "->", dir)
	return s, nil
}

func (g *Gate) clear(key string) {
	g.mu.Lock()
	s, ok := g.scopes[key]
	if ok {
		delete(g.scopes, key)
	}
	for id, sess := range g.sessions {
		if sess.Scope == s {
			delete(g.sessions, id)
		}
	}
	g.mu.Unlock()
	if !ok {
		return
	}
	s.closeBrowser()
	s.closeWeb()
	close(s.stop)
	s.ctl.Close()
	s.ssh.Close()
	os.Remove(filepath.Join(g.root, "scopes", key, "gate", "ctl.sock"))
	os.Remove(filepath.Join(g.root, "scopes", key, "gate", "ssh.sock"))
}

// gpgUnlock opens a read window: one pinentry now (decrypting any entry warms
// the scope agent's cached passphrase — one key, all entries), then no dialog
// until the deadline. The window and that cache share GPG_TTL, so they end
// together. Seconds of 0 just closes one. Management socket only: this IS the
// approval.
func (g *Gate) gpgUnlock(key, seconds string, pid int, perr error) error {
	ttl, err := strconv.Atoi(seconds)
	if err != nil || ttl < 0 {
		return fmt.Errorf("gpgunlock: bad seconds %q", seconds)
	}
	g.mu.Lock()
	s, ok := g.scopes[key]
	g.mu.Unlock()
	if !ok {
		return fmt.Errorf("gpgunlock: no scope %s — is the gate running with this directory's scope prepared?", key)
	}
	if ttl == 0 {
		s.setGPGLease(time.Time{})
		s.clearReadLeases()
		return nil
	}
	entries, err := s.list("")
	if err != nil {
		return fmt.Errorf("gpgunlock: %v", err)
	}
	if len(entries) == 0 {
		return fmt.Errorf("gpgunlock: this scope holds no entries — nothing to unlock")
	}
	entry := entries[0]
	ct, err := g.readEntry(s, entry)
	if err != nil {
		return err
	}
	tty := ""
	if perr == nil {
		tty = sysinfo.Tty(pid)
	}
	use := "gpg unlock: fill the passphrase cache for " + sysinfoBase(s.dir)
	_, errb, code, err := g.run(s, "decrypt", gpgBin,
		[]string{"--batch", "--decrypt"}, ct, use, "", "", tty)
	if err != nil {
		return fmt.Errorf("gpgunlock: %v", err)
	}
	if code != 0 {
		return fmt.Errorf("gpgunlock: could not read %q: %s", entry, strings.TrimSpace(string(errb)))
	}
	s.setGPGLease(time.Now().Add(time.Duration(ttl) * time.Second))
	g.webUnlocked(s, "")
	return nil
}

// entryUnlock is the per-entry form of gpgUnlock. The entry must already be
// granted — the CLI stages it before it asks — so a window can never name an
// entry this directory cannot read. Seconds of 0 closes the entry's window
// without touching the agent. Management socket only: this IS the approval.
func (g *Gate) entryUnlock(key, entry, seconds string, pid int, perr error) error {
	ttl, err := strconv.Atoi(seconds)
	if err != nil || ttl < 0 {
		return fmt.Errorf("entryunlock: bad seconds %q", seconds)
	}
	if err := entryName(entry); err != nil {
		return fmt.Errorf("entryunlock: %v", err)
	}
	g.mu.Lock()
	s, ok := g.scopes[key]
	g.mu.Unlock()
	if !ok {
		return fmt.Errorf("entryunlock: no scope %s — is the gate running with this directory's scope prepared?", key)
	}
	if ttl == 0 {
		s.setReadLease(entry, time.Time{})
		return nil
	}
	if !s.exists(entry) {
		return fmt.Errorf("entryunlock: %s is not granted to this scope — nothing to open a window for", entry)
	}
	ct, err := g.readEntry(s, entry)
	if err != nil {
		return err
	}
	tty := ""
	if perr == nil {
		tty = sysinfo.Tty(pid)
	}
	use := fmt.Sprintf("unlock %s: silent reads for %ss in %s", entry, seconds, sysinfoBase(s.dir))
	_, errb, code, err := g.run(s, "decrypt", gpgBin,
		[]string{"--batch", "--decrypt"}, ct, use, "", "", tty)
	if err != nil {
		return fmt.Errorf("entryunlock: %v", err)
	}
	if code != 0 {
		return fmt.Errorf("entryunlock: could not read %q: %s", entry, strings.TrimSpace(string(errb)))
	}
	s.setReadLease(entry, time.Now().Add(time.Duration(ttl)*time.Second))
	g.audit(s, "unlock", entry, nil, nil, "silent reads for "+seconds+"s")
	g.webUnlocked(s, entry)
	return nil
}

// reap drops sessions whose command has exited. Sessions are also dropped
// implicitly — a dead root can no longer be reached by a parent walk — so this
// only bounds memory.
func (g *Gate) reapLoop() {
	for range time.Tick(60 * time.Second) {
		g.mu.Lock()
		for id, s := range g.sessions {
			if _, ok := sysinfo.Lookup(s.Root.PID); !ok {
				delete(g.sessions, id)
			}
		}
		g.mu.Unlock()
	}
}

// ── the sandbox-facing control protocol ──────────────────────────────────────

func (g *Gate) handleCtl(s *Scope, c net.Conn) {
	req, body, err := wire.ReadReq(c)
	if err != nil {
		return
	}
	pid, pidver, err := peerOf(c)
	if err != nil {
		fail(c, "cannot identify the calling process")
		return
	}
	sess := g.resolveSession(s, pid, pidver, req)

	// Every store op rides on an approved command — listing included. Only
	// session/whoami/pubkey answer for anyone: they describe the wiring, not
	// the store. The gpg and ssh proxies police their own key use.
	if verb, ok := storeOpVerb[req.Op]; ok && sess == nil {
		what := arg(req, 0)
		if what == "" {
			what = "the store"
		}
		fail(c, noSession(verb, what))
		return
	}

	switch req.Op {
	case "session":
		g.opSession(s, c, req, pid, pidver)
	case "whoami":
		fields := map[string]string{"scope": s.key, "dir": s.dir}
		if sess != nil {
			fields["session"] = sess.ID
			fields["command"] = sess.Display
		}
		ok(c, wire.Response{Fields: fields}, nil)
	case "list":
		ents, err := s.list("")
		g.browse(s, c, sess, req, ents, err)
		respond(c, ents, err)
	case "find":
		ents, err := s.list(arg(req, 0))
		g.browse(s, c, sess, req, ents, err)
		respond(c, ents, err)
	case "grep":
		ents, err := s.grep(arg(req, 0))
		g.browse(s, c, sess, req, ents, err)
		respond(c, ents, err)
	case "locked":
		ents, err := walkNames(g.vault, arg(req, 0))
		g.browse(s, c, sess, req, ents, err)
		respond(c, ents, err)
	case "pubkey":
		out, err := g.pubkey()
		respondBody(c, out, nil, err)
	case "show":
		g.opShow(s, c, sess, arg(req, 0), body)
	case "otp":
		g.opOtp(s, c, sess, arg(req, 0))
	case "insert":
		g.opInsert(s, c, sess, arg(req, 0), body)
	case "generate":
		g.opGenerate(s, c, sess, arg(req, 0), arg(req, 1))
	case "rm":
		respond(c, nil, s.rm(arg(req, 0)))
	case "mv":
		respond(c, nil, s.mv(arg(req, 0), arg(req, 1)))
	case "sign":
		g.opGpg(s, c, sess, req, body)
	case "gpg":
		g.opGpg(s, c, sess, req, body)
	case "browser":
		g.opBrowser(s, c, sess, req, body)
	case "browserstatus":
		ok(c, wire.Response{Fields: s.browserStatus()}, nil)
	default:
		fail(c, "unknown op: "+req.Op)
	}
}

// storeOpVerb names each store op in a refusal. Everything here needs an
// approved command; session, whoami and pubkey are not on the list.
var storeOpVerb = map[string]string{
	"list": "listing", "find": "listing", "grep": "searching", "locked": "listing",
	"show": "read", "otp": "read", "insert": "write", "generate": "write",
	"rm": "remove", "mv": "move",
}

// browse records a catalog view. Names only, but it is still what the agent
// learned, so it lands in the audit log like every other gate answer.
func (g *Gate) browse(s *Scope, c net.Conn, sess *Session, req wire.Request, ents []string, err error) {
	if sess == nil || err != nil {
		return
	}
	leaf := peerProc(c)
	object := req.Op
	if a := arg(req, 0); a != "" {
		object += " " + a
	}
	g.audit(s, "browse", object, sess, &leaf, fmt.Sprintf("%d names", len(ents)))
}

func arg(r wire.Request, i int) string {
	if i < len(r.Args) {
		return r.Args[i]
	}
	return ""
}

func ok(c net.Conn, resp wire.Response, body []byte) {
	resp.OK = true
	wire.WriteResp(c, resp, body, nil)
}

func okBody(c net.Conn, resp wire.Response, body, stderr []byte) {
	resp.OK = true
	wire.WriteResp(c, resp, body, stderr)
}

func fail(c net.Conn, msg string) {
	wire.WriteResp(c, wire.Response{OK: false, Error: msg}, nil, nil)
}

func respond(c net.Conn, ents []string, err error) {
	if err != nil {
		fail(c, err.Error())
		return
	}
	ok(c, wire.Response{Entries: ents}, nil)
}

func respondBody(c net.Conn, body, stderr []byte, err error) {
	if err != nil {
		fail(c, err.Error())
		return
	}
	okBody(c, wire.Response{}, body, stderr)
}

func failCode(c net.Conn, code int, errText string, stderr []byte) {
	msg := errText
	if msg == "" {
		msg = fmt.Sprintf("command exited %d", code)
	}
	wire.WriteResp(c, wire.Response{OK: false, Error: msg, Code: code}, nil, stderr)
}

// ── sessions ────────────────────────────────────────────────────────────────

// resolveSession finds the approved command this request belongs to, by
// walking the caller's live parents until one matches a registered command.
// Nothing the caller says is consulted.
func (g *Gate) resolveSession(s *Scope, pid, pidver int, req wire.Request) *Session {
	chain := sysinfo.Chain(pid, chainDepth)
	g.mu.Lock()
	defer g.mu.Unlock()
	for _, p := range chain {
		for _, sess := range g.sessions {
			if sess.Scope != s {
				continue
			}
			if sess.Root.Same(p) {
				return sess
			}
		}
	}
	return nil
}

// opSession registers a command, or joins the one the caller is already inside.
// The declared argv is recorded for display and never used to authorise
// anything: authorisation is the parent walk above.
func (g *Gate) opSession(s *Scope, c net.Conn, req wire.Request, pid, pidver int) {
	fields := map[string]string{}
	if existing := g.resolveSession(s, pid, pidver, req); existing != nil {
		fields["session"] = existing.ID
		fields["joined"] = "1"
		if err := g.fillEnvs(existing, req, fields, pid); err != nil {
			fail(c, err.Error())
			return
		}
		wire.WriteResp(c, wire.Response{OK: true, Fields: fields}, nil, nil)
		return
	}
	sess := g.register(s, pid, req.Decl, req.Cwd, req.Justify, req.Script, fields)
	if sess == nil {
		fail(c, fields["error"])
		return
	}
	if err := g.fillEnvs(sess, req, fields, pid); err != nil {
		g.drop(sess)
		fail(c, err.Error())
		return
	}
	g.audit(s, "session", "", sess, nil, "registered "+sess.Display)
	wire.WriteResp(c, wire.Response{OK: true, Fields: fields}, nil, nil)
}

// register enrolls a command and returns its session, or nil with
// fields["error"] set. The registrant must really be pass-sandbox-exec from
// the store build we were compiled against: that binary does nothing except
// register the argv it was handed and exec it, which is what makes the
// declared command trustworthy as a description of what will run.
func (g *Gate) register(s *Scope, pid int, decl []string, cwd, justify, script string, fields map[string]string) *Session {
	p, okp := sysinfo.Lookup(pid)
	if !okp {
		fields["error"] = "cannot identify the calling process, so its command cannot be vouched for"
		return nil
	}
	// No authentication of the registering program. It buys nothing: the gate
	// is the only way to a secret either way, and the command shown in the
	// dialog is read from the kernel at request time, not believed from here.
	// Decl is kept only as a fallback for the moment before the exec.
	if len(decl) == 0 && script == "" {
		fields["error"] = "no command declared"
		return nil
	}
	root := p
	root.Argv = decl // what this pid execs a moment from now
	display := displayCmd(decl)
	if script != "" {
		display = sysinfo.Flatten(script, 0)
	}
	sess := &Session{
		ID:      newID(),
		Scope:   s,
		Root:    root,
		Decl:    decl,
		Script:  script,
		Display: display,
		Via:     viaOf(pid),
		Cwd:     cwd,
		Justify: strings.TrimSpace(justify),
		Created: time.Now(),
	}
	g.mu.Lock()
	g.sessions[sess.ID] = sess
	g.mu.Unlock()
	fields["session"] = sess.ID
	return sess
}

// detail names what the kernel would not tell us, so a refusal says more than
// an empty parenthesis.
func detail(p sysinfo.Proc) string {
	if p.Err == "" {
		return ""
	}
	return " [" + p.Err + "]"
}

func (g *Gate) drop(sess *Session) {
	g.mu.Lock()
	delete(g.sessions, sess.ID)
	g.mu.Unlock()
}

// fillEnvs resolves --env NAME=entry requests. Each one is a decryption, so
// they share the session's single approval.
func (g *Gate) fillEnvs(sess *Session, req wire.Request, fields map[string]string, pid int) error {
	if len(req.Envs) == 0 {
		return nil
	}
	leaf, _ := sysinfo.Lookup(pid)
	for name, entryList := range req.Envs {
		chosen := ""
		var lastErr error
		for _, entry := range strings.Split(entryList, ",") {
			entry = strings.TrimSpace(entry)
			if entry == "" {
				continue
			}
			if err := entryName(entry); err != nil {
				lastErr = err
				continue
			}
			if !sess.Scope.exists(entry) {
				lastErr = g.notGranted(sess.Scope, entry)
				continue
			}
			chosen = entry
			break
		}
		if chosen == "" {
			if lastErr == nil {
				lastErr = fmt.Errorf("no such entry")
			}
			return fmt.Errorf("pass-sandbox-exec --env %s: %v", name, lastErr)
		}
		pt, err := g.decrypt(sess, leaf, chosen, "hand secret "+chosen+" to the command as "+name)
		if err != nil {
			return fmt.Errorf("--env %s: %v", name, err)
		}
		fields[name] = firstLine(pt)
		g.audit(sess.Scope, "env", chosen, sess, &leaf, "ok")
	}
	return nil
}

// displayCmd is what gets printed as the command: argv[0] without its
// directory, then the arguments exactly as given.
func displayCmd(decl []string) string {
	out := make([]string, len(decl))
	for i, a := range decl {
		if i == 0 {
			a = sysinfo.Base(a)
		}
		out[i] = sysinfo.QuoteArg(a)
	}
	return strings.Join(out, " ")
}

// viaOf names the tool call that led here: the parent of the registered
// command. Under pi/claude/kimi that parent is the `sh -c <command>` the
// harness spawned, which is exactly the command the agent asked to run.
func viaOf(rootPID int) string {
	chain := sysinfo.Chain(rootPID, 4)
	if len(chain) >= 2 {
		return sysinfo.Flatten(chain[1].Cmd(), 240)
	}
	return ""
}

// ── approval ────────────────────────────────────────────────────────────────

// approve gates one kind of key use ("gpg" or "ssh") for a session. A command
// is asked about at most once per kind.
//
// gpg: the operation runs first, because gpg-agent may itself need the
// passphrase — and that prompt, carrying the command, IS the approval (the
// pinentry proxy leaves a marker behind when it shows one). When the cache was
// warm and nothing was asked, the gate asks instead and throws the result away
// unless the user allows it. Either way exactly one dialog, and either way the
// secret is withheld on a refusal.
//
// ssh: nothing would ever ask (the key is loaded with a TTL), so the gate asks
// before forwarding the signature request.
func (g *Gate) approve(sess *Session, kind string, leaf sysinfo.Proc, use string, before bool) (string, bool) {
	sess.mu.Lock()
	done := (kind == "gpg" && sess.gpgOK) || (kind == "ssh" && sess.sshOK)
	sess.mu.Unlock()
	if done {
		return "", true
	}
	if strings.TrimSpace(sess.Justify) == "" {
		g.audit(sess.Scope, kind, use, sess, &leaf, "denied (no justification)")
		return "", false
	}

	nonce := newID()
	text := g.annot(sess, leaf, use)

	// Where to prompt: the caller's controlling terminal, from the kernel. Empty
	// (detached caller) routes prompts to the GUI fallback instead.
	sess.mu.Lock()
	sess.tty = sysinfo.Tty(leaf.PID)
	sess.mu.Unlock()

	if before {
		if !g.confirm(sess, text, g.evidence(sess, leaf, use)) {
			g.audit(sess.Scope, kind, "", sess, &leaf, "denied")
			return "", false
		}
		g.setApproved(sess, kind)
		return "", true
	}
	return nonce, true // caller stamps the nonce into PINENTRY_USER_DATA
}

// refused explains a denial to the caller. A missing justification is the one
// the caller can fix, so it says so instead of a bare "refused".
func (g *Gate) refused(sess *Session) string {
	if strings.TrimSpace(sess.Justify) == "" {
		return "refused: no justification for this use of the key.\n" +
			"Re-run with a one- or two-sentence reason, e.g.\n" +
			"  PASS_SANDBOX_JUSTIFY='why this needs the key' <command>"
	}
	return "refused"
}

func (g *Gate) setApproved(sess *Session, kind string) {
	sess.mu.Lock()
	if kind == "gpg" {
		sess.gpgOK = true
	} else {
		sess.sshOK = true
	}
	sess.mu.Unlock()
}

// afterGpg records the outcome of a gpg operation. prompted is true when the
// pinentry proxy actually showed the passphrase dialog: the user saw the
// command and approved by answering it.
func (g *Gate) afterGpg(sess *Session, nonce, text, note string, prompted bool) bool {
	return g.afterGpgEntry(sess, nonce, "", text, note, prompted)
}

func (g *Gate) afterGpgEntry(sess *Session, nonce, entry, text, note string, prompted bool) bool {
	if prompted {
		g.setApproved(sess, "gpg")
		return true
	}
	if g.confirmEntry(sess, entry, text, note) {
		g.setApproved(sess, "gpg")
		return true
	}
	g.audit(sess.Scope, "gpg", entry, sess, nil, "denied")
	return false
}

// shown reports whether the pinentry proxy displayed a dialog for this nonce.
func (g *Gate) shown(nonce string) bool {
	if nonce == "" {
		return false
	}
	_, err := os.Stat(filepath.Join(g.prompts, nonce))
	return err == nil
}

// annot is the dialog body. Every line is a host-derived fact.
// commandLine is what the session root is actually running, read from the
// kernel at request time. argv is "as started" — a process can rewrite its own
// — so prog (the exec path, a vnode the kernel owns) is shown alongside it.
func commandLine(sess *Session) (cmd, prog string) {
	// What was asked for is the command pass-sandbox-exec was handed. By the
	// time a key is used the root has exec'd its way down to the plumbing, so
	// the kernel's argv here would say "pass-sandbox-ctl show x" — true, but
	// not what anyone typed. `prog` and `running` carry the hard facts.
	if sess.Display != "" {
		cmd = sess.Display
	}
	if p, ok := sysinfo.Lookup(sess.Root.PID); ok && p.PID == sess.Root.PID {
		if p.Exe != "" {
			prog = p.Exe
		}
		if cmd == "" && len(p.Argv) > 0 {
			cmd = displayCmd(p.Argv)
		}
		if cmd == "" && p.Exe != "" {
			cmd = sysinfo.Base(p.Exe)
		}
	}
	return cmd, prog
}

// isPlumbing names the programs this system runs on its own behalf. They are
// not what the sandbox is attempting, and printing them only buries the answer
// the dialog exists to give. Matched on argv[0], so a tool call that merely
// mentions one (bash -c 'pass-sandbox show x') is still shown.
func isPlumbing(s string) bool {
	if s == "" {
		return true
	}
	first := strings.Fields(s)[0]
	first = sysinfo.Base(first)
	switch first {
	// Only the gate's own plumbing. `git`, `gh`, `jira`, `ssh`, `pass` are the
	// sandbox's actual work and belong in the dialog.
	case "pass-sandbox-exec", "pass-sandbox-ctl", "pass-sandbox-gpg",
		"pass-sandbox-gate", "pass-sandbox":
		return true
	}
	return false
}

// commandMax bounds the command the dialog shows. libassuan refuses a SETDESC
// line past ~1000 bytes and the dialog carries more than the command, so the
// value keeps both ends — the tool that starts it and the message at its end.
// The pane copy is unbounded (see confirmPinentry); only the Assuan copy is cut.
const commandMax = 480

// becauseMax bounds the agent's justification in the Assuan copy only.
const becauseMax = 400

// annot is the dialog body. Every line but BECAUSE is a host-derived fact.
//
// The COMMAND leads: it is the evidence the approval rests on, so it is first
// and past it the rest can be lost to the edge of a small pane. The ACTION
// follows, computed here from the request itself, so nothing anyone says about
// themselves can change it. BECAUSE is the agent's own reason — a claim, shown
// to give the user context and flattened so it cannot forge a line. The
// plumbing that carries the request is left out unless it is unexpected.
func (g *Gate) annot(sess *Session, leaf sysinfo.Proc, use string) string {
	var b strings.Builder
	cmd, prog := commandLine(sess)

	if cmd != "" && !isPlumbing(cmd) {
		fmt.Fprintf(&b, "command:%s\n", " "+cmd)
	}
	fmt.Fprintf(&b, "action: %s\n", sysinfo.Flatten(use, 300))
	if sess.Justify != "" {
		fmt.Fprintf(&b, "because:%s\n", " "+sysinfo.Flatten(sess.Justify, 0))
	}
	if sess.Via != "" && !isPlumbing(sess.Via) {
		fmt.Fprintf(&b, "from:   %s\n", sess.Via)
	}
	if prog != "" && !isPlumbing(prog) {
		fmt.Fprintf(&b, "prog:   %s\n", sysinfo.Flatten(prog, 240))
	}
	if leaf.PID != 0 && leaf.PID != sess.Root.PID && !isPlumbing(leaf.Cmd()) {
		fmt.Fprintf(&b, "running:%s\n", " "+sysinfo.Flatten(leaf.Cmd(), 240))
	}
	if sess.Cwd != "" {
		fmt.Fprintf(&b, "in:     %s\n", sysinfo.Flatten(sess.Cwd, 160))
	}
	return b.String()
}

func firstLine(b []byte) string {
	s := string(b)
	if i := strings.IndexByte(s, '\n'); i >= 0 {
		s = s[:i]
	}
	return strings.TrimRight(s, "\r")
}

func newID() string {
	var b [16]byte
	rand.Read(b[:])
	return hex.EncodeToString(b[:])
}

// peerOf reads the caller's identity from the socket itself.
func peerOf(c net.Conn) (int, int, error) {
	type sc interface {
		SyscallConn() (syscall.RawConn, error)
	}
	sysc, ok := c.(sc)
	if !ok {
		return 0, 0, fmt.Errorf("not a socket")
	}
	var pid, pidver int
	var perr error
	raw, err := sysc.SyscallConn()
	if err != nil {
		return 0, 0, err
	}
	err = raw.Control(func(fd uintptr) {
		pid, pidver, perr = sysinfo.Peer(int(fd))
	})
	if err != nil {
		return 0, 0, err
	}
	return pid, pidver, perr
}

// clientReal is clientBin with symlinks resolved, so the check below accepts
// either spelling of the same read-only store binary.
var clientReal = clientBin

// sameFile compares an exec path against the baked-in client path. Both are
// store paths, so this is exact.
func sameFile(a, b string) bool {
	a, b = filepath.Clean(a), filepath.Clean(b)
	if a == b {
		return true
	}
	if ra, err := filepath.EvalSymlinks(a); err == nil {
		a = ra
	}
	if rb, err := filepath.EvalSymlinks(b); err == nil {
		b = rb
	}
	return a == b || filepath.Clean(a) == filepath.Clean(clientReal)
}

// execProgram runs a host program. Tests stand in for it; nothing else does.
var execProgram = execReal

// execReal runs a host program with the scope's keyring and the dialog
// annotation in its environment. It returns stdout, stderr and the exit code.
func execReal(sess *Scope, name, bin string, args []string, stdin []byte, user_data, evidence, nonce, tty string) ([]byte, []byte, int, error) {
	cmd := exec.Command(bin, args...)
	cmd.Env = append(os.Environ(),
		"GNUPGHOME="+sess.gnupg,
		"PASS_AGENT_HOME="+sess.gnupg,
		"PASSWORD_STORE_DIR="+sess.store,
		// The asking pane's tty (host-derived), so gpg-agent forwards it and the
		// pinentry proxy renders the prompt in that pane. Empty = GUI fallback.
		"GPG_TTY="+tty,
	)
	if user_data != "" {
		// The first line is a marker the pinentry proxy leaves behind when it
		// really shows a dialog. It is stripped before display.
		v := "#" + nonce + "\n" + user_data
		cmd.Env = append(cmd.Env, "PINENTRY_USER_DATA="+v)
		// And the same text goes to the proxy through a host-only file. This is
		// the channel that actually works: gpg and gpg-agent do not reliably
		// forward PINENTRY_USER_DATA to the pinentry, and an annotation that
		// never arrives is the whole bug this exists to fix. The directory is
		// denied to every sandbox, so nothing inside one can write it.
		if sess != nil && sess.role != "" {
			dir := filepath.Join(os.Getenv("HOME"), ".pass-sandbox", "pinentry", sess.role)
			os.MkdirAll(dir, 0o700)
			p := filepath.Join(dir, "request")
			if os.WriteFile(p, []byte(v), 0o600) == nil {
				defer os.Remove(p)
			}
			// The pane text is a second channel: it holds the rendered (multiline,
			// coloured) evidence, which the line-based request above cannot carry.
			if evidence != "" {
				ep := filepath.Join(dir, "evidence")
				if os.WriteFile(ep, []byte(evidence), 0o600) == nil {
					defer os.Remove(ep)
				}
			}
		}
	}
	if stdin != nil {
		cmd.Stdin = strings.NewReader(string(stdin))
	}
	var out, errb strings.Builder
	cmd.Stdout = &out
	cmd.Stderr = &errb
	err := cmd.Run()
	code := 0
	if ee, ok := err.(*exec.ExitError); ok {
		code = ee.ExitCode()
		err = nil
	} else if err != nil {
		return []byte(out.String()), []byte(errb.String()), -1, err
	}
	_ = name
	return []byte(out.String()), []byte(errb.String()), code, err
}

func (g *Gate) run(sess *Scope, name, bin string, args []string, stdin []byte, user_data, evidence, nonce, tty string) ([]byte, []byte, int, error) {
	return execProgram(sess, name, bin, args, stdin, user_data, evidence, nonce, tty)
}

// entryName validates a store entry name. Entries name files under the scope
// store, so this is what keeps a request inside the store.
func entryName(s string) error {
	if s == "" {
		return fmt.Errorf("empty entry name")
	}
	if strings.HasPrefix(s, "/") || strings.Contains(s, "\\") {
		return fmt.Errorf("bad entry name: %q", s)
	}
	for _, part := range strings.Split(s, "/") {
		if part == "" || part == "." || part == ".." {
			return fmt.Errorf("bad entry name: %q", s)
		}
	}
	return nil
}

var _ = strconv.Itoa
