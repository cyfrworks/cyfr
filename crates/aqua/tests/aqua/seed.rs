// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the release ships of Aqua, brought to an athanor as it is made, and
//! what becomes of it at the next release.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};

use aqua::consumers::AthanorSeeder;
use aqua::ops::{CrewHandlers, CrewSet, CrewSetAnswer};
use aqua::ports::Packs;
use aqua::seed::{Seeder, Shipped};
use aqua::testkit::{Stands, changes_file, changes_rules, stands};
use aqua::{Crew, RULES, SOUL, SeedFile, Seeding};
use arca::{AthanorTx, Lane};
use opus::PackSource as _;
use opus::testkit::Scripted;
use prima::digest::Digest;
use prima::task::BoxFuture;
use prima::{AthanorId, Refusal, ScopeId};
use sanctum::testing::{self, AllowGate, NoQuota, Parts, athanor_of, people, person};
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
    let seeding = seeder.stage(athanor_of(me())).await.unwrap().unwrap();
    writes(home, move |rows| Crew::seed(rows, seeding)).await;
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

/// Brings the release that is shipped to a home that is made after it.
#[derive(Default)]
struct Ships(OnceLock<Seeder>);

impl AthanorSeeder for Ships {
    fn stage(&self, athanor: AthanorId) -> BoxFuture<'_, Result<Option<Seeding>, Refusal>> {
        self.0.get().expect("the home is made").stage(athanor)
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
    let seeding = seeder(&home, shipped.clone()).stage(athanor_of(me())).await;
    let seeding = seeding.unwrap().unwrap();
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
    let blobs = home.sanctum.store().blobs(Arc::new(NoQuota));
    let charge = blobs.charge(athanor_of(me()), 5).await.unwrap();
    let staged = blobs.stage(
        ScopeId::Athanor(athanor_of(me())),
        &charge,
        b"Mine.".to_vec(),
    );
    let file = SeedFile {
        path: WEB.to_owned(),
        staged: staged.await.unwrap(),
        charge,
    };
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

#[tokio::test]
async fn a_release_whose_transaction_does_not_commit_brings_nothing() {
    let home = home(Scripted::default());
    let seeder = seeder(&home, Release::of("v1").read().unwrap());
    let seeding = seeder.stage(athanor_of(me())).await.unwrap().unwrap();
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
