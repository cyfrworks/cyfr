// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whether a domain says of each table what the words in it were written from.
//! A turn or a run may write anything it had read, so what it writes is kept
//! with that (`SECURITY.md` §7), and a table that is added later says so too, or
//! why it need not.

use std::collections::BTreeSet;

use crate::domain::{Shape, SourceColumn, Sourceless, Statement, Table, TableScope};

/// What a domain declares of its words, and its statements.
pub(super) struct Said<'a> {
    pub(super) tables: &'a [Table],
    pub(super) sources: &'a [SourceColumn],
    pub(super) sourceless: &'a [Sourceless],
    pub(super) statements: &'a [Statement],
}

/// Fails unless each tenant's table is declared, by the columns its words have
/// their sources in or by why it has none, and every statement that writes some
/// of those words writes their column with them. A table may have more than one
/// such column, each for words of its own.
pub(super) fn are_said(said: &Said<'_>) -> Result<(), String> {
    let (mut declared, mut told) = (BTreeSet::new(), BTreeSet::new());
    for SourceColumn { table, words, .. } in said.sources {
        declared.insert(*table);
        if let Some(word) = words.iter().find(|word| !told.insert((*table, **word))) {
            return Err(format!("{word} of {table} is declared twice"));
        }
    }
    for Sourceless { table, .. } in said.sourceless {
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
    said.sources
        .iter()
        .try_for_each(|kept| are_written(kept, said.statements))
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
            Shape::Insert { table: of, columns } if of == table => columns.to_vec(),
            Shape::Update { table: of, set, .. } if of == table => assigned(set),
            _ => continue,
        };
        for word in words.iter().filter(|word| writes.contains(word)) {
            if !writes.contains(column) {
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

/// The columns that `set` puts something in: one it empties is left out.
fn assigned(set: &str) -> Vec<&str> {
    let (mut parts, mut from) = (Vec::new(), 0);
    let (mut depth, mut is_quoted) = (0, false);
    for (at, letter) in set.char_indices() {
        match letter {
            '\'' => is_quoted = !is_quoted,
            '(' if !is_quoted => depth += 1,
            ')' if !is_quoted => depth -= 1,
            ',' if !is_quoted && depth == 0 => {
                parts.push(&set[from..at]);
                from = at + 1;
            }
            _ => {}
        }
    }
    parts.push(&set[from..]);
    let parts = parts.into_iter().filter_map(|part| part.split_once('='));
    let puts = parts.filter(|(_, value)| !["NULL", "''"].contains(&value.trim()));
    puts.map(|(column, _)| column.trim()).collect()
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
            name: "try_locks",
            scope: TableScope::Home,
        },
    ];
    const KEPT: &[SourceColumn] = &[SourceColumn {
        table: "try_rows",
        words: &["title", "body"],
        column: "source_scopes",
    }];
    const ADD: Statement = Statement {
        name: "ADD",
        shape: Shape::Insert {
            table: "try_rows",
            columns: &["seq", "title", "body", "source_scopes"],
        },
    };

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

    fn says(
        sources: &[SourceColumn],
        sourceless: &[Sourceless],
        statements: &[Statement],
    ) -> Result<(), String> {
        are_said(&Said {
            tables: ROWS,
            sources,
            sourceless,
            statements,
        })
    }

    #[test]
    fn each_tenants_table_is_declared_once_and_no_other_is() {
        const NONE: &[Sourceless] = &[Sourceless {
            table: "try_rows",
            why: "Numbers alone.",
        }];
        const LOCKS: &[Sourceless] = &[Sourceless {
            table: "try_locks",
            why: "Numbers alone.",
        }];
        const GONE: &[Sourceless] = &[Sourceless {
            table: "try_gone",
            why: "Numbers alone.",
        }];
        assert_eq!(says(KEPT, &[], &[ADD]), Ok(()));
        assert_eq!(says(&[], NONE, &[ADD]), Ok(()));
        for (sources, sourceless, why) in [
            (
                &[][..],
                &[][..],
                "try_rows does not say what the words in it were written from",
            ),
            (KEPT, NONE, "try_rows is declared twice"),
            (KEPT, LOCKS, "try_locks is no tenant's"),
            (KEPT, GONE, "try_gone is no table here"),
        ] {
            assert_eq!(says(sources, sourceless, &[ADD]), Err(why.to_owned()));
        }
    }

    /// What a thing says and what it is called may be written from different
    /// things, and a statement may write the one and not the other.
    #[test]
    fn a_table_may_keep_apart_what_its_words_were_written_from() {
        const fn kept(words: &'static [&'static str], column: &'static str) -> SourceColumn {
            SourceColumn {
                table: "try_rows",
                words,
                column,
            }
        }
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
        assert_eq!(says(APART, &[], &[named, written]), Ok(()));
        let swapped = sets("title = :title, source_scopes = :source_scopes");
        for (sources, statements, why) in [
            (
                APART,
                &[named, written, swapped][..],
                "SET writes title of try_rows without title_scopes",
            ),
            (TWICE, &[ADD], "title of try_rows is declared twice"),
        ] {
            assert_eq!(says(sources, &[], statements), Err(why.to_owned()));
        }
    }

    #[test]
    fn whatever_writes_the_words_writes_what_they_were_written_from() {
        const BARE: Statement = Statement {
            name: "BARE",
            shape: Shape::Insert {
                table: "try_rows",
                columns: &["seq", "title"],
            },
        };
        const TITLED: Statement = Statement {
            name: "TITLED",
            shape: Shape::Insert {
                table: "try_rows",
                columns: &["seq", "title", "source_scopes"],
            },
        };
        for (statements, comes_to) in [
            (
                &[ADD, sets("body = :body, source_scopes = :source_scopes")][..],
                Ok(()),
            ),
            // What puts no words there has none to say the sources of.
            (&[ADD, sets("seq = :seq, body = '', title = NULL")], Ok(())),
            (
                &[ADD, sets("title = coalesce(:title, 'a, body = b')")],
                Err("SET writes title of try_rows without source_scopes"),
            ),
            (
                &[ADD, BARE],
                Err("BARE writes title of try_rows without source_scopes"),
            ),
            (&[TITLED], Err("nothing writes body of try_rows")),
        ] {
            let comes_to = comes_to.map_err(str::to_owned);
            assert_eq!(says(KEPT, &[], statements), comes_to, "{statements:?}");
        }
    }
}
