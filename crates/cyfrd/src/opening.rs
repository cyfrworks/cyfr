// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Opening a home: each step ends before the next begins, and one that
//! fails ends the process having let nobody in.

use std::fmt;
use std::path::PathBuf;
use std::process::ExitCode;
use std::time::Duration;

use arca::{DomainSpec, FileStanding, LeaseKeeper, OpenError, SecurityCap, Store};
use prima::teller::Opening;
use prima::{Activation, Class, Generation, HomeId, Refusal};
use sanctum::{Custody, Foundation, RestoreError};
use tokio::time::Instant;

use crate::description::Description;
use crate::listen::Listeners;
use crate::scope::Scope;
use crate::wiring::{self, Home, Prepared};

/// Every part that keeps rows, each after those whose rows it refers to.
pub(crate) const DOMAINS: &[DomainSpec] = &[
    sanctum::DOMAIN,
    compendium::DOMAIN,
    opus::DOMAIN,
    aqua::DOMAIN,
    aqua_memory::DOMAIN,
    emissary::DOMAIN,
];

/// Why the process ends, for whoever starts it again.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Stop {
    /// Something broke. Starting again may help.
    Faulted(String),
    /// Something was not there yet, or another opening holds the home.
    /// Starting again will help.
    Unavailable(String),
    /// Somebody has to change something first.
    Refused(String),
}

impl fmt::Display for Stop {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Faulted(why) | Self::Unavailable(why) | Self::Refused(why) => f.write_str(why),
        }
    }
}

impl Stop {
    pub(crate) fn exit(&self) -> ExitCode {
        ExitCode::from(match self {
            Self::Faulted(_) => 70,
            Self::Unavailable(_) => 75,
            Self::Refused(_) => 78,
        })
    }
}

impl From<OpenError> for Stop {
    fn from(why: OpenError) -> Self {
        match why {
            OpenError::Held => Self::Unavailable("another process holds this home".to_owned()),
            OpenError::AnotherHome => {
                Self::Refused("the description: folder is another home's than home_id".to_owned())
            }
            OpenError::RolledBack { row, floor } => Self::Refused(format!(
                "the home's file is of opening {}, and {} was already served: it was put back \
                 without saying so",
                row.get(),
                floor.get()
            )),
            OpenError::Exposed => Self::Refused(
                "the description: folder is another user's, or is not shut to every other"
                    .to_owned(),
            ),
            OpenError::Denied => Self::Refused(
                "the machine does not let this user write the home's files".to_owned(),
            ),
            OpenError::UnknownMigration { domain, name } => Self::Refused(format!(
                "this release does not know {domain}'s migration {name}"
            )),
            OpenError::ChangedMigration { domain, name } => Self::Refused(format!(
                "the home had another {domain} migration {name} than this release has"
            )),
            OpenError::Full { needs_bytes } => Self::Refused(format!(
                "the disk has no room to open this home: {needs_bytes} bytes have to be free"
            )),
            OpenError::Refused { statement, why } => {
                Self::Refused(format!("{statement} is not what a home may have: {why}"))
            }
            OpenError::Failed(why) => Self::Faulted(why.to_string()),
        }
    }
}

impl From<RestoreError> for Stop {
    fn from(why: RestoreError) -> Self {
        match why {
            RestoreError::Full { needs_bytes } => Self::Refused(format!(
                "the restore needs {needs_bytes} bytes the disk does not have"
            )),
            RestoreError::Failed(why) => {
                Self::Refused(format!("the restore did not commit: {why}"))
            }
        }
    }
}

/// What a teller that does not answer as one is.
fn teller(why: Refusal) -> Stop {
    match why.class {
        Class::Unavailable | Class::Timeout => {
            Stop::Unavailable("the teller does not answer".into())
        }
        _ => Stop::Refused(format!("the teller refused this home: {why}")),
    }
}

impl Opened {
    /// Which opening this is.
    pub(crate) fn activation(&self) -> Activation {
        self.store.activation()
    }

    pub(crate) fn generation(&self) -> Generation {
        self.store.generation()
    }
}

/// How long a teller that is not there yet is waited for.
const TELLER_WITHIN: Duration = Duration::from_secs(10);

/// The home's file, held by this process, and the one that opens its
/// credentials.
pub(crate) struct Opened {
    store: Store,
    cap: SecurityCap,
    standing: FileStanding,
    custody: Custody,
}

/// Asks the teller for its floor, and opens the file above it. A file that
/// is older than one already served is refused with nothing written. The home
/// is this process's for as long as somebody renews what is answered beside
/// it.
pub(crate) async fn store(
    home: HomeId,
    folder: PathBuf,
    teller_at: PathBuf,
) -> Result<(Opened, LeaseKeeper), Stop> {
    let custody = Custody::new(&teller_at);
    let until = Instant::now() + TELLER_WITHIN;
    let floor = loop {
        // Each asking waits a while for a teller that is not there.
        match custody.hello(home, None).await {
            Ok(floor) => break floor.floor,
            Err(why) if why.class == Class::Unavailable && Instant::now() < until => {}
            Err(why) => return Err(teller(why)),
        }
    };
    let opening = Store::open(&folder, home, floor, DOMAINS).await?;
    let opened = Opened {
        store: opening.store,
        cap: opening.cap,
        standing: opening.standing,
        custody,
    };
    Ok((opened, opening.lease))
}

/// Opens the home whose file is `opened`: nobody can reach it until this
/// answers, and then through its listeners. What it needs of the disk was
/// read before (`Prepared`).
pub(crate) async fn home(
    opened: Opened,
    description: Description,
    prepared: Prepared,
    root: Scope,
) -> Result<Home, Stop> {
    let Opened {
        store,
        cap,
        standing,
        custody,
    } = opened;
    let opening = Opening {
        activation: store.activation(),
        generation: store.generation(),
    };
    // From here on the teller serves no opening before this one.
    let floor = custody.hello(store.home(), Some(opening)).await;
    floor.map_err(teller)?;

    let base = Foundation::new(store, cap);
    if let FileStanding::RestoreDeclared(id) = standing {
        base.restore(id).await?;
    }
    let home = wiring::home(base, custody, prepared, &root);
    home.settle().await.map_err(|why| {
        Stop::Faulted(format!(
            "what the last opening left cannot be settled: {why}"
        ))
    })?;
    // Each listener is had before anything is begun: a home that cannot be
    // reached begins nothing, and has nothing to end.
    let listeners = Listeners::bind(&description).await?;
    home.start();
    home.lets_in(listeners);
    Ok(home)
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeSet;

    use arca::TableScope;

    use super::*;

    #[test]
    fn every_record_has_a_consumer_and_every_consumer_a_record() {
        assert_eq!(arca::unheard(DOMAINS), Vec::<String>::new());
    }

    #[test]
    fn how_far_a_bot_was_read_and_a_chat_was_told_is_the_homes_own_to_keep() {
        let tables = DOMAINS.iter().flat_map(|domain| domain.tables);
        let held: Vec<_> = tables
            .filter(|table| table.name.starts_with("emissary_"))
            .map(|table| (table.name, table.scope))
            .collect();
        let expected = ["emissary_bot_cursors", "emissary_bridge_cursors"];
        assert_eq!(held, expected.map(|name| (name, TableScope::Home)));
    }

    #[test]
    fn a_domain_comes_after_those_it_refers_to() {
        let mut before = BTreeSet::new();
        for domain in DOMAINS {
            for needed in domain.after {
                assert!(
                    before.contains(needed),
                    "{} is before {needed}",
                    domain.prefix
                );
            }
            assert!(
                before.insert(domain.prefix),
                "{} is there twice",
                domain.prefix
            );
        }
    }

    #[test]
    fn whoever_starts_it_is_told_whether_to_again() {
        let rolled_back = OpenError::RolledBack {
            row: prima::Generation::FIRST,
            floor: prima::Generation::new(2).unwrap(),
        };
        assert!(matches!(Stop::from(OpenError::Held), Stop::Unavailable(_)));
        assert!(matches!(Stop::from(rolled_back), Stop::Refused(_)));
        let absent = Refusal::new(
            Class::Unavailable,
            prima::Reason::new("teller_absent"),
            "No.",
        );
        assert!(matches!(teller(absent.clone()), Stop::Unavailable(_)));
        assert!(matches!(
            teller(Refusal {
                class: Class::NotOwner,
                ..absent
            }),
            Stop::Refused(_)
        ));
    }
}
