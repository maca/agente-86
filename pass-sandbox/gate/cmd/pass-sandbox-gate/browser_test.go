package main

import (
	"encoding/json"
	"testing"
)

func TestFilterBrowserTools(t *testing.T) {
	raw := json.RawMessage(`{"tools":[{"name":"snapshot"},{"name":"evaluate"},{"name":"fetch_in_page"},{"name":"click"}]}`)
	filtered, err := filterBrowserTools(raw)
	if err != nil {
		t.Fatal(err)
	}
	var result struct {
		Tools []struct {
			Name string `json:"name"`
		} `json:"tools"`
	}
	if err := json.Unmarshal(filtered, &result); err != nil {
		t.Fatal(err)
	}
	if len(result.Tools) != 2 || result.Tools[0].Name != "snapshot" || result.Tools[1].Name != "click" {
		t.Fatalf("unexpected tools: %#v", result.Tools)
	}
}
