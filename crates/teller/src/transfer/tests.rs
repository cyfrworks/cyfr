// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::collections::BTreeSet;
use std::os::unix::fs::PermissionsExt as _;
use std::path::Path;

use prima::teller::{Binding, Sealed};
use prima::testkit::{integer, own_vectors, text};
use prima::{Mark, b64};
use serde_json::{Value, json};
use zeroize::Zeroizing;

use super::*;
use crate::folder::MAX_FILE_BYTES;
use crate::hybrid::tests::{Drawn, pair, suite};
use crate::hybrid::{self, Use};
use crate::keyring::Keyring;
use crate::testing::{Scratch, home, opening};
use crate::{intake, process};

const MOVE: &str = "move-1";

fn vectors() -> prima::testkit::Vectors {
    own_vectors("teller_transfer")
}

/// The name of what a move was refused for.
fn why<T>(done: Result<T, Stop>) -> String {
    match done {
        Err(Stop::Refused(Refused::Transfer(why))) => {
            let (name, words) = why.split_once(": ").expect("a name and words");
            assert!(!words.is_empty());
            name.to_owned()
        }
        Err(other) => panic!("{other}"),
        Ok(_) => "done".to_owned(),
    }
}

/// Every file of `dir`, with its mode.
fn all(dir: &Path) -> BTreeMap<String, (u32, String)> {
    let files = std::fs::read_dir(dir).unwrap().map(|entry| {
        let entry = entry.unwrap();
        let mode = entry.metadata().unwrap().permissions().mode() & 0o7777;
        let text = std::fs::read_to_string(entry.path()).unwrap_or_default();
        let name = entry.file_name().into_string().unwrap();
        (name, (mode, text))
    });
    files.collect()
}

/// A folder that waits with the vectors' key.
fn waiting() -> (Scratch, Folder) {
    let scratch = Scratch::new();
    let folder = scratch.folder();
    let file = text(&vectors().section("import_key")["file"]).as_bytes();
    folder.replace(PENDING, file, 0o400).unwrap();
    (scratch, folder)
}

fn holding(files: &Value) -> (Scratch, Folder) {
    let scratch = Scratch::new();
    let folder = scratch.folder();
    for (name, file) in files.as_object().unwrap() {
        folder.replace(name, text(file).as_bytes(), 0o600).unwrap();
    }
    (scratch, folder)
}

fn bytes(bundle: &Value) -> Vec<u8> {
    serde_json::to_vec(bundle).unwrap()
}

/// Its own files, as another implementation sealed them: they open to the
/// same texts, and are sealed to the same bytes here from the same draw.
#[test]
fn teller_transfer() {
    let vectors = vectors();
    let read = [
        "suite",
        "limits",
        "import_key",
        "cases",
        "refused",
        "crossed",
        "lines",
        "answers",
        "exits",
    ];
    vectors.assert_sections(&read, &[]);
    assert_eq!(*vectors.section("suite"), suite(Use::Transfer));
    let key = &vectors.section("import_key")["key"];
    let to: IntakeKey = serde_json::from_value(key.clone()).unwrap();
    for case in vectors.cases("cases") {
        let (files, bundle) = (&case["files"], &case["bundle"]);
        let (scratch, folder) = waiting();
        // Asked again, it says the key it made.
        assert_eq!(import_key(&folder, (home(), MOVE)).unwrap(), to);
        let generation = import(&folder, (home(), MOVE), &bytes(bundle)).unwrap();
        assert_eq!(generation, opening(41), "{}", case["why"]);
        let there = all(scratch.path());
        let names: BTreeSet<_> = there.keys().map(String::as_str).collect();
        let given = files.as_object().unwrap();
        assert_eq!(names, given.keys().map(String::as_str).collect());
        for (name, file) in given {
            let mode = if name == keyring::FILE { 0o400 } else { 0o600 };
            assert_eq!(there[name], (mode, text(file).to_owned()), "{name}");
        }

        let (_scratch, folder) = holding(files);
        let custody = Custody::read(&folder, home()).unwrap();
        assert_eq!(custody.revision(), case["revision"]);
        let ikm = b64::decode_url(text(&case["ephemeral"]["ikm"])).unwrap();
        let private = hpke::Serializable::to_bytes(&pair(&ikm).0);
        assert_eq!(b64::encode_url(&private), case["ephemeral"]["private_key"]);
        let point = b64::decode_url(&to.public_key).unwrap();
        let info = Use::Transfer.info(&to.kid);
        let (aad, plain) = (text(&case["aad"]), text(&case["plaintext"]));
        let sealed = hybrid::seal(
            &mut Drawn(ikm),
            &point,
            &info,
            aad.as_bytes(),
            plain.as_bytes(),
        );
        let (enc, ciphertext) = sealed.unwrap();
        assert_eq!(b64::encode_url(&enc), bundle["enc"]);
        assert_eq!(b64::encode_url(&ciphertext), bundle["ciphertext"]);
        let made = Bundle::seal(&custody, (home(), MOVE), &to).unwrap();
        assert_eq!(
            made.bound_and_sealed(&custody),
            (aad.to_owned(), plain.to_owned())
        );
        // What was sealed here opens as well as what they sealed.
        let (_scratch, folder) = waiting();
        let made = bytes(&json!(made));
        assert_eq!(import(&folder, (home(), MOVE), &made).unwrap(), opening(41));
    }
}

/// What is not opened changes nothing: the folder waits as it did.
#[test]
fn a_bundle_that_is_not_this_moves_is_refused_and_changes_nothing() {
    let vectors = vectors();
    let named: BTreeSet<_> = vectors.section("exits")["refused"]["names"]
        .as_array()
        .unwrap()
        .iter()
        .map(text)
        .collect();
    for case in vectors.cases("refused") {
        let (scratch, folder) = waiting();
        let before = all(scratch.path());
        let of = HomeId::parse(text(&case["home"])).unwrap();
        let done = import(
            &folder,
            (of, text(&case["transfer"])),
            &bytes(&case["bundle"]),
        );
        let refused = why(done);
        assert_eq!(refused, case["refused"], "{}", case["why"]);
        assert!(named.contains(refused.as_str()));
        assert_eq!(all(scratch.path()), before, "{}", case["why"]);
    }
    for none in [
        &b""[..],
        b"{}",
        b"[]",
        b"null",
        &[b' '; 1 + bundle::MAX_BYTES],
    ] {
        let (_scratch, folder) = waiting();
        assert_eq!(
            why(import(&folder, (home(), MOVE), none)),
            "bundle_unopened"
        );
    }
    // Each byte of what is sealed is held to.
    let good = &vectors.cases("cases")[1]["bundle"];
    let sealed = b64::decode_url(text(&good["ciphertext"])).unwrap();
    let (_scratch, folder) = waiting();
    for at in (0..sealed.len()).step_by(7) {
        let mut other = sealed.clone();
        other[at] ^= 1;
        let mut bundle = good.clone();
        bundle["ciphertext"] = json!(b64::encode_url(&other));
        let done = import(&folder, (home(), MOVE), &bytes(&bundle));
        assert_eq!(why(done), "bundle_unopened", "byte {at}");
    }
}

/// The names a program reads are those the vector lists, and no others.
#[test]
fn every_refusal_is_named_in_the_vector() {
    let vectors = vectors();
    let exits = vectors.section("exits");
    let source = include_str!("../transfer.rs");
    let consts = source.split("Self = Self(\"").skip(1);
    let made: Vec<_> = consts.map(|it| it.split(':').next().unwrap()).collect();
    let mut sorted = made.clone();
    sorted.sort_unstable();
    assert_eq!(json!(sorted), exits["refused"]["names"]);
}

/// One key pair is an intake key in one folder and an import key in another:
/// what is sealed for the one is nothing to the other.
#[test]
fn a_typed_secret_and_a_tellers_files_do_not_open_as_each_other() {
    let vectors = vectors();
    let crossed = vectors.section("crossed");
    let keyring = Keyring::read(text(&crossed["keyring"]).as_bytes()).unwrap();
    let binding: Binding = serde_json::from_value(crossed["intake_binding"].clone()).unwrap();
    let waits = &vectors.section("import_key")["key"];
    assert_eq!(json!(keyring.intake().public()), *waits);
    for case in crossed["messages"].as_array().unwrap() {
        let sealed: Sealed = serde_json::from_value(case["sealed"].clone()).unwrap();
        let opened = intake::open(&keyring, 0, &binding, &sealed);
        assert_eq!(opened.is_ok(), case["opens"], "{}", case["why"]);
        if let Ok(opened) = opened {
            assert_eq!(
                opened.expose_secret(),
                text(&crossed["document"]).as_bytes()
            );
        }
    }
}

#[test]
fn what_is_said_is_what_the_vector_has() {
    let vectors = vectors();
    let (case, lines) = (&vectors.cases("cases")[0], vectors.section("lines"));
    let (_scratch, folder) = holding(&case["files"]);
    let custody = Custody::read(&folder, home()).unwrap();
    let mut asked = Asked {
        home: home(),
        transfer: MOVE.to_owned(),
        to: None,
        follow: false,
    };
    assert_eq!(
        json!(said(&custody, &asked).unwrap()),
        json!([lines["custody"]])
    );
    let key = &vectors.section("import_key")["key"];
    asked.to = Some(serde_json::from_value(key.clone()).unwrap());
    let told = said(&custody, &asked).unwrap();
    assert_eq!((told.len(), json!(told[0])), (2, lines["custody"].clone()));
    // Each is sealed by a draw of its own, and has the vector's members.
    let members = |line: &str| {
        let bundle = line.strip_prefix("CYFR_BUNDLE=").unwrap();
        let mut bundle: Value = serde_json::from_str(bundle).unwrap();
        for drawn in ["enc", "ciphertext"] {
            bundle[drawn] = json!(text(&bundle[drawn]).len());
        }
        bundle
    };
    assert_eq!(members(&told[1]), members(text(&lines["bundle"])));
    assert_eq!(line("IMPORT_KEY", key), lines["import_key"]);
    let imported = line("IMPORTED", &json!({ "generation": 41 }));
    assert_eq!(imported, lines["imported"]);
}

/// Cut off after any of what it writes, an import is done again: by the same
/// bundle, or by a later one of the same move.
#[test]
fn an_import_that_was_cut_off_is_done_again_whole() {
    let vectors = vectors();
    let cases = vectors.cases("cases");
    let (with, without) = (&cases[0], &cases[1]);
    let order = [floor::FILE, policy::FILE, keyring::FILE];
    for written in 0..=order.len() {
        for (again, first) in [(with, with), (without, with), (with, without)] {
            let (scratch, folder) = waiting();
            let files = &first["files"];
            for name in &order[..written] {
                if let Some(file) = files.get(name) {
                    folder.replace(name, text(file).as_bytes(), 0o600).unwrap();
                }
            }
            // What the next write had begun.
            std::fs::write(scratch.path().join("keyring.json.new"), "half").unwrap();
            // Nobody serves from it, nothing is moved from it, and no other key is
            // made in it, whatever is there by then.
            assert_eq!(why(is_over(&folder)), "import_pending");
            let key = import_key(&folder, (home(), MOVE));
            let has = written == order.len();
            assert_eq!(why(key), if has { "keyring_exists" } else { "done" });

            let done = import(&folder, (home(), MOVE), &bytes(&again["bundle"]));
            assert_eq!(done.unwrap(), opening(41), "after {written}");
            is_over(&folder).unwrap();
            let there = all(scratch.path());
            let given = again["files"].as_object().unwrap();
            for name in order {
                let file = there.get(name).map(|(_, file)| file.as_str());
                assert_eq!(file, given.get(name).map(text), "{name} after {written}");
            }
            // Done, it is done once.
            let done = import(&folder, (home(), MOVE), &bytes(&again["bundle"]));
            assert_eq!(why(done), "keyring_exists");
        }
    }
}

/// A later bundle's floor is not lowered by an earlier one of the same move.
#[test]
fn a_floor_that_is_there_already_is_not_lowered() {
    let vectors = vectors();
    let bundle = bytes(&vectors.cases("cases")[0]["bundle"]);
    for (there, refused) in [(40, "done"), (41, "done"), (42, "bundle_older")] {
        let (scratch, folder) = waiting();
        let mut floor = Floor::load(&folder).unwrap();
        floor
            .raise(&folder, home(), Mark::of(opening(there)))
            .unwrap();
        let before = all(scratch.path());
        let done = import(&folder, (home(), MOVE), &bundle);
        assert_eq!(why(done), refused, "{there}");
        assert_eq!(all(scratch.path()) == before, refused != "done", "{there}");
    }
}

#[test]
fn an_import_key_is_made_in_an_empty_folder_and_once_for_each_move() {
    let scratch = Scratch::new();
    let folder = scratch.folder();
    // What was cut off is nobody's, and is in nobody's way.
    std::fs::write(scratch.path().join("import.json.new"), "half").unwrap();
    std::fs::write(scratch.path().join(control::SOCKET), "").unwrap();
    let key = import_key(&folder, (home(), MOVE)).unwrap();
    let made = all(scratch.path());
    assert_eq!(made[PENDING].0, 0o400);
    assert!(!made[PENDING].1.contains(&key.public_key));
    assert_eq!(import_key(&folder, (home(), MOVE)).unwrap(), key);
    let other = HomeId::parse("ponmlkjihgfedcba").unwrap();
    let refused = |of| why(import_key(&folder, of));
    assert_eq!(refused((home(), "move-2")), "other_transfer");
    assert_eq!(refused((other, MOVE)), "other_home");
    assert_eq!(all(scratch.path()), made);
    // The same key, in a file that is spelt with an escape.
    let escaped = made[PENDING].1.replacen("\"home\"", "\"\\u0068ome\"", 1);
    assert_ne!(escaped, made[PENDING].1);
    folder.replace(PENDING, escaped.as_bytes(), 0o400).unwrap();
    assert_eq!(refused((home(), MOVE)), "custody_unreadable");
    let another = import_key(&Scratch::new().folder(), (home(), MOVE)).unwrap();
    assert_ne!(another.kid, key.kid);

    for (name, refused) in [
        (keyring::FILE, "keyring_exists"),
        (floor::FILE, "folder_not_empty"),
        (policy::FILE, "folder_not_empty"),
        ("anything", "folder_not_empty"),
    ] {
        let scratch = Scratch::new();
        std::fs::write(scratch.path().join(name), "{}").unwrap();
        let folder = scratch.folder();
        assert_eq!(why(import_key(&folder, (home(), MOVE))), refused, "{name}");
        assert_eq!(all(scratch.path()).len(), 1, "{name}");
    }
}

#[test]
fn a_folder_that_waits_for_nothing_takes_nothing() {
    let vectors = vectors();
    let case = &vectors.cases("cases")[0];
    let bundle = bytes(&case["bundle"]);
    let takes = |folder: &Folder| why(import(folder, (home(), MOVE), &bundle));
    let scratch = Scratch::new();
    assert_eq!(takes(&scratch.folder()), "no_import_key");
    // Its keyring is lost, and is not brought back by a bundle.
    let floor = Scratch::new();
    std::fs::write(floor.path().join("floor"), text(&case["files"]["floor"])).unwrap();
    assert_eq!(takes(&floor.folder()), "no_import_key");
    let (_scratch, folder) = holding(&case["files"]);
    assert_eq!(takes(&folder), "keyring_exists");
}

/// What another machine's teller would not start on is not moved.
#[test]
fn only_what_a_teller_starts_on_is_exported() {
    let vectors = vectors();
    let files = &vectors.cases("cases")[0]["files"];
    let read = |change: &dyn Fn(&mut Value), of: HomeId| {
        let mut files = files.clone();
        change(&mut files);
        let (_scratch, folder) = holding(&files);
        let custody = Custody::read(&folder, of).map_err(Stop::from);
        why(custody)
    };
    let without = |name: &'static str| {
        move |files: &mut Value| {
            files.as_object_mut().unwrap().remove(name);
        }
    };
    let other = HomeId::parse("ponmlkjihgfedcba").unwrap();
    assert_eq!(read(&|_| {}, home()), "done");
    assert_eq!(read(&without("policy.json"), home()), "done");
    assert_eq!(read(&|_| {}, other), "other_home");
    assert_eq!(read(&without("floor"), home()), "never_served");
    assert_eq!(read(&without("keyring.json"), home()), "custody_unreadable");
    for name in ["floor", "keyring.json", "policy.json"] {
        let broken = |files: &mut Value| files[name] = json!("{\"x\":");
        assert_eq!(read(&broken, home()), "custody_unreadable", "{name}");
    }
}

/// `plain` as anybody seals it to the vectors' key for `MOVE`.
fn sealed_by_anybody(plain: &str) -> Vec<u8> {
    let vectors = vectors();
    let case = &vectors.cases("cases")[0];
    let to = &vectors.section("import_key")["key"];
    let point = b64::decode_url(text(&to["public_key"])).unwrap();
    let (info, aad) = (Use::Transfer.info(text(&to["kid"])), text(&case["aad"]));
    let mut draws = hybrid::draws();
    let made = hybrid::seal(&mut draws, &point, &info, aad.as_bytes(), plain.as_bytes());
    let (enc, ciphertext) = made.unwrap();
    let mut bundle = case["bundle"].clone();
    bundle["enc"] = json!(b64::encode_url(&enc));
    bundle["ciphertext"] = json!(b64::encode_url(&ciphertext));
    bytes(&bundle)
}

/// The files are cut off nowhere: what is over a limit, of one file or of all
/// of them, is refused on whichever side it is met. What is let in, a teller
/// starts on.
#[test]
fn no_more_is_sealed_or_opened_than_the_limit() {
    let vectors = vectors();
    let limits = vectors.section("limits");
    assert_eq!(integer(&limits["plaintext_bytes"]), 2 * 1024 * 1024);
    let carried = usize::try_from(integer(&limits["bundle_bytes"])).unwrap();
    assert_eq!(carried, bundle::MAX_BYTES);
    let limit = usize::try_from(integer(&limits["plaintext_bytes"])).unwrap();
    let one = usize::try_from(MAX_FILE_BYTES).unwrap();
    let to = vectors.section("import_key")["key"].clone();
    let to: IntakeKey = serde_json::from_value(to).unwrap();
    // White space is every file's too, and one byte of a text's.
    let mut given = vectors.cases("cases")[1]["files"].clone();
    given["policy.json"] = json!("{}");
    let of = |lengths: &[(&str, usize)]| {
        let mut files = given.clone();
        for (name, length) in lengths {
            let file = text(&files[name]);
            files[name] = json!(file.to_owned() + &" ".repeat(length - file.len()));
        }
        files
    };
    let plain = |files: &Value| prima::jcs::canonical(&prima::json::read(&bytes(files)).unwrap());
    let plain = |files: &Value| plain(files).unwrap();
    let custody = |files: &Value| {
        let kept = |name: &str| Some(Zeroizing::new(text(files.get(name)?).as_bytes().to_vec()));
        let [floor, keyring, policy] = crate::custody::NAMES.map(kept);
        Custody::of(home(), floor, keyring, policy)
    };
    let takes = |files: &Value| {
        let (_scratch, folder) = waiting();
        let done = why(import(
            &folder,
            (home(), MOVE),
            &sealed_by_anybody(&plain(files)),
        ));
        if done == "done" {
            is_over(&folder).unwrap();
            assert_eq!(
                Floor::load(&folder).unwrap().probe(home()),
                Ok(Some(Mark::of(opening(41))))
            );
            assert!(Keyring::load(&folder, false).is_ok());
            policy::Policy::load(&folder).unwrap();
        }
        done
    };

    // A policy as long as one is, and a keyring that fills the rest.
    let policy = ("policy.json", one);
    let rest = limit - plain(&of(&[policy])).len() + text(&given["keyring.json"]).len();
    assert!(rest < one);
    for (over, sealed, opened) in [
        (0, "done", "done"),
        (1, "custody_too_large", "bundle_unopened"),
    ] {
        let files = of(&[policy, ("keyring.json", rest + over)]);
        assert_eq!(plain(&files).len(), limit + over);
        let custody = custody(&files).ok().unwrap();
        let made = Bundle::seal(&custody, (home(), MOVE), &to);
        assert_eq!(why(made.map_err(Stop::from)), sealed);
        assert_eq!(takes(&files), opened, "{over} over");
    }
    // None is longer than a teller reads, though all of them would fit.
    for name in ["floor", "keyring.json", "policy.json"] {
        let (most, over) = (of(&[(name, one)]), of(&[(name, one + 1)]));
        assert_eq!(takes(&most), "done", "{name}");
        assert_eq!(takes(&over), "bundle_unopened", "{name}");
        assert_eq!(custody(&over).err(), Some(Why::UNREADABLE), "{name}");
    }

    // Nor is a bundle, with whatever is around it.
    let mut whole = sealed_by_anybody(&plain(&given));
    whole.resize(bundle::MAX_BYTES, b' ');
    let (_scratch, folder) = waiting();
    let longer = [&whole[..], b" "].concat();
    let done = import(&folder, (home(), MOVE), &longer);
    assert_eq!(why(done), "bundle_unopened");
    assert_eq!(why(import(&folder, (home(), MOVE), &whole)), "done");
}

/// The files are spelt in one way, as it is read without a copy of a key.
#[test]
fn files_that_are_spelt_another_way_are_not_opened() {
    let vectors = vectors();
    let good = text(&vectors.cases("cases")[1]["plaintext"]).to_owned();
    let rest = good.strip_prefix('{').unwrap();
    for (plain, done) in [
        (good.clone(), "done"),
        (format!("{{ {rest}"), "bundle_unopened"),
        (format!("{good} "), "bundle_unopened"),
        (good.replacen("floor", "f\\u006coor", 1), "bundle_unopened"),
        (
            good.replacen(rest, &format!("{rest}{rest}"), 1),
            "bundle_unopened",
        ),
        (good[..good.len() - 2].to_owned(), "bundle_unopened"),
        ("[]".to_owned(), "bundle_unopened"),
        ("{}".to_owned(), "bundle_unopened"),
    ] {
        let (_scratch, folder) = waiting();
        let came = import(&folder, (home(), MOVE), &sealed_by_anybody(&plain));
        assert_eq!(why(came), done, "{plain:.40}");
    }
}

/// One that is no teller's is refused by its name, and so are as many as a
/// bundle has room for, on either side of those that are.
#[test]
fn a_bundle_of_files_no_teller_has_is_not_opened() {
    let vectors = vectors();
    let files = vectors.cases("cases")[1]["files"].as_object().unwrap();
    assert_eq!(files.len(), 2, "one more is as many as there may be");
    let good = text(&vectors.cases("cases")[1]["plaintext"]);
    let inner = &good[1..good.len() - 1];
    let others = |first: char, count: usize| {
        let of = |at| format!(r#""{first}{at:06}":"""#);
        (0..count).map(of).collect::<Vec<_>>().join(",")
    };
    let limit = integer(&vectors.section("limits")["plaintext_bytes"]);
    for count in [1, 150_000] {
        for plain in [
            format!("{{{},{inner}}}", others('a', count)),
            format!("{{{inner},{}}}", others('z', count)),
        ] {
            assert!((plain.len() as u64) < limit);
            let (scratch, folder) = waiting();
            let before = all(scratch.path());
            let came = import(&folder, (home(), MOVE), &sealed_by_anybody(&plain));
            assert_eq!(why(came), "bundle_unopened", "{plain:.40}");
            assert_eq!(all(scratch.path()), before);
        }
    }
}

#[test]
fn a_revision_is_another_for_any_change_but_of_what_was_taken_away() {
    let vectors = vectors();
    let files = &vectors.cases("cases")[0]["files"];
    let of = |files: &Value| {
        let (_scratch, folder) = holding(files);
        Custody::read(&folder, home()).unwrap().revision()
    };
    let mut seen = BTreeSet::from([of(files)]);
    assert!(!seen.insert(of(files)), "the same files are another");
    let mut changed = |change: &dyn Fn(&mut Value)| {
        let mut files = files.clone();
        change(&mut files);
        assert!(seen.insert(of(&files)), "{files}");
    };
    changed(&|it| it["floor"] = json!(r#"{"home":"abcdefghijklmnop","generation":42}"#));
    changed(&|it| it["floor"] = json!(text(&it["floor"]).to_owned() + " "));
    changed(&|it| {
        it["keyring.json"] = json!(text(&it["keyring.json"]).replace("\"k2\",", "\"k1\","))
    });
    changed(&|it| it["policy.json"] = json!("{}"));
    changed(&|it| {
        it.as_object_mut().unwrap().remove("policy.json");
    });
    // The key the home is known by for life, as it is made.
    changed(&|it| {
        let keys = text(&it["keyring.json"]).replacen('{', r#"{"home_key":"BwcH","#, 1);
        it["keyring.json"] = json!(keys.replace("BwcH", &b64::encode_url(&[7; 32])));
    });
    // How often authority was taken away and which key answers in an opening is
    // none of what they are to be copied for, and the opening itself is.
    let served = |generation: u64, more: &str| {
        let mut files = files.clone();
        let floor = format!(r#"{{"home":"abcdefghijklmnop","generation":{generation}{more}}}"#);
        files["floor"] = json!(floor);
        of(&files)
    };
    let more = [
        r#","authority_rev":1"#,
        r#","authority_rev":7"#,
        r#","vouched":"a""#,
        r#","authority_rev":7,"vouched":"b""#,
    ];
    for more in more {
        assert_eq!(served(43, more), served(43, ""), "{more}");
        assert_ne!(served(44, more), served(43, more), "{more}");
    }
}

/// Only a key's own name is one to seal to, and only a point of the curve.
#[test]
fn what_is_no_import_key_is_sealed_nothing() {
    let vectors = vectors();
    let (_scratch, folder) = holding(&vectors.cases("cases")[0]["files"]);
    let custody = Custody::read(&folder, home()).unwrap();
    let key: IntakeKey =
        serde_json::from_value(vectors.section("import_key")["key"].clone()).unwrap();
    let seals =
        |to: &IntakeKey| why(Bundle::seal(&custody, (home(), MOVE), to).map_err(Stop::from));
    assert_eq!(seals(&key), "done");
    let point = b64::encode_url(&[4; 65]);
    for (kid, public_key) in [
        ("k1", key.public_key.as_str()),
        (&key.kid, ""),
        (&key.kid, "="),
        (&key.kid, &point),
        (&Intake::name(&[4; 65]), &point),
    ] {
        let to = IntakeKey {
            kid: kid.to_owned(),
            public_key: public_key.to_owned(),
        };
        assert_eq!(seals(&to), "recipient_refused", "{kid}");
    }
}

#[test]
fn it_is_asked_for_a_move_whole_or_not_at_all() {
    let scratch = Scratch::new();
    let dir = scratch.path().to_str().unwrap().to_owned();
    let uid = (crate::testing::own_user() + 1).to_string();
    let run = |name: &str, args: &str| {
        let args = args.replace("DIR", &dir).replace("UID", &uid);
        match super::run(name, args.split_whitespace().map(str::to_owned).collect()) {
            Err(Stop::Refused(Refused::Argument(name))) => name,
            other => panic!("{other:?}"),
        }
    };
    let whole = "--dir DIR --home-uid UID --home abcdefghijklmnop --transfer move-1";
    for (name, args, wrong) in [
        ("export", "", "--home-uid"),
        ("export", "--home-uid UID", "--dir"),
        ("export", "--home-uid UID --dir DIR", "--home"),
        ("export", "--home-uid UID --dir DIR --home Home", "--home"),
        (
            "import",
            "--home-uid UID --dir DIR --home abcdefghijklmnop",
            "--transfer",
        ),
        ("custody", whole, "--transfer"),
        ("follow", whole, "--transfer"),
        ("import-key", &format!("{whole} --dir DIR"), "--dir"),
        ("import-key", &format!("{whole} --socket DIR"), "--socket"),
        (
            "import-key",
            &whole.replace("move-1", "move/1"),
            "--transfer",
        ),
        (
            "import-key",
            &whole.replace("move-1", &"m".repeat(65)),
            "--transfer",
        ),
        ("imports", whole, "imports"),
        // What it is asked is looked at before what it is told.
        ("imports", "", "imports"),
        (
            "imports",
            "--home-uid UID --dir DIR --home abcdefghijklmnop",
            "imports",
        ),
    ] {
        assert_eq!(run(name, args), wrong, "{name} {args}");
    }
    assert!(all(scratch.path()).is_empty());
    assert!(process::own_user(crate::testing::own_user()).is_err());
}

/// Whoever hears `keyring_exists` takes the import for over. So it is said once
/// `import.json` stays away for good, and never where that is not known.
#[test]
fn an_import_is_over_once_the_folder_is_synced() {
    let (scratch, folder) = holding(&json!({"keyring.json": "{}"}));
    let again = |folder: &Folder| import(folder, (home(), MOVE), b"");
    assert_eq!(why(again(&folder)), "keyring_exists");
    let unsynced = again(&Folder::unsynced(scratch.path()));
    assert!(matches!(unsynced, Err(Stop::Failed(_))));
}
