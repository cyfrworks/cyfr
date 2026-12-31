// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Reading what a domain wrote of a statement, as far as Arca must before
//! SQLite does: what it names, which names it gives to selects of its own,
//! and whether a piece of it stays the piece it is once Arca writes the
//! rest around it.

/// One token, and where it stands in the text.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Token<'s> {
    kind: Kind<'s>,
    start: usize,
    end: usize,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum Kind<'s> {
    /// A keyword or a bare name.
    Word(&'s str),
    /// A name in quotes, without them.
    Quoted(String),
    /// A string. SQLite takes one for a name where only a name can stand.
    Text(String),
    Number,
    /// `:name`, without the colon.
    Param(&'s str),
    Mark(u8),
}

impl Token<'_> {
    fn is(&self, mark: u8) -> bool {
        self.kind == Kind::Mark(mark)
    }

    fn word(&self, word: &str) -> bool {
        matches!(self.kind, Kind::Word(it) if it.eq_ignore_ascii_case(word))
    }

    /// What it names, where a name stands.
    fn name(&self) -> Option<&str> {
        match &self.kind {
            Kind::Word(name) => Some(name),
            Kind::Quoted(name) | Kind::Text(name) => Some(name),
            Kind::Number | Kind::Param(_) | Kind::Mark(_) => None,
        }
    }
}

/// Text a domain wrote, read. It is one statement or a piece of one: it has
/// no `;`, no comment, and as many `)` as `(`, none before its own.
#[derive(Debug)]
pub(crate) struct Text<'s> {
    source: &'s str,
    tokens: Vec<Token<'s>>,
}

/// Whether a byte goes on a bare name.
fn in_name(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'$' || byte >= 0x80
}

/// What SQLite takes for a space where a token could begin, and for a part of
/// a name inside one.
const BYTE_ORDER_MARK: &[u8] = "\u{feff}".as_bytes();

/// The end of the run of `in_name` that begins at `from`.
fn name_end(bytes: &[u8], from: usize) -> usize {
    let run = bytes[from..].iter().take_while(|byte| in_name(**byte));
    from + run.count()
}

/// The text between the quote at `from` and the `close` that ends it, and
/// where that ends. A doubled `close` is one, except in brackets.
fn quoted(source: &str, from: usize, close: u8) -> Result<(String, usize), String> {
    let bytes = source.as_bytes();
    let mut inner = String::new();
    let mut begin = from + 1;
    loop {
        let run = bytes[begin..].iter().position(|byte| *byte == close);
        let end = begin + run.ok_or("a quote is not closed")?;
        inner.push_str(&source[begin..end]);
        if close == b']' || bytes.get(end + 1) != Some(&close) {
            return Ok((inner, end + 1));
        }
        inner.push(char::from(close));
        begin = end + 2;
    }
}

/// Whether the text of a table that is there says `ON CONFLICT REPLACE` of
/// any of its keys. It may hold a comment, unlike what `Text` reads.
pub(crate) fn replaces(table: &str) -> Result<bool, String> {
    let text = Text::of(table, true)?;
    let clause = ["on", "conflict", "replace"];
    let said = |tokens: &[Token<'_>]| tokens.iter().zip(clause).all(|(it, word)| it.word(word));
    Ok(text.tokens.windows(clause.len()).any(said))
}

/// Whether a table declares the check that keeps a byte column nonnegative.
pub(crate) fn nonnegative(table: &str, column: &str) -> Result<bool, String> {
    let text = Text::of(table, true)?;
    let mut depth = 0;
    for (at, token) in text.tokens.iter().enumerate() {
        if depth == 1
            && token.word("check")
            && let Some([open, name, gt, eq, zero, close]) = text.tokens.get(at + 1..at + 7)
            && open.is(b'(')
            && matches!(name.kind, Kind::Word(_) | Kind::Quoted(_))
            && name
                .name()
                .is_some_and(|it| it.eq_ignore_ascii_case(column))
            && gt.is(b'>')
            && eq.is(b'=')
            && &table[zero.start..zero.end] == "0"
            && close.is(b')')
        {
            return Ok(true);
        }
        depth += i32::from(token.is(b'(')) - i32::from(token.is(b')'));
    }
    Ok(false)
}

/// What the text by which a table, an index or a trigger is there says,
/// however it is spaced, quoted and commented: its tokens. Each is in the case
/// it is written in: a column of another is another to whoever looks for it
/// by its name, though not to SQLite. One that does not read is as it is.
pub(crate) fn spelled(made: &str) -> Vec<String> {
    let Ok(text) = Text::of(made, true) else {
        return vec![made.to_owned()];
    };
    let spelled = |token: &Token<'_>| match &token.kind {
        Kind::Text(text) => format!("'{text}'"),
        _ => token
            .name()
            .unwrap_or(&made[token.start..token.end])
            .to_owned(),
    };
    text.tokens.iter().map(spelled).collect()
}

/// The end of the comment that begins at `from`, if one does. One that is
/// not closed goes to the end, as SQLite has it.
fn comment_end(source: &str, from: usize) -> Option<usize> {
    let rest = &source[from..];
    let (opened, close) = match rest.as_bytes() {
        [b'-', b'-', ..] => (2, "\n"),
        [b'/', b'*', ..] => (2, "*/"),
        _ => return None,
    };
    let closed = rest[opened..].find(close);
    Some(closed.map_or(source.len(), |at| from + opened + at + close.len()))
}

impl<'s> Text<'s> {
    pub(crate) fn read(source: &'s str) -> Result<Self, String> {
        Self::of(source, false)
    }

    /// Reads `source`, in which a comment is passed over or refused.
    fn of(source: &'s str, comments: bool) -> Result<Self, String> {
        let bytes = source.as_bytes();
        let mut tokens = Vec::new();
        let (mut at, mut depth) = (0, 0u32);
        while let Some(&byte) = bytes.get(at) {
            if bytes[at..].starts_with(BYTE_ORDER_MARK) {
                at += BYTE_ORDER_MARK.len();
                continue;
            }
            if let Some(end) = comment_end(source, at) {
                if !comments {
                    return Err("a comment stands beside a statement, not in it".into());
                }
                at = end;
                continue;
            }
            let next = bytes.get(at + 1).copied();
            let (kind, end) = match (byte, next) {
                (b' ' | b'\t' | b'\n' | b'\r' | 0x0c, _) => {
                    at += 1;
                    continue;
                }
                (b';' | 0, _) => return Err("it is more than one statement".into()),
                (b'\'', _) => {
                    let (text, end) = quoted(source, at, byte)?;
                    (Kind::Text(text), end)
                }
                (b'"' | b'`', _) => {
                    let (name, end) = quoted(source, at, byte)?;
                    (Kind::Quoted(name), end)
                }
                (b'[', _) => {
                    let (name, end) = quoted(source, at, b']')?;
                    (Kind::Quoted(name), end)
                }
                (b':', Some(first)) if in_name(first) => {
                    let end = name_end(bytes, at + 1);
                    (Kind::Param(&source[at + 1..end]), end)
                }
                (b':' | b'?' | b'@' | b'$' | b'#', _) => {
                    return Err("a parameter is written `:name`".into());
                }
                (b'0'..=b'9', _) => (Kind::Number, name_end(bytes, at)),
                _ if in_name(byte) => {
                    let end = name_end(bytes, at);
                    (Kind::Word(&source[at..end]), end)
                }
                _ => {
                    match byte {
                        b'(' => depth += 1,
                        b')' => depth = depth.checked_sub(1).ok_or("a `)` closes nothing")?,
                        _ => {}
                    }
                    (Kind::Mark(byte), at + 1)
                }
            };
            tokens.push(Token {
                kind,
                start: at,
                end,
            });
            at = end;
        }
        if depth != 0 {
            return Err("a `(` is not closed".into());
        }
        Ok(Self { source, tokens })
    }

    pub(crate) fn source(&self) -> &'s str {
        self.source
    }

    /// Every name that may be a table's, in lowercase. One before a `.`
    /// says only which row or file is meant.
    pub(crate) fn names(&self) -> impl Iterator<Item = String> {
        let after = self.tokens.iter().skip(1).map(Some).chain([None]);
        let named = self.tokens.iter().zip(after);
        named
            .filter(|(_, after)| !after.is_some_and(|after| after.is(b'.')))
            .filter_map(|(token, _)| token.name().map(str::to_ascii_lowercase))
    }

    /// Every name a `WITH` gives to a select, at any depth, in lowercase.
    ///
    /// SQLite tells the authorizer that a table was read *by* a name, and a
    /// view's and a `WITH`'s are the same to it. So whoever judges reads by
    /// a view's name must know that no `WITH` took it.
    pub(crate) fn withs(&self) -> Vec<String> {
        let followed = |at: usize| {
            // `name (a, b) AS NOT MATERIALIZED (`, all but the name and the
            // `AS (` left out or not.
            let mut rest = &self.tokens[at + 1..];
            if rest.first().is_some_and(|token| token.is(b'(')) {
                let mut depth = 0u32;
                let close = rest.iter().position(|token| {
                    depth += u32::from(token.is(b'('));
                    depth -= u32::from(token.is(b')'));
                    depth == 0
                });
                rest = &rest[close.map_or(rest.len(), |close| close + 1)..];
            }
            let [first, rest @ ..] = rest else {
                return false;
            };
            let hints = rest
                .iter()
                .take_while(|token| token.word("not") || token.word("materialized"));
            first.word("as") && rest.get(hints.count()).is_some_and(|token| token.is(b'('))
        };
        let named = self.tokens.iter().enumerate();
        named
            .filter(|(at, _)| followed(*at))
            .filter_map(|(_, token)| token.name().map(str::to_ascii_lowercase))
            .collect()
    }

    /// Whether it joins rows by columns it does not write out as a condition.
    pub(crate) fn joins_unsaid(&self) -> bool {
        let mut words = self.tokens.iter();
        words.any(|token| token.word("natural") || token.word("using"))
    }

    /// The parameter this is, if it is one and nothing else.
    pub(crate) fn param(&self) -> Option<&'s str> {
        match self.tokens[..] {
            [
                Token {
                    kind: Kind::Param(name),
                    ..
                },
            ] => Some(name),
            _ => None,
        }
    }

    /// Whether whoever runs it gives something of it: it has a parameter.
    #[cfg(feature = "testkit")]
    pub(crate) fn is_given(&self) -> bool {
        let mut tokens = self.tokens.iter();
        tokens.any(|token| matches!(token.kind, Kind::Param(_)))
    }

    /// The table this names and the name it is given there: `own_notes n`,
    /// `own_notes AS n` or `own_notes`.
    pub(crate) fn table(&self) -> Option<(&str, &str)> {
        let names: Vec<_> = self.tokens.iter().map(Token::name).collect();
        match names[..] {
            [Some(table)] => Some((table, table)),
            [Some(table), Some(alias)] => Some((table, alias)),
            [Some(table), Some(_), Some(alias)] if self.tokens[1].word("as") => {
                Some((table, alias))
            }
            _ => None,
        }
    }

    /// `body = :body, revision = revision + 1` as each column and what it
    /// is set to.
    pub(crate) fn assignments(&self) -> Result<Vec<(String, &'s str)>, String> {
        let mut depth = 0u32;
        let parts = self.tokens.split(|token| {
            depth += u32::from(token.is(b'('));
            depth -= u32::from(token.is(b')'));
            depth == 0 && token.is(b',')
        });
        let one = |part: &[Token<'_>]| match part {
            [column, equals, first, .., last] => self.assignment(column, equals, first, last),
            [column, equals, only] => self.assignment(column, equals, only, only),
            _ => None,
        };
        parts
            .map(|part| one(part).ok_or_else(|| "a `set` is `column = value`, …".to_owned()))
            .collect()
    }

    fn assignment(
        &self,
        column: &Token<'_>,
        equals: &Token<'_>,
        first: &Token<'_>,
        last: &Token<'_>,
    ) -> Option<(String, &'s str)> {
        let named = matches!(column.kind, Kind::Word(_) | Kind::Quoted(_));
        (named && equals.is(b'='))
            .then(|| {
                Some((
                    column.name()?.to_owned(),
                    &self.source[first.start..last.end],
                ))
            })
            .flatten()
    }
}

/// That the row of `key` is one that `select` finds, which may have a limit.
/// SQLite looks for the rows of several columns by an index of them only
/// where the select of the `IN` has no limit itself, and goes through the
/// whole table where it has one: that one is a select further in.
pub(crate) fn among(key: &str, select: &str) -> String {
    format!("({key}) IN (SELECT * FROM ({select}))")
}

/// `name` as SQL writes it, whatever it holds.
pub(crate) fn name(name: &str) -> String {
    format!("\"{}\"", name.replace('"', "\"\""))
}

/// `text` as an SQL string.
pub(crate) fn text(text: &str) -> String {
    format!("'{}'", text.replace('\'', "''"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_piece_that_reaches_past_itself_is_refused() {
        for (piece, why) in [
            ("1) OR (1", "a `)` closes nothing"),
            ("(seq = 1", "a `(` is not closed"),
            ("seq = 1; DELETE FROM note_items", "more than one statement"),
            ("seq = 1 -- ", "a comment"),
            ("seq = 1 /* ", "a comment"),
            ("body = 'open", "a quote is not closed"),
            ("seq = ?", "a parameter is written"),
            ("seq = @seq", "a parameter is written"),
        ] {
            let refused = Text::read(piece).unwrap_err();
            assert!(refused.contains(why), "{piece}: {refused}");
        }
        // What only looks like one of those, inside quotes.
        for piece in [
            "body = ') -- ; ?'",
            "\")\" = 1",
            "body = 'it''s ('",
            "[;] = 1",
        ] {
            assert!(Text::read(piece).is_ok(), "{piece}");
        }
    }

    #[test]
    fn every_name_a_with_gives_is_found_however_it_is_written() {
        for (text, names) in [
            ("WITH a AS (SELECT 1) SELECT * FROM a", vec!["a"]),
            ("with \"Own_X\" as (select 1) select 1", vec!["own_x"]),
            ("WITH 'own_x' AS (SELECT 1) SELECT 1", vec!["own_x"]),
            ("WITH [own_x] AS (SELECT 1) SELECT 1", vec!["own_x"]),
            (
                "WITH `own_x`(p, q) AS (SELECT 1, 2) SELECT 1",
                vec!["own_x"],
            ),
            ("WITH a AS NOT MATERIALIZED (SELECT 1) SELECT 1", vec!["a"]),
            (
                "WITH a AS MATERIALIZED (SELECT 1), b(x) AS (WITH c AS (SELECT 1) SELECT 1) SELECT 1",
                vec!["a", "b", "c"],
            ),
            (
                "SELECT m.seq AS s FROM own_x AS m JOIN own_y AS n ON (1)",
                vec![],
            ),
            ("SELECT count(*) AS n, CAST(seq AS TEXT) FROM own_x", vec![]),
        ] {
            assert_eq!(Text::read(text).unwrap().withs(), names, "{text}");
        }
    }

    #[test]
    fn a_name_is_found_however_it_is_written_but_not_as_what_a_column_is_of() {
        let text =
            "SELECT n.Seq FROM \"A\" n, main . b JOIN [c] USING (d) WHERE e IN 'f' AND `g`.h";
        let names: Vec<_> = Text::read(text).unwrap().names().collect();
        for name in ["seq", "a", "b", "c", "d", "e", "f", "h"] {
            assert!(names.iter().any(|it| it == name), "{name}");
        }
        assert!(!names.iter().any(|it| it == "main" || it == "g"));
    }

    /// It is a space only where a token could begin, as it is to SQLite.
    #[test]
    fn a_byte_order_mark_hides_no_word() {
        let joins = |text: &str| Text::read(text).unwrap().joins_unsaid();
        assert!(joins("SELECT 1 FROM a JOIN b \u{feff}USING (n)"));
        assert!(joins("SELECT 1 FROM a \u{feff}\u{feff}NATURAL JOIN b"));
        let names = |text: &str| Text::read(text).unwrap().names().collect::<Vec<_>>();
        assert_eq!(names("\u{feff}note_items\u{feff}"), ["note_items\u{feff}"]);
        let withs = Text::read("WITH \u{feff}own_x \u{feff}AS (SELECT 1) SELECT 1");
        assert_eq!(withs.unwrap().withs(), ["own_x"]);
    }

    #[test]
    fn a_table_that_replaces_is_found_whatever_stands_between() {
        for table in [
            "CREATE TABLE a (n INTEGER UNIQUE ON CONFLICT REPLACE)",
            "CREATE TABLE a (n INTEGER, UNIQUE (n) on /* ; ) ' */ conflict -- it\n Replace)",
            "CREATE TABLE a (n INTEGER, UNIQUE (n) ON \u{feff}CONFLICT \u{feff}REPLACE)",
        ] {
            assert_eq!(replaces(table), Ok(true), "{table}");
        }
        for table in [
            "CREATE TABLE a (n INTEGER UNIQUE ON CONFLICT ABORT)",
            "CREATE TABLE a (n INTEGER UNIQUE) -- ON CONFLICT REPLACE",
            "CREATE TABLE a (n INTEGER UNIQUE) /* ON CONFLICT REPLACE",
            "CREATE TABLE a (n TEXT DEFAULT ' ON CONFLICT REPLACE ' UNIQUE)",
        ] {
            assert_eq!(replaces(table), Ok(false), "{table}");
        }
    }

    #[test]
    fn a_set_is_read_into_its_columns() {
        let read = |set| Text::read(set).unwrap().assignments();
        assert_eq!(
            read("body = coalesce(:a, 'x, y'), \"offset\" = seq + 1").unwrap(),
            [
                ("body".to_owned(), "coalesce(:a, 'x, y')"),
                ("offset".to_owned(), "seq + 1")
            ]
        );
        for set in ["", "body", "body =", "(a, b) = (1, 2)", "a = 1,", "1 = a"] {
            assert!(read(set).is_err(), "{set}");
        }
    }

    #[test]
    fn a_search_names_its_words_and_its_table() {
        let param = |text| Text::read(text).unwrap().param();
        assert_eq!(param(":words"), Some("words"));
        assert_eq!(param(":words || '*'"), None);
        for (text, source) in [
            ("own_notes n", Some(("own_notes", "n"))),
            ("own_notes AS n", Some(("own_notes", "n"))),
            ("own_notes", Some(("own_notes", "own_notes"))),
            ("own_notes n, notes m", None),
            ("(SELECT 1) n", None),
        ] {
            assert_eq!(Text::read(text).unwrap().table(), source, "{text}");
        }
    }
}
