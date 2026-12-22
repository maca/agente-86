package main

// Store, decrypt and gpg operations. Everything that reads a secret comes
// through here and is checked against the scope's store — which lives outside
// every sandbox's reach, so what is in it is exactly what was granted (staged
// from the vault) or what this directory's own agent wrote through `insert`.
// A ciphertext an agent kept from before a `lock` is just bytes: there is no
// decrypt path that takes one.

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha1"
	"crypto/sha256"
	"encoding/base32"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"pass-sandbox-gate/internal/sysinfo"
	"pass-sandbox-gate/internal/wire"
)

// ── store layout ────────────────────────────────────────────────────────────

func (s *Scope) path(entry string) (string, error) {
	if err := entryName(entry); err != nil {
		return "", err
	}
	return filepath.Join(s.store, entry+".gpg"), nil
}

func (s *Scope) exists(entry string) bool {
	p, err := s.path(entry)
	if err != nil {
		return false
	}
	// Lstat, never Stat: a symlink is not an entry, wherever it points.
	st, err := os.Lstat(p)
	return err == nil && st.Mode().IsRegular()
}

// openEntry opens an entry's ciphertext without following anything. Staged
// ciphertext is byte-identical to the vault's (one key), so a link planted in
// the store would make an ungranted vault entry readable under a granted
// name. Nothing is followed: the resolved path must be exactly this entry's
// own file, and O_NOFOLLOW seals the last hop.
func (s *Scope) openEntry(entry string) (*os.File, error) {
	if err := entryName(entry); err != nil {
		return nil, err
	}
	p := filepath.Join(s.store, entry+".gpg")
	root, err := filepath.EvalSymlinks(s.store)
	if err != nil {
		return nil, err
	}
	real, err := filepath.EvalSymlinks(p)
	if err != nil {
		return nil, os.ErrNotExist
	}
	if real != filepath.Join(root, entry+".gpg") {
		return nil, fmt.Errorf("refused: %s is not its own entry file", entry)
	}
	f, err := os.OpenFile(p, os.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return nil, err
	}
	if st, err := f.Stat(); err != nil || !st.Mode().IsRegular() {
		f.Close()
		return nil, fmt.Errorf("refused: %s is not a regular entry file", entry)
	}
	return f, nil
}

// safeWriteDir is openEntry for writes: it creates the entry's directory and
// refuses it if anything on the way is a link, so a write cannot land outside
// the store.
func (s *Scope) safeWriteDir(entry string) (string, error) {
	if err := entryName(entry); err != nil {
		return "", err
	}
	rel := filepath.Dir(entry + ".gpg")
	dir := filepath.Join(s.store, rel)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", err
	}
	root, err := filepath.EvalSymlinks(s.store)
	if err != nil {
		return "", err
	}
	real, err := filepath.EvalSymlinks(dir)
	if err != nil {
		return "", err
	}
	if real != filepath.Join(root, rel) {
		return "", fmt.Errorf("refused: %s resolves outside the store", rel)
	}
	return dir, nil
}

// list walks the store and returns entry names matching a glob ("" = all).
// Listing names only: no key is touched and no file is opened.
func (s *Scope) list(glob string) ([]string, error) {
	return walkNames(s.store, glob)
}

// walkNames is the catalog walk: file names under root, nothing else — not
// contents, not sizes, not times.
func walkNames(root, glob string) ([]string, error) {
	var out []string
	err := filepath.Walk(root, func(p string, info os.FileInfo, err error) error {
		if err != nil {
			if os.IsNotExist(err) {
				return nil
			}
			return err
		}
		if info.IsDir() {
			return nil
		}
		if !strings.HasSuffix(p, ".gpg") {
			return nil
		}
		rel, err := filepath.Rel(root, p)
		if err != nil {
			return nil
		}
		name := strings.TrimSuffix(rel, ".gpg")
		if glob != "" {
			if ok, _ := filepath.Match(glob, name); !ok {
				return nil
			}
		}
		out = append(out, name)
		return nil
	})
	if err != nil && !os.IsNotExist(err) {
		return nil, err
	}
	return out, nil
}

// inVault reports whether a name exists in the vault catalog. Names only.
func (g *Gate) inVault(entry string) bool {
	if g.vault == "" {
		return false
	}
	if err := entryName(entry); err != nil {
		return false
	}
	st, err := os.Lstat(filepath.Join(g.vault, entry+".gpg"))
	return err == nil && st.Mode().IsRegular()
}

// notGranted names the remedy for an entry this directory cannot read: what
// is sealed in the vault needs an unlock here, what is nowhere needs an import
// first. Neither is readable from the sandbox, ever.
func (g *Gate) notGranted(s *Scope, entry string) error {
	if g.inVault(entry) {
		return fmt.Errorf("%s: in the vault, not granted to this directory — ask the user to run 'pass-sandbox unlock %s' in %s; it is never readable from this sandbox",
			entry, entry, s.dir)
	}
	return fmt.Errorf("%s: not in the vault — ask the user to run 'pass-sandbox copy %s' on the host first",
		entry, entry)
}

// readEntry is the read path: the ciphertext in hand, nothing followed. A
// name this directory cannot read gets the remedy, and no dialog is raised.
func (g *Gate) readEntry(s *Scope, entry string) ([]byte, error) {
	f, err := s.openEntry(entry)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, g.notGranted(s, entry)
		}
		return nil, err
	}
	defer f.Close()
	return io.ReadAll(f)
}

// grep matches entry NAMES, not contents. Contents are secrets: searching
// them would mean decrypting everything, which is not what `grep` is for.
func (s *Scope) grep(pat string) ([]string, error) {
	all, err := s.list("")
	if err != nil {
		return nil, err
	}
	var out []string
	for _, n := range all {
		if strings.Contains(strings.ToLower(n), strings.ToLower(pat)) {
			out = append(out, n)
		}
	}
	return out, nil
}

func (s *Scope) rm(entry string) error {
	p, err := s.path(entry)
	if err != nil {
		return err
	}
	if !s.exists(entry) {
		return fmt.Errorf("no such entry: %s", entry)
	}
	return os.Remove(p)
}

func (s *Scope) mv(a, b string) error {
	pa, err := s.path(a)
	if err != nil {
		return err
	}
	if !s.exists(a) {
		return fmt.Errorf("no such entry: %s", a)
	}
	if _, err := s.safeWriteDir(b); err != nil {
		return err
	}
	pb, _ := s.path(b)
	return os.Rename(pa, pb)
}

// ── reads: the key use ──────────────────────────────────────────────────────

// decrypt is the single read path: approve, decrypt with the scope's agent,
// return the plaintext. A live `gpg unlock` window — or the entry's own
// `unlock -t` window — skips both dialogs: the user pre-approved those reads,
// and the unlock left the cache warm.
func (g *Gate) decrypt(sess *Session, leaf sysinfo.Proc, entry, use string) ([]byte, error) {
	// The ciphertext is read before anything is asked: a name this directory
	// cannot read is refused without raising a dialog.
	ct, err := g.readEntry(sess.Scope, entry)
	if err != nil {
		return nil, err
	}
	leased := sess.Scope.gpgLeased() || sess.Scope.readLeased(entry)
	nonce := ""
	note := ""
	if !leased {
		var ok bool
		nonce, ok = g.approve(sess, "gpg", leaf, use, false)
		if !ok {
			return nil, fmt.Errorf("%s", g.refused(sess))
		}
		note = g.evidence(sess, leaf, use)
	}
	text := g.annot(sess, leaf, use)
	args := []string{"--batch", "--decrypt"}
	web := !leased && g.webListening(sess.Scope)
	if web {
		// A cold cache becomes an instruction for the browser instead of a
		// pinentry nobody on the remote side could answer.
		args = []string{"--batch", "--pinentry-mode", "error", "--decrypt"}
	}
	// Ciphertext on stdin: gpg never opens a store path of its own.
	out, errb, code, err := g.run(sess.Scope, "decrypt", gpgBin,
		args, ct, text, note, nonce, sysinfo.Tty(leaf.PID))
	if code != 0 && web && noPinentry(errb) {
		if g.webListening(sess.Scope) {
			g.audit(sess.Scope, "decrypt", entry, sess, &leaf, fmt.Sprintf("failed (%d)", code))
			g.webCold(sess, entry, text, note)
			return nil, fmt.Errorf("passphrase required for %s: unlock it over ssh and retry", entry)
		}
		// The last listener left after the web check above: fall back to the
		// ordinary pinentry instead of reporting a remote-unlock path.
		out, errb, code, err = g.run(sess.Scope, "decrypt", gpgBin,
			[]string{"--batch", "--decrypt"}, ct, text, note, nonce, sysinfo.Tty(leaf.PID))
	}
	prompted := g.shown(nonce)
	if code != 0 {
		g.audit(sess.Scope, "decrypt", entry, sess, &leaf, fmt.Sprintf("failed (%d)", code))
		return nil, fmt.Errorf("decrypt %s: %s", entry, strings.TrimSpace(string(errb)))
	}
	result := "ok"
	if leased {
		result = "ok (pre-approved)" // no dialog was shown
		g.setApproved(sess, "gpg")
	} else if !g.afterGpgEntry(sess, nonce, entry, text, note, prompted) {
		return nil, fmt.Errorf("refused")
	}
	g.audit(sess.Scope, "decrypt", entry, sess, &leaf, result)
	return out, err
}

func (g *Gate) opShow(s *Scope, c net.Conn, sess *Session, entry string, _ []byte) {
	if sess == nil {
		fail(c, noSession("read", entry))
		return
	}
	pt, err := g.decrypt(sess, peerProc(c), entry, "read entry "+entry)
	if err != nil {
		fail(c, err.Error())
		return
	}
	okBody(c, wire.Response{}, pt, nil)
}

func (g *Gate) opOtp(s *Scope, c net.Conn, sess *Session, entry string) {
	if sess == nil {
		fail(c, noSession("read", entry))
		return
	}
	leaf := peerProc(c)
	pt, err := g.decrypt(sess, leaf, entry, "read entry "+entry+" for a TOTP code")
	if err != nil {
		fail(c, err.Error())
		return
	}
	code, err := totp(pt)
	if err != nil {
		fail(c, err.Error())
		return
	}
	ok(c, wire.Response{Fields: map[string]string{"code": code}}, nil)
}

func noSession(verb, what string) string {
	return fmt.Sprintf(
		"refused: no approved command is running this %s of %s.\n"+
			"Run it as:  pass-sandbox-exec -- <command>\n"+
			"(or use a command that is already wrapped: pass, gh, jira, git, ssh, himalaya)",
		verb, what)
}

// peerProc snapshots the calling process for display. Best effort: a process
// can exit between the request and this lookup.
func peerProc(c net.Conn) sysinfo.Proc {
	pid, _, err := peerOf(c)
	if err != nil {
		return sysinfo.Proc{}
	}
	p, _ := sysinfo.Lookup(pid)
	return p
}

// ── writes: no key use, public-key only ─────────────────────────────────────

func (g *Gate) opInsert(s *Scope, c net.Conn, sess *Session, entry string, body []byte) {
	if sess == nil {
		fail(c, noSession("write", entry))
		return
	}
	if err := g.insert(s, sess, entry, body); err != nil {
		fail(c, err.Error())
		return
	}
	ok(c, wire.Response{}, nil)
}

// insert stores a secret. Writing a secret never needs the secret key (the
// store is public-key encrypted), so it never prompts and never needs the
// user — but it does need a session, so writes stay attributable.
func (g *Gate) insert(s *Scope, sess *Session, entry string, body []byte) error {
	if _, err := s.safeWriteDir(entry); err != nil {
		return err
	}
	// Encrypt to a scratch name, then rename into place: rename replaces a
	// final-hop link instead of writing through it.
	tmp := entry + ".psbx-new"
	_, errb, code, err := g.run(s, "insert", passBin,
		[]string{"insert", "-m", "-f", tmp}, body, "", "", "", "")
	if err != nil || code != 0 {
		msg := strings.TrimSpace(string(errb))
		if msg == "" {
			msg = fmt.Sprintf("insert failed (%d)", code)
		}
		return errors.New(msg)
	}
	tf, _ := s.path(tmp)
	file, _ := s.path(entry)
	if err := os.Rename(tf, file); err != nil {
		os.Remove(tf)
		return err
	}
	g.audit(s, "insert", entry, sess, nil, "ok")
	return nil
}

func (g *Gate) opGenerate(s *Scope, c net.Conn, sess *Session, entry, lengthArg string) {
	if sess == nil {
		fail(c, noSession("write", entry))
		return
	}
	n := 32
	if lengthArg != "" {
		v, err := strconv.Atoi(lengthArg)
		if err != nil || v < 8 || v > 256 {
			fail(c, "generate: length must be 8..256")
			return
		}
		n = v
	}
	if err := entryName(entry); err != nil {
		fail(c, err.Error())
		return
	}
	pw := randomPassword(n)
	leaf := peerProc(c)
	_ = leaf
	if err := g.insert(s, sess, entry, []byte(pw+"\n")); err != nil {
		fail(c, err.Error())
		return
	}
	g.audit(s, "generate", entry, sess, nil, fmt.Sprintf("ok (%d chars)", n))
	ok(c, wire.Response{Fields: map[string]string{"value": pw}}, nil)
}

// sink is kept out of the write path: helpers return errors and the caller
// answers the client.

func randomPassword(n int) string {
	// pass's own alphabet: printable ASCII minus space and quotes, so the
	// result survives copy/paste and shell quoting the same way.
	const alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!@#$%^&*()-_=+[]{}:;,.?/~"
	out := make([]byte, n)
	buf := make([]byte, n*2)
	rand.Read(buf)
	for i := 0; i < n; i++ {
		out[i] = alphabet[int(buf[i])%len(alphabet)]
	}
	return string(out)
}

// ── gpg argv proxy (git's gpg.program) ──────────────────────────────────────

// opGpg runs gpg on the scope's keyring on behalf of the sandbox. argv comes
// from the caller, so it is checked against what gpg may be asked to do here:
// sign, verify, and public-key listings. Anything that could read a secret
// directly (decrypt, secret export, keyring swapping, an output file, a
// supplied passphrase that would sidestep the dialog) is refused, which is
// what keeps `show` the only read path and the dialog unavoidable.
func (g *Gate) opGpg(s *Scope, c net.Conn, sess *Session, req wire.Request, body []byte) {
	args := req.Args
	if err := checkGpgArgs(args); err != nil {
		fail(c, err.Error())
		return
	}
	kind := gpgKind(args)
	if kind == "" {
		fail(c, "refused: pass-sandbox-gpg may only sign, verify, or list public keys (got "+
			sysinfo.Flatten(strings.Join(args, " "), 120)+")")
		return
	}
	leaf := peerProc(c)
	if kind == "sign" {
		if sess == nil {
			fail(c, noSession("sign", describePayload(body)))
			return
		}
		use := "sign " + describePayload(body)
		nonce, okd := g.approve(sess, "gpg", leaf, use, false)
		if !okd {
			fail(c, g.refused(sess))
			return
		}
		out, errb, code, err := g.run(s, "sign", gpgBin, args, body, g.annot(sess, leaf, use), g.evidence(sess, leaf, use), nonce, sysinfo.Tty(leaf.PID))
		prompted := g.shown(nonce)
		if err != nil {
			fail(c, "sign: "+err.Error())
			return
		}
		if code != 0 {
			// gpg ran and failed: pass its own streams and status through,
			// exactly as gpg would have, so git reads what it expects.
			g.audit(s, "sign", describePayload(body), sess, &leaf, fmt.Sprintf("failed (%d)", code))
			okBody(c, wire.Response{Code: code}, out, errb)
			return
		}
		if !g.afterGpg(sess, nonce, g.annot(sess, leaf, use), g.evidence(sess, leaf, use), prompted) {
			fail(c, "refused")
			return
		}
		g.audit(s, "sign", describePayload(body), sess, &leaf, "ok")
		okBody(c, wire.Response{Code: 0}, out, errb)
		return
	}
	// verify / list: public material only, no key use.
	out, errb, code, err := g.run(s, "gpg", gpgBin, args, body, "", "", "", "")
	if err != nil {
		fail(c, err.Error())
		return
	}
	okBody(c, wire.Response{Code: code}, out, errb)
}

// gpgDeny are option NAMES (before any =) gpg must never be handed here. They
// fall in four groups: reading a secret outside `show`, moving key material,
// pointing gpg at another keyring or another program, and supplying a
// passphrase so the dialog is never shown.
var gpgDeny = []string{
	"--decrypt", "--export-secret", "--delete-", "--edit-key", "--passwd",
	"--change-passphrase", "--gen-", "--generate-", "--full-gen", "--quick-",
	"--import", "--card-", "--homedir", "--keyring", "--secret-keyring",
	"--primary-keyring", "--no-default-keyring", "--options", "--no-options",
	"--option", "--photo-viewer", "--agent-program", "--dirmngr", "--exec-path",
	"--output", "--log-file", "--passphrase", "--pinentry-mode", "--pinentry-timeout",
	"--list-packets", "--show-session-key", "--override-session-key", "--session-key",
	"--unwrap", "--re-encrypt", "--keyserver", "--auto-key-locate", "--compliance",
}

// shortDeny are short flags (also matched inside -bsau style bundles).
var shortDeny = map[byte]bool{
	'd': true, // --decrypt
	'D': true, // --decrypt-files
	'o': true, // --output
}

func checkGpgArgs(args []string) error {
	for _, a := range args {
		if a == "--" {
			continue
		}
		if strings.HasPrefix(a, "--") {
			name := a
			if i := strings.IndexByte(name, '='); i >= 0 {
				name = name[:i]
			}
			for _, d := range gpgDeny {
				if strings.HasPrefix(name, d) {
					return fmt.Errorf("refused: gpg %s is not allowed through pass-sandbox-gpg", name)
				}
			}
			continue
		}
		if strings.HasPrefix(a, "-") {
			for i := 1; i < len(a); i++ {
				if shortDeny[a[i]] {
					return fmt.Errorf("refused: gpg -%c is not allowed through pass-sandbox-gpg", a[i])
				}
			}
		}
	}
	return nil
}

// gpgKind classifies the invocation. "" means nothing this gate should run.
func gpgKind(args []string) string {
	kind := ""
	set := func(k string) {
		if kind != "sign" {
			kind = k
		}
	}
	for _, a := range args {
		switch {
		case a == "--":
			return kind
		case strings.HasPrefix(a, "--detach-sign"), a == "--sign", a == "--clear-sign":
			kind = "sign"
		case a == "--verify", a == "--verify-files":
			set("verify")
		case a == "--list-keys", a == "--list-public-keys", a == "--list-secret-keys",
			a == "--fingerprint", a == "--export", a == "--check-sigs":
			set("list")
		case a == "--version", a == "--dump-options":
			set("list")
		case strings.HasPrefix(a, "--"):
			// options only; the kind comes from the operation flags
		case strings.HasPrefix(a, "-"):
			for i := 1; i < len(a); i++ {
				switch a[i] {
				case 'b', 's':
					kind = "sign"
				case 'v':
					set("verify")
				case 'k', 'K':
					set("list")
				case 'a', 'u', 'z', 'e', 'c', 'r', 't', 'q', 'n', 'y', 'i', 'w', 'S', 'N':
					// harmless / operand-taking: the operand follows as its own argv
				default:
					return ""
				}
			}
		default:
			// an operand (key id, filename): fine, it names what to act on
		}
	}
	return kind
}

// describePayload names the bytes being signed. For a git object the answer is
// the commit or tag itself, so the dialog shows what is actually signed rather
// than a description of it.
func describePayload(b []byte) string {
	sum := sha256.Sum256(b)
	short := hex.EncodeToString(sum[:4])
	head := string(b)
	if i := strings.IndexByte(head, '\n'); i > 0 && i < 4096 {
		first := head[:i]
		fields := strings.Fields(first)
		if len(fields) == 2 {
			switch fields[0] {
			case "tree":
				return fmt.Sprintf("commit %s %s", short, summary(head))
			case "object":
				return fmt.Sprintf("tag %s %s", short, summary(head))
			}
		}
	}
	return fmt.Sprintf("data %d bytes sha256:%s", len(b), short)
}

// summary pulls the identifying lines out of a git object.
func summary(head string) string {
	var tree, parent, author string
	lines := strings.SplitN(head, "\n\n", 2)
	for _, l := range strings.Split(lines[0], "\n") {
		switch {
		case strings.HasPrefix(l, "tree "):
			tree = trimHash(l[5:])
		case strings.HasPrefix(l, "parent "):
			parent = trimHash(l[7:])
		case strings.HasPrefix(l, "author "):
			author = strings.TrimSpace(l[7:])
		}
	}
	msg := ""
	if len(lines) > 1 {
		msg = strings.SplitN(lines[1], "\n", 2)[0]
	}
	var b strings.Builder
	if tree != "" {
		fmt.Fprintf(&b, "tree %s ", tree)
	}
	if parent != "" {
		fmt.Fprintf(&b, "parent %s ", parent)
	}
	if author != "" {
		fmt.Fprintf(&b, "by %s ", author)
	}
	if msg != "" {
		fmt.Fprintf(&b, "%q", msg)
	}
	return strings.TrimSpace(b.String())
}

func trimHash(s string) string {
	s = strings.TrimSpace(s)
	if len(s) > 10 {
		return s[:10]
	}
	return s
}

// ── public key ──────────────────────────────────────────────────────────────

func (g *Gate) pubkey() ([]byte, error) {
	out, errb, code, err := g.run(&Scope{gnupg: filepath.Join(g.root, "gnupg")},
		"pubkey", gpgBin, []string{"--batch", "--armor", "--export"}, nil, "", "", "", "")
	if err != nil || code != 0 {
		return nil, fmt.Errorf("pubkey: %s", strings.TrimSpace(string(errb)))
	}
	return out, nil
}

// ── TOTP ────────────────────────────────────────────────────────────────────

// totp computes the 6-digit code from an otpauth:// line inside an entry.
func totp(secret []byte) (string, error) {
	uri := ""
	for _, l := range strings.Split(string(secret), "\n") {
		l = strings.TrimSpace(l)
		if strings.HasPrefix(l, "otpauth://") {
			uri = l
			break
		}
	}
	if uri == "" {
		return "", fmt.Errorf("no otpauth:// line in this entry")
	}
	q := ""
	if i := strings.IndexByte(uri, '?'); i >= 0 {
		q = uri[i+1:]
	}
	key := ""
	for _, kv := range strings.Split(q, "&") {
		if strings.HasPrefix(kv, "secret=") {
			key = strings.TrimPrefix(kv, "secret=")
		}
	}
	key = strings.ToUpper(strings.ReplaceAll(key, " ", ""))
	key = strings.ReplaceAll(key, "%3D", "")
	if n := len(key) % 8; n != 0 {
		key += strings.Repeat("=", 8-n)
	}
	raw, err := base32.StdEncoding.WithPadding(base32.NoPadding).DecodeString(strings.TrimRight(key, "="))
	if err != nil {
		raw, err = base32.StdEncoding.DecodeString(key)
		if err != nil {
			return "", fmt.Errorf("bad otpauth secret: %w", err)
		}
	}
	counter := time.Now().Unix() / 30
	var cb [8]byte
	for i := 7; i >= 0; i-- {
		cb[i] = byte(counter)
		counter >>= 8
	}
	mac := hmac.New(sha1.New, raw)
	mac.Write(cb[:])
	sum := mac.Sum(nil)
	off := sum[len(sum)-1] & 0x0f
	code := (int(sum[off])&0x7f)<<24 | int(sum[off+1])<<16 | int(sum[off+2])<<8 | int(sum[off+3])
	return fmt.Sprintf("%06d", code%1000000), nil
}

var (
	_ = base64.StdEncoding
	_ = wire.Request{}
)
