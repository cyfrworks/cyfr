// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { test } from "node:test";

import { type Draft, Drafts, type Outcome, type Says, UNKNOWN, type Wording, dayOf } from "../src/drafts.ts";

/** A host that holds `most` letters, whose home is in reach or not as the application begins. */
function host(most = Infinity, live = true) {
  let held = "";
  const drafts = new Drafts({ draft: (text) => text.length <= most && ((held = text), true) }, live);
  return { drafts, held: () => held };
}
/** Until what was set going has come to rest. */
const settled = async () => {
  for (let turn = 0; turn < 8; turn++) await new Promise<void>((resolve) => setImmediate(resolve));
};
/** Whoever says drafts as `say` does: what one is said as is its words, with when it was made. */
let made = 0;
const by = (say: (draft: Draft, key: string, said: Wording) => Promise<Outcome>): Says => {
  const drafts = new Map<Wording, Draft>();
  return {
    says(draft) {
      const said: Wording = { body: draft.text, zone: ++made };
      drafts.set(said, draft);
      return said;
    },
    send: (said, key) => say(drafts.get(said) ?? { text: said.body, aside: false, files: [] }, key, said),
  };
};
/** A home that is asked to say each draft, and answers when a test has it answer. */
function home() {
  const asked: { text: string; key: string; said: Wording; answer(outcome: Outcome): void }[] = [];
  const say = by(({ text }, key, said) => new Promise<Outcome>((answer) => void asked.push({ text, key, said, answer })));
  return { asked, say, said: () => asked.map(({ text }) => text) };
}
const LOST: Outcome = { why: "Your CYFR's answer was lost: this may or may not have been done.", lost: true };
const words = (text: string, more: Partial<Draft> = {}): Draft => ({ text, aside: false, files: [], ...more });
const files = [{ name: "a.txt", media_type: "text/plain", base64: "aGk=" }];

test("a draft that did not go is given back whole where nothing was begun since, and else lies apart: nothing of it is in the one that was begun", async () => {
  const secret = words("what do you make of Bob?", { aside: true, files, pointing: { revision: 1, nodes: ["bracket"] } });
  for (const next of [undefined, words("Hello all"), words("", { files: [] , aside: true })]) {
    const desk = host().drafts.at("one");
    let answer!: (outcome: Outcome) => void;
    desk.write(secret);
    const sent: Draft[] = [];
    const sending = desk.send(by((draft) => (sent.push(draft), new Promise((resolve) => (answer = resolve)))));
    await settled();
    // What is written from now on is another: it is for everyone, and carries nothing.
    assert.deepEqual([desk.draft, desk.going.map(({ draft }) => draft)], [words(""), [secret]]);
    if (next) desk.write(next);
    answer({ why: "Wait a moment." });
    await sending;
    assert.deepEqual([sent, desk.draft, desk.unsent, desk.going], [[secret], next ?? secret, next ? [{ draft: secret, why: "Wait a moment." }] : [], []]);
    // Sent again from there, it is what it was.
    const [apart] = desk.unsent;
    if (!apart) continue;
    await desk.send(by(async (draft) => (sent.push(draft), { message: "m1" })), apart);
    assert.deepEqual([sent[1], desk.draft, desk.unsent], [secret, next, []]);
  }
});

test("the host is given the words, and whom they are for, of all that is not said yet, and no file", async () => {
  const { drafts, held } = host();
  drafts.at("one").write(words("see this", { files }));
  drafts.at("two").write(words("", { files }));
  assert.equal(held(), '[["one","see this",false]]');
  // On its way it is held still, with that it has left: whoever loads the page again before it is answered finds it, and is told that nobody knows.
  let answer!: (outcome: Outcome) => void;
  const sending = drafts.at("one").send(by(() => new Promise((resolve) => (answer = resolve))));
  drafts.at("one").write(words("and this", { aside: true }));
  assert.equal(held(), '[["one","see this",false,true],["one","and this",true]]');
  answer({ message: "m1" });
  await sending;
  assert.equal(held(), '[["one","and this",true]]');

  const next = host().drafts;
  next.restore('[["one","see this",false],["one","and this",true]]');
  // What was written last is written on.
  assert.deepEqual([next.at("one").draft, next.at("one").unsent.map(({ draft }) => draft)], [words("and this", { aside: true }), [words("see this")]]);
});

test("where the host holds less than all of them, those written longest ago are not held", () => {
  const { drafts, held } = host(40);
  for (const thread of ["one", "two", "one", "three"]) drafts.at(thread).write(words(`in ${thread}`));
  assert.equal(held(), '[["three","in three",false]]');
  assert.equal(drafts.at("two").draft.text, "in two");
  // One that is more than it holds leaves nothing that was written before in its place.
  drafts.at("four").write(words("x".repeat(60)));
  assert.equal(held(), "");
});

test("what did not go is as old as when it was written: coming back late, it takes the place of nothing newer", async () => {
  const { drafts, held } = host(60);
  const desk = drafts.at("one");
  let answer!: (outcome: Outcome) => void;
  desk.write(words("a".repeat(30)));
  const sending = desk.send(by(() => new Promise((resolve) => (answer = resolve))));
  desk.write(words("b".repeat(30)));
  const newer = JSON.stringify([["one", "b".repeat(30), false]]);
  assert.equal(held(), newer);
  answer({ why: "Wait a moment." });
  await sending;
  assert.deepEqual([held(), desk.draft.text[0], desk.unsent.length], [newer, "b", 1]);
});

test("a draft is as old as its words: files that come for it, whom it is for and that it is sent take the place of nothing newer", async () => {
  const older = words("a".repeat(30));
  const files = [{ name: "a.txt", media_type: "text/plain", base64: "aGk=" }];
  const again = (more: Partial<Draft>) => (drafts: Drafts) => drafts.at("one").write({ ...older, ...more });
  for (const does of [
    (drafts: Drafts) => drafts.at("one").picks(async () => ({ files })),
    again({ aside: true }),
    again({ pointing: { revision: 1, nodes: ["bracket"] } }),
    async (drafts: Drafts) => {
      again({})(drafts);
      await drafts.at("one").send(by(async () => ({ why: "Wait a moment." })));
    },
  ]) {
    const { drafts, held } = host(60);
    drafts.at("one").write(older);
    drafts.at("two").write(words("b".repeat(30)));
    const newer = JSON.stringify([["two", "b".repeat(30), false]]);
    assert.equal(held(), newer);
    await does(drafts);
    assert.deepEqual([held(), drafts.at("one").draft.text], [newer, older.text]);
    // Other words are newer.
    drafts.at("one").write(words("c".repeat(30)));
    assert.equal(held(), JSON.stringify([["one", "c".repeat(30), false]]));
  }
});

test("files are of the draft they were asked for from then on: it goes with them or is let go without them, and no other has them", async () => {
  const desk = host().drafts.at("one");
  const waits: ((chosen: { files: typeof files; why?: string }) => void)[] = [];
  const called: AbortSignal[] = [];
  const pick = () => desk.picks((signal) => (called.push(signal), new Promise((resolve) => waits.push(resolve))));
  const sent: Draft[] = [];
  const say = by(async (draft) => (sent.push(draft), { message: "m1" }));
  const secret = words("for you alone", { aside: true });
  desk.write(secret);
  const picking = pick();
  // It is not sent before they are there, and may be written on meanwhile.
  assert.deepEqual([await desk.send(say), sent, desk.draft], [undefined, [], secret]);
  desk.write({ ...secret, text: "for you alone, and look" });
  waits[0]?.({ files });
  await picking;
  await desk.send(say);
  assert.deepEqual([sent, desk.draft], [[{ ...secret, text: "for you alone, and look", files }], words("")]);

  // Let go of, it goes without them, and what comes of them later is no draft's.
  desk.write(secret);
  const late = pick();
  desk.without();
  await desk.send(say);
  desk.write(words("to everyone"));
  waits[1]?.({ files });
  await late;
  assert.deepEqual([called[1]?.aborted, sent.at(-1), desk.draft], [true, secret, words("to everyone")]);

  // One that did not go lies apart where the one being written, though empty yet, has files coming.
  let answer!: (outcome: Outcome) => void;
  desk.write(secret);
  const sending = desk.send(by(() => new Promise((resolve) => (answer = resolve))));
  const last = pick();
  answer({ why: "Wait a moment." });
  await sending;
  waits[2]?.({ files, why: "b.txt is empty." });
  await last;
  assert.deepEqual([desk.draft, desk.unsent.map(({ draft }) => draft), desk.last], [words("", { files }), [secret], { why: "b.txt is empty." }]);
});

test("what was written before it was known which thread it is in is that thread's once it is known, beside what lay there", () => {
  const { drafts, held } = host();
  drafts.at("one").write(words("from before", { aside: true }));
  const desk = drafts.at(dayOf(7));
  desk.shows = () => {};
  desk.write(words("typed now"));
  assert.deepEqual(drafts.days(), [7]);
  drafts.binds(dayOf(7), "one");
  // The one that is on the screen stays there, with its words.
  assert.equal(drafts.at("one"), desk);
  assert.deepEqual([desk.draft, desk.unsent.map(({ draft }) => draft), drafts.days()], [words("typed now"), [words("from before", { aside: true })], []]);
  assert.equal(held(), '[["one","from before",true],["one","typed now",false]]');
});

test("nothing is kept of a thread its person sits in no more, nor given back to it by an answer that comes later", async () => {
  const { drafts, held } = host();
  const desk = drafts.at("one");
  let answer!: (outcome: Outcome) => void;
  desk.write(words("private", { aside: true }));
  const sending = desk.send(by(() => new Promise((resolve) => (answer = resolve))));
  desk.write(words("more"));
  drafts.at("two").write(words("stays"));
  drafts.keeps((thread) => thread !== "one");
  answer({ why: "You sit there no more." });
  await sending;
  desk.write(words("late"));
  assert.deepEqual([desk.isOver, desk.held(), held()], [true, [], '[["two","stays",false]]']);
  // Let in again, they begin anew.
  assert.deepEqual([drafts.at("one").isOver, drafts.at("one").held()], [false, []]);
});

test("what the host held in another shape is taken for no words", () => {
  for (const held of ["half a thought", "{}", '["one"]', '[["one",1,false]]', '[["one","text"]]']) {
    const { drafts } = host();
    drafts.restore(held);
    assert.deepEqual(drafts.at("one").held(), [], held);
  }
});

test("what is sent while another is on its way is said after it, in the order it was sent, each under a key of its own", async () => {
  const desk = host().drafts.at("one");
  const { asked, say, said } = home();
  const outcomes: (Outcome | undefined)[] = [];
  for (const text of ["first", "second", "third"]) {
    desk.write(words(text));
    void desk.send(say).then((outcome) => void outcomes.push(outcome));
  }
  await settled();
  // One at a time: the home has the order they were sent in, whatever each takes.
  assert.deepEqual([said(), desk.going.map(({ draft, left }) => [draft.text, left]), desk.draft], [["first"], [["first", true], ["second", false], ["third", false]], words("")]);
  for (const nth of [0, 1, 2]) {
    asked[nth]!.answer({ message: `m${nth}` });
    await settled();
  }
  assert.deepEqual([said(), outcomes, desk.going], [["first", "second", "third"], [{ message: "m0" }, { message: "m1" }, { message: "m2" }], []]);
  assert.equal(new Set(asked.map(({ key }) => key)).size, 3);
});

test("those that were sent after one that was refused, or of which nobody knows, wait for their writer: they go on in order once that is sent again, and as it is let go of", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  for (const how of ["refused", "not known"]) {
    for (const then of ["sent again", "let go of"]) {
      const desk = host().drafts.at("one");
      const { asked, say, said } = home();
      for (const text of ["first", "second", "third"]) {
        desk.write(words(text));
        void desk.send(say);
      }
      desk.write(words("being written"));
      await settled();
      asked[0]!.answer(how === "refused" ? { why: "Too long." } : LOST);
      await settled();
      t.mock.timers.tick(300);
      await settled();
      // It lies apart, whatever is in the box, and nothing behind it is said: a later one can mean something else without it.
      const given = how === "refused" ? { draft: words("first"), why: "Too long." } : { draft: words("first"), why: UNKNOWN, lost: true };
      const name = `${how}, then ${then}`;
      assert.deepEqual([said(), desk.unsent, desk.holds, desk.going.map(({ draft, left }) => [draft.text, left]), desk.draft], [["first"], [given], given, [["second", false], ["third", false]], words("being written")], name);
      // What is sent meanwhile waits behind them, and one of them is taken back as any that waits.
      void desk.send(say);
      desk.back(desk.going[1]!);
      await settled();
      assert.deepEqual([said(), desk.going.map(({ draft }) => draft.text), desk.draft], [["first"], ["second", "being written"], words("third")], name);
      if (then === "sent again") {
        void desk.send(say, desk.holds);
        await settled();
        // It is said first, in its place, and those behind it once it is answered.
        assert.deepEqual([said(), desk.holds, desk.going.map(({ draft }) => draft.text)], [["first", "first"], undefined, ["first", "second", "being written"]], name);
        asked[1]!.answer({ message: "m1" });
      } else desk.drop(desk.holds!);
      await settled();
      asked.at(-1)!.answer({ message: "m2" });
      await settled();
      assert.deepEqual(said().slice(-2), ["second", "being written"], name);
    }
  }
});

test("out of reach nothing is said: what is sent waits where it is seen, is held by the host, and goes by itself, once and in order, when the home is back", async () => {
  const { drafts, held } = host(Infinity, false);
  const desk = drafts.at("one");
  const { asked, say, said } = home();
  let shown = 0;
  desk.shows = () => void shown++;
  for (const text of ["line one", "line two"]) {
    desk.write(words(text));
    void desk.send(say);
  }
  await settled();
  assert.deepEqual([said(), desk.live, desk.going.map(({ draft, left }) => [draft.text, left]), desk.draft], [[], false, [["line one", false], ["line two", false]], words("")]);
  // Whoever loads the page again meanwhile finds both.
  assert.equal(held(), '[["one","line one",false],["one","line two",false]]');
  const before = shown;
  drafts.reach(true, false);
  // Its page is told that it is in reach, and says so.
  assert.ok(shown > before);
  await settled();
  assert.deepEqual(said(), ["line one"]);
  asked[0]!.answer({ message: "m1" });
  await settled();
  asked[1]!.answer({ message: "m2" });
  await settled();
  assert.deepEqual([said(), desk.going, desk.unsent, held()], [["line one", "line two"], [], [], ""]);
});

test("what waits out of reach is taken back whole, and is not said when the home is back", async () => {
  const { drafts } = host(Infinity, false);
  const desk = drafts.at("one");
  const { asked, say, said } = home();
  const secret = words("only for my Aqua", { aside: true, files });
  desk.write(secret);
  const first = desk.send(say);
  desk.write(words("the next"));
  const second = desk.send(say);
  await settled();
  const [one, other] = desk.going;
  desk.back(one!);
  // Where nothing was begun since it is written on, and whoever sent it hears that it did not go.
  assert.deepEqual([await first, desk.draft, desk.going.map(({ draft }) => draft.text)], [undefined, secret, ["the next"]]);
  desk.back(other!);
  assert.deepEqual([await second, desk.going, desk.unsent], [undefined, [], [{ draft: words("the next"), why: "You took this back before it was sent." }]]);
  drafts.reach(true, false);
  await settled();
  assert.deepEqual([said(), asked.length], [[], 0]);
});

test("one whose answer is lost with the connection is said again under the key it was said under, and stands as on its way until the home has answered", async () => {
  // Cut after the press and before the answer, the connection alone, and with it the session.
  for (const restarted of [false, true]) {
    const { drafts } = host();
    const desk = drafts.at("one");
    const { asked, say } = home();
    desk.write(words("did this go?"));
    const sending = desk.send(say);
    await settled();
    assert.equal(asked.length, 1);
    if (!restarted) drafts.reach(false, false);
    // A session that began anew answers what waited in the one before as lost, and is in reach at once.
    else drafts.reach(true, true);
    asked[0]!.answer(LOST);
    await settled();
    // Nothing is given back, and nothing says that it was not sent: it has left, and cannot be taken back.
    assert.deepEqual([desk.going.map(({ draft, left }) => [draft.text, left]), desk.unsent, desk.draft, desk.last], [[["did this go?", true]], [], words(""), undefined]);
    desk.back(desk.going[0]!);
    assert.equal(desk.going.length, 1);
    drafts.reach(true, false);
    await settled();
    assert.deepEqual([asked.length, asked[1]?.key === asked[0]!.key, asked[1]?.text], [2, true, "did this go?"]);
    asked[1]!.answer({ message: "m1" });
    assert.deepEqual([await sending, desk.going, desk.unsent], [{ message: "m1" }, [], []]);
  }
});

test("one that its host took no more, in a session that was over, never left: it waits as one that was not said, may be taken back, and is said in the next session by itself", async () => {
  const OVER = { why: "This session is over.", later: true } as const;
  // The next session is told of after the refusal, or was told of before it came.
  for (const told of ["after", "before"]) {
    const { drafts } = host();
    const desk = drafts.at("one");
    const { asked, say } = home();
    desk.write(words("too late for that session"));
    const sending = desk.send(say);
    await settled();
    if (told === "before") drafts.reach(true, true);
    asked[0]!.answer(OVER);
    await settled();
    if (told === "after") {
      // In reach, and not said: nothing is given back, and nothing says that nobody knows.
      assert.deepEqual([asked.length, desk.going.map(({ draft, left }) => [draft.text, left]), desk.unsent, desk.last], [1, [["too late for that session", false]], [], undefined]);
      drafts.reach(true, true);
      await settled();
    }
    assert.deepEqual([asked.length, asked[1]?.key === asked[0]!.key], [2, true], told);
    asked[1]!.answer({ message: "m1" });
    assert.deepEqual([await sending, desk.going, desk.unsent], [{ message: "m1" }, [], []], told);
  }
  // While it waits for that session it is taken back as any that waits.
  const { drafts } = host();
  const desk = drafts.at("one");
  const { asked, say } = home();
  desk.write(words("not after all"));
  void desk.send(say);
  await settled();
  asked[0]!.answer(OVER);
  await settled();
  desk.back(desk.going[0]!);
  drafts.reach(true, true);
  await settled();
  assert.deepEqual([asked.length, desk.going, desk.draft], [1, [], words("not after all")]);
});

test("one that had left as the application was loaded anew comes back as one of which nobody knows whether it was sent, and one that waited as one that was not", async () => {
  const { drafts, held: hosted } = host();
  const desk = drafts.at("one");
  const { say } = home();
  desk.write(words("on its way"));
  void desk.send(say);
  await settled();
  drafts.reach(false, false);
  desk.write(words("waits"));
  void desk.send(say);
  await settled();
  const held = hosted();
  assert.deepEqual(JSON.parse(held), [["one", "on its way", false, true], ["one", "waits", false]]);
  // The next application has what the host held, and no answer to wait for.
  const next = host().drafts;
  next.restore(held);
  assert.deepEqual([next.at("one").draft, next.at("one").unsent, next.at("one").last], [words("waits"), [{ draft: words("on its way"), why: UNKNOWN, lost: true }], undefined]);
  // Where it is what is written on, the box says so.
  const alone = host().drafts;
  alone.restore(JSON.stringify([["one", "on its way", false, true]]));
  assert.deepEqual([alone.at("one").draft, alone.at("one").unsent, alone.at("one").last], [words("on its way"), [], { why: UNKNOWN }]);
  // What another release held in a way this one does not read is not taken for it.
  const other = host().drafts;
  other.restore(JSON.stringify([["one", "odd", false, "yes"], ["one", "plain", false]]));
  assert.deepEqual([other.at("one").draft, other.at("one").unsent], [words("plain"), []]);
});

test("one whose answer is lost again and again goes on under its key for as long as the connection is what lost it", async () => {
  const { drafts } = host();
  const desk = drafts.at("one");
  const { asked, say } = home();
  desk.write(words("through a tunnel"));
  void desk.send(say);
  for (let nth = 0; nth < 3; nth++) {
    await settled();
    drafts.reach(false, false);
    asked[nth]!.answer(LOST);
    await settled();
    assert.equal(asked.length, nth + 1);
    drafts.reach(true, false);
  }
  await settled();
  assert.deepEqual([asked.length, new Set(asked.map(({ key }) => key)).size, desk.unsent], [4, 1, []]);
});

test("one whose answer is lost while the home stayed in reach is given back as one nobody knows of, and is not said again by itself", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  for (const next of [undefined, words("meanwhile")]) {
    const { drafts } = host();
    const desk = drafts.at("one");
    const { asked, say } = home();
    desk.write(words("did this go?"));
    const sending = desk.send(say);
    if (next) desk.write(next);
    await settled();
    asked[0]!.answer(LOST);
    await settled();
    // A host tells of a lost answer first, and that the home is away right after: that word is waited for, for a moment.
    assert.deepEqual([desk.going.length, desk.unsent, desk.last], [1, [], undefined]);
    t.mock.timers.tick(300);
    assert.deepEqual(await sending, LOST);
    await settled();
    const given = { draft: words("did this go?"), why: UNKNOWN, lost: true };
    assert.deepEqual([asked.length, desk.going, desk.draft, desk.unsent, desk.last], next ? [1, [], next, [given], undefined] : [1, [], words("did this go?"), [], { why: UNKNOWN }]);
    drafts.reach(false, false);
    drafts.reach(true, false);
    await settled();
    assert.equal(asked.length, 1);
  }
});

test("an answer that is lost a moment before its host says that the home is away is lost with the connection: it is said again, and nobody is told", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const { drafts } = host();
  const desk = drafts.at("one");
  const { asked, say } = home();
  desk.write(words("as the computer is locked"));
  void desk.send(say);
  await settled();
  asked[0]!.answer(LOST);
  await settled();
  drafts.reach(false, false);
  await settled();
  t.mock.timers.tick(300);
  await settled();
  assert.deepEqual([asked.length, desk.going.map(({ draft, left }) => [draft.text, left]), desk.unsent, desk.last], [1, [["as the computer is locked", true]], [], undefined]);
  drafts.reach(true, true);
  await settled();
  assert.deepEqual([asked.length, asked[1]?.key === asked[0]!.key], [2, true]);
});

test("what one is said as is made once, at its first saying, and it is said again as that to the letter", async () => {
  const { drafts } = host();
  const desk = drafts.at("one");
  const { asked, say } = home();
  desk.write(words("did this go?"));
  void desk.send(say);
  for (const nth of [0, 1]) {
    await settled();
    drafts.reach(false, false);
    asked[nth]!.answer(nth === 0 ? LOST : { why: "The session this was asked in is over.", later: true });
    drafts.reach(true, true);
  }
  await settled();
  assert.deepEqual(asked.map(({ key, said }) => [key === asked[0]!.key, said === asked[0]!.said]), [[true, true], [true, true], [true, true]]);
});

test("one that nobody knows of is said under its first key and as it was said by whoever sends it again unchanged, from the box or from where it lies apart, and under a new one once its words are others", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  for (const how of ["from the box", "apart", "with other words"]) {
    const { drafts } = host();
    const desk = drafts.at("one");
    const { asked, say } = home();
    desk.write(words("did this go?"));
    void desk.send(say);
    if (how === "apart") desk.write(words("meanwhile"));
    await settled();
    asked[0]!.answer(LOST);
    await settled();
    t.mock.timers.tick(300);
    await settled();
    if (how === "with other words") desk.write({ ...desk.draft, text: "did this go? I ask again" });
    else if (how === "from the box") desk.write({ ...desk.draft });
    void desk.send(say, how === "apart" ? desk.unsent[0] : undefined);
    await settled();
    const same = how !== "with other words";
    assert.deepEqual([asked.length, asked[1]?.key === asked[0]!.key, asked[1]?.said === asked[0]!.said], [2, same, same], how);
  }
});

test("one the home said nothing of, for trouble of its own or because it is still at it, is kept and asked again after a while that grows, and as the home is told of", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const BUSY = { why: "Your CYFR is closing.", again: true } as const;
  const { drafts } = host();
  const desk = drafts.at("one");
  const { asked, say } = home();
  desk.write(words("into a home that closes"));
  const sending = desk.send(say);
  desk.write(words("the next"));
  void desk.send(say);
  await settled();
  asked[0]!.answer(BUSY);
  await settled();
  // The only saying came to nothing: it never left, says what the home said, and the next waits behind it.
  assert.deepEqual([asked.length, desk.going.map(({ draft, left, why }) => [draft.text, left, why]), desk.unsent, desk.last], [1, [["into a home that closes", false, BUSY.why], ["the next", false, undefined]], [], undefined]);
  t.mock.timers.tick(999);
  await settled();
  assert.equal(asked.length, 1);
  t.mock.timers.tick(1);
  await settled();
  assert.deepEqual([asked.length, asked[1]?.key === asked[0]!.key, asked[1]?.said === asked[0]!.said], [2, true, true]);
  // Twice as long the second time, and at once as the home is told of.
  asked[1]!.answer(BUSY);
  await settled();
  t.mock.timers.tick(1_999);
  await settled();
  assert.equal(asked.length, 2);
  drafts.reach(true, false);
  await settled();
  assert.equal(asked.length, 3);
  // Lost once, it may have been said: from then on it is taken back no more, whatever the home says of its own trouble.
  drafts.reach(false, false);
  asked[2]!.answer(LOST);
  drafts.reach(true, false);
  await settled();
  asked[3]!.answer({ why: "This is still being done. Ask again in a moment.", again: true });
  await settled();
  assert.deepEqual(desk.going.map(({ draft, left }) => [draft.text, left]), [["into a home that closes", true], ["the next", false]]);
  t.mock.timers.tick(1_000);
  await settled();
  asked[4]!.answer({ message: "m1" });
  assert.deepEqual(await sending, { message: "m1" });
  await settled();
  assert.deepEqual([asked.length, asked[5]?.text, desk.going[0]?.why], [6, "the next", undefined]);
});

test("one that may have been said is taken back no more: where the home is still at it, and where it met trouble after the connection turned, since its host says a call again by itself over a new line", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  for (const how of ["still at it", "trouble after the line fell", "trouble alone"]) {
    const { drafts } = host();
    const desk = drafts.at("one");
    const { asked, say } = home();
    desk.write(words("may stand there already"));
    void desk.send(say);
    await settled();
    if (how === "trouble after the line fell") {
      drafts.reach(false, false);
      drafts.reach(true, false);
    }
    asked[0]!.answer(how === "still at it" ? { why: "This is still being done. Ask again in a moment.", again: true, begun: true } : { why: "Your CYFR is closing.", again: true });
    await settled();
    const left = how !== "trouble alone";
    assert.deepEqual(desk.going.map(({ draft, left }) => [draft.text, left]), [["may stand there already", left]], how);
    desk.back(desk.going[0]!);
    assert.deepEqual([desk.going.length, desk.draft], left ? [1, words("")] : [0, words("may stand there already")], how);
  }
});

test("the next goes at once after one that the home is asked again for is taken back, and is asked again after a while of its own", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const BUSY = { why: "Your CYFR is closing.", again: true } as const;
  const { drafts } = host();
  const desk = drafts.at("one");
  const { asked, say, said } = home();
  for (const text of ["first", "second"]) {
    desk.write(words(text));
    void desk.send(say);
  }
  await settled();
  // Asked three times, the home is left alone for four seconds.
  for (const [nth, wait] of [[0, 1_000], [1, 2_000]] as const) {
    asked[nth]!.answer(BUSY);
    await settled();
    t.mock.timers.tick(wait);
    await settled();
  }
  asked[2]!.answer(BUSY);
  await settled();
  assert.deepEqual(said(), ["first", "first", "first"]);
  desk.back(desk.going[0]!);
  await settled();
  assert.deepEqual([said().at(-1), desk.going.map(({ draft }) => draft.text), desk.draft], ["second", ["second"], words("first")]);
  asked[3]!.answer(BUSY);
  await settled();
  t.mock.timers.tick(1_000);
  await settled();
  assert.equal(said().length, 5);
});

test("a first key that the home has refused is dropped: sent again, what nobody knew of is another call", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const { drafts } = host();
  const desk = drafts.at("one");
  const { asked, say } = home();
  desk.write(words("into a full storage"));
  void desk.send(say);
  await settled();
  asked[0]!.answer(LOST);
  await settled();
  t.mock.timers.tick(300);
  await settled();
  // Sent again as it is, under its first key: the home has it, and refuses it.
  void desk.send(say);
  await settled();
  asked[1]!.answer({ why: "There is no room left." });
  await settled();
  assert.deepEqual([asked[1]!.key === asked[0]!.key, desk.draft, desk.last], [true, words("into a full storage"), { why: "There is no room left." }]);
  // Room is made, and it is sent once more: under that key the home would refuse it for as long as it keeps the key.
  void desk.send(say);
  await settled();
  assert.deepEqual([asked.length, asked[2]!.key === asked[0]!.key, asked[2]!.said === asked[0]!.said], [3, false, false]);
});

test("what waits for a thread its person sits in no more is not said, and what had left is answered to nobody there", async () => {
  const { drafts, held } = host(Infinity, false);
  const desk = drafts.at("one");
  const { asked, say } = home();
  desk.write(words("never said"));
  const waiting = desk.send(say);
  await settled();
  drafts.keeps(() => false);
  assert.deepEqual([await waiting, desk.isOver, desk.going, held()], [undefined, true, [], ""]);
  drafts.reach(true, false);
  await settled();
  assert.equal(asked.length, 0);
});

test("forgotten, nothing that was written lies anywhere: not at the host, not on a desk that was open, and not on the one that is opened next", () => {
  const { drafts, held } = host();
  const [one, other] = [drafts.at("one"), drafts.at("other")];
  one.write(words("a line"));
  other.write(words("and"));
  other.gives({ draft: words("one that did not go"), why: "Not now." });
  other.write(words("and another"));
  for (const kept of ["a line", "and another", "one that did not go"]) assert.ok(held().includes(kept), kept);
  drafts.forget();
  assert.deepEqual([held(), one.draft, other.draft, other.unsent, one.isOver], ["", words(""), words(""), [], true]);
  // What is written on a desk that was open then goes nowhere.
  one.write(words("late"));
  assert.deepEqual([held(), one.draft], ["", words("")]);
  assert.deepEqual([drafts.at("one").draft, drafts.at("one") === one], [words(""), false]);
});
