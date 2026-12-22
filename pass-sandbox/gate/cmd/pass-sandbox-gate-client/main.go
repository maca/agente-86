// Command pass-sandbox-gate-client is the sandbox's only way to reach a key.
// It is a compiled binary on purpose: the gate identifies the caller by its
// exec path, and a shell script would show up as `bash`. Three names, one
// program, chosen by argv[0]:
//
//	pass-sandbox-exec -- <command>…   register the command, then run it
//	pass-sandbox-gpg  …               git's gpg.program: sign and verify
//	pass-sandbox-ctl  <op> …          the pass-sandbox CLI's store operations
//
// pass-sandbox-exec does exactly two things: tell the gate the command line it
// was handed, then exec that command in its own process. That is why the
// command shown in the dialog cannot be faked — the binary that vouches for it
// is a read-only store binary whose only act is to run what it was given.
package main

import (
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"

	"pass-sandbox-gate/internal/wire"
)

func main() {
	me := filepath.Base(os.Args[0])
	switch {
	case strings.Contains(me, "browser"):
		os.Exit(runBrowserCommand(os.Args[1:]))
	case strings.Contains(me, "gpg"):
		os.Exit(runGpg(os.Args[1:]))
	case strings.Contains(me, "ctl"):
		os.Exit(runCtl(os.Args[1:]))
	default:
		os.Exit(runExec(os.Args[1:]))
	}
}

func root() string { return filepath.Join(os.Getenv("HOME"), ".pass-sandbox") }

func scopeKey() string {
	if k := os.Getenv("PASS_SANDBOX_SCOPE_KEY"); k != "" {
		return k
	}
	return "unscoped"
}

func ctlSocket() string {
	return filepath.Join(root(), "scopes", scopeKey(), "gate", "ctl.sock")
}

func mgmtSocket() string { return filepath.Join(root(), "gate.sock") }

func dial(path string) (net.Conn, error) {
	return net.Dial("unix", path)
}

func call(path string, req wire.Request, body []byte) (wire.Response, []byte, []byte, error) {
	c, err := dial(path)
	if err != nil {
		return wire.Response{}, nil, nil, err
	}
	defer c.Close()
	if err := wire.WriteReq(c, req, body); err != nil {
		return wire.Response{}, nil, nil, err
	}
	return wire.ReadResp(c)
}

// ── pass-sandbox-exec ───────────────────────────────────────────────────────

// runExec registers the command it was handed and then becomes it. The command
// is passed through untouched: no shell, no lookup games beyond the ordinary
// PATH resolution any shell would do.
func runExec(args []string) int {
	envs := map[string]string{}
	justify := os.Getenv("PASS_SANDBOX_JUSTIFY")
	script := ""
	var decl []string
	for i := 0; i < len(args); i++ {
		a := args[i]
		switch {
		case a == "--":
			decl = args[i+1:]
			i = len(args)
		case a == "--script":
			if i+1 >= len(args) {
				fmt.Fprintln(os.Stderr, "pass-sandbox-exec: --script wants the program")
				return 2
			}
			i++
			script = args[i]
		case strings.HasPrefix(a, "--script="):
			script = strings.TrimPrefix(a, "--script=")
		case strings.HasPrefix(a, "--justify="):
			justify = strings.TrimPrefix(a, "--justify=")
		case a == "--justify":
			if i+1 >= len(args) {
				fmt.Fprintln(os.Stderr, "pass-sandbox-exec: --justify wants a reason")
				return 2
			}
			i++
			justify = args[i]
		case strings.HasPrefix(a, "--env="):
			k, v, ok := cut(strings.TrimPrefix(a, "--env="), "=")
			if !ok {
				fmt.Fprintln(os.Stderr, "pass-sandbox-exec: --env wants NAME=entry")
				return 2
			}
			envs[k] = v
		case a == "--env":
			if i+1 >= len(args) {
				fmt.Fprintln(os.Stderr, "pass-sandbox-exec: --env wants NAME=entry")
				return 2
			}
			i++
			k, v, ok := cut(args[i], "=")
			if !ok {
				fmt.Fprintln(os.Stderr, "pass-sandbox-exec: --env wants NAME=entry")
				return 2
			}
			envs[k] = v
		case a == "-h" || a == "--help":
			usage()
			return 0
		default:
			// A bare command without `--` is accepted too: the separator is
			// there so a command with its own flags cannot swallow ours.
			decl = args[i:]
			i = len(args)
		}
	}
	if len(decl) == 0 && script == "" {
		usage()
		return 2
	}
	if script != "" {
		// A script is run by a shell; the gate is told the script itself, so the
		// dialog shows shell source (which is what it highlights), not a quoted
		// `bash -c` argument.
		shell := ""
		for _, c := range []string{"bash", "sh", "/bin/bash", "/bin/sh"} {
			if p, err := exec.LookPath(c); err == nil {
				shell = p
				break
			}
		}
		if shell == "" {
			fmt.Fprintln(os.Stderr, "pass-sandbox-exec: --script: no shell found")
			return 1
		}
		decl = []string{shell, "-c", script}
	}

	cwd, _ := os.Getwd()
	resp, _, _, err := call(ctlSocket(), wire.Request{
		Op:      "session",
		Decl:    decl,
		Envs:    envs,
		Cwd:     cwd,
		Justify: justify,
		Script:  script,
	}, nil)
	if err != nil {
		if len(envs) > 0 {
			fmt.Fprintf(os.Stderr, "pass-sandbox-exec: %v\n", err)
			return 1
		}
		// No --env and no gate: run anyway. Anything needing a key will fail
		// with its own message rather than breaking a plain `git status`.
		fmt.Fprintf(os.Stderr, "pass-sandbox-exec: warning: %v (key use will be refused)\n", err)
	} else if !resp.OK {
		fmt.Fprintln(os.Stderr, "pass-sandbox-gate:", resp.Error)
		return 1
	} else {
		for k, v := range resp.Fields {
			if k == "session" || k == "joined" {
				continue
			}
			os.Setenv(k, v)
		}
	}

	// Tells the PATH shims (pass, gh, jira, git, ssh, himalaya) that the
	// command is already inside a session, so they run instead of wrapping
	// again. Forging it only costs the forger their own approval.
	os.Setenv("PASS_EXEC_SESSION", "1")

	bin, err := exec.LookPath(decl[0])
	if err != nil {
		fmt.Fprintf(os.Stderr, "pass-sandbox-exec: %s: %v\n", decl[0], err)
		return 127
	}
	syscall.Exec(bin, decl, os.Environ())
	fmt.Fprintf(os.Stderr, "pass-sandbox-exec: cannot exec %s\n", bin)
	return 126
}

func usage() {
	fmt.Fprint(os.Stderr, `pass-sandbox-exec — run a command with access to this directory's keys

  pass-sandbox-exec [--env NAME=entry]… [--justify REASON] -- <command> [args…]
  pass-sandbox-exec [--env NAME=entry]… [--justify REASON] --script <shell program>

The command is named in the unlock dialog and becomes the only process tree
that may use the keys. --env hands a stored secret to the command's
environment instead of printing it (the first line of the entry). --justify
(or PASS_SANDBOX_JUSTIFY) gives the user a one- or two-sentence reason the key
is needed; a command that uses a key is refused without one. --script runs the
given shell program and shows it as written, so loops and pipelines read as
shell rather than as a quoted argument.

Wrapped tools (pass, gh, jira, git, ssh, himalaya) call this for you.
`)
}

// ── pass-sandbox-gpg ────────────────────────────────────────────────────────

// runGpg is git's gpg.program. argv and the payload are forwarded verbatim;
// the gate decides what is allowed and does the signing on the host side.
func runGpg(args []string) int {
	body, _ := io.ReadAll(os.Stdin)
	resp, out, errb, err := call(ctlSocket(), wire.Request{Op: "gpg", Args: args}, body)
	os.Stdout.Write(out)
	os.Stderr.Write(errb)
	if err != nil {
		fmt.Fprintf(os.Stderr, "pass-sandbox-gpg: %v\n", err)
		return 2
	}
	if !resp.OK {
		fmt.Fprintln(os.Stderr, "pass-sandbox-gpg:", resp.Error)
		if resp.Code != 0 {
			return resp.Code
		}
		return 1
	}
	return resp.Code
}

// ── pass-sandbox-ctl ────────────────────────────────────────────────────────

func runCtl(args []string) int {
	host := false
	if len(args) > 0 && args[0] == "--host" {
		host = true
		args = args[1:]
	}
	if len(args) == 0 {
		fmt.Fprintln(os.Stderr, "pass-sandbox-ctl: needs an operation")
		return 2
	}
	op := args[0]
	rest := args[1:]

	// Only `insert` takes a body (the secret to store).
	var body []byte
	if op == "insert" {
		b, _ := io.ReadAll(os.Stdin)
		body = b
	}

	path := ctlSocket()
	if host {
		path = mgmtSocket()
	}
	resp, out, errb, err := call(path, wire.Request{Op: op, Args: rest}, body)
	os.Stdout.Write(out)
	os.Stderr.Write(errb)
	if err != nil {
		fmt.Fprintf(os.Stderr, "pass-sandbox-ctl: %v\n", err)
		return 1
	}
	if !resp.OK {
		fmt.Fprintln(os.Stderr, "pass-sandbox-ctl:", resp.Error)
		return 1
	}
	for _, e := range resp.Entries {
		fmt.Println(e)
	}
	switch op {
	case "otp":
		fmt.Println(resp.Fields["code"])
	case "generate":
		fmt.Println(resp.Fields["value"])
	case "whoami", "session", "prepare":
		for k, v := range resp.Fields {
			fmt.Printf("%-9s %s\n", k+":", v)
		}
	case "browserstatus":
		for _, k := range []string{"lease", "remaining", "expires", "client"} {
			if value := resp.Fields[k]; value != "" {
				fmt.Printf("%-9s %s\n", k+":", value)
			}
		}
	}
	return resp.Code
}

func cut(s, sep string) (string, string, bool) {
	i := strings.Index(s, sep)
	if i < 0 {
		return s, "", false
	}
	return s[:i], s[i+len(sep):], true
}

var _ = strconv.Itoa
