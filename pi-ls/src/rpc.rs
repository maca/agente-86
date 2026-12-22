//! A `pi --mode rpc` child: JSONL commands on stdin, responses and session
//! events on stdout.
//!
//! Responses are correlated to commands by `id`; everything else is an event
//! and goes to every subscriber. When the child exits, pending commands fail
//! and subscribers see a synthetic `pi-ls:died` event, so no turn can hang on
//! a dead process.

use std::collections::HashMap;
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex as StdMutex};
use std::time::Duration;

use anyhow::{bail, Context, Result};
use serde_json::{json, Map, Value};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::{Child, ChildStdin};
use tokio::sync::{broadcast, oneshot, Mutex};

pub const DIED: &str = "pi-ls:died";

struct Inner {
    stdin: Mutex<ChildStdin>,
    pending: StdMutex<HashMap<String, oneshot::Sender<Value>>>,
    events: broadcast::Sender<Value>,
    counter: AtomicU64,
    dead: AtomicBool,
}

pub struct RpcClient {
    inner: Arc<Inner>,
    child: Mutex<Child>,
}

impl RpcClient {
    pub fn spawn(cmd: std::process::Command) -> Result<Arc<Self>> {
        let mut cmd = tokio::process::Command::from(cmd);
        let mut child = cmd
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .context("spawning pi --mode rpc")?;
        let stdin = child.stdin.take().context("pi stdin")?;
        let stdout = child.stdout.take().context("pi stdout")?;

        let (events, _) = broadcast::channel(256);
        let inner = Arc::new(Inner {
            stdin: Mutex::new(stdin),
            pending: StdMutex::new(HashMap::new()),
            events,
            counter: AtomicU64::new(0),
            dead: AtomicBool::new(false),
        });

        let reader = inner.clone();
        tokio::spawn(async move {
            let mut lines = BufReader::new(stdout).split(b'\n');
            loop {
                match lines.next_segment().await {
                    Ok(Some(line)) => {
                        let line = line.strip_suffix(b"\r").unwrap_or(&line);
                        let Ok(record) = serde_json::from_slice::<Value>(line) else {
                            continue;
                        };
                        if record.get("type").and_then(Value::as_str) == Some("response") {
                            let id = record.get("id").and_then(Value::as_str);
                            let tx = id.and_then(|id| reader.pending.lock().unwrap().remove(id));
                            if let Some(tx) = tx {
                                let _ = tx.send(record);
                                continue;
                            }
                        }
                        let _ = reader.events.send(record);
                    }
                    Ok(None) => break,
                    Err(_) => break,
                }
            }
            reader.dead.store(true, Ordering::SeqCst);
            for (_, tx) in reader.pending.lock().unwrap().drain() {
                let _ = tx.send(json!({"success": false, "error": "pi exited"}));
            }
            let _ = reader.events.send(json!({"type": DIED}));
        });

        Ok(Arc::new(Self {
            inner,
            child: Mutex::new(child),
        }))
    }

    pub fn is_dead(&self) -> bool {
        self.inner.dead.load(Ordering::SeqCst)
    }

    pub fn subscribe(&self) -> broadcast::Receiver<Value> {
        self.inner.events.subscribe()
    }

    /// A command that expects a response. Fails if pi exits before answering.
    pub async fn command(&self, command: &str, fields: Map<String, Value>) -> Result<Value> {
        if self.is_dead() {
            bail!("pi process is dead");
        }
        let id = format!("c-{}", self.inner.counter.fetch_add(1, Ordering::Relaxed));
        let mut body = fields;
        body.insert("id".into(), json!(id));
        body.insert("type".into(), json!(command));

        let (tx, rx) = oneshot::channel();
        self.inner.pending.lock().unwrap().insert(id.clone(), tx);

        let line = serde_json::to_vec(&Value::Object(body))?;
        let written = {
            let mut stdin = self.inner.stdin.lock().await;
            match stdin.write_all(&line).await {
                Ok(()) => match stdin.write_all(b"\n").await {
                    Ok(()) => stdin.flush().await,
                    Err(err) => Err(err),
                },
                Err(err) => Err(err),
            }
        };
        if let Err(err) = written {
            self.inner.pending.lock().unwrap().remove(&id);
            return Err(err).context("writing to pi");
        }

        let resp = tokio::time::timeout(Duration::from_secs(60), rx)
            .await
            .context("pi did not answer a command in 60s")?
            .context("pi dropped a command")?;

        if resp.get("success").and_then(Value::as_bool) == Some(true) {
            Ok(resp.get("data").cloned().unwrap_or(Value::Null))
        } else {
            let err = resp
                .get("error")
                .and_then(Value::as_str)
                .unwrap_or("unknown error");
            bail!("pi {command}: {err}")
        }
    }

    /// A command whose response nobody waits for (abort, cancel).
    pub async fn notify(&self, command: &str) {
        let body = json!({"type": command});
        let line = serde_json::to_vec(&body).expect("static json");
        if let Ok(mut stdin) = self.inner.stdin.try_lock() {
            let _ = stdin.write_all(&line).await;
            let _ = stdin.flush().await;
        }
    }
}

impl Drop for RpcClient {
    fn drop(&mut self) {
        let _ = self.child.get_mut().start_kill();
    }
}
