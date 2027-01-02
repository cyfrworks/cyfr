// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The walkthrough: which steps a person is shown and what each says, where a
// step's box stands, who is offered it, how far they came being kept with them
// and "done" for good, that nothing is shown before it is read whom it is
// said to, and that it takes no keyboard and lies over no card of CYFR's own.

import assert from "node:assert/strict";
import { test } from "node:test";

import { APPEARANCE_PATH, Appearance } from "../src/appearance.ts";
import { el } from "../src/dom.ts";
import { help } from "../src/help.ts";
import type { Ground } from "../src/parts.ts";
import type { Place } from "../src/places.ts";
import { standingsOf } from "../src/standings.ts";
import { type Told, boxPlace, steps, walkthrough } from "../src/walkthrough.ts";
import { later } from "./canvas.ts";
import { FakeKernel, refusal } from "./home.ts";
import { type Page, happens, page, painted, settle } from "./page.ts";

type Json = Record<string, any>;

/** What was asked of the home is answered, and the screen is drawn once more: something of the page moved. */
const turns = async () => {
  for (let turn = 0; turn < 8; turn++) await settle();
  happens("resize");
  painted();
};
const box = (x: number, y: number, width: number, height: number) => ({ x, y, width, height });

/** Everyone the steps are said to: who runs the CYFR or not, with their Aqua in each state, in a browser and in the app, on a thread with a canvas and on one without. */
const EVERYONE: Told[] = [true, false].flatMap((runs) =>
  (["set_up", "unset", "unread"] as const).flatMap((stands) => [true, false].flatMap((bar) => [true, false].flatMap((canvas) => [{ runs, stands, bar, canvas }, { runs, stands, bar, canvas, invited: "Mira" }]))),
);

test("nobody is shown more than seven steps, and each is a title and a few short sentences", () => {
  for (const told of EVERYONE) {
    const shown = steps(told);
    // The name of a CYFR opens its person's others in the app alone, and a thread that nothing was said in has no canvas to point at. A guest without a key has one step in the place of the two in Settings.
    const isGuest = !told.runs && told.stands === "unset";
    assert.equal(shown.length, (isGuest ? 4 : 5) + Number(told.canvas) + Number(!told.bar), JSON.stringify(told));
    assert.ok(shown.length <= 7);
    for (const step of shown) {
      const [title, words] = step.says(told);
      assert.ok(title.length <= 28 && !/[.:]$/.test(title), title);
      assert.ok((words.match(/[.!?](?= |$)/g) ?? []).length <= 3 && words.length <= 170, words);
      assert.ok(step.targets(told).length > 0);
      // The words CYFR uses (design/words.md): no older ones, and nothing of how it is made.
      assert.doesNotMatch(`${title} ${words}`, /\b(?:no more|anew|whoever|could not|workspace|tincture|brain|vault|operator|home|tour|card)\b/i);
    }
  }
});

/** What somebody is told whom Mira shares a key with that goes to a service, while nobody is their Aqua. */
const SHARED = "Mira shares a key for OpenAI with you. Use it, and your Aqua can reply.";

test("the first and the last step say how their Aqua stands: to whoever runs this CYFR, and to somebody who was invited, who is told whom to ask", () => {
  const ends = (told: Told) => {
    const shown = steps(told);
    return { first: shown[0]!.says(told), last: shown.at(-1)!.says(told), at: shown.at(-1)!.targets(told), places: shown.map((step) => step.to({ page: "thread" })?.page ?? "thread") };
  };
  const own = ends({ runs: true, stands: "unset", bar: true, canvas: true });
  assert.equal(own.first[1], "Your assistant. You write to it here once it is set up. The last step shows you where.");
  assert.deepEqual([own.last, own.at], [["Set up your Aqua", "Connect a program or a key here. One is enough."], ["#aqua-connect"]]);
  assert.deepEqual(own.places.slice(-2), ["settings", "settings"]);
  // A guest is told at once, is led to no page of Settings, and ends at what today's thread has them ask, or at its line of an Aqua that couldn't answer where that is gone.
  const guest = ends({ runs: false, stands: "unset", bar: true, canvas: true, invited: "Mira" });
  assert.equal(guest.first[1], "Your assistant. Ask Mira to share a key, or set up your own (OpenCode is free, no account needed), and it’ll reply here.");
  assert.deepEqual([guest.last, guest.at], [["Your Aqua isn’t set up yet", "Ask Mira to share a key, or set up your own under Settings → Your Aqua. OpenCode is free and needs no account."], [".its-aqua .acts button", ".turn"]]);
  assert.ok(guest.places.every((page) => page === "thread"));
  // Whoever invited them is gone, or nobody did.
  const alone = ends({ runs: false, stands: "unset", bar: true, canvas: true });
  assert.equal(alone.first[1], "Your assistant. Ask an administrator to share a key, or set up your own (OpenCode is free, no account needed), and it’ll reply here.");
  assert.match(alone.last[1], /^Ask an administrator of this CYFR to share a key, or set up your own under Settings → Your Aqua\. OpenCode is free and needs no account\.$/);
  // With a program ready, adding the first of the crew is what is left, for either: nobody is sent to ask for a key, and the step points at where that is done.
  for (const runs of [true, false]) {
    const left = ends({ runs, stands: "unset", ready: true, bar: true, canvas: true, invited: "Mira" });
    assert.deepEqual([left.first[1], left.last, left.at, left.places.at(-1)], ["Your assistant. You write to it here once it is set up. The last step shows you where.", ["Set up your Aqua", "Add your first crew member here. The first one is your Aqua."], ["#aqua-crew"], "settings"]);
  }
  // One that is set up is said to be, to either, and the step points at what says whether it can answer.
  for (const runs of [true, false]) {
    const ready = ends({ runs, stands: "set_up", bar: true, canvas: true, invited: "Mira" });
    assert.deepEqual([ready.first[1], ready.last, ready.at], ["Your assistant. Write to it here: it answers, remembers and makes things for you.", ["Your Aqua is set up", "It’s one of your crew. Make someone else your Aqua here, or look here if it ever doesn’t answer."], ["#aqua-connect"]]);
  }
  // Where that is not known, what is so for everybody: no answer is promised, and nothing asked for.
  for (const runs of [true, false]) {
    const unread = ends({ runs, stands: "unread", bar: true, canvas: true, invited: "Mira" });
    assert.deepEqual([unread.first[1], unread.last[0], unread.at], ["Your assistant. You write to it here.", "Your Aqua’s own page", ["#aqua-ready"]]);
  }
  // A key is shared with them that goes to a service, and nobody is their Aqua: they are told what today's thread tells them, at the first step and where it is used, and to ask nobody.
  for (const runs of [true, false]) {
    const shared = ends({ runs, stands: "unset", shared: SHARED, bar: true, canvas: true, invited: "Mira" });
    assert.deepEqual([shared.first[1], shared.last, shared.at, shared.places.slice(-2)], [SHARED, ["Set up your Aqua", SHARED], ["#aqua-connect"], ["settings", "settings"]]);
  }
});

test("a step stands beside what it points at and never over it, in the corner where no side has room, and in a hand above or below only", () => {
  const view = { left: 0, top: 0, right: 1280, bottom: 800 };
  const [width, height] = [352, 150];
  const over = (ring: Json, at: Json) => at.left < ring.right && at.left + width > ring.left && at.top < ring.bottom && at.top + height > ring.top;
  const strip = { left: 3, top: 60, right: 225, bottom: 400 };
  const beside = boxPlace({ ring: strip, width, height, view, hand: false });
  assert.deepEqual([beside.side, beside.left, over(strip, beside)], ["right", 239, false]);
  // What is at the screen's foot has it above.
  const composer = { left: 240, top: 700, right: 1260, bottom: 780 };
  const above = boxPlace({ ring: composer, width, height, view, hand: false });
  assert.deepEqual([above.side, above.top, over(composer, above)], ["above", 536, false]);
  // Of the sides it fits on, the one with the most room: a key at the screen's end has it at its left, and not beneath.
  const key = { left: 1095, top: 3, right: 1195, bottom: 49 };
  assert.equal(boxPlace({ ring: key, width, height, view, hand: false }).side, "left");
  // Along that side it is off what stands there to be pressed, if it can be: at the ring's end, or as far as it still meets the ring.
  const acts = { left: 300, top: 520, right: 872, bottom: 560 };
  const off = boxPlace({ ring: composer, clear: [acts], width, height, view, hand: false });
  assert.deepEqual([off.side, off.left, off.top, over(acts, off), over(composer, off)], ["above", 908, 536, false, false]);
  assert.ok(off.tip! >= 20 && off.tip! <= width - 34);
  // What it cannot be off it stands over, still beside the ring.
  const wide = { left: 240, top: 520, right: 1270, bottom: 690 };
  assert.deepEqual(boxPlace({ ring: composer, clear: [wide], width, height, view, hand: false }), above);
  // Its tip points into the step's own edge, whatever the ring's size.
  assert.ok(above.tip! >= 20 && above.tip! <= width - 34);
  // What fills the screen leaves no side: the corner at its foot, with no tip.
  const whole = { left: 3, top: 3, right: 1277, bottom: 797 };
  assert.deepEqual(boxPlace({ ring: whole, width, height, view, hand: false }), { left: 1280 - 16 - width, top: 800 - 16 - height });
  assert.deepEqual(boxPlace({ ring: undefined, width, height, view, hand: false }), { left: 912, top: 634 });
  // A phone: never beside, and never wider than the screen.
  const phone = { left: 0, top: 0, right: 390, bottom: 844 };
  const button = { left: 48, top: 6, right: 160, bottom: 42 };
  const held = boxPlace({ ring: button, width: 358, height, view: phone, hand: true });
  assert.deepEqual([held.side, held.left, held.top], ["below", 16, 56]);
  const rail = { left: 3, top: 790, right: 387, bottom: 841 };
  assert.equal(boxPlace({ ring: rail, width: 358, height, view: phone, hand: true }).side, "above");
});

/**
 * A workspace of the parts the steps point at, with a home that keeps the one file and says who of the person's crew is their Aqua. Nobody is where it is
 * `unset`, and Mira shares a key with them then that goes to the address `shared`, where one is named. Else Tom Hagen is, who uses a program, or a model
 * that a key of their own goes to where they are `keyed`.
 */
function shown({ file, unset = false, ready = false, keyed = false, shared, me = { administrator: true } as Json, bar = true, unreadable = false }: { file?: string; unset?: boolean; ready?: boolean; keyed?: boolean; shared?: string; me?: Json; bar?: boolean; unreadable?: boolean } = {}) {
  const body = page();
  const kept = { text: file, revision: file === undefined ? 0 : 3 };
  /** What the home waits for before it says how their Aqua stands, where it is made to. */
  const slow: { waits?: Promise<void> } = {};
  /** The program that their Aqua uses where it uses one, which says that it is signed in to whoever asks it. */
  const program = { program: "claude-code", command: "cyfr-claude-code claude", way: "brain", revision: 1, folder: { kept: { megabytes: 64 } }, environment: [], keys: [], sessions: [], ended: [] };
  const tom = { name: "tom", title: "Tom Hagen", brain: unset || keyed ? { model: { reagent: "r:local.model:1.0.0", model: "local" } } : { program: { name: "claude-code" } }, retired: false, revision: 1, text: "", tools: [] };
  /** Who of their crew is their Aqua, by name. */
  const aqua: { is?: string } = unset ? {} : { is: tom.name };
  const kernel = new FakeKernel({
    "file.list": ({ after }: Json) => (unreadable ? refusal("unavailable", "Not now.", "unavailable") : { files: { files: (kept.text === undefined ? [] : ["prism-appearance.json"]).filter((name) => name > after).map((name) => ({ file: { name, revision: kept.revision, size: 2, written_at: 1 } })) } }),
    "file.read": () => ({ piece: { content: { text: kept.text }, revision: kept.revision, size: Buffer.byteLength(kept.text ?? "") } }),
    "file.write": ({ path, content, seen }: Json) => {
      assert.equal(path, APPEARANCE_PATH);
      if (seen !== undefined && seen !== kept.revision) return { changed: { revision: kept.revision, size: 1 } };
      [kept.text, kept.revision] = [content.text, kept.revision + 1];
      return { written: { revision: kept.revision, size: content.text.length } };
    },
    "crew.list": async () => (await slow.waits, { crew: { aqua: { text: "", tools: [], revision: 1, shipped: true, ...aqua }, members: aqua.is === undefined ? [] : [tom] } }),
    "crew.inspect": ({ name }: Json) => (name === aqua.is ? { crew: { crew: { ...tom, offered: false, release: { revision: 1 } } } } : refusal("crew_member_not_found", "Nobody in your crew has that name.", "not_found")),
    // Where nobody is their Aqua they have no program either, unless one is `ready` for the first of their crew.
    "program.list": { programs: { programs: unset && !ready ? [] : [program] } },
    "program.status": { status: { program: "claude-code", revision: 1, installs: false, updates: true, is: "available", account: { is: "signed_in" } } },
    "entry.inspect": { entry: { described: { manifest: { needs: { key: { hosts: ["api.example.com"] } } } }, changes: {} } },
    "vault.list": { entries: { entries: keyed ? [{ entry: "ent_01a09fee-045b-770b-b745-a62792bb8790", name: "Model", kind: "api_key", state: "live", hosts: ["api.example.com"], revision: 1, disclosable: false }] : [], more: false } },
    "share.list": { shares: { yours: [], more: false, offered: shared === undefined ? [] : [{ share: "shr_01a09fee-045b-770b-b745-a62792bb8771", name: "Studio", kind: "api_key", hosts: [shared], owner: "usr_mira" }], given: [] } },
  });
  const appearance = new Appearance(kernel.as);
  const went: Place[] = [];
  let at: Place | undefined = { page: "thread" };
  let [covered, clock] = [false, 1000];
  const people = { me, name: (person: string) => (person === "usr_mira" ? "Mira" : person), others: async () => () => [], has: () => true };
  const ground = { kernel: kernel.as, people, appearance, go: (place: Place) => void (went.push(place), (at = place)), posture: () => "desk", bar } as unknown as Ground;
  const around = walkthrough(ground, { at: () => at, isCovered: () => covered, now: () => clock });
  const part = (name: string, rect: ReturnType<typeof box>, id?: string) => Object.assign(el("div", { class: name, ...(id && { id }) }) as unknown as Page, { rect });
  const parts = {
    composer: part("composer", box(240, 700, 1020, 80)),
    threads: part("thread-rows", box(8, 60, 204, 300)),
    canvas: part("canvas-way", box(1100, 8, 90, 36)),
    rail: part("rail", box(8, 560, 204, 200)),
    name: part("home-way", box(8, 8, 204, 40)),
    secures: part("secures", box(240, 100, 200, 40)),
    connect: part("aqua-step", box(480, 160, 600, 200), "aqua-connect"),
    // The second step of the set-up, which is on the page while nobody is the Aqua.
    crew: part("aqua-step", box(480, 380, 600, 240), "aqua-crew"),
    ready: part("pill", box(700, 60, 80, 24), "aqua-ready"),
  };
  // What the page of a thread that nothing was said in has a guest do first: ask whoever invited them, which is there once it is known who did, or set their Aqua up.
  const [asks, sets] = [Object.assign(el("button", {}, "Ask Mira for one") as unknown as Page, { rect: box(560, 480, 150, 36) }), Object.assign(el("button", {}, "Set up your Aqua") as unknown as Page, { rect: box(720, 480, 150, 36) })];
  const acts = Object.assign(el("div", { class: "acts" }) as unknown as Page, { rect: box(560, 480, 310, 36) });
  acts.append(asks, sets);
  const first = el("div", { class: "its-aqua" }) as unknown as Page;
  first.append(acts);
  // The thread's own line of a turn, which says that an Aqua couldn't answer and is not there while nothing is to be said.
  const turn = Object.assign(el("div", { class: "turn", hidden: "" }) as unknown as Page, { rect: box(420, 600, 660, 40) });
  const main = el("main", { tabindex: "-1" }) as unknown as Page;
  const element = around.element as unknown as Page;
  body.append(element, ...Object.values(parts), first, turn, main);
  const [frame, ring, drawn, said] = [element.classed("walkthrough-box")[0]!, element.classed("walkthrough-ring")[0]!, element.classed("walkthrough-drawn")[0]!, element.classed("unseen")[0]!];
  frame.rect = box(0, 0, 352, 150);
  const reads = async () => {
    appearance.reach(true);
    around.offers();
    await turns();
  };
  return {
    body, kernel, appearance, around, element, frame, ring, parts, asks, first, turn, main, went, reads, slow,
    /** They add Tom Hagen to their crew, who is their Aqua as the first of it. */
    adds: () => void (aqua.is = tom.name),
    /** A page of theirs asks the program how it stands, as its own page does. */
    asked: async () => {
      const standings = standingsOf(kernel.as);
      // Nothing is asked for a page that is not there.
      standings.watch(() => {});
      standings.asks([program as never]);
      await turns();
    },
    /** What a screen reader is told, and whether nothing of it is drawn. */
    said: () => said.textContent,
    isGone: () => drawn.hidden,
    /** The key of a page's help that begins it, in a help that is open. */
    helped: () => {
      const helps = help({ asks: { open() {}, copy() {} } }, "What to do here first.") as unknown as Page;
      body.append(helps);
      helps.open = true;
      return { helps, starts: helps.button("Show me around") };
    },
    /** Another window of theirs wrote this to the file. */
    elsewhere: (around: number | "done") => void ([kept.text, kept.revision] = [JSON.stringify({ version: 1, theme: "system", lens: "studio", around }), kept.revision + 1]),
    title: () => frame.tagged("h2")[0]!.textContent,
    words: () => frame.tagged("p")[0]!.textContent,
    count: () => frame.classed("walkthrough-count")[0]!.textContent,
    keys: () => (frame.tagged("footer")[0]?.hidden ? [] : frame.tagged("button").filter((made) => !made.hidden).map((made) => made.textContent)),
    press: async (label: string) => {
      frame.button(label).focus();
      frame.button(label).click();
      await turns();
    },
    isDrawn: () => !drawn.hidden && frame.hasAttribute("data-placed"),
    kept: () => (kept.text === undefined ? undefined : JSON.parse(kept.text).around),
    covers: (on: boolean) => void (covered = on),
    passes: (ms: number) => void (clock += ms),
  };
}

test("whoever is new is offered it once, beside the message box: the step is said and takes no keyboard", async () => {
  const on = shown({ keyed: true });
  assert.equal(on.isGone(), true, "nothing is shown before it is read how far they came");
  // Where a step is said is in the page before any step is: a screen reader hears what changes in a status, and not one that comes with its words.
  const status = on.element.classed("unseen")[0]!;
  assert.deepEqual([status.getAttribute("role"), status.checkVisibility(), on.said()], ["status", true, ""]);
  await on.reads();
  assert.deepEqual([on.isDrawn(), on.title(), on.count(), on.keys()], [true, "This is your Aqua", "1 of 6", ["Skip", "Next"]]);
  assert.equal(on.words(), "Your assistant. Write to it here: it answers, remembers and makes things for you.");
  // It stands above the box, which is at the screen's foot, and the ring is round the box.
  assert.deepEqual([on.frame.style.top, on.ring.style.left, on.ring.style.top, on.ring.style.width, on.ring.style.height], ["531px", "235px", "695px", "1030px", "90px"]);
  assert.equal(on.ring.hasAttribute("data-placed"), true);
  // It is said as it is drawn, and the keyboard is where it was.
  assert.equal(on.said(), "This is your Aqua. Your assistant. Write to it here: it answers, remembers and makes things for you.");
  assert.equal(document.activeElement, on.body as unknown);
  assert.equal(on.frame.getAttribute("aria-label"), "Show me around");
  // It stands first in the page, so that a keyboard meets it first.
  assert.equal(on.body.firstElementChild, on.element);
  // Nothing is written of a step that nobody pressed, and nothing is gone to.
  assert.deepEqual([on.kept(), on.went], [undefined, []]);
});

test("an offer follows nobody: it is drawn only where what it points at is", async () => {
  const on = shown();
  on.parts.composer.hidden = true;
  await on.reads();
  on.passes(60_000);
  await turns();
  assert.deepEqual([on.isDrawn(), on.ring.hasAttribute("data-placed"), on.said()], [false, false, ""]);
  on.parts.composer.hidden = false;
  await turns();
  assert.deepEqual([on.isDrawn(), on.said()], [true, "This is your Aqua. Your assistant. You write to it here."]);
});

test("who left it or finished it is shown it no more, and one whose file cannot be read is shown nothing", async () => {
  for (const given of [{ file: JSON.stringify({ version: 1, theme: "dark", lens: "studio", around: "done" }) }, { unreadable: true }]) {
    const on = shown(given);
    await on.reads();
    assert.equal(on.isGone(), true, JSON.stringify(given));
  }
});

test("Next, Back and Done move it, each step goes where its thing is, and how far its person came is kept with them", async () => {
  const on = shown({ unset: true, bar: false });
  await on.reads();
  assert.equal(on.count(), "1 of 7");
  assert.match(on.words(), /once it is set up\. The last step shows you where\.$/);
  // The ring and the words move in one frame: nothing was painted since the press.
  on.frame.button("Next").focus();
  on.frame.button("Next").click();
  assert.deepEqual([on.title(), on.ring.style.left, on.ring.style.width, on.said()], ["Today and your threads", "3px", "214px", "Today and your threads. Today is your thread with your Aqua, a new one each day. Your other threads are listed with it, and the ones you share with people here."]);
  await turns();
  assert.deepEqual([on.title(), on.count(), on.keys(), on.kept()], ["Today and your threads", "2 of 7", ["Back", "Skip", "Next"], 1]);
  // The keyboard stays with the key that was pressed.
  assert.equal(document.activeElement, on.frame.button("Next") as unknown);
  assert.deepEqual([on.frame.style.left, on.frame.style.top], ["231px", "55px"], "beside the list, to its right");
  await on.press("Back");
  assert.deepEqual([on.count(), on.kept()], ["1 of 7", 0]);
  // Back is gone with the first step, and the keyboard is at the step's main key.
  assert.equal(document.activeElement, on.frame.button("Next") as unknown);
  const titles = [on.title()];
  for (let step = 1; step < 7; step++) {
    await on.press("Next");
    titles.push(on.title());
  }
  assert.deepEqual(titles, ["This is your Aqua", "Today and your threads", "Every thread has a canvas", "Entries, Automation, Files", "Your CYFRs", "Security", "Set up your Aqua"]);
  // The first five are of the thread's page, which is open; Security and their Aqua are in Settings.
  assert.deepEqual(on.went, [{ page: "settings", section: "devices" }, { page: "settings", section: "aqua" }]);
  assert.deepEqual([on.count(), on.keys(), on.kept(), on.ring.style.left], ["7 of 7", ["Back", "Done"], 6, "475px"]);
  await on.press("Done");
  assert.deepEqual([on.isGone(), on.kept(), on.said()], [true, "done", ""]);
  // Whoever had the keyboard in the step has it on the page.
  assert.equal(document.activeElement, on.main as unknown);
  // Another browser of theirs reads the same.
  assert.equal(JSON.parse((on.kernel.asked("file.write").at(-1) as Json).content.text).theme, "system", "what else the file holds stays");
});

test("Skip, and Escape in the step, leave it for good", async () => {
  for (const leaves of ["Skip", "Escape"]) {
    const on = shown();
    await on.reads();
    if (leaves === "Skip") await on.press("Skip");
    else {
      on.frame.button("Next").focus();
      on.frame.dispatch("keydown", { key: "Escape" });
      await turns();
    }
    assert.deepEqual([on.isGone(), on.kept()], [true, "done"], leaves);
  }
});

test("somebody who was invited and has no key is told at the first step whom to ask, and ends on today's thread at what has them ask", async () => {
  const on = shown({ unset: true, me: { administrator: false, invited_by: "usr_mira" } });
  await on.reads();
  assert.deepEqual([on.words(), on.count()], ["Your assistant. Ask Mira to share a key, or set up your own (OpenCode is free, no account needed), and it’ll reply here.", "1 of 5"]);
  const titles = [on.title()];
  for (let step = 1; step < 5; step++) {
    await on.press("Next");
    titles.push(on.title());
  }
  assert.deepEqual(titles, ["This is your Aqua", "Today and your threads", "Every thread has a canvas", "Entries, Automation, Files", "Your Aqua isn’t set up yet"]);
  assert.deepEqual([on.words(), on.keys(), on.went], ["Ask Mira to share a key, or set up your own under Settings → Your Aqua. OpenCode is free and needs no account.", ["Back", "Done"], []], "no page of Settings is opened for them");
  // The ring is round the key that asks whoever invited them.
  assert.deepEqual([on.ring.style.left, on.ring.style.width], ["555px", "160px"]);
  // Whoever invited them is gone: the ring is round what the page shows in that key's place.
  on.asks.hidden = true;
  await turns();
  assert.deepEqual([on.ring.style.left, on.ring.style.width], ["715px", "160px"]);
  // They have written already, and that page is gone. The box writes to the Aqua that has no key, so nothing has a ring: the step is in the corner, and leads nowhere.
  on.first.hidden = true;
  on.passes(700);
  await turns();
  assert.deepEqual([on.ring.hasAttribute("data-placed"), on.frame.style.left, on.frame.style.top, on.keys()], [false, "912px", "634px", ["Back", "Done"]]);
  // The thread says in a line of its own that their Aqua couldn't answer: the ring is round that.
  on.turn.hidden = false;
  await turns();
  assert.deepEqual([on.ring.hasAttribute("data-placed"), on.ring.style.left, on.ring.style.top], [true, "415px", "595px"]);
});

test("a thread that has no canvas, and no way to one, has no step for it", async () => {
  const on = shown({ bar: false });
  on.parts.canvas.hidden = true;
  await on.reads();
  assert.equal(on.count(), "1 of 6");
  await on.press("Next");
  await on.press("Next");
  assert.deepEqual([on.title(), on.count()], ["Entries, Automation, Files", "3 of 6"]);
  // What was reached is kept by the step it is, so another screen continues at the same thing.
  assert.equal(on.kept(), 3);
});

test("an Aqua is said to be set up where its own page says that it is ready, by that page's rule: with a key that goes to its model, or by a program that is known to be ready", async () => {
  const [ready, open] = ["Your assistant. Write to it here: it answers, remembers and makes things for you.", "Your assistant. You write to it here."];
  for (const [given, isAsked, first, title, at] of [[{ keyed: true }, false, ready, "Your Aqua is set up", "475px"], [{}, false, open, "Your Aqua’s own page", "695px"], [{}, true, ready, "Your Aqua is set up", "475px"]] as const) {
    const on = shown(given);
    if (isAsked) await on.asked();
    await on.reads();
    assert.equal(on.words(), first, title);
    for (let step = 1; step < 6; step++) await on.press("Next");
    // One that is set up has what it uses at the head of its page, with how that stands: that is pointed at. Of one that is not known, the page's own word is.
    assert.deepEqual([on.title(), on.ring.style.left], [title, at], title);
    // The walkthrough asks no program how it stands: that starts the program, and is its own page's to do.
    assert.equal(on.kernel.asked("program.status").length, Number(isAsked), title);
  }
});

test("a page opened again continues from the step that was reached, and what is elsewhere is said with the way there", async () => {
  // They came as far as the step of the CYFR's name, in the app. A browser has no such step, and continues at the one after it.
  const on = shown({ file: JSON.stringify({ version: 1, theme: "system", lens: "studio", around: 4 }) });
  // Security's key is not on a thread's page.
  on.parts.secures.hidden = true;
  await on.reads();
  assert.deepEqual([on.isDrawn(), on.ring.hasAttribute("data-placed")], [false, false], "it is waited for first");
  on.passes(700);
  await turns();
  // Whether that thread has a canvas was never looked at: its step is behind them.
  assert.deepEqual([on.isDrawn(), on.title(), on.count(), on.keys()], [true, "Security", "4 of 5", ["Back", "Skip", "Next", "Take me there"]]);
  assert.deepEqual([on.frame.style.left, on.frame.style.top, on.went], ["912px", "634px", []], "in the corner, and nothing is gone to by itself");
  assert.equal(document.activeElement, on.body as unknown);
  on.parts.secures.hidden = false;
  await on.press("Take me there");
  assert.deepEqual([on.went, on.keys(), on.ring.hasAttribute("data-placed")], [[{ page: "settings", section: "devices" }], ["Back", "Skip", "Next"], true]);
  assert.equal(document.activeElement, on.frame.button("Next") as unknown);
});

test("it never lies over a card of CYFR's own, and is back once that is answered", async () => {
  const on = shown();
  await on.reads();
  on.covers(true);
  await turns();
  assert.deepEqual([on.isGone(), on.said()], [true, ""]);
  // Back, it is said again.
  on.covers(false);
  await turns();
  assert.deepEqual([on.isGone(), on.isDrawn(), on.kept(), on.said()], [false, true, undefined, "This is your Aqua. Your assistant. You write to it here."]);
});

test("Show me around starts it again at its first step, for who is done with it too: the help closes, and the keyboard is at the step's main key", async () => {
  const on = shown({ file: JSON.stringify({ version: 1, theme: "system", lens: "studio", around: "done" }) });
  await on.reads();
  // It stands behind the mark of help at a page's title: here of the page the first step is on, which stays as it is.
  const { helps, starts } = on.helped();
  starts.focus();
  starts.click();
  await turns();
  assert.deepEqual([on.isDrawn(), on.count(), on.kept(), on.went], [true, "1 of 6", 0, []]);
  assert.equal(helps.open, false);
  assert.equal(document.activeElement, on.frame.button("Next") as unknown, "their press led to the step");
});

test("a step that says how their Aqua stands is shown once that is read: the key that was pressed for it is busy until then", async () => {
  // A guest with no key, who is done with it, on a home that answers late.
  const on = shown({ file: JSON.stringify({ version: 1, theme: "system", lens: "studio", around: "done" }), unset: true, me: { administrator: false, invited_by: "usr_mira" } });
  await on.reads();
  let gate = later<void>();
  on.slow.waits = gate.promise;
  const { starts } = on.helped();
  starts.focus();
  starts.click();
  await turns();
  assert.deepEqual([starts.getAttribute("aria-busy"), on.isGone(), on.title(), on.kept()], ["true", true, "", "done"], "nothing is said of them before it is known");
  // After a second it is said why, where the step will stand: in a box with no keys, which says nothing of its reader.
  await new Promise((resolve) => setTimeout(resolve, 1_050));
  assert.deepEqual([on.isGone(), on.title(), on.words(), on.keys(), on.said(), on.frame.style.left, on.frame.style.top], [false, "Show me around", "Checking how your Aqua is set up…", [], "Show me around. Checking how your Aqua is set up…", "912px", "634px"]);
  assert.equal(document.activeElement, starts as unknown, "and takes no keyboard");
  // A second press of a key that waits is none.
  starts.click();
  gate.resolve();
  await turns();
  assert.deepEqual([starts.hasAttribute("aria-busy"), on.isDrawn(), on.count(), on.kept()], [false, true, "1 of 5", 0]);
  assert.equal(on.words(), "Your assistant. Ask Mira to share a key, or set up your own (OpenCode is free, no account needed), and it’ll reply here.");
  // The way on is theirs from the first press: no page of Settings.
  for (let step = 1; step < 4; step++) await on.press("Next");
  assert.equal(on.title(), "Entries, Automation, Files");
  // The last step says it too, and is read for anew: they connected a key meanwhile and have an Aqua that uses it, and are on the way of whoever has one.
  gate = later<void>();
  on.slow.waits = gate.promise;
  on.kernel.answers["vault.list"] = { entries: { entries: [{ entry: "ent_01a09fee-045b-770b-b745-a62792bb8790", name: "Model", kind: "api_key", state: "live", hosts: ["api.example.com"], revision: 1, disclosable: false }], more: false } };
  on.adds();
  await on.press("Next");
  assert.deepEqual([on.frame.button("Next").getAttribute("aria-busy"), on.title(), on.count()], ["true", "Entries, Automation, Files", "4 of 5"]);
  gate.resolve();
  await turns();
  assert.deepEqual([on.frame.button("Next").hasAttribute("aria-busy"), on.title(), on.count(), on.went], [false, "Security", "5 of 6", [{ page: "settings", section: "devices" }]]);
  // Skip ends a press that still waits: nothing comes of it after.
  gate = later<void>();
  on.slow.waits = gate.promise;
  await on.press("Next");
  await on.press("Skip");
  gate.resolve();
  await turns();
  assert.deepEqual([on.isGone(), on.kept()], [true, "done"]);
});

test("where it cannot be read how their Aqua stands, the first step says what is so for everybody", async () => {
  const on = shown({ unset: true, me: { administrator: false, invited_by: "usr_mira" } });
  on.kernel.answers["crew.list"] = refusal("unavailable", "Not now.", "unavailable");
  await on.reads();
  assert.deepEqual([on.isDrawn(), on.words(), on.count()], [true, "Your assistant. You write to it here.", "1 of 6"]);
});

test("somebody with a key that is shared with them and goes to a service is told what today's thread tells them, and ends where it is used", async () => {
  const on = shown({ unset: true, shared: "api.openai.com", me: { administrator: false, invited_by: "usr_mira" } });
  await on.reads();
  assert.deepEqual([on.title(), on.words(), on.count()], ["This is your Aqua", SHARED, "1 of 6"]);
  for (let step = 1; step < 6; step++) await on.press("Next");
  assert.deepEqual([on.title(), on.words(), on.went, on.ring.style.left], ["Set up your Aqua", SHARED, [{ page: "settings", section: "devices" }, { page: "settings", section: "aqua" }], "475px"]);
  // A key that goes to another address is none that one press uses: they are told where one for a model is set up, and end there. Nobody is sent to ask for a key by who shares one.
  const elsewhere = shown({ unset: true, shared: "models.studio.test", me: { administrator: false, invited_by: "usr_mira" } });
  await elsewhere.reads();
  const MORE = "Mira shares a key with you. If it’s for a model, set it up under Your Aqua.";
  assert.deepEqual([elsewhere.words(), elsewhere.count()], [MORE, "1 of 6"]);
  for (let step = 1; step < 6; step++) await elsewhere.press("Next");
  assert.deepEqual([elsewhere.title(), elsewhere.words(), elsewhere.went.at(-1)], ["Set up your Aqua", MORE, { page: "settings", section: "aqua" }]);
});

test("with a program ready and nobody as their Aqua the last step rings the second step of the set-up, once it is known that the program is ready", async () => {
  for (const me of [{ administrator: true }, { administrator: false, invited_by: "usr_mira" }]) {
    const on = shown({ unset: true, ready: true, me });
    await on.reads();
    // How the program stands is asked for it, and is there a moment later: nobody is told to ask for a key meanwhile or after.
    for (let turn = 0; turn < 6; turn++) await turns();
    assert.deepEqual([on.title(), on.words(), on.count()], ["This is your Aqua", "Your assistant. You write to it here once it is set up. The last step shows you where.", "1 of 6"]);
    for (let step = 1; step < 6; step++) await on.press("Next");
    assert.deepEqual([on.title(), on.words(), on.went.at(-1)], ["Set up your Aqua", "Add your first crew member here. The first one is your Aqua.", { page: "settings", section: "aqua" }]);
    // The ring is round the second step, and not round the first, which is done.
    assert.deepEqual([on.ring.style.left, on.ring.style.top, on.ring.style.height], ["475px", "375px", "250px"]);
  }
});

test("done is for good: a step pressed in another window is never kept over it, the walk ends there too, and only Show me around begins it again", async () => {
  const on = shown();
  await on.reads();
  assert.equal(on.isDrawn(), true);
  // They skipped it in another window, which this one has not heard of.
  on.elsewhere("done");
  await on.press("Next");
  assert.deepEqual([on.isGone(), on.kept(), on.said()], [true, "done", ""]);
  assert.deepEqual(on.kernel.asked("file.write").map(({ content }: Json) => JSON.parse(content.text).around), [1], "the one write it tried was of the step, and the home did not take it");
  // Their own press begins it again, over "done".
  const { starts } = on.helped();
  starts.click();
  await turns();
  assert.deepEqual([on.isDrawn(), on.count(), on.kept()], [true, "1 of 6", 0]);
  // A step that another window reached is one to go on from, and is written over.
  on.elsewhere(4);
  await on.press("Next");
  assert.deepEqual([on.isDrawn(), on.title(), on.kept()], [true, "Today and your threads", 1]);
});
