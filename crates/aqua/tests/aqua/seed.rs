// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the release ships of Aqua, brought to an athanor as it is made, and
//! what becomes of it at the next release.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use aqua::ops::crew::{Brain, Whole};
use aqua::ops::{
    CrewHandlers, CrewInspect, CrewInspectAnswer, CrewSet, CrewSetAnswer, CrewSetArgs,
};
use aqua::seed::Shipped;
use aqua::testkit::{Stands, keeps_file, older, stands};
use aqua::{Crew, RULES, SOUL};
use arca::testkit::{Clock, by_hand, clock, opening_in, read_by_hand};
use arca::{AthanorTx, BlobRef, DomainSpec, Lane, LeaseKeeper};
use opus::testkit::Scripted;
use prima::{Class, Refusal, ScopeId};
use sanctum::testing::{self, AllowGate, NoQuota, Parts, Rights, athanor_of, people, person};
use sanctum::{Foundation, Unfollowed};
use serde_json::json;

use super::assistant::{admitted, hears, owes};
use super::turns::{Home, home, home_seeded, me, raw};

fn seed_folder() -> PathBuf {
    compendium::testkit::seed_folder()
}

/// A seed folder of a test's own.
pub(super) struct Release(PathBuf);

impl Release {
    /// One of a soul and rules, each of which says `says`.
    pub(super) fn of(says: &str) -> Self {
        static MADE: AtomicU64 = AtomicU64::new(0);
        let (process, made) = (std::process::id(), MADE.fetch_add(1, Ordering::Relaxed));
        let root = std::env::temp_dir().join(format!("cyfr-aqua-seed-{process}-{made}"));
        let release = Self(root);
        std::fs::create_dir_all(release.at("")).unwrap();
        let soul = format!("---\ntitle: Aqua\ntools:\n  - crew.ask\n---\n\nThe soul, {says}.\n");
        release.puts("aqua.md", soul.as_bytes());
        release.puts("rules.md", format!("The rules, {says}.\n").as_bytes());
        release
    }

    fn at(&self, path: &str) -> PathBuf {
        self.0.join("aqua").join(path)
    }

    fn puts(&self, path: &str, bytes: &[u8]) {
        std::fs::write(self.at(path), bytes).unwrap();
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

/// Brings `me` what `release` ships, as `aqua.fill` does for a new athanor
/// and a home does that opens with a newer release.
async fn brings(home: &Home, release: &Release) {
    let shipped = release.read().unwrap();
    writes(home, move |rows| Crew::seed(rows, &shipped)).await;
}

async fn stands_at(home: &Home, name: &str) -> Stands {
    let name = name.to_owned();
    writes(home, move |rows| stands(rows, &name)).await.unwrap()
}

/// `text` as a release brought it, at `revision`.
fn as_shipped(revision: u64, text: &str) -> Stands {
    Stands {
        revision,
        content: text.to_owned(),
        is_shipped: true,
        offered: None,
    }
}

#[test]
fn the_release_s_soul_and_rules_are_read() {
    let shipped = Shipped::read(&seed_folder()).unwrap();
    // What the soul says, and none of the settings that stand before it.
    assert!(shipped.soul().starts_with("# Aqua\n\nYou are Aqua, "));
    let file = std::fs::read_to_string(seed_folder().join("aqua/aqua.md")).unwrap();
    assert!(file.trim_end().ends_with(shipped.soul()));
    let rules = std::fs::read_to_string(seed_folder().join("aqua/rules.md")).unwrap();
    assert_eq!(shipped.rules(), rules.trim_end());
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
    for missing in ["aqua.md", "rules.md"] {
        unreadable(missing, &|it| std::fs::remove_file(it.at(missing)).unwrap());
    }
    unreadable("no settings", &|it| it.puts("aqua.md", b"You are Aqua."));
    unreadable("settings without an end", &|it| {
        it.puts("aqua.md", b"---\ntitle: Aqua\nYou are Aqua.");
    });
    for nothing in ["", " \n\t\n", "\u{a0}", "\u{2003}\n", "\u{3000}"] {
        unreadable(&format!("a soul of {nothing:?}"), &|it| {
            let soul = format!("---\ntitle: Aqua\n---\n{nothing}");
            it.puts("aqua.md", soul.as_bytes());
        });
        unreadable(&format!("rules of {nothing:?}"), &|it| {
            it.puts("rules.md", nothing.as_bytes());
        });
    }
    unreadable("no text", &|it| it.puts("rules.md", &[0xff]));
    for large in ["aqua.md", "rules.md"] {
        let release = Release::of("v1");
        release.puts(large, &[b'x'; 16 * 1024 + 1]);
        assert_eq!(reason(&release).as_str(), "aqua_seed_too_large", "{large}");
    }
}

/// A link brings nothing from outside of the release.
#[cfg(unix)]
#[test]
fn nothing_outside_of_the_release_is_read() {
    use std::os::unix::fs::symlink;

    let outside = Release::of("outside");
    for linked in ["aqua.md", "rules.md", ""] {
        let release = Release::of("v1");
        let at = release.0.join("aqua").join(linked);
        let at = at.components().collect::<PathBuf>();
        if at.is_dir() {
            std::fs::remove_dir_all(&at).unwrap();
        } else {
            std::fs::remove_file(&at).unwrap();
        }
        symlink(outside.at(linked), &at).unwrap();
        let why = release.read().map(drop).unwrap_err();
        assert_eq!(why.reason.as_str(), "aqua_seed_unreadable", "{linked}");
    }
}

/// A face is chosen of what the release ships, and judged by the home as it
/// is written: a name or a colour that is none of the set's is refused, and
/// so is a slot that is filled twice. It is the member's whole face from
/// then on, a revision of its own, and is given back to the name by leaving
/// it out. A person's Aqua has its own, and a home that ships nothing has
/// none to choose.
#[tokio::test]
async fn a_face_is_chosen_of_what_the_release_ships_and_judged_as_it_is_written() {
    use aqua::ops::{CrewHandlers, CrewInspect, CrewList, CrewSet};
    let shipped = Shipped::read(&seed_folder()).unwrap();
    let faces = shipped.faces();
    assert!(faces.has_palette("chestnut") && faces.has_part("hat", "rune-halo"));
    assert!(faces.has_glow("sky") && faces.has_swatch("wine"));
    assert!(!faces.has_part("hat", "capybara") && !faces.has_part("hats", "rune-halo"));
    assert!(!faces.has_glow("#55d5ef") && !faces.has_swatch("sky"));
    let open = |parts| AllowGate::default().sanctum(parts);
    let home = home_seeded(Scripted::default(), Parts::default(), open, Some(shipped));
    testing::resident(&home.sanctum, me()).await;
    let sets = |key: &'static str, args: serde_json::Value| {
        let (aqua, home) = (home.aqua.clone(), &home);
        async move {
            let call = admitted::<CrewSet>(home, me(), key, &args).await;
            CrewHandlers::set(&*aqua, call).await
        }
    };
    let ada = |seen: u64, avatar: Option<serde_json::Value>| {
        let mut args = json!({ "name": "ada", "seen": seen, "text": "You are Ada." });
        if let Some(avatar) = avatar {
            args["avatar"] = avatar;
        }
        args
    };
    // It is kept in the order of the set's slots, in whichever it came.
    let sent = json!({
        "palette": "chestnut", "glow": "sky",
        "worn": [{ "slot": "hat", "part": "rune-halo", "main": "wine" }, { "slot": "eyes", "part": "wink" }],
    });
    let hers = json!({
        "palette": "chestnut", "glow": "sky",
        "worn": [{ "slot": "eyes", "part": "wink" }, { "slot": "hat", "part": "rune-halo", "main": "wine" }],
    });
    let set = sets("f1", ada(0, Some(sent))).await.unwrap();
    assert_eq!(set, aqua::ops::CrewSetAnswer::Set { revision: 1 });
    let listed = || async {
        let call = admitted::<CrewList>(&home, me(), "l", &json!({})).await;
        let aqua::ops::CrewListAnswer::Crew { members, .. } =
            CrewHandlers::list(&*home.aqua, call).await.unwrap();
        members.into_iter().map(|it| json!(it)).collect::<Vec<_>>()
    };
    let members = listed().await;
    assert_eq!(members[1]["avatar"], hers);
    assert_eq!(members[0].get("avatar"), None, "their Aqua has its own");
    let call = admitted::<CrewInspect>(&home, me(), "i", &json!({ "name": "ada" })).await;
    let whole = json!(CrewHandlers::inspect(&*home.aqua, call).await.unwrap());
    assert_eq!(whole["crew"]["crew"]["avatar"], hers);
    // The same face again is no revision, and another is one.
    let same = sets("f2", ada(1, Some(hers.clone()))).await.unwrap();
    assert_eq!(same, aqua::ops::CrewSetAnswer::Set { revision: 1 });
    let bare = sets("f3", ada(1, Some(json!({})))).await.unwrap();
    assert_eq!(bare, aqua::ops::CrewSetAnswer::Set { revision: 2 });
    assert_eq!(listed().await[1]["avatar"], json!({}));
    // What is none of the set's is refused, and nothing is written.
    for (nth, bad) in [
        json!({ "palette": "tartan" }),
        json!({ "glow": "wine" }),
        json!({ "glow": "#55d5ef" }),
        json!({ "worn": [{ "slot": "hat", "part": "../../aqua" }] }),
        json!({ "worn": [{ "slot": "nowhere", "part": "rune-halo" }] }),
        json!({ "worn": [{ "slot": "hat", "part": "rune-halo", "accent": "sky" }] }),
        json!({ "worn": [{ "slot": "hat", "part": "rune-halo" }, { "slot": "hat", "part": "glowcap" }] }),
    ]
    .into_iter()
    .enumerate()
    {
        let key: &'static str = ["b0", "b1", "b2", "b3", "b4", "b5", "b6"][nth];
        let refused = sets(key, ada(2, Some(bad.clone()))).await.unwrap_err();
        assert_eq!(refused.reason.as_str(), "crew_face_unknown", "{bad}");
    }
    let own = json!({ "name": "aqua", "seen": 0, "avatar": hers });
    let refused = sets("o", own).await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "crew_face_not_chosen");
    // Left out, the face is by the name again.
    let over = sets("f4", ada(2, None)).await.unwrap();
    assert_eq!(over, aqua::ops::CrewSetAnswer::Set { revision: 3 });
    assert_eq!(listed().await[1].get("avatar"), None);

    // What a face names that a release has no more stops nothing: it stands
    // as it stood through any other change, a slot at a time. What is
    // changed is judged, and what is gone is taken off by leaving it out.
    let old = json!({
        "palette": "tartan", "glow": "neon",
        "worn": [{ "slot": "eyes", "part": "wink" }, { "slot": "hat", "part": "top-hat", "main": "puce" }],
    });
    // A release before this one had them, and kept the face then.
    let before = aqua::seed::Faces::of(
        &["tartan"],
        &["neon"],
        &["puce"],
        &[("eyes", &["wink"]), ("hat", &["top-hat"])],
    );
    let args: CrewSetArgs = serde_json::from_value(ada(3, Some(old.clone()))).unwrap();
    let kept = writes(&home, move |rows| {
        Crew::set(rows, &args, Some(&before), |_| Ok(None))
    });
    assert_eq!(kept.await, CrewSetAnswer::Set { revision: 4 });
    let mut told = ada(4, Some(old.clone()));
    told["text"] = json!("You are Ada, retired.");
    told["retired"] = json!(true);
    let kept = sets("g1", told).await.unwrap();
    assert_eq!(kept, aqua::ops::CrewSetAnswer::Set { revision: 5 });
    let mut next = old.clone();
    next["worn"][0]["part"] = json!("happy");
    next["palette"] = json!("chestnut");
    let mut args = ada(5, Some(next.clone()));
    (args["text"], args["retired"]) = (json!("You are Ada, retired."), json!(true));
    let changed = sets("g2", args.clone()).await.unwrap();
    assert_eq!(changed, aqua::ops::CrewSetAnswer::Set { revision: 6 });
    // A colour of a part that is gone is not had for another part.
    let mut other = next.clone();
    other["worn"][1]["part"] = json!("rune-halo");
    args["seen"] = json!(6);
    args["avatar"] = other;
    let refused = sets("g3", args.clone()).await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "crew_face_unknown");
    next["worn"] = json!([{ "slot": "eyes", "part": "happy" }]);
    args["avatar"] = next.clone();
    let off = sets("g4", args).await.unwrap();
    assert_eq!(off, aqua::ops::CrewSetAnswer::Set { revision: 7 });
    assert_eq!(listed().await[1]["avatar"], next);

    // A home that ships nothing has no part and no colour to choose.
    let none = super::turns::home(Scripted::default());
    let named = json!({ "palette": "chestnut" });
    let call = admitted::<CrewSet>(&none, me(), "n", &ada(0, Some(named))).await;
    let refused = CrewHandlers::set(&*none.aqua, call).await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "crew_face_unknown");
}

#[tokio::test]
async fn a_new_athanor_is_given_what_the_release_ships_of_aqua() {
    let shipped = Shipped::read(&seed_folder()).unwrap();
    let open = |parts| AllowGate::default().sanctum(parts);
    let given = Some(shipped.clone());
    let home = home_seeded(Scripted::default(), Parts::default(), open, given);
    testing::resident(&home.sanctum, me()).await;
    let made = sanctum::AthanorMade { person: me() };
    owes(&home, sanctum::ATHANOR_MADE, me().to_string(), json!(made)).await;
    hears(&home, "aqua.fill").await;
    for (name, text) in [(SOUL, shipped.soul()), (RULES, shipped.rules())] {
        assert_eq!(stands_at(&home, name).await, as_shipped(1, text));
    }
    // Their Aqua is told it, the rules with it, and offers what a person's
    // Aqua may use here.
    let who = writes(&home, |rows| Crew::who(rows, None)).await;
    assert!(who.text.starts_with(shipped.soul()) && who.text.ends_with(shipped.rules()));
    assert!(who.tools.contains(&"run.start".to_owned()));
    // Nobody else's is.
    let theirs = home.sanctum.store().read(|tx| {
        let grant = arca::testkit::athanor(tx, athanor_of(people().seated[1]));
        stands(&tx.athanor(&grant), SOUL)
    });
    assert_eq!(theirs.await.unwrap(), None);
}

#[tokio::test]
async fn what_a_person_changed_is_kept_and_what_is_beside_it_follows_the_release() {
    let home = home(Scripted::default());
    brings(&home, &Release::of("v1")).await;
    // They change the soul, and leave the rules for now.
    let mine = json!({ "name": SOUL, "seen": 1, "text": "Mine." });
    let call = home.sanctum.gate();
    let call = call.admit::<CrewSet>(&person(me()), raw(&mine, "s1")).await;
    let set = CrewHandlers::set(&*home.aqua, call.unwrap()).await;
    assert!(matches!(set, Ok(CrewSetAnswer::Set { .. })));

    let mine = |offered: String| Stands {
        revision: 2,
        content: "Mine.".to_owned(),
        is_shipped: false,
        offered: Some(offered),
    };
    // Each release after it offers its own beside theirs, once.
    for (nth, says) in [(2, "v2"), (2, "v2"), (3, "v3")] {
        brings(&home, &Release::of(says)).await;
        let soul = mine(format!("The soul, {says}."));
        assert_eq!(stands_at(&home, SOUL).await, soul);
        let rules = as_shipped(nth, &format!("The rules, {says}."));
        assert_eq!(stands_at(&home, RULES).await, rules);
    }
    // They change those as well, and only the next release is beside them.
    let kind = json!({ "name": RULES, "seen": 3, "text": "Be kind." });
    let kind: CrewSetArgs = serde_json::from_value(kind).unwrap();
    writes(&home, move |rows| {
        Crew::set(rows, &kind, None, |_| Ok(None))
    })
    .await;
    brings(&home, &Release::of("v3")).await;
    let rules = stands_at(&home, RULES).await;
    assert_eq!((&*rules.content, rules.offered), ("Be kind.", None));
    brings(&home, &Release::of("v4")).await;
    let rules = stands_at(&home, RULES).await;
    assert_eq!(rules.content, "Be kind.");
    assert_eq!(rules.offered.as_deref(), Some("The rules, v4."));
}

#[tokio::test]
async fn a_release_whose_transaction_does_not_commit_brings_nothing() {
    let home = home(Scripted::default());
    let shipped = Release::of("v1").read().unwrap();
    let undone = home.sanctum.store().write(Lane::Normal, move |tx| {
        let rows = tx.athanor(&arca::testkit::athanor(tx, athanor_of(me())));
        Crew::seed(&rows, &shipped)?;
        assert!(stands(&rows, SOUL)?.is_some());
        let undone = prima::Reason::new("undone");
        Err::<(), _>(Refusal::new(Class::Conflict, undone, "No."))
    });
    assert!(undone.await.is_err());
    assert_eq!(writes(&home, |rows| stands(rows, SOUL)).await, None);
}

/// The folder of a home that one release after another opens, gone when its
/// test is.
pub(super) struct Place(pub(super) PathBuf, Clock, Rights);

impl Drop for Place {
    fn drop(&mut self) {
        drop(std::fs::remove_dir_all(&self.0));
    }
}

impl Place {
    pub(super) fn new() -> Self {
        static MADE: AtomicU64 = AtomicU64::new(0);
        let (process, made) = (std::process::id(), MADE.fetch_add(1, Ordering::Relaxed));
        let folder = Path::new(env!("CARGO_TARGET_TMPDIR"));
        Self(
            folder.join(format!("aqua-follow-{process}-{made}")),
            clock(),
            Rights::default(),
        )
    }

    /// The home as `release` opens it.
    fn opens(&self, release: &Release) -> (Home, LeaseKeeper) {
        self.opens_with(aqua::DOMAIN, release)
    }

    /// The same, whose tables of Aqua's are those `domain` declares.
    fn opens_with(&self, domain: DomainSpec, release: &Release) -> (Home, LeaseKeeper) {
        self.opens_of(Parts::default(), domain, release)
    }

    /// The same, of `parts`.
    pub(super) fn opens_of(
        &self,
        parts: Parts,
        domain: DomainSpec,
        release: &Release,
    ) -> (Home, LeaseKeeper) {
        let mut lease = None;
        let open = |parts: Parts| {
            let mut domains = parts.domains();
            for of in &mut domains {
                if of.prefix == domain.prefix {
                    *of = domain;
                }
            }
            let opening = opening_in(&self.0, None, &domains, &self.1);
            let opening = opening.unwrap_or_else(|why| panic!("{why:?}"));
            lease = Some(opening.lease);
            let gate = AllowGate {
                rights: self.2.clone(),
                ..AllowGate::default()
            };
            gate.over(Foundation::new(opening.store, opening.cap), parts)
        };
        let shipped = Some(release.read().unwrap());
        let home = home_seeded(Scripted::default(), parts, open, shipped);
        (home, lease.unwrap())
    }

    /// What `sql` answers, each row's columns as one.
    fn says(&self, sql: &str) -> Vec<String> {
        let rows = read_by_hand(&self.0, sql).into_iter();
        let row = |row: Vec<(String, String)>| {
            let columns = row.into_iter().map(|(_, value)| value);
            columns.collect::<Vec<_>>().join("|")
        };
        rows.map(row).collect()
    }

    /// Every row that a follow could write, and every blob there is.
    fn written(&self) -> Vec<Vec<String>> {
        ["aqua_crew", "aqua_crew_revisions", "blobs"]
            .map(|table| self.says(&format!("SELECT * FROM {table} ORDER BY 1, 2, 3")))
            .to_vec()
    }
}

/// What a home does as it opens: in how many athanors the release is followed.
async fn opens_anew(home: &Home) -> Result<usize, Unfollowed> {
    let owed = home.sanctum.owes_follow().await?;
    let followed = home.aqua.brings(&owed).await?;
    assert!(!followed.is_short(), "{followed}");
    Ok(followed.brought)
}

#[tokio::test]
async fn a_second_start_writes_no_revision_and_a_newer_release_is_followed() {
    let (place, first) = (Place::new(), Release::of("v1"));
    let (home, lease) = place.opens(&first);
    testing::resident(&home.sanctum, me()).await;
    // It was never given anything, and catches up.
    assert_eq!(opens_anew(&home).await, Ok(1));
    assert_eq!(stands_at(&home, SOUL).await, as_shipped(1, "The soul, v1."));
    drop(home);
    lease.release().await.unwrap();

    let before = place.written();
    // It is told in words, and stores no bytes.
    assert_eq!(before.iter().map(Vec::len).collect::<Vec<_>>(), [2, 2, 0]);
    for _ in 0..2 {
        let (home, lease) = place.opens(&first);
        assert_eq!(opens_anew(&home).await, Ok(1));
        drop(home);
        lease.release().await.unwrap();
        assert_eq!(place.written(), before);
    }

    let (home, _lease) = place.opens(&Release::of("v2"));
    assert_eq!(opens_anew(&home).await, Ok(1));
    assert_eq!(stands_at(&home, SOUL).await, as_shipped(2, "The soul, v2."));
}

/// Why what an athanor has does not read is why it is given up on, and that
/// ends the opening. The next one is not held to it.
#[tokio::test(start_paused = true)]
async fn an_athanor_whose_crew_does_not_read_is_given_up_on_for_that() {
    let place = Place::new();
    let (home, lease) = place.opens(&Release::of("v1"));
    testing::resident(&home.sanctum, me()).await;
    assert_eq!(opens_anew(&home).await, Ok(1));
    drop(home);
    lease.release().await.unwrap();
    let turns = |sign: &str| {
        for table in ["aqua_crew", "aqua_crew_revisions"] {
            let sql = format!("UPDATE {table} SET revision = {sign}1 WHERE name = 'rules'");
            by_hand(&place.0, &sql);
        }
    };
    turns("-");
    let (home, lease) = place.opens(&Release::of("v2"));
    let gave_up = opens_anew(&home).await.unwrap_err();
    let Unfollowed::GaveUp {
        consumer,
        athanor,
        why,
    } = &gave_up
    else {
        panic!("{gave_up}")
    };
    let why = why.as_ref().map(|why| (why.class, why.reason.as_str()));
    let corrupt = Some((Class::Corrupt, "store_corrupt"));
    assert_eq!(
        (*consumer, *athanor, why),
        ("aqua.fill", athanor_of(me()), corrupt)
    );
    let parked = home.sanctum.store().parked().await.unwrap();
    assert_eq!(parked.len(), 1);
    drop(home);
    lease.release().await.unwrap();

    turns("");
    let (home, _lease) = place.opens(&Release::of("v2"));
    assert_eq!(opens_anew(&home).await, Ok(1));
    assert_eq!(home.sanctum.store().parked().await, Ok(parked));
    assert_eq!(stands_at(&home, RULES).await.content, "The rules, v2.");
}

/// What `me` changes of `name`, on what it is now, as they are answered.
async fn changes(home: &Home, name: &str, mut args: serde_json::Value) -> Whole {
    args["name"] = name.into();
    let stands = looks_at(home, name).await;
    args["seen"] = stands.as_ref().map_or(0, |it| it.revision).into();
    args["release"] = stands.map_or(0, |it| it.release.revision).into();
    let gate = home.sanctum.gate();
    let caller = person(me());
    let call = gate.admit::<CrewSet>(&caller, raw(&args, "s")).await;
    let set = CrewHandlers::set(&*home.aqua, call.unwrap()).await;
    assert!(matches!(set, Ok(CrewSetAnswer::Set { .. })), "{args}");
    looks_at(home, name).await.unwrap()
}

/// `name` whole, as `me` looks at it, if it is there.
async fn looks_at(home: &Home, name: &str) -> Option<Whole> {
    let caller = person(me());
    let args = json!({ "name": name });
    let gate = home.sanctum.gate();
    let call = gate.admit::<CrewInspect>(&caller, raw(&args, "i")).await;
    let looked = CrewHandlers::inspect(&*home.aqua, call.unwrap()).await;
    looked.ok().map(|CrewInspectAnswer::Crew { crew }| crew)
}

/// Whoever changes a sentence of their Aqua has chosen no model by it, and
/// whoever chooses a model has chosen no words: what nobody chose is left out
/// of what they look at, and follows the next release. To say what is so
/// already changes nothing.
#[tokio::test]
async fn what_a_person_did_not_choose_stays_with_the_release_whatever_else_they_change() {
    let model = json!({ "model": { "reagent": "r:local.openrouter", "model": "m-1" } });
    let home = home(Scripted::default());
    let aqua = changes(&home, SOUL, json!({})).await;
    assert_eq!((aqua.revision, &aqua.text, &aqua.brain), (0, &None, &None));

    brings(&home, &Release::of("v1")).await;
    assert_eq!(changes(&home, SOUL, json!({})).await.revision, 1);
    let aqua = changes(&home, SOUL, json!({ "text": "Mine." })).await;
    assert_eq!((aqua.revision, aqua.text.as_deref()), (2, Some("Mine.")));
    assert_eq!((aqua.tools, aqua.brain), (None, None));

    let aqua = changes(&home, SOUL, json!({ "brain": model })).await;
    assert_eq!((aqua.revision, &aqua.text), (3, &None));
    brings(&home, &Release::of("v2")).await;
    let after = looks_at(&home, SOUL).await.unwrap();
    assert_eq!((&after.text, &after.brain), (&None, &aqua.brain));
    assert_eq!(after.release.text.as_deref(), Some("The soul, v2."));
    let who = writes(&home, |rows| Crew::who(rows, None)).await;
    assert!(who.text.starts_with("The soul, v2."), "{}", who.text);
    assert_eq!(Some(who.brain), aqua.brain);
}

/// Whoever changed their Aqua's words, or the rules, is shown what a release
/// has for it since, until they have none of their own. With all of it left
/// out it is as it came, and follows the next release from there.
#[tokio::test]
async fn a_person_sees_what_a_release_offers_and_has_it_back_as_it_came() {
    for (name, of) in [(SOUL, "soul"), (RULES, "rules")] {
        let home = home(Scripted::default());
        let ships = |release: &str| Some(format!("The {of}, {release}."));
        let stands = async || {
            let it = looks_at(&home, name).await.unwrap();
            (it.text, it.offered, it.release.text)
        };
        let mine = |text: &str| Some(text.to_owned());
        brings(&home, &Release::of("v1")).await;
        assert_eq!(stands().await, (None, false, ships("v1")));
        changes(&home, name, json!({ "text": "Mine." })).await;
        assert_eq!(stands().await, (mine("Mine."), false, ships("v1")));

        // The next one's is offered, whatever they change of their own.
        brings(&home, &Release::of("v2")).await;
        changes(&home, name, json!({ "text": "Mine too." })).await;
        assert_eq!(stands().await, (mine("Mine too."), true, ships("v2")));
        changes(&home, name, json!({})).await;
        assert_eq!(stands().await, (None, false, ships("v2")));
        assert!(stands_at(&home, name).await.is_shipped);
        brings(&home, &Release::of("v3")).await;
        assert_eq!(stands().await, (None, false, ships("v3")));
        assert_eq!(stands_at(&home, name).await.content, ships("v3").unwrap());
    }
}

/// The words a release brought are taken by whoever was shown them. Another
/// release came since, with others: nothing is changed, and those are shown.
/// The same goes for whoever has all of it back.
#[tokio::test]
async fn words_of_a_release_are_taken_as_they_were_shown_or_not_at_all() {
    for more in [json!({}), json!({ "tools": ["note.add"] })] {
        let home = home(Scripted::default());
        brings(&home, &Release::of("v1")).await;
        let mine = changes(&home, SOUL, json!({ "text": "Mine." })).await;
        brings(&home, &Release::of("v2")).await;
        let shown = looks_at(&home, SOUL).await.unwrap();
        brings(&home, &Release::of("v3")).await;
        let takes = async |release: Option<u64>| {
            let mut args = more.clone();
            (args["name"], args["seen"]) = (SOUL.into(), mine.revision.into());
            if let Some(release) = release {
                args["release"] = release.into();
            }
            let args: CrewSetArgs = serde_json::from_value(args).unwrap();
            writes(&home, move |rows| {
                Crew::set(rows, &args, None, |_| Ok(None))
            })
            .await
        };
        for old in [Some(shown.release.revision), None] {
            let answer = takes(old).await;
            assert_eq!(
                answer,
                CrewSetAnswer::Changed {
                    revision: mine.revision
                }
            );
        }
        let now = looks_at(&home, SOUL).await.unwrap();
        assert_eq!(now.text.as_deref(), Some("Mine."));
        assert_eq!(now.release.text.as_deref(), Some("The soul, v3."));
        let answer = takes(Some(now.release.revision)).await;
        assert!(matches!(answer, CrewSetAnswer::Set { .. }));
        let now = looks_at(&home, SOUL).await.unwrap();
        assert_eq!((now.text, now.offered), (None, false));
        assert_eq!(stands_at(&home, SOUL).await.content, "The soul, v3.");
    }
}

/// Whoever wants the words to stay as they are has them as their own, though
/// they read as the release's do. The next release is offered beside them.
#[tokio::test]
async fn words_that_were_chosen_to_stay_do_though_they_read_as_the_release_s() {
    for (name, of) in [(SOUL, "soul"), (RULES, "rules")] {
        let home = home(Scripted::default());
        let ships = |release: &str| Some(format!("The {of}, {release}."));
        brings(&home, &Release::of("v1")).await;
        let kept = changes(&home, name, json!({ "text": ships("v1") })).await;
        assert_eq!((&kept.text, kept.offered), (&ships("v1"), false));
        // Said again it makes no revision.
        let again = changes(&home, name, json!({ "text": ships("v1") })).await;
        assert_eq!(again.revision, kept.revision);
        brings(&home, &Release::of("v2")).await;
        let now = looks_at(&home, name).await.unwrap();
        assert_eq!((now.text, now.offered), (ships("v1"), true));
        assert_eq!(now.release.text, ships("v2"));
        let back = changes(&home, name, json!({})).await;
        assert_eq!((back.text, back.offered), (None, false));
    }
}

/// Of a turn from before, its thread, its program and what that calls the
/// session say which one it was in, and the crew it began with says which
/// program that was. Two threads whose sessions are called alike had one each,
/// and so had two programs in one thread.
#[tokio::test]
async fn sessions_from_before_are_told_apart_by_their_thread_and_their_program() {
    let (place, release) = (Place::new(), Release::of("v1"));
    let (home, lease) = place.opens_with(older(), &release);
    testing::resident(&home.sanctum, me()).await;
    writes(&home, |rows| {
        for (name, seen, program) in [
            ("ada", 0, "second"),
            (SOUL, 0, "thinker"),
            (SOUL, 1, "third"),
        ] {
            let brain = json!({ "program": { "name": program } });
            let args = json!({ "name": name, "seen": seen, "text": "You count.", "brain": brain });
            let args: CrewSetArgs = serde_json::from_value(args).unwrap();
            Crew::set(rows, &args, None, |_| Ok(None))?;
        }
        Ok(())
    })
    .await;
    drop(home);
    lease.release().await.unwrap();
    let athanor = athanor_of(me());
    for (n, thread, crew, member, session) in [
        (1, 1, "[1,0,0]", "NULL", "'session-1'"),
        (2, 2, "[1,0,0]", "NULL", "'session-1'"),
        (3, 3, "[1,0,1]", "'ada'", "'session-1'"),
        (4, 4, "[1,0,0]", "NULL", "NULL"),
        (5, 1, "[2,0,0]", "NULL", "'session-1'"),
        (6, 1, "[9,0,0]", "NULL", "'session-1'"),
    ] {
        by_hand(
            &place.0,
            &format!(
                "INSERT OR IGNORE INTO aqua_threads (athanor_id, thread_id, kind, at)
                    VALUES ('{athanor}', 'thr_{thread}', 'workspace', 1);
                INSERT INTO aqua_turns (athanor_id, turn_id, thread_id, person_id, seq, asked,
                    fence, live, shown, state, at, member, brain_session, crew_revisions)
                    VALUES ('{athanor}', 'turn_{n}', 'thr_{thread}', '{}', 2 * {n}, {n}, 1, 0,
                    'answered', '{{}}', 1, {member}, {session}, '{crew}')",
                me()
            ),
        );
    }
    let (home, lease) = place.opens(&release);
    drop(home);
    lease.release().await.unwrap();
    let known = "SELECT coalesce(brain_program, ''), coalesce(brain_began, '') FROM aqua_turns
        ORDER BY turn_id";
    assert_eq!(
        place.says(known),
        [
            "thinker|thr_1/thinker/session-1",
            "thinker|thr_2/thinker/session-1",
            "second|thr_3/second/session-1",
            "thinker|",
            "third|thr_1/third/session-1",
            "|thr_1//session-1",
        ]
    );
    // Nothing that stood in a person's own threads by then is news to them.
    let seen = "SELECT thread_id, seq FROM aqua_seen ORDER BY thread_id";
    assert_eq!(
        place.says(seen),
        ["thr_1|12", "thr_2|4", "thr_3|6", "thr_4|8"]
    );
}

/// A home whose crew had files opens with none of them, and with every word
/// of the soul, the rules and each member as it was, at every revision. What
/// the files held is nobody's then, and is collected.
#[tokio::test]
async fn a_home_whose_crew_had_files_keeps_all_that_is_told_and_no_file() {
    const CREW: &str = "SELECT athanor_id, name, kind, revision, retired, shipped, offered, at
        FROM aqua_crew WHERE kind <> 'file' ORDER BY 1, 2";
    const TOLD: &str = "SELECT athanor_id, name, revision, text, tools, brain, content, at
        FROM aqua_crew_revisions WHERE text IS NOT NULL ORDER BY 1, 2, 3";
    let (place, release) = (Place::new(), Release::of("v2"));
    let (home, lease) = place.opens_with(older(), &release);
    let (mine, theirs) = (me(), people().seated[1]);
    for person in [mine, theirs] {
        testing::resident(&home.sanctum, person).await;
    }
    writes(&home, |rows| {
        Crew::seed(rows, &Release::of("v1").read().unwrap())?;
        for args in [
            json!({ "name": RULES, "seen": 1, "text": "Be kind." }),
            json!({ "name": "ada", "seen": 0, "text": "You count.", "tools": ["note.add"] }),
            json!({ "name": "ada", "seen": 1, "text": "You count twice.", "tools": ["note.add"] }),
            json!({ "name": "bob", "seen": 0, "text": "You write.", "retired": true }),
        ] {
            let args: CrewSetArgs = serde_json::from_value(args).unwrap();
            Crew::set(rows, &args, None, |_| Ok(None))?;
        }
        Ok(())
    })
    .await;
    // The rules of this release are offered beside theirs.
    assert_eq!(opens_anew(&home).await, Ok(2));
    let store = home.sanctum.store();
    let blobs = store.blobs(Arc::new(NoQuota));
    let mut kept = Vec::new();
    for (person, path, bytes) in [
        (mine, "cyfr/skills/web/SKILL.md", &b"Read the web."[..]),
        (mine, "cyfr/skills/canvas/SKILL.md", b"Draw."),
        (theirs, "cyfr/skills/web/SKILL.md", b"Read the web."),
    ] {
        let athanor = athanor_of(person);
        let charge = blobs.charge(athanor, bytes.len() as u64).await.unwrap();
        let staged = blobs.stage(ScopeId::Athanor(athanor), &charge, bytes.to_vec());
        let staged = staged.await.unwrap();
        kept.push(staged.blob());
        let keeps = store.write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&arca::testkit::athanor(tx, athanor));
            keeps_file(&rows, path, (staged, charge))
        });
        keeps.await.unwrap();
    }
    // They are held as long as their rows are there.
    assert_eq!(store.collect().await, Ok(0));
    let theirs_too: Vec<_> = [SOUL, RULES, "ada", "bob"].to_vec();
    let mut stood = Vec::new();
    for name in &theirs_too {
        stood.push(stands_at(&home, name).await);
    }
    drop(home);
    lease.release().await.unwrap();
    let (crew, told) = (place.says(CREW), place.says(TOLD));
    // Four of one person's and two of the other's.
    assert_eq!((crew.len(), told.len()), (6, 10));
    let live = "SELECT count(*) FROM blobs WHERE state = 'live'";
    assert_eq!(place.says(live), ["3"]);

    let (home, lease) = place.opens(&release);
    assert_eq!(opens_anew(&home).await, Ok(2));
    for (name, stood) in theirs_too.iter().zip(stood) {
        assert_eq!(stands_at(&home, name).await, stood, "{name}");
    }
    let store = home.sanctum.store();
    let blobs = store.blobs(Arc::new(NoQuota));
    assert_eq!(store.collect().await, Ok(3));
    let gone = async |blob: &BlobRef| blobs.read(blob).await.unwrap_err().class;
    for blob in &kept {
        assert_eq!(gone(blob).await, Class::NotFound);
    }
    drop(home);
    lease.release().await.unwrap();
    assert_eq!((place.says(CREW), place.says(TOLD)), (crew, told));
    assert_eq!(place.says("SELECT count(*) FROM blobs"), ["0"]);
    let files = "SELECT count(*) FROM aqua_crew WHERE kind = 'file'";
    assert_eq!(place.says(files), ["0"]);
    let left = "SELECT m.name || '.' || c.name FROM sqlite_schema m, pragma_table_info(m.name) c
        WHERE m.name LIKE 'aqua_crew%' AND c.name IN ('digest', 'holder', 'size', 'dropped')";
    assert_eq!(place.says(left), [""; 0]);
}

/// What stands as someone's brain is what their person is told and what a save
/// is compared with, whatever the digest beside it was made of. A choice stays
/// through a release, also of what an older one began with.
#[tokio::test]
async fn a_brain_that_was_chosen_stays_and_a_save_is_compared_with_what_stands() {
    let (place, release) = (Place::new(), Release::of("v1"));
    let (home, lease) = place.opens(&release);
    testing::resident(&home.sanctum, me()).await;
    assert_eq!(opens_anew(&home).await, Ok(1));
    let brain = |reagent: &str| {
        let brain = json!({ "model": { "model": "gpt-5.2", "reagent": reagent } });
        serde_json::from_value::<Brain>(brain).unwrap()
    };
    let old = brain("r:local.openai:2.0.3");
    let sets = async |home: &Home, name: &str| {
        let seen = looks_at(home, name).await.map_or(0, |it| it.revision);
        let args = json!({ "name": name, "seen": seen, "text": "Mine.", "brain": old });
        let args: CrewSetArgs = serde_json::from_value(args).unwrap();
        match writes(home, move |rows| Crew::set(rows, &args, None, |_| Ok(None))).await {
            CrewSetAnswer::Set { revision } => revision,
            answer => panic!("{answer:?}"),
        }
    };
    let both = [(SOUL, 2), ("ada", 1)];
    for (name, revision) in both {
        assert_eq!(sets(&home, name).await, revision, "{name}");
    }
    drop(home);
    lease.release().await.unwrap();

    let (home, lease) = place.opens(&Release::of("v2"));
    assert_eq!(opens_anew(&home).await, Ok(1));
    for (name, revision) in both {
        let stands = looks_at(&home, name).await.unwrap();
        assert_eq!(stands.brain.as_ref(), Some(&old), "{name}");
        assert_eq!(sets(&home, name).await, revision, "{name}");
    }
    drop(home);
    lease.release().await.unwrap();

    by_hand(
        &place.0,
        "UPDATE aqua_crew_revisions SET brain = NULL WHERE name = 'ada'",
    );
    let (home, _lease) = place.opens(&Release::of("v2"));
    let stands = looks_at(&home, "ada").await.unwrap();
    assert_eq!((stands.revision, stands.brain), (1, None));
    assert_eq!(stands.release.brain, Some(brain("r:local.openai")));
    assert_eq!(sets(&home, "ada").await, 2);
    assert_eq!(looks_at(&home, "ada").await.unwrap().brain, Some(old));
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
        "tile.list",
    ];
    let place = Place::new();
    let (home, lease) = place.opens(&Release::of("v1"));
    testing::resident(&home.sanctum, me()).await;
    let model = |model: &str| {
        let model = json!({ "reagent": "r:local.openrouter", "model": model });
        json!({ "model": model })
    };
    let of_aqua = writes(&home, |rows| Crew::who(rows, None)).await.tools;
    assert!(of_aqua.len() > CORE.len());
    for (name, unsaid) in [(SOUL, of_aqua), ("ada", CORE.map(str::to_owned).into())] {
        let sets = async |args: serde_json::Value| {
            let it = changes(&home, name, args).await;
            it.tools.or(it.release.tools).unwrap()
        };
        for args in [
            json!({ "text": "First." }),
            json!({ "text": "Another." }),
            json!({ "text": "Another.", "brain": model("m-1") }),
            // Neither is retired, so this changes nothing and is no revision.
            json!({ "text": "Another.", "brain": model("m-1"), "retired": false }),
            json!({ "text": "Another.", "brain": model("m-2") }),
        ] {
            assert_eq!(sets(args).await, unsaid, "{name}");
        }
        // Nothing at all, and that is kept as well as anything.
        for args in [
            json!({ "text": "Another.", "tools": [] }),
            json!({ "text": "A third.", "tools": [] }),
            json!({ "text": "A third.", "tools": [], "brain": model("m-1") }),
        ] {
            assert_eq!(sets(args).await, [""; 0], "{name}");
        }
        for text in ["A third.", "A fourth."] {
            let args = json!({ "text": text, "tools": ["note.add"] });
            assert_eq!(sets(args).await, ["note.add"]);
        }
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
