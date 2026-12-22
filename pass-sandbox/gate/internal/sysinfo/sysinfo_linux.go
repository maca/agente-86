//go:build linux

package sysinfo

import (
	"errors"
	"os"
	"strconv"
	"strings"
	"syscall"
)

// Peer reads the caller's identity from the socket itself: SO_PEERCRED. Linux
// has no pid version, so pidver is 0; a process identity is pid + start time,
// which is what Lookup supplies (Proc.Same treats a zero start as "match on
// pid" so the pair still works).
func Peer(fd int) (pid, pidver int, err error) {
	cred, err := syscall.GetsockoptUcred(fd, syscall.SOL_SOCKET, syscall.SO_PEERCRED)
	if err != nil {
		return 0, 0, errors.New("peer credentials unavailable")
	}
	return int(cred.Pid), 0, nil
}

// Lookup reads one process's identity from /proc. It is a variable so tests can
// stand in a process tree.
var Lookup = lookupProc

// Tty is the controlling terminal ("/dev/pts/N") of the process or its nearest
// ancestor that has one — an agent harness detaches its tool shells, so the
// caller often has no terminal while the agent above it holds the pane. Read
// from the kernel, not from anything the process claims; "" (nothing up the
// chain) routes the prompt to the fallback pinentry. A variable for the same
// reason Lookup is.
var Tty = ttyOf

// procStat parses /proc/<pid>/stat. Fields after the command (which may itself
// contain spaces and parentheses) start at field 3, so the returned slice
// begins there.
func procStat(pid int) ([]string, bool) {
	b, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/stat")
	if err != nil {
		return nil, false
	}
	s := string(b)
	i := strings.LastIndexByte(s, ')')
	if i < 0 || i+2 >= len(s) {
		return nil, false
	}
	return strings.Fields(s[i+2:]), true
}

// statFields: [0]=state [1]=ppid ... [4]=tty_nr ... [19]=starttime.
const (
	statPPID   = 1
	statTTY    = 4
	statStart  = 19
	statMinLen = statStart + 1
)

func ttyOf(pid int) string {
	for depth := 0; depth < 16 && pid > 1; depth++ {
		fields, ok := procStat(pid)
		if ok && len(fields) > statTTY {
			if n, err := strconv.ParseInt(fields[statTTY], 10, 64); err == nil && n > 0 {
				if name := ttyName(int32(n)); name != "" {
					return name
				}
			}
		}
		p, ok := Lookup(pid)
		if !ok {
			return ""
		}
		pid = p.PPID
	}
	return ""
}

// ttyName maps a device number to the node. Terminal nodes live in /dev and,
// for pseudo-terminals, /dev/pts, so both are searched.
func ttyName(tdev int32) string {
	for _, dir := range []string{"/dev", "/dev/pts"} {
		entries, err := os.ReadDir(dir)
		if err != nil {
			continue
		}
		for _, e := range entries {
			p := dir + "/" + e.Name()
			var st syscall.Stat_t
			if err := syscall.Stat(p, &st); err != nil {
				continue
			}
			if st.Mode&syscall.S_IFMT == syscall.S_IFCHR && int32(st.Rdev) == tdev {
				return p
			}
		}
	}
	return ""
}

func lookupProc(pid int) (Proc, bool) {
	p := Proc{PID: pid}
	fields, ok := procStat(pid)
	if !ok {
		p.Err = "process lookup failed"
		return p, false
	}
	if len(fields) >= statMinLen {
		p.PPID, _ = strconv.Atoi(fields[statPPID])
		p.Start, _ = strconv.ParseUint(fields[statStart], 10, 64)
	}

	// The exec path is the kernel's own record of what was exec'd (a symlink
	// /proc maintains), so it is what the gate's trust check may stand on.
	base := "/proc/" + strconv.Itoa(pid)
	if exe, err := os.Readlink(base + "/exe"); err == nil {
		p.Exe = exe
	}

	// argv is the process's own claim (it can rewrite it) — display only.
	if b, err := os.ReadFile(base + "/cmdline"); err == nil && len(b) > 0 {
		raw := strings.TrimRight(string(b), "\x00")
		p.Argv = strings.Split(raw, "\x00")
		p.ArgvOK = true
	} else {
		p.Err = "argv unavailable"
	}
	return p, true
}
