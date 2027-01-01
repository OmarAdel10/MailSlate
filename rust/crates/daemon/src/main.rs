//! MailSlate sync daemon (headless).
//!
//! Owns all mail state: the SQLite writer, per-account sync engines, the
//! OAuth token lifecycle, the outbox drain, and OS notifications.
//! Autostarted at login or spawned on demand by the GUI; it talks to the
//! GUI over the `mailslate-protocol` IPC (ARCHITECTURE.md §2, §5).

mod dispatch;
mod logging;

/// Creates `path` and restricts it to this user (0700): the data dir
/// holds the plaintext-by-design mail database (ADR 9) and the logs dir
/// rotated mail contents, so other local accounts must not read them
/// even where the home dir permits traversal. Non-unix platforms keep
/// the platform defaults.
#[cfg(unix)]
fn secure_dir(path: &std::path::Path) -> std::io::Result<()> {
    use std::os::unix::fs::PermissionsExt;
    std::fs::create_dir_all(path)?;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700))?;
    Ok(())
}

#[cfg(not(unix))]
fn secure_dir(path: &std::path::Path) -> std::io::Result<()> {
    std::fs::create_dir_all(path)
}

#[cfg(all(test, unix))]
mod secure_dir_tests {
    use super::secure_dir;

    #[test]
    fn secure_dir_restricts_to_the_owner() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let target = dir.path().join("mailslate-data");
        secure_dir(&target).unwrap();
        let mode = std::fs::metadata(&target).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o700);
    }
}
mod server;

use std::process::ExitCode;

#[cfg(unix)]
use mailslate_core::infra::{db, paths};

use crate::server::ServerError;

/// Command line surface of the daemon.
enum Command {
    /// Run the IPC server.
    Run,
    /// Print the version.
    Version,
    /// Print usage.
    Help,
}

fn parse_args(args: &[String]) -> Command {
    match args.first().map(String::as_str) {
        Some("--version" | "-V") => Command::Version,
        Some("--help" | "-h") => Command::Help,
        _ => Command::Run,
    }
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match parse_args(&args) {
        Command::Version => {
            println!("mailslate-daemon {}", env!("CARGO_PKG_VERSION"));
            ExitCode::SUCCESS
        }
        Command::Help => {
            println!("Usage: mailslate-daemon [--version] [--help]");
            ExitCode::SUCCESS
        }
        Command::Run => match run() {
            Ok(()) => ExitCode::SUCCESS,
            Err(ServerError::AlreadyRunning) => {
                println!("mailslate-daemon: another instance is already running");
                ExitCode::SUCCESS
            }
            Err(err) => {
                eprintln!("mailslate-daemon: {err}");
                ExitCode::FAILURE
            }
        },
    }
}

#[cfg(unix)]
fn run() -> Result<(), ServerError> {
    let data_dir = paths::data_dir();
    secure_dir(&data_dir)?;
    let _logs = logging::init(&paths::logs_dir())?;

    let db_path = paths::db_path();
    let mut conn = db::open_rw(&db_path)?;
    let schema = db::migrations::run(&mut conn)?;
    db::assert_fts5()?;
    // Resume the account id counter before any request can create
    // an account: a fresh process would otherwise start handing out
    // ids that collide with rows from the previous run.
    mailslate_core::domain::accounts::resume_next_id(&conn)?;
    drop(conn); // the writer actor owns the rw connection from here on
    tracing::info!(schema, "database ready");

    let keystore: std::sync::Arc<dyn mailslate_core::infra::keyring::KeyStore> =
        std::sync::Arc::new(mailslate_core::infra::keyring::OsKeyStore::for_data_dir(
            &data_dir,
        ));
    let writer = std::sync::Arc::new(db::writer::WriterActor::spawn_with_error_hook(
        &db_path,
        |error| tracing::warn!(error, "writer operation failed and was skipped"),
    ));
    let ctx = std::sync::Arc::new(crate::dispatch::DispatchCtx {
        writer,
        keystore,
        reader: std::sync::Arc::new(db::pool::ReadPool::open(&db_path)?),
        db_path: db_path.clone(),
        bus: mailslate_core::domain::events::EventBus::new(),
        oauth: std::sync::Arc::new(std::sync::Mutex::new(None)),
        token_poster: std::sync::Arc::new(mailslate_core::infra::oauth::grant::HttpTokenEndpoint),
        oauth_deadline: std::time::Duration::from_secs(300),
        sync: std::sync::Arc::new(std::sync::Mutex::new(std::collections::HashMap::new())),
        draft_rate_limiter: std::sync::Arc::new(crate::dispatch::DraftRateLimiter::new()),
    });

    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()?;
    runtime.block_on(async {
        // One sync actor per configured account; failures inside the
        // actor publish account_status and stop the task — the daemon
        // keeps serving IPC regardless.
        {
            let connections = {
                let conn = ctx
                    .reader
                    .acquire()
                    .map_err(|err| ServerError::Io(std::io::Error::other(err.to_string())))?;
                mailslate_core::domain::accounts::get_account_connections(&conn)
                    .map_err(|err| ServerError::Io(std::io::Error::other(err.to_string())))?
            };
            for account in connections {
                let handle = mailslate_core::domain::sync::actor::spawn_actor(
                    mailslate_core::domain::sync::actor::AccountConfig {
                        id: account.id,
                        email: account.email,
                        imap_host: account.imap_host,
                        imap_port: account.imap_port,
                        imap_security: account.imap_security,
                        auth_type: account.auth_type,
                        provider: account.provider,
                    },
                    std::sync::Arc::clone(&ctx.keystore),
                    std::sync::Arc::clone(&ctx.writer),
                    std::sync::Arc::clone(&ctx.bus),
                    std::sync::Arc::clone(&ctx.token_poster),
                );
                ctx.sync
                    .lock()
                    .expect("sync handle lock")
                    .insert(account.id, handle);
            }
        }
        server::run(paths::socket_path(), paths::pid_file(), ctx).await
    })
}

#[cfg(not(unix))]
fn run() -> Result<(), ServerError> {
    Err(ServerError::UnsupportedPlatform)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(items: &[&str]) -> Vec<String> {
        items.iter().map(|item| item.to_string()).collect()
    }

    #[test]
    fn parses_version_flag() {
        assert!(matches!(
            parse_args(&args(&["--version"])),
            Command::Version
        ));
    }

    #[test]
    fn parses_short_version_flag() {
        assert!(matches!(parse_args(&args(&["-V"])), Command::Version));
    }

    #[test]
    fn parses_help_flags() {
        assert!(matches!(parse_args(&args(&["--help"])), Command::Help));
        assert!(matches!(parse_args(&args(&["-h"])), Command::Help));
    }

    #[test]
    fn defaults_to_run() {
        assert!(matches!(parse_args(&args(&[])), Command::Run));
    }

    #[test]
    fn unknown_first_arg_runs() {
        assert!(matches!(parse_args(&args(&["--bogus"])), Command::Run));
    }

    #[test]
    fn extra_args_are_ignored_after_the_first() {
        assert!(matches!(
            parse_args(&args(&["--version", "extra"])),
            Command::Version
        ));
    }

    #[test]
    fn flag_after_positional_is_ignored() {
        assert!(matches!(
            parse_args(&args(&["something", "--version"])),
            Command::Run
        ));
    }
}
