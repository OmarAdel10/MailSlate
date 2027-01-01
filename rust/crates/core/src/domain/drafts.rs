//! Draft domain: save, load, list, and delete message drafts through
//! the outbox (ARCHITECTURE §1: daemon owns all writes; the GUI never
//! touches the DB). Drafts are outbox entries of kind `save_draft`
//! whose `payload_json` carries the composed message (PRD F5.4).

use serde_json::{Value, json};
use std::sync::mpsc;

use crate::infra::db::writer::{WriteError, WriteOp, WriterActor};
use rusqlite::OptionalExtension;

/// One stored draft: everything the composer needs to resume.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Draft {
    pub id: i64,
    pub account_id: i64,
    pub subject: String,
    pub body: String,
    pub to: Vec<String>,
    pub cc: Vec<String>,
    pub bcc: Vec<String>,
    pub created_at: i64,
    pub updated_at: i64,
}

/// Lightweight list entry for the drafts sidebar row.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DraftSummary {
    pub id: i64,
    pub account_id: i64,
    pub subject: String,
    pub updated_at: i64,
}

/// Input for [`save_draft`]: the composed message as the user left it.
#[derive(Debug, Clone)]
pub struct DraftPayload {
    pub account_id: i64,
    pub subject: String,
    pub body: String,
    pub to: Vec<String>,
    pub cc: Vec<String>,
    pub bcc: Vec<String>,
}

/// Draft domain error.
#[derive(Debug, thiserror::Error)]
pub enum DraftError {
    #[error("writer failed: {0}")]
    Writer(#[from] WriteError),
    #[error("database error: {0}")]
    Db(#[from] rusqlite::Error),
    #[error("draft not found: {0}")]
    NotFound(i64),
    #[error("draft payload is malformed: {0}")]
    Malformed(String),
}

/// Pushes a draft as an outbox `save_draft` op and returns the
/// outbox row id. When `draft_id` is `Some`, the update is scoped to
/// that existing row: the writer transaction verifies the row's
/// `account_id` matches `payload.account_id` (IDOR guard) and rejects
/// mismatches with a negative id. The id is claimed inside the
/// WriterActor's transaction (atomic with the insert), so no
/// read-after-write across connections is needed and the returned id
/// always matches the stored row. Durable on return.
pub fn save_draft(
    writer: &WriterActor,
    payload: &DraftPayload,
    draft_id: Option<i64>,
) -> Result<i64, DraftError> {
    let (id_tx, id_rx) = mpsc::channel();
    writer.enqueue(WriteOp::OutboxPush {
        account_id: payload.account_id,
        kind: "save_draft".to_string(),
        payload_json: serde_json::to_string(&json!({
            "account_id": payload.account_id,
            "subject": payload.subject,
            "body": payload.body,
            "to": payload.to,
            "cc": payload.cc,
            "bcc": payload.bcc,
        }))
        .map_err(|err| DraftError::Malformed(err.to_string()))?,
        target_message_id: None,
        target_thread_id: None,
        id: draft_id,
        idempotency_key: None,
        id_tx: Some(id_tx),
    })?;
    writer.flush()?;
    let id = id_rx
        .recv()
        .map_err(|_| DraftError::Writer(WriteError::Closed))?;
    if id < 0 {
        return Err(DraftError::Writer(WriteError::Failed(format!(
            "save_draft rejected for draft_id={draft_id:?} account_id={} (ownership mismatch or missing draft)",
            payload.account_id
        ))));
    }
    Ok(id)
}

/// Pushes a composer draft as an outbox `send` op and returns the
/// outbox row id. ST4's outbox drainer picks up `send` ops and sends
/// via SMTP. When `draft_id` is `Some`, `target_message_id` references
/// that draft row so the drainer can resume its content. Durable on
/// return.
pub fn send_draft(
    writer: &WriterActor,
    payload: &DraftPayload,
    draft_id: Option<i64>,
    idempotency_key: Option<String>,
) -> Result<i64, DraftError> {
    let (id_tx, id_rx) = mpsc::channel();
    writer.enqueue(WriteOp::OutboxPush {
        account_id: payload.account_id,
        kind: "send".to_string(),
        payload_json: serde_json::to_string(&json!({
            "account_id": payload.account_id,
            "subject": payload.subject,
            "body": payload.body,
            "to": payload.to,
            "cc": payload.cc,
            "bcc": payload.bcc,
        }))
        .map_err(|err| DraftError::Malformed(err.to_string()))?,
        target_message_id: draft_id,
        target_thread_id: None,
        id: None,
        idempotency_key,
        id_tx: Some(id_tx),
    })?;
    writer.flush()?;
    let id = id_rx
        .recv()
        .map_err(|_| DraftError::Writer(WriteError::Closed))?;
    if id < 0 {
        return Err(DraftError::Writer(WriteError::Failed(format!(
            "send_draft rejected for account_id={} (writer failure)",
            payload.account_id
        ))));
    }
    Ok(id)
}

/// Lists drafts for `account_id`, newest first (by outbox id).
pub fn list_drafts(
    conn: &rusqlite::Connection,
    account_id: i64,
) -> rusqlite::Result<Vec<DraftSummary>> {
    let mut stmt = conn.prepare(
        "SELECT id, created_at, payload_json
         FROM outbox
         WHERE account_id = ?1 AND kind = 'save_draft'
         ORDER BY id DESC",
    )?;
    let rows = stmt.query_map(rusqlite::params![account_id], |row| {
        let id: i64 = row.get(0)?;
        let updated_at: i64 = row.get(1)?;
        let payload_str: String = row.get(2)?;
        let payload: Value = serde_json::from_str(&payload_str).map_err(|e| {
            rusqlite::Error::FromSqlConversionFailure(0, rusqlite::types::Type::Text, Box::new(e))
        })?;
        Ok(DraftSummary {
            id,
            account_id,
            subject: payload
                .get("subject")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string(),
            updated_at,
        })
    })?;
    rows.collect()
}

/// Loads one draft by id for `account_id`, or None when it does not
/// exist. Ownership is enforced by `account_id` so callers cannot
/// read another account's draft (IDOR guard).
pub fn load_draft(
    conn: &rusqlite::Connection,
    account_id: i64,
    id: i64,
) -> rusqlite::Result<Option<Draft>> {
    let row = conn
        .prepare(
            "SELECT account_id, created_at, payload_json
             FROM outbox
             WHERE id = ?2 AND kind = 'save_draft' AND account_id = ?1",
        )?
        .query_row(rusqlite::params![account_id, id], |row| {
            let account_id: i64 = row.get(0)?;
            let created_at: i64 = row.get(1)?;
            let payload_str: String = row.get(2)?;
            let payload: Value = serde_json::from_str(&payload_str).map_err(|e| {
                rusqlite::Error::FromSqlConversionFailure(
                    0,
                    rusqlite::types::Type::Text,
                    Box::new(e),
                )
            })?;
            Ok((account_id, created_at, payload))
        })
        .optional()?;

    let Some((account_id, created_at, payload)) = row else {
        return Ok(None);
    };

    let get_strings = |key: &str| {
        payload
            .get(key)
            .and_then(Value::as_array)
            .map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str().map(str::to_string))
                    .collect()
            })
            .unwrap_or_default()
    };

    Ok(Some(Draft {
        id,
        account_id,
        subject: payload
            .get("subject")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string(),
        body: payload
            .get("body")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string(),
        to: get_strings("to"),
        cc: get_strings("cc"),
        bcc: get_strings("bcc"),
        created_at,
        updated_at: created_at,
    }))
}

/// Deletes one draft by id for `account_id`. The ownership check and
/// delete run atomically inside the writer transaction
/// (`DELETE ... WHERE id = ? AND account_id = ? AND kind = 'save_draft'`),
/// so there is no TOCTOU gap between the existence check and the delete.
/// Returns [`DraftError::NotFound`] when absent or when the id belongs
/// to a different account.
pub fn delete_draft(writer: &WriterActor, account_id: i64, id: i64) -> Result<(), DraftError> {
    let (id_tx, id_rx): (mpsc::Sender<i64>, mpsc::Receiver<i64>) = mpsc::channel();
    writer.enqueue(WriteOp::OutboxDelete {
        id,
        account_id,
        id_tx: Some(id_tx),
    })?;
    writer.flush()?;
    let deleted = id_rx
        .recv()
        .map_err(|_| DraftError::Writer(WriteError::Closed))?;
    if deleted < 1 {
        return Err(DraftError::NotFound(id));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::infra::db::{DB_FILE_NAME, migrations, open_readonly, open_rw};
    use tempfile::tempdir;

    fn migrated_dir() -> tempfile::TempDir {
        let dir = tempdir().expect("tempdir");
        let path = dir.path().join(DB_FILE_NAME);
        let mut conn = open_rw(&path).expect("open");
        migrations::run(&mut conn).expect("migrate");
        // Seed an account so outbox FK constraints are satisfied.
        conn.execute(
            "INSERT INTO accounts(
                id, display_name, email, provider, imap_host, imap_port,
                imap_security, smtp_host, smtp_port, smtp_security,
                auth_type, created_at
             ) VALUES (?1, 'Seed', 'seed@example.com', 'imap',
                'imap.example.com', 993, 'tls',
                'smtp.example.com', 465, 'tls', 'password', 0)",
            [1],
        )
        .expect("seed account");
        drop(conn);
        dir
    }

    #[test]
    fn save_then_load_round_trip() {
        let dir = migrated_dir();
        let db_path = dir.path().join(DB_FILE_NAME);
        let writer = WriterActor::spawn(db_path.as_path());
        let conn = open_readonly(&db_path).expect("open");

        let id = save_draft(
            &writer,
            &DraftPayload {
                account_id: 1,
                subject: "Hello".to_string(),
                body: "Body text".to_string(),
                to: vec!["alice@example.com".to_string()],
                cc: vec!["bob@example.com".to_string()],
                bcc: vec![],
            },
            None,
        )
        .expect("save draft");

        let loaded = load_draft(&conn, 1, id)
            .expect("load draft")
            .expect("draft exists");
        assert_eq!(loaded.subject, "Hello");
        assert_eq!(loaded.body, "Body text");
        assert_eq!(loaded.to, vec!["alice@example.com"]);
        assert_eq!(loaded.cc, vec!["bob@example.com"]);
        assert_eq!(loaded.bcc, Vec::<String>::new());
    }

    #[test]
    fn list_drafts_newest_first() {
        let dir = migrated_dir();
        let db_path = dir.path().join(DB_FILE_NAME);
        let writer = WriterActor::spawn(db_path.as_path());
        let conn = open_readonly(&db_path).expect("open");

        save_draft(
            &writer,
            &DraftPayload {
                account_id: 1,
                subject: "First".to_string(),
                body: "a".to_string(),
                to: vec![],
                cc: vec![],
                bcc: vec![],
            },
            None,
        )
        .expect("save 1");
        save_draft(
            &writer,
            &DraftPayload {
                account_id: 1,
                subject: "Second".to_string(),
                body: "b".to_string(),
                to: vec![],
                cc: vec![],
                bcc: vec![],
            },
            None,
        )
        .expect("save 2");

        let drafts = list_drafts(&conn, 1).expect("list drafts");
        assert_eq!(drafts.len(), 2);
        assert_eq!(drafts[0].subject, "Second");
        assert_eq!(drafts[1].subject, "First");
    }

    #[test]
    fn delete_draft_removes_row() {
        let dir = migrated_dir();
        let db_path = dir.path().join(DB_FILE_NAME);
        let writer = WriterActor::spawn(db_path.as_path());
        let conn = open_readonly(&db_path).expect("open");

        let id = save_draft(
            &writer,
            &DraftPayload {
                account_id: 1,
                subject: "To delete".to_string(),
                body: "x".to_string(),
                to: vec![],
                cc: vec![],
                bcc: vec![],
            },
            None,
        )
        .expect("save draft");

        delete_draft(&writer, 1, id).expect("delete draft");
        assert!(
            load_draft(&conn, 1, id)
                .expect("load after delete")
                .is_none()
        );
    }

    #[test]
    fn delete_missing_draft_errors() {
        let dir = migrated_dir();
        let db_path = dir.path().join(DB_FILE_NAME);
        let writer = WriterActor::spawn(db_path.as_path());
        let _conn = open_readonly(&db_path).expect("open");
        assert!(delete_draft(&writer, 1, 999).is_err());
    }

    #[test]
    fn load_draft_rejects_wrong_account() {
        let dir = migrated_dir();
        let db_path = dir.path().join(DB_FILE_NAME);
        let writer = WriterActor::spawn(db_path.as_path());
        let conn = open_readonly(&db_path).expect("open");

        let id = save_draft(
            &writer,
            &DraftPayload {
                account_id: 1,
                subject: "Private".to_string(),
                body: "x".to_string(),
                to: vec![],
                cc: vec![],
                bcc: vec![],
            },
            None,
        )
        .expect("save draft");

        // Account 2 must not see account 1's draft (IDOR guard).
        assert!(load_draft(&conn, 2, id).expect("load draft").is_none());
        assert!(delete_draft(&writer, 2, id).is_err());
        // Account 1 can still load/delete its own draft.
        assert!(load_draft(&conn, 1, id).expect("load draft").is_some());
        delete_draft(&writer, 1, id).expect("delete draft");
        assert!(
            load_draft(&conn, 1, id)
                .expect("load after delete")
                .is_none()
        );
    }

    /// C1: save_draft(Some) re-saves an existing draft in place — no PK
    /// conflict, no duplicate row, same id returned.
    #[test]
    fn save_draft_re_saves_existing_draft_in_place() {
        let dir = migrated_dir();
        let db_path = dir.path().join(DB_FILE_NAME);
        let writer = WriterActor::spawn(db_path.as_path());
        let conn = open_readonly(&db_path).expect("open");

        let id = save_draft(
            &writer,
            &DraftPayload {
                account_id: 1,
                subject: "Original".to_string(),
                body: "Original body".to_string(),
                to: vec!["alice@example.com".to_string()],
                cc: vec![],
                bcc: vec![],
            },
            None,
        )
        .expect("save draft");

        // Re-save the same draft with different content.
        let id2 = save_draft(
            &writer,
            &DraftPayload {
                account_id: 1,
                subject: "Updated".to_string(),
                body: "Updated body".to_string(),
                to: vec!["bob@example.com".to_string()],
                cc: vec![],
                bcc: vec![],
            },
            Some(id),
        )
        .expect("re-save draft");
        assert_eq!(id2, id, "re-save must return the same id");

        let loaded = load_draft(&conn, 1, id)
            .expect("load draft")
            .expect("draft exists");
        assert_eq!(loaded.subject, "Updated");
        assert_eq!(loaded.body, "Updated body");
        assert_eq!(loaded.to, vec!["bob@example.com"]);

        // Only one row exists (no duplicate from PK conflict).
        let count: i64 = conn
            .query_row("SELECT COUNT(*) FROM outbox WHERE id = ?1", [id], |row| {
                row.get(0)
            })
            .expect("count rows");
        assert_eq!(count, 1, "no duplicate outbox row after re-save");
    }

    /// C1: save_draft(Some) rejects ownership mismatch — id channel gets -1.
    #[test]
    fn save_draft_rejects_ownership_mismatch() {
        let dir = migrated_dir();
        let db_path = dir.path().join(DB_FILE_NAME);
        let writer = WriterActor::spawn(db_path.as_path());
        let conn = open_readonly(&db_path).expect("open");

        // Seed a second account.
        let mut conn2 = open_rw(&db_path).expect("open rw");
        conn2
            .execute(
                "INSERT INTO accounts(
                id, display_name, email, provider, imap_host, imap_port,
                imap_security, smtp_host, smtp_port, smtp_security,
                auth_type, created_at
             ) VALUES (?1, 'Two', 'two@example.com', 'imap',
                'imap.example.com', 993, 'tls',
                'smtp.example.com', 465, 'tls', 'password', 0)",
                [2],
            )
            .expect("seed account 2");
        drop(conn2);

        let id = save_draft(
            &writer,
            &DraftPayload {
                account_id: 1,
                subject: "Owned by 1".to_string(),
                body: "x".to_string(),
                to: vec![],
                cc: vec![],
                bcc: vec![],
            },
            None,
        )
        .expect("save draft as account 1");

        // Account 2 must not be able to re-save account 1's draft.
        let result = save_draft(
            &writer,
            &DraftPayload {
                account_id: 2,
                subject: "Hijacked".to_string(),
                body: "y".to_string(),
                to: vec![],
                cc: vec![],
                bcc: vec![],
            },
            Some(id),
        );
        assert!(result.is_err(), "ownership mismatch must be rejected");

        // Draft unchanged under account 1.
        let loaded = load_draft(&conn, 1, id)
            .expect("load draft")
            .expect("draft exists");
        assert_eq!(loaded.subject, "Owned by 1");
    }

    /// C2: send_draft queues a `send` outbox op and returns the row id.
    #[test]
    fn send_draft_queues_send_op() {
        let dir = migrated_dir();
        let db_path = dir.path().join(DB_FILE_NAME);
        let writer = WriterActor::spawn(db_path.as_path());
        let conn = open_readonly(&db_path).expect("open");

        let id = send_draft(
            &writer,
            &DraftPayload {
                account_id: 1,
                subject: "Send me".to_string(),
                body: "Body".to_string(),
                to: vec!["alice@example.com".to_string()],
                cc: vec![],
                bcc: vec![],
            },
            None,
            None,
        )
        .expect("send draft");

        assert!(id > 0, "send_draft must return a positive id");

        // Verify the outbox row is a `send` op.
        let kind: String = conn
            .query_row("SELECT kind FROM outbox WHERE id = ?1", [id], |row| {
                row.get(0)
            })
            .expect("query kind");
        assert_eq!(kind, "send", "outbox op kind must be 'send'");

        let target: Option<i64> = conn
            .query_row(
                "SELECT target_message_id FROM outbox WHERE id = ?1",
                [id],
                |row| row.get(0),
            )
            .ok()
            .flatten();
        assert_eq!(
            target, None,
            "send with draft_id=None has no target_message_id"
        );
    }

    /// C2: send_draft with draft_id sets target_message_id.
    #[test]
    fn send_draft_with_draft_id_sets_target_message_id() {
        let dir = migrated_dir();
        let db_path = dir.path().join(DB_FILE_NAME);
        let writer = WriterActor::spawn(db_path.as_path());
        let conn = open_readonly(&db_path).expect("open");

        // First save a draft to reference.
        let draft_id = save_draft(
            &writer,
            &DraftPayload {
                account_id: 1,
                subject: "Draft to send".to_string(),
                body: "Body".to_string(),
                to: vec![],
                cc: vec![],
                bcc: vec![],
            },
            None,
        )
        .expect("save draft");

        let id = send_draft(
            &writer,
            &DraftPayload {
                account_id: 1,
                subject: "Send me".to_string(),
                body: "Body".to_string(),
                to: vec!["alice@example.com".to_string()],
                cc: vec![],
                bcc: vec![],
            },
            Some(draft_id),
            None,
        )
        .expect("send draft");

        let target: Option<i64> = conn
            .query_row(
                "SELECT target_message_id FROM outbox WHERE id = ?1",
                [id],
                |row| row.get(0),
            )
            .expect("query target");
        assert_eq!(
            target,
            Some(draft_id),
            "target_message_id must reference the draft"
        );
    }

    /// C2: send_draft with idempotency key dedups — second call returns same id.
    #[test]
    fn send_draft_idempotency_key_dedups() {
        let dir = migrated_dir();
        let db_path = dir.path().join(DB_FILE_NAME);
        let writer = WriterActor::spawn(db_path.as_path());
        let conn = open_readonly(&db_path).expect("open");

        let key = "test-idempotency-key-1".to_string();

        let id1 = send_draft(
            &writer,
            &DraftPayload {
                account_id: 1,
                subject: "Send me".to_string(),
                body: "Body".to_string(),
                to: vec![],
                cc: vec![],
                bcc: vec![],
            },
            None,
            Some(key.clone()),
        )
        .expect("send draft 1");

        let id2 = send_draft(
            &writer,
            &DraftPayload {
                account_id: 1,
                subject: "Different subject".to_string(),
                body: "Different body".to_string(),
                to: vec![],
                cc: vec![],
                bcc: vec![],
            },
            None,
            Some(key),
        )
        .expect("send draft 2");

        assert_eq!(id1, id2, "idempotency key must dedup to same id");

        // Only one `send` row exists.
        let count: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM outbox WHERE kind = 'send'",
                [],
                |row| row.get(0),
            )
            .expect("count send rows");
        assert_eq!(count, 1, "no duplicate send row from idempotency dedup");
    }

    /// C2: send_draft with draft_id verifies ownership — wrong account rejected.
    #[test]
    fn send_draft_rejects_foreign_draft_id() {
        let dir = migrated_dir();
        let db_path = dir.path().join(DB_FILE_NAME);
        let writer = WriterActor::spawn(db_path.as_path());
        let _conn = open_readonly(&db_path).expect("open");

        // Save a draft under account 1.
        let draft_id = save_draft(
            &writer,
            &DraftPayload {
                account_id: 1,
                subject: "Owned by 1".to_string(),
                body: "x".to_string(),
                to: vec![],
                cc: vec![],
                bcc: vec![],
            },
            None,
        )
        .expect("save draft as account 1");

        // Account 2 must not be able to send account 1's draft.
        let result = send_draft(
            &writer,
            &DraftPayload {
                account_id: 2,
                subject: "Hijacked send".to_string(),
                body: "y".to_string(),
                to: vec![],
                cc: vec![],
                bcc: vec![],
            },
            Some(draft_id),
            None,
        );
        assert!(result.is_err(), "foreign draft_id must be rejected");
    }
}
