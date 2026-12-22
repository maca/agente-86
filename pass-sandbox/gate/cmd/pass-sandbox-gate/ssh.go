package main

// ssh: the sandbox's SSH_AUTH_SOCK points here instead of at ssh-agent, so
// this is the only place an ssh signature can be made. The per-scope
// ssh-agent — the one `pass-sandbox ssh unlock` loads a key into — is reached
// from the host side alone.
//
// Listing keys is free (the public halves). Signing needs an approved command,
// and ssh would never ask about anything, so the gate asks before forwarding.
// Adding, removing or locking identities is refused outright: loading a key is
// the user's `pass-sandbox ssh unlock`, not an agent's.

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"

	"pass-sandbox-gate/internal/sysinfo"
)

const (
	sshFailure              = 5
	sshSuccess              = 6
	sshExtensionFailure     = 7
	sshReqIdentities        = 11
	sshIdentitiesAnswer     = 12
	sshSignRequest          = 13
	sshSignResponse         = 14
	sshAddIdentity          = 17
	sshRemoveIdentity       = 18
	sshRemoveAllIdentities  = 19
	sshAddSmartcardKey      = 20
	sshRemoveSmartcardKey   = 21
	sshLock                 = 22
	sshUnlock               = 23
	sshAddIdConstrained     = 25
	sshAddSmartcardConstr   = 26
	sshExtension            = 27
	sshMaxMsg               = 1 << 20
)

type sshConn struct {
	hostKey  []byte
	hostNote string // what the gate could confirm against known_hosts
}

func (g *Gate) handleSSH(s *Scope, c net.Conn) {
	st := &sshConn{}
	for {
		msg, err := sshRead(c)
		if err != nil {
			return
		}
		if len(msg) == 0 {
			continue
		}
		typ := msg[0]
		payload := msg[1:]
		switch typ {
		case sshReqIdentities:
			g.sshForward(s, c, msg, st, false)

		case sshSignRequest:
			g.sshSign(s, c, payload, st)

		case sshExtension:
			g.sshExtension(s, c, msg, payload, st)

		case sshAddIdentity, sshRemoveIdentity, sshRemoveAllIdentities,
			sshAddSmartcardKey, sshRemoveSmartcardKey, sshLock, sshUnlock,
			sshAddIdConstrained, sshAddSmartcardConstr:
			// Loading a key is the user's `pass-sandbox ssh unlock`. An agent
			// must not be able to add one of its own, drop the one that is
			// loaded, or lock the user out of it.
			g.audit(s, "ssh", "identity change refused", nil, nil, "refused")
			sshReply(c, []byte{sshFailure})

		default:
			sshReply(c, []byte{sshFailure})
		}
	}
}

// sshExtension handles agent extensions. session-bind@openssh.com carries the
// key of the host the ssh client is talking to (PROTOCOL.agent: string
// hostkey, string session identifier, string signature, bool is_forwarding).
// There is no host name in it: the key is the only name for the destination,
// so the gate matches it against the host-side known_hosts.
func (g *Gate) sshExtension(s *Scope, c net.Conn, msg, payload []byte, st *sshConn) {
	g.sshExtensionParse(s, payload, st)
	// Forward so the real agent can bind the session too.
	g.sshForward(s, c, msg, st, false)
}

// sshExtensionParse records what an extension says about the connection.
func (g *Gate) sshExtensionParse(_ *Scope, payload []byte, st *sshConn) {
	name, rest, ok1 := sshString(payload)
	if ok1 && string(name) == "session-bind@openssh.com" {
		if key, _, ok2 := sshString(rest); ok2 {
			st.hostKey = key
			st.hostNote = g.nameHost(key)
		}
	}
}

// nameHost names a host key from the host-side known_hosts: the names the file
// gives it, or - when it is not there - its type and SHA256 fingerprint, as ssh
// itself prints them, so the dialog shows something a person can check.
func (g *Gate) nameHost(key []byte) string {
	blob := base64.StdEncoding.EncodeToString(key)
	sum := sha256.Sum256(key)
	print := "SHA256:" + base64.RawStdEncoding.EncodeToString(sum[:])
	if kt, _, ok := sshString(key); ok {
		print = sysinfo.Flatten(string(kt), 40) + " " + print
	}
	path := filepath.Join(g.root, "ssh", "known_hosts")
	data, err := os.ReadFile(path)
	if err != nil {
		return "a host with key " + print + " (unverified: no known_hosts)"
	}
	var names []string
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		fields := strings.Fields(line)
		if strings.HasPrefix(line, "@") && len(fields) > 1 {
			fields = fields[1:] // @cert-authority / @revoked marker
		}
		if len(fields) < 3 {
			continue
		}
		// A hashed entry (|1|…) cannot be matched without its salt round trip;
		// plain entries are the normal case here.
		if fields[2] == blob {
			names = append(names, fields[0])
		}
	}
	if len(names) == 0 {
		return "a host with key " + print + " (host key NOT in known_hosts)"
	}
	return sysinfo.Flatten(strings.Join(names, ","), 80) + " (host key matches known_hosts)"
}

// sshSign is one ssh signature: the key use the whole gate exists to show.
func (g *Gate) sshSign(s *Scope, c net.Conn, payload []byte, st *sshConn) {
	leaf := peerProc(c)
	sess := g.resolveScopeSession(s, leaf.PID)
	if sess == nil {
		g.audit(s, "ssh", "sign "+st.dest(), &Session{Scope: s}, &leaf, "refused (no session)")
		sshReply(c, []byte{sshFailure})
		return
	}
	blob, _, _ := sshString(payload)
	id := g.sshKeyName(s, blob)
	use := fmt.Sprintf("ssh signature with %s to %s", id, st.dest())
	if _, ok := g.approve(sess, "ssh", leaf, use, true); !ok {
		if strings.TrimSpace(sess.Justify) == "" {
			noteTty(sysinfo.Tty(leaf.PID), g.refused(sess))
		}
		sshReply(c, []byte{sshFailure})
		return
	}
	g.sshForward(s, c, sshWrap(sshSignRequest, payload), st, true)
	g.audit(s, "ssh", use, sess, &leaf, "ok")
}

func (st *sshConn) dest() string {
	if st.hostNote != "" {
		return st.hostNote
	}
	return "an unknown host (the client sent no session-bind)"
}

// sshKeyName identifies which loaded key a signature is for.
func (g *Gate) sshKeyName(s *Scope, blob []byte) string {
	out, _, _, err := g.run(s, "ssh-add", "ssh-add", []string{"-L"}, nil, "", "", "", "")
	if err != nil {
		return "the sandbox ssh key"
	}
	want := base64.StdEncoding.EncodeToString(blob)
	for _, l := range strings.Split(string(out), "\n") {
		f := strings.Fields(l)
		if len(f) >= 3 && f[2] == want {
			return sysinfo.Base(f[len(f)-1])
		}
	}
	return "the sandbox ssh key"
}

// resolveScopeSession finds the approved command for a pid in this scope.
func (g *Gate) resolveScopeSession(s *Scope, pid int) *Session {
	chain := sysinfo.Chain(pid, chainDepth)
	g.mu.Lock()
	defer g.mu.Unlock()
	for _, p := range chain {
		for _, sess := range g.sessions {
			if sess.Scope == s && sess.Root.Same(p) {
				return sess
			}
		}
	}
	return nil
}

// sshForward relays one request to the scope's real ssh-agent and back.
func (g *Gate) sshForward(s *Scope, c net.Conn, msg []byte, st *sshConn, signed bool) {
	conn, err := net.Dial("unix", s.sshAgent)
	if err != nil {
		sshReply(c, []byte{sshFailure})
		return
	}
	defer conn.Close()
	if _, err := conn.Write(sshFrame(msg)); err != nil {
		sshReply(c, []byte{sshFailure})
		return
	}
	resp, err := sshRead(conn)
	if err != nil {
		sshReply(c, []byte{sshFailure})
		return
	}
	_ = st
	_ = signed
	sshReply(c, resp)
}

func sshFrame(msg []byte) []byte {
	out := make([]byte, 4+len(msg))
	binary.BigEndian.PutUint32(out, uint32(len(msg)))
	copy(out[4:], msg)
	return out
}

func sshWrap(typ byte, payload []byte) []byte {
	return append([]byte{typ}, payload...)
}

func sshReply(c net.Conn, msg []byte) {
	c.Write(sshFrame(msg))
}

func sshRead(c io.Reader) ([]byte, error) {
	var hdr [4]byte
	if _, err := io.ReadFull(c, hdr[:]); err != nil {
		return nil, err
	}
	n := binary.BigEndian.Uint32(hdr[:])
	if n == 0 || n > sshMaxMsg {
		return nil, fmt.Errorf("bad ssh-agent message length %d", n)
	}
	b := make([]byte, n)
	if _, err := io.ReadFull(c, b); err != nil {
		return nil, err
	}
	return b, nil
}

// sshString pulls one length-prefixed string off the front of a payload.
func sshString(b []byte) ([]byte, []byte, bool) {
	if len(b) < 4 {
		return nil, b, false
	}
	n := binary.BigEndian.Uint32(b)
	if uint32(len(b)) < 4+n {
		return nil, b, false
	}
	return b[4 : 4+n], b[4+n:], true
}
