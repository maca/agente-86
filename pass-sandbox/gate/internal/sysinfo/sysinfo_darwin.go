//go:build darwin

package sysinfo

/*
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
#include <sys/types.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/sysctl.h>
#include <sys/proc.h>
#include <libproc.h>

static int ps_peer(int fd, int *pid, int *pidver) {
  unsigned int t[8];
  socklen_t len = sizeof(t);
  memset(t, 0, sizeof(t));
  if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, t, &len) == 0 && len >= 32) {
    *pid = (int)t[5];
    *pidver = (int)t[7];
    return 0;
  }
  { int p = 0; socklen_t l2 = sizeof(p);
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &p, &l2) == 0) {
      *pid = p; *pidver = -1; return 0;
    } }
  return -1;
}

// ps_path is proc_pidpath(3): the vnode path of the image the kernel exec'd.
// This is the right question to ask about "which program is this" — argv[0] is
// the process's own claim and KERN_PROCARGS2's leading path is a best-effort
// view of it. proc_pidpath is kernel state and is what the gate's trust check
// should stand on.
static int ps_path(int pid, char *buf, int buflen) {
  int n = proc_pidpath(pid, buf, (uint32_t)buflen);
  return n > 0 ? 0 : -1;
}

static int ps_args(int pid, char *buf, int buflen, int *used) {
  int mib[3];
  size_t size = (size_t)buflen;
  mib[0] = CTL_KERN; mib[1] = KERN_PROCARGS2; mib[2] = pid;
  if (sysctl(mib, 3, buf, &size, NULL, 0) != 0) return -1;
  *used = (int)size;
  return 0;
}

static int ps_parent(int pid, int *ppid, unsigned long long *start) {
  struct kinfo_proc kp;
  int mib[4];
  size_t len = sizeof(kp);
  memset(&kp, 0, sizeof(kp));
  mib[0] = CTL_KERN; mib[1] = KERN_PROC; mib[2] = KERN_PROC_PID; mib[3] = pid;
  if (sysctl(mib, 4, &kp, &len, NULL, 0) != 0 || len < sizeof(kp)) return -1;
  if ((int)kp.kp_proc.p_pid != pid) return -1;
  *ppid = (int)kp.kp_eproc.e_ppid;
  *start = (((unsigned long long)kp.kp_proc.p_starttime.tv_sec) << 20)
         +  (unsigned long long)kp.kp_proc.p_starttime.tv_usec;
  return 0;
}

// The process's controlling terminal, as a device number (NODEV when it has
// none). Same kernel source as the parent: not something the process can
// claim, only something it has.
static int ps_tty(int pid, int *tdev) {
  struct kinfo_proc kp;
  int mib[4];
  size_t len = sizeof(kp);
  memset(&kp, 0, sizeof(kp));
  mib[0] = CTL_KERN; mib[1] = KERN_PROC; mib[2] = KERN_PROC_PID; mib[3] = pid;
  if (sysctl(mib, 4, &kp, &len, NULL, 0) != 0 || len < sizeof(kp)) return -1;
  if ((int)kp.kp_proc.p_pid != pid) return -1;
  *tdev = (int)kp.kp_eproc.e_tdev;
  return 0;
}
*/
import "C"

import (
	"encoding/binary"
	"errors"
	"os"
	"syscall"
	"unsafe"
)

func Peer(fd int) (pid, pidver int, err error) {
	var cpid, cver C.int
	if C.ps_peer(C.int(fd), &cpid, &cver) != 0 {
		return 0, 0, errors.New("peer credentials unavailable")
	}
	return int(cpid), int(cver), nil
}

const argsBufMax = 1 << 20

// Lookup reads one process's identity. Missing pieces come back zero; ok is
// false only when the process could not be looked up at all.
//
// It is a variable so tests can stand in a process tree: the real one needs
// sysctls a sandboxed test cannot make.
var Lookup = lookupProc

// Tty is the controlling terminal ("/dev/ttysNNN") of the process or its
// nearest ancestor that has one — the gate uses it to aim a prompt at the
// pane that asked. The walk matters: agent harnesses detach their tool
// shells, so the caller itself often has no terminal while the agent above
// it lives in a pane. Read from the kernel, not from anything the process
// can claim; "" (no terminal anywhere up the chain) routes the prompt to
// the GUI fallback. It is a variable for the same reason Lookup is.
var Tty = ttyOf

func ttyOf(pid int) string {
	for depth := 0; depth < 16 && pid > 1; depth++ {
		var tdev C.int
		if C.ps_tty(C.int(pid), &tdev) == 0 && tdev >= 0 {
			if name := ttyName(int32(tdev)); name != "" {
				return name
			}
		}
		var ppid C.int
		var start C.ulonglong
		if C.ps_parent(C.int(pid), &ppid, &start) != 0 {
			return ""
		}
		pid = int(ppid)
	}
	return ""
}

func ttyName(tdev int32) string {
	entries, err := os.ReadDir("/dev")
	if err != nil {
		return ""
	}
	for _, e := range entries {
		var st syscall.Stat_t
		p := "/dev/" + e.Name()
		if err := syscall.Stat(p, &st); err != nil {
			continue
		}
		if st.Mode&syscall.S_IFMT == syscall.S_IFCHR && int32(st.Rdev) == tdev {
			return p
		}
	}
	return ""
}

func lookupProc(pid int) (Proc, bool) {
	p := Proc{PID: pid}
	var ppid C.int
	var start C.ulonglong
	if C.ps_parent(C.int(pid), &ppid, &start) != 0 {
		p.Err = "process lookup failed"
		return p, false
	}
	ppidVal := int(ppid)
	p.PPID = ppidVal
	p.Start = uint64(start)

	// The exec path first, from proc_pidpath. Independent of argv, so a process
	// that cannot be asked for its arguments is still identified correctly.
	pbuf := C.malloc(4096)
	if pbuf != nil {
		defer C.free(pbuf)
		if C.ps_path(C.int(pid), (*C.char)(pbuf), 4096) == 0 {
			p.Exe = C.GoString((*C.char)(pbuf))
		}
	}

	// argv is display only. KERN_PROCARGS2 can fail where proc_pidpath does not
	// (permissions, a huge environment, a process mid-exec) — that must never
	// cost us the exec path above.
	buf := C.malloc(C.size_t(argsBufMax))
	if buf == nil {
		p.Err = "argv unavailable (out of memory)"
		return p, true
	}
	defer C.free(buf)
	var used C.int
	if C.ps_args(C.int(pid), (*C.char)(buf), C.int(argsBufMax), &used) != 0 {
		p.Err = "argv unavailable (kern.procargs2 denied or failed)"
		if p.Exe == "" {
			return p, true
		}
		// Still identified: name the image so the caller has something to show.
		p.Argv = []string{p.Exe}
		return p, true
	}
	raw := C.GoBytes(buf, used)
	exe, argv, ok := parseArgs(raw)
	p.Argv, p.ArgvOK = argv, ok
	if p.Exe == "" {
		p.Exe = exe
	}
	return p, true
}

// parseArgs decodes KERN_PROCARGS2: the exec path, then argc, then the
// argument strings. See the layout note in Apple's ps(1) sources.
func parseArgs(raw []byte) (exe string, argv []string, ok bool) {
	// exec path: bytes up to the first NUL
	i := 0
	for i < len(raw) && raw[i] != 0 {
		i++
	}
	exe = string(raw[:i])
	// skip the terminator and any padding NULs
	for i < len(raw) && raw[i] == 0 {
		i++
	}
	if len(raw)-i < 4 {
		return exe, nil, false
	}
	argc := int(binary.LittleEndian.Uint32(raw[i : i+4]))
	if argc < 0 || argc > 4096 {
		return exe, nil, false
	}
	i += 4
	for n := 0; n < argc; n++ {
		start := i
		for i < len(raw) && raw[i] != 0 {
			i++
		}
		if i >= len(raw) {
			return exe, argv, false
		}
		argv = append(argv, string(raw[start:i]))
		i++
	}
	return exe, argv, true
}

// Chain walks parents from pid and returns [pid, parent, …] with at most depth
// entries. Entries beyond a dead process are absent.

var _ = unsafe.Pointer(nil)
