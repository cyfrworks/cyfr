// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { VAULT_PUT } from "../../test/fixture-calls.ts";
import { BACK_ON_LINUX } from "../../test/pressed.ts";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { type Card, MOST, type Writes, firsts, readCard } from "../src/card.ts";
import { SystemLayer } from "../src/cards.ts";
import { GUARD_MS, Guard } from "../src/guard.ts";
import { Confirmations, elsewhere } from "../src/confirm.ts";
import { type FakeElement, FakeStore, type Json, OTHER, SESSION, fakeDocument, hand, keeps, settle, watchedBy, wired, wiredWithMalformedCalls, known } from "./fakes.ts";

const vectors = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/rejection.json", import.meta.url), "utf8"));
const CARD = vectors.confirm.card as string;

/** When the home made the card `CARD`, by the home's clock: its id says so. */
const MINTED = Number.parseInt(CARD.slice(5).replaceAll("-", "").slice(0, 12), 16);

const line: Card = {
  card: "card_01a09fee-045c-770b-b745-a62792bb8799",
  revision: 1,
  kind: "line",
  state: "open",
  title: "Send your OpenAI key?",
  sentence: "Your Aqua asks a model to answer.",
  facts: [
    { label: "To", value: "https://api.openai.com/v1/chat/completions", untrusted: false },
    { label: "Said", value: '<img src=x onerror="alert(1)">', untrusted: true },
  ],
  verdicts: ["allow_always", "allow_once", "deny"],
};
const fresh: Card = {
  card: CARD,
  revision: 3,
  kind: "fresh_confirmation",
  state: "open",
  title: "Store this credential",
  facts: [{ label: "Name", value: "OpenAI", untrusted: false }],
  verdicts: ["cancel", "sign"],
  deadline: MINTED + 300_000,
  signing: "eyJwdXJwb3NlIjoiY29uZmlybSJ9",
};

const ask: Card = {
  card: "card_01a09fee-045d-770b-b745-a62792bb8791",
  revision: 1,
  kind: "ask",
  state: "open",
  title: "Send an email",
  sentence: "Tell Sam the build is green",
  facts: [{ label: "Asked by", value: "r:local.mail:1.0.0", untrusted: false }],
  verdicts: ["deny", "allow_once", "allow_always"],
  payload: '{"to":"sam@example.com","body":"<a href=//evil.example>green</a>"}',
};
const checklist: Card = {
  card: "card_01a09fee-045d-770b-b745-a62792bb8793",
  revision: 1,
  kind: "news",
  state: "open",
  title: "This CYFR was restored",
  sentence: "These were suspended. Turn on again what you still want.",
  facts: [
    { label: "Credential", value: "OpenAI", untrusted: false },
    { label: "Chat", value: "Telegram bot", untrusted: false },
  ],
  verdicts: ["dismiss"],
};

/** Cancels the card that is asked, which goes with what was filled in to a form: that is said at the first press, and done at the next. */
function cancels({ button, wait }: { button(label: string): FakeElement; wait(ms: number): void }): void {
  button("Cancel").click();
  assert.match((button("Cancel").parent as FakeElement).parent!.textContent, /Press Cancel again to discard what you filled in\./);
  wait(GUARD_MS);
  button("Cancel").click();
}

/** The System Layer over a fake home, as the kernel document wires it. */
function layered(...malformedCalls: string[]) {
  const document = fakeDocument();
  const { sync, home } = wiredWithMalformedCalls(...malformedCalls);
  sync.start();
  home.greet();
  const store = new FakeStore();
  const left: string[] = [];
  const states: [boolean, number][] = [];
  /** How many cards were set aside, and the soonest any runs out, each time the layer said so. */
  const asides: [number, number | undefined][] = [];
  /** What was said of each card that went as it was asked. */
  const over: string[] = [];
  let now = 1000;
  /** The time of day by this browser's clock, which the home's is not held to. */
  const day = { now: MINTED };
  const confirmations = new Confirmations(sync, store, "https://accounts.example", (url) => void left.push(url), (card) => layer.anew(card), () => day.now);
  confirmations.session(SESSION);
  const guard = known(new Guard(() => now));
  /** The kernel's window, and whether it has the focus. */
  const page = document.createElement("window");
  const window = watchedBy(page);
  guard.watch(window, () => window.away);
  const layer = new SystemLayer({
    settle: (card, verdict) => confirmations.settle(card, verdict),
    removes: ({ device }) => confirmations.call("pairing.remove", { device: device?.key }),
    sign: (card) => confirmations.sign(card),
    isAgain: ({ card }) => confirmations.isAgain(card),
    isFilled: ({ card }) => confirmations.isFilled(card),
    own: ({ card }) => confirmations.holds(card),
    signed: ({ card }) => confirmations.settles(card),
    over: (line) => void over.push(line),
    shown() {},
    later: (count, until) => void asides.push([count, until]),
    state: (open, waiting) => void states.push([open, waiting]),
    guard,
  });
  const dialog = layer.dialog as unknown as FakeElement;
  const button = (label: string) => dialog.querySelectorAll("button").find((made) => made.textContent === label) as FakeElement;
  return { layer, guard, dialog, button, home, store, left, states, asides, over, confirmations, sync, document, page, window, day, hand: hand(page), wait: (ms: number) => void (now += ms) };
}

const written = (is: Writes["parts"][number]["is"], text: string) => ({ is, text });
const lines = (count: number) => Array.from({ length: count }, (_, at) => `line ${at + 1}`).join("\n");

test("of a long file the first lines stand on its card, with how many more there are", () => {
  const short = [written("new", lines(12))];
  assert.deepEqual(firsts(short), { first: short, more: 0 });
  assert.deepEqual(firsts([written("new", lines(13))]), { first: [written("new", lines(10))], more: 3 });
  // Each of them is of the part it is of, and none of a part that is not begun.
  const changes = [written("left_out", "16 unchanged lines"), written("same", lines(3)), written("gone", lines(4)), written("new", lines(40)), written("same", "the last")];
  assert.deepEqual(firsts(changes), { first: [...changes.slice(0, 3), written("new", lines(2))], more: 39 });
  // What only surrounds a change takes no more than its share, so the change is there however long that is.
  const paragraph = "word ".repeat(200);
  const surrounded = [written("same", `${paragraph}\nshort\n${paragraph}`), written("gone", "the former"), written("new", "the next"), written("same", paragraph)];
  assert.deepEqual(firsts(surrounded), { first: [written("same", "short"), ...surrounded.slice(1, 3)], more: 3 });
  assert.deepEqual(firsts([written("same", lines(30)), written("new", "the next")]), { first: [written("same", lines(4)), written("new", "the next")], more: 26 });
  // A line is as long as it is: what is not shown of one counts it as one more, and no letter is cut in two.
  assert.deepEqual(firsts([written("gone", "a"), written("new", `${"𝒜".repeat(900)}\nlast`)]), { first: [written("gone", "a"), written("new", "𝒜".repeat(799))], more: 2 });
  assert.deepEqual(firsts([written("new", `${"a".repeat(800)}\nlast`)]), { first: [written("new", "a".repeat(800))], more: 1 });
});

test("a card to write a file shows what is written as the letters it has, all of it once that is asked for, and what is not seen of it right above the answers", () => {
  const { layer, dialog, button, wait, home } = layered();
  const markup = '<img src=x onerror="alert(1)">';
  const file = { ...line, title: "Write a file", line: "storage" };
  const drawn = () => dialog.querySelectorAll("section")[0]?.querySelectorAll("h3, pre, p, button").map((made) => [made.tagName, made.textContent]);
  layer.take({ ...file, writes: { parts: [written("new", `${markup}\n  two`)] } });
  assert.deepEqual(drawn(), [["h3", "What is written"], ["pre", `${markup}\n  two`]]);
  assert.equal(dialog.all.some(({ tagName }) => tagName === "img"), false);
  assert.equal(dialog.querySelectorAll("section")[0]?.all.find((made) => made.getAttribute("translate") === "no")?.getAttribute("class"), "file");

  const parts = [written("left_out", "16 unchanged lines"), written("same", "as it was"), written("gone", "the former"), written("new", lines(40))];
  layer.take({ ...file, revision: 2, writes: { parts, beside: "7 more characters aren't shown here." } });
  const top = [["h3", "What changes"], ["p", "16 unchanged lines"], ["pre", "as it was"], ["p", "Removed"], ["pre", "the former"], ["p", "New"]];
  const shut = [...top, ["pre", lines(7)], ["button", "Show what is written (33 more lines)"]];
  assert.deepEqual(drawn(), shut);
  const last = dialog.elements.findIndex((made) => made.getAttribute("class") === "answers") - 1;
  assert.equal(dialog.elements[last]?.textContent, "7 more characters aren't shown here.");

  // All of it is read to its end before anything is allowed, and the answers wait anew as it comes.
  wait(GUARD_MS);
  [dialog.clientHeight, dialog.scrollHeight] = [300, 2_000];
  button("Show what is written (33 more lines)").click();
  assert.deepEqual(drawn(), [...top, ["pre", lines(40)], ["button", "Show less"]]);
  const sent = home.sent.length;
  button("Allow once").click();
  button("Deny").click();
  wait(GUARD_MS);
  button("Allow once").click();
  assert.equal(home.sent.length, sent, "an answer counted before the file was read");
  button("Show less").click();
  assert.deepEqual(drawn(), shut);
  [dialog.clientHeight, dialog.scrollHeight] = [300, 300];
  wait(GUARD_MS);

  // One of which nothing can be shown says why.
  layer.take({ ...file, revision: 3, writes: { parts: [], beside: "What is written is a picture of 640 by 480 pixels. It isn't shown here." } });
  assert.equal(drawn(), undefined);
  assert.match(dialog.textContent, /What is written is a picture of 640 by 480 pixels\. It isn't shown here\./);
});

test("news says when it came by its reader's own clock, and not until when it can be answered, since it asks nothing", () => {
  const { layer, dialog } = layered();
  const asked_at = Date.UTC(2027, 0, 1, 8, 51, 53);
  layer.take({ ...checklist, asked_at, deadline: Date.now() + 30 * 86_400_000 });
  assert.deepEqual(dialog.querySelectorAll("dl")[0]?.elements.slice(-2).map((made) => made.textContent), ["At", new Date(asked_at).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "short" })]);
  assert.doesNotMatch(dialog.textContent, /UTC|answered/);
});

test("the key that removes a device says which, by a name that is one name there whatever it is, and no longer than a key", () => {
  const { layer, dialog } = layered();
  const name = `” and allow it. “${"m".repeat(40)}`;
  layer.take({ ...checklist, device: { key: "sha256:96aad24ea69f89ca", name } });
  assert.match(dialog.querySelectorAll("button")[1]?.textContent ?? "", /^Remove “' and allow it\. 'm*…”$/);
  assert.equal(dialog.querySelectorAll("button")[1]?.textContent.length, "Remove “”".length + 20);
});

test("the device that news tells of is removed from there, by a signature that is asked next", async () => {
  const { layer, dialog, button, home, wait } = layered();
  const device = "sha256:96aad24ea69f89ca7c75682731165eae5043b7395109b6246f21c3a4a72d1fb4";
  const news: Card = { ...checklist, card: "card_01a09fee-045b-770b-b745-a62792bb8718", title: "A device was let in with your passkey", device: { key: device, name: "edda-pc" } };
  layer.take(news);
  assert.deepEqual(dialog.querySelectorAll("button").map((made) => made.textContent), ["Dismiss", "Remove “edda-pc”", "Later"]);
  const calls = () => home.sent.filter(({ t }) => t === "call");
  button("Remove “edda-pc”").click();
  assert.deepEqual(calls(), [], "the press that was on its way");
  wait(GUARD_MS);
  button("Remove “edda-pc”").click();
  button("Remove “edda-pc”").click();
  const [asked, ...more] = calls();
  assert.deepEqual([asked?.op, asked?.args, more], ["pairing.remove", { device }, []]);
  // One that cannot be says why, and may be pressed again.
  home.say({ t: "ret", id: asked?.id, refusal: { class: "not_found", reason: "device_not_found", message: "There is no such device.", stage: "fresh" } });
  await settle();
  assert.match(dialog.textContent, /There is no such device\./);
  button("Remove “edda-pc”").click();
  // What is to be signed for it stands before it, and it stands again where its person calls that off.
  home.say({ t: "ret", id: calls().at(-1)?.id, refusal: { class: "confirmation_required", reason: "confirmation_required", message: "Confirm this change first.", stage: "fresh", card: fresh.card } });
  await settle();
  assert.equal(dialog.textContent.includes("Confirm this change first."), false);
  layer.take({ ...fresh, title: "Remove this device" });
  assert.match(dialog.textContent, /Remove this device/);
  layer.take({ ...fresh, state: "settled", verdict: "cancel", verdicts: [], signing: undefined, revision: fresh.revision + 1 });
  assert.match(dialog.textContent, /A device was let in with your passkey/);
  // The home takes it back once the device is gone.
  layer.take({ ...news, state: "withdrawn", verdicts: [], device: undefined, revision: news.revision + 1 });
  assert.equal(dialog.open, false);
  // A restore's news is of no device.
  layer.take(checklist);
  assert.deepEqual(dialog.querySelectorAll("button").map((made) => made.textContent), ["Dismiss", "Later"]);
});

test("a card that comes again as it was is not drawn anew, and is answered as it was shown", async () => {
  const { layer, dialog, button, home, wait } = layered();
  layer.take(checklist);
  wait(GUARD_MS);
  const [made] = dialog.elements;
  layer.take({ ...checklist });
  assert.equal(dialog.elements[0], made);
  button("Dismiss").click();
  const call = home.sent.at(-1);
  assert.deepEqual(call?.args, { card: checklist.card, revision: checklist.revision, verdict: "dismiss" });
  home.say({ t: "ret", id: call?.id, ok: { settled: { card: checklist.card, revision: checklist.revision, verdict: "dismiss" } } });
  await settle();
  assert.equal(dialog.open, false);
});

test("a card is shown as the home stored it, in plain text, with the answers it offers", () => {
  const { layer, dialog, document } = layered();
  layer.take(line);
  assert.equal(dialog.open, true);
  assert.deepEqual([dialog.getAttribute("aria-labelledby"), dialog.getAttribute("aria-describedby")], ["card-title", "card-whose card-sentence"]);
  const [whose, title, sentence, facts, answers] = dialog.elements as [FakeElement, FakeElement, FakeElement, FakeElement, FakeElement];
  // The kernel's own line stands above all a card says.
  assert.equal(whose, layer.whose as unknown as FakeElement);
  assert.deepEqual([title.getAttribute("id"), title.textContent], ["card-title", "Send your OpenAI key?"]);
  assert.deepEqual([sentence.getAttribute("id"), sentence.textContent], ["card-sentence", "Your Aqua asks a model to answer."]);

  // What an outsider wrote is one text node: never markup, and marked as theirs.
  const said = facts.elements[3] as FakeElement;
  assert.deepEqual(said.children, ['<img src=x onerror="alert(1)">']);
  assert.equal(said.getAttribute("class"), "untrusted");
  assert.equal(facts.elements[1]?.getAttribute("class"), null);
  assert.equal(dialog.all.some(({ tagName }) => tagName === "img"), false);

  // The safe answer is first and has the focus.
  assert.deepEqual(answers.querySelectorAll("button").map((made) => made.textContent), ["Deny", "Always allow", "Allow once", "Later"]);
  assert.equal(document.activeElement, answers.querySelectorAll("button")[0]);
});

/** What a shown card is made of: each part's tag, class and text, down to its answers. */
const parts = (dialog: FakeElement) =>
  dialog.elements.filter(({ tagName }) => tagName !== "dl" && tagName !== "div").map((made) => [made.tagName, made.getAttribute("class"), made.textContent]);

test("a card says which facts CYFR did not check, and has what nobody has to judge behind Details", () => {
  const { layer, dialog } = layered();
  const facts = [
    { label: "Credential", value: "OpenAI", untrusted: false },
    { label: "Path", value: "/v1/responses", untrusted: true },
    { label: "Sent as", value: "authorization: Bearer {}", untrusted: false, aside: true },
  ];
  layer.take({ ...line, facts });
  const said = (within: FakeElement) => within.querySelectorAll("dt, dd").map((made) => made.textContent);
  const [open, shut] = dialog.querySelectorAll("dl") as [FakeElement, FakeElement];
  assert.deepEqual([said(open), said(shut)], [["Credential", "OpenAI", "Path (not checked by CYFR)", "/v1/responses"], ["Sent as", "authorization: Bearer {}"]]);
  const [more] = dialog.querySelectorAll("details");
  assert.deepEqual([more?.querySelector("summary")?.textContent, more?.getAttribute("open")], ["Details", null]);
  // A card with nothing of that kind has no such line.
  layer.take({ ...line, revision: 2, facts: facts.slice(0, 2) });
  assert.equal(dialog.querySelectorAll("details").length, 0);
});

test("each of the four kinds is shown as what it is, with its own answers and no markup", async () => {
  const { layer, dialog, button, home, document, wait } = layered();
  const settled = async (verdict: string, card: Card) => {
    const call = home.sent.at(-1) as Json;
    assert.deepEqual([call.op, call.args], ["system.settle", { card: card.card, revision: card.revision, verdict }]);
    home.say({ t: "ret", id: call.id, ok: {} });
    await settle();
  };
  const labels = () => dialog.querySelectorAll("button").map((made) => made.textContent);

  // A line that asks to disclose a secret is marked as one, and answered as any line.
  layer.take({ ...line, line: "secret" });
  assert.equal(dialog.getAttribute("class"), "system line secret");
  layer.take({ ...line, revision: 2, line: "http" });
  assert.equal(dialog.getAttribute("class"), "system line");
  wait(GUARD_MS);
  button("Deny").click();
  await settled("deny", { ...line, revision: 2 });

  // An ask: the action its manifest declares, the reagent's one line, and the payload whole, as text.
  layer.take(ask);
  assert.equal(dialog.getAttribute("class"), "system ask");
  assert.deepEqual(parts(dialog), [
    ["h2", null, "Send an email"],
    ["p", null, "Tell Sam the build is green"],
    ["h3", null, "The request in full (not checked by CYFR)"],
    ["pre", "untrusted", ask.payload],
  ]);
  assert.deepEqual(dialog.querySelectorAll("pre")[0]?.children, [ask.payload]);
  assert.equal(dialog.all.some(({ tagName }) => tagName === "a"), false);
  assert.deepEqual(labels(), ["Deny", "Allow once", "Always allow", "Later"]);
  wait(GUARD_MS);
  button("Always allow").click();
  await settled("allow_always", ask);

  // The confirmation only offers cancel and sign. No call of this tab waits for it, so it is taken up from the count.
  layer.take(fresh);
  layer.resume();
  assert.equal(dialog.getAttribute("class"), "system fresh_confirmation");
  assert.deepEqual(labels(), ["Cancel", "Sign", "Later"]);
  assert.equal(document.activeElement, button("Cancel"));
  wait(GUARD_MS);
  button("Cancel").click();
  await settled("cancel", fresh);

  // A restore's checklist: what was suspended, read through, and put away.
  layer.take(checklist);
  assert.equal(dialog.getAttribute("class"), "system news");
  assert.deepEqual(dialog.querySelectorAll("dt, dd").map((made) => made.textContent), ["Credential", "OpenAI", "Chat", "Telegram bot"]);
  assert.deepEqual(labels(), ["Dismiss", "Later"]);
  assert.equal(document.activeElement, button("Dismiss"));
  wait(GUARD_MS);
  button("Dismiss").click();
  await settled("dismiss", checklist);
  assert.equal(dialog.open, false);
});

test("a card left to be signed is held to nothing: come back to, or its leaving stopped, it is answered again", async () => {
  const { layer, button, home, left, confirmations, wait, guard } = layered();
  void confirmations.call("vault.put", VAULT_PUT, "k1");
  home.say({ t: "ret", id: home.sent.at(-1)?.id, refusal: vectors.confirm.rejection });
  await settle();
  layer.take(fresh);
  wait(GUARD_MS);
  button("Sign").click();
  assert.equal(left.length, 1);

  // The page is still here: its loading was stopped, or the browser kept it and shows it again.
  // Signing again waits its guard anew, and so does cancelling.
  button("Sign").click();
  wait(GUARD_MS - 1);
  button("Sign").click();
  assert.equal(left.length, 1);
  wait(1);
  button("Sign").click();
  assert.equal(left.length, 2);
  guard.arm();
  button("Cancel").click();
  assert.equal(home.sent.some(({ op }) => op === "system.settle"), false);
  wait(GUARD_MS);
  cancels({ button, wait });
  assert.equal(home.sent.at(-1)?.args.verdict, "cancel");
});

test("a card that no longer waits is taken down, whatever its last word leaves out", () => {
  const { layer, dialog } = layered();
  for (const card of [ask, line]) {
    for (const state of ["settled", "withdrawn", "expired"]) {
      layer.take(card);
      assert.equal(dialog.open, true);
      layer.take({ ...card, state, verdicts: [], payload: undefined });
      assert.equal(dialog.open, false, `${card.kind} ${state}`);
    }
  }
});

test("a card a browser closes while it is still asked is shown again at once, and takes no approving click as it comes back", async () => {
  const { layer, dialog, button, home, document, wait } = layered();
  const settles = () => home.sent.filter(({ op }) => op === "system.settle").length;
  layer.take(line);
  layer.take(fresh);
  wait(GUARD_MS);
  // Escape, pressed again: the browser closes the dialog whatever the page said to its cancel.
  for (const shows of [2, 3, 4]) {
    dialog.close();
    await settle();
    assert.deepEqual([dialog.open, dialog.shows, document.activeElement], [true, shows, button("Deny")]);
    button("Allow once").click();
    assert.equal(settles(), 0);
    wait(GUARD_MS - 1);
  }
  wait(1);
  button("Allow once").click();
  assert.equal(settles(), 1);

  // Put over a notice, it is shown once more and no oftener, and with nothing asked any more it stays closed.
  layer.raise();
  await settle();
  assert.deepEqual([dialog.open, dialog.shows], [true, 5]);
  // It opened at its top, and closed by its browser or put over a notice it is where its reader was.
  assert.equal(dialog.scrollTop, 0);
  dialog.scrollTop = 120;
  dialog.dispatch("scroll");
  dialog.close();
  await settle();
  assert.deepEqual([dialog.shows, dialog.scrollTop], [6, 120]);
  dialog.scrollTop = 240;
  layer.raise();
  // What its browser scrolls it to a moment after it is shown is not where its reader is.
  dialog.scrollTop = 4060;
  dialog.dispatch("scroll");
  await settle();
  assert.deepEqual([dialog.shows, dialog.scrollTop], [7, 240]);
  layer.clear();
  await settle();
  assert.deepEqual([dialog.open, dialog.shows], [false, 7]);
});

test("a card longer than its window takes no approval before its end was before its person, and says so over its answers", async () => {
  const { layer, dialog, button, home, wait } = layered();
  const settles = () => home.sent.filter(({ op }) => op === "system.settle").map(({ args }) => args.verdict);
  [dialog.clientHeight, dialog.scrollHeight] = [400, 1200];
  layer.take(line);
  await settle();
  wait(GUARD_MS);
  assert.match(dialog.textContent, /More below\. Read to the end first\./);
  assert.equal(dialog.getAttribute("data-unread"), "");
  button("Allow once").click();
  assert.deepEqual(settles(), []);
  // Half way down is not its end.
  dialog.scrollTop = 500;
  dialog.dispatch("scroll");
  button("Allow once").click();
  assert.deepEqual(settles(), []);
  dialog.scrollTop = 800;
  dialog.dispatch("scroll");
  assert.doesNotMatch(dialog.textContent, /More below/);
  assert.equal(dialog.getAttribute("data-unread"), null);
  // Read once, it stays read wherever its person scrolls back to.
  dialog.scrollTop = 0;
  dialog.dispatch("scroll");
  button("Allow once").click();
  assert.deepEqual(settles(), ["allow_once"]);
});

test("a long card whose end comes before its person without scrolling is read, and what does not count yet says so to who cannot see it", async () => {
  const { layer, dialog, button, home, wait } = layered();
  const settles = () => home.sent.filter(({ op }) => op === "system.settle").length;
  [dialog.clientHeight, dialog.scrollHeight] = [400, 1200];
  layer.take(line);
  await settle();
  wait(GUARD_MS);
  // Dimmed is said to a screen reader too, by the sentence over the answers; what says no is not.
  const said = (label: string) => [button(label).getAttribute("aria-disabled"), button(label).getAttribute("aria-describedby")];
  assert.deepEqual([said("Allow once"), said("Always allow"), said("Deny")], [["true", "card-more"], ["true", "card-more"], [null, null]]);
  assert.equal(dialog.getAttribute("data-long"), "");
  // A press that does not count is answered by that sentence, said anew.
  const more = dialog.querySelectorAll("p").find((made) => made.getAttribute("id") === "card-more") as FakeElement;
  button("Allow once").click();
  assert.deepEqual([settles(), more.textContent], [0, ""]);
  await new Promise((resolve) => setTimeout(resolve));
  assert.equal(more.textContent, "More below. Read to the end first.");
  // The window grows, or the type shrinks: all of it is in view, and nothing scrolls. It is seen as time passes.
  dialog.scrollHeight = 400;
  layer.passes();
  assert.deepEqual([more.textContent, dialog.getAttribute("data-unread"), said("Allow once")], ["", null, [null, null]]);
  // The line for the word stays, so that no answer moved as the word went.
  assert.equal(dialog.getAttribute("data-long"), "");
  button("Allow once").click();
  assert.equal(settles(), 1);
});

test("what says no to a long card waits for no reading", async () => {
  const { layer, dialog, button, home, wait } = layered();
  [dialog.clientHeight, dialog.scrollHeight] = [400, 1200];
  layer.take(line);
  await settle();
  wait(GUARD_MS);
  assert.match(dialog.textContent, /More below/);
  button("Deny").click();
  assert.deepEqual(home.sent.filter(({ op }) => op === "system.settle").map(({ args }) => args.verdict), ["deny"]);
});

test("a card that offers this screen no answer is not asked: nobody is held at a card with no way out", () => {
  const { layer, dialog } = layered();
  layer.take({ ...line, verdicts: [] });
  assert.equal(dialog.open, false);
  layer.take(line);
  layer.take({ ...line, revision: 2, verdicts: [] });
  assert.equal(dialog.open, false);
});

test("a card that ends elsewhere as it is asked is said to have, with where and what is so still", async () => {
  const { layer, over, button, home, wait } = layered();
  const on = { kind: "device", name: "home-pc" } as const;
  const undone = "“tomas-pc” is still let in here.";
  for (const [ends, says] of [
    [{ state: "settled", verdict: "cancel", answered_on: on, undone }, `Cancelled on “home-pc”. ${undone}`],
    [{ state: "settled", verdict: "deny", answered_on: { kind: "chat", name: "Telegram “42”" } }, "Denied in Telegram “42”. It wasn’t done."],
    [{ state: "settled", verdict: "sign", answered_on: { kind: "browser", name: "https://home.example" } }, "Signed in a browser at https://home.example. Nothing more to do here."],
    [{ state: "settled", verdict: "allow_once" }, "Allowed once somewhere else. Nothing more to do here."],
    [{ state: "expired", undone }, `Too late to answer. ${undone}`],
    [{ state: "expired" }, "Too late to answer. Nothing was allowed."],
    [{ state: "withdrawn" }, "No longer asked."],
  ] as const) {
    layer.take(line);
    layer.take({ ...line, revision: 2, verdicts: [], ...ends });
    assert.equal(over.pop(), `${line.title}: ${says}`);
  }
  // Nothing is said of one that only waited, nor of one that was answered here.
  layer.take(line);
  layer.take(ask);
  layer.take({ ...ask, state: "expired", verdicts: [] });
  wait(GUARD_MS);
  button("Deny").click();
  layer.take({ ...line, revision: 2, state: "settled", verdict: "deny", verdicts: [], answered_on: on });
  home.say({ t: "ret", id: home.sent.at(-1)?.id, ...{ ok: { settled: {} } } });
  await settle();
  assert.deepEqual(over, []);
});

test("what its person asked for here is asked before whatever else is at work asks, however much that is", async () => {
  const { layer, dialog, home, confirmations } = layered("vault.put");
  const title = () => dialog.querySelectorAll("h2")[0]?.textContent;
  for (let nth = 0; nth < 40; nth++) layer.take({ ...line, card: `card_01a09fee-045d-770b-b745-a627920000${String(10 + nth)}`, title: `Flood ${nth}` });
  assert.equal(title(), "Flood 0");
  const asked = confirmations.call("vault.put", {});
  home.say({ t: "ret", id: home.sent.at(-1)?.id, ...{ refusal: { class: "confirmation_required", reason: "confirmation_required", message: "", stage: "fresh", card: fresh.card } } });
  await asked;
  layer.take(fresh);
  assert.equal(title(), fresh.title);
  layer.take({ ...fresh, state: "settled", verdict: "sign", verdicts: [], signing: undefined });
  assert.equal(title(), "Flood 0");
});

test("a card is set aside for later: it answers nothing, the next is asked, and all of them come back when they are taken up", async () => {
  const { layer, dialog, button, home, states, asides, wait, confirmations } = layered("vault.put");
  const settles = () => home.sent.filter(({ op }) => op === "system.settle").length;
  const [soon, late] = [Date.now() + 600_000, Date.now() + 7_200_000];
  const next = { ...fresh, deadline: late };
  layer.take({ ...line, deadline: soon });
  layer.take(next);
  // What is to be signed and was begun elsewhere starts set aside: here it is taken up, and asked in its turn.
  layer.resume();
  const title = () => dialog.querySelectorAll("h2")[0]?.textContent;
  // Later is the last answer of every card, a safe one, and waits as a no does: a press at once is not taken.
  assert.deepEqual([button("Later").getAttribute("class"), dialog.querySelectorAll("button").at(-1)?.textContent, title()], ["safe", "Later", line.title]);
  button("Later").click();
  assert.deepEqual([title(), asides.at(-1)], [line.title, [0, undefined]]);
  wait(GUARD_MS);
  button("Later").click();
  // The card is asked no more and the home hears nothing: it waits as before, and the next one is asked.
  assert.deepEqual([title(), dialog.open, layer.open, settles(), states.at(-1), asides.at(-1)], [next.title, true, true, 0, [true, 2], [1, soon]]);
  wait(GUARD_MS);
  button("Later").click();
  // With all of them set aside nothing is asked, they are still counted, and the soonest end of any is said.
  assert.deepEqual([dialog.open, layer.open, settles(), states.at(-1), asides.at(-1)], [false, false, 0, [false, 2], [2, soon]]);
  // One that comes anew is asked as it comes.
  const third = { ...line, card: CARD.replace(/.$/, "5"), title: "A third?" };
  layer.take(third);
  assert.deepEqual([title(), dialog.open, asides.at(-1)], [third.title, true, [2, soon]]);
  // One that is over meanwhile is set aside no more.
  layer.take({ ...line, deadline: soon, state: "expired" });
  assert.deepEqual([title(), asides.at(-1), states.at(-1)], [third.title, [1, late], [true, 2]]);
  wait(GUARD_MS);
  button("Deny").click();
  await settle();
  home.say({ t: "ret", id: home.sent.at(-1)?.id, ok: {} });
  await settle();
  assert.deepEqual([dialog.open, asides.at(-1), states.at(-1)], [false, [1, late], [false, 1]]);
  // A card for which a call of this tab's own comes to wait is set aside no more: it is asked at once, as what is this tab's to sign or to cancel, and has no Later.
  void confirmations.call("vault.put", VAULT_PUT, "k9");
  home.say({ t: "ret", id: home.sent.at(-1)?.id, refusal: { ...vectors.confirm.rejection, card: next.card } });
  await settle();
  assert.deepEqual([title(), dialog.open, asides.at(-1), dialog.querySelectorAll("button").map((made) => made.textContent)], [next.title, true, [0, undefined], ["Cancel", "Sign"]]);
  confirmations.forget(next.card);
  layer.anew(next.card);
  wait(GUARD_MS);
  button("Later").click();
  assert.deepEqual([dialog.open, asides.at(-1)], [false, [1, late]]);
  // Taken up again, what was set aside is asked, with its guard anew.
  layer.resume();
  assert.deepEqual([title(), dialog.open, asides.at(-1)], [next.title, true, [0, undefined]]);
  button("Cancel").click();
  assert.equal(settles(), 1);
});

test("only an answer closes a card, and Tab stays among its answers", () => {
  const { layer, dialog, document } = layered();
  layer.take(line);
  assert.equal(dialog.dispatch("cancel").defaultPrevented, true);
  const [deny, always, , later] = dialog.querySelectorAll("button") as [FakeElement, FakeElement, FakeElement, FakeElement];
  assert.equal(dialog.dispatch("keydown", { key: "Tab", shiftKey: true }).defaultPrevented, true);
  assert.equal(document.activeElement, later);
  dialog.dispatch("keydown", { key: "Tab", shiftKey: false });
  assert.equal(document.activeElement, deny);
  dialog.dispatch("keydown", { key: "Tab", shiftKey: false });
  assert.equal(document.activeElement, always);
  for (const at of [deny, later]) {
    assert.equal(dialog.dispatch("keydown", BACK_ON_LINUX).defaultPrevented, true);
    assert.equal(document.activeElement, at);
  }
  assert.equal(dialog.dispatch("keydown", { key: "Enter" }).defaultPrevented, false);
});

test("an approving answer takes no click for 400 ms, and a line is settled by the kernel itself", async () => {
  const { layer, dialog, button, home, states, wait } = layered();
  layer.take(line);
  const asked = () => home.sent.filter(({ t }) => t === "call");
  button("Allow once").click();
  wait(GUARD_MS - 1);
  button("Always allow").click();
  assert.deepEqual(asked(), []);

  wait(1);
  button("Allow once").click();
  button("Allow once").click();
  const [settle1, ...more] = asked();
  assert.deepEqual(more, []);
  assert.deepEqual([settle1?.op, settle1?.args], ["system.settle", { card: line.card, revision: 1, verdict: "allow_once" }]);
  assert.equal(typeof settle1?.idem, "string");

  home.say({ t: "ret", id: settle1?.id, ok: { settled: { card: line.card, revision: 1, verdict: "allow_once" } } });
  await settle();
  assert.equal(dialog.open, false);
  assert.deepEqual(states, [[true, 1], [false, 0]]);
});

test("a safe answer waits for its guard as every answer does, and a refusal is said in the home's own words", async () => {
  const { layer, dialog, button, home, wait } = layered();
  layer.take(line);
  button("Deny").click();
  wait(GUARD_MS - 1);
  button("Deny").click();
  assert.equal(home.sent.some(({ t }) => t === "call"), false);
  wait(1);
  button("Deny").click();
  const call = home.sent.at(-1) as Json;
  assert.deepEqual(call.args, { card: line.card, revision: 1, verdict: "deny" });
  home.say({ t: "ret", id: call.id, refusal: vectors.rejections[1].rejection });
  await settle();
  assert.equal(dialog.open, true);
  assert.equal(dialog.querySelectorAll("p")[1]?.textContent, "Someone changed this since you read it.");
  // It may be answered again.
  button("Deny").click();
  assert.equal(home.sent.filter(({ t }) => t === "call").length, 2);
});

test("cards are asked one at a time in the stream's order, and one that ended is no longer asked", () => {
  const { layer, dialog, states, wait, button, home } = layered();
  layer.take(line);
  layer.take(fresh);
  layer.resume();
  assert.equal(dialog.querySelectorAll("h2")[0]?.textContent, line.title);
  assert.deepEqual(states.at(-1), [true, 2]);

  // A card behind the one shown does not arm the one shown anew.
  wait(GUARD_MS);
  layer.take({ ...fresh, revision: 4 });
  button("Allow once").click();
  assert.equal(home.sent.at(-1)?.args.verdict, "allow_once");

  layer.take({ ...line, state: "withdrawn" });
  assert.equal(dialog.querySelectorAll("h2")[0]?.textContent, fresh.title);
  assert.deepEqual(states.at(-1), [true, 1]);
  for (const state of ["settled", "expired", "withdrawn"]) {
    layer.take(fresh);
    layer.take({ ...fresh, state });
    assert.equal(dialog.open, false, state);
  }
  layer.take(line);
  layer.clear();
  assert.deepEqual([dialog.open, states.at(-1)], [false, [false, 0]]);
});

test("the cards the catalog lets a home show are cards here, and what it refuses is none", () => {
  const shared = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/system_cards.json", import.meta.url), "utf8"));
  const kinds = new Set<string>();
  const waiting = new Set<string>();
  for (const { why, card } of shared.shown) {
    assert.deepEqual(readCard(card), card, why);
    kinds.add(card.kind);
    if (card.state === "open" || card.state === "left") waiting.add(card.kind);
    const { layer, dialog } = layered();
    layer.take(card);
    const waits = (card.state === "open" || card.state === "left") && card.verdicts.length > 0;
    // One to sign that no call of this tab waits for is counted, and asked once it is taken up.
    assert.equal(dialog.open, waits && !card.verdicts.includes("sign"), why);
    layer.resume();
    assert.equal(dialog.open, waits, why);
  }
  assert.deepEqual([...kinds].sort(), ["ask", "fresh_confirmation", "line", "news"]);
  assert.deepEqual([...waiting].sort(), [...kinds].sort());
  assert.ok(shared.refused.length > 0);
  assert.ok(shared.unshown.length > 0);
  for (const { why, card } of [...shared.refused, ...shared.unshown]) assert.equal(readCard(card), undefined, why);
});

test("what a file is written with is held to the limits that every receiver of a card has", () => {
  const { limits, bounds, shown } = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/system_cards.json", import.meta.url), "utf8"));
  assert.deepEqual(MOST, limits);
  for (const { why, parts, each, beside, fits } of bounds) {
    const writes = { parts: Array(parts).fill({ is: "new", text: each[0].repeat(each[1]) }), ...(beside === undefined ? {} : { beside: "a".repeat(beside) }) };
    assert.equal(readCard({ ...shown[0].card, writes }) !== undefined, fits, why);
  }
});

test("a card that is over leaves nothing that it said in the page", () => {
  const text = "a word for nobody else";
  const file = { ...line, title: "Write a file", line: "storage", writes: { parts: [written("new", lines(40)), written("gone", text)], beside: text } };
  const over: ((layer: SystemLayer) => void)[] = [(layer) => layer.take({ ...file, revision: 2, state: "settled", verdict: "deny", verdicts: [], writes: undefined }), (layer) => layer.clear()];
  for (const ends of over) {
    const { layer, dialog, button } = layered();
    layer.take(file);
    button("Show what is written (31 more lines)").click();
    for (const said of [text, ...line.facts.map(({ value }) => value)]) assert.ok(dialog.textContent.includes(said), said);
    ends(layer);
    assert.equal(dialog.open, false);
    assert.equal(dialog.textContent, "");
    assert.deepEqual(dialog.elements.map((left) => left.getAttribute("class")), ["notice"]);
    // Nor is it there as the next is asked.
    layer.take({ ...line, card: "card_01a09fee-045c-770b-b745-a62792bb8798" });
    assert.equal(dialog.open, true);
    assert.ok(!dialog.textContent.includes(text) && !dialog.textContent.includes("line 1"));
  }
});

test("a line that is asked each time offers no answer that would stand, and is answered as any line is", async () => {
  const shared = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/system_cards.json", import.meta.url), "utf8"));
  const [each, ...others] = (shared.shown as { card: Card }[]).map(({ card }) => card).filter((card) => card.line === "operation");
  assert.ok(each);
  assert.deepEqual([each.kind, each.state, each.verdicts, others], ["line", "open", ["deny", "allow_once"], []]);
  const { layer, dialog, button, home, wait } = layered();
  layer.take(each);
  // It is a line like any other: what it leaves out is the one answer.
  assert.equal(dialog.getAttribute("class"), "system line");
  assert.deepEqual(dialog.querySelectorAll("button").map((made) => made.textContent), ["Deny", "Allow once", "Later"]);
  wait(GUARD_MS);
  button("Allow once").click();
  const call = home.sent.at(-1) as Json;
  assert.deepEqual([call.op, call.args], ["system.settle", { card: each.card, revision: each.revision, verdict: "allow_once" }]);
  home.say({ t: "ret", id: call.id, ok: { settled: {} } });
  await settle();
  // What the same is asked again for is another card, with the same two answers: nothing of the first is kept.
  layer.take({ ...each, card: line.card });
  assert.deepEqual(dialog.querySelectorAll("button").map((made) => made.textContent), ["Deny", "Allow once", "Later"]);
});

test("what is no card is not shown", () => {
  const { layer, dialog } = layered();
  for (const item of [
    null,
    "card",
    { ...line, verdicts: ["approve"] },
    { ...line, facts: [{ label: "To", value: 7, untrusted: false }] },
    { ...line, title: { html: "<b>" } },
    { ...line, kind: "notice" },
    { ...line, kind: "constructor", verdicts: [] },
    // A card is named by a card's id, and by nothing every object has.
    { ...line, card: "toString" },
    { ...line, card: "__proto__" },
    { ...line, card: "card_1" },
    { ...line, card: line.card.replace("-b745-", "-c745-") },
    { ...line, card: 7 },
    { ...line, title: "" },
    { ...line, payload: { html: "<b>" } },
    // A kind is answered what its own row says, and nothing of another's.
    { ...line, verdicts: ["deny", "sign"], signing: "x" },
    { ...line, kind: "ask", verdicts: ["cancel"] },
    { ...fresh, verdicts: ["cancel", "sign", "approve"] },
    { ...checklist, verdicts: ["dismiss", "allow_once"] },
    // An ask shows what would be done.
    { ...ask, payload: undefined },
    { ...ask, payload: "" },
    { ...fresh, signing: undefined },
    { ...fresh, signing: "" },
    { ...line, signing: "x" },
  ]) {
    layer.take(item);
    assert.equal(readCard(item), undefined);
  }
  assert.equal(dialog.open, false);
});

test("a name every object has is no card of this tab's: nothing is held, signed or settled under one", async () => {
  const { home, store, confirmations } = layered();
  void confirmations.call("vault.put", VAULT_PUT, "k1");
  home.say({ t: "ret", id: home.sent.at(-1)?.id, refusal: vectors.confirm.rejection });
  await settle();
  assert.equal(keeps(store, CARD), true);
  const sent = home.sent.length;
  const none = ["toString", "constructor", "__proto__", "hasOwnProperty", "valueOf", "", "card_1", CARD.replace("-b745-", "-0745-"), CARD.replace("-b745-", "-c745-")];
  const refused = async () => {
    for (const name of none) {
      assert.deepEqual(await confirmations.signed(name, 1, "c2lnbmVk"), { outcome: { refusal: elsewhere() } }, name);
    }
    assert.equal(home.sent.length, sent);
  };
  await refused();

  // Nor is one a call the tab's storage was made to hold under such a name.
  const kept = JSON.stringify({ op: "channel.create", args: {}, idem: "k2", session_id: SESSION });
  store.setItem("cyfr.waiting", `{${none.map((name) => `${JSON.stringify(name)}:${kept}`).join(",")}}`);
  await refused();
  // And storage that holds no calls at all holds none.
  for (const held of ['"card"', "7", "[]", "null", "{"]) {
    store.setItem("cyfr.waiting", held);
    assert.deepEqual(await confirmations.signed(CARD, 3, "c2lnbmVk"), { outcome: { refusal: elsewhere() } }, held);
  }
  assert.equal(home.sent.length, sent);
});

test("a tab whose storage cannot be read holds no call and was left for nothing", async () => {
  const { home, store, confirmations } = layered();
  void confirmations.call("vault.put", VAULT_PUT, "k1");
  home.say({ t: "ret", id: home.sent.at(-1)?.id, refusal: vectors.confirm.rejection });
  await settle();
  store.setItem("cyfr.handoff", JSON.stringify({ kind: "confirm", card: CARD, revision: 3 }));
  assert.equal(keeps(store, CARD), true);
  const sent = home.sent.length;
  store.getItem = () => {
    throw new DOMException("The operation is insecure.", "SecurityError");
  };
  assert.equal(confirmations.returned(), undefined);
  assert.deepEqual(await confirmations.signed(CARD, 3, "c2lnbmVk"), { outcome: { refusal: elsewhere() } });
  assert.equal(home.sent.length, sent);
});

test("what the tab's storage holds under a card that is no call is not signed for: no signature is spent on it", async () => {
  const { home, store, confirmations } = layered();
  const sent = home.sent.length;
  const call = { op: "vault.put", args: VAULT_PUT, idem: "k1", session_id: SESSION };
  const none: unknown[] = [null, 7, {}, "vault.put", [], [call], true];
  // A call that says no session it was made in, or anything else than a time or a title beside it.
  none.push({ op: call.op, args: call.args, idem: call.idem }, { ...call, session_id: 7 }, { ...call, deadline: "soon" }, { ...call, deadline: 1.5 }, { ...call, title: 7 });
  // A call with a part missing, or of another kind than a call's.
  none.push({ op: call.op, args: call.args }, { op: call.op, idem: call.idem }, { args: call.args, idem: call.idem });
  none.push({ ...call, op: 7 }, { ...call, idem: null }, { ...call, args: null }, { ...call, args: [] }, { ...call, args: "{}" });
  // A call nobody could name or key, and one too large to be made again.
  none.push({ ...call, op: "" }, { ...call, idem: "" }, { ...call, idem: "k".repeat(129) }, { ...call, idem: "k\tk" }, { ...call, idem: "cl\u00e9" });
  // A key with a space in it, and a name that is no operation's: one word, a blank, a capital, three words, more than a name spans.
  none.push({ ...call, idem: "k 1" }, { ...call, idem: " " });
  for (const op of ["nothing", " ", "Vault.put", "a.b.c", `vault.${"p".repeat(59)}`, "vault.", ".put", "vault.9put", "vault.put\n", "v\u00e4ult.put"]) none.push({ ...call, op });
  // What the home's door for a call takes of its arguments, which are its whole body: more than a frame of the socket does.
  const MOST = 1024 * 1024;
  none.push({ ...call, args: { entry: "e".repeat(MOST) } });
  const most = (size: number) => ({ ...call, args: { entry: "e".repeat(size) } });
  const written = ({ args }: { args: object }) => JSON.stringify(args).length;
  // One byte past what the door takes is too large, and what it takes is not.
  const room = MOST - written(most(0));
  assert.equal(written(most(room)), MOST);
  none.push(most(room + 1));
  for (const kept of none) {
    store.setItem("cyfr.waiting", JSON.stringify({ [CARD]: kept }));
    assert.deepEqual(await confirmations.signed(CARD, 3, "c2lnbmVk"), { outcome: { refusal: elsewhere() } }, JSON.stringify(kept));
  }
  assert.equal(home.sent.length, sent);
  // The call whole is held, and nothing else was in its way: the longest key, and the most the door takes.
  for (const kept of [{ ...call, idem: "k".repeat(128) }, { ...call, idem: "!~" }, { ...call, op: `vault.${"p".repeat(58)}` }, { ...call, op: "a1_b.c_2" }, most(room)]) {
    store.setItem("cyfr.waiting", JSON.stringify({ [CARD]: kept }));
    assert.equal(keeps(store, CARD), true);
  }
  store.setItem("cyfr.waiting", JSON.stringify({ [CARD]: call }));
  assert.equal(keeps(store, CARD), true);
  void confirmations.signed(CARD, 3, "c2lnbmVk");
  const settled = home.sent.at(-1) as Json;
  assert.deepEqual([home.sent.length, settled.op], [sent + 1, "system.settle"]);
});

test("a change is signed on the account's pages, settled, and made again to the letter", async () => {
  const { layer, button, home, store, left, confirmations, wait } = layered("vault.put");
  const [, first, repeated] = vectors.calls as [Json, Json, Json];
  const asked = JSON.parse(first.frame);

  // The call is answered with a card, and kept by it.
  const answer = confirmations.call(asked.op, asked.args, asked.idem);
  const call = home.sent.at(-1) as Json;
  assert.deepEqual({ ...call, id: asked.id }, asked);
  home.say({ t: "ret", id: call.id, refusal: vectors.confirm.rejection });
  assert.deepEqual(await answer, { refusal: vectors.confirm.rejection });

  // Its card comes by the stream. Signing leaves for the account's pages with what they sign.
  layer.take(fresh);
  button("Sign").click();
  assert.deepEqual(left, []);
  wait(GUARD_MS);
  button("Sign").click();
  assert.deepEqual(left, ["https://accounts.example/account/sign#eyJwdXJwb3NlIjoiY29uZmlybSJ9"]);
  assert.equal(home.sent.filter(({ op }) => op === "system.settle").length, 0);

  // Back from them, in a page that remembers only what the tab kept.
  const { sync, home: later } = wiredWithMalformedCalls("vault.put");
  sync.start();
  later.greet();
  const back = new Confirmations(sync, store, "https://accounts.example", () => {}, () => {});
  back.session(SESSION);
  assert.deepEqual(back.returned(), { kind: "confirm", card: CARD, revision: 3 });
  assert.equal(back.returned(), undefined);
  const done = back.signed(CARD, 3, "c2lnbmVk");
  const settled = later.sent.at(-1) as Json;
  assert.deepEqual([settled.op, settled.args], ["system.settle", { card: CARD, revision: 3, verdict: "sign", signed: "c2lnbmVk" }]);
  later.say({ t: "ret", id: settled.id, ok: { settled: { card: CARD, revision: 3, verdict: "sign" } } });
  await settle();

  // The call made again is the vector's, byte for byte but for its number.
  const again = later.sent.at(-1) as Json;
  assert.equal(JSON.stringify({ ...again, id: repeated.id }), repeated.frame);
  later.say({ t: "ret", id: again.id, ok: { stored: { entry: "e", revision: 1 } } });
  assert.deepEqual(await done, { asked: { op: asked.op, args: asked.args, idem: asked.idem }, title: fresh.title, outcome: { ok: { stored: { entry: "e", revision: 1 } } } });

  // It is made once: signed again, nothing waits for the card, and nothing is sent.
  assert.deepEqual(await back.signed(CARD, 3, "c2lnbmVk"), { outcome: { refusal: elsewhere() } });
  assert.equal(later.sent.filter(({ t }) => t === "call").length, 2);
});

test("a card nobody was watching still waits, and is answered as an open one", async () => {
  const { layer, dialog, button, home, states, wait } = layered();
  layer.take(line);
  assert.equal(dialog.textContent.includes("Asked at"), false);
  // It says when it was asked: its person was not there.
  const asked_at = Date.UTC(2026, 11, 30, 8);
  layer.take({ ...line, revision: 2, state: "left", asked_at });
  assert.deepEqual(dialog.querySelectorAll("dl")[0]?.elements.slice(-2).map((made) => made.textContent), ["Asked at", new Date(asked_at).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "short" })]);
  assert.equal(readCard({ ...line, asked_at: "noon" }), undefined);
  assert.equal(dialog.open, true);
  assert.deepEqual(states.at(-1), [true, 1]);
  wait(GUARD_MS);
  button("Allow once").click();
  const call = home.sent.at(-1) as Json;
  assert.deepEqual(call.args, { card: line.card, revision: 2, verdict: "allow_once" });
  home.say({ t: "ret", id: call.id, ok: {} });
  await settle();
  assert.equal(dialog.open, false);
});

test("a card that moved or was out of sight makes its approving answers wait anew", () => {
  const { layer, button, home, wait, guard } = layered();
  const asked = () => home.sent.filter(({ t }) => t === "call").length;
  layer.take(line);
  wait(GUARD_MS);
  guard.arm();
  button("Allow once").click();
  wait(GUARD_MS - 1);
  button("Allow once").click();
  assert.equal(asked(), 0);
  wait(1);
  button("Allow once").click();
  assert.equal(asked(), 1);
});

test("an answer is pressed by a pointer that went down on it once it was armed and came up on it, and by no other", () => {
  const { layer, button, home, wait, hand } = layered();
  const asked = () => home.sent.filter(({ t }) => t === "call").map(({ args }) => args.verdict);
  layer.take(line);
  // A button that went down before the card was armed gives nothing when it comes up after, on the safe answer either.
  wait(100);
  hand.down(button("Allow once"));
  hand.down(button("Deny"), 2);
  wait(GUARD_MS);
  hand.up(button("Allow once"));
  hand.up(button("Deny"), 2);
  assert.deepEqual(asked(), []);
  // One that went down on another answer and came up here is no click of any browser's, and stands in the way of nothing.
  hand.down(button("Deny"));
  hand.off(button("Allow once"));
  hand.down(button("Allow once"));
  hand.up(button("Allow once"));
  assert.deepEqual(asked(), ["allow_once"]);
});

test("there is one press at a time: whatever else goes down in between ends it, and what comes up then presses nothing", () => {
  const { layer, button, home, wait, hand } = layered();
  const asked = () => home.sent.filter(({ t }) => t === "call").map(({ args }) => args.verdict);
  layer.take(line);
  // Enter is down, and the mouse goes down inside the guard. Enter coming up does not make the mouse's press a new one.
  hand.enter(button("Deny"));
  wait(100);
  hand.down(button("Allow once"));
  hand.release(button("Deny"), "Enter");
  wait(GUARD_MS);
  hand.up(button("Allow once"));
  assert.deepEqual(asked(), []);
  // Once armed: a second finger, a finger that is taken away, a key. Each ends the press that was there, and is none itself.
  const between: [goes: () => unknown, comes: () => unknown][] = [
    [() => hand.down(button("Deny"), 7), () => hand.up(button("Deny"), 7)],
    [() => (hand.down(button("Deny"), 7), hand.off(button("Deny"), 7, "pointercancel")), () => {}],
    [() => hand.enter(button("Deny")), () => hand.release(button("Deny"), "Enter")],
    [() => hand.space(button("Deny")), () => hand.release(button("Deny"), " ")],
  ];
  for (const [goes, comes] of between) {
    hand.down(button("Allow once"));
    goes();
    hand.up(button("Allow once"));
    comes();
    assert.deepEqual(asked(), []);
  }
  // The two Enter keys are two keys. One that went down too soon is not let go by the other, in either order.
  layer.take({ ...line, revision: 2 });
  hand.enter(button("Allow once"));
  wait(GUARD_MS);
  hand.enter(button("Allow once"), false, button("Allow once"), "NumpadEnter");
  hand.release(button("Allow once"), "Enter");
  hand.release(button("Allow once"), "Enter", "NumpadEnter");
  hand.enter(button("Allow once"));
  hand.enter(button("Allow once"), false, button("Allow once"), "NumpadEnter");
  hand.release(button("Allow once"), "Enter", "NumpadEnter");
  hand.release(button("Allow once"), "Enter");
  assert.deepEqual(asked(), []);
  // With everything let go, one press of either answers.
  hand.enter(button("Allow once"), false, button("Allow once"), "NumpadEnter");
  hand.release(button("Allow once"), "Enter", "NumpadEnter");
  assert.deepEqual(asked(), ["allow_once"]);
});

test("the middle button answers no card, and a touch that is over leaves nothing in the way", () => {
  const { layer, dialog, button, home, wait, hand } = layered();
  const asked = () => home.sent.filter(({ t }) => t === "call").map(({ args }) => args.verdict);
  layer.take(line);
  wait(GUARD_MS);
  hand.down(button("Allow once"), 1, 1);
  assert.equal(hand.up(button("Allow once"), 1, 1).defaultPrevented, false);
  assert.deepEqual(asked(), []);
  // Fingers on what is no control, each a new one, and then a finger on an answer.
  const title = dialog.querySelectorAll("h2")[0] as FakeElement;
  for (let finger = 10; finger < 15; finger++) {
    hand.down(title, finger);
    hand.off(title, finger);
  }
  hand.down(button("Deny"), 15);
  hand.up(button("Deny"), 15);
  assert.deepEqual(asked(), ["deny"]);
});

test("Enter answers as it comes up, where it went down once the card was armed, and a key that is held answers nothing", async () => {
  const { layer, button, home, wait, hand } = layered();
  const asked = () => home.sent.filter(({ t }) => t === "call");
  layer.take(line);
  layer.take(ask);
  // Enter was down before the card came, on what the card covers: it repeats on the safe answer, which has the focus.
  hand.enter(button("Deny"), true);
  hand.enter(button("Deny"), true);
  hand.release(button("Deny"), "Enter");
  assert.deepEqual(asked(), []);
  // Pressed inside the guard it answers nothing as it comes up after.
  hand.enter(button("Deny"));
  wait(GUARD_MS);
  hand.release(button("Deny"), "Enter");
  assert.deepEqual(asked(), []);
  // Pressed once armed, it answers nothing while it is down, nothing once it repeated, and once as it comes up clean.
  assert.equal(hand.enter(button("Deny")).defaultPrevented, true);
  assert.deepEqual(asked(), []);
  hand.enter(button("Deny"), true);
  hand.release(button("Deny"), "Enter");
  assert.deepEqual(asked(), []);
  hand.enter(button("Deny"));
  assert.deepEqual(asked(), []);
  hand.release(button("Deny"), "Enter");
  assert.deepEqual(asked().map(({ args }) => [args.card, args.verdict]), [[line.card, "deny"]]);
  home.say({ t: "ret", id: asked()[0]?.id, ok: {} });
  await settle();

  // Down on one card and up on the next, it answers neither. Nor does one that something was put over meanwhile.
  wait(GUARD_MS);
  hand.enter(button("Allow once"));
  layer.take({ ...ask, revision: 2 });
  hand.release(button("Allow once"), "Enter");
  wait(GUARD_MS);
  hand.enter(button("Allow once"));
  layer.raise();
  wait(GUARD_MS);
  hand.release(button("Allow once"), "Enter");
  assert.equal(asked().length, 1);

  // Space presses as it comes up, and never once it repeated.
  hand.space(button("Allow once"));
  hand.space(button("Allow once"), true);
  hand.release(button("Allow once"), " ");
  assert.equal(asked().length, 1);
  hand.space(button("Allow once"));
  hand.release(button("Allow once"), " ");
  assert.deepEqual(asked().map(({ args }) => [args.card, args.verdict]), [[line.card, "deny"], [ask.card, "allow_once"]]);
});

test("a press that something came over, or that the window lost the focus under, answers nothing", () => {
  const { layer, button, home, wait, hand, window, guard } = layered();
  const asked = () => home.sent.filter(({ t }) => t === "call").length;
  /** The window is without the focus for `ms`, or has it, and the guard looks as often as it does. */
  const stands = (ms: number, away: boolean) => {
    window.away = away;
    for (let stood = 0; stood < ms; stood += GUARD_MS / 8) {
      window.look();
      wait(GUARD_MS / 8);
    }
  };
  layer.take(line);
  wait(GUARD_MS);
  hand.down(button("Allow once"));
  guard.arm();
  wait(GUARD_MS);
  hand.up(button("Allow once"));
  assert.equal(asked(), 0);

  // A window over this one takes the focus for a long while and gives it back: a press on its way to that window is none here.
  stands(10 * GUARD_MS, true);
  window.away = false;
  hand.down(button("Allow once"));
  hand.up(button("Allow once"));
  assert.equal(asked(), 0);
  // Nor is a press that went down while the other window had the focus and came up long after it was back.
  stands(GUARD_MS, true);
  hand.down(button("Allow once"));
  stands(2 * GUARD_MS, false);
  hand.up(button("Allow once"));
  assert.equal(asked(), 0);
  // It waits anew from when its window came back, and is answered then.
  stands(GUARD_MS, true);
  stands(GUARD_MS - GUARD_MS / 8, false);
  button("Allow once").click();
  assert.equal(asked(), 0);
  stands(GUARD_MS / 4, false);
  button("Allow once").click();
  assert.equal(asked(), 1);
});

test("a window that takes the focus for a moment, between two looks of the guard, is heard of by the page all the same", () => {
  const { layer, button, home, wait, hand, window } = layered();
  const asked = () => home.sent.filter(({ t }) => t === "call").length;
  layer.take(line);
  wait(GUARD_MS);
  // Gone for three milliseconds: the page is told as it goes, and sees that its window is without the focus.
  window.away = true;
  window.blur();
  wait(3);
  window.away = false;
  window.focus();
  hand.down(button("Allow once"));
  hand.up(button("Allow once"));
  assert.equal(asked(), 0);
  // Gone long enough to be seen with another window, and back before the guard looked again.
  wait(GUARD_MS);
  window.away = true;
  window.blur();
  window.soon();
  wait(18);
  window.away = false;
  window.focus();
  wait(GUARD_MS - 1);
  hand.down(button("Allow once"));
  hand.up(button("Allow once"));
  assert.equal(asked(), 0);
  wait(1);
  hand.down(button("Allow once"));
  hand.up(button("Allow once"));
  assert.equal(asked(), 1);
});

test("nothing is kept of what was ended: no order of keys, buttons and windows makes a press of what was none", () => {
  const { layer, dialog, button, home, wait, hand, window } = layered();
  const asked = () => home.sent.filter(({ t }) => t === "call").map(({ args }) => args.verdict);
  /** Another window has the focus for a moment, and the card has stood again since. */
  const switched = () => {
    window.away = true;
    window.blur();
    window.away = false;
    window.focus();
    wait(GUARD_MS);
  };
  layer.take(line);
  // The mouse goes down too soon. Enter goes down once the card is armed, and repeats. Whichever comes up first, nothing is answered.
  for (const first of ["key", "mouse"]) {
    layer.take({ ...line, revision: first === "key" ? 2 : 3 });
    hand.down(button("Allow once"));
    wait(GUARD_MS);
    hand.enter(button("Allow once"));
    hand.enter(button("Allow once"), true);
    if (first === "key") hand.release(button("Allow once"), "Enter");
    hand.up(button("Allow once"));
    if (first === "mouse") hand.release(button("Allow once"), "Enter");
    assert.deepEqual(asked(), []);
  }
  // A button held through two windows and let go long after presses nothing.
  hand.down(button("Allow once"));
  switched();
  switched();
  hand.up(button("Allow once"));
  assert.deepEqual(asked(), []);
  // Space goes down on an answer and comes up on something else: it is let go there, and the mouse and Enter press as ever after.
  hand.space(button("Deny"));
  hand.release(dialog.querySelectorAll("h2")[0] as FakeElement, " ");
  hand.down(button("Allow once"));
  hand.up(button("Allow once"));
  assert.deepEqual(asked(), ["allow_once"]);
});

/** A card that stands, a list to choose from and some words beside it, and the ways its person presses its answer. */
function besideList() {
  const its = layered();
  const { layer, button, home, hand, page, document } = its;
  const [list, words] = ["select", "p"].map((tag) => document.createElement(tag)) as [FakeElement, FakeElement];
  layer.take(line);
  const answer = button("Allow once");
  /** The mouse goes down on the answer and comes up, where the browser says so of its pointer too, or of the mouse alone. */
  const answers = (isTold = true) => {
    if (isTold) hand.down(answer);
    else hand.moves(answer, 1);
    hand.mouse(answer);
    hand.up(answer);
  };
  const opens = () => (hand.moves(list), hand.down(list), hand.mouse(list));
  return { ...its, page, list, words, answer, answers, opens, asked: () => home.sent.filter(({ t }) => t === "call").length };
}

test("the press after a list that the system showed is a press, whatever the browser says of how that one ended", () => {
  const ways: [string, (its: ReturnType<typeof besideList>) => void][] = [
    ["nobody hears that the pointer came up, and it goes down again", ({ opens, answers }) => (opens(), answers())],
    ["WebKit: it moves with nothing held, and then the mouse alone goes down", ({ opens, answers, hand, words }) => (opens(), hand.moves(words), answers(false))],
    ["the same, where it did not move in between", ({ opens, answers }) => (opens(), answers(false))],
    ["the same, after a list in the application's frame, of which nothing was heard here", ({ answers, hand, words }) => (hand.moves(words), answers(false))],
    ["it comes up in the page", ({ opens, answers, hand, list }) => (opens(), hand.off(list), answers())],
    ["a menu that the second button opened, over anything", ({ answers, hand, words }) => (hand.down(words, 1, 2), hand.mouse(words, 2), answers())],
    ["a key, once the list has closed", ({ opens, hand, words, answer }) => (opens(), hand.moves(words), hand.enter(answer), hand.release(answer, "Enter"))],
    ["a finger, once the list has closed", ({ opens, hand, words, answer }) => (opens(), hand.moves(words), hand.down(answer, 10), hand.up(answer, 10))],
  ];
  for (const [how, does] of ways) {
    const its = besideList();
    its.wait(GUARD_MS);
    does(its);
    assert.equal(its.asked(), 1, how);
  }
});

test("a mouse that its browser tells of without a pointer is held back as any press is", () => {
  const { hand, guard, document, page, wait, list, words, answer, answers, asked } = besideList();
  hand.moves(words);
  hand.moves(answer, 1);
  hand.mouse(answer);
  wait(GUARD_MS);
  hand.up(answer);
  assert.equal(asked(), 0, "it began before the card could be answered");
  for (const [what, holds, lets] of [
    ["a finger on the list", () => hand.down(list, 10), () => hand.off(list, 10)],
    ["a finger on the answer", () => hand.down(answer, 10), () => hand.off(answer, 10)],
    ["Enter on the answer", () => hand.enter(answer), () => hand.release(answer, "Enter")],
  ] as [string, () => void, () => void][])
    for (const isTold of [true, false]) {
      holds();
      answers(isTold);
      lets();
      answer.dispatch("click", { pointerId: 10, detail: 1 });
      assert.equal(asked(), 0, `${what} is held: two things at once are no press`);
    }
  // The browser says of the mouse what a finger did, once that is up: it is the finger's press, and the only one.
  hand.down(list, 10);
  hand.off(list, 10);
  hand.mouse(answer);
  hand.up(answer);
  assert.equal(asked(), 0);
  // A second button beside the first.
  hand.down(answer);
  hand.mouse(answer);
  page.dispatch("mousedown", { target: answer, button: 2, buttons: 3 });
  hand.up(answer);
  assert.equal(asked(), 0);
  // The mouse goes down while a finger is held, and the finger comes up first.
  hand.down(answer, 10);
  hand.moves(answer, 1);
  hand.mouse(answer);
  hand.up(answer, 10);
  hand.up(answer);
  assert.equal(asked(), 0);
  // The middle button follows a link, and not where it goes down beside the left one.
  let followed = 0;
  const link = guard.on(document.createElement("a") as unknown as HTMLElement, () => void followed++, "nothing") as unknown as FakeElement;
  const middle = (isBeside: boolean) => {
    if (isBeside) (hand.down(link), hand.mouse(link));
    else hand.down(link, 1, 1);
    hand.mouse(link, 1, isBeside ? 5 : 4);
    hand.up(link, 1, 1);
    return followed;
  };
  assert.deepEqual([middle(true), middle(false)], [0, 1]);
  answers(false);
  assert.equal(asked(), 1, "and alone it is one");
});

test("a pointer's click is the press of the pointer that came up, by the button that went down, and of no other that is there", () => {
  const { layer, button, home, wait, hand, page, window } = layered();
  const asked = () => home.sent.filter(({ t }) => t === "call").map(({ args }) => args.verdict);
  layer.take(line);
  // The mouse goes down too soon, and Enter ends its press once the card is armed. A finger goes down on the same answer and stays. The mouse comes up: its click is no press, the finger's being there or not.
  hand.down(button("Allow once"));
  wait(GUARD_MS);
  hand.enter(button("Allow once"));
  hand.release(button("Allow once"), "Enter");
  hand.down(button("Allow once"), 10);
  hand.up(button("Allow once"));
  assert.deepEqual(asked(), []);
  hand.off(button("Allow once"), 10, "pointercancel");
  // A mouse's second button, in either order, and whichever comes up first: the left one's click is no press.
  hand.down(button("Allow once"), 1, 1);
  page.dispatch("mousedown", { target: button("Allow once"), button: 0 });
  button("Allow once").dispatch("click", { pointerId: 1, detail: 1 });
  hand.off(button("Allow once"), 1);
  hand.down(button("Allow once"));
  page.dispatch("mousedown", { target: button("Allow once"), button: 0 });
  page.dispatch("mousedown", { target: button("Allow once"), button: 1 });
  hand.up(button("Allow once"));
  assert.deepEqual(asked(), []);
  // Enter or Space held while Tab takes the focus to the next answer and back chooses nothing as it comes up.
  for (const key of ["Enter", " "] as const) {
    if (key === "Enter") hand.enter(button("Allow once"));
    else hand.space(button("Allow once"));
    for (const shiftKey of [false, true]) page.dispatch("keydown", { target: button("Allow once"), key: "Tab", code: "Tab", shiftKey });
    hand.release(button("Allow once"), key);
  }
  assert.deepEqual(asked(), []);
  // A key held while the focus goes to the application's frame and back chooses nothing: it may have come up there.
  hand.enter(button("Allow once"));
  window.blur();
  window.focus();
  hand.release(button("Allow once"), "Enter");
  assert.deepEqual(asked(), []);
  // A button held while a script of the application moves the focus to its frame and back, with the window never without it, is a press as ever.
  hand.down(button("Allow once"));
  window.blur();
  window.soon();
  window.focus();
  hand.up(button("Allow once"));
  assert.deepEqual(asked(), ["allow_once"]);
});

test("a key whose coming up is never told costs the one press after it, and stands in the way of nothing more", () => {
  const { layer, button, home, wait, hand } = layered();
  const asked = () => home.sent.filter(({ t }) => t === "call").map(({ args }) => args.verdict);
  layer.take(line);
  wait(GUARD_MS);
  hand.enter(button("Always allow"));
  hand.down(button("Allow once"));
  hand.up(button("Allow once"));
  assert.deepEqual(asked(), []);
  hand.enter(button("Deny"));
  hand.release(button("Deny"), "Enter");
  assert.deepEqual(asked(), ["deny"]);
});

test("a key that goes down while the command key is held is no press, and costs no press after it", () => {
  const { layer, button, home, wait, hand } = layered();
  const asked = () => home.sent.filter(({ t }) => t === "call").map(({ args }) => args.verdict);
  layer.take(line);
  wait(GUARD_MS);
  // Its browser clicks nothing for it, and it presses nothing where it is told to come up.
  const went = hand.enter(button("Always allow"), false, button("Always allow"), "Enter", true);
  hand.release(button("Always allow"), "Enter");
  assert.deepEqual([went.defaultPrevented, asked()], [true, []]);
  // Where it is never told to come up, as a Mac does with that key held, the press after it is whole.
  hand.enter(button("Always allow"), false, button("Always allow"), "Enter", true);
  hand.down(button("Deny"));
  hand.up(button("Deny"));
  assert.deepEqual(asked(), ["deny"]);
});

test("a card with no safe answer has none of its answers under the focus", () => {
  const { layer, dialog, button, store, document } = layered();
  const approving: Card = { ...line, verdicts: ["allow_once"] };
  // A card that can be set aside has that under the focus.
  layer.take(approving);
  assert.equal(document.activeElement, button("Later"));
  layer.take({ ...approving, state: "withdrawn" });
  // One whose call waits in this tab cannot be: the dialog itself has the focus, and Enter approves nothing.
  store.setItem("cyfr.waiting", JSON.stringify({ [line.card]: { op: "share.create", args: {}, idem: "k1", session_id: SESSION } }));
  layer.take({ ...approving, revision: 2 });
  assert.deepEqual([dialog.querySelectorAll("button").map((made) => made.textContent), document.activeElement === dialog], [["Allow once"], true]);
});

test("the page losing the focus and having it back at once, with its window never without it, keeps nobody from answering", () => {
  const { layer, button, home, wait, hand, window } = layered();
  layer.take(line);
  wait(GUARD_MS);
  // A script of the application takes the focus for its frame and hands it back, again and again.
  for (let flips = 0; flips < 20; flips++) {
    window.blur();
    window.soon();
    window.focus();
    window.look();
    wait(20);
  }
  hand.down(button("Deny"));
  hand.up(button("Deny"));
  assert.deepEqual(home.sent.filter(({ t }) => t === "call").map(({ args }) => args.verdict), ["deny"]);
});

test("a key or a button whose coming up was never heard stands in nobody's way, and presses nothing if it comes up after all", () => {
  for (const comesUp of [false, true]) {
    const { layer, button, home, wait, hand, window } = layered();
    const asked = () => home.sent.filter(({ t }) => t === "call").map(({ args }) => args.verdict);
    layer.take(line);
    wait(GUARD_MS);
    // Space goes down on an answer, and its person turns to another window, where it comes up. The mouse does the same after.
    hand.space(button("Allow once"));
    window.away = true;
    window.blur();
    window.soon();
    window.away = false;
    window.focus();
    wait(GUARD_MS);
    if (comesUp) {
      // Held all the while and let go here, it presses nothing.
      hand.release(button("Allow once"), " ");
      assert.deepEqual(asked(), []);
    }
    // What reads the page to its person clicks the very answer Space went down on, as before, and a mouse presses it.
    hand.down(button("Always allow"));
    window.away = true;
    window.blur();
    window.soon();
    window.away = false;
    window.focus();
    wait(GUARD_MS);
    if (comesUp) assert.equal(hand.up(button("Always allow")).defaultPrevented, true);
    button("Allow once").click();
    assert.deepEqual(asked(), ["allow_once"]);
  }
});

test("the focus going to the application's frame and back is no leaving of the window, and a script there keeps no window's leaving from the guard", () => {
  const { guard, window, hand, wait, document } = layered();
  let pressed = 0;
  const control = guard.on(document.createElement("a") as unknown as HTMLElement, () => void pressed++) as unknown as FakeElement;
  /** A press on the control, as the page hears of its own focus coming back with it. */
  const back = () => {
    hand.down(control);
    window.focus();
    return hand.up(control).defaultPrevented;
  };
  guard.arm();
  wait(GUARD_MS);
  // Its person works in the application, whose frame has the focus: the window has it all the while, and the press that comes back answers the bar.
  window.blur();
  window.soon();
  window.look();
  assert.equal(back(), false);
  assert.equal(pressed, 1);
  // With the focus in the frame, by its person or by a script of the application, another window takes it and gives it back. The page hears of neither, and the press that comes back is none.
  window.blur();
  window.soon();
  window.away = true;
  wait(10 * GUARD_MS);
  window.look();
  window.away = false;
  wait(GUARD_MS / 8);
  assert.equal(back(), true);
  assert.equal(pressed, 1);
  // Once the window has stood with the focus for its guard, the frame's person presses as before.
  window.look();
  wait(GUARD_MS);
  assert.equal(back(), false);
  assert.equal(pressed, 2);
});

test("a link is followed by the middle button as by the left one: by a press once it is armed, and not before", () => {
  const { guard, hand, wait, document } = layered();
  let pressed = 0;
  const link = guard.on(document.createElement("a") as unknown as HTMLElement, () => void pressed++) as unknown as FakeElement;
  guard.arm();
  hand.down(link, 1, 1);
  wait(GUARD_MS);
  assert.equal(hand.up(link, 1, 1).defaultPrevented, true);
  hand.down(link, 1, 1);
  assert.equal(hand.up(link, 1, 1).defaultPrevented, false);
  // The right button's click is no press, and nothing of the guard's.
  assert.equal(link.dispatch("auxclick", { pointerId: 1, button: 2 }).defaultPrevented, false);
  assert.equal(pressed, 1);
});

/** A tab that asked for a change and left to have its card signed: what it kept, and the home it comes back to. */
async function leftToSign() {
  const { layer, button, home, store, confirmations, wait, day } = layered();
  void confirmations.call("vault.put", VAULT_PUT, "k1");
  home.say({ t: "ret", id: home.sent.at(-1)?.id, refusal: vectors.confirm.rejection });
  await settle();
  layer.take(fresh);
  wait(GUARD_MS);
  button("Sign").click();
  const { sync, home: later } = wired();
  sync.start();
  later.greet();
  /** The page it comes back to, in the session `session`. */
  const back = (session: string) => {
    const page = new Confirmations(sync, store, "https://accounts.example", () => {}, () => {}, () => day.now);
    page.session(session);
    return page;
  };
  return { store, later, back, day, kept: () => JSON.parse(store.getItem("cyfr.waiting") ?? "{}") as Json };
}

test("a call is kept with the session it was made in, and with its card's deadline and title once the card is heard of", async () => {
  const { kept } = await leftToSign();
  assert.deepEqual(kept(), { [CARD]: { op: "vault.put", args: VAULT_PUT, idem: "k1", session_id: SESSION, deadline: fresh.deadline, title: fresh.title } });
});

test("what was signed is not used in another session than asked for it: nothing is settled, and the tab keeps that call no longer", async () => {
  const { later, back, kept } = await leftToSign();
  // Somebody else signed in meanwhile: the page that comes back is theirs.
  const theirs = back(OTHER);
  assert.deepEqual(kept(), {});
  const { outcome } = await theirs.signed(CARD, 3, "c2lnbmVk");
  assert.deepEqual("refusal" in outcome && [outcome.refusal.reason, outcome.refusal.message], ["session_changed", "You signed in again after you asked for this, so it wasn’t done. Ask for it again."]);
  assert.equal(later.sent.some(({ t }) => t === "call"), false);
});

test("the home alone says what is late: whatever the browser's clock says, a signature that comes back is handed to the home", async () => {
  for (const clock of [-3_600_000, 600_000, 3_600_000, 3_600_001, 86_400_000 * 365]) {
    const { later, back, day, store, kept } = await leftToSign();
    // Another call of this tab's, for a card that ran out while no page was there, and one whose card still has time.
    const others = { ["card_01a09fee-045b-770b-b745-a62792bb8701"]: { op: "share.create", args: {}, idem: "k2", session_id: SESSION, deadline: MINTED + 1 }, ["card_01a09fee-045b-770b-b745-a62792bb8702"]: { op: "share.create", args: {}, idem: "k3", session_id: SESSION, deadline: MINTED + 86_400_000 * 400 } };
    store.setItem("cyfr.waiting", JSON.stringify({ ...kept(), ...others }));
    day.now = MINTED + clock;
    const page = back(SESSION);
    assert.deepEqual(page.returned(), { kind: "confirm", card: CARD, revision: 3 });
    page.hearing();
    // What nobody came back for is thrown away once its card's deadline is an hour past, by the only clock there is here: one that is minutes fast throws nothing away. What they came back for is not.
    assert.deepEqual(Object.keys(kept()).sort(), clock <= 3_600_000 ? [CARD, ...Object.keys(others)].sort() : [CARD, "card_01a09fee-045b-770b-b745-a62792bb8702"].sort(), String(clock));
    const signing = page.signed(CARD, 3, "c2lnbmVk");
    const settled = later.sent.at(-1) as Json;
    assert.deepEqual([settled.op, settled.args.card], ["system.settle", CARD], String(clock));
    // The home says what became of it. What it could not answer for now is kept. A card that ran out was never signed: it is said so in the home's words, its call is not made again, since the home would raise a new card for it, and it is kept no longer.
    const expired = { class: "conflict", reason: "card_settled", message: "This card has expired.", stage: "handler" };
    later.say({ t: "ret", id: settled.id, refusal: clock < 0 ? { class: "unavailable", reason: "busy", message: "Not now.", stage: "handler" } : expired });
    assert.deepEqual((await signing).outcome, { refusal: clock < 0 ? { class: "unavailable", reason: "busy", message: "Not now.", stage: "handler" } : expired }, String(clock));
    assert.deepEqual([keeps(store, CARD), later.sent.filter(({ t }) => t === "call").map(({ op }) => op)], [clock < 0, ["system.settle"]], String(clock));
  }
});

test("two windows wait for one card: whichever makes the call makes it once, and the other says that it was done in another window", async () => {
  const used = { class: "conflict", reason: "confirmation_used", message: "This confirmation was already used.", stage: "fresh" };
  const answered = { class: "conflict", reason: "card_settled", message: "This card was already answered.", stage: "handler" };
  /** A window of the same person's, in the same session, that asked for the same change and was answered with the same card. */
  const window_ = async (idem: string) => {
    const { sync, home } = wired();
    sync.start();
    home.greet();
    const store = new FakeStore();
    const page = new Confirmations(sync, store, "https://accounts.example", () => {}, () => {});
    page.session(SESSION);
    page.hearing();
    const realm = new AbortController();
    const waits = page.held("vault.put", VAULT_PUT, idem, realm.signal, "app1");
    home.say({ t: "ret", id: home.sent.at(-1)?.id, refusal: vectors.confirm.rejection });
    await settle();
    const last = () => home.sent.at(-1) as Json;
    return { page, home, store, waits, last, calls: () => home.sent.filter(({ t }) => t === "call").map(({ op, idem, confirmation }) => [op, idem, confirmation]) };
  };
  const signed: Card = { ...fresh, state: "settled", verdict: "sign", revision: 4 };

  // One comes back with the signature and carries the change out. The other hears that the card was signed, makes its call, and is told that the signature was used.
  for (const first of ["the one that signed", "the one that waited"]) {
    const [a, b] = [await window_("k1"), await window_("k2")];
    const done = a.page.signed(CARD, 3, "c2lnbmVk");
    await settle();
    a.home.say({ t: "ret", id: a.last().id, ok: { settled: {} } });
    await settle();
    void b.page.heard(signed);
    await settle();
    const [carries, other] = first === "the one that signed" ? [a, b] : [b, a];
    carries.home.say({ t: "ret", id: carries.last().id, ok: { updated: {} } });
    other.home.say({ t: "ret", id: other.last().id, refusal: used });
    await settle();
    const outcomes = { a: (await done).outcome, b: await b.waits };
    const [did, said] = first === "the one that signed" ? [outcomes.a, outcomes.b] : [outcomes.b, outcomes.a];
    assert.deepEqual(did, { ok: { updated: {} } }, first);
    assert.deepEqual("refusal" in said! && [said.refusal.reason, said.refusal.message], ["done_elsewhere", "This was done in another window."], first);
    // Each made its call once, naming the card, and neither keeps it or asks for anything more.
    assert.deepEqual([a.calls().slice(-1), b.calls().slice(-1)], [[["vault.put", "k1", CARD]], [["vault.put", "k2", CARD]]], first);
    assert.deepEqual([a.calls().length, b.calls().length, a.store.getItem("cyfr.waiting"), b.store.getItem("cyfr.waiting")], [3, 2, "{}", "{}"], first);
  }

  // Both went to sign. The second to come back finds its card answered already. The window that answered it makes the call: this one makes none, says what the home said of the card, and keeps nothing.
  const [a, b] = [await window_("k1"), await window_("k2")];
  const late = b.page.signed(CARD, 3, "c2lnbmVk");
  await settle();
  b.home.say({ t: "ret", id: b.last().id, refusal: answered });
  const { outcome } = await late;
  assert.deepEqual([outcome, b.calls().slice(-1), b.store.getItem("cyfr.waiting"), keeps(a.store, CARD)], [{ refusal: answered }, [["system.settle", b.calls().at(-1)?.[1], undefined]], "{}", true]);
});

test("a card's end is kept for a call that is still on its way when it ends, also where another call waits for that card", async () => {
  for (const ended of [{ state: "expired" }, { state: "settled", verdict: "cancel" }] as const) {
    const { home, confirmations, store } = layered("vault.put");
    const realm = new AbortController();
    confirmations.hearing();
    const first = confirmations.held("vault.put", VAULT_PUT, "k1", realm.signal, "app1");
    void confirmations.heard(fresh);
    home.say({ t: "ret", id: home.sent.at(-1)?.id, refusal: vectors.confirm.rejection });
    await settle();
    // The same change is asked for again, and its card is over before that second call is answered with it.
    const second = confirmations.held("vault.put", VAULT_PUT, "k2", realm.signal, "app1");
    const asked = home.sent.at(-1) as Json;
    void confirmations.heard({ ...fresh, ...ended, revision: 4 });
    await settle();
    home.say({ t: "ret", id: asked.id, refusal: vectors.confirm.rejection });
    // Both are answered that it has to be signed for, and nothing is kept for a card that is over.
    assert.deepEqual([await first, await second, keeps(store, CARD)], [{ refusal: vectors.confirm.rejection }, { refusal: vectors.confirm.rejection }, false], ended.state);
  }
});

test("once every card that waits was heard of, a call kept for a card that is not among them is kept no longer", async () => {
  const { home, confirmations, store } = layered();
  const other = "card_01a09fee-045b-770b-b745-a62792bb8701";
  for (const [idem, card] of [["k1", CARD], ["k2", other]]) {
    void confirmations.call("vault.put", VAULT_PUT, idem);
    home.say({ t: "ret", id: home.sent.at(-1)?.id, refusal: { ...vectors.confirm.rejection, card } });
    await settle();
  }
  // The page is loaded anew, or the stream starts over after a gap: the cards that wait are told first.
  confirmations.hearing();
  void confirmations.heard(fresh);
  assert.deepEqual([keeps(store, CARD), keeps(store, other)], [true, true]);
  // The first that is told as over says that all that wait were told: the other card is not among them.
  void confirmations.heard({ ...ask, state: "settled", verdict: "deny" });
  assert.deepEqual([keeps(store, CARD), keeps(store, other)], [true, false]);

  // A call that is kept since the reading began is for a card that was raised since, which the stream may tell of only after another card's end. It is not thrown away for that: it could not be signed else.
  const since = "card_01a09fee-045b-770b-b745-a62792bb8702";
  confirmations.hearing();
  void confirmations.call("vault.put", VAULT_PUT, "k3");
  home.say({ t: "ret", id: home.sent.at(-1)?.id, refusal: { ...vectors.confirm.rejection, card: since } });
  await settle();
  void confirmations.heard({ ...ask, state: "settled", verdict: "deny" });
  assert.deepEqual([keeps(store, other), keeps(store, since)], [false, true]);
});

test("a card that ends with nobody waiting for it here takes the call the tab kept for it", async () => {
  for (const ended of [{ state: "expired" }, { state: "withdrawn" }, { state: "settled", verdict: "cancel" }, { state: "settled", verdict: "sign" }] as const) {
    const { home, confirmations, store } = layered();
    void confirmations.call("vault.put", VAULT_PUT, "k1");
    home.say({ t: "ret", id: home.sent.at(-1)?.id, refusal: vectors.confirm.rejection });
    await settle();
    void confirmations.heard(fresh);
    assert.equal(keeps(store, CARD), true);
    void confirmations.heard({ ...fresh, ...ended, revision: 4 });
    assert.equal(store.getItem("cyfr.waiting"), "{}", ended.state);
  }
});

test("a tab that did not ask for a change neither signs nor settles its card", async () => {
  const { layer, dialog, button, home, store, left, confirmations, wait } = layered();
  // The card of a change another tab asked for comes to every tab, set aside, and is taken up from the count.
  layer.take(fresh);
  assert.equal(dialog.open, false);
  layer.resume();
  wait(GUARD_MS);
  button("Sign").click();
  assert.deepEqual(left, []);
  assert.equal(dialog.querySelectorAll("p").find((made) => made.getAttribute("class") === "status")?.textContent, elsewhere().message);
  assert.equal(store.getItem("cyfr.handoff"), null);

  // Even handed a signature, it sends none: the card stays open for the tab that asked.
  const calls = home.sent.length;
  assert.deepEqual(await confirmations.signed(CARD, 3, "c2lnbmVk"), { outcome: { refusal: elsewhere() } });
  assert.equal(home.sent.length, calls);

  // It may still say no. And the tab that asked signs as before.
  wait(GUARD_MS);
  button("Cancel").click();
  assert.equal(home.sent.at(-1)?.args.verdict, "cancel");
  const asking = confirmations.call("vault.put", VAULT_PUT, "k1");
  home.say({ t: "ret", id: home.sent.at(-1)?.id, refusal: vectors.confirm.rejection });
  await asking;
  layer.take({ ...fresh, revision: 4 });
  wait(GUARD_MS);
  button("Sign").click();
  assert.equal(left.length, 1);
});

test("a card that did not settle, or was cancelled, makes no call", async () => {
  const { layer, button, home, store, confirmations, wait } = layered("vault.put");
  const [, first] = vectors.calls as [Json, Json];
  const asked = JSON.parse(first.frame);
  const answer = confirmations.call(asked.op, asked.args, asked.idem);
  home.say({ t: "ret", id: home.sent.at(-1)?.id, refusal: vectors.confirm.rejection });
  await answer;

  const refused = confirmations.signed(CARD, 3, "forged");
  home.say({ t: "ret", id: home.sent.at(-1)?.id, refusal: vectors.rejections[1].rejection });
  assert.deepEqual(await refused, { outcome: { refusal: vectors.rejections[1].rejection } });
  assert.equal(home.sent.filter(({ op }) => op === asked.op).length, 1);
  assert.notEqual(store.getItem("cyfr.waiting"), "{}");

  layer.take(fresh);
  wait(GUARD_MS);
  cancels({ button, wait });
  assert.equal(home.sent.at(-1)?.args.verdict, "cancel");
  assert.equal(store.getItem("cyfr.waiting"), "{}");
});

test("a call that another card is asked for is signed for again in the tab that made it, and one that cannot be kept says so", async () => {
  const NEXT = CARD.replace(/.$/, (last) => (last === "0" ? "1" : "0"));
  const [, first] = vectors.calls as [Json, Json, Json];
  const asked = JSON.parse(first.frame);
  for (const isKept of [true, false]) {
    const { layer, dialog, button, home, store, left, confirmations, wait } = layered(asked.op);
    const says = async (outcome: Json) => (home.say({ t: "ret", id: home.sent.at(-1)?.id, ...outcome }), await settle());
    void confirmations.call(asked.op, asked.args, asked.idem);
    await says({ refusal: vectors.confirm.rejection });
    const signed = confirmations.signed(CARD, 3, "c2lnbmVk");
    await says({ ok: { settled: { card: CARD, revision: 3, verdict: "sign" } } });
    if (!isKept) store.setItem = () => { throw new DOMException("full", "QuotaExceededError"); };
    layer.take({ ...fresh, card: NEXT });
    wait(GUARD_MS);
    await says({ refusal: { ...vectors.confirm.rejection, card: NEXT } });
    // Where the tab could not keep the call, the card is nobody's here, and is taken up from the count.
    if (!isKept) layer.resume();
    const { outcome } = (await signed) as Json;
    assert.deepEqual([outcome.refusal.reason, confirmations.holds(NEXT)], [isKept ? "confirmation_required" : "not_kept", isKept]);
    // What it says of the change came under the pointer: its approving answer waits anew.
    button("Sign").click();
    assert.equal(left.length, 0);
    assert.equal(dialog.textContent.includes("this request changed after you signed"), isKept);
    wait(GUARD_MS);
    button("Sign").click();
    assert.equal(left.length, isKept ? 1 : 0);
    assert.equal(dialog.textContent.includes(elsewhere().message), !isKept);
  }
  // A tab that never held the call shows the card as any, and signs it no more than it might the first.
  const stranger = layered();
  stranger.layer.take({ ...fresh, card: NEXT });
  stranger.layer.resume();
  stranger.wait(GUARD_MS);
  stranger.button("Sign").click();
  assert.deepEqual([stranger.left, stranger.dialog.textContent.includes("Something changed"), stranger.dialog.textContent.includes(elsewhere().message)], [[], false, true]);
});

test("a publication whose connection goes while it is at work is asked again under its key and its card, and its person is told what the home says became of the first", async () => {
  const refused = { class: "forbidden", reason: "publishing_refused", message: "The registry didn’t take this.", stage: "handler" };
  const atWork = { class: "unavailable", reason: "call_in_progress", message: "This is still being done. Ask again in a moment.", stage: "once" };
  for (const refusal of [refused, atWork]) {
    const { sync, home, clock } = wired();
    sync.start();
    home.greet();
    const page = new Confirmations(sync, new FakeStore(), "https://accounts.example", () => {}, () => {});
    page.session(SESSION);
    page.hearing();
    const args = { entry: "r:alice.weather:1.0.0", registry: "https://registry.example", digest: `sha256:${"a".repeat(64)}` };
    const waits = page.held("entry.publish", args, "k1", new AbortController().signal, "app1");
    home.say({ t: "ret", id: home.sent.at(-1)?.id, refusal: vectors.confirm.rejection });
    await settle();
    void page.heard({ ...fresh, state: "settled", verdict: "sign", revision: 4 });
    await settle();
    const calls = () => home.sent.filter(({ t, op }) => t === "call" && op === "entry.publish").map(({ idem, confirmation }) => [idem, confirmation]);
    assert.deepEqual(calls().at(-1), ["k1", fresh.card]);
    // It is at work at the home. The connection goes, and comes back.
    home.last.heard.close();
    clock.advance(250);
    home.greet();
    await settle();
    // The new connection is sent the one call, as it was.
    assert.deepEqual(calls(), [["k1", fresh.card]]);
    home.say({ t: "ret", id: home.sent.filter(({ t }) => t === "call").at(-1)?.id, refusal });
    await settle();
    // Not that it was done in another window: what the home says the first came to, or that it is still at work.
    assert.deepEqual(await waits, { refusal });
  }
});

test("a card that is signed for where the tab has room for nothing more is not left for, says so, and is cancelled as before", async () => {
  const { layer, dialog, button, home, store, left, confirmations, wait } = layered("vault.put");
  void confirmations.call("vault.put", VAULT_PUT);
  home.say({ t: "ret", id: home.sent.at(-1)!.id, refusal: vectors.confirm.rejection });
  await settle();
  layer.take(fresh);
  wait(GUARD_MS);
  store.setItem = () => {
    throw new Error("QuotaExceededError");
  };
  button("Sign").click();
  assert.deepEqual(left, []);
  assert.match(dialog.textContent, /This browser couldn’t keep what you are about to sign\./);
  store.setItem = (key, value) => void store.held.set(key, value);
  wait(GUARD_MS);
  cancels({ button, wait });
  await settle();
  assert.deepEqual([home.sent.at(-1)?.op, home.sent.at(-1)?.args.verdict], ["system.settle", "cancel"]);
});

test("a deadline that is no time there is says none, in a card and of one that was set aside", () => {
  const { layer, dialog, button, asides, wait } = layered();
  for (const deadline of [Number.MAX_SAFE_INTEGER, -Number.MAX_SAFE_INTEGER]) {
    layer.take({ ...line, deadline });
    assert.equal(dialog.all.some((made) => made.getAttribute("class") === "time"), false);
    wait(GUARD_MS);
    button("Later").click();
    assert.deepEqual(asides.at(-1), [1, undefined]);
    layer.clear(true);
  }
});

test("a card whose answer here the home refused is said to be too late once its time is over", async () => {
  const { layer, over, button, home, wait, dialog } = layered();
  layer.take(ask);
  wait(GUARD_MS);
  button("Deny").click();
  const call = home.sent.at(-1) as Json;
  assert.equal(call.op, "system.settle");
  home.say({ t: "ret", id: call.id, refusal: { class: "unavailable", reason: "busy", message: "Not now.", stage: "handler" } });
  await settle();
  assert.equal(dialog.open, true);
  assert.match(dialog.textContent, /Not now/);
  layer.take({ ...ask, revision: 2, state: "expired", verdicts: [] });
  assert.equal(dialog.open, false);
  assert.match(over.join(" "), /Too late to answer/);
});

test("what a card came to is what the home recorded, said once it has answered the press that was made here", async () => {
  const { layer, over, button, home, wait, dialog } = layered();
  layer.take(ask);
  wait(GUARD_MS);
  button("Deny").click();
  const call = home.sent.at(-1) as Json;
  assert.equal(call.args.verdict, "deny");
  layer.take({ ...ask, revision: 2, state: "settled", verdict: "allow_once", verdicts: [], answered_on: { kind: "device", name: "Kitchen" } });
  home.say({ t: "ret", id: call.id, refusal: { class: "conflict", reason: "card_settled", message: "This card was already answered: allowed once.", stage: "handler" } });
  await settle();
  assert.equal(dialog.open, false);
  assert.match(over.join(" "), /Kitchen/);
});

test("nothing is said of how a card ended that the home says was ended by the answer here, in whatever order", async () => {
  for (const order of ["first", "last"]) {
    const { layer, over, button, home, wait } = layered();
    layer.take(ask);
    wait(GUARD_MS);
    button("Deny").click();
    const { id } = home.sent.at(-1) as Json;
    const ends = () => void layer.take({ ...ask, revision: 2, state: "settled", verdict: "deny", verdicts: [], answered_on: { kind: "browser", name: "home.example" } });
    if (order === "last") ends();
    home.say({ t: "ret", id, ok: { settled: { card: ask.card } } });
    await settle();
    if (order === "first") ends();
    assert.deepEqual(over, [], order);
  }
});

const OVER = { class: "conflict", reason: "card_settled", message: "Already answered.", stage: "handler" };
const BUSY = { class: "unavailable", reason: "busy", message: "Not now.", stage: "handler" };
const LOST = { class: "uncertain", reason: "answer_lost", message: "What was asked may or may not have happened.", stage: "once" };
const KITCHEN = { kind: "device", name: "Kitchen" };
const ends = (which: string) => ({
  ...ask, revision: 2, verdicts: [],
  ...(["withdrawn", "expired"].includes(which) ? { state: which } : { state: "settled", verdict: which, answered_on: KITCHEN }),
});

test("how a card ended elsewhere is said once, whichever of the reply and the stream is first, and after a press that was refused too", async () => {
  let count = 0;
  for (const which of ["deny", "allow_once", "allow_always", "expired", "withdrawn"]) {
    for (const local of ["Deny", "Allow once", "Always allow"]) {
      for (const first of [true, false]) for (const retry of [true, false]) {
        const { layer, over, button, home, wait, dialog } = layered();
        layer.take(ask);
        wait(GUARD_MS);
        if (retry) {
          button("Deny").click();
          home.say({ t: "ret", id: home.sent.at(-1)?.id, refusal: BUSY });
          await settle();
          wait(GUARD_MS);
        }
        button(local).click();
        const call = home.sent.at(-1) as Json;
        assert.equal(home.sent.filter(({ op }) => op === "system.settle").length, retry ? 2 : 1);
        if (first) layer.take(ends(which));
        home.say({ t: "ret", id: call.id, refusal: OVER });
        await settle();
        if (!first) layer.take(ends(which));
        layer.take(ends(which));
        assert.equal(dialog.open, false);
        assert.equal(over.length, 1);
        assert.match(over[0]!, which === "expired" ? /Too late/ : which === "withdrawn" ? /No longer/ : /Kitchen/);
        count++;
      }
    }
  }
  assert.equal(count, 60);
});

test("whoever answered too late is told which answer was given, and where", async () => {
  for (const [choice, wording] of [["allow_always", "Always allowed"], ["allow_once", "Allowed once"]] as const) {
    const { layer, over, button, home, wait } = layered();
    layer.take(ask);
    wait(GUARD_MS);
    button("Deny").click();
    layer.take(ends(choice));
    home.say({t:"ret",id:home.sent.at(-1)?.id,refusal:{...OVER,message:`This card was already answered: ${wording.toLowerCase()}.`}});
    await settle();
    assert.match(over.join(" "), /Kitchen/);
    assert.ok(over.join(" ").includes(wording), over.join(" "));
  }
});

test("the same answer given elsewhere is no answer of the one here that the home refused", async () => {
  for (const first of [false, true]) {
    const { layer, over, button, home, wait } = layered();
    layer.take(ask);
    wait(GUARD_MS);
    button("Deny").click();
    if (first) layer.take(ends("deny"));
    home.say({t:"ret",id:home.sent.at(-1)?.id,refusal:BUSY});
    await settle();
    if (!first) layer.take(ends("deny"));
    assert.match(over.join(" "), /Kitchen/, first ? "end before busy" : "busy before end");
  }
});

test("a stream that begins again between how a card ended and the reply loses nothing of it", async () => {
  const missed: string[] = [];
  for (const which of ["allow_always","expired","withdrawn"]) {
    const { layer, over, button, home, wait } = layered();
    layer.take(ask);
    wait(GUARD_MS);
    button("Deny").click();
    layer.take(ends(which));
    layer.clear(); // system.cards ends with a gap, session remains live
    home.say({t:"ret",id:home.sent.at(-1)?.id,refusal:OVER});
    await settle();
    if (over.length !== 1) missed.push(which);
  }
  assert.deepEqual(missed, []);
});

test("the reply to an answer is of that answer alone, and not of a later one", async () => {
  const { layer, over, button, home, wait } = layered();
  layer.take(ask);
  wait(GUARD_MS);
  button("Deny").click();
  const a = home.sent.at(-1) as Json;
  layer.take({...ask, revision:2, state:"left", asked_at:MINTED});
  wait(GUARD_MS);
  button("Always allow").click();
  const b = home.sent.at(-1) as Json;
  assert.deepEqual([a.args.revision,b.args.revision],[1,2]);
  home.say({t:"ret",id:a.id,refusal:{class:"stale",reason:"card_changed",message:"Look again.",stage:"handler"}});
  await settle();
  layer.take({...ends("allow_always"), revision:3, answered_on:{kind:"browser",name:"home.example"}});
  home.say({t:"ret",id:b.id,ok:{settled:{card:ask.card}}});
  await settle();
  assert.deepEqual(over, []);
});

test("a card that the home calls over takes no other answer", async () => {
  const { layer, button, home, wait, dialog } = layered();
  layer.take(ask);
  wait(GUARD_MS);
  button("Deny").click();
  home.say({t:"ret",id:home.sent.at(-1)?.id,refusal:{...OVER,message:"This card has expired."}});
  await settle();
  wait(GUARD_MS);
  if (dialog.open) button("Allow once")?.click();
  assert.equal(home.sent.filter(({op})=>op==="system.settle").length, 1);
});

test("a card that is told with nothing to answer has not ended by that", async () => {
  for (const pending of [false,true]) {
    const {layer,over,button,home,wait} = layered();
    layer.take(line);
    wait(GUARD_MS);
    if (pending) button("Deny").click();
    // Left and then settled before the earlier change is read.
    layer.take({...line,revision:2,state:"left",asked_at:MINTED,verdicts:[]});
    layer.take({...line,revision:3,state:"settled",verdicts:[],verdict:"deny",answered_on:KITCHEN});
    if (pending) home.say({t:"ret",id:home.sent.at(-1)?.id,refusal:OVER});
    await settle();
    assert.equal(over.length,1);
    assert.match(over[0]!,/Denied.*Kitchen/);
  }
});

test("whoever pressed hears that a card is over from the reply, where the stream tells no more of it", async () => {
  const {layer,over,button,home,wait,dialog} = layered();
  layer.take(ask);
  wait(GUARD_MS);
  button("Deny").click();
  layer.clear();
  // A fresh listing contains only waiting cards. This one expired in the meantime.
  home.say({t:"ret",id:home.sent.at(-1)?.id,refusal:{...OVER,message:"This card has expired."}});
  await settle();
  assert.match(over.join(" ") + (dialog.open ? dialog.textContent : ""),/Too late|expired/);
});

test("in every order of what two devices answer, what the home says to that and what its stream tells, a card ends once: with one line, or none where the home says that it was the answer here, nothing to press after its last word, and the answer of each press told", async () => {
  const LABELS: Json = { deny: "Denied", allow_once: "Allowed once", allow_always: "Always allowed", expired: "Too late to answer", withdrawn: "No longer asked" };
  /** Every order of `steps` in which the first of any two that the stream tells stays the first. */
  const orders = (steps: readonly string[], told: readonly string[]): string[][] =>
    steps.length === 0 ? [[]] : steps.filter((one) => !told.includes(one) || one === told.find((other) => steps.includes(other))).flatMap((one) => orders(steps.filter((other) => other !== one), told).map((rest) => [one, ...rest]));
  let count = 0;
  for (const local of ["deny", "allow_once", "allow_always"]) {
    for (const how of ["ours", "deny", "allow_once", "allow_always", "expired", "withdrawn"]) {
      for (const reply of how === "ours" ? ["taken", "lost"] : ["over", "busy", "lost"]) {
        // The stream tells of the end, or began again after it and tells of what waits alone. It may tell of a change before, with its answers or, where that was not the last, with none.
        for (const isTold of [true, false]) for (const change of ["none", "left", "empty"]) for (const restarts of [false, true]) {
          if (!isTold && !restarts) continue;
          const told = [...(change === "none" ? [] : ["change"]), ...(isTold ? ["end"] : [])];
          for (const order of orders([...told, "reply", ...(restarts ? ["restart"] : [])], isTold ? told : [...told, "restart"])) {
            const { layer, over, button, home, wait, dialog } = layered();
            layer.take(ask);
            wait(GUARD_MS);
            const label = { deny: "Deny", allow_once: "Allow once", allow_always: "Always allow" }[local] as string;
            button(label).click();
            const { id } = home.sent.at(-1) as Json;
            const end = how === "ours" ? { ...ends(local), revision: 3, answered_on: { kind: "browser", name: "home.example" } } : { ...ends(how), revision: 3 };
            let [isOver, isEnded, last] = [false, false, ask as Card];
            /** The revision of the question that stands there to be answered. */
            let stands: number | undefined = 1;
            /** What is to be said, in its order. */
            const lines: string[] = [];
            for (const step of order) {
              if (step === "change") {
                layer.take((last = { ...ask, revision: 2, state: "left", asked_at: MINTED, verdicts: change === "left" ? ask.verdicts : [] }));
                stands = change === "left" ? 2 : undefined;
              }
              if (step === "end") layer.take(end as Card);
              if (step === "restart") {
                layer.clear();
                stands = undefined;
                // What waits by then is told again: not where it ended meanwhile.
                if (isTold && order.indexOf("end") > order.indexOf("restart") && !isOver) {
                  layer.take({ ...last, verdicts: ask.verdicts });
                  stands = last.revision;
                }
              }
              if (step === "reply") {
                home.say({ t: "ret", id, ...(reply === "taken" ? { ok: { settled: { card: ask.card } } } : { refusal: reply === "over" ? { ...OVER, message: "This card is over." } : reply === "busy" ? BUSY : LOST }) });
                await settle();
                // What did not settle it is told on the question where that stands yet, and else by its name: but where the card is known to be over, or where its word was lost and the card waits at a later revision.
                const { message } = reply === "busy" ? BUSY : LOST;
                if (["busy", "lost"].includes(reply) && !isEnded) {
                  if (stands === 1) assert.ok(dialog.open && dialog.textContent.includes(message), `${local}, ${how}, ${reply}, ${order}`);
                  else if (reply === "busy" || last.revision === 1) lines.push(`${ask.title}: ${message}`);
                }
              }
              isEnded ||= step === "end";
              isOver ||= step === "end" || (step === "reply" && ["taken", "over"].includes(reply));
              // It stands with the home's words until the stream tells how it ended, and no longer, and with nothing to press.
              if (isOver) assert.deepEqual([layer.waiting, dialog.open && dialog.querySelectorAll("button").some((made) => !made.disabled)], [0, false], `${local}, ${how}, ${reply}, ${order}: ${step}`);
              if (step === "end" && reply !== "lost" && order.indexOf("reply") < order.indexOf("end")) assert.equal(dialog.open, false, `${local}, ${how}, ${reply}, ${order}`);
            }
            // Where the stream began again after the home called it over, that was said by the home's own words, and is said again, whole, where the stream tells how all the same.
            const isHomes = reply === "over" && (!isTold || (order.indexOf("reply") < order.indexOf("restart") && order.indexOf("restart") < order.indexOf("end")));
            const where = how === "ours" ? " in a browser at home.example." : ["expired", "withdrawn"].includes(how) ? "." : " on “Kitchen”.";
            if (isHomes) lines.push(`${ask.title}: This card is over.`);
            if (isTold && reply !== "taken") lines.push(`${ask.title}: ${LABELS[how === "ours" ? local : how]}${where}`);
            assert.equal(over.length, lines.length, `${local}, ${how}, ${reply}, ${order}: ${over}`);
            for (const [nth, line] of lines.entries()) assert.ok(over[nth]?.startsWith(line), `${local}, ${how}, ${reply}, ${order}: ${over}, and not ${lines}`);
            count++;
          }
        }
      }
    }
  }
  assert.ok(count > 1_000, `${count} orders`);
});

test("the home's record of an answer by name is said over any guess: also of the same answer as one whose word was lost here", async () => {
  for (const [local, choice] of [["Deny", "deny"], ["Allow once", "allow_once"], ["Always allow", "allow_always"]] as const) {
    for (const isFirst of [true, false]) {
      const { layer, button, home, wait, over, dialog } = layered();
      layer.take(ask);
      wait(GUARD_MS);
      button(local).click();
      const { id } = home.sent.at(-1) as Json;
      if (isFirst) layer.take(ends(choice));
      home.say({ t: "ret", id, refusal: LOST });
      await settle();
      if (!isFirst) layer.take(ends(choice));
      assert.equal(dialog.open, false);
      assert.match(over.join(" "), /Kitchen/, `${choice}, ${isFirst ? "the record" : "the reply"} first`);
    }
  }
});

test("an answer whose word was lost is open for the card as it was then, and for none of its later revisions", async () => {
  const { layer, button, home, wait, over, dialog } = layered();
  layer.take(ask);
  wait(GUARD_MS);
  button("Always allow").click();
  home.say({ t: "ret", id: home.sent.at(-1)?.id, refusal: LOST });
  await settle();
  assert.match(dialog.textContent, /may or may not/);
  layer.clear();
  layer.take({ ...ask, revision: 2, state: "left", asked_at: MINTED });
  wait(GUARD_MS);
  button("Deny").click();
  const calls = home.sent.filter(({ op }) => op === "system.settle");
  assert.deepEqual(calls.map(({ args }) => [args.revision, args.verdict]), [[1, "allow_always"], [2, "deny"]]);
  layer.take({ ...ends("allow_always"), revision: 3 });
  home.say({ t: "ret", id: calls[1]?.id, refusal: { ...OVER, message: "This card was already answered: always allowed." } });
  await settle();
  assert.equal(dialog.open, false);
  assert.match(over.join(" "), /Always allow.*Kitchen/);
});

test("whoever pressed is told what came of it after a break too: on the question where it stands yet, and else by its name", async () => {
  for (const refusal of [BUSY, LOST]) {
    for (const back of ["the same", "in second place", "gone"]) {
      const { layer, button, home, wait, over, dialog } = layered();
      layer.take(ask);
      wait(GUARD_MS);
      button("Deny").click();
      const { id } = home.sent.at(-1) as Json;
      layer.clear();
      if (back === "in second place") layer.take({ ...ask, card: "card_01a09fee-045b-770b-b745-a62792bb8701", title: "Another question?" });
      if (back !== "gone") layer.take({ ...ask });
      home.say({ t: "ret", id, refusal });
      await settle();
      assert.deepEqual(over, back === "the same" ? [] : [`${ask.title}: ${refusal.message}`], back);
      assert.equal(dialog.open && dialog.textContent.includes(refusal.message), back === "the same");
      // What stands there may be answered.
      if (back === "gone") continue;
      wait(GUARD_MS);
      button("Deny").click();
      assert.equal(home.sent.filter(({ op }) => op === "system.settle").length, 2);
    }
  }
});

test("a question that is answered twice, over a break, waits for the second answer as the first is told", async () => {
  const { layer, button, home, wait, over, dialog } = layered();
  layer.take(ask);
  wait(GUARD_MS);
  button("Deny").click();
  layer.clear();
  layer.take({ ...ask });
  wait(GUARD_MS);
  button("Allow once").click();
  const calls = home.sent.filter(({ op }) => op === "system.settle");
  home.say({ t: "ret", id: calls[0]?.id, refusal: BUSY });
  await settle();
  assert.match(dialog.textContent, /Not now/);
  button("Deny").click();
  assert.equal(home.sent.filter(({ op }) => op === "system.settle").length, 2);
  home.say({ t: "ret", id: calls[1]?.id, ok: { settled: { card: ask.card } } });
  await settle();
  assert.deepEqual([dialog.open, over], [false, []]);
});

test("a last word keeps the card closed at that revision, over a break too", async () => {
  for (const answer of [{ refusal: OVER }, { ok: { settled: { card: ask.card, revision: 2, verdict: "deny" } } }]) {
    const { layer, button, home, wait, dialog } = layered();
    layer.take(ask);
    wait(GUARD_MS);
    button("Deny").click();
    home.say({ t: "ret", id: home.sent.at(-1)?.id, ...answer });
    await settle();
    layer.clear();
    layer.take({ ...ask });
    wait(GUARD_MS);
    assert.deepEqual([dialog.open, layer.waiting], [false, 0]);
    assert.equal(home.sent.filter(({ op }) => op === "system.settle").length, 1);
  }
});

test("whoever answered twice over a break is told what came of it where that is not what they pressed last, and nothing where it is", async () => {
  const orders = ["one two end", "one end two", "end one two", "end two one", "two end one", "two one end", "one two restart", "two one restart", "one restart two", "restart two one"];
  for (const last of ["Deny", "Always allow"]) {
    for (const reply of [{ ...OVER, message: "This card was already answered: always allowed." }, BUSY, LOST]) {
      for (const order of orders) {
        const { layer, dialog, button, wait, home, over } = layered();
        layer.take(ask);
        wait(GUARD_MS);
        button("Always allow").click();
        layer.clear();
        layer.take({ ...ask });
        wait(GUARD_MS);
        button(last).click();
        const [one, two] = home.sent.filter(({ op }) => op === "system.settle") as [Json, Json];
        assert.notEqual(one.idem, two.idem);
        for (const step of order.split(" ")) {
          if (step === "one") home.say({ t: "ret", id: one.id, ok: { settled: { card: ask.card, revision: 2, verdict: "allow_always" } } });
          if (step === "two") home.say({ t: "ret", id: two.id, refusal: reply });
          if (step === "end") layer.take({ ...ends("allow_always"), answered_on: { kind: "browser", name: "home.example" } });
          if (step === "restart") layer.clear();
          await settle();
        }
        const says = `${last}, ${reply.reason}, ${order}: ${over}`;
        assert.deepEqual([layer.waiting, dialog.open], [0, false], says);
        const told = over.filter((line) => /always allowed/i.test(line));
        assert.equal(told.length, last === "Deny" ? 1 : 0, says);
        if (last === "Deny" && order.includes("end")) assert.match(over.at(-1) ?? "", /Always allowed in a browser at home\.example/, says);
      }
    }
  }
});

test("what the home said without the place is made whole as its record comes, once", async () => {
  const { layer, button, home, wait, over, dialog } = layered();
  layer.take(ask);
  wait(GUARD_MS);
  button("Deny").click();
  const id = home.sent.at(-1)?.id;
  layer.clear();
  home.say({ t: "ret", id, refusal: { ...OVER, message: "This card was already answered: always allowed." } });
  await settle();
  assert.deepEqual([over, dialog.open], [[`${ask.title}: This card was already answered: always allowed.`], false]);
  for (let turn = 0; turn < 2; turn++) layer.take(ends("allow_always"));
  assert.deepEqual(over.slice(1), [`${ask.title}: Always allowed on “Kitchen”. Nothing more to do here.`]);
});
