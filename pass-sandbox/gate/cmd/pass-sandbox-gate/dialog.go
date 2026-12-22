package main

// The one dialog this gate shows on its own: Allow or Deny a command's use of
// a key. The passphrase prompt is still pinentry's (it comes from gpg-agent
// when the cache is cold) — that dialog carries the same annotation, and the
// pinentry proxy leaves a marker behind so the gate knows the user was asked
// and does not ask twice.

import (
	"context"
	"errors"
	"fmt"
	"log"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unsafe"

	"pass-sandbox-gate/internal/sysinfo"
)

// confirm shows the annotation and reports whether the user allows the use.
// A dialog that times out, errors, or cannot be shown at all is a denial: the
// failure mode is "no key for you", never "help yourself".
var askUser = askUserPinentry

func (g *Gate) confirm(sess *Session, text, note string) bool {
	return g.confirmEntry(sess, "", text, note)
}

func (g *Gate) confirmEntry(sess *Session, entry, text, note string) bool {
	if allowed, asked := g.confirmWeb(sess, entry, text, note); asked {
		return allowed
	}
	return askUser(g, sess, text, note)
}

const (
	ansiReset   = "\033[0m"
	ansiDim     = "\033[2m"
	ansiGreen   = "\033[1;32m"
	ansiYellow  = "\033[1;33m"
	ansiCyan    = "\033[1;36m"
	ansiMagenta = "\033[1;35m"
	ansiBlue    = "\033[1;34m"
	ansiBold    = "\033[1m"
)

// paramColor is the colour of one parameter's value, so the eye can pick a line
// out of the block. The action leads and the command is what will act, so both
// draw the eye; the kernel-derived facts around them are cooler. The label is
// never the thing to read and stays dim.
func paramColor(label string) string {
	switch label {
	case "action":
		return ansiGreen
	case "command":
		return ansiYellow
	case "because":
		return ansiBold
	case "prog":
		return ansiCyan
	case "from":
		return ansiMagenta
	case "running":
		return ansiBlue
	}
	return ""
}

// annotParam is one labelled line of the annotation. The terminal pinentry
// styles these at draw time; the web listener gets the same lines as data.
type annotParam struct {
	Label string `json:"label"`
	Value string `json:"value"`
}

// parseAnnot splits the dialog body into ordered label/value pairs. A line
// that is not `label: value` comes back bare (empty Label) so the caller can
// print it unchanged.
func parseAnnot(text string) []annotParam {
	var out []annotParam
	for _, line := range strings.Split(strings.TrimRight(text, "\n"), "\n") {
		label, value, ok := strings.Cut(line, ":")
		if !ok || label == "" || strings.ContainsAny(label, " \t") || strings.TrimSpace(value) == "" {
			out = append(out, annotParam{Value: line})
			continue
		}
		out = append(out, annotParam{Label: label, Value: strings.TrimLeft(value, " \t")})
	}
	return out
}

// annotParams is the colour-free structured form of the annotation the web
// path uses: the same labelled lines a non-terminal pinentry gets, with no
// terminal styling.
func annotParams(text string) []annotParam {
	var out []annotParam
	for _, p := range parseAnnot(text) {
		if p.Label == "" {
			continue
		}
		p.Value = plain(p.Value)
		out = append(out, p)
	}
	return out
}

// annotBody is the annotation as the terminal pinentry shows it: the question
// leads, then each value in its parameter's colour, the labels dim and
// tabulated. pinentry-tty prints the description verbatim, so ANSI survives;
// the plain text is what a non-terminal dialog gets.
func annotBody(text, question string, cmdMax, whyMax int) string {
	var b strings.Builder
	if question != "" {
		b.WriteString(question + "\n\n")
	}
	for _, p := range parseAnnot(text) {
		if p.Label == "" {
			b.WriteString(p.Value + "\n")
			continue
		}
		name := p.Label + ":"
		value := p.Value
		// The command and the justification are the two lines that grow with
		// the request; the Assuan copy is bounded while the pane copy is not.
		switch {
		case p.Label == "command" && cmdMax > 0:
			value = sysinfo.FlattenMid(value, cmdMax)
		case p.Label == "because" && whyMax > 0:
			value = sysinfo.FlattenMid(value, whyMax)
		}
		if c := paramColor(p.Label); c != "" {
			fmt.Fprintf(&b, "%s%-12s%s%s%s%s\n", ansiDim, name, ansiReset, c, value, ansiReset)
		} else {
			fmt.Fprintf(&b, "%s%-12s%s%s\n", ansiDim, name, ansiReset, value)
		}
	}
	return b.String()
}

// assuanClip bounds a percent-escaped SETDESC argument. libassuan refuses a
// line past ~1000 bytes and the whole annotation is one line; a cut at a line
// boundary (%0A) never splits an escape, and the fallback trims a partial %XX.
// The command leads, so what a cut drops is the trailing facts, never it.
func assuanClip(s string, max int) string {
	if len(s) <= max {
		return s
	}
	cut := s[:max]
	if i := strings.LastIndex(cut, "%0A"); i >= 0 {
		return cut[:i] + "%0A…"
	}
	if i := strings.LastIndex(cut, "%"); i >= 0 && i >= len(cut)-2 {
		cut = cut[:i]
	}
	return cut + "%0A…"
}

// SGR styling is for the terminal pinentry; a GUI one shows the escapes as text.
var ansiRE = regexp.MustCompile("\x1b\\[[0-9;]*m")

func plain(s string) string { return ansiRE.ReplaceAllString(s, "") }

func askUserPinentry(g *Gate, sess *Session, text, note string) bool {
	title := "pass-sandbox: " + sysinfoBase(sess.Scope.dir)
	question := "Allow this use of the key?"
	body := annotBody(text, question, commandMax, becauseMax)

	if allowed, asked := g.confirmPinentry(title, body, note, sess.tty); asked {
		return allowed
	}
	// Nothing could ask: say why, or a denial is all anyone ever sees.
	log.Printf("gate: no dialog could be shown (tty %q); trying the system dialog", sess.tty)
	return confirmOsascript(title, text+"\n"+question)
}

// greetTimeout lets a pinentry that never greets (GUI without a display) yield
// to the next one.
const greetTimeout = 15 * time.Second

// confirmPinentry asks the Allow/Deny annotation: the GUI dialog first when
// guiFirst (macOS) and no Rex app is attached over ssh, else a pane split off
// the asking tty — which a TUI would otherwise draw over — with the pane as
// the fallback where the GUI was tried. asked=false means no prompt could be
// shown, and the caller falls back to osascript.
func (g *Gate) confirmPinentry(title, body, note, tty string) (allowed bool, asked bool) {
	ctx, cancel := context.WithTimeout(context.Background(), dialogTimeout)
	defer cancel()

	if tty != "" {
		go attention(ctx, tty) // ring the terminal while the dialog waits
	}
	if guiFirst == "1" && pinentry != "" && !rexRemoteAttached() {
		if allowed, asked := drivePinentry(ctx, pinentry, "", title, body, note); asked {
			return allowed, true
		}
		log.Printf("gate: no GUI dialog could be shown; trying the prompt pane")
	}
	bin := pinentry
	draw := ""
	if tty != "" && pinentryTty != "" {
		if pop, cl, err := promptTty(tty, title); err == nil {
			bin, draw = pinentryTty, pop
			defer cl()
		} else {
			log.Printf("gate: no prompt pane for %s: %v", tty, err)
		}
	}
	return drivePinentry(ctx, bin, draw, title, body, note)
}

// drivePinentry drives one pinentry through CONFIRM, printing note — the whole
// command and justification — on the pane before the dialog starts.
func drivePinentry(ctx context.Context, bin, draw, title, body, note string) (allowed bool, asked bool) {
	if bin != pinentryTty {
		body = plain(body)
	}
	cmd := exec.CommandContext(ctx, bin)
	// The evidence goes to the pane first: a terminal pinentry does not clear
	// the screen, and this copy is not bounded by the Assuan line.
	if draw != "" && note != "" {
		if f, err := os.OpenFile(draw, os.O_WRONLY|syscall.O_NOCTTY, 0); err == nil {
			fmt.Fprint(f, note)
			if !strings.HasSuffix(note, "\n") {
				fmt.Fprintln(f)
			}
			fmt.Fprintln(f)
			f.Close()
		}
	}
	cmd.Env = append(os.Environ(), "GPG_TTY="+draw)
	if draw != "" && promptTerm != "" {
		// The prompt pane is a tmux terminal; gpg-agent's environment is not.
		cmd.Env = append(cmd.Env, "TERM="+promptTerm)
	}
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return false, false
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return false, false
	}
	if err := cmd.Start(); err != nil {
		return false, false
	}
	defer func() {
		stdin.Close()
		cmd.Process.Kill()
		cmd.Wait()
	}()

	r := newLineReader(stdout)
	if _, ok := r.next(greetTimeout); !ok {
		return false, false // no greeting: not a pinentry we can drive
	}
	send := func(line string) (string, bool) {
		if _, err := fmt.Fprintf(stdin, "%s\n", line); err != nil {
			return "", false
		}
		s, ok := r.next(dialogTimeout)
		return s, ok
	}
	// SETDESC is one Assuan line however many lines it displays, and libassuan
	// refuses it past ~1000 bytes, so the escaped argument is bounded here.
	desc := assuanClip(assuanEscape(body), 950)
	if draw != "" {
		// Aim the terminal pinentry at the prompt pane.
		send("OPTION ttyname=" + draw)
	}
	if resp, ok := send("SETDESC " + desc); !ok || !strings.HasPrefix(resp, "OK") {
		return false, false
	}
	if resp, ok := send("SETTITLE " + assuanEscape(title)); !ok || !strings.HasPrefix(resp, "OK") {
		// Older pinentries have no SETTITLE; keep going.
		_ = resp
	}
	if resp, ok := send("SETOK " + assuanEscape("Allow")); !ok || !strings.HasPrefix(resp, "OK") {
		return false, false
	}
	if resp, ok := send("SETCANCEL " + assuanEscape("Deny")); !ok || !strings.HasPrefix(resp, "OK") {
		return false, false
	}
	resp, ok := send("CONFIRM")
	if !ok {
		return false, false
	}
	send("BYE")
	if strings.HasPrefix(resp, "OK") {
		return true, true
	}
	if strings.HasPrefix(resp, "ERR") {
		return false, true // the user denied, or cancelled
	}
	return false, false
}

// tmuxBin finds a tmux client. Probed, not pinned: a store tmux can refuse
// the running server over a protocol mismatch.
func tmuxBin() string {
	for _, t := range []string{
		os.Getenv("TMUX_BIN"),
		"/etc/profiles/per-user/" + userName() + "/bin/tmux",
		filepath.Join(os.Getenv("HOME"), ".nix-profile", "bin", "tmux"),
		"/run/current-system/sw/bin/tmux",
		"/opt/homebrew/bin/tmux",
		"/usr/local/bin/tmux",
		"/usr/bin/tmux",
	} {
		if t != "" {
			if st, err := os.Stat(t); err == nil && st.Mode()&0o111 != 0 {
				return t
			}
		}
	}
	return ""
}

// userName is the account the gate runs as, from the account database rather
// than $USER, which a supervisor need not set.
func userName() string {
	if u, err := user.Current(); err == nil && u.Username != "" {
		return u.Username
	}
	return os.Getenv("USER")
}

// tmuxSockets lists this user's tmux servers: the default one and any started
// with -L. The gate is a daemon with no $TMUX of its own, so it cannot know
// which server the asking pane is on; it asks each. Where tmux keeps sockets
// depends on TMUX_TMPDIR in the *user's* environment (home-manager's
// secureSocket sets it to $XDG_RUNTIME_DIR on Linux), which a daemon does not
// share, so every place tmux can use is looked at: tmux-UID under
// TMUX_TMPDIR, XDG_RUNTIME_DIR, /run/user/UID and /tmp.
func tmuxSockets() []string {
	uid := strconv.Itoa(os.Getuid())
	var socks []string
	seen := map[string]bool{}
	for _, base := range []string{os.Getenv("TMUX_TMPDIR"), os.Getenv("XDG_RUNTIME_DIR"), "/run/user/" + uid, "/tmp"} {
		if base == "" {
			continue
		}
		dir := filepath.Join(base, "tmux-"+uid)
		if real, err := filepath.EvalSymlinks(dir); err == nil {
			dir = real
		}
		if seen[dir] {
			continue
		}
		seen[dir] = true
		ents, err := os.ReadDir(dir)
		if err != nil {
			continue
		}
		for _, e := range ents {
			if e.Type()&os.ModeSocket != 0 {
				socks = append(socks, filepath.Join(dir, e.Name()))
			}
		}
	}
	return socks
}

// errNotHere: the tty is in no pane of that multiplexer, so the next one is
// asked.
var errNotHere = errors.New("not in this multiplexer")

// promptTty splits the pane that owns tty, in tmux or Rex, and returns the
// new pane's pty for the pinentry to draw on, with a cleanup that removes it.
func promptTty(tty, title string) (string, func(), error) {
	pty, cleanup, err := promptTtyTmux(tty, title)
	if !errors.Is(err, errNotHere) {
		return pty, cleanup, err
	}
	pty, cleanup, err = promptTtyRex(tty, title)
	if errors.Is(err, errNotHere) {
		return "", nil, fmt.Errorf("%s is in no tmux or Rex pane", tty)
	}
	return pty, cleanup, err
}

// promptInfo waits for a prompt pane's sleeper to report its pty and TERM;
// "" when it has not within 2s.
func promptInfo(info string) (pty, term string) {
	for deadline := time.Now().Add(2 * time.Second); time.Now().Before(deadline); time.Sleep(100 * time.Millisecond) {
		if b, err := os.ReadFile(info); err == nil && len(b) > 0 {
			lines := strings.Split(strings.TrimSpace(string(b)), "\n")
			if len(lines) > 1 {
				return lines[0], lines[1]
			}
			return lines[0], ""
		}
	}
	return "", ""
}

// promptFits waits for the pane to settle at pinentry's minimum, 14x40:
// pinentry-curses refuses a pty smaller than its dialog.
func promptFits(pty string) error {
	for deadline := time.Now().Add(2 * time.Second); time.Now().Before(deadline); time.Sleep(50 * time.Millisecond) {
		if r, c := ttySize(pty); r >= 14 && c >= 40 {
			return nil
		}
	}
	r, c := ttySize(pty)
	return fmt.Errorf("prompt pane too small (%dx%d)", r, c)
}

// paneFor is the tmux pane owning tty and the socket of the server it is on;
// "" when tty is in no tmux of this user.
func paneFor(tm, tty string) (pane, sock string) {
	for _, s := range tmuxSockets() {
		out, err := exec.Command(tm, "-S", s, "list-panes", "-a", "-F", "#{pane_tty} #{pane_id}").Output()
		if err != nil {
			continue // a stale socket: no server behind it
		}
		for _, l := range strings.Split(strings.TrimSpace(string(out)), "\n") {
			if pt, pid, ok := strings.Cut(l, " "); ok && pt == tty {
				return pid, s
			}
		}
	}
	return "", ""
}

// promptTtyTmux splits the tmux pane that owns tty. A popup would do, but
// tmux clamps one to the window and the result can be smaller than
// pinentry-curses accepts; a pane is sized predictably. The new pane runs a sleeper that reports its pty and TERM; the
// returned cleanup kills the pane.
func promptTtyTmux(tty, title string) (string, func(), error) {
	tm := tmuxBin()
	if tm == "" {
		return "", nil, errNotHere
	}
	pane, sock := paneFor(tm, tty)
	// Every command below goes to the server that pane is on.
	tmux := func(args ...string) *exec.Cmd { return exec.Command(tm, append([]string{"-S", sock}, args...)...) }
	if pane == "" {
		return "", nil, errNotHere
	}
	dir, err := os.MkdirTemp("", "pass-sandbox-prompt")
	if err != nil {
		return "", nil, err
	}
	info := filepath.Join(dir, "info")
	// A full-window split (-f) takes its lines from the whole window, not from
	// the asking pane: a pane can only give a split its own height, and a short
	// asking pane clamps the dialog under pinentry's minimum. 60% of the
	// window, at least 20 rows, leaving the rest their lines.
	rows := 20
	if b, err := tmux("display-message", "-p", "-t", pane, "#{window_height}").Output(); err == nil {
		if wh, err := strconv.Atoi(strings.TrimSpace(string(b))); err == nil {
			if r := wh * 3 / 5; r > rows {
				rows = r
			}
			if rows > wh-4 {
				rows = wh - 4
			}
		}
	}
	// A full-window split reshapes the window; save the layout to put the
	// user's back after the dialog closes.
	layout, _ := tmux("display-message", "-p", "-t", pane, "#{window_layout}").Output()
	// /bin/sh by path: tmux gives a pane started by an unattached client (the
	// gate) the client's environment, and a supervisor's PATH may have no sh.
	// The layout refuses a split the other panes cannot give room to; retry at
	// pinentry's minimum before giving up on the pane.
	var split string
	var lastErr error
	for _, try := range []int{rows, 14} {
		if try < 14 {
			continue
		}
		cmd := tmux("split-window", "-v", "-f", "-l", strconv.Itoa(try), "-t", pane, "-P", "-F", "#{pane_id}", "--",
			"/bin/sh", "-c", `printf '%s\n%s\n' "$(tty)" "$TERM" > "$1"; exec sleep 1800`, "sh", info)
		out, err := cmd.Output()
		split = strings.TrimSpace(string(out))
		if err == nil && split != "" {
			break
		}
		split, lastErr = "", err
	}
	if split == "" {
		os.RemoveAll(dir)
		return "", nil, fmt.Errorf("split-window failed: %v", lastErr)
	}
	cleanup := func() {
		tmux("kill-pane", "-t", split).Run()
		if lay := strings.TrimSpace(string(layout)); lay != "" {
			tmux("select-layout", "-t", pane, lay).Run()
		}
		tmux("set", "-wu", "-t", pane, "@pi_attention").Run()
		os.RemoveAll(dir)
	}
	// The window label shows the prompt while it waits (@pi_attention, see
	// home/programs/tmux-theme.nix); cleanup clears it.
	tmux("set", "-w", "-t", pane, "@pi_attention", labelValue(title)).Run()
	pty, term := promptInfo(info)
	if pty == "" {
		// What the pane was doing, for the log: the command it ran, whether it
		// died, and its last words.
		state, _ := tmux("display-message", "-p", "-t", split,
			"#{pane_current_command} dead=#{pane_dead} status=#{pane_dead_status} on #{socket_path}").Output()
		cleanup()
		return "", nil, fmt.Errorf("prompt pane %s reported no pty in 2s (%s)", split, strings.TrimSpace(string(state)))
	}
	if err := promptFits(pty); err != nil {
		cleanup()
		return "", nil, err
	}
	promptTerm = term
	return pty, cleanup, nil
}

// labelValue makes s safe as a tmux label option passed as an argument: `#`
// doubled (the status line halves runs of `#`, so no `#[style]` can open) and
// no trailing `;` (tmux reads an argument ending in `;` as a separator).
func labelValue(s string) string {
	return strings.ReplaceAll(strings.TrimRight(s, ";"), "#", "##")
}

// ttySize reports a tty's rows and columns (0,0 when it cannot be read).
func ttySize(path string) (int, int) {
	f, err := os.OpenFile(path, os.O_RDWR|syscall.O_NOCTTY, 0)
	if err != nil {
		return 0, 0
	}
	defer f.Close()
	var ws struct{ row, col, x, y uint16 }
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), syscall.TIOCGWINSZ, uintptr(unsafe.Pointer(&ws))); errno != 0 {
		return 0, 0
	}
	return int(ws.row), int(ws.col)
}

// attention rings the terminal while a dialog waits: BEL bounces the dock and
// needs no tmux client. The ⚠ lives on the prompt pane (see promptTty).
func attention(ctx context.Context, tty string) {
	ring := func() {
		if f, err := os.OpenFile(tty, os.O_WRONLY|syscall.O_NOCTTY, 0); err == nil {
			fmt.Fprint(f, "\a\a")
			f.Close()
		}
	}
	ring()
	t := time.NewTicker(2 * time.Second)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			ring()
		}
	}
}

// noteTty writes one message to a terminal, best effort. It says why a key use
// was refused on the paths that have no dialog protocol to carry the reason
// (ssh answers the agent with a bare failure).
func noteTty(tty, msg string) {
	if tty == "" {
		return
	}
	if f, err := os.OpenFile(tty, os.O_WRONLY|syscall.O_NOCTTY, 0); err == nil {
		fmt.Fprintln(f, msg)
		f.Close()
	}
}

// assuanEscape percent-encodes what an Assuan command argument reserves.
func assuanEscape(s string) string {
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch c {
		case '%':
			b.WriteString("%25")
		case '\n':
			b.WriteString("%0A")
		case '\r':
			b.WriteString("%0D")
		default:
			b.WriteByte(c)
		}
	}
	return b.String()
}

// lineReader reads Assuan replies: status lines, then a terminating OK or ERR.
type lineReader struct {
	ch chan string
}

func newLineReader(r interface{ Read([]byte) (int, error) }) *lineReader {
	l := &lineReader{ch: make(chan string, 8)}
	go func() {
		buf := make([]byte, 0, 256)
		tmp := make([]byte, 128)
		for {
			n, err := r.Read(tmp)
			if n > 0 {
				buf = append(buf, tmp[:n]...)
				for {
					i := indexByte(buf, '\n')
					if i < 0 {
						break
					}
					l.ch <- string(buf[:i])
					buf = append(buf[i+1:], nil...)
				}
			}
			if err != nil {
				close(l.ch)
				return
			}
		}
	}()
	return l
}

func indexByte(b []byte, c byte) int {
	for i := range b {
		if b[i] == c {
			return i
		}
	}
	return -1
}

// next reads one reply: lines until OK/ERR, returning that last line.
func (l *lineReader) next(timeout time.Duration) (string, bool) {
	deadline := time.After(timeout)
	for {
		select {
		case s, ok := <-l.ch:
			if !ok {
				return "", false
			}
			if strings.HasPrefix(s, "OK") || strings.HasPrefix(s, "ERR") {
				return s, true
			}
		case <-deadline:
			return "", false
		}
	}
}

// promptTerm is the TERM of the pane a terminal pinentry was last given.
var promptTerm string

func sysinfoBase(s string) string {
	if i := strings.LastIndexByte(s, '/'); i >= 0 {
		return s[i+1:]
	}
	return s
}
