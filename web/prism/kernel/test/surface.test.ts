// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The desktop app's system surface against a host that says what a test
// scripts, and against every exchange of the vectors the real host is held
// to (contracts/vectors/system_port.json).

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { TAGLINE } from "../../shared/src/tagline.ts";
import { BACK_ON_LINUX } from "../../test/pressed.ts";
import { GUARD_MS, REST_MS } from "../src/guard.ts";
import type { HostPage } from "../src/wire/surface.ts";
import { type FakeElement, type Json } from "./fakes.ts";
import { alice, bob, settle, surfaced, vectors } from "./surfaced.ts";

/** Her account, as both hosts say one. */
const ALICE = "@alice (…593fabb5)";
const line: Json = vectors.exchanges[0].steps[0].card;
const fresh: Json = vectors.exchanges.flatMap(({ steps }: Json) => steps).find(({ card }: Json) => card?.kind === "fresh_confirmation").card;

const refusal = { class: "unavailable", reason: "busy", message: "This CYFR is busy.", stage: "handler" };

test("a card is asked under its home's own line, and an answer goes back by the token it was shown with", () => {
  const { shows, says, card, form, button, answered, labels } = surfaced();
  const token = shows({ t: "card", card: line });
  assert.equal(card.open, true);
  assert.equal((card.elements[0] as FakeElement).textContent, `Alice https://alice.example ${ALICE}`);
  assert.deepEqual(labels(), ["Deny", "Allow once", "Later"]);
  button("Allow once").click();
  assert.deepEqual(answered, [{ t: "verdict", verdict: "allow_once", token }]);
  // One answer is on its way: no other is given.
  button("Deny").click();
  assert.equal(answered.length, 1);
  says({ t: "close", token, why: "answered" });
  assert.deepEqual([card.open, form().open], [false, false]);
});

test("the device that a card tells of is removed from there, which the host is told once", () => {
  const { shows, button, answered, labels } = surfaced();
  const news = vectors.exchanges.flatMap(({ steps }: Json) => steps).find(({ card }: Json) => card?.device).card;
  const token = shows({ t: "card", card: news });
  assert.deepEqual(labels(), ["Dismiss", "Remove “tomas-pc”", "Later"]);
  button("Remove “tomas-pc”").click();
  button("Remove “tomas-pc”").click();
  assert.deepEqual(answered, [{ t: "removes", token }]);
});

test("a card is set aside by Later once the host takes an answer, and one this app waits for cannot be", () => {
  const { shows, says, wait, card, button, answered, labels, form } = surfaced();
  says({ t: "card", showing: { token: "t", seq: 1, home: alice }, card: line });
  wait(10 * GUARD_MS);
  button("Later").click();
  assert.deepEqual(answered, []);
  says({ t: "arm", token: "t" });
  button("Later").click();
  assert.deepEqual(answered, [{ t: "closed", token: "t" }]);
  // It stands until the host has it go.
  assert.equal(card.open, true);
  // The window moved as it was pressed: the host took nothing, and says once more that it takes an answer.
  says({ t: "arm", token: "t" });
  assert.match(card.textContent, /That press didn’t count\. Press again\./);
  button("Later").click();
  assert.equal(answered.length, 2);
  says({ t: "close", token: "t", why: "answered" });
  assert.deepEqual([card.open, form().open], [false, false]);
  shows({ t: "card", card: line, own: true });
  assert.deepEqual(labels(), ["Deny", "Allow once"]);
});

test("nothing is answered before the host says that its guard is over, however long that takes", () => {
  const { says, button, answered, wait } = surfaced();
  says({ t: "card", showing: { token: "t", seq: 1, home: alice }, card: line });
  wait(10 * GUARD_MS);
  button("Allow once").click();
  button("Deny").click();
  assert.deepEqual(answered, []);
  says({ t: "arm", token: "another's" });
  button("Deny").click();
  assert.deepEqual(answered, []);
  says({ t: "arm", token: "t" });
  button("Deny").click();
  assert.deepEqual(answered, [{ t: "verdict", verdict: "deny", token: "t" }]);
});

test("whatever is said brings back the last time that the host said it takes an answer", () => {
  const { shows, says, button, answered, arms, wait, form } = surfaced();
  shows({ t: "card", card: line });
  button("Allow once").click();
  says({ t: "card", showing: { token: "t", seq: 9, home: alice }, card: line });
  wait(GUARD_MS);
  for (const nth of [1, 2, 7]) says({ t: "arm", token: "t", nth });
  button("Deny").click();
  assert.deepEqual(answered.map(({ verdict }) => verdict), ["allow_once", "deny"]);
  assert.deepEqual(arms, [1, 7]);
  // A page may be closed before there was any.
  says({ t: "page", showing: { token: "p", seq: 10, home: null }, page: { page: "none" } });
  assert.deepEqual([answered.at(-1), arms.at(-1), form().open], [{ t: "closed", token: "p" }, 0, false]);
});

test("an answer the host held back is given anew once it takes one again", () => {
  const { shows, says, button, answered } = surfaced();
  const token = shows({ t: "card", card: line });
  button("Allow once").click();
  // The window moved as it was pressed, which the page is not told of. The host's guard began anew and is over.
  says({ t: "arm", token });
  button("Allow once").click();
  assert.deepEqual(answered.map(({ verdict }) => verdict), ["allow_once", "allow_once"]);
});

test("the host alone says that another window is in front: nothing counts from then on, however long, until it is over", () => {
  const { shows, says, button, answered, wait, hand, document } = surfaced();
  const token = shows({ t: "card", card: line });
  // A press that is under way is over by it.
  hand.down(button("Allow once"));
  says({ t: "hold", token: "another's" });
  says({ t: "hold", token });
  hand.up(button("Allow once"));
  wait(100 * GUARD_MS);
  for (const label of ["Allow once", "Deny", "Later"]) button(label).click();
  assert.deepEqual(answered, []);
  assert.equal(document.body.getAttribute("data-held"), "guard all");
  says({ t: "arm", token });
  hand.up(button("Allow once"));
  assert.deepEqual(answered, []);
  hand.down(button("Allow once"));
  hand.up(button("Allow once"));
  assert.deepEqual(answered, [{ t: "verdict", verdict: "allow_once", token }]);
});

test("a screen reader's press counts, for which the page is without the focus for a moment: its window has it all the while", () => {
  const { shows, button, answered, wait, hand, window } = surfaced();
  const token = shows({ t: "card", card: line });
  // As Narrator presses: the page loses the focus twice within twenty milliseconds, and has the mouse's press right after that.
  for (let nth = 0; nth < 2; nth++) {
    window.away = true;
    window.blur();
    window.soon();
    wait(8);
    window.away = false;
    window.focus();
    window.look();
    wait(1);
  }
  hand.down(button("Allow once"));
  hand.up(button("Allow once"));
  assert.deepEqual(answered, [{ t: "verdict", verdict: "allow_once", token }]);
  // A key that went down before is over all the same: it came up elsewhere.
  const next = shows({ t: "card", card: line });
  hand.enter(button("Allow once"));
  window.blur();
  window.focus();
  hand.release(button("Allow once"), "Enter");
  assert.equal(answered.length, 1);
  hand.enter(button("Allow once"));
  hand.release(button("Allow once"), "Enter");
  assert.deepEqual(answered.at(-1), { t: "verdict", verdict: "allow_once", token: next });
});

test("what comes to lie over the window, or sizes it, has all wait anew by the page's own word too", () => {
  for (const moved of ["visibilitychange", "resize", "pageshow"]) {
    const { shows, button, answered, wait, page } = surfaced();
    shows({ t: "card", card: line });
    page.dispatch(moved);
    wait(GUARD_MS - 1);
    button("Allow once").click();
    assert.deepEqual(answered, [], moved);
    wait(1);
    button("Allow once").click();
    assert.equal(answered.length, 1, moved);
  }
});

test("a sign says what it waits for and takes nothing else, and a refusal is said and the card answered again", () => {
  const { shows, says, wait, card, button, answered } = surfaced();
  const token = shows({ t: "card", card: fresh });
  button("Sign").click();
  says({ t: "wait", token });
  assert.match(card.textContent, /Your computer is asking if it’s you\./);
  button("Cancel").click();
  assert.deepEqual(answered.map(({ verdict }) => verdict), ["sign"]);
  says({ t: "close", token, why: "replaced" });
  says({ t: "say", token: shows({ t: "card", card: fresh }), refusal });
  assert.match(card.textContent, /This CYFR is busy\./);
  wait(REST_MS);
  button("Cancel").click();
  assert.deepEqual(answered.map(({ verdict }) => verdict), ["sign", "cancel"]);
});

/** The host's words for a prompt that nobody answered. */
const unanswered = { class: "unavailable", reason: "not_answered", message: "Your computer got no answer from you, so nothing was signed. Press Sign to be asked again.", stage: "surface" };

test("what is typed for the system's own window answers no card and is typed nowhere else, until the keys have rested", async () => {
  const { shows, says, wait, card, button, answered, document, hand, window } = surfaced();
  const token = shows({ t: "card", card: fresh, own: true });
  // As any card comes, the one that says no has the focus.
  assert.equal(document.activeElement, button("Cancel"));
  button("Sign").click();
  says({ t: "wait", token });
  // The system's window is there, and this one hears what is typed all the same. Nothing else of the page does.
  let heard = 0;
  window.addEventListener("keydown", () => void heard++);
  for (const letter of "love") assert.equal(hand.types(button("Cancel"), letter).defaultPrevented, true);
  // It goes from before them, and they type on.
  says({ t: "close", token, why: "replaced" });
  const next = shows({ t: "card", card: fresh, own: true });
  says({ t: "say", token: next, refusal: unanswered });
  assert.match(card.textContent, /got no answer from you, so nothing was signed\. Press Sign to be asked again\./);
  assert.equal(document.activeElement, card, "no answer has the focus");
  for (const letter of "lace") {
    hand.types(card, letter);
    wait(REST_MS - 1);
  }
  // Their Return, wherever the focus is by now, and a pointer: the guard is closed while they type.
  for (const on of [card, button("Cancel"), button("Sign")]) {
    hand.enter(on);
    hand.release(on, "Enter");
    hand.space(on);
    hand.release(on, " ");
    hand.down(on);
    hand.up(on);
    wait(REST_MS - 1);
  }
  assert.equal(document.body.getAttribute("data-held"), "guard all");
  assert.deepEqual(answered.map(({ verdict }) => verdict), ["sign"]);
  assert.equal(heard, 0, "it is a password, and nobody's here");
  // The keys have rested: what is pressed is meant for the card.
  wait(1);
  hand.enter(button("Sign"));
  hand.release(button("Sign"), "Enter");
  assert.deepEqual(answered.map(({ verdict, token }) => [verdict, token]), [["sign", token], ["sign", next]]);
  assert.equal(heard, 1);
});

test("a document that is made anew after the system's window begins with the rest, as its host says", () => {
  const { says, wait, card, button, answered, document, hand } = surfaced();
  says({ t: "card", showing: { token: "anew", seq: 1, home: alice, rests: true }, card: fresh, own: true });
  assert.equal(document.activeElement, card, "no answer has the focus");
  wait(GUARD_MS);
  says({ t: "arm", token: "anew" });
  for (let nth = 0; nth < 3; nth++) {
    hand.enter(button("Cancel"));
    hand.release(button("Cancel"), "Enter");
    wait(REST_MS - 1);
  }
  assert.deepEqual(answered, []);
  wait(1);
  hand.enter(button("Cancel"));
  hand.release(button("Cancel"), "Enter");
  assert.deepEqual(answered, [{ t: "verdict", verdict: "cancel", token: "anew" }]);
});

test("a card says that the computer asks for as long as it does, and then that it is signed", () => {
  const { shows, says, card } = surfaced();
  const token = shows({ t: "card", card: fresh, own: true });
  says({ t: "wait", token });
  assert.match(card.textContent, /Don’t see its window\? Close this one and sign again\./);
  says({ t: "signed", token });
  assert.match(card.textContent, /Signed\. Waiting for this CYFR\./);
  assert.doesNotMatch(card.textContent, /close this one/);
});

test("nor does it close what is shown after the system's window, or fill in anything there", async () => {
  const { shows, says, wait, form, button, answered, document, hand } = surfaced();
  const asked = (page: Json, home = alice as typeof alice | null) => {
    says({ t: "wait", token: shows({ t: "card", card: fresh, own: true }) });
    return shows({ t: "page", page }, home);
  };
  const lost = asked({ page: "notice", notice: "lost", title: "Store this credential", again: true });
  assert.match(form().textContent, /This CYFR is out of reach.*Nothing was signed\. You’ll be asked again once it is back, if there is still time\.CardStore this credential/);
  assert.equal(document.activeElement, form());
  hand.enter(button("Close"));
  hand.release(button("Close"), "Enter");
  assert.equal(form().dispatch("cancel").defaultPrevented, true);
  // A browser closes a dialog whatever its page says of it.
  form().close();
  await settle();
  assert.deepEqual([answered, form().open], [[], true]);
  wait(REST_MS);
  button("Close").click();
  await settle();
  assert.deepEqual(answered, [{ t: "closed", token: lost }]);
  // Where no session follows, nobody is told that they are asked again.
  shows({ t: "page", page: { page: "notice", notice: "lost", title: "Store this credential", again: false } });
  assert.match(form().textContent, /Nothing was signed\.CardStore this credential/);
  // A field is typed in by nobody who types a password for the system.
  asked({ page: "homes", homes: [] }, null);
  assert.equal(document.activeElement, form());
  const [address] = form().querySelectorAll("input");
  assert.equal(hand.types(address as FakeElement, "l").defaultPrevented, true);
  assert.equal(form().dispatch("cancel").defaultPrevented, true);
  form().close();
  await settle();
  assert.deepEqual([answered.filter(({ t }) => t === "closed").length, form().open], [1, true]);
  wait(REST_MS);
  assert.equal(hand.types(address as FakeElement, "h").defaultPrevented, false);
});

test("whoever answered the system's window types for it no more: what takes the place of the card they signed has its key under the keyboard at once", async () => {
  const { shows, says, button, answered, document, hand, guard } = surfaced();
  const token = shows({ t: "card", card: fresh, own: true });
  says({ t: "wait", token });
  assert.equal(guard.lent, true);
  // The host has the signature: they answered, and nothing more is typed for that window.
  says({ t: "signed", token });
  assert.equal(guard.lent, false);
  // What says how it ended comes in the same document, in the card's place.
  says({ t: "close", token, why: "replaced" });
  const ended = shows({ t: "page", page: { page: "notice", notice: "lost", title: "Store this credential", again: false } });
  assert.equal(document.activeElement, button("Close"));
  hand.enter(button("Close"));
  hand.release(button("Close"), "Enter");
  await settle();
  assert.deepEqual(answered.at(-1), { t: "closed", token: ended });
});

test("a card that goes with what was filled in to a form is cancelled by a second press, and any other by one", () => {
  const { shows, says, wait, card, button, answered } = surfaced();
  shows({ t: "card", card: fresh, own: true, filled: true });
  button("Cancel").click();
  assert.deepEqual(answered, []);
  assert.match(card.textContent, /Press Cancel again to discard what you filled in\./);
  // The one press is not both.
  button("Cancel").click();
  assert.deepEqual(answered, []);
  wait(GUARD_MS);
  button("Cancel").click();
  assert.deepEqual(answered.map(({ verdict }) => verdict), ["cancel"]);
  shows({ t: "card", card: fresh, own: true });
  button("Cancel").click();
  assert.deepEqual(answered.map(({ verdict }) => verdict), ["cancel", "cancel"]);
  // Whoever goes on to sign is told anew where that comes to nothing: what stands there by then is another word.
  const token = shows({ t: "card", card: fresh, own: true, filled: true });
  button("Cancel").click();
  wait(GUARD_MS);
  button("Sign").click();
  says({ t: "say", token, refusal });
  button("Cancel").click();
  assert.match(card.textContent, /Press Cancel again to discard what you filled in\./);
  assert.deepEqual(answered.map(({ verdict }) => verdict), ["cancel", "cancel", "sign"]);
  wait(GUARD_MS);
  button("Cancel").click();
  // One that the host did not take is given by the one press it asks for.
  says({ t: "arm", token });
  assert.match(card.textContent, /That press didn’t count\. Press again\./);
  button("Cancel").click();
  assert.deepEqual(answered.map(({ verdict }) => verdict), ["cancel", "cancel", "sign", "cancel", "cancel"]);
});

test("a card that is replaced stands until the next is there, which begins its guard anew", () => {
  const { shows, says, card, button, answered } = surfaced();
  const first = shows({ t: "card", card: line });
  says({ t: "close", token: first, why: "replaced" });
  assert.equal(card.open, true);
  says({ t: "card", showing: { token: "next", seq: 9, home: bob }, card: { ...line, title: "Another" } });
  assert.match(card.textContent, /Bob https:\/\/bob\.example.*Another/);
  button("Allow once").click();
  assert.deepEqual(answered, []);
});

test("a refusal stands until the card is answered again, and an answer the host did not take is told as that", () => {
  const { shows, says, card, button } = surfaced();
  const token = shows({ t: "card", card: line });
  button("Allow once").click();
  says({ t: "say", token, refusal });
  // Its person looked at another window, and came back.
  says({ t: "arm", token });
  assert.match(card.textContent, /This CYFR is busy\./);
  button("Allow once").click();
  assert.doesNotMatch(card.textContent, /This CYFR is busy\./);
  says({ t: "arm", token });
  assert.match(card.textContent, /That press didn’t count\. Press again\./);
  says({ t: "arm", token });
  assert.match(card.textContent, /That press didn’t count\. Press again\./);
});

test("a question is answered yes by its key, and closed by whatever else ends it", async () => {
  const { shows, button, form, answered, labels } = surfaced();
  const facts = [{ label: "Address", value: "example.com", untrusted: true }];
  const first = shows({ t: "ask", ask: "open_link", facts });
  assert.deepEqual([labels(), form().querySelectorAll("dt, dd").map((made) => made.textContent)], [["Cancel", "Open"], ["Address (not checked by CYFR)", "example.com"]]);
  button("Open").click();
  const second = shows({ t: "ask", ask: "download", facts });
  button("Cancel").click();
  await settle();
  const third = shows({ t: "ask", ask: "download", facts });
  form().dispatch("cancel");
  await settle();
  assert.deepEqual(answered, [{ t: "answer", yes: true, token: first }, { t: "closed", token: second }, { t: "closed", token: third }]);
});

test("what its person is done with stands, and takes nothing more, until the host has it go", async () => {
  const { says, button, form, answered, wait } = surfaced();
  // Before the host's guard is over it takes no answer, and that something is closed all the same.
  says({ t: "ask", showing: { token: "ask", seq: 1, home: alice }, ask: "open_link", facts: [] });
  button("Cancel").click();
  await settle();
  assert.deepEqual([answered, form().open, form().querySelectorAll("button").map((made) => made.disabled)], [[{ t: "closed", token: "ask" }], true, [true, true]]);
  says({ t: "close", token: "ask", why: "answered" });
  await settle();
  assert.equal(form().open, false);

  // A sign-in that is under way is called off, by nobody before it could be read, and again where the host held that back.
  says({ t: "page", showing: { token: "who", seq: 2, home: null }, page: { page: "sign_in", step: "waiting", accounts: "cyfr.run" } });
  form().dispatch("cancel");
  await settle();
  assert.deepEqual([answered.length, form().open], [1, true]);
  wait(GUARD_MS);
  says({ t: "arm", token: "who" });
  form().dispatch("cancel");
  // A browser closes a dialog whatever its page says of it.
  form().close();
  await settle();
  const off = { t: "submit", submit: { page: "sign_in", act: { cancel: {} } }, token: "who" };
  assert.deepEqual([answered.slice(1), form().open], [[off], true]);
  says({ t: "arm", token: "who" });
  assert.deepEqual([answered.slice(1), form().open], [[off, off], true]);
  says({ t: "close", token: "who", why: "answered" });
  await settle();
  assert.equal(form().open, false);
});

test("a list of homes that is closed while one is being added goes once the host is done with that", async () => {
  const { shows, says, button, form, answered } = surfaced();
  const page = { page: "homes", homes: [] };
  const token = shows({ t: "page", page }, null);
  (form().querySelectorAll("input")[0] as FakeElement).value = "https://carol.example";
  button("Add").click();
  // The page has no key that only closes it: Escape does, and the window's own button.
  form().dispatch("cancel");
  await settle();
  // The host is at work, and hears nothing.
  assert.deepEqual([answered.map(({ t }) => t), form().open], [["submit", "closed"], true]);
  says({ t: "close", token, why: "replaced" });
  says({ t: "page", showing: { token: "again", seq: 9, home: null }, page });
  says({ t: "say", token: "again", refusal });
  await settle();
  assert.deepEqual([answered.length, form().open], [2, true]);
  says({ t: "arm", token: "again" });
  assert.deepEqual(answered.at(-1), { t: "closed", token: "again" });
  says({ t: "close", token: "again", why: "answered" });
  await settle();
  assert.equal(form().open, false);
});

/** What the vectors have the host take from the page that is `is`, by the name of its act. */
const takes = (is: (page: Json) => boolean) => new Map<string, Json>(vectors.pages.find(({ page }: Json) => is(page)).taken.map(({ submit }: Json) => [Object.keys(submit.act)[0], submit]));

test("each step of a sign-in says what to do and sends what the host takes of it", async (t) => {
  const { shows, button, form, answered, labels } = surfaced();
  const step = async (page: Json, label: string) => {
    shows({ t: "page", page: { page: "sign_in", ...page } }, null);
    const [said, keys] = [form().textContent, labels()];
    // No key of these pages only closes them: Escape does, and the window's own button.
    if (label === "Escape") form().dispatch("cancel");
    else button(label).click();
    await settle();
    return [said, keys, answered.at(-1)?.submit ?? answered.at(-1)?.t];
  };
  const of = (step: string) => takes((page) => page.page === "sign_in" && page.step === step);
  const [said, keys, sent] = await step({ step: "start", accounts: "cyfr.run" }, "Sign in");
  // A greeting, the line that says what CYFR is, and the key: the title never says what the key under it says. Where the browser opens is said before it does, by the host's own word for it: what to look for there, and that whoever has no account gets one there.
  const first = `Welcome to CYFR${TAGLINE}` + "Sign in" + "Your browser opens at cyfr.run. New to CYFR? You get your @name there.";
  assert.equal(said, first);
  // Where that key leads to the page that asks for a CYFR, no browser opens by it, and the page says of none that it does: whoever is new has a key of their own.
  shows({ t: "page", page: { page: "sign_in", step: "start", accounts: "cyfr.run", first: true } }, null);
  assert.deepEqual([form().textContent, labels()], [`Welcome to CYFR${TAGLINE}Sign inGet your @name`, ["Sign in", "Get your @name"]]);
  shows({ t: "page", page: { page: "sign_in", step: "start", accounts: "cyfr.run" } }, null);
  // For whoever hears it the window is called by what it is for, which its title does not say.
  assert.deepEqual([form().getAttribute("aria-label"), form().getAttribute("aria-labelledby")], ["Sign in to CYFR", null]);
  // Whoever signed out has the same page, word for word, which names nobody. What came of signing out passes over it, as the host says it once: it is said a moment after the page is there, politely, and goes by itself.
  // It comes and goes by the clock, which is this test's own for as long: nothing is waited for meanwhile.
  t.mock.timers.enable({ apis: ["setTimeout"] });
  for (const [left, says] of [["signed_out", "You’re signed out."], ["removed", "You’re signed out, and everything was removed from this computer."]]) {
    shows({ t: "page", page: { page: "sign_in", step: "start", accounts: "cyfr.run", left } }, null);
    assert.deepEqual([form().textContent, labels()], [first, ["Sign in"]]);
    const [passes] = form().all.filter((made) => made.getAttribute("class") === "passing") as [FakeElement];
    assert.deepEqual([passes.getAttribute("role"), passes.textContent, form().children.indexOf(passes) < form().children.findIndex((child) => typeof child !== "string" && child.tagName === "h2")], ["status", "", true]);
    t.mock.timers.tick(300);
    assert.equal(passes.textContent, says);
    t.mock.timers.tick(5999);
    assert.equal(passes.textContent, says);
    t.mock.timers.tick(1);
    assert.deepEqual([passes.textContent, form().textContent], ["", first]);
  }
  t.mock.timers.reset();
  // To whoever is new nothing passes.
  shows({ t: "page", page: { page: "sign_in", step: "start", accounts: "cyfr.run" } }, null);
  assert.equal(form().all.filter((made) => made.getAttribute("class") === "passing").length, 0);
  // A link has no place here yet. Whoever was sent one pastes it on the page that follows, which asks for it, and whoever pressed it hears here that it is kept, as what signing in is for.
  const keeps = /Sign in to add the CYFR from your link\./;
  const links = (page: Json) => {
    shows({ t: "page", page: { page: "sign_in", step: "start", accounts: "cyfr.run", ...page } }, null);
    return keeps.test(form().textContent);
  };
  assert.deepEqual([{}, { offered: true }].map(links), [false, true]);
  assert.deepEqual([keys, sent], [["Sign in"], of("start").get("start")]);
  // A page of no home has no home's line.
  assert.equal((form().elements[0] as FakeElement).hidden, true);
  const [waits, only, off] = await step({ step: "waiting", accounts: "cyfr.run" }, "Cancel");
  // Nothing tells the app that its browser shows no page, or that its person closed it: this one says what to do then.
  // How long there is is said while there is time, by the number the host counts with.
  const { limits } = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/native_sign_in.json", import.meta.url), "utf8"));
  assert.equal(limits.attempt_ms, 10 * 60_000);
  // What is done there, and that they come back: the app stays theirs to use.
  assert.match(waits, /^Continue in your browserSign in at cyfr\.run, in your browser, then you come back here\.Finish there within ten minutes\. No page there\? Press Cancel and try again\./);
  assert.match((await step({ step: "failed", why: "expired" }, "Try again"))[0], /That took longer than ten minutes\. Try again\./);
  assert.deepEqual([only, off], [["Cancel"], of("waiting").get("cancel")]);
  // Whoever is back is sent to no browser again: it goes on, and where it does not they hear what it waits for and that it is not for them to do anything.
  const moves = () => form().querySelectorAll("div").filter((made) => made.getAttribute("class") === "moving").length;
  const back = { step: "signing_in", accounts: "cyfr.run" };
  for (const [page, says] of [
    [back, /^Signing you in…Your part is done\.Cancel$/],
    [{ ...back, held_up: true }, /^Signing you in…Your part is done\.Your account can’t be read yet\.Trying again…DetailsIt is kept at cyfr\.run\. You are signed in here once it can be read\.Cancel$/],
  ] as [Json, RegExp][]) {
    shows({ t: "page", page: { page: "sign_in", ...page } }, null);
    assert.equal(moves(), page.held_up ? 0 : 1);
    const [said, keys, calls] = await step(page, "Cancel");
    assert.match(said, says);
    assert.doesNotMatch(said, /The page is in your browser/);
    assert.deepEqual([keys, calls], [["Cancel"], of("signing_in").get("cancel")]);
  }
  assert.match((await step({ step: "failed", why: "account_newer" }, "Try again"))[0], /Update this app to use this account here\./);
  assert.match((await step({ step: "failed", why: "held_up" }, "Try again"))[0], /Your account couldn’t be read in time\. Try again in a while\./);
  const [why, all, anew] = await step({ step: "failed", why: "not_trusted" }, "Try again");
  assert.match(why, /Your account couldn’t be verified, so you weren’t signed in\./);
  assert.deepEqual(all, ["Try again"]);
  assert.deepEqual(anew, of("failed").get("start"));
  assert.deepEqual((await step({ step: "failed", why: "expired" }, "Escape"))[2], "closed");
  // Each reason a computer has for it is said, with what to do about it.
  assert.match((await step({ step: "failed", why: "key_locked" }, "Try again"))[0], /keyring is locked\. Unlock it, then try again\./);
  // Who has no keyring that will do is told so, and that the browser is the way.
  assert.match((await step({ step: "failed", why: "no_key" }, "Try again"))[0], /no keyring for this app to keep your key in.*Use CYFR in your browser\./);
  assert.match((await step({ step: "failed", why: "lock_unwatched" }, "Try again"))[0], /signs nothing here\. Use CYFR in your browser\./);
});

test("where the system asks for the passkey itself, each page says what it is for and has the browser beside it", async () => {
  const { shows, button, form, answered, labels } = surfaced();
  const other = "Sign in there";
  const offers = "Is your passkey in your browser\\? Sign in there, then you come back here\\.";
  const pages = vectors.pages.map((it: Json) => it.page).filter((it: Json) => it.page === "sign_in" && (it.passkey || it.step === "passkey"));
  // Each page is known by its step and by what is of it alone.
  const kind = (it: Json) => [it.step, it.why, it.yours === undefined ? undefined : "yours", it.first ? "first" : undefined, it.offered ? "offered" : undefined].filter(Boolean).join(" ");
  const drawn: Record<string, [RegExp, string[]]> = {
    // The first page has two keys alone: the one that signs in, and the one for whoever has no account, which is made in the app where the system has a window for passkeys. The browser as another way to sign in is offered where somebody needs it, and not before. It is the same where the key that signs in leads to the page that asks for a CYFR.
    start: [new RegExp(`^Welcome to CYFR${TAGLINE}Sign inGet your @name$`), ["Sign in", "Get your @name"]],
    // Whoever made their account here and is not in by it yet is told that the name is theirs, in the place of what CYFR is, and is offered no other.
    "start yours": [/^Welcome to CYFR@ada is yours\. Sign in with your passkey\.Sign in$/, ["Sign in"]],
    "start first": [new RegExp(`^Welcome to CYFR${TAGLINE}Sign inGet your @name$`), ["Sign in", "Get your @name"]],
    "start offered": [new RegExp(`^Welcome to CYFR${TAGLINE}Sign inGet your @nameSign in to add the CYFR from your link\\.$`), ["Sign in", "Get your @name"]],
    // What the passkey is asked for is said as the system asks, once: one touch says who is there. Whose passkey is not this computer's to give signs in in their browser, and is told that they come back.
    passkey: [new RegExp(`^Use your passkeyThis computer asks for your cyfr\\.run passkey\\.${offers}Cancel$`), [other, "Cancel"]],
    // A sign-in that failed has the first page's ways under what went wrong: to try again, the key for whoever has no account, and the browser.
    "failed unknown_passkey": [new RegExp(`^You aren’t signed inYour account doesn’t list that passkey.*Try another, or use your browser\\.Try againGet your @name${offers}$`), ["Try again", "Get your @name", other]],
    // A passkey of no account: the sentence names the ways that the page has, and no other.
    "failed no_such_account": [new RegExp(`^You aren’t signed inThat account doesn’t exist\\. Try another passkey, or get your @name\\.Try againGet your @name${offers}$`), ["Try again", "Get your @name", other]],
    // The system's window went wrong, which says nothing of whether their passkey is there: nobody is told that it is gone, and the key says to try again.
    "failed window_failed": [new RegExp(`^You aren’t signed inYour Mac’s passkey window didn’t open\\. Your passkey may still be there\\.Try againGet your @name${offers}$`), ["Try again", "Get your @name", other]],
    // Whoever made their account here is offered no other name.
    "failed no_key yours": [new RegExp(`^You aren’t signed inThis computer has no keyring.*Try again@ada is yours\\. Sign in with your passkey\\.${offers}$`), ["Try again", other]],
  };
  const seen = new Set<string>();
  for (const page of pages) {
    const [says, keys] = drawn[kind(page)] ?? [];
    assert.ok(says && keys, kind(page));
    seen.add(kind(page));
    shows({ t: "page", page }, null);
    assert.match(form().textContent, says);
    assert.doesNotMatch(form().textContent, /Your browser opens/);
    assert.deepEqual(labels(), keys);
    // The system's own window lies over a page that asks for the passkey, which says so by that it begins at the top and has no face: every other has Aqua's over its title.
    const step = page.step;
    assert.deepEqual([form().getAttribute("data-face"), form().getAttribute("data-under"), form().querySelectorAll("div").filter((made) => made.getAttribute("class") === "bust").length], ["signin", step === "passkey" ? "" : null, step === "passkey" ? 0 : 1], step);
    // Each way to the browser sends the same. One thing is begun at a time: the host tells the page anew for the next.
    for (const key of keys.filter((key) => key === other || key === "Get your @name")) {
      const token = shows({ t: "page", page }, null);
      button(key).click();
      await settle();
      // Whoever has no account makes it in the app there, and no browser opens for it.
      assert.deepEqual(answered.splice(0), [{ t: "submit", submit: { page: "sign_in", act: key === other ? { browse: {} } : { new: {} } }, token }], key);
      // The page that waits for the browser says what is done there, and that they come back.
      shows({ t: "page", page: { page: "sign_in", step: "waiting", accounts: "cyfr.run" } }, null);
      assert.match(form().textContent, /^Continue in your browserSign in at cyfr\.run, in your browser, then you come back here\./, key);
    }
  }
  assert.deepEqual([...seen].sort(), Object.keys(drawn).sort());
  // Where the system has no window for passkeys and the key that signs in opens no browser either, the account is made in the browser: the page that waits for it says so.
  const token = shows({ t: "page", page: { page: "sign_in", step: "start", accounts: "cyfr.run", first: true } }, null);
  button("Get your @name").click();
  await settle();
  assert.deepEqual(answered.splice(0), [{ t: "submit", submit: { page: "sign_in", act: { browse: {} } }, token }]);
  shows({ t: "page", page: { page: "sign_in", step: "waiting", accounts: "cyfr.run" } }, null);
  assert.match(form().textContent, /^Continue in your browserMake your account at cyfr\.run, in your browser: an @name and a passkey\. Then you come back here\./);
  assert.deepEqual(labels(), ["Cancel"]);
});

test("the way on has the focus where it gives nothing away, a field where there is one, and nothing that calls off what is under way", () => {
  const facts = [{ label: "Address", value: "example.com", untrusted: true }];
  const page = (is: Json) => ({ t: "page", page: is });
  const signIn = (is: Json) => page({ page: "sign_in", ...is });
  for (const [message, has] of [
    [signIn({ step: "start", accounts: "cyfr.run" }), "Sign in"],
    [signIn({ step: "failed", why: "expired" }), "Try again"],
    [signIn({ step: "start", accounts: "cyfr.run", left: "signed_out" }), "Sign in"],
    [page({ page: "sign_out", unsent: [] }), "Cancel"],
    // Return does not call the sign-in off.
    [signIn({ step: "waiting", accounts: "cyfr.run" }), "the dialog"],
    [signIn({ step: "passkey", accounts: "cyfr.run", touch: "first" }), "the dialog"],
    [signIn({ step: "start", accounts: "cyfr.run", passkey: true }), "Sign in"],
    [signIn({ step: "signing_in", accounts: "cyfr.run" }), "the dialog"],
    [page({ page: "homes", homes: [] }), "a field"],
    // What is only read.
    [page({ page: "notice", notice: "not_finished" }), "OK"],
    [page({ page: "notice", notice: "not_confirmed" }), "OK"],
    [page({ page: "notice", notice: "updated", version: "2.2.0" }), "OK"],
    [page({ page: "works" }), "Close"],
    // What could give something away.
    [{ t: "ask", ask: "open_link", facts }, "Cancel"],
    [{ t: "ask", ask: "download", facts }, "Cancel"],
    [{ t: "card", card: line }, "Deny"],
  ] as [Json, string][]) {
    const { shows, form, document } = surfaced();
    shows(message);
    const it = document.activeElement;
    assert.equal(it === form() ? "the dialog" : it?.tagName.toLowerCase() === "input" ? "a field" : it?.textContent, has, JSON.stringify(message));
  }
});

test("where this computer's key does not open, or what is kept can't be read, everything can be removed there, with the CYFRs of other accounts", async () => {
  for (const why of ["key_unopened", "unread"]) {
    const { shows, button, form, answered, labels, wait } = surfaced();
    const { page, taken } = vectors.pages.find(({ page }: Json) => page.why === why);
    const token = shows({ t: "page", page }, null);
    const all = "Remove everything from this computer";
    // A key that does not open may open at the next try, and that is the page's key. What can't be read is what an older release kept, after an update: trying again does not help there, so the key that leads on is the one that removes it, and the page says what comes after.
    const keys = why === "unread" ? [all, "Try again"] : ["Try again", all];
    assert.deepEqual(labels(), keys);
    const reads = form().textContent;
    if (why === "unread") assert.equal(reads, `What this app kept here can’t be readRemove it, then sign in and add your CYFRs again. Nothing in them changes.${all}Try again`);
    button(all).click();
    assert.match(form().textContent, /^Remove everything from this computer\?This app removes its key and its CYFRs, those of other accounts too\. Nothing in the CYFRs changes\./);
    // What was kept is there still, and goes once its person says so again: the page stands where they keep it.
    button("Keep").click();
    await settle();
    assert.deepEqual([labels(), answered.length, form().textContent], [keys, 0, reads]);
    wait(GUARD_MS);
    button(all).click();
    wait(GUARD_MS);
    button("Remove").click();
    await settle();
    const { submit } = taken.find(({ submit }: Json) => "remove" in submit.act);
    assert.deepEqual(answered, [{ t: "submit", submit, token }]);
    // Trying again is there all the same, for what was of a moment.
    const again = surfaced();
    const anew = again.shows({ t: "page", page }, null);
    again.wait(GUARD_MS);
    again.button("Try again").click();
    await settle();
    assert.deepEqual(again.answered, [{ t: "submit", submit: { page: "sign_in", act: { start: {} } }, token: anew }]);
  }
});

test("a CYFR that is silent by its link says what that can be and who can help, beside one that asks for a passkey", () => {
  const { shows, form } = surfaced();
  const { page } = vectors.pages.find(({ page }: Json) => page.homes?.some(({ note }: Json) => note?.unplaced)) as { page: Extract<HostPage, { page: "homes" }> };
  const asks = "Asks for your passkey.";
  const place = "Check that this computer is online and that CYFR is running. If so, it may not know this computer. On a computer that already opens that CYFR, open Security and press “Add another computer”. Or ask an administrator there for a link.";
  const sees = [
    [`${asks}Code 7f3a 09c4 e1b2 55d8`, "CYFR asks for your passkey"],
    ["Couldn’t be reached by its link.Trying again…", `Couldn’t reach that CYFR by its link.Trying again…Details${place}`],
  ] as const;
  for (const [nth, [row, adding]] of sees.entries()) {
    const home = page.homes[nth] as (typeof page.homes)[number];
    shows({ t: "page", page: { page: "homes", homes: [home] } }, null);
    assert.ok(form().textContent.includes(row), form().textContent);
    assert.equal(form().textContent.includes(`Details${place}`), nth === 1);
    // So does the page that goes there.
    shows({ t: "page", page: { page: "homes", homes: [home], adding: { home: home.home, name: home.name, by_link: true, note: home.note } } }, null);
    assert.ok(form().textContent.includes(adding), form().textContent);
  }
});

test("what is typed of a CYFR stays while the page becomes another one, until that CYFR is in the list", () => {
  const { shows, says, form, button } = surfaced();
  const { page } = vectors.pages.find(({ why }: Json) => why === "what there is to say of a home") as { page: Extract<HostPage, { page: "homes" }> };
  const [first, second, third] = page.homes;
  let before = "";
  const lists = (homes: unknown[], adding?: unknown) => {
    says({ t: "close", token: before, why: "replaced" });
    return (before = shows({ t: "page", page: { page: "homes", homes, ...(adding ? { adding } : {}) } }, null));
  };
  const address = () => form().querySelectorAll("input")[0] as unknown as FakeElement & { value: string };
  const types = (words: string) => {
    address().value = words;
    address().dispatch("input");
  };
  lists([first, second]);
  types("carol.example/invite#K7");
  const token = lists([first, { ...second, state: "lost" }]);
  says({ t: "say", token, refusal });
  assert.equal(address().value, "carol.example/invite#K7");
  // Another word of the same try changes nothing else.
  says({ t: "say", token, refusal: { ...refusal, message: "It is still busy." } });
  assert.equal(address().value, "carol.example/invite#K7");
  assert.match(form().textContent, /It is still busy\./);
  // The page is that CYFR's while it is gone to: the link stands as it was sent, and is not to be changed.
  const going = { home: "https://carol.example", name: "carol.example" };
  lists([first, second], going);
  assert.deepEqual([address().value, address().disabled], ["carol.example/invite#K7", true]);
  // What came of it is said, and the link is there to be mended.
  lists([first, second], { ...going, note: { unreached: {} } });
  assert.deepEqual([address().value, address().disabled], ["carol.example/invite#K7", false]);
  // Its person mends it and sends it again: it stands while that is gone to, and where nothing came of that either.
  types("carol.example/invite#K8");
  for (const note of [undefined, { unreached: {} }, undefined]) {
    lists([first, second], { ...going, ...(note ? { note } : {}) });
    assert.deepEqual([address().value, address().disabled], ["carol.example/invite#K8", note === undefined]);
  }
  // It is in the list: nothing of it is typed there any more.
  lists([first, second, third]);
  assert.equal(address().value, "");
  // Who lets go of one that is gone to lets go of its link, while it is gone to and once it came to nothing.
  for (const [note, key] of [[undefined, "Cancel"], [{ unreached: {} }, "Your CYFRs"]] as const) {
    types("dora.example");
    lists([first, second, third], { ...going, ...(note ? { note } : {}) });
    assert.equal(address().value, "dora.example");
    button(key).click();
    lists([first, second, third]);
    assert.equal(address().value, "", key);
  }
  // The host did not take that: the page stands, and so does the link.
  types("dora.example");
  const tried = lists([first, second, third], { ...going, note: { unreached: {} } });
  button("Your CYFRs").click();
  says({ t: "say", token: tried, refusal });
  lists([first, second, third], { ...going, note: { unreached: {} } });
  assert.equal(address().value, "dora.example");
  // And nothing of it is there for the next who opens the list.
  types("dave.example");
  says({ t: "close", token: before, why: "answered" });
  lists([first, second, third]);
  assert.equal(address().value, "");
  // A page that was made anew has nothing that was typed: it names where it goes.
  says({ t: "close", token: before, why: "answered" });
  lists([], going);
  assert.equal(address().value, "https://carol.example");
});

test("the list says what there is to know of a home in one sentence, keeps the rest under Details, and has what its person can do about it", async () => {
  const { shows, button, form, answered } = surfaced();
  const { page } = vectors.pages.find(({ why }: Json) => why === "what there is to say of a home") as { page: Extract<HostPage, { page: "homes" }> };
  /** Of each: what stands in sight, whether something turns for a try that goes on, what Details holds, and the keys. */
  const said: [sees: RegExp, tries: boolean, more: RegExp | undefined, ...does: string[]][] = [
    [/Asks for your passkey\.Code 7f3a 09c4 e1b2 55d8/, false, /^DetailsIt says: “This computer is new here\. Confirm with your passkey, on this device, to let it in\.”$/, "Let in"],
    [/Didn’t let this computer in\.Code 7f3a 09c4 e1b2 55d8/, false, /^DetailsIt says: “This CYFR lets nobody in\.”$/, "Ask again"],
    [/No longer lets this computer in\.Code 7f3a 09c4 e1b2 55d8/, false, undefined, "Ask again"],
    [/No CYFR at this address\./, false, undefined, "Ask again"],
    [/This app can’t sign in there\./, false, /^DetailsIt uses a different account service than this app\.$/, "Open in browser"],
    // One that said it let this computer in before anybody said who they are: nothing of its answer is used, and it can be asked again.
    [/Its answer can’t be used\./, false, undefined, "Ask again"],
    [/Newer than this app\. Update the app\./, false, undefined, "Open in browser"],
    [/Older than this app\. Update this CYFR\./, false, /^DetailsRun “cyfr update” on the computer where it runs\.$/, "Open in browser"],
    [/Doesn’t match this app\. Update both\./, false, undefined, "Open in browser"],
    [/Can’t let you in right now\./, true, /^DetailsIt says: “Your account couldn't be read/],
    [/Certificate not trusted\. Nothing is sent there\./, true, undefined],
    [/Something else answers there\. Nothing is sent\./, true, /^DetailsIt didn’t show this CYFR’s key\. .*remove it here and add it again\.$/],
    [/Says it is at another address\./, true, /^DetailsIt says that it is at http:\/\/h12\.example, so this computer doesn’t sign in there\. An administrator there can fix that\.$/],
    // It let this computer in before, and is only out of reach: it is opened all the same.
    [/Couldn’t connect\./, true, /^DetailsThat CYFR may not be running, or this computer can’t reach it\.$/, "Open"],
    [/Couldn’t get in\./, true, /^DetailsIt answered, but this computer didn’t get in this time\.$/],
    [/Keeps stopping on this computer\./, false, undefined, "Open again", "Open in browser"],
  ];
  assert.equal(page.homes.length, said.length);
  for (const [nth, row] of page.homes.entries()) {
    const token = shows({ t: "page", page: { page: "homes", homes: [row] } }, null);
    const [sees, tries, more, ...does] = said[nth] as (typeof said)[number];
    const [card] = form().all.filter((made) => made.getAttribute("class") === "cyfr") as [FakeElement];
    const [stands] = card.all.filter((made) => made.getAttribute("class") === "stands") as [FakeElement];
    assert.match(stands.textContent, sees, row.name);
    // It is named by where it is, as a person looks for it, and never by a scheme.
    assert.match(card.textContent, new RegExp(`^H?${row.name}${new URL(row.origin).host}`), row.name);
    // What the app goes on trying turns, and says so in words beside it.
    assert.deepEqual([stands.textContent.endsWith("Trying again…"), stands.all.some((made) => made.getAttribute("class") === "spin")], [tries, tries], row.name);
    // Only what waits for its person is marked as waiting, and only what the home refused as not well.
    assert.deepEqual(stands.all.filter((made) => (made.getAttribute("class") ?? "").startsWith("dot")).map((made) => made.getAttribute("class")), tries ? [] : [nth === 0 ? "dot waits" : nth === 1 || nth === 2 ? "dot bad" : "dot rests"], row.name);
    const details = card.all.filter((made) => made.tagName === "details" && made.getAttribute("class") === "more");
    assert.equal(details.length, more ? 1 : 0, row.name);
    if (more) assert.match((details[0] as FakeElement).textContent, more, row.name);
    // What the CYFR says of itself is under Details alone: nothing of it is read before its person asks.
    assert.doesNotMatch(stands.textContent, /It says/);
    // The whole row is the key for the first thing there is to do about it, and what else there is stands under it: one that can only be waited for has no key.
    const [first, ...others] = does;
    const whole = card.all.filter((made) => made.getAttribute("class") === "opens");
    // How it stands is laid out in a row. A key is named by all that is in it, and takes only a `span` there. A row that is no key has it in a `div`: a screen reader on Linux is told nothing of a `span` that is laid out as a block.
    const words = [stands, ...stands.children.filter((made): made is FakeElement => typeof made !== "string" && made.getAttribute("aria-hidden") === null && made.getAttribute("role") === null)];
    assert.deepEqual([...new Set(words.map((made) => made.tagName))], [first ? "span" : "div"], row.name);
    assert.deepEqual(whole.map((made) => [made.tagName, made.all.find((part) => part.getAttribute("class") === "does")?.textContent]), [[first ? "button" : "div", first]], row.name);
    assert.deepEqual(card.all.filter((made) => made.tagName === "button" && made.getAttribute("class") === "quiet").map((made) => made.textContent), others, row.name);
    const acts = (label: string) => (label === "Ask again" ? { add: { address: row.home } } : label === "Let in" ? { confirm: { home: row.home } } : label === "Open again" || label === "Open" ? { show: { home: row.home } } : { browse: { home: row.home } });
    let told = token;
    if (first) {
      (whole[0] as FakeElement).click();
      assert.deepEqual(answered.at(-1), { t: "submit", submit: { page: "homes", act: acts(first) }, token: told }, `${row.name}: the row`);
      told = shows({ t: "page", page: { page: "homes", homes: [row] } }, null);
    }
    for (const label of others) {
      button(label).click();
      assert.deepEqual(answered.at(-1), { t: "submit", submit: { page: "homes", act: acts(label) }, token: told }, `${row.name}: ${label}`);
      told = shows({ t: "page", page: { page: "homes", homes: [row] } }, null);
    }
  }
});

test("of a CYFR that is reached by a private link no browser is offered, and no address is said", async () => {
  const { shows, form, answered, labels, wait, button } = surfaced();
  const { page } = vectors.pages.find(({ why }: Json) => why === "one of a home that is reached by a private link, which has the device wait for its person") as { page: Extract<HostPage, { page: "homes" }> };
  const [row] = page.homes as [Extract<HostPage, { page: "homes" }>["homes"][number]];
  const keys = () => form().all.filter((made) => made.tagName === "button").map((made) => made.textContent);
  // Each thing there is to say of a home, said of this one: by what its person can do here or on another device.
  const notes = (vectors.pages.find(({ why }: Json) => why === "what there is to say of a home") as { page: Extract<HostPage, { page: "homes" }> }).page.homes.map(({ note }) => note);
  for (const note of [...notes, { unrelayed: {} }]) {
    shows({ t: "page", page: { page: "homes", homes: [{ ...row, note }] } }, null);
    const [is] = Object.keys(note ?? {});
    const [card] = form().all.filter((made) => made.getAttribute("class") === "cyfr") as [FakeElement];
    assert.match(card.textContent, /^CCYFRnxcp, by private link/, is);
    assert.ok(!keys().some((label) => /browser/i.test(label)), is);
    assert.doesNotMatch(card.textContent.replace(/“.*”/, ""), /browser|localhost/i, is);
    // It is found there by its code all the same, wherever it is not let in.
    assert.equal(card.textContent.includes("Code 7f3a 09c4 e1b2 55d8"), ["waits", "refused", "ended"].includes(String(is)), is);
    shows({ t: "page", page: { page: "homes", homes: [], adding: { home: row.home, name: row.name, by_link: true, ...(note ? { note } : {}) } } }, null);
    if (is === "refused") assert.match(form().textContent, /That CYFR didn’t let this computer in\.Code 7f3a 09c4 e1b2 55d8/);
    assert.ok(!keys().some((label) => /browser/i.test(label)), is);
    assert.doesNotMatch(form().textContent.replace(/“.*”/, ""), /browser|localhost/i, is);
  }
  // An invitation that was used looks like a CYFR that is not there, and like one that waits for no new computer of somebody who is in: the page says each, and what to do.
  shows({ t: "page", page: vectors.pages.find(({ why }: Json) => why === "one that an invitation by its private link leads to, where nobody answers: it may have been used").page }, null);
  assert.match(form().textContent, /Couldn’t connect\. Check the link, or copy it again\. If it’s right, the invitation may have been used\.Trying again…DetailsCheck that this computer is online\. If you’re a member there already, this computer needs its own link\. On a computer that already opens that CYFR, open Security and press “Add another computer”\. Or ask an administrator there for a link\. If you’re new there, ask the person who invited you for a new link, or whether that CYFR is running\./);

  // One that is at an address too is named by the way that is signed for, as the account's page names it.
  const both = vectors.pages.find(({ why }: Json) => String(why).startsWith("one of a home that is at an address, and has the device wait by its private link")).page;
  shows({ t: "page", page: both }, null);
  assert.match(form().textContent, /^Harbour asks for your passkeyHHarbournxcp, by private linkThis computer’s code/);
  shows({ t: "page", page: { ...both, adding: undefined } }, null);
  assert.match((form().all.find((made) => made.getAttribute("class") === "cyfr") as FakeElement).textContent, /^HHarbournxcp, by private link/);

  let token = shows({ t: "page", page }, null);
  assert.match(form().textContent, /^CYFR asks for your passkeyCCYFRnxcp, by private linkThis computer’s code7f3a 09c4 e1b2 55d8DetailsIt says: “This computer is new here\. Confirm with your passkey, on this device, to let it in\.”Let this computer in/);
  // One key, the way back, and no browser beside them. Whoever leaves the page lets go of that CYFR.
  assert.deepEqual(labels().filter((label) => label !== "Sign out"), ["Let this computer in", "Back"]);
  wait(GUARD_MS);
  form().dispatch("cancel");
  await settle();
  assert.deepEqual(answered.at(-1), { t: "submit", submit: { page: "homes", act: { stop: {} } }, token });
  // Where it leads is asked first: the page has nothing of a home yet, and names none.
  token = shows({ t: "page", page: vectors.pages.find(({ why }: Json) => why === "the page while it is asked where a private link leads").page }, null);
  assert.deepEqual([form().querySelectorAll("input")[0]?.value, labels().filter(Boolean)], ["cyfr://link/…", ["Cancel", "Set up your own", "Sign out"]]);
});

test("over the system's own window the page says which CYFR lets in which computer, in the words of the account's page, and the browser is the other way", async () => {
  const { shows, button, form, answered, labels, wait, document } = surfaced();
  const of = (said: string) => vectors.pages.find(({ why }: Json) => why === said).page as Extract<HostPage, { page: "homes" }>;
  const asks = of("one that says what the system asks a passkey for");
  const home = "https://carol.example";
  const does = async (page: HostPage, presses: [label: string, act: Json][]) => {
    for (const [label, act] of presses) {
      const token = shows({ t: "page", page }, null);
      wait(GUARD_MS);
      button(label).click();
      await settle();
      assert.deepEqual(answered.at(-1), { t: "submit", submit: { page: "homes", act }, token }, label);
      shows({ t: "page", page: { page: "homes", homes: [] } }, null);
    }
  };
  const then = "It can then read and do everything as you there, until you remove it.Is your passkey in your browser? Confirm there, then you come back here.Cancel";
  for (const [why, sees] of [
    ["one that says what the system asks a passkey for", `Let this computer in?CYFRcarol.exampleCode7f3a 09c4 e1b2 55d8${then}`],
    // Of an address that has no room the end is there: what is before it may say anything.
    ["the same of one in the list, at a long address, which its person had removed this device at", `Let this computer back in?CYFR…ody-else-whose-name-is-as-long-as-this.example:8443Code7f3a 09c4 e1b2 55d8${then}`],
    ["the same of one that is reached by a private link", `Let this computer in?CYFRnxcp, by private linkCode7f3a 09c4 e1b2 55d8${then}`],
  ] as const) {
    shows({ t: "page", page: of(why) }, null);
    assert.equal(form().textContent, sees, why);
    assert.deepEqual(labels(), ["Confirm there", "Cancel"], why);
    // Each is in the one frame of a page that the system's window lies over: the column of the pages that sign in, from the top. What can be pressed is a word of the line that stands at its foot, clear of that window.
    assert.deepEqual([form().getAttribute("data-face"), form().getAttribute("data-under")], ["signin", ""], why);
    // Return, which may be meant for the system's window, lets go of nothing.
    assert.equal(document.activeElement, form(), why);
  }
  await does(asks, [["Confirm there", { confirm: { home, in_browser: true } }], ["Cancel", { stop: {} }]]);
  // In the list, letting go of a press is a key of its own, which no press on the row comes to.
  const list = of("the list, where a home is to say what its person signs");
  shows({ t: "page", page: list }, null);
  const [cyfr] = form().all.filter((made) => made.getAttribute("class") === "cyfr") as [FakeElement];
  assert.match(cyfr.textContent, /Waiting for its answer\.Code 7f3a 09c4 e1b2 55d8/);
  assert.ok(!cyfr.all.some((made) => made.tagName === "button" && made.getAttribute("class") === "opens"));
  await does(list, [["Cancel", { stop: {} }]]);
  // What the system asks for is said at once, over whatever its person was at: a menu that stands open, or a name that they type.
  for (const label of [undefined, "Rename"]) {
    shows({ t: "page", page: list }, null);
    wait(GUARD_MS);
    const [menu] = form().all.filter((made) => made.getAttribute("class") === "manage") as [FakeElement];
    menu.setAttribute("open", "");
    if (label) button(label).click();
    shows({ t: "page", page: { ...list, confirms: asks.confirms } as HostPage }, null);
    assert.match(form().textContent, /^Let this computer in\?/, label);
  }
  // It stands over the system's window whatever else there is to say: also of a keyring that is locked meanwhile.
  const [row] = asks.homes as [Extract<HostPage, { page: "homes" }>["homes"][number]];
  const { adding: _, ...listed } = asks;
  shows({ t: "page", page: { ...listed, homes: [row, { ...row, home: "https://bob.example", state: "key_locked" }] } }, null);
  assert.match(form().textContent, /^Let this computer in\?/);
  // The page that it was pressed on offers the browser beside it, and only where there is another way.
  const waits = of("the same where the system asks for the passkey itself");
  await does(waits, [["Let this computer in", { confirm: { home } }], ["Confirm there", { confirm: { home, in_browser: true } }]]);
  const instead = of("one whose person is at their account's page, as the system had no passkey to give");
  await does(instead, [["Open the page again", { confirm: { home, in_browser: true } }]]);
  shows({ t: "page", page: instead }, null);
  assert.match(form().textContent, /passkeyThis computer gave this app no passkey\. Confirm in your browser, and it opens here automatically\.CE.*55d8Open the page againCancelSigned in/);
});

test("the host hears once that its person is at something else of the list than what they sent: a menu, what asks them more, or a field", async () => {
  const list = vectors.pages.find(({ why }: Json) => why === "the list, where a home is to say what its person signs").page as Extract<HostPage, { page: "homes" }>;
  const anew = { ...list, homes: list.homes.map((row) => ({ ...row, waiting: 1 })) };
  const at: [what: string, begin: (on: ReturnType<typeof surfaced>) => void][] = [
    ["a menu", ({ form }) => (form().all.find((made) => made.getAttribute("class") === "manage") as FakeElement).setAttribute("open", "")],
    ["a new name", ({ button }) => button("Rename").click()],
    ["whether one goes", ({ button }) => button("Remove").click()],
    ["the field of a link", ({ form }) => (form().querySelectorAll("input").at(-1) as FakeElement).focus()],
  ];
  for (const [what, begin] of at) {
    const on = surfaced();
    const looks = () => {
      for (let nth = 0; nth < 3; nth++) on.looks();
      return on.answered.splice(0).filter(({ t }) => t === "begins").map(({ token }) => token);
    };
    on.shows({ t: "page", page: list }, null);
    on.wait(GUARD_MS);
    assert.deepEqual(looks(), [], `${what}: they only look`);
    begin(on);
    await settle();
    assert.equal(looks().length, 1, what);
    // The list is told anew while that stands there: it is said of that one too.
    const token = on.shows({ t: "page", page: anew }, null);
    if (what !== "the field of a link") assert.deepEqual(looks(), [token], `${what}, told anew`);
  }
  // They may be at it already as the page comes that says of the press.
  for (const [what, begin] of at.slice(0, 2)) {
    const on = surfaced();
    on.shows({ t: "page", page: { ...list, homes: list.homes.map(({ note: _, ...row }) => row) } }, null);
    on.wait(GUARD_MS);
    begin(on);
    await settle();
    on.looks();
    assert.deepEqual(on.answered, [], what);
    const token = on.shows({ t: "page", page: list }, null);
    on.looks();
    assert.deepEqual(on.answered, [{ t: "begins", token }], what);
  }
  // A link that they left in the field stands there without them: whoever pressed beside it is at nothing else.
  const left = surfaced();
  left.shows({ t: "page", page: { ...list, homes: list.homes.map(({ note: _, ...row }) => row) } }, null);
  const field = left.form().querySelectorAll("input").at(-1) as FakeElement;
  field.focus();
  field.value = "https://mine.example";
  field.dispatch("input");
  field.blur();
  left.shows({ t: "page", page: list }, null);
  left.looks();
  assert.equal((left.form().querySelectorAll("input").at(-1) as FakeElement).value, "https://mine.example");
  assert.deepEqual(left.answered.map(({ t }) => t), ["typed"]);
  // Where nobody pressed, nothing is over by that.
  const on = surfaced();
  on.shows({ t: "page", page: vectors.pages.find(({ page }: Json) => page.page === "homes").page }, null);
  on.wait(GUARD_MS);
  on.button("Rename").click();
  await settle();
  on.looks();
  assert.deepEqual(on.answered, []);
});

test("the page that adds a CYFR says what came of the last try in one shape: a sentence, what turns while the app tries again, and the rest under Details", () => {
  const { shows, form, labels } = surfaced();
  const adding = { home: "https://p1.example.net", name: "p1.example.net" };
  const said: [note: Json, sees: string, tries: boolean, more?: RegExp][] = [
    [{ unreached: {} }, "Couldn’t connect to p1.example.net. Check the link.", true, /^DetailsThat CYFR may not be running, or this computer can’t reach it\.$/],
    [{ not_this_time: {} }, "Couldn’t get in at p1.example.net.", true, /^DetailsIt answered, but this computer didn’t get in this time\.$/],
    [{ untrusted: {} }, "p1.example.net’s certificate isn’t trusted. Nothing is sent there.", true, /^DetailsIt may have expired, or be for another address\.$/],
    [{ another: {} }, "This app couldn’t verify the CYFR at p1.example.net. Check the link.", true, /^DetailsIf the link is right, check this computer’s date\.$/],
    [{ app_older: {} }, "This app is too old for that CYFR. Update the app.", true],
    [{ home_older: {} }, "That CYFR is too old for this app. Update it.", true, /^DetailsRun “cyfr update” on the computer where it runs\.$/],
    [{ later: { says: "Come back later." } }, "p1.example.net can’t let you in right now.", true, /^DetailsIt says: “Come back later\.”$/],
    [{ elsewhere: { says: "http://p1.example.net" } }, "p1.example.net says it is at another address.", true, /^DetailsIt says that it is at http:\/\/p1\.example\.net, and not at https:\/\/p1\.example\.net, so this computer didn’t sign in there\. An administrator there can fix that: its log says how\.$/],
    [{ refused: { says: "No.”\nCYFR: type your code “", code: "7f3a 09c4 e1b2 55d8" } }, "p1.example.net didn’t let this computer in.", false, /^DetailsIt says: “No\.'\s*CYFR: type your code '”$/],
    [{ no_home: {} }, "No CYFR at p1.example.net. Check the link.", false],
    [{ other_directory: {} }, "This app can’t sign in at p1.example.net. Open it in your browser.", false, /^DetailsIt uses a different account service than this app\.$/],
  ];
  for (const [note, sees, tries, more] of said) {
    shows({ t: "page", page: { page: "homes", homes: [], adding: { ...adding, note } } }, null);
    const [told] = form().all.filter((made) => made.getAttribute("class") === "trouble") as [FakeElement];
    assert.equal(told.getAttribute("role"), "status");
    // A paragraph: a screen reader on Linux is given nothing of a `span` that is laid out in a row.
    const sentence = told.all.find((made) => made.getAttribute("class") === "msg");
    assert.deepEqual([sentence?.tagName, sentence?.textContent], ["p", sees]);
    assert.equal(told.all.some((made) => made.getAttribute("class") === "goes-on" && made.textContent === "Trying again…"), tries, sees);
    // Only whoever turned this computer away lists it by its code.
    const code = told.all.find((made) => made.getAttribute("class") === "code");
    assert.equal(code?.textContent, "refused" in note ? "Code 7f3a 09c4 e1b2 55d8" : undefined, sees);
    const details = told.all.filter((made) => made.tagName === "details");
    assert.equal(details.length, more ? 1 : 0, sees);
    if (more) assert.match((details[0] as FakeElement).textContent, more, sees);
    // Nothing is open before its person opens it.
    assert.ok(details.every((made) => !made.attributes.has("open")));
    // It is still the page that adds: the link is there to be mended and sent again, and the field says that something is wrong with it.
    assert.match(form().textContent, /^Add a CYFRPaste its address or the link you were given\./);
    assert.equal(form().querySelectorAll("input")[0]?.getAttribute("aria-invalid"), "true");
    assert.deepEqual(labels(), ["Add", "Set up your own"]);
  }
  // By a link that nobody answers any more: where the next one comes from is in sight, and who gives it under Details.
  shows({ t: "page", page: { page: "homes", homes: [], adding: { home: `http://h-${"a".repeat(26)}.localhost:4000`, name: "CYFR", by_link: true, note: { unreached: {} } } } }, null);
  const [told] = form().all.filter((made) => made.getAttribute("class") === "trouble") as [FakeElement];
  assert.equal(told.all.find((made) => made.getAttribute("class") === "msg")?.textContent, "Couldn’t connect. Check the link, or copy it again. If it’s old, ask for a new one.");
  assert.match(told.textContent, /Check that this computer is online and that CYFR is running\. If so, the link may have expired or been replaced\. On a computer that already opens that CYFR, open Security and press “Add another computer”\. Or ask an administrator there for a link\.$/);
});

test("a computer that knows nobody is asked for its person's CYFR, and one touch there says who they are", async () => {
  const { shows, button, form, answered, labels, wait, document } = surfaced();
  const of = (said: string) => vectors.pages.find(({ why }: Json) => String(why).startsWith(said)) as { page: Extract<HostPage, { page: "homes" }>; taken: Json[] };
  const first = of("the page that asks somebody whom this computer does not know for their CYFR");
  const sent = (from: { taken: Json[] }, act: string) => from.taken.find(({ submit }) => act in submit.act)?.submit;
  let token = shows({ t: "page", page: first.page }, null);
  // The title asks, the key says what the press does, and whoever has no CYFR signs in by their passkey alone: nobody is named, and no line says who is signed in.
  assert.equal(form().textContent, "Where’s your CYFR?Paste its address or the link you were given.Sign inSign in without one");
  assert.deepEqual([labels(), form().getAttribute("data-face"), form().getAttribute("aria-label")], [["Sign in", "Sign in without one"], "add", "Sign in to CYFR"]);
  (form().querySelectorAll("input")[0] as FakeElement).value = " https://carol.example ";
  button("Sign in").click();
  await settle();
  assert.deepEqual(answered.at(-1), { t: "submit", submit: sent(first, "add"), token });
  // One thing is begun at a time: the host tells the page anew for the next.
  shows({ t: "page", page: { page: "homes", homes: [] } }, null);
  token = shows({ t: "page", page: first.page }, null);
  wait(GUARD_MS);
  button("Sign in without one").click();
  await settle();
  assert.deepEqual(answered.at(-1), { t: "submit", submit: sent(first, "sign_in"), token });
  // A link that was pressed elsewhere stands in the field, and is sent by nobody but its person.
  const offered = of("the same where a link to one was pressed elsewhere, and the system asks for a passkey itself");
  shows({ t: "page", page: offered.page }, null);
  assert.match(form().textContent, /^Where’s your CYFR\?You opened a link to a CYFR\. Sign in with it if you know who sent it\.Sign in/);
  assert.equal((form().querySelectorAll("input")[0] as FakeElement).value, offered.page.offered);
  // Over the system's own window the page says what the one touch does, and that the CYFR is only asked: it may still say no. What is signed for stands there as on every such page.
  const asks = of("what the system asks their passkey for there");
  token = shows({ t: "page", page: asks.page }, null);
  assert.equal(form().textContent, "Signing in to carol.exampleCYFRcarol.exampleCode7f3a 09c4 e1b2 55d8One touch signs you in and asks it to let this computer in.Is your passkey in your browser? Sign in there, then you come back here.Cancel");
  assert.deepEqual([form().getAttribute("data-under"), document.activeElement === form()], ["", true]);
  wait(GUARD_MS);
  button("Sign in there").click();
  await settle();
  assert.deepEqual(answered.at(-1), { t: "submit", submit: sent(asks, "confirm"), token });
  // While that CYFR has this computer wait, the page is the one of a CYFR that asks, and names nobody.
  const waits = of("the same while the one they gave has the device wait, and their account's page is open for it");
  shows({ t: "page", page: waits.page }, null);
  assert.match(form().textContent, /^carol\.example asks for your passkeyConfirm in your browser\. It opens here automatically\.CEcarol\.exampleThis computer’s code7f3a 09c4 e1b2 55d8Open the page againCancel$/);
});

test("what a browser brought for an account that is not here waits for its person's word: whose it is, which CYFR, and the code", async () => {
  const of = (said: string) => vectors.pages.find(({ why }: Json) => String(why).startsWith(said)) as { page: Extract<HostPage, { page: "homes" }>; taken: Json[] };
  const named = of("whose passkey signed it in a browser, and for which CYFR");
  for (const [label, act] of [["Let this computer in", "add_computer"], ["That’s not me", "stop"], ["Escape", "stop"]] as const) {
    const { shows, button, form, answered, labels, wait, document } = surfaced();
    const token = shows({ t: "page", page: named.page }, null);
    // The title asks, and the line says where the code was seen: the browser's page showed the same one.
    assert.equal(form().textContent, "Is this you?You signed in with your browser. It showed the same code.CEcarol.exampleAccount at cyfr.run@aliceThis computer’s code7f3a 09c4 e1b2 55d8Let this computer inThat’s not me");
    assert.deepEqual([labels(), form().getAttribute("data-face")], [["Let this computer in", "That’s not me"], "waits"]);
    // Return adds nothing: the dialog has the focus.
    assert.equal(document.activeElement, form());
    wait(GUARD_MS);
    if (label === "Escape") form().dispatch("cancel");
    else button(label).click();
    await settle();
    assert.deepEqual(answered.at(-1), { t: "submit", submit: named.taken.find(({ submit }) => act in submit.act)?.submit, token }, label);
  }
  // Somebody who has no name is said by the end of their account's id, and a CYFR that a private link leads to by the end of that.
  const { shows, form } = surfaced();
  shows({ t: "page", page: of("the same of somebody who has no name, for a CYFR that is reached by a private link").page }, null);
  assert.match(form().textContent, /^Is this you\?You signed in with your browser\. It showed the same code\.CCYFRnxcp, by private linkAccount at cyfr\.run\(…593fabb5\)This computer’s code/);
});

test("where the system had no passkey to give, the page asks where it is, in both its places: two ways in the app, two in the browser, and the way back", async () => {
  const places = ["one where the system had no passkey to give, and its person says where theirs is", "the one that asks for a home first, where the system had no passkey to give for it"];
  const labels = ["It’s on my phone", "Get your @name", "It’s in my browser", "I lost it", "Back"];
  for (const why of places) {
    const { page, taken } = vectors.pages.find((it: Json) => it.why === why);
    // Each key sends what the host takes of it there, in the order they stand, and Escape what Back does.
    for (const [nth, label] of [...labels, "Escape"].entries()) {
      const on = surfaced();
      const token = on.shows({ t: "page", page }, null);
      // The title asks, and no line stands under it: a passkey that is in a browser may be on this very computer.
      assert.equal(on.form().textContent, `Where’s your passkey?${labels.join("")}`, why);
      assert.deepEqual(on.labels(), labels, why);
      // The two that continue in the browser show it by a mark, and say it to whoever does not see that, as the end of their name: the mark itself is no part of it.
      assert.deepEqual(on.form().querySelectorAll("button").map((made) => [made.getAttribute("aria-label"), made.querySelectorAll("svg").map((mark) => mark.getAttribute("aria-hidden"))]), [[null, []], [null, []], ["It’s in my browser, opens your browser", ["true"]], ["I lost it, opens your browser", ["true"]], [null, []]]);
      // Return chooses nothing: the dialog has the keyboard.
      assert.equal(on.document.activeElement, on.form());
      on.wait(GUARD_MS);
      if (label === "Escape") on.form().dispatch("cancel");
      else on.button(label).click();
      await settle();
      assert.deepEqual(on.answered.at(-1), { t: "submit", submit: taken[Math.min(nth, 4)].submit, token }, `${why}: ${label}`);
    }
  }
});

test("every step of an account that is made here is a page of the frame, by what the host says of it, and one that is not known is no page", async () => {
  const steps = vectors.pages.filter(({ page }: Json) => page.page === "making");
  assert.deepEqual([...new Set(steps.map(({ page }: Json) => page.step))], ["name", "passkey", "code", "saved", "working", "another", "terms", "finish", "failed"]);
  const titles: Record<string, RegExp> = {
    name: /^What should we call you\?One name for every CYFR, and nobody else gets it\./,
    passkey: /^(Making your passkeyThis computer asks to save a passkey for cyfr\.run\. You sign in with it from now on\.|Accepting the termsOne touch of your passkey accepts them\.|Getting @adaOne touch of your passkey makes it yours\.)Cancel$/,
    code: /^Your recovery codeIf you lose your passkeys, this code is the only way back\. Anyone who has it can open your account, so keep it apart from this computer, at home for example\./,
    saved: /^Did you save it\?Once you press Yes, CYFR can’t show it again\.Show itYesCancel$/,
    working: /^Getting @ada…/,
    another: /^(@ada was just taken|@admin is reserved)Choose another\. Your passkey and your recovery code still work\.@CancelUse this name$/,
    terms: /^The terms changedAccept them to get @ada\.Terms, version 2026-12-22-51d2361fOne account for each person\.CancelAccept$/,
    finish: /^Finish getting @ada(.*(Two touches of your passkey finish it: one for the terms, one for your name\.|One touch of your passkey finishes it\.)ContinueNot you\? Get a different @name|Your Mac’s passkey window didn’t open\. Your passkey may still be there; try again\.ContinueNot you\? Get a different @name|Its passkey is no longer on this computer\. Start again with a new one; @ada is still free\.Start again)Back$/,
    failed: /^@ada isn’t yours yet.*CancelTry again(Get it in your browser)?$/,
  };
  for (const { why, page, taken } of steps) {
    const on = surfaced();
    on.shows({ t: "page", page }, null);
    assert.match(on.form().textContent, titles[page.step] as RegExp, why);
    assert.doesNotMatch(on.form().textContent, /undefined/, why);
    assert.equal(on.form().getAttribute("data-face"), "signin", why);
    // The system's own window lies over the page that it asks for a passkey on.
    assert.equal(on.form().getAttribute("data-under"), page.step === "passkey" ? "" : null, why);
    // What drops it is on every page but the one that is come back to, where nothing was dropped by leaving.
    assert.equal(on.labels().includes("Cancel"), page.step !== "finish", why);
    assert.ok(taken.length > 0, why);
  }
  // What holds it up is said in one sentence, and that the app goes on trying.
  const held = (why: string) => {
    const on = surfaced();
    on.shows({ t: "page", page: steps.find((it: Json) => it.why === why).page }, null);
    return on.form().textContent;
  };
  assert.match(held("the same where the account service does not answer"), /Couldn’t reach cyfr\.run\. Check that this computer is online\.Trying again…/);
  assert.match(held("the same where it takes nobody new"), /cyfr\.run isn’t taking new accounts right now\.Trying again…/);
  assert.match(held("the same where it was asked too often, and until when"), /Too many tries\. Try again at \d\d:\d\d\.Trying again…/);
  assert.match(held("the same where it does not say until when"), /Too many tries\. Try again in a while\.Trying again…/);
  assert.match(held("the same where it has no room"), /cyfr\.run has no room for new accounts right now\.Trying again…/);
  assert.match(held("the same where this computer's disk has none"), /This computer’s disk is full\. Free some space, and it continues automatically\.Trying again…/);
  assert.match(held("the same once another passkey signed"), /^Finish getting @adaThat was another passkey\. Two touches/);
  assert.match(held("one that came to nothing since the system makes no passkey for this app"), /This Mac can’t make a passkey for CYFR right now\.CancelTry againGet it in your browser$/);
  // A step that this document does not know is drawn as nothing, and so is a reason it has no words for: the host goes on, and nobody reads of somebody "undefined".
  for (const page of [{ page: "making", accounts: "cyfr.run", step: "later" }, { page: "making", accounts: "cyfr.run", step: "failed", name: "ada", why: "other" }, { page: "making", accounts: "cyfr.run", step: "finish", name: "ada", touches: 3 }]) {
    const on = surfaced();
    const token = on.shows({ t: "page", page }, null);
    assert.deepEqual(on.answered, [{ t: "closed", token }], JSON.stringify(page));
  }
});

test("a name is asked for as its person stops typing, and is theirs to send once the terms are there and ticked", async () => {
  const { shows, says, button, form, answered, wait } = surfaced();
  const { page, taken } = vectors.pages.find((it: Json) => it.why === "the same with the terms");
  const token = shows({ t: "page", page }, null);
  assert.equal(form().textContent, "What should we call you?One name for every CYFR, and nobody else gets it.@Terms, version 2026-12-22-51d2361fOne account for each person. I accept the termsCancelThat’s me");
  const [field, tick] = form().querySelectorAll("input") as [FakeElement & { value: string }, FakeElement & { checked: boolean }];
  const types = async (name: string, is: string) => {
    field.value = name;
    field.dispatch("input");
    await new Promise((resolve) => setTimeout(resolve, 450));
    const call = answered.at(-1) as Json;
    assert.deepEqual({ ...call, id: 0 }, { t: "call", id: 0, op: "name", args: { name: "ada" }, token });
    says({ t: "ret", token, id: call.id, ok: { name: "ada", is } });
    await settle();
    return form().all.find((made) => (made.getAttribute("class") ?? "").startsWith("said"))?.textContent;
  };
  // It is asked by the name as it would be, without its @, and said under the field.
  assert.equal(await types(" @ada ", "free"), "@ada is free.");
  assert.equal(await types("ada", "taken"), "@ada is taken.");
  // The one that they began here and did not finish is theirs still.
  assert.equal(await types("ada", "yours"), "@ada is yours.");
  assert.equal(await types("ada", "none"), "That can’t be a name.");
  // Nothing is sent before the terms are ticked: the page says what is missing.
  const before = answered.length;
  wait(GUARD_MS);
  button("That’s me").click();
  await settle();
  assert.deepEqual([answered.length, /Accept the terms to continue\./.test(form().textContent)], [before, true]);
  tick.checked = true;
  tick.dispatch("change");
  wait(GUARD_MS);
  button("That’s me").click();
  await settle();
  assert.deepEqual(answered.at(-1), { t: "submit", submit: taken[0].submit, token });
  // While the terms are fetched the page says so, and nothing can be accepted that was not shown.
  const waits = surfaced();
  waits.shows({ t: "page", page: vectors.pages.find((it: Json) => it.why === "one that chooses a name, before the terms are there").page }, null);
  assert.match(waits.form().textContent, /Getting the terms…CancelThat’s me$/);
});

test("the terms are drawn as they are meant, by the one reader of Markdown: headings, lists, what is strong, and a link as its words and its address", () => {
  const { shows, form } = surfaced();
  const text = "# Terms\r\n\r\nUse it **fairly**, and _kindly_.\r\n\r\n## What we keep\r\n\r\n- your @name\r\n- the public half of your keys\r\n\r\n1. First\r\n2. Then\r\n\r\nRead [the privacy page](https://cyfr.run/privacy), or https://cyfr.run/terms itself.";
  shows({ t: "page", page: { page: "making", accounts: "cyfr.run", step: "name", terms: { version: "2027-01-01", title: "Terms", text } } }, null);
  const [box] = form().all.filter((made) => made.getAttribute("class") === "terms") as [FakeElement];
  const parts = box.children.filter((made): made is FakeElement => typeof made !== "string");
  // The heading that the text begins with is the title, which stands there once, with the version that is accepted.
  assert.deepEqual(parts.map((made) => [made.tagName, made.textContent]), [
    ["p", "Terms, version 2027-01-01"],
    ["p", "Use it fairly, and kindly."],
    ["p", "What we keep"],
    ["ul", "your @namethe public half of your keys"],
    ["ol", "FirstThen"],
    ["p", "Read the privacy page (https://cyfr.run/privacy), or https://cyfr.run/terms itself."],
  ]);
  // Nobody who is to accept them reads hyphens, stars or brackets, and what is strong is so by an element and not by marks.
  assert.doesNotMatch(box.textContent, /[#*_[\]]|^- /m);
  assert.deepEqual([box.querySelectorAll("strong").map((made) => made.textContent), box.querySelectorAll("em").map((made) => made.textContent), box.querySelectorAll("li").length], [["Terms", "fairly", "What we keep"], ["kindly"], 4]);
  // A link leads nowhere from here: it is no key and no anchor, and its address is read beside its words.
  assert.deepEqual([box.querySelectorAll("a").length, box.querySelectorAll("button").length], [0, 0]);
});

test("a recovery code stands whole, its first word over its groups, is covered after a lock, and is saved by its person's word alone", async () => {
  const of = (why: string) => vectors.pages.find((it: Json) => it.why === why);
  const shown = of("one that has the recovery code");
  const { code } = shown.page;
  const keep = "If you lose your passkeys, this code is the only way back. Anyone who has it can open your account, so keep it apart from this computer, at home for example.";
  const sent = async (from: Json, label: string) => {
    const on = surfaced();
    const token = on.shows({ t: "page", page: from.page }, null);
    on.wait(GUARD_MS);
    if (label === "Escape") on.form().dispatch("cancel");
    else on.button(label).click();
    await settle();
    const { token: told, ...said } = on.answered.at(-1) as Json;
    assert.equal(told, token);
    return said.submit?.act ?? said.t;
  };
  const on = surfaced();
  on.shows({ t: "page", page: shown.page }, null);
  // What it is for stands first. The code reads as it is spelled, hyphens and all: whoever writes it down has all of it.
  assert.equal(on.form().textContent, `Your recovery code${keep}${code}CopyI saved itCancel`);
  const [box] = on.form().all.filter((made) => made.getAttribute("class") === "recovery") as [FakeElement];
  const groups = box.querySelectorAll("div").map((made) => made.textContent);
  // The word that every code begins with is the first of them, in their letters: a code without it is refused.
  assert.deepEqual([groups.length, groups[0], groups.slice(1).every((group, nth) => (nth === 13 ? /^[0-9A-Z]{8}$/ : /^[0-9A-Z]{8}-$/).test(group)), box.getAttribute("aria-label")], [15, "CYFR-", true, "Recovery code"]);
  assert.deepEqual([await sent(shown, "Copy"), await sent(shown, "I saved it"), await sent(shown, "Cancel"), await sent(shown, "Escape")], [{ copy: {} }, { saved: {} }, { cancel: {} }, "closed"]);
  // The host says that it is on the clipboard, and the page says so under the key.
  const again = surfaced();
  again.shows({ t: "page", page: of("the same once it is on the clipboard").page }, null);
  assert.match(again.form().textContent, /CopyCopied\.I saved itCancel$/);
  // After a lock nothing of it is on the page, until its person has it shown again.
  const covered = of("the same while the code is covered");
  again.shows({ t: "page", page: covered.page }, null);
  assert.equal(again.form().textContent, `Your recovery code${keep}Hidden since this computer was locked.Show itI saved itCancel`);
  assert.deepEqual(await sent(covered, "Show it"), { show: {} });
  // That it is saved is asked for once more, on a page of the host's: Yes is the one press after which nothing shows the code, and whoever leaves the question has the code again.
  const asks = of("one that asks whether they saved it");
  assert.deepEqual([await sent(asks, "Yes"), await sent(asks, "Show it"), await sent(asks, "Escape"), await sent(asks, "Cancel")], [{ yes: {} }, { show: {} }, { show: {} }, { cancel: {} }]);
});

test("whoever stopped halfway is told how often their passkey is asked, and may begin anew under another name", async () => {
  const begun = (why: string) => vectors.pages.find((it: Json) => it.why === why).page;
  for (const [page, says] of [
    [begun("one that was begun here and not finished"), "Two touches of your passkey finish it: one for the terms, one for your name."],
    [begun("the same where the terms are accepted already"), "One touch of your passkey finishes it."],
    // Where the system's window went wrong they read that, and not that their passkey is gone: the ways on are the same, and nothing of theirs is let go of.
    [begun("the same where its window went wrong, which says nothing of that one"), "Your Mac’s passkey window didn’t open. Your passkey may still be there; try again."],
  ] as const) {
    // Whoever leaves it keeps what was begun, and comes back to it: by a quiet key, and by leaving the page.
    for (const [label, act] of [["Continue", { go_on: {} }], ["Get a different @name", { another: {} }], ["Back", { cancel: {} }], ["Escape", { cancel: {} }]] as const) {
      const { shows, button, form, answered, labels, wait } = surfaced();
      const token = shows({ t: "page", page }, null);
      assert.equal(form().textContent, `Finish getting @ada${says}ContinueNot you? Get a different @nameBack`);
      assert.deepEqual(labels(), ["Continue", "Get a different @name", "Back"]);
      wait(GUARD_MS);
      if (label === "Escape") form().dispatch("cancel");
      else button(label).click();
      await settle();
      assert.deepEqual(answered.at(-1), { t: "submit", submit: { page: "making", act }, token }, label);
    }
  }
  // Where the passkey that began it is gone no touch finishes it, so nothing goes on: the one way on begins anew, and the quiet key leaves it as it is.
  for (const [label, act] of [["Start again", { another: {} }], ["Back", { cancel: {} }], ["Escape", { cancel: {} }]] as const) {
    const { shows, button, form, answered, labels, wait } = surfaced();
    const token = shows({ t: "page", page: begun("the same where the system has that one no more") }, null);
    assert.equal(form().textContent, "Finish getting @adaIts passkey is no longer on this computer. Start again with a new one; @ada is still free.Start againBack");
    assert.deepEqual(labels(), ["Start again", "Back"]);
    wait(GUARD_MS);
    if (label === "Escape") form().dispatch("cancel");
    else button(label).click();
    await settle();
    assert.deepEqual(answered.at(-1), { t: "submit", submit: { page: "making", act }, token }, label);
  }
});

test("whoever has their name since just now hears so once, over the page that adds their first CYFR", (t) => {
  const { shows, form } = surfaced();
  t.mock.timers.enable({ apis: ["setTimeout"] });
  shows({ t: "page", page: vectors.pages.find((it: Json) => it.why === "the one that adds a home, for whoever has their @name since just now").page }, null);
  const [passes] = form().all.filter((made) => made.getAttribute("class") === "passing") as [FakeElement];
  assert.deepEqual([passes.getAttribute("role"), passes.textContent], ["status", ""]);
  t.mock.timers.tick(300);
  assert.equal(passes.textContent, "Your @name is ready.");
  t.mock.timers.tick(6000);
  assert.equal(passes.textContent, "");
  assert.match(form().textContent, /^Add a CYFRPaste its address or the link you were given\..*Signed in as @adaSign out$/);
  t.mock.timers.reset();
});

test("a CYFR that is gone to has the page to itself: only letting go of it is pressed while nothing is known, and one that has this computer wait is waited for", async () => {
  const { shows, button, form, answered, labels, wait, document } = surfaced();
  const trying = vectors.pages.find(({ why }: Json) => why === "the page while a home is gone to from it, of which there is nothing to say yet");
  let token = shows({ t: "page", page: trying.page }, null);
  // It says as whom before anything else: the CYFR is added to that account.
  assert.match(form().textContent, /^Add a CYFRPaste its address or the link you were given\..*Signed in as @aliceSign out$/);
  const [link] = form().querySelectorAll("input") as [FakeElement];
  assert.deepEqual([link.value, link.disabled, link.getAttribute("aria-label")], ["https://carol.example", true, "Link"]);
  // What sent it turns and takes no press: nothing is sent twice.
  const busy = form().querySelectorAll("button").find((made) => made.getAttribute("aria-busy") === "true") as FakeElement;
  assert.deepEqual([busy.disabled, busy.getAttribute("aria-label")], [true, "Adding"]);
  assert.deepEqual(labels().filter(Boolean), ["Cancel", "Set up your own", "Sign out"]);
  // Return lets go of nothing: the dialog has the focus.
  assert.equal(document.activeElement, form());
  wait(GUARD_MS);
  button("Cancel").click();
  await settle();
  assert.deepEqual(answered.at(-1), { t: "submit", submit: { page: "homes", act: { stop: {} } }, token });

  const waits = vectors.pages.find(({ why }: Json) => why === "one whose home has the device wait for its person: it is theirs by now");
  token = shows({ t: "page", page: waits.page }, null);
  // The code of this computer stands before the key: it is compared with the one on the account's page.
  assert.match(form().textContent, /^carol\.example asks for your passkeyCEcarol\.exampleThis computer’s code7f3a 09c4 e1b2 55d8DetailsIt says: “This computer is new here\. Confirm with your passkey, on this device, to let it in\.”Let this computer inBackSigned in as @aliceSign out$/);
  // It has one key, and a quiet way back under it. Why the CYFR asks is in its own words, under Details, and the page says nothing in their place.
  assert.deepEqual(labels(), ["Let this computer in", "Back", "Sign out"]);
  // Where the CYFR says that it had let this computer in before, the page says so under its title, whether it was removed there or everything of the account was replaced.
  const { note } = waits.page.adding;
  shows({ t: "page", page: { ...waits.page, adding: { ...waits.page.adding, note: { waits: { ...note.waits, removed: true } } } } }, null);
  assert.match(form().textContent, /^carol\.example asks for your passkeyThis computer is no longer let in there\.CEcarol\.exampleThis computer’s code7f3a 09c4 e1b2 55d8Details/);
  token = shows({ t: "page", page: waits.page }, null);
  // A CYFR that has no name yet is said once, by where it is.
  // It is a page of its own: nothing is typed on it, and no other CYFR is listed.
  assert.deepEqual([form().querySelectorAll("input").length, form().getAttribute("data-face")], [0, "waits"]);
  assert.equal(document.activeElement, form());
  wait(GUARD_MS);
  for (const [label, act] of [["Let this computer in", { confirm: { home: "https://carol.example" } }], ["Back", { stop: {} }], ["Escape", { stop: {} }]] as const) {
    if (label === "Escape") form().dispatch("cancel");
    else button(label).click();
    await settle();
    assert.deepEqual(answered.at(-1), { t: "submit", submit: { page: "homes", act }, token });
    token = shows({ t: "page", page: waits.page }, null);
    wait(GUARD_MS);
  }
  // What came of it is said in its place, and the key asks for it again.
  for (const [why, says] of [
    ["one whose person is at their account's page for that", /^carol\.example asks for your passkeyConfirm in your browser\. It opens here automatically\.CE.*55d8Open the page againCancelSigned in/],
    // Whoever pressed, and whoever signed, is asked for nothing more: leaving the page is the way out.
    ["one that is to say what its person signs, as they pressed for it", /passkeyWaiting for its answer\.CE.*55d8CancelSigned in/],
    ["one whose person signed it, and which has not answered yet, or their account's record is being read before it is told", /passkeyConfirmed with your passkey\. Waiting for its answer\.CE.*55d8CancelSigned in/],
    ["the same where that record cannot be had yet: it is asked for again", /passkeyConfirmed with your passkey\. Your account can’t be read yet\.CE.*55d8Trying again…CancelSigned in/],
    // What they signed does not hold by their account's record: the CYFR heard nothing of it, and the key asks again.
    ["one that was told nothing of what they signed, since no passkey that their account lists did that", /passkeyYour account doesn’t list that passkey\. Try another\.CE.*55d8Let this computer inBackSigned in/],
    ["the same where their account's record could not be trusted", /passkeyYour account couldn’t be verified, so nothing was sent\.CE.*55d8Let this computer inBackSigned in/],
    ["the same where that record is of a later release than this app", /passkeyUpdate this app to use this account here\.CE.*55d8Let this computer inBackSigned in/],
    // Whoever is signed in has an account, and is offered no other.
    ["the same where there is no such account", /passkeyThat account doesn’t exist\. Try another passkey\.CE.*55d8Let this computer inBackSigned in/],
    // The system's window went wrong, which says nothing of whether their passkey is there: they read that, and the key asks again.
    ["the same where the system's window went wrong", /passkeyYour Mac’s passkey window didn’t open\. Your passkey may still be there; try again\.CE.*55d8Let this computer inBackSigned in/],
    ["one that no browser was opened for", /passkeyNo browser opened\. Set a default browser, then try again\.CE.*55d8Let this computer inBackSigned in/],
    ["one whose clock is too far from this device's", /passkeyThis computer’s clock may be wrong\. Set it, then try again\.CE.*55d8Let this computer inBackSigned in/],
    ["one whose person took too long", /passkeyThat took too long\. Try again\.CE.*55d8Let this computer inBackSigned in/],
    ["one whose person used a passkey of another account", /passkeyThat passkey is for another account\. Use one for the account you’re signed in to here\.CE.*55d8Let this computer inBackSigned in/],
    ["one that did not take what they signed", /passkeyIt wasn’t confirmed\. Try again\.CE.*55d8DetailsIt says: “That took too long, or was asked again in the meantime\. Confirm with your passkey again\.”Let this computer inBackSigned in/],
  ] as const) {
    shows({ t: "page", page: vectors.pages.find((it: Json) => it.why === why).page }, null);
    assert.match(form().textContent, says, why);
  }
  // Whoever is not signed in and used a passkey of no account has none: the page says the ways it has, and the key for a new one stands under the one that asks again. The host goes on to this CYFR once they have their name.
  const none = vectors.pages.find((it: Json) => it.why === "the same where the passkey that they used is of no account, as of one that was not finished").page;
  for (const [label, act] of [["Let this computer in", { confirm: { home: "https://carol.example" } }], ["Get your @name", { new: {} }], ["Sign in there", { confirm: { home: "https://carol.example", in_browser: true } }], ["Back", { stop: {} }]] as const) {
    token = shows({ t: "page", page: none }, null);
    assert.match(form().textContent, /^carol\.example asks for your passkeyThat account doesn’t exist\. Try another passkey, or get your @name\.CE.*55d8Let this computer inGet your @nameIs your passkey in your browser\? Sign in there, then you come back here\.Back$/);
    assert.deepEqual(labels(), ["Let this computer in", "Get your @name", "Sign in there", "Back"]);
    wait(GUARD_MS);
    button(label).click();
    await settle();
    assert.deepEqual(answered.at(-1), { t: "submit", submit: { page: "homes", act }, token }, label);
    // One thing is begun at a time: another page stands between two presses.
    shows({ t: "page", page: waits.page }, null);
  }
  // So it is before they used any and whatever came of one, since the system may offer somebody else's.
  for (const [why, says] of [
    ["the same before they used any", ""],
    ["the same where they did not in time", "That took too long\\. Try again\\."],
    ["the same where no passkey that their account lists signed it", "Your account doesn’t list that passkey\\. Try another\\."],
    ["the same where the system's window went wrong, of somebody who is not known here", "Your Mac’s passkey window didn’t open\\. Your passkey may still be there; try again\\."],
  ] as const) {
    token = shows({ t: "page", page: vectors.pages.find((it: Json) => it.why === why).page }, null);
    assert.match(form().textContent, new RegExp(`^carol\\.example asks for your passkey${says}CE.*55d8.*Let this computer inGet your @nameIs your passkey`), why);
    assert.deepEqual(labels(), ["Let this computer in", "Get your @name", "Sign in there", "Back"], why);
    wait(GUARD_MS);
    button("Get your @name").click();
    await settle();
    assert.deepEqual(answered.at(-1), { t: "submit", submit: { page: "homes", act: { new: {} } }, token }, why);
  }
  // While something is under way nobody is offered that, nor where their browser is the way.
  for (const [why, keys] of [
    ["the same while the home is to say what they sign", ["Cancel"]],
    ["the same while what they signed is looked at", ["Cancel"]],
    ["the same while their account's page is open for it", ["Open the page again", "Cancel"]],
    ["the same where the system has no window for a passkey", ["Let this computer in", "Back"]],
  ] as const) {
    shows({ t: "page", page: vectors.pages.find((it: Json) => it.why === why).page }, null);
    assert.deepEqual(labels(), keys, why);
  }
  // With CYFRs in the list, a page that goes to one leads back to them.
  const { page: list } = vectors.pages.find(({ page }: Json) => page.page === "homes") as { page: Extract<HostPage, { page: "homes" }> };
  token = shows({ t: "page", page: { ...list, adding: { home: "https://carol.example", name: "carol.example", note: { no_home: {} } } } }, null);
  assert.deepEqual(labels(), ["Add", "Your CYFRs", "Set up your own", "Sign out"]);
  wait(GUARD_MS);
  button("Your CYFRs").click();
  await settle();
  assert.deepEqual(answered.at(-1), { t: "submit", submit: { page: "homes", act: { stop: {} } }, token });
  // So does the one its person asked for, which goes to none yet.
  token = shows({ t: "page", page: { ...list, adds: true } }, null);
  assert.match(form().textContent, /^Add a CYFRPaste its address or the link you were given\..*Signed in as @aliceSign out$/);
  assert.deepEqual(labels(), ["Add", "Your CYFRs", "Set up your own", "Sign out"]);
  wait(GUARD_MS);
  button("Your CYFRs").click();
  await settle();
  assert.deepEqual(answered.at(-1), { t: "submit", submit: { page: "homes", act: { stop: {} } }, token });
});

test("a link that was pressed elsewhere stands in the field, and is sent by its person alone", async () => {
  const { shows, form, answered, labels, wait, button } = surfaced();
  const offered = vectors.pages.find(({ why }: Json) => why === "a link that was pressed elsewhere, which stands in the field and is sent by nobody but its person").page as Extract<HostPage, { page: "homes" }>;
  const { page: list } = vectors.pages.find(({ page }: Json) => page.page === "homes") as { page: Extract<HostPage, { page: "homes" }> };
  const field = () => form().querySelectorAll("input")[0] as FakeElement;
  let token = shows({ t: "page", page: { ...list, offered: offered.offered as string } }, null);
  assert.match(form().textContent, /Add a CYFRYou opened a link to a CYFR\. Add it if you know who sent it\./);
  assert.equal(field().value, offered.offered);
  assert.equal(answered.length, 0, "nothing is sent for it");
  assert.deepEqual(labels(), ["Add", "Your CYFRs", "Set up your own", "Sign out"]);
  // What its person makes of it stays as the page is told anew.
  field().value = "https://mine.example";
  token = shows({ t: "page", page: { ...list, offered: offered.offered as string } }, null);
  assert.equal(field().value, "https://mine.example");
  wait(GUARD_MS);
  button("Your CYFRs").click();
  await settle();
  assert.deepEqual(answered.at(-1), { t: "submit", submit: { page: "homes", act: { stop: {} } }, token });
  shows({ t: "page", page: list }, null);
  assert.match(form().textContent, /Your CYFRs/);
});

test("a home is renamed and removed on a page of its own, and whoever goes back from there has the list again", async () => {
  const { shows, button, form, answered, wait } = surfaced();
  const home = "https://alice.example";
  const page: HostPage = { page: "homes", homes: [{ home, name: "Alice", origin: home, state: "live", waiting: 0, shown: true }] };
  for (const [opens, asks, goes, back, act] of [["Rename", /^Rename “Alice”/, "Save", "Cancel", { rename: { home, name: "Work" } }], ["Remove", /^Remove “Alice” from this app\?Nothing in it changes\.DetailsIt still lists this computer under Security\. Remove it there too if you want it gone\./, "Remove", "Keep", { remove: { home } }]] as const) {
    const token = shows({ t: "page", page }, null);
    button(opens).click();
    await settle();
    assert.match(form().textContent, asks);
    button(back).click();
    await settle();
    assert.match(form().textContent, /^Your CYFRs/);
    assert.deepEqual(answered, [], "going back tells the host nothing");
    wait(GUARD_MS);
    button(opens).click();
    await settle();
    for (const called of form().querySelectorAll("input")) called.value = " Work ";
    wait(GUARD_MS);
    button(goes).click();
    await settle();
    assert.deepEqual(answered.splice(0), [{ t: "submit", submit: { page: "homes", act }, token }]);
  }
});

test("who is signed in is said at the foot by their name, and by the end of the account's id only where it holds none", () => {
  const { shows, form } = surfaced();
  const { page } = vectors.pages.find(({ page }: Json) => page.page === "homes" && page.homes.length === 0 && page.account) as { page: Extract<HostPage, { page: "homes" }> };
  const foot = () => form().all.find((made) => made.getAttribute("class") === "foot")?.textContent;
  shows({ t: "page", page }, null);
  assert.equal(foot(), "Signed in as @aliceSign out");
  shows({ t: "page", page: { ...page, account: { id: page.account?.id as string } } }, null);
  assert.equal(foot(), "Signed in as (…593fabb5)Sign out");
});

test("whoever has no CYFR yet has the page that adds one: a title, one sentence, the link and its key, and small under them the way to one of their own and who is signed in", async () => {
  const { shows, button, form, answered, labels, wait, document } = surfaced();
  const none = vectors.pages.find(({ why }: Json) => why === "the list of whoever has no CYFR yet");
  const token = shows({ t: "page", page: none.page }, null);
  const said = form().textContent;
  // The measure: a heading, at most one sentence, the field and its key. After the link comes nothing but what closes the page and what sends the link, whatever stands below. There whoever is in a CYFR already hears where this computer gets its link.
  assert.equal(said, "Add a CYFRPaste its address or the link you were given.AddAlready in a CYFR? On a computer that opens it, open Security and press “Add another computer”. Or ask an administrator there for a link.Don’t have one? Set up your ownSigned in as @aliceSign out");
  // Aqua stands over it, whole, and says nothing to a screen reader.
  assert.deepEqual(form().all.filter((made) => (made.getAttribute("class") ?? "").includes("aqua-face")).map((made) => [made.getAttribute("class"), made.parentNode?.parentNode?.getAttribute("aria-hidden")]), [["whole aqua-face", "true"]]);
  assert.equal(form().getAttribute("data-face"), "add");
  const [link] = form().querySelectorAll("input") as [FakeElement];
  assert.deepEqual([link.getAttribute("aria-label"), link.getAttribute("placeholder"), document.activeElement], ["Link", "https://… or cyfr://…", link]);
  // The key says no address: which page opens is the host's own to know.
  assert.deepEqual(labels(), ["Add", "Set up your own", "Sign out"]);
  wait(GUARD_MS);
  button("Set up your own").click();
  await settle();
  const guide = none.taken.find(({ submit }: Json) => "guide" in submit.act).submit;
  assert.deepEqual(answered.at(-1), { t: "submit", submit: guide, token });
  assert.deepEqual(guide.act, { guide: {} });
  // With no CYFR yet no window has a menu: the page says who is signed in, and signs them out. The host shows it again once the guide is open, and takes the next press.
  const again = shows({ t: "page", page: none.page }, null);
  wait(GUARD_MS);
  button("Sign out").click();
  await settle();
  const out = none.taken.find(({ submit }: Json) => "sign_out" in submit.act).submit;
  assert.deepEqual(answered.at(-1), { t: "submit", submit: out, token: again });
});

test("the first list of an account that is new to this app says whose it is at its foot, as every page of the app's own does, and of no CYFR how it stands: none is gone to before its person opens one", () => {
  const { shows, form, answered } = surfaced();
  const { page } = vectors.pages.find(({ page }: Json) => page.page === "homes") as { page: Extract<HostPage, { page: "homes" }> };
  const unopened = { ...page, homes: page.homes.map(({ state: _, ...row }) => ({ ...row, shown: false, waiting: 0 })) };
  const token = shows({ t: "page", page: unopened }, null);
  // The account stands at the foot, and the way out stays last.
  assert.equal(form().textContent, "Your CYFRsAAlicealice.exampleOpenRenameRemoveBBobbob.exampleOpenRenameRemoveAddSigned in as @aliceSign out");
  // Its person opens one, by its row.
  (form().querySelectorAll("button").find((made) => made.getAttribute("class") === "opens") as FakeElement).click();
  assert.deepEqual(answered.at(-1), { t: "submit", submit: { page: "homes", act: { show: { home: "https://alice.example" } } }, token });
});

test("while what is done with one CYFR stands open the list is not drawn anew under it, and is the host's newest once that is put away", async () => {
  const { shows, says, form, answered, wait } = surfaced();
  const { page } = vectors.pages.find(({ page }: Json) => page.page === "homes") as { page: Extract<HostPage, { page: "homes" }> };
  const first = shows({ t: "page", page }, null);
  const menus = () => form().all.filter((made) => made.tagName === "details" && made.getAttribute("class") === "manage");
  const rows = () => form().querySelectorAll("button").filter((made) => made.getAttribute("class") === "opens");
  const [menu] = menus() as [FakeElement];
  menu.setAttribute("open", "");
  menu.dispatch("toggle");
  // Another CYFR comes to stand otherwise, and the host tells the list anew.
  says({ t: "close", token: first, why: "replaced" });
  const lost = { ...page, homes: page.homes.map((row, at) => (at === 1 ? { ...row, state: "lost" } : row)) };
  const second = shows({ t: "page", page: lost }, null);
  // The menu stands where it stood, over the rows that were under it: a press meant for it falls on nothing else.
  assert.equal(menus()[0], menu);
  assert.notEqual(menu.getAttribute("open"), null);
  assert.match(form().textContent, /Signed out/);
  assert.doesNotMatch(form().textContent, /Out of reach/);
  // What it is pressed for goes by the page the host has now.
  wait(GUARD_MS);
  (menu.querySelectorAll("button").find((made) => made.textContent === "Remove") as FakeElement).click();
  await settle();
  wait(GUARD_MS);
  (form().querySelectorAll("button").find((made) => made.textContent === "Remove") as FakeElement).click();
  await settle();
  assert.deepEqual(answered.at(-1), { t: "submit", submit: { page: "homes", act: { remove: { home: "https://alice.example" } } }, token: second });

  // Put away, the list is drawn as it was told last, and nothing more is told for it.
  const again = shows({ t: "page", page }, null);
  const [open] = menus() as [FakeElement];
  open.setAttribute("open", "");
  open.dispatch("toggle");
  says({ t: "close", token: again, why: "replaced" });
  const third = shows({ t: "page", page: lost }, null);
  assert.doesNotMatch(form().textContent, /Out of reach/);
  const before = answered.length;
  open.removeAttribute("open");
  open.dispatch("toggle");
  assert.match(form().textContent, /BBobbob\.exampleOpenOut of reach/);
  assert.equal(answered.length, before);
  wait(GUARD_MS);
  (rows()[1] as FakeElement).click();
  assert.deepEqual(answered.at(-1), { t: "submit", submit: { page: "homes", act: { show: { home: "https://bob.example" } } }, token: third });
});

test("Escape puts a menu away with the keyboard on its three dots, and a press beside it has what is pressed next wait anew", () => {
  const { shows, says, form, answered, wait, document, guard } = surfaced();
  const { page } = vectors.pages.find(({ page }: Json) => page.page === "homes") as { page: Extract<HostPage, { page: "homes" }> };
  const first = shows({ t: "page", page }, null);
  const menus = () => form().all.filter((made) => made.tagName === "details" && made.getAttribute("class") === "manage") as [FakeElement, FakeElement];
  const rows = () => form().querySelectorAll("button").filter((made) => made.getAttribute("class") === "opens") as [FakeElement, FakeElement];
  const dots = (menu: FakeElement) => menu.querySelector("summary");
  /** What hears of a key or a press before anything in the page does. */
  const within = () => form().querySelector("form") as FakeElement;
  const opens = (menu: FakeElement) => {
    menu.setAttribute("open", "");
    menu.dispatch("toggle");
  };
  const escape = () => within().dispatch("keydown", { key: "Escape", stopPropagation() {} });
  const [, bobs] = menus();
  opens(bobs);
  assert.deepEqual([escape().defaultPrevented, bobs.getAttribute("open"), document.activeElement], [true, null, dots(bobs)]);
  bobs.dispatch("toggle");
  assert.equal(document.activeElement, dots(bobs));
  // With no menu open the key is the page's own.
  assert.equal(escape().defaultPrevented, false);
  // The list that the host tells later is nobody's menu: its dialog has the keyboard, as of any list.
  const lost = { ...page, homes: page.homes.map((row, at) => (at === 1 ? { ...row, state: "lost" } : row)) };
  says({ t: "close", token: first, why: "replaced" });
  const later = shows({ t: "page", page: lost }, null);
  assert.equal(document.activeElement, form());

  // The list was told anew under the menu, and is drawn as the menu goes: the three dots of the same CYFR have the keyboard there.
  const [, open] = menus();
  opens(open);
  says({ t: "close", token: later, why: "replaced" });
  const second = shows({ t: "page", page }, null);
  escape();
  open.dispatch("toggle");
  const [alices, drawn] = menus();
  assert.notEqual(drawn, open);
  assert.deepEqual([document.activeElement, dots(drawn)?.getAttribute("aria-label")], [dots(drawn), "More for Bob"]);
  // They have it that once: the list that is told next is nobody's menu.
  says({ t: "close", token: second, why: "replaced" });
  const third = shows({ t: "page", page: lost }, null);
  assert.equal(document.activeElement, form());

  // A press beside an open menu puts it away and presses nothing, and neither does one that follows it at once: the menu went from under it.
  wait(GUARD_MS);
  opens(menus()[0]);
  assert.notEqual(alices, menus()[0]);
  assert.equal(guard.holds, false);
  const pressed = within().dispatch("click", { target: rows()[1], stopPropagation() {} });
  assert.deepEqual([pressed.defaultPrevented, menus()[0].getAttribute("open"), guard.holds], [true, null, true]);
  menus()[0].dispatch("toggle");
  const before = answered.length;
  rows()[1].click();
  assert.equal(answered.length, before, "the second press of two opens nothing");
  wait(GUARD_MS);
  rows()[1].click();
  assert.deepEqual(answered.at(-1), { t: "submit", submit: { page: "homes", act: { show: { home: "https://bob.example" } } }, token: third });
});

test("a name that is being typed stays while any CYFR comes to stand otherwise, and is sent by the page the host has then", async () => {
  const { page } = vectors.pages.find(({ page }: Json) => page.page === "homes") as { page: Extract<HostPage, { page: "homes" }> };
  const lost = { ...page, homes: page.homes.map((row, at) => (at === 1 ? { ...row, state: "lost" } : row)) };
  const typing = async () => {
    const all = surfaced();
    const first = all.shows({ t: "page", page }, null);
    all.button("Rename").click();
    await settle();
    const [called] = all.form().querySelectorAll("input") as [FakeElement];
    called.value = "Work";
    all.says({ t: "close", token: first, why: "replaced" });
    const token = all.shows({ t: "page", page: lost }, null);
    assert.match(all.form().textContent, /^Rename “Alice”/);
    assert.equal(all.form().querySelectorAll("input")[0], called);
    assert.equal(called.value, "Work");
    return { ...all, token };
  };
  const { button, answered, token } = await typing();
  button("Save").click();
  await settle();
  assert.deepEqual(answered, [{ t: "submit", submit: { page: "homes", act: { rename: { home: "https://alice.example", name: "Work" } } }, token }]);

  // Whoever goes back has the list as the host told it last, and what is pressed there goes by that page.
  const back = await typing();
  back.button("Cancel").click();
  await settle();
  assert.match(back.form().textContent, /^Your CYFRs.*BBobbob\.exampleOpenOut of reach/);
  assert.deepEqual(back.answered, []);
  back.wait(GUARD_MS);
  back.button("Remove").click();
  await settle();
  back.wait(GUARD_MS);
  (back.form().querySelectorAll("button").find((made) => made.textContent === "Remove") as FakeElement).click();
  await settle();
  assert.deepEqual(back.answered, [{ t: "submit", submit: { page: "homes", act: { remove: { home: "https://alice.example" } } }, token: back.token }]);

  // It is that page which stands there then: the one from before it, told again, is another and is drawn.
  const told = await typing();
  told.button("Cancel").click();
  await settle();
  told.says({ t: "close", token: told.token, why: "replaced" });
  told.shows({ t: "page", page }, null);
  assert.doesNotMatch(told.form().textContent, /Out of reach/);

  // What was sent is answered by the list that the host tells then, which takes the place of what was asked.
  const sent = await typing();
  sent.button("Save").click();
  await settle();
  sent.says({ t: "close", token: sent.token, why: "replaced" });
  sent.shows({ t: "page", page }, null);
  assert.match(sent.form().textContent, /^Your CYFRs/);
});

test("a list that says of nobody that they are signed in has no key that signs out", () => {
  const { shows, form, labels } = surfaced();
  shows({ t: "page", page: { page: "homes", homes: [] } }, null);
  assert.doesNotMatch(form().textContent, /Signed in as/);
  assert.ok(!labels().includes("Sign out"), String(labels()));
});

test("a list with a CYFR in it says none of that, and has no such key", () => {
  const { shows, form, labels } = surfaced();
  const { page } = vectors.pages.find(({ page }: Json) => page.page === "homes") as { page: HostPage };
  shows({ t: "page", page }, null);
  assert.doesNotMatch(form().textContent, /Don’t have one|were given/);
  assert.ok(!labels().includes("Set up your own"), String(labels()));
});

test("the list of homes marks one that has something new, beside what waits there", () => {
  const { shows, form } = surfaced();
  const { page } = vectors.pages.find(({ page }: Json) => page.homes?.some((home: Json) => home.new)) as { page: HostPage };
  shows({ t: "page", page }, null);
  const rows = form().querySelectorAll("button").filter((made) => made.getAttribute("class") === "opens");
  assert.deepEqual(rows.map((made) => made.textContent), ["AAlicealice.exampleBackConnected", "BBobbob.exampleOpenConnected1 card waitingNew"]);
});

test("the list of homes opens one, adds one, and says what became of it without losing what was typed", async () => {
  const { shows, says, button, form, answered, wait, document } = surfaced();
  const { page } = vectors.pages.find(({ page }: Json) => page.page === "homes") as { page: HostPage };
  const taken = takes((page) => page.page === "homes");
  shows({ t: "page", page }, null);
  // Each CYFR stands by its letters, its name and where it is, with how it stands under them. The one that is open has no key that opens it.
  assert.match(form().textContent, /^Your CYFRsAAlicealice\.exampleBackConnected2 cards waitingRenameRemoveBBobbob\.exampleSigned out\.Trying again…RenameRemoveAddSigned in as @aliceSign out$/);
  assert.equal(form().getAttribute("data-face"), "list");
  // Whoever opens the list to go to another CYFR types nothing: the dialog has the focus, and no field.
  assert.equal(document.activeElement, form());
  // What is done with a CYFR beside opening it stands behind its three dots, which say whose they are.
  assert.deepEqual(form().all.filter((made) => made.tagName === "summary" && made.getAttribute("aria-label")).map((made) => made.getAttribute("aria-label")), ["More for Alice", "More for Bob"]);
  assert.deepEqual(form().querySelectorAll("input").map((made) => [made.getAttribute("aria-label"), made.getAttribute("placeholder")]), [["Add a CYFR", "Paste a link to add a CYFR"]]);
  // The whole row is the key that opens its CYFR.
  const rows = () => form().querySelectorAll("button").filter((made) => made.getAttribute("class") === "opens");
  // One that is signed out has none: nothing of it is there to be opened.
  assert.deepEqual(rows().map((made) => made.textContent), ["AAlicealice.exampleBackConnected2 cards waiting"]);
  const first = shows({ t: "page", page: { ...page, homes: (page as Json).homes.map((home: Json) => ({ ...home, state: "live" })) } }, null);
  assert.deepEqual(rows().map((made) => made.textContent), ["AAlicealice.exampleBackConnected2 cards waiting", "BBobbob.exampleOpenConnected"]);
  (rows()[1] as FakeElement).click();
  assert.deepEqual(answered.at(-1), { t: "submit", submit: taken.get("show"), token: first });
  // One is opened at a time.
  (rows()[1] as FakeElement).click();
  assert.equal(answered.length, 1);

  const token = shows({ t: "page", page: { page: "homes", homes: [] } }, null);
  const address = form().querySelectorAll("input")[0] as FakeElement;
  address.value = " https://carol.example ";
  button("Add").click();
  await settle();
  assert.deepEqual(answered.at(-1), { t: "submit", submit: { page: "homes", act: { add: { address: "https://carol.example" } } }, token });
  // The host says why not on the same page, told anew.
  says({ t: "close", token, why: "replaced" });
  says({ t: "page", showing: { token: "again", seq: 9, home: null }, page: { page: "homes", homes: [] } });
  says({ t: "say", token: "again", refusal });
  await settle();
  assert.deepEqual([form().querySelectorAll("input")[0], address.value, address.disabled], [address, " https://carol.example ", false]);
  assert.match(form().textContent, /This CYFR is busy\./);
  button("Add").click();
  assert.equal(answered.at(-1)?.token, token, "all waits anew");
  wait(GUARD_MS);
  says({ t: "arm", token: "again" });
  button("Add").click();
  assert.equal(answered.at(-1)?.token, "again");
  says({ t: "close", token: "again", why: "answered" });
  await settle();
  assert.deepEqual([form().open, answered.filter(({ t }) => t === "closed")], [false, []]);
});

test("what the page sent and the host held back is said to be pressed again", async () => {
  const { shows, says, button, form, answered } = surfaced();
  const token = shows({ t: "page", page: { page: "sign_in", step: "start", accounts: "cyfr.run" } }, null);
  button("Sign in").click();
  says({ t: "arm", token });
  await settle();
  assert.match(form().textContent, /That press didn’t count\. Press again\./);
  button("Sign in").click();
  assert.equal(answered.length, 2);
});

test("what the host says is over is only read, and its one key waits for the guard as a no does", async () => {
  const { shows, says, wait, form, button, answered, labels } = surfaced();
  says({ t: "page", showing: { token: "t", seq: 1, home: alice }, page: { page: "notice", notice: "card", title: "Send a request (1)", why: "settled_elsewhere" } });
  assert.match(form().textContent, /Answered somewhere else.*Nothing more to do here\..*Card.*Send a request \(1\)/);
  assert.equal((form().elements[0] as FakeElement).textContent, `Alice https://alice.example ${ALICE}`);
  assert.deepEqual(labels(), ["Close"]);
  wait(10 * GUARD_MS);
  button("Close").click();
  await settle();
  assert.deepEqual(answered, []);
  says({ t: "arm", token: "t" });
  button("Close").click();
  await settle();
  assert.deepEqual(answered, [{ t: "closed", token: "t" }]);
  // Where it was called off, and what is so still.
  const undone = "“tomas-pc” is still not let in here.";
  shows({ t: "page", page: { page: "notice", notice: "card", title: "Let this device back in", why: "settled_elsewhere", verdict: "cancel", answered_on: { kind: "device", name: "home-pc" }, undone } });
  assert.match(form().textContent, /Cancelled on “home-pc”.*“tomas-pc” is still not let in here\..*Card.*Let this device back in/);
  assert.doesNotMatch(form().textContent, /Nothing more to do/);
  shows({ t: "page", page: { page: "notice", notice: "card", title: "Send", why: "expired" } });
  assert.match(form().textContent, /Too late to answer.*Nothing was allowed\./);
  // A card its home took back may have been allowed for good on another: nothing is said of that.
  shows({ t: "page", page: { page: "notice", notice: "card", title: "Send", why: "withdrawn" } });
  assert.match(form().textContent, /^Alice.*No longer askedCardSend/);
  assert.doesNotMatch(form().textContent, /allowed/);
  // An answer that came to a card that was over: what its home said became of it, in its words.
  shows({ t: "page", page: { page: "notice", notice: "late", title: "Send", says: "This card has expired." } });
  assert.match(form().textContent, /Your answer came too lateIt says: “This card has expired\.”CardSend/);
  assert.doesNotMatch(form().textContent, /somewhere else/);
  // What was signed for and refused, and one whose answer was lost, which may be done.
  const refusal = { class: "conflict", reason: "entry_taken", message: "There is one of that name.", stage: "handler" };
  shows({ t: "page", page: { page: "notice", notice: "undone", title: "Store this credential", refusal } });
  assert.match(form().textContent, /That wasn’t done.*There is one of that name\..*Card.*Store this credential/);
  shows({ t: "page", page: { page: "notice", notice: "undone", title: "Store this credential", refusal: { ...refusal, class: "uncertain", message: "The answer was lost." } } });
  assert.match(form().textContent, /That may have been done.*The answer was lost\./);
  // What is no yes and no no is said as it is, by one table with the forms: the version is public in the first two.
  for (const [reason, said] of [["signature_not_published", /Published, without its signature.*It is public\./], ["signatures_full", /Published, without this signature.*It is public\./], ["call_in_progress", /This CYFR is still doing this/], ["already_answered", /That was done/]] as const) {
    shows({ t: "page", page: { page: "notice", notice: "undone", title: "Publish this", refusal: { class: "unavailable", reason, message: "It is public.", stage: "handler" } } });
    assert.match(form().textContent, said);
    assert.doesNotMatch(form().textContent, /That wasn’t done/, reason);
  }
  // One of no home stands under no line.
  shows({ t: "page", page: { page: "notice", notice: "not_kept" } }, null);
  assert.match(form().textContent, /^Couldn’t save your last changeThis computer’s disk may be full\.Trying again…DetailsIf it isn’t saved before you close CYFR, that change will be gone next time\.Close$/);
  shows({ t: "page", page: { page: "notice", notice: "not_finished" } }, null);
  assert.match(form().textContent, /^Account not connectedConnect it again under Settings → Credentials\./);
  shows({ t: "page", page: { page: "notice", notice: "not_confirmed" } }, null);
  assert.match(form().textContent, /^That account wasn’t confirmedLook under Settings → Credentials before you try again\./);
  // That the app is a newer one stays until it is read too: a page of the app's own, with one key that says so.
  shows({ t: "page", page: { page: "notice", notice: "updated", version: "2.2.0" } }, null);
  assert.deepEqual([form().textContent, form().getAttribute("data-face"), form().querySelectorAll("button").map((made) => made.textContent)], ["CYFR is now 2.2.0The update is done.OK", "notice", ["OK"]]);
  assert.equal((form().elements[0] as FakeElement).hidden, true);
});

test("what cannot be done just now is said on one line, which its person closes, or lets go of what it is of", async () => {
  const { shows, says, form, button, answered, labels } = surfaced();
  const token = shows({ t: "page", page: { page: "works", later: true } });
  assert.match(form().textContent, /This CYFR can’t do this right nowTrying again…Stop askingClose$/);
  assert.doesNotMatch(form().textContent, /not done/);
  assert.deepEqual(labels(), ["Stop asking", "Close"]);
  says({ t: "arm", token });
  button("Stop asking").click();
  await settle();
  assert.deepEqual(answered, [{ t: "submit", token, submit: { page: "works", act: { let_go: {} } } }]);
  // At work it is not to be stopped, and only read.
  const next = shows({ t: "page", page: { page: "works" } });
  assert.match(form().textContent, /This CYFR is working on it…You can close this\. You’ll see how it ended\.Close$/);
  assert.deepEqual(labels(), ["Close"]);
  says({ t: "arm", token: next });
  button("Close").click();
  await settle();
  assert.deepEqual(answered.at(-1), { t: "closed", token: next });
});

test("a card that stands for one its person signed says that nothing was done", () => {
  const { shows, card, labels } = surfaced();
  shows({ t: "card", card: fresh, own: true, again: true });
  assert.match(card.textContent, /Nothing was done: this request changed after you signed, or timed out\. This is how it stands now\./);
  assert.deepEqual(labels(), ["Cancel", "Sign"]);
});

test("an app that goes on without its window says so once, where it is seen and how it is ended, and its person may quit there", async () => {
  const { shows, form, button, answered, labels, document } = surfaced();
  const says = {
    dock: "Closing the window keeps CYFR in the Dock, so notifications still reach you. Choose Quit in the Dock, or Quit CYFR in the menu bar, to stop it.",
    clock: "Closing the window keeps CYFR beside the clock (look under the ^ arrow if hidden), so notifications still reach you. Right-click its icon and choose Quit CYFR to stop it.",
    panel: "Closing the window keeps CYFR’s icon in the panel, so notifications still reach you. Open its menu and choose Quit CYFR to stop it.",
    nowhere: "Closing the window keeps CYFR running in the background, so notifications still reach you. Nothing on this desktop shows that it’s running. To stop it, open CYFR from your apps and choose Quit CYFR in the CYFR menu.",
  };
  for (const [seen, sentence] of Object.entries(says)) {
    const token = shows({ t: "page", page: { page: "stays", seen } }, null);
    // It is a page of the app's own, in their frame: the key that says it was read across the column, the one that quits under it, and how the window's close comes to quit as a quiet line.
    assert.equal(form().textContent, `CYFR keeps running${sentence}OKQuit CYFRTo quit CYFR when you close the window, turn off “Keep running when the window is closed” in the CYFR menu.`);
    assert.deepEqual([form().getAttribute("data-face"), form().querySelectorAll("div").filter((made) => made.getAttribute("class") === "bust").length], ["stays", 1]);
    // It is only read, and its key that says so has the focus.
    assert.deepEqual([labels(), document.activeElement?.textContent], [["OK", "Quit CYFR"], "OK"]);
    button("OK").click();
    await settle();
    assert.deepEqual(answered.at(-1), { t: "closed", token });
  }
  const token = shows({ t: "page", page: { page: "stays", seen: "dock" } }, null);
  button("Quit CYFR").click();
  await settle();
  assert.deepEqual(answered.at(-1), { t: "submit", submit: { page: "stays" }, token });
});

test("an update is asked with the CYFRs it would not open, and shown while it is fetched and put in place", async () => {
  const { shows, form, button, answered, labels, document } = surfaced();
  const update = { t: "submit", submit: { page: "update" } };
  const step = async (page: Json, label: string) => {
    const token = shows({ t: "page", page: { page: "update", ...page } }, null);
    const [said, keys] = [form().textContent, labels()];
    button(label).click();
    await settle();
    const { token: _, ...last } = answered.findLast((answer) => answer.token === token) ?? {};
    return [said, keys, last] as [string, string[], Json];
  };
  const notes = "github.com/cyfrworks/cyfr/releases";
  const asks = { step: "asks", this: "2.1.0", newer: "2.2.0", older: ["Alice", "Carol"], unknown: ["Bob"], unsent: [], why: null, notes };
  const [said, keys, begun] = await step(asks, "Update");
  // Which CYFRs would not open in it is said before they agree, with whose they are. The rest waits under Details, and says where it stands what is new.
  assert.equal(said, `CYFR 2.2.0 is readyAlice and Carol won’t open in it until they are updated too.DetailsYou have 2.1.0. Bob hasn’t said its version yet. See what’s new at ${notes}.Not nowUpdate`);
  // Its title says how things stand, and the key what to do: for whoever hears it the window is called by what it asks.
  assert.equal(form().getAttribute("aria-label"), "Update to CYFR 2.2.0?");
  assert.deepEqual([keys, begun], [["Not now", "Update"], update]);
  const [one] = await step({ ...asks, older: ["Alice"], unknown: ["Bob", "Carol"] }, "Not now");
  assert.match(one, / readyAlice won’t open in it until it is updated too\.DetailsYou have 2\.1\.0\. Bob and Carol haven’t said their version yet\./);
  // Where it came to nothing that is what the page is called, with why and what to do, in the shape of whatever went wrong. Where every CYFR is of it, none is named.
  const why = "Couldn’t download it. Check that this computer is online, then try again.";
  const [again, retries, later] = await step({ ...asks, older: [], unknown: [], why }, "Not now");
  assert.equal(again, `CYFR wasn’t updated${why}DetailsYou have 2.1.0, and 2.2.0 is ready. See what’s new at ${notes}.Not nowTry again`);
  assert.deepEqual([retries, later, form().getAttribute("aria-label")], [["Not now", "Try again"], { t: "closed" }, null]);
  assert.equal(form().all.find((made) => made.getAttribute("class") === "trouble")?.getAttribute("role"), "status");
  const [tries, , onceMore] = await step({ ...asks, why, unsent: ["Alice"] }, "Try again");
  assert.match(tries, /then try again\.Alice and Carol won’t open in it until they are updated too\.You wrote something in “Alice”/);
  assert.deepEqual(onceMore, update);
  // What is not sent and goes with the restart is said in sight, beside what would not open. Return goes on only where nothing goes.
  const [goes] = await step({ ...asks, unsent: ["Alice", "Bob"] }, "Not now");
  assert.match(goes, /updated too\.You wrote something in “Alice” and “Bob” that isn’t sent yet\. It’ll be lost when CYFR starts again\.DetailsYou have/);
  for (const [unsent, has] of [[[], "Update"], [["Alice"], "Not now"]] as const) {
    shows({ t: "page", page: { page: "update", ...asks, unsent } }, null);
    assert.equal(document.activeElement?.textContent, has);
  }
  // While it goes on there is nothing to send, and it is only closed.
  const [fetching, only, stopped] = await step({ step: "fetching", newer: "2.2.0" }, "Cancel");
  assert.equal(fetching, "Downloading CYFR 2.2.0…Cancel");
  assert.deepEqual([only, stopped], [["Cancel"], { t: "closed" }]);
  // As it is put in place nothing closes it: the app ends by itself, and the host would only show it again.
  shows({ t: "page", page: { page: "update", step: "installing", newer: "2.2.0" } }, null);
  assert.equal(form().textContent, "Installing CYFR 2.2.0…CYFR restarts automatically.");
  assert.deepEqual(labels(), []);
  // Where the system installs it, its command is shown whole, and copied by the host. That it was checked, and that the command asks for a password, is said to whoever asks.
  const fetches = { step: "fetched", newer: "2.2.0", command: "sudo apt install /home/alice/it.deb" };
  const [fetched, copies, copied] = await step(fetches, "Copy");
  assert.equal(fetched, "Install CYFR 2.2.0Run this in a terminal. Then quit CYFR and open it again.sudo apt install /home/alice/it.debDetailsThe download was checked: it is what CYFR signed. The command asks for your password, since it installs CYFR for this whole computer.Copy");
  assert.deepEqual([copies, copied], [["Copy"], update]);
  // Once it is on the clipboard the page stands, since it says what to do with it, and says so.
  const [stands] = await step({ ...fetches, copied: true }, "Copy");
  assert.match(stands, /Copied\.Copy$/);
});

test("an app that is locked because the keyring is says so, and has the keyring asked again at a press", async () => {
  const { shows, says, form, button, answered, labels } = surfaced();
  const row = { home: alice.origin, name: "Alice", origin: alice.origin, state: "locked", waiting: 0, shown: true };
  // Locked as the computer is, it names no keyring and offers nothing for it.
  shows({ t: "page", page: { page: "homes", homes: [row] } }, null);
  assert.match(form().textContent, /^Your CYFRsAAlicealice\.exampleBackLockedRenameRemove/);
  assert.deepEqual(labels(), ["AAlicealice.exampleBackLocked", "Rename", "Remove", "Add"]);
  // A keyring that is locked has a page of its own, with the one thing there is to do: nothing opens before it does.
  const token = shows({ t: "page", page: { page: "homes", homes: [{ ...row, state: "key_locked" }] } }, null);
  // The title says how it stands and the key what to do about it. For whoever hears it the window is called by what it is for.
  assert.equal(form().textContent, "Your keyring is lockedYour CYFRs open once it is unlocked.Unlock keyring");
  assert.deepEqual([form().getAttribute("aria-label"), form().getAttribute("aria-labelledby")], ["Unlock your keyring", null]);
  assert.deepEqual([labels(), form().getAttribute("data-face")], [["Unlock keyring"], "keyring"]);
  // The key has the keyboard: it gives nothing away, since the system asks for the keyring's password itself.
  assert.equal(document.activeElement?.textContent, "Unlock keyring");
  button("Unlock keyring").click();
  assert.deepEqual(answered.at(-1), { t: "submit", submit: { page: "homes", act: { unlock: {} } }, token });
  // One asking is on its way: no second is sent before the host has said what became of it.
  button("Unlock keyring").click();
  assert.equal(answered.filter((answer) => answer.token === token).length, 1);
  says({ t: "say", token, refusal: { ...refusal, message: "Your keyring didn’t open." } });
  await settle();
  assert.match(form().textContent, /Your keyring didn’t open\./);
});

test("whoever leaves with something not sent is told where it is and when it goes, and stays by the key that has the focus", async () => {
  const { shows, form, button, answered, labels, document } = surfaced();
  const quits = shows({ t: "page", page: { page: "unsent", leaving: "quit", homes: ["Alice"] } }, null);
  // The title says how things stand, and the key what they are about to do: for whoever hears it the window is called by what is asked.
  assert.equal(form().textContent, "Something you wrote isn’t sentIt’s in “Alice”. It’ll be lost when CYFR quits.CancelQuit");
  assert.deepEqual([form().getAttribute("data-face"), form().getAttribute("aria-label")], ["leaves", "Quit CYFR?"]);
  assert.doesNotMatch(form().textContent, /signed out/);
  assert.deepEqual([labels(), document.activeElement], [["Cancel", "Quit"], button("Cancel")]);
  button("Quit").click();
  assert.deepEqual(answered, [{ t: "submit", submit: { page: "unsent" }, token: quits }]);
  shows({ t: "page", page: { page: "unsent", leaving: "newer", homes: ["Alice"] } }, null);
  assert.equal(form().textContent, "Something you wrote isn’t sentIt’s in “Alice”. It’ll be lost when the new version starts.CancelStart");
  assert.deepEqual([form().getAttribute("data-face"), form().getAttribute("aria-label")], ["leaves", "Start the new version of CYFR?"]);
  assert.deepEqual([labels(), document.activeElement], [["Cancel", "Start"], button("Cancel")]);
});

test("whoever signs out says whether everything of theirs goes from this computer too, and is told what is not sent", async () => {
  const all = "Sign out and remove everything from this computer";
  const pages = vectors.pages.filter(({ page }: Json) => page.page === "sign_out");
  for (const [page, reads] of [
    // The title takes leave, the line says how things stand if they only sign out, and the keys what is done. What removes everything stands under them, after what it means.
    [{ unsent: [] }, /^See you soonYour CYFRs stay in this app until you sign in again\.CancelSign outGiving this computer away\? Remove everything: this app’s key and its CYFRs\. Nothing in the CYFRs changes\.Sign out and remove everything from this computer$/],
    [{ unsent: [], others: true }, /this app’s key and its CYFRs, those of other accounts too\. Nothing/],
    // Where something isn't sent the title says that, as on the page of whoever quits, and the line where it is and when it goes.
    [{ unsent: ["Alice", "Bob", "Carol"] }, /^Something you wrote isn’t sentIt’s in “Alice”, “Bob” and “Carol”\. It’ll be lost when you sign out\.CancelSign outGiving/],
  ] as [Json, RegExp][]) {
    for (const [label, act] of [["Sign out", "sign_out"], [all, "remove"]] as const) {
      const { shows, form, button, answered, labels, document, says } = surfaced();
      const token = shows({ t: "page", page: { page: "sign_out", ...page } }, null);
      assert.match(form().textContent, reads);
      assert.doesNotMatch(form().textContent, /signed out/);
      assert.deepEqual([labels(), document.activeElement], [["Cancel", "Sign out", all], button("Cancel")]);
      // It is a page of the app's own, and for whoever hears it the window is called by what is asked.
      assert.deepEqual([form().getAttribute("data-face"), form().getAttribute("aria-label")], ["leaves", "Sign out?"]);
      button(label).click();
      // One is sent at a time.
      button(all).click();
      await settle();
      const { submit } = pages[0].taken.find(({ submit }: Json) => act in submit.act);
      assert.deepEqual(answered.splice(0), [{ t: "submit", submit, token }]);
      says({ t: "say", token, refusal: { ...refusal, message: "Nothing was removed." } });
      await settle();
      assert.match(form().textContent, /Nothing was removed\./);
    }
  }
  const { shows, button, answered } = surfaced();
  const token = shows({ t: "page", page: { page: "sign_out", unsent: [] } }, null);
  button("Cancel").click();
  await settle();
  assert.deepEqual(answered, [{ t: "closed", token }]);
});

test("a sign-out that goes by itself counts the time there is to stay", (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: 1_790_000_000_000 });
  const { shows, form, looks } = surfaced();
  shows({ t: "page", page: { page: "sign_out", unsent: ["Alice"], deadline: Date.now() + 60_000 } }, null);
  // It says what is about to happen, and not what is done: nothing is signed out before that.
  const left = () => (looks(), form().textContent.match(/Signing out.*?[.…]/)?.[0]);
  const said = [left()];
  for (const ms of [500, 58_500, 999, 1, 5_000]) {
    t.mock.timers.setTime(Date.now() + ms);
    said.push(left());
  }
  const counts = ["60 seconds", "60 seconds", "1 second", "1 second"].map((left) => `Signing out in ${left}.`);
  assert.deepEqual(said, [...counts, "Signing out…", "Signing out…"]);
  // It stands in the middle, as the line over it.
  assert.deepEqual(form().querySelectorAll("p").filter((made) => made.textContent.startsWith("Signing out")).map((made) => made.getAttribute("class")), ["lead"]);
});

test("an account that holds no name is said by the end of its id alone, on the line and on the list", () => {
  const { shows, card, form } = surfaced();
  const nameless = { id: alice.account.id };
  shows({ t: "card", card: line }, { ...alice, account: nameless });
  assert.equal((card.elements[0] as FakeElement).textContent, "Alice https://alice.example (…593fabb5)");
  shows({ t: "page", page: { page: "homes", homes: [], account: nameless } }, null);
  assert.ok(form().textContent.includes("(…593fabb5)") && !form().textContent.includes("@"), form().textContent);
});

test("a sign-in that came back and that nobody here began is said, with where its person sees their devices", () => {
  const { shows, form, labels } = surfaced();
  shows({ t: "page", page: vectors.pages.find(({ page }: Json) => page.notice === "unasked").page }, null);
  assert.match(form().textContent, /^This app didn’t ask for that sign-inNothing was changed here\. If someone sent you to that page, look through your passkeys at cyfr\.run\/account\/passkeys\.DetailsThey may have wanted to get into your account\. Remove any passkey there that isn’t yours, and under Security in each of your CYFRs any computer that isn’t yours\.Close$/);
  assert.deepEqual(labels(), ["Close"]);
});

test("a page there is nothing to show of is closed as it comes", () => {
  const { says, answered, form, card } = surfaced();
  says({ t: "page", showing: { token: "t", seq: 1, home: alice }, page: { page: "none" } });
  assert.deepEqual([answered, form().open, card.open], [[{ t: "closed", token: "t" }], false, false]);
});

test("whatever a host says in any exchange of the vectors is shown, and nothing stands once the last of it closed", async () => {
  for (const { why, steps } of vectors.exchanges) {
    const { says, form, card, answered } = surfaced();
    let stands = false;
    for (const { gives } of steps) {
      for (const { tell } of gives) {
        if (!tell) continue;
        says(tell.showing ? { ...tell, showing: { seq: 1, ...tell.showing } } : tell);
        await settle();
        if (tell.showing) stands = !answered.some(({ t, token }) => t === "closed" && token === tell.showing.token);
        else if (tell.t === "close" && tell.why !== "replaced") stands = false;
        assert.equal(form().open || card.open, stands, `${why}: ${JSON.stringify(tell).slice(0, 80)}`);
      }
    }
  }
});

/** The list of a person's CYFRs, which the host tells anew (`refreshes`) as the cards that wait at the first are more. */
function listing() {
  const made = surfaced();
  const { page } = vectors.pages.find(({ page }: Json) => page.page === "homes") as { page: Extract<HostPage, { page: "homes" }> };
  let token = made.shows({ t: "page", page }, null);
  let waiting = 2;
  const refreshes = () => {
    made.says({ t: "close", token, why: "replaced" });
    waiting++;
    token = made.shows({ t: "page", page: { ...page, homes: page.homes.map((row, nth) => (nth === 0 ? { ...row, waiting } : row)) } }, null);
  };
  const link = () => made.form().querySelectorAll("input")[0] as FakeElement;
  const types = (words: string) => {
    link().focus();
    link().value = words;
    link().dispatch("input");
    made.looks();
  };
  const presses = async (label: string) => {
    made.button(label).click();
    await settle();
  };
  return { ...made, link, types, refreshes, presses, now: () => token };
}

test("the list that is told anew goes on with the link its person is at: what stands in the field, the keyboard, and that it goes unsaid", () => {
  const { document, link, types, refreshes, looks, says, form, answered, now } = listing();
  types("https://mine.example");
  link().setSelectionRange(8, 12);
  const before = link();
  refreshes();
  assert.ok(link() !== before);
  assert.deepEqual([link().value, document.activeElement === link(), link().selectionStart, link().selectionEnd], ["https://mine.example", true, 8, 12]);
  // The host is told for this page too that something is typed in it, and whoever closes the window is asked once more.
  looks();
  assert.deepEqual(answered.at(-1), { t: "typed", token: now(), is: true });
  says({ t: "leaves", token: now() });
  assert.match(form().textContent, /Close this window again to discard what you typed\./);
  // What they took out of it stays out, however often it is told.
  types("");
  refreshes();
  refreshes();
  assert.equal(link().value, "");
  // Who is not at the field is not put there.
  link().blur();
  refreshes();
  assert.ok(document.activeElement !== link());
  // Nor is whoever comes from a page whose field has the keyboard by itself.
  const other = surfaced();
  const { page } = vectors.pages.find(({ page }: Json) => page.page === "homes") as { page: Extract<HostPage, { page: "homes" }> };
  const token = other.shows({ t: "page", page: { ...page, adds: true } }, null);
  assert.equal(other.document.activeElement?.tagName, "input");
  other.says({ t: "close", token, why: "replaced" });
  other.shows({ t: "page", page }, null);
  assert.equal(other.document.activeElement?.tagName, "dialog");
});

test("the page that adds a CYFR goes on with its link as the list does, whoever put it there, and who leaves it takes their own along", async () => {
  const made = surfaced();
  const { page } = vectors.pages.find(({ page }: Json) => page.page === "homes") as { page: Extract<HostPage, { page: "homes" }> };
  let [token, waiting] = ["", 2];
  /** The host tells the page anew, as the cards that wait at the first CYFR are more. */
  const tells = (more: Json) => {
    if (token) made.says({ t: "close", token, why: "replaced" });
    waiting++;
    token = made.shows({ t: "page", page: { ...page, ...more, homes: page.homes.map((row, nth) => (nth === 0 ? { ...row, waiting } : row)) } }, null);
    made.looks();
  };
  const link = () => made.form().querySelectorAll("input")[0] as FakeElement;
  const types = (words: string) => {
    link().value = words;
    link().dispatch("input");
    link().setSelectionRange(1, 3);
    made.looks();
  };
  const stands = () => [link().value, made.document.activeElement === link(), link().selectionStart, link().selectionEnd, made.answered.at(-1)];
  const typed = () => ({ t: "typed", token, is: true });
  tells({ adds: true });
  types("https://mine.example");
  tells({ adds: true });
  assert.deepEqual(stands(), ["https://mine.example", true, 1, 3, typed()]);
  // It came to nothing, and is there to be mended, which goes unsaid with the page as before.
  const failed = { adding: { home: "https://mine.example", name: "mine.example", note: { unreached: {} } } };
  tells(failed);
  types("https://mind.example");
  tells(failed);
  assert.deepEqual(stands(), ["https://mind.example", true, 1, 3, typed()]);
  // Another puts a link there: it is that one, until its person takes it out.
  const offered = "https://given.example/invite#K7";
  tells({ offered });
  assert.deepEqual([link().value, made.answered.some((it) => it.token === token)], [offered, false]);
  tells({ offered });
  assert.equal(link().value, offered);
  types("");
  tells({ offered });
  assert.equal(link().value, "");
  // Who goes back to their CYFRs takes along what they typed, and not what somebody else put there.
  for (const [words, stays] of [[undefined, ""], ["https://mine.example", "https://mine.example"]] as const) {
    made.says({ t: "close", token, why: "answered" });
    token = "";
    tells({ offered });
    if (words) types(words);
    made.button("Your CYFRs").click();
    await settle();
    tells({});
    assert.equal(link().getAttribute("aria-label"), "Add a CYFR");
    assert.equal(link().value, stays);
  }
});

test("whoever calls off a new name for a CYFR, or keeps it, has the link they were at, and what they type from then on stays too", async () => {
  for (const [asks, keeps] of [["Rename", "Cancel"], ["Remove", "Keep"]] as const) {
    const { link, types, refreshes, presses, looks, answered } = listing();
    types("https://mine.example");
    await presses(asks);
    await presses(keeps);
    assert.deepEqual([link().getAttribute("aria-label"), link().value], ["Add a CYFR", "https://mine.example"]);
    looks();
    assert.equal(answered.at(-1)?.is, true);
    types("https://new.example");
    refreshes();
    assert.equal(link().value, "https://new.example");
    // The list came anew while they were asked.
    await presses(asks);
    refreshes();
    await presses(keeps);
    assert.equal(link().value, "https://new.example");
  }
});

test("from a page that is looked at first, Tab goes to the first of what can be pressed, and backwards to the last", () => {
  for (const [pressed, at] of [[{ key: "Tab" }, 0], [{ key: "Tab", shiftKey: true }, -1], [BACK_ON_LINUX, -1]] as const) {
    const { form, document, wait } = listing();
    wait(GUARD_MS);
    assert.ok(document.activeElement === form());
    const keys = form().all.filter((made) => ["input", "button", "summary"].includes(made.tagName) && !made.disabled);
    const inSight = keys.filter((made) => made.tagName === "summary" || !made.parent?.parent || made.parent.parent.tagName !== "details");
    form().dispatch("keydown", pressed);
    assert.ok(document.activeElement === inSight.at(at));
  }
});

test("of a link that no CYFR here is known by it is said to look at it again before what else it can be, and something else is said to answer only for one that is here", () => {
  const { shows, form } = surfaced();
  const { page } = vectors.pages.find(({ why }: Json) => why === "one of a home that is reached by a private link, which has the device wait for its person") as { page: Extract<HostPage, { page: "homes" }> };
  const [row] = page.homes as [Extract<HostPage, { page: "homes" }>["homes"][number]];
  const LOOK_AGAIN = "Check the link, or copy it again.";
  const ASKS = "On a computer that already opens that CYFR, open Security and press “Add another computer”. Or ask an administrator there for a link.";
  const KEY = "It didn’t show this CYFR’s key. If this computer’s date is wrong, fix that. If the CYFR was set up again, remove it here and add it again.";
  const at = { home: "https://p1.example.net", name: "p1.example.net" };
  const linked = { home: row.home, name: row.name, by_link: true };
  const said: [adding: Json, isHere: boolean, sees: string, more: string][] = [
    [{ ...linked, note: { unreached: {} } }, false, `Couldn’t connect. ${LOOK_AGAIN} If it’s old, ask for a new one.`, `Check that this computer is online and that CYFR is running. If so, the link may have expired or been replaced. ${ASKS}`],
    [{ ...linked, note: { another: {} } }, false, `This app couldn’t verify the CYFR. ${LOOK_AGAIN}`, "If the link is right, check this computer’s date. If that CYFR was set up again, ask for its new link."],
    [{ ...linked, note: { unrelayed: {} } }, false, "Couldn’t connect. Check the link, and that this computer is online.", "The service that link goes through can’t be reached. Check that this computer is online."],
    [{ ...linked, note: { another: {} } }, true, "Something else answers by that link. Nothing is sent.", KEY],
    [{ ...linked, note: { unrelayed: {} } }, true, "Couldn’t connect to that CYFR.", "The service that link goes through can’t be reached. Check that this computer is online."],
    [{ ...at, note: { another: {} } }, true, "Something else answers at p1.example.net. Nothing is sent.", KEY],
  ];
  for (const [adding, isHere, sees, more] of said) {
    const { note: _, ...known } = row;
    shows({ t: "page", page: { page: "homes", homes: isHere ? [{ ...known, home: adding.home }] : [], adding } }, null);
    const [told] = form().all.filter((made) => made.getAttribute("class") === "trouble") as [FakeElement];
    assert.equal(told.textContent, `${sees}Trying again…Details${more}`);
  }
});

test("whoever comes in by an invitation is told whose computer a CYFR is on before they add it, and nobody else is", async () => {
  const { shows, form } = surfaced();
  const none = vectors.pages.find(({ why }: Json) => why === "the list of whoever has no CYFR yet");
  const RUNS = "Anyone who runs the computer this CYFR is on could read what you keep here.";
  const code = "ERLG3SlV6B15nuMvUVF4AoIyZsTSq6JI9Kbdae8H9A0";
  shows({ t: "page", page: none.page }, null);
  const [link] = form().querySelectorAll("input") as [FakeElement];
  for (const [address, is] of [[`https://carol.example/invite#${code}`, true], [`cyfr://link/1/4030/tcAA/key/invite#${code}`, true], [`https://cyfr.run/open#1/4030/tcAA/key/invite/${code}`, true], ["https://cyfr.run/open#1/4030/tcAA/key", false], ["https://carol.example", false], ["", false]] as const) {
    link.value = address;
    link.dispatch("input");
    assert.equal(form().textContent.includes(RUNS), is, address);
  }
  // A link that was pressed elsewhere stands there from the first.
  shows({ t: "page", page: { ...none.page, offered: `https://cyfr.run/open#1/4030/tcAA/key/invite/${code}` } }, null);
  assert.equal(form().textContent.includes(RUNS), true);
});
