package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestScopeDirFallsBackToWhere(t *testing.T) {
	base := t.TempDir()
	if err := os.WriteFile(filepath.Join(base, "where"), []byte("/Users/maca/nix\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if got := scopeDir(base); got != "/Users/maca/nix" {
		t.Fatalf("scopeDir = %q, want the where directory", got)
	}
	if err := os.WriteFile(filepath.Join(base, "manifest"), []byte("dir\t/Users/maca/Code/eae\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if got := scopeDir(base); got != "/Users/maca/Code/eae" {
		t.Fatalf("scopeDir = %q, want the manifest directory", got)
	}
}

func TestPrepareRepairsUnknownAdoptedDirectory(t *testing.T) {
	root, err := os.MkdirTemp("/tmp", "gate-dir")
	if err != nil {
		t.Skipf("no short tmp dir for a unix socket: %v", err)
	}
	defer os.RemoveAll(root)
	key := "k1"
	base := filepath.Join(root, "scopes", key)
	if err := os.MkdirAll(filepath.Join(base, "gate"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(base, "gate", "ctl.sock"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	s := &Scope{key: key, dir: "(directory unknown)"}
	g := &Gate{root: root, scopes: map[string]*Scope{key: s}}
	if _, err := g.prepare(key, "/Users/maca/nix"); err != nil {
		t.Fatal(err)
	}
	if s.dir != "/Users/maca/nix" {
		t.Fatalf("scope dir = %q, want the prepared directory", s.dir)
	}
}
