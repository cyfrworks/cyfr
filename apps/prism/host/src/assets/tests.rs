// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use prima::{SharedThreadId, ThreadId};
use serde_json::{Value as Json, json};

use super::*;
use crate::refusals::refused;

fn thread(nth: u8) -> ThreadRef {
    ThreadRef::Own(ThreadId::mint(1, [nth; 10]))
}

fn png(length: usize) -> Vec<u8> {
    let mut bytes = b"\x89PNG\r\n\x1a\n".to_vec();
    bytes.extend((bytes.len()..length).map(|at| (at % 251) as u8));
    bytes
}

/// A home that holds some pictures, and a broker that reads them.
struct Desk {
    broker: Broker,
    held: HashMap<Digest, Vec<u8>>,
    /// What was asked and is not answered yet, in order.
    asked: VecDeque<(u64, Json)>,
    now: Millis,
}

impl Desk {
    fn new() -> Self {
        let mut broker = Broker::new(DESK_CACHE_BYTES, 0);
        broker.connected(0);
        Self {
            broker,
            held: HashMap::new(),
            asked: VecDeque::new(),
            now: 0,
        }
    }

    fn holds(&mut self, bytes: Vec<u8>) -> Digest {
        let blob = Digest::of(&bytes);
        self.held.insert(blob, bytes);
        blob
    }

    /// What `acts` came to, each in a word: what is asked is kept.
    fn heard(&mut self, acts: Vec<Act>) -> Vec<String> {
        let mut heard = Vec::new();
        for act in acts {
            heard.push(match act {
                Act::Ask { piece, args } => {
                    let args = serde_json::from_str(args.as_str()).unwrap();
                    self.asked.push_back((piece, args));
                    continue;
                }
                Act::Abort { piece } => {
                    self.asked.retain(|(it, _)| *it != piece);
                    "abort".to_owned()
                }
                Act::Give { to, asset } => format!("give {to}: {}", asset.bytes.len()),
                Act::Refuse { to, fault } => format!("refuse {to}: {}", fault.reason()),
            });
        }
        heard
    }

    fn ask(&mut self, asker: u64, thread: ThreadRef, blob: Digest) -> Vec<String> {
        let acts = self.broker.ask(asker, thread, blob, self.now);
        self.heard(acts)
    }

    /// The piece the home answers `args` with.
    fn answer(&self, args: &Json) -> Json {
        let bytes = &self.held[&Digest::parse(args["blob"].as_str().unwrap()).unwrap()];
        let from = usize::try_from(args["from"].as_u64().unwrap_or(0)).unwrap();
        let until = bytes.len().min(from + PIECE_BYTES as usize);
        let mut piece = json!({"media": "png", "size": bytes.len(),
            "base64": b64::encode(&bytes[from..until])});
        if until < bytes.len() {
            piece["next"] = until.into();
        }
        json!({"piece": piece})
    }

    fn tells(&mut self, piece: u64, came: Option<Answer>) -> Vec<String> {
        let acts = self.broker.piece(piece, came, self.now);
        self.heard(acts)
    }

    /// The home answers the piece that was asked for first.
    fn next(&mut self) -> Vec<String> {
        let (piece, args) = self.asked.pop_front().expect("a piece was asked for");
        let answer = Raw::parse(&self.answer(&args).to_string()).unwrap();
        self.tells(piece, Some(Ok(answer)))
    }

    fn refuses(&mut self, class: Class) -> Vec<String> {
        let (piece, _) = self.asked.pop_front().expect("a piece was asked for");
        self.tells(piece, Some(Err(refused(class, "no", "No."))))
    }

    /// The home answers everything it is asked.
    fn all(&mut self) -> Vec<String> {
        let mut heard = Vec::new();
        while !self.asked.is_empty() {
            heard.extend(self.next());
        }
        heard
    }

    fn cover(&mut self, reader: u64, thread: ThreadRef) {
        self.broker.covered(reader, thread);
    }

    fn uncover(&mut self, reader: u64) -> Vec<String> {
        let acts = self.broker.uncovered(reader);
        self.heard(acts)
    }
}

const PIECE: usize = PIECE_BYTES as usize;

#[test]
fn an_asset_is_read_in_pieces_and_given_whole() {
    for (length, pieces) in [
        (9, 1),
        (PIECE, 1),
        (PIECE + 1, 2),
        (6 * PIECE, 6),
        (6 * PIECE + 5, 7),
    ] {
        let mut desk = Desk::new();
        let blob = desk.holds(png(length));
        assert!(desk.ask(1, thread(1), blob).is_empty());
        // The first says how long it is: nothing else is asked before.
        assert_eq!(desk.asked.len(), 1);
        let first = json!({"thread": thread(1).to_string(), "blob": blob.to_string()});
        assert_eq!(desk.asked[0].1, first);
        let mut answered = 0;
        while !desk.asked.is_empty() {
            assert!(desk.asked.len() <= MAX_OUTSTANDING);
            answered += 1;
            let heard = desk.next();
            let done = answered == pieces;
            assert_eq!(
                heard,
                if done {
                    vec![format!("give 1: {length}")]
                } else {
                    vec![]
                }
            );
        }
        assert_eq!(answered, pieces, "{length}");
    }
}

#[test]
fn four_pieces_are_out_over_all_threads_the_oldest_assets_first() {
    let mut desk = Desk::new();
    let (one, two) = (desk.holds(png(6 * PIECE)), desk.holds(png(3 * PIECE)));
    let shared = ThreadRef::Shared(SharedThreadId::mint(1, [9; 10]));
    desk.ask(1, thread(1), one);
    desk.ask(2, shared, two);
    assert_eq!(desk.asked.len(), 2);
    desk.next();
    // Three more of the first, beside the first of the second.
    let blobs = |desk: &Desk| -> Vec<bool> {
        let is_one = |(_, args): &(u64, Json)| args["blob"] == one.to_string();
        desk.asked.iter().map(is_one).collect()
    };
    assert_eq!(blobs(&desk), [false, true, true, true]);
    desk.next();
    assert_eq!(
        blobs(&desk),
        [true, true, true, true],
        "the oldest has what there is"
    );
    desk.next();
    assert_eq!(blobs(&desk), [true, true, true, true]);
    desk.next();
    assert_eq!(blobs(&desk), [true, true, true, false]);
    assert_eq!(desk.all().len(), 2);
}

#[test]
fn a_piece_that_is_not_what_its_place_has_fails_the_read() {
    let length = PIECE + 100;
    let spoil = |nth: usize, change: &dyn Fn(&mut Json)| {
        let mut desk = Desk::new();
        let blob = desk.holds(png(length));
        desk.ask(1, thread(1), blob);
        if nth == 1 {
            desk.next();
        }
        let (piece, args) = desk.asked.pop_front().unwrap();
        let mut answer = desk.answer(&args);
        change(&mut answer["piece"]);
        let heard = desk.tells(piece, Some(Ok(Raw::parse(&answer.to_string()).unwrap())));
        assert!(desk.asked.is_empty());
        heard
    };
    assert_eq!(spoil(1, &|_| ()), [format!("give 1: {length}")]);
    let short = b64::encode(&png(PIECE - 1));
    let other = b64::encode(&[7; 100]);
    type Change<'a> = &'a dyn Fn(&mut Json);
    let cases: [(&str, usize, Change<'_>); 13] = [
        ("another media", 1, &|it| it["media"] = "jpeg".into()),
        ("a media there is none of", 0, &|it| {
            it["media"] = "gif".into()
        }),
        ("another size", 1, &|it| it["size"] = (length + 1).into()),
        ("no size", 0, &|it| it["size"] = 0.into()),
        ("too large", 0, &|it| {
            it["size"] = (MAX_ASSET_BYTES + 1).into()
        }),
        ("too short", 0, &|it| it["base64"] = short.clone().into()),
        ("no base64", 0, &|it| it["base64"] = "%".into()),
        ("unpadded", 1, &|it| {
            it["base64"] = it["base64"].as_str().unwrap().trim_end_matches('=').into();
        }),
        ("another next", 0, &|it| it["next"] = (PIECE + 1).into()),
        ("no next", 0, &|it| {
            drop(it.as_object_mut().unwrap().remove("next"))
        }),
        ("a next after the last", 1, &|it| {
            it["next"] = (2 * PIECE).into()
        }),
        ("other bytes", 1, &|it| it["base64"] = other.clone().into()),
        ("more than a piece says", 0, &|it| it["more"] = 1.into()),
    ];
    for (why, nth, change) in cases {
        assert_eq!(spoil(nth, change), ["refuse 1: asset_corrupt"], "{why}");
    }
}

#[test]
fn a_container_is_what_its_media_says() {
    let gltf = |version: u32, length: u32| {
        let mut bytes = b"glTF".to_vec();
        bytes.extend(version.to_le_bytes());
        bytes.extend(length.to_le_bytes());
        bytes.extend([0; 8]);
        bytes
    };
    for (media, bytes, signs) in [
        (Media::Glb, gltf(2, 20), true),
        (Media::Vrm, gltf(2, 20), true),
        (Media::Glb, gltf(1, 20), false),
        (Media::Glb, gltf(2, 21), false),
        (Media::Glb, b"glTF".to_vec(), false),
        (Media::Png, png(20), true),
        (Media::Png, gltf(2, 20), false),
        (Media::Jpeg, b"\xff\xd8\xff\xe0".to_vec(), true),
        (Media::Jpeg, b"\xff\xd8".to_vec(), false),
        (Media::Webp, b"RIFF\x04\0\0\0WEBPVP8 ".to_vec(), true),
        (Media::Webp, b"RIFF\x04\0\0\0WAVE".to_vec(), false),
        (Media::Ktx2, b"\xabKTX 20\xbb\r\n\x1a\n".to_vec(), true),
        (Media::Ktx2, b"\xabKTX 11\xbb\r\n\x1a\n".to_vec(), false),
        (Media::Ktx2, Vec::new(), false),
    ] {
        assert_eq!(media.signs(&bytes), signs, "{media:?} {bytes:?}");
        assert_eq!(Media::parse(media.name()), Some(media));
    }
    // The hash is right, and the media the home says is not.
    let mut desk = Desk::new();
    let blob = desk.holds(b"<html>".to_vec());
    desk.ask(1, thread(1), blob);
    assert_eq!(desk.next(), ["refuse 1: asset_corrupt"]);
}

#[test]
fn a_grant_lives_under_a_stream_and_ends_with_the_last() {
    let mut desk = Desk::new();
    let blob = desk.holds(png(50));
    desk.cover(1, thread(1));
    desk.cover(2, thread(1));
    desk.ask(1, thread(1), blob);
    assert_eq!(desk.next(), ["give 1: 50"]);
    // One admitted piece stands for the rest of the stream.
    assert_eq!(desk.ask(2, thread(1), blob), ["give 2: 50"]);
    assert!(desk.uncover(1).is_empty());
    assert_eq!(desk.ask(3, thread(1), blob), ["give 3: 50"]);
    desk.uncover(2);
    // Its bytes are here still, and are a right to nobody.
    assert!(desk.ask(4, thread(1), blob).is_empty());
    assert_eq!(desk.next(), ["give 4: 50"]);
    assert!(
        desk.ask(5, thread(1), blob).is_empty(),
        "asked again for each"
    );
    assert_eq!(desk.refuses(Class::NotFound), ["refuse 5: not_granted"]);
    // Another stream is another right, and is admitted for itself.
    desk.cover(3, thread(1));
    assert!(desk.ask(6, thread(1), blob).is_empty());
    assert_eq!(desk.next(), ["give 6: 50"]);
    assert_eq!(desk.ask(7, thread(1), blob), ["give 7: 50"]);
}

#[test]
fn bytes_read_for_one_thread_are_no_right_in_another() {
    let mut desk = Desk::new();
    let blob = desk.holds(png(3 * PIECE));
    desk.cover(1, thread(1));
    desk.cover(2, thread(2));
    desk.ask(1, thread(1), blob);
    assert_eq!(desk.all(), [format!("give 1: {}", 3 * PIECE)]);
    assert!(desk.ask(2, thread(2), blob).is_empty());
    // One piece of the other thread's own, and no more.
    assert_eq!(desk.asked.len(), 1);
    assert_eq!(desk.asked[0].1["thread"], thread(2).to_string());
    assert_eq!(desk.next(), [format!("give 2: {}", 3 * PIECE)]);
    assert!(desk.asked.is_empty());
    // Refused there, it is refused, and the first thread keeps its own.
    assert!(desk.ask(3, thread(3), blob).is_empty());
    assert_eq!(desk.refuses(Class::Forbidden), ["refuse 3: not_granted"]);
    assert_eq!(desk.ask(4, thread(1), blob).len(), 1);
}

#[test]
fn a_piece_that_admits_must_be_of_the_same_file() {
    for change in [
        json!({"media": "webp"}),
        json!({"size": 51}),
        json!({"base64": "AAAA"}),
    ] {
        let mut desk = Desk::new();
        let blob = desk.holds(png(50));
        desk.ask(1, thread(1), blob);
        desk.next();
        desk.ask(2, thread(1), blob);
        let (piece, args) = desk.asked.pop_front().unwrap();
        let mut answer = desk.answer(&args);
        for (name, value) in change.as_object().unwrap() {
            answer["piece"][name] = value.clone();
        }
        let answer = Raw::parse(&answer.to_string()).unwrap();
        assert_eq!(
            desk.tells(piece, Some(Ok(answer))),
            ["refuse 2: asset_corrupt"],
            "{change}"
        );
    }
}

#[test]
fn those_who_ask_together_share_a_read_and_not_an_admission() {
    // Under a stream one read is for them all.
    let mut desk = Desk::new();
    let blob = desk.holds(png(2 * PIECE));
    desk.cover(1, thread(1));
    for asker in 1..=3 {
        desk.ask(asker, thread(1), blob);
    }
    assert_eq!(desk.asked.len(), 1);
    assert_eq!(desk.all().len(), 3);
    // Without one, the bytes are read once and each is admitted for itself.
    let mut desk = Desk::new();
    let blob = desk.holds(png(2 * PIECE));
    for asker in 1..=3 {
        desk.ask(asker, thread(1), blob);
    }
    desk.next();
    assert_eq!(desk.next(), [format!("give 1: {}", 2 * PIECE)]);
    assert_eq!(desk.asked.len(), 2);
    assert_eq!(desk.next(), [format!("give 2: {}", 2 * PIECE)]);
    assert_eq!(desk.refuses(Class::Forbidden), ["refuse 3: not_granted"]);
}

#[test]
fn a_right_that_ends_stops_what_is_in_flight() {
    type Ends = fn(&mut Desk) -> Vec<String>;
    let ends: [(&str, Ends); 4] = [
        ("its stream", |desk| desk.uncover(1)),
        ("a refused piece", |desk| desk.refuses(Class::NotFound)),
        ("a refused call, or a thread that left", |desk| {
            let acts = desk.broker.ended(thread(1));
            desk.heard(acts)
        }),
        ("the connection", |desk| {
            let acts = desk.broker.disconnected();
            desk.heard(acts)
        }),
    ];
    for (why, end) in ends {
        let mut desk = Desk::new();
        let blob = desk.holds(png(5 * PIECE));
        desk.cover(1, thread(1));
        desk.ask(1, thread(1), blob);
        desk.next();
        let (late, _) = desk.asked[3].clone();
        let heard = end(&mut desk);
        assert_eq!(heard.last().unwrap(), "refuse 1: not_granted", "{why}");
        assert!(
            heard[..heard.len() - 1].iter().all(|it| it == "abort"),
            "{why}"
        );
        assert!(desk.asked.is_empty(), "{why}");
        // What comes of a piece that was given up is nobody's.
        assert!(desk.tells(late, None).is_empty());
        assert!(
            desk.broker.kept.is_empty(),
            "{why}: nothing partial is kept"
        );
    }
}

#[test]
fn nothing_is_asked_of_a_home_that_has_not_agreed() {
    let mut desk = Desk::new();
    let blob = desk.holds(png(50));
    desk.broker.disconnected();
    desk.cover(1, thread(1));
    assert!(desk.ask(1, thread(1), blob).is_empty());
    assert!(desk.asked.is_empty());
    let acts = desk.broker.connected(5);
    desk.heard(acts);
    assert_eq!(desk.next(), ["give 1: 50"]);
    // Neither a stream nor a grant of the connection before is of this one,
    // whatever is read again in it.
    desk.cover(2, thread(1));
    desk.ask(9, thread(1), blob);
    assert_eq!(desk.next(), ["give 9: 50"]);
    let acts = desk.broker.disconnected();
    assert!(desk.heard(acts).is_empty());
    desk.broker.connected(6);
    desk.cover(3, thread(1));
    desk.ask(2, thread(1), blob);
    assert_eq!(desk.asked.len(), 1);
}

#[test]
fn a_piece_there_is_no_room_for_is_asked_again_later() {
    let mut desk = Desk::new();
    let blob = desk.holds(png(50));
    desk.ask(1, thread(1), blob);
    for (class, wait) in [
        (Class::RateLimited, 250),
        (Class::Unavailable, 500),
        (Class::Timeout, 1_000),
    ] {
        assert!(desk.refuses(class).is_empty());
        assert!(desk.asked.is_empty());
        assert_eq!(desk.broker.due(desk.now), Some(desk.now + wait));
        desk.now += wait - 1;
        assert!(desk.broker.tick(desk.now).is_empty());
        desk.now += 1;
        let acts = desk.broker.tick(desk.now);
        desk.heard(acts);
        assert_eq!(desk.asked.len(), 1);
        assert_eq!(desk.broker.due(desk.now), None);
    }
    // An answer that did not come is waited out too.
    let (piece, _) = desk.asked.pop_front().unwrap();
    assert!(desk.tells(piece, None).is_empty());
    desk.now += 2_000;
    let acts = desk.broker.tick(desk.now);
    desk.heard(acts);
    assert_eq!(desk.next(), ["give 1: 50"]);
}

#[test]
fn a_cancelled_request_leaves_at_once() {
    let mut desk = Desk::new();
    let (one, two) = (desk.holds(png(6 * PIECE)), desk.holds(png(50)));
    desk.ask(1, thread(1), one);
    desk.ask(2, thread(1), one);
    desk.next();
    desk.ask(3, thread(1), two);
    assert_eq!(desk.asked.len(), MAX_OUTSTANDING);
    // Another waits for the same read.
    assert!(desk.broker.cancel(1, 0).is_empty());
    let acts = desk.broker.cancel(2, 0);
    assert_eq!(desk.heard(acts), ["abort"; 4]);
    assert_eq!(desk.next(), ["give 3: 50"]);
    assert!(desk.broker.cancel(3, 0).is_empty());
}

#[test]
fn bytes_no_grant_names_go_first() {
    let mut desk = Desk::new();
    desk.broker.room = 250;
    let blobs: Vec<Digest> = (0..4).map(|nth| desk.holds(png(100 + nth))).collect();
    desk.cover(1, thread(1));
    // The first is granted, the second is of a thread nothing covers.
    desk.ask(1, thread(1), blobs[0]);
    desk.ask(2, thread(2), blobs[1]);
    desk.all();
    desk.ask(3, thread(1), blobs[2]);
    desk.all();
    let kept = |desk: &Desk, nth: usize| desk.broker.kept.contains_key(&blobs[nth]);
    assert!(kept(&desk, 0) && !kept(&desk, 1) && kept(&desk, 2));
    // Of two that are granted, the one used longest ago.
    desk.ask(4, thread(1), blobs[0]);
    desk.ask(5, thread(1), blobs[3]);
    desk.all();
    assert!(kept(&desk, 0) && !kept(&desk, 2) && kept(&desk, 3));
    // It is read again when it is asked for, grant or none.
    assert!(desk.ask(6, thread(1), blobs[2]).is_empty());
    assert_eq!(desk.all(), ["give 6: 102"]);
    // One that is more than all there is room for is given out all the same.
    desk.broker.room = 10;
    let large = desk.holds(png(500));
    desk.ask(7, thread(1), large);
    assert_eq!(desk.all(), ["give 7: 500"]);
}

#[test]
fn a_realm_that_ends_gives_its_pieces_up() {
    let mut desk = Desk::new();
    let blob = desk.holds(png(5 * PIECE));
    desk.ask(1, thread(1), blob);
    desk.next();
    let acts = std::mem::replace(&mut desk.broker, Broker::new(0, 0)).close();
    assert_eq!(desk.heard(acts), ["abort"; 4]);
}
