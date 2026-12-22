// Package sysinfo is the only place that asks the kernel about other
// processes. Everything the gate states about a request comes from here, and
// nothing here reads anything a process could have written about itself:
//
//   - who is on the other end of a unix socket (audit token: pid + pidversion)
//   - what image that process is running (the exec path, straight from
//     KERN_PROCARGS2's first field — the vnode path, not argv[0])
//   - what it was started with (argv)
//   - who its parent is, and when it started (pid + start time is a process
//     identity that survives exec() and cannot be reused by a later pid)
//
// argv lives in the process's own memory, so a program can in principle
// rewrite it. The exec path and the parent chain cannot: they are kernel
// state. Callers therefore treat argv as "as started" and the exec path /
// ancestry as fact.
package sysinfo

import (
	"fmt"
	"strings"
)

// Proc is one process, as the kernel reports it.
type Proc struct {
	PID    int
	PPID   int
	Start  uint64 // start time; with PID this is a stable process identity
	Exe    string // exec path (vnode), "" if the process has gone
	Argv   []string
	ArgvOK bool   // argv was readable
	Err    string // what could not be read, for a diagnosis worth acting on
}

// Same reports whether two records describe the same live process.
func (p Proc) Same(q Proc) bool {
	if p.PID != q.PID {
		return false
	}
	if p.Start == 0 || q.Start == 0 {
		// One side could not read a start time (the pid-version fallback).
		// Treat it as a match on pid alone rather than locking everything out.
		return true
	}
	return p.Start == q.Start
}

// Cmd renders argv the way a shell would show it, flattened to one line and
// shortened. Nothing here is a security boundary — it is what gets printed.
func (p Proc) Cmd() string {
	a := p.Argv
	if len(a) == 0 {
		if p.Exe != "" {
			return Base(p.Exe)
		}
		return "?"
	}
	out := make([]string, 0, len(a))
	for i, s := range a {
		if i == 0 {
			s = Base(s)
		}
		out = append(out, s)
	}
	return Flatten(strings.Join(out, " "), 240)
}

// QuoteArg renders one argv element the way a shell would have to write it:
// bare when every byte is unambiguous, single-quoted otherwise, with control
// bytes made visible so the rendering is a safe single line.
func QuoteArg(s string) string {
	var b strings.Builder
	bare := s != ""
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch {
		case c == '\n':
			b.WriteString(`\n`)
			bare = false
		case c == '\t':
			b.WriteString(`\t`)
			bare = false
		case c == '\r':
			b.WriteString(`\r`)
			bare = false
		case c < 0x20 || c == 0x7f:
			fmt.Fprintf(&b, `\x%02x`, c)
			bare = false
		default:
			if !isSafeArgByte(c) {
				bare = false
			}
			b.WriteByte(c)
		}
	}
	if bare {
		return b.String()
	}
	return "'" + strings.ReplaceAll(b.String(), "'", `'\''`) + "'"
}

func isSafeArgByte(c byte) bool {
	switch {
	case c >= 'a' && c <= 'z', c >= 'A' && c <= 'Z', c >= '0' && c <= '9':
		return true
	}
	switch c {
	case '_', '-', '.', '/', ':', '@', '%', '+', '=', ',':
		return true
	}
	return false
}

// QuoteArgPretty is QuoteArg with newlines and tabs left real, so a multi-line
// argument reads as multiple lines. It is for the pane, which can hold them;
// the bounded Assuan copy still uses QuoteArg. Other control bytes are escaped
// in both.
func QuoteArgPretty(s string) string {
	var b strings.Builder
	bare := s != ""
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch {
		case c == '\n' || c == '\t':
			b.WriteByte(c)
			bare = false
		case c < 0x20 || c == 0x7f:
			fmt.Fprintf(&b, `\x%02x`, c)
			bare = false
		default:
			if !isSafeArgByte(c) {
				bare = false
			}
			b.WriteByte(c)
		}
	}
	if bare {
		return b.String()
	}
	return "'" + strings.ReplaceAll(b.String(), "'", `'\''`) + "'"
}

// Base is the last path element, kept here so callers do not import path/filepath
// just for display.
func Base(s string) string {
	if i := strings.LastIndexByte(s, '/'); i >= 0 {
		return s[i+1:]
	}
	return s
}

// dialogLabels are the reserved prefixes of a dialog line. A flattened value
// still has its colons, so a value reading `command: git status` would look
// like a line of its own to a reader skimming the dialog. Values therefore
// have these colons neutralised: what cannot start a labelled line cannot
// impersonate one.
var dialogLabels = []string{
	"pi-sandbox:", "pass-sandbox:", "command:", "because:", "via:", "running:", "use:", "in:", "key:", "note:",
}

// lowerASCII lowercases without ever changing byte length, so indices into
// the original string stay valid for non-ASCII input.
func lowerASCII(s string) string {
	b := []byte(s)
	for i := range b {
		if b[i] >= 'A' && b[i] <= 'Z' {
			b[i] += 'a' - 'A'
		}
	}
	return string(b)
}

func isWordByte(c byte) bool {
	return c == '_' || c == '-' || (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

func neutralizeLabels(s string) string {
	low := lowerASCII(s)
	out := []byte(s)
	for _, lab := range dialogLabels {
		for start := 0; ; {
			i := strings.Index(low[start:], lab)
			if i < 0 {
				break
			}
			i += start
			start = i + len(lab)
			if i > 0 && isWordByte(low[i-1]) {
				continue // part of a longer word, not a label
			}
			out[i+len(lab)-1] = ';'
		}
	}
	return string(out)
}

// Flatten collapses a value to a single printable line. A dialog line is one
// line by construction: a value that could carry a newline could otherwise
// forge the appearance of a host-supplied line above or below it.
func Flatten(s string, max int) string {
	var b strings.Builder
	for _, r := range s {
		switch {
		case r == '\t' || r == '\n' || r == '\r':
			b.WriteByte(' ')
		case r < 0x20 || r == 0x7f:
			// dropped
		default:
			b.WriteRune(r)
		}
	}
	out := strings.Join(strings.Fields(b.String()), " ")
	out = neutralizeLabels(out)
	if max > 0 && len(out) > max {
		out = out[:max-1] + "…"
	}
	return out
}

// FlattenMid is Flatten with a mid-string ellipsis: a value past the budget
// keeps both ends, because a command's start names the tool and its end carries
// the message. Bounded by runes so multibyte text is never split.
func FlattenMid(s string, max int) string {
	out := Flatten(s, 0)
	if max <= 0 {
		return out
	}
	r := []rune(out)
	if len(r) <= max {
		return out
	}
	head := (max - 1) / 2
	tail := max - 1 - head
	return string(r[:head]) + "…" + string(r[len(r)-tail:])
}

// Peer identifies the process on the other end of a connected unix socket.

func Chain(pid, depth int) []Proc {
	var out []Proc
	seen := map[int]bool{}
	for i := 0; i < depth && pid > 1; i++ {
		if seen[pid] {
			break
		}
		seen[pid] = true
		p, ok := Lookup(pid)
		if !ok {
			break
		}
		out = append(out, p)
		pid = p.PPID
	}
	return out
}
