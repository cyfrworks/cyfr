// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whether a domain says of each table what the words in it were written from.
//! A turn or a run may write anything it had read, so what it writes is kept
//! with that (`SECURITY.md` §7), and a table that is added later says so too, or
//! why it need not.

use std::collections::BTreeSet;

use crate::db::Db;
use crate::domain::{Shape, SourceColumn, Sourceless, Statement, Table, TableScope};
use crate::schema;
use crate::sql::Text;

/// What a domain declares of its words, and its statements.
pub(super) struct Said<'a> {
    pub(super) tables: &'a [Table],
    pub(super) sources: &'a [SourceColumn],
    pub(super) sourceless: &'a [Sourceless],
    pub(super) statements: &'a [Statement],
}

/// Whether `column` of `table` holds sources, by its type: the list itself is
/// text, and a number is one where it is that of a row which has the list.
pub(super) fn holds_sources(db: &Db, table: &str, column: &str) -> rusqlite::Result<bool> {
    let is_text = |table: &str, column: &str| {
        let columns = schema::columns(db, table)?;
        let mut columns = columns.iter();
        Ok::<_, rusqlite::Error>(
            columns.any(|it| alike(&it.name, column) && alike(&it.kind, "TEXT")),
        )
    };
    if is_text(table, column)? {
        return Ok(true);
    }
    for reference in schema::references(db, table)? {
        let mut own = reference.columns.iter();
        if own.any(|(name, _)| alike(name, column)) && is_text(&reference.parent, "source_scopes")?
        {
            return Ok(true);
        }
    }
    Ok(false)
}

/// As SQLite compares two names.
fn alike(one: &str, other: &str) -> bool {
    one.eq_ignore_ascii_case(other)
}

/// Fails unless each tenant's table is declared, by the columns its words have
/// their sources in or by why it has none, and every statement that writes some
/// of those words is given their sources with them. A table may have more than
/// one such column, each for words of its own. `holds` says of a table's column
/// whether it can have them.
pub(super) fn are_said(said: &Said<'_>, holds: impl Fn(&str, &str) -> bool) -> Result<(), String> {
    let (mut declared, mut told) = (BTreeSet::new(), BTreeSet::new());
    for SourceColumn { table, words, .. } in said.sources {
        declared.insert(*table);
        if words.is_empty() {
            return Err(format!("{table} names no words"));
        }
        if let Some(word) = words.iter().find(|word| !told.insert((*table, **word))) {
            return Err(format!("{word} of {table} is declared twice"));
        }
    }
    for Sourceless { table, why } in said.sourceless {
        if why.trim().is_empty() {
            return Err(format!("{table} does not say why it has none"));
        }
        if !declared.insert(*table) {
            return Err(format!("{table} is declared twice"));
        }
    }
    for Table { name, scope } in said.tables {
        let is_a_tenants = match scope {
            TableScope::Athanor | TableScope::Shared | TableScope::Either => true,
            TableScope::Home | TableScope::Security => false,
        };
        match (is_a_tenants, declared.remove(name)) {
            (true, true) | (false, false) => {}
            (true, false) => {
                return Err(format!(
                    "{name} does not say what the words in it were written from"
                ));
            }
            (false, true) => return Err(format!("{name} is no tenant's")),
        }
    }
    if let Some(name) = declared.into_iter().next() {
        return Err(format!("{name} is no table here"));
    }
    for kept in said.sources {
        let SourceColumn { table, column, .. } = kept;
        let mut words = told.iter().filter(|(of, _)| of == table);
        if words.any(|(_, word)| alike(word, column)) || !holds(table, column) {
            return Err(format!("{column} of {table} holds no sources"));
        }
        are_written(kept, said.statements)?;
    }
    Ok(())
}

fn are_written(kept: &SourceColumn, statements: &[Statement]) -> Result<(), String> {
    let SourceColumn {
        table,
        words,
        column,
    } = kept;
    let mut written = BTreeSet::new();
    for Statement { name, shape } in statements {
        let writes = match shape {
            Shape::Insert { table: of, columns } if of == table => {
                columns.iter().map(|it| ((*it).to_owned(), true)).collect()
            }
            Shape::Update { table: of, set, .. } if of == table => assigned(set)?,
            _ => continue,
        };
        let has = |what: &str| writes.iter().find(|(it, _)| alike(it, what));
        for word in words.iter().filter(|word| has(word).is_some()) {
            if !has(column).is_some_and(|(_, is_given)| *is_given) {
                return Err(format!("{name} writes {word} of {table} without {column}"));
            }
            written.insert(*word);
        }
    }
    match words.iter().find(|word| !written.contains(*word)) {
        Some(word) => Err(format!("nothing writes {word} of {table}")),
        None => Ok(()),
    }
}

/// The columns that `set` puts something in, as Arca reads them for the
/// statement it makes, and whether that is of what the statement is given: what
/// was there, or what is always the same, is none. One it empties is left out.
fn assigned(set: &str) -> Result<Vec<(String, bool)>, String> {
    let mut puts = Vec::new();
    for (column, value) in Text::read(set)?.assignments()? {
        if !alike(value, "NULL") && value != "''" {
            puts.push((column, Text::read(value)?.is_given()));
        }
    }
    Ok(puts)
}

#[cfg(test)]
mod tests {
    use super::*;

    const ROWS: &[Table] = &[
        Table {
            name: "try_rows",
            scope: TableScope::Either,
        },
        Table {
            name: "try_counts",
            scope: TableScope::Either,
        },
        Table {
            name: "try_locks",
            scope: TableScope::Home,
        },
    ];
    const COUNTS: Sourceless = none("try_counts", "Numbers alone.");
    const ADD: Statement = adds("ADD", &["seq", "title", "body", "source_scopes"]);

    const fn none(table: &'static str, why: &'static str) -> Sourceless {
        Sourceless { table, why }
    }

    const fn kept(words: &'static [&'static str], column: &'static str) -> SourceColumn {
        SourceColumn {
            table: "try_rows",
            words,
            column,
        }
    }

    const KEPT: SourceColumn = kept(&["title", "body"], "source_scopes");

    const fn adds(name: &'static str, columns: &'static [&'static str]) -> Statement {
        Statement {
            name,
            shape: Shape::Insert {
                table: "try_rows",
                columns,
            },
        }
    }

    const fn sets(set: &'static str) -> Statement {
        Statement {
            name: "SET",
            shape: Shape::Update {
                table: "try_rows",
                set,
                condition: "seq = :seq",
            },
        }
    }

    /// Every column but `seq` is of the type that sources have.
    fn says(
        sources: &[SourceColumn],
        sourceless: &[Sourceless],
        statements: &[Statement],
    ) -> Result<(), String> {
        let said = Said {
            tables: ROWS,
            sources,
            sourceless,
            statements,
        };
        are_said(&said, |_, column| column != "seq")
    }

    #[test]
    fn each_tenants_table_is_declared_once_and_no_other_is() {
        assert_eq!(says(&[KEPT], &[COUNTS], &[ADD]), Ok(()));
        for (sources, sourceless, why) in [
            (
                &[][..],
                &[COUNTS][..],
                "try_rows does not say what the words in it were written from",
            ),
            (
                &[KEPT],
                &[COUNTS, none("try_rows", "Numbers alone.")],
                "try_rows is declared twice",
            ),
            (
                &[KEPT],
                &[COUNTS, none("try_locks", "Numbers alone.")],
                "try_locks is no tenant's",
            ),
            (
                &[KEPT],
                &[COUNTS, none("try_gone", "Numbers alone.")],
                "try_gone is no table here",
            ),
            (
                &[KEPT],
                &[none("try_counts", " ")],
                "try_counts does not say why it has none",
            ),
            (
                &[kept(&[], "source_scopes")],
                &[COUNTS],
                "try_rows names no words",
            ),
            (
                &[kept(&["title", "body"], "body")],
                &[COUNTS],
                "body of try_rows holds no sources",
            ),
            (
                &[kept(&["title", "body"], "seq")],
                &[COUNTS],
                "seq of try_rows holds no sources",
            ),
        ] {
            assert_eq!(says(sources, sourceless, &[ADD]), Err(why.to_owned()));
        }
    }

    /// What a thing says and what it is called may be written from different
    /// things, and a statement may write the one and not the other.
    #[test]
    fn a_table_may_keep_apart_what_its_words_were_written_from() {
        const APART: &[SourceColumn] = &[
            kept(&["title"], "title_scopes"),
            kept(&["body"], "source_scopes"),
        ];
        const TWICE: &[SourceColumn] = &[
            kept(&["title"], "title_scopes"),
            kept(&["title", "body"], "source_scopes"),
        ];
        let named = sets("title = :title, title_scopes = :title_scopes");
        let written = sets("body = :body, source_scopes = :source_scopes");
        assert_eq!(says(APART, &[COUNTS], &[named, written]), Ok(()));
        let swapped = sets("title = :title, source_scopes = :source_scopes");
        for (sources, statements, why) in [
            (
                APART,
                &[named, written, swapped][..],
                "SET writes title of try_rows without title_scopes",
            ),
            (TWICE, &[ADD], "title of try_rows is declared twice"),
        ] {
            assert_eq!(says(sources, &[COUNTS], statements), Err(why.to_owned()));
        }
    }

    /// However the statement spells it, and whatever else it does. What was
    /// there already, or is always the same, says nothing of whoever writes.
    #[test]
    fn whatever_writes_the_words_is_given_what_they_were_written_from() {
        const TITLE: &str = "SET writes title of try_rows without source_scopes";
        const BODY: &str = "SET writes body of try_rows without source_scopes";
        for (set, comes_to) in [
            ("body = :body, source_scopes = :source_scopes", Ok(())),
            ("BODY = :body, \"Source_Scopes\" = :source_scopes", Ok(())),
            (
                "body = :body, source_scopes = CASE WHEN n = 1 THEN :more ELSE source_scopes END",
                Ok(()),
            ),
            // What puts no words there has none to say the sources of.
            ("seq = :seq, body = '', title = null", Ok(())),
            ("title = coalesce(:title, 'a, body = b')", Err(TITLE)),
            ("\"body\" = :body", Err(BODY)),
            ("BODY = :body", Err(BODY)),
            ("body = :body, source_scopes = source_scopes", Err(BODY)),
            ("body = :body, source_scopes = '[]'", Err(BODY)),
        ] {
            let comes_to = comes_to.map_err(str::to_owned);
            assert_eq!(
                says(&[KEPT], &[COUNTS], &[ADD, sets(set)]),
                comes_to,
                "{set}"
            );
        }
        let titled = adds("TITLED", &["seq", "title", "source_scopes"]);
        for (statements, why) in [
            (
                &[ADD, adds("BARE", &["seq", "title"])][..],
                "BARE writes title of try_rows without source_scopes",
            ),
            (&[titled], "nothing writes body of try_rows"),
        ] {
            assert_eq!(says(&[KEPT], &[COUNTS], statements), Err(why.to_owned()));
        }
    }

    /// The list itself, or the number of a row that has it.
    #[test]
    fn a_column_holds_sources_by_its_type() {
        let home = super::super::bench::opens(&[]).unwrap();
        let tables = "CREATE TABLE try_lists (n INTEGER PRIMARY KEY, source_scopes TEXT NOT NULL) STRICT;
             CREATE TABLE try_names (n INTEGER PRIMARY KEY, name TEXT NOT NULL) STRICT;
             CREATE TABLE try_rows (n INTEGER, body TEXT, source_scopes TEXT, \"of\" INTEGER, named INTEGER,
                 FOREIGN KEY (\"of\") REFERENCES try_lists (n), FOREIGN KEY (named) REFERENCES try_names (n)) STRICT;";
        home.db.batch(tables).unwrap();
        let holds = |column: &str| holds_sources(&home.db, "try_rows", column).unwrap();
        assert!(holds("source_scopes") && holds("of"));
        assert!(!holds("n") && !holds("named") && !holds("gone"));
    }
}
