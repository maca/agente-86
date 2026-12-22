//! The language server face: it learns *where* the selection is, which no shell
//! command can, and it is the only push channel into helix's statusline.
//!
//! Requests answer immediately from local state; the work happens in a spawned
//! task that reports progress and then applies an edit. Helix fails a language
//! server request after `timeout` seconds (default 20), so nothing that talks to
//! a model may sit inside one.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock};

use dashmap::DashMap;
use serde_json::{json, Value};
use tokio::sync::mpsc;
use tokio::task::AbortHandle;
use tower_lsp::jsonrpc::Result as RpcResult;
use tower_lsp::lsp_types::*;
use tower_lsp::{Client, LanguageServer};

use crate::lane;
use crate::transcript;
use crate::turn::{self, TurnRequest, TurnResult};

const APPLY: &str = "pi.apply";
const SEND: &str = "pi.send";
const ABORT: &str = "pi.abort";

/// Comment tokens worth trying, longest first so `///` is not read as `//`.
const COMMENT_TOKENS: &[&str] = &["///", "//", "/*", "#", "--", ";", "%"];

const REWRITE_PROMPT: &str =
    "Rewrite this selection. Output only the replacement, no prose, no code fences.";
const EXPLAIN_PROMPT: &str =
    "Explain this selection: what it does, and anything suspicious about it.";

struct Doc {
    text: String,
}

struct Ctx {
    root: PathBuf,
    lane: String,
}

pub struct State {
    client: Client,
    ctx: RwLock<Ctx>,
    sessions: Arc<turn::Sessions>,
    docs: DashMap<Url, Doc>,
    running: Mutex<HashMap<String, AbortHandle>>,
    counter: AtomicU64,
}

pub struct Backend {
    state: Arc<State>,
}

#[derive(Default, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct Config {
    /// The pi binary, e.g. "pi" or "pi-sandbox".
    command: Option<String>,
    model: Option<String>,
    #[serde(default)]
    per_branch: bool,
}

/// Where a finished turn goes: over the selection, or into the lane transcript.
enum Target {
    Replace { uri: Url, from: u32, to: u32 },
    Lane { uri: Url },
}

impl Target {
    fn uri(&self) -> &Url {
        match self {
            Target::Replace { uri, .. } | Target::Lane { uri } => uri,
        }
    }
}

impl Backend {
    pub fn new(client: Client) -> Self {
        let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
        let root = lane::workspace_root(&cwd);
        let lane_id = lane::lane_id(&root, false);
        Self {
            state: Arc::new(State {
                client,
                ctx: RwLock::new(Ctx {
                    root: root.clone(),
                    lane: lane_id,
                }),
                sessions: Arc::new(turn::Sessions::new(root)),
                docs: DashMap::new(),
                running: Mutex::new(HashMap::new()),
                counter: AtomicU64::new(0),
            }),
        }
    }

    fn root(&self) -> PathBuf {
        self.state.ctx.read().unwrap().root.clone()
    }

    fn lane_id(&self) -> String {
        self.state.ctx.read().unwrap().lane.clone()
    }

    fn lane_path(&self) -> PathBuf {
        lane::transcript_path(&self.root(), &self.lane_id())
    }

    fn lane_uri(&self) -> Url {
        Url::from_file_path(self.lane_path())
            .unwrap_or_else(|_| Url::parse("file:///dev/null").expect("static url"))
    }

    fn is_lane_doc(&self, uri: &Url) -> bool {
        uri.to_file_path().ok() == Some(self.lane_path())
    }

    /// The open buffer if we have it, else the file on disk.
    fn text_of(&self, uri: &Url) -> Option<String> {
        if let Some(doc) = self.state.docs.get(uri) {
            return Some(doc.text.clone());
        }
        let path = uri.to_file_path().ok()?;
        std::fs::read_to_string(path).ok()
    }

    /// The transcript must exist for `:vsplit .pi/<lane>.md` to have something
    /// to open.
    fn ensure_transcript(&self) {
        let path = self.lane_path();
        if path.exists() {
            return;
        }
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let _ = std::fs::write(path, transcript::header(&self.lane_id()));
    }

    fn spawn_turn(&self, kind: &'static str, req: TurnRequest, target: Target) {
        let state = self.state.clone();
        let lane_id = req.lane.clone();
        let lane_key = lane_id.clone();
        let token = ProgressToken::String(format!(
            "pi-{}",
            state.counter.fetch_add(1, Ordering::Relaxed)
        ));
        let title = if kind == APPLY { "pi: rewriting" } else { "pi: thinking" };

        let task = tokio::spawn(async move {
            let client = state.client.clone();
            let _ = client
                .send_request::<tower_lsp::lsp_types::request::WorkDoneProgressCreate>(
                    WorkDoneProgressCreateParams {
                        token: token.clone(),
                    },
                )
                .await;
            let _ = progress(
                &client,
                &token,
                WorkDoneProgress::Begin(WorkDoneProgressBegin {
                    title: "pi".into(),
                    cancellable: Some(false),
                    message: Some(title.into()),
                    percentage: None,
                }),
            )
            .await;

            let (notes_tx, mut notes_rx) = mpsc::unbounded_channel::<String>();
            let notes_task = {
                let client = client.clone();
                let token = token.clone();
                tokio::spawn(async move {
                    while let Some(note) = notes_rx.recv().await {
                        progress(
                            &client,
                            &token,
                            WorkDoneProgress::Report(WorkDoneProgressReport {
                                cancellable: Some(false),
                                message: Some(note),
                                percentage: None,
                            }),
                        )
                        .await;
                    }
                })
            };

            let mut message: Option<(String, MessageType)> = None;

            match turn::run(&state.sessions, &req, Some(notes_tx)).await {
                Ok(result) => {
                    match build_edit(&state, &target, &req, &result) {
                        Some(edit) => match client.apply_edit(edit).await {
                            Ok(applied) if applied.applied => {}
                            _ => {
                                message = Some((
                                    format!("pi: helix rejected the edit of {}", target.uri().path()),
                                    MessageType::WARNING,
                                ))
                            }
                        },
                        None => {
                            message = Some((
                                format!("pi: nothing to apply for {}", target.uri().path()),
                                MessageType::WARNING,
                            ))
                        }
                    }
                    if !result.changed.is_empty() {
                        message = Some((
                            format!(
                                "pi changed {} — run :reload-all",
                                result.changed.join(", ")
                            ),
                            MessageType::INFO,
                        ));
                    }
                }
                Err(err) => message = Some((format!("pi: {err}"), MessageType::ERROR)),
            }
            notes_task.abort();

            let _ = progress(
                &client,
                &token,
                WorkDoneProgress::End(WorkDoneProgressEnd {
                    message: message.as_ref().map(|m| m.0.clone()),
                }),
            )
            .await;
            if let Some((text, level)) = message {
                client.show_message(level, text).await;
            }

            state.running.lock().unwrap().remove(&lane_key);
        });

        self.state
            .running
            .lock()
            .unwrap()
            .insert(lane_id, task.abort_handle());
    }

    fn abort_all(&self) {
        for (_, handle) in self.state.running.lock().unwrap().drain() {
            handle.abort();
        }
        let sessions = self.state.sessions.clone();
        tokio::spawn(async move { sessions.abort_all().await });
    }
}

fn build_edit(state: &State, target: &Target, req: &TurnRequest, result: &TurnResult) -> Option<WorkspaceEdit> {
    let uri = target.uri().clone();
    let text = state.docs.get(&uri).map(|d| d.text.clone()).or_else(|| {
        std::fs::read_to_string(uri.to_file_path().ok()?).ok()
    });

    let (range, new_text) = match target {
        Target::Replace { from, to, .. } => {
            let text = text?;
            let end = if (*to as usize) + 1 < text.lines().count() {
                Position { line: to + 1, character: 0 }
            } else {
                let (line, character) = transcript::position(&text, text.len());
                Position { line, character }
            };
            let start = Position { line: *from, character: 0 };
            (Range { start, end }, result.text.clone())
        }
        Target::Lane { .. } => {
            let text = text?;
            let (line, character) = transcript::position(&text, transcript::tail_start(&text));
            let start = Position { line, character };
            let (line, character) = transcript::position(&text, text.len());
            let end = Position { line, character };
            (
                Range { start, end },
                transcript::with_turn(&req.prompt, &result.text),
            )
        }
    };

    let mut changes = HashMap::new();
    changes.insert(uri, vec![TextEdit { range, new_text }]);
    Some(WorkspaceEdit {
        changes: Some(changes),
        ..Default::default()
    })
}

async fn progress(client: &Client, token: &ProgressToken, value: WorkDoneProgress) {
    client
        .send_notification::<tower_lsp::lsp_types::notification::Progress>(ProgressParams {
            token: token.clone(),
            value: ProgressParamsValue::WorkDone(value),
        })
        .await;
}

fn summarise(text: &str) -> String {
    let one_line: String = text.split_whitespace().collect::<Vec<_>>().join(" ");
    match one_line.char_indices().nth(58) {
        Some((i, _)) => format!("{}…", &one_line[..i]),
        None => one_line,
    }
}

fn action(title: String, command: &str, args: Value) -> CodeActionOrCommand {
    CodeActionOrCommand::CodeAction(CodeAction {
        title: title.clone(),
        kind: Some(CodeActionKind::QUICKFIX),
        command: Some(Command {
            title,
            command: command.to_string(),
            arguments: Some(vec![args]),
        }),
        ..Default::default()
    })
}

fn slice_lines(text: &str, from: u32, to: u32) -> String {
    text.lines()
        .skip(from as usize)
        .take(to.saturating_sub(from) as usize + 1)
        .collect::<Vec<_>>()
        .join("\n")
}

#[tower_lsp::async_trait]
impl LanguageServer for Backend {
    async fn initialize(&self, params: InitializeParams) -> RpcResult<InitializeResult> {
        let cfg: Config = params
            .initialization_options
            .clone()
            .and_then(|v| serde_json::from_value(v).ok())
            .unwrap_or_default();

        let root = params
            .root_uri
            .as_ref()
            .and_then(|u| u.to_file_path().ok())
            .or_else(|| {
                params
                    .workspace_folders
                    .as_ref()
                    .and_then(|f| f.first())
                    .and_then(|f| f.uri.to_file_path().ok())
            })
            .unwrap_or_else(|| self.root());

        let lane_id = lane::lane_id(&root, cfg.per_branch);
        self.state
            .sessions
            .configure(root.clone(), cfg.command, cfg.model);
        {
            let mut ctx = self.state.ctx.write().unwrap();
            ctx.root = root;
            ctx.lane = lane_id;
        }
        self.ensure_transcript();

        Ok(InitializeResult {
            capabilities: ServerCapabilities {
                text_document_sync: Some(TextDocumentSyncCapability::Options(
                    TextDocumentSyncOptions {
                        open_close: Some(true),
                        change: Some(TextDocumentSyncKind::FULL),
                        save: Some(TextDocumentSyncSaveOptions::Supported(true)),
                        ..Default::default()
                    },
                )),
                code_action_provider: Some(CodeActionProviderCapability::Options(
                    CodeActionOptions {
                        code_action_kinds: Some(vec![
                            CodeActionKind::QUICKFIX,
                            CodeActionKind::REFACTOR,
                        ]),
                        ..Default::default()
                    },
                )),
                execute_command_provider: Some(ExecuteCommandOptions {
                    commands: vec![APPLY.into(), SEND.into(), ABORT.into()],
                    ..Default::default()
                }),
                ..Default::default()
            },
            server_info: Some(ServerInfo {
                name: "pi-ls".into(),
                version: Some(env!("CARGO_PKG_VERSION").into()),
            }),
        })
    }

    async fn initialized(&self, _: InitializedParams) {
        self.ensure_transcript();
    }

    async fn shutdown(&self) -> RpcResult<()> {
        self.abort_all();
        Ok(())
    }

    async fn did_open(&self, params: DidOpenTextDocumentParams) {
        self.state.docs.insert(
            params.text_document.uri,
            Doc {
                text: params.text_document.text,
            },
        );
    }

    async fn did_change(&self, params: DidChangeTextDocumentParams) {
        if let Some(change) = params.content_changes.into_iter().next_back() {
            self.state
                .docs
                .insert(params.text_document.uri, Doc { text: change.text });
        }
    }

    async fn did_close(&self, params: DidCloseTextDocumentParams) {
        self.state.docs.remove(&params.text_document.uri);
    }

    async fn code_action(&self, params: CodeActionParams) -> RpcResult<Option<CodeActionResponse>> {
        let uri = params.text_document.uri.clone();
        let Some(text) = self.text_of(&uri) else {
            return Ok(None);
        };
        let path = uri.to_file_path().ok();
        let from = params.range.start.line;
        let to = params.range.end.line;
        let lane_id = self.lane_id();
        let mut actions = Vec::new();

        if self.is_lane_doc(&uri) {
            let tail = transcript::tail(&text).to_string();
            if tail.is_empty() {
                return Ok(Some(vec![action(
                    "pi: send — type your turn below the last line first".into(),
                    ABORT,
                    json!({}),
                )]));
            }
            actions.push(action(
                format!("pi: send — {}", summarise(&tail)),
                SEND,
                json!({ "lane": lane_id, "prompt": tail, "file": path }),
            ));
            return Ok(Some(actions));
        }

        let lines: Vec<&str> = text.lines().collect();
        let instruction = transcript::instruction_above(&lines, from, COMMENT_TOKENS);
        let selection = slice_lines(&text, from, to);

        if let Some(instruction) = &instruction {
            actions.push(action(
                format!("pi: apply comment — {}", summarise(instruction)),
                APPLY,
                json!({
                    "lane": lane_id,
                    "prompt": instruction,
                    "file": path,
                    "from": from,
                    "to": to,
                    "selection": selection,
                    "transform": true,
                }),
            ));
        }

        actions.push(action(
            "pi: rewrite selection".into(),
            APPLY,
            json!({
                "lane": lane_id,
                "prompt": REWRITE_PROMPT,
                "file": path,
                "from": from,
                "to": to,
                "selection": selection,
                "transform": true,
            }),
        ));

        actions.push(action(
            "pi: explain selection".into(),
            SEND,
            json!({
                "lane": lane_id,
                "prompt": EXPLAIN_PROMPT,
                "file": path,
                "from": from,
                "to": to,
                "selection": selection,
            }),
        ));

        if let Some(diag) = params.context.diagnostics.first() {
            actions.push(action(
                format!("pi: fix — {}", summarise(&diag.message)),
                APPLY,
                json!({
                    "lane": lane_id,
                    "prompt": format!(
                        "Fix this diagnostic: {}. Output only the replacement, no prose, no fences.",
                        diag.message
                    ),
                    "file": path,
                    "from": from,
                    "to": to,
                    "selection": selection,
                    "transform": true,
                }),
            ));
        }

        Ok(Some(actions))
    }

    async fn execute_command(&self, params: ExecuteCommandParams) -> RpcResult<Option<Value>> {
        if params.command == ABORT {
            self.abort_all();
            return Ok(None);
        }
        if params.command != APPLY && params.command != SEND {
            return Ok(None);
        }
        let Some(arg) = params.arguments.first().cloned() else {
            return Ok(None);
        };
        let Ok(req) = serde_json::from_value::<TurnRequest>(arg) else {
            return Ok(None);
        };

        let target = if req.transform {
            let uri = req
                .file
                .as_ref()
                .and_then(|p| Url::from_file_path(p).ok())
                .unwrap_or_else(|| self.lane_uri());
            Target::Replace {
                uri,
                from: req.from.unwrap_or(0),
                to: req.to.unwrap_or(0),
            }
        } else {
            Target::Lane {
                uri: self.lane_uri(),
            }
        };

        let kind = if params.command == APPLY { APPLY } else { SEND };
        self.spawn_turn(kind, req, target);

        Ok(None)
    }
}
