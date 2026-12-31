// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `mask`: what an attempt or a session writes, without what it was
//! disclosed. What is looked for is made of the envelopes each time, so
//! that a teller started since masks as the one before it did.
//!
//! Whoever wrote the text was given what is looked for, and may be answered
//! line by line. So nothing of it waits here but an end that could begin a
//! value, and that until the next byte says. By what waits, the home that
//! passes the text on is told where a value begins (`SECURITY.md` §5.2).

use std::collections::VecDeque;

use prima::Generation;
use prima::teller::{Answer, Control, Flow, Frame, Held, MAX_DATA_BYTES, Owed};

use crate::document;
use crate::log::Entry;
use crate::teller::{Ended, Teller};
use crate::wire::{Home, Turn};

impl Teller {
    /// Masks one stream until it is over. A piece is taken, and given back
    /// its credit, once what the one before it came to was passed on. So where
    /// the home reads nothing it soon has no credit to write anything, and
    /// this holds no more than that: no other stream is asked for room.
    pub(crate) async fn mask(
        &self,
        home: &mut Home,
        generation: Generation,
        disclosed: &[Held],
        entry: &mut Entry,
    ) -> Result<(), Ended> {
        let forms = document::disclosed_forms(&self.disclosable(generation, disclosed)?);
        let _open = self.session()?;
        home.say(Answer::Masking)?;

        let mut stream = forms.stream();
        let mut waiting = VecDeque::<u8>::new();
        let mut owed = Owed::default();
        let mut left = Vec::new();
        let mut over = None;
        loop {
            home.say_from(&mut left)?;
            if left.is_empty() {
                if !waiting.is_empty() {
                    let next = waiting.len().min(MAX_DATA_BYTES);
                    let piece: Vec<u8> = waiting.drain(..next).collect();
                    left = stream.push(&piece);
                    entry.response_bytes += left.len() as u64;
                    if let Some(ack) = owed.take(piece.len()) {
                        home.say(ack)?;
                    }
                    continue;
                }
                if let Some(how) = over {
                    left = if how == Flow::Cut {
                        stream.cut()
                    } else {
                        stream.finish()
                    };
                    entry.response_bytes += left.len() as u64;
                    break;
                }
            }
            match home.turn().await? {
                Turn::Took(Frame::Data(bytes)) => {
                    entry.request_bytes += bytes.len() as u64;
                    waiting.extend(bytes);
                }
                Turn::Took(Frame::Control(control)) => {
                    if let Control::Flow(flow @ (Flow::End | Flow::Cut)) = *control {
                        over = Some(flow);
                    }
                }
                Turn::Written => {}
            }
        }
        home.say_from(&mut left)?;
        while !left.is_empty() {
            home.turn().await?;
            home.say_from(&mut left)?;
        }
        home.say(Flow::End)?;
        Ok(())
    }
}
