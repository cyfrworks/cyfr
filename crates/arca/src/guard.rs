// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a statement may touch, asked by SQLite of each thing it does: as it
//! is prepared and, for a full-text index, again as it runs.

use std::collections::HashMap;
use std::sync::Arc;

use prima::ScopeId;
use rusqlite::hooks::{AuthAction, AuthContext};

use crate::domain::{DomainSpec, Export, RowBytes, SearchIndex, Shape, Table, TableScope};
use crate::storage;

/// The view of a tenant's table that shows one scope's rows.
pub(crate) const OWN: &str = "own_";
/// The function by which those views know whose rows to show.
pub(crate) const SCOPE: &str = "arca_scope";

/// The functions a domain's statement may call. Each answers by its
/// arguments alone: a time or a random value is a parameter, and what looks
/// at the file, the machine or an index's global score is not here.
const FUNCTIONS: &[&str] = &[
    "->",
    "->>",
    "abs",
    "coalesce",
    "count",
    "glob",
    "group_concat",
    "hex",
    "ifnull",
    "iif",
    "instr",
    "json_array_length",
    "json_extract",
    "json_type",
    "json_valid",
    "length",
    "like",
    "lower",
    "ltrim",
    "max",
    "min",
    "nullif",
    "replace",
    "rtrim",
    "substr",
    "substring",
    "sum",
    "trim",
    "upper",
];

/// What FTS5 calls the tables it keeps an index in, after the index's name.
pub(crate) const SHADOWS: &[&str] = &["config", "content", "data", "docsize", "idx"];

/// What is being run.
#[derive(Debug, Clone, Default)]
pub(crate) enum Mode {
    /// Nothing is.
    #[default]
    Shut,
    /// Arca's own statement, on its own tables or the file as a whole.
    Own,
    /// A migration of the domain with this prefix.
    Migration(&'static str),
    /// Text the domain wrote, and nothing around it. `withs` are the names
    /// it gives to selects of its own, none of them anything else's.
    Declared {
        domain: &'static str,
        withs: Arc<[String]>,
    },
    /// A change Arca wrote, around pieces that passed as `Declared`.
    Change(&'static str),
    /// A search Arca wrote.
    Search(&'static SearchIndex),
}

/// The kinds of table a statement reads or writes. They say which
/// transactions it can run in.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct Reach {
    pub(crate) athanor: bool,
    pub(crate) shared: bool,
    pub(crate) either: bool,
    pub(crate) home: bool,
    pub(crate) security: bool,
}

impl Reach {
    pub(crate) fn add(&mut self, scope: TableScope) {
        *match scope {
            TableScope::Athanor => &mut self.athanor,
            TableScope::Shared => &mut self.shared,
            TableScope::Either => &mut self.either,
            TableScope::Home => &mut self.home,
            TableScope::Security => &mut self.security,
        } = true;
    }

    pub(crate) fn of(scope: TableScope) -> Self {
        let mut reach = Self::default();
        reach.add(scope);
        reach
    }

    /// Every kind of table `scope` has rows in.
    pub(crate) fn by(scope: ScopeId) -> Self {
        let own = match scope {
            ScopeId::Athanor(_) => TableScope::Athanor,
            ScopeId::Shared(_) => TableScope::Shared,
        };
        Self::of(own).and(Self::of(TableScope::Either))
    }

    /// Whether `other` has no kind that this has not.
    pub(crate) fn covers(self, other: Self) -> bool {
        self.and(other) == self
    }

    pub(crate) fn and(self, other: Self) -> Self {
        Self {
            athanor: self.athanor || other.athanor,
            shared: self.shared || other.shared,
            either: self.either || other.either,
            home: self.home || other.home,
            security: self.security || other.security,
        }
    }
}

/// The column of a tenant's table that says whose row it is.
pub(crate) const fn owner(scope: TableScope) -> Option<&'static str> {
    match scope {
        TableScope::Athanor => Some("athanor_id"),
        TableScope::Shared => Some("shared_thread_id"),
        TableScope::Either => Some("scope_id"),
        TableScope::Home | TableScope::Security => None,
    }
}

/// Everything a home's domains declared, by name. A name that is not here
/// is Arca's own, SQLite's, or of nothing.
#[derive(Debug)]
pub(crate) struct Names {
    tables: HashMap<&'static str, (&'static str, Table)>,
    indexes: Vec<(&'static str, &'static SearchIndex)>,
    /// Each domain, and those below it whose exported keys it may read.
    prefixes: Vec<(&'static str, &'static [&'static str])>,
    exports: Vec<&'static Export>,
    row_bytes: Vec<&'static RowBytes>,
    pub(crate) stored_bytes: String,
    /// None where no row gives way.
    pub(crate) yielding_bytes: Option<String>,
}

/// What SQLite calls a table, as its schema does.
fn plain(name: &str) -> String {
    name.to_ascii_lowercase()
}

impl Names {
    pub(crate) fn of(domains: &[DomainSpec]) -> Self {
        let tables = domains.iter().flat_map(|domain| {
            let named = domain.tables.iter();
            named.map(|table| (table.name, (domain.prefix, *table)))
        });
        let indexes = domains
            .iter()
            .flat_map(|domain| domain.search.iter().map(|index| (domain.prefix, index)));
        let row_bytes: Vec<_> = domains.iter().flat_map(|domain| domain.row_bytes).collect();
        Self {
            tables: tables.collect(),
            indexes: indexes.collect(),
            prefixes: domains.iter().map(|it| (it.prefix, it.after)).collect(),
            exports: domains.iter().flat_map(|domain| domain.exports).collect(),
            stored_bytes: storage::sum(&row_bytes),
            yielding_bytes: storage::yielding(&row_bytes),
            row_bytes,
        }
    }

    pub(crate) fn row_bytes(&self) -> &[&RowBytes] {
        &self.row_bytes
    }

    pub(crate) fn charges(&self, shape: Shape) -> bool {
        match shape {
            Shape::Insert { table, .. } | Shape::Update { table, .. } => {
                self.row_bytes.iter().any(|charge| charge.table == table)
            }
            _ => false,
        }
    }

    pub(crate) fn table(&self, name: &str) -> Option<(&'static str, Table)> {
        self.tables.get(name).copied()
    }

    /// The domain whose name this is: `aqua_memory_items` is not `aqua_`'s
    /// where there is an `aqua_memory_`.
    pub(crate) fn domain(&self, name: &str) -> Option<&'static str> {
        let prefixes = self.prefixes.iter().map(|(prefix, _)| *prefix);
        let own = prefixes.filter(|it| name.starts_with(it));
        own.max_by_key(|it| it.len())
    }

    /// The index `name` is, or is kept in.
    pub(crate) fn index(&self, name: &str) -> Option<(&'static str, &'static SearchIndex)> {
        let kept = |index: &SearchIndex| {
            name.strip_prefix(index.name).is_some_and(|rest| {
                rest.is_empty()
                    || rest
                        .strip_prefix('_')
                        .is_some_and(|it| SHADOWS.contains(&it))
            })
        };
        self.indexes.iter().find(|(_, index)| kept(index)).copied()
    }

    /// Whether `asked` may be done in `mode`.
    pub(crate) fn allows(&self, mode: &Mode, asked: &AuthContext<'_>) -> bool {
        match mode {
            Mode::Shut => false,
            Mode::Own => true,
            Mode::Migration(domain) => self.migrates(domain, &asked.action),
            Mode::Declared { domain, withs } => self.reads(domain, withs, asked),
            Mode::Change(domain) => self.changes(domain, asked),
            Mode::Search(index) => self.searches(index, &asked.action),
        }
    }

    /// Only the domain's own tables are made, changed and filled. What
    /// follows a table is Arca's to make: a view would show rows without
    /// their owner, and a trigger write them.
    fn migrates(&self, domain: &'static str, action: &AuthAction<'_>) -> bool {
        let own = |name: &str| self.domain(name) == Some(domain) && self.index(name).is_none();
        // SQLite keeps its schema in these, and writes them itself.
        let schema = ["sqlite_master", "sqlite_temp_master", "sqlite_sequence"];
        let kept = |name: &str| own(name) || schema.contains(&name);
        match action {
            AuthAction::Select => true,
            // It alters a table by functions of its own, which no statement
            // of anyone else's can call.
            AuthAction::Function { function_name } => {
                let name = plain(function_name);
                FUNCTIONS.contains(&name.as_str())
                    || name.starts_with("sqlite_")
                    || name == "printf"
            }
            AuthAction::CreateTable { table_name }
            | AuthAction::DropTable { table_name }
            | AuthAction::AlterTable { table_name, .. }
            | AuthAction::CreateIndex { table_name, .. }
            | AuthAction::DropIndex { table_name, .. } => own(table_name),
            AuthAction::Reindex { index_name } => own(index_name),
            AuthAction::Insert { table_name }
            | AuthAction::Delete { table_name }
            | AuthAction::Update { table_name, .. }
            | AuthAction::Read { table_name, .. } => kept(table_name),
            _ => false,
        }
    }

    /// The kind of table a domain's text reaches by naming `name`, or none
    /// where it may not. A tenant's table is named by its view alone. Besides
    /// the domain's own views and tables, those views are named of a domain
    /// below it whose table exports a key: what is read of one is that key.
    pub(crate) fn shown(&self, domain: &'static str, name: &str) -> Option<TableScope> {
        let (view, name) = match name.strip_prefix(OWN) {
            Some(name) => (true, name),
            None => (false, name),
        };
        let (of, table) = self.table(name)?;
        let named_so = view == owner(table.scope).is_some();
        let own = of == domain || (view && self.lends(domain, of, table.name));
        (named_so && own).then_some(table.scope)
    }

    /// Whether `domain` is above `of` and that one's `table` exports a key.
    fn lends(&self, domain: &str, of: &str, table: &str) -> bool {
        let mut prefixes = self.prefixes.iter();
        let below = prefixes.any(|(it, after)| *it == domain && after.contains(&of));
        below && self.exports.iter().any(|export| export.table == table)
    }

    /// Whether `name` is the view of another domain's table, of which
    /// `domain` reads the exported keys alone.
    pub(crate) fn is_lent(&self, domain: &str, name: &str) -> bool {
        let table = name.strip_prefix(OWN).and_then(|name| self.table(name));
        table.is_some_and(|(of, table)| of != domain && self.lends(domain, of, table.name))
    }

    /// Whether `column` is of a key the table of the view `name` exports.
    fn is_exported(&self, name: &str, column: &str) -> bool {
        let mut exports = self.exports.iter();
        exports.any(|it| name.strip_prefix(OWN) == Some(it.table) && it.key.contains(&column))
    }

    /// What `shown` says of a name, held of each thing SQLite does with it.
    /// It is not asked of every one: a column that `USING` or `NATURAL`
    /// matches is read without a word, which is why a text's names are
    /// looked at too (`plan::named`).
    fn reads(&self, domain: &'static str, withs: &[String], asked: &AuthContext<'_>) -> bool {
        // The table of the view that is being read, if it is one of the
        // domain's own.
        let by = asked.accessor.map(plain);
        let by = by.filter(|by| self.shown(domain, by).is_some());
        let by = by.as_deref().and_then(|by| by.strip_prefix(OWN));
        match asked.action {
            AuthAction::Select | AuthAction::Recursive => true,
            AuthAction::Function { function_name } => {
                let name = plain(function_name);
                FUNCTIONS.contains(&name.as_str()) || (name == SCOPE && by.is_some())
            }
            AuthAction::Read {
                table_name,
                column_name,
            } => {
                let name = plain(table_name);
                // A table no column of which is used is reported with none,
                // by the name it was written with and under whatever name
                // is being read then. No view leaves its owner's column
                // unused, so this is never one reading its table.
                let unused = column_name.is_empty();
                let its_view_reads = by == Some(name.as_str()) && !unused;
                let of_a_with = unused && asked.database_name.is_none() && withs.contains(&name);
                let shown = self.shown(domain, &name).is_some();
                let kept = self.is_lent(domain, &name) && !unused;
                let named = shown && (!kept || self.is_exported(&name, &plain(column_name)));
                its_view_reads || of_a_with || named
            }
            _ => false,
        }
    }

    /// Arca wrote the change, and the pieces of it were judged alone, so
    /// what is asked here is what it sets off: a foreign key reads the
    /// table it names, a cascade changes one of the same domain, and an
    /// index follows its table. Arca's accounting triggers adjust only the
    /// writer's temporary storage totals.
    fn changes(&self, domain: &'static str, asked: &AuthContext<'_>) -> bool {
        if matches!(
            asked.action,
            AuthAction::Read {
                table_name: storage::TOTALS,
                ..
            } | AuthAction::Update {
                table_name: storage::TOTALS,
                ..
            }
        ) {
            return asked.database_name == Some("temp")
                && asked
                    .accessor
                    .is_some_and(|name| name.starts_with(storage::ACCOUNTS));
        }
        let own = |name: &str| {
            let table = self.table(name).map(|(of, _)| of);
            table.or_else(|| self.index(name).map(|(of, _)| of)) == Some(domain)
        };
        match &asked.action {
            AuthAction::Select | AuthAction::Recursive | AuthAction::Function { .. } => true,
            AuthAction::Read { table_name, .. } => {
                let name = plain(table_name);
                let known = |name: &str| self.table(name).is_some() || self.index(name).is_some();
                known(name.strip_prefix(OWN).unwrap_or(&name)) || !self.stored(&name)
            }
            AuthAction::Insert { table_name } | AuthAction::Delete { table_name } => {
                own(table_name)
            }
            AuthAction::Update {
                table_name,
                column_name,
            } => {
                let table = self.table(table_name);
                own(table_name)
                    && table.is_none_or(|(_, table)| owner(table.scope) != Some(*column_name))
            }
            AuthAction::Pragma { pragma_name, .. } => *pragma_name == "data_version",
            _ => false,
        }
    }

    /// The index and what it is kept in, and the table it is over, which
    /// Arca's own words hold to one scope.
    fn searches(&self, index: &'static SearchIndex, action: &AuthAction<'_>) -> bool {
        match action {
            AuthAction::Select | AuthAction::Function { .. } => true,
            AuthAction::Read { table_name, .. } => {
                *table_name == index.table
                    || self.index(table_name).is_some_and(|(_, it)| it == index)
            }
            // How FTS5 learns that another connection changed the index.
            AuthAction::Pragma { pragma_name, .. } => *pragma_name == "data_version",
            _ => false,
        }
    }

    /// Whether `name` is of something the file keeps that no domain
    /// declared.
    fn stored(&self, name: &str) -> bool {
        name.starts_with("sqlite_")
            || name.starts_with("pragma_")
            || crate::schema::ARCA_TABLES.contains(&name)
    }
}
