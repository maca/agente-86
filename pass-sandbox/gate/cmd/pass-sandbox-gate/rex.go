package main

// The prompt pane under Rex (superlogical.com/rex): the same split below the
// asking pane that tmux gives, through Rex's CLI. Rex has no "which block owns
// this tty" query, so the gate asks every local terminal block for the process
// it started and compares that process's controlling tty — read from the
// kernel, like the asking tty itself — with the one that asked.

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"

	"pass-sandbox-gate/internal/sysinfo"
)

const rexTerminal = "com.superlogical.terminal"

// rexBin finds the rex CLI, probed like tmuxBin: the profile's, then the one
// inside an installed app bundle.
func rexBin() string {
	helper := filepath.Join("Rex.app", "Contents", "Helpers", "Rex Server.rex", "Contents", "MacOS", "rex")
	for _, r := range []string{
		os.Getenv("REX_BIN"),
		"/etc/profiles/per-user/" + userName() + "/bin/rex",
		filepath.Join(os.Getenv("HOME"), ".nix-profile", "bin", "rex"),
		filepath.Join(os.Getenv("HOME"), "Applications", "Home Manager Apps", helper),
		filepath.Join("/Applications", helper),
	} {
		if r != "" {
			if st, err := os.Stat(r); err == nil && st.Mode()&0o111 != 0 {
				return r
			}
		}
	}
	return ""
}

// rexCmd never starts a server: a prompt is no reason to bring Rex up.
func rexCmd(bin string, args ...string) *exec.Cmd {
	return exec.Command(bin, append([]string{"--autostart=false", "--timeout", "5s"}, args...)...)
}

func rexJSON(bin string, v any, args ...string) error {
	out, err := rexCmd(bin, args...).Output()
	if err != nil {
		return err
	}
	return json.Unmarshal(out, v)
}

// rexBlockFor is the terminal block whose started process holds tty; "" when
// tty is in no Rex pane. Only placed blocks on this machine count: a remote
// block's pid names a process on another host, which could share a number
// with one here.
func rexBlockFor(bin, tty string) string {
	var who struct {
		HostID string `json:"host_id"`
	}
	if rexJSON(bin, &who, "whoami", "--json") != nil || who.HostID == "" {
		return ""
	}
	var ls struct {
		Sessions []struct {
			SessionID string `json:"session_id"`
		} `json:"sessions"`
	}
	if rexJSON(bin, &ls, "ls", "--json") != nil {
		return ""
	}
	for _, s := range ls.Sessions {
		var bl struct {
			Blocks []struct {
				BlockID     string `json:"block_id"`
				CreatorName string `json:"creator_name"`
				HostID      string `json:"host_id"`
				Placement   string `json:"placement"`
			} `json:"blocks"`
		}
		if rexJSON(bin, &bl, "block", "ls", "-s", s.SessionID, "--json") != nil {
			continue
		}
		for _, b := range bl.Blocks {
			if b.CreatorName != rexTerminal || b.HostID != who.HostID || b.Placement != "placed" {
				continue
			}
			var p struct {
				Child *struct {
					PID int `json:"pid"`
				} `json:"child"`
			}
			if rexJSON(bin, &p, "block", "call", "-b", b.BlockID, "process") != nil || p.Child == nil {
				continue
			}
			if sysinfo.Tty(p.Child.PID) == tty {
				return b.BlockID
			}
		}
	}
	return ""
}

// rexRemoteAttached reports whether a Rex app is attached from another
// machine, whose person is not at this screen. The server records each
// client's peer from the socket: a remote app reaches it through sshd's
// forwarding, a local one is Rex.app itself.
func rexRemoteAttached() bool {
	bin := rexBin()
	if bin == "" {
		return false
	}
	var ls struct {
		Clients []rexClient `json:"clients"`
	}
	if rexJSON(bin, &ls, "client", "ls", "--json") != nil {
		return false
	}
	for _, c := range ls.Clients {
		if c.remote(sysinfo.Chain) {
			return true
		}
	}
	return false
}

type rexClient struct {
	Info struct {
		Kind string `json:"kind"`
	} `json:"info"`
	Principal struct {
		Transport string `json:"transport"`
		PID       int    `json:"pid"`
	} `json:"principal"`
	ConnectionState string   `json:"connection_state"`
	SessionIDs      []string `json:"session_ids"`
}

func (c rexClient) remote(chain func(pid, depth int) []sysinfo.Proc) bool {
	if c.Info.Kind != "app" || c.ConnectionState != "connected" || len(c.SessionIDs) == 0 {
		return false
	}
	if c.Principal.Transport != "unix" {
		return true
	}
	for _, p := range chain(c.Principal.PID, 16) {
		if strings.HasPrefix(sysinfo.Base(p.Exe), "sshd") {
			return true
		}
	}
	return false
}

// rexRatio is the share of the asking block the prompt takes: 60%, at least
// 20 rows, leaving the block 4. A split divides the block, not the window, so
// a short asking pane yields a short prompt and promptFits decides.
func rexRatio(rows int) int {
	if rows <= 0 {
		return 60
	}
	want := max(20, rows*3/5)
	want = min(want, rows-4)
	return min(max(want*100/rows, 1), 99)
}

// promptTtyRex splits the Rex block that owns tty and returns the new block's
// pty, as promptTtyTmux does for tmux.
func promptTtyRex(tty, title string) (string, func(), error) {
	bin := rexBin()
	if bin == "" {
		return "", nil, errNotHere
	}
	block := rexBlockFor(bin, tty)
	if block == "" {
		return "", nil, errNotHere
	}
	dir, err := os.MkdirTemp("", "pass-sandbox-prompt")
	if err != nil {
		return "", nil, err
	}
	info := filepath.Join(dir, "info")
	rows, _ := ttySize(tty)
	// A zoomed block hides any split of it.
	rexCmd(bin, "zoom", block, "--off").Run()
	// --shell=none runs /bin/sh by path, with Rex's environment, not the gate's.
	var res struct {
		BlockIDs []string `json:"block_ids"`
	}
	err = rexJSON(bin, &res, "split", "-b", block, "--split=below", "--ratio", strconv.Itoa(rexRatio(rows)),
		"--shell=none", "--label", strings.Map(dropControl, title), "--json", "--",
		"/bin/sh", "-c", `printf '%s\n%s\n' "$(tty)" "$TERM" > "$1"; exec sleep 1800`, "sh", info)
	if err != nil || len(res.BlockIDs) == 0 {
		os.RemoveAll(dir)
		return "", nil, fmt.Errorf("rex split of %s failed: %v", block, err)
	}
	split := res.BlockIDs[0]
	cleanup := func() {
		rexCmd(bin, "block", "close", split).Run()
		os.RemoveAll(dir)
	}
	pty, term := promptInfo(info)
	if pty == "" {
		cleanup()
		return "", nil, fmt.Errorf("prompt block %s reported no pty in 2s", split)
	}
	if err := promptFits(pty); err != nil {
		cleanup()
		return "", nil, err
	}
	promptTerm = term
	return pty, cleanup, nil
}

func dropControl(r rune) rune {
	if r < 0x20 || r == 0x7f {
		return -1
	}
	return r
}
