package main

// Leases: a directory's grants live exactly as long as its sandboxes.
//
// Every sandbox launch takes a lease on its scope before the grants are
// staged (`pass-sandbox scope prepare --holder $$`). The holder is the
// launcher process that lives as long as the session - the Seatbelt wrapper
// waits on sandbox-exec, the Linux launcher execs bwrap - and is recorded by
// pid AND start time, read from the kernel, so a reused pid is not mistaken
// for it. The gate checks holders on a short tick; when a scope has had no
// live holder for `grace`, its grants, store and agents are removed (`scope
// forget --key`), and the next launch there starts with nothing granted.
//
// Nothing here relies on a session's exit trap: SIGKILL, a closed terminal or
// a reboot all leave a holder that the kernel reports gone. Leases are kept on
// disk under the gate's own sealed directory, so a gate restart (every
// rebuild) neither forgets a live session nor a scope that was waiting out its
// grace when the gate went down.
//
// The one way this errs is early, never late: on macOS a wrapper killed on its
// own orphans its pi, which then loses its grants while still running.

import (
	"fmt"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"pass-sandbox-gate/internal/sysinfo"
)

const (
	leaseGrace = 60 * time.Second // a relaunch inside this keeps the grants
	leasePoll  = 10 * time.Second
)

// leaseSet is one scope's holders. A set with no holders is a scope waiting
// out its grace; it is kept (in memory and on disk) until it is cleared.
type leaseSet struct {
	dir        string
	holders    map[string]sysinfo.Proc // "<pid>-<start>"
	emptySince time.Time
}

type leaseBook struct {
	mu       sync.Mutex
	root     string // <gate root>/gate/leases
	grace    time.Duration
	now      func() time.Time
	forget   func(key string) error
	sets     map[string]*leaseSet
	clearing map[string]chan struct{} // scopes being cleared right now
}

func newLeaseBook(root string, forget func(string) error) *leaseBook {
	return &leaseBook{
		root:     root,
		grace:    leaseGrace,
		now:      time.Now,
		forget:   forget,
		sets:     map[string]*leaseSet{},
		clearing: map[string]chan struct{}{},
	}
}

func holderID(p sysinfo.Proc) string {
	return strconv.Itoa(p.PID) + "-" + strconv.FormatUint(p.Start, 10)
}

// validScopeKey is what `pass-sandbox` accepts as a key, and nothing that
// could walk out of the leases directory.
func validScopeKey(k string) bool {
	if k == "unscoped" {
		return true
	}
	if len(k) != 12 {
		return false
	}
	for _, c := range k {
		if !strings.ContainsRune("0123456789abcdef", c) {
			return false
		}
	}
	return true
}

// take records holder as keeping key's grants alive. It waits for a clear of
// the same scope that is already running, so a launch never stages grants
// into a scope that is being removed underneath it.
func (b *leaseBook) take(key, dir string, holder sysinfo.Proc) error {
	if !validScopeKey(key) {
		return fmt.Errorf("bad scope key %q", key)
	}
	b.mu.Lock()
	for {
		ch, busy := b.clearing[key]
		if !busy {
			break
		}
		b.mu.Unlock()
		<-ch
		b.mu.Lock()
	}
	defer b.mu.Unlock()
	s := b.sets[key]
	if s == nil {
		s = &leaseSet{holders: map[string]sysinfo.Proc{}}
		b.sets[key] = s
	}
	s.dir = dir
	s.emptySince = time.Time{}
	id := holderID(holder)
	s.holders[id] = holder
	d := filepath.Join(b.root, key)
	if err := os.MkdirAll(d, 0o700); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(d, id), []byte(dir+"\n"), 0o600)
}

// load restores the book from disk at startup. Holders are taken as they were
// written; the first reap drops the ones that are gone.
func (b *leaseBook) load() {
	keys, err := os.ReadDir(b.root)
	if err != nil {
		return
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	for _, k := range keys {
		if !k.IsDir() || !validScopeKey(k.Name()) {
			continue
		}
		s := &leaseSet{holders: map[string]sysinfo.Proc{}}
		files, _ := os.ReadDir(filepath.Join(b.root, k.Name()))
		for _, f := range files {
			pidS, startS, ok := strings.Cut(f.Name(), "-")
			pid, err1 := strconv.Atoi(pidS)
			start, err2 := strconv.ParseUint(startS, 10, 64)
			if !ok || err1 != nil || err2 != nil {
				continue
			}
			if raw, err := os.ReadFile(filepath.Join(b.root, k.Name(), f.Name())); err == nil {
				s.dir = strings.TrimSpace(string(raw))
			}
			s.holders[f.Name()] = sysinfo.Proc{PID: pid, Start: start}
		}
		b.sets[k.Name()] = s
	}
}

// alive reports whether the process recorded as p is still the one running.
func alive(p sysinfo.Proc) bool {
	q, ok := sysinfo.Lookup(p.PID)
	return ok && p.Same(q)
}

// reap drops holders that are gone, starts the grace for scopes left with
// none, and clears the scopes whose grace has run out. A clear runs outside
// the lock; take waits for it.
func (b *leaseBook) reap() {
	now := b.now()
	var due []string
	b.mu.Lock()
	for key, s := range b.sets {
		for id, h := range s.holders {
			if !alive(h) {
				delete(s.holders, id)
				os.Remove(filepath.Join(b.root, key, id))
				log.Printf("gate: lease %s on scope %s ended", id, key)
			}
		}
		if len(s.holders) > 0 {
			continue
		}
		if s.emptySince.IsZero() {
			s.emptySince = now
			continue
		}
		if now.Sub(s.emptySince) >= b.grace {
			due = append(due, key)
		}
	}
	chans := map[string]chan struct{}{}
	for _, key := range due {
		delete(b.sets, key)
		chans[key] = make(chan struct{})
		b.clearing[key] = chans[key]
	}
	b.mu.Unlock()

	for _, key := range due {
		if err := b.forget(key); err != nil {
			log.Printf("gate: clearing scope %s after its last session: %v", key, err)
		} else {
			log.Printf("gate: cleared scope %s: its last session ended", key)
		}
		os.RemoveAll(filepath.Join(b.root, key))
		b.mu.Lock()
		delete(b.clearing, key)
		close(chans[key])
		b.mu.Unlock()
	}
}

func (b *leaseBook) loop() {
	for range time.Tick(leasePoll) {
		b.reap()
	}
}

// forgetScope is the clear itself: the scope's sockets at the gate, then the
// CLI's `scope forget --key`, which stops the scope's agents and removes its
// directory - the same code a user's `pass-sandbox clear` runs.
func (g *Gate) forgetScope(key string) error {
	g.clear(key)
	if passSandboxBin == "" {
		return fmt.Errorf("no -pass-sandbox given; the scope was left in place")
	}
	cmd := exec.Command(passSandboxBin, "scope", "forget", "--key", key)
	cmd.Env = os.Environ()
	out, err := cmd.CombinedOutput()
	if err != nil {
		return fmt.Errorf("%v: %s", err, strings.TrimSpace(string(out)))
	}
	return nil
}

// lease is the management op: <scope-key> <dir> <holder-pid>. The holder must
// be an ancestor of the process asking - read from the kernel - so a lease
// can only be taken on the launcher that is running `scope prepare`.
func (g *Gate) lease(peer int, args []string) error {
	if g.leases == nil {
		return nil // no CLI to clear with: leases are not kept
	}
	if len(args) < 3 {
		return fmt.Errorf("lease: needs <scope-key> <dir> <holder-pid>")
	}
	pid, err := strconv.Atoi(args[2])
	if err != nil || pid <= 1 {
		return fmt.Errorf("lease: bad holder pid %q", args[2])
	}
	for _, p := range sysinfo.Chain(peer, chainDepth) {
		if p.PID == pid {
			return g.leases.take(args[0], args[1], p)
		}
	}
	return fmt.Errorf("lease: pid %d is not an ancestor of the caller", pid)
}
