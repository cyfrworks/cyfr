// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `send`: one request with the credential placed in it.

use std::net::SocketAddr;

use prima::Generation;
use prima::mask::Forms;
use prima::teller::{
    Answer, Control, Flow, Frame, Held, Owed, Placement, RequestHead, SendLimits, TellerRefusal,
};
use tokio::sync::mpsc;

use crate::document;
use crate::http::{Failed, Head, Said, Sending, Upload};
use crate::log::Entry;
use crate::request::{self, Carries, Ready};
use crate::teller::{Ended, Sent, Teller};
use crate::wire::{Home, Turn};

/// A request to send, as its job says it.
pub(crate) struct Send {
    pub(crate) generation: Generation,
    pub(crate) held: Held,
    pub(crate) head: RequestHead,
    pub(crate) address: SocketAddr,
    pub(crate) placement: Placement,
    pub(crate) field: Option<String>,
    pub(crate) limits: SendLimits,
}

impl Teller {
    /// Every rule a request is held to, in order: the opening, the
    /// envelope, whether a credential of its kind goes there at all, and
    /// then the request itself. The kind is asked first of the request's
    /// rules: a credential placed in a path is part of what the binding is
    /// asked about, and a home that could place any there would learn by
    /// the refusal whether it guessed one.
    fn ready(&self, job: &Send) -> Result<(Ready, Forms), TellerRefusal> {
        let binding = &job.held.binding;
        let credential = self.opened(job.generation, &job.held)?;
        if !job.placement.takes(binding.kind) {
            return Err(TellerRefusal::KindRefused);
        }
        let text = credential.attached(job.field.as_deref());
        let text = text.ok_or(TellerRefusal::FieldAbsent)?;
        let ready = request::ready(
            binding,
            &self.policy,
            Carries::Credential(&job.placement, text),
            &job.head,
            job.address,
        )?;
        Ok((self.dialed(ready), document::forms(&[credential])))
    }

    /// Sends one request and answers what comes back. Both bodies move at
    /// once, each held to its credit, and whichever way this ends the
    /// connection to the upstream ends with it.
    pub(crate) async fn send(
        &self,
        home: &mut Home,
        job: Send,
        entry: &mut Entry,
        sent: &Sent,
    ) -> Result<(), Ended> {
        let (ready, mask) = self.ready(&job)?;
        let upload = Upload::of(job.limits.request_bytes);
        let (tell, mut heard) = mpsc::channel(1);
        let upstream = Sending {
            ready,
            upload: upload.clone(),
            mask: &mask,
            tls: self.policy.tls(),
            response_bytes: job.limits.response_bytes,
            leave: &self.leave,
            goes_out: || self.goes_out(job.held.binding.home, job.generation, sent),
        }
        .run(tell);
        tokio::pin!(upstream);

        let mut running = true;
        let mut owed = Owed::default();
        // What the upstream said and the home has not been told.
        let mut left: Vec<u8> = Vec::new();
        loop {
            home.say_from(&mut left)?;
            // What the upstream said next is heard once the home has all it
            // was told before: a head is not lost to an end that follows it
            // at once.
            let is_told = left.is_empty() && home.has_said_all();
            tokio::select! {
                turn = home.turn() => match turn? {
                    Turn::Written => {}
                    Turn::Took(Frame::Data(bytes)) => {
                        entry.request_bytes += bytes.len() as u64;
                        if entry.request_bytes > job.limits.request_bytes {
                            return Err(TellerRefusal::TooLarge.into());
                        }
                        upload.push(&bytes);
                    }
                    Turn::Took(Frame::Control(control)) => {
                        if *control == Control::Flow(Flow::End) {
                            upload.end();
                        }
                    }
                },
                passed = upload.passed() => {
                    if let Some(ack) = owed.take(passed) {
                        home.say(ack)?;
                    }
                }
                said = heard.recv(), if is_told => match said {
                    Some(Said::Head(Head { status, headers })) => {
                        entry.status = Some(status);
                        home.say(Answer::Head { status, headers })?;
                    }
                    Some(Said::Data(bytes)) => {
                        entry.response_bytes += bytes.len() as u64;
                        left = bytes;
                    }
                    Some(Said::End) => {
                        home.say(Flow::End)?;
                        return Ok(());
                    }
                    Some(Said::Failed(why)) => return Err(why.into()),
                    None => return Err(Failed::Cut.into()),
                },
                () = &mut upstream, if running => running = false,
            }
        }
    }
}
