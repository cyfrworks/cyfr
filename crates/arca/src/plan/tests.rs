// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a domain's text may read is held by two rules, and each is shown
//! here by itself. One looks at what the text names, and one is asked by
//! SQLite for each thing it does with a name. Either alone lets something
//! pass, and what it does is written down with the rest.

use super::*;
use crate::testkit::{bench, clock};
use crate::{Export, Migration, TableScope};

const fn table(name: &'static str, scope: TableScope) -> Table {
    Table { name, scope }
}

const PEOPLE: DomainSpec = DomainSpec {
    prefix: "sanctum_",
    after: &[],
    migrations: &[Migration {
        name: "0001_people",
        sql: "CREATE TABLE sanctum_athanors (athanor_id TEXT NOT NULL PRIMARY KEY) STRICT; \
              CREATE TABLE sanctum_own (scope_id TEXT NOT NULL, seq INTEGER NOT NULL, \
              PRIMARY KEY (scope_id, seq)) STRICT",
    }],
    tables: &[
        table("sanctum_athanors", TableScope::Security),
        table("sanctum_own", TableScope::Either),
    ],
    exports: &[Export {
        table: "sanctum_athanors",
        key: &["athanor_id"],
    }],
    blobs: &[],
    row_bytes: &[],
    search: &[],
    statements: &[],
    emits: &[],
    consumers: &[],
};

const NOTES: DomainSpec = DomainSpec {
    prefix: "note_",
    after: &["sanctum_"],
    migrations: &[Migration {
        name: "0001_notes",
        sql: include_str!("../../migrations/0001_notes.sql"),
    }],
    tables: &[
        table("note_items", TableScope::Either),
        table("note_books", TableScope::Athanor),
        table("note_tags", TableScope::Either),
        table("note_marks", TableScope::Either),
        table("note_offers", TableScope::Shared),
        table("note_asks", TableScope::Shared),
        table("note_cursors", TableScope::Home),
        table("note_parked", TableScope::Home),
    ],
    search: &[SearchIndex {
        name: "note_fts",
        table: "note_items",
        column: "body",
    }],
    exports: &[],
    ..PEOPLE
};

/// Whether a rule refuses a text.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Says {
    No,
    /// It lets it pass, though it reads what it may not.
    Nothing,
}
use Says::{No, Nothing};

/// Holds each query to what `named` and SQLite's authorizer say of it.
fn hold(cases: &[(&str, Says, Says)]) {
    let engine = bench(&clock(), &[PEOPLE, NOTES]);
    let db = &engine.db;
    let real = Real::of(db).unwrap();
    let says = |refused: bool| if refused { No } else { Nothing };
    for (sql, by_name, by_sqlite) in cases {
        let text = Text::read(sql).unwrap();
        let named = named(db, &real, &NOTES, &text);
        assert_eq!(says(named.is_err()), *by_name, "named: {sql}: {named:?}");
        let judged = judge(db, &NOTES, &text).map(drop);
        let refused = judged
            .as_ref()
            .is_err_and(|why| why.starts_with("not authorized") || why.ends_with("is prohibited"));
        assert!(refused || judged.is_ok(), "{sql} is no query: {judged:?}");
        assert_eq!(says(refused), *by_sqlite, "authorizer: {sql}: {judged:?}");
    }
}

/// The control: what both let pass, and may.
#[test]
fn a_query_of_its_own_rows_passes_both() {
    let engine = bench(&clock(), &[PEOPLE, NOTES]);
    let real = Real::of(&engine.db).unwrap();
    let reach = |sql| {
        let text = Text::read(sql).unwrap();
        judge(&engine.db, &NOTES, &text).unwrap();
        named(&engine.db, &real, &NOTES, &text).unwrap()
    };
    let either = Reach::of(TableScope::Either);
    let home = Reach::of(TableScope::Home);
    let athanor = Reach::of(TableScope::Athanor);
    for (sql, reaches) in [
        ("SELECT n.seq FROM own_note_items n", either),
        ("SELECT count(*) FROM own_note_items", either),
        ("SELECT count(*) FROM Own_Note_Items", either),
        ("SELECT seq FROM temp.own_note_items", either),
        ("SELECT c.seq FROM note_cursors c", home),
        ("SELECT count(*) FROM note_cursors", home),
        ("SELECT 1", Reach::default()),
        (
            "SELECT seq FROM own_note_items UNION SELECT seq FROM own_note_tags",
            either,
        ),
        (
            "SELECT t.seq FROM own_note_items NATURAL JOIN own_note_tags t",
            either,
        ),
        (
            "SELECT seq FROM own_note_items WHERE seq IN (SELECT seq FROM own_note_tags)",
            either,
        ),
        (
            "SELECT seq FROM own_note_items WHERE EXISTS (SELECT 1 FROM own_note_tags)",
            either,
        ),
        (
            "SELECT (SELECT count(*) FROM own_note_tags) FROM own_note_items",
            either,
        ),
        (
            "WITH a AS (SELECT seq FROM own_note_items) SELECT count(*) FROM a",
            either,
        ),
        (
            "WITH a AS (SELECT 1), b AS (SELECT * FROM a) SELECT count(*) FROM a, b",
            Reach::default(),
        ),
        (
            "SELECT seq, row_number FROM (SELECT seq, 1 AS row_number FROM own_note_items) AS x",
            either,
        ),
        // Each kind it names, one of them in a `USING` alone.
        (
            "SELECT i.seq FROM own_note_items i JOIN note_cursors USING (seq)",
            either.and(home),
        ),
        (
            "SELECT b.book, c.seq FROM own_note_books b, note_cursors c",
            athanor.and(home),
        ),
        (
            "SELECT lower(trim(body)), max(seq) FROM own_note_items GROUP BY body HAVING sum(seq) > 1",
            either,
        ),
        (
            "SELECT body FROM own_note_items WHERE body LIKE 'a%' OR body GLOB 'b*' ORDER BY length(body)",
            either,
        ),
        (
            "SELECT json_extract(body, '$.a'), body ->> 'b' FROM own_note_items",
            either,
        ),
    ] {
        assert_eq!(reach(sql), reaches, "{sql}");
    }
}

#[test]
fn a_tenants_table_is_read_by_no_other_name_than_its_views() {
    hold(&[
        ("SELECT n.seq FROM note_items n", No, No),
        ("SELECT n.seq FROM main.note_items n", No, No),
        ("SELECT n.seq FROM NOTE_ITEMS n", No, No),
        ("SELECT n.seq FROM \"note_items\" n", No, No),
        ("SELECT n.seq FROM [note_items] n", No, No),
        ("SELECT n.seq FROM 'note_items' n", No, No),
        ("SELECT * FROM note_items", No, No),
        ("SELECT n.rowid FROM note_items n", No, No),
        ("SELECT 1 FROM note_items", No, No),
        // Joined.
        (
            "SELECT o.seq FROM own_note_items o JOIN note_items n ON n.seq = o.seq",
            No,
            No,
        ),
        ("SELECT o.seq FROM own_note_items o, note_items n", No, No),
        (
            "SELECT o.seq FROM own_note_items o LEFT JOIN note_tags t ON t.seq = o.seq",
            No,
            No,
        ),
        // In a select inside another, in every place one can stand.
        (
            "SELECT seq FROM own_note_tags WHERE seq IN (SELECT n.seq FROM note_items n)",
            No,
            No,
        ),
        ("SELECT (SELECT max(n.seq) FROM note_items n)", No, No),
        (
            "SELECT seq FROM own_note_tags ORDER BY (SELECT max(n.seq) FROM note_items n)",
            No,
            No,
        ),
        (
            "SELECT seq FROM own_note_tags GROUP BY seq HAVING seq > (SELECT count(*) FROM note_items)",
            No,
            No,
        ),
        (
            "SELECT seq FROM own_note_tags LIMIT (SELECT count(*) FROM note_items)",
            No,
            No,
        ),
        (
            "SELECT seq FROM (SELECT seq FROM note_items) AS own_note_items",
            No,
            No,
        ),
        // With no column of it used.
        ("SELECT count(*) FROM note_items", No, No),
        ("SELECT count(*) FROM Note_Items", No, No),
        (
            "SELECT seq FROM own_note_tags WHERE EXISTS (SELECT 1 FROM note_items)",
            No,
            No,
        ),
        (
            "SELECT o.body FROM own_note_tags t LEFT JOIN own_note_items o \
             ON o.seq = t.seq AND EXISTS (SELECT 1 FROM note_items)",
            No,
            No,
        ),
        (
            "SELECT x.seq FROM (SELECT max(seq) AS seq FROM own_note_items) x \
             WHERE x.seq IN (SELECT 1 FROM note_items)",
            No,
            No,
        ),
        // Told as if the view read it: SQLite moves the select into it.
        (
            "SELECT DISTINCT t.seq, o.body FROM own_note_tags t LEFT JOIN own_note_items o \
             ON o.seq = t.seq AND o.seq IN (SELECT 1 FROM note_items)",
            No,
            No,
        ),
        // One of several selects.
        (
            "SELECT seq FROM own_note_items UNION SELECT seq FROM note_items",
            No,
            No,
        ),
        (
            "SELECT seq FROM own_note_items EXCEPT SELECT seq FROM note_items",
            No,
            No,
        ),
        ("SELECT 1 UNION ALL SELECT 1 FROM note_items", No, No),
        // Named by the query itself.
        (
            "WITH mine AS (SELECT seq FROM note_items) SELECT seq FROM mine",
            No,
            No,
        ),
        (
            "WITH mine AS (SELECT 1 FROM note_items) SELECT count(*) FROM mine",
            No,
            No,
        ),
        (
            "WITH RECURSIVE up (n) AS (SELECT 1 UNION SELECT i.answers FROM note_items i, up \
             WHERE i.seq = up.n) SELECT n FROM up",
            No,
            No,
        ),
        // Another domain's view shows this scope's rows, and is not this
        // domain's to read.
        ("SELECT o.seq FROM own_sanctum_own o", No, No),
        ("SELECT count(*) FROM own_sanctum_own", No, No),
    ]);
}

/// SQLite reads a column that `USING` or `NATURAL` matches and asks
/// nobody. Should it begin to, this says so.
#[test]
fn a_table_that_is_only_matched_is_found_by_its_name_alone() {
    hold(&[
        (
            "SELECT count(*) FROM own_note_tags NATURAL JOIN note_items",
            No,
            Nothing,
        ),
        (
            "SELECT o.seq FROM own_note_items o LEFT JOIN note_tags t USING (seq)",
            No,
            Nothing,
        ),
        (
            "SELECT count(*) FROM (SELECT 7 AS seq) JOIN note_items USING (seq)",
            No,
            Nothing,
        ),
        (
            "SELECT count(*) FROM (SELECT 7 AS seq) JOIN 'note_items' USING (seq)",
            No,
            Nothing,
        ),
        (
            "SELECT count(*) FROM (SELECT 'a' AS kind) NATURAL JOIN outbox",
            No,
            Nothing,
        ),
        (
            "SELECT count(*) FROM (SELECT 'a' AS home_id) NATURAL JOIN server_meta",
            No,
            Nothing,
        ),
        (
            "SELECT count(*) FROM (SELECT 'a' AS name) NATURAL JOIN sqlite_schema",
            No,
            Nothing,
        ),
        (
            "SELECT count(*) FROM (SELECT 'a' AS body) NATURAL JOIN note_fts",
            No,
            Nothing,
        ),
        (
            "SELECT count(*) FROM (SELECT 'a' AS athanor_id) NATURAL JOIN sanctum_athanors",
            No,
            Nothing,
        ),
    ]);
}

/// SQLite says that a table is read *by* `own_note_items`, and not whether
/// that is the view or a select the query gave the same name.
#[test]
fn a_views_name_is_not_given_to_another_select() {
    let from = "SELECT seq FROM own_note_items";
    let spoofs = [
        "WITH own_note_items AS (SELECT * FROM note_items)",
        "WITH Own_Note_Items (scope_id, seq) AS (SELECT scope_id, seq FROM note_items)",
        "WITH \"own_note_items\" AS NOT MATERIALIZED (SELECT * FROM note_items)",
        "WITH 'own_note_items' AS MATERIALIZED (SELECT * FROM note_items)",
        "WITH a AS (SELECT 1), [own_note_items] AS (SELECT * FROM note_items)",
        "WITH a AS (WITH `own_note_items` AS (SELECT * FROM note_items) SELECT seq FROM own_note_items)",
    ];
    for with in spoofs {
        hold(&[(&format!("{with} {from}"), No, Nothing)]);
    }
    // With the words of the first rule that looks for a table's own name
    // gone, the rule for the names a `WITH` takes still finds each.
    let engine = bench(&clock(), &[PEOPLE, NOTES]);
    let real = Real::of(&engine.db).unwrap();
    for with in spoofs {
        let text = format!("{} {from}", with.replace("note_items)", "elsewhere)"));
        let named = named(&engine.db, &real, &NOTES, &Text::read(&text).unwrap());
        let why = "its WITH takes the name own_note_items";
        assert_eq!(named.unwrap_err(), why, "{with}");
    }
    // Any other name that is of something would hide a read that uses no
    // column, which is told by the name alone.
    hold(&[
        (
            "WITH outbox AS (SELECT 1) SELECT count(*) FROM outbox",
            No,
            Nothing,
        ),
        (
            "WITH outbox AS (SELECT 1) SELECT count(*) FROM main.outbox",
            No,
            No,
        ),
        (
            "WITH note_fts AS (SELECT 1) SELECT count(*) FROM main.note_fts",
            No,
            No,
        ),
        (
            "WITH dbstat AS (SELECT 1) SELECT count(*) FROM main.dbstat",
            No,
            No,
        ),
    ]);
}

#[test]
fn nothing_of_the_home_or_of_another_domain_is_read() {
    hold(&[
        // An index of every tenant's words, and what it is kept in.
        ("SELECT f.body FROM note_fts f", No, No),
        (
            "SELECT f.rowid FROM note_fts f WHERE note_fts MATCH 'word'",
            No,
            No,
        ),
        ("SELECT bm25(note_fts) FROM note_fts", No, No),
        ("SELECT count(*) FROM note_fts", No, No),
        (
            "SELECT seq FROM own_note_items WHERE seq IN (SELECT rowid FROM note_fts)",
            No,
            No,
        ),
        ("SELECT d.block FROM note_fts_data d", No, No),
        ("SELECT count(*) FROM note_fts_docsize", No, No),
        ("SELECT i.term FROM note_fts_idx i", No, No),
        ("SELECT c.v FROM note_fts_config c", No, No),
        // Arca's tables and SQLite's.
        ("SELECT l.activation FROM leases l", No, No),
        ("SELECT o.payload FROM outbox o", No, No),
        ("SELECT count(*) FROM outbox", No, No),
        ("SELECT m.home_id FROM server_meta m", No, No),
        ("SELECT m.digest FROM migrations m", No, No),
        ("SELECT s.sql FROM sqlite_schema s", No, No),
        ("SELECT s.sql FROM temp.sqlite_schema s", No, No),
        ("SELECT s.sql FROM sqlite_master s", No, No),
        ("SELECT count(*) FROM sqlite_sequence", No, No),
        (
            "SELECT p.name FROM pragma_table_info('note_items') p",
            No,
            No,
        ),
        ("SELECT count(*) FROM pragma_database_list", No, No),
        ("SELECT count(*) FROM dbstat", No, No),
        // Sanctum's, by whoever is not Sanctum.
        ("SELECT a.athanor_id FROM sanctum_athanors a", No, No),
        ("SELECT count(*) FROM sanctum_athanors", No, No),
        // A function that answers by more than its arguments is of no
        // table, and SQLite's to tell.
        ("SELECT random()", Nothing, No),
        ("SELECT datetime('now')", Nothing, No),
        ("SELECT load_extension('evil')", Nothing, No),
        ("SELECT arca_scope()", Nothing, No),
        ("SELECT arca_scope() FROM own_note_items", Nothing, No),
        ("SELECT last_insert_rowid()", Nothing, No),
        ("SELECT sqlite_version()", No, No),
        ("SELECT count(*) FROM json_each('[1]')", Nothing, No),
        // And so is what is no query of rows.
        ("PRAGMA table_info(note_items)", No, No),
        ("PRAGMA foreign_keys = OFF", Nothing, No),
        ("ATTACH 'other.db' AS other", Nothing, No),
        ("DETACH main", Nothing, No),
        ("CREATE TABLE note_more (a TEXT) STRICT", Nothing, No),
        (
            "CREATE TEMP VIEW mine AS SELECT * FROM own_note_items",
            Nothing,
            No,
        ),
        ("DROP TABLE note_items", No, No),
        ("DROP VIEW own_note_items", Nothing, No),
        ("DELETE FROM note_items", No, No),
        ("INSERT INTO note_cursors VALUES ('a', 1)", Nothing, No),
        ("UPDATE note_cursors SET seq = 0", Nothing, No),
        ("BEGIN", Nothing, No),
        ("COMMIT", Nothing, No),
        ("SAVEPOINT a", Nothing, No),
        ("ANALYZE", Nothing, No),
        ("REINDEX", Nothing, No),
    ]);
}

/// The words Arca puts around a change are its own, and what they may do
/// is held all the same: a piece that got past the rules above would still
/// write nothing but its domain's tables, and nobody else into them.
#[test]
fn a_change_writes_its_own_domains_tables_and_no_owner() {
    let engine = bench(&clock(), &[PEOPLE, NOTES]);
    let refused = |mode: Mode, sql: &str| {
        let judged = engine.db.judge(mode, sql, |_| ());
        judged.is_err_and(|why| why.to_string().starts_with("not authorized"))
    };
    let change = || Mode::Change("note_");
    for sql in [
        "INSERT INTO main.note_items (scope_id, seq, body) VALUES (arca_scope(), 1, '')",
        "UPDATE main.note_items SET body = ''",
        "DELETE FROM main.note_items",
        "UPDATE main.note_cursors SET seq = 1",
    ] {
        assert!(!refused(change(), sql), "{sql}");
    }
    for sql in [
        "UPDATE main.note_items SET scope_id = 'ath_other'",
        "UPDATE main.note_books SET athanor_id = 'ath_other'",
        "UPDATE main.note_offers SET shared_thread_id = 'sth_other'",
        "DELETE FROM main.sanctum_athanors",
        "INSERT INTO main.sanctum_own VALUES ('ath_other', 1)",
        "UPDATE main.leases SET generation = 1",
        "DELETE FROM main.outbox",
        "DELETE FROM main.sqlite_sequence",
        "DROP TABLE note_items",
        "PRAGMA foreign_keys = OFF",
        "ATTACH 'other.db' AS other",
        "COMMIT",
    ] {
        assert!(refused(change(), sql), "{sql}");
    }
    // A search writes nothing, and nothing runs in between.
    let search = || Mode::Search(&NOTES.search[0]);
    assert!(!refused(search(), "SELECT rowid FROM main.note_fts"));
    assert!(refused(search(), "DELETE FROM main.note_items"));
    assert!(refused(search(), "PRAGMA foreign_keys = OFF"));
    assert!(refused(Mode::Shut, "SELECT 1"));
}

/// The first step SQLite takes for `sql`, which is how it finds the rows of
/// the table a change is of.
fn finds(db: &Db, sql: &str) -> String {
    db.under(Mode::Own, None, |conn| {
        let mut plan = conn.prepare(&format!("EXPLAIN QUERY PLAN {sql}")).unwrap();
        let mut steps = plan.raw_query();
        let first: String = steps.next().unwrap().unwrap().get(3).unwrap();
        first.replace("main.", "")
    })
}

/// What goes or changes a batch at a time is found by its key, in a table
/// with a rowid and in one without. A batch that is found by less of it looks
/// at rows it leaves, and at everyone's in the worst case.
#[test]
fn a_batch_is_found_by_the_key_of_its_rows() {
    let engine = bench(&clock(), &[PEOPLE, NOTES]);
    let (db, plans) = (&engine.db, &engine.plans);
    let purges = plans.purges.values().flatten();
    let mut batches: Vec<_> = purges.map(|it| (it.table.name, it.sql.as_str())).collect();
    assert_eq!(batches.len(), 7);
    let [_, unrefer, reconcile] = plans.blobs.all();
    batches.push(("blobs", unrefer));
    for (table, sql) in batches {
        let key = schema::primary(&schema::columns(db, table).unwrap());
        let by: Vec<_> = key.iter().map(|column| format!("{column}=?")).collect();
        let (found, by) = (finds(db, sql), format!("({})", by.join(" AND ")));
        let of = format!("SEARCH {table} USING ");
        assert!(found.starts_with(&of) && found.ends_with(&by), "{found}");
    }
    let key = "(scope_id,digest,held_by)";
    let page = format!("SEARCH blobs USING PRIMARY KEY ({key}>(?,?,?) AND {key}<(?,?,?))");
    assert_eq!(finds(db, reconcile), page);
    let by_seq = "SEARCH outbox USING INTEGER PRIMARY KEY (rowid=?)";
    assert_eq!(finds(db, &plans.prune.sql), by_seq);
}

/// A batch of a scope's rows takes as many steps whatever anyone else has.
#[test]
fn a_batch_takes_no_step_for_the_rows_of_others() {
    let taken = |others: u32| {
        let engine = bench(&clock(), &[PEOPLE, NOTES]);
        let rows = |scope: &str, count: u32| {
            let each = format!(
                "WITH RECURSIVE n (n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM n WHERE n < {count})"
            );
            let sql = format!(
                "INSERT INTO sanctum_athanors (athanor_id) VALUES ('{scope}');
                 {each} INSERT INTO note_books (athanor_id, book, title)
                     SELECT '{scope}', n, 'a book' FROM n;
                 {each} INSERT INTO note_items (scope_id, seq, body)
                     SELECT '{scope}', n, 'a note' FROM n;
                 {each} INSERT INTO note_tags (scope_id, seq, tag)
                     SELECT '{scope}', n, 'a tag' FROM n;"
            );
            engine.db.batch(&sql).unwrap();
        };
        rows("ours", 8);
        rows("theirs", others);
        let purges = engine.plans.purges["note_"].iter();
        let steps = purges.map(|purge| {
            let steps = engine
                .db
                .under(Mode::Change("note_"), Some("ours"), |conn| {
                    let mut batch = conn.prepare(&purge.sql)?;
                    batch.execute([3])?;
                    Ok::<_, rusqlite::Error>(batch.get_status(rusqlite::StatementStatus::VmStep))
                });
            (purge.table.name, steps.unwrap())
        });
        steps.collect::<Vec<_>>()
    };
    assert_eq!(taken(1), taken(1_000));
}
