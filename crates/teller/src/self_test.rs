// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What an image is checked by (`cyfr-teller --self-test`): one secret,
//! kept, narrowed and opened under keys made for it. It reads no folder and
//! leaves nothing behind.

use prima::dest::{Destination, HostPattern, Method, Scheme};
use prima::placement::Placement;
use prima::teller::{Binding, CredentialKind};
use prima::{AthanorId, EntryId, HomeId};

use crate::document;
use crate::envelope::{open, reseal, seal};
use crate::keyring::{Keyring, random};
use crate::{Stop, process};

/// A credential of nobody's, disclosable to begin with.
fn binding() -> Option<Binding> {
    Some(Binding {
        home: HomeId::mint(*random()),
        athanor: AthanorId::mint(0, *random()),
        entry: EntryId::mint(0, *random()),
        revision: 1,
        kind: CredentialKind::ApiKey,
        destination: Destination {
            hosts: vec![HostPattern::parse("api.example.com").ok()?],
            scheme: Scheme::Https,
            port: 443,
            methods: vec![Method::Get, Method::Post],
            paths: Vec::new(),
        },
        placement: Placement::parse("authorization: Bearer {}").ok(),
        disclosable: true,
        oauth: None,
    })
}

/// Whether what was sealed opens as it was narrowed, and as nothing else.
fn holds() -> Option<bool> {
    let keyring = Keyring::new();
    let wide = binding()?;
    let mut narrow = wide.clone();
    narrow.destination.methods.pop();
    narrow.disclosable = false;

    let text = prima::b64::encode_url(random::<32>().as_slice());
    let kept = document::written(&[("value", &text)]);
    let envelope = seal(&keyring, &wide, &kept).ok()?;
    let resealed = reseal(&keyring, &wide, &envelope, &narrow).ok()?;
    let opened = open(&keyring, &narrow, &resealed).ok()?;
    Some(
        opened.eq_ct(&kept)
            && open(&keyring, &wide, &resealed).is_err()
            && reseal(&keyring, &narrow, &resealed, &wide).is_err()
            && open(&Keyring::new(), &narrow, &resealed).is_err(),
    )
}

/// Checks that this program seals, reseals and opens.
pub fn self_test() -> Result<(), Stop> {
    process::harden()?;
    if holds() == Some(true) {
        Ok(())
    } else {
        Err(Stop::Failed("the self-test did not hold".to_owned()))
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn it_holds() {
        assert_eq!(super::holds(), Some(true));
    }
}
