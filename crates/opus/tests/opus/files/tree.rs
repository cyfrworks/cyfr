// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A person's own files.

use super::*;

/// What a write is answered where it wrote, and where the file had that
/// already.
fn wrote(revision: u64, size: u64) -> Value {
    json!({ "written": { "revision": revision, "size": size } })
}

fn had(revision: u64, size: u64) -> Value {
    json!({ "written": { "revision": revision, "size": size, "already": true } })
}

fn put(path: &str, text: &str) -> Value {
    json!({ "path": path, "content": { "text": text } })
}

/// `args` with one more member.
fn with(mut args: Value, name: &str, value: impl Into<Value>) -> Value {
    args[name] = value.into();
    args
}

#[tokio::test]
async fn a_file_is_written_read_moved_and_deleted_by_its_own_person_alone() {
    let home = Home::new().await;
    let me = home.sender;
    let wrote = home.ask(me, "write", put("data/notes/a.md", "one")).await;
    assert_eq!(wrote, json!({ "written": { "revision": 1, "size": 3 } }));
    let wrote = home.ask(me, "write", put("data/b.txt", "")).await;
    assert_eq!(wrote, json!({ "written": { "revision": 2, "size": 0 } }));

    let read = home
        .ask(me, "read", json!({ "path": "data/notes/a.md" }))
        .await;
    let piece = json!({ "revision": 1, "size": 3, "content": { "text": "one" } });
    assert_eq!(read, json!({ "piece": piece }));
    let listed = home.ask(me, "list", json!({ "folder": "data/" })).await;
    let now = home.clock.now().0;
    let file = json!({ "name": "b.txt", "size": 0, "revision": 2, "written_at": now });
    let files = json!([{ "file": file }, { "folder": "notes" }]);
    assert_eq!(listed, json!({ "files": { "files": files } }));

    // Nobody else has it, whatever they call it.
    for who in [home.recipient, home.outsider] {
        let read = json!({ "path": "data/notes/a.md" });
        assert_eq!(home.refused(who, "read", read).await, "file_not_found");
        assert!(home.everything(who).await.is_empty());
        let gone = home.ask(who, "delete", json!({ "path": "data/notes/a.md" }));
        assert_eq!(gone.await, json!({ "deleted": { "files": 0 } }));
    }

    let moved = json!({ "path": "data/notes/a.md", "to": "data/kept/b/a.md" });
    let answered = json!({ "moved": { "to": "data/kept/b/a.md", "files": 1 } });
    assert_eq!(home.ask(me, "move", moved.clone()).await, answered);
    assert_eq!(home.refused(me, "move", moved).await, "file_not_found");
    // It is the same file, at the revision it was seen at.
    let read = home
        .ask(me, "read", json!({ "path": "data/kept/b/a.md" }))
        .await;
    assert_eq!(read, json!({ "piece": piece }));

    let delete = json!({ "path": "data/kept/b/a.md" });
    let stale = home.refused(me, "delete", with(delete.clone(), "seen", 9));
    assert_eq!(stale.await, "file_changed");
    let deleted = |files: u64| json!({ "deleted": { "files": files } });
    let seen = with(delete.clone(), "seen", 1);
    assert_eq!(home.ask(me, "delete", seen.clone()).await, deleted(1));
    // Asked again it is as gone as it was, and no folder is left of it.
    assert_eq!(home.ask(me, "delete", seen).await, deleted(0));
    let left: Vec<_> = home.everything(me).await.into_keys().collect();
    assert_eq!(left, ["data/b.txt"]);
    // A new file there is another, whoever saw the last one. The move took a
    // revision as well, and is no file's.
    let wrote = home.ask(me, "write", put("data/kept/b/a.md", "two")).await;
    assert_eq!(wrote, json!({ "written": { "revision": 4, "size": 3 } }));
}

#[tokio::test]
async fn a_write_is_made_from_what_was_seen_and_is_the_same_asked_twice() {
    let home = Home::new().await;
    let me = home.sender;
    let args = |text, seen: u64| with(put("data/a", text), "seen", seen);
    let changed =
        |revision: u64, size: u64| json!({ "changed": { "revision": revision, "size": size } });
    // A new one is new once, and a write that is asked again was made.
    for came in [wrote, had] {
        assert_eq!(home.ask(me, "write", args("one", 0)).await, came(1, 3));
    }
    assert_eq!(home.ask(me, "write", args("other", 0)).await, changed(1, 3));
    for came in [wrote, had] {
        assert_eq!(home.ask(me, "write", args("three", 1)).await, came(2, 5));
    }
    assert_eq!(home.ask(me, "write", args("four", 1)).await, changed(2, 5));
    assert_eq!(home.text(me, "data/a").await.as_deref(), Some("three"));
    // One that says nothing of what it saw writes over whatever is there.
    assert_eq!(home.ask(me, "write", put("data/a", "x")).await, wrote(3, 1));
    // One that is not there was not seen.
    let gone = with(put("data/gone", "x"), "seen", 3);
    assert_eq!(home.ask(me, "write", gone).await, changed(0, 0));

    // Asked again with no room left, a write that was made is still one.
    home.rooms.at(me, 1);
    assert_eq!(home.ask(me, "write", put("data/a", "x")).await, had(3, 1));
    let refused = home.refused(me, "write", put("data/a", "y")).await;
    assert_eq!(refused, "storage_quota_reached");
    assert_eq!(home.used(me).await, 1);
}

#[tokio::test]
async fn what_goes_behind_a_file_goes_there_once() {
    let home = Home::new().await;
    let me = home.sender;
    let args = |text, behind: u64| with(put("data/log", text), "behind", behind);
    let changed =
        |revision: u64, size: u64| json!({ "changed": { "revision": revision, "size": size } });
    // Each piece of an upload, with its answer lost and asked again.
    for (at, (piece, behind)) in (1..).zip([("one,", 0), ("two,", 4), ("three", 8)]) {
        let size = behind + piece.len() as u64;
        for came in [wrote, had] {
            assert_eq!(
                home.ask(me, "write", args(piece, behind)).await,
                came(at, size)
            );
        }
    }
    assert_eq!(home.text(me, "data/log").await.unwrap(), "one,two,three");
    // Something else is there, and what came before is not its end.
    for (piece, behind) in [("four!", 8), ("two,", 4), ("x", 14), ("x", 0), ("x", 12)] {
        let came = home.ask(me, "write", args(piece, behind)).await;
        assert_eq!(came, changed(3, 13), "{piece} behind {behind}");
    }
    let of = |seen: u64| with(args("!", 13), "seen", seen);
    assert_eq!(home.ask(me, "write", of(2)).await, changed(3, 13));
    assert_eq!(home.ask(me, "write", of(3)).await, wrote(4, 14));
    assert_eq!(home.ask(me, "write", of(3)).await, had(4, 14));
    // Behind no file is where one begins.
    let nothing = with(put("data/none", "x"), "behind", 1);
    assert_eq!(home.ask(me, "write", nothing).await, changed(0, 0));
    let empty = with(put("data/empty", ""), "behind", 0);
    for came in [wrote, had] {
        assert_eq!(home.ask(me, "write", empty.clone()).await, came(5, 0));
    }
}

/// Who brings a file a piece at a time goes on from what it wrote itself. A
/// file of somebody else's that is alike as far as that says that it was there
/// already, at a revision the one who brings the file never wrote.
#[tokio::test]
async fn a_piece_that_was_there_already_is_told_from_one_of_this_very_upload() {
    let home = Home::new().await;
    let me = home.sender;
    let args = |text, seen: u64| with(put("data/a", text), "seen", seen);
    let behind = |text, at: u64, seen: u64| with(args(text, seen), "behind", at);
    // Another file there is the first piece, whole.
    home.writes(me, "data/a", "one,").await;
    assert_eq!(home.ask(me, "write", args("one,", 0)).await, had(1, 4));
    // Its person says to replace it, and the second piece finds one that
    // somebody else put there meanwhile: as long, and with the same end.
    assert_eq!(home.ask(me, "write", args("two,", 1)).await, wrote(2, 4));
    let theirs = home.ask(me, "write", put("data/a", "not,three")).await;
    assert_eq!(theirs, wrote(3, 9));
    let came = home.ask(me, "write", behind("three", 4, 2)).await;
    assert_eq!(came, had(3, 9));
    assert_eq!(home.text(me, "data/a").await.unwrap(), "not,three");
}

#[tokio::test]
async fn a_long_file_is_read_a_piece_at_a_time_and_no_character_is_cut() {
    let home = Home::new().await;
    let me = home.sender;
    // Two bytes to a character, from an odd place.
    let text = format!("x{}", "é".repeat(40_000));
    home.writes(me, "data/text", &text).await;
    let bytes: Vec<u8> = (0..70_000_u32).map(|n| (n % 251) as u8).collect();
    let encoded = prima::b64::encode(&bytes);
    let args = json!({ "path": "data/bytes", "content": { "base64": encoded } });
    home.ask(me, "write", args).await;

    let pieces = async |path: &str| {
        let (mut from, mut pieces) = (0, Vec::new());
        loop {
            let read = home
                .ask(me, "read", json!({ "path": path, "from": from }))
                .await;
            // A turn is told all of it, and where to read on.
            let told = read.to_string().len();
            assert!(told <= prima::answer::MAX_RESULT_BYTES, "{told}");
            let piece = &read["piece"];
            pieces.push(piece["content"].clone());
            match piece["next"].as_u64() {
                Some(next) => from = next,
                None => return pieces,
            }
        }
    };
    let read = pieces("data/text").await;
    let read: Vec<_> = read.iter().map(|it| it["text"].as_str().unwrap()).collect();
    assert_eq!((read.len(), read.concat()), (3, text));
    let read = pieces("data/bytes")
        .await
        .into_iter()
        .flat_map(|piece| prima::b64::decode(piece["base64"].as_str().unwrap()).unwrap());
    assert!(read.eq(bytes));
    for from in [2, 80_001, 90_000] {
        let within = home.refused(me, "read", json!({ "path": "data/text", "from": from }));
        assert_eq!(within.await, "piece_invalid", "{from}");
    }
    let args = json!({ "path": "data/b", "content": { "base64": "not base64" } });
    assert_eq!(home.refused(me, "write", args).await, "content_invalid");
}

#[tokio::test]
async fn nothing_is_a_file_and_a_folder_and_nothing_is_moved_over_another() {
    let home = Home::new().await;
    let me = home.sender;
    for path in ["data/a/one", "data/a/b/two", "data/ab", "data/a-b"] {
        home.writes(me, path, path).await;
    }
    let before = home.everything(me).await;
    for (path, why) in [
        ("data/a", "file_path_taken"),
        ("data/a/b", "file_path_taken"),
        ("data/ab/under", "file_path_taken"),
        ("data/a/one/under/it", "file_path_taken"),
        ("notes/a", "file_path_invalid"),
        ("data/../a", "file_path_invalid"),
        ("data/a/", "file_path_invalid"),
    ] {
        assert_eq!(
            home.refused(me, "write", put(path, "x")).await,
            why,
            "{path}"
        );
    }
    for (path, to, why) in [
        ("data/ab", "data/a-b", "file_path_taken"),
        ("data/ab", "data/a", "file_path_taken"),
        ("data/ab", "data/a-b/c", "file_path_taken"),
        ("data/ab", "data/ab/c", "file_path_taken"),
        ("data/a/", "data/ab/", "file_path_taken"),
        ("data/a/b/", "data/a/", "file_path_taken"),
        ("data/a/", "data/a/c/", "folder_into_itself"),
        ("data/", "data/all/", "folder_into_itself"),
        ("data/none/", "data/c/", "file_not_found"),
        ("data/none", "data/c", "file_not_found"),
        ("data/a/", "data/c", "file_path_invalid"),
        ("data/ab", "data/c/", "file_path_invalid"),
        ("data/ab", "notes/c", "file_path_invalid"),
    ] {
        let refused = home.refused(me, "move", json!({ "path": path, "to": to }));
        assert_eq!(refused.await, why, "{path} to {to}");
    }
    assert_eq!(home.everything(me).await, before);

    let moved = home.ask(me, "move", json!({ "path": "data/a/", "to": "data/z/y/" }));
    let answered = json!({ "moved": { "to": "data/z/y/", "files": 2 } });
    assert_eq!(moved.await, answered);
    let after: Vec<_> = home.everything(me).await.into_iter().collect();
    let after: Vec<_> = after.iter().map(|(at, text)| (&**at, &**text)).collect();
    let expected = [
        ("data/a-b", "data/a-b"),
        ("data/ab", "data/ab"),
        ("data/z/y/b/two", "data/a/b/two"),
        ("data/z/y/one", "data/a/one"),
    ];
    assert_eq!(after, expected);
    let folder = json!({ "path": "data/z/", "seen": 1 });
    let refused = home.refused(me, "delete", folder).await;
    assert_eq!(refused, "folder_has_no_revision");
    let deleted = home.ask(me, "delete", json!({ "path": "data/z/" })).await;
    assert_eq!(deleted, json!({ "deleted": { "files": 2 } }));
    assert_eq!(home.used(me).await, 15);
}

/// Whoever is told that the disk is nearly full can delete what they do not need,
/// a folder of more files than go in one write among it. Nothing else is taken, and
/// what is kept for taking authority away is not theirs to use for it.
#[tokio::test]
async fn files_are_deleted_on_a_disk_that_is_nearly_full() {
    let home = Home::new().await;
    let me = home.sender;
    for path in ["data/a", "data/b"] {
        home.writes(me, path, path).await;
    }
    for number in 0..501 {
        home.writes(me, &format!("data/many/{number}"), "").await;
    }
    unhurried(&home.sanctum);
    let leaves = |free| {
        home.clock.leave_free(free);
        arca::testkit::look_at_disk(home.sanctum.store());
    };
    leaves(arca::testkit::MARK - 1);
    let full = "storage_depleted";
    assert_eq!(home.refused(me, "write", put("data/c", "c")).await, full);
    let many = home.ask(me, "delete", json!({ "path": "data/many/" }));
    assert_eq!(many.await, json!({ "deleted": { "files": 501 } }));
    let one = home.ask(me, "delete", json!({ "path": "data/a" }));
    assert_eq!(one.await, json!({ "deleted": { "files": 1 } }));
    // The half of the reserve that is kept.
    leaves(arca::testkit::MARK / 2);
    let other = json!({ "path": "data/b" });
    assert_eq!(home.refused(me, "delete", other.clone()).await, full);
    leaves(1 << 40);
    assert_eq!(
        home.ask(me, "delete", other).await,
        json!({ "deleted": { "files": 1 } })
    );
}

/// Its person is told what is in a folder, and says yes to that: another that
/// stands in its place by then, or one more file in it, does not go for it.
#[tokio::test]
async fn a_folder_is_deleted_as_it_was_seen_and_not_as_another_in_its_place() {
    let home = Home::new().await;
    let me = home.sender;
    for path in ["data/a/one", "data/a/b/two", "data/other/three"] {
        home.writes(me, path, path).await;
    }
    let looks = async |folder: &str| {
        let args = json!({ "folder": folder, "whole": true });
        home.ask(me, "list", args).await["files"]["whole"].take()
    };
    let whole = looks("data/a/").await;
    assert_eq!((&whole["files"], &whole["size"]), (&json!(2), &json!(22)));
    assert_eq!(looks("data/none/").await, Value::Null);
    let listed = home.ask(me, "list", json!({ "folder": "data/a/" })).await;
    assert_eq!(listed["files"]["whole"], Value::Null);

    // It is its person's own to look at and to delete by, and no turn's.
    for (named, args) in [
        ("list", json!({ "folder": "data/a/", "whole": true })),
        (
            "delete",
            json!({ "path": "data/a/", "whole": whole["digest"] }),
        ),
    ] {
        let refused = home.asks_in_a_turn(me, named, args).await;
        assert_eq!(super::why(refused), "whole_is_a_persons", "{named}");
    }

    // It went, and another took its place.
    let delete = json!({ "path": "data/a/", "whole": whole["digest"] });
    let moves = async |path: &str, to: &str| {
        home.ask(me, "move", json!({ "path": path, "to": to }))
            .await
    };
    moves("data/a/", "data/kept/").await;
    moves("data/other/", "data/a/").await;
    let refused = home.refused(me, "delete", delete.clone()).await;
    assert_eq!(refused, "folder_changed");
    assert_eq!(home.everything(me).await.len(), 3);

    // What was seen came back, with one more in it.
    moves("data/a/", "data/other/").await;
    moves("data/kept/", "data/a/").await;
    home.writes(me, "data/a/new", "").await;
    let refused = home.refused(me, "delete", delete.clone()).await;
    assert_eq!(refused, "folder_changed");
    let gone = home.ask(me, "delete", json!({ "path": "data/a/new" }));
    assert_eq!(gone.await, json!({ "deleted": { "files": 1 } }));

    // And it goes as it was seen. Asked again, there is none to go.
    for files in [2, 0] {
        let deleted = home.ask(me, "delete", delete.clone()).await;
        assert_eq!(deleted, json!({ "deleted": { "files": files } }));
    }
    let file = json!({ "path": "data/other/three", "whole": whole["digest"] });
    assert_eq!(home.refused(me, "delete", file).await, "file_is_no_folder");
}

#[tokio::test]
async fn a_folder_is_listed_a_page_at_a_time_without_what_is_deeper() {
    let home = Home::new().await;
    let me = home.sender;
    let mut expected = Vec::new();
    for n in 0..70 {
        // Of each number a file, a folder with two files deeper in it, and
        // one whose name goes on where the folder's ends.
        home.writes(me, &format!("data/in/{n:02}"), "").await;
        for deep in ["x/deep", "y"] {
            home.writes(me, &format!("data/in/{n:02}+/{deep}"), "")
                .await;
        }
        home.writes(me, &format!("data/in/{n:02}+-"), "").await;
        expected.extend([
            (format!("{n:02}"), false),
            (format!("{n:02}+-"), false),
            (format!("{n:02}+"), true),
        ]);
    }
    home.writes(me, "data/other", "").await;
    let (mut listed, mut after, mut pages) = (Vec::new(), None, 0);
    loop {
        let mut args = json!({ "folder": "data/in/" });
        if let Some(after) = after {
            args = with(args, "after", after);
        }
        let page = home.ask(me, "list", args).await;
        let page = &page["files"];
        for entry in page["files"].as_array().unwrap() {
            let folder = entry["folder"].as_str();
            let name = folder.or(entry["file"]["name"].as_str()).unwrap();
            listed.push((name.to_owned(), folder.is_some()));
        }
        pages += 1;
        match page["next"].as_str() {
            Some(next) => after = Some(next.to_owned()),
            None => break,
        }
    }
    assert_eq!((pages, listed), (2, expected));
    let deeper = home
        .ask(me, "list", json!({ "folder": "data/in/07+/" }))
        .await;
    let names: Vec<_> = deeper["files"]["files"]
        .as_array()
        .unwrap()
        .iter()
        .collect();
    assert_eq!(names[0]["folder"], "x");
    assert_eq!(names[1]["file"]["name"], "y");
    let nothing = home
        .ask(me, "list", json!({ "folder": "data/none/" }))
        .await;
    assert_eq!(nothing, json!({ "files": { "files": [] } }));
    let refused = home
        .refused(me, "list", json!({ "folder": "data/in" }))
        .await;
    assert_eq!(refused, "file_path_invalid");
}

#[tokio::test]
async fn a_folder_is_moved_whole_within_bounds_and_deleted_however_full() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let home = Home::within(&folder, clock).await;
    let me = home.sender;
    home.writes(me, "data/first", "").await;
    let clock = home.closes().await;
    has_many(&folder, me, 5_001, 5_001);
    let home = Home::within(&folder, clock).await;
    let moves = json!({ "path": "data/many/", "to": "data/moved/" });
    let refused = home.refused(me, "move", moves.clone()).await;
    assert_eq!(refused, "folder_too_full");
    let refused = home.asks_in_a_turn(me, "move", moves.clone()).await;
    assert_eq!(super::why(refused), "folder_too_full");
    home.ask(me, "delete", json!({ "path": "data/many/000001" }))
        .await;
    let moved = home.ask(me, "move", moves).await;
    assert_eq!(moved["moved"]["files"], 5_000);
    let deleted = home
        .ask(me, "delete", json!({ "path": "data/moved/" }))
        .await;
    assert_eq!(deleted, json!({ "deleted": { "files": 5_000 } }));
}
