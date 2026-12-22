//! One turn of work against a `pi --mode rpc` child.
//!
//! Conversation lanes keep a resident child (keyed by lane id) so context,
//! model choice, and queued work survive across turns; `--session-id` on disk
//! is the fallback when the child or this server restarts. Transforms are
//! stateless (`--no-session -nt`) and get a fresh child per turn.
//!
//! A turn waits for `agent_settled`, then reads the reply with
//! `get_last_assistant_text` — never mid-stream parsing.

use std::path::PathBuf;
use std::process::Command;
use std::sync::{Arc, RwLock};

use anyhow::{bail, Context, Result};
use dashmap::DashMap;
use serde_json::{json, Map, Value};
use tokio::sync::broadcast::error::RecvError;
use tokio::sync::mpsc::UnboundedSender;

use crate::lane::{self, LaneLock};
use crate::rpc::{RpcClient, DIED};

#[derive(Clone, Debug, serde::Deserialize)]
pub struct TurnRequest {
    pub lane: String,
    pub prompt: String,
    #[serde(default)]
    pub file: Option<PathBuf>,
    #[serde(default)]
    pub from: Option<u32>,
    #[serde(default)]
    pub to: Option<u32>,
    #[serde(default)]
    pub selection: Option<String>,
    /// Pure text transform: no tools, no session, reply replaces the range.
    #[serde(default)]
    pub transform: bool,
}

#[derive(Debug)]
pub struct TurnResult {
    pub text: String,
    pub changed: Vec<String>,
}

pub struct SessionsCfg {
    pub root: PathBuf,
    pub command: String,
    pub model: Option<String>,
}

pub struct Sessions {
    cfg: RwLock<SessionsCfg>,
    clients: DashMap<String, Arc<RpcClient>>,
}

impl Sessions {
    pub fn new(root: PathBuf) -> Self {
        Self {
            cfg: RwLock::new(SessionsCfg {
                root,
                command: "pi".into(),
                model: None,
            }),
            clients: DashMap::new(),
        }
    }

    pub fn configure(&self, root: PathBuf, command: Option<String>, model: Option<String>) {
        let mut cfg = self.cfg.write().unwrap();
        cfg.root = root;
        if let Some(command) = command {
            cfg.command = command;
        }
        cfg.model = model;
    }

    fn spawn(&self, transform: bool, lane: &str) -> Result<Arc<RpcClient>> {
        let cfg = self.cfg.read().unwrap();
        let mut cmd = Command::new(&cfg.command);
        cmd.current_dir(&cfg.root).arg("--mode").arg("rpc");
        if let Some(model) = &cfg.model {
            cmd.arg("--model").arg(model);
        }
        if transform {
            cmd.arg("--no-session").arg("-nt");
        } else {
            let sessions = lane::state_dir().join("sessions");
            std::fs::create_dir_all(&sessions).context("creating session dir")?;
            cmd.arg("--session-id")
                .arg(lane)
                .arg("--session-dir")
                .arg(&sessions)
                .arg("--name")
                .arg(lane);
        }
        RpcClient::spawn(cmd)
    }

    /// The resident child for a conversation lane, spawned on first use and
    /// respawned if it died.
    fn lane(&self, lane_id: &str) -> Result<Arc<RpcClient>> {
        if let Some(client) = self.clients.get(lane_id) {
            if !client.is_dead() {
                return Ok(client.clone());
            }
        }
        let client = self.spawn(false, lane_id)?;
        self.clients.insert(lane_id.to_string(), client.clone());
        Ok(client)
    }

    pub async fn abort_all(&self) {
        let clients: Vec<Arc<RpcClient>> =
            self.clients.iter().map(|entry| entry.value().clone()).collect();
        for client in clients {
            client.notify("abort").await;
        }
    }
}

/// If the turn future is dropped (editor aborted, server shutting down), tell
/// pi to stop instead of leaving a run burning tokens in a detached child.
struct AbortOnDrop(Option<Arc<RpcClient>>);

impl AbortOnDrop {
    fn disarm(mut self) {
        self.0 = None;
    }
}

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        if let Some(client) = self.0.take() {
            tokio::spawn(async move { client.notify("abort").await });
        }
    }
}

/// Human-readable notes about what pi is doing, for the editor's statusline.
/// None when the caller does not report progress.
pub type Notes = Option<UnboundedSender<String>>;

pub async fn run(sessions: &Sessions, req: &TurnRequest, notes: Notes) -> Result<TurnResult> {
    let _lane = LaneLock::try_acquire(&req.lane)
        .with_context(|| format!("lane {} is busy in another window", req.lane))?;

    let root = sessions.cfg.read().unwrap().root.clone();
    let before = if req.transform {
        Vec::new()
    } else {
        changed_files(&root).await
    };

    let client = if req.transform {
        sessions.spawn(true, &req.lane)?
    } else {
        sessions.lane(&req.lane)?
    };
    let guard = AbortOnDrop(Some(client.clone()));

    let mut events = client.subscribe();
    let mut fields = Map::new();
    fields.insert("message".into(), json!(compose(req)));
    let data = client.command("prompt", fields).await?;

    let disposition = data.get("disposition").and_then(Value::as_str).unwrap_or("");
    if disposition != "handled" {
        loop {
            match events.recv().await {
                Ok(event) => match event.get("type").and_then(Value::as_str) {
                    Some("agent_settled") => break,
                    Some(DIED) => bail!("pi exited mid-turn"),
                    Some("tool_execution_start") => {
                        if let Some(notes) = &notes {
                            let tool = event
                                .get("toolName")
                                .and_then(Value::as_str)
                                .unwrap_or("tool");
                            let _ = notes.send(format!("running {tool}"));
                        }
                    }
                    _ => {}
                },
                Err(RecvError::Lagged(_)) => continue,
                Err(RecvError::Closed) => bail!("pi event stream closed"),
            }
        }
    }

    let data = client.command("get_last_assistant_text", Map::new()).await?;
    let text = data
        .get("text")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_string();

    guard.disarm();

    let changed = if req.transform {
        Vec::new()
    } else {
        let after = changed_files(&root).await;
        after.into_iter().filter(|p| !before.contains(p)).collect()
    };

    Ok(TurnResult { text, changed })
}

/// The prompt pi sees: the instruction, with the selection it refers to.
fn compose(req: &TurnRequest) -> String {
    match (&req.file, req.from, req.to, &req.selection) {
        (Some(file), Some(from), Some(to), Some(selection)) => format!(
            "`{}` lines {}–{}:\n```\n{}\n```\n\n{}",
            file.display(),
            from + 1,
            to + 1,
            selection,
            req.prompt
        ),
        _ => req.prompt.clone(),
    }
}

async fn changed_files(root: &std::path::Path) -> Vec<String> {
    let out = tokio::process::Command::new("git")
        .args(["status", "--porcelain"])
        .current_dir(root)
        .output()
        .await;
    match out {
        Ok(out) if out.status.success() => String::from_utf8_lossy(&out.stdout)
            .lines()
            .filter_map(|line| line.get(3..).map(|p| p.trim().to_string()))
            .collect(),
        _ => Vec::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compose_wraps_the_selection() {
        let req = TurnRequest {
            lane: "hx-1".into(),
            prompt: "use the arena".into(),
            file: Some(PathBuf::from("src/main.rs")),
            from: Some(9),
            to: Some(11),
            selection: Some("let v = Vec::new();".into()),
            transform: true,
        };
        let msg = compose(&req);
        assert!(msg.contains("`src/main.rs` lines 10–12:"));
        assert!(msg.contains("let v = Vec::new();"));
        assert!(msg.ends_with("use the arena"));
    }

    #[test]
    fn compose_plain_prompt_for_lane_talk() {
        let req = TurnRequest {
            lane: "hx-1".into(),
            prompt: "why does this allocate?".into(),
            file: None,
            from: None,
            to: None,
            selection: None,
            transform: false,
        };
        assert_eq!(compose(&req), "why does this allocate?");
    }
}
