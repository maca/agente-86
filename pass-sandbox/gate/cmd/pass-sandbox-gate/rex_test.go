package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"pass-sandbox-gate/internal/sysinfo"
)

// fakeRex answers the four calls rexBlockFor makes with the shapes Rex 1.0.1
// returns.
const fakeRex = `#!/bin/sh
shift 3 # --autostart=false --timeout 5s
case "$*" in
  "whoami --json") echo '{"host_id":"here","block_id":"block:asking"}' ;;
  "ls --json") echo '{"sessions":[{"session_id":"session:a"},{"session_id":"session:b"}]}' ;;
  "block ls -s session:a --json") echo '{"blocks":[
    {"block_id":"block:remote","creator_name":"com.superlogical.terminal","host_id":"elsewhere","placement":"placed"},
    {"block_id":"block:detached","creator_name":"com.superlogical.terminal","host_id":"here","placement":"detached"},
    {"block_id":"block:files","creator_name":"com.superlogical.fs","host_id":"here","placement":"placed"},
    {"block_id":"block:other","creator_name":"com.superlogical.terminal","host_id":"here","placement":"placed"}]}' ;;
  "block ls -s session:b --json") echo '{"blocks":[
    {"block_id":"block:asking","creator_name":"com.superlogical.terminal","host_id":"here","placement":"placed"}]}' ;;
  "block call -b block:remote process") echo '{"child":{"pid":10}}' ;;
  "block call -b block:detached process") echo '{"child":{"pid":10}}' ;;
  "block call -b block:files process") echo '{"child":{"pid":10}}' ;;
  "block call -b block:other process") echo '{"child":{"pid":20}}' ;;
  "block call -b block:asking process") echo '{"last_exit":null,"child":{"pid":30,"name":"login"}}' ;;
  *) exit 4 ;;
esac
`

func TestRexBlockForMatchesOnlyALocalPlacedTerminal(t *testing.T) {
	bin := filepath.Join(t.TempDir(), "rex")
	if err := os.WriteFile(bin, []byte(fakeRex), 0o755); err != nil {
		t.Fatal(err)
	}
	tty := sysinfo.Tty
	t.Cleanup(func() { sysinfo.Tty = tty })
	// pid 10 sits on the asking tty, but only blocks that must be skipped report it.
	sysinfo.Tty = func(pid int) string {
		return map[int]string{10: "/dev/ttys001", 20: "/dev/ttys002", 30: "/dev/ttys001"}[pid]
	}
	if got := rexBlockFor(bin, "/dev/ttys001"); got != "block:asking" {
		t.Errorf("rexBlockFor = %q, want block:asking", got)
	}
	if got := rexBlockFor(bin, "/dev/ttys009"); got != "" {
		t.Errorf("a tty in no block matched %q", got)
	}
}

func TestRexRatio(t *testing.T) {
	for rows, want := range map[int]int{0: 60, 40: 60, 25: 80, 15: 73, 3: 1} {
		if got := rexRatio(rows); got != want {
			t.Errorf("rexRatio(%d) = %d, want %d", rows, got, want)
		}
	}
}

// The shapes `rex client ls --json` returns with the Mac's own app and one
// attached from another Mac over ssh (Rex 1.0.1).
const rexClients = `{"clients":[
  {"info":{"kind":"app","label":"coatlicue"},"principal":{"transport":"unix","pid":736},"connection_state":"connected","session_ids":["session:a"]},
  {"principal":{"transport":"unix","pid":736},"connection_state":"connected"},
  {"info":{"kind":"app","label":"air"},"principal":{"transport":"unix","pid":1938},"connection_state":"connected","session_ids":["session:a"]},
  {"info":{"kind":"cli"},"principal":{"transport":"unix","pid":1406},"connection_state":"connected","session_ids":["session:a"]}
]}`

func TestRexClientRemoteIsAnAppBehindSshd(t *testing.T) {
	var ls struct {
		Clients []rexClient `json:"clients"`
	}
	if err := json.Unmarshal([]byte(rexClients), &ls); err != nil {
		t.Fatal(err)
	}
	chain := func(pid, _ int) []sysinfo.Proc {
		switch pid {
		case 736:
			return []sysinfo.Proc{{PID: 736, Exe: "/Users/maca/Applications/Home Manager Apps/Rex.app/Contents/MacOS/Rex"}}
		case 1938:
			return []sysinfo.Proc{
				{PID: 1938, Exe: "/usr/libexec/sshd-session"},
				{PID: 1933, Exe: "/usr/libexec/sshd-session"},
			}
		}
		return nil
	}
	want := []bool{false, false, true, false}
	for i, c := range ls.Clients {
		if got := c.remote(chain); got != want[i] {
			t.Errorf("client %d: remote = %v, want %v", i, got, want[i])
		}
	}

	lost := ls.Clients[2]
	lost.ConnectionState = "lost"
	if lost.remote(chain) {
		t.Error("a lost client counts as attached")
	}
	tcp := ls.Clients[0]
	tcp.Principal.Transport = "tailscale"
	if !tcp.remote(chain) {
		t.Error("an app over a non-unix transport is not remote")
	}
}
