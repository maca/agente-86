//! Drives `turn::run` against scripted `pi --mode rpc` stand-ins.

use std::path::PathBuf;

use pi_ls::turn::{run, Sessions, TurnRequest};

fn sessions(command: &str, tag: &str) -> Sessions {
    let base = std::env::temp_dir().join(format!("pi-ls-test-{}", std::process::id()));
    std::env::set_var("PI_LS_STATE_DIR", base.join(tag));
    let root = base.join(format!("root-{tag}"));
    std::fs::create_dir_all(&root).unwrap();
    let sessions = Sessions::new(root.clone());
    sessions.configure(root, Some(command.to_string()), None);
    sessions
}

fn request(lane: &str) -> TurnRequest {
    TurnRequest {
        lane: lane.into(),
        prompt: "hi".into(),
        file: None,
        from: None,
        to: None,
        selection: None,
        transform: false,
    }
}

#[tokio::test]
async fn turn_completes_against_fake_pi() {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_pi.py");
    let sessions = sessions(fake, "ok");
    let (notes, mut notes_rx) = tokio::sync::mpsc::unbounded_channel();

    let result = run(&sessions, &request("hx-test-ok"), Some(notes))
        .await
        .expect("turn should succeed");

    assert_eq!(result.text, "fake answer");
    assert_eq!(notes_rx.try_recv().unwrap(), "running bash");
}

#[tokio::test]
async fn dead_pi_fails_the_turn() {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_pi_dies.py");
    let sessions = sessions(fake, "dies");

    let err = run(&sessions, &request("hx-test-dies"), None)
        .await
        .expect_err("a dead pi must fail the turn, not hang");

    assert!(
        err.to_string().contains("pi"),
        "unexpected error: {err:#}"
    );
}

#[tokio::test]
async fn busy_lane_rejects_a_second_turn() {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_pi.py");
    let sessions = sessions(fake, "busy");
    let lane = "hx-test-busy";

    let guard = pi_ls::lane::LaneLock::try_acquire(lane).expect("first lock");
    let err = run(&sessions, &request(lane), None)
        .await
        .expect_err("a held lane lock must reject the turn");
    assert!(err.to_string().contains("busy"), "unexpected: {err:#}");
    drop(guard);

    let result = run(&sessions, &request(lane), None).await;
    assert!(result.is_ok(), "after release the lane works: {result:?}");
}
