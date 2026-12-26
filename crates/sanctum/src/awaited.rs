// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The operations the catalog declares for Sanctum whose rows this home
//! does not keep. Every surface is generated with them, and a home that
//! is asked for one answers that it has no such operation: its Gate lets
//! nobody call it, so no card is raised for a change that cannot be made.
//! A test's Gate admits them as it admits everything, for whoever writes
//! what answers one.

use prima::task::BoxFuture;
use prima::{OpName, Refusal};

use crate::gate::NOT_HERE;
use crate::handlers::AWAITED;

/// Whether the operation of this name is one of them.
pub(crate) fn awaits(name: &OpName) -> bool {
    let families = AWAITED.iter().copied().flatten();
    families
        .into_iter()
        .any(|awaited| *awaited == name.as_str())
}

/// What one of them answers, were it called: what the Gate answers for it.
pub(crate) fn unanswered<A: Send + 'static>() -> BoxFuture<'static, Result<A, Refusal>> {
    Box::pin(async { Err(NOT_HERE) })
}

/// The handlers of a family none of whose operations is answered.
macro_rules! awaited {
    ($($handlers:ident { $($method:ident: $taken:ident<$op:ident>,)+ })+) => {$(
        impl $crate::ops::$handlers for $crate::Sanctum {$(
            fn $method(
                &self,
                _call: $taken<$crate::ops::$op>,
            ) -> ::prima::task::BoxFuture<
                '_,
                Result<<$crate::ops::$op as ::prima::Operation>::Answer, ::prima::Refusal>,
            > {
                $crate::awaited::unanswered()
            }
        )+}
    )+};
}

pub(crate) use awaited;

#[cfg(test)]
mod tests {
    use prima::Catalog;

    use super::AWAITED;

    /// Each is an operation of the catalog, found by its name and listed
    /// with its family, and every other one of Sanctum's is answered.
    #[test]
    fn what_is_awaited_is_declared_and_the_rest_is_answered() {
        let catalog = crate::ops::declare(Catalog::default());
        let declared: Vec<&str> = catalog.operations().map(|it| it.name.as_str()).collect();
        let awaited: Vec<&str> = AWAITED.iter().copied().flatten().copied().collect();
        for name in &awaited {
            assert!(declared.contains(name), "{name}");
        }
        let answered = declared.iter().filter(|name| !awaited.contains(name));
        assert_eq!(
            answered.copied().collect::<Vec<_>>(),
            [
                "athanor.erase",
                "athanor.get",
                "channel.pair",
                "channel.revoke",
                "channel.update",
                "decision.list",
                "door.allow",
                "door.demote",
                "door.deny",
                "door.list",
                "door.promote",
                "invitation.create",
                "invitation.revoke",
                "key.create",
                "key.list",
                "key.revoke",
                "settings.get",
                "settings.update",
                "share.audience",
                "share.create",
                "share.list",
                "share.revoke",
                "shared_thread.add",
                "shared_thread.create",
                "shared_thread.pair",
                "shared_thread.people",
                "shared_thread.remove",
                "shared_thread.update",
                "system.answers",
                "system.broaden",
                "system.forget",
                "system.reenable",
                "system.settle",
                "vault.authorize",
                "vault.intake",
                "vault.list",
                "vault.put",
                "vault.revoke",
                "vault.update",
            ]
        );
    }
}
