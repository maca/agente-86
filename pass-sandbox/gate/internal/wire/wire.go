// Package wire is the framing between the sandboxed client and the host gate.
//
// Every exchange is: frame(header JSON) | frame(body) and, for a response,
// frame(header JSON) | frame(body) | frame(stderr). Frames are length-prefixed
// so nothing has to be escaped and a hostile peer cannot smuggle structure
// past the parser.
package wire

import (
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
)

// MaxFrame bounds any single blob (a secret, a signature, a listing).
const MaxFrame = 32 << 20

// Request is what a client asks for.
//
// Decl is the command pass-sandbox-exec was told to run, exactly as given.
// It is displayed and nothing else: the gate does not believe it for any
// decision — authorisation comes from the process tree, not from Decl.
type Request struct {
	Op      string            `json:"op"`
	Args    []string          `json:"args,omitempty"`
	Decl    []string          `json:"decl,omitempty"`
	Envs    map[string]string `json:"envs,omitempty"` // NAME -> entry (first line is used)
	Cwd     string            `json:"cwd,omitempty"`
	Justify string            `json:"justify,omitempty"` // why this command needs a key; a claim, shown to the user
	Script  string            `json:"script,omitempty"`  // the shell program to run and display, when given as one
}

// Response is what the gate answers.
type Response struct {
	OK      bool              `json:"ok"`
	Error   string            `json:"error,omitempty"`
	Code    int               `json:"code,omitempty"` // process exit code for proxied programs
	Fields  map[string]string `json:"fields,omitempty"`
	Entries []string          `json:"entries,omitempty"`
}

func writeFrame(w io.Writer, b []byte) error {
	if len(b) > MaxFrame {
		return fmt.Errorf("frame too large: %d", len(b))
	}
	var hdr [4]byte
	binary.BigEndian.PutUint32(hdr[:], uint32(len(b)))
	if _, err := w.Write(hdr[:]); err != nil {
		return err
	}
	_, err := w.Write(b)
	return err
}

func readFrame(r io.Reader) ([]byte, error) {
	var hdr [4]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return nil, err
	}
	n := binary.BigEndian.Uint32(hdr[:])
	if n > MaxFrame {
		return nil, fmt.Errorf("frame too large: %d", n)
	}
	if n == 0 {
		return []byte{}, nil
	}
	b := make([]byte, n)
	if _, err := io.ReadFull(r, b); err != nil {
		return nil, err
	}
	return b, nil
}

// WriteReq sends a request and its body.
func WriteReq(w io.Writer, req Request, body []byte) error {
	h, err := json.Marshal(req)
	if err != nil {
		return err
	}
	if err := writeFrame(w, h); err != nil {
		return err
	}
	return writeFrame(w, body)
}

// ReadReq reads a request and its body.
func ReadReq(r io.Reader) (Request, []byte, error) {
	var req Request
	h, err := readFrame(r)
	if err != nil {
		return req, nil, err
	}
	if err := json.Unmarshal(h, &req); err != nil {
		return req, nil, fmt.Errorf("bad request header: %w", err)
	}
	body, err := readFrame(r)
	return req, body, err
}

// WriteResp sends a response with stdout and stderr blobs.
func WriteResp(w io.Writer, resp Response, body, stderr []byte) error {
	h, err := json.Marshal(resp)
	if err != nil {
		return err
	}
	if err := writeFrame(w, h); err != nil {
		return err
	}
	if err := writeFrame(w, body); err != nil {
		return err
	}
	return writeFrame(w, stderr)
}

// ReadResp reads a response with stdout and stderr blobs.
func ReadResp(r io.Reader) (Response, []byte, []byte, error) {
	var resp Response
	h, err := readFrame(r)
	if err != nil {
		return resp, nil, nil, err
	}
	if err := json.Unmarshal(h, &resp); err != nil {
		return resp, nil, nil, fmt.Errorf("bad response header: %w", err)
	}
	body, err := readFrame(r)
	if err != nil {
		return resp, nil, nil, err
	}
	stderr, err := readFrame(r)
	return resp, body, stderr, err
}

// ErrClosed is the sentinel the gate returns when a peer disconnects early.
var ErrClosed = errors.New("peer closed the connection")
