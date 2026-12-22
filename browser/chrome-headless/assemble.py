#!/usr/bin/env python3
"""Refresh the generated region of the single tracked chrome-headless skill.

skills/chrome-headless/SKILL.md is the one source of truth. Everything outside
the BEGIN/END marker pair below is hand-written prose; the region between the
markers is the "golden loop" of agent-browser's version-matched core skill,
sliced VERBATIM by heading. Any heading that moves or disappears on an
agent-browser upgrade — or a marker that was deleted or duplicated — makes this
script exit nonzero, so a skill rebuild fails loudly instead of silently
shipping stale docs.
"""
import argparse, re, sys

GOLDEN_SECTIONS = [
    "The core loop",
    "Reading a page",
    "Interacting",
    "Waiting",
]

BEGIN_LINE = "<!-- BEGIN GENERATED: agent-browser golden loop (do not edit) -->"
END_LINE = "<!-- END GENERATED: agent-browser golden loop -->"


def slice_section(text, heading):
    start = re.search(rf"^## {re.escape(heading)}\s*$", text, re.M)
    if not start:
        sys.exit(f"error: agent-browser core SKILL.md missing section '## {heading}'")
    nxt = re.search(r"^## ", text[start.end():], re.M)
    seg_end = start.end() + (nxt.start() if nxt else len(text) - start.end())
    body = text[start.start():seg_end].rstrip("\n")
    if not body.endswith("\n"):
        body += "\n"
    return body


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--skill", required=True, help="tracked skill file to refresh in place")
    ap.add_argument("--vendor-core", required=True)
    ap.add_argument("--out", required=True)
    args = ap.parse_args()

    with open(args.vendor_core, encoding="utf-8") as f:
        core = f.read()

    parts = []
    for heading in GOLDEN_SECTIONS:
        parts.append(slice_section(core, heading))
    golden = "\n".join(parts)

    with open(args.skill, encoding="utf-8") as f:
        text = f.read()

    for marker in (BEGIN_LINE, END_LINE):
        n = text.count(marker)
        if n != 1:
            sys.exit(f"error: {args.skill} must contain exactly one '{marker}' (found {n})")

    begin = text.index(BEGIN_LINE)
    end = text.index(END_LINE) + len(END_LINE)
    if text.startswith("\n", end):  # consume the END line's newline
        end += 1
    out = text[:begin] + f"{BEGIN_LINE}\n{golden}{END_LINE}\n" + text[end:]

    with open(args.out, "w", encoding="utf-8") as f:
        f.write(out)
    print(f"assembled {args.out} ({len(out)} bytes)")


if __name__ == "__main__":
    main()
