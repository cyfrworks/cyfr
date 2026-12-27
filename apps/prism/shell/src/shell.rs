// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The host's state behind the windows, and its acts carried out one after
//! another.

use std::collections::{BTreeMap, VecDeque};
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use prism_host::assets::DESK_CACHE_BYTES;
use prism_host::catalog::Catalog;
use prism_host::commands::{Command, MAIN, SYSTEM};
use prism_host::lock::Keys;
use prism_host::outside::{Clock as _, Millis, SystemClock, SystemDraw};
use prism_host::realm::{Act, Homes};
use prism_host::refusals::Fault;
use semver::Version;
use tauri::ipc::{Channel, InvokeResponseBody};
use tauri::{AppHandle, Manager as _};
use tokio::sync::Notify;

use crate::{Parts, windows};

fn held<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

pub struct Shell {
    app: AppHandle,
    parts: Parts,
    homes: Mutex<Homes>,
    /// What the host said and is not done yet. It is filled while the host's
    /// state is held, so its order is the order things happened in.
    acts: Mutex<VecDeque<Act>>,
    /// Held by whoever carries them out.
    carrying: Mutex<()>,
    /// The generation each WebView there is was made under.
    made: Mutex<BTreeMap<&'static str, u64>>,
    /// The channel each has handed over.
    channels: Mutex<BTreeMap<&'static str, (u64, Channel)>>,
    changed: Notify,
}

impl Shell {
    pub(crate) fn new(app: AppHandle, parts: Parts) -> Self {
        let told = app.clone();
        let on = Box::new(move |state| {
            // It is watched from before there is a shell to tell. The key is
            // held to the state itself, read at each signature.
            if let Some(shell) = told.try_state::<Self>() {
                shell.with(|homes, now| homes.device(state, now));
            }
        });
        let keys = Keys::new(parts.holder.clone(), parts.watch.clone(), on);
        let release = Version::parse(env!("CARGO_PKG_VERSION")).expect("a package has a version");
        let homes = Homes::new(
            Catalog::GENERATED,
            release,
            std::sync::Arc::new(SystemDraw),
            keys,
            DESK_CACHE_BYTES,
        );
        Self {
            app,
            parts,
            homes: Mutex::new(homes),
            acts: Mutex::default(),
            carrying: Mutex::default(),
            made: Mutex::default(),
            channels: Mutex::default(),
            changed: Notify::new(),
        }
    }

    pub(crate) fn begin(&self) {
        windows::clear(&self.app);
        let app = self.app.clone();
        tauri::async_runtime::spawn(async move {
            loop {
                let shell = app.state::<Self>();
                let wait = Duration::from_millis(shell.wait());
                // Whatever happens first: something is due, or what is due
                // has changed.
                let _ = tokio::time::timeout(wait, shell.changed.notified()).await;
                shell.with(Homes::tick);
            }
        });
        self.parts.rest.begin(self);
    }

    /// How long until the host has something to do by itself.
    fn wait(&self) -> Millis {
        const LONGEST_MS: Millis = 60_000;
        let now = SystemClock.now();
        let due = held(&self.homes).due(now);
        due.map_or(LONGEST_MS, |due| {
            due.saturating_sub(now).clamp(1, LONGEST_MS)
        })
    }

    /// Tells the host something, and does what it says.
    pub fn with(&self, then: impl FnOnce(&mut Homes, Millis) -> Vec<Act>) {
        {
            let mut homes = held(&self.homes);
            let acts = then(&mut homes, SystemClock.now());
            if acts.is_empty() {
                return;
            }
            held(&self.acts).extend(acts);
        }
        self.changed.notify_one();
        self.carry_all();
    }

    /// Carries out what waits, unless another thread is at it, which then
    /// does this too.
    fn carry_all(&self) {
        while !held(&self.acts).is_empty() {
            let Ok(_carrying) = self.carrying.try_lock() else {
                return;
            };
            while let Some(act) = { held(&self.acts).pop_front() } {
                self.carry(act);
            }
        }
    }

    fn carry(&self, act: Act) {
        match act {
            Act::Net { home, net } => net.carry(&home, &*self.parts.transport),
            Act::CreateMain { generation, .. } => self.make(MAIN, generation),
            Act::CreateSystem { instance } => self.make(SYSTEM, instance),
            Act::DestroyMain { .. } => self.unmake(MAIN),
            Act::DestroySystem { .. } => self.unmake(SYSTEM),
            Act::ToMain {
                generation,
                payload,
            } => {
                let body = if payload.bytes.is_empty() {
                    InvokeResponseBody::Json(payload.json)
                } else {
                    InvokeResponseBody::Raw(payload.encode())
                };
                self.send(MAIN, generation, body);
            }
            Act::ToSystem { instance, text } => {
                self.send(SYSTEM, instance, InvokeResponseBody::Json(text));
            }
            Act::Prompt(face) => {
                let app = self.app.clone();
                let presence = self.parts.presence.clone();
                tauri::async_runtime::spawn(async move {
                    let came = presence.confirm(&face).await;
                    let shell = app.state::<Self>();
                    shell.with(|homes, now| homes.decided(face.decision, came, now));
                });
            }
            act @ (Act::EndPrompt(_)
            | Act::Compose { .. }
            | Act::Do { .. }
            | Act::Agreed { .. }
            | Act::Browse { .. }
            | Act::GiveUp { .. }
            | Act::Submitted { .. }
            | Act::Mismatch { .. }
            | Act::Revoked { .. }
            | Act::Renew(_)) => self.parts.rest.carry(self, act),
        }
    }

    /// Has a WebView made under `generation`, which it is known by before
    /// its document can call anything.
    fn make(&self, label: &'static str, generation: u64) {
        held(&self.made).insert(label, generation);
        let app = self.app.clone();
        // A window that cannot be made is one that is gone: the host makes
        // it again when there is something to show.
        let _ = self.app.run_on_main_thread(move || {
            if windows::make(&app, label, generation).is_err() {
                app.state::<Self>().gone(label, generation);
            }
        });
    }

    fn unmake(&self, label: &'static str) {
        held(&self.channels).remove(label);
        let app = self.app.clone();
        let _ = self.app.run_on_main_thread(move || {
            if let Some(window) = app.get_webview_window(label) {
                let _ = window.destroy();
            }
        });
    }

    /// The WebView made under `generation` is gone.
    pub(crate) fn gone(&self, label: &'static str, generation: u64) {
        {
            let mut made = held(&self.made);
            if made.get(label) == Some(&generation) {
                made.remove(label);
            }
        }
        held(&self.channels).retain(|of, (it, _)| *of != label || *it != generation);
        self.with(|homes, now| {
            if label == MAIN {
                homes.main_gone(generation, now)
            } else {
                homes.system_gone(generation, now)
            }
        });
    }

    fn send(&self, label: &'static str, generation: u64, body: InvokeResponseBody) {
        let channel = held(&self.channels)
            .get(label)
            .filter(|(of, _)| *of == generation)
            .map(|(_, channel)| channel.clone());
        if let Some(channel) = channel {
            // One that is not delivered is its WebView's end, which is told
            // by its window.
            let _ = channel.send(body);
        }
    }

    /// The generation the WebView of `label` was made under.
    pub(crate) fn made(&self, label: &str) -> Option<u64> {
        held(&self.made).get(label).copied()
    }

    pub(crate) fn current(&self, command: Command) -> Option<u64> {
        held(&self.homes).current(command)
    }

    pub(crate) fn bridge_listen(&self, generation: u64, channel: Channel) -> Result<(), Fault> {
        let mut taken = Ok(());
        self.with(|homes, _| match homes.bridge_listen(generation) {
            Ok(acts) => {
                held(&self.channels).insert(MAIN, (generation, channel));
                acts
            }
            Err(fault) => {
                taken = Err(fault);
                Vec::new()
            }
        });
        taken
    }

    pub(crate) fn bridge_post(&self, generation: u64, message: &str) -> Result<(), Fault> {
        let mut taken = Ok(());
        self.with(|homes, now| {
            homes
                .bridge_post(generation, message, now)
                .unwrap_or_else(|fault| {
                    taken = Err(fault);
                    Vec::new()
                })
        });
        taken
    }

    pub(crate) fn system_listen(&self, instance: u64, channel: Channel) {
        self.with(|homes, now| {
            // Of a second registration the host tears the surface down, and
            // what it was given goes with it.
            held(&self.channels).insert(SYSTEM, (instance, channel));
            homes.system_listen(instance, now)
        });
    }
}
