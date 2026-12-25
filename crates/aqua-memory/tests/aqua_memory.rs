// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Memory as `cyfrd` sees it.

use std::sync::Arc;

use aqua_core::{CapturedMessage, MessageKind};
use aqua_memory::testkit::FakeCaptureSource;
use aqua_memory::{CaptureScope, CaptureSource};
use arca::{Lane, testkit};
use prima::{MessageId, Refusal, Revision, ScopeId, ScopeSet};
use sanctum::testing::{athanor_of, people};

#[tokio::test]
async fn a_message_is_read_from_its_own_scope_alone() {
    let me = people().seated[0];
    let (own, thread) = (athanor_of(me), people().thread);
    let message = CapturedMessage {
        id: MessageId::mint(1, [1; 10]),
        revision: Revision(1),
        kind: MessageKind::Person,
        text: "Hi".to_owned(),
        source_scopes: ScopeSet::new(),
    };
    let id = message.id;
    let source: Arc<dyn CaptureSource> =
        Arc::new(FakeCaptureSource::default().message(ScopeId::Shared(thread), message.clone()));
    let store = testkit::store();
    let read = store.write(Lane::Normal, move |tx| {
        let (grant, seat) = (testkit::athanor(tx, own), testkit::seated(tx, thread, me));
        let in_thread = source.message(tx, CaptureScope::Shared(&seat), id)?;
        let in_own = source.message(tx, CaptureScope::Athanor(&grant), id)?;
        Ok::<_, Refusal>((in_thread, in_own))
    });
    assert_eq!(read.await, Ok((Some(message), None)));
}
