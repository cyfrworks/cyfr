// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The operations the catalog declares for Sanctum whose rows this home
//! does not keep. Every surface is generated with them, and a home that
//! is asked for one answers that it has no such operation: its Gate lets
//! nobody call it, so no card is raised for a change that cannot be made.
//! A test's Gate admits them as it admits everything, for whoever writes
//! what answers one.

use prima::task::BoxFuture;
use prima::{OpName, Operation, Refusal};

use crate::gate::NOT_HERE;
use crate::{Admitted, Repeat, Sanctum, ops};

/// Each of them, in the order of their names.
pub(crate) const AWAITED: [&str; 28] = [
    "athanor.get",
    "decision.list",
    "door.deny",
    "door.list",
    "invitation.create",
    "key.create",
    "key.list",
    "key.revoke",
    "pairing.readmit",
    "pairing.remove",
    "session.end",
    "session.lock",
    "settings.get",
    "share.audience",
    "share.create",
    "share.list",
    "share.revoke",
    "shared_thread.add",
    "shared_thread.create",
    "shared_thread.pair",
    "shared_thread.remove",
    "shared_thread.update",
    "system.answers",
    "system.forget",
    "vault.authorize",
    "vault.list",
    "vault.revoke",
    "vault.update",
];

/// Whether the operation of this name is one of them.
pub(crate) fn awaits(name: &OpName) -> bool {
    AWAITED.binary_search(&name.as_str()).is_ok()
}

/// What one of them answers, were it called: what the Gate answers for it.
pub(crate) fn unanswered<A: Send + 'static>() -> BoxFuture<'static, Result<A, Refusal>> {
    Box::pin(async { Err(NOT_HERE) })
}

/// The handlers of a family none of whose operations is answered.
macro_rules! awaited {
    ($($handlers:ident { $($method:ident: $taken:ident<$op:ident>,)+ })+) => {$(
        impl ops::$handlers for Sanctum {$(
            fn $method(
                &self,
                _call: $taken<ops::$op>,
            ) -> BoxFuture<'_, Result<<ops::$op as Operation>::Answer, Refusal>> {
                unanswered()
            }
        )+}
    )+};
}

awaited! {
    AthanorHandlers {
        get: Admitted<AthanorGet>,
    }
    DecisionHandlers {
        list: Admitted<DecisionList>,
    }
    DoorHandlers {
        deny: Admitted<DoorDeny>,
        list: Admitted<DoorList>,
    }
    InvitationHandlers {
        create: Admitted<InvitationCreate>,
    }
    KeyHandlers {
        create: Admitted<KeyCreate>,
        list: Admitted<KeyList>,
        revoke: Admitted<KeyRevoke>,
    }
    PairingHandlers {
        readmit: Admitted<PairingReadmit>,
        readmit_repeat: Repeat<PairingReadmit>,
        remove: Admitted<PairingRemove>,
        remove_repeat: Repeat<PairingRemove>,
    }
    SessionHandlers {
        end: Admitted<SessionEnd>,
        lock: Admitted<SessionLock>,
    }
    SettingsHandlers {
        get: Admitted<SettingsGet>,
    }
    SharedThreadHandlers {
        add: Admitted<SharedThreadAdd>,
        create: Admitted<SharedThreadCreate>,
        create_repeat: Repeat<SharedThreadCreate>,
        pair: Admitted<SharedThreadPair>,
        pair_repeat: Repeat<SharedThreadPair>,
        remove: Admitted<SharedThreadRemove>,
        update: Admitted<SharedThreadUpdate>,
    }
    ShareHandlers {
        audience: Admitted<ShareAudience>,
        audience_repeat: Repeat<ShareAudience>,
        create: Admitted<ShareCreate>,
        create_repeat: Repeat<ShareCreate>,
        list: Admitted<ShareList>,
        revoke: Admitted<ShareRevoke>,
    }
}

#[cfg(test)]
mod tests {
    use prima::Catalog;

    use super::AWAITED;

    /// Each is an operation of the catalog, found by its name, and every
    /// other one of Sanctum's is answered.
    #[test]
    fn what_is_awaited_is_declared_and_the_rest_is_answered() {
        assert!(AWAITED.is_sorted());
        let catalog = crate::ops::declare(Catalog::default());
        let declared: Vec<&str> = catalog.operations().map(|it| it.name.as_str()).collect();
        for name in AWAITED {
            assert!(declared.contains(&name), "{name}");
        }
        let answered = declared.iter().filter(|name| !AWAITED.contains(name));
        assert_eq!(
            answered.copied().collect::<Vec<_>>(),
            ["channel.pair", "system.settle", "vault.intake", "vault.put"]
        );
    }
}
