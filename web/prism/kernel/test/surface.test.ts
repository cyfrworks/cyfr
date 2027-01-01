// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The desktop app's system surface against a host that says what a test
// scripts, and against every exchange of the vectors the real host is held
// to (contracts/vectors/system_port.json).

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { GUARD_MS, REST_MS } from "../src/guard.ts";
import type { HostPage } from "../src/wire/surface.ts";
import { type FakeElement, type Json } from "./fakes.ts";
import { alice, bob, settle, surfaced, vectors } from "./surfaced.ts";

/** Her account, as both hosts say one. */
const ALICE = "@alice (…593fabb5)";
const line: Json = vectors.exchanges[0].steps[0].card;
const fresh: Json = vectors.exchanges.flatMap(({ steps }: Json) => steps).find(({ card }: Json) => card?.kind === "fresh_confirmation").card;

const refusal = { class: "unavailable", reason: "busy", message: "Your CYFR is busy.", stage: "handler" };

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
  assert.match(card.textContent, /Press it again\./);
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

test("an answer the host held back is given anew once it takes one again", () => {
  const { shows, says, button, answered } = surfaced();
  const token = shows({ t: "card", card: line });
  button("Allow once").click();
  // The window moved as it was pressed, which the page is not told of. The host's guard began anew and is over.
  says({ t: "arm", token });
  button("Allow once").click();
  assert.deepEqual(answered.map(({ verdict }) => verdict), ["allow_once", "allow_once"]);
});

test("a sign says what it waits for and takes nothing else, and a refusal is said and the card answered again", () => {
  const { shows, says, wait, card, button, answered } = surfaced();
  const token = shows({ t: "card", card: fresh });
  button("Sign").click();
  says({ t: "wait", token });
  assert.match(card.textContent, /Your computer asks whether it is you\./);
  button("Cancel").click();
  assert.deepEqual(answered.map(({ verdict }) => verdict), ["sign"]);
  says({ t: "close", token, why: "replaced" });
  says({ t: "say", token: shows({ t: "card", card: fresh }), refusal });
  assert.match(card.textContent, /Your CYFR is busy\./);
  wait(REST_MS);
  button("Cancel").click();
  assert.deepEqual(answered.map(({ verdict }) => verdict), ["sign", "cancel"]);
});

/** The host's words for a prompt that nobody answered. */
const unanswered = { class: "unavailable", reason: "not_answered", message: "Your computer got no answer to whether it is you. Nothing was signed. Press Sign to be asked again.", stage: "surface" };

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
  assert.match(card.textContent, /got no answer to whether it is you\. Nothing was signed\. Press Sign to be asked again\./);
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
  assert.match(card.textContent, /If you see no such window, close this one and sign again\./);
  says({ t: "signed", token });
  assert.match(card.textContent, /Signed\. Waiting for your CYFR\./);
  assert.doesNotMatch(card.textContent, /close this one/);
});

test("nor does it close what is shown after the system's window, or fill in anything there", async () => {
  const { shows, says, wait, form, button, answered, document, hand } = surfaced();
  const asked = (page: Json, home = alice as typeof alice | null) => {
    says({ t: "wait", token: shows({ t: "card", card: fresh, own: true }) });
    return shows({ t: "page", page }, home);
  };
  const lost = asked({ page: "notice", notice: "lost", title: "Store this credential", again: true });
  assert.match(form().textContent, /Your CYFR is out of reach.*Nothing was signed\. You are asked again once it is back, if there is still time\.CardStore this credential/);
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

test("a card that goes with what was filled in to a form is cancelled by a second press, and any other by one", () => {
  const { shows, says, wait, card, button, answered } = surfaced();
  shows({ t: "card", card: fresh, own: true, filled: true });
  button("Cancel").click();
  assert.deepEqual(answered, []);
  assert.match(card.textContent, /Press Cancel again to throw away what you filled in\./);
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
  assert.match(card.textContent, /Press Cancel again to throw away what you filled in\./);
  assert.deepEqual(answered.map(({ verdict }) => verdict), ["cancel", "cancel", "sign"]);
  wait(GUARD_MS);
  button("Cancel").click();
  // One that the host did not take is given by the one press it asks for.
  says({ t: "arm", token });
  assert.match(card.textContent, /Press it again\./);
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
  assert.match(card.textContent, /Your CYFR is busy\./);
  button("Allow once").click();
  assert.doesNotMatch(card.textContent, /Your CYFR is busy\./);
  says({ t: "arm", token });
  assert.match(card.textContent, /Press it again\./);
  says({ t: "arm", token });
  assert.match(card.textContent, /Press it again\./);
});

test("a question is answered yes by its key, and closed by whatever else ends it", async () => {
  const { shows, button, form, answered, labels } = surfaced();
  const facts = [{ label: "Address", value: "example.com", untrusted: true }];
  const first = shows({ t: "ask", ask: "open_link", facts });
  assert.deepEqual([labels(), form().querySelectorAll("dt, dd").map((made) => made.textContent)], [["Cancel", "Open"], ["Address", "example.com"]]);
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

  // A sign-in that is under way is called off, which the host takes only then: it is said once it does, and again where it held that back.
  says({ t: "page", showing: { token: "who", seq: 2, home: null }, page: { page: "sign_in", step: "confirm_account", account: alice.account } });
  form().dispatch("cancel");
  // A browser closes a dialog whatever its page says of it.
  form().close();
  await settle();
  assert.deepEqual([answered.length, form().open], [1, true]);
  wait(GUARD_MS);
  says({ t: "arm", token: "who" });
  says({ t: "arm", token: "who" });
  const off = { t: "submit", submit: { page: "sign_in", act: { cancel: {} } }, token: "who" };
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
  button("Close").click();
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

test("each step of a sign-in says what to do and sends what the host takes of it", async () => {
  const { shows, button, form, answered, labels } = surfaced();
  const step = async (page: Json, label: string) => {
    shows({ t: "page", page: { page: "sign_in", ...page } }, null);
    const [said, keys] = [form().textContent, labels()];
    button(label).click();
    await settle();
    return [said, keys, answered.at(-1)?.submit ?? answered.at(-1)?.t];
  };
  const of = (step: string) => takes((page) => page.page === "sign_in" && page.step === step);
  const [said, keys, sent] = await step({ step: "start", accounts: "cyfr.run" }, "Sign in");
  // Where the browser opens is said before it does, by the host's own word for it: what to look for there.
  assert.match(said, /Your browser opens at cyfr\.run\. Sign in there with your passkey, and you come back here\./);
  // Whoever has no account is told that it is got there too. An app that has one says nothing of it.
  const newcomer = /New to CYFR\? You get your account there first: an @name of your own, and a passkey\./;
  assert.match(said, newcomer);
  assert.doesNotMatch((await step({ step: "start", accounts: "cyfr.run", account: alice.account }, `Sign in as @${alice.account.name}`))[0], newcomer);
  assert.deepEqual([keys, sent], [["Close", "Sign in"], of("start").get("start")]);
  // A page of no home has no home's line.
  assert.equal((form().elements[0] as FakeElement).hidden, true);
  const [waits, only, off] = await step({ step: "waiting", accounts: "cyfr.run", name: "Laptop", code: "96aa d24e a69f 89ca" }, "Cancel");
  assert.match(waits, /The page is in your browser, at cyfr\.run, perhaps in front of this window\. If the name or the code is not the same there, press Cancel\..*Laptop.*96aa d24e a69f 89ca/);
  // Nothing tells the app that its person called it off in the browser: the page says what to do then.
  // How long there is is said while there is time, by the number the host counts with.
  const { limits } = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/native_sign_in.json", import.meta.url), "utf8"));
  assert.equal(limits.attempt_ms, 10 * 60_000);
  assert.match(waits, /89caFinish there within ten minutes\. Called it off in the browser\? Press Cancel here too\./);
  assert.match((await step({ step: "failed", why: "expired" }, "Try again"))[0], /That took longer than ten minutes\. Try again\./);
  assert.deepEqual([only, off], [["Cancel"], of("waiting").get("cancel")]);
  const [who, , yes] = await step({ step: "confirm_account", account: alice.account }, "This is me");
  assert.ok(who.includes("Is this you?") && who.includes(ALICE), who);
  // What stands in brackets behind the name is said here, in one sentence.
  assert.match(who, /This computer is on the account below\. If that is yours, this app uses it from now on\./);
  assert.match(who, /\(…593fabb5\)“…593fabb5” is the end of this account’s ID\. Its @name can change, the ID never does\./);
  assert.deepEqual(yes, of("confirm_account").get("confirm"));
  const [nameless] = await step({ step: "confirm_account", account: { id: alice.account.id } }, "This is me");
  assert.ok(nameless.includes("(…593fabb5)“…593fabb5” is the end of this account’s ID.Cancel") && !nameless.includes("@"), nameless);
  assert.deepEqual((await step({ step: "confirm_account", account: alice.account }, "Cancel"))[2], of("confirm_account").get("cancel"));
  const [why, all, anew] = await step({ step: "failed", why: "not_listed" }, "Try again");
  assert.match(why, /does not list this computer/);
  assert.deepEqual(all, ["Close", "Try again"]);
  assert.deepEqual(anew, of("failed").get("start"));
  assert.deepEqual((await step({ step: "failed", why: "expired" }, "Close"))[2], "closed");
  // Each reason a computer has for it is said, with what to do about it.
  assert.match((await step({ step: "failed", why: "key_locked" }, "Close"))[0], /keyring is locked\. Unlock it, then try again\./);
  // Who has no keyring that will do is told so, and that the browser is the way.
  assert.match((await step({ step: "failed", why: "no_key" }, "Close"))[0], /no keyring that this app can keep your key in.*Use CYFR in your browser\./);
  assert.match((await step({ step: "failed", why: "lock_unwatched" }, "Close"))[0], /signs nothing here\. Use CYFR in your browser\./);
});

test("the way on has the focus where it gives nothing away, a field where there is one, and nothing that calls off what is under way", () => {
  const facts = [{ label: "Address", value: "example.com", untrusted: true }];
  const page = (is: Json) => ({ t: "page", page: is });
  const signIn = (is: Json) => page({ page: "sign_in", ...is });
  for (const [message, has] of [
    [signIn({ step: "start", accounts: "cyfr.run" }), "Sign in"],
    [signIn({ step: "failed", why: "expired" }), "Try again"],
    [signIn({ step: "start", accounts: "cyfr.run", account: alice.account }), `Sign in as @${alice.account.name}`],
    // Whose account it is, is said by whoever read it: Return neither says so nor calls the sign-in off.
    [signIn({ step: "confirm_account", account: alice.account }), "the dialog"],
    [signIn({ step: "waiting", accounts: "cyfr.run", name: "Laptop", code: "96aa d24e a69f 89ca" }), "the dialog"],
    [page({ page: "homes", homes: [] }), "a field"],
    // What is only read.
    [page({ page: "notice", notice: "not_finished" }), "Close"],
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

test("an account is forgotten here once its person says so again, and the page stands where they keep it", async () => {
  const { shows, button, form, answered, labels, wait } = surfaced();
  for (const [label, act, says] of [["Forget this account", "forget", /@alice.*its CYFRs and the key it signed in with/], ["Forget them", "forget_others", /the other accounts.*their CYFRs/]] as const) {
    const page = vectors.pages.map((it: Json) => it.page).find((it: Json) => it.page === "sign_in" && it.others);
    const token = shows({ t: "page", page }, null);
    const all = labels();
    button(label).click();
    assert.match(form().textContent, says);
    button("Keep").click();
    await settle();
    assert.deepEqual([labels(), answered.length], [all, 0]);
    wait(GUARD_MS);
    button(label).click();
    wait(GUARD_MS);
    button("Forget").click();
    await settle();
    assert.deepEqual(answered.splice(0), [{ t: "submit", submit: { page: "sign_in", act: { [act]: {} } }, token }]);
  }
  shows({ t: "page", page: { page: "sign_in", step: "start", accounts: "cyfr.run" } }, null);
  assert.deepEqual(labels(), ["Close", "Sign in"]);
});

test("an app that has an account says which, and begins with another where its person asks for that", async () => {
  const { shows, button, form, answered, says } = surfaced();
  for (const [page, begins] of [[{ step: "start", accounts: "cyfr.run" }, `Sign in as @${alice.account.name}`], [{ step: "failed", why: "other_account" }, "Try again"]] as const) {
    const taken = takes((it) => it.page === "sign_in" && it.step === page.step && it.account);
    for (const [label, act] of [[begins, "start"], ["Use another account", "another"]] as const) {
      const token = shows({ t: "page", page: { page: "sign_in", ...page, account: alice.account } }, null);
      assert.ok(form().textContent.includes(ALICE), form().textContent);
      button(label).click();
      // One is begun at a time.
      button("Use another account").click();
      await settle();
      assert.deepEqual(answered.splice(0).map((it) => it.submit), [taken.get(act)], label);
      says({ t: "say", token, refusal });
      await settle();
      assert.ok(form().textContent.includes(refusal.message), label);
    }
  }
});

test("what is typed of a CYFR stays while the list becomes another one, until that CYFR is in it", () => {
  const { shows, says, form } = surfaced();
  const { page } = vectors.pages.find(({ why }: Json) => why === "what there is to say of a home") as { page: Extract<HostPage, { page: "homes" }> };
  const [first, second, third] = page.homes;
  let before = "";
  const lists = (...homes: unknown[]) => {
    says({ t: "close", token: before, why: "replaced" });
    return (before = shows({ t: "page", page: { page: "homes", homes } }, null));
  };
  const address = () => form().querySelectorAll("input")[0] as unknown as FakeElement & { value: string };
  lists(first, second);
  address().value = "carol.example";
  const token = lists(first, { ...second, state: "lost" });
  says({ t: "say", token, refusal });
  assert.equal(address().value, "carol.example");
  // Another word of the same try changes nothing else.
  says({ t: "say", token, refusal: { ...refusal, message: "It is still busy." } });
  assert.equal(address().value, "carol.example");
  assert.match(form().textContent, /It is still busy\./);
  lists(first, second, third);
  assert.equal(address().value, "");
  // And nothing of it is there for the next who opens the list.
  address().value = "dave.example";
  says({ t: "close", token: before, why: "answered" });
  lists(first, second, third);
  assert.equal(address().value, "");
});

test("the list says what there is to know of a home, and what its person can do about it", async () => {
  const { shows, button, form, answered } = surfaced();
  const { page } = vectors.pages.find(({ why }: Json) => why === "what there is to say of a home") as { page: Extract<HostPage, { page: "homes" }> };
  const said = [/waits for you to let this computer in\. It says: “This device waits for you\. Open this CYFR in a browser or on another device of yours, and let it in under Security\.”/, /did not let this computer in\. It says: “This CYFR lets nobody in\.”/, /This CYFR no longer lets this computer in\./, /What answers at this address is no CYFR\./, /account elsewhere/, /This app is older/, /older than this app\. Update it with “cyfr update”/, /do not match/, /cannot let this computer in now, and is asked again\. It says: “Your account's keys/, /certificate is none that this computer trusts/, /says that it is at another address than this one, so this computer does not sign in there\. Whoever runs it can put that right\. It says: “http:\/\/h12\.example”/, /stopped again and again on this computer/];
  const acts = ["Open in browser", "Ask again", "Ask again", "Ask again", "Open in browser", "Open in browser", "Open in browser", "Open in browser", undefined, undefined, undefined, "Open again"];
  assert.equal(page.homes.length, said.length);
  for (const [nth, row] of page.homes.entries()) {
    const token = shows({ t: "page", page: { page: "homes", homes: [row] } }, null);
    assert.match(form().textContent, said[nth] as RegExp);
    const does = acts[nth];
    const act = does && (does === "Ask again" ? { add: { address: row.origin } } : does === "Open again" ? { show: { home: row.home } } : { browse: { home: row.home } });
    if (!does) continue;
    button(does).click();
    assert.deepEqual(answered.at(-1), { t: "submit", submit: { page: "homes", act }, token });
  }
});

test("a home is renamed and removed on a page of its own, and whoever goes back from there has the list again", async () => {
  const { shows, button, form, answered, wait } = surfaced();
  const home = "https://alice.example";
  const page: HostPage = { page: "homes", homes: [{ home, name: "Alice", origin: home, state: "live", waiting: 0, shown: true }] };
  for (const [opens, asks, goes, back, act] of [["Rename", /^Rename “Alice”/, "Save", "Cancel", { rename: { home, name: "Work" } }], ["Remove", /^Remove “Alice” from this app\?.*lists this computer under Security/, "Remove", "Keep", { remove: { home } }]] as const) {
    const token = shows({ t: "page", page }, null);
    button(opens).click();
    await settle();
    assert.match(form().textContent, asks);
    button(back).click();
    await settle();
    assert.match(form().textContent, /Add a CYFR/);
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

test("whoever has no CYFR yet is told what one is, that they need one, and the two ways to one", async () => {
  const { shows, button, form, answered, labels, wait } = surfaced();
  const none = vectors.pages.find(({ why }: Json) => why === "the list of whoever has no CYFR yet");
  const token = shows({ t: "page", page: none.page }, null);
  const said = form().textContent;
  assert.match(said, /A CYFR is a workspace for working with AI\. It runs on your own computer, or on the computer of someone who invites you\. This app only opens CYFRs, so you need one first\./);
  assert.match(said, /Were you invited to one\? Paste the link you were given\./);
  assert.match(said, /Do you want one of your own\? On the computer where it is to live, install the “cyfr” command and run “cyfr up”\. Paste the link it prints\. The button opens the guide in your browser\./);
  // What the field asks for is said as one pastes it: a link of this computer's begins otherwise than one of another's.
  assert.equal(form().querySelectorAll("input")[0]?.getAttribute("placeholder"), "Paste it here");
  assert.match(said, /A link to it, or its address/);
  assert.doesNotMatch(said, /https:\/\//);
  // The key says no address: which page opens is the host's own to know.
  assert.deepEqual(labels(), ["How to install cyfr", "Sign out", "Close", "Add"]);
  wait(GUARD_MS);
  button("How to install cyfr").click();
  await settle();
  const guide = none.taken.find(({ submit }: Json) => "guide" in submit.act).submit;
  assert.deepEqual(answered.at(-1), { t: "submit", submit: guide, token });
  assert.deepEqual(guide.act, { guide: {} });
  // With no CYFR yet no window has a menu: the list says who is signed in, and signs them out.
  // It stands over what adds a CYFR: after the address comes nothing but what closes the list and what sends the address.
  assert.match(said, /Signed in as @alice \(…593fabb5\)Sign outAdd a CYFRA link to it, or its addressCloseAdd$/);
  // The host shows the list again once the guide is open, and takes the next press.
  const again = shows({ t: "page", page: none.page }, null);
  wait(GUARD_MS);
  button("Sign out").click();
  await settle();
  const out = none.taken.find(({ submit }: Json) => "sign_out" in submit.act).submit;
  assert.deepEqual(answered.at(-1), { t: "submit", submit: out, token: again });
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
  assert.doesNotMatch(form().textContent, /A CYFR is|invited|of your own/);
  assert.ok(!labels().includes("How to install cyfr"), String(labels()));
});

test("the list of homes opens one, adds one, and says what became of it without losing what was typed", async () => {
  const { shows, says, button, form, answered, wait } = surfaced();
  const { page } = vectors.pages.find(({ page }: Json) => page.page === "homes") as { page: HostPage };
  const taken = takes((page) => page.page === "homes");
  const first = shows({ t: "page", page }, null);
  assert.match(form().textContent, /Alice https:\/\/alice\.example, connected, 2 waiting for youOpen now/);
  assert.match(form().textContent, /Bob https:\/\/bob\.example, not let in/);
  button("Open").click();
  assert.deepEqual(answered.at(-1), { t: "submit", submit: taken.get("show"), token: first });
  // One is opened at a time.
  button("Open").click();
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
  assert.match(form().textContent, /Your CYFR is busy\./);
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
  assert.match(form().textContent, /Press it again\./);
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
  shows({ t: "page", page: { page: "notice", notice: "card", title: "Send", why: "expired" } });
  assert.match(form().textContent, /Too late to answer.*Nothing was allowed\./);
  // A card its home took back may have been allowed for good on another: nothing is said of that.
  shows({ t: "page", page: { page: "notice", notice: "card", title: "Send", why: "withdrawn" } });
  assert.match(form().textContent, /^Alice.*No longer askedCardSend/);
  assert.doesNotMatch(form().textContent, /allowed/);
  // An answer that came to a card that was over: what its home said became of it, in its words.
  shows({ t: "page", page: { page: "notice", notice: "late", title: "Send", says: "This card has expired." } });
  assert.match(form().textContent, /Your answer was not taken.*This card has expired\..*Card.*Send/);
  assert.doesNotMatch(form().textContent, /somewhere else/);
  // What was signed for and refused, and one whose answer was lost, which may be done.
  const refusal = { class: "conflict", reason: "entry_taken", message: "There is one of that name.", stage: "handler" };
  shows({ t: "page", page: { page: "notice", notice: "undone", title: "Store this credential", refusal } });
  assert.match(form().textContent, /That was not done.*There is one of that name\..*Card.*Store this credential/);
  shows({ t: "page", page: { page: "notice", notice: "undone", title: "Store this credential", refusal: { ...refusal, class: "uncertain", message: "The answer was lost." } } });
  assert.match(form().textContent, /That may have been done.*The answer was lost\./);
  // What is no yes and no no is said as it is, by one table with the forms: the version is public in the first two.
  for (const [reason, said] of [["signature_not_published", /Published, without its signature.*It is public\./], ["signatures_full", /Published, without this signature.*It is public\./], ["call_in_progress", /Your CYFR is still doing this/], ["already_answered", /That was done/]] as const) {
    shows({ t: "page", page: { page: "notice", notice: "undone", title: "Publish this", refusal: { class: "unavailable", reason, message: "It is public.", stage: "handler" } } });
    assert.match(form().textContent, said);
    assert.doesNotMatch(form().textContent, /That was not done/, reason);
  }
  // One of no home stands under no line.
  shows({ t: "page", page: { page: "notice", notice: "not_kept" } }, null);
  assert.match(form().textContent, /was not saved.*tries again/);
  shows({ t: "page", page: { page: "notice", notice: "not_finished" } }, null);
  assert.match(form().textContent, /That account was not connected.*Connect it again under Settings, Credentials\./);
  assert.equal((form().elements[0] as FakeElement).hidden, true);
});

test("what cannot be done just now is said on one line, which its person closes, or lets go of what it is of", async () => {
  const { shows, says, form, button, answered, labels } = surfaced();
  const token = shows({ t: "page", page: { page: "works", later: true } });
  assert.match(form().textContent, /Your CYFR cannot do this just now.*It is asked again by itself\. You can close this\./);
  assert.doesNotMatch(form().textContent, /not done/);
  assert.deepEqual(labels(), ["Stop asking", "Close"]);
  says({ t: "arm", token });
  button("Stop asking").click();
  await settle();
  assert.deepEqual(answered, [{ t: "submit", token, submit: { page: "works", act: { let_go: {} } } }]);
  // At work it is not to be stopped, and only read.
  const next = shows({ t: "page", page: { page: "works" } });
  assert.match(form().textContent, /Your CYFR is doing what you asked for.*You can close this\./);
  assert.deepEqual(labels(), ["Close"]);
  says({ t: "arm", token: next });
  button("Close").click();
  await settle();
  assert.deepEqual(answered.at(-1), { t: "closed", token: next });
});

test("a card that stands for one its person signed says that nothing was done", () => {
  const { shows, card, labels } = surfaced();
  shows({ t: "card", card: fresh, own: true, again: true });
  assert.match(card.textContent, /Nothing was done: something changed since you signed/);
  assert.deepEqual(labels(), ["Cancel", "Sign"]);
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
  const asks = { step: "asks", this: "2.1.0", newer: "2.2.0", older: ["Alice", "Carol"], unknown: ["Bob"], unsent: ["Alice"], why: null };
  const [said, keys, begun] = await step(asks, "Update");
  assert.match(said, /Update CYFR\?Version 2\.2\.0 is ready\. You have 2\.1\.0\.It may not open these until they are updated: Alice, Carol\.These have not said their version yet: Bob\.You wrote something in “Alice” that is not sent yet\. It is gone once CYFR starts again\./);
  assert.deepEqual([keys, begun], [["Not now", "Update"], update]);
  // Where every CYFR is of it, none is named, and what came of it before is said.
  const [again, , later] = await step({ ...asks, older: [], unknown: [], unsent: [], why: "It could not be fetched. Nothing was changed." }, "Not now");
  assert.doesNotMatch(again, /may not open|have not said|not sent/);
  assert.match(again, /It could not be fetched\. Nothing was changed\./);
  assert.deepEqual(later, { t: "closed" });
  // Return goes on where that loses nothing, and stays where something is not sent.
  for (const [unsent, has] of [[[], "Update"], [["Alice"], "Not now"]] as const) {
    shows({ t: "page", page: { page: "update", ...asks, unsent } }, null);
    assert.equal(document.activeElement?.textContent, has);
  }
  // While it goes on there is nothing to send, and it is only closed.
  const [fetching, only, stopped] = await step({ step: "fetching", newer: "2.2.0" }, "Cancel");
  assert.match(fetching, /Fetching CYFR 2\.2\.0….*nothing is changed/);
  assert.deepEqual([only, stopped], [["Cancel"], { t: "closed" }]);
  // As it is put in place nothing closes it: the app ends by itself, and the host would only show it again.
  shows({ t: "page", page: { page: "update", step: "installing", newer: "2.2.0" } }, null);
  assert.match(form().textContent, /Installing CYFR 2\.2\.0….*starts again by itself/);
  assert.deepEqual(labels(), []);
  // Where the system installs it, its command is shown whole, and copied by the host.
  const [fetched, copies, copied] = await step({ step: "fetched", newer: "2.2.0", command: "sudo apt install /home/alice/it.deb" }, "Copy");
  assert.match(fetched, /CYFR 2\.2\.0 is ready to install.*sudo apt install \/home\/alice\/it\.deb/);
  assert.deepEqual([copies, copied], [["Close", "Copy"], update]);
});

test("an app that is locked because the keyring is says so, and has the keyring asked again at a press", async () => {
  const { shows, says, form, button, answered, labels } = surfaced();
  const row = { home: alice.origin, name: "Alice", origin: alice.origin, state: "locked", waiting: 0, shown: true };
  // Locked as the computer is, it names no keyring and offers nothing for it.
  shows({ t: "page", page: { page: "homes", homes: [row] } }, null);
  assert.match(form().textContent, /locked, as this computer is/);
  assert.deepEqual(labels(), ["Rename", "Remove", "Close", "Add"]);
  const token = shows({ t: "page", page: { page: "homes", homes: [{ ...row, state: "key_locked" }] } }, null);
  assert.match(form().textContent, /This computer’s keyring is locked\. Unlock it to go on\..*Alice https:\/\/alice\.example, your keyring is locked/);
  assert.deepEqual(labels(), ["Unlock keyring", "Rename", "Remove", "Close", "Add"]);
  button("Unlock keyring").click();
  assert.deepEqual(answered.at(-1), { t: "submit", submit: { page: "homes", act: { unlock: {} } }, token });
  // One asking is on its way: no second is sent before the host has said what became of it.
  button("Unlock keyring").click();
  assert.equal(answered.filter((answer) => answer.token === token).length, 1);
  says({ t: "say", token, refusal: { ...refusal, message: "Your keyring did not open." } });
  await settle();
  assert.match(form().textContent, /Your keyring did not open\./);
});

test("whoever leaves with something not sent is told where it is and when it goes, and stays by the key that has the focus", async () => {
  const { shows, form, button, answered, labels, document } = surfaced();
  const quits = shows({ t: "page", page: { page: "unsent", leaving: "quit", homes: ["Alice"] } }, null);
  assert.match(form().textContent, /Quit CYFR\?You wrote something in “Alice” that is not sent yet\. It is gone once CYFR quits\./);
  assert.doesNotMatch(form().textContent, /signed out/);
  assert.deepEqual([labels(), document.activeElement], [["Cancel", "Quit"], button("Cancel")]);
  button("Quit").click();
  assert.deepEqual(answered, [{ t: "submit", submit: { page: "unsent" }, token: quits }]);
  const signs = shows({ t: "page", page: { page: "unsent", leaving: "sign_out", homes: ["Alice", "Bob", "Carol"] } }, null);
  assert.match(form().textContent, /Sign out\?You wrote something in “Alice”, “Bob” and “Carol” that is not sent yet\. It is gone once you sign out\./);
  assert.deepEqual(labels(), ["Cancel", "Sign out"]);
  button("Cancel").click();
  await settle();
  assert.deepEqual(answered.at(-1), { t: "closed", token: signs });
});

test("a sign-out that goes by itself counts the time there is to stay", (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: 1_790_000_000_000 });
  const { shows, form, looks } = surfaced();
  shows({ t: "page", page: { page: "unsent", leaving: "sign_out", homes: ["Alice"], deadline: Date.now() + 60_000 } }, null);
  const left = () => (looks(), form().textContent.match(/You are .*?\./)?.[0]);
  const said = [left()];
  for (const ms of [500, 58_500, 999, 1, 5_000]) {
    t.mock.timers.setTime(Date.now() + ms);
    said.push(left());
  }
  const counts = ["60 seconds", "60 seconds", "1 second", "1 second"].map((left) => `You are signed out in ${left}.`);
  assert.deepEqual(said, [...counts, "You are being signed out.", "You are being signed out."]);
});

test("an account that holds no name is said by the end of its id alone, on the line and where it is confirmed", () => {
  const { shows, card, form } = surfaced();
  const nameless = { id: alice.account.id };
  shows({ t: "card", card: line }, { ...alice, account: nameless });
  assert.equal((card.elements[0] as FakeElement).textContent, "Alice https://alice.example (…593fabb5)");
  shows({ t: "page", page: { page: "sign_in", step: "confirm_account", account: nameless } }, null);
  assert.ok(form().textContent.includes("(…593fabb5)") && !form().textContent.includes("@"), form().textContent);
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
