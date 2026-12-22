package main

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestPlainDropsSGR(t *testing.T) {
	in := "\x1b[2mcommand: \x1b[0m\x1b[1;32mgit commit\x1b[0m"
	if got := plain(in); got != "command: git commit" {
		t.Errorf("plain = %q", got)
	}
}

func TestDrivePinentry(t *testing.T) {
	dir := t.TempDir()
	write := func(name, body string) string {
		p := filepath.Join(dir, name)
		if err := os.WriteFile(p, []byte(body), 0o755); err != nil {
			t.Fatal(err)
		}
		return p
	}
	dead := write("dead", "#!/bin/sh\nexit 1\n")
	if _, asked := drivePinentry(context.Background(), dead, "", "t", "b", ""); asked {
		t.Errorf("a pinentry that never greets was reported as asked")
	}
	ok := write("ok", "#!/bin/sh\necho 'OK Pleased to meet you'\nwhile IFS= read -r l; do echo OK; done\n")
	if allowed, asked := drivePinentry(context.Background(), ok, "", "t", "b", ""); !asked || !allowed {
		t.Errorf("drivePinentry = allowed %v, asked %v; want true, true", allowed, asked)
	}
}

func TestAnnotBodyStylesAndTabulates(t *testing.T) {
	body := annotBody("action: pass show x\ncommand: git commit\nprog: /nix/store/x-git\nkey: ABCDEF\n", "Allow this use of the key?", 0, 0)
	if !strings.Contains(body, ansiGreen+"pass show x"+ansiReset) {
		t.Errorf("action not green:\n%q", body)
	}
	if !strings.Contains(body, ansiYellow+"git commit"+ansiReset) {
		t.Errorf("command not yellow:\n%q", body)
	}
	if !strings.Contains(body, ansiCyan+"/nix/store/x-git"+ansiReset) {
		t.Errorf("prog not cyan:\n%q", body)
	}
	if !strings.Contains(body, ansiDim+"key:        "+ansiReset+"ABCDEF") {
		t.Errorf("labels not dim and tabulated:\n%q", body)
	}
	if !strings.HasPrefix(body, "Allow this use of the key?\n\n") {
		t.Errorf("prompt does not lead:\n%q", body)
	}
	if strings.Index(body, "Allow this use of the key?") > strings.Index(body, "command:") {
		t.Errorf("prompt is not above the command:\n%q", body)
	}
}

func TestAnnotBodyShowsTheJustification(t *testing.T) {
	body := annotBody("command: git commit\nbecause: the commit is signed\n", "Allow this use of the key?", 0, 0)
	if !strings.Contains(body, ansiBold+"the commit is signed"+ansiReset) {
		t.Errorf("justification not shown in its own colour:\n%q", body)
	}
	if !strings.Contains(body, ansiDim+"because:    "+ansiReset) {
		t.Errorf("justification label not dim and tabulated:\n%q", body)
	}
}

// The two copies diverge only in their budget: the pane copy is whole, the
// Assuan copy is clamped so the host facts after it survive the 1002-byte line.
func TestAnnotBodyClampsOnlyTheAssuanCopy(t *testing.T) {
	long := strings.Repeat("x", 2000)
	text := "command: " + long + "\nbecause: " + long + "\n"
	full := annotBody(text, "", 0, 0)
	if !strings.Contains(full, long) {
		t.Errorf("the pane copy clamped the command")
	}
	body := annotBody(text, "", commandMax, becauseMax)
	if strings.Contains(body, long) || !strings.Contains(body, "…") {
		t.Errorf("the Assuan copy was not clamped:\n%q", body[:80])
	}
}

func TestAssuanClipCutsAtALineBoundary(t *testing.T) {
	body := "command: " + strings.Repeat("a", 2000) + "%0Ain: /tmp"
	got := assuanClip(body, 950)
	if len(got) > 956 {
		t.Errorf("assuanClip did not bound the argument: %d bytes", len(got))
	}
	if !strings.HasPrefix(got, "command: aaaa") || !strings.HasSuffix(got, "%0A…") {
		t.Errorf("assuanClip = %q", got)
	}
	if strings.Contains(got, "%0Ain:") {
		t.Errorf("assuanClip kept a line past the cut: %q", got)
	}
	// A boundary inside the budget is where the cut lands.
	withLine := "command: " + strings.Repeat("a", 60) + "%0Ain: /tmp%0A" + strings.Repeat("b", 60)
	cut := assuanClip(withLine, 80)
	if !strings.HasSuffix(cut, "%0A…") || strings.Contains(cut, "in: /tmp%0A") {
		t.Errorf("assuanClip did not cut at the line boundary: %q", cut)
	}
}
