package main

// evidence.go renders the pane text: the whole command and the justification,
// formatted for reading (multiline, syntax-highlighted) instead of squeezed
// into the one bounded Assuan SETDESC line. The proxy prints this verbatim to
// the prompt pane; the gate's own dialog prints the same string in memory.

import (
	"bytes"
	"fmt"
	"strings"

	"github.com/alecthomas/chroma/v2/quick"

	"pass-sandbox-gate/internal/sysinfo"
)

// evidence is the pane body. The labels stay dim; the values carry the colour.
func (g *Gate) evidence(sess *Session, leaf sysinfo.Proc, use string) string {
	var b strings.Builder
	cmd, prog := commandLine(sess)
	if cmd != "" && !isPlumbing(cmd) {
		text := prettyCmd(sess.Decl, cmd)
		if sess.Script != "" {
			text = sess.Script
		}
		b.WriteString(evLine("command", highlightShell(text)))
	}
	if sess.Justify != "" {
		b.WriteString(evLine("because", ansiBold+sysinfo.Flatten(sess.Justify, 0)+ansiReset))
	}
	b.WriteString(evLine("action", ansiGreen+sysinfo.Flatten(use, 300)+ansiReset))
	if sess.Via != "" && !isPlumbing(sess.Via) {
		b.WriteString(evLine("from", ansiMagenta+sysinfo.Flatten(sess.Via, 0)+ansiReset))
	}
	if prog != "" && !isPlumbing(prog) {
		b.WriteString(evLine("prog", ansiCyan+sysinfo.Flatten(prog, 240)+ansiReset))
	}
	if leaf.PID != 0 && leaf.PID != sess.Root.PID && !isPlumbing(leaf.Cmd()) {
		b.WriteString(evLine("running", ansiBlue+sysinfo.Flatten(leaf.Cmd(), 240)+ansiReset))
	}
	if sess.Cwd != "" {
		b.WriteString(evLine("in", sysinfo.Flatten(sess.Cwd, 160)))
	}
	return b.String()
}

func evLine(label, value string) string {
	return fmt.Sprintf("%s%-9s%s%s\n", ansiDim, label+":", ansiReset, value)
}

// prettyCmd renders the registered argv for the pane: an argument containing a
// newline shows as multiple lines. cmd is the single-line rendering, used when
// there is no argv to re-render.
func prettyCmd(decl []string, cmd string) string {
	if len(decl) == 0 {
		return cmd
	}
	parts := make([]string, len(decl))
	for i, a := range decl {
		if i == 0 {
			a = sysinfo.Base(a)
		}
		parts[i] = sysinfo.QuoteArgPretty(a)
	}
	return strings.Join(parts, " ")
}

// highlightShell colours shell text for the terminal. The "terminal" formatter
// and the "friendly" style were chosen to touch only the terminal's own 16
// colours, so the result follows the light/dark theme instead of fighting it.
func highlightShell(src string) string {
	src = sanitizeForPane(src)
	var b bytes.Buffer
	if err := quick.Highlight(&b, src, "bash", "terminal", "friendly"); err != nil {
		return src
	}
	return strings.TrimRight(b.String(), "\n")
}

// sanitizeForPane makes control bytes visible. Newlines and tabs are kept (the
// pane wants them); everything else is escaped, so a command cannot repaint the
// dialog or forge one of its lines.
func sanitizeForPane(s string) string {
	if !strings.ContainsFunc(s, func(r rune) bool {
		return (r < 0x20 && r != '\n' && r != '\t') || r == 0x7f
	}) {
		return s
	}
	var b strings.Builder
	for _, r := range s {
		switch {
		case r == '\n' || r == '\t':
			b.WriteRune(r)
		case r < 0x20 || r == 0x7f:
			fmt.Fprintf(&b, `\x%02x`, r)
		default:
			b.WriteRune(r)
		}
	}
	return b.String()
}
