//! Lanes: the identity of a conversation.
//!
//! A lane is a transcript file (`.pi/<lane>.md`) plus a pi session id
//! (`hx-<hash>`). Both derive from the workspace root so that two helix
//! instances on the same checkout meet in the same conversation, and a fresh
//! clone gets its own.

use std::collections::hash_map::DefaultHasher;
use std::hash::{Hash, Hasher};
use std::path::{Path, PathBuf};
use std::process::Command;

pub fn workspace_root(from: &Path) -> PathBuf {
    Command::new("git")
        .args(["rev-parse", "--show-toplevel"])
        .current_dir(from)
        .output()
        .ok()
        .filter(|o| o.status.success())
        .and_then(|o| String::from_utf8(o.stdout).ok())
        .map(|s| PathBuf::from(s.trim_end()))
        .filter(|p| p.is_dir())
        .unwrap_or_else(|| from.to_path_buf())
}

pub fn branch(root: &Path) -> Option<String> {
    let out = Command::new("git")
        .args(["branch", "--show-current"])
        .current_dir(root)
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let name = String::from_utf8(out.stdout).ok()?;
    let name = name.trim();
    if name.is_empty() {
        return None;
    }
    Some(
        name.chars()
            .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
            .collect(),
    )
}

pub fn lane_id(root: &Path, per_branch: bool) -> String {
    let mut h = DefaultHasher::new();
    root.to_string_lossy().hash(&mut h);
    let tag = format!("{:08x}", (h.finish() as u32));
    match (per_branch, branch(root)) {
        (true, Some(b)) => format!("hx-{tag}-{b}"),
        _ => format!("hx-{tag}"),
    }
}

pub fn transcript_path(root: &Path, lane: &str) -> PathBuf {
    // The default conversation is always `main`; future fork lanes get their
    // own (non-`hx-`) names.
    let name = if lane.starts_with("hx-") { "main" } else { lane };
    root.join(".pi").join(format!("{name}.md"))
}

/// One lock per lane, so a second helix instance queues instead of appending to
/// the same session file concurrently.
pub fn lock_path(lane: &str) -> PathBuf {
    state_dir().join("locks").join(format!("{lane}.lock"))
}

pub fn state_dir() -> PathBuf {
    if let Some(dir) = std::env::var_os("PI_LS_STATE_DIR") {
        return PathBuf::from(dir);
    }
    let base = std::env::var_os("XDG_STATE_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".local/state")))
        .unwrap_or_else(std::env::temp_dir);
    base.join("pi-ls")
}

pub struct LaneLock(std::fs::File);

impl LaneLock {
    /// None means another process holds the lane right now.
    pub fn try_acquire(lane: &str) -> Option<Self> {
        let path = lock_path(lane);
        std::fs::create_dir_all(path.parent()?).ok()?;
        let file = std::fs::OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(false)
            .open(path)
            .ok()?;
        file.try_lock().ok().map(|_| LaneLock(file))
    }
}

impl Drop for LaneLock {
    fn drop(&mut self) {
        let _ = self.0.unlock();
    }
}
