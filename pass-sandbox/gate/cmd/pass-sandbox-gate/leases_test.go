package main

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"pass-sandbox-gate/internal/sysinfo"
)

const scopeA = "0123456789ab"

// leaseFixture: a process tree (launcher 50 -> CLI 60 -> ctl 70), a clock the
// test moves, and a forget that records what it was asked to clear.
type leaseFixture struct {
	tree    *fakeTree
	book    *leaseBook
	g       *Gate
	clock   time.Time
	forgot  []string
	forgetF func(string) error
}

func newLeaseFixture(t *testing.T) *leaseFixture {
	t.Helper()
	f := &leaseFixture{
		tree: &fakeTree{procs: map[int]sysinfo.Proc{
			50: {PID: 50, PPID: 2, Start: 500},
			60: {PID: 60, PPID: 50, Start: 600},
			70: {PID: 70, PPID: 60, Start: 700},
			2:  {PID: 2, PPID: 1, Start: 20},
		}},
		clock: time.Unix(1_000_000, 0),
	}
	f.tree.install(t)
	f.forgetF = func(k string) error { f.forgot = append(f.forgot, k); return nil }
	f.book = newLeaseBook(filepath.Join(t.TempDir(), "leases"), func(k string) error { return f.forgetF(k) })
	f.book.now = func() time.Time { return f.clock }
	f.g = &Gate{leases: f.book}
	return f
}

func (f *leaseFixture) after(d time.Duration) { f.clock = f.clock.Add(d); f.book.reap() }

func TestLeaseHolderMustBeAnAncestorOfTheCaller(t *testing.T) {
	f := newLeaseFixture(t)
	if err := f.g.lease(70, []string{scopeA, "/w", "50"}); err != nil {
		t.Fatalf("the launcher above the caller was refused: %v", err)
	}
	for _, holder := range []string{"77", "1", "0", "x"} {
		if err := f.g.lease(70, []string{scopeA, "/w", holder}); err == nil {
			t.Errorf("holder %s was accepted", holder)
		}
	}
	if err := f.g.lease(70, []string{"../../etc", "/w", "50"}); err == nil {
		t.Error("a key that walks out of the leases directory was accepted")
	}
	got := f.book.sets[scopeA].holders["50-500"]
	if got.PID != 50 || got.Start != 500 {
		t.Errorf("holder recorded as %+v, want the kernel's pid 50 start 500", got)
	}
}

func TestLastSessionGoneClearsAfterGrace(t *testing.T) {
	f := newLeaseFixture(t)
	f.g.lease(70, []string{scopeA, "/w", "50"})

	f.after(leasePoll)
	if len(f.forgot) != 0 {
		t.Fatal("cleared while the session was alive")
	}

	delete(f.tree.procs, 50) // SIGKILL, closed pane, crash: the kernel says gone
	f.after(leasePoll)       // noticed: grace starts
	f.after(leaseGrace - time.Second)
	if len(f.forgot) != 0 {
		t.Fatal("cleared inside the grace")
	}
	f.after(time.Second)
	if len(f.forgot) != 1 || f.forgot[0] != scopeA {
		t.Fatalf("forgot %v, want [%s]", f.forgot, scopeA)
	}
	if _, err := os.Stat(filepath.Join(f.book.root, scopeA)); !os.IsNotExist(err) {
		t.Error("the scope's lease directory outlived the clear")
	}
	f.after(leaseGrace * 3)
	if len(f.forgot) != 1 {
		t.Errorf("cleared again: %v", f.forgot)
	}
}

func TestRelaunchInsideTheGraceKeepsTheGrants(t *testing.T) {
	f := newLeaseFixture(t)
	f.g.lease(70, []string{scopeA, "/w", "50"})
	delete(f.tree.procs, 50)
	f.after(leasePoll)
	f.after(leaseGrace / 2)

	// A new launcher (pid 51) prepares the same scope.
	f.tree.procs[51] = sysinfo.Proc{PID: 51, PPID: 2, Start: 510}
	f.tree.procs[61] = sysinfo.Proc{PID: 61, PPID: 51, Start: 610}
	if err := f.g.lease(61, []string{scopeA, "/w", "51"}); err != nil {
		t.Fatal(err)
	}
	f.after(leaseGrace * 2)
	if len(f.forgot) != 0 {
		t.Fatalf("cleared under a live session: %v", f.forgot)
	}
}

func TestOneSessionOfSeveralEndingKeepsTheGrants(t *testing.T) {
	f := newLeaseFixture(t)
	f.g.lease(70, []string{scopeA, "/w", "50"})
	f.tree.procs[51] = sysinfo.Proc{PID: 51, PPID: 2, Start: 510}
	f.tree.procs[61] = sysinfo.Proc{PID: 61, PPID: 51, Start: 610}
	f.g.lease(61, []string{scopeA, "/w", "51"})

	delete(f.tree.procs, 50)
	f.after(leasePoll)
	f.after(leaseGrace * 2)
	if len(f.forgot) != 0 {
		t.Fatalf("cleared while pi 51 still runs: %v", f.forgot)
	}
	delete(f.tree.procs, 51)
	f.after(leasePoll)
	f.after(leaseGrace)
	if len(f.forgot) != 1 {
		t.Fatalf("forgot %v after the last session ended", f.forgot)
	}
}

func TestAReusedPidIsNotTheHolder(t *testing.T) {
	f := newLeaseFixture(t)
	f.g.lease(70, []string{scopeA, "/w", "50"})
	f.tree.procs[50] = sysinfo.Proc{PID: 50, PPID: 2, Start: 999} // another process, same pid
	f.after(leasePoll)
	f.after(leaseGrace)
	if len(f.forgot) != 1 {
		t.Fatalf("a reused pid kept the grants alive: forgot %v", f.forgot)
	}
}

func TestLeasesSurviveAGateRestart(t *testing.T) {
	f := newLeaseFixture(t)
	f.g.lease(70, []string{scopeA, "/w", "50"})
	// A second scope was waiting out its grace when the gate stopped.
	const scopeB = "ba9876543210"
	f.g.lease(70, []string{scopeB, "/v", "50"})
	delete(f.book.sets[scopeB].holders, "50-500")
	os.Remove(filepath.Join(f.book.root, scopeB, "50-500"))

	// The gate restarts (a rebuild): a fresh book from the same directory.
	restarted := newLeaseBook(f.book.root, f.book.forget)
	restarted.now = f.book.now
	restarted.load()
	f.book = restarted

	f.after(leasePoll)
	f.after(leaseGrace)
	if len(f.forgot) != 1 || f.forgot[0] != scopeB {
		t.Fatalf("forgot %v, want only the scope with no live session (%s)", f.forgot, scopeB)
	}
	if dir := restarted.sets[scopeA].dir; dir != "/w" {
		t.Errorf("restored dir %q", dir)
	}

	delete(f.tree.procs, 50) // the session the restarted gate inherited ends
	f.after(leasePoll)
	f.after(leaseGrace)
	if len(f.forgot) != 2 || f.forgot[1] != scopeA {
		t.Fatalf("forgot %v: the inherited lease was not followed", f.forgot)
	}
}

func TestALaunchWaitsForAClearInProgress(t *testing.T) {
	f := newLeaseFixture(t)
	f.g.lease(70, []string{scopeA, "/w", "50"})
	delete(f.tree.procs, 50)
	f.after(leasePoll)
	f.clock = f.clock.Add(leaseGrace)

	started, release := make(chan struct{}), make(chan struct{})
	f.forgetF = func(k string) error {
		close(started)
		<-release
		f.forgot = append(f.forgot, k)
		return nil
	}
	reaped := make(chan struct{})
	go func() { f.book.reap(); close(reaped) }()
	<-started

	f.tree.procs[51] = sysinfo.Proc{PID: 51, PPID: 2, Start: 510}
	f.tree.procs[61] = sysinfo.Proc{PID: 61, PPID: 51, Start: 610}
	took := make(chan error)
	go func() { took <- f.g.lease(61, []string{scopeA, "/w", "51"}) }()
	select {
	case <-took:
		t.Fatal("a launch took its lease while the scope was being removed")
	case <-time.After(50 * time.Millisecond):
	}
	close(release)
	<-reaped
	if err := <-took; err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(f.book.root, scopeA, "51-510")); err != nil {
		t.Errorf("the new lease is not on disk after the clear: %v", err)
	}
}

func TestNoCLINoLeases(t *testing.T) {
	g := &Gate{}
	if err := g.lease(70, []string{scopeA, "/w", "50"}); err != nil {
		t.Fatalf("a gate without -pass-sandbox must accept and ignore leases: %v", err)
	}
}
