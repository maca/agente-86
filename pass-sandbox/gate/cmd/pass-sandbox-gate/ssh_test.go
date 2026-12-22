package main

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func sshStr(b []byte) []byte {
	out := make([]byte, 4+len(b))
	binary.BigEndian.PutUint32(out, uint32(len(b)))
	copy(out[4:], b)
	return out
}

// A host key blob as ssh sends it: string key type, string key data.
var testHostKey = append(sshStr([]byte("ssh-ed25519")), sshStr([]byte("0123456789abcdef0123456789abcdef"))...)

// sessionBind is the payload of SSH_AGENTC_EXTENSION as OpenSSH builds it
// (PROTOCOL.agent): the extension name, then hostkey, session identifier,
// signature and is_forwarding. No host name anywhere.
func sessionBind(hostKey []byte) []byte {
	p := sshStr([]byte("session-bind@openssh.com"))
	p = append(p, sshStr(hostKey)...)
	p = append(p, sshStr([]byte("session-identifier-bytes"))...)
	p = append(p, sshStr([]byte("signature-bytes"))...)
	return append(p, 0)
}

func TestSessionBindNamesTheHostByItsKey(t *testing.T) {
	g, s := newGate(t)
	st := &sshConn{}
	g.sshExtensionParse(s, sessionBind(testHostKey), st)
	if string(st.hostKey) != string(testHostKey) {
		t.Fatalf("host key = %q, want the first string of session-bind", st.hostKey)
	}
	sum := sha256.Sum256(testHostKey)
	want := "ssh-ed25519 SHA256:" + base64.RawStdEncoding.EncodeToString(sum[:])
	if !strings.Contains(st.hostNote, want) || !strings.Contains(st.hostNote, "unverified") {
		t.Errorf("no known_hosts: note %q, want the fingerprint %q", st.hostNote, want)
	}
	for _, r := range st.hostNote {
		if r < 0x20 || r == 0xfffd {
			t.Fatalf("note carries raw key bytes: %q", st.hostNote)
		}
	}

	// The same key in the host-side known_hosts names the host.
	os.MkdirAll(filepath.Join(g.root, "ssh"), 0o700)
	line := "github.com,140.82.121.4 " + "ssh-ed25519 " + base64.StdEncoding.EncodeToString(testHostKey) + "\n"
	os.WriteFile(filepath.Join(g.root, "ssh", "known_hosts"), []byte("# c\n"+line), 0o600)
	g.sshExtensionParse(s, sessionBind(testHostKey), st)
	if st.hostNote != "github.com,140.82.121.4 (host key matches known_hosts)" {
		t.Errorf("known host: note %q", st.hostNote)
	}

	// Another key is not that host, and says so with its fingerprint.
	other := append(sshStr([]byte("ssh-ed25519")), sshStr([]byte("ffffffffffffffffffffffffffffffff"))...)
	g.sshExtensionParse(s, sessionBind(other), st)
	if !strings.Contains(st.hostNote, "NOT in known_hosts") || !strings.Contains(st.hostNote, "SHA256:") {
		t.Errorf("unknown host: note %q", st.hostNote)
	}
}
