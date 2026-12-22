//go:build darwin

package sysinfo

// KERN_PROCARGS2's layout is a darwin detail: the parser and its tests live
// with the darwin implementation.

import "testing"

func TestParseArgs(t *testing.T) {
	raw := packArgs("/nix/store/abc-pass-sandbox-exec/bin/pass-sandbox-exec",
		[]string{"pass-sandbox-exec", "--", "pass", "show", "jev/token"})
	exe, argv, ok := parseArgs(raw)
	if !ok {
		t.Fatal("parseArgs reported failure")
	}
	if want := "/nix/store/abc-pass-sandbox-exec/bin/pass-sandbox-exec"; exe != want {
		t.Errorf("exe = %q, want %q", exe, want)
	}
	if got, want := len(argv), 5; got != want {
		t.Fatalf("argv = %q, want %d entries", argv, want)
	}
	if argv[4] != "jev/token" {
		t.Errorf("argv[4] = %q, want %q", argv[4], "jev/token")
	}
	if Base(exe) != "pass-sandbox-exec" {
		t.Errorf("Base(exe) = %q", Base(exe))
	}
}

func TestParseArgsEmpty(t *testing.T) {
	if exe, _, ok := parseArgs(nil); exe != "" || ok {
		t.Errorf("empty buffer: exe=%q ok=%v, want \"\", false", exe, ok)
	}
}
