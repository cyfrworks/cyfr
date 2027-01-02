// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whether the person is there, as polkit asks them.

use std::future::poll_fn;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::task::Poll;
use std::thread;
use std::time::Duration;

use ed25519_dalek::{Verifier as _, VerifyingKey};
use prism_host::app::NAME;
use prism_host::commands::Command;
use prism_host::keys::{Attended, CardFace, ConfirmRecord, Presence, PresenceError, PresenceKind};
use prism_host::lock::Keys;
use prism_host::outside::{Clock as _, SystemClock, SystemDraw};
use prism_host::prima::identity::grammar::Home;
use prism_host::prima::{CardId, json};
use prism_host::system::card::Card;
use prism_host::system::port::{AccountFace, HomeFace, ToSystem};
use prism_host::system::{Act, GUARD_MS, Place, Surface, Waits};
use prism_host::testkit::{FakeLockWatch, confirm_signing, face_of};
use zeroize::Zeroizing;

use crate::person::{Computer, PASSWORD, Window, attempt, sh, step, until};

/// Lets everybody do what the app has polkit ask for, and asks nobody.
fn lets_all() -> String {
    format!(
        "polkit.addRule(function(action) {{ \
        if (action.id == \\\"{NAME}.sign\\\") return polkit.Result.YES; }});"
    )
}

pub fn proof(computer: &Computer) {
    println!("The person's presence");
    let app = computer.starts();
    let presence = &*app.platform.presence;
    let holder = &app.platform.holder;
    let key = holder.create_pending(&attempt()).unwrap();
    holder.adopt().unwrap();
    let home = Home::parse("https://alice.example").unwrap();
    let record = ConfirmRecord::read(&confirm_signing(&home, "Store", 1), &home).unwrap();

    step("whoever types their password is there, and the change is signed");
    assert_eq!(presence.available(), PresenceKind::DeviceCredential);
    let face = face_of(&record, 1);
    let came = meanwhile(presence, &face, || {
        computer.answers(Window::POLKIT, PASSWORD);
    });
    let signature = holder.sign_confirmation(came.unwrap(), &record).unwrap();
    let key = VerifyingKey::from_bytes(&key.0).unwrap();
    let signature = ed25519_dalek::Signature::from_bytes(&signature.0);
    assert!(key.verify(&record.message(), &signature).is_ok());

    step("each is asked anew, and one who puts it off is not there");
    let came = meanwhile(presence, &face, || {
        computer.answers(Window::POLKIT, "Escape");
    });
    assert_eq!(came.err(), Some(PresenceError::Cancelled));

    step("a card whose person puts it off says that nobody answered");
    let watch = Arc::new(FakeLockWatch::unlocked());
    let keys = Keys::new(holder.clone(), watch, Box::new(|_| ()));
    let mut desk = Desk::asking(&home);
    let face = desk.signs();
    let came = meanwhile(presence, &face, || {
        computer.answers(Window::POLKIT, "Escape");
    });
    let now = desk.clock.now().steady;
    let acts = desk.surface.decided(face.decision, came, &keys, now);
    assert_eq!(desk.hears(&acts), ["card", "say not_answered"]);

    step("signed again it asks for as long as the card may be answered, and goes with that");
    let face = desk.signs();
    let is_over = AtomicBool::new(false);
    thread::scope(|scope| {
        let prompt = scope.spawn(|| prompted(presence, &face, &is_over));
        until("the window", || Window::POLKIT.is_up());
        // They are slow, and their card runs out as they type.
        sh("xdotool key l o v e");
        thread::sleep(STANDS);
        let now = desk.clock.now().steady;
        assert!(desk.surface.tick(now).is_empty() && Window::POLKIT.is_up());
        let acts = desk.surface.card(place(&home), card(&home, "expired"), now);
        assert!(matches!(acts[0], Act::EndPrompt(number) if number == face.decision));
        assert_eq!(desk.hears(&acts), ["close Expired", "page"]);
        is_over.store(true, Ordering::Release);
        assert!(prompt.join().unwrap().is_none());
    });
    until("the window is gone", || !Window::POLKIT.is_up());

    step("where a rule lets everybody through, nobody is there");
    let rule = "/etc/polkit-1/rules.d/00-everybody.rules";
    sh(&format!("echo \"{}\" | sudo tee {rule}", lets_all()));
    until("the rule is in force", || {
        presence.available() == PresenceKind::None
    });
    let came = meanwhile(presence, &face, || ());
    assert_eq!(came.err(), Some(PresenceError::Unavailable));
    sh(&format!("sudo rm {rule}"));
    until("the rule is gone", || {
        presence.available() == PresenceKind::DeviceCredential
    });

    step("nor is anybody where the desktop has no window for it");
    sh("systemctl --user stop polkit-window");
    let came = meanwhile(presence, &face, || ());
    assert_eq!(came.err(), Some(PresenceError::Unavailable));

    holder.destroy_device().unwrap();
}

/// How long the prompt is left standing: the person is as slow as they are.
const STANDS: Duration = Duration::from_secs(3);

fn place(home: &Home) -> Place {
    Place {
        home: home.clone(),
        at: home.clone(),
        epoch: 1,
        face: HomeFace {
            name: "Alice".to_owned(),
            origin: home.as_str().to_owned(),
            account: AccountFace {
                id: "per_1".to_owned(),
                name: None,
            },
        },
    }
}

/// The card that `home` asks a signature with, as it is `state`.
fn card(home: &Home, state: &str) -> Card {
    let (id, signing) = (CardId::mint(1, [1; 10]), confirm_signing(home, "Store", 1));
    let card = format!(
        r#"{{"card": "{id}", "revision": 0, "kind": "fresh_confirmation", "state": "{state}",
        "title": "Store this credential", "facts": [], "verdicts": ["cancel", "sign"],
        "signing": "{signing}"}}"#
    );
    Card::read(&json::read(card.as_bytes()).unwrap()).unwrap()
}

/// The host's surface with that card on it, which a call of this app waits
/// for, and its person at its document.
struct Desk {
    surface: Surface,
    clock: SystemClock,
    instance: u64,
    token: String,
}

impl Desk {
    fn asking(home: &Home) -> Self {
        let mut desk = Self {
            surface: Surface::new(Arc::new(SystemDraw)),
            clock: SystemClock::start(),
            instance: 0,
            token: String::new(),
        };
        let now = desk.clock.now().steady;
        let card = card(home, "open");
        desk.surface.own(home, card.id, Waits::default(), now);
        let acts = desk.surface.card(place(home), card, now);
        let [Act::Create(instance)] = acts[..] else {
            panic!("{acts:?}");
        };
        desk.instance = instance;
        desk.surface.has_front(true, now);
        let acts = desk.surface.listen(instance, now);
        assert_eq!(desk.hears(&acts), ["card"]);
        desk
    }

    /// What its document is told, but for what takes another's place.
    fn hears(&mut self, acts: &[Act]) -> Vec<String> {
        let told = acts.iter().filter_map(|act| match act {
            Act::Tell(told) => Some(told),
            _ => None,
        });
        let mut heard = Vec::new();
        for told in told {
            heard.push(match told {
                ToSystem::Card { showing, .. } => {
                    self.token.clone_from(&showing.token);
                    "card".to_owned()
                }
                ToSystem::Page { .. } => "page".to_owned(),
                ToSystem::Say { refusal, .. } => {
                    format!("say {}", refusal.refusal().reason.as_str())
                }
                ToSystem::Close { why, .. } if format!("{why:?}") == "Replaced" => continue,
                ToSystem::Close { why, .. } => format!("close {why:?}"),
                other => format!("{other:?}"),
            });
        }
        heard
    }

    /// Their press on *Sign*, once the card has stood: what the system is to
    /// ask.
    fn signs(&mut self) -> CardFace {
        thread::sleep(Duration::from_millis(GUARD_MS));
        let now = self.clock.now().steady;
        let armed = self.surface.tick(now);
        assert_eq!(self.hears(&armed), ["arm"]);
        let press = format!(
            r#"{{"t": "verdict", "token": "{}", "arm": 1, "verdict": "sign"}}"#,
            self.token
        );
        let press = Zeroizing::new(press);
        let mut acts = self
            .surface
            .respond(self.instance, Command::SystemVerdict, press, now);
        match acts.pop() {
            Some(Act::Prompt(face)) => face,
            other => panic!("{other:?}"),
        }
    }
}

/// What the prompt for `face` comes to while the person `does` something.
fn meanwhile(
    presence: &dyn Presence,
    face: &CardFace,
    does: impl FnOnce(),
) -> Result<Attended, PresenceError> {
    let is_over = AtomicBool::new(false);
    thread::scope(|scope| {
        let prompt = scope.spawn(|| prompted(presence, face, &is_over));
        does();
        prompt.join().unwrap().unwrap()
    })
}

/// What it comes to, or none once it `is_over`, when it is let go of.
fn prompted(
    presence: &dyn Presence,
    face: &CardFace,
    is_over: &AtomicBool,
) -> Option<Result<Attended, PresenceError>> {
    zbus::block_on(async {
        let mut confirm = presence.confirm(face);
        poll_fn(|cx| {
            if is_over.load(Ordering::Acquire) {
                return Poll::Ready(None);
            }
            thread::sleep(Duration::from_millis(5));
            cx.waker().wake_by_ref();
            confirm.as_mut().poll(cx).map(Some)
        })
        .await
    })
}
