package main

import (
	"encoding/json"
	"os"
	"testing"
)

func TestBrowserRequestNavigationAndOwnedTab(t *testing.T) {
	method, raw, err := browserRequest("navigate", []string{"https://example.com"}, -1)
	if err != nil || method != "tools/call" {
		t.Fatalf("navigate: method %q, err %v", method, err)
	}
	var call struct {
		Name      string         `json:"name"`
		Arguments map[string]any `json:"arguments"`
	}
	if err := json.Unmarshal(raw, &call); err != nil {
		t.Fatal(err)
	}
	if call.Name != "navigate" || call.Arguments["url"] != "https://example.com" {
		t.Fatalf("unexpected call: %#v", call)
	}
	if _, present := call.Arguments["tabId"]; present {
		t.Fatal("navigation without --tab must create an owned tab")
	}

	_, raw, err = browserRequest("click", []string{"@e3"}, 42)
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(raw, &call); err != nil {
		t.Fatal(err)
	}
	if call.Arguments["selector"] != "@e3" || call.Arguments["tabId"] != float64(42) {
		t.Fatalf("unexpected click arguments: %#v", call.Arguments)
	}
}

func TestBrowserRequestStatusIgnoresTab(t *testing.T) {
	_, raw, err := browserRequest("call", []string{"status", `{}`}, 42)
	if err != nil {
		t.Fatal(err)
	}
	var call struct {
		Arguments map[string]any `json:"arguments"`
	}
	if err := json.Unmarshal(raw, &call); err != nil {
		t.Fatal(err)
	}
	if _, present := call.Arguments["tabId"]; present {
		t.Fatal("status does not accept a tab id")
	}
}

func TestBrowserScreenshotFileIsPrivate(t *testing.T) {
	path := t.TempDir() + "/page.png"
	raw := json.RawMessage(`{"content":[{"type":"image","data":"aGVsbG8=","mimeType":"image/png"}]}`)
	if code := renderBrowserResult(raw, path, false); code != 0 {
		t.Fatalf("render returned %d", code)
	}
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if string(data) != "hello" {
		t.Fatalf("unexpected image %q", data)
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("image mode is %o, want 600", info.Mode().Perm())
	}
}
