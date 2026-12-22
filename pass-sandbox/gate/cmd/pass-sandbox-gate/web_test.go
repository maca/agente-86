package main

import (
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"testing"
	"time"

	"pass-sandbox-gate/internal/sysinfo"
	"pass-sandbox-gate/internal/wire"
)

func attachWeb(t *testing.T, g *Gate, s *Scope) net.Conn {
	t.Helper()
	server, client := net.Pipe()
	done := make(chan struct{})
	go func() {
		g.webListen(s.key, server)
		close(done)
	}()
	deadline := time.Now().Add(time.Second)
	for !g.webListening(s) {
		if time.Now().After(deadline) {
			t.Fatal("web listener did not attach")
		}
		time.Sleep(time.Millisecond)
	}
	t.Cleanup(func() {
		client.Close()
		select {
		case <-done:
		case <-time.After(time.Second):
			t.Error("web listener did not detach")
		}
	})
	return client
}

func readWebEvent(t *testing.T, c net.Conn) map[string]string {
	t.Helper()
	c.SetReadDeadline(time.Now().Add(2 * time.Second))
	resp, _, _, err := wire.ReadResp(c)
	if err != nil {
		t.Fatalf("read web event: %v", err)
	}
	return resp.Fields
}

func webSession(s *Scope) *Session {
	return &Session{ID: newID(), Scope: s, Display: "pass-sandbox show pi/token", Justify: "test the web approval"}
}

func webParams(t *testing.T, fields map[string]string) []annotParam {
	t.Helper()
	raw, ok := fields["params"]
	if !ok {
		t.Fatalf("web event has no structured params: %#v", fields)
	}
	if strings.ContainsRune(raw, '\x1b') {
		t.Fatalf("web params carry an ESC byte: %q", raw)
	}
	var params []annotParam
	if err := json.Unmarshal([]byte(raw), &params); err != nil {
		t.Fatalf("web params are not valid JSON: %v (%q)", err, raw)
	}
	return params
}

func noESC(t *testing.T, fields map[string]string) {
	t.Helper()
	for k, v := range fields {
		if strings.ContainsRune(v, '\x1b') {
			t.Fatalf("web field %q carries an ESC byte: %q", k, v)
		}
	}
}

func TestWebWarmAllowIsSingleUse(t *testing.T) {
	g, s := newGate(t)
	c := attachWeb(t, g, s)
	sess := webSession(s)
	result := make(chan bool, 1)
	go func() {
		result <- g.confirmEntry(sess, "pi/token",
			"command: bash\naction: read entry pi/token\nbecause: test the web approval",
			"\x1b[2mbecause: \x1b[0m\x1b[1mbecause: test the web approval\x1b[0m")
	}()

	prompt := readWebEvent(t, c)
	if prompt["event"] != "prompt" || prompt["kind"] != "approval" || prompt["entry"] != "pi/token" {
		t.Fatalf("unexpected prompt: %#v", prompt)
	}
	noESC(t, prompt)
	wantParams := []annotParam{
		{Label: "command", Value: "bash"},
		{Label: "action", Value: "read entry pi/token"},
		{Label: "because", Value: "test the web approval"},
	}
	if got := webParams(t, prompt); !reflect.DeepEqual(got, wantParams) {
		t.Fatalf("structured params = %#v, want %#v", got, wantParams)
	}
	if _, ok := prompt["text"]; ok {
		t.Fatalf("web prompt still carries raw text: %#v", prompt)
	}
	if _, ok := prompt["note"]; ok {
		t.Fatalf("web prompt still carries terminal evidence: %#v", prompt)
	}
	if err := g.webDecide(s.key, prompt["id"], "allow"); err != nil {
		t.Fatalf("allow: %v", err)
	}
	if got := <-result; !got {
		t.Fatal("approval did not reach the waiting command")
	}
	if resolved := readWebEvent(t, c); resolved["event"] != "resolved" || resolved["result"] != "allow" {
		t.Fatalf("unexpected resolution: %#v", resolved)
	}
	if err := g.webDecide(s.key, prompt["id"], "allow"); err == nil {
		t.Fatal("a consumed prompt could be approved again")
	}
}

func TestWebDenyWithholdsApproval(t *testing.T) {
	g, s := newGate(t)
	c := attachWeb(t, g, s)
	sess := webSession(s)
	result := make(chan bool, 1)
	go func() {
		result <- g.confirmEntry(sess, "pi/token", "action: read entry pi/token", "")
	}()
	prompt := readWebEvent(t, c)
	noESC(t, prompt)
	if err := g.webDecide(s.key, prompt["id"], "deny"); err != nil {
		t.Fatalf("deny: %v", err)
	}
	if <-result {
		t.Fatal("denied command was approved")
	}
}

func TestWebColdCannotBeApproved(t *testing.T) {
	g, s := newGate(t)
	c := attachWeb(t, g, s)
	sess := webSession(s)
	g.webCold(sess, "pi/token", "action: read entry pi/token\nbecause: cold cache",
		"\x1b[2mbecause: \x1b[0m\x1b[1mbecause: cold cache\x1b[0m")
	prompt := readWebEvent(t, c)
	if prompt["kind"] != "cold" || prompt["entry"] != "pi/token" {
		t.Fatalf("unexpected cold notice: %#v", prompt)
	}
	noESC(t, prompt)
	wantParams := []annotParam{
		{Label: "action", Value: "read entry pi/token"},
		{Label: "because", Value: "cold cache"},
	}
	if got := webParams(t, prompt); !reflect.DeepEqual(got, wantParams) {
		t.Fatalf("cold structured params = %#v, want %#v", got, wantParams)
	}
	if err := g.webDecide(s.key, prompt["id"], "allow"); err == nil {
		t.Fatal("cold-cache notice was approvable")
	}
	if err := g.webDecide(s.key, prompt["id"], "deny"); err != nil {
		t.Fatalf("dismiss cold notice: %v", err)
	}
}

func TestWebPromptCarriesRequesterAncestry(t *testing.T) {
	g, s := newGate(t)
	c := attachWeb(t, g, s)
	root, ok := sysinfo.Lookup(os.Getpid())
	if !ok {
		t.Skip("cannot read this process from the kernel")
	}
	sess := webSession(s)
	sess.Root = root
	g.webCold(sess, "pi/token", "action: read entry pi/token", "")
	prompt := readWebEvent(t, c)
	pids := strings.Split(prompt["pids"], ",")
	if len(pids) < 2 || pids[0] != strconv.Itoa(os.Getpid()) || pids[1] != strconv.Itoa(os.Getppid()) {
		t.Fatalf("pids = %q, want this process then its parent", prompt["pids"])
	}
	if err := g.webDecide(s.key, prompt["id"], "deny"); err != nil {
		t.Fatal(err)
	}
	if resolved := readWebEvent(t, c); resolved["pids"] != prompt["pids"] {
		t.Fatalf("resolution pids = %q, want %q", resolved["pids"], prompt["pids"])
	}

	gone := webSession(s)
	gone.Root = sysinfo.Proc{PID: root.PID, Start: root.Start + 1}
	g.webCold(gone, "pi/token", "action: read entry pi/token", "")
	if prompt := readWebEvent(t, c); prompt["pids"] != "" {
		t.Fatalf("a reused pid was reported as the requester: %q", prompt["pids"])
	}
}

func TestUnlockResolvesColdNotices(t *testing.T) {
	g, s := newGate(t)
	c := attachWeb(t, g, s)
	for _, name := range []string{"a", "b"} {
		if err := os.WriteFile(filepath.Join(s.store, name+".gpg"), []byte("ciphertext"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	oldExec := execProgram
	execProgram = func(_ *Scope, _, _ string, _ []string, _ []byte, _ string, _ string, _ string, _ string) ([]byte, []byte, int, error) {
		return []byte("plaintext"), nil, 0, nil
	}
	t.Cleanup(func() { execProgram = oldExec })

	sess := webSession(s)
	g.webCold(sess, "a", "action: read entry a", "")
	coldA := readWebEvent(t, c)
	g.webCold(sess, "b", "action: read entry b", "")
	coldB := readWebEvent(t, c)

	if err := g.entryUnlock(s.key, "a", "300", 0, nil); err != nil {
		t.Fatalf("entryUnlock: %v", err)
	}
	if got := readWebEvent(t, c); got["event"] != "resolved" || got["id"] != coldA["id"] || got["result"] != "unlocked" {
		t.Fatalf("unlocking a did not resolve its notice: %#v", got)
	}
	if err := g.webDecide(s.key, coldB["id"], "deny"); err != nil {
		t.Fatalf("an unlock of a resolved the notice for b: %v", err)
	}
	readWebEvent(t, c)

	g.webCold(sess, "b", "action: read entry b", "")
	coldB = readWebEvent(t, c)
	if err := g.gpgUnlock(s.key, "300", 0, nil); err != nil {
		t.Fatalf("gpgUnlock: %v", err)
	}
	if got := readWebEvent(t, c); got["id"] != coldB["id"] || got["result"] != "unlocked" {
		t.Fatalf("a scope unlock did not resolve the notice: %#v", got)
	}
}

func TestWebDisconnectFallsBackToHostDialog(t *testing.T) {
	g, s := newGate(t)
	c := attachWeb(t, g, s)
	sess := webSession(s)
	oldAsk := askUser
	askUser = func(_ *Gate, _ *Session, _, _ string) bool { return true }
	t.Cleanup(func() { askUser = oldAsk })

	result := make(chan bool, 1)
	go func() { result <- g.confirmEntry(sess, "pi/token", "action: read entry pi/token", "") }()
	readWebEvent(t, c)
	c.Close()
	select {
	case allowed := <-result:
		if !allowed {
			t.Fatal("host fallback did not approve")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("listener disconnect left the command waiting")
	}
}

func TestScopeCloseDeniesPendingWebPrompt(t *testing.T) {
	g, s := newGate(t)
	c := attachWeb(t, g, s)
	sess := webSession(s)
	result := make(chan bool, 1)
	go func() { result <- g.confirmEntry(sess, "pi/token", "action: read entry pi/token", "") }()
	readWebEvent(t, c)
	s.closeWeb()
	select {
	case allowed := <-result:
		if allowed {
			t.Fatal("scope teardown approved a pending prompt")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("scope teardown left the command waiting")
	}
}

func TestDecryptWebColdSkipsPinentryAndPublishesNotice(t *testing.T) {
	g, s := newGate(t)
	c := attachWeb(t, g, s)
	if err := os.MkdirAll(filepath.Join(s.store, "pi"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(s.store, "pi", "token.gpg"), []byte("ciphertext"), 0o600); err != nil {
		t.Fatal(err)
	}
	oldExec := execProgram
	var gotArgs []string
	execProgram = func(_ *Scope, _, _ string, args []string, _ []byte, _ string, _ string, _ string, _ string) ([]byte, []byte, int, error) {
		gotArgs = append([]string(nil), args...)
		return nil, []byte("gpg: public key decryption failed: No pinentry"), 2, nil
	}
	t.Cleanup(func() { execProgram = oldExec })

	sess := webSession(s)
	_, err := g.decrypt(sess, sysinfo.Proc{PID: os.Getpid()}, "pi/token", "read secret pi/token")
	if err == nil || !strings.Contains(err.Error(), "passphrase required") {
		t.Fatalf("cold decrypt did not explain the retry path: %v", err)
	}
	if strings.Join(gotArgs, " ") != "--batch --pinentry-mode error --decrypt" {
		t.Fatalf("decrypt could still prompt: %v", gotArgs)
	}
	prompt := readWebEvent(t, c)
	if prompt["kind"] != "cold" || prompt["entry"] != "pi/token" {
		t.Fatalf("cold decrypt did not publish its notice: %#v", prompt)
	}
	noESC(t, prompt)
	if got := webParams(t, prompt); len(got) == 0 || got[0].Label != "action" || got[0].Value != "read secret pi/token" {
		t.Fatalf("cold decrypt did not carry the structured action: %#v", got)
	}
}

func TestDecryptFallsBackToPinentryWhenTheLastListenerLeaves(t *testing.T) {
	g, s := newGate(t)
	c := attachWeb(t, g, s)
	if err := os.MkdirAll(filepath.Join(s.store, "pi"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(s.store, "pi", "token.gpg"), []byte("ciphertext"), 0o600); err != nil {
		t.Fatal(err)
	}
	oldExec := execProgram
	var calls [][]string
	execProgram = func(_ *Scope, _, _ string, args []string, _ []byte, _ string, _ string, _ string, _ string) ([]byte, []byte, int, error) {
		calls = append(calls, append([]string(nil), args...))
		if len(calls) == 1 {
			c.Close()
			deadline := time.Now().Add(time.Second)
			for g.webListening(s) && time.Now().Before(deadline) {
				time.Sleep(time.Millisecond)
			}
			return nil, []byte("gpg: public key decryption failed: No pinentry"), 2, nil
		}
		return []byte("plaintext"), nil, 0, nil
	}
	t.Cleanup(func() { execProgram = oldExec })
	oldAsk := askUser
	asked := false
	askUser = func(_ *Gate, _ *Session, _, _ string) bool {
		asked = true
		return true
	}
	t.Cleanup(func() { askUser = oldAsk })

	sess := webSession(s)
	out, err := g.decrypt(sess, sysinfo.Proc{PID: os.Getpid()}, "pi/token", "read secret pi/token")
	if err != nil || string(out) != "plaintext" {
		t.Fatalf("decrypt did not fall back to the dialog: out=%q err=%v", out, err)
	}
	if len(calls) != 2 {
		t.Fatalf("decrypt attempts = %d, want 2", len(calls))
	}
	if strings.Join(calls[0], " ") != "--batch --pinentry-mode error --decrypt" {
		t.Fatalf("first decrypt args = %v", calls[0])
	}
	if strings.Join(calls[1], " ") != "--batch --decrypt" {
		t.Fatalf("fallback decrypt args = %v", calls[1])
	}
	if !asked {
		t.Fatal("listener gone did not reach the host dialog")
	}
}

func TestDecryptWebWarmRequiresApproval(t *testing.T) {
	g, s := newGate(t)
	c := attachWeb(t, g, s)
	if err := os.MkdirAll(filepath.Join(s.store, "pi"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(s.store, "pi", "token.gpg"), []byte("ciphertext"), 0o600); err != nil {
		t.Fatal(err)
	}
	oldExec := execProgram
	execProgram = func(_ *Scope, _, _ string, _ []string, _ []byte, _ string, _ string, _ string, _ string) ([]byte, []byte, int, error) {
		return []byte("plaintext"), nil, 0, nil
	}
	t.Cleanup(func() { execProgram = oldExec })

	sess := webSession(s)
	type result struct {
		out []byte
		err error
	}
	done := make(chan result, 1)
	go func() {
		out, err := g.decrypt(sess, sysinfo.Proc{PID: os.Getpid()}, "pi/token", "read secret pi/token")
		done <- result{out, err}
	}()
	prompt := readWebEvent(t, c)
	noESC(t, prompt)
	if got := webParams(t, prompt); len(got) == 0 || got[0].Label != "action" || got[0].Value != "read secret pi/token" {
		t.Fatalf("warm decrypt did not carry the structured action: %#v", got)
	}
	if err := g.webDecide(s.key, prompt["id"], "allow"); err != nil {
		t.Fatalf("allow warm decrypt: %v", err)
	}
	got := <-done
	if got.err != nil || string(got.out) != "plaintext" {
		t.Fatalf("approved warm decrypt failed: out=%q err=%v", got.out, got.err)
	}
}
