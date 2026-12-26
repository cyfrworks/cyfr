// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A body checked against the MAC it came with.

use prima::b64;
use prima::teller::{Answer, Control, CredentialKind, Flow, Frame, Held, Job, MacScheme};

use crate::support::{Authority, binding_of, opening};
use crate::{Rig, run};

/// RFC 4231's second case: the key `Jefe`.
const SIGNED: &str = "what do ya want for nothing?";
const MAC: &str = "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843";

async fn verified(rig: &Rig, held: &Held, signature: String, pieces: &[&[u8]]) -> bool {
    let mut client = rig.connect();
    client
        .say(Job::Verify {
            generation: opening(1),
            binding: held.binding.clone(),
            envelope: held.envelope.clone(),
            scheme: MacScheme::HmacSha256,
            signature,
        })
        .await;
    for piece in pieces {
        while client.exchange.room(prima::teller::End::Home) < piece.len() {
            assert!(matches!(
                client.hear_word().await,
                Control::Flow(Flow::Ack { .. })
            ));
        }
        client.say(Frame::Data(piece.to_vec())).await;
    }
    client.say(Flow::End).await;
    loop {
        match client.hear_word().await {
            Control::Answer(Answer::Verified { valid }) => return valid,
            Control::Flow(Flow::Ack { .. }) => {}
            other => panic!("{other:?}"),
        }
    }
}

#[test]
fn a_signature_is_the_secrets_or_is_not() {
    run(async {
        let rig = Rig::new(None, &Authority::new());
        let signing = binding_of(CredentialKind::Signing, "hooks.example.com", false);
        let held = rig.hold(&signing, r#"{"value":"Jefe"}"#).await;
        let mac = prima::testkit::unhex(&MAC.into());
        let signed = SIGNED.as_bytes();
        let (one, two) = signed.split_at(9);
        let right = b64::encode_url(&mac);
        assert!(verified(&rig, &held, right.clone(), &[signed]).await);
        assert!(verified(&rig, &held, right.clone(), &[one, two]).await);

        assert!(!verified(&rig, &held, right.clone(), &[one]).await);
        assert!(!verified(&rig, &held, right, &[]).await);
        for at in [0, 31] {
            let mut other = mac.clone();
            other[at] ^= 1;
            assert!(!verified(&rig, &held, b64::encode_url(&other), &[signed]).await);
        }
        // Its beginning, nothing, more than it, and no base64.
        let longer = [mac.as_slice(), &[0]].concat();
        for other in [&mac[..16], &[], &longer] {
            assert!(!verified(&rig, &held, b64::encode_url(other), &[signed]).await);
        }
        assert!(!verified(&rig, &held, MAC.to_owned() + "=", &[signed]).await);
    });
}

/// Longer than may be in flight: what goes by is acknowledged.
#[test]
fn a_long_body_is_checked_whole() {
    run(async {
        use hmac::{Hmac, KeyInit as _, Mac as _};
        let rig = Rig::new(None, &Authority::new());
        let signing = binding_of(CredentialKind::Signing, "hooks.example.com", false);
        let mut drawn = [0; 24];
        getrandom::fill(&mut drawn).unwrap();
        let secret = b64::encode_url(&drawn);
        let held = rig
            .hold(&signing, &format!(r#"{{"value":"{secret}"}}"#))
            .await;
        let body = vec![7; 3 * 1024 * 1024];
        let mut mac = Hmac::<sha2::Sha256>::new_from_slice(secret.as_bytes()).unwrap();
        mac.update(&body);
        let signature = b64::encode_url(&mac.finalize().into_bytes());
        let pieces: Vec<_> = body.chunks(prima::teller::MAX_FRAME_BYTES).collect();
        assert!(verified(&rig, &held, signature, &pieces).await);
    });
}
