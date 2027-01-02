// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a call a brain asked for is a call of. Whatever a brain writes is
//! read here, and what does not read is refused: nothing of it is believed
//! before.

use prima::json::{self, Members, Value};
use prima::model::Tool;
use prima::{Class, OpName, Reason, Refusal};

use crate::tiles::{
    self, Asks, Inside, MAX_AFTER, MAX_CHOICE_CHARS, MAX_CHOICES, MAX_KIND_CHARS, MAX_TEXT_CHARS,
    MAX_TILES, MAX_TITLE_CHARS, Mark, TileEdit, TileLink, TileOf,
};
use crate::turn::{MAX_MESSAGE_CHARS, NewMessage, ToolCall};

/// Says a line in the shared thread the turn was asked beside.
pub const SAY_ALOUD: &str = "say_aloud";
/// Puts tiles in the turn's own thread, or beside, or changes them there.
pub const PUT_TILES: &str = "put_tiles";

/// Reads a thread's canvas, and draws on it. Both are operations of the
/// catalog that name the thread, which a brain does not: it says `beside` or
/// leaves it out, and the turn names the thread that is (`form`).
pub const CANVAS_READ: &str = "canvas.read";
pub const CANVAS_APPLY: &str = "canvas.apply";
/// Lists a thread's tiles. A brain may name the thread, says `beside` for the one
/// beside, and means its own where it says neither.
const TILE_LIST: &str = "tile.list";
/// Offers files to somebody in a shared thread, and takes that back. A brain
/// names the thread of these as it does a canvas's, and always says `beside`:
/// there is no other they could be for.
const FILE_OFFER: &str = "file.offer";
const FILE_WITHDRAW: &str = "file.withdraw";
/// Lists the files offered in a shared thread. A brain names that one, or says
/// `beside` for the one beside: its own thread has none.
const FILE_OFFERS: &str = "file.offers";
/// What names the thread of each, and what a brain writes in its place.
pub(crate) const THREAD: &str = "thread";
const BESIDE: &str = "beside";
/// What a brain is told of that: of what everyone there reads, of an offer, which
/// is told to its two alone, and of what is listed.
const BESIDE_FORM: &str = r#"{"type":"boolean","description":"true: in the shared thread this was asked beside, where everyone in it reads it"}"#;
const BESIDE_OFFER: &str = r#"{"type":"boolean","description":"true: in the shared thread this was asked beside. Of the people in it, only your person and the one an offer is to are told of it"}"#;
const BESIDE_LIST: &str = r#"{"type":"boolean","description":"true: those of the shared thread this was asked beside, with no thread named"}"#;

/// The most bytes a call's name, and the arguments of a call, may be.
pub const MAX_CALL_ID_BYTES: usize = 256;
pub const MAX_ARGS_BYTES: usize = 262_144;

const NO_SUCH_TOOL: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("tool_not_found"),
    "There is no such tool.",
);
const MALFORMED: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("arguments_malformed"),
    "The call's arguments couldn't be read.",
);
const TOO_LONG: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("arguments_too_long"),
    "This is more than a call holds.",
);
const ASKS_ALOUD: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("shared_tile_asks"),
    "A tile in a shared thread asks nothing: no Aqua is told of what is done there.",
);

/// What a call asks for, once it reads.
#[derive(Debug, Clone, PartialEq)]
pub enum Parsed {
    /// An operation of the catalog, by its name. The Gate decides it.
    Operation,
    /// One that names a thread, without the one it is of.
    InThread {
        beside: bool,
        args: Members,
    },
    Say {
        line: NewMessage,
    },
    /// All of them, or none.
    Put {
        beside: bool,
        tiles: Vec<TileEdit>,
    },
}

/// Reads `call`. It answers for every text a brain could write: one that is
/// no call is refused, and nothing here fails otherwise.
pub fn parse(call: &ToolCall) -> Result<Parsed, Refusal> {
    let named = !call.id.0.is_empty() && call.id.0.len() <= MAX_CALL_ID_BYTES;
    if !named || call.id.0.chars().any(char::is_control) {
        return Err(MALFORMED);
    }
    if call.args.len() > MAX_ARGS_BYTES {
        return Err(TOO_LONG);
    }
    let args = call.document()?;
    let Some(args) = args.value().as_object() else {
        return Err(MALFORMED);
    };
    match call.operation.as_str() {
        SAY_ALOUD => say(args),
        PUT_TILES => put(args),
        CANVAS_READ | CANVAS_APPLY => in_thread(args, false),
        FILE_OFFER | FILE_WITHDRAW => in_thread(args, true),
        TILE_LIST if args.contains_key(BESIDE) => in_thread(args, false),
        FILE_OFFERS if args.contains_key(BESIDE) => in_thread(args, true),
        name => OpName::parse(name)
            .map(|_| Parsed::Operation)
            .ok_or(NO_SUCH_TOOL),
    }
}

/// Fails if `args` has a member that is none of `known`.
fn closed(args: &Members, known: &[&str]) -> Result<(), Refusal> {
    let unknown = args.iter().any(|(name, _)| !known.contains(&name));
    if unknown { Err(MALFORMED) } else { Ok(()) }
}

fn text<'a>(args: &'a Members, name: &str) -> Result<&'a str, Refusal> {
    args.get(name).and_then(Value::as_text).ok_or(MALFORMED)
}

/// Whether the turn writes beside its thread. Left out, it does not.
fn beside(args: &Members) -> Result<bool, Refusal> {
    args.get(BESIDE)
        .map_or(Some(false), Value::as_bool)
        .ok_or(MALFORMED)
}

/// A call that names a thread, which `is_shared` where it is of no other. What
/// else it takes is its owner's to read.
fn in_thread(args: &Members, is_shared: bool) -> Result<Parsed, Refusal> {
    if args.contains_key(THREAD) {
        return Err(MALFORMED);
    }
    let beside = beside(args)?;
    if is_shared && !beside {
        return Err(MALFORMED);
    }
    let mut args = args.clone();
    args.remove(BESIDE);
    Ok(Parsed::InThread { beside, args })
}

/// What a brain is told that `operation` takes, where the catalog says that
/// it takes `schema`. A brain names no thread to a canvas, nor where it offers
/// files: it is told of `beside` in its place, and only where its turn was
/// asked beside one. Of a list of tiles, or of what is offered, it is told that
/// as well, and of the thread as the catalog has it, which nothing requires
/// then. Any other operation it is told as the catalog has it.
///
/// None where the catalog's own cannot be read as one that names a thread,
/// and of one that is of a shared thread alone where there is none beside.
pub fn form(operation: &str, schema: &str, beside: bool) -> Option<String> {
    let is_shared = matches!(operation, FILE_OFFER | FILE_WITHDRAW);
    let may_name = matches!(operation, TILE_LIST | FILE_OFFERS);
    let is_drawn = matches!(operation, CANVAS_READ | CANVAS_APPLY);
    if !is_shared && !is_drawn && !(may_name && beside) {
        return Some(schema.to_owned());
    }
    if is_shared && !beside {
        return None;
    }
    let read = |text: &str| json::read(text.as_bytes()).ok();
    let mut schema = read(schema)?.as_object()?.clone();
    let mut takes = schema.get("properties")?.as_object()?.clone();
    if !may_name {
        takes.remove(THREAD)?;
    }
    if beside {
        let told = match operation {
            FILE_OFFER | FILE_WITHDRAW => BESIDE_OFFER,
            TILE_LIST | FILE_OFFERS => BESIDE_LIST,
            _ => BESIDE_FORM,
        };
        takes.insert(BESIDE.to_owned(), read(told)?);
    }
    schema.insert("properties".to_owned(), Value::Object(takes));
    let needs = schema.remove("required");
    let needs = needs.as_ref().and_then(Value::as_list).unwrap_or_default();
    let is_left = |name: &&Value| name.as_text() != Some(THREAD);
    let mut needs: Vec<_> = needs.iter().filter(is_left).cloned().collect();
    if is_shared {
        needs.push(BESIDE.into());
    }
    if !needs.is_empty() {
        schema.insert("required".to_owned(), Value::List(needs));
    }
    Some(json::write(&Value::Object(schema)))
}

/// A short name of lower-case letters, digits, `_` and `-`.
fn is_name(text: &str) -> bool {
    let plain = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_' || b == b'-';
    (1..=MAX_KIND_CHARS).contains(&text.len()) && text.bytes().all(plain)
}

fn say(args: &Members) -> Result<Parsed, Refusal> {
    closed(args, &["body"])?;
    let body = text(args, "body")?;
    if body.trim().is_empty() {
        return Err(MALFORMED);
    }
    if body.chars().count() > MAX_MESSAGE_CHARS {
        return Err(TOO_LONG);
    }
    Ok(Parsed::Say {
        line: NewMessage {
            body: body.to_owned(),
        },
    })
}

fn put(args: &Members) -> Result<Parsed, Refusal> {
    closed(args, &["tiles", BESIDE])?;
    let beside = beside(args)?;
    let entries = args.get("tiles").and_then(Value::as_list);
    let entries = entries.ok_or(MALFORMED)?;
    if !(1..=MAX_TILES).contains(&entries.len()) {
        return Err(MALFORMED);
    }
    let read = entries
        .iter()
        .map(|entry| edit(entry.as_object().ok_or(MALFORMED)?));
    let tiles = read.collect::<Result<Vec<_>, _>>()?;
    // Each of a tile of its own, by a name of its own, and what one names
    // is there.
    let known = |of: &TileOf| match of {
        TileOf::Known { tile, .. } => Some(TileLink::Tile(*tile)),
        TileOf::New { name } => name.clone().map(TileLink::New),
    };
    let named: Vec<TileLink> = tiles.iter().filter_map(|it| known(&it.of)).collect();
    let distinct = (1..named.len()).all(|at| !named[..at].contains(&named[at]));
    let mut links = tiles.iter().flat_map(|it| {
        let inside = it.inside.link().into_iter();
        inside.chain(it.after.iter().flatten())
    });
    let is_there = |link: &TileLink| matches!(link, TileLink::Tile(_)) || named.contains(link);
    if !distinct || !links.all(is_there) {
        return Err(MALFORMED);
    }
    if beside
        && tiles
            .iter()
            .any(|it| it.asks.is_some_and(|it| it != Asks::None))
    {
        return Err(ASKS_ALOUD);
    }
    Ok(Parsed::Put { beside, tiles })
}

/// One entry of `put_tiles`.
fn edit(args: &Members) -> Result<TileEdit, Refusal> {
    let known = [
        "tile",
        "base",
        "as",
        "tile_kind",
        "title",
        "text",
        "mark",
        "asks",
        "choices",
        "inside",
        "after",
        "params",
    ];
    closed(args, &known)?;
    let of = match (args.get("tile"), args.get("base"), args.get("as")) {
        (None, None, name) => TileOf::New {
            name: name.map(|it| own_name(it).ok_or(MALFORMED)).transpose()?,
        },
        (Some(tile), Some(base), None) => TileOf::Known {
            tile: tile
                .as_text()
                .and_then(|it| it.parse().ok())
                .ok_or(MALFORMED)?,
            base: base.as_integer().ok_or(MALFORMED)?,
        },
        _ => return Err(MALFORMED),
    };
    let words = |name: &str, fits: &dyn Fn(&str) -> bool| {
        let read = args.get(name).map(|it| it.as_text().ok_or(MALFORMED));
        match read.transpose()? {
            Some(text) if !fits(text) => Err(MALFORMED),
            text => Ok(text.map(str::to_owned)),
        }
    };
    let list = |name: &str, most: usize| {
        let read = args.get(name).map(|it| it.as_list().ok_or(MALFORMED));
        match read.transpose()? {
            Some(items) if items.len() > most => Err(MALFORMED),
            items => Ok(items),
        }
    };
    let choices = list("choices", MAX_CHOICES)?
        .map(|items| {
            let texts = items.iter().map(|it| it.as_text().map(str::to_owned));
            let texts = texts.collect::<Option<Vec<_>>>().ok_or(MALFORMED)?;
            let distinct = (1..texts.len()).all(|at| !texts[..at].contains(&texts[at]));
            let fit = texts.iter().all(|it| tiles::is_line(it, MAX_CHOICE_CHARS));
            if texts.is_empty() || !distinct || !fit {
                return Err(MALFORMED);
            }
            Ok(texts)
        })
        .transpose()?;
    let after = list("after", MAX_AFTER)?
        .map(|items| {
            let links = items.iter().map(link).collect::<Option<Vec<_>>>();
            let links = links.ok_or(MALFORMED)?;
            let distinct = (1..links.len()).all(|at| !links[..at].contains(&links[at]));
            if distinct { Ok(links) } else { Err(MALFORMED) }
        })
        .transpose()?;
    let inside = match args.get("inside") {
        None => Inside::Keep,
        Some(it) if it.as_text() == Some("") => Inside::Clear,
        Some(it) => Inside::Set(link(it).ok_or(MALFORMED)?),
    };
    let params = args.get("params").map(|it| {
        let read = tiles::params(&json::write(it));
        read.ok_or(MALFORMED)
    });
    let edit = TileEdit {
        kind: words("tile_kind", &is_name)?,
        title: words("title", &|it| tiles::is_line(it, MAX_TITLE_CHARS))?,
        text: words("text", &tiles::is_text)?,
        mark: args
            .get("mark")
            .map(|it| it.as_text().and_then(Mark::parse).ok_or(MALFORMED))
            .transpose()?,
        asks: args
            .get("asks")
            .map(|it| it.as_text().and_then(Asks::parse).ok_or(MALFORMED))
            .transpose()?,
        choices,
        inside,
        after,
        params: params.transpose()?,
        of,
    };
    // What is picked, and what of, are set of a new tile together, and
    // nothing is picked of one that asks otherwise.
    let is_new = matches!(edit.of, TileOf::New { .. });
    let picks = edit.asks.map(Asks::picks);
    let agrees = match (&edit.choices, picks) {
        (Some(_), Some(false)) => false,
        (Some(_), None) | (None, Some(true)) => !is_new,
        _ => true,
    };
    let whole = !is_new || (edit.kind.is_some() && edit.title.is_some());
    if agrees && whole {
        Ok(edit)
    } else {
        Err(MALFORMED)
    }
}

/// What a call calls a tile it makes, for the rest of it to name.
fn own_name(value: &Value) -> Option<String> {
    let name = value.as_text()?;
    let begins = name.starts_with(|c: char| c.is_ascii_lowercase());
    (begins && is_name(name) && !name.contains('_')).then(|| name.to_owned())
}

/// A tile there is, or one the same call makes. No name reads as an id.
fn link(value: &Value) -> Option<TileLink> {
    let id = value.as_text()?.parse().ok().map(TileLink::Tile);
    id.or_else(|| own_name(value).map(TileLink::New))
}

/// What a turn does itself, as a brain is told it: with `beside`, what
/// reaches the shared thread it was asked beside as well.
pub fn tools(beside: bool) -> Vec<Tool> {
    let tool = |name: &str, description: &str, parameters: &str| Tool {
        name: name.to_owned(),
        description: description.to_owned(),
        parameters: parameters.to_owned(),
    };
    let there = if beside {
        format!(r#","{BESIDE}":{BESIDE_FORM}"#)
    } else {
        String::new()
    };
    let put = format!(
        r#"{{"type":"object","additionalProperties":false,"required":["tiles"],"properties":{{"tiles":{{"type":"array","minItems":1,"maxItems":{MAX_TILES},"items":{{"type":"object","additionalProperties":false,"properties":{{"tile":{{"type":"string","description":"The id of the tile to change. Left out, a new one is put, which needs tile_kind and title"}},"base":{{"type":"integer","description":"The revision of the tile as you read it, with tile"}},"as":{{"type":"string","description":"What the rest of this call names the new tile by, in inside and after: a short name like move-1"}},"tile_kind":{{"type":"string","description":"task, question, note, group, or a name of your own of at most {MAX_KIND_CHARS} characters"}},"title":{{"type":"string","description":"One line of at most {MAX_TITLE_CHARS} characters"}},"text":{{"type":"string","description":"Plain text of at most {MAX_TEXT_CHARS} characters, shown as it is written: no Markdown, and each link as its bare address. An empty one clears it"}},"mark":{{"type":"string","enum":["open","done","dropped"]}},"asks":{{"type":"string","enum":["none","one","many","words"],"description":"How it is answered: by one of its choices, by several, or in words"}},"choices":{{"type":"array","maxItems":{MAX_CHOICES},"items":{{"type":"string"}},"description":"What may be picked, with asks one or many: each a line of at most {MAX_CHOICE_CHARS} characters"}},"inside":{{"type":"string","description":"The tile it is inside: an id, or an as of this call; an empty one takes it out"}},"after":{{"type":"array","maxItems":{MAX_AFTER},"items":{{"type":"string"}},"description":"The tiles it comes after, each an id or an as of this call"}},"params":{{"description":"Any JSON but null, kept on the tile as it is"}}}}}}}}{there}}}}}"#
    );
    let mut tools = vec![tool(
        PUT_TILES,
        "Put tiles in this thread, or change ones that are there: all of them, or none. A tile \
         carries no permission of its own. What you leave out of a tile stays as it is. stale \
         answers which one is another than you read, at its revision now.",
        &put,
    )];
    if beside {
        tools.push(tool(
            SAY_ALOUD,
            "Say something in the shared thread this was asked beside, as your person's Aqua. \
             Everyone in that thread reads it. Your person is asked first if it uses anything \
             that someone there couldn't read.",
            r#"{"type":"object","additionalProperties":false,"required":["body"],"properties":{"body":{"type":"string"}}}"#,
        ));
    }
    tools
}

#[cfg(test)]
mod tests {
    use prima::json::Document;

    use super::*;
    use crate::turn::CallId;

    fn call(operation: &str, args: &str) -> ToolCall {
        ToolCall {
            id: CallId("c1".to_owned()),
            operation: operation.to_owned(),
            args: args.to_owned(),
            provider: None,
        }
    }

    #[test]
    fn a_call_reads_as_what_it_asks_for() {
        assert_eq!(parse(&call("run.start", "{}")), Ok(Parsed::Operation));
        let said = parse(&call(SAY_ALOUD, r#"{"body":"Hello."}"#)).unwrap();
        assert!(matches!(said, Parsed::Say { line } if line.body == "Hello."));
        let put = r#"{"tiles":[{"as":"move","tile_kind":"group","title":"Move"},
            {"tile_kind":"question","title":"Where?","asks":"one","choices":["Fly","Netlify"],
             "inside":"move","after":["til_01a09fee-045b-770b-b745-a62792bb8798"],"params":[1]},
            {"tile":"til_01a09fee-045b-770b-b745-a62792bb8798","base":3,"mark":"done","inside":""}]}"#;
        let Parsed::Put { beside, tiles } = parse(&call(PUT_TILES, put)).unwrap() else {
            panic!("tiles")
        };
        let [group, question, known] = &tiles[..] else {
            panic!("three")
        };
        let new = |name: Option<&str>| TileOf::New {
            name: name.map(str::to_owned),
        };
        assert_eq!(
            (beside, &group.of, &question.of),
            (false, &new(Some("move")), &new(None))
        );
        assert_eq!(
            question.inside,
            Inside::Set(TileLink::New("move".to_owned()))
        );
        assert_eq!(
            (question.asks, known.mark),
            (Some(Asks::One), Some(Mark::Done))
        );
        assert_eq!((&known.inside, &known.title), (&Inside::Clear, &None));
        assert!(matches!(known.of, TileOf::Known { base: 3, .. }));
    }

    #[test]
    fn what_does_not_read_is_refused() {
        let long = format!(r#"{{"body":"{}"}}"#, "a".repeat(MAX_MESSAGE_CHARS + 1));
        let cases = [
            ("run.start", ""),
            ("run.start", "[]"),
            ("run.start", "{"),
            ("nothing", "{}"),
            ("Run.Start", "{}"),
            ("", "{}"),
            (SAY_ALOUD, "{}"),
            (SAY_ALOUD, r#"{"body":" "}"#),
            (SAY_ALOUD, r#"{"body":"a","thread":"x"}"#),
            (SAY_ALOUD, &long),
        ];
        for (operation, args) in cases {
            assert!(parse(&call(operation, args)).is_err(), "{operation} {args}");
        }
        let unnamed = ToolCall {
            id: CallId(String::new()),
            ..call("run.start", "{}")
        };
        assert!(parse(&unnamed).is_err());
    }

    #[test]
    fn tiles_that_do_not_read_are_refused_whole() {
        const ID: &str = "til_01a09fee-045b-770b-b745-a62792bb8798";
        let whole = r#"{"tile_kind":"note","title":"A"}"#;
        let many = vec![whole; MAX_TILES + 1].join(",");
        let long = "a".repeat(tiles::MAX_TEXT_CHARS + 1);
        let entries = [
            String::new(),
            many,
            "1".to_owned(),
            r#"{"title":"A"}"#.to_owned(),
            r#"{"tile_kind":"note"}"#.to_owned(),
            r#"{"tile_kind":"Note","title":"A"}"#.to_owned(),
            r#"{"tile_kind":"note","title":" "}"#.to_owned(),
            r#"{"tile_kind":"note","title":"A\nB"}"#.to_owned(),
            r#"{"tile_kind":"note","title":"A","base":1}"#.to_owned(),
            r#"{"tile_kind":"note","title":"A","kind":"note"}"#.to_owned(),
            r#"{"tile_kind":"note","title":"A","as":"a_b"}"#.to_owned(),
            r#"{"tile_kind":"note","title":"A","params":null}"#.to_owned(),
            r#"{"tile_kind":"note","title":"A","mark":"closed"}"#.to_owned(),
            r#"{"tile_kind":"note","title":"A","inside":"nothing"}"#.to_owned(),
            r#"{"tile_kind":"note","title":"A","after":["x"]}"#.to_owned(),
            r#"{"tile_kind":"question","title":"A","asks":"one"}"#.to_owned(),
            r#"{"tile_kind":"question","title":"A","asks":"one","choices":[]}"#.to_owned(),
            r#"{"tile_kind":"question","title":"A","asks":"one","choices":["a","a"]}"#.to_owned(),
            r#"{"tile_kind":"question","title":"A","asks":"words","choices":["a"]}"#.to_owned(),
            r#"{"tile_kind":"question","title":"A","choices":["a"]}"#.to_owned(),
            format!(r#"{{"tile_kind":"note","title":"A","text":"{long}"}}"#),
            format!(r#"{{"tile":"{ID}","title":"A"}}"#),
            format!(r#"{{"tile":"{ID}","base":1,"as":"a"}}"#),
            format!(r#"{{"tile":"{ID}","base":1}},{{"tile":"{ID}","base":1}}"#),
            r#"{"tile_kind":"note","title":"A","as":"a"},{"tile_kind":"note","title":"A","as":"a"}"#
                .to_owned(),
        ];
        for entry in entries {
            let args = format!(r#"{{"tiles":[{entry}]}}"#);
            assert_eq!(
                parse(&call(PUT_TILES, &args)),
                Err(MALFORMED),
                "{entry:.80}"
            );
        }
        assert!(parse(&call(PUT_TILES, &format!(r#"{{"tiles":[{whole}]}}"#))).is_ok());
    }

    #[test]
    fn a_tile_beside_asks_nothing() {
        let put = |asks: &str| {
            let args = format!(
                r#"{{"beside":true,"tiles":[{{"tile_kind":"note","title":"A","asks":"{asks}"}}]}}"#
            );
            parse(&call(PUT_TILES, &args))
        };
        assert_eq!(put("words"), Err(ASKS_ALOUD));
        assert!(matches!(put("none"), Ok(Parsed::Put { beside: true, .. })));
    }

    #[test]
    fn every_tool_a_turn_does_itself_is_told_with_a_schema_that_reads() {
        for beside in [false, true] {
            let tools = tools(beside);
            assert_eq!(tools.len(), if beside { 2 } else { 1 });
            for tool in tools {
                let schema = Document::parse(&tool.parameters).unwrap();
                assert!(schema.value().get("properties").is_some(), "{}", tool.name);
                // None is a name of the catalog, so none is taken for one.
                assert!(OpName::parse(&tool.name).is_none(), "{}", tool.name);
            }
        }
    }
    /// A schema of the shape the catalog's of a canvas has: a thread it needs,
    /// spelled out, and more that is its owner's.
    const TAKES: &str = r#"{"type":"object","additionalProperties":false,"required":["thread","base"],"properties":{"thread":{"type":"string","minLength":40,"maxLength":40},"base":{"type":"integer","minimum":0}}}"#;

    /// What a brain is told of a canvas is worked out from what the catalog
    /// says: the thread is not its to name, and `beside` is there where there
    /// is one beside.
    #[test]
    fn a_brain_is_told_of_beside_in_place_of_a_canvas_s_thread() {
        let taken = |beside: bool| {
            let told = form(CANVAS_APPLY, TAKES, beside).unwrap();
            let told = Document::parse(&told).unwrap();
            let names = |value: &Value| -> Vec<String> {
                let names = value.as_object().unwrap().names();
                names.map(str::to_owned).collect()
            };
            let needs = told.value().get("required").unwrap().as_list().unwrap();
            assert_eq!(needs, [Value::from("base")]);
            let closed = told.value().get("additionalProperties").unwrap();
            assert_eq!(closed.as_bool(), Some(false));
            let takes = told.value().get("properties").unwrap();
            let base = takes.get("base").unwrap();
            assert_eq!(json::write(base), r#"{"minimum":0,"type":"integer"}"#);
            names(takes)
        };
        assert_eq!(taken(false), ["base"]);
        assert_eq!(taken(true), ["base", "beside"]);
        // One that needs nothing else says nothing of what it needs.
        let alone = r#"{"type":"object","required":["thread"],"properties":{"thread":{}}}"#;
        let told = form(CANVAS_READ, alone, false).unwrap();
        assert_eq!(told, r#"{"properties":{},"type":"object"}"#);
        // Any other operation is told as it is declared, to the letter, and a
        // canvas's that names no thread is none a turn could fill in.
        assert_eq!(form("run.start", TAKES, true).as_deref(), Some(TAKES));
        // What is of a shared thread alone needs it said, and is told of
        // where there is one.
        for shared in [FILE_OFFER, FILE_WITHDRAW] {
            assert_eq!(form(shared, TAKES, false), None);
            let told = Document::parse(&form(shared, TAKES, true).unwrap()).unwrap();
            let needs = told.value().get("required").unwrap().as_list().unwrap();
            assert_eq!(needs, [Value::from("base"), Value::from(BESIDE)]);
            for args in [
                "{}",
                r#"{"beside":false}"#,
                r#"{"beside":true,"thread":"x"}"#,
            ] {
                assert_eq!(parse(&call(shared, args)), Err(MALFORMED), "{args}");
            }
            let beside = parse(&call(shared, r#"{"beside":true}"#));
            assert!(matches!(beside, Ok(Parsed::InThread { beside: true, .. })));
        }
        for bad in ["{", "[]", "{}", r#"{"properties":{"base":{}}}"#] {
            assert_eq!(form(CANVAS_READ, bad, true), None, "{bad}");
        }
        // A list may be of any thread it is let read, and of the one beside
        // without its id.
        let list = r#"{"type":"object","properties":{"closed":{},"thread":{}}}"#;
        assert_eq!(form(TILE_LIST, list, false).as_deref(), Some(list));
        let told = Document::parse(&form(TILE_LIST, list, true).unwrap()).unwrap();
        let takes = told.value().get("properties").unwrap().as_object().unwrap();
        let takes: Vec<_> = takes.names().collect();
        assert_eq!(takes, ["beside", "closed", "thread"]);
        assert!(told.value().get("required").is_none());
        for args in [r#"{"thread":"x"}"#, "{}"] {
            assert_eq!(parse(&call(TILE_LIST, args)), Ok(Parsed::Operation));
        }
        let both = call(TILE_LIST, r#"{"beside":true,"thread":"x"}"#);
        assert_eq!(parse(&both), Err(MALFORMED));
    }

    /// Files are offered in shared threads alone: a list of them is of the one
    /// beside or of one that is named, and never of the turn's own.
    #[test]
    fn what_is_offered_is_listed_beside_or_where_a_thread_is_named() {
        let list =
            r#"{"type":"object","required":["thread"],"properties":{"before":{},"thread":{}}}"#;
        assert_eq!(form(FILE_OFFERS, list, false).as_deref(), Some(list));
        let told = Document::parse(&form(FILE_OFFERS, list, true).unwrap()).unwrap();
        let takes = told.value().get("properties").unwrap().as_object().unwrap();
        let takes: Vec<_> = takes.names().collect();
        assert_eq!(takes, ["before", "beside", "thread"]);
        assert!(told.value().get("required").is_none());
        let beside = parse(&call(FILE_OFFERS, r#"{"beside":true}"#));
        assert!(matches!(beside, Ok(Parsed::InThread { beside: true, .. })));
        let named = call(FILE_OFFERS, r#"{"thread":"x"}"#);
        assert_eq!(parse(&named), Ok(Parsed::Operation));
        for args in [r#"{"beside":false}"#, r#"{"beside":true,"thread":"x"}"#] {
            assert_eq!(parse(&call(FILE_OFFERS, args)), Err(MALFORMED), "{args}");
        }
    }

    /// An offer is told to its two alone, and nobody who offers one is told
    /// that everyone there reads it.
    #[test]
    fn who_reads_what_is_done_beside_is_said_of_each() {
        let said = |operation: &str| {
            let told = Document::parse(&form(operation, TAKES, true).unwrap()).unwrap();
            let beside = told.value().get("properties").unwrap().get(BESIDE);
            json::write(beside.unwrap())
        };
        let everyone = "everyone in it reads it";
        assert!(said(CANVAS_APPLY).contains(everyone));
        for offer in [FILE_OFFER, FILE_WITHDRAW] {
            let said = said(offer);
            assert!(!said.contains(everyone) && said.contains("the one an offer is to"));
        }
    }
}
