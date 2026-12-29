// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Which home this teller serves, and the highest generation of it that
//! asked: both kept on disk, so that a database from before an opening is
//! refused by a teller that started since.

use prima::teller::TellerRefusal;
use prima::{Generation, HomeId};
use serde::{Deserialize, Serialize};

use crate::folder::Folder;

pub(crate) const FILE: &str = "floor";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Served {
    home: HomeId,
    generation: Generation,
}

/// None until a first opening said which home this is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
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

    pub(crate) fn never_served(&self) -> bool {
        self.0.is_none()
    }

    /// Whether a job of `home`'s opening `generation` may be done.
    pub(crate) fn admits(&self, home: HomeId, generation: Generation) -> Result<(), TellerRefusal> {
        match self.0 {
            Some(served) if generation < served.generation => Err(TellerRefusal::StaleGeneration),
            Some(served) if home == served.home => Ok(()),
            _ => Err(TellerRefusal::OtherHome),
        }
    }

    /// The floor, for a home that only asks.
    pub(crate) fn probe(&self, home: HomeId) -> Result<Option<Generation>, TellerRefusal> {
        match self.0 {
            Some(served) if home != served.home => Err(TellerRefusal::OtherHome),
            served => Ok(served.map(|served| served.generation)),
        }
    }

    /// Raises the floor to `generation`, on disk before anywhere else, and
    /// answers where it was. The first opening says whose teller this is.
    pub(crate) fn raise(
        &mut self,
        folder: &Folder,
        home: HomeId,
        generation: Generation,
    ) -> Result<Option<Generation>, TellerRefusal> {
        let before = self.probe(home)?;
        if before.is_some_and(|floor| generation < floor) {
            return Err(TellerRefusal::StaleGeneration);
        }
        if before != Some(generation) {
            let served = Served { home, generation };
            let text = serde_json::to_vec(&served).map_err(|_| TellerRefusal::Internal)?;
            folder
                .replace(FILE, &text, 0o600)
                .map_err(|_| TellerRefusal::Internal)?;
            self.0 = Some(served);
        }
        Ok(before)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::{Scratch, home, opening};

    #[test]
    fn the_floor_only_rises_and_outlives_the_process() {
        let scratch = Scratch::new();
        let folder = scratch.folder();
        let mut floor = Floor::load(&folder).unwrap();
        assert!(floor.never_served());
        assert_eq!(floor.probe(home()), Ok(None));
        assert_eq!(floor.raise(&folder, home(), opening(7)), Ok(None));
        assert_eq!(
            floor.raise(&folder, home(), opening(7)),
            Ok(Some(opening(7)))
        );
        assert_eq!(
            floor.raise(&folder, home(), opening(9)),
            Ok(Some(opening(7)))
        );

        let mut again = Floor::load(&folder).unwrap();
        assert_eq!(again, floor);
        assert_eq!(again.probe(home()), Ok(Some(opening(9))));
        assert_eq!(
            again.raise(&folder, home(), opening(8)),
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
        floor.raise(&folder, home(), opening(1)).unwrap();
        let other = HomeId::parse("ponmlkjihgfedcba").unwrap();
        assert_eq!(floor.probe(other), Err(TellerRefusal::OtherHome));
        assert_eq!(
            floor.admits(other, opening(2)),
            Err(TellerRefusal::OtherHome)
        );
        assert_eq!(
            floor.raise(&folder, other, opening(2)),
            Err(TellerRefusal::OtherHome)
        );
        assert_eq!(floor.probe(home()), Ok(Some(opening(1))));
    }

    #[test]
    fn a_floor_that_does_not_read_is_no_floor_of_none() {
        let scratch = Scratch::new();
        let folder = scratch.folder();
        for text in ["", "7", "{\"generation\":0,\"home\":\"abcdefghijklmnop\"}"] {
            folder.replace(FILE, text.as_bytes(), 0o600).unwrap();
            assert_eq!(Floor::load(&folder), Err(NoFloor), "{text}");
        }
    }
}
