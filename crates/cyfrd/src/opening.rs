// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Opening a home: each step ends before the next begins, and one that
//! fails ends the process having let nobody in.

use std::fmt;
use std::process::ExitCode;
use std::sync::Arc;

use arca::{DomainSpec, FileStanding, OpenError, Store};
use prima::teller::Opening;
use prima::{Class, Refusal};
use sanctum::{Custody, Foundation, RestoreError};

use crate::description::Description;
use crate::scope::Scope;
use crate::wiring::{self, Home};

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
            OpenError::RolledBack { row, floor } => Self::Refused(format!(
                "the home's file is of opening {}, and {} was already served: it was put back \
                 without saying so",
                row.get(),
                floor.get()
            )),
            OpenError::UnknownMigration { domain, name } => Self::Refused(format!(
                "this release does not know {domain}'s migration {name}"
            )),
            OpenError::Full => Self::Refused("the disk has no room to open this home".to_owned()),
            OpenError::Refused { statement } => {
                Self::Refused(format!("{statement} is not a statement a home may run"))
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

/// Opens the home `description` describes. Nothing outside can reach it
/// until this answers.
pub(crate) async fn open(description: Description) -> Result<Home, Stop> {
    let custody = Custody::new(&description.teller);
    let floor = custody
        .hello(description.home_id, None)
        .await
        .map_err(teller)?
        .floor;
    let opened = Store::open(&description.folder, floor, DOMAINS).await?;
    let opening = Opening {
        activation: opened.store.activation(),
        generation: opened.store.generation(),
    };
    custody
        .hello(description.home_id, Some(opening))
        .await
        .map_err(teller)?;

    let base = Foundation::new(opened.store, opened.cap);
    if let FileStanding::RestoreDeclared(id) = opened.standing {
        base.restore(id).await?;
    }
    Ok(wiring::home(
        base,
        opened.lease,
        description,
        Arc::new(Scope::root()),
    ))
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
    fn where_a_paired_chat_stands_is_the_homes_own_to_keep() {
        let tables = DOMAINS.iter().flat_map(|domain| domain.tables);
        let held: Vec<_> = tables
            .filter(|table| table.name == "emissary_bridge_cursors")
            .map(|table| table.scope)
            .collect();
        assert_eq!(held, [TableScope::Home]);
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
