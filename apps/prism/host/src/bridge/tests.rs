// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::sync::Arc;

use serde_json::Value as Json;

use super::*;
use crate::assets::Media;

const THREAD: &str = "thr_01a09fee-045b-770b-b745-a62792bb8798";
const MESSAGE: &str = "msg_01a09fee-045b-770b-b745-a62792bb8798";

fn bridge() -> Bridge {
    let mut bridge = Bridge::new(Catalog::GENERATED);
    assert!(bridge.raise(1).is_empty());
    bridge.enable();
    bridge
}

fn said(bridge: &mut Bridge, msg: &Json) -> Result<Option<FromApp>, Refused> {
    let epoch = bridge.epoch();
    bridge.receive(&json!({"epoch": epoch, "msg": msg}).to_string())
}

fn op(id: u64, name: &str) -> Json {
    json!({"t": "op", "id": id, "op": name, "args": {}, "idem": "k"})
}

fn sub(id: u64, stream: &str) -> Json {
    json!({"t": "sub", "id": id, "stream": stream, "args": {}, "credit": 8})
}

fn blob() -> String {
    Digest::of(b"x").to_string()
}

fn asset(id: u64) -> Json {
    json!({"t": "asset", "id": id, "thread": THREAD, "blob": blob()})
}

fn host(id: u64, act: &str) -> Json {
    json!({"t": "host", "id": id, "act": act})
}

fn fault(taken: Result<Option<FromApp>, Refused>) -> Fault {
    match taken {
        Err(Refused::Message(fault)) => fault,
        other => panic!("{other:?}"),
    }
}

/// A payload's envelope, read back.
fn json_of(payload: &Payload) -> Json {
    serde_json::from_str(&payload.json).unwrap()
}

/// The answer under a request's own number, by its reason.
fn answered(taken: Result<Option<FromApp>, Refused>) -> (Json, String) {
    let Err(Refused::Request(payload)) = taken else {
        panic!("{taken:?}");
    };
    let msg = json_of(&payload)["msg"].clone();
    let reason = msg["refusal"]["reason"].as_str().or(msg["reason"].as_str());
    let reason = reason.unwrap().to_owned();
    (msg["id"].clone(), reason)
}

#[test]
fn each_message_is_taken() {
    let mut bridge = bridge();
    let op = json!({"t": "op", "id": 1, "op": "message.send", "args": {"b": 1.5, "a": "é"}, "idem": "k1"});
    let Ok(Some(FromApp::Op { id: 1, call })) = said(&mut bridge, &op) else {
        panic!("an op");
    };
    assert_eq!(
        (&*call.op, call.idem.as_str(), call.confirmation),
        ("message.send", "k1", None)
    );
    let args: Json = serde_json::from_str(call.args.as_str()).unwrap();
    assert_eq!(args, op["args"]);

    let mut stream = sub(2, "canvas.changes");
    stream["cursor"] = "18446744073709551615".into();
    let Ok(Some(FromApp::Sub {
        id: 2,
        lane: Lane::Interactive,
        reading,
    })) = said(&mut bridge, &stream)
    else {
        panic!("a sub");
    };
    assert_eq!((reading.cursor, reading.credit), (Some(u64::MAX), 8));
    let mut take = |msg: Json| said(&mut bridge, &msg).unwrap().unwrap();
    assert_eq!(
        take(json!({"t": "credit", "id": 2, "n": 4})),
        FromApp::Credit { id: 2, n: 4 }
    );
    assert_eq!(
        take(json!({"t": "unsub", "id": 2})),
        FromApp::Unsub { id: 2 }
    );
    let thread = ThreadRef::parse(THREAD).unwrap();
    let digest = Digest::parse(&blob()).unwrap();
    assert_eq!(
        take(asset(3)),
        FromApp::Asset {
            id: 3,
            thread,
            blob: digest
        }
    );
    assert_eq!(
        take(json!({"t": "cancel", "id": 3})),
        FromApp::Cancel { id: 3 }
    );
    assert_eq!(
        take(json!({"t": "draft", "draft": ""})),
        FromApp::Draft(Text(String::new()))
    );
    let mut id = 3;
    let mut act = |mut msg: Json| {
        id += 1;
        msg["id"] = id.into();
        match take(msg) {
            FromApp::Host { act, .. } => act,
            other => panic!("{other:?}"),
        }
    };
    for (name, form) in [
        ("secret_form", Form::Secret),
        ("pair_form", Form::Pair),
        ("share_form", Form::Share),
        ("security", Form::Security),
    ] {
        assert_eq!(act(host(0, name)), HostAct::Form(form, None));
    }
    assert_eq!(act(host(0, "homes")), HostAct::Homes);
    let with = |name: &str, arg: Json| {
        let mut msg = host(0, name);
        msg["arg"] = arg;
        msg
    };
    // A secret's page is for a credential by its ID, or for a key of a service by the one name that is known of it.
    let entry = "ent_01a09fee-045b-770b-b745-a62792bb8798";
    for (arg, of) in [
        (entry, Of::Entry(EntryId::parse(entry).unwrap())),
        ("openai", Of::Service(Service::Openai)),
        ("openrouter", Of::Service(Service::Openrouter)),
    ] {
        assert_eq!(
            act(with("secret_form", arg.into())),
            HostAct::Form(Form::Secret, Some(of))
        );
        assert_eq!(
            serde_json::to_value(of).unwrap()[if arg == entry { "entry" } else { "service" }],
            arg
        );
    }
    let link = "https://example.com/a";
    assert_eq!(
        act(with("open_link", link.into())),
        HostAct::OpenLink(Page::parse(link).unwrap())
    );
    assert_eq!(
        act(with("copy", "a\nb".into())),
        HostAct::Copy(Text("a\nb".into()))
    );
    let path = "/notes/a.md";
    let file = Saved::File { path: path.into() };
    assert_eq!(
        act(with("download", json!({"kind": "file", "path": path}))),
        HostAct::Download(file)
    );
    let attached = json!({"kind": "attachment", "thread": THREAD, "message": MESSAGE, "index": 0});
    let message = MessageId::parse(MESSAGE).unwrap();
    let saved = Saved::Attachment {
        thread,
        message,
        index: 0,
    };
    assert_eq!(act(with("download", attached)), HostAct::Download(saved));
    let pick = json!({"accept": ["image/png", ".glb"], "many": true});
    let accept = vec!["image/png".to_owned(), ".glb".to_owned()];
    assert_eq!(
        act(with("pick", pick)),
        HostAct::Pick { accept, many: true }
    );
}

#[test]
fn what_is_no_message_is_malformed() {
    let with = |mut msg: Json, name: &str, value: Json| {
        msg[name] = value;
        msg
    };
    let without = |mut msg: Json, name: &str| {
        msg.as_object_mut().unwrap().remove(name).unwrap();
        msg
    };
    let act = |name: &str, arg: Json| with(host(1, name), "arg", arg);
    let send = || op(1, "message.send");
    for msg in [
        json!("op"),
        json!({"t": "settle", "id": 1}),
        json!({"t": "home"}),
        without(send(), "id"),
        without(send(), "args"),
        without(send(), "idem"),
        with(send(), "id", (-1).into()),
        with(send(), "id", 1.5.into()),
        with(send(), "id", "1".into()),
        with(send(), "args", json!([])),
        with(send(), "idem", "".into()),
        with(send(), "idem", "a b".into()),
        with(send(), "op", "a".repeat(65).into()),
        with(send(), "confirmation", "card_1".into()),
        with(send(), "home", "https://bob.example".into()),
        without(sub(1, "thread.events"), "credit"),
        with(sub(1, "thread.events"), "credit", (1_u64 << 32).into()),
        with(sub(1, "thread.events"), "cursor", 3.into()),
        with(sub(1, "thread.events"), "cursor", "03".into()),
        with(asset(1), "thread", "thr_1".into()),
        with(asset(1), "blob", blob().to_uppercase().into()),
        json!({"t": "draft", "draft": null}),
        host(1, "settle"),
        host(1, "copy"),
        act("homes", "x".into()),
        act("secret_form", Json::Null),
        act("secret_form", "anthropic".into()),
        act("secret_form", "OpenAI".into()),
        act("secret_form", "api.openai.com".into()),
        act("open_link", "javascript:alert(1)".into()),
        act("open_link", "http://example.com".into()),
        act("open_link", "https://a:b@example.com".into()),
        act(
            "open_link",
            format!("https://example.com/{}", "a".repeat(2_048)).into(),
        ),
        act("copy", "".into()),
        act("copy", "a".repeat(65_537).into()),
        act("copy", json!({"html": "<b>"})),
        act(
            "download",
            json!({"kind": "file", "path": "a".repeat(1_025)}),
        ),
        act(
            "download",
            json!({"kind": "file", "path": "/a", "to": "/etc/passwd"}),
        ),
        act(
            "download",
            json!({"kind": "attachment", "thread": THREAD, "message": "x", "index": 0}),
        ),
        act("download", "/etc/passwd".into()),
        act("pick", json!({"accept": vec!["a"; 17], "many": false})),
        act("pick", json!({"accept": []})),
    ] {
        let mut bridge = bridge();
        assert_eq!(fault(said(&mut bridge, &msg)), Fault::Malformed, "{msg}");
        // It introduced no number.
        assert!(said(&mut bridge, &send()).is_ok(), "{msg}");
    }
    let mut bridge = bridge();
    let send = send();
    for message in [
        String::new(),
        "{".to_owned(),
        json!({"msg": send}).to_string(),
        json!({"epoch": 1, "msg": send, "home": 1}).to_string(),
        json!({"epoch": "1", "msg": send}).to_string(),
        r#"{"epoch":1,"epoch":1,"msg":{"t":"draft","draft":""}}"#.to_owned(),
    ] {
        assert_eq!(
            fault(bridge.receive(&message)),
            Fault::Malformed,
            "{message}"
        );
    }
}

#[test]
fn the_application_calls_what_is_listed_for_it() {
    let mut bridge = bridge();
    let mut refused = |msg: Json| answered(said(&mut bridge, &msg));
    for (id, name, reason) in [
        (1, "system.settle", "kernel_only"),
        (2, "vault.put", "kernel_only"),
        // Nobody listed it, so nobody may.
        (3, "system.nothing", "kernel_only"),
        (4, "canvas.asset", "use_asset"),
    ] {
        assert_eq!(
            refused(op(id, name)),
            (id.into(), reason.to_owned()),
            "{name}"
        );
    }
    // A stream has an end, and no answer.
    for (id, name) in [(5, "system.cards"), (6, "thread.nothing")] {
        assert_eq!(
            refused(sub(id, name)),
            (id.into(), "refused".to_owned()),
            "{name}"
        );
    }
    // A number that was refused is spent, and is not open.
    assert_eq!(
        fault(said(&mut bridge, &op(6, "message.send"))),
        Fault::NumberReused
    );
    assert_eq!(
        said(&mut bridge, &json!({"t": "credit", "id": 5, "n": 1})),
        Ok(None)
    );
    // What every catalog of the shipped host holds back, it holds back too.
    let mut shipped = Bridge::new(Catalog::GENERATED);
    shipped.raise(1);
    shipped.enable();
    for (id, name) in [
        (1, "system.settle"),
        (2, "vault.intake"),
        (3, "vault.authorize"),
    ] {
        assert_eq!(
            answered(said(&mut shipped, &op(id, name))).1,
            "kernel_only",
            "{name}"
        );
    }
    assert_eq!(
        answered(said(&mut shipped, &op(4, "canvas.asset"))).1,
        "use_asset"
    );
}

#[test]
fn numbers_rise_and_the_rest_name_one_that_is_open() {
    let mut bridge = bridge();
    assert!(said(&mut bridge, &op(5, "message.send")).is_ok());
    for msg in [
        op(5, "message.send"),
        sub(4, "thread.events"),
        asset(5),
        host(1, "homes"),
    ] {
        assert_eq!(fault(said(&mut bridge, &msg)), Fault::NumberReused, "{msg}");
    }
    said(&mut bridge, &sub(6, "thread.events")).unwrap();
    said(&mut bridge, &asset(7)).unwrap();
    said(&mut bridge, &host(8, "homes")).unwrap();
    // Each names its own kind of request, and is dropped for any other.
    for (kind, ids) in [
        ("unsub", [5, 7, 8, 9]),
        ("cancel", [5, 6, 9, 0]),
        ("credit", [5, 7, 8, 9]),
    ] {
        for id in ids {
            let mut msg = json!({"t": kind, "id": id});
            if kind == "credit" {
                msg["n"] = 1.into();
            }
            assert_eq!(said(&mut bridge, &msg), Ok(None), "{msg}");
        }
    }
    assert_eq!(
        said(&mut bridge, &json!({"t": "unsub", "id": 6})),
        Ok(Some(FromApp::Unsub { id: 6 }))
    );
    assert_eq!(said(&mut bridge, &json!({"t": "unsub", "id": 6})), Ok(None));
    assert_eq!(
        said(&mut bridge, &json!({"t": "cancel", "id": 8})),
        Ok(Some(FromApp::Cancel { id: 8 }))
    );
    assert_eq!(bridge.reply(8, &Reply::Form(FormEnd::Done)), None);
}

/// The list of homes is the host's own: it is asked for whatever became of
/// the session, and counts in none where none is there.
#[test]
fn the_list_of_homes_is_asked_for_in_no_session() {
    let mut bridge = Bridge::new(Catalog::GENERATED);
    let opens = |id| {
        let act = HostAct::Homes;
        Ok(Some(FromApp::Host { id, act }))
    };
    // Before the first session there is, by an application that has asked for
    // other things and keeps them for it.
    assert_eq!(said(&mut bridge, &host(9, "homes")), opens(9));
    assert_eq!(
        fault(said(&mut bridge, &host(9, "homes"))),
        Fault::NumberReused
    );
    assert_eq!(
        fault(said(&mut bridge, &host(10, "security"))),
        Fault::EpochOver
    );
    let done = json_of(&bridge.reply(9, &Reply::Form(FormEnd::Closed)).unwrap());
    assert_eq!(
        done,
        json!({"epoch": 0, "msg": {"t": "ret", "id": 9, "ok": {"state": "closed"}}})
    );
    bridge.enable();
    said(&mut bridge, &op(1, "message.send")).unwrap();
    // And once the session is over, or was never agreed on.
    bridge.raise(1);
    for (id, why) in [(12, Fault::EpochOver), (13, Fault::CatalogMismatch)] {
        bridge.shut(why);
        assert_eq!(said(&mut bridge, &host(id, "homes")), opens(id));
        assert_eq!(fault(said(&mut bridge, &op(id, "message.send"))), why);
    }
    let of_another = json!({"epoch": 0, "msg": host(14, "homes")}).to_string();
    assert_eq!(fault(bridge.receive(&of_another)), Fault::EpochOver);
}

#[test]
fn a_message_of_another_epoch_does_nothing() {
    let mut bridge = Bridge::new(Catalog::GENERATED);
    assert_eq!(
        fault(said(&mut bridge, &op(1, "message.send"))),
        Fault::EpochOver
    );
    bridge.raise(1);
    bridge.enable();
    said(&mut bridge, &op(7, "message.send")).unwrap();
    said(&mut bridge, &sub(8, "thread.events")).unwrap();
    said(&mut bridge, &host(9, "homes")).unwrap();
    let over: Vec<Json> = bridge.raise(2).iter().map(json_of).collect();
    let [call, stream, host] = &over[..] else {
        panic!("{over:?}");
    };
    for (ret, id) in [(call, 7), (host, 9)] {
        assert_eq!((&ret["epoch"], &ret["msg"]["id"]), (&json!(1), &json!(id)));
        assert_eq!(ret["msg"]["refusal"]["class"], "uncertain");
    }
    assert_eq!(
        *stream,
        json!({"epoch": 1, "msg": {"t": "end", "id": 8, "reason": "session"}})
    );
    for epoch in [0, 1, 3] {
        let message = json!({"epoch": epoch, "msg": op(1, "message.send")}).to_string();
        assert_eq!(fault(bridge.receive(&message)), Fault::EpochOver);
    }
    // Numbers begin anew, and nothing more is said under the one before.
    assert!(said(&mut bridge, &op(1, "message.send")).is_ok());
    assert_eq!(bridge.answer(7, &Ok(Raw::parse("null").unwrap())), None);
    bridge.shut(Fault::CatalogMismatch);
    assert_eq!(
        fault(said(&mut bridge, &op(2, "message.send"))),
        Fault::CatalogMismatch
    );
}

#[test]
fn a_message_has_its_bounds() {
    let sized = |mut msg: Json, at: &str, total: usize| {
        let whole = |msg: &Json| json!({"epoch": 1, "msg": msg}).to_string();
        *msg.pointer_mut(at).unwrap() = "".into();
        let fill = total - whole(&msg).len();
        *msg.pointer_mut(at).unwrap() = "a".repeat(fill).into();
        let message = whole(&msg);
        assert_eq!(message.len(), total);
        message
    };
    let stream =
        || json!({"t": "sub", "id": 1, "stream": "thread.events", "args": {"a": ""}, "credit": 1});
    assert!(
        bridge()
            .receive(&sized(stream(), "/args/a", MAX_MESSAGE_BYTES))
            .is_ok()
    );
    let larger = sized(stream(), "/args/a", MAX_MESSAGE_BYTES + 1);
    assert_eq!(fault(bridge().receive(&larger)), Fault::TooLarge);
    // An op's arguments are the one exception, up to what the door takes.
    let send = || json!({"t": "op", "id": 1, "op": "message.send", "args": {"a": ""}, "idem": "k"});
    let beside = json!({"epoch": 1, "msg": send()}).to_string().len() - r#"{"a":""}"#.len();
    assert!(
        bridge()
            .receive(&sized(send(), "/args/a", MAX_ARGS_BYTES + beside))
            .is_ok()
    );
    let larger = sized(send(), "/args/a", MAX_ARGS_BYTES + beside + 1);
    assert_eq!(fault(bridge().receive(&larger)), Fault::TooLarge);
    // What is beside them is not: no spaces, and no other long member.
    let spaced = sized(send(), "/args/a", MAX_MESSAGE_BYTES + 1);
    assert!(bridge().receive(&spaced).is_ok());
    let spaced = format!("{}{spaced}", " ".repeat(MAX_BESIDE_BYTES));
    assert_eq!(fault(bridge().receive(&spaced)), Fault::TooLarge);
    let endless = "a".repeat(MAX_ARGS_BYTES + MAX_BESIDE_BYTES + 1);
    assert_eq!(fault(bridge().receive(&endless)), Fault::TooLarge);

    let draft = |length: usize| json!({"t": "draft", "draft": "a".repeat(length)});
    assert!(said(&mut bridge(), &draft(MAX_DRAFT_BYTES)).is_ok());
    assert_eq!(
        fault(said(&mut bridge(), &draft(MAX_DRAFT_BYTES + 1))),
        Fault::TooLarge
    );
    // It is counted in bytes.
    let wide = json!({"t": "draft", "draft": "é".repeat(MAX_DRAFT_BYTES / 2 + 1)});
    assert_eq!(fault(said(&mut bridge(), &wide)), Fault::TooLarge);

    let nested = |deep: usize| {
        let args = format!(
            "{}{}",
            r#"{"a":"#.repeat(deep),
            "1".to_owned() + &"}".repeat(deep)
        );
        format!(
            r#"{{"epoch":1,"msg":{{"t":"op","id":1,"op":"message.send","args":{args},"idem":"k"}}}}"#
        )
    };
    assert!(bridge().receive(&nested(MAX_MESSAGE_DEPTH - 2)).is_ok());
    for deep in [MAX_MESSAGE_DEPTH - 1, 500] {
        assert_eq!(fault(bridge().receive(&nested(deep))), Fault::Unsendable);
    }
}

#[test]
fn what_is_told_is_in_the_envelope() {
    let mut bridge = bridge();
    said(&mut bridge, &op(1, "message.send")).unwrap();
    said(&mut bridge, &op(2, "message.send")).unwrap();
    said(&mut bridge, &sub(3, "thread.events")).unwrap();
    // A home's answer goes through as it came, to the last digit.
    let ok = Raw::parse(r#"{"n":9007199254740991,"x":1e-7}"#).unwrap();
    let ret = bridge.answer(1, &Ok(ok.clone())).unwrap();
    assert_eq!(
        ret.json,
        format!(
            r#"{{"epoch":1,"msg":{{"t":"ret","id":1,"ok":{}}}}}"#,
            ok.as_str()
        )
    );
    let card = prima::CardId::mint(1, [1; 10]);
    let ret = bridge
        .answer(2, &Err(GateRejection::confirm(card)))
        .unwrap();
    assert_eq!(json_of(&ret)["msg"]["refusal"]["card"], card.to_string());
    assert_eq!(bridge.answer(2, &Ok(ok.clone())), None);
    let item = bridge.item(3, 7, &ok).unwrap();
    assert_eq!(json_of(&item)["msg"]["seq"], "7");
    assert!(bridge.end(3, "gap").is_some());
    assert_eq!((bridge.item(3, 8, &ok), bridge.end(3, "gap")), (None, None));

    let says = HomeSays {
        origin: "https://alice.example",
        name: "Alice",
        activation: None,
        state: State::Lost,
    };
    let mut home = json!({"t": "home", "home": {"origin": "https://alice.example",
        "name": "Alice", "epoch": 1, "activation": "", "state": "lost"}});
    assert_eq!(json_of(&bridge.home(&says, Beside::default())), home);
    home["draft"] = "Hel".into();
    let mut beside = Beside {
        draft: Some("Hel"),
        ..Beside::default()
    };
    assert_eq!(json_of(&bridge.home(&says, beside)), home);
    let shares = Whereabouts {
        page: PageName::parse("settings.registries").unwrap(),
        thread: None,
    };
    home["page"] = "settings.registries".into();
    beside.place = Some(&shares);
    assert_eq!(json_of(&bridge.home(&says, beside)), home);
    let thread = Whereabouts {
        page: PageName::parse("thread").unwrap(),
        thread: ThreadRef::parse(THREAD).ok(),
    };
    home["page"] = "thread".into();
    home["thread"] = THREAD.into();
    beside.place = Some(&thread);
    assert_eq!(json_of(&bridge.home(&says, beside)), home);
    home["signed"] = true.into();
    beside.signed = true;
    assert_eq!(json_of(&bridge.home(&says, beside)), home);
    let state = json!({"t": "sys_state", "open": true, "waiting": 2});
    assert_eq!(json_of(&Bridge::sys_state(true, 2)), state);
}

#[test]
fn bytes_go_beside_the_answer_that_names_them() {
    let mut bridge = bridge();
    said(&mut bridge, &host(1, "homes")).unwrap();
    said(&mut bridge, &asset(2)).unwrap();
    let file = |name: &str, bytes: &[u8]| Picked {
        name: name.to_owned(),
        bytes: bytes.to_vec(),
    };
    let picked = Reply::Picked(vec![file("a", b"one"), file("b", b""), file("c", b"three")]);
    let message = bridge.reply(1, &picked).unwrap().encode();
    let (length, rest) = message.split_at(4);
    let length = u32::from_be_bytes(length.try_into().unwrap()) as usize;
    let (json, bytes) = rest.split_at(length);
    let json: Json = serde_json::from_slice(json).unwrap();
    let read: Vec<(String, u64, &[u8])> = json["msg"]["ok"]["picked"]
        .as_array()
        .unwrap()
        .iter()
        .map(|it| {
            let at =
                |nth: usize| usize::try_from(it["bytes"]["$bytes"][nth].as_u64().unwrap()).unwrap();
            let name = it["name"].as_str().unwrap().to_owned();
            (
                name,
                it["size"].as_u64().unwrap(),
                &bytes[at(0)..at(0) + at(1)],
            )
        })
        .collect();
    let all: [(String, u64, &[u8]); 3] = [
        ("a".into(), 3, b"one"),
        ("b".into(), 0, b""),
        ("c".into(), 5, b"three"),
    ];
    assert_eq!(read, all);

    let asset = Asset {
        media: Media::Png,
        bytes: Arc::from(&b"png"[..]),
    };
    let payload = bridge.reply(2, &Reply::Asset(asset)).unwrap();
    assert_eq!(payload.bytes, b"png");
    let ok = json!({"media": "png", "size": 3, "bytes": {"$bytes": [0, 3]}});
    assert_eq!(json_of(&payload)["msg"]["ok"], ok);
}

#[test]
fn a_picked_file_has_the_type_that_a_browser_gives_it_by_its_ending() {
    for (name, media) in [
        ("cat.png", "image/png"),
        ("CAT.PNG", "image/png"),
        ("cat.jpg", "image/jpeg"),
        ("cat.jpeg", "image/jpeg"),
        ("cat.jpe", "image/jpeg"),
        ("cat.jfif", "image/jpeg"),
        ("cat.pjpeg", "image/jpeg"),
        ("cat.pjp", "image/jpeg"),
        ("cat.gif", "image/gif"),
        ("cat.webp", "image/webp"),
        ("notes.txt", "text/plain"),
        ("notes.md", "text/markdown"),
        ("a.b.pdf", "application/pdf"),
        ("site.tar.gz", "application/gzip"),
        (".png", "image/png"),
        // Of these a browser says nothing.
        ("png", ""),
        ("cat.png.", ""),
        ("cat.png ", ""),
        ("cat.heic", ""),
        ("notes", ""),
        ("", ""),
    ] {
        let mut bridge = bridge();
        said(&mut bridge, &host(1, "homes")).unwrap();
        // Whatever is in it: the type is what its name says.
        let file = Picked {
            name: name.to_owned(),
            bytes: b"any".to_vec(),
        };
        let payload = bridge.reply(1, &Reply::Picked(vec![file])).unwrap();
        let picked = &json_of(&payload)["msg"]["ok"]["picked"][0];
        assert_eq!(picked["media"], media, "{name:?}");
    }
    // Each ending is there once, in the letters it is looked for in.
    let endings: Vec<&str> = TYPES.iter().map(|(ending, _)| *ending).collect();
    assert!(endings.is_sorted_by(|one, next| one < next));
    assert!(endings.iter().all(|it| *it == it.to_ascii_lowercase()));
}

#[test]
fn a_pick_has_its_bounds() {
    assert!(is_within_a_pick(&[MAX_PICKED_BYTES; 3]));
    assert!(!is_within_a_pick(&[MAX_PICKED_BYTES + 1]));
    assert!(!is_within_a_pick(&[MAX_PICKED_BYTES; 4]));
    assert!(is_within_a_pick(&[1; MAX_PICKED]) && !is_within_a_pick(&[1; MAX_PICKED + 1]));
}

#[test]
fn what_is_open_has_its_bounds() {
    let limits = |vectors: &Json| (vectors["calls"].as_u64(), vectors["streams"].as_u64());
    let vectors = prima::testkit::own_vectors("sync_wire");
    let (calls, streams) = limits(vectors.section("limits"));
    assert!(MAX_OPEN_CALLS as u64 + crate::sync::MAX_CALLS as u64 <= calls.unwrap());
    assert!((MAX_OPEN_STREAMS as u64) < streams.unwrap());

    type Asks = fn(u64) -> Json;
    let kinds: [(Asks, usize); 3] = [
        (|id| op(id, "message.send"), MAX_OPEN_CALLS),
        (|id| sub(id, "thread.events"), MAX_OPEN_STREAMS),
        (asset, MAX_WAITING),
    ];
    let mut bridge = bridge();
    let mut id = 0;
    for (ask, most) in kinds {
        let first = id + 1;
        for _ in 0..most {
            id += 1;
            assert!(said(&mut bridge, &ask(id)).is_ok(), "{id}");
        }
        for _ in 0..3 {
            id += 1;
            assert_eq!(
                answered(said(&mut bridge, &ask(id))),
                (id.into(), "busy".to_owned())
            );
        }
        // One that is refused holds nothing, and one that is over makes room.
        let over = bridge.refuse(first, Fault::Uncertain).is_some();
        assert!(over);
        id += 1;
        assert!(said(&mut bridge, &ask(id)).is_ok());
    }
    // What they hold is bounded with them, however few they are.
    let mut bridge = self::bridge();
    let large = |id: u64| {
        let args = json!({"a": "a".repeat(MAX_ARGS_BYTES - 8)});
        json!({"t": "op", "id": id, "op": "message.send", "args": args, "idem": "k"})
    };
    let most = MAX_OPEN_BYTES / MAX_ARGS_BYTES;
    for id in 1..=most as u64 {
        assert!(said(&mut bridge, &large(id)).is_ok(), "{id}");
    }
    let id = most as u64 + 1;
    assert_eq!(answered(said(&mut bridge, &large(id))).1, "busy");
    assert_eq!(
        answered(said(&mut bridge, &op(id + 1, "message.send"))).1,
        "busy"
    );
    bridge.refuse(1, Fault::Uncertain).unwrap();
    assert!(said(&mut bridge, &large(id + 2)).is_ok());
}
