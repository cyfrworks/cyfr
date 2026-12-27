// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the release ships of Aqua, brought to an athanor as it is made, and
//! what becomes of it at the next release.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, OnceLock};

use aqua::consumers::AthanorSeeder;
use aqua::ops::{CrewHandlers, CrewSet, CrewSetAnswer, CrewSetArgs};
use aqua::ports::Packs;
use aqua::seed::{Seeder, Shipped};
use aqua::testkit::{Stands, changes_file, changes_rules, retires_file, stands, written};
use aqua::{Crew, RULES, SOUL, SeedFile, Seeding};
use arca::testkit::{Clock, MARK, clock, opening_in, read_by_hand};
use arca::{AthanorTx, Lane, LeaseKeeper, Quota};
use opus::PackSource as _;
use opus::testkit::Scripted;
use prima::digest::Digest;
use prima::limits::CapacityCeiling;
use prima::task::BoxFuture;
use prima::{AthanorId, Class, Reason, Refusal, ScopeId};
use sanctum::testing::{self, AllowGate, NoQuota, Parts, athanor_of, people, person};
use sanctum::{Foundation, Unfollowed};
use serde_json::json;

use super::assistant::{hears, owes};
use super::program::thinking;
use super::turns::{Home, home, home_seeded, me, raw};

const WEB: &str = "cyfr/skills/web/SKILL.md";
const PLANNER: &str = "cyfr/skills/planner/SKILL.md";

fn seed_folder() -> PathBuf {
    compendium::testkit::seed_folder()
}

/// The files below `folder`, by their paths, as the disk has them.
fn on_disk(folder: &Path) -> BTreeMap<String, Vec<u8>> {
    let mut files = BTreeMap::new();
    let mut folders = vec![folder.to_owned()];
    while let Some(within) = folders.pop() {
        for item in std::fs::read_dir(within).unwrap() {
            let path = item.unwrap().path();
            if path.is_dir() {
                folders.push(path);
                continue;
            }
            let name = path.strip_prefix(folder).unwrap().to_str().unwrap();
            files.insert(name.to_owned(), std::fs::read(&path).unwrap());
        }
    }
    files
}

/// A seed folder of a test's own.
struct Release(PathBuf);

impl Release {
    /// One of a soul, rules and two scrolls, each of which says `says`.
    fn of(says: &str) -> Self {
        static MADE: AtomicU64 = AtomicU64::new(0);
        let (process, made) = (std::process::id(), MADE.fetch_add(1, Ordering::Relaxed));
        let root = std::env::temp_dir().join(format!("cyfr-aqua-seed-{process}-{made}"));
        let release = Self(root);
        let soul = format!("---\ntitle: Aqua\ntools:\n  - crew.ask\n---\n\nThe soul, {says}.\n");
        release.puts("aqua.md", soul.as_bytes());
        release.puts("rules.md", format!("The rules, {says}.\n").as_bytes());
        for path in [WEB, PLANNER] {
            release.puts(&format!("scrolls/{path}"), says.as_bytes());
        }
        release.puts("scrolls/cyfr/.cyfr-pack.json", b"{}");
        release
    }

    fn at(&self, path: &str) -> PathBuf {
        self.0.join("aqua").join(path)
    }

    fn puts(&self, path: &str, bytes: &[u8]) {
        let file = self.at(path);
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        std::fs::write(file, bytes).unwrap();
    }

    /// The same release, with this file in it.
    fn with(self, path: &str, bytes: &[u8]) -> Self {
        self.puts(path, bytes);
        self
    }

    /// The same release, without this file or this whole folder.
    fn without(self, path: &str) -> Self {
        let at = self.at(path);
        if at.is_dir() {
            std::fs::remove_dir_all(at).unwrap();
        } else {
            std::fs::remove_file(at).unwrap();
        }
        self
    }

    fn read(&self) -> Result<Shipped, Refusal> {
        Shipped::read(&self.0)
    }
}

impl Drop for Release {
    fn drop(&mut self) {
        drop(std::fs::remove_dir_all(&self.0));
    }
}

/// `f` over the rows of `me`.
async fn writes<T: Send + 'static>(
    home: &Home,
    f: impl FnOnce(&AthanorTx<'_, '_>) -> Result<T, Refusal> + Send + 'static,
) -> T {
    let written = home.sanctum.store().write(Lane::Normal, move |tx| {
        f(&tx.athanor(&arca::testkit::athanor(tx, athanor_of(me()))))
    });
    written.await.unwrap()
}

fn seeder(home: &Home, shipped: Shipped) -> Seeder {
    Seeder::new(home.sanctum.store().blobs(Arc::new(NoQuota)), shipped)
}

/// Brings `me` what `release` ships, as `aqua.fill` does for a new athanor
/// and a home does that opens with a newer release.
async fn brings(home: &Home, release: &Release) {
    let seeder = seeder(home, release.read().unwrap());
    let lacks = lacks(home, release).await.unwrap_or_default();
    let seeding = seeder.stage(athanor_of(me()), lacks).await.unwrap();
    writes(home, move |rows| Crew::seed(rows, seeding)).await;
}

/// The files of `release` that `me` still needs the bytes of, or none where
/// they have all that it ships as it would be brought to them.
async fn lacks(home: &Home, release: &Release) -> Option<Vec<String>> {
    let seeder = seeder(home, release.read().unwrap());
    writes(home, move |rows| seeder.lacks(rows)).await
}

/// Brings `me` `release`, which `changes` something there or finds all of it
/// held, and answers what a session finds then. The same release once more
/// writes nothing.
async fn follows(home: &Home, release: &Release, changes: bool) -> BTreeMap<String, Vec<u8>> {
    let before = writes(home, |rows| written(rows)).await;
    assert_eq!(lacks(home, release).await.is_some(), changes);
    brings(home, release).await;
    let after = writes(home, |rows| written(rows)).await;
    assert_eq!(after != before, changes);
    for _ in 0..2 {
        assert_eq!(lacks(home, release).await, None);
        brings(home, release).await;
        assert_eq!(writes(home, |rows| written(rows)).await, after);
    }
    packs(home).await
}

/// A file of `me`'s of these bytes, as they change one or add one.
async fn file_of(home: &Home, path: &str, bytes: &[u8]) -> SeedFile {
    let own = athanor_of(me());
    let blobs = home.sanctum.store().blobs(Arc::new(NoQuota));
    let charge = blobs.charge(own, bytes.len() as u64).await.unwrap();
    let staged = blobs.stage(ScopeId::Athanor(own), &charge, bytes.to_vec());
    SeedFile {
        path: path.to_owned(),
        staged: staged.await.unwrap(),
        charge,
    }
}

async fn stands_at(home: &Home, name: &str) -> Stands {
    let name = name.to_owned();
    writes(home, move |rows| stands(rows, &name)).await.unwrap()
}

/// What a program session of `me`'s finds at each path.
async fn packs(home: &Home) -> BTreeMap<String, Vec<u8>> {
    let read = home.sanctum.store().read(|tx| {
        let grant = arca::testkit::athanor(tx, athanor_of(me()));
        Packs.packs(tx, &grant)
    });
    let blobs = home.sanctum.store().blobs(Arc::new(NoQuota));
    let mut found = BTreeMap::new();
    for mount in read.await.unwrap() {
        found.insert(mount.path, blobs.read(&mount.blob).await.unwrap());
    }
    found
}

#[test]
fn the_release_s_soul_rules_and_every_scroll_file_are_read() {
    let shipped = Shipped::read(&seed_folder()).unwrap();
    // What the soul says, and none of the settings that stand before it.
    assert!(shipped.soul().starts_with("# Aqua\n\nYou are Aqua, "));
    let file = std::fs::read_to_string(seed_folder().join("aqua/aqua.md")).unwrap();
    assert!(file.trim_end().ends_with(shipped.soul()));
    let rules = std::fs::read_to_string(seed_folder().join("aqua/rules.md")).unwrap();
    assert_eq!(shipped.rules(), rules.trim_end());
    assert_eq!(
        *shipped.files(),
        on_disk(&seed_folder().join("aqua/scrolls"))
    );
    let scrolls = shipped.files().keys();
    let scrolls: Vec<_> = scrolls
        .filter_map(|path| path.strip_suffix("/SKILL.md")?.strip_prefix("cyfr/skills/"))
        .collect();
    assert_eq!(
        scrolls,
        [
            "artisan",
            "avatars",
            "browser",
            "builder",
            "canvas",
            "capability-acquisition",
            "packs",
            "planner",
            "research",
            "web",
        ]
    );
    for path in ["cyfr/.cyfr-pack.json", "cyfr/skills/avatars/set.json"] {
        assert!(shipped.files().contains_key(path), "{path}");
    }
}

#[test]
fn a_release_that_is_not_whole_is_not_read() {
    let reason = |release: &Release| release.read().map(drop).unwrap_err().reason;
    let unreadable = |wrong: &str, breaks: &dyn Fn(&Release)| {
        let release = Release::of("v1");
        assert!(release.read().is_ok());
        breaks(&release);
        assert_eq!(reason(&release).as_str(), "aqua_seed_unreadable", "{wrong}");
    };
    let scroll = format!("scrolls/{WEB}");
    for missing in ["aqua.md", "rules.md", &scroll] {
        unreadable(missing, &|it| std::fs::remove_file(it.at(missing)).unwrap());
    }
    unreadable("no scrolls", &|it| {
        std::fs::remove_dir_all(it.at("scrolls")).unwrap();
    });
    unreadable("an empty folder of them", &|it| {
        std::fs::remove_dir_all(it.at("scrolls")).unwrap();
        std::fs::create_dir(it.at("scrolls")).unwrap();
    });
    unreadable("a file of no pack", &|it| it.puts("scrolls/loose.md", b"x"));
    unreadable("no settings", &|it| it.puts("aqua.md", b"You are Aqua."));
    unreadable("settings without an end", &|it| {
        it.puts("aqua.md", b"---\ntitle: Aqua\nYou are Aqua.");
    });
    for nothing in ["", " \n\t\n", "\u{a0}", "\u{2003}\n", "\u{3000}"] {
        unreadable(&format!("a soul of {nothing:?}"), &|it| {
            let soul = format!("---\ntitle: Aqua\n---\n{nothing}");
            it.puts("aqua.md", soul.as_bytes());
        });
        for blank in ["rules.md", &scroll, "scrolls/cyfr/skills/web/more.md"] {
            unreadable(&format!("{blank} of {nothing:?}"), &|it| {
                it.puts(blank, nothing.as_bytes());
            });
        }
    }
    unreadable("no text", &|it| it.puts("rules.md", &[0xff]));

    let large = |wrong: &str, breaks: &dyn Fn(&Release)| {
        let release = Release::of("v1");
        breaks(&release);
        assert_eq!(reason(&release).as_str(), "aqua_seed_too_large", "{wrong}");
    };
    large("a soul", &|it| it.puts("aqua.md", &[b'x'; 16 * 1024 + 1]));
    large("a file", &|it| it.puts(&scroll, &vec![0; 1024 * 1024 + 1]));
    large("a path", &|it| {
        it.puts(&format!("scrolls/cyfr/{}", "x".repeat(240)), b"x");
    });
    large("folders in folders", &|it| {
        it.puts("scrolls/cyfr/1/2/3/4/5/6/7/8/file", b"x");
    });
    large("files", &|it| {
        for nth in 0..1_024 {
            it.puts(&format!("scrolls/cyfr/many/{nth}"), b"x");
        }
    });
}

/// A link, and a name that leads elsewhere on another machine, bring nothing
/// from outside of the release.
#[cfg(unix)]
#[test]
fn nothing_outside_of_the_release_is_read() {
    use std::os::unix::fs::symlink;

    let outside = Release::of("outside");
    let refused = |wrong: &str, breaks: &dyn Fn(&Release)| {
        let release = Release::of("v1");
        breaks(&release);
        let why = release.read().map(drop).unwrap_err();
        assert_eq!(why.reason.as_str(), "aqua_seed_unreadable", "{wrong}");
    };
    for file in ["aqua.md", "rules.md", "scrolls/cyfr/.cyfr-pack.json"] {
        refused(file, &|it| {
            std::fs::remove_file(it.at(file)).unwrap();
            symlink(outside.at(file), it.at(file)).unwrap();
        });
    }
    for folder in ["scrolls", "scrolls/cyfr", "scrolls/cyfr/skills/web"] {
        refused(folder, &|it| {
            std::fs::remove_dir_all(it.at(folder)).unwrap();
            symlink(outside.at(folder), it.at(folder)).unwrap();
        });
    }
    refused("a link beside", &|it| {
        symlink("/etc/passwd", it.at("scrolls/cyfr/skills/web/more.md")).unwrap();
    });
    for name in ["..\\..\\out.md", "a b.md", "a:b.md", "a\nb.md"] {
        refused(name, &|it| {
            it.puts(&format!("scrolls/cyfr/skills/web/{name}"), b"x");
        });
    }
}

/// Brings the release that is shipped to a home that is made after it, and
/// counts how often it was asked to stage any. What an athanor lacks it cannot
/// tell the first so many times.
#[derive(Default)]
struct Ships(OnceLock<Seeder>, AtomicUsize, AtomicUsize);

impl AthanorSeeder for Ships {
    fn lacks(&self, rows: &AthanorTx<'_, '_>) -> Result<Option<Vec<String>>, Refusal> {
        let fails = |left: usize| left.checked_sub(1);
        let (set, read) = (Ordering::Relaxed, Ordering::Relaxed);
        if self.2.try_update(set, read, fails).is_ok() {
            return Err(Refusal::new(Class::Corrupt, Reason::new("unread"), "No."));
        }
        self.0.get().expect("the home is made").lacks(rows)
    }

    fn stage(
        &self,
        athanor: AthanorId,
        lacks: Vec<String>,
    ) -> BoxFuture<'_, Result<Seeding, Refusal>> {
        self.1.fetch_add(1, Ordering::Relaxed);
        self.0
            .get()
            .expect("the home is made")
            .stage(athanor, lacks)
    }
}

#[tokio::test]
async fn a_new_athanor_holds_the_whole_release_and_its_programs_find_the_scrolls() {
    let ships = Arc::new(Ships::default());
    let open = |parts| AllowGate::default().sanctum(parts);
    let given = Some(ships.clone() as Arc<dyn AthanorSeeder>);
    let home = home_seeded(Scripted::default(), Parts::default(), open, given);
    let shipped = Shipped::read(&seed_folder()).unwrap();
    assert!(ships.0.set(seeder(&home, shipped.clone())).is_ok());

    testing::resident(&home.sanctum, me()).await;
    assert!(packs(&home).await.is_empty());
    let made = sanctum::AthanorMade { person: me() };
    owes(&home, sanctum::ATHANOR_MADE, me().to_string(), json!(made)).await;
    hears(&home, "aqua.fill").await;

    let as_shipped = |content: &str| Stands {
        revision: 1,
        content: content.to_owned(),
        is_shipped: true,
        offered: None,
    };
    assert_eq!(stands_at(&home, SOUL).await, as_shipped(shipped.soul()));
    assert_eq!(stands_at(&home, RULES).await, as_shipped(shipped.rules()));
    for (path, bytes) in shipped.files() {
        let digest = Digest::of(bytes).to_string();
        let stands = stands_at(&home, &format!("files/{path}")).await;
        assert_eq!(stands, as_shipped(&digest), "{path}");
    }
    assert_eq!(packs(&home).await, *shipped.files());
    // Their Aqua is told it, the rules with it, and offers what a person's
    // Aqua may use here.
    let who = writes(&home, |rows| Crew::who(rows, None)).await;
    assert!(who.text.starts_with(shipped.soul()) && who.text.ends_with(shipped.rules()));
    assert!(who.tools.contains(&"run.start".to_owned()));
    // Nobody else's sessions find any of it.
    let theirs = home.sanctum.store().read(|tx| {
        let grant = arca::testkit::athanor(tx, athanor_of(people().seated[1]));
        Packs.packs(tx, &grant)
    });
    assert_eq!(theirs.await.unwrap(), []);
}

/// What they hold is a set a program can be given, and it is given all of it.
#[tokio::test]
async fn a_program_s_session_is_handed_every_scroll_of_the_release() {
    let (home, _program, service) = thinking(|_| None).await;
    let shipped = Shipped::read(&seed_folder()).unwrap();
    let all = shipped.files().keys().cloned().collect();
    let seeder = seeder(&home, shipped.clone());
    let seeding = seeder.stage(athanor_of(me()), all).await.unwrap();
    writes(&home, move |rows| Crew::seed(rows, seeding)).await;

    home.say("k1", "Hello.").await;
    home.carry().await;
    let (_, running) = service.running().pop().expect("it rests");
    let packs = running.packs.expect("it has packs");
    let athanor = athanor_of(me()).to_string();
    let archive = service.packs(&athanor, packs).expect("they are held");
    let holds = |part: &[u8]| archive.windows(part.len()).any(|it| it == part);
    for (path, bytes) in shipped.files() {
        assert!(holds(path.as_bytes()) && holds(bytes), "{path}");
    }
}

#[tokio::test]
async fn what_a_person_changed_is_kept_and_what_is_beside_it_follows_the_release() {
    let home = home(Scripted::default());
    brings(&home, &Release::of("v1")).await;
    // They change the soul, the rules and one of two scrolls.
    let mine = json!({ "name": SOUL, "seen": 1, "text": "Mine." });
    let call = home.sanctum.gate();
    let call = call.admit::<CrewSet>(&person(me()), raw(&mine, "s1")).await;
    let set = CrewHandlers::set(&*home.aqua, call.unwrap()).await;
    assert!(matches!(set, Ok(CrewSetAnswer::Set { .. })));
    let file = file_of(&home, WEB, b"Mine.").await;
    writes(&home, |rows| {
        changes_rules(rows, "Mine.")?;
        changes_file(rows, file)
    })
    .await;

    let web = format!("files/{WEB}");
    let planner = format!("files/{PLANNER}");
    let digest = |text: &str| Digest::of(text.as_bytes()).to_string();
    let mine = |content: String, offered: String| Stands {
        revision: 2,
        content,
        is_shipped: false,
        offered: Some(offered),
    };
    // Each release after it offers its own beside theirs, once.
    for (nth, says) in [(2, "v2"), (2, "v2"), (3, "v3")] {
        brings(&home, &Release::of(says)).await;
        let soul = mine("Mine.".to_owned(), format!("The soul, {says}."));
        assert_eq!(stands_at(&home, SOUL).await, soul);
        let rules = mine("Mine.".to_owned(), format!("The rules, {says}."));
        assert_eq!(stands_at(&home, RULES).await, rules);
        assert_eq!(
            stands_at(&home, &web).await,
            mine(digest("Mine."), digest(says))
        );
        let follows = Stands {
            revision: nth,
            content: digest(says),
            is_shipped: true,
            offered: None,
        };
        assert_eq!(stands_at(&home, &planner).await, follows);
        let found = packs(&home).await;
        assert_eq!(found[WEB], b"Mine.");
        assert_eq!(found[PLANNER], says.as_bytes());
    }
}

/// A second file of the scroll whose first is `WEB`.
const MORE: &str = "cyfr/skills/web/more/links.md";
const RECORD: &str = "cyfr/.cyfr-pack.json";

/// A release of two scrolls, one of which has two files.
fn two_files(says: &str) -> Release {
    Release::of(says).with(&format!("scrolls/{MORE}"), says.as_bytes())
}

/// The same without the scroll that has them.
fn no_web(says: &str) -> Release {
    Release::of(says).without("scrolls/cyfr/skills/web")
}

fn paths(found: &BTreeMap<String, Vec<u8>>) -> Vec<&str> {
    found.keys().map(String::as_str).collect()
}

#[tokio::test]
async fn a_scroll_nobody_changed_is_gone_once_no_release_ships_it_until_one_does() {
    let home = home(Scripted::default());
    let all = [RECORD, PLANNER, WEB, MORE];
    let found = follows(&home, &two_files("v1"), true).await;
    assert_eq!(paths(&found), all);
    // The same soul, rules and other scroll, and nothing of this one.
    let found = follows(&home, &no_web("v1"), true).await;
    assert_eq!(paths(&found), [RECORD, PLANNER]);
    let written = writes(&home, |rows| written(rows)).await;
    for path in [WEB, MORE] {
        assert_eq!(written[&format!("files/{path}")], (1, true), "{path}");
    }
    for name in [SOUL, RULES] {
        assert_eq!(written[name], (1, false), "{name}");
    }

    // The very same bytes are back as they were.
    let found = follows(&home, &two_files("v1"), true).await;
    assert_eq!(paths(&found), all);
    assert!(found.values().skip(1).all(|bytes| bytes == b"v1"));
    let web = stands_at(&home, &format!("files/{WEB}")).await;
    assert_eq!((web.revision, web.is_shipped), (1, true));
    // It goes again, and comes back as another release has it.
    let found = follows(&home, &no_web("v2"), true).await;
    assert_eq!(paths(&found), [RECORD, PLANNER]);
    let found = follows(&home, &two_files("v3"), true).await;
    assert_eq!(paths(&found), all);
    assert_eq!((&*found[WEB], &*found[MORE]), (&b"v3"[..], &b"v3"[..]));
    let web = stands_at(&home, &format!("files/{WEB}")).await;
    assert_eq!((web.revision, web.is_shipped, web.offered), (2, true, None));
}

#[tokio::test]
async fn a_scroll_its_person_changed_or_added_to_stays_whole_when_a_release_drops_it() {
    let other = "cyfr/skills/web/mine.md";
    for path in [MORE, other] {
        let home = home(Scripted::default());
        follows(&home, &two_files("v1"), true).await;
        let file = file_of(&home, path, b"Mine.").await;
        writes(&home, |rows| changes_file(rows, file)).await;
        let theirs = packs(&home).await;
        // There is nothing to do about it, at this start or at any other.
        let found = follows(&home, &no_web("v1"), false).await;
        assert_eq!(found, theirs, "{path}");
        assert_eq!((&*found[WEB], &*found[path]), (&b"v1"[..], &b"Mine."[..]));

        // What is beside it follows the release, and it still does not.
        let found = follows(&home, &no_web("v2"), true).await;
        assert_eq!(found[PLANNER], b"v2");
        assert_eq!((&*found[WEB], &*found[path]), (&b"v1"[..], &b"Mine."[..]));
        // One that ships it again has what they did not change follow it.
        let found = follows(&home, &two_files("v3"), true).await;
        assert_eq!((&*found[WEB], &*found[path]), (&b"v3"[..], &b"Mine."[..]));
    }
}

#[tokio::test]
async fn a_file_a_scroll_lost_is_gone_unless_its_person_changed_it() {
    let record = "scrolls/cyfr/.cyfr-pack.json";
    for (path, less) in [
        (MORE, two_files("v1").without(&format!("scrolls/{MORE}"))),
        // What is of no scroll goes by itself while its pack is shipped.
        (RECORD, two_files("v1").without(record)),
    ] {
        let home = home(Scripted::default());
        let all = follows(&home, &two_files("v1"), true).await;
        let found = follows(&home, &less, true).await;
        let mut rest = all.clone();
        rest.remove(path);
        assert_eq!(found, rest, "{path}");
        assert_eq!(follows(&home, &two_files("v1"), true).await, all);

        // Another of its files is theirs, which keeps nothing of this one.
        let file = file_of(&home, WEB, b"Mine.").await;
        writes(&home, |rows| changes_file(rows, file)).await;
        let found = follows(&home, &less, true).await;
        assert!(
            !found.contains_key(path) && found[WEB] == b"Mine.",
            "{path}"
        );
        follows(&home, &two_files("v1"), true).await;

        let file = file_of(&home, path, b"This too.").await;
        writes(&home, |rows| changes_file(rows, file)).await;
        let found = follows(&home, &less, false).await;
        assert_eq!(found[path], b"This too.");
    }
}

/// A pack that is shipped no more goes with the last of its scrolls: what
/// stands beside a scroll that stays is what that scroll was brought with.
#[tokio::test]
async fn a_pack_that_is_dropped_keeps_what_stands_beside_a_scroll_that_stays() {
    let note = "other/skills/note/SKILL.md";
    let second = "other/skills/second/SKILL.md";
    let (record, index) = ("other/pack.json", "other/skills/index.md");
    let both = || {
        let release = Release::of("v1");
        for path in [note, second, record, index] {
            release.puts(&format!("scrolls/{path}"), b"v1");
        }
        release
    };
    for changes in [false, true] {
        let home = home(Scripted::default());
        follows(&home, &both(), true).await;
        if changes {
            let file = file_of(&home, note, b"Mine.").await;
            writes(&home, |rows| changes_file(rows, file)).await;
        }
        let found = follows(&home, &Release::of("v1"), true).await;
        let stays: &[&str] = if changes { &[record, index, note] } else { &[] };
        assert_eq!(paths(&found), [&[RECORD, PLANNER, WEB], stays].concat());
    }
}

#[tokio::test]
async fn what_its_person_retired_stays_so_whatever_a_release_ships() {
    let home = home(Scripted::default());
    follows(&home, &two_files("v1"), true).await;
    let file = file_of(&home, MORE, b"v1").await;
    writes(&home, |rows| retires_file(rows, file)).await;
    // The release that has it is held as it stands.
    let found = follows(&home, &two_files("v1"), false).await;
    assert_eq!(paths(&found), [RECORD, PLANNER, WEB]);
    // The rest of the scroll goes and comes without it.
    let found = follows(&home, &no_web("v1"), true).await;
    assert_eq!(paths(&found), [RECORD, PLANNER]);
    for says in ["v1", "v2"] {
        let found = follows(&home, &two_files(says), true).await;
        assert_eq!(paths(&found), [RECORD, PLANNER, WEB], "{says}");
        assert_eq!(found[WEB], says.as_bytes());
    }
}

/// What a release ships of the soul and the rules is held once it stands or
/// is offered beside what their person wrote.
#[tokio::test]
async fn a_release_is_held_beside_what_its_person_changed() {
    let home = home(Scripted::default());
    follows(&home, &Release::of("v1"), true).await;
    writes(&home, |rows| changes_rules(rows, "Mine.")).await;
    follows(&home, &Release::of("v1"), false).await;
    follows(&home, &Release::of("v2"), true).await;
    let soul = Release::of("v2").with("aqua.md", b"---\ntitle: Aqua\n---\nAnother.");
    follows(&home, &soul, true).await;
    let rules = stands_at(&home, RULES).await;
    assert_eq!((rules.content.as_str(), rules.revision), ("Mine.", 2));
    assert_eq!(rules.offered.as_deref(), Some("The rules, v2."));
}

#[tokio::test]
async fn a_release_whose_transaction_does_not_commit_brings_nothing() {
    let home = home(Scripted::default());
    let release = Release::of("v1");
    let lacks = lacks(&home, &release).await.unwrap();
    let seeder = seeder(&home, release.read().unwrap());
    let seeding = seeder.stage(athanor_of(me()), lacks).await.unwrap();
    let undone = home.sanctum.store().write(Lane::Normal, move |tx| {
        let rows = tx.athanor(&arca::testkit::athanor(tx, athanor_of(me())));
        Crew::seed(&rows, seeding)?;
        assert!(stands(&rows, SOUL)?.is_some());
        let undone = prima::Reason::new("undone");
        Err::<(), _>(Refusal::new(prima::Class::Conflict, undone, "No."))
    });
    assert!(undone.await.is_err());
    let left = writes(&home, |rows| Ok(stands(rows, SOUL)?.is_some())).await;
    assert!(!left && packs(&home).await.is_empty());
}

/// The folder of a home that one release after another opens, gone when its
/// test is.
struct Place(PathBuf, Clock);

impl Drop for Place {
    fn drop(&mut self) {
        drop(std::fs::remove_dir_all(&self.0));
    }
}

/// What `me` may store: so much, or as this refuses.
struct Ceiling(Result<u64, Refusal>);

impl Quota for Ceiling {
    fn ceiling(&self, payer: AthanorId) -> BoxFuture<'_, Result<CapacityCeiling, Refusal>> {
        let ceiling = self.0.clone().map(CapacityCeiling::At);
        let is_mine = payer == athanor_of(me());
        let ceiling = if is_mine {
            ceiling
        } else {
            Ok(CapacityCeiling::Unlimited)
        };
        Box::pin(async { ceiling })
    }
}

impl Place {
    fn new() -> Self {
        static MADE: AtomicU64 = AtomicU64::new(0);
        let (process, made) = (std::process::id(), MADE.fetch_add(1, Ordering::Relaxed));
        let folder = Path::new(env!("CARGO_TARGET_TMPDIR"));
        Self(
            folder.join(format!("aqua-follow-{process}-{made}")),
            clock(),
        )
    }

    /// The home as `release` opens it, where each may store as `quota` says.
    fn opens(&self, release: &Release, quota: Arc<dyn Quota>) -> (Home, Arc<Ships>, LeaseKeeper) {
        let (ships, mut lease) = (Arc::new(Ships::default()), None);
        let given = Some(ships.clone() as Arc<dyn AthanorSeeder>);
        let open = |parts: Parts| {
            let opening = opening_in(&self.0, None, &parts.domains(), &self.1);
            let opening = opening.unwrap_or_else(|why| panic!("{why:?}"));
            lease = Some(opening.lease);
            Foundation::new(opening.store, opening.cap).open(parts.ports())
        };
        let home = home_seeded(Scripted::default(), Parts::default(), open, given);
        let blobs = home.sanctum.store().blobs(quota);
        let seeder = Seeder::new(blobs, release.read().unwrap());
        assert!(ships.0.set(seeder).is_ok());
        (home, ships, lease.unwrap())
    }

    /// Every row that a follow could write, and every blob there is.
    fn written(&self) -> Vec<Vec<Vec<(String, String)>>> {
        let sorted = |table| {
            let mut rows = read_by_hand(&self.0, &format!("SELECT * FROM {table}"));
            rows.sort();
            rows
        };
        ["aqua_crew", "aqua_crew_revisions", "blobs"]
            .map(sorted)
            .to_vec()
    }
}

/// What a home does as it opens: how many the release waits for the next
/// opening for, since their person has no room or the disk has none.
async fn opens_anew(home: &Home) -> Result<(usize, usize), Unfollowed> {
    let owed = home.sanctum.owes_follow().await?;
    let followed = home.aqua.brings(&owed).await?;
    Ok((followed.full, followed.unstored))
}

#[tokio::test]
async fn a_second_start_writes_no_blob_and_no_revision_and_a_newer_release_is_followed() {
    let (place, first) = (Place::new(), Release::of("v1"));
    let (home, ships, lease) = place.opens(&first, Arc::new(NoQuota));
    testing::resident(&home.sanctum, me()).await;
    // It was never given anything, and catches up.
    assert_eq!(opens_anew(&home).await, Ok((0, 0)));
    assert_eq!(ships.1.load(Ordering::Relaxed), 1);
    assert_eq!(packs(&home).await[WEB], b"v1");
    drop(home);
    lease.release().await.unwrap();

    let before = place.written();
    assert!(before.iter().all(|rows| !rows.is_empty()));
    for _ in 0..2 {
        let (home, ships, lease) = place.opens(&first, Arc::new(NoQuota));
        assert_eq!(opens_anew(&home).await, Ok((0, 0)));
        assert_eq!(ships.1.load(Ordering::Relaxed), 0);
        drop(home);
        lease.release().await.unwrap();
        assert_eq!(place.written(), before);
    }

    let (home, _, _lease) = place.opens(&Release::of("v2"), Arc::new(NoQuota));
    assert_eq!(opens_anew(&home).await, Ok((0, 0)));
    assert_eq!(packs(&home).await[WEB], b"v2");
    assert_eq!(stands_at(&home, SOUL).await.content, "The soul, v2.");
}

/// Whoever it cannot be brought to ends that opening, and catches up at the
/// next. Whoever is full keeps what they have and ends none.
#[tokio::test(start_paused = true)]
async fn an_athanor_that_is_given_up_on_shuts_the_opening_and_one_that_is_full_does_not() {
    let (place, first, next) = (Place::new(), Release::of("v1"), Release::of("v2"));
    let (home, _, lease) = place.opens(&first, Arc::new(NoQuota));
    let theirs = people().seated[1];
    for person in [me(), theirs] {
        testing::resident(&home.sanctum, person).await;
    }
    assert_eq!(opens_anew(&home).await, Ok((0, 0)));
    drop(home);
    lease.release().await.unwrap();

    let before = |place: &Place| {
        let mine = athanor_of(me());
        let sql = format!("SELECT * FROM aqua_crew_revisions WHERE athanor_id = '{mine}'");
        read_by_hand(&place.0, &sql)
    };
    let mine = before(&place);
    let (home, _, lease) = place.opens(&next, Arc::new(Ceiling(Ok(1))));
    assert_eq!(opens_anew(&home).await, Ok((1, 0)));
    assert_eq!(home.sanctum.store().parked().await, Ok(Vec::new()));
    assert_eq!(packs(&home).await[WEB], b"v1");
    drop(home);
    lease.release().await.unwrap();
    assert_eq!(before(&place), mine);

    let why = Refusal::new(Class::Unavailable, Reason::new("why"), "No.");
    let (home, _, lease) = place.opens(&next, Arc::new(Ceiling(Err(why.clone()))));
    let gave_up = Unfollowed::GaveUp {
        consumer: "aqua.fill",
        athanor: athanor_of(me()),
        why: Some(why),
    };
    assert_eq!(opens_anew(&home).await, Err(gave_up));
    let parked = home.sanctum.store().parked().await.unwrap();
    assert_eq!(parked.len(), 1);
    drop(home);
    lease.release().await.unwrap();

    // What was given up on then is not this opening's.
    let (home, _, _lease) = place.opens(&next, Arc::new(NoQuota));
    assert_eq!(opens_anew(&home).await, Ok((0, 0)));
    assert_eq!(home.sanctum.store().parked().await, Ok(parked));
    assert_eq!(packs(&home).await[WEB], b"v2");
}

/// What an athanor lacks of Aqua is read before anything is staged for it, and
/// why that cannot be told is why it is given up on.
#[tokio::test(start_paused = true)]
async fn an_athanor_whose_crew_does_not_read_is_given_up_on_for_that() {
    let place = Place::new();
    let (home, _, lease) = place.opens(&Release::of("v1"), Arc::new(NoQuota));
    testing::resident(&home.sanctum, me()).await;
    assert_eq!(opens_anew(&home).await, Ok((0, 0)));
    drop(home);
    lease.release().await.unwrap();
    let sql = "UPDATE aqua_crew_revisions SET size = -1 WHERE digest IS NOT NULL";
    arca::testkit::by_hand(&place.0, sql);
    let (home, ships, _lease) = place.opens(&Release::of("v2"), Arc::new(NoQuota));
    let gave_up = opens_anew(&home).await.unwrap_err();
    let Unfollowed::GaveUp { athanor, why, .. } = &gave_up else {
        panic!("{gave_up}")
    };
    let why = why.as_ref().map(|why| (why.class, why.reason.as_str()));
    let corrupt = Some((Class::Corrupt, "store_corrupt"));
    assert_eq!((*athanor, why), (athanor_of(me()), corrupt));
    assert_eq!(ships.1.load(Ordering::Relaxed), 0);
}

/// It is given up on as it asks for bytes the last time. That is no failure,
/// and what it failed by before is what is told, whether or not something else
/// went wrong first.
#[tokio::test(start_paused = true)]
async fn one_that_is_given_up_on_as_it_asks_is_told_of_by_why_nothing_was_staged() {
    let why = Refusal::new(Class::Unavailable, Reason::new("why"), "No.");
    for unread in [0, 1] {
        let place = Place::new();
        let release = Release::of("v1");
        let (home, ships, _lease) = place.opens(&release, Arc::new(Ceiling(Err(why.clone()))));
        testing::resident(&home.sanctum, me()).await;
        ships.2.store(unread, Ordering::Relaxed);
        let gave_up = Unfollowed::GaveUp {
            consumer: "aqua.fill",
            athanor: athanor_of(me()),
            why: Some(why.clone()),
        };
        assert_eq!(opens_anew(&home).await, Err(gave_up), "{unread}");
        // It asked for them every other time.
        assert_eq!(ships.1.load(Ordering::Relaxed), 5 - unread, "{unread}");
    }
}

/// The six bytes that `Release::of` ships of files are all a person may store
/// but one: what a release changes costs them what is new of it, and what it
/// leaves as it was or drops costs them nothing.
#[tokio::test]
async fn a_release_costs_a_person_the_bytes_that_are_new_and_no_others() {
    let place = Place::new();
    let planner = format!("scrolls/{PLANNER}");
    let soul = b"---\ntitle: Aqua\n---\nAnother.";
    let steps = [
        // It drops a scroll.
        (no_web("v1"), 0, vec![RECORD, PLANNER]),
        // The soul alone is another.
        (no_web("v1").with("aqua.md", soul), 0, vec![RECORD, PLANNER]),
        // The scroll is back as it was.
        (Release::of("v1"), 0, vec![RECORD, PLANNER, WEB]),
        // One file is another, of the one byte there is room for. The older
        // one is kept beside it.
        (
            Release::of("v1").with(&planner, b"x"),
            0,
            vec![RECORD, PLANNER, WEB],
        ),
        // There is no room for the next, and the scroll it drops stays too.
        (
            no_web("v1").with(&planner, b"y"),
            1,
            vec![RECORD, PLANNER, WEB],
        ),
    ];
    let (home, _, lease) = place.opens(&Release::of("v1"), Arc::new(NoQuota));
    testing::resident(&home.sanctum, me()).await;
    assert_eq!(opens_anew(&home).await, Ok((0, 0)));
    drop(home);
    lease.release().await.unwrap();
    let stored = "SELECT sum(size) FROM blobs WHERE state = 'live'";
    assert_eq!(read_by_hand(&place.0, stored)[0][0].1, "6");
    for (nth, (release, full, finds)) in steps.into_iter().enumerate() {
        let (home, _, lease) = place.opens(&release, Arc::new(Ceiling(Ok(7))));
        assert_eq!(opens_anew(&home).await, Ok((full, 0)), "{nth}");
        assert_eq!(paths(&packs(&home).await), finds, "{nth}");
        assert_eq!(home.sanctum.store().parked().await, Ok(Vec::new()), "{nth}");
        drop(home);
        lease.release().await.unwrap();
    }
}

/// With a byte more free than is kept so, the home takes on more, and has no
/// room for what a release ships. It opens as it is, however often, and is
/// brought the release once there is room.
#[tokio::test(start_paused = true)]
async fn a_disk_with_no_room_for_a_release_shuts_no_home() {
    let place = Place::new();
    let (home, _, lease) = place.opens(&Release::of("v1"), Arc::new(NoQuota));
    testing::resident(&home.sanctum, me()).await;
    assert_eq!(opens_anew(&home).await, Ok((0, 0)));
    drop(home);
    lease.release().await.unwrap();
    for (free, unstored, finds) in [
        (MARK + 1, 1, b"v1"),
        (MARK + 1, 1, b"v1"),
        (1 << 40, 0, b"v2"),
    ] {
        let (home, ships, lease) = place.opens(&Release::of("v2"), Arc::new(NoQuota));
        place.1.leave_free(free);
        assert_eq!(opens_anew(&home).await, Ok((0, unstored)));
        assert_eq!(ships.1.load(Ordering::Relaxed), 1);
        assert_eq!(home.sanctum.store().parked().await, Ok(Vec::new()));
        assert_eq!(packs(&home).await[WEB], finds);
        place.1.leave_free(1 << 40);
        drop(home);
        lease.release().await.unwrap();
    }
}

/// What each revision of `name` says of its tools: the text its row has, or
/// none where nobody said.
fn said_of_tools(place: &Place, name: &str) -> Vec<Option<String>> {
    let sql = format!(
        "SELECT coalesce(tools, 'nobody said') FROM aqua_crew_revisions \
         WHERE name = '{name}' ORDER BY revision"
    );
    let said = read_by_hand(&place.0, &sql).into_iter();
    let said = said.map(|mut row| row.remove(0).1);
    said.map(|tools| (tools != "nobody said").then_some(tools))
        .collect()
}

/// What somebody of the crew may use is what a release says for as long as
/// their person says nothing of it, whatever else they change. Once they said
/// so it is that, and nothing at all is one thing they may say.
#[tokio::test]
async fn what_nobody_said_of_a_member_s_tools_stays_unsaid() {
    const CORE: [&str; 7] = [
        "run.start",
        "file.read",
        "file.list",
        "memory.recall",
        "note.list",
        "note.add",
        "card.list",
    ];
    let place = Place::new();
    let (home, _, lease) = place.opens(&Release::of("v1"), Arc::new(NoQuota));
    testing::resident(&home.sanctum, me()).await;
    let model = json!({ "model": { "reagent": "r:local.openrouter:2.0.4", "model": "m-1" } });
    let of_aqua = writes(&home, |rows| Crew::who(rows, None)).await.tools;
    assert!(of_aqua.len() > CORE.len());
    for (name, first, unsaid) in [
        (SOUL, json!({ "text": "Mine." }), of_aqua),
        (
            "ada",
            json!({ "text": "Ada." }),
            CORE.map(str::to_owned).into(),
        ),
    ] {
        let sets = async |mut args: serde_json::Value| {
            args["name"] = name.into();
            let args: CrewSetArgs = serde_json::from_value(args).unwrap();
            let set = writes(&home, move |rows| Crew::set(rows, &args)).await;
            let CrewSetAnswer::Set { member } = set else {
                panic!("nobody else changes it")
            };
            member.tools
        };
        for args in [
            first,
            json!({ "text": "Another." }),
            json!({ "brain": model }),
            json!({ "retired": false }),
        ] {
            assert_eq!(sets(args).await, unsaid, "{name}");
        }
        // Nothing at all, and that is kept as well as anything.
        for args in [
            json!({ "tools": [] }),
            json!({ "text": "A third." }),
            json!({ "brain": model }),
        ] {
            assert_eq!(sets(args).await, [""; 0], "{name}");
        }
        assert_eq!(sets(json!({ "tools": ["note.add"] })).await, ["note.add"]);
        assert_eq!(sets(json!({ "text": "A fourth." })).await, ["note.add"]);
        let nothing = || Some("[]".to_owned());
        let one = || Some(r#"["note.add"]"#.to_owned());
        assert_eq!(
            said_of_tools(&place, name),
            [
                [None, None, None, None].as_slice(),
                &[nothing(), nothing(), nothing(), one(), one()]
            ]
            .concat(),
            "{name}"
        );
    }
    drop(home);
    lease.release().await.unwrap();
}
