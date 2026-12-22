package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"

	"pass-sandbox-gate/internal/wire"
)

func runBrowserCommand(args []string) int {
	if len(args) == 1 && (args[0] == "-h" || args[0] == "--help" || args[0] == "help") {
		browserUsage()
		return 0
	}
	if os.Getenv("PASS_EXEC_SESSION") == "" {
		return runExec(append([]string{"--"}, os.Args...))
	}
	return runBrowser(args)
}

func runBrowser(args []string) int {
	output := ""
	tabID := -1
	raw := false
	i := 0
	for i < len(args) {
		switch {
		case args[i] == "--output" || args[i] == "-o":
			if i+1 >= len(args) {
				return browserArgsError("--output wants a path")
			}
			i++
			output = args[i]
		case strings.HasPrefix(args[i], "--output="):
			output = strings.TrimPrefix(args[i], "--output=")
		case args[i] == "--tab":
			if i+1 >= len(args) {
				return browserArgsError("--tab wants a tab id")
			}
			i++
			var err error
			tabID, err = strconv.Atoi(args[i])
			if err != nil || tabID < 0 {
				return browserArgsError("--tab wants a non-negative tab id")
			}
		case strings.HasPrefix(args[i], "--tab="):
			var err error
			tabID, err = strconv.Atoi(strings.TrimPrefix(args[i], "--tab="))
			if err != nil || tabID < 0 {
				return browserArgsError("--tab wants a non-negative tab id")
			}
		case args[i] == "--json":
			raw = true
		case args[i] == "--":
			i++
		default:
			goto command
		}
		i++
	}

command:
	if i >= len(args) {
		browserUsage()
		return 2
	}
	method, params, err := browserRequest(args[i], args[i+1:], tabID)
	if err != nil {
		return browserArgsError(err.Error())
	}
	resp, out, errb, err := call(ctlSocket(), wire.Request{Op: "browser", Args: []string{method}}, params)
	os.Stderr.Write(errb)
	if err != nil {
		fmt.Fprintln(os.Stderr, "browser-ctl:", err)
		return 1
	}
	if !resp.OK {
		fmt.Fprintln(os.Stderr, "browser-ctl:", resp.Error)
		return 1
	}
	return renderBrowserResult(out, output, raw)
}

func browserRequest(command string, rest []string, tabID int) (string, json.RawMessage, error) {
	if command == "tools" {
		if len(rest) != 0 {
			return "", nil, errors.New("tools takes no arguments")
		}
		return "tools/list", json.RawMessage(`{}`), nil
	}
	tool := command
	args := map[string]any{}
	if command == "call" {
		if len(rest) < 1 || len(rest) > 2 {
			return "", nil, errors.New("usage: browser-ctl call TOOL [JSON-ARGS]")
		}
		tool = rest[0]
		rest = rest[1:]
	}
	switch command {
	case "navigate":
		if len(rest) != 1 {
			return "", nil, errors.New("usage: browser-ctl [--tab ID] navigate URL")
		}
		args["url"] = rest[0]
	case "click":
		if len(rest) != 1 {
			return "", nil, errors.New("usage: browser-ctl [--tab ID] click SELECTOR")
		}
		args["selector"] = rest[0]
	case "fill":
		if len(rest) != 2 {
			return "", nil, errors.New("usage: browser-ctl [--tab ID] fill SELECTOR TEXT")
		}
		args["selector"] = rest[0]
		args["value"] = rest[1]
	case "read_text":
		if len(rest) > 1 {
			return "", nil, errors.New("usage: browser-ctl [--tab ID] read_text [REF]")
		}
		if len(rest) == 1 {
			args["ref"] = rest[0]
		}
	case "close_tab":
		if len(rest) > 1 {
			return "", nil, errors.New("usage: browser-ctl [--tab ID] close_tab [TAB-ID]")
		}
		if len(rest) == 1 {
			id, err := strconv.Atoi(rest[0])
			if err != nil {
				return "", nil, errors.New("close_tab: tab id must be numeric")
			}
			args["tabId"] = id
		}
	case "list_tabs", "status":
		if len(rest) != 0 {
			return "", nil, fmt.Errorf("%s takes no arguments", command)
		}
	default:
		if len(rest) > 1 {
			return "", nil, fmt.Errorf("usage: browser-ctl [--tab ID] %s [JSON-ARGS]", command)
		}
		if len(rest) == 1 {
			if err := json.Unmarshal([]byte(rest[0]), &args); err != nil || args == nil {
				return "", nil, errors.New("tool arguments must be a JSON object")
			}
		}
	}
	if tabID >= 0 && tool != "list_tabs" && tool != "status" {
		if _, present := args["tabId"]; !present {
			args["tabId"] = tabID
		}
	}
	if command == "close_tab" {
		if _, present := args["tabId"]; !present {
			return "", nil, errors.New("close_tab needs --tab ID or a positional tab id")
		}
	}
	params, err := json.Marshal(map[string]any{"name": tool, "arguments": args})
	return "tools/call", params, err
}

func renderBrowserResult(raw json.RawMessage, output string, rawJSON bool) int {
	var result struct {
		Content []struct {
			Type     string `json:"type"`
			Text     string `json:"text"`
			Data     string `json:"data"`
			MimeType string `json:"mimeType"`
		} `json:"content"`
		IsError bool `json:"isError"`
	}
	if err := json.Unmarshal(raw, &result); err != nil || result.Content == nil {
		printBrowserJSON(raw)
		return 0
	}
	if rawJSON {
		printBrowserJSON(raw)
		if result.IsError {
			return 5
		}
		return 0
	}
	wroteImage := false
	for _, block := range result.Content {
		switch block.Type {
		case "text":
			fmt.Println(browserText(block.Text))
		case "image":
			if output == "" {
				fmt.Printf("<image %s; use --output PATH to save>\n", block.MimeType)
				continue
			}
			if wroteImage {
				fmt.Fprintln(os.Stderr, "browser-ctl: additional images were not written")
				continue
			}
			data, err := base64.StdEncoding.DecodeString(block.Data)
			if err != nil {
				fmt.Fprintln(os.Stderr, "browser-ctl: invalid image data:", err)
				return 1
			}
			if err := os.WriteFile(output, data, 0o600); err != nil {
				fmt.Fprintln(os.Stderr, "browser-ctl:", err)
				return 1
			}
			_ = os.Chmod(output, 0o600)
			fmt.Println(output)
			wroteImage = true
		}
	}
	if result.IsError {
		return 5
	}
	return 0
}

func printBrowserJSON(raw json.RawMessage) {
	var out bytes.Buffer
	if err := json.Indent(&out, raw, "", "  "); err != nil {
		fmt.Println(string(raw))
		return
	}
	fmt.Println(out.String())
}

func browserText(text string) string {
	if !strings.HasPrefix(text, "{") && !strings.HasPrefix(text, "[") {
		return text
	}
	var out bytes.Buffer
	if err := json.Indent(&out, []byte(text), "", "  "); err != nil {
		return text
	}
	return out.String()
}

func browserArgsError(message string) int {
	fmt.Fprintln(os.Stderr, "browser-ctl:", message)
	fmt.Fprintln(os.Stderr, "run 'browser-ctl --help' for usage")
	return 2
}

func browserUsage() {
	fmt.Fprint(os.Stderr, `browser-ctl — drive the leased visible Chromium through pass-sandbox

  browser-ctl tools
  browser-ctl [--tab ID] navigate URL
  browser-ctl [--tab ID] snapshot [JSON-ARGS]
  browser-ctl [--tab ID] click SELECTOR
  browser-ctl [--tab ID] fill SELECTOR TEXT
  browser-ctl [--tab ID] read_text [REF]
  browser-ctl [--tab ID] [--output PATH] screenshot [JSON-ARGS]
  browser-ctl [--tab ID] close_tab [TAB-ID]
  browser-ctl [--tab ID] TOOL [JSON-ARGS]
  browser-ctl [--tab ID] call TOOL [JSON-ARGS]
  browser-ctl list_tabs | status

Global options before the command:
  --tab ID       operate on an agent-owned tab returned by navigate/list_tabs
  --output PATH  write the first image result here (mode 0600)
  --json         print the raw result, including structured tool metadata

The host grants a lease with: pass-sandbox browser unlock [-t SECONDS]
Without --tab, navigate opens a new tab owned by this scope's Sallyport session.
`)
}
