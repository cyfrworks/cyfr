// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Trying what a domain declared, on rows that are the same in every scope
//! but for whose they are: a statement that shows, counts or changes one of
//! another scope comes to something else once that scope is there.

use std::time::Duration;

use prima::{AthanorId, PersonId, ScopeId, SharedThreadId};

use super::{clock, terms, told};
use crate::domain::{DomainSpec, Table};
use crate::engine::{Engine, Place};
use crate::error::StoreError;
use crate::guard::{Reach, owner};
use crate::open::{self, Terms};
use crate::plan::Plan;
use crate::schema::{self, Column};
use crate::sql;
use crate::tx::{Params, Purged, Value};

/// What each parameter is, one after the other. The rows hold 1 and 2.
const VALUES: [Value<'_>; 4] = [
    Value::Integer(0),
    Value::Integer(1),
    Value::Text("1"),
    Value::Null,
];

/// Runs every statement of `spec` as `testkit::check` says, in homes on
/// which `after` was run once they were open.
pub(super) fn compare(spec: DomainSpec, after: &str) -> Result<(), String> {
    let [mine, other] = [1, 2].map(|it| ScopeId::Athanor(AthanorId::mint(1, [it; 10])));
    let [thread, beside] = [3, 4].map(|it| ScopeId::Shared(SharedThreadId::mint(1, [it; 10])));
    let person = PersonId::mint(1, [5; 10]);
    for (place, scopes) in [
        (Place::Athanor(mine), [mine, other, thread, beside]),
        (Place::Shared(thread, person), [thread, beside, mine, other]),
    ] {
        let alone = Bench::of(spec, &scopes[..1])?;
        let crowded = Bench::of(spec, &scopes)?;
        for bench in [&alone, &crowded] {
            bench.engine.db.batch(after).expect("a test's own SQL");
        }
        let others = crowded.others();
        for plan in alone.engine.plans.of_domain(spec.prefix) {
            // Two that both fail came to the same, so what is run must be
            // fit to be: it was judged once, and is prepared to run again.
            let db = &alone.engine.db;
            let prepared = db.under(plan.mode.clone(), None, |conn| {
                conn.prepare(&plan.sql).map(drop)
            });
            prepared.map_err(|why| format!("{} does not run: {why}", plan.statement.name))?;
            for value in VALUES.iter().filter(|_| place.admits(plan.reach)) {
                let one = alone.run(plan, place, *value);
                let all = crowded.run(plan, place, *value);
                let how = if one.answer == Err(StoreError::Timeout) {
                    "does not end"
                } else if one.answer != all.answer {
                    "shows another scope's rows"
                } else if one.own != all.own {
                    "goes by another scope's rows"
                } else if all.others != others {
                    "changes another scope's rows"
                } else {
                    continue;
                };
                return Err(format!("{} {how}", plan.statement.name));
            }
        }
        crowded.purges()?;
    }
    Ok(())
}

/// A home of one domain, filled, for trying its statements in.
struct Bench {
    engine: Engine,
    spec: DomainSpec,
    scope: ScopeId,
}

/// What a statement came to.
struct Outcome {
    answer: Result<(Vec<String>, u64), StoreError>,
    own: Vec<String>,
    others: Vec<String>,
}

/// The same value for every parameter there is.
struct Same<'v>(Vec<&'static str>, Value<'v>);

impl Params for Same<'_> {
    fn each(&self, bind: &mut dyn FnMut(&'static str, Value<'_>)) {
        self.0.iter().for_each(|name| bind(name, self.1));
    }
}

impl Bench {
    /// The first of `scopes` is the one it is about. What the rows of other
    /// domains and a `CHECK` ask of a row is not known here, so neither is
    /// asked.
    fn of(spec: DomainSpec, scopes: &[ScopeId]) -> Result<Self, String> {
        let terms = Terms {
            // SQLite looks at the time once in many steps, and a statement
            // of a few rows ends before it does.
            budget: Some(Duration::from_millis(50)),
            ..terms(&clock(), None, std::slice::from_ref(&spec))
        };
        let rules = "PRAGMA foreign_keys = OFF; PRAGMA ignore_check_constraints = ON";
        let (engine, _) = open::bench(&terms, rules).map_err(|fault| told(&fault))?;
        let bench = Self {
            engine,
            spec,
            scope: scopes[0],
        };
        for table in spec.tables {
            match owner(table.scope) {
                None => bench.fill(table, None),
                Some(_) => scopes
                    .iter()
                    .filter(|scope| Reach::by(**scope).covers(Reach::of(table.scope)))
                    .for_each(|scope| bench.fill(table, Some(*scope))),
            }
        }
        Ok(bench)
    }

    /// Two rows of `scope`, the same as every other's but for whose they
    /// are.
    fn fill(&self, table: &Table, scope: Option<ScopeId>) {
        let columns = schema::columns(&self.engine.db, table.name).expect("the table is there");
        let columns: Vec<_> = columns.iter().filter(|column| !column.computed).collect();
        let names: Vec<_> = columns
            .iter()
            .map(|column| sql::name(&column.name))
            .collect();
        for row in 1..=2 {
            let value = |column: &&Column| match (column.kind.as_str(), scope) {
                (_, Some(scope)) if Some(column.name.as_str()) == owner(table.scope) => {
                    sql::text(&scope.to_string())
                }
                ("TEXT", _) => sql::text(&row.to_string()),
                ("BLOB", _) => format!("x'0{row}'"),
                _ => row.to_string(),
            };
            let sql = format!(
                "INSERT OR IGNORE INTO {} ({}) VALUES ({})",
                sql::name(table.name),
                names.join(", "),
                columns.iter().map(value).collect::<Vec<_>>().join(", ")
            );
            self.engine.db.batch(&sql).expect("the row fits its table");
        }
    }

    /// Every row of a tenant's table of which `whose` holds.
    fn rows(&self, whose: &str) -> Vec<String> {
        let mut found = Vec::new();
        for table in self.spec.tables {
            let Some(owner) = owner(table.scope) else {
                continue;
            };
            let sql = format!(
                "SELECT * FROM main.{} WHERE {} {whose} ?",
                sql::name(table.name),
                sql::name(owner)
            );
            let rows = self.engine.db.rows(&sql, [self.scope.to_string()], |row| {
                let columns = row.as_ref().column_count();
                let values = (0..columns).map(|at| Ok(format!("{:?}", row.get_ref(at)?)));
                values.collect::<rusqlite::Result<Vec<_>>>()
            });
            let rows = rows.expect("the table is there");
            found.extend(rows.iter().map(|row| format!("{} {row:?}", table.name)));
        }
        found.sort();
        found
    }

    fn others(&self) -> Vec<String> {
        self.rows("<>")
    }

    /// Runs one statement and undoes it.
    fn run(&self, plan: &Plan, place: Place, value: Value<'_>) -> Outcome {
        // A caller names what it binds in its own text. These few are kept
        // for as long as the test's process runs.
        let names = plan.params.iter().filter(|name| *name != "seat");
        let params = Same(names.map(|name| &*name.clone().leak()).collect(), value);
        let mut rows = Vec::new();
        self.engine.db.batch("BEGIN").expect("none is open");
        self.engine.db.limit(self.engine.budget);
        let ran = self.engine.run(plan, place, &params, &mut |row| {
            rows.push(format!("{row:?}"));
            Ok(())
        });
        self.engine.db.limit(None);
        rows.sort();
        let outcome = Outcome {
            answer: ran.map(|changed| (rows, changed.0)),
            own: self.rows("="),
            others: self.others(),
        };
        self.engine.broken.take();
        if self.engine.db.in_transaction() {
            self.engine.db.batch("ROLLBACK").expect("one is open");
        }
        outcome
    }

    /// Deletes the scope a row at a time, and fails unless it is gone and
    /// nothing else is.
    fn purges(&self) -> Result<(), String> {
        let (mut left, others) = (self.rows("=").len(), self.others());
        self.engine.db.batch("BEGIN").expect("none is open");
        while self.engine.purge(self.spec.prefix, self.scope, 1) == Ok(Purged::More) {
            let now = self.rows("=").len();
            if now + 1 != left {
                return Err(format!("a purge of one row left {now} of {left}"));
            }
            left = now;
        }
        self.engine.db.batch("COMMIT").expect("one is open");
        if left != 0 {
            return Err(format!("a purge leaves {:?}", self.rows("=")));
        }
        if self.others() != others {
            return Err("a purge deletes another scope's rows".to_owned());
        }
        for index in self.spec.search {
            let name = sql::name(index.name);
            let sql = format!("INSERT INTO {name} ({name}, rank) VALUES ('integrity-check', 1)");
            let whole = self.engine.db.batch(&sql);
            whole.map_err(|why| format!("{} is not as its table is: {why}", index.name))?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Migration, Shape, Statement, TableScope};

    const fn query(name: &'static str, sql: &'static str) -> Statement {
        Statement {
            name,
            shape: Shape::Query { sql },
        }
    }

    const SPEC: DomainSpec = DomainSpec {
        prefix: "try_",
        after: &[],
        migrations: &[Migration {
            name: "0001_rows",
            sql: "CREATE TABLE try_rows (scope_id TEXT NOT NULL, seq INTEGER NOT NULL, \
                  PRIMARY KEY (scope_id, seq)) STRICT",
        }],
        tables: &[Table {
            name: "try_rows",
            scope: TableScope::Either,
        }],
        blobs: &[],
        search: &[],
        statements: &[query("ROWS", "SELECT t.seq FROM own_try_rows t")],
        emits: &[],
        consumers: &[],
    };

    fn with(statements: &'static [Statement]) -> DomainSpec {
        DomainSpec { statements, ..SPEC }
    }

    /// The rules a statement is judged by leave nothing for this to find.
    /// So it is shown a view and a trigger that no home has.
    #[test]
    fn a_view_or_a_change_that_reaches_another_scope_is_found() {
        assert_eq!(compare(SPEC, ""), Ok(()));
        let view = |rows: &str| {
            format!("DROP VIEW own_try_rows; CREATE TEMP VIEW own_try_rows AS SELECT {rows}")
        };
        let all = view("* FROM main.try_rows WHERE scope_id > ''");
        assert_eq!(
            compare(SPEC, &all),
            Err("ROWS shows another scope's rows".to_owned())
        );
        const COUNT: Statement = query("COUNT", "SELECT count(*) AS n FROM own_try_rows");
        let count = with(&[COUNT]);
        assert_eq!(compare(count, ""), Ok(()));
        assert_eq!(
            compare(count, &all),
            Err("COUNT shows another scope's rows".to_owned())
        );
        let drop = with(&[Statement {
            name: "DROP",
            shape: Shape::Delete {
                table: "try_rows",
                condition: "seq = :seq",
            },
        }]);
        assert_eq!(compare(drop, ""), Ok(()));
        let spreads = "CREATE TEMP TRIGGER spreads AFTER DELETE ON main.try_rows \
                       BEGIN DELETE FROM try_rows WHERE seq = old.seq; END";
        assert_eq!(
            compare(drop, spreads),
            Err("DROP changes another scope's rows".to_owned())
        );
    }

    #[test]
    fn a_query_without_an_end_is_found() {
        let endless = "WITH RECURSIVE n (i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) \
                       SELECT count(*) AS n FROM n, own_try_rows";
        let spec = DomainSpec {
            statements: Box::leak(Box::new([query("ENDLESS", endless)])),
            ..SPEC
        };
        assert_eq!(compare(spec, ""), Err("ENDLESS does not end".to_owned()));
    }
}
