//go:build darwin

package main

// The macOS-only last resort: a plain system dialog. Linux has no equivalent,
// and a terminal prompt that cannot be shown is a denial (see dialog_linux.go).

import (
	"context"
	"fmt"
	"os/exec"
	"strings"
	"time"
)

// confirmOsascript is the fallback: a plain macOS dialog with Allow/Deny.
func confirmOsascript(title, body string) bool {
	ctx, cancel := context.WithTimeout(context.Background(), dialogTimeout)
	defer cancel()
	script := fmt.Sprintf(
		`display dialog %s with title %s buttons {"Deny", "Allow"} default button "Allow" cancel button "Deny" giving up after %d`,
		appleString(body), appleString(title), int(dialogTimeout/time.Second))
	cmd := exec.CommandContext(ctx, "/usr/bin/osascript", "-e", script)
	out, err := cmd.Output()
	if err != nil {
		// -128 is AppleScript's "user cancelled", which includes Esc and the
		// Deny button (it is the cancel button). Either way: deny.
		return false
	}
	return strings.Contains(string(out), "button returned:Allow")
}

// appleString quotes a value for embedding in an AppleScript string literal.
func appleString(s string) string {
	s = strings.ReplaceAll(s, "\\", "\\\\")
	s = strings.ReplaceAll(s, "\"", "\\\"")
	return `"` + s + `"`
}
