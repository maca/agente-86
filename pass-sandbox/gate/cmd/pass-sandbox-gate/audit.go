package main

// The audit log is the record of every key use, written only by the gate and
// (for the prompts themselves) the pinentry proxy. Every column is a
// host-derived fact; there is no column for what a sandbox said about itself,
// because nothing a sandbox says reaches here.

import (
	"fmt"
	"os"
	"strings"
	"sync"
	"time"

	"pass-sandbox-gate/internal/sysinfo"
)

var auditMu sync.Mutex

// audit appends one row:
//
//	ts | scope | kind | object | command | running | via | result
//
// command is the approved command; running is the process that actually made
// the request (so a hook or a helper inside an approved command is visible);
// via is the tool call that led to it.
func (g *Gate) audit(s *Scope, kind, object string, sess *Session, leaf *sysinfo.Proc, result string) {
	if s == nil {
		return
	}
	command, via, running := "", "", ""
	if sess != nil {
		command = sess.Display
		via = sess.Via
	}
	if leaf != nil && leaf.PID != 0 {
		if sess == nil || leaf.PID != sess.Root.PID {
			running = leaf.Cmd()
		}
	}
	row := strings.Join([]string{
		time.Now().UTC().Format("2006-01-02T15:04:05Z"),
		sysinfo.Flatten(s.dir, 160),
		kind,
		sysinfo.Flatten(object, 160),
		sysinfo.Flatten(command, 240),
		sysinfo.Flatten(running, 240),
		sysinfo.Flatten(via, 240),
		sysinfo.Flatten(result, 160),
	}, "\t")

	auditMu.Lock()
	defer auditMu.Unlock()
	f, err := os.OpenFile(g.auditLog, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		return
	}
	defer f.Close()
	if st, err := f.Stat(); err == nil && st.Size() > 4<<20 {
		// Keep a bounded tail; the log is a debugging aid, not a ledger.
		os.Rename(g.auditLog, g.auditLog+".1")
		f.Close()
		f, err = os.OpenFile(g.auditLog, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
		if err != nil {
			return
		}
		defer f.Close()
	}
	fmt.Fprintln(f, row)
}
