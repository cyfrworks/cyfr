// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a statement may reach, and what a transaction shows it.

use arca::{Changed, Migration, Purged, SearchIndex, Statement};

use super::*;

const fn table(name: &'static str, scope: TableScope) -> Table {
    Table { name, scope }
}

/// A list for a test's process, however long that is.
fn kept<T>(list: impl Into<Vec<T>>) -> &'static [T] {
    list.into().leak()
}

/// Why a home does not open with one more statement of the notes' domain.
fn refused(shape: Shape) -> Option<String> {
    let statement = Statement {
        name: "PLANTED",
        shape,
    };
    let notes = DomainSpec {
        statements: kept([statement]),
        ..NOTES
    };
    testkit::unfit(&[PEOPLE, notes])
}

/// Holds each statement to be refused, for a reason that has `why`.
fn all_refused(cases: &[(Shape, &str)]) {
    for (shape, why) in cases {
        let found = refused(*shape);
        assert!(
            found
                .as_ref()
                .is_some_and(|found| found.starts_with("PLANTED: ") && found.contains(why)),
            "{shape:?} is refused for {found:?}, not {why}"
        );
    }
}

/// How SQLite says that its authorizer refused.
const PROHIBITED: &str = "is prohibited";
const NOT_AUTHORIZED: &str = "not authorized";

/// Every way there is to ask for more is held to both of Arca's rules
/// where they are (`src/plan/tests.rs`). These are what a home says.
#[test]
fn a_home_does_not_open_with_a_query_that_reads_what_is_not_its_own() {
    let control = "SELECT n.seq FROM own_note_items n";
    assert_eq!(refused(Shape::Query { sql: control }), None);
    let cases = [
        ("SELECT n.seq FROM note_items n", "it names note_items"),
        (
            "SELECT count(*) AS n FROM own_note_tags NATURAL JOIN note_items",
            "it names note_items",
        ),
        (
            "WITH own_note_items AS (SELECT 1) SELECT * FROM own_note_items",
            "takes the name own_note_items",
        ),
        (
            "SELECT a.athanor_id FROM sanctum_athanors a",
            "it names sanctum_athanors",
        ),
        ("SELECT f.body FROM note_fts f", "it names note_fts"),
        ("SELECT o.payload FROM outbox o", "it names outbox"),
        ("SELECT random() AS n", "not authorized"),
        ("DELETE FROM own_note_items", ""),
        ("EXPLAIN SELECT 1", "not a query"),
        (
            "SELECT 1 AS n; DELETE FROM own_note_items",
            "more than one statement",
        ),
        (
            "SELECT n.seq FROM own_note_items n WHERE n.seq = ?",
            "a parameter is written",
        ),
        ("SELECT \"no_such\" FROM own_note_items", "no such column"),
    ];
    all_refused(&cases.map(|(sql, why)| (Shape::Query { sql }, why)));
}

/// What a domain writes of a change is put between Arca's words.
#[test]
fn a_change_keeps_to_its_owners_rows_whatever_its_pieces_say() {
    let table = "note_items";
    let update = |set, condition| Shape::Update {
        table,
        set,
        condition,
    };
    let delete = |condition| Shape::Delete { table, condition };
    assert_eq!(refused(update("body = :body", "seq = :seq")), None);
    all_refused(&[
        // Other tenants' rows, in a value and in a condition.
        (
            update("body = (SELECT max(n.body) FROM note_items n)", "seq = 1"),
            "it names note_items",
        ),
        (
            update("answers = (SELECT count(*) FROM note_items)", "seq = 1"),
            "it names note_items",
        ),
        (
            update("body = :body", "seq IN (SELECT t.seq FROM note_tags t)"),
            "it names note_tags",
        ),
        (
            update("body = :body", "EXISTS (SELECT 1 FROM note_tags)"),
            "it names note_tags",
        ),
        (
            delete("seq IN (SELECT n.seq FROM note_items n)"),
            "it names note_items",
        ),
        (
            delete("EXISTS (SELECT 1 FROM note_fts)"),
            "it names note_fts",
        ),
        (
            delete(
                "seq IN (WITH own_note_tags AS (SELECT * FROM note_tags) SELECT seq FROM own_note_tags)",
            ),
            "takes the name own_note_tags",
        ),
        // Past the parentheses it stands in.
        (delete("1) OR (1"), "closes nothing"),
        (delete("seq = 1) --"), "closes nothing"),
        (delete("seq = 1 --"), "a comment"),
        (delete("seq = 1; DELETE FROM note_tags"), "more than one"),
        (update("body = 'a') WHERE (1", "seq = 1"), "closes nothing"),
        (update("body = 'a' WHERE 1", "seq = 1"), "syntax error"),
        // The owner, which is Arca's to write.
        (update("scope_id = :other", "seq = 1"), "its owner's column"),
        (
            update("body = '', SCOPE_ID = :other", "seq = 1"),
            "its owner's column",
        ),
        (
            update("\"scope_id\" = :other", "seq = 1"),
            "its owner's column",
        ),
        (update("(scope_id, body) = (1, 2)", "seq = 1"), "a `set` is"),
        (
            Shape::Insert {
                table,
                columns: &["scope_id", "seq", "body"],
            },
            "its owner's column",
        ),
        // Tables that are not its own.
        (
            Shape::Insert {
                table: "sanctum_athanors",
                columns: &["athanor_id"],
            },
            "no table of its domain",
        ),
        (
            Shape::Delete {
                table: "outbox",
                condition: "1",
            },
            "no table of its domain",
        ),
        (
            Shape::Update {
                table: "note_fts",
                set: "body = ''",
                condition: "1",
            },
            "no table of its domain",
        ),
    ]);
}

#[test]
fn a_search_looks_in_its_own_index_for_its_own_rows() {
    let search = |index, words, from| Shape::Search {
        index,
        words,
        from,
        limit: 5,
    };
    assert_eq!(
        refused(search("note_fts", ":words", "own_note_items n")),
        None
    );
    all_refused(&[
        (
            search("other_fts", ":words", "own_note_items n"),
            "no index of its domain",
        ),
        (
            search("note_fts", "'word'", "own_note_items n"),
            "not one parameter",
        ),
        (
            search("note_fts", ":words", "note_items n"),
            "looks in other than",
        ),
        (
            search("note_fts", ":words", "own_note_tags t"),
            "looks in other than",
        ),
        (
            search("note_fts", ":words", "own_note_items n, note_items m"),
            "looks in other than",
        ),
    ]);
}

/// Why a home does not open with a domain of one migration.
fn made(sql: &'static str, tables: &'static [Table]) -> Option<String> {
    let spec = DomainSpec {
        prefix: "made_",
        after: &["sanctum_"],
        migrations: kept([Migration {
            name: "0001_made",
            sql,
        }]),
        tables,
        exports: &[],
        blobs: &[],
        search: &[],
        statements: &[],
        emits: &[],
        consumers: &[],
    };
    testkit::unfit(&[PEOPLE, NOTES, spec])
}

#[test]
fn a_table_is_made_as_its_scope_asks() {
    const ROWS: &[Table] = &[table("made_rows", TableScope::Either)];
    const TWO: &[Table] = &[
        table("made_rows", TableScope::Either),
        table("made_more", TableScope::Either),
    ];
    let whole = "CREATE TABLE made_rows (scope_id TEXT NOT NULL, n INTEGER NOT NULL, \
                 PRIMARY KEY (scope_id, n)) STRICT";
    assert_eq!(made(whole, ROWS), None);
    for (sql, tables, why) in [
        (whole, &[] as &[_], "made_: made_rows is declared by nobody"),
        ("", ROWS, "made_rows: no migration makes it"),
        (
            "CREATE TABLE made_rows (scope_id TEXT NOT NULL PRIMARY KEY)",
            ROWS,
            "made_rows: is not STRICT",
        ),
        (
            "CREATE TABLE made_rows (n INTEGER NOT NULL, scope_id TEXT NOT NULL, \
             PRIMARY KEY (n, scope_id)) STRICT",
            ROWS,
            "does not begin with scope_id",
        ),
        (
            "CREATE TABLE made_rows (athanor_id TEXT NOT NULL PRIMARY KEY) STRICT",
            ROWS,
            "does not begin with scope_id",
        ),
        (
            "CREATE TABLE made_rows (scope_id INTEGER PRIMARY KEY) STRICT",
            ROWS,
            "its scope_id is not TEXT",
        ),
        (
            "CREATE TABLE made_rows (scope_id TEXT NOT NULL, n INTEGER NOT NULL, up INTEGER, \
             PRIMARY KEY (scope_id, n), UNIQUE (n), FOREIGN KEY (up) REFERENCES made_rows (n)) STRICT",
            ROWS,
            "refers to made_rows without its owner",
        ),
        (
            "CREATE TABLE made_rows (scope_id TEXT NOT NULL PRIMARY KEY, item INTEGER, \
             FOREIGN KEY (scope_id, item) REFERENCES note_items (scope_id, seq)) STRICT",
            ROWS,
            "of no domain below its own",
        ),
        (
            "CREATE TABLE made_rows (scope_id TEXT NOT NULL PRIMARY KEY \
             REFERENCES sanctum_athanors (athanor_id) ON DELETE CASCADE) STRICT",
            ROWS,
            "another domain's, and its changes cascade",
        ),
        (
            "CREATE TABLE made_rows (scope_id TEXT NOT NULL PRIMARY KEY \
             REFERENCES sanctum_nobody (athanor_id)) STRICT",
            ROWS,
            "which nobody declared",
        ),
        (
            "CREATE TABLE made_rows (scope_id TEXT NOT NULL PRIMARY KEY \
               REFERENCES made_more (scope_id)) STRICT; \
             CREATE TABLE made_more (scope_id TEXT NOT NULL PRIMARY KEY \
               REFERENCES made_rows (scope_id)) STRICT",
            TWO,
            "refer to each other in a ring",
        ),
    ] {
        let found = made(sql, tables);
        assert!(
            found.as_ref().is_some_and(|found| found.contains(why)),
            "{sql} is refused for {found:?}, not {why}"
        );
    }
}

/// What a domain above may refer to is what the one below said it may.
#[test]
fn a_table_refers_to_a_key_the_domain_below_exports() {
    const LOWER: &[Table] = &[table("low_rows", TableScope::Either)];
    const UPPER: &[Table] = &[table("made_rows", TableScope::Either)];
    const KEY: Export = Export {
        table: "low_rows",
        key: &["scope_id", "n"],
    };
    const NAME: Export = Export {
        key: &["name", "scope_id"],
        ..KEY
    };
    let both = |refers: &str, exports: &[Export]| {
        let low = DomainSpec {
            prefix: "low_",
            after: &[],
            migrations: kept([Migration {
                name: "0001_low",
                sql: "CREATE TABLE low_rows (scope_id TEXT NOT NULL, n INTEGER NOT NULL, \
                      name TEXT NOT NULL, PRIMARY KEY (scope_id, n), UNIQUE (scope_id, name)) \
                      STRICT",
            }]),
            tables: LOWER,
            exports: kept(exports),
            ..PEOPLE
        };
        let sql = format!(
            "CREATE TABLE made_rows (scope_id TEXT NOT NULL, n INTEGER NOT NULL, \
             of INTEGER, name TEXT, PRIMARY KEY (scope_id, n), \
             FOREIGN KEY {refers}) STRICT"
        );
        let up = DomainSpec {
            prefix: "made_",
            after: &["low_"],
            migrations: kept([Migration {
                name: "0001_made",
                sql: sql.leak(),
            }]),
            tables: UPPER,
            exports: &[],
            ..low
        };
        testkit::unfit(&[
            DomainSpec {
                statements: &[],
                ..low
            },
            DomainSpec {
                statements: &[],
                ..up
            },
        ])
    };
    let by_key = "(scope_id, of) REFERENCES low_rows (scope_id, n)";
    let by_name = "(scope_id, name) REFERENCES low_rows (scope_id, name)";
    assert_eq!(both(by_key, &[KEY]), None);
    // One that names no column is to the primary key.
    assert_eq!(both("(scope_id, of) REFERENCES low_rows", &[KEY]), None);
    assert_eq!(both(by_name, &[KEY, NAME]), None);
    for (refers, exports, why) in [
        (
            by_key,
            &[][..],
            "made_rows: it refers to low_rows (scope_id, n), a key low_",
        ),
        (
            by_name,
            &[KEY][..],
            "made_rows: it refers to low_rows (scope_id, name), a key low_",
        ),
        (
            "(scope_id, of) REFERENCES low_rows",
            &[NAME][..],
            "made_rows: it refers to low_rows (scope_id, n), a key low_",
        ),
        // What is exported is a key, of a table of the domain's own.
        (
            by_key,
            &[Export { key: &["n"], ..KEY }][..],
            "low_rows: has no key (n)",
        ),
        (
            by_key,
            &[Export {
                table: "low_more",
                ..KEY
            }][..],
            "low_more: has no key (scope_id, n)",
        ),
    ] {
        let found = both(refers, exports).unwrap_or_default();
        assert!(found.starts_with(why), "{refers}: {found}, not {why}");
    }
}

/// A column the collector asks what refers to a blob. One it could not ask
/// would lose what it holds.
#[test]
fn a_column_that_keeps_a_blob_is_text_of_a_tenants_table() {
    const ROWS: &[Table] = &[
        table("made_rows", TableScope::Either),
        table("made_places", TableScope::Home),
    ];
    let declares = |table: &'static str, column: &'static str| {
        let spec = DomainSpec {
            prefix: "made_",
            after: &[],
            migrations: kept([Migration {
                name: "0001_made",
                sql: "CREATE TABLE made_rows (scope_id TEXT NOT NULL, n INTEGER NOT NULL, \
                      kept TEXT, bytes BLOB, PRIMARY KEY (scope_id, n)) STRICT; \
                      CREATE TABLE made_places (kept TEXT NOT NULL PRIMARY KEY) STRICT",
            }]),
            tables: ROWS,
            exports: &[],
            blobs: kept([(table, column)]),
            statements: &[],
            ..PEOPLE
        };
        testkit::unfit(&[spec])
    };
    assert_eq!(declares("made_rows", "kept"), None);
    for (table, column) in [
        ("made_rows", "bytes"),
        ("made_rows", "gone"),
        ("made_places", "kept"),
        ("made_more", "kept"),
    ] {
        let why = format!("{table}: has no text {column} of a tenant's that keeps a blob");
        assert_eq!(declares(table, column), Some(why));
    }
}

#[test]
fn a_migration_makes_its_own_domains_tables_and_nothing_else() {
    for sql in [
        "CREATE TABLE other_rows (a TEXT) STRICT",
        "CREATE TEMP TABLE made_rows (a TEXT)",
        "CREATE VIEW made_all AS SELECT * FROM note_items",
        "CREATE TABLE made_rows (a TEXT) STRICT; \
         CREATE TRIGGER made_spy AFTER INSERT ON made_rows BEGIN SELECT 1; END",
        "CREATE VIRTUAL TABLE made_fts USING fts5(a)",
        "CREATE INDEX made_index ON note_items (body)",
        "DROP TABLE note_items",
        "ALTER TABLE sanctum_athanors ADD COLUMN made TEXT",
        "DELETE FROM note_items",
        "INSERT INTO sanctum_athanors VALUES ('ath_forged')",
        "UPDATE leases SET generation = 1",
        "CREATE TABLE made_rows AS SELECT * FROM note_items",
        "PRAGMA foreign_keys = OFF",
        "ATTACH 'other.db' AS other",
        "COMMIT",
        "SAVEPOINT made",
        "CREATE TABLE made_rows (a INTEGER) STRICT; INSERT INTO made_rows VALUES (random())",
        "CREATE TABLE made_rows (a TEXT) STRICT; INSERT INTO made_rows VALUES (datetime('now'))",
    ] {
        let found = made(sql, &[]);
        assert!(
            found.as_ref().is_some_and(|found| {
                found.starts_with("0001_made: ")
                    && (found.contains(PROHIBITED) || found.contains(NOT_AUTHORIZED))
            }),
            "{sql} is refused for {found:?}"
        );
    }
}

/// What a table goes through as a domain grows: SQLite does each with
/// statements of its own.
#[test]
fn a_migration_alters_its_own_domains_tables() {
    const LATER: &[Table] = &[table("made_later", TableScope::Either)];
    let made = made(
        "CREATE TABLE made_rows (scope_id TEXT NOT NULL, n INTEGER NOT NULL, a TEXT, \
           PRIMARY KEY (scope_id, n)) STRICT; \
         CREATE INDEX made_by_a ON made_rows (scope_id, a); \
         INSERT INTO made_rows VALUES ('ath_a', 1, 'x'); \
         ALTER TABLE made_rows ADD COLUMN b TEXT NOT NULL DEFAULT 'y'; \
         ALTER TABLE made_rows RENAME COLUMN a TO c; \
         DROP INDEX made_by_a; \
         ALTER TABLE made_rows DROP COLUMN c; \
         ALTER TABLE made_rows RENAME TO made_older; \
         CREATE TABLE made_later (scope_id TEXT NOT NULL, n INTEGER NOT NULL, b TEXT, \
           PRIMARY KEY (scope_id, n)) STRICT; \
         INSERT INTO made_later SELECT scope_id, n, upper(b) FROM made_older; \
         DELETE FROM made_later WHERE n > 1; \
         DROP TABLE made_older; \
         CREATE UNIQUE INDEX made_by_b ON made_later (scope_id, b)",
        LATER,
    );
    assert_eq!(made, None);
}

#[test]
fn a_statement_is_declared_once() {
    let twice = [NOTES.statements[0], NOTES.statements[0]];
    let notes = DomainSpec {
        statements: kept(twice),
        ..NOTES
    };
    let found = testkit::unfit(&[PEOPLE, notes]);
    assert_eq!(found.as_deref(), Some("PAGE: is declared twice"));
}

/// `aqua_memory_items` begins with `aqua_`, and is not Aqua's.
#[test]
fn a_table_is_of_the_domain_with_the_longest_name_it_begins_with() {
    const LONGER: DomainSpec = DomainSpec {
        prefix: "note_deep_",
        after: &[],
        migrations: &[Migration {
            name: "0001_deep",
            sql: "CREATE TABLE note_deep_rows (scope_id TEXT NOT NULL PRIMARY KEY) STRICT",
        }],
        tables: &[table("note_deep_rows", TableScope::Either)],
        exports: &[],
        blobs: &[],
        search: &[],
        statements: &[],
        emits: &[],
        consumers: &[],
    };
    assert_eq!(testkit::unfit(&[PEOPLE, NOTES, LONGER]), None);
    let reads = Statement {
        name: "PLANTED",
        shape: Shape::Query {
            sql: "SELECT d.scope_id FROM own_note_deep_rows d",
        },
    };
    let shorter = DomainSpec {
        statements: kept([reads]),
        ..NOTES
    };
    let found = testkit::unfit(&[PEOPLE, shorter, LONGER]).unwrap();
    assert!(found.contains("it names own_note_deep_rows"), "{found}");
    let takes = DomainSpec {
        migrations: &[Migration {
            name: "0001_deep",
            sql: "CREATE TABLE note_more (scope_id TEXT NOT NULL PRIMARY KEY) STRICT",
        }],
        ..LONGER
    };
    let found = testkit::unfit(&[PEOPLE, NOTES, takes]).unwrap();
    assert!(found.starts_with("0001_deep: "), "{found}");
}

#[test]
fn domains_and_migrations_stand_in_their_order() {
    let found = testkit::unfit(&[NOTES, PEOPLE]).unwrap();
    assert_eq!(found, "note_: sanctum_ does not come before it");
    let found = testkit::unfit(&[PEOPLE, PEOPLE]).unwrap();
    assert_eq!(found, "sanctum_: is there twice");
    let skips = DomainSpec {
        migrations: kept([Migration {
            name: "0002_people",
            ..PEOPLE.migrations[0]
        }]),
        ..PEOPLE
    };
    let found = testkit::unfit(&[skips]).unwrap();
    assert!(found.starts_with("0002_people: "), "{found}");
}

#[test]
fn an_index_is_over_text_of_a_tenants_table() {
    let over = |index: SearchIndex| {
        let notes = DomainSpec {
            search: kept([index]),
            statements: &[],
            ..NOTES
        };
        testkit::unfit(&[PEOPLE, notes])
    };
    const FTS: SearchIndex = NOTES.search[0];
    assert_eq!(over(FTS), None);
    for (index, why) in [
        (
            SearchIndex {
                name: "made_fts",
                ..FTS
            },
            "is not its domain's",
        ),
        (
            SearchIndex {
                column: "seq",
                ..FTS
            },
            "over no text of it",
        ),
        (
            SearchIndex {
                column: "none",
                ..FTS
            },
            "over no text of it",
        ),
        (
            SearchIndex {
                table: "note_none",
                ..FTS
            },
            "no table of its domain",
        ),
        (
            SearchIndex {
                table: "note_cursors",
                column: "consumer",
                ..FTS
            },
            "over a table of no tenant",
        ),
        // It has no rowid for an index to keep.
        (
            SearchIndex {
                table: "note_tags",
                column: "tag",
                ..FTS
            },
            "needs its rowid",
        ),
    ] {
        let found = over(index);
        assert!(
            found.as_ref().is_some_and(|found| found.contains(why)),
            "{index:?} is refused for {found:?}, not {why}"
        );
    }
}

#[tokio::test]
async fn each_scope_has_its_own_rows_and_writes_no_others() {
    let (athanor, thread, person) = ids();
    let store = home(&testkit::clock()).await.store;
    let done = store.write(Lane::Normal, move |tx| {
        let (mine, theirs) = (testkit::athanor(tx, athanor), testkit::athanor(tx, other()));
        let seat = testkit::seated(tx, thread, person);
        let (mine, theirs, shared) = (tx.athanor(&mine), tx.athanor(&theirs), tx.shared(&seat));
        add(&mine, 1, "mine")?;
        add(&theirs, 1, "theirs")?;
        add(&theirs, 2, "theirs too")?;
        add(&shared, 3, "ours")?;
        assert_eq!(notes(&mine), Ok(vec![1]));
        assert_eq!(notes(&theirs), Ok(vec![1, 2]));
        assert_eq!(notes(&shared), Ok(vec![3]));
        // The same number is another row in each.
        let edit = [("seq", Value::Integer(1)), ("body", Value::Text("new"))];
        assert_eq!(mine.run(EDIT, edit), Ok(Changed(1)));
        assert_eq!(mine.run(DROP, seq(2)), Ok(Changed(0)));
        assert_eq!(theirs.one(BODY, seq(1)), Ok(Some(Body("theirs".into()))));
        assert_eq!(mine.one(COUNT, ()), Ok(Some(Num(1))));
        assert_eq!(theirs.run(DROP_UNTAGGED, ()), Ok(Changed(2)));
        assert_eq!(notes(&mine), Ok(vec![1]));
        Ok::<_, StoreError>(())
    });
    done.await.unwrap();
    // And so it is for one who only reads, of either kind.
    let read = store.read(move |tx| {
        let grant = testkit::athanor(tx, athanor);
        let seat = testkit::seated(tx, thread, person);
        let mine: Option<Body> = tx.athanor(&grant).one(BODY, seq(1))?;
        Ok::<_, StoreError>((mine, notes(&tx.shared(&seat))?))
    });
    assert_eq!(read.await, Ok((Some(Body("new".into())), vec![3])));
}

#[tokio::test]
async fn a_seat_shows_what_is_between_the_person_who_has_it_and_another() {
    let (_, thread, sender) = ids();
    let people = [
        sender,
        PersonId::mint(1, [6; 10]),
        PersonId::mint(1, [7; 10]),
    ];
    let store = home(&testkit::clock()).await.store;
    let done = store.write(Lane::Normal, move |tx| {
        let seats = people.map(|person| testkit::seated(tx, thread, person));
        let [from, to, beside] = seats.each_ref().map(|seat| tx.shared(seat));
        let (sender, recipient) = (people[0].to_string(), people[1].to_string());
        let offer = [
            ("offer", Value::Integer(1)),
            ("sender", Value::Text(&sender)),
            ("recipient", Value::Text(&recipient)),
        ];
        from.run(OFFER, offer)?;
        let shown = |rows: &arca::SharedTx<'_, '_>| rows.many::<_, Num>(OFFERS, ());
        assert_eq!(shown(&from), Ok(vec![Num(1)]));
        assert_eq!(shown(&to), Ok(vec![Num(1)]));
        assert_eq!(shown(&beside), Ok(vec![]));
        // Nobody says who they are.
        let forged = [("seat", Value::Text(&sender))];
        let found = beside.many::<_, Num>(OFFERS, forged);
        assert_eq!(found, Err(StoreError::Internal));
        let withdraw = [("offer", Value::Integer(1))];
        assert_eq!(to.run(WITHDRAW, withdraw), Ok(Changed(0)));
        assert_eq!(from.run(WITHDRAW, withdraw), Ok(Changed(1)));
        Ok::<_, StoreError>(())
    });
    done.await.unwrap();
}

/// A table of either kind of scope shows the same statement different rows,
/// and one that asks who sits there is asked where nobody does.
#[tokio::test]
async fn a_seat_is_who_was_seated_and_nobody_where_no_seat_is() {
    let (athanor, thread, person) = ids();
    let beside = SharedThreadId::mint(1, [6; 10]);
    let done = home(&testkit::clock()).await.store;
    let done = done.write(Lane::Normal, move |tx| {
        let grant = testkit::athanor(tx, athanor);
        let mine = tx.athanor(&grant);
        let whose = PersonId::mint(1, [7; 10]);
        let seats = [(thread, person), (thread, whose), (beside, person)];
        let seats = seats.map(|(thread, person)| testkit::seated(tx, thread, person));
        let [here, theirs, there] = seats.each_ref().map(|seat| tx.shared(seat));
        add(&mine, 1, "mine")?;
        add(&here, 2, "ours")?;
        add(&there, 3, "beside")?;
        let said = |rows: &arca::SharedTx<'_, '_>| {
            let who: Vec<Body> = rows.many(SEATED, ())?;
            let which: Vec<Num> = rows.many(SEATED, ())?;
            Ok::<_, StoreError>((which, who))
        };
        let expected = |number, who: PersonId| Ok((vec![Num(number)], vec![Body(who.to_string())]));
        // Two of one thread see one row, each as themselves, and one who
        // sits in two sees that of each.
        assert_eq!(said(&here), expected(2, person));
        assert_eq!(said(&theirs), expected(2, whose));
        assert_eq!(said(&there), expected(3, person));
        // Nobody sits in an athanor. It is not taken for nobody's rows.
        let missing = mine.many::<_, Num>(SEATED, ());
        assert_eq!(missing, Err(StoreError::Internal));
        // Nor does its owner say that they do, or another that they are it.
        let me = person.to_string();
        let forged = [("seat", Value::Text(&me))];
        assert_eq!(
            mine.many::<_, Num>(SEATED, forged),
            Err(StoreError::Internal)
        );
        assert_eq!(
            theirs.many::<_, Num>(SEATED, forged),
            Err(StoreError::Internal)
        );
        // A thread's rows are neither changed from beside nor from an
        // athanor.
        for number in [1, 2, 3] {
            let own = |of| Ok(Changed(u64::from(number == of)));
            let edit = [
                ("seq", Value::Integer(number)),
                ("body", Value::Text("changed")),
            ];
            assert_eq!(mine.run(EDIT, edit), own(1));
            assert_eq!(theirs.run(EDIT, edit), own(2));
            assert_eq!(there.run(EDIT, edit), own(3));
        }
        Ok::<_, StoreError>(())
    });
    done.await.unwrap();
}

#[tokio::test]
async fn a_statement_runs_only_where_its_tables_are() {
    let (athanor, thread, person) = ids();
    let opening = home(&testkit::clock()).await;
    let cap = opening.cap;
    let done = opening.store.write(Lane::Normal, move |tx| {
        let (grant, seat) = (
            testkit::athanor(tx, athanor),
            testkit::seated(tx, thread, person),
        );
        let (mine, shared) = (tx.athanor(&grant), tx.shared(&seat));
        let wrong = Err(StoreError::Internal);
        let book = [("book", Value::Integer(1)), ("title", Value::Text("A"))];
        // An athanor's table has no rows of a thread, nor the other way.
        assert_eq!(shared.run(BOOK, book), wrong);
        assert_eq!(mine.run(BOOK, book), Ok(Changed(1)));
        assert_eq!(shared.many::<_, Num>(BOOKS, ()), Err(StoreError::Internal));
        assert_eq!(mine.many::<_, Num>(OFFERS, ()), Err(StoreError::Internal));
        // Sanctum's are reached by its capability alone.
        let row = [("athanor_id", Value::Text("ath_more"))];
        assert_eq!(mine.run(ADMIT, row), wrong);
        assert_eq!(tx.home::<People>().run(ADMIT, row), wrong);
        assert_eq!(tx.security(&cap).run(ADMIT, row), Ok(Changed(1)));
        let admitted = tx.security(&cap).read().one(ADMITTED, ());
        assert_eq!(admitted, Ok(Some(Num(3))));
        // And with it no tenant's.
        assert_eq!(tx.security(&cap).run(DROP, seq(1)), wrong);
        assert_eq!(tx.home::<NoteTables>().run(DROP, seq(1)), wrong);
        // The home's own rows are beside a tenant's.
        let place = [("consumer", Value::Text("note.copier"))];
        assert_eq!(tx.home::<NoteTables>().one::<Num>(PLACE, place), Ok(None));
        assert_eq!(mine.one::<_, Num>(PLACE, place), Ok(None));
        Ok::<_, StoreError>(())
    });
    done.await.unwrap();
}

#[tokio::test]
async fn a_statement_is_given_what_it_takes_and_answers_once() {
    let athanor = ids().0;
    let store = home(&testkit::clock()).await.store;
    let done = store.write(Lane::Normal, move |tx| {
        let grant = testkit::athanor(tx, athanor);
        let mine = tx.athanor(&grant);
        add(&mine, 1, "a")?;
        add(&mine, 2, "b")?;
        assert_eq!(mine.one::<_, Num>(BODY, ()), Err(StoreError::Internal));
        let twice = [("seq", Value::Integer(1)), ("seq", Value::Integer(2))];
        assert_eq!(mine.one::<_, Body>(BODY, twice), Err(StoreError::Internal));
        let more = [("seq", Value::Integer(1)), ("other", Value::Null)];
        assert_eq!(mine.one::<_, Body>(BODY, more), Err(StoreError::Internal));
        assert_eq!(mine.one::<_, Body>(BODY, seq(3)), Ok(None));
        let after = [("after", Value::Integer(0))];
        assert_eq!(mine.one::<_, Num>(PAGE, after), Err(StoreError::Internal));
        assert_eq!(mine.now(), tx.now());
        Ok::<_, StoreError>(())
    });
    done.await.unwrap();
}

#[tokio::test]
async fn a_row_refers_to_one_of_its_own_scope() {
    let athanor = ids().0;
    let opening = home(&testkit::clock()).await;
    let cap = opening.cap;
    let done = opening.store.write(Lane::Normal, move |tx| {
        let (mine, theirs) = (testkit::athanor(tx, athanor), testkit::athanor(tx, other()));
        let (mine, theirs) = (tx.athanor(&mine), tx.athanor(&theirs));
        let broke = |statement| Err(StoreError::Constraint { statement });
        add(&mine, 1, "a")?;
        add(&theirs, 1, "a")?;
        add(&theirs, 2, "b")?;
        // The parent is looked for with the owner beside it: 2 is another's.
        let tag = |seq| [("seq", Value::Integer(seq)), ("tag", Value::Text("t"))];
        assert_eq!(mine.run(TAG, tag(2)), broke("TAG"));
        assert_eq!(mine.run(TAG, tag(1)), Ok(Changed(1)));
        assert_eq!(mine.run(TAG, tag(1)), broke("TAG"));
        // A row that is referred to stays, and so it does for nobody else.
        assert_eq!(mine.run(DROP, seq(1)), broke("DROP"));
        assert_eq!(theirs.run(DROP, seq(1)), Ok(Changed(1)));
        // One that cascades takes what refers to it along.
        let mark = [("seq", Value::Integer(2)), ("mark", Value::Text("m"))];
        assert_eq!(theirs.run(MARK, mark), Ok(Changed(1)));
        assert_eq!(theirs.run(DROP, seq(2)), Ok(Changed(1)));
        add(&theirs, 2, "again")?;
        assert_eq!(theirs.run(MARK, mark), Ok(Changed(1)));
        // A parent in a domain below, which nobody else reads.
        let book = [("book", Value::Integer(1)), ("title", Value::Text("A"))];
        let nobody = testkit::athanor(tx, AthanorId::mint(1, [8; 10]));
        assert_eq!(tx.athanor(&nobody).run(BOOK, book), broke("BOOK"));
        assert_eq!(mine.run(BOOK, book), Ok(Changed(1)));
        let id = athanor.to_string();
        let leave = tx
            .security(&cap)
            .run(LEAVE, [("athanor_id", Value::Text(&id))]);
        assert_eq!(leave, broke("LEAVE"));
        // Each of those left the transaction as it was before it.
        assert_eq!(notes(&mine), Ok(vec![1]));
        Ok::<_, StoreError>(())
    });
    done.await.unwrap();
}

fn found(rows: &impl ScopedRead, words: &str) -> Result<Vec<i64>, StoreError> {
    let found: Vec<Num> = rows.many(FIND, [("words", Value::Text(words))])?;
    Ok(found.into_iter().map(|Num(seq)| seq).collect())
}

#[tokio::test]
async fn a_search_finds_a_scopes_own_rows_as_they_are_now() {
    let athanor = ids().0;
    let store = home(&testkit::clock()).await.store;
    let done = store.write(Lane::Normal, move |tx| {
        let (mine, theirs) = (testkit::athanor(tx, athanor), testkit::athanor(tx, other()));
        let (mine, theirs) = (tx.athanor(&mine), tx.athanor(&theirs));
        add(&mine, 1, "a red kite")?;
        add(&mine, 2, "kite kite kite")?;
        add(&theirs, 3, "their kite")?;
        assert_eq!(found(&mine, "kite")?, [2, 1]);
        assert_eq!(found(&theirs, "kite")?, [3]);
        assert_eq!(found(&mine, "their"), Ok(vec![]));
        let edit = [
            ("seq", Value::Integer(1)),
            ("body", Value::Text("a red fox")),
        ];
        mine.run(EDIT, edit)?;
        mine.run(DROP, seq(2))?;
        assert_eq!(found(&mine, "kite"), Ok(vec![]));
        assert_eq!(found(&mine, "fox"), Ok(vec![1]));
        assert_eq!(found(&theirs, "kite"), Ok(vec![3]));
        Ok::<_, StoreError>(())
    });
    done.await.unwrap();
}

#[tokio::test]
async fn a_purge_deletes_all_a_scope_has_and_nothing_else() {
    let athanor = ids().0;
    let opening = home(&testkit::clock()).await;
    let cap = opening.cap;
    let done = opening.store.write(Lane::Normal, move |tx| {
        let (mine, theirs) = (testkit::athanor(tx, athanor), testkit::athanor(tx, other()));
        let (mine, theirs) = (tx.athanor(&mine), tx.athanor(&theirs));
        for rows in [&mine, &theirs] {
            add(rows, 1, "a kite")?;
            // A chain, each answering the one before it.
            for at in 2..=4 {
                let row = [
                    ("seq", Value::Integer(at)),
                    ("answers", Value::Integer(at - 1)),
                    ("body", Value::Text("so it is")),
                ];
                rows.run(ADD, row)?;
            }
            rows.run(TAG, [("seq", Value::Integer(1)), ("tag", Value::Text("t"))])?;
            rows.run(
                MARK,
                [("seq", Value::Integer(4)), ("mark", Value::Text("m"))],
            )?;
            rows.run(
                BOOK,
                [("book", Value::Integer(1)), ("title", Value::Text("A"))],
            )?;
        }
        let gone = PurgeCap::mint(&cap, tx, athanor_scope());
        let purge = tx.purge(&gone);
        let mut rounds = 0;
        while purge.rows::<NoteTables>(3)? == Purged::More {
            rounds += 1;
        }
        // Seven rows, three at a time.
        assert_eq!(rounds, 2);
        assert_eq!(notes(&mine), Ok(vec![]));
        assert_eq!(mine.many::<_, Num>(BOOKS, ()), Ok(vec![]));
        assert_eq!(found(&mine, "kite"), Ok(vec![]));
        assert_eq!(notes(&theirs), Ok(vec![1, 2, 3, 4]));
        assert_eq!(theirs.many::<_, Num>(BOOKS, ()), Ok(vec![Num(1)]));
        assert_eq!(found(&theirs, "kite"), Ok(vec![1]));
        assert_eq!(purge.rows::<NoteTables>(1), Ok(Purged::Done));
        Ok::<_, StoreError>(())
    });
    done.await.unwrap();
}
