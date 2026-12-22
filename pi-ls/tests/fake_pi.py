#!/usr/bin/env python3
"""A pi --mode rpc stand-in: answers commands, emits a settle after a prompt."""
import json
import sys

for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        cmd = json.loads(line)
    except Exception:
        continue
    t, rid = cmd.get("type"), cmd.get("id")
    if t == "prompt":
        if rid:
            print(json.dumps({"id": rid, "type": "response", "command": "prompt",
                              "success": True, "data": {"disposition": "started"}}), flush=True)
        print(json.dumps({"type": "tool_execution_start", "toolCallId": "x",
                          "toolName": "bash", "args": {}}), flush=True)
        print(json.dumps({"type": "message_update", "assistantMessageEvent":
                          {"type": "text_delta", "contentIndex": 0, "delta": "fake"}}), flush=True)
        print(json.dumps({"type": "agent_settled", "aborted": False}), flush=True)
    elif t == "get_last_assistant_text":
        print(json.dumps({"id": rid, "type": "response", "command": "get_last_assistant_text",
                          "success": True, "data": {"text": "fake answer"}}), flush=True)
