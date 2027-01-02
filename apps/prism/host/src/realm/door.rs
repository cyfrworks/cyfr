// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the two sockets of a home have to do with each other. Its device's
//! channel is dialed first, and unlocks the session that `/sync` goes under.
//! What is over on `/sync` is unlocked over the channel again, and where the
//! home ends the device neither goes on.

use prima::device::login::Unnamed;
use prima::device::wire::Admission;
use prima::identity::grammar::{Address, Home};
use prima::websocket::Closed;

use super::{Act, Enrolled, HeldBack, Homes, SignedOut};
use crate::channel::{self, Channel, Device, Door};
use crate::outside::Now;
use crate::sync::{Older, State};
use crate::transport::{Line, Net, Socket, Unmet};
use crate::whose::Met;

impl Enrolled {
    /// The last socket of `line` that was dialed.
    pub(super) fn socket(&self, line: Line) -> Socket {
        let nth = self.sockets[line as usize];
        Socket { line, nth }
    }

    /// The next one, whose number is the one after `last`.
    pub(super) fn dials(&mut self, line: Line, last: &mut u64) -> Net {
        *last += 1;
        self.sockets[line as usize] = *last;
        Net::Dial(self.socket(line))
    }

    pub(super) fn sends(&self, line: Line, text: crate::wire::Text) -> Net {
        Net::Send(self.socket(line), text)
    }

    pub(super) fn closes(&self, line: Line) -> Net {
        Net::Close(self.socket(line))
    }
}

impl Homes {
    /// Goes to a home, with what lets its person in where they are new there,
    /// and stays with it. No home is gone to for a person who has not signed
    /// in, whatever their account's log lists and whatever the caller holds.
    pub fn connect(
        &mut self,
        home: &Home,
        admission: Option<Admission>,
        now: Now,
    ) -> Result<Vec<Act>, SignedOut> {
        if self.is_signed_in() {
            let start = |channel: &mut Channel, device: &Device<'_>| {
                channel.start(admission, device, now.steady)
            };
            Ok(self.at_the_door(home, now, start))
        } else {
            Err(SignedOut)
        }
    }

    /// Does something with a home's channel, and everything that follows.
    /// Nothing is asked of the device for a person who is signed out.
    pub(super) fn at_the_door(
        &mut self,
        home: &Home,
        now: Now,
        then: impl FnOnce(&mut Channel, &Device<'_>) -> Vec<channel::Out>,
    ) -> Vec<Act> {
        let account = self.sign_in.account().filter(|it| it.signed_in);
        let (Some(at), Some(account)) = (self.at(home), account) else {
            return Vec::new();
        };
        let enrolled = &mut self.homes[at];
        let at_home = enrolled.routes.by().home();
        let device = Device {
            keys: &self.keys,
            home: &at_home,
            account: account.identifier,
            directory: self.sign_in.directory(),
            name: &self.device,
        };
        let out = then(&mut enrolled.channel, &device);
        let mut acts = Vec::new();
        self.passed(home, out, now, &mut acts);
        self.follow_rows(now, &mut acts);
        self.tell(&mut acts);
        acts
    }

    fn passed(&mut self, home: &Home, out: Vec<channel::Out>, now: Now, acts: &mut Vec<Act>) {
        for out in out {
            let Some(at) = self.at(home) else {
                return;
            };
            match &out {
                channel::Out::Look => {
                    self.goes_there(home, now, acts);
                    self.homes[at].routes.looks();
                }
                // It is dialed by the way that its page was read by.
                channel::Out::Dial if self.homes[at].routes.goes_on() => {}
                channel::Out::Dial => self.goes_there(home, now, acts),
                _ => {}
            }
            let enrolled = &mut self.homes[at];
            let net = match out {
                channel::Out::Look => Net::Look,
                channel::Out::Dial => enrolled.dials(Line::Device, &mut self.last),
                channel::Out::Send(text) => enrolled.sends(Line::Device, text),
                channel::Out::Close => enrolled.closes(Line::Device),
                channel::Out::Redeem(ticket) => {
                    self.last += 1;
                    enrolled.ticket = self.last;
                    let number = self.last;
                    Net::Redeem { number, ticket }
                }
                channel::Out::Leave => Net::Leave,
                channel::Out::Knows(key) => Net::Knows(key),
                channel::Out::Unlocked => {
                    let out = enrolled.sync.start(now.steady);
                    self.synced(home, out, now, acts);
                    continue;
                }
                channel::Out::Stands => {
                    self.is_met(home, acts);
                    continue;
                }
                channel::Out::Ways(ways) => {
                    self.told_ways(home, *ways, now, acts);
                    continue;
                }
                channel::Out::Confirm(request) => {
                    self.is_to_confirm(home, *request, now, acts);
                    continue;
                }
                channel::Out::Listed(is_its) => {
                    self.listed_as(home, is_its, acts);
                    continue;
                }
                channel::Out::Door(door) => {
                    if let Door::Elsewhere(_) = door {
                        enrolled.routes.misses();
                    }
                    // Nothing is said of one way while another may lead there.
                    let has_more = enrolled.routes.has_more(now.wall) && !enrolled.channel.brings();
                    if door.is_of_one_way() && has_more {
                        continue;
                    }
                    // It lets the device in: its session is on its way.
                    let is_in = matches!(door, Door::Admitted(_));
                    if is_in && enrolled.sync.state() == State::SignedOut {
                        acts.extend(self.with(home, now, |sync| sync.stop(State::Lost)));
                    }
                    // It has answered, and lets nobody in for now.
                    if matches!(
                        door,
                        Door::NoHome | Door::OtherDirectory | Door::Refused { .. } | Door::Waits(_)
                    ) {
                        self.ends(home, State::SignedOut, now, acts);
                    }
                    if let Door::Waits(_) = door {
                        self.is_met(home, acts);
                    }
                    // Their account may list this device no longer.
                    let asks_account = matches!(door, Door::Refused { .. } | Door::NotConfirmed(_));
                    if is_in {
                        self.homes[at].held_back.clear();
                    } else if asks_account && self.looks_first(home, now, acts)
                        || !self.homes[at].held_back.is_empty()
                    {
                        self.homes[at].held_back.push(HeldBack::Came(door));
                        continue;
                    }
                    self.came(home, door, now, acts);
                    if asks_account {
                        self.check_account(now, acts);
                    }
                    continue;
                }
                channel::Out::Revoked => {
                    self.ends(home, State::SignedOut, now, acts);
                    if self.looks_first(home, now, acts) {
                        self.homes[at].held_back.push(HeldBack::Ended);
                    } else {
                        self.ended_by(home, now, acts);
                        self.check_account(now, acts);
                    }
                    // It says hello once more: only then does the home say by
                    // what that was, and how the device comes back.
                    acts.extend(self.at_the_door(home, now, |channel, device| {
                        channel.start(None, device, now.steady)
                    }));
                    continue;
                }
            };
            let home = home.clone();
            acts.push(Act::Net { home, net });
        }
    }

    /// The home's session is over, its connection with it, and it stands as
    /// `state`.
    pub(super) fn ends(&mut self, home: &Home, state: State, now: Now, acts: &mut Vec<Act>) {
        self.session_over(home, state != State::SignedOut, now, acts);
        acts.extend(self.with(home, now, |sync| sync.stop(state)));
        // Whoever is signed in there next may be another: nothing that was
        // being written is kept for them, nor for a page that is made anew, as
        // nothing stands on the surface for them (`Surface::over`).
        // The application lets go of it too, and can say so no more by then.
        if let Some(at) = self.at(home).filter(|_| state == State::SignedOut) {
            self.homes[at].owed.clear();
            self.homes[at].draft = None;
            self.hushes(at, acts);
        }
    }

    /// Leaves a home, for good.
    pub(super) fn leave_home(&mut self, home: &Home, now: Now, acts: &mut Vec<Act>) {
        self.ends(home, State::SignedOut, now, acts);
        if let Some(at) = self.at(home) {
            self.waits_for_nothing(at);
            let out = self.homes[at].channel.stop();
            self.passed(home, out, now, acts);
        }
    }

    /// The device is locked, or goes to sleep: no session goes on, and nothing
    /// is dialed until it is woken.
    pub(super) fn rest(&mut self, now: Now, acts: &mut Vec<Act>) {
        for home in self.origins() {
            self.rests(&home, now, acts);
        }
    }

    /// The same, of one home.
    pub(super) fn rests(&mut self, home: &Home, now: Now, acts: &mut Vec<Act>) {
        let Some(at) = self.at(home) else {
            return;
        };
        if self.homes[at].channel.is_off() {
            return;
        }
        self.ends(home, State::Lost, now, acts);
        let out = self.homes[at].channel.rest();
        self.homes[at].routes.begins_anew();
        self.passed(home, out, now, acts);
    }

    // ----- What the network brings.

    fn is_last(&self, home: &Home, socket: Socket) -> bool {
        let last = self.at(home).map(|at| self.homes[at].socket(socket.line));
        last == Some(socket)
    }

    /// A socket is open, and was come by so.
    pub fn opened(&mut self, home: &Home, socket: Socket, met: Met, now: Now) -> Vec<Act> {
        if !self.is_last(home, socket) {
            return Vec::new();
        }
        match socket.line {
            Line::Device => self.at_the_door(home, now, |channel, device| {
                channel.opened(met, device, now.steady)
            }),
            Line::Sync => self.with(home, now, |sync| sync.opened(now.steady)),
        }
    }

    /// A socket brought a message.
    pub fn text(&mut self, home: &Home, socket: Socket, text: &str, now: Now) -> Vec<Act> {
        if !self.is_last(home, socket) {
            return Vec::new();
        }
        match socket.line {
            Line::Device => self.at_the_door(home, now, |channel, device| {
                channel.text(text, device, now.steady)
            }),
            Line::Sync => {
                let mut acts = self.with(home, now, |sync| sync.text(text, now.steady));
                // It may have said which release it is.
                acts.extend(self.newer_again(now));
                acts
            }
        }
    }

    /// A socket closed, or never opened. `why` is what the home said of it.
    pub fn closed(
        &mut self,
        home: &Home,
        socket: Socket,
        why: Option<&Closed>,
        now: Now,
    ) -> Vec<Act> {
        if !self.is_last(home, socket) {
            return Vec::new();
        }
        match socket.line {
            Line::Device => {
                self.at_the_door(home, now, |channel, _| channel.closed(why, now.steady))
            }
            Line::Sync => self.with(home, now, |sync| sync.closed(now.steady)),
        }
    }

    /// The page on which a home names its people's directory, or none where
    /// it was not to be had.
    pub fn looked(
        &mut self,
        home: &Home,
        page: Option<Result<Address, Unnamed>>,
        now: Now,
    ) -> Vec<Act> {
        self.at_the_door(home, now, |channel, device| {
            channel.looked(page, device, now.steady)
        })
    }

    /// Nobody is met at a home for this: `socket` does not open, or where it is
    /// none, the page is not to be had.
    pub fn unmet(&mut self, home: &Home, socket: Option<Socket>, why: Unmet, now: Now) -> Vec<Act> {
        let Some(socket) = socket else {
            return self.at_the_door(home, now, |channel, _| channel.unmet(why, now.steady));
        };
        if !self.is_last(home, socket) {
            return Vec::new();
        }
        match socket.line {
            Line::Device => self.unmet(home, None, why, now),
            Line::Sync => {
                let mut acts = self.with(home, now, |sync| sync.closed(now.steady));
                // Nobody was told anything there either. That it is silent is told
                // by the channel.
                let door = match why {
                    Unmet::Untrusted => Door::Untrusted,
                    Unmet::NoHome | Unmet::Another => Door::Another,
                    Unmet::TooOld => Door::TooOld(Older::Home),
                    Unmet::Unrelayed => return acts,
                };
                let door = vec![channel::Out::Door(door)];
                acts.extend(self.at_the_door(home, now, |_, _| door));
                acts
            }
        }
    }

    /// Whether the ticket of this number came to a session.
    pub fn redeemed(&mut self, home: &Home, number: u64, came: bool, now: Now) -> Vec<Act> {
        let is_last = self
            .at(home)
            .is_some_and(|at| self.homes[at].ticket == number);
        if !is_last {
            return Vec::new();
        }
        self.at_the_door(home, now, |channel, _| channel.redeemed(came, now.steady))
    }
}
