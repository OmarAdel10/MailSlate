//! Drafts API: save, load, list, and delete composer drafts through the
//! daemon's outbox (PRD F5.4).
//!
//! Every call opens a fresh IPC connection, asks the daemon to run the
//! operation, and maps the wire reply onto typed values.

use mailslate_core::infra::{ipc::Client, paths};

use serde_json::Value;

use super::system::DaemonError;

/// Connects to the daemon for the default data directory.
async fn connect() -> Result<Client, DaemonError> {
    Client::connect_or_spawn(&paths::data_dir())
        .await
        .map_err(DaemonError::from)
}

/// Saves a composer draft as an outbox `save_draft` op; replies with the
/// outbox row id so the composer can resume it later (PRD F5.4).
/// When `draft_id` is `Some`, the update is scoped to that existing row
/// and the writer verifies ownership (IDOR guard).
pub async fn save_draft(
    account_id: i64,
    subject: String,
    body: String,
    to: Vec<String>,
    cc: Vec<String>,
    bcc: Vec<String>,
    draft_id: Option<i64>,
) -> Result<i64, DaemonError> {
    let mut client = connect().await?;
    let reply = client
        .save_draft(account_id, &subject, &body, &to, &cc, &bcc, draft_id)
        .await
        .map_err(DaemonError::from)?;
    reply
        .get("id")
        .and_then(Value::as_i64)
        .ok_or_else(|| internal("save_draft reply carries no id"))
}

/// Lists one account's drafts newest-first (PRD F5.4).
pub async fn list_drafts(account_id: i64) -> Result<Vec<DraftSummary>, DaemonError> {
    let mut client = connect().await?;
    let reply = client
        .list_drafts(account_id)
        .await
        .map_err(DaemonError::from)?;
    let items = reply
        .get("drafts")
        .and_then(Value::as_array)
        .ok_or_else(|| internal("list_drafts reply carries no drafts array"))?;
    items
        .iter()
        .map(|item| {
            Ok(DraftSummary {
                id: field_i64(item, "id")?,
                account_id: field_i64(item, "account_id")?,
                subject: field_str(item, "subject")?,
                updated_at: field_i64(item, "updated_at")?,
            })
        })
        .collect()
}

/// Loads one draft by id for `account_id`, or None when it does not
/// exist or is not owned by the account (PRD F5.4).
pub async fn load_draft(account_id: i64, id: i64) -> Result<Option<DraftPayload>, DaemonError> {
    let mut client = connect().await?;
    let reply = client
        .load_draft(account_id, id)
        .await
        .map_err(DaemonError::from)?;
    if reply.as_object().is_none_or(|m| m.is_empty()) {
        return Ok(None);
    }
    Ok(Some(DraftPayload {
        id: field_i64(&reply, "id")?,
        account_id: field_i64(&reply, "account_id")?,
        subject: field_str(&reply, "subject")?,
        body: field_str(&reply, "body")?,
        to: string_array(&reply, "to")?,
        cc: string_array(&reply, "cc")?,
        bcc: string_array(&reply, "bcc")?,
    }))
}

/// Deletes one draft by id for `account_id` (PRD F5.4).
pub async fn delete_draft(account_id: i64, id: i64) -> Result<(), DaemonError> {
    let mut client = connect().await?;
    client
        .delete_draft(account_id, id)
        .await
        .map_err(DaemonError::from)?;
    Ok(())
}

/// Queues a composer draft for sending as an outbox `send` op (PRD F5.6).
/// Returns the outbox row id; ST4's outbox drainer picks it up and sends
/// via SMTP. When `draft_id` is `Some`, the send is scoped to that draft.
#[allow(clippy::too_many_arguments)]
pub async fn send_draft(
    account_id: i64,
    subject: String,
    body: String,
    to: Vec<String>,
    cc: Vec<String>,
    bcc: Vec<String>,
    draft_id: Option<i64>,
    idempotency_key: Option<String>,
) -> Result<i64, DaemonError> {
    let mut client = connect().await?;
    let reply = client
        .send_draft(
            account_id,
            &subject,
            &body,
            &to,
            &cc,
            &bcc,
            draft_id,
            idempotency_key.as_deref(),
        )
        .await
        .map_err(DaemonError::from)?;
    reply
        .get("id")
        .and_then(Value::as_i64)
        .ok_or_else(|| internal("send_draft reply carries no id"))
}

/// One draft payload, as the composer sends and receives it.
#[derive(Debug, Clone)]
pub struct DraftPayload {
    pub id: i64,
    pub account_id: i64,
    pub subject: String,
    pub body: String,
    pub to: Vec<String>,
    pub cc: Vec<String>,
    pub bcc: Vec<String>,
}

/// Lightweight list entry.
#[derive(Debug, Clone)]
pub struct DraftSummary {
    pub id: i64,
    pub account_id: i64,
    pub subject: String,
    pub updated_at: i64,
}

fn field_str(row: &Value, key: &str) -> Result<String, DaemonError> {
    row.get(key)
        .and_then(Value::as_str)
        .map(str::to_string)
        .ok_or_else(|| internal(format!("draft field {key} is malformed")))
}

fn field_i64(row: &Value, key: &str) -> Result<i64, DaemonError> {
    row.get(key)
        .and_then(Value::as_i64)
        .ok_or_else(|| internal(format!("draft field {key} is malformed")))
}

fn string_array(row: &Value, key: &str) -> Result<Vec<String>, DaemonError> {
    let arr = row
        .get(key)
        .and_then(Value::as_array)
        .ok_or_else(|| internal(format!("draft field {key} is malformed")))?;
    let mut out = Vec::with_capacity(arr.len());
    for v in arr {
        match v {
            Value::String(s) => out.push(s.clone()),
            _ => {
                return Err(validation(format!(
                    "draft field {key} must contain only strings"
                )))
            }
        }
    }
    Ok(out)
}

fn validation(message: impl Into<String>) -> DaemonError {
    DaemonError {
        kind: "validation".to_string(),
        message: message.into(),
        retryable: false,
    }
}

fn internal(message: impl Into<String>) -> DaemonError {
    DaemonError {
        kind: "internal".to_string(),
        message: message.into(),
        retryable: false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::system::tests::ENV_LOCK;
    use mailslate_protocol::async_io::{read_json_frame_async, write_json_frame_async};
    use mailslate_protocol::message::{Request, Response};
    use mailslate_protocol::methods;
    use serde_json::json;
    use std::sync::{Arc, Mutex};
    use tokio::net::UnixListener;

    type Recorded = Arc<Mutex<Vec<(String, Value)>>>;

    #[derive(Clone, Copy, PartialEq)]
    enum Behavior {
        Normal,
        MalformedSave,
        MalformedList,
    }

    fn canned(method: &str) -> Value {
        match method {
            methods::SAVE_DRAFT => json!({ "id": 42 }),
            methods::LIST_DRAFTS => json!({ "drafts": [
                { "id": 1, "account_id": 1, "subject": "First", "updated_at": 1 },
                { "id": 2, "account_id": 1, "subject": "Second", "updated_at": 2 },
            ]}),
            methods::LOAD_DRAFT => json!({
                "id": 1,
                "account_id": 1,
                "subject": "Hello",
                "body": "Body text",
                "to": ["alice@example.com"],
                "cc": [],
                "bcc": [],
            }),
            methods::DELETE_DRAFT => json!({ "ok": true }),
            methods::SEND_DRAFT => json!({ "id": 42 }),
            _ => json!({}),
        }
    }

    async fn serve(listener: UnixListener, recorded: Recorded, behavior: Behavior) {
        loop {
            let Ok((mut stream, _)) = listener.accept().await else {
                return;
            };
            let recorded = Arc::clone(&recorded);
            tokio::spawn(async move {
                while let Ok(request) = read_json_frame_async::<_, Request>(&mut stream).await {
                    recorded
                        .lock()
                        .expect("record lock")
                        .push((request.method.clone(), request.params.clone()));
                    let result = match behavior {
                        Behavior::MalformedSave if request.method == methods::SAVE_DRAFT => {
                            json!({ "nope": true })
                        }
                        Behavior::MalformedList if request.method == methods::LIST_DRAFTS => {
                            json!({ "nope": true })
                        }
                        _ => canned(&request.method),
                    };
                    let response = Response::ok(request.id, result);
                    if write_json_frame_async(&mut stream, &response)
                        .await
                        .is_err()
                    {
                        return;
                    }
                }
            });
        }
    }

    struct FakeDaemon {
        _dir: tempfile::TempDir,
        saved_data: Option<std::ffi::OsString>,
        saved_xdg: Option<std::ffi::OsString>,
    }

    impl FakeDaemon {
        fn restore(self) {
            match self.saved_data {
                Some(value) => std::env::set_var("MAILSLATE_DATA_DIR", value),
                None => std::env::remove_var("MAILSLATE_DATA_DIR"),
            }
            match self.saved_xdg {
                Some(value) => std::env::set_var("XDG_RUNTIME_DIR", value),
                None => std::env::remove_var("XDG_RUNTIME_DIR"),
            }
        }
    }

    async fn fake_daemon(recorded: &Recorded, behavior: Behavior) -> FakeDaemon {
        let dir = tempfile::tempdir().expect("tempdir");
        let socket = dir.path().join("daemon.sock");
        let listener = UnixListener::bind(&socket).expect("bind fake daemon");
        let rec = Arc::clone(recorded);
        tokio::spawn(async move {
            serve(listener, rec, behavior).await;
        });
        let saved_data = std::env::var_os("MAILSLATE_DATA_DIR");
        let saved_xdg = std::env::var_os("XDG_RUNTIME_DIR");
        std::env::set_var("MAILSLATE_DATA_DIR", dir.path());
        std::env::remove_var("XDG_RUNTIME_DIR");
        FakeDaemon {
            _dir: dir,
            saved_data,
            saved_xdg,
        }
    }

    #[tokio::test]
    async fn save_draft_returns_id() {
        let _guard = ENV_LOCK.lock().await;
        let recorded = Recorded::default();
        let daemon = fake_daemon(&recorded, Behavior::Normal).await;

        let id = save_draft(
            1,
            "Hi".to_string(),
            "body".to_string(),
            vec![],
            vec![],
            vec![],
            None,
        )
        .await
        .expect("save draft");
        assert_eq!(id, 42);
        let params = recorded_request(&recorded, methods::SAVE_DRAFT);
        assert_eq!(params["account_id"], json!(1));
        assert_eq!(params["subject"], json!("Hi"));

        daemon.restore();
    }

    #[tokio::test]
    async fn list_drafts_returns_entries() {
        let _guard = ENV_LOCK.lock().await;
        let recorded = Recorded::default();
        let daemon = fake_daemon(&recorded, Behavior::Normal).await;

        let drafts = list_drafts(1).await.expect("list drafts");
        assert_eq!(drafts.len(), 2);
        assert_eq!(drafts[0].subject, "First");
        assert_eq!(drafts[1].subject, "Second");

        daemon.restore();
    }

    #[tokio::test]
    async fn load_draft_returns_payload() {
        let _guard = ENV_LOCK.lock().await;
        let recorded = Recorded::default();
        let daemon = fake_daemon(&recorded, Behavior::Normal).await;

        let draft = load_draft(1, 1)
            .await
            .expect("load draft")
            .expect("draft exists");
        assert_eq!(draft.subject, "Hello");
        assert_eq!(draft.body, "Body text");
        assert_eq!(draft.to, vec!["alice@example.com"]);

        daemon.restore();
    }

    #[tokio::test]
    async fn delete_draft_succeeds() {
        let _guard = ENV_LOCK.lock().await;
        let recorded = Recorded::default();
        let daemon = fake_daemon(&recorded, Behavior::Normal).await;

        delete_draft(1, 1).await.expect("delete draft");

        let params = recorded_request(&recorded, methods::DELETE_DRAFT);
        assert_eq!(params["account_id"], json!(1));
        assert_eq!(params["id"], json!(1));

        daemon.restore();
    }

    fn recorded_request(recorded: &Recorded, method: &str) -> Value {
        let requests = recorded.lock().expect("record lock");
        requests
            .iter()
            .find(|(name, _)| name == method)
            .map(|(_, params)| params.clone())
            .unwrap_or_else(|| panic!("no {method} request was recorded"))
    }
}
