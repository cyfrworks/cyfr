// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person does with a scroll: they use one, make one of their own,
//! change it and switch it off, and whoever hands their scrolls to a program
//! is told which they are.

use compendium::ops::entry::{Content, File, Files};
use compendium::ops::{
    BuildCompile, BuildCompileAnswer, BuildCompileArgs, BuildHandlers, BuildValidate,
    BuildValidateAnswer, BuildValidateArgs, EntryFork, EntryForkAnswer, EntryForkArgs,
    EntryHandlers, EntryInspect, EntryInspectAnswer, EntryInspectArgs, EntryRemove,
    EntryRemoveArgs, SourceWriteAnswer,
};
use compendium::{ActiveScroll, Provenance, Shipped};
use prima::digest::Digest;
use prima::{Class, Refusal};
use sanctum::testing::athanor_of;
use serde_json::json;

use crate::seed::scroll;
use crate::support::{Home, entry, me};

/// The files of a pack of one scroll, with one that is run.
const PACK: [(&str, &[u8]); 3] = [
    ("SKILL.md", b"---\nname: one\n---\n"),
    ("bin/go", b"#!/bin/sh\n"),
    ("notes/a.txt", b"a"),
];

/// Of no page and no digest that came before.
const ANY: (Option<&str>, Option<String>) = (None, None);

fn shipped(named: &str, files: &[(&str, &[u8])]) -> Shipped {
    let named = entry(named);
    let root = scroll(named.name(), named.version().unwrap(), files);
    Shipped::read(&root, &named).unwrap()
}

async fn holds(home: &Home, named: &str, files: &[(&str, &[u8])]) {
    let filled = home.fill(athanor_of(me()), &[shipped(named, files)]).await;
    assert_eq!(filled, Ok(1));
}

/// Each scroll in use, at its version, and the folder it is found in.
fn found(scrolls: &[ActiveScroll]) -> Vec<(String, &str)> {
    let found = scrolls.iter();
    found
        .map(|it| (it.entry.to_string(), it.mount.as_str()))
        .collect()
}

async fn fork(home: &Home, from: &str, into: &str) -> Result<EntryForkAnswer, Refusal> {
    let args = EntryForkArgs {
        entry: entry(from),
        into: entry(into),
    };
    let call = home.admit::<EntryFork>(args).await;
    EntryHandlers::fork(&*home.compendium, call).await
}

async fn compile(home: &Home, named: &str) -> Result<(), Refusal> {
    let args = BuildCompileArgs {
        entry: entry(named),
        libraries: None,
    };
    let call = home.admit::<BuildCompile>(args).await;
    let ordered = BuildHandlers::compile(&*home.compendium, call).await?;
    assert!(matches!(ordered, BuildCompileAnswer::Build(_)));
    assert_eq!(home.tasks.settle().await, ["compendium.build"]);
    Ok(())
}

/// What its source would make, or why it makes nothing.
async fn validates(home: &Home, named: &str) -> Result<(String, String), String> {
    let args = BuildValidateArgs {
        entry: entry(named),
    };
    let call = home.admit::<BuildValidate>(args).await;
    let answer = BuildHandlers::validate(&*home.compendium, call).await;
    match answer.unwrap() {
        BuildValidateAnswer::Valid { entry, toolchain } => Ok((entry.to_string(), toolchain)),
        BuildValidateAnswer::Invalid { reason, .. } => Err(reason),
    }
}

#[tokio::test]
async fn the_scrolls_in_use_are_told_with_their_files_and_no_other_is() {
    let home = Home::new();
    assert!(home.scrolls().await.is_empty());
    holds(&home, "s:local.zed:1.0.0", &PACK).await;
    holds(&home, "s:local.one:1.0.0", &PACK).await;
    holds(&home, "s:local.one:1.1.0", &PACK[..2]).await;
    let made = fork(&home, "s:local.one", "s:alice.com.one").await.unwrap();
    assert!(matches!(
        made,
        EntryForkAnswer::Forked {
            source: Some(1),
            ..
        }
    ));
    // A reagent and a page of the same name are no scrolls.
    let page = entry("t:local.one:1.0.0");
    let page = Shipped::read(&crate::seed::tincture("one", "1.0.0"), &page).unwrap();
    let reagent = entry("r:local.one:1.0.0");
    let root = crate::seed::release("scrolls", "one", "1.0.0", "");
    let reagent = Shipped::read(&root, &reagent).unwrap();
    let filled = home.fill(athanor_of(me()), &[page, reagent]).await;
    assert_eq!(filled, Ok(2));

    // Another version is held and not used, and so is the fork.
    let in_use = home.scrolls().await;
    let both = [
        ("s:local.one:1.0.0".to_owned(), "one"),
        ("s:local.zed:1.0.0".to_owned(), "zed"),
    ];
    assert_eq!(found(&in_use), both);
    let [one, _] = &in_use[..] else {
        panic!("two of them")
    };
    let listed = one.files.iter();
    let listed: Vec<_> = listed
        .map(|it| (it.path.as_str(), it.size, it.digest, it.executable))
        .collect();
    let written = PACK.map(|(path, bytes)| {
        let is_run = path == "bin/go";
        (path, bytes.len() as u64, Digest::of(bytes), is_run)
    });
    assert_eq!(listed, written);

    // Its archive has those very files, and no other bytes are taken for it.
    let archive = home.compendium.entries().artifact(&one.archive).await;
    let archive = archive.unwrap();
    let files: Vec<_> = one.unpack(&archive).unwrap().into_iter().collect();
    let written = PACK.map(|(path, bytes)| (path.to_owned(), bytes.to_vec()));
    assert_eq!(files, written);
    let mut other = archive.clone();
    *other.last_mut().unwrap() = 1;
    assert!(one.unpack(&other).is_err() && one.unpack(b"").is_err());

    home.activate("s:local.one:1.1.0").await.unwrap();
    home.activate("s:alice.com.one:1.0.0").await.unwrap();
    home.deactivate("s:local.zed").await.unwrap();
    let in_use = home.scrolls().await;
    let now = [
        ("s:alice.com.one:1.0.0".to_owned(), "alice.com.one"),
        ("s:local.one:1.1.0".to_owned(), "one"),
    ];
    assert_eq!(found(&in_use), now);
}

/// A scroll is no code of the home's own: nothing runs one.
#[tokio::test]
async fn a_scroll_is_never_run() {
    let home = Home::new();
    holds(&home, "s:local.one:1.0.0", &PACK).await;
    let refused = home.read(athanor_of(me()), |compendium, rows| {
        let entries = compendium.entries();
        assert!(
            entries
                .inspect(rows, &entry("s:local.one"))?
                .functions
                .is_none()
        );
        entries.runnable(rows, &entry("s:local.one"))
    });
    let refused = refused.await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "entry_not_found");
}

/// It is written, built with no builder and used. One made from another is
/// changed the same way, and what it is made from stays as it was.
#[tokio::test]
async fn a_scroll_of_ones_own_is_made_from_its_source() {
    // The builder here makes nothing: it would refuse whatever it was asked.
    let home = Home::new();
    let manifest = |name: &str, version: &str| {
        format!(r#"{{"name":"{name}","publisher":"local","version":"{version}","scroll":{{}}}}"#)
    };
    let files = [
        ("cyfr-manifest.json", &*manifest("mine", "0.1.0")),
        ("a.md", "a"),
    ];
    home.write("s:local.mine", 0, &files).await.unwrap();
    // What is no pack is said before anything is ordered.
    let named = "s:local.mine";
    assert_eq!(validates(&home, named).await.unwrap_err(), "scroll_empty");
    let refused = compile(&home, named).await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "scroll_empty");
    let skill = [("skills/a/SKILL.md", "one")];
    home.write(named, 2, &skill).await.unwrap();
    let valid = ("s:local.mine:0.1.0".to_owned(), "static".to_owned());
    assert_eq!(validates(&home, named).await, Ok(valid));
    compile(&home, named).await.unwrap();
    // It is used once its person says so.
    assert!(home.scrolls().await.is_empty());
    home.activate("s:local.mine:0.1.0").await.unwrap();
    let paths = |scroll: &ActiveScroll| -> Vec<String> {
        scroll.files.iter().map(|it| it.path.clone()).collect()
    };
    let in_use = home.scrolls().await;
    assert_eq!(paths(&in_use[0]), ["a.md", "skills/a/SKILL.md"]);
    // That it is stored is said before it is ordered again, too.
    let same = validates(&home, named).await.unwrap_err();
    assert_eq!(same, "version_exists");
    let same = compile(&home, named).await.unwrap_err();
    assert_eq!(same.reason.as_str(), "version_exists");

    let forked = fork(&home, named, "s:local.yours").await.unwrap();
    let EntryForkAnswer::Forked { source, .. } = forked else {
        panic!("a fork")
    };
    let next = [
        ("skills/a/SKILL.md", "two"),
        ("cyfr-manifest.json", &*manifest("yours", "0.2.0")),
    ];
    home.write("s:local.yours", source.unwrap(), &next)
        .await
        .unwrap();
    compile(&home, "s:local.yours").await.unwrap();
    home.activate("s:local.yours:0.2.0").await.unwrap();
    let in_use = home.scrolls().await;
    assert_eq!(in_use.len(), 2);
    assert_eq!(paths(&in_use[0]), paths(&in_use[1]));
    let digest = |at: usize| in_use[at].files[1].digest;
    assert_eq!(
        (digest(0), digest(1)),
        (Digest::of(b"one"), Digest::of(b"two"))
    );
}

/// Whoever holds a scroll reads every file of each version of it, whether it is
/// used or not, and a source of the same name is another thing.
#[tokio::test]
async fn the_files_of_each_version_of_a_scroll_are_read() {
    let home = Home::new();
    let long = "\u{e9}".repeat(20_000);
    let of_one: [(&str, &[u8]); 3] = [
        ("SKILL.md", long.as_bytes()),
        ("art.bin", b"\xff\0"),
        ("bin/go", b"#!/bin/sh\n"),
    ];
    holds(&home, "s:local.one:1.0.0", &of_one).await;
    let paths: Vec<_> = (0..70).map(|at| format!("a/{at:02}")).collect();
    let many = paths.iter().map(|path| (path.as_str(), &b"two"[..]));
    let many: Vec<_> = many.chain([("SKILL.md", &b"two"[..])]).collect();
    holds(&home, "s:local.one:1.1.0", &many).await;
    home.write("s:local.one", 0, &[("SKILL.md", "source")])
        .await
        .unwrap();

    let asks = |named: &str, file: Option<&str>, from, (after, digest): (Option<&str>, _)| {
        let args = EntryInspectArgs {
            entry: entry(named),
            after: after.map(str::to_owned),
            digest,
            file: file.map(str::to_owned),
            from,
            functions: None,
            log: None,
            release: None,
            webhook: None,
        };
        let home = &home;
        async move {
            let call = home.admit::<EntryInspect>(args).await;
            EntryHandlers::inspect(&*home.compendium, call).await
        }
    };
    let listed = async |named: &str, after: Option<&str>, digest: Option<String>| {
        let answer = asks(named, None, None, (after, digest)).await.unwrap();
        let EntryInspectAnswer::Entry { described, .. } = answer else {
            panic!("an entry")
        };
        let Files {
            digest,
            files,
            more,
        } = described.unwrap().files.unwrap();
        let files = files.into_iter().map(|it| (it.path, it.bytes));
        (files.collect::<Vec<_>>(), more, digest)
    };
    let sizes = of_one.map(|(path, bytes)| (path.to_owned(), bytes.len() as u64));
    // Without a version, the one that is used is described.
    for named in ["s:local.one", "s:local.one:1.0.0"] {
        let (files, more, _) = listed(named, None, None).await;
        assert_eq!((files, more), (sizes.to_vec(), false));
    }
    let (first, more, digest) = listed("s:local.one:1.1.0", None, None).await;
    assert_eq!((first.len(), more), (64, true));
    let last = first.last().unwrap().0.clone();
    let (rest, more, _) = listed("s:local.one:1.1.0", Some(&last), Some(digest)).await;
    assert_eq!((rest.len(), more), (7, false));

    let mut read = String::new();
    let (mut from, mut of) = (None, None);
    loop {
        let piece = asks("s:local.one:1.0.0", Some("SKILL.md"), from, (None, of)).await;
        let EntryInspectAnswer::Held {
            version,
            digest,
            content: Content::Text(text),
            next,
            ..
        } = piece.unwrap()
        else {
            panic!("a piece of its text")
        };
        assert_eq!(version, "1.0.0");
        read.push_str(&text);
        (from, of) = (next, Some(digest));
        if from.is_none() {
            break;
        }
    }
    assert!(read == long);
    let bytes = asks("s:local.one:1.0.0", Some("art.bin"), None, ANY).await;
    assert!(matches!(
        bytes,
        Ok(EntryInspectAnswer::Held { content: Content::Base64(bytes), .. }) if bytes == "/wA="
    ));
    let source = asks("s:local.one", Some("SKILL.md"), None, ANY).await;
    assert!(matches!(
        source,
        Ok(EntryInspectAnswer::File { content: Content::Text(text), .. }) if text == "source"
    ));

    let root = crate::seed::release("scrolls", "one", "1.0.0", "");
    let reagent = Shipped::read(&root, &entry("r:local.one:1.0.0")).unwrap();
    assert_eq!(home.fill(athanor_of(me()), &[reagent]).await, Ok(1));
    for (named, why) in [
        ("s:local.one:1.1.0", "file_not_found"),
        ("s:local.one:1.2.0", "entry_not_found"),
        ("r:local.one:1.0.0", "no_files"),
    ] {
        let refused = asks(named, Some("art.bin"), None, ANY).await;
        assert_eq!(refused.unwrap_err().reason.as_str(), why, "{named}");
    }

    // A version that was removed and made again is read from its start: no page
    // and no piece is of the one while the page or the piece before was of the
    // other.
    let (_, _, before) = listed("s:local.one:1.0.0", None, None).await;
    let args = EntryRemoveArgs {
        entry: entry("s:local.one"),
    };
    let call = home.admit::<EntryRemove>(args).await;
    EntryHandlers::remove(&*home.compendium, call)
        .await
        .unwrap();
    let other = "a".repeat(40_000);
    let files = [("SKILL.md", other.as_bytes()), ("art.bin", &b""[..])];
    holds(&home, "s:local.one:1.0.0", &files).await;
    let of = |digest: &str| (None, Some(digest.to_owned()));
    for (file, from) in [
        (Some("SKILL.md"), Some(32_768)),
        (Some("SKILL.md"), None),
        (None, None),
    ] {
        let refused = asks("s:local.one:1.0.0", file, from, of(&before)).await;
        let refused = refused.unwrap_err();
        let told = (refused.class, refused.reason.as_str());
        assert_eq!(told, (Class::Stale, "version_replaced"));
    }
    let named = ("s:local.one:1.0.0", Some("SKILL.md"), Some(32_768));
    let unnamed = [
        asks(named.0, named.1, named.2, ANY).await,
        asks(named.0, None, None, (Some("SKILL.md"), None)).await,
    ];
    for refused in unnamed {
        assert_eq!(refused.unwrap_err().reason.as_str(), "digest_missing");
    }
    // Without a version the page is of the source, and names no digest.
    home.activate("s:local.one:1.0.0").await.unwrap();
    home.write("s:local.one", 0, &[("SKILL.md", "source"), ("b", "")])
        .await
        .unwrap();
    let answer = asks("s:local.one", None, None, (Some("SKILL.md"), None)).await;
    let Ok(EntryInspectAnswer::Entry {
        described, source, ..
    }) = answer
    else {
        panic!("an entry")
    };
    let paths = |files: Vec<File>| files.into_iter().map(|it| it.path).collect::<Vec<_>>();
    assert_eq!(paths(source.unwrap().files), ["b"]);
    let files = described.unwrap().files.unwrap().files;
    assert_eq!(paths(files), ["SKILL.md", "art.bin"]);
    let (_, _, now) = listed("s:local.one:1.0.0", None, None).await;
    let rest = asks(named.0, named.1, named.2, of(&now)).await;
    assert!(matches!(
        rest,
        Ok(EntryInspectAnswer::Held { content: Content::Text(text), digest, .. })
            if digest == now && other.ends_with(&text) && text.len() == 40_000 - 32_768
    ));
}

/// A scroll with more in it than a source may have is used, and is not made
/// one's own. All that are used are held to what a program is given, and what
/// a release brings past that is held for its person.
#[tokio::test]
async fn a_scroll_there_is_no_room_for_is_not_used() {
    let home = Home::new();
    let paths: Vec<_> = (0..1_023).map(|at| format!("a/{at}")).collect();
    let of = |count: usize| {
        let files = paths[..count - 1].iter().map(|it| (it.as_str(), &b""[..]));
        files.chain([("SKILL.md", &b""[..])]).collect::<Vec<_>>()
    };
    holds(&home, "s:local.large:1.0.0", &of(512)).await;
    let refused = fork(&home, "s:local.large", "s:local.mine").await;
    let refused = refused.unwrap_err();
    assert_eq!(refused.reason.as_str(), "scroll_too_large_to_change");
    home.deactivate("s:local.large").await.unwrap();

    // Sixteen of 511 files are 16 fewer than a program is given.
    holds(&home, "s:local.n:1.0.0", &of(511)).await;
    for at in 1..16 {
        let named = format!("s:local.n{at}");
        fork(&home, "s:local.n", &named).await.unwrap();
        home.activate(&format!("{named}:1.0.0")).await.unwrap();
    }
    let refused = home.activate("s:local.large:1.0.0").await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "scrolls_too_large");
    // Of one that is new in a release, and of a newer version of one in use.
    holds(&home, "s:local.brought:1.0.0", &of(17)).await;
    assert_eq!(home.scrolls().await.len(), 16);
    let next = [shipped("s:local.n:1.1.0", &of(528))];
    let athanor = athanor_of(me());
    let seed = home.compendium.seed();
    let filling = seed.stage(athanor, &next).await.unwrap();
    let compendium = home.compendium.clone();
    let followed = home.sanctum.store().write(arca::Lane::Normal, move |tx| {
        let grant = arca::testkit::athanor(tx, athanor);
        compendium.seed().follow(tx, &grant, &next, filling)
    });
    assert_eq!(followed.await.unwrap().len(), 1);
    let runs = |scrolls: Vec<ActiveScroll>| {
        let named = scrolls.into_iter().map(|it| it.entry);
        named
            .filter(|it| it.name() == "n")
            .map(|it| it.version().unwrap().to_owned())
            .collect::<Vec<_>>()
    };
    assert_eq!(runs(home.scrolls().await), ["1.0.0"]);

    // One in the place of another is counted once, and one that goes leaves
    // its room.
    holds(&home, "s:local.n:1.0.1", &of(527)).await;
    home.activate("s:local.n:1.0.1").await.unwrap();
    home.deactivate("s:local.n1").await.unwrap();
    home.activate("s:local.brought:1.0.0").await.unwrap();
    assert_eq!(home.scrolls().await.len(), 16);
}

/// Whoever forked a scroll of somebody else's builds the next version from its source:
/// that has their code too, and every card and every list of it says so.
#[tokio::test]
async fn what_is_built_from_a_forked_source_keeps_whose_code_it_has() {
    let home = Home::new();
    let from = Provenance::Pulled {
        registry: "https://registry.example".to_owned(),
        repository: "local/s/theirs".to_owned(),
        digest: Digest::of(b"an image"),
        signature: None,
        signer: None,
    };
    let theirs = shipped("s:local.theirs:1.0.0", &PACK);
    let kept = compendium::testkit::keeps(&home.compendium, athanor_of(me()), theirs, from);
    kept.await.unwrap();
    let forked = fork(&home, "s:local.theirs:1.0.0", "s:local.yours")
        .await
        .unwrap();
    let EntryForkAnswer::Forked { source, .. } = forked else {
        panic!("a fork")
    };
    let mut at = source.unwrap();
    for version in ["1.1.0", "1.2.0"] {
        let manifest =
            json!({ "name": "yours", "publisher": "local", "version": version, "scroll": {} });
        let manifest = manifest.to_string();
        let next = [("cyfr-manifest.json", &*manifest), ("a.md", version)];
        let written = home.write("s:local.yours", at, &next).await.unwrap();
        let SourceWriteAnswer::Written { revision } = written else {
            panic!("it is written")
        };
        at = revision;
        compile(&home, "s:local.yours").await.unwrap();
    }
    for version in ["1.0.0", "1.1.0", "1.2.0"] {
        let of = entry(&format!("s:local.yours:{version}"));
        let read = home.read(athanor_of(me()), move |compendium, rows| {
            compendium.entries().inspect(rows, &of)
        });
        let others = match read.await.unwrap().provenance {
            Provenance::Built { others, .. } | Provenance::Forked { others, .. } => others,
            other => panic!("{other:?}"),
        };
        let others: Vec<_> = others.iter().map(ToString::to_string).collect();
        assert_eq!(
            others,
            ["https://registry.example, signature not checked"],
            "{version}"
        );
    }
}
