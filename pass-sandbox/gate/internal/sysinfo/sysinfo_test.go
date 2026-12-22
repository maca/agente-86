package sysinfo

import (
	"encoding/binary"
	"strings"
	"testing"
)

// The buffer layout is Apple's KERN_PROCARGS2: the exec path, then argc as a
// native int32, then the argument strings. If this parsing were wrong, every
// process the gate looks at would come back unnamed — which is exactly the
// symptom it is here to pin down.
func packArgs(exe string, argv []string) []byte {
	b := []byte(exe)
	b = append(b, 0)
	var n [4]byte
	binary.LittleEndian.PutUint32(n[:], uint32(len(argv)))
	b = append(b, n[:]...)
	for _, a := range argv {
		b = append(b, a...)
		b = append(b, 0)
	}
	// environment follows; the parser must stop before it
	b = append(b, []byte("HOME=/home/x\x00PATH=/bin\x00")...)
	return b
}

func TestFlattenMidKeepsBothEnds(t *testing.T) {
	got := FlattenMid("git commit -m alpha beta gamma delta epsilon", 24)
	if !strings.HasPrefix(got, "git commit") {
		t.Errorf("FlattenMid dropped the head: %q", got)
	}
	if !strings.HasSuffix(got, "epsilon") {
		t.Errorf("FlattenMid dropped the tail: %q", got)
	}
	if !strings.Contains(got, "…") {
		t.Errorf("FlattenMid did not mark the cut: %q", got)
	}
	if short := FlattenMid("git status", 24); short != "git status" {
		t.Errorf("FlattenMid altered a value within budget: %q", short)
	}
}
