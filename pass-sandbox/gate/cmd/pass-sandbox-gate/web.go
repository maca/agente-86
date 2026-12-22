package main

// Browser approvals are a second UI for the management socket, never a new
// capability for a sandbox. Only warm-cache decisions come here; decrypt uses
// --pinentry-mode=error while a listener is attached and reports a cold cache
// as a separate, non-approvable event.

import (
	"encoding/json"
	"fmt"
	"net"
	"strconv"
	"strings"
	"sync"
	"time"

	"pass-sandbox-gate/internal/sysinfo"
	"pass-sandbox-gate/internal/wire"
)

const webPromptTTL = 5 * time.Minute

func noPinentry(stderr []byte) bool {
	s := strings.ToLower(string(stderr))
	return strings.Contains(s, "no pinentry") || strings.Contains(s, "no passphrase given")
}

type scopeWeb struct {
	mu        sync.Mutex
	listeners map[*webListener]struct{}
	prompts   map[string]*webPrompt
	changed   chan struct{}
}

type webListener struct {
	conn      net.Conn
	events    chan map[string]string
	done      chan struct{}
	closeOnce sync.Once
}

type webPrompt struct {
	id       string
	kind     string
	entry    string
	params   []annotParam
	pids     string
	sess     *Session
	expires  time.Time
	decision chan bool
}

func (s *Scope) webState() *scopeWeb {
	s.webOnce.Do(func() {
		s.web = &scopeWeb{
			listeners: map[*webListener]struct{}{},
			prompts:   map[string]*webPrompt{},
			changed:   make(chan struct{}),
		}
	})
	return s.web
}

func (w *scopeWeb) notifyLocked() {
	close(w.changed)
	w.changed = make(chan struct{})
}

func (g *Gate) webListening(s *Scope) bool {
	w := s.webState()
	w.mu.Lock()
	defer w.mu.Unlock()
	return len(w.listeners) != 0
}

func (s *Scope) closeWeb() {
	w := s.webState()
	w.mu.Lock()
	for l := range w.listeners {
		l.close()
	}
	for _, p := range w.prompts {
		if p.decision != nil {
			p.decision <- false
		}
	}
	w.prompts = map[string]*webPrompt{}
	w.notifyLocked()
	w.mu.Unlock()
}

func (l *webListener) send(fields map[string]string) {
	select {
	case l.events <- fields:
	default:
		// A browser that cannot keep up is disconnected, never waited for.
		l.close()
	}
}

func (l *webListener) close() {
	l.closeOnce.Do(func() {
		close(l.done)
		l.conn.Close()
	})
}

func (l *webListener) writeLoop() {
	defer l.close()
	for {
		select {
		case fields := <-l.events:
			l.conn.SetWriteDeadline(time.Now().Add(2 * time.Second))
			if err := wire.WriteResp(l.conn, wire.Response{OK: true, Fields: fields}, nil, nil); err != nil {
				return
			}
		case <-l.done:
			return
		}
	}
}

func encodeParams(params []annotParam) string {
	if params == nil {
		params = []annotParam{}
	}
	b, err := json.Marshal(params)
	if err != nil {
		return "[]"
	}
	return string(b)
}

// requesterPids is the approved command's process and its ancestors, nearest
// first, as the kernel reports them, so a listener can tell which of its own
// processes the request came from. Empty once the command has gone.
func requesterPids(sess *Session) string {
	chain := sysinfo.Chain(sess.Root.PID, chainDepth)
	if len(chain) == 0 || !sess.Root.Same(chain[0]) {
		return ""
	}
	pids := make([]string, len(chain))
	for i, p := range chain {
		pids[i] = strconv.Itoa(p.PID)
	}
	return strings.Join(pids, ",")
}

func webEvent(p *webPrompt, event, result string) map[string]string {
	return map[string]string{
		"event":   event,
		"id":      p.id,
		"kind":    p.kind,
		"scope":   p.sess.Scope.key,
		"dir":     p.sess.Scope.dir,
		"entry":   p.entry,
		"params":  encodeParams(p.params),
		"pids":    p.pids,
		"expires": strconv.FormatInt(p.expires.Unix(), 10),
		"result":  result,
	}
}

func (g *Gate) webBroadcast(s *Scope, fields map[string]string) {
	w := s.webState()
	w.mu.Lock()
	listeners := make([]*webListener, 0, len(w.listeners))
	for l := range w.listeners {
		listeners = append(listeners, l)
	}
	w.mu.Unlock()
	for _, l := range listeners {
		l.send(fields)
	}
}

func (g *Gate) webListen(key string, c net.Conn) {
	g.mu.Lock()
	s := g.scopes[key]
	g.mu.Unlock()
	if s == nil {
		fail(c, "weblisten: unknown scope")
		return
	}

	w := s.webState()
	l := &webListener{conn: c, events: make(chan map[string]string, 64), done: make(chan struct{})}
	go l.writeLoop()
	w.mu.Lock()
	w.listeners[l] = struct{}{}
	w.notifyLocked()
	prompts := make([]*webPrompt, 0, len(w.prompts))
	for _, p := range w.prompts {
		prompts = append(prompts, p)
	}
	w.mu.Unlock()

	defer func() {
		w.mu.Lock()
		delete(w.listeners, l)
		w.notifyLocked()
		w.mu.Unlock()
		l.close()
	}()
	for _, p := range prompts {
		l.send(webEvent(p, "prompt", ""))
	}
	var b [1]byte
	for {
		if _, err := c.Read(b[:]); err != nil {
			return
		}
	}
}

func (g *Gate) webDecide(key, id, decision string) error {
	if decision != "allow" && decision != "deny" {
		return fmt.Errorf("webdecide: decision must be allow or deny")
	}
	g.mu.Lock()
	s := g.scopes[key]
	g.mu.Unlock()
	if s == nil {
		return fmt.Errorf("webdecide: unknown scope")
	}
	w := s.webState()
	w.mu.Lock()
	p := w.prompts[id]
	if p == nil {
		w.mu.Unlock()
		return fmt.Errorf("webdecide: prompt is gone or already decided")
	}
	if p.kind == "cold" && decision == "allow" {
		w.mu.Unlock()
		return fmt.Errorf("webdecide: a cold-cache notice cannot be approved")
	}
	delete(w.prompts, id)
	w.mu.Unlock()

	if p.kind != "cold" {
		p.decision <- decision == "allow"
		g.audit(s, "web", p.entry, p.sess, nil, decision)
	}
	g.webBroadcast(s, webEvent(p, "resolved", decision))
	return nil
}

func (g *Gate) webRemove(s *Scope, p *webPrompt, result string) {
	w := s.webState()
	w.mu.Lock()
	if w.prompts[p.id] != p {
		w.mu.Unlock()
		return
	}
	delete(w.prompts, p.id)
	w.mu.Unlock()
	g.webBroadcast(s, webEvent(p, "resolved", result))
}

// webUnlocked resolves the cold-cache notices an unlock has answered; entry ""
// is the whole scope's cache.
func (g *Gate) webUnlocked(s *Scope, entry string) {
	w := s.webState()
	w.mu.Lock()
	var answered []*webPrompt
	for id, p := range w.prompts {
		if p.kind == "cold" && (entry == "" || p.entry == entry) {
			delete(w.prompts, id)
			answered = append(answered, p)
		}
	}
	w.mu.Unlock()
	for _, p := range answered {
		g.webBroadcast(s, webEvent(p, "resolved", "unlocked"))
	}
}

func (g *Gate) confirmWeb(sess *Session, entry, text, note string) (allowed, asked bool) {
	if !g.webListening(sess.Scope) {
		return false, false
	}
	// note is the terminal pane's coloured evidence; the browser gets only the
	// plain labelled annotation as structured params.
	_ = note
	p := &webPrompt{
		id:       newID(),
		kind:     "approval",
		entry:    entry,
		params:   annotParams(text),
		pids:     requesterPids(sess),
		sess:     sess,
		expires:  time.Now().Add(webPromptTTL),
		decision: make(chan bool, 1),
	}
	w := sess.Scope.webState()
	w.mu.Lock()
	w.prompts[p.id] = p
	w.mu.Unlock()
	g.webBroadcast(sess.Scope, webEvent(p, "prompt", ""))

	timer := time.NewTimer(webPromptTTL)
	defer timer.Stop()
	for {
		w.mu.Lock()
		changed := w.changed
		w.mu.Unlock()
		select {
		case allowed := <-p.decision:
			return allowed, true
		case <-timer.C:
			g.webRemove(sess.Scope, p, "expired")
			return false, true
		case <-changed:
			if !g.webListening(sess.Scope) {
				g.webRemove(sess.Scope, p, "disconnected")
				return false, false
			}
		}
	}
}

func (g *Gate) webCold(sess *Session, entry, text, note string) {
	if !g.webListening(sess.Scope) {
		return
	}
	_ = note
	p := &webPrompt{
		id:      newID(),
		kind:    "cold",
		entry:   entry,
		params:  annotParams(text),
		pids:    requesterPids(sess),
		sess:    sess,
		expires: time.Now().Add(webPromptTTL),
	}
	w := sess.Scope.webState()
	w.mu.Lock()
	w.prompts[p.id] = p
	w.mu.Unlock()
	g.webBroadcast(sess.Scope, webEvent(p, "prompt", ""))
	time.AfterFunc(webPromptTTL, func() { g.webRemove(sess.Scope, p, "expired") })
}
