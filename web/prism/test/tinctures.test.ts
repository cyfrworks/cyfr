// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The five shipped tinctures over the SDK, a real port and the kernel's
// frame manager, in plain Node: everything a canvas's page does apart from
// drawing is its own `model.ts`, run here as it shipped, and Weather
// Lookup's whole script is run as a home serves it. The built pages, drawn
// and pressed, are held by test/tinctures.mjs in a browser.
//
//   node build.mjs && node --test "test/*.test.ts"

import assert from "node:assert/strict";
import { after, test } from "node:test";
import { runInNewContext } from "node:vm";

import { type FakeElement, fakeDocument, settle, until } from "../kernel/test/fakes.ts";
import { type Cyfr, connect } from "../sdk/src/cyfr.ts";
import { type Json, TinctureHome } from "./tincture-home.ts";
import { type Seed, opening, seeds } from "./tincture-seeds.ts";

const FRAME = "frm_01a09fee-045b-770b-b745-a62792bb8798";
const LINK = "https://example.com/plan?week=12";
const ends: (() => void)[] = [];
after(() => {
  for (const end of ends) end();
});

/** `seed` opened by the kernel's frame manager, with the SDK in its page. */
function opened(seed: Seed, empty = false) {
  const stage = fakeDocument().createElement("main");
  Object.assign(stage, { clientWidth: 1200, clientHeight: 800 });
  const home = new TinctureHome(stage as unknown as HTMLElement);
  ends.push(() => home.frames.closeAll());
  const about = opening(seed, FRAME, LINK, empty);
  assert.equal(home.open(about), true);
  const frame = stage.elements[0] as FakeElement;
  assert.deepEqual([frame.getAttribute("src"), frame.getAttribute("sandbox")], [`/_t/${FRAME}/${seed.page}`, "allow-scripts"]);
  const parent = {};
  let post: (event: MessageEvent) => void = () => {};
  const cyfr = connect({ parent, addEventListener: (_type, heard) => void (post = heard), removeEventListener() {} });
  const load = () => {
    frame.dispatch("load");
    const [handed] = frame.posted;
    post({ source: parent, data: handed?.data, ports: handed?.ports } as unknown as MessageEvent);
  };
  const card = (kind: string, asks: string | null = null) => about.streams["cards.changes"]?.find((item) => item.card_kind === kind && item.asks === asks) as Json;
  return { home, cyfr, load, card, bar: home.frames.bar.element as unknown as FakeElement };
}

/** `cyfr`, and each member of it that was used. */
function watched(cyfr: Cyfr): { sdk: Cyfr; used: Set<string> } {
  const used = new Set<string>();
  // Each is read from the SDK itself. A page's has no way to be another's.
  const sdk = new Proxy({} as Cyfr, { get: (_none, member) => (used.add(String(member)), cyfr[member as keyof Cyfr]) });
  return { sdk, used };
}

test("every member a shipped tincture names is one the SDK has, and its built script names it too", () => {
  assert.deepEqual(seeds.map(({ name }) => name), ["canvas", "kanban", "overview", "village", "weather-lookup"]);
  const surface = Object.keys(connect({ parent: {}, addEventListener() {}, removeEventListener() {} }, () => () => {}));
  for (const { name, members, scripts } of seeds) {
    assert.ok(members.length >= 2, name);
    for (const member of members) {
      assert.ok(surface.includes(member), `${name} calls cyfr.${member}`);
      assert.ok(scripts.includes(`.${member}`), `${name} ships cyfr.${member}`);
    }
  }
});

for (const seed of seeds.filter(({ model }) => model)) {
  test(`${seed.name}: its own model reads its thread and does each thing its page can press`, async () => {
    const model = await import(seed.model as string);
    const { home, cyfr, load, card, bar } = opened(seed);
    const { sdk, used } = watched(cyfr);
    let state: Json = {};
    const stop = model.start(sdk, (next: Json) => void (state = next));
    ends.push(stop);
    load();
    // Its page is ready once each stream it declares is open, and no sooner.
    await until(() => home.told.length > 0);
    assert.deepEqual(home.told, [{ t: "frame_verb", frame_id: FRAME, verb: "ready", args: {} }]);
    assert.deepEqual(home.sent.map(({ t, stream }) => [t, stream]).sort(), seed.data.map((stream) => ["sub", stream]).sort());
    await settle();
    assert.deepEqual(state.thread, { kind: "daily", id: "daily", title: "Today" });

    const last = () => {
      const { id: _id, ...msg } = home.sent.filter(({ t }) => t !== "sub" && t !== "unsub").at(-1) as Json;
      return msg;
    };
    /** A card as the page draws it, as far as what is pressed on it reads. */
    const view = (item: Json) => ({ ...item, form: `${item.id} ${item.question}` });
    const note = card("note");
    const one = card("question", "one");
    const many = card("question", "many");

    assert.equal(await model.chooseCard(sdk, view(one), model.BLANK, 1), null);
    assert.deepEqual(last(), { t: "card", acts: [{ card: one.id, act: "answer", question: "3f9a0c1d2e4b5a69", picked: [1] }] });
    assert.equal(await model.answerCard(sdk, view(many), { picked: [0, 2], words: " All of it " }), null);
    assert.deepEqual(last(), { t: "card", acts: [{ card: many.id, act: "answer", question: "8c21d0e4f6a7b935", picked: [0, 2], words: "All of it" }] });

    if (used.has("openLink") || seed.members.includes("openLink")) {
      const [link] = sdk.links(note.text);
      assert.equal(link?.url, LINK);
      const missed = model.openLink(sdk, view(note), link?.url);
      await until(() => !bar.hidden);
      assert.deepEqual(last(), { t: "open_link", card: note.id, revision: note.revision, url: LINK });
      assert.equal(bar.querySelectorAll("strong")[0]?.textContent, "example.com");
      await new Promise((resolve) => setTimeout(resolve, 410));
      bar.querySelectorAll("a")[0]?.click();
      assert.equal(await missed, null);
      // One its card does not hold is never asked of its person.
      assert.deepEqual(await model.openLink(sdk, view(note), "https://evil.example"), { revision: note.revision, refused: true });
      assert.equal(bar.hidden, true);
    }

    // An edit begun on a card that changed since is refused, with the revision it is begun on again.
    const edit = model.openEdit(view(note));
    edit.base = note.revision - 1;
    const values = { title: "Old addresses", text: note.text };
    assert.equal(await model.saveEdit(sdk, edit, values), undefined);
    assert.equal(edit.base, note.revision);
    assert.equal(await model.saveEdit(sdk, edit, values), null);
    assert.deepEqual(last(), { t: "card", acts: [{ card: note.id, act: "change", set: { title: "Old addresses" }, base: edit.base }] });
    assert.equal(await model.dismissCard(sdk, view(note)), null);
    assert.deepEqual(last(), { t: "card", acts: [{ card: note.id, act: "dismiss" }] });
    assert.notEqual(await model.dismissCard(sdk, view({ ...note, id: "msg_gone", stands: "open" })), null);

    const verbs = () => home.told.slice(1).map(({ verb, args }) => [verb, args]);
    model.askAqua(sdk);
    if (model.showThread) model.showThread(sdk, { id: "thread_019d2a40-7c1e-7a10-8a3e-4f2b8c9d0e01" });
    if (model.showRun) model.showRun(sdk, { id: "exec_vector_failed" });
    if (model.showFile) model.showFile(sdk, { id: "msg_019d2a41-0100-7b20-9c4d-5e6f7a8b9c0d/page-01.md" });
    const shows = [
      ["settings", { page: "aqua" }],
      ...(model.showThread ? [["settings", { page: "aqua", ref: "thread_019d2a40-7c1e-7a10-8a3e-4f2b8c9d0e01" }]] : []),
      ...(model.showRun ? [["settings", { page: "executions", ref: "exec_vector_failed" }]] : []),
      ...(model.showFile ? [["show", { file: "msg_019d2a41-0100-7b20-9c4d-5e6f7a8b9c0d/page-01.md" }]] : []),
    ];
    await until(() => home.told.length > shows.length);
    assert.deepEqual(verbs(), shows);

    if (model.moveCard) {
      const task = card("task");
      assert.equal(await model.moveCard(sdk, { ...view(task), movable: true, column: "new", params: {} }, "next"), null);
      assert.deepEqual([last().acts[0].act, last().acts[0].set.params.column, last().acts[0].base], ["change", "next", task.revision - 100]);
    }
    if (model.showWidget) {
      const written = await model.showWidget(sdk, "runs", false);
      assert.deepEqual([written.outcome, written.revision, model.hidden(state)], ["saved", 4, ["runs"]]);
      assert.deepEqual(last(), { t: "prefs", document: { widgets: { runs: { on: false } } }, base: 3 });
    }

    // Out of sight it reads nothing, and back in it reads all of it again.
    // Each thing that was done moved its thread's cards, which were read again. It is at rest once every stream is open.
    const count = (t: string) => home.sent.filter((msg) => msg.t === t).length;
    assert.ok(count("unsub") > 0);
    await until(() => count("sub") - count("unsub") === seed.data.length);
    const before = home.sent.length;
    home.show(false);
    await until(() => home.sent.length === before + seed.data.length);
    assert.deepEqual(home.sent.slice(before).map(({ t }) => t), seed.data.map(() => "unsub"));
    home.show(true);
    await until(() => home.sent.length === before + 2 * seed.data.length);
    assert.deepEqual(home.sent.slice(before + seed.data.length).map(({ stream }) => stream).sort(), [...seed.data].sort());

    // Nothing of its page's was left untried.
    assert.deepEqual(seed.members.filter((member) => !used.has(member)), []);
  });
}

test("weather-lookup: its script as it shipped looks a city up, and says why it cannot", async () => {
  const seed = seeds.find(({ name }) => name === "weather-lookup") as Seed;
  const { home, cyfr, load } = opened(seed);
  const { sdk, used } = watched(cyfr);
  const made = new Map<string, Json>();
  const element = (id: string): Json => {
    const held = made.get(id) ?? { value: "", hidden: false, listeners: {} as Json, inner: {}, focus() {}, classList: { add: () => void (element(id).hidden = true), remove: () => void (element(id).hidden = false) }, addEventListener: (type: string, run: () => void) => void (element(id).listeners[type] = run), querySelector: () => element(id).inner };
    made.set(id, held);
    return held;
  };
  runInNewContext(seed.scripts, { document: { getElementById: element }, cyfr: sdk, TextDecoder, Uint8Array, atob, console });
  load();
  await until(() => home.told.length === 1);
  assert.equal(home.told[0]?.verb, "ready");
  element("city-input").value = "Paris";
  element("search-btn").listeners.click();
  await until(() => !element("weather-card").hidden);
  assert.deepEqual(home.sent, [{ t: "invoke", id: 1, ref: "r:local.http:2.0.4", fn: "api#fetch", args: { url: "https://wttr.in/Paris?format=j1" } }]);
  assert.deepEqual([element("city-name").textContent, element("temp-c").textContent], ["Paris, France", "18°C"]);
  assert.deepEqual(seed.members.filter((member) => !used.has(member)), []);
  home.frames.lost();
});
