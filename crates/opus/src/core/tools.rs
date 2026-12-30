// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is so of an outside server and its tools without asking anyone:
//! which addresses one may have, which of its tools are offered, what is
//! kept of what it says of them, and when it is asked again.

use std::collections::BTreeMap;

use prima::digest::Digest;
use prima::json::{self, Members, Value, object};
use prima::{Class, Reason, Refusal};

use crate::core::Url;

/// The most characters of a tool's name, of what it says of itself, and of
/// an address.
const MAX_TOOL_CHARS: usize = 200;
const MAX_DESCRIPTION_CHARS: usize = 8_192;
const MAX_ADDRESS_BYTES: usize = 512;
/// The most bytes of the schema of a tool's arguments, and of all that is
/// kept of one server.
const MAX_SCHEMA_BYTES: usize = 64 * 1024;
const MAX_KEPT_BYTES: usize = 4 * 1024 * 1024;
/// The most tools one server offers.
const MAX_TOOLS: usize = 1_000;

/// How much one piece of what a tool is called with holds on a card, and how
/// many of them it shows.
const PIECE_CHARS: usize = 512;
const PIECES: usize = 4;

/// How long after it answered a server is asked again, and for how long
/// after it was last used.
const EVERY_MS: u64 = 30 * 60 * 1_000;
const IN_USE_MS: u64 = 24 * 60 * 60 * 1_000;
/// How long after it first did not, which doubles each time it does not
/// again, and the longest that gets.
const AGAIN_MS: u64 = 30 * 1_000;
const AGAIN_AT_MOST_MS: u64 = 60 * 60 * 1_000;

const NO_ADDRESS: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("server_address_invalid"),
    "A server is reached at an https address, whole and without a name or a password in it.",
);
const NOT_LOWER: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("server_address_not_lower"),
    "Write the server's host in lower case.",
);
const NOT_SECRET: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("server_address_names_secret"),
    "Part of this address is named as a key or a password is, and an address is shown to \
     whoever sees the server. Leave it out, and attach a credential of your vault instead.",
);
const TOO_MANY_TOOLS: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_too_many_tools"),
    "The server offers more tools than CYFR keeps of one. Say which of them it may offer.",
);

/// Whether `name` is one a server is called by: lowercase letters, digits
/// and `-`.
pub(crate) fn is_server_name(name: &str) -> bool {
    let of_one = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-';
    !name.is_empty() && name.bytes().all(of_one)
}

/// Whether `pattern` names a tool, or the beginning of some before a `*`.
pub(crate) fn is_pattern(pattern: &str) -> bool {
    let named = pattern.strip_suffix('*').unwrap_or(pattern);
    !named.contains('*') && !named.contains(is_unseen) && !pattern.is_empty()
}

/// Whether a server that may offer what `patterns` name offers `tool`. One
/// without any offers everything.
pub(crate) fn is_offered(patterns: Option<&[String]>, tool: &str) -> bool {
    patterns.is_none_or(|patterns| {
        patterns
            .iter()
            .any(|pattern| match pattern.strip_suffix('*') {
                Some(beginning) => tool.starts_with(beginning),
                None => pattern == tool,
            })
    })
}

/// Whether every tool that a server with the patterns that there `were` may
/// offer is one that `patterns` name too.
pub(crate) fn are_offered(patterns: Option<&[String]>, were: Option<&[String]>) -> bool {
    let Some(patterns) = patterns else {
        return true;
    };
    // Without any it was every one there is.
    let every = ["*".to_owned()];
    let were = were.unwrap_or(&every);
    let beginnings = || patterns.iter().filter_map(|it| it.strip_suffix('*'));
    were.iter().all(|was| match was.strip_suffix('*') {
        Some(was) => beginnings().any(|beginning| was.starts_with(beginning)),
        None => is_offered(Some(patterns), was),
    })
}

/// The most one line of a card holds.
const MAX_LINE_CHARS: usize = 512;

/// `pattern` as a card shows it: between quotes, so that a space at an end of
/// it is seen. It is as it was written there: whoever writes the card down
/// spells it as text needs once.
pub(crate) fn quoted(pattern: &str) -> String {
    format!("“{pattern}”")
}

/// What `patterns` were on one line, as many of them as it has room for and
/// how many more there were.
pub(crate) fn shortened(patterns: &[String]) -> String {
    const MORE: usize = " and 24 more".len();
    let whole = patterns.iter().map(|it| quoted(it)).collect::<Vec<_>>();
    let mut line = String::new();
    for (at, pattern) in whole.iter().enumerate() {
        let between = if at == 0 { "" } else { ", " };
        let last = at + 1 == whole.len();
        let room = MAX_LINE_CHARS - if last { 0 } else { MORE };
        // By what it takes written down, where a character may take several.
        if json::write(&Value::Text(format!("{line}{between}{pattern}"))).len() > room {
            return format!("{line} and {} more", whole.len() - at);
        }
        line.push_str(between);
        line.push_str(pattern);
    }
    line
}

/// A character nobody sees where it stands: it controls something, turns
/// what is around it about, or hides in it.
fn is_unseen(c: char) -> bool {
    c.is_control()
        || matches!(
            c,
            '\u{ad}'
                | '\u{61c}'
                | '\u{180e}'
                | '\u{200b}'..='\u{200f}'
                | '\u{2028}'..='\u{202e}'
                | '\u{2060}'..='\u{206f}'
                | '\u{feff}'
                | '\u{fff9}'..='\u{fffb}'
                | '\u{e0000}'..='\u{e007f}'
        )
}

/// Whether a part of an address of this `name` holds what whoever sees the
/// address must not: the name is made of the words such names are made of.
/// Four that hold one elsewhere hold none here: `state` and `fragment` are
/// of signing in, `fields` are the columns asked for, and `stripe` is whose
/// server it is.
fn names_a_secret(name: &str) -> bool {
    const WHOLE: [&str; 4] = ["browserurl", "code", "invitationurl", "key"];
    const AS_WRITTEN: [&str; 2] = ["_session", "_t"];
    const WORDS: [&str; 19] = [
        "apikey",
        "auth",
        "authorization",
        "bearer",
        "cookie",
        "credential",
        "credentials",
        "jwt",
        "keyring",
        "keystore",
        "passphrase",
        "passwd",
        "password",
        "proof",
        "pwd",
        "secret",
        "signature",
        "ticket",
        "token",
    ];
    // Words run together, of a name with its separators dropped.
    const WITHIN: [&str; 23] = [
        "accesstoken",
        "apikey",
        "basicauth",
        "clientsecret",
        "codeverifier",
        "confirmationid",
        "cosignkey",
        "derivedkey",
        "devicecode",
        "encryptionkey",
        "hmackey",
        "keymaterial",
        "masterkey",
        "privatekey",
        "recoverycode",
        "refreshtoken",
        "registrytoken",
        "secretkey",
        "sessionid",
        "sessiontoken",
        "signingkey",
        "terminalargs",
        "terminalinput",
    ];
    // `accessAuth` is two words as `access_auth` is.
    let mut spaced = String::with_capacity(name.len());
    let mut lower = false;
    for c in name.chars() {
        if c.is_ascii_uppercase() && lower {
            spaced.push(' ');
        }
        lower = c.is_ascii_lowercase() || c.is_ascii_digit();
        spaced.push(c.to_ascii_lowercase());
    }
    let whole = name.to_ascii_lowercase();
    let joined: String = whole.chars().filter(|c| !matches!(c, '-' | '_')).collect();
    AS_WRITTEN.contains(&whole.as_str())
        || WHOLE.contains(&joined.as_str())
        || WITHIN.iter().any(|words| joined.contains(words))
        || spaced
            .split(|c: char| !c.is_ascii_alphanumeric())
            .any(|word| WORDS.contains(&word))
}

/// `text` with what a query escapes written out, byte by byte: what is no
/// escape stays as it is.
fn unescaped(text: &str) -> String {
    let (mut out, mut rest) = (Vec::new(), text.as_bytes());
    while let [first, after @ ..] = rest {
        let hex = |b: u8| char::from(b).to_digit(16);
        let escaped = match (first, after) {
            (b'%', [high, low, after @ ..]) => {
                let byte = hex(*high).zip(hex(*low)).map(|(high, low)| high * 16 + low);
                byte.and_then(|byte| Some((u8::try_from(byte).ok()?, after)))
            }
            _ => None,
        };
        let (byte, after) = escaped.unwrap_or((*first, after));
        out.push(if byte == b'+' { b' ' } else { byte });
        rest = after;
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// Where a server is reached that its person typed as `text`: over TLS, or
/// in the clear at a host the operator listed as a private one of theirs.
/// Its host is typed as a card shows it, in lower case, and nothing of it is
/// a secret by its name.
pub(crate) fn address(text: &str, is_private: impl Fn(&str) -> bool) -> Result<Url, Refusal> {
    let whole = text.bytes().all(|b| b.is_ascii_graphic());
    // What is behind a `#` goes to no server.
    let url = Url::parse(text).filter(|_| whole).ok_or(NO_ADDRESS)?;
    if !(text.starts_with(url.scheme) && text.contains(url.name())) {
        return Err(NOT_LOWER);
    }
    let after = text.split_once(['?', '#']).map_or("", |(_, after)| after);
    let named = after.split(['&', ';', '#', '?']).map(|part| {
        let name = part.split_once('=').map_or(part, |(name, _)| name);
        unescaped(name)
    });
    for name in named {
        if names_a_secret(&name) {
            return Err(NOT_SECRET);
        }
    }
    let over_tls = url.scheme == "https" || is_private(url.name());
    let fits = url.form().len() <= MAX_ADDRESS_BYTES && !text.contains('#');
    (over_tls && fits).then_some(url).ok_or(NO_ADDRESS)
}

/// `text` as far as `most` bytes go without cutting a character, and
/// whether anything was cut.
pub(crate) fn cut(mut text: String, most: usize) -> (String, bool) {
    let end = text.floor_char_boundary(most);
    let cut = end < text.len();
    text.truncate(end);
    (text, cut)
}

/// As far as `text` is one line of a list of at most `most` characters.
pub(crate) fn line(text: &str, most: usize) -> String {
    let line = text.trim_start().lines().next().unwrap_or_default();
    line.chars().filter(|c| !is_unseen(*c)).take(most).collect()
}

/// A tool as its server declared it, as far as it is kept.
#[derive(Clone, PartialEq, Eq)]
pub(crate) struct Declared {
    pub(crate) tool: String,
    pub(crate) description: Option<String>,
    /// The JSON Schema of its arguments, an object.
    pub(crate) input_schema: String,
    /// Of all of it, and of where its server is reached and which program it
    /// is: a tool declared anew is another tool, and so is one of the same
    /// name elsewhere, or of another program.
    pub(crate) digest: Digest,
}

/// Which declaration it is, and nothing an outsider wrote.
impl std::fmt::Debug for Declared {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "a tool declared as {}", self.digest)
    }
}

/// `value` with the members of each object in the order of their names, so
/// that one declaration is written one way.
fn in_order(value: &Value) -> Value {
    match value {
        Value::List(items) => Value::List(items.iter().map(in_order).collect()),
        Value::Object(members) => {
            let members = members.iter();
            let members = members.map(|(name, value)| (name.to_owned(), in_order(value)));
            Value::Object(members.collect())
        }
        other => other.clone(),
    }
}

impl Declared {
    /// What is kept of `tool`, as a server reached so listed it, or none for
    /// one nobody could use: it has no name that can be shown, or takes what
    /// no object of arguments is.
    fn read(tool: &Value, schema: Option<&Value>, reached: &str) -> Option<Self> {
        let name = tool.get("name")?.as_text()?;
        let named = name.chars().count() <= MAX_TOOL_CHARS && !name.contains(is_unseen);
        if !named || name.trim().is_empty() {
            return None;
        }
        let schema = match schema {
            Some(schema @ Value::Object(_)) => in_order(schema),
            Some(_) => return None,
            None => Value::Object(Members::new()),
        };
        let mut input_schema = json::write(&schema);
        if input_schema.len() > MAX_SCHEMA_BYTES {
            return None;
        }
        // It is kept, and in no more than it takes.
        input_schema.shrink_to_fit();
        let description = tool.get("description").and_then(Value::as_text);
        let description = description.map(|text| {
            let end = text.char_indices().nth(MAX_DESCRIPTION_CHARS);
            text[..end.map_or(text.len(), |(at, _)| at)].to_owned()
        });
        let said = object([
            (
                "description",
                description.as_deref().unwrap_or_default().into(),
            ),
            ("input_schema", input_schema.as_str().into()),
            ("reached", reached.into()),
            ("tool", name.into()),
        ]);
        Some(Self {
            tool: name.to_owned(),
            description,
            input_schema,
            digest: Digest::of(json::write(&said).as_bytes()),
        })
    }

    fn bytes(&self) -> usize {
        let description = self.description.as_ref().map_or(0, String::len);
        self.tool.len() + description + self.input_schema.len()
    }
}

/// What is kept of the tools of a server that is reached so, as it lists
/// them: those that `patterns` name, each as its own bounded declaration. One
/// that could not be used costs itself and no other, and of two of one name
/// the first is meant.
pub(crate) struct Taking<'t> {
    patterns: Option<&'t [String]>,
    reached: &'t str,
    kept: BTreeMap<String, Declared>,
    bytes: usize,
}

impl<'t> Taking<'t> {
    pub(crate) fn of(patterns: Option<&'t [String]>, reached: &'t str) -> Self {
        Self {
            patterns,
            reached,
            kept: BTreeMap::new(),
            bytes: 0,
        }
    }

    /// Takes the next, with its schema.
    pub(crate) fn takes(&mut self, tool: &Value, schema: Option<&Value>) -> Result<(), Refusal> {
        let Some(tool) = Declared::read(tool, schema, self.reached) else {
            return Ok(());
        };
        if !is_offered(self.patterns, &tool.tool) || self.kept.contains_key(&tool.tool) {
            return Ok(());
        }
        self.bytes += tool.bytes();
        self.kept.insert(tool.tool.clone(), tool);
        if self.kept.len() > MAX_TOOLS || self.bytes > MAX_KEPT_BYTES {
            return Err(TOO_MANY_TOOLS);
        }
        Ok(())
    }

    /// All of them, in the order of their names.
    pub(crate) fn kept(self) -> Vec<Declared> {
        self.kept.into_values().collect()
    }
}

/// Of exactly one use of `tool` of `server`: of the declaration it has now,
/// and of all it is called with, in whatever order that is written.
pub(crate) fn use_of(server: &str, tool: &Declared, arguments: &Value) -> Digest {
    let used = object([
        ("what", "toolserver.call".into()),
        ("server", server.into()),
        ("tool", tool.tool.as_str().into()),
        ("declared", tool.digest.to_string().as_str().into()),
        ("arguments", in_order(arguments)),
    ]);
    Digest::of(json::write(&used).as_bytes())
}

/// What a person is shown of `arguments`, in pieces, and how many characters
/// there are past them. What nobody would see in it is spelled out.
pub(crate) fn shown(arguments: &Value) -> (Vec<String>, usize) {
    let mut text = String::new();
    for c in json::write(arguments).chars() {
        if is_unseen(c) {
            text.extend(c.escape_unicode());
        } else {
            text.push(c);
        }
    }
    let mut left = text.chars();
    let piece = |_| -> String { left.by_ref().take(PIECE_CHARS).collect() };
    let pieces = (0..PIECES).map(piece).filter(|piece| !piece.is_empty());
    (pieces.collect(), left.count())
}

/// Of a whole list: of every declaration in it.
pub(crate) fn digest_of(tools: &[Declared]) -> Digest {
    let digests: Vec<String> = tools.iter().map(|tool| tool.digest.to_string()).collect();
    Digest::of(digests.join("\n").as_bytes())
}

/// When a server is asked next, that was last used at `used_at`, was asked
/// `now` and has not answered as it should `failed` times in a row. None for
/// one nobody uses: it is asked when somebody does.
pub(crate) fn asked_next(now: u64, used_at: u64, failed: u32) -> Option<u64> {
    if now.saturating_sub(used_at) >= IN_USE_MS {
        return None;
    }
    let after = match failed {
        0 => EVERY_MS,
        failed => {
            let doubled = 2u64.saturating_pow(failed - 1);
            AGAIN_MS.saturating_mul(doubled).min(AGAIN_AT_MOST_MS)
        }
    };
    Some(now.saturating_add(after))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn value(text: &str) -> Value {
        json::read(text.as_bytes()).unwrap()
    }

    #[test]
    fn a_use_is_of_all_that_is_sent_and_of_nothing_else() {
        let declared = |tool: &str, reached: &str| {
            Declared::read(&object([("name", tool.into())]), None, reached).unwrap()
        };
        let (get, arguments) = (declared("get", "here"), value(r#"{"a":1,"b":[2,3]}"#));
        let one = use_of("github", &get, &arguments);
        // However it is written.
        let same = value(r#"{ "b": [2, 3], "a": 1 }"#);
        assert_eq!(use_of("github", &get, &same), one);
        for other in [
            use_of("gitlab", &get, &arguments),
            use_of("github", &declared("put", "here"), &arguments),
            use_of("github", &declared("get", "there"), &arguments),
            use_of("github", &get, &value(r#"{"a":1,"b":[3,2]}"#)),
            use_of("github", &get, &value(r#"{"a":1}"#)),
        ] {
            assert_ne!(other, one);
        }
    }

    #[test]
    fn a_pattern_is_a_name_or_a_beginning() {
        let patterns = |all: &[&str]| all.iter().map(|it| (*it).to_owned()).collect::<Vec<_>>();
        for pattern in ["*", "issues.*", "read*", "météo.get", "get", "a b"] {
            assert!(is_pattern(pattern), "{pattern}");
        }
        for pattern in ["", "*.get", "a*b", "**", "a**", "a\nb", "a\u{202e}b"] {
            assert!(!is_pattern(pattern), "{pattern:?}");
        }
        let these = patterns(&["get", "issues.*"]);
        for tool in ["get", "issues.", "issues.list"] {
            assert!(is_offered(Some(&these), tool), "{tool}");
        }
        for tool in ["getter", "Get", "issues", "", "x.issues.list"] {
            assert!(!is_offered(Some(&these), tool), "{tool}");
        }
        assert!(is_offered(Some(&patterns(&["*"])), "anything"));
        assert!(is_offered(None, "anything"));
    }

    #[test]
    fn patterns_offer_what_others_did_where_each_of_those_is_in_one_of_them() {
        let patterns = |all: &[&str]| all.iter().map(|it| (*it).to_owned()).collect::<Vec<_>>();
        for (were, are, all) in [
            (&["get"][..], &["get", "put"][..], true),
            (&["get", "put"], &["get"], false),
            (&["get", "getter"], &["get*"], true),
            (&["get.*"], &["get*"], true),
            (&["get*"], &["get.*"], false),
            // One name is no beginning, though it is written as one starts.
            (&["get*"], &["get"], false),
            (&["get*", "put"], &["*"], true),
            (&["*"], &["get*"], false),
        ] {
            let (were, are) = (patterns(were), patterns(are));
            assert_eq!(
                are_offered(Some(&are), Some(&were)),
                all,
                "{were:?} {are:?}"
            );
        }
        let some = patterns(&["get"]);
        assert!(are_offered(None, Some(&some)) && are_offered(None, None));
        // All there are is more than any that are named.
        assert!(!are_offered(Some(&some), None));
        assert!(are_offered(Some(&patterns(&["*"])), None));
    }

    #[test]
    fn a_server_is_called_by_lowercase_letters_digits_and_hyphens() {
        for name in ["a", "github", "my-server-2"] {
            assert!(is_server_name(name), "{name}");
        }
        for name in ["", "GitHub", "my server", "a:b", "a_b", "é", "a.b"] {
            assert!(!is_server_name(name), "{name}");
        }
    }

    fn typed(text: &str) -> Result<String, Refusal> {
        let private = |host: &str| host == "tools.lan";
        address(text, private).map(|url| url.form())
    }

    #[test]
    fn an_address_is_over_tls_or_at_a_host_the_operator_listed() {
        assert_eq!(
            typed("https://tools.example:443/mcp").unwrap(),
            "https://tools.example/mcp"
        );
        assert_eq!(
            typed("https://a.example?team=d").unwrap(),
            "https://a.example/?team=d"
        );
        assert_eq!(
            typed("http://tools.lan:8080/mcp").unwrap(),
            "http://tools.lan:8080/mcp"
        );
        let long = format!("https://a.example/{}", "p".repeat(MAX_ADDRESS_BYTES));
        for text in [
            "http://tools.example/mcp",
            "ftp://tools.lan/mcp",
            "https://user:pass@tools.example/mcp",
            "https://tools.example/a b",
            "https://tools.example/é",
            "https://tools.example/mcp#there",
            "tools.example/mcp",
            &long,
        ] {
            assert_eq!(typed(text).unwrap_err(), NO_ADDRESS, "{text}");
        }
        // A card shows it as it was typed, and the vault reads it from there.
        for text in ["https://Tools.example/mcp", "HTTPS://tools.example/mcp"] {
            assert_eq!(typed(text).unwrap_err(), NOT_LOWER, "{text}");
        }
    }

    #[test]
    fn an_address_that_names_a_secret_is_refused_however_it_is_written() {
        for query in [
            "?tavilyApiKey=planted",
            "?API-KEY=planted",
            "?a=1&api%5Fkey=planted",
            "?a=1;token=planted",
            "?key",
            "#access_token=planted",
            "?planted_token=1",
            "?accessAuth=1",
            "?_t=1",
            "?a=1?secret=2",
        ] {
            let refused = typed(&format!("https://tools.example/mcp{query}"));
            let refused = refused.unwrap_err();
            assert_eq!(refused, NOT_SECRET, "{query}");
            assert!(!refused.message.contains("planted"));
        }
        // Names that only hold one of those words, and the four that hold no
        // secret in an address.
        let query = "?author=a&keywords=b&project_key=c&max_tokens=5&code_lang=ex&%zz=1&%ff=1\
                     &state=one&fields=one&fragment=one&stripe=one";
        assert!(typed(&format!("https://tools.example/mcp{query}")).is_ok());
    }

    #[test]
    fn a_cut_leaves_whole_characters_and_says_so() {
        assert_eq!(cut("héllo".to_owned(), 6), ("héllo".to_owned(), false));
        assert_eq!(cut("héllo".to_owned(), 2), ("h".to_owned(), true));
        assert_eq!(line("\n  Finds it.\nAt length", 6), "Finds ");
        assert_eq!(line("a\u{202e}b\u{1b}[0m", 10), "ab[0m");
        assert_eq!(line("", 10), "");
    }

    /// Every tool of a list as one server listed it.
    fn kept(list: &str, patterns: Option<&[String]>) -> Result<Vec<Declared>, Refusal> {
        let list = value(list);
        let tools = list.as_list().unwrap().iter();
        let mut taking = Taking::of(patterns, "there");
        for tool in tools {
            taking.takes(tool, tool.get("inputSchema"))?;
        }
        Ok(taking.kept())
    }

    #[test]
    fn a_tool_that_cannot_be_used_costs_itself_alone() {
        let long = "n".repeat(MAX_TOOL_CHARS + 1);
        let wide = "d".repeat(MAX_SCHEMA_BYTES);
        let list = format!(
            r#"[{{"name":"b","description":"B","inputSchema":{{"type":"object"}}}},
                {{"name":"a"}}, {{"name":"b","description":"again"}}, {{"name":""}},
                {{"name":7}}, {{}}, "a tool", {{"name":"hid\u202eden"}}, {{"name":"{long}"}},
                {{"name":"listed","inputSchema":[1]}},
                {{"name":"wide","inputSchema":{{"title":"{wide}"}}}},
                {{"name":"c","description":5}}]"#
        );
        let kept = kept(&list, None).unwrap();
        let of = |tool: &Declared| {
            let Declared {
                tool,
                description,
                input_schema,
                ..
            } = tool.clone();
            (tool, description, input_schema)
        };
        let expected = [
            ("a", None, "{}"),
            ("b", Some("B"), r#"{"type":"object"}"#),
            ("c", None, "{}"),
        ];
        let expected = expected.map(|(tool, description, schema)| {
            (
                tool.to_owned(),
                description.map(str::to_owned),
                schema.to_owned(),
            )
        });
        assert_eq!(kept.iter().map(of).collect::<Vec<_>>(), expected);
    }

    #[test]
    fn a_tool_declared_anew_is_another_and_the_order_of_its_members_is_nothing() {
        let of = |tool: &str| kept(&format!("[{tool}]"), None).unwrap().remove(0).digest;
        let schema = r#"{"properties":{"a":{"type":"string"},"b":{"type":"integer"}}}"#;
        let first = of(&format!(
            r#"{{"name":"t","description":"T","inputSchema":{schema}}}"#
        ));
        let turned = r#"{"properties":{"b":{"type":"integer"},"a":{"type":"string"}}}"#;
        assert_eq!(
            of(&format!(
                r#"{{"inputSchema":{turned},"description":"T","name":"t"}}"#
            )),
            first
        );
        // More of them than a document is written in the order of.
        let many = |turned: bool| {
            let mut names: Vec<_> = (0..40).map(|n| format!(r#""p{n}":{{}}"#)).collect();
            if turned {
                names.reverse();
            }
            let names = names.join(",");
            of(&format!(
                r#"{{"name":"t","inputSchema":{{"properties":{{{names}}}}}}}"#
            ))
        };
        assert_eq!(many(false), many(true));
        for other in [
            format!(r#"{{"name":"t","description":"U","inputSchema":{schema}}}"#),
            format!(r#"{{"name":"u","description":"T","inputSchema":{schema}}}"#),
            r#"{"name":"t","description":"T","inputSchema":{}}"#.to_owned(),
        ] {
            assert_ne!(of(&other), first, "{other}");
        }
        let tool = value(r#"{"name":"t"}"#);
        let at = |reached| {
            let mut taking = Taking::of(None, reached);
            taking.takes(&tool, None).unwrap();
            taking.kept().remove(0).digest
        };
        assert_ne!(at("here"), at("there"));
    }

    #[test]
    fn a_server_offers_a_thousand_tools_and_no_more() {
        let list = |tools: usize| {
            let tools: Vec<_> = (0..tools)
                .map(|n| format!(r#"{{"name":"t{n:04}"}}"#))
                .collect();
            format!("[{}]", tools.join(","))
        };
        assert_eq!(kept(&list(MAX_TOOLS), None).unwrap().len(), MAX_TOOLS);
        assert_eq!(
            kept(&list(MAX_TOOLS + 1), None).unwrap_err(),
            TOO_MANY_TOOLS
        );
        // Those it may offer are counted, and not those it lists.
        let some = ["t00*".to_owned()];
        assert_eq!(kept(&list(MAX_TOOLS + 1), Some(&some)).unwrap().len(), 100);
        let wide = "d".repeat(MAX_SCHEMA_BYTES - 100);
        let wide = |n| format!(r#"{{"name":"t{n}","inputSchema":{{"title":"{wide}"}}}}"#);
        let wide = (0..65).map(wide).collect::<Vec<_>>().join(",");
        assert_eq!(
            kept(&format!("[{wide}]"), None).unwrap_err(),
            TOO_MANY_TOOLS
        );
    }

    #[test]
    fn a_server_is_asked_again_for_as_long_as_it_is_used_and_later_each_time_it_fails() {
        let now = 10 * IN_USE_MS;
        let after = |failed| asked_next(now, now, failed).map(|next| next - now);
        assert_eq!(after(0), Some(EVERY_MS));
        let waits = [1, 2, 3, 7, 8, 40, u32::MAX].map(after);
        let of = |times: u64| Some(AGAIN_MS * times);
        let most = Some(AGAIN_AT_MOST_MS);
        assert_eq!(waits, [of(1), of(2), of(4), of(64), most, most, most]);
        assert_eq!(asked_next(now, now - IN_USE_MS, 0), None);
        assert_eq!(asked_next(now, now - IN_USE_MS, 3), None);
        assert!(asked_next(now, now - IN_USE_MS + 1, 3).is_some());
        // A clock that was set back forgets nobody.
        assert!(asked_next(now, now + 5, 0).is_some());
    }
}
