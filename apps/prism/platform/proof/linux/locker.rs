// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A desktop's own locker, by the name, the one question and the one signal
//! that Cinnamon's, MATE's and Xfce's each have on the person's bus. It is a
//! stand-in: a real one brings its whole desktop.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;

use zbus::blocking::{Connection, MessageIterator};
use zbus::message::Type;

pub struct Locker {
    bus: Connection,
    name: String,
    is_in_front: Arc<AtomicBool>,
}

impl Locker {
    #[expect(
        clippy::disallowed_methods,
        reason = "it answers for as long as its connection stands"
    )]
    pub fn starts(of: &str) -> Self {
        let bus = Connection::session().unwrap();
        let is_in_front = Arc::new(AtomicBool::new(false));
        let (answers, says) = (bus.clone(), is_in_front.clone());
        let asked = MessageIterator::from(&bus);
        thread::spawn(move || {
            for message in asked.map_while(Result::ok) {
                let header = message.header();
                let member = header.member().map(|it| it.as_str());
                if message.message_type() == Type::MethodCall && member == Some("GetActive") {
                    let _ = answers.reply(&header, &says.load(Ordering::Acquire));
                }
            }
        });
        let name = format!("org.{of}.ScreenSaver");
        bus.request_name(name.as_str()).unwrap();
        Self {
            bus,
            name,
            is_in_front,
        }
    }

    pub fn is_in_front(&self, is: bool) {
        self.is_in_front.store(is, Ordering::Release);
        let path = format!("/{}", self.name.replace('.', "/"));
        let of = self.name.as_str();
        let says = "ActiveChanged";
        self.bus
            .emit_signal(None::<&str>, path, of, says, &is)
            .unwrap();
    }
}

impl Drop for Locker {
    fn drop(&mut self) {
        let _ = self.bus.release_name(self.name.as_str());
        let _ = self.bus.clone().close();
    }
}
