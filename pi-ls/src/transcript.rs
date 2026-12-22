//! The transcript buffer protocol.
//!
//! The server owns the bytes below the last sentinel and rewrites exactly that
//! region; everything above it is history, and the human types their next turn
//! below it. One sentinel line is therefore the whole contract between the two
//! writers, and `u` never reaches the server's own edits.

pub const SENTINEL: &str = "<!-- pi: tail -->";

pub fn header(lane: &str) -> String {
    format!(
        "<!-- pi lane {lane} — type your turn below the last line, then run \
         `:lsp-workspace-command` → pi: send -->\n\n# pi · {lane}\n\n{SENTINEL}\n"
    )
}

/// Byte offset of the region the server owns: just after the last sentinel.
pub fn tail_start(text: &str) -> usize {
    match text.rfind(SENTINEL) {
        Some(i) => {
            let after = i + SENTINEL.len();
            match text[after..].find('\n') {
                Some(n) => after + n + 1,
                None => text.len(),
            }
        }
        None => text.len(),
    }
}

/// The human's next turn: whatever they typed after the last sentinel.
pub fn tail(text: &str) -> &str {
    text[tail_start(text).min(text.len())..].trim()
}

/// Replacement for the tail region after a turn: the turn, then a fresh sentinel.
pub fn with_turn(user: &str, reply: &str) -> String {
    let mut out = String::new();
    out.push_str("## you\n");
    out.push_str(user.trim());
    out.push_str("\n\n## pi\n");
    out.push_str(reply.trim());
    out.push_str("\n\n");
    out.push_str(SENTINEL);
    out.push('\n');
    out
}

/// Score offsets as LSP positions: line index and UTF-16 column.
pub fn position(text: &str, offset: usize) -> (u32, u32) {
    let offset = offset.min(text.len());
    let mut line = 0;
    let mut line_start = 0;
    for (i, ch) in text[..offset].char_indices() {
        if ch == '\n' {
            line += 1;
            line_start = i + 1;
        }
    }
    let col = text[line_start..offset].encode_utf16().count() as u32;
    (line as u32, col)
}

/// The instruction carried by the comment block directly above `line`.
///
/// This is the only text channel an LSP has, so it is the primary prompt
/// channel: the note stays in the file, next to the code it is about.
pub fn instruction_above(lines: &[&str], line: u32, comment_tokens: &[&str]) -> Option<String> {
    let mut collected: Vec<String> = Vec::new();
    let mut i = line as usize;
    while i > 0 {
        i -= 1;
        let raw = lines.get(i)?;
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            if collected.is_empty() {
                continue;
            }
            break;
        }
        match strip_comment(trimmed, comment_tokens) {
            Some(body) => collected.push(body.to_string()),
            None => break,
        }
    }
    if collected.is_empty() {
        return None;
    }
    collected.reverse();
    let joined = collected.join(" ");
    Some(strip_marker(joined.trim()).to_string())
}

/// `// pi: do x` is a marker, not part of the instruction.
fn strip_marker(text: &str) -> &str {
    let lower = text.to_ascii_lowercase();
    for marker in ["pi:", "pi —", "todo(pi):", "todo(pi) —"] {
        if lower.starts_with(marker) {
            return text[marker.len()..].trim();
        }
    }
    text
}

fn strip_comment<'a>(line: &'a str, tokens: &[&str]) -> Option<&'a str> {
    let mut s = line;
    if let Some(rest) = s.strip_prefix("/*") {
        s = rest;
    }
    let mut matched = None;
    for tok in tokens {
        if let Some(rest) = s.strip_prefix(tok) {
            matched = Some(rest);
            break;
        }
    }
    let rest = matched?;
    let rest = rest.trim_end_matches("*/").trim_end();
    Some(rest.trim())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tail_is_the_typed_region() {
        let text = format!("## pi\nanswer\n\n{SENTINEL}\nmy follow up\n");
        assert_eq!(tail(&text), "my follow up");
    }

    #[test]
    fn turn_replaces_only_the_tail() {
        let text = format!("## pi\nanswer\n\n{SENTINEL}\n");
        let start = tail_start(&text);
        let next = format!("{}{}", &text[..start], with_turn("why?", "because"));
        assert!(next.starts_with("## pi\nanswer"));
        assert_eq!(tail(&next), "");
        assert!(next.ends_with(&format!("{SENTINEL}\n")));
        assert!(next.ends_with("\n"), "sentinel stays last");
        assert_eq!(position(&next, next.len()), position(&next, next.len()));
    }

    #[test]
    fn instruction_reads_the_comment_block() {
        let body = "let x = 1;\n// pi: use the arena\n// and drop the vec\nlet y = 2;\n";
        let lines: Vec<&str> = body.lines().collect();
        let got = instruction_above(&lines, 3, &["//"]).unwrap();
        assert_eq!(got, "use the arena and drop the vec");
    }

    #[test]
    fn instruction_stops_at_code() {
        let body = "// unrelated\nlet x = 1;\nlet y = 2;\n";
        let lines: Vec<&str> = body.lines().collect();
        assert_eq!(instruction_above(&lines, 2, &["//"]), None);
    }

    #[test]
    fn positions_are_utf16() {
        let text = "a𐍈b\nc";
        assert_eq!(position(text, 6), (0, 4));
        assert_eq!(position(text, 7), (1, 0));
    }
}
