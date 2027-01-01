// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Which home this teller serves, the highest generation of it that asked, the
//! key that answers for the home in that one and the most commits it said took
//! authority away: all kept on disk, so that a database from before an opening
//! is refused by a teller that started since, and so is another key.
//! Nobody else is told of either number where no hosting daemon is, so a home
//! that is served by itself has its rollback witness here.

use prima::teller::TellerRefusal;
use prima::{Generation, HomeId, Mark};
use serde::{Deserialize, Serialize};

use crate::folder::Folder;

pub(crate) const FILE: &str = "floor";

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Served {
    home: HomeId,
    generation: Generation,
    /// Left out while the home told of none.
    #[serde(default, skip_serializing_if = "is_none")]
    authority_rev: u64,
    /// The key that was vouched for in this generation, as it was named. Left
    /// out until one is.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    vouched: Option<String>,
}

#[expect(
    clippy::trivially_copy_pass_by_ref,
    reason = "serde hands the member over so"
)]
fn is_none(authority_rev: &u64) -> bool {
    *authority_rev == 0
}

impl Served {
    fn mark(&self) -> Mark {
        Mark {
            generation: self.generation,
            authority_rev: self.authority_rev,
        }
    }
}

/// None until a first opening said which home this is.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Floor(Option<Served>);

/// The file is unreadable, or none this teller writes. It is never read as
/// no floor at all.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct NoFloor;

impl Floor {
    pub(crate) fn load(folder: &Folder) -> Result<Self, NoFloor> {
        match folder.read(FILE).map_err(|_| NoFloor)? {
            Some(text) => Self::read(&text),
            None => Ok(Self(None)),
        }
    }

    /// The floor a file's `text` says.
    pub(crate) fn read(text: &[u8]) -> Result<Self, NoFloor> {
        let served = serde_json::from_slice(text).map_err(|_| NoFloor)?;
        Ok(Self(Some(served)))
    }

    /// Its text without how often authority was taken away and which key
    /// answers in this opening. None of one that says neither, whose own text
    /// is that.
    pub(crate) fn of_openings(&self) -> Option<Vec<u8>> {
        let said = |served: &&Served| served.authority_rev > 0 || served.vouched.is_some();
        let served = self.0.as_ref().filter(said)?;
        let served = Served {
            home: served.home,
            generation: served.generation,
            authority_rev: 0,
            vouched: None,
        };
        serde_json::to_vec(&served).ok()
    }

    pub(crate) fn never_served(&self) -> bool {
        self.0.is_none()
    }

    /// Whether a job of `home`'s opening `generation` may be done.
    pub(crate) fn admits(&self, home: HomeId, generation: Generation) -> Result<(), TellerRefusal> {
        match &self.0 {
            Some(served) if generation < served.generation => Err(TellerRefusal::StaleGeneration),
            Some(served) if home == served.home => Ok(()),
            _ => Err(TellerRefusal::OtherHome),
        }
    }

    /// The floor, for a home that only asks.
    pub(crate) fn probe(&self, home: HomeId) -> Result<Option<Mark>, TellerRefusal> {
        match &self.0 {
            Some(served) if home != served.home => Err(TellerRefusal::OtherHome),
            served => Ok(served.as_ref().map(Served::mark)),
        }
    }

    /// Raises the floor to `mark`, on disk before anywhere else, and answers
    /// where it was. The first opening says whose teller this is. An opening
    /// that says less of its reductions than was known is served: whether its
    /// file is an old one is for the home to find, which may have declared it.
    pub(crate) fn raise(
        &mut self,
        folder: &Folder,
        home: HomeId,
        mark: Mark,
    ) -> Result<Option<Mark>, TellerRefusal> {
        let before = self.probe(home)?;
        if before.is_some_and(|floor| mark.generation < floor.generation) {
            return Err(TellerRefusal::StaleGeneration);
        }
        let raised = before.map_or(mark, |floor| floor.furthest(mark));
        if before != Some(raised) {
            let served = Served {
                home,
                generation: raised.generation,
                authority_rev: raised.authority_rev,
                vouched: self.vouched(raised.generation).map(str::to_owned),
            };
            self.keep(folder, served)?;
        }
        Ok(before)
    }

    /// The key that was vouched for in `generation`, if one was.
    fn vouched(&self, generation: Generation) -> Option<&str> {
        let of = |served: &&Served| served.generation == generation;
        self.0.as_ref().filter(of)?.vouched.as_deref()
    }

    /// Takes `key` for the one that answers for `home` in its opening
    /// `generation`, on disk before anywhere else. It is the same each time, or
    /// refused: a teller that starts again in the middle of an opening knows
    /// which it was.
    pub(crate) fn vouch(
        &mut self,
        folder: &Folder,
        home: HomeId,
        generation: Generation,
        key: &str,
    ) -> Result<(), TellerRefusal> {
        self.admits(home, generation)?;
        match (self.vouched(generation), &self.0) {
            (Some(known), _) if known == key => Ok(()),
            (Some(_), _) => Err(TellerRefusal::AnotherKey),
            (None, Some(served)) => {
                let served = Served {
                    generation,
                    vouched: Some(key.to_owned()),
                    ..served.clone()
                };
                self.keep(folder, served)
            }
            (None, None) => Err(TellerRefusal::OtherHome),
        }
    }

    fn keep(&mut self, folder: &Folder, served: Served) -> Result<(), TellerRefusal> {
        let text = serde_json::to_vec(&served).map_err(|_| TellerRefusal::Internal)?;
        folder
            .replace(FILE, &text, 0o600)
            .map_err(|_| TellerRefusal::Internal)?;
        self.0 = Some(served);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::{Scratch, home, opening};

    fn at(generation: u64, authority_rev: u64) -> Mark {
        Mark {
            generation: opening(generation),
            authority_rev,
        }
    }

    #[test]
    fn the_floor_only_rises_and_outlives_the_process() {
        let scratch = Scratch::new();
        let folder = scratch.folder();
        let mut floor = Floor::load(&folder).unwrap();
        assert!(floor.never_served());
        assert_eq!(floor.probe(home()), Ok(None));
        assert_eq!(floor.raise(&folder, home(), at(7, 0)), Ok(None));
        assert_eq!(floor.raise(&folder, home(), at(7, 0)), Ok(Some(at(7, 0))));
        assert_eq!(floor.raise(&folder, home(), at(9, 0)), Ok(Some(at(7, 0))));

        let mut again = Floor::load(&folder).unwrap();
        assert_eq!(again, floor);
        assert_eq!(again.probe(home()), Ok(Some(at(9, 0))));
        assert_eq!(
            again.raise(&folder, home(), at(8, 0)),
            Err(TellerRefusal::StaleGeneration)
        );
        assert_eq!(
            again.admits(home(), opening(8)),
            Err(TellerRefusal::StaleGeneration)
        );
        assert_eq!(again.admits(home(), opening(9)), Ok(()));
        assert_eq!(again.admits(home(), opening(10)), Ok(()));
        assert_eq!(Floor::load(&folder).unwrap(), again);
    }

    /// Neither number takes the other down with it, and an opening's own
    /// reductions are kept however often it tells of them.
    #[test]
    fn each_number_of_the_floor_rises_by_itself_and_is_on_the_disk_first() {
        let scratch = Scratch::new();
        let folder = scratch.folder();
        let mut floor = Floor::load(&folder).unwrap();
        for (told, before, is) in [
            (at(3, 5), None, at(3, 5)),
            (at(3, 4), Some(at(3, 5)), at(3, 5)),
            (at(3, 9), Some(at(3, 5)), at(3, 9)),
            // As one that was put back and declares it, before it is done.
            (at(4, 2), Some(at(3, 9)), at(4, 9)),
            (at(4, 10), Some(at(4, 9)), at(4, 10)),
        ] {
            assert_eq!(floor.raise(&folder, home(), told), Ok(before), "{told:?}");
            let read = Floor::load(&folder).unwrap();
            assert_eq!(read.probe(home()), Ok(Some(is)), "{told:?}");
        }
        // One that is no more is told of nothing.
        let refused = floor.raise(&folder, home(), at(3, 11));
        assert_eq!(refused, Err(TellerRefusal::StaleGeneration));
        assert_eq!(floor.probe(home()), Ok(Some(at(4, 10))));
    }

    #[test]
    fn an_opening_has_one_key_which_outlives_the_process() {
        let scratch = Scratch::new();
        let folder = scratch.folder();
        let mut floor = Floor::load(&folder).unwrap();
        let vouch = |floor: &mut Floor, generation, key| {
            floor.vouch(&folder, home(), opening(generation), key)
        };
        // Nobody is served yet, whoever asks.
        assert_eq!(vouch(&mut floor, 1, "a"), Err(TellerRefusal::OtherHome));
        floor.raise(&folder, home(), at(3, 4)).unwrap();
        assert_eq!(vouch(&mut floor, 3, "a"), Ok(()));
        assert_eq!(vouch(&mut floor, 3, "b"), Err(TellerRefusal::AnotherKey));

        let mut again = Floor::load(&folder).unwrap();
        assert_eq!(again, floor);
        assert_eq!(vouch(&mut again, 3, "a"), Ok(()));
        // What was taken away since leaves it, and a greeting of the same one.
        again.raise(&folder, home(), at(3, 5)).unwrap();
        assert_eq!(vouch(&mut again, 3, "b"), Err(TellerRefusal::AnotherKey));
        assert_eq!(
            vouch(&mut again, 2, "a"),
            Err(TellerRefusal::StaleGeneration)
        );

        // The next opening has its own, and the one before it none any more.
        again.raise(&folder, home(), at(4, 5)).unwrap();
        assert_eq!(vouch(&mut again, 4, "b"), Ok(()));
        assert_eq!(vouch(&mut again, 4, "a"), Err(TellerRefusal::AnotherKey));
        assert_eq!(
            vouch(&mut again, 3, "a"),
            Err(TellerRefusal::StaleGeneration)
        );
        // So has one that did not greet, which is served from then on.
        assert_eq!(vouch(&mut again, 6, "c"), Ok(()));
        assert_eq!(again.probe(home()), Ok(Some(at(6, 5))));
    }

    /// A home that never told of a reduction has a floor that says nothing of
    /// any, in one form.
    #[test]
    fn a_floor_without_a_reduction_leaves_the_number_out() {
        let scratch = Scratch::new();
        let folder = scratch.folder();
        let mut floor = Floor::load(&folder).unwrap();
        floor.raise(&folder, home(), at(3, 0)).unwrap();
        let text = |folder: &Folder| folder.read(FILE).unwrap().unwrap().to_vec();
        assert_eq!(
            text(&folder),
            br#"{"home":"abcdefghijklmnop","generation":3}"#
        );
        floor.raise(&folder, home(), at(3, 1)).unwrap();
        let told = br#"{"home":"abcdefghijklmnop","generation":3,"authority_rev":1}"#;
        assert_eq!(text(&folder), told);
    }

    #[test]
    fn a_teller_serves_one_home() {
        let scratch = Scratch::new();
        let folder = scratch.folder();
        let mut floor = Floor::load(&folder).unwrap();
        // Before any opening there is no home whose job it could do.
        assert_eq!(
            floor.admits(home(), opening(1)),
            Err(TellerRefusal::OtherHome)
        );
        floor.raise(&folder, home(), at(1, 0)).unwrap();
        let other = HomeId::parse("ponmlkjihgfedcba").unwrap();
        assert_eq!(floor.probe(other), Err(TellerRefusal::OtherHome));
        assert_eq!(
            floor.admits(other, opening(2)),
            Err(TellerRefusal::OtherHome)
        );
        assert_eq!(
            floor.raise(&folder, other, at(2, 0)),
            Err(TellerRefusal::OtherHome)
        );
        assert_eq!(floor.probe(home()), Ok(Some(at(1, 0))));
    }

    #[test]
    fn a_floor_that_does_not_read_is_no_floor_of_none() {
        let scratch = Scratch::new();
        let folder = scratch.folder();
        for text in [
            "",
            "7",
            "{\"generation\":0,\"home\":\"abcdefghijklmnop\"}",
            "{\"generation\":1,\"home\":\"abcdefghijklmnop\",\"authority_rev\":-1}",
            "{\"generation\":1,\"home\":\"abcdefghijklmnop\",\"authority_rev\":null}",
        ] {
            folder.replace(FILE, text.as_bytes(), 0o600).unwrap();
            assert_eq!(Floor::load(&folder), Err(NoFloor), "{text}");
        }
    }
}
