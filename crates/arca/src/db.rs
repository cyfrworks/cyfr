// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One connection to the home's file, and the only place that has one.

use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

use rusqlite::backup::{Backup, StepResult};
use rusqlite::config::DbConfig;
use rusqlite::functions::FunctionFlags;
use rusqlite::hooks::{Authorization, Wal};
use rusqlite::wal::CheckpointMode;
use rusqlite::{Connection, ErrorCode, OpenFlags, OptionalExtension as _, Statement, ffi};

use crate::error::StoreError;
use crate::guard::{Mode, Names, SCOPE};
use crate::points::Point;
use crate::store::LONGEST;

/// How long a transaction waits for one of another process.
const PATIENCE: Duration = Duration::from_millis(250);
/// How many steps SQLite takes between two looks at the time, and at the disk.
const STEPS: i32 = 100;
/// How many pages of a copy are made between two looks at whether it goes on.
const COPIED: i32 = 1_000;
/// How much of the file a connection holds in memory, in KiB. What a transaction
/// changed beyond that is in the journal before it commits.
const CACHE_KIB: &str = "-2000";
/// How many prepared statements a connection keeps.
const PREPARED: usize = 128;

/// Each as it is set, and as SQLite says it once it is.
const PRAGMAS: &[(&str, &str, &str)] = &[
    ("journal_mode", "WAL", "wal"),
    ("synchronous", "FULL", "2"),
    ("foreign_keys", "ON", "1"),
    ("trusted_schema", "OFF", "0"),
    ("secure_delete", "ON", "1"),
    ("temp_store", "MEMORY", "2"),
    ("cache_size", CACHE_KIB, CACHE_KIB),
    // SQLite folds nothing by itself: `Engine::fold` does, in its turn.
    ("wal_autocheckpoint", "0", "0"),
];

/// Where a connection's rows are.
#[derive(Debug, Clone, Copy)]
pub(crate) enum Site<'p> {
    /// To write. The file is there.
    File(&'p Path),
    /// To read, and never to write.
    Snapshot(&'p Path),
    /// To read as it lies, while nobody has it open. SQLite makes no file
    /// beside it.
    Still(&'p Path),
    /// Of this connection alone.
    Memory,
}

/// What the callbacks of a connection go by.
struct Wires {
    mode: Mutex<Mode>,
    /// Whose rows the views show.
    scope: Mutex<Option<String>>,
    since: Instant,
    /// In microseconds after `since`, from when the statement that runs is
    /// stopped.
    deadline: AtomicU64,
    /// How many microseconds a statement has from when it begins.
    own: AtomicU64,
    /// In microseconds after `since`, by when a transaction is at its end or
    /// comes to nothing.
    last: AtomicU64,
    /// How many frames the journal had after the last commit.
    frames: AtomicU64,
    /// What stops a statement beside its time.
    full: Mutex<Option<IsFull>>,
}

const NO_DEADLINE: u64 = u64::MAX;

/// Whether the disk has no room for more of what is being written.
pub(crate) type IsFull = Arc<dyn Fn() -> bool + Send + Sync>;

/// Nothing that holds one of these locks calls out of this file.
fn lock<T>(held: &Mutex<T>) -> MutexGuard<'_, T> {
    held.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Wires {
    fn micros(&self) -> u64 {
        u64::try_from(self.since.elapsed().as_micros()).unwrap_or(NO_DEADLINE - 1)
    }
}

pub(crate) struct Db {
    conn: Connection,
    wires: Arc<Wires>,
    pub(crate) names: Arc<Names>,
}

/// `path` as SQLite reads one that says more than where a file is.
fn still(path: &Path) -> String {
    let bytes = path.as_os_str().as_encoded_bytes().iter();
    let path = bytes.map(|byte| match byte {
        b'/' | b'.' | b'-' | b'_' | b'0'..=b'9' | b'A'..=b'Z' | b'a'..=b'z' => {
            char::from(*byte).to_string()
        }
        _ => format!("%{byte:02X}"),
    });
    format!("file:{}?immutable=1", path.collect::<String>())
}

/// Shuts the connection again, however the statement ends.
struct Shutting<'d>(&'d Wires);

impl Drop for Shutting<'_> {
    fn drop(&mut self) {
        *lock(&self.0.mode) = Mode::Shut;
        *lock(&self.0.scope) = None;
    }
}

impl Db {
    /// Copies one SQLite snapshot, including the committed journal, into an
    /// empty private file without folding or changing the source.
    pub(crate) fn backup(
        &self,
        path: &Path,
        mut holds: impl FnMut() -> bool,
    ) -> rusqlite::Result<()> {
        let flags = OpenFlags::SQLITE_OPEN_NO_MUTEX | OpenFlags::SQLITE_OPEN_READ_WRITE;
        let mut to = Connection::open_with_flags(path, flags)?;
        self.under(Mode::Own, None, |from| {
            let copy = Backup::new(from, &mut to)?;
            while holds() {
                match copy.step(COPIED)? {
                    StepResult::Done => return Ok(()),
                    StepResult::More => {}
                    _ => break,
                }
            }
            Err(rusqlite::Error::SqliteFailure(
                ffi::Error::new(ffi::SQLITE_INTERRUPT),
                None,
            ))
        })
    }

    pub(crate) fn open(site: Site<'_>, names: Arc<Names>) -> rusqlite::Result<Self> {
        let flags = OpenFlags::SQLITE_OPEN_NO_MUTEX;
        let mut conn = match site {
            Site::File(path) => {
                Connection::open_with_flags(path, flags | OpenFlags::SQLITE_OPEN_READ_WRITE)
            }
            Site::Snapshot(path) => {
                Connection::open_with_flags(path, flags | OpenFlags::SQLITE_OPEN_READ_ONLY)
            }
            Site::Still(path) => Connection::open_with_flags(
                still(path),
                flags | OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_URI,
            ),
            Site::Memory => Connection::open_in_memory(),
        }?;
        conn.busy_timeout(PATIENCE)?;
        conn.set_prepared_statement_cache_capacity(PREPARED);
        // A name in double quotes that is no column is an error, not text.
        conn.set_db_config(DbConfig::SQLITE_DBCONFIG_DQS_DML, false)?;
        conn.set_db_config(DbConfig::SQLITE_DBCONFIG_DQS_DDL, false)?;
        let kept = match site {
            Site::File(_) | Site::Snapshot(_) => PRAGMAS,
            // Neither has a journal.
            Site::Still(_) | Site::Memory => &PRAGMAS[1..],
        };
        for (pragma, value, answer) in kept {
            conn.pragma_update_and_check(None, pragma, value, |_| Ok(()))
                .optional()?;
            let set = conn
                .pragma_query_value(None, pragma, |row| row.get::<_, rusqlite::types::Value>(0))?;
            let set = match set {
                rusqlite::types::Value::Integer(number) => number.to_string(),
                rusqlite::types::Value::Text(text) => text,
                other => format!("{other:?}"),
            };
            if set != *answer {
                return Err(rusqlite::Error::SqliteFailure(
                    ffi::Error::new(ffi::SQLITE_MISUSE),
                    Some(format!("{pragma} is {set}, not {answer}")),
                ));
            }
        }

        let wires = Arc::new(Wires {
            mode: Mutex::default(),
            scope: Mutex::default(),
            since: Instant::now(),
            deadline: AtomicU64::new(NO_DEADLINE),
            own: AtomicU64::new(NO_DEADLINE),
            last: AtomicU64::new(NO_DEADLINE),
            frames: AtomicU64::new(0),
            full: Mutex::default(),
        });
        let on = wires.clone();
        let pure = FunctionFlags::SQLITE_UTF8
            | FunctionFlags::SQLITE_DETERMINISTIC
            | FunctionFlags::SQLITE_INNOCUOUS;
        conn.create_scalar_function(SCOPE, 0, pure, move |_| Ok(lock(&on.scope).clone()))?;
        let on = wires.clone();
        let stops = move || {
            // Let go of before it is asked.
            let is_full = lock(&on.full).clone();
            on.micros() >= on.deadline.load(Ordering::Relaxed) || is_full.is_some_and(|it| it())
        };
        conn.progress_handler(STEPS, Some(stops))?;
        let on = wires.clone();
        conn.wal_hook(Some(move |_: &mut Wal, frames| {
            let frames = u64::try_from(frames).unwrap_or_default();
            on.frames.store(frames, Ordering::Relaxed);
            Ok(())
        }))?;
        let (on, known) = (wires.clone(), names.clone());
        conn.authorizer(Some(move |asked: rusqlite::hooks::AuthContext<'_>| {
            if known.allows(&lock(&on.mode), &asked) {
                Authorization::Allow
            } else {
                Authorization::Deny
            }
        }))?;
        Ok(Self { conn, wires, names })
    }

    /// Has each statement be stopped as soon as the disk `is_full` as well, which is
    /// looked at as often as the time, or by the time alone.
    pub(crate) fn looks(&self, is_full: Option<IsFull>) {
        *lock(&self.wires.full) = is_full;
    }

    /// Runs `work` with the connection open to what `mode` allows, and to
    /// the rows of `scope`. SQLite asks as a statement is prepared, and a
    /// full-text index again as it runs, so both are done in here.
    pub(crate) fn under<T>(
        &self,
        mode: Mode,
        scope: Option<&str>,
        work: impl FnOnce(&Connection) -> T,
    ) -> T {
        *lock(&self.wires.mode) = mode;
        *lock(&self.wires.scope) = scope.map(str::to_owned);
        self.begins();
        let _shutting = Shutting(&self.wires);
        work(&self.conn)
    }

    /// Gives the statement that begins its own time, which ends no later
    /// than what is open has to be at its end.
    fn begins(&self) {
        let own = self.wires.own.load(Ordering::Relaxed);
        if own != NO_DEADLINE {
            let last = self.wires.last.load(Ordering::Relaxed);
            let until = self.wires.micros().saturating_add(own).min(last);
            self.wires.deadline.store(until, Ordering::Relaxed);
        }
    }

    /// Prepares `sql` as it was never prepared, for a look at it.
    pub(crate) fn judge<T>(
        &self,
        mode: Mode,
        sql: &str,
        look: impl FnOnce(&Statement<'_>) -> T,
    ) -> rusqlite::Result<T> {
        self.under(mode, None, |conn| Ok(look(&conn.prepare(sql)?)))
    }

    /// Gives each statement `budget` from when it begins, and has what is
    /// open be at its end by the longest time a transaction may take, or
    /// lets it run. A statement that still runs once its time is up is
    /// stopped: SQLite looks once in many steps of a statement, however often
    /// that is run, and knows nothing of what was done beside its statements.
    pub(crate) fn limit(&self, budget: Option<Duration>) {
        let micros = |time: Duration| u64::try_from(time.as_micros()).unwrap_or(NO_DEADLINE);
        let now = self.wires.micros();
        let own = budget.map_or(NO_DEADLINE, micros);
        let last = budget.map_or(NO_DEADLINE, |budget| {
            now.saturating_add(micros(budget.max(LONGEST)))
        });
        self.wires.own.store(own, Ordering::Relaxed);
        self.wires.last.store(last, Ordering::Relaxed);
        self.wires
            .deadline
            .store(now.saturating_add(own).min(last), Ordering::Relaxed);
    }

    /// Whether what is open is past the time by which it had to be at its
    /// end.
    pub(crate) fn late(&self) -> bool {
        self.wires.micros() >= self.wires.last.load(Ordering::Relaxed)
    }

    /// Folds the journal into the file and empties it. Where a snapshot
    /// still needs some of it, as much is folded as can be and the rest is
    /// left. It waits for nobody.
    pub(crate) fn fold(&self) -> rusqlite::Result<()> {
        self.conn.busy_timeout(Duration::ZERO)?;
        let folded = Point::Fold.passing(|| {
            self.under(Mode::Own, None, |conn| {
                conn.wal_checkpoint_v2(Some("main"), CheckpointMode::TRUNCATE)
            })
        });
        self.conn.busy_timeout(PATIENCE)?;
        folded.map(drop)
    }

    /// How many frames of the journal are committed, by SQLite's own word as
    /// this connection last committed, with all that were there before. It says
    /// so still once they are folded, until the next commit.
    pub(crate) fn committed(&self) -> u64 {
        self.wires.frames.load(Ordering::Relaxed)
    }

    /// How many rows this connection ever changed.
    pub(crate) fn changed(&self) -> u64 {
        self.conn.total_changes()
    }

    /// Whether the last connection to close folds the journal into the file,
    /// as SQLite has it unless it is told not to.
    pub(crate) fn folds_as_it_closes(&self, folds: bool) -> rusqlite::Result<()> {
        let config = DbConfig::SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE;
        self.conn.set_db_config(config, !folds).map(drop)
    }

    /// Whether a transaction is open. SQLite ends one by itself when a
    /// write of it was stopped or found no room.
    pub(crate) fn in_transaction(&self) -> bool {
        !self.conn.is_autocommit()
    }

    /// Keeps what the open transaction did. Nothing else does.
    pub(crate) fn commit(&self, at: Point) -> rusqlite::Result<()> {
        at.passing(|| self.run("COMMIT", [])).map(drop)
    }

    /// Arca's own statement, which changes rows. It says how many.
    pub(crate) fn run(&self, sql: &str, params: impl rusqlite::Params) -> rusqlite::Result<usize> {
        self.under(Mode::Own, None, |conn| {
            conn.prepare_cached(sql)?.execute(params)
        })
    }

    /// Arca's own statements, none of which answers.
    pub(crate) fn batch(&self, sql: &str) -> rusqlite::Result<()> {
        self.under(Mode::Own, None, |conn| conn.execute_batch(sql))
    }

    /// The first row Arca's own query finds.
    pub(crate) fn row<T>(
        &self,
        sql: &str,
        params: impl rusqlite::Params,
        read: impl FnOnce(&rusqlite::Row<'_>) -> rusqlite::Result<T>,
    ) -> rusqlite::Result<Option<T>> {
        self.under(Mode::Own, None, |conn| {
            conn.prepare_cached(sql)?.query_row(params, read).optional()
        })
    }

    pub(crate) fn rows<T>(
        &self,
        sql: &str,
        params: impl rusqlite::Params,
        read: impl FnMut(&rusqlite::Row<'_>) -> rusqlite::Result<T>,
    ) -> rusqlite::Result<Vec<T>> {
        self.under(Mode::Own, None, |conn| {
            conn.prepare_cached(sql)?.query_map(params, read)?.collect()
        })
    }

    pub(crate) fn last_rowid(&self) -> i64 {
        self.conn.last_insert_rowid()
    }
}

/// What `why` is to whoever ran `statement`. SQLite's own words may hold a
/// value, so they go no further than a test's output.
pub(crate) fn failed(statement: &'static str, why: &rusqlite::Error) -> StoreError {
    let rusqlite::Error::SqliteFailure(code, _) = why else {
        return defect(statement, &why.to_string());
    };
    match code.code {
        ErrorCode::ConstraintViolation => match code.extended_code.get() {
            // The row is one no release writes, whatever else is there.
            ffi::SQLITE_CONSTRAINT_CHECK
            | ffi::SQLITE_CONSTRAINT_NOTNULL
            | ffi::SQLITE_CONSTRAINT_DATATYPE => defect(statement, &why.to_string()),
            _ => StoreError::Constraint { statement },
        },
        ErrorCode::OperationInterrupted => StoreError::Timeout,
        ErrorCode::DiskFull
        | ErrorCode::CannotOpen
        | ErrorCode::ReadOnly
        | ErrorCode::SystemIoFailure
        | ErrorCode::DatabaseBusy
        | ErrorCode::DatabaseLocked => StoreError::Unavailable,
        ErrorCode::DatabaseCorrupt | ErrorCode::NotADatabase => StoreError::Corrupt { statement },
        _ => defect(statement, &why.to_string()),
    }
}

/// A statement that is not what its domain declared, or was not run as it
/// must be. A test's output says which and why.
pub(crate) fn defect(statement: &str, why: &str) -> StoreError {
    #[cfg(feature = "testkit")]
    eprintln!("arca: {statement}: {why}");
    #[cfg(not(feature = "testkit"))]
    let _ = (statement, why);
    StoreError::Internal
}
