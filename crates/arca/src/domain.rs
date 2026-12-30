// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a domain declares: its tables, its migrations and every statement
//! it will ever run.

use std::marker::PhantomData;

use crate::event::{ConsumerSpec, RecordKind};

/// Whose rows a table holds. A tenant's table begins its primary key with
/// its owner's column.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TableScope {
    /// One person's, by `athanor_id`.
    Athanor,
    /// One shared thread's, by `shared_thread_id`.
    Shared,
    /// Either's, by `scope_id`.
    Either,
    /// The home's own, read by its domain alone.
    Home,
    /// Sanctum's alone.
    Security,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Table {
    pub name: &'static str,
    pub scope: TableScope,
}

/// A key of a table that domains above may refer to and read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Export {
    pub table: &'static str,
    /// Its primary key, or another that no two rows share.
    pub key: &'static [&'static str],
}

/// A table whose rows each keep a blob alive, and how each says which and
/// whose: its digest, and the text of its `HolderId`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BlobColumn {
    pub table: &'static str,
    pub digest: &'static str,
    pub holder: &'static str,
}

/// An athanor table and the column that says how many bytes each row keeps.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RowBytes {
    pub table: &'static str,
    pub column: &'static str,
}

/// The columns of a tenant's table that hold what somebody wrote or named, and
/// the one that says what that was written from: every scope that a turn or a
/// run which wrote it had read, as a JSON list or by the number of a row that has
/// one, and none for what a person wrote (`SECURITY.md` §7). Every statement
/// that writes one of them is given that too.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SourceColumn {
    pub table: &'static str,
    pub words: &'static [&'static str],
    pub column: &'static str,
}

/// A tenant's table that keeps no sources, and why none are lost by it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Sourceless {
    pub table: &'static str,
    pub why: &'static str,
}

/// A full-text index over one column of a tenant's table.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SearchIndex {
    pub name: &'static str,
    pub table: &'static str,
    pub column: &'static str,
}

/// One file of a domain's `migrations/`, applied in the order of its name.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Migration {
    /// `0001_threads`.
    pub name: &'static str,
    pub sql: &'static str,
}

/// A domain's own marker. It is private to its crate, so no other crate can
/// name a statement of it.
pub trait Domain: Send + Sync + 'static {
    /// What the name of every table of it begins with.
    const PREFIX: &'static str;
    /// The domains whose migrations run before its own.
    const AFTER: &'static [&'static str];
    const MIGRATIONS: &'static [Migration];
    const TABLES: &'static [Table];
    /// The keys a domain above may refer to with a foreign key and, of a
    /// tenant's table, read through `own_<table>`. It is what this one holds
    /// still for others: a key that is not here may change, and no other
    /// column is another domain's to read.
    const EXPORTS: &'static [Export] = &[];
    /// The columns that keep a blob alive, each of a tenant's table. A blob is
    /// kept for its holder while a row has both its digest and that holder.
    const BLOBS: &'static [BlobColumn] = &[];
    const ROW_BYTES: &'static [RowBytes] = &[];
    /// Each tenant's table is in one of these two, and in the first once for
    /// each column that says what some of its words were written from
    /// (`testkit::check`).
    const SOURCES: &'static [SourceColumn] = &[];
    const SOURCELESS: &'static [Sourceless] = &[];
    const SEARCH: &'static [SearchIndex];
}

/// Every statement of a domain.
pub trait Statements: Domain {
    const ALL: &'static [Statement];
}

/// A statement without its domain, as opening a home prepares it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Statement {
    pub name: &'static str,
    pub shape: Shape,
}

/// What a statement does. Arca writes the owner's part of each.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Shape {
    /// Reads tenants' tables as `own_<table>` alone, and the domain's own
    /// `Home` tables by their names.
    Query { sql: &'static str },
    /// Finds the rows of a table by the words an index has of them, best
    /// first, and answers with every column of each. `words` is a parameter
    /// whose value is an FTS5 expression: what a person typed is quoted by
    /// whoever binds it. `from` is `own_<table>` and the name it is given.
    /// `condition` is of the row that was found and of no other: one it does
    /// not hold of takes no place within `limit`.
    Search {
        index: &'static str,
        words: &'static str,
        from: &'static str,
        condition: &'static str,
        limit: u32,
    },
    Insert {
        table: &'static str,
        columns: &'static [&'static str],
    },
    Update {
        table: &'static str,
        set: &'static str,
        condition: &'static str,
    },
    Delete {
        table: &'static str,
        condition: &'static str,
    },
}

/// A statement of `D` that reads.
pub struct Query<D> {
    statement: Statement,
    domain: PhantomData<fn() -> D>,
}

/// A statement of `D` that writes.
pub struct Change<D> {
    statement: Statement,
    domain: PhantomData<fn() -> D>,
}

impl<D: Domain> Query<D> {
    /// For `statements!`, which alone makes one.
    #[doc(hidden)]
    pub const fn declared(name: &'static str, shape: Shape) -> Self {
        Self {
            statement: Statement { name, shape },
            domain: PhantomData,
        }
    }

    pub const fn statement(&self) -> &Statement {
        &self.statement
    }
}

impl<D: Domain> Change<D> {
    /// For `statements!`, which alone makes one.
    #[doc(hidden)]
    pub const fn declared(name: &'static str, shape: Shape) -> Self {
        Self {
            statement: Statement { name, shape },
            domain: PhantomData,
        }
    }

    pub const fn statement(&self) -> &Statement {
        &self.statement
    }
}

/// A domain as `cyfrd` hands it to `Store::open`.
#[derive(Debug, Clone, Copy)]
pub struct DomainSpec {
    pub prefix: &'static str,
    pub after: &'static [&'static str],
    pub migrations: &'static [Migration],
    pub tables: &'static [Table],
    pub exports: &'static [Export],
    pub blobs: &'static [BlobColumn],
    pub row_bytes: &'static [RowBytes],
    pub search: &'static [SearchIndex],
    pub statements: &'static [Statement],
    /// The records its commits owe others.
    pub emits: &'static [RecordKind],
    pub consumers: &'static [ConsumerSpec],
}

impl DomainSpec {
    pub const fn of<D: Statements>() -> Self {
        Self {
            prefix: D::PREFIX,
            after: D::AFTER,
            migrations: D::MIGRATIONS,
            tables: D::TABLES,
            exports: D::EXPORTS,
            blobs: D::BLOBS,
            row_bytes: D::ROW_BYTES,
            search: D::SEARCH,
            statements: D::ALL,
            emits: &[],
            consumers: &[],
        }
    }

    /// The same domain, which emits these kinds of record.
    pub const fn emitting(mut self, emits: &'static [RecordKind]) -> Self {
        self.emits = emits;
        self
    }

    /// The same domain, with these consumers.
    pub const fn consuming(mut self, consumers: &'static [ConsumerSpec]) -> Self {
        self.consumers = consumers;
        self
    }
}

/// Declares a domain's tables under its own marker. The crate's build
/// script embeds `migrations/` (`crates/build/index.rs`).
///
/// ```ignore
/// arca::domain! {
///     AquaTables, prefix = "aqua_", after = ["sanctum_"];
///     migrations = "migrations/";
///     tables { aqua_messages: Either, aqua_threads: Athanor }
///     exports { aqua_threads (athanor_id, thread_id) }
///     blobs { aqua_messages.body_blob held_by message_id }
///     row_bytes { aqua_threads.stored_bytes }
///     sources { aqua_messages (body) from source_scopes }
///     sourceless { aqua_threads: "A person names their threads." }
///     search { aqua_messages_fts = fts5 over aqua_messages (body) }
/// }
/// ```
#[macro_export]
macro_rules! domain {
    (
        $domain:ident, prefix = $prefix:literal, after = [$($after:literal),* $(,)?];
        migrations = "migrations/";
        tables { $($table:ident: $scope:ident),* $(,)? }
        $(exports { $($export:ident ($($key:ident),+ $(,)?)),* $(,)? })?
        $(blobs { $($blob_table:ident.$digest:ident held_by $holder:ident),* $(,)? })?
        $(row_bytes { $($charged_table:ident.$bytes:ident),* $(,)? })?
        $(sources { $($told:ident ($($words:ident),+ $(,)?) from $kept:ident),* $(,)? })?
        $(sourceless { $($silent:ident: $why:literal),* $(,)? })?
        $(search { $($index:ident = fts5 over $over:ident ($column:ident)),* $(,)? })?
    ) => {
        impl $crate::Domain for $domain {
            const PREFIX: &'static str = $prefix;
            const AFTER: &'static [&'static str] = &[$($after),*];
            const MIGRATIONS: &'static [$crate::Migration] =
                include!(concat!(env!("OUT_DIR"), "/migrations.rs"));
            const TABLES: &'static [$crate::Table] = &[$($crate::Table {
                name: stringify!($table),
                scope: $crate::TableScope::$scope,
            }),*];
            const EXPORTS: &'static [$crate::Export] = &[$($($crate::Export {
                table: stringify!($export),
                key: &[$(stringify!($key)),+],
            }),*)?];
            const BLOBS: &'static [$crate::BlobColumn] = &[$($($crate::BlobColumn {
                table: stringify!($blob_table),
                digest: stringify!($digest),
                holder: stringify!($holder),
            }),*)?];
            const ROW_BYTES: &'static [$crate::RowBytes] = &[$($($crate::RowBytes {
                table: stringify!($charged_table),
                column: stringify!($bytes),
            }),*)?];
            const SOURCES: &'static [$crate::SourceColumn] = &[$($($crate::SourceColumn {
                table: stringify!($told),
                words: &[$(stringify!($words)),+],
                column: stringify!($kept),
            }),*)?];
            const SOURCELESS: &'static [$crate::Sourceless] = &[$($($crate::Sourceless {
                table: stringify!($silent),
                why: $why,
            }),*)?];
            const SEARCH: &'static [$crate::SearchIndex] = &[$($($crate::SearchIndex {
                name: stringify!($index),
                table: stringify!($over),
                column: stringify!($column),
            }),*)?];
        }
    };
}

/// Declares every statement of a domain, once. Each is a constant of the
/// crate that only that domain's own transactions run.
///
/// ```ignore
/// arca::statements! { AquaTables;
///     PAGE = query "SELECT m.seq FROM own_aqua_messages m WHERE m.thread_id = :thread";
///     ADD = insert aqua_messages (thread_id, seq, body);
///     EDIT = update aqua_messages set "body = :body" where "seq = :seq";
///     DROP = delete aqua_messages where "seq = :seq";
///     FIND = search aqua_messages_fts for ":words" in "own_aqua_messages m"
///         where "m.seq <> :but" limit 50;
/// }
/// ```
#[macro_export]
macro_rules! statements {
    (@of $domain:ident [$($all:ident)*]) => {
        impl $crate::Statements for $domain {
            const ALL: &'static [$crate::Statement] = &[$(*$all.statement()),*];
        }
    };
    (@of $domain:ident [$($all:ident)*] $name:ident = query $sql:literal; $($rest:tt)*) => {
        $crate::statements!(@one Query $domain $name $crate::Shape::Query { sql: $sql });
        $crate::statements!(@of $domain [$($all)* $name] $($rest)*);
    };
    (
        @of $domain:ident [$($all:ident)*]
        $name:ident = search $index:ident for $words:literal in $from:literal limit $limit:literal;
        $($rest:tt)*
    ) => {
        $crate::statements!(@of $domain [$($all)*]
            $name = search $index for $words in $from where "1" limit $limit;
            $($rest)*
        );
    };
    (
        @of $domain:ident [$($all:ident)*]
        $name:ident = search $index:ident for $words:literal in $from:literal
            where $condition:literal limit $limit:literal;
        $($rest:tt)*
    ) => {
        $crate::statements!(@one Query $domain $name $crate::Shape::Search {
            index: stringify!($index), words: $words, from: $from,
            condition: $condition, limit: $limit
        });
        $crate::statements!(@of $domain [$($all)* $name] $($rest)*);
    };
    (
        @of $domain:ident [$($all:ident)*]
        $name:ident = insert $table:ident ($($column:ident),* $(,)?);
        $($rest:tt)*
    ) => {
        $crate::statements!(@one Change $domain $name $crate::Shape::Insert {
            table: stringify!($table), columns: &[$(stringify!($column)),*]
        });
        $crate::statements!(@of $domain [$($all)* $name] $($rest)*);
    };
    (
        @of $domain:ident [$($all:ident)*]
        $name:ident = update $table:ident set $set:literal where $condition:literal;
        $($rest:tt)*
    ) => {
        $crate::statements!(@one Change $domain $name $crate::Shape::Update {
            table: stringify!($table), set: $set, condition: $condition
        });
        $crate::statements!(@of $domain [$($all)* $name] $($rest)*);
    };
    (
        @of $domain:ident [$($all:ident)*]
        $name:ident = delete $table:ident where $condition:literal;
        $($rest:tt)*
    ) => {
        $crate::statements!(@one Change $domain $name $crate::Shape::Delete {
            table: stringify!($table), condition: $condition
        });
        $crate::statements!(@of $domain [$($all)* $name] $($rest)*);
    };
    (@one $kind:ident $domain:ident $name:ident $shape:expr) => {
        pub(crate) const $name: &$crate::$kind<$domain> =
            &$crate::$kind::declared(stringify!($name), $shape);
    };
    ($domain:ident; $($rest:tt)*) => {
        $crate::statements!(@of $domain [] $($rest)*);
    };
}
