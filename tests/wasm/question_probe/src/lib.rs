// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// question-probe: a reagent that asks its person before each statement it
// is handed (`cyfr:host/ask`), and runs a statement only when the answer
// is `allowed`. Its manifest declares the actions it asks about under
// `asks`; which action a statement is, and the words the person reads, are
// this reagent's own. It reads a statement only when it is exactly one of
// two shapes, each one action, and declines anything else without asking.
// It does nothing outside itself: a statement allowed is counted as done.
// CYFR's tests run it, and the component guide shows it as the worked
// example of asking.

wit_bindgen::generate!({ path: "wit", world: "reagent", generate_all });

use cyfr::host::ask::{ask, Answer, Request, Unanswered};
use exports::api::{Asked, Guest, Outcome};

struct Component;

impl Guest for Component {
    // Each statement is read, asked about on its own and run, in order.
    async fn run(statements: Vec<String>) -> Vec<Asked> {
        let mut results = Vec::with_capacity(statements.len());
        for statement in statements {
            let answer = run_one(&statement).await;
            results.push(Asked { statement, answer });
        }
        results
    }
}

export!(Component);

// One statement the probe can tell the action of, and nothing else.
enum Statement<'a> {
    // `DROP TABLE <table>`
    DropTable { table: &'a str },
    // `DELETE FROM <table> WHERE id = <id>`
    DeleteRow { table: &'a str, id: &'a str },
}

// Ask before one statement, and run it only when it is allowed.
async fn run_one(statement: &str) -> Outcome {
    // A statement of any other shape (two statements, a clause the probe
    // does not read, a word it does not know) could be an action it would
    // not ask about: it is declined, and nobody is asked.
    let Some(parsed) = parse(statement) else {
        return Outcome::Declined;
    };

    let request = match parsed {
        Statement::DropTable { table } => Request {
            action: "delete_table".to_string(),
            summary: format!("drop the table {table}"),
            operation: statement.to_string(),
        },
        Statement::DeleteRow { table, id } => Request {
            action: "delete_rows".to_string(),
            summary: format!("delete the row {id} from the table {table}"),
            operation: statement.to_string(),
        },
    };

    match ask(request).await {
        // Only here may the statement run. This probe touches nothing, so
        // running it is reporting that it was allowed.
        Answer::Allowed => Outcome::Allowed,
        // Denied, by the person or by a permission of theirs: do nothing.
        Answer::Denied => Outcome::Denied,
        // Nobody could be asked, the request or its action was wrong, or
        // CYFR could not ask just now: do nothing, and say why.
        Answer::None(Unanswered::Unattended) => Outcome::Unattended,
        Answer::None(Unanswered::Invalid) => Outcome::Invalid,
        Answer::None(Unanswered::Unavailable) => Outcome::Unavailable,
    }
}

// The statement when it is exactly one of the two shapes, its words
// separated by single spaces: anything more, less or else is none.
fn parse(statement: &str) -> Option<Statement<'_>> {
    let words: Vec<&str> = statement.split(' ').collect();
    match words.as_slice() {
        ["DROP", "TABLE", table] if name(table) => Some(Statement::DropTable { table }),
        ["DELETE", "FROM", table, "WHERE", "id", "=", id] if name(table) && number(id) => {
            Some(Statement::DeleteRow { table, id })
        }
        _ => None,
    }
}

// A table's name: a lowercase letter, then lowercase letters, digits and
// underscores, at most 63 characters.
fn name(word: &str) -> bool {
    let mut chars = word.chars();
    matches!(chars.next(), Some('a'..='z'))
        && word.len() <= 63
        && chars.all(|c| matches!(c, 'a'..='z' | '0'..='9' | '_'))
}

// A row's id: one to eighteen decimal digits.
fn number(word: &str) -> bool {
    (1..=18).contains(&word.len()) && word.bytes().all(|b| b.is_ascii_digit())
}
