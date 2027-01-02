// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Who may come into the home, and who is in it.

use arca::Lane;
use prima::identity::directory::Name;
use prima::json;
use prima::task::BoxFuture;
use prima::{OpDecl, Refusal};

use crate::cards::{Arguments, Says};
use crate::door::{account, administers, allow, deny, erasable_at, expect};
use crate::link::{By, Expected};
use crate::ops::door::{DoorListArgsShow, Invitation, Links, Member, MemberState, Rule, RuleRule};
use crate::ops::{
    DoorAllow, DoorAllowAnswer, DoorDemote, DoorDemoteAnswer, DoorDeny, DoorDenyAnswer, DoorExpect,
    DoorExpectAnswer, DoorHandlers, DoorList, DoorListAnswer, DoorPromote, DoorPromoteAnswer,
};
use crate::rows::{AthanorState, Door, Kept};
use crate::tables::Rows;
use crate::{Admitted, Repeat, Sanctum, ways};

/// The most of anything one page of the door lists.
const PAGE: usize = 100;

/// One page of `listed`, which holds one more than a page when another
/// follows, and whether one does.
fn page<T>(mut listed: Vec<T>) -> (Vec<T>, bool) {
    let more = listed.len() > PAGE;
    listed.truncate(PAGE);
    (listed, more)
}

/// The people the home knows, after `after`: who each is, whether it lets them
/// in, whether they administer it, how their athanor stands and how much it keeps. Nothing
/// says what that is. Each has the name the home last read of them, whoever
/// was removed too: an administrator is to know whom they let back in.
fn people(rows: &Rows<'_, '_>, after: &str, now: u64) -> Result<DoorListAnswer, Refusal> {
    let (known, more) = page(rows.people_after(after, PAGE + 1)?);
    let mut people = Vec::new();
    for person in known {
        let athanor = rows.athanor_of(person.id)?;
        let (state, bytes) = match &athanor {
            None => (MemberState::Erased, 0),
            Some(athanor) => {
                let state = match athanor.state {
                    AthanorState::Live => MemberState::Live,
                    AthanorState::Archived => MemberState::Archived,
                    AthanorState::Purging => MemberState::Purging,
                };
                (state, rows.stored(athanor.id)?)
            }
        };
        let from = athanor.as_ref().and_then(erasable_at);
        people.push(Member {
            account: person.account,
            administrator: person.administrator,
            admitted: person.admitted,
            bytes,
            erasable: from.is_some_and(|from| from <= now),
            erasable_at: from.filter(|from| now < *from),
            name: rows.name(person.id)?.map(Name::into_text),
            person: person.id,
            revision: person.rev,
            state,
        });
    }
    Ok(DoorListAnswer::People { more, people })
}

/// Whom a call of `decl` is on, where that is an account: called by the name
/// the home last read of them, whether or not it lets them in. An account
/// without one, or that the home has not met, is called nothing, and its
/// identifier says who it is. It says so too beside a name that somebody else
/// the home knows had as well.
pub(crate) fn called(
    rows: &Rows<'_, '_>,
    decl: &OpDecl,
    asked: Arguments<'_>,
) -> Kept<Option<(&'static str, Says)>> {
    let Some(on) = decl.resource.filter(|of| of.kind == "account") else {
        return Ok(None);
    };
    let text = asked.get(on.arg).and_then(json::Value::as_text);
    let Some(Ok(account)) = text.map(account) else {
        return Ok(None);
    };
    let person = rows.person_of(&account)?;
    let Some(name) = person.map(|it| rows.name(it.id)).transpose()?.flatten() else {
        return Ok(None);
    };
    let is_one = rows.called(&name)? == 1;
    let name = format!("@{name}");
    Ok(Some((
        on.arg,
        if is_one {
            Says::Name(name)
        } else {
            Says::NameAndId(name)
        },
    )))
}

impl DoorHandlers for Sanctum {
    fn list(&self, call: Admitted<DoorList>) -> BoxFuture<'_, Result<DoorListAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            drop(call.enter(tx)?);
            let (rows, now) = (core.rows(tx), tx.now().0);
            let after = call.args().after.as_deref().unwrap_or_default();
            match call.args().show {
                DoorListArgsShow::People => people(&rows, after, now),
                DoorListArgsShow::Rules => {
                    let (listed, more) = page(rows.door_rules_after(after, PAGE + 1)?);
                    let rule = |row: crate::rows::DoorRow| -> Result<Rule, Refusal> {
                        Ok(Rule {
                            person: rows.person_of(&row.id)?.map(|person| person.id),
                            rule: match row.door {
                                Door::Deny => RuleRule::Deny,
                                Door::Allow | Door::Invitation { .. } => RuleRule::Allow,
                            },
                            account: row.id,
                        })
                    };
                    let rules = listed.into_iter().map(rule).collect::<Result<_, _>>()?;
                    Ok(DoorListAnswer::Rules { more, rules })
                }
                DoorListArgsShow::Invitations => {
                    // One whose time is up lets nobody in, and is not shown.
                    let listed = rows.door_invitations_after(after, now, PAGE + 1)?;
                    let (listed, more) = page(listed);
                    let invitation = |row: crate::rows::DoorRow| match row.door {
                        Door::Invitation {
                            label, expires_at, ..
                        } => Some(Invitation {
                            expires_at,
                            invitation: row.id,
                            label,
                        }),
                        Door::Allow | Door::Deny => None,
                    };
                    let invitations = listed.into_iter().filter_map(invitation).collect();
                    Ok(DoorListAnswer::Invitations { invitations, more })
                }
            }
        }))
    }

    fn allow(&self, call: Admitted<DoorAllow>) -> BoxFuture<'_, Result<DoorAllowAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.write(Lane::Normal, move |tx| {
            drop(call.enter(tx)?);
            let args = call.args();
            allow(&core, tx, call.person(), (&args.account, args.seen))
        }))
    }

    fn deny(&self, call: Admitted<DoorDeny>) -> BoxFuture<'_, Result<DoorDenyAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.write(Lane::Control, move |tx| {
            drop(call.enter(tx)?);
            let (account, person) = deny(&core, tx, call.person(), &call.args().account)?;
            Ok(DoorDenyAnswer::Denied { account, person })
        }))
    }

    fn expect(
        &self,
        call: Admitted<DoorExpect>,
    ) -> BoxFuture<'_, Result<DoorExpectAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.write(Lane::Normal, move |tx| {
            drop(call.enter(tx)?);
            let args = call.args();
            let by = (By::Administrator, args.open);
            let (account, expected) = expect(&core, tx, &args.account, by)?;
            let Some(Expected { until, .. }) = expected else {
                return Ok(DoorExpectAnswer::CalledOff { account });
            };
            let ways::Links {
                app,
                browser,
                network,
            } = core.links(&core.rows(tx), None)?;
            Ok(DoorExpectAnswer::Expected {
                account,
                expires_at: until,
                links: Links {
                    app,
                    browser,
                    network,
                },
            })
        }))
    }

    fn promote(
        &self,
        call: Admitted<DoorPromote>,
    ) -> BoxFuture<'_, Result<DoorPromoteAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.write(Lane::Normal, move |tx| {
            drop(call.enter(tx)?);
            // Everything that could refuse the change has, once it is found
            // whom it is for. The signature is used up in the commit that
            // makes it.
            let (account, person) = administers(&core, tx, &call.args().account, true)?;
            drop(call.consume_confirmation(tx)?);
            Ok(DoorPromoteAnswer::Promoted { account, person })
        }))
    }

    fn promote_repeat(
        &self,
        call: Repeat<DoorPromote>,
    ) -> BoxFuture<'_, Result<DoorPromoteAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            call.stands(tx)?;
            let rows = core.rows(tx);
            let promoted = rows
                .person_of(&call.args().account)?
                .filter(|row| row.admitted && row.administrator);
            match promoted {
                Some(row) => Ok(DoorPromoteAnswer::Promoted {
                    account: row.account,
                    person: row.id,
                }),
                None => Err(Repeat::<DoorPromote>::unanswerable()),
            }
        }))
    }

    fn demote(
        &self,
        call: Admitted<DoorDemote>,
    ) -> BoxFuture<'_, Result<DoorDemoteAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.write(Lane::Control, move |tx| {
            drop(call.enter(tx)?);
            let (account, person) = administers(&core, tx, &call.args().account, false)?;
            Ok(DoorDemoteAnswer::Demoted { account, person })
        }))
    }
}
