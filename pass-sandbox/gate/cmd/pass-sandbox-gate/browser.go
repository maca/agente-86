package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"sync"
	"time"

	"pass-sandbox-gate/internal/wire"
)

// browserTools excludes operations whose purpose is arbitrary code execution,
// credentialed requests outside page interaction, or host filesystem access.
var browserTools = map[string]bool{
	"list_tabs": true, "navigate": true, "close_tab": true, "reload": true,
	"history_go": true, "snapshot": true, "read_text": true, "get_state": true,
	"console_tail": true, "network_tail": true, "handle_dialog": true,
	"click": true, "mouse_click": true, "hover": true, "fill": true,
	"select_option": true, "key_type": true, "send_keys": true,
	"screenshot": true, "set_viewport": true, "wait_for": true,
	"reveal": true, "scroll": true, "find": true, "settle": true,
	"status": true,
}

type browserClient struct {
	cmd    *exec.Cmd
	stdin  io.WriteCloser
	output *json.Decoder
	done   chan struct{}

	callMu sync.Mutex
	nextID int64
	stop   sync.Once
}

func startBrowserClient(secretFile, logFile, dir string) (*browserClient, error) {
	if err := os.MkdirAll(filepath.Dir(secretFile), 0o700); err != nil {
		return nil, err
	}
	lf, err := os.OpenFile(logFile, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		return nil, err
	}
	cmd := exec.Command(sallyportBin,
		"--secret-file", secretFile,
		"--session-label", sysinfoBase(dir),
		"--port", sallyportPort,
	)
	cmd.Dir = dir
	cmd.Stderr = lf
	stdin, err := cmd.StdinPipe()
	if err != nil {
		lf.Close()
		return nil, err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		stdin.Close()
		lf.Close()
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		stdin.Close()
		lf.Close()
		return nil, fmt.Errorf("start Sallyport: %w", err)
	}
	b := &browserClient{
		cmd:    cmd,
		stdin:  stdin,
		output: json.NewDecoder(bufio.NewReader(stdout)),
		done:   make(chan struct{}),
	}
	go func() {
		_ = cmd.Wait()
		lf.Close()
		close(b.done)
	}()
	if err := b.initialize(); err != nil {
		b.close()
		return nil, err
	}
	if err := b.requireBroker(); err != nil {
		b.close()
		return nil, fmt.Errorf("%w (see %s)", err, logFile)
	}
	return b, nil
}

func (b *browserClient) alive() bool {
	select {
	case <-b.done:
		return false
	default:
		return true
	}
}

func (b *browserClient) close() {
	b.stop.Do(func() {
		b.stdin.Close()
		if b.cmd.Process != nil && b.alive() {
			_ = b.cmd.Process.Kill()
		}
	})
}

func (b *browserClient) initialize() error {
	params := json.RawMessage(`{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"pass-sandbox","version":"1.0"}}`)
	if _, err := b.call("initialize", params); err != nil {
		return fmt.Errorf("initialize Sallyport: %w", err)
	}
	b.callMu.Lock()
	defer b.callMu.Unlock()
	return json.NewEncoder(b.stdin).Encode(map[string]any{
		"jsonrpc": "2.0",
		"method":  "notifications/initialized",
	})
}

func (b *browserClient) requireBroker() error {
	result, err := b.call("tools/call", json.RawMessage(`{"name":"status","arguments":{}}`))
	if err != nil {
		return fmt.Errorf("check Sallyport broker mode: %w", err)
	}
	var content struct {
		Content []struct {
			Text string `json:"text"`
		} `json:"content"`
	}
	if err := json.Unmarshal(result, &content); err != nil || len(content.Content) == 0 {
		return errors.New("Sallyport returned no broker-mode status")
	}
	var status struct {
		Mode string `json:"mode"`
	}
	if err := json.Unmarshal([]byte(content.Content[0].Text), &status); err != nil {
		return fmt.Errorf("decode Sallyport broker mode: %w", err)
	}
	if status.Mode != "broker" {
		return fmt.Errorf("Sallyport is in %q mode; broker mode is required for per-scope tab isolation", status.Mode)
	}
	return nil
}

func (b *browserClient) call(method string, params json.RawMessage) (json.RawMessage, error) {
	b.callMu.Lock()
	defer b.callMu.Unlock()
	if !b.alive() {
		return nil, errors.New("Sallyport client is not running")
	}
	b.nextID++
	id := b.nextID
	if len(params) == 0 {
		params = json.RawMessage(`{}`)
	}
	if err := json.NewEncoder(b.stdin).Encode(map[string]any{
		"jsonrpc": "2.0",
		"id":      id,
		"method":  method,
		"params":  params,
	}); err != nil {
		return nil, err
	}
	for {
		var response struct {
			ID     int64           `json:"id"`
			Result json.RawMessage `json:"result"`
			Error  *struct {
				Message string `json:"message"`
			} `json:"error"`
		}
		if err := b.output.Decode(&response); err != nil {
			return nil, err
		}
		if response.ID != id {
			continue
		}
		if response.Error != nil {
			return nil, errors.New(response.Error.Message)
		}
		return response.Result, nil
	}
}

func (s *Scope) browserSecretFile(g *Gate) string {
	return filepath.Join(g.root, "gate", "browser", "secret")
}

func (s *Scope) browserLogFile(g *Gate) string {
	return filepath.Join(g.root, "gate", "browser-"+s.key+".log")
}

func (s *Scope) setBrowserLease(g *Gate, ttl int) {
	s.browserMu.Lock()
	defer s.browserMu.Unlock()
	if s.browserTimer != nil {
		s.browserTimer.Stop()
	}
	deadline := time.Now().Add(time.Duration(ttl) * time.Second)
	s.browserLeaseUntil = deadline
	s.browserTimer = time.AfterFunc(time.Duration(ttl)*time.Second, func() {
		s.expireBrowser(deadline)
	})
	g.audit(s, "browser", "unlock "+strconv.Itoa(ttl)+"s", nil, nil, "ok")
}

func (s *Scope) expireBrowser(deadline time.Time) {
	s.browserMu.Lock()
	defer s.browserMu.Unlock()
	if !s.browserLeaseUntil.Equal(deadline) {
		return
	}
	s.browserLeaseUntil = time.Time{}
	if s.browser != nil {
		s.browser.close()
		s.browser = nil
	}
}

func (s *Scope) lockBrowser(g *Gate) {
	s.browserMu.Lock()
	defer s.browserMu.Unlock()
	s.browserLeaseUntil = time.Time{}
	if s.browserTimer != nil {
		s.browserTimer.Stop()
		s.browserTimer = nil
	}
	if s.browser != nil {
		s.browser.close()
		s.browser = nil
	}
	g.audit(s, "browser", "lock", nil, nil, "ok")
}

func (s *Scope) closeBrowser() {
	s.browserMu.Lock()
	defer s.browserMu.Unlock()
	s.browserLeaseUntil = time.Time{}
	if s.browserTimer != nil {
		s.browserTimer.Stop()
	}
	if s.browser != nil {
		s.browser.close()
		s.browser = nil
	}
}

func (s *Scope) browserForLease(g *Gate) (*browserClient, error) {
	s.browserMu.Lock()
	defer s.browserMu.Unlock()
	if s.browserLeaseUntil.IsZero() || !time.Now().Before(s.browserLeaseUntil) {
		return nil, fmt.Errorf("visible browser is locked for %s — ask the user to run 'pass-sandbox browser unlock' there", s.dir)
	}
	if s.browser != nil && s.browser.alive() {
		return s.browser, nil
	}
	if sallyportBin == "/usr/bin/false" {
		return nil, errors.New("this pass-sandbox build has no visible-browser support")
	}
	b, err := startBrowserClient(s.browserSecretFile(g), s.browserLogFile(g), s.dir)
	if err != nil {
		return nil, err
	}
	s.browser = b
	return b, nil
}

func (s *Scope) browserStatus() map[string]string {
	s.browserMu.Lock()
	defer s.browserMu.Unlock()
	fields := map[string]string{"lease": "locked", "client": "stopped"}
	if !s.browserLeaseUntil.IsZero() && time.Now().Before(s.browserLeaseUntil) {
		fields["lease"] = "unlocked"
		fields["expires"] = s.browserLeaseUntil.UTC().Format(time.RFC3339)
		fields["remaining"] = strconv.Itoa(int(time.Until(s.browserLeaseUntil).Seconds())) + "s"
	}
	if s.browser != nil && s.browser.alive() {
		fields["client"] = "running"
	}
	return fields
}

func (g *Gate) browserUnlock(key, seconds string) error {
	ttl, err := strconv.Atoi(seconds)
	if err != nil || ttl <= 0 {
		return fmt.Errorf("browser unlock: seconds must be positive, got %q", seconds)
	}
	g.mu.Lock()
	s, ok := g.scopes[key]
	g.mu.Unlock()
	if !ok {
		return fmt.Errorf("browser unlock: no scope %s — prepare this directory first", key)
	}
	s.setBrowserLease(g, ttl)
	return nil
}

func (g *Gate) opBrowser(s *Scope, c net.Conn, sess *Session, req wire.Request, body []byte) {
	if sess == nil {
		fail(c, noSession("use", "the visible browser"))
		return
	}
	if len(req.Args) != 1 || (req.Args[0] != "tools/call" && req.Args[0] != "tools/list") {
		fail(c, "browser: unsupported operation")
		return
	}
	leaf := peerProc(c)
	object := req.Args[0]
	if req.Args[0] == "tools/call" {
		var call struct {
			Name string `json:"name"`
		}
		if err := json.Unmarshal(body, &call); err != nil || !browserTools[call.Name] {
			fail(c, "browser: tool is not allowed")
			g.audit(s, "browser", object, sess, &leaf, "refused")
			return
		}
		object = call.Name
	}
	b, err := s.browserForLease(g)
	if err != nil {
		fail(c, err.Error())
		return
	}
	result, err := b.call(req.Args[0], body)
	if err == nil && req.Args[0] == "tools/list" {
		result, err = filterBrowserTools(result)
	}
	if err != nil {
		g.audit(s, "browser", object, sess, &leaf, "failed")
		fail(c, err.Error())
		return
	}
	g.audit(s, "browser", object, sess, &leaf, "ok")
	okBody(c, wire.Response{}, result, nil)
}

func filterBrowserTools(raw json.RawMessage) (json.RawMessage, error) {
	var result struct {
		Tools []struct {
			Name string `json:"name"`
		} `json:"tools"`
	}
	if err := json.Unmarshal(raw, &result); err != nil {
		return nil, err
	}
	var decoded map[string]any
	if err := json.Unmarshal(raw, &decoded); err != nil {
		return nil, err
	}
	all, _ := decoded["tools"].([]any)
	allowed := make([]any, 0, len(all))
	for _, item := range all {
		tool, _ := item.(map[string]any)
		name, _ := tool["name"].(string)
		if browserTools[name] {
			allowed = append(allowed, item)
		}
	}
	decoded["tools"] = allowed
	return json.Marshal(decoded)
}
