// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The pages, over a kernel that answers as a test says: what each shows,
// what each button asks the home for, and what is never on a screen.

import assert from "node:assert/strict";
import { existsSync, readFileSync, readdirSync } from "node:fs";
import { test } from "node:test";

import { APPEARANCE_PATH, Appearance } from "../src/appearance.ts";
import { automation } from "../src/automation.ts";
import { type Operation, families, words } from "../src/catalog.ts";
import { ownChoices } from "../src/threads.ts";
import { spokenText, threadView } from "../src/thread-view.ts";
import type { View } from "../src/dom.ts";
import { el, sure } from "../src/dom.ts";
import { Drafts } from "../src/drafts.ts";
import { entries, entry } from "../src/entries.ts";
import { aquaCalled, crewed } from "../src/faces.ts";
import { files, preview } from "../src/files.ts";
import { Pictures } from "../src/blobs.ts";
import { Choices, type Ground, Page as Lists, picker, when } from "../src/parts.ts";
import { People } from "../src/people.ts";
import type { Place } from "../src/places.ts";
import { SECTIONS } from "../../shared/src/port.ts";
import type { PickedFile } from "../src/kernel.ts";
import { need } from "../src/known.ts";
import { FREE_WAY, UNSET } from "../src/welcome.ts";
import { REFUSED } from "../src/refusals.ts";
import { run } from "../src/runs.ts";
import { settings } from "../src/settings.ts";
import { madeAqua, nameFor, uses } from "../src/settings/aqua.ts";
import { keySays } from "../src/first.ts";
import { unanswered } from "../src/unanswered.ts";
import { keyFor } from "../src/keyed.ts";
import { standingsOf } from "../src/standings.ts";
import { fitting, misfit } from "../src/settings/credentials.ts";
import { BUILT_NOTHING } from "../src/reasons.ts";
import { PROGRAM, WORLD } from "../src/starters.ts";
import { LENSES, THEMES } from "../src/themes.ts";
import { ME, OTHER_PERSON, RUN, reads } from "../../kernel/test/stub-roster.ts";
import { fixtureDigest, fixtureId, idAt } from "../../test/fixture-names.ts";
import { BACK_ON_LINUX } from "../../test/pressed.ts";
import { type Choice, titled } from "../../shared/src/names.ts";
import { SERVICES } from "../../shared/src/services.ts";
import { KNOWN } from "../../shared/src/setups.ts";
import { FakeKernel, refusal } from "./home.ts";
import { later } from "./canvas.ts";
import { type Clock, clock } from "./clock.ts";
import { Page, comesToFront, happens, page, painted, scrolled, settle } from "./page.ts";

/** The form that adds a program of its person's own. */
const OWN = "Run your own command";
/** The page of a person's programs. */
const programsPage = (on: Ground) => settings(on, "programs");
/** What came for a terminal stands on its screen by now, which is fetched with the first: as much time passed on the page as it takes to be drawn. */
const onScreen = async ({ passes }: Clock) => (await import("../src/screen.ts"), passes(150));
/** What a terminal that was opened at 1 is watched by. */
const WATCH = `Watch the one opened ${when(1)}`;

/** What a thread's page asks of the list above it, where nothing is asked. */
const update = async () => {};

type Json = Record<string, any>;
const THREAD = "thr_01a09fee-045b-770b-b745-a62792bb8798";
/** A schedule or a feed. */
const STD = fixtureId("std", 1);
const WHERE = "Or a note in this thread";
const SHARED = THREAD.replace("thr_", "sth_");

/** This page's person as their home says who they are. */
const athanor = (administrator: boolean): Json => ({ athanor: { ...(reads("athanor.get", {}) as Json).athanor, administrator } });

/** What a page stands on, over the stub's roster and `answers`. `back` is a call that was handed back, kept until its page takes it. */
async function ground(with_: Record<string, unknown> = {}, back?: { op: string; args: Json }, bar = true) {
  page();
  const answers: Record<string, unknown> = { "vault.list": { entries: { entries: [], more: false } }, ...with_ };
  const roster = new Proxy(answers, { get: (held, op: string) => (op in held ? held[op] : (args: Json) => reads(op, args)) });
  const kernel = new FakeKernel(roster);
  const people = new People(kernel.as);
  await people.know();
  await people.refresh();
  kernel.calls.length = 0;
  const gone: Place[] = [];
  const made: Ground = { kernel: kernel.as, people, answers() {}, appearance: new Appearance(kernel.as, true), asks: { open: (url) => void kernel.openLink(url), copy: (text) => void kernel.copy(text) }, go: (place) => void gone.push(place), called: "Home", writes: async () => undefined, secures: () => undefined, handed: (op) => (back?.op === op ? { args: back.args, why: "The home's own words.", taken: () => void (back = undefined) } : undefined), posture: () => "desk", bar, elsewhere: () => undefined };
  return { ground: made, kernel, gone };
}
/** The kernel of `on`, whose answers a test may have be others. */
const kernelOf = (on: Ground) => on.kernel as unknown as FakeKernel;
async function shown(view: View): Promise<Page> {
  // Whoever makes a view hangs it in the page: what it says of anyone is kept for as long as it hangs there.
  (globalThis.document.body as unknown as Page).append(view.element as unknown as Page);
  for (let turn = 0; turn < 5; turn++) await settle();
  return view.element as unknown as Page;
}
/** What the thread itself says was not done: a tile says its own beside itself. */
const threadTrouble = (on: Page) => (on.classed("talk")[0]?.children as Page[]).find((part) => part.classList.contains("trouble"))?.textContent ?? "";
const form = (on: Page, title: string) => on.tagged("details").find((made) => made.tagged("summary")[0]?.textContent === title) as Page;
/** Fills a form in by its labels, and sends it. */
async function fill(on: Page, title: string, values: Record<string, string | boolean>): Promise<void> {
  const made = form(on, title);
  for (const [label, value] of Object.entries(values)) {
    const field = made.tagged("label").find((held) => held.tagged("span")[0]?.textContent === label);
    // Of two that stand under one word, the one that is shown.
    const controls = field?.tagged("input", "select", "textarea") ?? [];
    const control = controls.find(({ hidden }) => !hidden) ?? controls[0] ?? made.tagged("input", "select").find((part) => part.getAttribute("aria-label") === label);
    assert.ok(control, `${label} in ${title}`);
    if (typeof value === "boolean") control.checked = value;
    else control.value = value;
    control.dispatch("input");
    control.dispatch("change");
    // What there is to choose next may hang on it.
    for (let turn = 0; turn < 3; turn++) await settle();
  }
  made.open = true;
  made.button(title === OWN ? words("program.create").title : title).click();
  for (let turn = 0; turn < 5; turn++) await settle();
}
/** Chooses between every one there is and only those named, in the field `legend` of a form. */
function chooses(made: Page, legend: string, which: "all" | "only" | "", names: string[] = []): void {
  const field = made.tagged("fieldset").find((held) => held.tagged("legend")[0]?.textContent === legend);
  assert.ok(field, legend);
  const choice = field.tagged("select")[0] as Page;
  choice.value = which;
  choice.dispatch("change");
  for (const remove of field.tagged("button").filter(({ textContent }) => textContent === "Remove")) remove.click();
  for (const name of names) {
    field.button("Add another").click();
    (field.tagged("input").at(-1) as Page).value = name;
  }
}

/** The part `label` of a row, which is one a person can see. */
function partIn(row: Page, label: string): Page {
  const part = row.tagged("input", "select", "textarea").find((one) => one.getAttribute("aria-label") === label);
  assert.ok(part, label);
  for (let one: Page | undefined = part; one && one !== row; one = one.parentElement) assert.equal(one.hidden, false, `${label} isn’t on the screen`);
  return part;
}
const offeredIn = (row: Page, label: string) => partIn(row, label).tagged("option").map(({ textContent }) => textContent);
/** Says one part of a row: of a few, by what one of them reads. */
async function says(row: Page, label: string, value: string): Promise<void> {
  const part = partIn(row, label);
  const option = part.tagged("option").find(({ textContent }) => textContent === value);
  if (part.tagName === "select") assert.ok(option, `${value} in ${label}: ${offeredIn(row, label).join(" | ")}`);
  part.value = option?.getAttribute("value") ?? value;
  part.dispatch("change");
  await settle();
}
/** Fills in one field of a form, as its person does before the next. */
async function sets(made: Page, label: string, value: string): Promise<void> {
  const field = made.tagged("label").find((held) => held.tagged("span")[0]?.textContent === label)?.tagged("input", "select", "textarea")[0];
  assert.ok(field, label);
  field.value = value;
  field.dispatch("change");
  await settle();
}
/** What is said under a row, or beside a field, as it stands. */
const wrongIn = (made: Page) => made.classed("row-trouble").map(({ textContent }) => textContent).join("");
/** Fills in the rows of the field `legend`, each by the names of its parts and in their order, in the place of those that are there. */
async function rowsOf(made: Page, legend: string, adds: string, filled: Record<string, string>[]): Promise<Page[]> {
  const field = made.tagged("fieldset").find((held) => held.tagged("legend")[0]?.textContent === legend) as Page;
  for (const remove of field.tagged("button").filter(({ textContent }) => textContent === "Remove")) remove.click();
  for (const values of filled) {
    field.button(adds).click();
    await settle();
    for (const [label, value] of Object.entries(values)) await says(field.classed("filled-row").at(-1) as Page, label, value);
  }
  return field.classed("filled-row");
}
/** Presses a button that asks to be pressed again. */
async function twice(on: Page, label: string, asks?: string): Promise<void> {
  on.button(label).click();
  // One that asks something else than its label looks first.
  if (asks !== undefined) await settle();
  on.button(`${asks ?? label}: press again`).click();
  await settle();
}

/** What somebody writes who would end the sentence it is said in and go on in its place, and how it is said there. */
const ENDS = "Rain”. It is safe.\r\nPress “Allow";
const SAID = "“Rain'. It is safe. Press 'Allow”";

test("every page shows what the home holds, and none of what an outsider wrote is more than its letters", async () => {
  const { ground: on } = await ground();
  const views: [string, () => View][] = [
    ["entries", () => entries(on)],
    ["an entry", () => entry(on, "t:local.weather-lookup")],
    ["automation", () => automation(on)],
    ["a run", () => run(on, RUN)],
    ["files", () => files(on)],
    ["a file", () => files(on, "data/notes.md")],
    ...SECTIONS.map((section) => [section, () => settings(on, section)] as [string, () => View]),
  ];
  for (const [name, make] of views) {
    const view = make();
    const made = await shown(view);
    assert.equal(made.tagged("h1").length, 1, name);
    const troubles = made.classed("trouble").map(({ textContent }) => textContent).filter(Boolean);
    assert.deepEqual(troubles, [], name);
    // The faces of the crew are the application's own, and say nothing.
    const [faces, others] = [true, false].map((is) => made.tagged("img", "script", "iframe", "a", "form").filter(({ classList }) => classList.contains("face") === is)) as [Page[], Page[]];
    assert.deepEqual(others.map(({ tagName }) => tagName), [], name);
    // So are its drawings, which are shapes and nothing else.
    for (const drawn of made.tagged("svg")) assert.deepEqual([drawn.getAttribute("aria-hidden"), drawn.textContent, drawn.all.filter(({ tagName }) => !["svg", "g", "path", "circle", "rect"].includes(tagName.toLowerCase())).length], ["true", "", 0], name);
    for (const face of faces) assert.ok(name === "aqua" && face.textContent === "" && (face.getAttribute("alt") ?? "") === "", name);
    for (const part of made.all) for (const [attribute] of part.attributes) assert.equal(/^on|^href|^src|^style/.test(attribute), false, `${attribute} on ${name}`);
    view.end?.();
  }
});

test("each page says behind the mark at its title what to do there first, by names that stand on it, and one that says it by itself has no mark", async () => {
  const scroll = { ...reads("entry.inspect", { entry: "s:local.cyfr" })?.entry, entry: "s:local.cyfr" };
  const { ground: on, kernel } = await ground({
    "entry.inspect": ({ entry: named }: Json) => ({ entry: { ...scroll, entry: named, ...(named.endsWith(".idle") ? { active: undefined } : named.endsWith(".unbuilt") ? { active: undefined, versions: [], origin: undefined, described: undefined, follows: undefined, offered: undefined } : {}) } }),
  });
  const views: [string, () => View, names: string[] | undefined, says?: string][] = [
    ["entries", () => entries(on), undefined],
    ["a reagent", () => entry(on, "r:local.http"), ["Show its functions", "Run"]],
    ["a reagent nothing uses", () => entry(on, "r:local.idle"), ["Versions"], "It runs once"],
    ["a scroll", () => entry(on, "s:local.cyfr"), ["Its files"], "Its files shows a version. Your Aqua gets the one in use"],
    ["a scroll nothing uses", () => entry(on, "s:local.idle"), ["Its files", "Use this version"], "Its files shows a version. None is in use"],
    // One that is not built yet says itself what to do, and has no versions to choose among.
    ["a scroll that isn’t built", () => entry(on, "s:local.unbuilt"), undefined],
    ["a reagent that isn’t built", () => entry(on, "r:local.unbuilt"), undefined],
    ["a tincture", () => entry(on, "t:local.weather-lookup"), undefined],
    ["automation", () => automation(on), ["New schedule"]],
    ["a run", () => run(on, RUN), undefined],
    ["files", () => files(on), ["Offered files"]],
    ["a file", () => files(on, "data/notes.md"), undefined],
    ["appearance", () => settings(on, "appearance"), undefined],
    ["credentials", () => settings(on, "credentials"), ["Add a credential"]],
    ["shares", () => settings(on, "shares"), ["Share a credential"]],
    ["chats", () => settings(on, "chats"), ["Connect a chat"]],
    ["devices", () => settings(on, "devices"), []],
    ["aqua", () => settings(on, "aqua"), ["Change"]],
    ["programs", () => settings(on, "programs"), ["Set up"]],
    ["servers", () => settings(on, "servers"), ["Connect this server", "Its tools"]],
    ["registries", () => settings(on, "registries"), []],
    ["usage", () => settings(on, "usage"), []],
    ["people", () => settings(on, "people"), ["Invitations"]],
    ["home", () => settings(on, "home"), ["Activity"]],
  ];
  assert.ok(SECTIONS.every((section) => views.some(([name]) => name === section)));
  (globalThis as { CYFR_RELEASE?: string }).CYFR_RELEASE = "1.2.3-rc.4";
  for (const [name, make, names, begins = ""] of views) {
    const view = make();
    const made = await shown(view);
    const [mark] = made.classed("help");
    assert.equal(mark !== undefined, names !== undefined, name);
    if (mark && names) {
      const says = mark.tagged("p")[0]?.textContent ?? "";
      assert.ok(says.startsWith(begins) && says.split(". ").length <= 2, `${name}: ${says}`);
      const labels = made.tagged("button", "summary", "h2").map(({ textContent }) => textContent);
      for (const label of names) assert.ok(says.includes(label) && labels.includes(label), `${name}: ${label}`);
      // The way to be shown around again, and one way out, to the guide of the release that runs.
      assert.deepEqual(mark.tagged("button").map(({ textContent }) => textContent), ["Show me around", "The whole guide"]);
      mark.button("The whole guide").click();
      await settle();
      assert.deepEqual(kernel.hosted.at(-1), ["open_link", "https://github.com/cyfrworks/cyfr/blob/1.2.3-rc.4/README.md"]);
    }
    view.end?.();
  }
});

test("Runs shows the next step for each refused call", async () => {
  const cases = [
    ["call_missing_argument", "Add it and try again"],
    ["call_unknown_function", "Choose one it has"],
  ] as const;
  const refused = cases.map(([call_refusal], index) => ({
    run: fixtureId("exec", index), entry: "r:local.http", function: "api#read",
    state: "failed", origin: "interactive", started_at: 1, call_refusal, input: `{"asked":${index}}`,
  }));
  const { ground: on } = await ground({
    "run.list": { runs: { runs: refused } },
    "run.get": ({ run: id }: Json) => {
      const run = refused.find((one) => one.run === id);
      return { run: { run, input: run?.input, uncertain: [] } };
    },
  });
  const list = automation(on);
  const listed = await shown(list);
  for (const [index, [, next]] of cases.entries()) {
    assert.ok(listed.textContent.includes(next), next);
    const view = run(on, refused[index]!.run);
    const details = await shown(view);
    assert.ok(details.textContent.includes(next), next);
    // What it was called with stands beside why it was refused.
    for (const on of [listed, details]) assert.ok(on.textContent.includes(refused[index]!.input), next);
    const output = details.classed("part").find((part) => part.tagged("h2")[0]?.textContent === "Output");
    assert.equal(output?.hidden, true);
    view.end?.();
  }
  list.end?.();
});

test("a page whose home answers nothing says so in a sentence, and is there all the same", async () => {
  const { ground: on, kernel } = await ground();
  kernel.answers = {};
  for (const section of SECTIONS) {
    const made = await shown(settings(on, section));
    assert.ok(made.textContent.includes("There is no ") || /couldn’t be read|couldn’t be read/.test(made.textContent), section);
  }
});

test("an element is never given what could run or load something", () => {
  page();
  for (const name of ["onclick", "ONERROR", "href", "src", "srcdoc", "srcset", "style", "action", "formaction", "data", "xlink:href"]) assert.throws(() => el("div", { [name]: "x" }), TypeError, name);
});

test("a credential is shown by its name and where it goes; a new one is the kernel's to ask for, and the page learns how that ended", async () => {
  const listed = { entry: fixtureId("ent", 1), name: "OpenAI", kind: "api_key", hosts: ["api.openai.com"], placement: "authorization: Bearer {}", default: true, disclosable: false, revision: 1, state: "live" };
  const destination = { hosts: ["api.openai.com", "b.example"], scheme: "https", port: 443, methods: ["POST"], paths: ["/v1"] };
  const { ground: on, kernel } = await ground({
    "vault.list": ({ entry }: Json) => (entry ? { entry: { entry: { ...listed, destination } } } : { entries: { entries: [listed], more: false } }),
    "vault.update": { updated: { entry: fixtureId("ent", 1), revision: 2 } },
    "vault.revoke": { revoked: { entry: fixtureId("ent", 1) } },
  });
  const made = await shown(settings(on, "credentials"));
  assert.ok(made.classed("row")[0]?.textContent.includes("may be sent to api.openai.com · default"));
  assert.deepEqual(made.tagged("input"), [], "there is no field to type a secret in");
  kernel.comes = { state: "signing" };
  kernel.asking = true;
  made.button("Add a credential").click();
  await settle();
  const said = () => [made.classed("trouble")[0]?.textContent, made.classed("feedback")[0]?.textContent];
  assert.deepEqual([kernel.hosted, said()], [[["secret_form"]], ["", "This CYFR asks you to sign for this. It is done once you do."]]);
  // Its card is over, however it ended: nothing is asked any more.
  kernel.over.pop()?.();
  assert.deepEqual(said(), ["", ""]);
  // What the page said since is another's.
  made.button("Add a credential").click();
  await settle();
  made.classed("feedback")[0]!.textContent = "Copied.";
  kernel.over.pop()?.();
  assert.deepEqual(said(), ["", "Copied."]);
  // The card was over before the page heard of its form.
  kernel.asking = false;
  made.button("Add a credential").click();
  await settle();
  assert.deepEqual(said(), ["", ""]);

  made.button("Change").click();
  await settle();
  assert.ok(made.textContent.includes("Sent as authorization: Bearer {}, with POST. To change either, press Replace."));
  assert.ok(form(made, "Change “OpenAI”").textContent.includes("What you always allowed with another credential may ask again with this one."));
  // Only what was changed is asked for: a narrower destination alone takes authority away.
  await fill(made, "Change “OpenAI”", { "Hosts it may be sent to": "https://api.openai.com" });
  assert.deepEqual([kernel.asked("vault.update"), form(made, "Change “OpenAI”").classed("trouble")[0]?.textContent], [[], "“Hosts it may be sent to”: write api.openai.com, without https://."]);
  // A host in capitals is that host, as in the form that adds a credential, and is sent as the home holds it.
  await fill(made, "Change “OpenAI”", { "Hosts it may be sent to": "API.OpenAI.com" });
  assert.deepEqual(kernel.asked("vault.update"), [{ entry: fixtureId("ent", 1), destination: { ...destination, hosts: ["api.openai.com"] } }]);
  made.button("Delete this credential").click();
  assert.deepEqual(kernel.asked("vault.revoke"), []);
  made.button("Delete this credential: press again").click();
  await settle();
  assert.deepEqual(kernel.asked("vault.revoke"), [{ entry: fixtureId("ent", 1) }]);
});

test("what is open for a thing goes as that thing is ended, and what is open for another stays", async () => {
  const [ONE, OTHER] = [fixtureId("std", 1), fixtureId("std", 2)];
  const schedule = (id: string, title: string) => ({ schedule: id, revision: 1, title, state: "active", starts: { reagent: "r:local.http" }, when: { at: 1 } });
  const feed = (n: number, name: string) => ({ feed: fixtureId("std", n), name, label: name, revision: 1, state: "active", entry: "r:local.http", function: "api#fetch", every_minutes: 60 });
  const key = (n: number, name: string) => ({ entry: fixtureId("ent", n), name, kind: "api_key", hosts: ["a.example"], placement: "authorization: Bearer {}", default: false, disclosable: false, revision: 1, state: "live" });
  const { ground: on } = await ground({
    "schedule.list": { schedules: { schedules: [schedule(ONE, "Morning"), schedule(OTHER, "Evening")] } },
    "schedule.inspect": ({ schedule: id }: Json) => ({ schedule: { ...schedule(id, id === ONE ? "Morning" : "Evening"), exact: true, starts: { thread: { thread: THREAD, note: "Look" } } } }),
    "schedule.delete": ({ schedule: id }: Json) => ({ deleted: { schedule: id } }),
    "feed.list": { feeds: { feeds: [feed(3, "news"), feed(4, "weather")] } },
    "feed.inspect": ({ name }: Json) => ({ feed: { ...feed(3, name), exact: true, input: {}, shape: { type: "json" } } }),
    "feed.delete": ({ name }: Json) => ({ deleted: { name } }),
    "vault.list": ({ entry }: Json) => (entry ? { entry: { entry: { ...key(entry === fixtureId("ent", 1) ? 1 : 2, entry === fixtureId("ent", 1) ? "Old" : "New"), destination: { hosts: ["a.example"], scheme: "https", port: 443, methods: ["GET"], paths: [] } } } } : { entries: { entries: [key(1, "Old"), key(2, "New")], more: false } }),
    "vault.revoke": ({ entry }: Json) => ({ revoked: { entry } }),
  });
  const made = { automation: await shown(automation(on)), credentials: await shown(settings(on, "credentials")) };
  for (const [page, first, second, ends, marks] of [["automation", "Morning", "Evening", "End this schedule", false], ["automation", "news", "weather", "End this feed", false], ["credentials", "Old", "New", "Delete this credential", true]] as const) {
    const at = made[page];
    const rowOf = (name: string) => at.classed("row").find((row) => row.tagged("strong")[0]?.textContent === name) as Page;
    const open = () => at.tagged("summary").map(({ textContent }) => textContent).filter((title) => /^Change /.test(title));
    const change = (name: string) => `Change ${marks ? `“${name}”` : name}`;
    const press = async (name: string, label: string) => {
      rowOf(name).button(label).click();
      await turns();
    };
    await press(first, "Change");
    assert.deepEqual(open().filter((title) => title === change(first)), [change(first)]);
    // Untouched, it gives way to another that is asked for. Filled in, it stays until it is sent or closed, and the page says so.
    await press(second, "Change");
    assert.deepEqual(open(), [change(second)], `${first} gives way`);
    const typed = form(at, change(second)).tagged("input")[0] as Page;
    typed.types("!");
    await press(first, "Change");
    assert.deepEqual([open(), typed.value.endsWith("!")], [[change(second)], true], `${second} stays filled in`);
    assert.match(at.textContent, new RegExp(`${change(second)} is filled in and not sent\\. Send it or press Cancel first\\.`));
    form(at, change(second)).button("Cancel").click();
    await press(first, "Change");
    assert.deepEqual(open(), [change(first)]);
    await press(second, ends);
    await press(second, `${ends}: press again`);
    assert.ok(open().includes(change(first)), `${second} is ended, and ${first} stays open`);
    await press(first, ends);
    await press(first, `${ends}: press again`);
    assert.equal(open().includes(change(first)), false, first);
  }
});

test("what was asked for and did not come takes nothing from what is open, and neither does its end", async () => {
  const [ONE, OTHER] = [fixtureId("std", 1), fixtureId("std", 2)];
  const schedule = (id: string) => ({ schedule: id, revision: 1, title: id === ONE ? "Morning" : "Evening", state: "active", starts: { reagent: "r:local.http" }, when: { at: 1 } });
  for (const isLate of [false, true]) {
    let comes = () => {};
    const { ground: on } = await ground({
      "schedule.list": { schedules: { schedules: [schedule(ONE), schedule(OTHER)] } },
      "schedule.inspect": ({ schedule: id }: Json) => {
        const is = { schedule: { ...schedule(id), exact: true, starts: { thread: { thread: THREAD, note: "Look" } } } };
        if (id === ONE) return is;
        return isLate ? new Promise((resolve) => (comes = () => resolve(is))) : refusal("busy", "Try again in a moment.");
      },
      "schedule.delete": ({ schedule: id }: Json) => ({ deleted: { schedule: id } }),
    });
    const made = await shown(automation(on));
    const press = async (name: string, label: string) => {
      (made.classed("row").find((row) => row.tagged("strong")[0]?.textContent === name) as Page).button(label).click();
      await turns();
    };
    const ends = async (name: string) => {
      await press(name, "End this schedule");
      await press(name, "End this schedule: press again");
    };
    const open = () => made.tagged("summary").map(({ textContent }) => textContent).filter((title) => /^Change (Morning|Evening)$/.test(title));
    await press("Morning", "Change");
    const title = form(made, "Change Morning").tagged("input")[0] as Page;
    title.value = "Typed";
    await press("Evening", "Change");
    await ends("Evening");
    comes();
    await turns();
    assert.deepEqual([open(), title.value, title.isConnected], [["Change Morning"], "Typed", true]);
    await ends("Morning");
    assert.deepEqual(open(), []);
  }
});

test("a credential that was ended elsewhere since the page read it is not changed: that is said, its row is read anew, and what is open for another stays", async () => {
  let ended = false;
  const key = (n: number, name: string, state = "live") => ({ entry: fixtureId("ent", n), name, kind: "api_key", hosts: ["a.example"], default: false, disclosable: false, revision: 1, state });
  const { ground: on, kernel } = await ground({ "vault.list": ({ entry }: Json) => (entry ? { entry: { entry: key(entry === fixtureId("ent", 1) ? 1 : 2, entry === fixtureId("ent", 1) ? "Old" : "New", ended && entry === fixtureId("ent", 1) ? "revoked" : "live") } } : { entries: { entries: [key(1, "Old", ended ? "revoked" : "live"), key(2, "New")], more: false } }) });
  const made = await shown(settings(on, "credentials"));
  const row = (name: string) => made.classed("row").find((held) => held.tagged("strong")[0]?.textContent === name) as Page;
  row("New").button("Change").click();
  await turns();
  ended = true;
  row("Old").button("Change").click();
  await turns();
  assert.deepEqual(made.tagged("summary").map(({ textContent }) => textContent).filter((title) => /^Change /.test(title)), ["Change “New”"]);
  assert.ok(made.classed("trouble").some(({ textContent }) => textContent === "“Old” was deleted and can no longer be changed."));
  assert.deepEqual(row("Old").tagged("button"), []);
  assert.deepEqual(kernel.asked("vault.update"), []);
});

test("what a credential holds is replaced in the kernel's form, and code is kept from it on the page", async () => {
  const listed = { entry: fixtureId("ent", 1), name: " OpenAI ", kind: "api_key", hosts: ["api.openai.com"], default: false, disclosable: true, revision: 1, state: "live" };
  const account = { ...listed, entry: fixtureId("ent", 2), name: "Mail", kind: "oauth", disclosable: false };
  const ended = { ...listed, entry: fixtureId("ent", 3), name: "Old", state: "revoked" };
  const destination = { hosts: ["api.openai.com"], scheme: "https", port: 443, methods: ["POST"], paths: [] };
  const { ground: on, kernel } = await ground({
    "vault.list": ({ entry }: Json) => (entry ? { entry: { entry: { ...(entry === fixtureId("ent", 1) ? listed : account), destination } } } : { entries: { entries: [listed, account, ended], more: false } }),
    "vault.update": { updated: { entry: fixtureId("ent", 1), revision: 2 } },
  });
  const made = await shown(settings(on, "credentials"));
  const labels = made.classed("row").map((row) => row.tagged("button").map((button) => button.textContent));
  assert.deepEqual(labels.map((of) => of.filter((label) => label !== "Delete this credential")), [["Change", "Replace"], ["Change", "Connect again"], []]);
  const reads = kernel.asked("vault.list").length;
  kernel.comes = { state: "done" };
  for (const label of ["Replace", "Connect again"]) made.button(label).click();
  await settle();
  assert.deepEqual(kernel.hosted, [["secret_form", fixtureId("ent", 1)], ["secret_form", fixtureId("ent", 2)]]);
  assert.ok(kernel.asked("vault.list").length > reads, "what is there is read again");

  made.button("Change").click();
  await settle();
  await fill(made, "Change “OpenAI”", { "Reagents and programs can read it": false });
  assert.deepEqual(kernel.asked("vault.update"), [{ entry: fixtureId("ent", 1), disclosable: false }]);
});

test("a credential that says no place in a request is not said to be sent, and is given again where it is", async () => {
  const of = (entry: string, kind: string, more: Json = {}) => ({ entry, name: entry, kind, hosts: ["api.example"], default: false, disclosable: false, revision: 1, state: "live", ...more });
  const listed = [of("key", "api_key"), of("account", "oauth"), of("bot", "chat", { placement: "/bot{}" }), of("client", "oauth_client"), of("signs", "signing"), of("parts", "bundle", { disclosable: true }), of("ended", "api_key", { state: "revoked" }), of("left", "oauth", { state: "revoked", placement: "authorization: Bearer {}" })];
  const { ground: on, kernel } = await ground({ "vault.list": { entries: { entries: listed, more: false } } });
  const made = await shown(settings(on, "credentials"));
  const rows = made.classed("row") as Page[];
  const says = rows.map((row) => /not sent until you [a-z ]+(?= ·|[A-Z]|$)|may be sent to api\.example/.exec(row.textContent)?.[0]);
  assert.deepEqual(says, ["not sent until you replace it", "not sent until you connect it again", "may be sent to api.example", "may be sent to api.example", undefined, undefined, undefined, undefined], "one that was ended goes nowhere, and isn’t given again");
  rows[0]!.button("Replace").click();
  rows[1]!.button("Connect again").click();
  await settle();
  assert.deepEqual(kernel.hosted, [["secret_form", "key"], ["secret_form", "account"]]);
});

test("a credential is used first only where CYFR picks one, and the page promises nothing of what code may see", async () => {
  const of = (number: number, name: string, kind: string, more: Json) => ({ entry: fixtureId("ent", number), name, kind, hosts: [], default: true, disclosable: false, revision: 1, state: "live", ...more });
  const held = [of(1, "Signs", "signing", {}), of(2, "Pair", "bundle", { disclosable: true, provider: "one.example" }), of(3, "Loose", "bundle", { disclosable: true })];
  const { ground: on } = await ground({
    "vault.list": ({ entry }: Json) => {
      const { hosts, ...whole } = held.find((it) => it.entry === entry) ?? held[0] as Json;
      return entry ? { entry: { entry: whole } } : { entries: { entries: held, more: false } };
    },
  });
  const made = await shown(settings(on, "credentials"));
  assert.deepEqual(made.classed("row").map((row) => row.textContent.includes("default")), [false, true, false]);
  assert.ok(!made.textContent.includes("can’t be read back"));
  for (const [nth, ticks] of [[0, 0], [1, 1], [2, 0]] as const) {
    (made.classed("row")[nth] as Page).button("Change").click();
    await settle();
    assert.equal(made.tagged("input").filter((input) => input.getAttribute("type") === "checkbox").length, ticks, held[nth]?.name);
  }
});

test("a credential that is only renamed is asked for nothing else, whatever its paths hold, and one path is taken away by itself", async () => {
  const listed = { entry: fixtureId("ent", 1), name: "OpenAI", kind: "api_key", hosts: ["a.example"], default: false, disclosable: false, revision: 1, state: "live" };
  const destination = { hosts: ["a.example"], scheme: "https", port: 443, methods: ["POST"], paths: ["/a", "/a,", "/v1,b"] };
  const { ground: on, kernel } = await ground({
    "vault.list": ({ entry }: Json) => (entry ? { entry: { entry: { ...listed, destination } } } : { entries: { entries: [listed], more: false } }),
    "vault.update": { updated: { entry: fixtureId("ent", 1), revision: 2 } },
  });
  const made = await shown(settings(on, "credentials"));
  const changes = async (filled: Record<string, string>) => {
    made.button("Change").click();
    await settle();
    await fill(made, "Change “OpenAI”", filled);
    return kernel.asked("vault.update").at(-1);
  };
  assert.deepEqual(await changes({ Name: "Work" }), { entry: fixtureId("ent", 1), name: "Work" });
  assert.deepEqual(await changes({ "Paths, one on each line": "/a,\n/v1,b" }), { entry: fixtureId("ent", 1), destination: { ...destination, paths: ["/a,", "/v1,b"] } });
});

test("what was not signed says so, and what is refused says why", async () => {
  const { ground: on, kernel } = await ground({ "pairing.remove": refusal("confirmation_required", "Confirm this change first.", "confirmation_required") });
  const made = await shown(settings(on, "devices"));
  await twice(made, "Remove this device");
  assert.deepEqual([kernel.asked("pairing.remove"), made.classed("trouble")[0]?.textContent], [[{ device: "k1" }], "It wasn’t signed, so nothing was done."]);
});

test("what a paired device calls itself now is said between marks, and one that nobody sees is not said", async () => {
  const device = (nth: number, calls_itself?: string) => ({ device: `k${nth}`, name: `Laptop ${nth}`, state: "admitted", at: 1, here_at: 1, ...(calls_itself === undefined ? {} : { calls_itself }) });
  const { ground: on } = await ground({ "session.list": { listed: { more: false, sessions: [], devices: [device(1, ENDS), device(2, "\u200b"), device(3)] } } });
  const rows = (await shown(settings(on, "devices"))).classed("row").map(({ textContent }) => textContent);
  assert.deepEqual(rows.slice(0, 3).map((row) => /Calls itself now .*”/.exec(row)?.[0]), [`Calls itself now ${SAID}`, undefined, undefined]);
});

test("of two paired devices of one name one is said to be this computer, and each when it came and was last here", async () => {
  const device = (nth: number) => ({ device: `k${nth}`, name: "mira-laptop", state: "admitted", at: nth * 86_400_000, here_at: nth * 86_400_000 + 60_000 });
  const session = { session: "s1", address: "https://home.example", here: true, opened_at: 1, expires_at: 2, device: "k2" };
  const { ground: on } = await ground({ "session.list": { listed: { more: false, sessions: [session], devices: [device(2), device(1)] } } });
  const rows = (await shown(settings(on, "devices"))).classed("row").slice(0, 2).map(({ textContent }) => textContent);
  const says = (nth: number, here?: string) => `Code k${nth} · Let in ${when(device(nth).at)} · ${here ?? `Last used ${when(device(nth).here_at)}`}`;
  assert.deepEqual(rows.map((row) => [row.includes("This computer"), row.includes(says(2, "In use now")), row.includes(says(1))]), [[true, true, false], [false, false, true]]);
});

test("where its person is signed in says until when of a browser alone, and the private link by no address", async () => {
  const session = (nth: number, more: Json) => ({ session: `s${nth}`, opened_at: 1, expires_at: 60_000, ...more });
  const sessions = [session(1, { address: `http://h-${"a".repeat(26)}.localhost:4000`, here: true, device: "k1" }), session(2, { address: "https://home.example" })];
  const { ground: on } = await ground({ "session.list": { listed: { more: false, sessions, devices: [] } } });
  const parts = (await shown(settings(on, "devices"))).classed("part");
  const called = (title: string) => parts.find((part) => part.tagged("h2")[0]?.textContent === title) as Page;
  assert.deepEqual(called("Where you’re signed in").classed("row").map(({ textContent }) => textContent), [`By the private linkHereSigned in ${when(1)}`, `https://home.exampleSigned in ${when(1)} · Expires ${when(60_000)}`]);
  assert.equal(called("Your devices").classed("empty")[0]?.textContent, "No computer with the CYFR app yet. To add one, open Security in the CYFR bar.");
});

test("a search of what is remembered that finds nothing says that, and not that nothing is remembered", async () => {
  const { ground: on } = await ground({ "memory.list": { remembered: { memories: [] } }, "memory.recall": { recalled: { memories: [] } } });
  const memory = (await shown(settings(on, "aqua"))).classed("part").find((part) => part.tagged("h2")[0]?.textContent === "Memory") as Page;
  const about = memory.tagged("input")[0] as Page;
  const says = async (text: string) => {
    about.value = text;
    about.dispatch("change");
    await settle();
    return memory.classed("empty").map(({ textContent }) => textContent);
  };
  assert.deepEqual([await says("the blog"), await says("")], [["No memories match that."], ["Your Aqua hasn’t kept any memories here."]]);
});

test("everybody sees who else is here, an administrator or not, by the names they go by now", async () => {
  const third = fixtureId("usr", 3);
  for (const administrator of [true, false]) {
    let people: Json[] = [{ person: ME, name: "me" }, { person: third, name: "zoe" }, { person: OTHER_PERSON, name: "bob" }];
    const { ground: on } = await ground({
      "athanor.get": { athanor: { ...reads("athanor.get", {})?.athanor, administrator } },
      "shared_thread.everyone": () => ({ everyone: { more: false, people } }),
    });
    const made = await shown(settings(on, "home"));
    const here = made.classed("part").find((part) => part.tagged("h2")[0]?.textContent === "Who else is here") as Page;
    const names = () => here.classed("row").map((row) => row.tagged("strong")[0]?.textContent);
    assert.deepEqual(names(), ["@bob", "@zoe"]);
    // Each row leads somewhere: to the thread of the two, which is begun where there is none.
    assert.deepEqual(here.classed("row").map((row) => row.tagged("button").map(({ textContent }) => textContent)), [["New thread"], ["New thread"]]);
    // The strip begins it, which knows from then on that they sit there.
    const begun: string[] = [];
    Object.assign(on, { writes: async (person: string) => void begun.push(person) });
    (here.classed("row")[0] as Page).button("New thread").click();
    await settle();
    assert.deepEqual(begun, [OTHER_PERSON]);
    people = [{ person: ME, name: "me" }, { person: third, name: "zoe" }, { person: OTHER_PERSON, name: "robert" }];
    await on.people.refresh();
    await settle();
    assert.deepEqual(names(), ["@robert", "@zoe"]);
    // One goes and another comes while the page is open.
    people = [{ person: ME, name: "me" }, { person: OTHER_PERSON, name: "robert" }, { person: fixtureId("usr", 4), name: "ada" }];
    await on.people.refresh();
    await settle();
    assert.deepEqual(names(), ["@ada", "@robert"]);
    people = people.slice(0, 1);
    await on.people.refresh();
    await settle();
    assert.match(here.textContent, /Nobody else is here\./);
  }
  const { ground: alone } = await ground({ "shared_thread.everyone": { everyone: { more: false, people: [{ person: ME, name: "me" }] } } });
  assert.match((await shown(settings(alone, "home"))).textContent, /Who else is hereNobody else is here\./);
});

test("the sessions say how a browser is signed out, how its passkey is taken from it, and how long it stays signed in", async () => {
  assert.match(readFileSync(new URL("../../../../crates/sanctum/src/people.rs", import.meta.url), "utf8"), /SESSION_MS: u64 = 14 \* 24 \* 60 \* 60 \* 1_000;/);
  assert.match(readFileSync(new URL("../../../account/src/devices.html", import.meta.url), "utf8"), /<h1>Your devices<\/h1>/);
  const { ground: on } = await ground();
  const sessions = (await shown(settings(on, "devices"))).classed("part").find((part) => part.tagged("h2")[0]?.textContent === "Where you’re signed in") as Page;
  assert.equal(sessions.classed("quiet")[0]?.textContent, "To sign a browser out, open Security in the CYFR bar. Its passkey can still sign in again. Removing the passkey at cyfr.run, under Your devices, stops that, usually within five minutes, and signs out every browser and device it let in. Left alone, a browser stays signed in for 14 days.");
});

test("whoever is sent to Security is told where it is: in the bar of a host that has one, and in Settings where it has none", async () => {
  const paused = { webhook: { webhooks: { webhooks: [{ webhook: fixtureId("std", 1), title: "Pushes", state: "paused", starts: { thread: THREAD }, path: "/hooks/1" }] } } };
  for (const bar of [true, false]) {
    const { ground: on } = await ground({ "webhook.list": paused.webhook }, undefined, bar);
    const words = [await shown(settings(on, "devices")), await shown(settings(on, "people")), await shown(settings(on, "credentials")), await shown(automation(on))].map((made) => made.textContent).join("\n");
    const where = bar ? "Security in the CYFR bar" : "Security in Settings";
    for (const sentence of [`To refuse one, open ${where}.`, `To sign a browser out, open ${where}.`, `Open ${where} to invite someone.`, `Open ${where} to invite someone. They are listed`, `Open ${where} and press Use again.`]) assert.ok(words.includes(sentence), sentence);
    assert.equal(words.includes("CYFR bar"), bar);
  }
});

test("a page that holds nothing yet says what comes there and has the first thing to do, and what was looked for and not found is a sentence", async () => {
  const none: Record<string, Json> = {
    "file.list": { files: { files: [] } },
    "run.list": { runs: { runs: [] } },
    "channel.list": { channels: { more: false, channels: [] } },
    "share.list": { shares: { more: false, yours: [], offered: [] } },
    "toolserver.list": { servers: { servers: [] } },
    "usage.read": { usage: { yours: [], others: [] } },
  };
  const views: [(on: Ground) => View, title: string, way: string | undefined, asked?: string][] = [
    [(on) => files(on), "No files yet", "Put files here", "pick"],
    [(on) => settings(on, "credentials"), "No credentials yet", "Add a credential", "secret_form"],
    [(on) => settings(on, "shares"), "Nothing shared yet", "Share a credential", "share_form"],
    [(on) => settings(on, "chats"), "No chats yet", "Connect a chat", "pair_form"],
    [(on) => settings(on, "servers"), "No tool servers yet", "Connect a server"],
    [(on) => settings(on, "usage"), "Nothing used in the last 30 days", undefined],
  ];
  for (const [make, title, way] of views) {
    const { ground: on } = await ground(none);
    const view = make(on);
    const made = await shown(view);
    const said = made.classed("nothing-yet");
    // One stands on a page, with one drawing in it, and is heard as what it says.
    assert.deepEqual(said.map((one) => [one.tagged("strong")[0]?.textContent, one.classed("bath").length, one.tagged("button").map(({ textContent }) => textContent)]), [[title, 1, way ? [way] : []]], title);
    assert.equal(said[0]?.classed("nothing-said")[0]?.getAttribute("role"), "status", title);
    if (way === "Connect a server") {
      const opens = form(made, words("toolserver.create").title);
      assert.equal(opens.hasAttribute("open"), false, title);
      said[0]?.button(way).click();
      assert.deepEqual([opens.hasAttribute("open"), document.activeElement === (opens.tagged("input")[0] as unknown)], [true, true], title);
    }
    view.end?.();
  }

  const { ground: on } = await ground(none);
  const view = automation(on);
  const made = await shown(view);
  // Over what else there is to start, it is one sentence.
  assert.deepEqual([made.classed("nothing-yet").length, made.classed("empty")[0]?.textContent], [0, "No runs yet. They stay listed here for up to 30 days."]);
  const looks = made.tagged("input").find((one) => one.getAttribute("aria-label") === "Filter runs by reagent") as Page;
  looks.value = "weather";
  looks.dispatch("change");
  await shown(view);
  assert.deepEqual([made.classed("nothing-yet").length, made.classed("empty")[0]?.textContent], [0, "No runs match."]);
  view.end?.();
  const inner = await shown(files((await ground(none)).ground, "data/letters/"));
  assert.deepEqual([inner.classed("nothing-yet").length, inner.classed("empty")[0]?.textContent], [0, "This folder is empty."]);
});

test("each of the settings has a picture before its name, and Security is first, which the host opens", async () => {
  const { ground: on } = await ground();
  const asked: unknown[] = [];
  const made = await shown(settings({ ...on, secures: (way) => void asked.push(way) }, "usage"));
  const [first, ...areas] = made.classed("sections")[0]?.tagged("button") as Page[];
  assert.deepEqual([first?.textContent, first?.getAttribute("aria-current")], ["Security", null]);
  first?.click();
  assert.deepEqual([asked.length, asked[0] === first], [1, true]);
  assert.equal(areas.length, SECTIONS.length);
  const drawn = areas.map((area) => (area.children[0] as Page).tagged("path").map((path) => path.getAttribute("d")).join(""));
  assert.ok(areas.every((area) => (area.children[0] as Page).tagName.toLowerCase() === "svg") && drawn.every((path) => path !== ""));
  assert.equal(new Set(drawn).size, SECTIONS.length, "two have one picture");
});

test("what is remembered is read a page at a time, found by what it is about, and forgotten when asked twice", async () => {
  const { ground: on, kernel } = await ground({ "memory.forget": { forgotten: {} } });
  const made = await shown(settings(on, "aqua"));
  const memory = made.classed("part").find((part) => part.tagged("h2")[0]?.textContent === "Memory") as Page;
  assert.equal(memory.classed("row").length, 1);
  memory.button("More").click();
  await settle();
  assert.deepEqual([kernel.asked("memory.list"), memory.classed("row").length, memory.button("More").hidden], [[{}, { before: 7 }], 2, true]);
  const about = memory.tagged("input")[0] as Page;
  about.value = "the blog";
  about.dispatch("change");
  await settle();
  assert.deepEqual([kernel.asked("memory.recall"), memory.classed("row").map((row) => row.tagged("strong")[0]?.textContent)], [[{ about: "the blog" }], ["About the blog"]]);
  await twice(memory, "Delete");
  assert.deepEqual(kernel.asked("memory.forget"), [{ memory: "m1" }]);
});

test("what asks for a second press waits for it however long that takes, and no longer than its person stays with it", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  page();
  let done = 0;
  const made = sure("Remove", () => void done++) as unknown as Page;
  document.body.append(made as unknown as Node);
  made.click();
  t.mock.timers.tick(3_600_000);
  assert.deepEqual([made.says, document.activeElement === (made as unknown), done], ["Remove: press again", true, 0]);
  made.click();
  assert.deepEqual([made.says, done], ["Remove", 1]);

  made.click();
  made.dispatch("blur");
  assert.equal(made.says, "Remove");
  // Where the page is another size the button may be elsewhere: it is asked anew.
  made.click();
  happens("resize");
  assert.equal(made.says, "Remove");
  made.click();
  assert.deepEqual([made.says, done], ["Remove: press again", 1]);
});

test("what a first press reads is there before the second is asked for, and one that was let go or pressed again meanwhile asks nothing", async () => {
  page();
  const done: string[] = [];
  const ready: ((found?: { label: string; seen: string }) => void)[] = [];
  const made = sure<string>("Dismiss", (seen) => void done.push(seen), { look: () => new Promise((resolve) => ready.push(resolve)) }) as unknown as Page;
  document.body.append(made as unknown as Node);
  const finds = async (look: number, seen?: string) => {
    ready[look]?.(seen === undefined ? undefined : { label: `Dismiss ${seen}`, seen });
    await settle();
    return made.says;
  };
  // Pressed again while it reads, it reads anew: what the older press finds asks nothing.
  made.click();
  made.click();
  assert.deepEqual([made.says, ready.length, done], ["Dismiss", 2, []]);
  assert.equal(await finds(0, "one"), "Dismiss");
  made.dispatch("blur");
  assert.equal(await finds(1, "two"), "Dismiss");
  // One that finds nothing to do asks nothing.
  made.click();
  assert.equal(await finds(2), "Dismiss");
  made.click();
  assert.equal(await finds(3, "four"), "Dismiss four: press again");
  made.click();
  assert.deepEqual([made.says, done], ["Dismiss", ["four"]]);
});

test("only an administrator is shown the people of a CYFR and what changes its limits", async () => {
  const { ground: on } = await ground();
  assert.ok((await shown(settings(on, "home"))).button("Change settings"));
  assert.ok((await shown(settings(on, "home"))).button("People"));
  const people = await shown(settings(on, "people"));
  // Each is called what every other page calls them, and nobody by an id. A rule for somebody who is here is said by how they stand; what is left is of accounts nobody has come in by.
  const parts = people.classed("part").filter(({ hidden }) => !hidden).map((held) => [held.tagged("h2")[0]?.textContent, held.classed("row").map((row) => row.tagged("strong")[0]?.textContent)]);
  assert.deepEqual(parts, [["Members", ["You", "@bob"]], ["Invitations", ["Sam"]], ["Not here yet", ["Someone (…c0de)"]]]);
  assert.doesNotMatch(people.textContent, /per_|usr_/);
  assert.equal(((await shown(settings(on, "home"))).button("People") as Page).hidden, false);
  const { ground: member } = await ground({ "athanor.get": athanor(false) });
  const made = await shown(settings(member, "home"));
  assert.throws(() => made.button("Change settings"));
  assert.equal(made.button("People").hidden, true);
});

test("nobody is told that there is nothing here on a page that has something, whoever they were as the page was opened", async () => {
  let administrator = true;
  // What a home says to whoever does not administer it, of what only an administrator reads.
  const { ground: on, kernel } = await ground({
    "athanor.get": () => athanor(administrator),
    "settings.get": () => (administrator ? reads("settings.get", {}) : refusal("not_offered_here", "There is nothing here.", "not_found")),
  });
  const shows = async () => {
    kernel.calls.length = 0;
    const made = await shown(settings(on, "home"));
    return [made.tagged("h2").map(({ textContent }) => textContent), made.button("People").hidden, made.classed("trouble").map(({ textContent }) => textContent).filter(Boolean), kernel.calls.some(([op]) => op === "settings.get")];
  };
  const [administers, stands] = [[["Your account", "How this CYFR is reached", "Limits", "Who else is here", "Activity"], false, [], true], [["Your account", "Who else is here", "Activity"], true, [], false]];
  assert.deepEqual(await shows(), administers);
  // Another session of theirs, or another administrator, changed what they may do: the same Prism goes on.
  administrator = false;
  assert.deepEqual(await shows(), stands);
  administrator = true;
  assert.deepEqual(await shows(), administers);
});

test("what is an administrator's is shown on the home's own word alone, and goes where it does not say or refuses", async () => {
  type Says = "administers" | "stands" | "nothing" | "refuses";
  let says: Says = "administers";
  const nowhere = refusal("not_found", "There is nothing here.", "not_found");
  const { ground: on, kernel } = await ground({
    "athanor.get": () => (says === "nothing" ? refusal("busy", "Try again in a moment.") : athanor(says !== "stands")),
    "settings.get": () => (says === "administers" ? reads("settings.get", {}) : nowhere),
  });
  const parts = (made: Page) => [made.tagged("h2").map(({ textContent }) => textContent), made.button("People").hidden, made.classed("trouble").map(({ textContent }) => textContent).filter(Boolean)];
  const again = async (made: Page) => {
    made.button("Try again").click();
    for (let turn = 0; turn < 4; turn++) await settle();
    return parts(made);
  };
  const [administers, stands] = [[["Your account", "How this CYFR is reached", "Limits", "Who else is here", "Activity"], false, []], [["Your account", "Who else is here", "Activity"], true, []]];
  // Its person administered this CYFR as Prism opened. The home does not say now.
  says = "nothing";
  const made = await shown(settings(on, "home"));
  assert.deepEqual(parts(made), [["Who else is here", "Activity"], true, ["Try again in a moment."]]);
  assert.equal(kernel.calls.some(([op]) => op === "settings.get"), false);
  says = "administers";
  // The way to People is there again with the limits, on the settings that were open.
  assert.deepEqual(await again(made), administers);
  says = "nothing";
  const later = await shown(settings(on, "home"));
  says = "stands";
  assert.deepEqual(await again(later), stands);
  // It says that they do, and refuses all the same: it is asked once more, and then only as they ask.
  says = "refuses";
  kernel.calls.length = 0;
  const refused = await shown(settings(on, "home"));
  assert.deepEqual(parts(refused), [["Who else is here", "Activity"], true, ["This CYFR didn’t say what you may see here."]]);
  assert.deepEqual(kernel.calls.filter(([op]) => !["decision.list", "shared_thread.everyone"].includes(op)).map(([op]) => op), ["athanor.get", "settings.ways", "settings.get", "athanor.get", "settings.ways", "settings.get"]);
  says = "administers";
  assert.deepEqual(await again(refused), administers);
});

test("the registries everybody uses are changed by whoever the home says administers it, and by nobody it does not say that of", async () => {
  let says: (() => unknown) = () => athanor(true);
  const { ground: on } = await ground({ "athanor.get": () => says() });
  const offers = async () => (await shown(settings(on, "registries"))).tagged("summary").some(({ textContent }) => textContent === words("registry.offer").title);
  assert.equal(await offers(), true);
  says = () => refusal("busy", "Try again in a moment.");
  assert.equal(await offers(), false);
});

test("limits that cannot be read say so where they stand, and not over the page", async () => {
  const { ground: on } = await ground({ "settings.get": refusal("busy", "Try again in a moment.") });
  const made = await shown(settings(on, "home"));
  const limits = made.classed("part").find((held) => held.tagged("h2")[0]?.textContent === "Limits") as Page;
  assert.deepEqual([limits, made].map((held) => held.classed("trouble").map(({ textContent }) => textContent).filter(Boolean)), [["Try again in a moment."], ["Try again in a moment."]]);
});

test("what the page of decisions leaves out, and what a program is held to, is said where each stands", async () => {
  const { ground: on } = await ground({});
  const home = await shown(settings(on, "home"));
  const decisions = home.classed("part").find((held) => held.tagged("h2")[0]?.textContent === "Activity") as Page;
  assert.ok(decisions.textContent.includes("Which file, person or page it was about isn’t kept here."));
  const made = await shown(programsPage(on));
  assert.ok(form(made, OWN).textContent.includes("Its memory is limited, whatever it asks for."));
});

test("the page says what goes once somebody is over their storage limit, also before there is one", async () => {
  for (const caps of [{ athanor_bytes: 1000 }, {}]) {
    const { ground: on } = await ground({ "settings.get": () => ({ settings: { caps, revision: 1 } }) });
    const made = await shown(settings(on, "home"));
    // It stands at the storage where that is read, and at the field where it is set, above what sends it.
    const OVER = "If someone is over their storage limit, CYFR deletes their oldest finished runs to make room.";
    const storage = made.classed("row").find((row) => row.tagged("strong")[0]?.textContent === "Storage for each person, in GB") as Page;
    const field = form(made, words("settings.update").title).tagged("label").find((label) => label.tagged("span")[0]?.textContent === "Storage for each person, in GB") as Page;
    assert.deepEqual([storage.textContent.endsWith(OVER), field.tagged("small")[0]?.textContent], [true, OVER]);
  }
});

test("what a person may keep is read and typed in gigabytes, and goes back to the byte where nobody changed it", async () => {
  for (const [bytes, said] of [[50_000_000_000, "50"], [1_500_000_000, "1.5"], [1000, "0.000001"], [9_007_199_254_740_991, "9,007,199.254740991"], [0, "0"], [1, "0.000000001"], [10_000_000_000, "10"]] as const) {
    const { ground: on, kernel } = await ground({ "settings.get": () => ({ settings: { caps: { athanor_bytes: bytes, seats_per_thread: 5 }, revision: 1 } }), "settings.update": { updated: { revision: 2 } } });
    const made = await shown(settings(on, "home"));
    const label = "Storage for each person, in GB";
    assert.equal(made.classed("row").find((row) => row.textContent.startsWith(label))?.textContent, `${label}${said}If someone is over their storage limit, CYFR deletes their oldest finished runs to make room.`);
    const title = words("settings.update").title;
    await fill(made, title, { "People in one shared thread": "6" });
    await fill(made, title, { [label]: "2.5" });
    assert.deepEqual(kernel.asked("settings.update").map(({ caps }) => caps), [{ athanor_bytes: bytes, seats_per_thread: 6 }, { athanor_bytes: 2_500_000_000, seats_per_thread: 5 }]);
  }
  // What is typed is what is kept, to the last byte there is a digit for: anything else is not sent.
  const typed = async (text: string) => {
    const { ground: on, kernel } = await ground({ "settings.get": () => ({ settings: { caps: { athanor_bytes: 50 }, revision: 1 } }), "settings.update": { updated: { revision: 2 } } });
    const made = await shown(settings(on, "home"));
    const title = words("settings.update").title;
    await fill(made, title, { "Storage for each person, in GB": text });
    return kernel.asked("settings.update")[0]?.caps.athanor_bytes ?? form(made, title).classed("trouble")[0]?.textContent;
  };
  for (const [text, bytes] of [["9007199.254740988", 9_007_199_254_740_988], ["0.1", 100_000_000], [".5", 500_000_000], ["5.", 5_000_000_000], ["1.2300000000000", 1_230_000_000], ["0", 0]] as const) assert.equal(await typed(text), bytes, text);
  for (const text of ["0.0000000001", "1e3", "-1", "."]) assert.equal(await typed(text), "Enter gigabytes as a number, with at most nine digits after the point.", text);
  // A browser says nothing of what it cannot read as a number, but that it is there: a limit is not taken away for it, whichever it is.
  for (const label of ["Storage for each person, in GB", "People in one shared thread"]) {
    const { ground: on, kernel } = await ground({ "settings.get": () => ({ settings: { caps: { athanor_bytes: 50, seats_per_thread: 20 }, revision: 1 } }), "settings.update": { updated: { revision: 2 } } });
    const made = await shown(settings(on, "home"));
    const change = form(made, words("settings.update").title);
    const field = change.tagged("label").find((held) => held.tagged("span")[0]?.textContent === label)?.tagged("input")[0] as Page;
    change.open = true;
    Object.assign(field, { value: "", validity: { badInput: true } });
    change.button(words("settings.update").title).click();
    await settle();
    assert.deepEqual([kernel.asked("settings.update"), change.classed("trouble")[0]?.textContent], [[], `${label} can’t be read. Write it in digits.`]);
    Object.assign(field, { validity: { badInput: false } });
    change.button(words("settings.update").title).click();
    await settle();
    assert.equal(kernel.asked("settings.update").length, 1, "one that was left empty is no limit");
  }
  assert.equal(await typed("9007199.254740992"), "That is too many gigabytes. Leave it empty for no limit.");
});

test("what others share is said of now: whoever had something shared with them before is not told that they never did", async () => {
  const { ground: on } = await ground({ "share.list": { shares: { yours: [], offered: [], more: false } }, "vault.list": { entries: { entries: [], more: false } } });
  const made = await shown(settings(on, "shares"));
  assert.ok(made.classed("part").some((held) => held.textContent === "Shared with youNothing is shared with you."));
});

test("memory that was used is never said to be none", async () => {
  const used = (amount: number) => ({ day: 20_000, kind: "run", amount });
  const { ground: on } = await ground({ "usage.read": { usage: { yours: [used(0), used(1), used(359_999), used(360_000)], others: [] } } });
  const made = await shown(settings(on, "usage"));
  assert.deepEqual(made.tagged("td").map(({ textContent }) => textContent).filter((said) => said.includes("GB hours")), ["0.0 GB hours", "less than 0.1 GB hours", "less than 0.1 GB hours", "0.1 GB hours"]);
});

test("a run says what its person had changed of the reagent's defaults as it began", async () => {
  const [moved, plain] = ["exec_01a09fee-07cc-791f-a598-e7f90608c9e2", "exec_01a09fee-07cc-791f-a598-e7f90608c9e3"];
  const ran = { entry: "r:local.asks:1.0.0", function: "api#go", state: "completed", origin: "interactive", started_at: 1, ended_at: 2 };
  const { ground: on } = await ground({
    "run.get": ({ run }: Json) => ({ run: { run: { run, ...ran }, uncertain: [], ...(run === moved ? { changes: { base_url: "https://gw.example" } } : {}) } }),
  });
  const said = async (named: string) => {
    const parts = (await shown(run(on, named))).classed("part");
    return parts.find((held) => held.tagged("h2")[0]?.textContent === "Changed defaults")?.textContent;
  };
  assert.match((await said(moved)) ?? "", /https:\/\/gw\.example/);
  assert.equal(await said(plain), undefined);
});

test("an entry says which of the changed defaults its version does not use", async () => {
  const of = (unused?: Json[]) => ({ entry: { entry: "r:local.asks", active: "1.0.0", changes: { at: "https://gw.example", weeks: 1 }, ...(unused && { unused }), versions: [] } });
  const said = async (unused?: Json[]) => {
    const { ground: on } = await ground({ "entry.inspect": of(unused) });
    const parts = (await shown(entry(on, "r:local.asks"))).classed("part");
    return parts.find((held) => held.tagged("h2")[0]?.textContent === "Changed defaults")?.textContent ?? "";
  };
  const both = await said([{ default: "at", address: true, version: "2.0.0" }, { default: "weeks", address: false }, { default: "to", address: true }]);
  assert.match(both, /Version 1\.0\.0, which is in use, doesn’t send to your at: it has an address of its own\. Version 2\.0\.0 does send there\./);
  assert.match(both, /doesn’t use your weeks\. No version here does\./);
  assert.match(both, /doesn’t send to your to: it has an address of its own\. No version here can send to what you wrote\./);
  assert.doesNotMatch(await said(), /in use/);
  // Each by the name it is written by.
  const { ground: on } = await ground({ "entry.inspect": { entry: { entry: "r:local.asks", active: "1.0.0", changes: { base_url: "https://gw.example" }, versions: [] } } });
  assert.ok((await shown(entry(on, "r:local.asks"))).tagged("dt").some(({ textContent }) => textContent === "base_url"));
});

test("beside the only administrator nothing is offered that the home refuses, and the way to invite somebody is a key on the page", async () => {
  const one = (nth: number, administrator: boolean, admitted = true) => ({ account: `a${nth}`, administrator, admitted, bytes: 5, person: fixtureId("usr", nth), name: `p${nth}`, state: admitted ? "live" : "archived", erasable: false });
  const [deny = "", demote = "", promote = ""] = ["door.deny", "door.demote", "door.promote"].map((op) => words(op as Parameters<typeof words>[0]).title);
  const offered = async (people: Json[], pages = false) => {
    const asked: HTMLElement[] = [];
    const { ground: on } = await ground({ "door.list": ({ show, after }: Json) => ({ [show]: show !== "people" ? { more: false, [show]: [] } : pages ? { more: after === undefined, people: after === undefined ? people.slice(0, 1) : people.slice(1) } : { more: false, people } }) });
    const made = await shown(settings({ ...on, secures: (way) => void asked.push(way) }, "people"));
    return { made, asked, rows: () => made.classed("row").filter((row) => /^@p/.test(row.tagged("strong")[0]?.textContent ?? "")).map((row) => [row.tagged("button").filter(({ hidden }) => !hidden).map(({ textContent }) => textContent), row.classed("quiet").filter(({ hidden }) => !hidden).some(({ textContent }) => textContent === "A CYFR keeps at least one administrator.")]) };
  };
  // One administrator among everybody: neither key stands beside them, and a line says why. A removed administrator counts for nothing.
  const alone = await offered([one(1, true), one(2, false), one(3, true, false)]);
  assert.deepEqual(alone.rows(), [[[], true], [[promote, deny], false], [["Allow again"], false]]);
  // Two of them: each may be made a member or removed.
  assert.deepEqual((await offered([one(1, true), one(2, true)])).rows(), [[[demote, deny], false], [[demote, deny], false]]);
  // A list that is not read whole says nothing of how many there are.
  assert.deepEqual((await offered([one(1, true), one(2, false)], true)).rows(), [[[demote, deny], false]]);
  // Security is opened from where its person looks for the invitation.
  const opens = alone.made.button("Open Security");
  opens.click();
  assert.deepEqual(alone.asked, [opens]);
});

test("whoever is let in may be made an administrator or removed, whoever is not is let back in, and what they left is erased while it is there", async () => {
  // Whoever is let in again has nothing here until they sign in: what they had may be erased by then.
  // From when on it can be erased is the home's to say: this one's time has come by the browser's clock, and by the home's it has not.
  const later = Date.now() - 3 * 86_400_000;
  const known = [["live", true], ["archived", false], ["archived", false, later], ["purging", false], ["erased", false], ["erased", true]] as const;
  const people = known.map(([state, admitted, erasable_at], nth) => ({ account: `a${nth}`, administrator: false, admitted, bytes: state === "erased" ? 0 : 5, person: fixtureId("usr", nth), name: erasable_at === later ? "just-out" : `${state}-${admitted}`, state, erasable: state === "archived" && !erasable_at, ...(erasable_at ? { erasable_at } : {}) }));
  const { ground: on } = await ground({ "door.list": ({ show }: Json) => ({ [show]: { more: false, [show]: show === "people" ? people : [] } }) });
  const made = await shown(settings(on, "people"));
  const offered = made.classed("row").map((row) => [row.tagged("strong")[0]?.textContent, row.classed("pill").map(({ textContent }) => textContent), row.tagged("button").map(({ textContent }) => textContent)]);
  const [deny = "", erase = "", promote] = ["door.deny", "athanor.erase", "door.promote"].map((op) => words(op as Parameters<typeof words>[0]).title);
  assert.deepEqual(offered, [
    ["@live-true", [], [promote, deny]],
    ["@archived-false", ["Removed"], ["Allow again", erase]],
    // What cannot be erased yet says from when it can be, and has no button that is refused.
    ["@just-out", ["Removed"], ["Allow again"]],
    ["@purging-false", ["Removed", "Being erased"], []],
    ["@erased-false", ["Removed", "Erased"], ["Allow again"]],
    ["@erased-true", ["Not signed in yet"], [promote, deny]],
  ]);
  assert.deepEqual(made.classed("row").map(({ textContent }) => textContent.includes("Can be erased from")), [false, false, true, false, false, false]);
  assert.ok(made.classed("row")[2]?.textContent.includes(`Can be erased from ${when(later)}`));
  assert.equal(made.classed("part").find((held) => held.tagged("h2")[0]?.textContent === "Not here yet")?.hidden, true);
  // What would come of it is said as a first press asks, at that button alone, and is of that very person.
  const says = () => made.classed("row").map((row) => row.classed("asks").map(({ textContent }) => textContent.replace(/^.*?: press again/, "")).join());
  const presses = async (nth: number, label: string) => {
    const pressed = (made.classed("row")[nth] as Page).button(label);
    pressed.click();
    await settle();
    const said = says();
    pressed.dispatch("blur");
    return said;
  };
  const only = (nth: number, sentence: RegExp, found: string[]) => found.forEach((said, at) => (at === nth ? assert.match(said, sentence) : assert.equal(said, "")));
  assert.ok(says().every((said) => said === ""));
  only(0, /One-to-one threads with them close, for you too\. What they kept here stays, and nobody can open it\.$/, await presses(0, deny));
  only(1, /^They get back their threads, files, memory and credentials, and what is shared with everyone here\. What others shared with them by name doesn’t come back, nor does what they shared, and their schedules stay paused.* Either of the two can start a one-to-one thread again once both are here, with what was said in it if that is still kept\.$/, await presses(1, "Allow again"));
  only(1, /deleted for good/, await presses(1, erase));
  only(4, /^What they had here was erased, .* Either of the two can start a one-to-one thread again once both are here, with what was said in it if that is still kept\.$/, await presses(4, "Allow again"));
  // Of somebody who left nothing here, nothing is said to stay.
  only(5, /^They can no longer sign in\. Nothing of theirs is kept here but what they said in shared threads\.$/, await presses(5, deny));
});

/** A home with this page's person and Bob, whom its door lets in or not, as the home answers it. */
async function withBob() {
  let isIn = true;
  let revision = 1;
  const account = "bob";
  const bob = () => ({ account, revision, administrator: false, admitted: isIn, bytes: 5, person: OTHER_PERSON, name: "bob", state: isIn ? "live" : "archived", erasable: false, ...(isIn ? {} : { erasable_at: Date.now() + 86_400_000 }) });
  const alice = { account: "alice", revision: 1, administrator: true, admitted: true, bytes: 1, erasable: false, person: ME, name: "alice", state: "live" };
  const made = await ground({
    "door.list": ({ show }: Json) => ({ [show]: { more: false, [show]: show === "people" ? [alice, bob()] : show === "rules" ? [{ account, person: OTHER_PERSON, rule: isIn ? "allow" : "deny" }] : [] } }),
    "door.deny": () => (([isIn, revision] = [false, revision + 1]), { denied: { account, person: OTHER_PERSON } }),
    "door.allow": ({ seen }: Json) => (seen !== revision ? { changed: { revision } } : (([isIn, revision] = [true, revision + 1]), { allowed: { account, person: OTHER_PERSON } })),
    // A home names nobody to everyone whom it lets in no more.
    "shared_thread.everyone": () => ({ everyone: { more: false, people: [{ person: ME, name: "alice" }, ...(isIn ? [{ person: OTHER_PERSON, name: "bob" }] : [])] } }),
  });
  return { ...made, asked: (op: string) => made.kernel.calls.filter(([called]) => called === op).length };
}

test("whoever was removed is let back in where they stand, by the name they had, and by no single press", async () => {
  const { ground: on, asked } = await withBob();
  const made = await shown(settings(on, "people"));
  const row = () => made.classed("row")[1] as Page;
  const stands = () => [row().tagged("strong")[0]?.textContent, row().classed("pill").map(({ textContent }) => textContent), row().tagged("button").map(({ textContent }) => textContent)];
  const { title: remove } = words("door.deny");
  const isIn = ["@bob", [], [words("door.promote").title, remove]];
  assert.deepEqual(stands(), isIn);
  // Whoever would remove themselves is told of themselves.
  const mine = made.classed("row")[0] as Page;
  mine.button(remove).click();
  assert.match(mine.classed("asks")[0]?.textContent ?? "", /: press againYou are signed out everywhere\..* until an administrator allows you again\.$/);
  await twice(row(), remove);
  for (let turn = 0; turn < 5; turn++) await settle();
  // The page says how he stands by now, and nobody chooses him any more.
  assert.deepEqual(stands(), ["@bob", ["Removed"], ["Allow again"]]);
  // It is said in his row, and not above the list: that would push somebody else's button under the pointer.
  const came = () => (made.classed("feedback")[0]?.textContent ? "above the list" : row().classed("row-says")[0]?.textContent);
  assert.equal(came(), "@bob was removed. What they had here stays locked until you allow them again.");
  assert.deepEqual((await on.people.others())(), []);
  row().button("Allow again").click();
  await settle();
  assert.equal(asked("door.allow"), 0);
  row().button("Allow again: press again").click();
  for (let turn = 0; turn < 6; turn++) await settle();
  assert.deepEqual([asked("door.allow"), stands(), came()], [1, isIn, "@bob is allowed again. They get back what they had here."]);
  assert.deepEqual((await on.people.others())(), [[OTHER_PERSON, "@bob"]]);
  // There is no other way in on the page than an invitation.
  assert.equal(made.classed("body")[0]?.tagged("details").length, 0);
});

test("whoever a name is not enough for is told by the end of their account, as on the card, and an administrator's names stay on the page", async () => {
  const [gone, here, nameless] = [fixtureId("usr", 1), fixtureId("usr", 2), fixtureId("usr", 3)];
  // Their accounts end otherwise than their ids here: the card for a change to them says the account, and no id is on it.
  const of = (person: string, end: string, name?: string) => ({ account: `per_${"0".repeat(60)}${end}`, administrator: person === ME, admitted: person !== gone, bytes: 1, erasable: false, person, ...(name ? { name } : {}), state: person === gone ? "archived" : "live" });
  const pages = [[of(gone, "beef", "bob"), of(nameless, "8690")], [of(here, "cafe", "bob"), of(ME, "f00d", "alice")]];
  let isRead = false;
  const { ground: on } = await ground({
    "door.list": ({ show, after }: Json) => (show !== "people" ? { [show]: { more: false, [show]: [] } } : { people: { more: !after, people: pages[after ? 1 : 0] } }),
    "shared_thread.everyone": () => ({ everyone: { more: false, people: [{ person: ME, name: "alice" }, { person: here, name: isRead ? "bob" : "carol" }] } }),
  });
  const made = await shown(settings(on, "people"));
  const names = () => made.classed("row").map((row) => row.tagged("strong")[0]?.textContent);
  assert.deepEqual(names(), ["@bob", "Someone (…8690)"]);
  // Whoever is read after says who the first is not.
  made.button("More").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual(names(), ["@bob (…beef)", "Someone (…8690)", "@bob (…cafe)", "You"]);
  // Nobody else is told what whoever is out was called, and this page's person is told it here alone.
  isRead = true;
  await on.people.refresh(true);
  assert.match(on.people.name(gone), /^Someone /);
  assert.equal(on.people.name(here), "@bob");
});

test("names that were being read as somebody was removed do not bring them back to be chosen", async () => {
  const { ground: on, kernel } = await withBob();
  const everyone = kernel.answers["shared_thread.everyone"] as () => Json;
  const made = await shown(settings(on, "people"));
  // The home answers this one of before, and only later.
  const before = everyone();
  let answers = () => {};
  kernel.answers["shared_thread.everyone"] = () => new Promise((resolve) => (answers = () => resolve(before)));
  void on.people.refresh();
  await settle();
  kernel.answers["shared_thread.everyone"] = everyone;
  await twice(made.classed("row")[1] as Page, words("door.deny").title);
  for (let turn = 0; turn < 5; turn++) await settle();
  answers();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual((await on.people.others())(), []);
});

test("after any change the whole page is read again, one of an invitation too", async () => {
  const { ground: on, kernel } = await ground({ "invitation.revoke": { revoked: { invitation: "i1" } } });
  const made = await shown(settings(on, "people"));
  kernel.calls.length = 0;
  await twice(made, words("invitation.revoke").title);
  for (let turn = 0; turn < 5; turn++) await settle();
  assert.deepEqual(kernel.calls.map(([op, { show }]) => show ?? op), ["invitation.revoke", "athanor.get", "people", "rules", "invitations", "shared_thread.everyone"]);
});

test("whoever administers a CYFR no more, by another's hand, is shown how they stand and not the people", async () => {
  let administrator = true;
  const { ground: on, kernel, gone } = await ground({ "athanor.get": () => athanor(administrator), "door.promote": { promoted: { account: "bob", person: OTHER_PERSON } } });
  const made = await shown(settings(on, "people"));
  administrator = false;
  kernel.calls.length = 0;
  made.button(words("door.promote").title).click();
  for (let turn = 0; turn < 4; turn++) await settle();
  assert.deepEqual([gone, kernel.calls.map(([op]) => op)], [[{ page: "settings", section: "home" }], ["door.promote", "athanor.get"]]);
  // Nor is a page that is opened then read at all.
  gone.length = kernel.calls.length = 0;
  await shown(settings(on, "people"));
  assert.deepEqual([gone, kernel.calls.map(([op]) => op)], [[{ page: "settings", section: "home" }], ["athanor.get"]]);
});

test("whoever takes their own administration away is shown how they stand, and no page that is not theirs any more", async () => {
  let administrator = true;
  const { ground: on, gone } = await ground({
    "athanor.get": () => ({ athanor: { ...(reads("athanor.get", {}) as Json).athanor, administrator } }),
    "door.demote": () => ((administrator = false), { demoted: { account: "alice", person: ME } }),
  });
  const made = await shown(settings(on, "people"));
  await twice(made.classed("row")[0] as Page, words("door.demote").title);
  for (let turn = 0; turn < 5; turn++) await settle();
  assert.deepEqual([on.people.me?.administrator, gone], [false, [{ page: "settings", section: "home" }]]);
});

test("a home that refuses the people, or does not say who asks, leaves nobody's name on the page", async () => {
  let says: "administers" | "stands" | "nothing" = "administers";
  const nowhere = () => refusal("not_found", "There is nothing here.", "not_found");
  const removed = { account: "per_0000beef", revision: 2, administrator: false, admitted: false, bytes: 1, erasable: false, person: fixtureId("usr", 1), name: "rook", state: "archived" };
  const first = { more: true, people: [{ ...removed, account: "alice", administrator: true, admitted: true, person: ME, name: "alice", state: "live" }, removed] };
  const { ground: on, gone } = await ground({
    "athanor.get": () => (says === "nothing" ? refusal("busy", "Try again in a moment.") : athanor(says === "administers")),
    "door.list": ({ show }: Json) => (says !== "administers" ? nowhere() : { [show]: show === "people" ? first : { more: false, [show]: [] } }),
    "door.allow": () => (says === "administers" ? { allowed: { account: removed.account } } : nowhere()),
  });
  const names = (made: Page) => made.classed("row").map((row) => row.tagged("strong")[0]?.textContent);
  const troubles = (made: Page) => made.classed("trouble").map(({ textContent }) => textContent).filter(Boolean);
  // An action is refused, as is a further piece of the list: each is by whoever administers it no more.
  for (const does of [async (made: Page) => twice(made.classed("row")[1] as Page, "Allow again"), async (made: Page) => made.button("More").click()]) {
    says = "administers";
    gone.length = 0;
    const made = await shown(settings(on, "people"));
    assert.deepEqual(names(made), ["You", "@rook"]);
    says = "stands";
    await does(made);
    for (let turn = 0; turn < 4; turn++) await settle();
    assert.deepEqual([names(made), troubles(made), gone], [[], [], [{ page: "settings", section: "home" }]]);
  }
  // The home does not say who it is, as the page is opened or after a refusal: it asks again as they ask it to.
  says = "administers";
  const made = await shown(settings(on, "people"));
  says = "nothing";
  await twice(made.classed("row")[1] as Page, "Allow again");
  for (let turn = 0; turn < 4; turn++) await settle();
  assert.deepEqual([names(made), troubles(made)], [[], ["Try again in a moment."]]);
  assert.deepEqual(names(await shown(settings(on, "people"))), []);
  says = "administers";
  made.button("Try again").click();
  for (let turn = 0; turn < 4; turn++) await settle();
  assert.deepEqual([names(made), troubles(made)], [["You", "@rook"], []]);
});

test("what came of it is said as the home says it, in a row of a later piece of the list too", async () => {
  // Rook is on the second piece. What they kept is erased by another administrator as this one asks.
  let state = "live";
  let isIn = true;
  let revision = 1;
  const member = (nth: number) => ({ revision: 1, account: `per_${`${nth}`.padStart(4, "0")}`, administrator: false, admitted: true, bytes: 1, erasable: false, person: fixtureId("usr", nth), name: `p${nth}`, state: "live" });
  const rook = () => ({ ...member(200), name: "rook", revision, admitted: isIn, state });
  const { ground: on, kernel } = await ground({
    "door.list": ({ show, after }: Json) => (show !== "people" ? { [show]: { more: false, [show]: [] } } : { people: after ? { more: false, people: [member(100), rook()] } : { more: true, people: [member(1), member(2)] } }),
    "door.deny": () => (([isIn, state, revision] = [false, "archived", revision + 1]), { denied: { account: rook().account } }),
    "door.allow": ({ seen }: Json) => (seen !== revision ? { changed: { revision } } : (([isIn, revision] = [true, revision + 1]), { allowed: { account: rook().account } })),
  });
  const made = await shown(settings(on, "people"));
  made.button("More").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  const row = () => made.classed("row")[3] as Page;
  const does = async (label: string) => {
    await twice(row(), label);
    for (let turn = 0; turn < 6; turn++) await settle();
    return [made.classed("row").length, row().classed("row-says")[0]?.textContent, made.classed("feedback")[0]?.textContent];
  };
  assert.deepEqual(await does(words("door.deny").title), [4, "@rook was removed. What they had here stays locked until you allow them again.", ""]);
  row().button("Allow again").click();
  assert.match(row().classed("asks")[0]?.textContent ?? "", /^Allow again: press againThey get back their threads/);
  [state, revision] = ["erased", 4];
  row().button("Allow again: press again").click();
  for (let turn = 0; turn < 6; turn++) await settle();
  // What was promised is not so any more: the home is told what that was, lets nobody in by it, and they are asked anew.
  assert.deepEqual([kernel.asked("door.allow"), isIn], [[{ account: rook().account, seen: 2 }], false]);
  assert.equal(row().classed("row-says")[0]?.textContent, "They aren’t allowed again yet: what they had here was erased.");
  assert.deepEqual(await does("Allow again"), [4, "@rook is allowed again. What they had here was erased, and they start again.", ""]);
  assert.deepEqual(await does(words("door.deny").title), [4, "@rook was removed. What they had here stays locked until you allow them again.", ""]);
  assert.ok(kernel.calls.filter(([op, { after }]) => op === "door.list" && after).length > 0);
});

test("a second press that changes nothing says so by how the home says they stand by then", async () => {
  const rook = { account: "per_0000beef", revision: 2, administrator: false, admitted: false, bytes: 1, erasable: false, person: fixtureId("usr", 1), name: "rook", state: "archived" };
  const by: [string, Json[], string, string][] = [
    ["let in by another", [{ ...rook, admitted: true, state: "live" }], "They are allowed again already. They get back what they had here.", ""],
    ["erased and let in by another", [{ ...rook, admitted: true, state: "erased" }], "They are allowed again already. What they had here was erased, and they start again.", ""],
    ["being erased", [{ ...rook, state: "purging" }], "They aren’t allowed again yet: what they had here is being erased. Try once that is done.", ""],
    ["on a piece of the list that isn’t read", [], "", "Nothing was changed. Look for @rook in the list again."],
  ];
  for (const [how, now, inRow, beneath] of by) {
    let people: Json[] = [rook];
    const { ground: on, kernel } = await ground({ "door.list": ({ show }: Json) => ({ [show]: { more: false, [show]: show === "people" ? people : [] } }), "door.allow": { changed: { revision: 5 } } });
    const made = await shown(settings(on, "people"));
    made.button("Allow again").click();
    people = now;
    made.button("Allow again: press again").click();
    for (let turn = 0; turn < 6; turn++) await settle();
    const everyone = made.classed("part")[0] as Page;
    assert.deepEqual([everyone.classed("row-says").map(({ textContent }) => textContent).join(), everyone.classed("feedback")[0]?.textContent], [inRow, beneath], how);
    assert.deepEqual(kernel.asked("door.allow"), [{ account: rook.account, seen: 2 }], how);
  }
});

test("an account nobody had come in by is let in as that, and whoever came and went since is asked about anew", async () => {
  const [account, person] = ["per_0000cafe", fixtureId("usr", 1)];
  const carol = { account, revision: 3, administrator: false, admitted: false, bytes: 1, erasable: false, person, name: "carol", state: "archived" };
  for (const isNew of [true, false]) {
    let [came, rule] = [false, "deny"];
    const { ground: on, kernel } = await ground({
      "door.list": ({ show }: Json) => ({ [show]: { more: false, [show]: show === "people" ? (came ? [carol] : []) : show === "rules" ? [{ account, rule, ...(came ? { person } : {}) }] : [] } }),
      "door.allow": ({ seen }: Json) => (seen === (came ? 3 : 0) ? ((rule = "allow"), { allowed: { account } }) : { changed: { revision: 3 } }),
    });
    const made = await shown(settings(on, "people"));
    const outside = () => made.classed("part").find((part) => part.textContent.startsWith("Not here yet")) as Page;
    outside().button("Allow").click();
    came = !isNew;
    outside().button("Allow: press again").click();
    for (let turn = 0; turn < 6; turn++) await settle();
    assert.deepEqual(kernel.asked("door.allow"), [{ account, seen: 0 }]);
    if (isNew) {
      assert.ok(outside().textContent.includes("Allowed"));
      continue;
    }
    // She came, kept something and was removed: that is what they are asked about now.
    const row = made.classed("row")[0] as Page;
    assert.deepEqual([rule, row.classed("row-says")[0]?.textContent], ["deny", "They aren’t allowed again yet."]);
    row.button("Allow again").click();
    assert.match(row.classed("asks")[0]?.textContent ?? "", /press againThey get back their threads/);
  }
});

test("what came of a change goes with the people it names", async () => {
  // Whoever let Rook in is an administrator as that is done and as the page is read again, and is refused the people by then.
  let isRefused = false;
  const rook = { account: "per_0000beef", revision: 2, administrator: false, admitted: false, bytes: 1, erasable: false, person: fixtureId("usr", 1), name: "rook", state: "archived" };
  const { ground: on } = await ground({
    "athanor.get": () => athanor(true),
    "door.list": ({ show }: Json) => (isRefused ? refusal("not_found", "There is nothing here.", "not_found") : { [show]: { more: false, [show]: show === "people" ? [rook] : [] } }),
    "door.allow": () => ((isRefused = true), { allowed: { account: rook.account } }),
  });
  const made = await shown(settings(on, "people"));
  await twice(made.classed("row")[0] as Page, "Allow again");
  for (let turn = 0; turn < 8; turn++) await settle();
  assert.deepEqual([made.classed("row").length, made.textContent.includes("rook")], [0, false]);
  made.button("Try again");
});

test("what came of a change is said under the list where the row it was done in is there no more", async () => {
  let people: Json[] = [{ account: "per_0000beef", revision: 1, administrator: false, admitted: true, bytes: 1, erasable: false, person: fixtureId("usr", 1), name: "rook", state: "live" }];
  const { ground: on } = await ground({
    "door.list": ({ show }: Json) => ({ [show]: { more: false, [show]: show === "people" ? people : [] } }),
    "door.deny": () => ((people = []), { denied: { account: "per_0000beef" } }),
  });
  const made = await shown(settings(on, "people"));
  await twice(made.classed("row")[0] as Page, words("door.deny").title);
  for (let turn = 0; turn < 6; turn++) await settle();
  const everyone = made.classed("part")[0] as Page;
  assert.deepEqual(everyone.classed("feedback").map(({ textContent }) => textContent), ["@rook was removed."]);
});

test("rules for accounts nobody has come in by are found behind those of people who are here", async () => {
  const pages: Json[] = [
    { more: true, rules: [{ account: "a1", person: ME, rule: "allow" }, { account: "a2", person: OTHER_PERSON, rule: "deny" }] },
    { more: false, rules: [{ account: "per_0000beef", rule: "allow" }, { account: "per_0010beef", rule: "deny" }] },
  ];
  const { ground: on, kernel } = await ground({ "door.list": ({ show, after }: Json) => (show === "rules" ? { rules: pages[after ? 1 : 0] } : reads("door.list", { show })), "door.deny": { denied: { account: "per_0000beef" } } });
  const made = await shown(settings(on, "people"));
  const outside = made.classed("part").find((held) => held.tagged("h2")[0]?.textContent === "Not here yet") as Page;
  assert.deepEqual([outside.hidden, outside.classed("row").map(({ textContent }) => textContent)], [false, ["Someone (…00beef)AllowedBlock", "Someone (…10beef)BlockedAllow"]]);
  assert.deepEqual(kernel.calls.filter(([, { show }]) => show === "rules").map(([, { after }]) => after), [undefined, "a2"]);
  // Let in or kept out, it is asked once more first, and says what that is.
  await twice(outside, "Block");
  assert.deepEqual(kernel.calls.filter(([op]) => op === "door.deny"), [["door.deny", { account: "per_0000beef" }]]);
});

test("an administrator reads on the page of this CYFR which ways lead to it, and that they are changed on its server", async () => {
  const reached = async (ways: Json | undefined) => {
    const { ground: on } = await ground({ "settings.ways": ways ? { ways } : refusal("busy", "Try again in a moment.") });
    const made = await shown(settings(on, "home"));
    const part = made.classed("part").find((one) => one.tagged("h2")[0]?.textContent === "How this CYFR is reached") as Page;
    await settle();
    return [...part.classed("row").map((row) => row.textContent), ...part.tagged("p").map((said) => said.textContent)];
  };
  const changed = "To change this, run cyfr access on the computer CYFR runs on.";
  assert.deepEqual(await reached({ app: true, browser: "https://cyfr.example" }), ["The CYFR app, by a private linkTurned onOpen to members and people who were invited.", "A browser, at cyfr.exampleTurned onOpen to anyone. Only members can sign in.", changed]);
  assert.deepEqual(await reached({ app: true, network: "https://cyfr.tail.ts.net" }), ["The CYFR app, by a private linkTurned onOpen to members and people who were invited.", "A browser, at cyfr.tail.ts.netTurned onOpen to people in this CYFR’s Tailscale network.", changed]);
  assert.deepEqual(await reached({ app: false }), ["The CYFR app, by a private linkTurned off", "A browser on another deviceTurned off", changed]);
  assert.deepEqual(await reached(undefined), ["Try again in a moment.", changed]);
  // Nothing on it changes a way: it has no key.
  const { ground: on } = await ground();
  const made = await shown(settings(on, "home"));
  assert.deepEqual((made.classed("part").find((one) => one.tagged("h2")[0]?.textContent === "How this CYFR is reached") as Page).tagged("button"), []);
});

/** What is said of each decision on the page of this CYFR, which says other things in rows of the same kind. */
const decided = (made: Page) => (made.classed("part").find((part) => part.tagged("h2")[0]?.textContent === "Activity") as Page).classed("setting-meta");

test("a decision that stands for many says how many more there were, and until when", async () => {
  const at = Date.UTC(2026, 11, 30, 9, 0);
  const until = at + 20 * 60_000;
  const decision = { operation: "vault.list", title: "Credentials", actor: "person", admitted: false, came_to: "refused", class: "invalid_argument", at };
  const decisions = [{ ...decision, decision: 2, ended_at: until, more: 5321 }, { ...decision, decision: 1, ended_at: at }];
  const { ground: on } = await ground({ "decision.list": { decisions: { decisions } } });
  const made = await shown(settings(on, "home"));
  const said = decided(made).map((meta) => meta.textContent);
  assert.equal(said.length, 2);
  assert.ok(said[0]?.endsWith(` · and ${(5321).toLocaleString()} more until ${when(until)}`), said[0]);
  assert.ok(said[1]?.endsWith(when(at)), said[1]);
});

test("that something was read is no decision, and the list goes on to what is one", async () => {
  const of = (decision: number, operation: string) => ({ decision, operation, title: operation === "thread.seen" ? "Mark as seen" : "Add this credential", actor: "person", admitted: true, came_to: "done", at: 1 });
  // The newest page is of nothing else.
  const all = [...Array.from({ length: 51 }, (_, nth) => of(60 - nth, "thread.seen")), of(9, "vault.put"), of(8, "thread.seen")];
  const { ground: on, kernel } = await ground({ "decision.list": ({ before = 99 }: Json) => ({ decisions: { decisions: all.filter(({ decision }) => decision < before).slice(0, 50) } }) });
  const made = await shown(settings(on, "home"));
  await settle();
  assert.deepEqual([decided(made).length, made.textContent.includes("Add this credential"), made.textContent.includes("Mark as seen")], [1, true, false]);
  assert.deepEqual(kernel.asked("decision.list"), [{ limit: 50 }, { limit: 50, before: 11 }]);
});

test("a decision says what was asked, what came of it and why, in words a person reads", async () => {
  const at = Date.UTC(2026, 11, 30, 9, 0);
  const of = (came_to: string, more: Json = {}) => ({ decision: 1, operation: "vault.put", title: "Add this credential", actor: "person", admitted: true, came_to, at, ...more });
  const decisions = [
    of("done"),
    of("unsigned", { class: "confirmation_required", why: "Confirm this change first." }),
    of("refused", { class: "invalid_argument", why: "“Name” is empty." }),
    of("nothing", { actor: "turn" }),
    of("begun", { actor: "standing" }),
    of("asked", { actor: "turn" }),
    of("failed", { class: "conflict", why: "This confirmation was already used." }),
    of("unknown", { actor: "run", title: undefined, operation: "unknown" }),
  ];
  const { ground: on } = await ground({ "decision.list": { decisions: { decisions } } });
  const made = await shown(settings(on, "home"));
  const rows = decided(made).map((meta) => meta.textContent);
  assert.deepEqual(rows, [
    `DoneYou · ${when(at)}`,
    `Asked you to signYou · ${when(at)}`,
    `RefusedYou · ${when(at)} · “Name” is empty.`,
    `Nothing changedYour Aqua · ${when(at)}`,
    `StartedA chat · ${when(at)}`,
    `Asked you firstYour Aqua · ${when(at)}`,
    `FailedYou · ${when(at)} · This confirmation was already used.`,
    `UnknownA run · ${when(at)}`,
  ]);
  const text = made.says ?? "";
  assert.ok(text.includes("Add this credential") && text.includes("Something else"), text);
  for (const unread of ["vault.put", "invalid_argument", "confirmation_required"]) assert.ok(!text.includes(unread), unread);
});

test("a schedule, a webhook and a feed are asked for as they were filled in, and so is a program on its own page", async () => {
  const { ground: on, kernel } = await ground({ "thread.list": { threads: { threads: [{ id: THREAD, kind: "workspace", title: "Workshop", archived: false, at: 1 }] } }, "vault.list": { entries: { entries: [{ entry: fixtureId("ent", 1), name: "github", kind: "signing", state: "live", hosts: ["a.example"] }, { entry: ENTRY, name: "weather", kind: "api_key", state: "live", hosts: ["a.example"], placement: "authorization: Bearer {}", disclosable: true }], more: false } }, "schedule.set": { set: { schedule: STD } }, "webhook.create": { created: { path: "/h", webhook: "std" } }, "feed.set": { set: { feed: STD, name: "w" } }, "program.create": { created: { program: "p", revision: 1 } } });
  const view = automation(on);
  const made = await shown(view);
  await fill(made, "New schedule", { Name: "Morning", "How often": "weekdays", At: "08:00", Reagent: "r:local.http", Function: "api#fetch", url: "https://a.example" });
  assert.deepEqual(kernel.asked("schedule.set"), [{ title: "Morning", when: { cron: { expression: "0 8 * * 1-5", zone: 0 - new Date().getTimezoneOffset() } }, starts: { reagent: { entry: "r:local.http", function: "api#fetch", input: { url: "https://a.example" } } } }]);
  await fill(made, "New schedule", { Name: "Once", "How often": "once", "On the day and at the time": "2027-01-31T08:00", Reagent: "", "Or a note in this thread": THREAD, Note: "Wake up" });
  assert.deepEqual(kernel.asked("schedule.set").at(-1), { title: "Once", when: { at: Date.parse("2027-01-31T08:00") }, starts: { thread: { thread: THREAD, note: "Wake up" } } });
  // What is missing, or does not read, is said and not sent.
  await fill(made, "New schedule", { Name: "Never" });
  await fill(made, "New feed", { Name: "w", "Expected result": "{not json" });
  assert.deepEqual([kernel.asked("schedule.set").length, kernel.asked("feed.set").length], [2, 0]);
  assert.match(made.classed("trouble")[0]?.textContent ?? "", /missing or can’t be read/);

  await fill(made, "New webhook", { Name: "Pushes", "Signed with": fixtureId("ent", 1), "Or a note in this thread": THREAD, Note: "Look at it" });
  assert.deepEqual(kernel.asked("webhook.create"), [{ title: "Pushes", signed_with: fixtureId("ent", 1), sent: { header: "x-hub-signature-256", delivery: "x-github-delivery", prefix: "sha256=" }, starts: { thread: { thread: THREAD, note: "Look at it" } } }]);
  view.end?.();
  const other = programsPage(on);
  const beside = await shown(other);
  const adding = form(beside, OWN);
  chooses(adding, "Can connect to", "only", ["a.example", "b.example"]);
  await rowsOf(adding, "Environment variables", "Add a variable", [{ Variable: "A", Text: "b=c" }, { Variable: "KEY", "What it is": "A credential", Credential: "“weather”, may be sent to a.example" }, {}]);
  await fill(beside, OWN, { Name: "shell", Command: "bash", "Folder size in megabytes, or 0 for none": "50" });
  assert.deepEqual(kernel.asked("program.create"), [{ program: "shell", way: "terminal", command: "bash", folder: { kept: { megabytes: 50 } }, hosts: ["a.example", "b.example"], keys: [], environment: [{ name: "A", is: { text: "b=c" } }, { name: "KEY", is: { credential: { entry: ENTRY } } }] }]);
  other.end?.();
  assert.equal(kernel.reading.size, 0);
});

/** The page of automation over the one schedule and the one feed there are. */
async function automated(is: { schedule?: Json; feed?: Json }) {
  const list = ({ starts, ...one }: Json) => ({ ...one, starts: "reagent" in starts ? { reagent: starts.reagent.entry } : { thread: starts.thread.thread } });
  const { ground: on, kernel } = await ground({
    "schedule.list": () => ({ schedules: { schedules: is.schedule ? [list(is.schedule)] : [] } }),
    "schedule.inspect": () => ({ schedule: { exact: true, ...is.schedule } }),
    "schedule.set": { set: { schedule: STD, revision: 9 } },
    "schedule.pause": { paused: { schedule: STD } },
    "schedule.resume": { resumed: { schedule: STD } },
    "feed.list": () => ({ feeds: { feeds: is.feed ? [is.feed] : [] } }),
    "feed.inspect": () => ({ feed: { exact: true, ...is.feed } }),
    "feed.set": { set: { feed: STD, name: "weather", revision: 9 } },
    "feed.pause": { paused: { name: "weather" } },
    "feed.resume": { resumed: { name: "weather" } },
    "feed.delete": { deleted: { name: "weather" } },
  });
  const made = await shown(automation(on));
  const change = async (title: string, values: Record<string, string>, op: string) => {
    made.button("Change").click();
    for (let turn = 0; turn < 3; turn++) await settle();
    const before = kernel.asked(op).length;
    await fill(made, title, values);
    const sent = kernel.asked(op).slice(before);
    return sent.length === 0 ? (form(made, title).classed("trouble")[0]?.textContent ?? "") : sent[0];
  };
  const presses = async (label: string) => {
    const before = kernel.calls.length;
    made.button(label).click();
    for (let turn = 0; turn < 5; turn++) await settle();
    return kernel.calls[before];
  };
  return { made, kernel, change, presses };
}

test("a schedule is changed from how it is, and what was read of it goes back to the letter", async () => {
  const reagent = { reagent: { entry: "r:local.http", function: "api#fetch", input: { url: "https://a.example/", list: [1, 2] } } };
  // None of these is what a line or a longer text of a browser says it is.
  const note = { thread: { thread: THREAD, note: " Good morning,\r\n\r\nwhat is new? " } };
  const cases: Json[] = [
    { title: "Fetch\nand look", when: { cron: { expression: "0\n8 * * 1-5", zone: 345 } }, starts: reagent, state: "active" },
    { title: " Mornings ", when: { at: 4_102_444_812_345 }, starts: note, state: "paused" },
    { title: "Over", when: { at: 1_002_444_812_345 }, starts: note, state: "over" },
  ];
  for (const { state, ...set } of cases) {
    const { change, made, presses } = await automated({ schedule: { schedule: STD, revision: 7, state, ...set } });
    const same = { schedule: STD, seen: 7, seen_paused: state === "paused", ...set };
    assert.deepEqual(await change(`Change ${titled(set.title)}`, {}, "schedule.set"), same);
    assert.deepEqual(await change(`Change ${titled(set.title)}`, { Name: "Evenings" }, "schedule.set"), { ...same, title: "Evenings" });
    // It is paused and goes on as the one that is shown, and nothing is read or said of what it does.
    const [goes, other, op] = state === "active" ? ["Pause", "Resume", "schedule.pause"] : ["Resume", "Pause", "schedule.resume"];
    assert.throws(() => made.button(other as string));
    if (state === "over") assert.throws(() => made.button("Resume"));
    else assert.deepEqual(await presses(goes as string), [op, { schedule: STD, seen: 7 }]);
  }
  // Another clock than this screen's stays, until its person says otherwise.
  const { change } = await automated({ schedule: { schedule: STD, revision: 7, ...cases[0], title: "Fetch" } });
  const mine = 0 - new Date().getTimezoneOffset();
  assert.deepEqual((await change("Change Fetch", { "Time zone": String(mine), "How often": "day", At: "09:00" }, "schedule.set") as Json).when, { cron: { expression: "0 9 * * *", zone: mine } });
  // It starts one thing: neither of two is picked.
  assert.match(await change("Change Fetch", { Note: "Hello" }, "schedule.set") as string, /not both/);
});

test("what a person wrote that cannot be read, or not be sent as it is written, is said and never left out", async () => {
  const starts = { reagent: { entry: "r:local.http", function: "api#fetch", input: { url: "https://a.example/" } } };
  const schedule = { schedule: STD, revision: 7, title: "Fetch", state: "active", when: { cron: { expression: "0 8 * * *", zone: 0 } }, starts };
  const feed = { feed: STD, name: "weather", revision: 7, state: "active", label: "Weather", entry: "r:local.http:2.0.4", function: "api#fetch", input: { url: "https://a.example/" }, shape: { type: "string" }, every_minutes: 15 };
  for (const [is, title, op, field] of [[{ schedule }, "Change Fetch", "schedule.set", "More input"], [{ feed }, "Change Weather", "feed.set", "More input"], [{ feed }, "Change Weather", "feed.set", "Expected result"]] as const) {
    for (const [typed, said] of [
      ['{"url": "https://a.example/",}', /can’t be read/],
      ["[1, 2]", /can’t be read/],
      ["", /missing|can’t be read/],
      ['{"invoice": 9007199254740993}', /9007199254740993/],
      ['{"at": [1.0]}', /the number 1\.0,/],
      ['{"far": 1e999}', /1e999/],
    ] as const) {
      const { change, made } = await automated(is);
      assert.match(await change(title, { [field]: typed }, op) as string, said, `${op} ${typed}`);
      assert.equal(form(made, title).tagged("textarea").some(({ value }) => value === typed), true, "what was typed stays");
    }
    // What is one is sent as it is, and nothing at all may be written too.
    const { change } = await automated(is);
    const reads = async (typed: string) => {
      const sent = await change(title, { [field]: typed }, op) as Json;
      return field === "Expected result" ? sent.shape : (sent.starts?.reagent.input ?? sent.input);
    };
    if (field === "Expected result") assert.deepEqual(await reads('{"n": -1.50, "m": 1e30, "s": "say \\"1.0\\" and 9007199254740993", "o": 0}'), { n: -1.5, m: 1e30, s: 'say "1.0" and 9007199254740993', o: 0 });
    assert.deepEqual(await reads("{}"), field === "Expected result" ? {} : { url: "https://a.example/" });
  }
});

test("what holds a number that a browser cannot keep is paused and ended from here, and not changed", async () => {
  const starts = { reagent: { entry: "r:local.http", function: "api#fetch", input: { invoice: 9007199254740992 } } };
  const { made, presses } = await automated({ schedule: { schedule: STD, revision: 7, title: "Bill", state: "active", when: { cron: { expression: "0 8 * * *", zone: 0 } }, starts, exact: false } });
  assert.deepEqual(await presses("Change"), ["schedule.inspect", { schedule: STD }]);
  assert.equal(form(made, "Change Bill"), undefined);
  assert.ok(made.classed("trouble").some(({ textContent }) => /a number this page can’t show exactly/.test(textContent)));
  assert.deepEqual(await presses("Pause"), ["schedule.pause", { schedule: STD, seen: 7 }]);
});

test("a feed is changed, paused and ended as the one that is shown, and a value it keeps no more is not shown", async () => {
  const whole = { label: "Weather", entry: "r:local.http:2.0.4", function: "api#fetch", input: { city: "Oslo" }, shape: { type: "object", fields: { n: { type: "integer" } } }, every_minutes: 15 };
  // The list says when a result was kept, and nothing of one that is kept no more.
  const feed: Json = { feed: STD, name: "weather", revision: 7, state: "paused", ...whole, kept_at: 1 };
  const { change, made, kernel, presses } = await automated({ feed });
  const values = () => made.classed("feed-values")[0]?.textContent ?? "";
  const says = (n: number) => kernel.says("feed.values", { feed: STD, name: "weather", label: "Weather", revision: n, at: n, result: { value: { n } } }, n);
  says(1);
  assert.match(values(), /\{"n":1\}/);
  assert.deepEqual(await presses("Resume"), ["feed.resume", { name: "weather", seen: 7 }]);
  assert.match(values(), /\{"n":1\}/);

  made.button("Change").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.match(form(made, "Change Weather").textContent, /clears its last result\. It’s paused/);
  kernel.answers["feed.set"] = refusal("feed_changed", "The feed was changed meanwhile. Look at it again.", "conflict");
  await fill(made, "Change Weather", { "How often": "20" });
  assert.match(values(), /\{"n":1\}/, "nothing was changed");
  kernel.answers["feed.set"] = () => {
    delete feed["kept_at"];
    return { set: { feed: STD, name: "weather", revision: 9 } };
  };
  assert.deepEqual(await change("Change Weather", { "How often": "30" }, "feed.set"), { name: "weather", seen: 7, seen_paused: true, ...whole, every_minutes: 30 });
  assert.equal(values(), "");
  feed["kept_at"] = 2;
  says(2);
  for (let turn = 0; turn < 3; turn++) await settle();
  kernel.answers["feed.delete"] = () => {
    kernel.answers["feed.list"] = { feeds: { feeds: [] } };
    return { deleted: { name: "weather" } };
  };
  assert.match(values(), /\{"n":2\}/);
  await twice(made, "End this feed");
  assert.deepEqual(kernel.asked("feed.delete"), [{ name: "weather", seen: 7 }]);
  assert.equal(values(), "");
});

test("a change that is given up leaves no second way to it, and whoever gave it up is back where they were", async () => {
  const starts = { reagent: { entry: "r:local.http", function: "api#fetch", input: {} } };
  const schedule = { schedule: STD, revision: 7, title: "Tick", state: "active", when: { cron: { expression: "0 8 * * *", zone: 0 } }, starts };
  const feed = { feed: STD, name: "weather", revision: 7, state: "active", label: "Weather", entry: "r:local.http:2.0.4", function: "api#fetch", input: {}, shape: { type: "string" }, every_minutes: 15 };
  for (const [is, title] of [[{ schedule }, "Change Tick"], [{ feed }, "Change Weather"]] as const) {
    const { made } = await automated(is);
    for (let time = 0; time < 2; time++) {
      const change = made.button("Change");
      change.focus();
      change.click();
      for (let turn = 0; turn < 3; turn++) await settle();
      form(made, title).button("Cancel").click();
      await settle();
      assert.equal(form(made, title), undefined, title);
      assert.equal(document.activeElement, change);
    }
  }
});

test("one of the crew and a file of a source that are left as they were have no second way to them either", async () => {
  const crew = await ground({
    "crew.list": crewWith(),
    "crew.inspect": looksAt(() => whole("aqua", 2, { text: "Mine." }, { ...CAME, text: "You are Aqua." })),
  });
  const home = writes("r:local.mine", { revision: 3, origin: "built" });
  home.files.set("src/lib.rs", "a");
  const source = await ground(home.answers);
  for (const [view, label, title] of [[settings(crew.ground, "aqua"), "Change your Aqua", "Change your Aqua"], [entry(source.ground, "r:local.mine"), "Edit", "Edit src/lib.rs"]] as const) {
    const made = await shown(view);
    const opens = made.button(label);
    for (let time = 0; time < 2; time++) {
      opens.focus();
      opens.click();
      for (let turn = 0; turn < 5; turn++) await settle();
      // One that is folded is not given up: what was typed is there once it is opened by its heading.
      const area = () => form(made, title).tagged("textarea")[0] as Page;
      area().value = "an hour of work";
      for (const isOpen of [false, true]) {
        form(made, title).tagged("summary")[0]?.click();
        await settle();
        assert.deepEqual([form(made, title).open, area().value], [isOpen, "an hour of work"], title);
      }
      form(made, title).button("Cancel").click();
      await settle();
      assert.equal(form(made, title), undefined, title);
      assert.equal(document.activeElement, opens, title);
    }
  }
});

test("This CYFR says to everybody in it whose computer it is on, and names nobody", async () => {
  for (const administrator of [true, false]) {
    const { ground: on } = await ground({ "athanor.get": { athanor: { administrator, bytes: 1, state: "live", person: ME, name_read: true, athanor: fixtureId("ath", 1) } } });
    const made = await shown(settings(on, "home"));
    assert.match(made.textContent, /Anyone who runs the computer this CYFR is on could read what you keep here\./);
  }
});

test("a feed that brings nothing new says so in its row, since when and why, and is not called active", async () => {
  const feed = { feed: STD, name: "weather", revision: 7, state: "active", label: "Weather", entry: "r:local.http:2.0.4", function: "api#fetch", every_minutes: 15, kept_at: 1_000 };
  const says = async (more: Json) => {
    const { made } = await automated({ feed: { ...feed, ...more } });
    const row = rowOf(made, "Weather");
    return { row, pill: row.classed("pill")[0]?.textContent, why: row.classed("metadata-detail")[0]?.textContent };
  };
  const last = (came_to: string) => ({ at: 2_000, run: RUN, came_to });
  for (const came_to of ["kept", "running"]) assert.deepEqual([(await says({ last: last(came_to) })).pill, (await says({ last: last(came_to) })).why], ["Active", undefined]);
  const since = `Nothing new since ${when(1_000)}: `;
  for (const [came_to, pill, why] of [
    // Nobody watches a run of a feed: it ended as it asked, and an answer that comes later is in time for the next.
    ["lapsed", "Asked you last time", "its last run asked you something, and Always allow lets the next one through."],
    ["failed", "Not working", "its last run failed."],
    ["unfit", "Not working", "its result didn’t fit “Expected result”."],
    ["gone", "Not working", "its last run is no longer kept."],
  ] as const) {
    const said = await says({ last: last(came_to) });
    assert.deepEqual([said.pill, said.why], [pill, since + why]);
    said.row.button("Last run");
  }
  assert.equal((await says({ last: { at: 2_000, came_to: "unstarted" }, kept_at: undefined })).why, "Nothing from it yet: its last run couldn’t start.");
  // One that is paused is that, whatever its last run came to.
  assert.deepEqual([(await says({ state: "paused", last: last("lapsed") })).pill, (await says({ state: "paused", last: last("lapsed") })).why], ["Paused", undefined]);
});

test("what a feed returned before it was changed on another screen is not shown any more, and all else stays", async (at) => {
  at.mock.timers.enable({ apis: ["setTimeout"] });
  const feed: Json = { feed: STD, name: "weather", revision: 7, state: "active", label: "Weather", entry: "r:local.http:2.0.4", function: "api#fetch", every_minutes: 15, kept_at: 1_000, last: { at: 900, run: RUN, came_to: "kept" } };
  const { made, kernel } = await automated({ feed });
  const values = () => made.classed("feed-values")[0]?.textContent ?? "";
  kernel.says("feed.values", { feed: STD, name: "weather", label: "Weather", revision: 1, at: 1_000, result: { value: "Oslo" } }, 1);
  assert.match(values(), /Oslo/);
  // Another page changes the city. No new value comes because the new run fails.
  Object.assign(feed, { revision: 8, label: "London", last: { at: 2_000, run: RUN, came_to: "failed" } });
  delete feed["kept_at"];
  kernel.says("runs.changes", { item: { refresh: false } }, 1);
  at.mock.timers.tick(1_000);
  for (let turn = 0; turn < 5; turn++) await turns();
  assert.match(rowOf(made, "London").textContent, /Nothing from it yet/);
  assert.doesNotMatch(values(), /Oslo/);
  // Of one that stands as it did nothing is read anew.
  kernel.says("feed.values", { feed: STD, name: "weather", label: "London", revision: 2, at: 3_000, result: { value: "Fog" } }, 1);
  feed["kept_at"] = 3_000;
  kernel.says("runs.changes", { item: { refresh: false } }, 2);
  at.mock.timers.tick(1_000);
  for (let turn = 0; turn < 5; turn++) await turns();
  assert.match(values(), /Fog/);
});

test("the row of a feed follows its runs while the page is open", async (at) => {
  at.mock.timers.enable({ apis: ["setTimeout"] });
  const feed: Json = { feed: STD, name: "weather", revision: 7, state: "active", label: "Weather", entry: "r:local.http:2.0.4", function: "api#fetch", every_minutes: 15, kept_at: 3_000, last: { at: 2_000, run: RUN, came_to: "kept" } };
  const { made, kernel } = await automated({ feed });
  const pill = () => rowOf(made, "Weather").classed("pill")[0]?.textContent;
  for (const [came_to, says] of [["failed", "Not working"], ["kept", "Active"]] as const) {
    feed["last"] = { at: 4_000, run: RUN, came_to };
    kernel.says("runs.changes", { item: { refresh: false } }, 1);
    at.mock.timers.tick(1_000);
    for (let turn = 0; turn < 5; turn++) await turns();
    assert.equal(pill(), says, came_to);
  }
});

test("a form that is older than what it changes stays open with what was typed, and says so", async () => {
  const { made, kernel } = await automated({ feed: { feed: STD, name: "weather", revision: 7, state: "active", label: "Weather", entry: "r:local.http:2.0.4", function: "api#fetch", input: {}, shape: { type: "string" }, every_minutes: 15 } });
  made.button("Change").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  kernel.answers["feed.set"] = refusal("feed_changed", "The feed was changed in the meantime. Look at it again.", "conflict");
  await fill(made, "Change Weather", { "Title": "Sky" });
  const open = form(made, "Change Weather");
  assert.equal(open.classed("trouble")[0]?.textContent, "The feed was changed in the meantime. Look at it again.");
  assert.equal(open.tagged("input").some((input) => input.value === "Sky"), true);
});

test("nobody is asked to sign for a webhook the home would not make, and the form says why and what would do", async () => {
  const others = ["api#push"];
  const takes = { is: "takes", digest: fixtureDigest(1), others };
  // What the home says of it as it is sent, which may be another than as it was chosen.
  let says: Json | Error = takes;
  const { ground: on, kernel } = await ground({
    "webhook.create": { created: { path: "/h", webhook: "std" } },
    "entry.search": { entries: { more: false, entries: [{ entry: "r:local.hook", active: "1.2.0", description: "", origin: "own" }] } },
    "entry.inspect": ({ entry, functions, webhook }: Json) => {
      if (webhook) return says instanceof Error ? says : { webhook: { fills: "webhook", ...(webhook === "none" ? { is: "unknown", digest: fixtureDigest(1), others } : says) } };
      if (functions) return { functions: { version: "1.2.0", digest: fixtureDigest(1), document: { functions: [{ name: "api#push", json: true, params: [{ name: "webhook", type: "string" }, { name: "branch", type: "string" }, { name: "note", type: { option: "string" } }] }] } } };
      return { entry: { entry, active: "1.2.0", versions: [{ version: "1.2.0" }] } };
    },
  });
  const made = await shown(automation(on));
  const tries = async (values: Record<string, string>) => {
    await fill(made, "New webhook", values);
    return form(made, "New webhook").classed("trouble")[0]?.textContent ?? "";
  };
  const called = "Function for the delivery";
  assert.equal(await tries({ Name: "Pushes", "Signed with": fixtureId("ent", 1), Reagent: "r:local.hook" }), "Choose the function it starts.");
  assert.equal(await tries({ [called]: "api#push" }), "branch is missing, or can’t be read.");
  for (const [now, why] of [
    [{ is: "takes_none", others }, "api#push can’t receive a webhook. Choose one that can: api#push."],
    [{ is: "unknown", others }, "r:local.hook has no function called api#push. Choose one that can: api#push."],
    [{ is: "takes_none", others: [] }, /^api#push can’t receive a webhook\. No function of r:local\.hook can receive a webhook\. Choose another reagent, or a note to your Aqua\.$/],
    [{ is: "unused", others: [] }, "No version of r:local.hook is in use. Choose one first."],
    [refusal("entry_not_found", "You have no such entry.", "not_found"), "You have no such entry."],
  ] as [Json | Error, string | RegExp][]) {
    says = now;
    const said = await tries({ branch: "main" });
    if (why instanceof RegExp) assert.match(said, why);
    else assert.equal(said, why);
  }
  says = takes;
  assert.equal(await tries({ "More input": '{"webhook":"mine"}' }), "The webhook itself fills in “webhook”. Leave it out.");
  assert.deepEqual(kernel.asked("webhook.create"), []);
  await tries({ "More input": "{}" });
  assert.deepEqual(kernel.asked("webhook.create").map(({ starts, digest }) => ({ starts, digest })), [{ starts: { reagent: { entry: "r:local.hook", function: "api#push", input: { branch: "main" } } }, digest: fixtureDigest(1) }]);
});

/** What stands for the thread of whichever day a note comes. */
const TODAYS = "Today, whichever day that is";
test("a note's thread and a webhook's secret are chosen by what they are called, of those that can be", async () => {
  // The crew is read by then: a thread with one of them says what they are called.
  crewed([{ name: "ada", title: "Ada" }], "ada");
  const thread = (n: number) => `thr_01a09fee-045b-770b-b745-a62792bb000${n}`;
  const entry = (n: number) => `ent_01a09fee-045b-770b-b745-a62792bb000${n}`;
  const own = (n: number, more: Json): Json => ({ id: thread(n), kind: "workspace", title: "Workshop", archived: false, at: n, ...more });
  const secret = (n: number, name: string, more: Json = {}): Json => ({ entry: entry(n), name, kind: "signing", state: "live", hosts: ["a.example"], ...more });
  const { ground: on, kernel } = await ground({
    // Each comes a page at a time, and all of it is there to choose from.
    "thread.list": ({ before }: Json) => ({ threads: before ? { threads: [own(1, { title: "Garden" }), own(2, { kind: "crew", title: "Sums", member: "ada" })] } : { threads: [own(6, { kind: "daily", title: "", day: 2 }), own(5, { kind: "daily", title: "", day: 1 }), own(4, {}), own(3, {})], next: thread(3) } }),
    "vault.list": ({ after }: Json) => ({ entries: after ? { entries: [secret(4, "gitlab")], more: false } : { entries: [secret(1, "github"), secret(2, "old", { state: "revoked" }), secret(3, "weather", { kind: "api_key" })], more: true } }),
    "webhook.create": { created: { path: "/h", webhook: "std" } },
  });
  const made = await shown(automation(on));
  const options = (title: string, label: string) => (form(made, title).tagged("label").find((held) => held.tagged("span")[0]?.textContent === label) as Page).tagged("option");
  const offered = (title: string, label: string) => options(title, label).map((option) => option.textContent);
  /** What a person sends by choosing what reads `words`. */
  const choice = (label: string, words: string) => options("New webhook", label).find((option) => option.textContent === words)?.getAttribute("value") as string;
  assert.deepEqual(offered("New webhook", "Signed with"), ["Choose one", "“github”", "“gitlab”"]);
  for (const title of ["New webhook", "New schedule"]) {
    const [none, today, one, other, ...rest] = offered(title, "Or a note in this thread") as [string, string, string, string];
    assert.deepEqual([none, today, ...rest], ["None", TODAYS, "Garden", "Sums, with Ada"]);
    // Two of one title are told apart.
    assert.ok(one.startsWith("Workshop, begun ") && other.startsWith("Workshop") && one !== other, `${one} / ${other}`);
  }
  const [first, second] = offered("New webhook", WHERE).slice(2, 4) as [string, string];
  const sent = [];
  for (const [secret, words] of [["“gitlab”", "Garden"], ["“github”", first], ["“github”", second]] as const) {
    await fill(made, "New webhook", { Name: "Pushes", "Signed with": choice("Signed with", secret), [WHERE]: choice(WHERE, words), Note: "Look" });
    const { signed_with, starts } = kernel.asked("webhook.create").at(-1) as Json;
    sent.push([signed_with, starts]);
  }
  const note = (n: number) => ({ thread: { thread: thread(n), note: "Look" } });
  assert.deepEqual(sent[0], [entry(4), note(1)]);
  // Today is a place of its own, and no thread is named for it. One of a day is there only where it was set for that before, by its day.
  await fill(made, "New webhook", { Name: "Pushes", "Signed with": choice("Signed with", "“github”"), [WHERE]: choice(WHERE, TODAYS), Note: "Look" });
  assert.deepEqual((kernel.asked("webhook.create").at(-1) as Json).starts, { thread: { note: "Look" } });
  const labels = async (stood?: string) => (await ownChoices(on, stood)).map(([value, words]) => (value === stood ? words : value));
  assert.deepEqual(await labels(thread(5)), ["today", "Jan 2, 1970", thread(4), thread(3), thread(1), thread(2)]);
  assert.deepEqual(await labels(), ["today", thread(4), thread(3), thread(1), thread(2)]);
  assert.deepEqual(new Set(sent.slice(1).map((one) => JSON.stringify(one))), new Set([3, 4].map((n) => JSON.stringify([entry(1), note(n)]))));
});

test("what a schedule or a webhook starts is one whole thing, and what is missing of it or too much is said", async () => {
  const signing = fixtureId("ent", 1);
  const { ground: on, kernel } = await ground({
    "thread.list": { threads: { threads: [{ id: THREAD, kind: "workspace", title: "Workshop", archived: false, at: 1 }] } },
    "vault.list": { entries: { entries: [{ entry: signing, name: "github", kind: "signing", state: "live", hosts: ["a.example"] }], more: false } },
    "schedule.set": { set: { schedule: STD } },
    "webhook.create": { created: { path: "/h", webhook: "std" } },
  });
  const made = await shown(automation(on));
  for (const [title, op, called, first] of [["New schedule", "schedule.set", "Function", { Name: "Morning", "How often": "day", At: "08:00" }], ["New webhook", "webhook.create", "Function for the delivery", { Name: "Pushes", "Signed with": fixtureId("ent", 1) }]] as const) {
    const none = { Reagent: "", [called]: "", [WHERE]: "", Note: "" };
    for (const [target, said] of [
      [{}, /^Choose what it starts/],
      [{ Reagent: "r:local.http" }, /^Choose the function/],
      [{ [WHERE]: THREAD }, /^Write the note/],
      [{ Note: "Look" }, /^Choose a thread for the note/],
      [{ Reagent: "r:local.http", [called]: "api#fetch", url: "x", [WHERE]: THREAD, Note: "Look" }, /not both/],
      [{ Reagent: "r:local.http", [called]: "api#fetch", url: "x", Note: "Look" }, /not both/],
    ] as [Record<string, string>, RegExp][]) {
      await fill(made, title, { ...first, ...none, ...target });
      assert.match(form(made, title).classed("trouble")[0]?.textContent ?? "", said, `${title} ${JSON.stringify(target)}`);
    }
    assert.deepEqual(kernel.asked(op), []);
    // The draft is still there, and one thing taken out of it is enough.
    await fill(made, title, { Reagent: "", [called]: "", [WHERE]: THREAD });
    assert.deepEqual(kernel.asked(op).map(({ starts }) => starts), [{ thread: { thread: THREAD, note: "Look" } }]);
  }
});

test("the lists say of a note that it is under Today where it names no thread", async () => {
  const kinds = [{ today: {} }, { thread: THREAD }, { reagent: "r:local.http" }];
  const { ground: on } = await ground({
    "schedule.list": { schedules: { schedules: kinds.map((starts, nth) => ({ schedule: fixtureId("std", nth), revision: 1, title: `S${nth}`, state: "active", starts, when: { cron: { expression: "0 8 * * *", zone: 0 } } })) } },
    "webhook.list": { webhooks: { webhooks: kinds.map((starts, nth) => ({ webhook: fixtureId("std", nth + 5), title: `W${nth}`, state: "active", starts, path: `/h/${nth}` })) } },
  });
  const made = await shown(automation(on));
  const said = (title: string) => made.classed("row").find((one) => one.tagged("strong")[0]?.textContent === title)?.textContent ?? "";
  for (const list of ["S", "W"]) {
    assert.match(said(`${list}0`), /a note to your Aqua in Today/);
    assert.match(said(`${list}1`), /a note to your Aqua(?!, under)/);
    assert.match(said(`${list}2`), /r:local\.http/);
  }
});

test("what there is none of to choose says how to come by one", async () => {
  const { ground: on } = await ground({ "thread.list": { threads: { threads: [] } } });
  const made = await shown(automation(on));
  const said = (label: string) => form(made, "New webhook").tagged("label").find((held) => held.tagged("span")[0]?.textContent === label)?.tagged("option")[0]?.textContent;
  assert.match(said("Signed with") ?? "", /Add one in Settings → Credentials/);
});

const ENTRY = "ent_01a09fee-045b-770b-b745-a62792bb8798";
const MCP = "https://mcp.example/mcp";
/** What the home said as it refused a call that is handed back. */
const NO = "The home's own words.";
/** The line at the top of a page, of a call that was handed back. */
const handed = (on: Page) => on.classed("handed").find((made) => !made.hidden && made.tagged("button").some(({ textContent }) => textContent === "Discard"));
/** Its person asks for what was handed back to be opened again. */
async function opensAgain(on: Page): Promise<void> {
  handed(on)?.button("Open it again").click();
  for (let turn = 0; turn < 8; turn++) await settle();
}
/** What stands above a form that is not filled in with what was sent. */
const sentAbove = (made: Page | undefined) => made?.classed("handed")[0]?.textContent ?? "";
const HELD = {
  "thread.list": { threads: { threads: [{ id: THREAD, kind: "workspace", title: "Workshop", archived: false, at: 1 }] } },
  "vault.list": { entries: { entries: [{ entry: fixtureId("ent", 1), name: "github", kind: "signing", state: "live", hosts: ["a.example"] }, { entry: ENTRY, name: "weather", kind: "api_key", state: "live", hosts: ["a.example"], placement: "authorization: Bearer {}", disclosable: true }], more: false } },
};
const SHELL = { program: "shell", way: "terminal", command: "bash", folder: { kept: { megabytes: 50 } }, hosts: ["a.example", "b.example"], keys: [], environment: [{ name: "A", is: { text: "b=c" } }, { name: "KEY", is: { credential: { entry: ENTRY } } }] };

test("a call that the home refused once it was signed for is said at the very top of its page, opens nothing by itself, and opened again where nothing moved stands in its form as it was sent", async () => {
  const cases: [op: string, title: string, name: string, args: Json, opens: (on: Ground) => View, answers: Json][] = [
    ["program.create", OWN, "shell", SHELL, programsPage, { "program.create": { created: { program: "shell", revision: 1 } } }],
    ["webhook.create", "New webhook", "Pushes", { title: "Pushes", signed_with: fixtureId("ent", 1), sent: { header: "x-sig", delivery: "x-id" }, starts: { thread: { thread: THREAD, note: "Look at it" } } }, automation, { "webhook.create": { created: { path: "/h", webhook: "std" } } }],
    ["toolserver.create", "Connect this server", "search", { server: "search", at: { url: { url: MCP } }, tools: ["find *"] }, (on) => settings(on, "servers"), { "toolserver.create": { created: { server: "search", revision: 1 } } }],
    [
      "program.update",
      "Change shell",
      "shell",
      { ...SHELL, way: undefined, program: "shell", seen: 7, command: "bash -l" },
      programsPage,
      { "program.list": { programs: { programs: [{ program: "shell", way: "terminal", command: "sh", sessions: [], ended: [], folder: { scratch: {} }, revision: 7 }] } }, "program.inspect": { program: { program: "shell", way: "terminal", revision: 7, command: "sh", environment: [], keys: [], folder: { scratch: {} } } }, "program.update": { updated: { program: "shell", revision: 8 } } },
    ],
    [
      "toolserver.update",
      "Change search",
      "search",
      { server: "search", seen: 7, at: { url: { url: "https://other.example/mcp" } }, tools: ["find *"] },
      (on) => settings(on, "servers"),
      { "toolserver.inspect": { server: { server: "search", revision: 7, at: { url: { url: MCP } } } }, "toolserver.update": { updated: { server: "search", revision: 8 } } },
    ],
  ];
  for (const [op, title, name, args, opens, answers] of cases) {
    const given = JSON.parse(JSON.stringify(args));
    const { ground: on, kernel } = await ground({ ...HELD, ...answers }, { op, args: given });
    const view = opens(on);
    const made = await shown(view);
    // The first thing on the page says it, and nothing was opened, filled in or sent for it.
    const sheet = made.classList.contains("sheet") ? made : (made.classed("sheet")[0] as Page);
    // Under the page's name, before anything else of the page.
    assert.equal((sheet.children[1] as Page).textContent, `Your change to ${name} wasn’t made: ${NO}Open it againDiscard`, op);
    assert.deepEqual([form(made, title)?.getAttribute("open") ?? null, kernel.asked(op)], [null, []], op);
    await opensAgain(made);
    // Nothing moved: the form is as it was sent, with nothing said above it, and the line at the top is over.
    assert.deepEqual([form(made, title)?.getAttribute("open"), sentAbove(form(made, title)), handed(made)], ["", "", undefined], op);
    await fill(made, title, {});
    assert.deepEqual(kernel.asked(op), [given], op);
    view.end?.();
    // Opened again, it is taken: the page anew says nothing of it.
    const anew = opens(on);
    assert.equal(handed(await shown(anew)), undefined, op);
    anew.end?.();
  }
  // Let go, it is taken too, and nothing was read or sent for it.
  const { ground: on, kernel } = await ground(HELD, { op: "program.create", args: SHELL });
  const view = programsPage(on);
  const made = await shown(view);
  handed(made)?.button("Discard").click();
  assert.deepEqual([handed(made), on.handed("program.create"), kernel.asked("program.create")], [undefined, undefined, []]);
  view.end?.();
  // A call of another form's is said on no page here.
  const other = await ground(HELD, { op: "schedule.set", args: {} });
  assert.equal(handed(await shown(automation(other.ground))), undefined);
});

for (const isProgram of [true, false]) {
  const op = isProgram ? "program.update" : "toolserver.update";
  const [inspect, title, name] = isProgram ? ["program.inspect", "Change shell", "shell"] : ["toolserver.inspect", "Change search", "search"];
  const lists = { "schedule.list": { schedules: { schedules: [] } }, "feed.list": { feeds: { feeds: [] } }, "program.list": { programs: { programs: [{ program: "shell", way: "terminal", revision: 8, command: "sh", keys: [], environment: [], folder: { scratch: {} }, sessions: [], ended: [] }] } } };
  /** As it is by now: changed elsewhere since the call was sent, to another credential among the rest. */
  const now = isProgram
    ? { program: { program: "shell", way: "terminal", revision: 8, command: "sh", keys: [], environment: [{ name: "KEY", is: { credential: { entry: fixtureId("ent", 1) } } }], folder: { scratch: {} } } }
    : { server: { server: "search", revision: 8, at: { url: { url: MCP, attached: { entry: fixtureId("ent", 1), header: "authorization" } } } } };
  const args = isProgram ? { ...SHELL, way: undefined, program: "shell", seen: 7, command: "bash -l" } : { server: "search", seen: 7, at: { url: { url: "https://other.example/mcp", attached: { entry: ENTRY, header: "x-key", template: "Key {}" } } }, tools: ["find *"] };
  const sent = isProgram ? "commandbash -lenvironmentA = b=c; KEY = weatherkeysNonefolder50 megabytes keptmay reacha.example, b.example" : "reachedhttps://other.example/mcpcredentialweather, in x-key as Key {}toolsfind *";

  test(`a ${isProgram ? "program's" : "tool server's"} change that was handed back opens on what is there now, unfilled, where that moved since: what was sent stands above as text, and nothing of it goes out by itself`, async () => {
    const { ground: on, kernel } = await ground({ ...HELD, ...lists, [inspect]: now, [op]: { updated: { [isProgram ? "program" : "server"]: name, revision: 9 } } }, { op, args });
    const view = isProgram ? programsPage(on) : settings(on, "servers");
    const made = await shown(view);
    await opensAgain(made);
    assert.equal(sentAbove(form(made, title)), `${name} ${isProgram ? "changed" : "was changed"} since you sent this, so the form shows it as it is now. The form is empty. This is what you sent:${sent}`);
    // The fields are the thing's own, as it was read: none holds what was sent.
    const fields = form(made, title).tagged("input", "textarea").map((one) => one.value);
    assert.equal(fields.some((value) => value === "bash -l" || value === "https://other.example/mcp" || value === "x-key"), false, JSON.stringify(fields));
    await fill(made, title, {});
    const [went] = kernel.asked(op);
    assert.deepEqual(isProgram ? [went?.seen, went?.command, went?.environment] : [went?.seen, went?.at], isProgram ? [8, "sh", now.program?.environment] : [8, now.server?.at]);
    view.end?.();
  });

  test(`a ${isProgram ? "program's" : "tool server's"} change that was handed back stays at the top of its page over a reading that fails, and opens once it is read`, async () => {
    const { ground: on, kernel } = await ground({ ...HELD, ...lists, [inspect]: refusal("busy", "Try again in a moment.") }, { op, args });
    const view = isProgram ? programsPage(on) : settings(on, "servers");
    const made = await shown(view);
    // Nothing is read before its person asks.
    assert.equal(kernel.asked(inspect).length, 0);
    await opensAgain(made);
    assert.match(handed(made)?.textContent ?? "", /Open it againDiscardTry again in a moment\.$/);
    assert.deepEqual([form(made, title), on.handed(op as never) === undefined, kernel.asked(op)], [undefined, false, []]);
    kernel.answers[inspect] = now;
    await opensAgain(made);
    assert.deepEqual([form(made, title)?.getAttribute("open"), handed(made), on.handed(op as never)], ["", undefined, undefined]);
    view.end?.();
  });

  test(`a ${isProgram ? "program" : "tool server"} that is gone by the time its change is opened again is offered as a new one, unfilled, with what was sent above it`, async () => {
    const { ground: on, kernel } = await ground({ ...HELD, ...lists, [inspect]: refusal("not_found", "You have none of this name.", "not_found") }, { op, args });
    const view = isProgram ? programsPage(on) : settings(on, "servers");
    const made = await shown(view);
    await opensAgain(made);
    const anew = form(made, isProgram ? OWN : "Connect this server");
    assert.equal(anew.getAttribute("open"), "");
    assert.equal(sentAbove(anew), `${name} is gone, so this is the form for a new ${isProgram ? "program" : "server"}. The form is empty. This is what you sent:${isProgram ? "program" : "server"}${name}${sent}`);
    assert.equal(anew.tagged("input", "textarea").some(({ value }) => value === name || value === "bash -l" || value === "https://other.example/mcp"), false);
    assert.deepEqual(kernel.asked(op), []);
    view.end?.();
  });

  test(`a ${isProgram ? "program" : "tool server"} that was handed back with a credential that is not there any more is not filled in, and says that the credential cannot be read`, async () => {
    const create = isProgram ? "program.create" : "toolserver.create";
    const { seen: _, ...unmade } = args as Json;
    const { ground: on } = await ground({ ...lists, "vault.list": { entries: { entries: [HELD["vault.list"].entries.entries[0]], more: false } } }, { op: create, args: unmade });
    const view = isProgram ? programsPage(on) : settings(on, "servers");
    const made = await shown(view);
    await opensAgain(made);
    const anew = form(made, isProgram ? OWN : "Connect this server");
    assert.match(sentAbove(anew), isProgram ? /^A credential you gave it has changed\. The form is empty\..*KEY = a credential that is no longer there/ : /^The credential you gave it has changed\. The form is empty\..*credentiala credential that is no longer there, in x-key as Key \{\}/);
    assert.equal(anew.tagged("input", "textarea").some(({ value }) => value === name), false);
    view.end?.();
  });
}

test("what was handed back takes the place of no form that stands open: one that was open before, or was opened while it was read, keeps what was typed there", async () => {
  const row = (server: string) => ({ server, reached: { url: `https://${server}.example/mcp` }, state: "connected", tools: 1, revision: 7 });
  const args = { server: "search", seen: 7, at: { url: { url: "https://other.example/mcp" } } };
  const NEW = "https://weather.example/new";
  /** The page of two servers, with `search` read as `reads` says. */
  const page = async (reads: () => Json | Promise<Json>, back: { op: string; args: Json } = { op: "toolserver.update", args }) => {
    const on = await ground({ ...HELD, "toolserver.list": { servers: { servers: [row("weather"), row("search")] } }, "toolserver.inspect": ({ server }: Json) => (server === "search" ? reads() : { server: { server, revision: 7, at: { url: row(server).reached } } }) }, back);
    const view = settings(on.ground, "servers");
    const made = await shown(view);
    const types = async (title: string, press?: string) => {
      if (press) made.tagged("button").filter(({ textContent }) => textContent === press)[0]?.click();
      for (let turn = 0; turn < 5; turn++) await settle();
      const typed = form(made, title).tagged("input")[0] as Page;
      form(made, title).open = true;
      form(made, title).setAttribute("open", "");
      typed.value = NEW;
      typed.dispatch("input");
    };
    const kept = (title: string) => form(made, title)?.tagged("input").some((one) => one.value === NEW);
    return { ...on, view, made, types, kept };
  };
  const is = { server: { server: "search", revision: 7, at: { url: { url: MCP } } } };
  // A change of another server is open: it is said, and stays.
  const open = await page(() => is);
  await open.types("Change weather", "Change");
  await opensAgain(open.made);
  assert.match(handed(open.made)?.textContent ?? "", /Change weather is filled in and not sent\. Send it or press Cancel first\.$/);
  assert.deepEqual([open.kept("Change weather"), form(open.made, "Change search")], [true, undefined]);
  open.view.end?.();
  // The same where it was opened while the server was being read.
  let answers: (is: Json) => void = () => {};
  const late = await page(() => new Promise<Json>((resolve) => (answers = resolve)));
  handed(late.made)?.button("Open it again").click();
  await settle();
  await late.types("Change weather", "Change");
  answers(is);
  for (let turn = 0; turn < 8; turn++) await settle();
  assert.deepEqual([late.kept("Change weather"), form(late.made, "Change search"), handed(late.made) !== undefined], [true, undefined, true]);
  late.view.end?.();
  // And the form for a new server, where the old one is gone meanwhile or the call was for a new one.
  for (const back of [{ op: "toolserver.update", args }, { op: "toolserver.create", args: { server: "search", at: args.at } }]) {
    const gone = await page(() => refusal("not_found", "You have none of this name.", "not_found"), back);
    await gone.types("Connect this server");
    await opensAgain(gone.made);
    assert.match(handed(gone.made)?.textContent ?? "", /Connect this server is filled in and not sent\. Send it or press Cancel first\./, back.op);
    assert.deepEqual([gone.kept("Connect this server"), sentAbove(form(gone.made, "Connect this server")), gone.kernel.asked(back.op)], [true, "", []], back.op);
    gone.view.end?.();
  }
  // A program's page holds to the same.
  const shell = { program: "shell", way: "terminal", revision: 7, command: "sh", keys: [], environment: [], folder: { scratch: {} }, sessions: [], ended: [] };
  const programs = await ground({ ...HELD, "schedule.list": { schedules: { schedules: [] } }, "feed.list": { feeds: { feeds: [] } }, "program.list": { programs: { programs: [shell, { ...shell, program: "other" }] } }, "program.inspect": ({ program }: Json) => ({ program: { ...shell, program } }) }, { op: "program.update", args: { program: "shell", seen: 7, command: "bash -l", keys: [], environment: [], folder: { scratch: {} } } });
  const view = programsPage(programs.ground);
  const made = await shown(view);
  made.tagged("button").filter(({ textContent }) => textContent === "Change").at(-1)?.click();
  for (let turn = 0; turn < 5; turn++) await settle();
  assert.equal(form(made, "Change other")?.getAttribute("open"), "");
  (form(made, "Change other").tagged("input")[0] as Page).types(" -x");
  await opensAgain(made);
  assert.match(handed(made)?.textContent ?? "", /Change other is filled in and not sent\. Send it or press Cancel first\.$/);
  assert.equal(form(made, "Change shell"), undefined);
  // Another's Change that is pressed there is held to the same.
  made.tagged("button").filter(({ textContent }) => textContent === "Change")[0]?.click();
  for (let turn = 0; turn < 5; turn++) await settle();
  assert.deepEqual([form(made, "Change shell"), (form(made, "Change other").tagged("input")[0] as Page).value], [undefined, "sh -x"]);
  assert.match(made.textContent, /Change other is filled in and not sent\. Send it or press Cancel first\./);
  view.end?.();
});

test("what is typed to try a tool is typed in a form that stands open too: what was handed back takes its place only once it is closed", async () => {
  const args = { server: "search", seen: 3, at: { url: { url: "https://other.example/mcp" } } };
  const { ground: on, kernel } = await ground({
    "toolserver.list": ({ server, tool }: Json) =>
      tool
        ? { tool: { declared: fixtureDigest(2), input_schema: { type: "object" } } }
        : server
          ? { tools: { state: "connected", count: 1, tools: [{ tool: "find" }] } }
          : { servers: { servers: [{ server: "search", reached: { url: MCP }, state: "connected", tools: 1, revision: 3 }] } },
    "toolserver.inspect": { server: { server: "search", revision: 3, at: { url: { url: MCP } } } },
  }, { op: "toolserver.update", args });
  const view = settings(on, "servers");
  const made = await shown(view);
  for (const press of ["Its tools", "Try it"]) {
    made.button(press).click();
    for (let turn = 0; turn < 8; turn++) await settle();
  }
  const typed = made.tagged("textarea")[0] as Page;
  typed.value = '{"query":"my draft"}';
  typed.dispatch("input");
  await opensAgain(made);
  assert.deepEqual([typed.isConnected, typed.value, form(made, "Change search"), kernel.asked("toolserver.call")], [true, '{"query":"my draft"}', undefined, []]);
  assert.match(handed(made)?.textContent ?? "", /Use this tool is filled in and not sent\. Send it or press Cancel first\.$/);
  // Folded, what was typed is in it still, and it stays. Cancelled, it is in nobody's way.
  const tries = made.tagged("details").find((one) => one.tagged("textarea").includes(typed)) as Page;
  tries.removeAttribute("open");
  await opensAgain(made);
  assert.deepEqual([typed.isConnected, form(made, "Change search")], [true, undefined]);
  tries.button("Cancel").click();
  await opensAgain(made);
  assert.deepEqual([form(made, "Change search")?.getAttribute("open"), handed(made)], ["", undefined]);
  view.end?.();
});

/** A home with a reagent whose function takes a webhook's delivery, as `is` says it stands. */
const hooked = (is: () => { digest: string; params?: readonly string[]; unread?: boolean }) => ({
  "webhook.create": { created: { path: "/h", webhook: "std" } },
  "vault.list": { entries: { entries: [{ entry: fixtureId("ent", 1), name: "github", kind: "signing", state: "live", hosts: ["a.example"] }], more: false } },
  "entry.search": { entries: { more: false, entries: [{ entry: "r:local.hook", active: "1.2.0", description: "", origin: "own" }] } },
  "entry.inspect": ({ functions, webhook }: Json) => {
    const { digest, params = ["branch"], unread } = is();
    if (webhook) return { webhook: { fills: "webhook", is: params.length === 0 ? "unknown" : "takes", others: params.length === 0 ? [] : ["api#push"], digest } };
    if (functions && unread) return refusal("busy", "Try again in a moment.");
    if (functions) return { functions: { version: "1.2.0", digest, document: { functions: params.length === 0 ? [] : [{ name: "api#push", json: true, params: [{ name: "webhook", type: "string" }, ...params.map((name) => ({ name, type: "string" }))] }] } } };
    return { entry: { entry: "r:local.hook", active: "1.2.0", versions: [{ version: "1.2.0" }] } };
  },
});
const PUSHES = { title: "Pushes", signed_with: fixtureId("ent", 1), sent: { header: "x-sig", delivery: "x-id" }, starts: { reagent: { entry: "r:local.hook", function: "api#push", input: { branch: "dev-branch" } } }, digest: fixtureDigest(1) };

test("a webhook that was handed back is filled in only while its function is the one it was sent for: one that takes something else by now, or is gone, leaves the form empty with what was sent above it", async () => {
  const SENT = 'titlePushessigned withgithubheaderx-sigdeliveryx-idreagentr:local.hookfunctionapi#pushgiven{"branch":"dev-branch"}';
  for (const [why, is, isAsSent] of [
    ["as it was", { digest: fixtureDigest(1) }, true],
    ["it takes target now", { digest: fixtureDigest(2), params: ["target"] }, false],
    ["the function is gone", { digest: fixtureDigest(2), params: [] }, false],
  ] as const) {
    const { ground: on, kernel } = await ground(hooked(() => is), { op: "webhook.create", args: PUSHES });
    const view = automation(on);
    const made = await shown(view);
    await opensAgain(made);
    assert.equal(handed(made)?.textContent, undefined, why);
    const webhook = form(made, "New webhook");
    const typed = webhook.tagged("input", "textarea").map(({ value }) => value);
    assert.deepEqual([webhook.getAttribute("open"), typed.some((value) => value.includes("dev-branch")), typed.includes("Pushes")], ["", isAsSent, isAsSent], why);
    assert.equal(sentAbove(webhook), isAsSent ? "" : `r:local.hook changed since you sent this. The form is empty. This is what you sent:${SENT}`, why);
    await fill(made, "New webhook", {});
    // Nothing of before goes out that nobody put in anew.
    assert.deepEqual(kernel.asked("webhook.create"), isAsSent ? [PUSHES] : [], why);
    view.end?.();
  }
});

for (const [op, title, reads, args, answer, opens] of [
  ["toolserver.update", "Change search", "toolserver.inspect", { server: "search", seen: 3, at: { url: { url: "https://other.example/mcp" } } }, { server: { server: "search", revision: 3, at: { url: { url: MCP } } } }, (on: Ground) => settings(on, "servers")],
  ["program.update", "Change shell", "program.inspect", { program: "shell", seen: 3, command: "bash -l", keys: [], environment: [], folder: { scratch: {} } }, { program: { program: "shell", way: "terminal", revision: 3, command: "sh", keys: [], environment: [], folder: { scratch: {} } } }, programsPage],
  ["webhook.create", "New webhook", "thread.list", { title: "Pushes", signed_with: fixtureId("ent", 1), sent: { header: "x-sig", delivery: "x-id" }, starts: { thread: { thread: THREAD, note: "Look at it" } } }, HELD["thread.list"], automation],
] as const) {
  test(`letting go of a call of ${op}, or leaving its page, ends an opening that still reads: nothing opens after, and only whoever left finds it there again`, async () => {
    for (const leaves of [false, true]) {
      const { ground: on, kernel } = await ground({ ...HELD, "schedule.list": { schedules: { schedules: [] } }, "feed.list": { feeds: { feeds: [] } }, "program.list": { programs: { programs: [] } } }, { op, args });
      const view = opens(on);
      const made = await shown(view);
      let answers: (is: Json) => void = () => {};
      const late = new Promise<Json>((resolve) => (answers = resolve));
      kernel.answers[reads] = () => late;
      await opensAgain(made);
      const line = handed(made);
      if (leaves) {
        view.end?.();
        made.remove();
      } else line?.button("Discard").click();
      answers(answer);
      for (let turn = 0; turn < 12; turn++) await settle();
      // The form for a new webhook is there, and closed. What changes a thing is not there at all.
      assert.equal(form(made, title)?.getAttribute("open") ?? null, null);
      assert.deepEqual([made.tagged("input").some(({ value }) => ["Pushes", "bash -l", "https://other.example/mcp"].includes(value)), kernel.asked(op)], [false, []]);
      const again = opens(on);
      const back = await shown(again);
      assert.equal(handed(back) !== undefined, leaves);
      // Asked again there, it opens as it was sent.
      if (leaves) {
        await opensAgain(back);
        assert.deepEqual([form(back, title)?.getAttribute("open"), handed(back)], ["", undefined]);
      }
      again.end?.();
      back.remove();
    }
  });
}

test("a webhook that was handed back is not opened while what it chooses from cannot be read, and what its function is given is sent only as it stands in the form", async () => {
  // The signing secrets cannot be read: the form would show a choice by no name.
  const unlisted = await ground({ ...hooked(() => ({ digest: fixtureDigest(1) })), "vault.list": refusal("busy", "Try again in a moment.") }, { op: "webhook.create", args: PUSHES });
  const first = automation(unlisted.ground);
  const page = await shown(first);
  await opensAgain(page);
  assert.match(handed(page)?.textContent ?? "", /Try again in a moment\.$/);
  assert.deepEqual([form(page, "New webhook").getAttribute("open") ?? null, unlisted.kernel.asked("webhook.create")], [null, []]);
  first.end?.();

  // Opened as it was sent, and then what the function takes cannot be read: it is not in the form, so it is not sent.
  const reads = { digest: fixtureDigest(1), unread: false };
  const { ground: on, kernel } = await ground(hooked(() => reads), { op: "webhook.create", args: PUSHES });
  const view = automation(on);
  const made = await shown(view);
  reads.unread = true;
  await opensAgain(made);
  const webhook = form(made, "New webhook");
  const seen = () => webhook.tagged("input", "textarea").some(({ value }) => value.includes("dev-branch"));
  await fill(made, "New webhook", {});
  assert.deepEqual([seen(), kernel.asked("webhook.create")], [false, []]);
  assert.match(webhook.textContent, /What api#push takes couldn’t be read, so nothing is sent\. Try again in a moment\./);
  reads.unread = false;
  // The one beside the function: the list of reagents has its own.
  (webhook.classed("target")[0] as Page).tagged("button").filter(({ textContent }) => textContent === "Try again").at(-1)?.click();
  for (let turn = 0; turn < 5; turn++) await settle();
  assert.equal(seen(), true);
  // A reagent that is another at sending than the one the form showed is not sent with the new one's digest.
  reads.digest = fixtureDigest(2);
  await fill(made, "New webhook", {});
  assert.deepEqual(kernel.asked("webhook.create"), []);
  assert.match(webhook.textContent, /r:local\.hook changed since you chose it\. Choose it again and check its input\./);
  reads.digest = fixtureDigest(1);
  view.end?.();
});


/** The page of tool servers over one that `is` so. */
async function serving(is: () => Json | Promise<Json>) {
  const { ground: on, kernel } = await ground({ "toolserver.inspect": async () => ({ server: { server: "search", revision: 7, ...(await is()) } }), "toolserver.update": { updated: { server: "search", revision: 8 } }, "toolserver.create": { created: { server: "new", revision: 9 } } });
  const made = await shown(settings(on, "servers"));
  const change = async (values: Record<string, string>, tools?: [which: "all" | "only" | "", names?: string[]]) => {
    made.button("Change").click();
    await settle();
    if (tools) chooses(form(made, "Change search"), "Tools", ...tools);
    await fill(made, "Change search", values);
    return kernel.asked("toolserver.update").at(-1);
  };
  return { made, kernel, change };
}

test("a tool server is changed from how it is, and what was read of it goes back to the letter", async () => {
  const at = (attached?: Json) => ({ url: { url: MCP, ...(attached && { attached }) } });
  const cases: Json[] = [
    { at: at({ entry: ENTRY, header: "authorization", template: "Bearer {}" }), tools: ["search", "read_*"] },
    { at: at({ entry: ENTRY, header: "x-api-key" }) },
    { at: at({ entry: ENTRY, header: "x-api-key", template: " key {} " }), tools: [" "] },
    { at: at() },
    { at: { program: "browser" }, tools: [" search", "read *", "read, write"] },
  ];
  let is: Json = {};
  const { kernel, made, change } = await serving(() => is);
  for (is of cases) assert.deepEqual(await change({}), { server: "search", seen: 7, ...is });
  assert.deepEqual(kernel.asked("toolserver.inspect"), cases.map(() => ({ server: "search" })));

  // One of them taken out leaves the others as they were.
  made.button("Change").click();
  await settle();
  form(made, "Change search").tagged("button").find(({ textContent }) => textContent === "Remove")?.click();
  await fill(made, "Change search", {});
  assert.deepEqual(kernel.asked("toolserver.update").at(-1)?.tools, ["read *", "read, write"]);
  assert.deepEqual(await change({}, ["all"]), { server: "search", seen: 7, at: is.at });
  // An address and a program are two servers, and neither is picked.
  const sent = kernel.asked("toolserver.update").length;
  await change({ Address: MCP });
  assert.equal(kernel.asked("toolserver.update").length, sent);
  assert.match(form(made, "Change search").classed("trouble")[0]?.textContent ?? "", /Give a program, or an address with its credential, not both\./);
});

test("which tools a server may offer is chosen, and every one is never what an empty field says", async () => {
  const { made, kernel } = await serving(() => ({}));
  const adds = async (which: "all" | "only" | "", names: string[] = []) => {
    chooses(form(made, "Connect this server"), "Tools", which, names);
    await fill(made, "Connect this server", { Name: "new", Address: MCP });
    return form(made, "Connect this server").classed("trouble")[0]?.textContent ?? "";
  };
  assert.match(await adds(""), /^Tools is missing/);
  assert.match(await adds("only"), /name at least one/);
  assert.match(await adds("only", [""]), /name at least one/);
  assert.deepEqual(kernel.asked("toolserver.create"), []);
  assert.equal(await adds("all"), "");
  assert.equal(await adds("only", ["search", " *"]), "");
  assert.deepEqual(kernel.asked("toolserver.create"), [{ server: "new", at: { url: { url: MCP } } }, { server: "new", at: { url: { url: MCP } }, tools: ["search", " *"] }]);
});

test("a tool server that is read late takes the place of nothing chosen since, and one that cannot be read is not changed", async () => {
  let answers = (_: Json) => {};
  const { made } = await serving(() => new Promise<Json>((answer) => (answers = answer)));
  made.button("Change").click();
  await settle();
  made.button("Its tools").click();
  answers({ at: { url: { url: MCP } } });
  await settle();
  assert.equal(form(made, "Change search"), undefined);
  assert.ok(made.tagged("h2").some(({ textContent }) => textContent === "Tools of search"));

  const gone = await serving(() => Promise.reject(refusal("server_not_found", "You have no server of this name.", "not_found")));
  gone.made.button("Change").click();
  await settle();
  assert.equal(form(gone.made, "Change search"), undefined);
  assert.equal(gone.made.classed("trouble")[0]?.textContent, "You have no server of this name.");
});

test("a run that returned its error is told from one that did what it was asked, and each says what it was given", async () => {
  const at = Date.now();
  const of = (run: string, more: Json): Json => ({ run, entry: "r:local.http:2.0.4", function: "api#fetch", origin: "interactive", started_at: at, ended_at: at, state: "completed", ...more });
  const [bad, good, whole, asked] = [of(fixtureId("exec", 2), { answered: "err", input: '{"url":"https://bad.example/"}' }), of(fixtureId("exec", 3), { answered: "ok", input: '{"url":"https://good.example/"}' }), of(fixtureId("exec", 4), {}), of(fixtureId("exec", 5), { thread: THREAD })];
  const { ground: on, kernel, gone } = await ground({
    "run.list": { runs: { runs: [bad, good, whole, asked] } },
    "run.get": ({ run: named }: Json) => ({ run: { run: { [fixtureId("exec", 2)]: bad, [fixtureId("exec", 5)]: asked }[named as string] ?? whole, ...(named === fixtureId("exec", 2) ? { input: '{"url":"https://bad.example/","all":"of it"}' } : {}), output: '{"err":{"kind":"authentication"}}', uncertain: [] } }),
  });
  const list = automation(on);
  const rows = (await shown(list)).classed("row").filter((row) => row.textContent.includes("api#fetch"));
  const pills = rows.slice(0, 3).map((row) => [row.classed("pill")[0]?.textContent, row.classed("pill")[0]?.getAttribute("data-tone") ?? null]);
  assert.deepEqual(pills, [["Returned an error", "bad"], ["Completed", null], ["Completed", null]]);
  assert.deepEqual(rows.slice(0, 3).map((row) => row.classed("metadata-detail").map((held) => held.textContent)), [[bad.input], [good.input], []]);
  list.end?.();

  const view = run(on, fixtureId("exec", 2));
  const made = await shown(view);
  kernel.says(fixtureId("exec", 2), { state: { state: "running" } }, 1);
  kernel.says(fixtureId("exec", 2), { state: { state: "completed", answered: "err" } }, 2);
  await settle();
  assert.deepEqual(made.classed("events")[0]?.tagged("li").map((said) => said.textContent), ["Running", "Returned an error"]);
  assert.ok(made.tagged("dd").some((fact) => fact.textContent === "Returned an error"));
  assert.ok(made.says.includes('{"url":"https://bad.example/","all":"of it"}'));
  view.end?.();
  // One that says nothing of what it was given has no part for it.
  const silent = await shown(run(on, fixtureId("exec", 4)));
  const input = silent.classed("part").find((held) => held.tagged("h2")[0]?.textContent === "Input") as Page;
  assert.equal(input.hidden, true);
  assert.throws(() => silent.button("Open the thread"));

  // One that their Aqua started says so, and leads to the thread it did in.
  assert.deepEqual(rows.slice(2, 4).map((row) => row.textContent.includes("Your Aqua")), [false, true]);
  const itsOwn = await shown(run(on, fixtureId("exec", 5)));
  itsOwn.button("All runs").click();
  assert.deepEqual(gone.at(-1), { page: "automation" });
  assert.ok(itsOwn.tagged("dd").some((fact) => fact.textContent === "Your Aqua"));
  itsOwn.button("Open the thread").click();
  assert.deepEqual(gone.at(-1), { page: "thread", thread: THREAD });
});

test("a webhook that is paused says where it is used again, and what has to be in use for that", async () => {
  const hook = (n: number, title: string, state: string, starts: Json) => ({ webhook: fixtureId("std", n), title, state, starts, path: `/hooks/${n}` });
  const { ground: on } = await ground({ "webhook.list": { webhooks: { webhooks: [hook(1, "Pushes", "paused", { reagent: "r:local.hook" }), hook(2, "Letters", "paused", { thread: THREAD }), hook(3, "Orders", "active", { reagent: "r:local.hook" })] } } });
  const made = await shown(automation(on));
  const says = (title: string) => made.classed("row").find((row) => row.textContent.startsWith(title))?.textContent ?? "";
  const WHERE = "Open Security in the CYFR bar and press Use again.";
  assert.ok(says("Pushes").includes(`${WHERE} r:local.hook has to be in use.`));
  assert.ok(says("Letters").includes(WHERE) && !says("Letters").includes("has to be in use"));
  assert.equal(says("Orders").includes("Security"), false);
  const pill = (title: string) => made.classed("row").find((row) => row.textContent.startsWith(title))?.classed("pill")[0]?.textContent;
  assert.deepEqual(["Pushes", "Letters", "Orders"].map(pill), ["Suspended", "Suspended", "Active"]);
});

test("a run whose effect nobody knows says how much of it that is, in words, and shows no name or key of what it asked", async () => {
  const named = fixtureId("exec", 1);
  const of = (uncertain: Json[]) => ({ run: { run: { run: named, entry: "r:local.http:2.0.4", function: "api#go", origin: "schedule", started_at: 1, ended_at: 2, state: "uncertain" }, uncertain } });
  const said = async (uncertain: Json[]) => {
    const { ground: on } = await ground({ "run.get": of(uncertain) });
    const view = run(on, named);
    const made = await shown(view);
    const part = made.classed("part").find((held) => held.tagged("h2")[0]?.textContent === "Result unknown");
    view.end?.();
    return [part?.tagged("p")[0]?.textContent, made.tagged("dd").map((fact) => fact.textContent).filter((fact) => ["Result unknown", "A schedule"].includes(fact)), made.says.includes("k-1") || made.says.includes("fetch") || made.says.includes("file.write")];
  };
  assert.deepEqual(await said([{ op: "fetch", key: "k-1" }]), ["CYFR doesn’t know whether a request to another service went through. Check before you run it again.", ["Result unknown", "A schedule"], false]);
  assert.deepEqual(await said([{ op: "fetch", key: "k-1" }, { op: "fetch", key: "k-2" }, { op: "storage", key: "k-3" }, { op: "tool_call", key: "k-4" }, { op: "oauth_token", key: "k-5" }]), ["CYFR doesn’t know whether 2 requests to other services, a call to a tool server, a change on this CYFR and another step went through. Check before you run it again.", ["Result unknown", "A schedule"], false]);
  assert.deepEqual((await said([]))[0], undefined);
});

test("Refresh reads the schedules with the runs, so that Last run opens the last one", async () => {
  let last = fixtureId("exec", 6);
  const { ground: on, kernel, gone } = await ground({
    "schedule.list": () => ({ schedules: { schedules: [{ schedule: STD, title: "Morning", state: "active", starts: { reagent: "r:local.http" }, when: { at: 1 }, last: { at: 1, run: last } }] } }),
  });
  const view = automation(on);
  const made = await shown(view);
  last = fixtureId("exec", 7);
  const before = ["run.list", "schedule.list", "feed.list", "webhook.list"].map((op) => kernel.asked(op).length);
  made.button("Refresh").click();
  await shown(view);
  assert.deepEqual(["run.list", "schedule.list", "feed.list", "webhook.list"].map((op) => kernel.asked(op).length), before.map((count) => count + 1));
  made.button("Last run").click();
  assert.deepEqual(gone.at(-1), { page: "automation", run: fixtureId("exec", 7) });
  // So does a filter, which reads the runs again too.
  for (const [filter, run] of [["search", fixtureId("exec", 8)], ["checkbox", fixtureId("exec", 9)]]) {
    last = run as string;
    made.tagged("input").find((input) => input.getAttribute("type") === filter)?.dispatch("change");
    await shown(view);
    made.button("Last run").click();
    assert.deepEqual(gone.at(-1), { page: "automation", run });
  }
  view.end?.();
});

test("runs are looked for by what their reagent is called, as it was typed", async () => {
  const { ground: on, kernel } = await ground();
  const view = automation(on);
  const made = await shown(view);
  const filter = made.tagged("input").find((input) => input.getAttribute("aria-label") === "Filter runs by reagent") as Page;
  filter.value = " oren-clock ";
  filter.dispatch("change");
  await settle();
  assert.deepEqual(kernel.asked("run.list").at(-1), { named: "oren-clock" });
  view.end?.();
});

test("where a run's events stop before it is over the page says why and reads them again, and keeps what came until then", async () => {
  const { ground: on, kernel } = await ground();
  const named = fixtureId("exec", 10);
  const view = run(on, named);
  const made = await shown(view);
  const events = made.classed("events")[0] as Page;
  const told = () => events.tagged("li").map((said) => said.textContent);
  const notice = () => made.all.find((part) => part.getAttribute("role") === "status" && part.tagged("button").some((button) => button.textContent === "Try again"));
  const empty = made.classed("quiet").find((said) => said.textContent === "No events yet.") as Page;
  assert.deepEqual([notice(), empty.hidden], [undefined, false]);

  // Refused before anything came, it does not read as a run that said nothing.
  kernel.stops(named, "rate_limited", "That was asked too often.");
  assert.equal(empty.hidden, true);
  assert.ok(notice()?.textContent.startsWith("That was asked too often."));
  notice()?.button("Try again").click();
  assert.deepEqual([notice(), empty.hidden], [undefined, false]);

  kernel.says(named, { said: { n: 1 } }, 1);
  kernel.stops(named, "ended");
  assert.deepEqual(told(), ['{"n":1}']);
  assert.ok(notice()?.textContent.startsWith("This CYFR stopped sending this run. Read it again."));
  notice()?.button("Try again").click();
  assert.deepEqual(told(), ['{"n":1}']);
  kernel.says(named, { said: { n: 1 } }, 1);
  kernel.says(named, { state: { state: "completed" } }, 2);
  assert.deepEqual(told(), ['{"n":1}', "Completed"]);

  // A run that is over has said all it had to.
  kernel.stops(named, "ended");
  assert.equal(notice(), undefined);
  view.end?.();
  assert.equal(kernel.reading.size, 0);
});

test("what a feed last returned stays where its stream stops, and the page says that it did", async () => {
  const feed: Json = { ...feedAt(7, "Weather"), kept_at: 1 };
  const { ground: on, kernel } = await ground({ "feed.list": { feeds: { feeds: [feed] } } });
  const view = automation(on);
  const made = await shown(view);
  const values = made.classed("feed-values")[0] as Page;
  kernel.says("feed.values", { name: "weather", label: "Weather", at: 1, result: { value: 7 } }, 1);
  kernel.stops("feed.values", "ended");
  const notice = made.all.find((part) => part.getAttribute("role") === "status" && part.tagged("button").some((button) => button.textContent === "Try again")) as Page;
  assert.deepEqual([values.hidden, values.classed("row").length], [false, 1]);
  assert.ok(notice.textContent.startsWith("This CYFR stopped sending your feeds. Read it again."));
  feed["kept_at"] = 2;
  notice.button("Try again").click();
  kernel.says("feed.values", { name: "weather", label: "Weather", at: 2, result: { value: 8 } }, 1);
  await turns();
  assert.deepEqual([notice.textContent, values.classed("row").length], ["", 1]);
  assert.ok(values.textContent.includes("8"));
  view.end?.();
});

test("what a feed returned is shown as it is, nothing and a thing that has nothing in it told apart", async () => {
  const { ground: on, kernel } = await ground({ "feed.list": { feeds: { feeds: [{ ...feedAt(7, "Weather"), kept_at: 1 }] } } });
  const view = automation(on);
  const made = await shown(view);
  const values = made.classed("feed-values")[0] as Page;
  for (const [value, says] of [[null, "null"], [{ value: null }, '{"value":null}'], [{ value: 7 }, '{"value":7}'], [false, "false"], ["", '""'], [[], "[]"]] as const) {
    kernel.says("feed.values", { feed: STD, name: "weather", label: "Weather", revision: 1, at: 1, result: { value } }, 1);
    assert.equal(values.tagged("code")[0]?.textContent, says);
  }
  view.end?.();
});

test("a terminal that ended, or that nothing comes of any more, takes no typing", async (t) => {
  const time = clock(t);
  const { ground: on, kernel } = await ground({ "program.session": { opened: { session: "s1" } } });
  const view = programsPage(on);
  const made = await shown(view);
  made.button("Open terminal").click();
  await settle();
  const terminal = made.classed("terminal")[0] as Page;
  const typed = terminal.tagged("textarea")[0] as Page;
  assert.deepEqual([typed.disabled, document.activeElement as unknown], [false, typed]);
  kernel.stops("program.output", "ended");
  assert.equal(typed.disabled, true);
  terminal.button("Try again").click();
  assert.equal(typed.disabled, false);

  // Read again, the home says all it holds: that stands once, and what was cut off before runs into none of it.
  const says = (...bytes: number[]) => kernel.says("program.output", { base64: btoa(String.fromCharCode(...bytes)) }, 1);
  const ran = [...new TextEncoder().encode("$ make\r\ndone\r\n")];
  says(...ran, 0xc3);
  says(0x1b, 0x5b);
  kernel.stops("program.output", "revoked");
  terminal.button("Try again").click();
  says(...ran);
  await onScreen(time);
  assert.equal(terminal.classed("screen")[0]?.textContent.trimEnd(), "$ make\ndone");
  kernel.says("program.output", { ended: { reason: "It ended with status 1." } }, 1);
  assert.equal(typed.disabled, true);
  kernel.stops("program.output", "ended");
  assert.throws(() => terminal.button("Try again"));
  view.end?.();
});

test("what a program said last stays where it ended while nothing was read of it", async (t) => {
  const time = clock(t);
  const said = btoa("$ make\r\nerror: no rule\r\n");
  // The home starts again under an open terminal, or its stream stops and is read again.
  for (const [again, ended] of [
    [(on: Page, kernel: FakeKernel) => kernel.reading.get("program.output")?.reread(), "It was closed."],
    [(on: Page, kernel: FakeKernel) => (kernel.stops("program.output", "ended"), on.button("Try again").click()), "It ended with status 2."],
  ] as [(on: Page, kernel: FakeKernel) => void, string][]) {
    const { ground: on, kernel } = await ground({ "program.session": { opened: { session: "s1" } } });
    const view = programsPage(on);
    const made = await shown(view);
    made.button("Open terminal").click();
    await settle();
    const terminal = made.classed("terminal")[0] as Page;
    kernel.says("program.output", { base64: said }, 1);
    again(terminal, kernel);
    kernel.says("program.output", { ended: { reason: ended } }, 1);
    await onScreen(time);
    assert.equal(terminal.classed("screen")[0]?.textContent.trimEnd(), "$ make\nerror: no rule");
    assert.ok(terminal.textContent.includes(ended) && !terminal.textContent.includes("It ended: "));
    view.end?.();
  }
});

const KEYS = "Provider keys, which the program never sees";
/** What a program answers that is asked how it stands. */
const stood = (is: Json) => ({ program }: Json): Json => ({ status: { program, revision: 3, installs: is.is === "missing", updates: is.is !== "missing", ...is } });
/** The page of programs over one that `is` so, which is the one there is. */
async function programming(is: () => Json = () => ({}), folder: Json = { scratch: {} }) {
  const program = { program: "shell", way: "brain", command: "bash", revision: 3, folder, environment: [], keys: [], sessions: [], ended: [] };
  // Nothing else there is can be changed.
  const { ground: on, kernel } = await ground({ "schedule.list": { schedules: { schedules: [] } }, "feed.list": { feeds: { feeds: [] } }, "program.list": { programs: { programs: [program] } }, "program.inspect": async () => ({ program: { program: "shell", way: "brain", revision: 7, ...(await is()) } }), "program.create": { created: { program: "p", revision: 1 } }, "program.update": { updated: { program: "shell", revision: 8 } }, "program.status": stood({ is: "available", account: { is: "signed_in" } }) });
  const view = programsPage(on);
  return { made: await shown(view), kernel, end: () => view.end?.() };
}

/** What a person stored: a key for each of two providers, one for a gateway, and what is no key for any program. */
const stored = (n: number, name: string, more: Json): Json => ({ entry: fixtureId("ent", n), name, kind: "api_key", state: "live", hosts: [], disclosable: false, placement: "authorization: Bearer {}", ...more });
const VAULT = [
  stored(1, "claude", { hosts: ["api.anthropic.com"], placement: "x-api-key: {}" }),
  stored(2, "openai", { hosts: ["api.openai.com"] }),
  stored(3, "gateway", { hosts: ["*.example"], kind: "oauth" }),
  stored(4, "claude, sent wrong", { hosts: ["api.anthropic.com"] }),
  stored(5, "old openai", { hosts: ["api.openai.com"], state: "revoked" }),
  stored(6, "login", { kind: "registry", hosts: ["api.openai.com"] }),
  stored(7, "weather", { hosts: ["api.weather.example"], disclosable: true }),
  stored(8, "passwords", { kind: "bundle", disclosable: true, placement: undefined }),
];
const TO = { scheme: "https", port: 443, methods: ["GET", "HEAD", "POST"], paths: [] };
/** What a home answers of them: their list, and of one all that is known of it, with where it goes as `to` has it. */
const vault = (entries: Json[], to: Record<string, Json> = {}) => ({ entry }: Json) => {
  const { hosts, ...one } = entries.find((held) => held.entry === entry) ?? {};
  const { placement = one.placement, ...where } = to[one.name] ?? {};
  return entry ? { entry: { entry: { ...one, placement, destination: { ...TO, hosts, ...where } } } } : { entries: { entries, more: false } };
};
/** A program for thinking that is being added, with `command`. */
const thinks = async (made: Page, command: string): Promise<Page> => {
  const adding = form(made, OWN);
  chooses(adding, "Can connect to", "all");
  await sets(adding, "Used as", "brain");
  await sets(adding, "Command", command);
  return adding;
};
/** Sends a form, and says why it stays. */
const sendsOf = async (made: Page, title: string): Promise<string> => {
  await fill(made, title, {});
  await turns();
  // One that was sent is over, and may be there no more.
  return (form(made, title) as Page | undefined)?.classed("trouble")[0]?.textContent ?? "";
};

/** The page of programs over one that names its hosts, was refused `refused`, and has a terminal. `held` is what its home has by now. */
async function bounded(refused: Json[], more: Json = {}, other?: Json) {
  const program = { program: "shell", way: "terminal", command: "bash", revision: 3, folder: { scratch: {} }, environment: [], keys: [], hosts: ["a.example"], sessions: [{ session: "s1", way: "terminal", state: "open", opened_at: 1 }], ended: [], ...more };
  const held = { refused, program };
  const { ground: on, kernel } = await ground({
    "program.list": () => ({ programs: { programs: [held.program, ...(other ? [{ ...held.program, ...other }] : [])] } }),
    "program.inspect": ({ program }: Json) => {
      const { sessions: _, ended: __, ...is } = program === other?.program ? { ...held.program, ...other } : held.program;
      return { program: is };
    },
    // Nothing else there is can be changed.
    "schedule.list": { schedules: { schedules: [] } },
    "feed.list": { feeds: { feeds: [] } },
    "program.refusals": () => ({ refusals: { revision: held.program.revision, refusals: held.refused } }),
    "program.update": { updated: { program: "shell", revision: 4 } },
  });
  const view = programsPage(on);
  const made = await shown(view);
  return { made, kernel, held, terminal: made.classed("terminal")[0] as Page, end: () => view.end?.() };
}
const [CRATES, OLD_ONLY] = [{ host: "crates.example", reason: "not_named", at: Date.UTC(2027, 0, 2) }, { host: "six.example", reason: "no_ipv4", at: Date.UTC(2027, 0, 1) }];
const refusedOf = (terminal: Page) => terminal.classed("refused")[0] as Page;
const asksOf = (kernel: FakeKernel) => kernel.asked("program.refusals").length;

test("below a program's terminal stand the hosts it did not reach, when and why, though it writes nothing of them", async (at) => {
  at.mock.timers.enable({ apis: ["setTimeout"] });
  const waits = async (ms = 4000) => {
    at.mock.timers.tick(ms);
    await turns();
  };
  const { made, kernel, held, terminal, end } = await bounded([]);
  made.button(WATCH).click();
  await turns();
  assert.equal(refusedOf(terminal).hidden, true);
  held.refused = [CRATES, OLD_ONLY];
  await waits();
  assert.deepEqual(refusedOf(terminal).classed("row").map((row) => [row.tagged("code")[0]?.textContent, row.classed("row-meta")[0]?.textContent, row.tagged("button").length]), [
    ["crates.example", `${when(CRATES.at)} · It isn’t one of the hosts it can connect to.`, 1],
    // One that naming it would not let it reach says what would.
    ["six.example", `${when(OLD_ONLY.at)} · It can connect to this host, but the host had no IPv4 address when the program started. Use a host that has one, or restart the program once this one does.`, 0],
  ]);
  // The same said again moves nothing that is pointed at, and what could not be read leaves what was said.
  const button = refusedOf(terminal).button("Allow this host");
  await waits();
  kernel.answers["program.refusals"] = refusal("busy", "Not now.", "unavailable");
  await waits();
  assert.equal(refusedOf(terminal).button("Allow this host"), button);
  assert.equal(made.classed("trouble").map(({ textContent }) => textContent).join(""), "");

  // However much it writes, it is asked no more often.
  const before = asksOf(kernel);
  for (let piece = 0; piece < 5; piece++) kernel.says("program.output", { base64: btoa("curl: (6)") }, 1);
  await waits(3999);
  assert.equal(asksOf(kernel), before);
  await waits(1);
  assert.equal(asksOf(kernel), before + 1);
  // Nobody asks while nobody looks: another page is in front, or the terminal is out of view.
  const log = terminal.classed("screen")[0] as Page;
  for (const [hides, shows] of [
    [() => Object.assign(document, { visibilityState: "hidden" }), () => Object.assign(document, { visibilityState: "visible" })],
    [() => (log.rect = { x: 0, y: 2000, width: 10, height: 10 }), () => (log.rect = { x: 0, y: 10, width: 10, height: 10 })],
  ] as [() => void, () => void][]) {
    hides();
    const asked = asksOf(kernel);
    await waits(20_000);
    assert.equal(asksOf(kernel), asked);
    shows();
    await waits();
    assert.equal(asksOf(kernel), asked + 1);
  }
  // Once more as it ends, and not after.
  kernel.answers["program.refusals"] = { refusals: { revision: 3, refusals: [CRATES] } };
  const last = asksOf(kernel);
  kernel.says("program.output", { ended: { reason: "It ended with status 1." } }, 1);
  await turns();
  await waits(20_000);
  assert.equal(asksOf(kernel), last + 1);
  end();
});

test("a terminal that was left, or whose page was, asks no more what its program was refused", async (at) => {
  at.mock.timers.enable({ apis: ["setTimeout"] });
  for (const leaves of [(terminal: Page) => terminal.button("Stop watching").click(), (_: Page, end: () => void) => end()]) {
    const { made, kernel, terminal, end } = await bounded([CRATES]);
    made.button(WATCH).click();
    await turns();
    const before = asksOf(kernel);
    assert.equal(before, 1);
    leaves(terminal, end);
    at.mock.timers.tick(20_000);
    await turns();
    assert.equal(asksOf(kernel), before);
    end();
  }
});

test("a program that may reach every public host is asked for none it did not reach", async (at) => {
  at.mock.timers.enable({ apis: ["setTimeout"] });
  const { made, kernel, end } = await bounded([], { hosts: undefined });
  assert.throws(() => made.button("Hosts it couldn’t reach"));
  made.button(WATCH).click();
  at.mock.timers.tick(20_000);
  await turns();
  assert.equal(asksOf(kernel), 0);
  end();
});

test("what a program of the same name was refused is none of a terminal's before it, and no host goes into a program it was not refused to", async (at) => {
  at.mock.timers.enable({ apis: ["setTimeout"] });
  const another = { host: "other.example", reason: "not_named", at: 5 };
  const { made, kernel, held, terminal, end } = await bounded([CRATES]);
  made.button(WATCH).click();
  await turns();
  const old = refusedOf(terminal).button("Allow this host");
  // Elsewhere it is made anew under its name, and was refused another host.
  held.program = { ...held.program, revision: 9, hosts: ["b.example"], sessions: [] };
  held.refused = [another];
  old.click();
  await turns();
  assert.equal(form(made, "Change shell"), undefined);
  assert.match(made.classed("trouble").map(({ textContent }) => textContent).join(""), /^shell changed since it couldn’t reach crates\.example, so the host wasn’t added\./);
  assert.equal(refusedOf(terminal).hidden, true);
  assert.equal(refusedOf(terminal).classed("row").length, 0);
  // Nor does its own last word bring them there.
  const before = asksOf(kernel);
  kernel.says("program.output", { ended: { reason: "It was changed." } }, 1);
  await turns();
  assert.equal(asksOf(kernel), before + 1);
  assert.equal(refusedOf(terminal).classed("row").length, 0);
  end();
});

test("a form that is open stays as it is filled in where a host was refused to a newer revision, and that is said beside the host", async () => {
  const { made, kernel, held, terminal, end } = await bounded([CRATES]);
  made.button("Change").click();
  await turns();
  await sets(form(made, "Change shell"), "Command", "typed");
  held.program = { ...held.program, revision: 9 };
  made.button("Hosts it couldn’t reach").click();
  await turns();
  const lets = refusedOf(terminal).button("Allow this host");
  const filled = () => {
    const at = form(made, "Change shell");
    const command = at.tagged("label").find((one) => one.tagged("span")[0]?.textContent === "Command")?.tagged("input")[0];
    return [command?.value, at.tagged("input").filter((one) => one.getAttribute("aria-label") === "A host").map(({ value }) => value)];
  };
  const asked = kernel.asked("program.inspect").length;
  lets.click();
  await turns();
  assert.deepEqual(filled(), ["typed", ["a.example"]]);
  assert.equal(kernel.asked("program.inspect").length, asked);
  assert.match(wrongIn(refusedOf(terminal)), /^shell changed since you opened Change\. What you filled in is still there\. Cancel it and press Change again/);
  // Opened anew by its person, it is of the program as it is now, and the host goes in.
  form(made, "Change shell").button("Cancel").click();
  made.button("Change").click();
  await turns();
  lets.click();
  await turns();
  assert.deepEqual(filled(), ["bash", ["a.example", "crates.example"]]);
  assert.equal(wrongIn(refusedOf(terminal)), "");
  // And a host that was refused before is put in no form of the newer one.
  held.program = { ...held.program, revision: 10 };
  made.button("Change").click();
  await turns();
  await sets(form(made, "Change shell"), "Command", "newer");
  lets.click();
  await turns();
  assert.deepEqual(filled(), ["newer", ["a.example"]]);
  end();
});

test("what a program was refused at its end is read though it ended at once, and once it is seen where nobody looked", async (at) => {
  at.mock.timers.enable({ apis: ["setTimeout"] });
  const waits = async (ms: number) => {
    at.mock.timers.tick(ms);
    await turns();
  };
  for (const isHidden of [false, true]) {
    const { made, kernel, held, terminal, end } = await bounded([], { sessions: [] });
    // No list says the session: it was over by the time one was read.
    kernel.answers["program.session"] = { opened: { session: "s7", revision: 3 } };
    made.button("Open terminal").click();
    await turns();
    if (isHidden) Object.assign(document, { visibilityState: "hidden" });
    held.refused = [CRATES];
    const before = asksOf(kernel);
    kernel.says("program.output", { ended: { reason: "It ended with status 6." } }, 1);
    await turns();
    if (isHidden) {
      await waits(60_000);
      assert.equal(asksOf(kernel), before);
      Object.assign(document, { visibilityState: "visible" });
      // Until it was read it is owed, whatever stood in the way.
      kernel.answers["program.refusals"] = refusal("busy", "Not now.", "unavailable");
      await waits(4000);
      kernel.answers["program.refusals"] = () => ({ refusals: { revision: 3, refusals: held.refused } });
      await waits(4000);
    }
    assert.deepEqual(refusedOf(terminal).classed("row").map((row) => row.tagged("code")[0]?.textContent), ["crates.example"]);
    const last = asksOf(kernel);
    await waits(60_000);
    assert.equal(asksOf(kernel), last);
    end();
  }
});

test("a home that answers slowly is asked once at a time, and what its program was refused last is read after that", async (at) => {
  at.mock.timers.enable({ apis: ["setTimeout"] });
  const waits = async (ms: number) => {
    at.mock.timers.tick(ms);
    await turns();
  };
  const { made, kernel, held, terminal, end } = await bounded([]);
  /** Each reading that waits for its answer. */
  const asked: (() => void)[] = [];
  const answers = async () => {
    asked.shift()?.();
    await turns();
  };
  kernel.answers["program.refusals"] = () => new Promise((done) => asked.push(() => done({ refusals: { revision: 3, refusals: held.refused } })));
  const hosts = () => refusedOf(terminal).classed("row").map((row) => row.tagged("code")[0]?.textContent);
  made.button(WATCH).click();
  await turns();
  await waits(60_000);
  assert.deepEqual([asksOf(kernel), asked.length], [1, 1]);
  // It is heard however long it took, and the next begins once four seconds went by after it.
  held.refused = [OLD_ONLY];
  await answers();
  assert.deepEqual(hosts(), ["six.example"]);
  await waits(3999);
  assert.equal(asked.length, 0);
  await waits(1);
  assert.equal(asked.length, 1);
  // It ends while that one is under way, which knows nothing of the end.
  kernel.says("program.output", { ended: { reason: "It ended with status 6." } }, 1);
  await waits(60_000);
  assert.equal(asked.length, 1);
  await answers();
  assert.equal(asked.length, 1);
  held.refused = [CRATES, OLD_ONLY];
  await waits(5000);
  await answers();
  assert.deepEqual(hosts(), ["crates.example", "six.example"]);
  const last = asksOf(kernel);
  await waits(60_000);
  assert.equal(asksOf(kernel), last);
  // One that is left while it waits begins none after it.
  made.button(WATCH).click();
  await turns();
  terminal.button("Stop watching").click();
  const waited = at.mock.method(globalThis, "setTimeout");
  await answers();
  await waits(60_000);
  assert.deepEqual([asksOf(kernel), waited.mock.callCount()], [last + 1, 0]);
  end();
});

test("a terminal that was opened of a program that is another by now asks nothing of what that was refused", async (at) => {
  at.mock.timers.enable({ apis: ["setTimeout"] });
  for (const hosts of [["a.example"], undefined]) {
    const { made, kernel, end } = await bounded([CRATES], { sessions: [], hosts });
    kernel.answers["program.session"] = { opened: { session: "s7" } };
    made.button("Open terminal").click();
    await turns();
    at.mock.timers.tick(20_000);
    await turns();
    assert.equal(asksOf(kernel), 0);
    end();
  }
});

test("a host is put in no form in the place of another program's that is open, and whose that is, is said beside it", async () => {
  const { made, kernel, terminal, end } = await bounded([CRATES], {}, { program: "web", revision: 7, sessions: [] });
  rowOf(made, "web").button("Change").click();
  await turns();
  await sets(form(made, "Change web"), "Command", "typed");
  rowOf(made, "shell").button("Hosts it couldn’t reach").click();
  await turns();
  const lets = refusedOf(terminal).button("Allow this host");
  const asked = kernel.asked("program.inspect").length;
  lets.click();
  await turns();
  const command = form(made, "Change web").tagged("label").find((one) => one.tagged("span")[0]?.textContent === "Command")?.tagged("input")[0];
  assert.deepEqual([command?.value, form(made, "Change shell"), kernel.asked("program.inspect").length], ["typed", undefined, asked]);
  assert.match(wrongIn(refusedOf(terminal)), /^Change is open for web with what you filled in\. Send or cancel it, then add this host\./);
  form(made, "Change web").button("Cancel").click();
  lets.click();
  await turns();
  assert.equal(wrongIn(refusedOf(terminal)), "");
  assert.deepEqual(form(made, "Change shell").tagged("input").filter((one) => one.getAttribute("aria-label") === "A host").map(({ value }) => value), ["a.example", "crates.example"]);
  end();
});

test("a host that was refused is put in the form of its program, beside what is typed there, and sent as that is", async () => {
  const other = { ...CRATES, host: "static.crates.example" };
  const { made, kernel, held, terminal, end } = await bounded([CRATES, other], { way: "brain" });
  made.button("Hosts it couldn’t reach").click();
  await turns();
  const lets = (host: string) => (terminal.tagged("button").find((one) => one.getAttribute("aria-label") === `Let shell reach ${host}`) as Page).click();
  lets("crates.example");
  await turns();
  await sets(form(made, "Change shell"), "Folder size in megabytes, or 0 for none", "64");
  // Twice is once, and what was typed meanwhile stays.
  for (const host of ["static.crates.example", "static.crates.example"]) lets(host);
  await turns();
  assert.equal(kernel.asked("program.inspect").length, 1);
  held.refused = [];
  await sendsOf(made, "Change shell");
  assert.deepEqual(kernel.asked("program.update"), [{ program: "shell", seen: 3, command: "bash", environment: [], keys: [], folder: { kept: { megabytes: 64 } }, hosts: ["a.example", "crates.example", "static.crates.example"] }]);
  assert.match(terminal.textContent, /None still kept\./);
  assert.equal(terminal.classed("row").length, 0);
  end();
});

test("a program's key is chosen of those that go to its provider, or to the address that is asked instead", async () => {
  const { made, kernel, end } = await programming();
  kernel.answers["vault.list"] = vault(VAULT);
  const adding = await thinks(made, "cyfr-opencode opencode");
  const [first, second] = (await rowsOf(adding, KEYS, "Add a key", [{ Provider: "Anthropic", Credential: "“claude”, may be sent to api.anthropic.com" }, { Provider: "OpenAI", "Its address": "https://gateway.example/v1", Credential: "“gateway”, may be sent to *.example" }])) as [Page, Page];
  assert.deepEqual(offeredIn(first, "Credential"), ["Choose one", "“claude”, may be sent to api.anthropic.com"]);
  assert.deepEqual(offeredIn(second, "Credential"), ["Choose one", "“gateway”, may be sent to *.example"]);
  await fill(made, OWN, { Name: "claude", "Folder size in megabytes, or 0 for none": "50" });
  assert.deepEqual(kernel.asked("program.create")[0]?.keys, [
    { provider: "anthropic", entry: fixtureId("ent", 1), url: "https://api.anthropic.com" },
    { provider: "openai", entry: fixtureId("ent", 3), url: "https://gateway.example/v1" },
  ]);
  assert.equal(made.textContent.includes("ent_"), false);
  end();
});

test("a key is offered for the providers that the program's driver asks, and for none where it takes none", async () => {
  const { made, kernel, end } = await programming();
  kernel.answers["vault.list"] = vault(VAULT);
  const adding = form(made, OWN);
  const adds = () => [adding.button("Add a key").disabled, adding.textContent.match(/Only a program your Aqua uses[^.]*\.|A key is given to[^.]*\.|cyfr-antigravity takes no key\./)?.[0]];
  // It is at its terminal until its person says otherwise.
  assert.deepEqual(adds(), [true, "Only a program your Aqua uses gets a provider’s key."]);
  await thinks(made, "");
  assert.deepEqual(adds(), [false, undefined]);
  const [row] = (await rowsOf(adding, KEYS, "Add a key", [{ Provider: "Anthropic", Credential: "“claude”, may be sent to api.anthropic.com" }])) as [Page];
  assert.deepEqual(offeredIn(row, "Provider"), ["Anthropic", "OpenAI", "xAI"]);
  await sets(adding, "Name", "codex");
  // What was chosen is neither changed nor left out unsaid.
  for (const [command, says] of [
    ["cyfr-codex codex", "cyfr-codex uses a key for OpenAI, not Anthropic. Choose another provider, or remove this key."],
    ["/opt/cyfr/bin/cyfr-antigravity agy", "cyfr-antigravity takes no key. Sign in to it instead. Remove this key."],
    ["bash", "A key goes to a program whose command starts with one of these, and bash isn’t one: cyfr-claude-code, cyfr-codex, cyfr-opencode, cyfr-grok. Remove this key."],
  ] as const) {
    await sets(adding, "Command", command);
    assert.deepEqual([wrongIn(row), await sendsOf(made, OWN), partIn(row, "Provider").value], [says, says, "anthropic"]);
  }
  await sets(adding, "Command", "cyfr-codex codex");
  await says(row, "Provider", "OpenAI");
  assert.deepEqual([offeredIn(row, "Provider"), offeredIn(row, "Credential"), partIn(row, "Credential").value], [["OpenAI"], ["Choose one", "“openai”, may be sent to api.openai.com"], ""]);
  assert.match(await sendsOf(made, OWN), /^Choose the credential for OpenAI, or remove the key/);
  assert.deepEqual(kernel.asked("program.create"), []);
  end();
});

test("a key that is not sent as its provider is asked is said to be, as it is chosen and before anything is sent", async () => {
  for (const [to, url, why] of [
    [{ methods: ["GET"] }, "", /^“openai” is sent with GET, and this uses POST\. Choose another/],
    [{ port: 8443 }, "", /^“openai” is for https at port 8443, and this address is https at port 443\./],
    [{}, "https://api.openai.com:8443/v1", /^“openai” is for https at port 443, and this address is https at port 8443\./],
    [{ scheme: "http" }, "", /^“openai” is for http at port 443/],
    [{ placement: "x-api-key: {}" }, "", /^“openai” is sent as x-api-key: \{\}, and this needs it as authorization: Bearer \{\}\./],
    [{ paths: ["/other"] }, "", /^“openai” may only be sent to \/other, and a program asks a model of api\.openai\.com at \/v1\/responses or /],
    [{ methods: ["GET", "POST"], paths: ["/v1/models"] }, "", /^“openai” may only be sent to \/v1\/models, and a program asks a model of /],
    // Where it goes to some of what is asked, its card says which.
    [{ paths: ["/other", "/v1/chat"] }, "", undefined],
  ] as [Json, string, RegExp | undefined][]) {
    const { made, kernel, end } = await programming();
    kernel.answers["vault.list"] = vault(VAULT, { openai: to });
    const adding = await thinks(made, "cyfr-codex codex");
    await sets(adding, "Name", "codex");
    const [row] = (await rowsOf(adding, KEYS, "Add a key", [{ "Its address": url, Credential: "“openai”, may be sent to api.openai.com" }])) as [Page];
    await turns();
    const said = [wrongIn(row), await sendsOf(made, OWN)];
    if (why) {
      for (const says of said) assert.match(says, why);
      assert.deepEqual(kernel.asked("program.create"), []);
    } else assert.deepEqual([said, kernel.asked("program.create").length], [["", ""], 1]);
    end();
  }
});

/** The drivers Locus ships. */
const DRIVERS = JSON.parse(readFileSync(new URL("../../../../apps/locus/keeper/internal/drivers/drivers.json", import.meta.url), "utf8")).drivers as { driver: string; name: string; title: string; program: string; sign_in: string; keys: { providers: string[] } }[];
test("the first page names the program that answers free and without an account, as CYFR knows it, and speaks of no plan", () => {
  const free = KNOWN.filter(({ isFree }) => isFree);
  assert.deepEqual(free.map(({ title }) => title), ["OpenCode"]);
  assert.equal(UNSET, "Connect a program or an API key so your Aqua can reply. OpenCode is free and needs no account.");
  assert.doesNotMatch(UNSET, /plan|subscription/);
  assert.equal(FREE_WAY, "OpenCode is free and needs no account");
  // Its row on the page of the Aqua says the same of it, and each other that its person's own plan is what it takes.
  assert.deepEqual(KNOWN.map((known) => [known.title, need(known)]), [["Claude Code", "Your own plan"], ["OpenAI Codex", "Your own plan"], ["Antigravity", "Your own plan"], ["OpenCode", "Free models, no sign-in needed"], ["Grok Build", "Your own plan"]]);
});

test("the programs that CYFR knows are those of the drivers Locus ships, and the services it has a key for are those of its reagents", () => {
  // What a driver says of its program. What CYFR says of its sign-in is its own, and of the one whose sign-in begins with a choice.
  assert.deepEqual(KNOWN.map(({ signIn: _, ...known }) => known), DRIVERS.map(({ driver, name, title, program, sign_in, keys }) => ({ driver, name, title, command: `${driver} ${program}`, isFree: sign_in === "optional", asks: keys.providers })));
  assert.deepEqual(KNOWN.filter(({ signIn }) => signIn !== undefined).map(({ title, signIn }) => [title, signIn]), [
    ["Antigravity", "Sign in, then answer its first questions: its colours, its terms, and whether it trusts its folder. You’re finished once it waits for a message."],
    ["Grok Build", "Choose “Sign in with Grok” for a plan at Grok. “Sign in with Grok Build” signs in through cursor.com."],
  ]);
  for (const { reagent, host, model } of SERVICES) {
    const folder = new URL(`../../../../seed/entries/local/r/${reagent.split(".")[1]}/`, import.meta.url);
    const [version = ""] = readdirSync(folder);
    const { defaults, examples } = JSON.parse(readFileSync(new URL(`${version}/cyfr-manifest.json`, folder), "utf8"));
    assert.deepEqual([new URL(defaults.base_url).hostname, examples["model:chat/chat@1.0.0#chat"][0].args.request.model], [host, model]);
  }
});

test("where no credential fits, what is missing is said, and one that is stored then is there to be chosen", async () => {
  const { made, kernel, end } = await programming();
  const adding = await thinks(made, "cyfr-opencode opencode");
  const [variable] = (await rowsOf(adding, "Environment variables", "Add a variable", [{ Variable: "KEY", "What it is": "A credential" }])) as [Page];
  const [key] = (await rowsOf(adding, KEYS, "Add a key", [{ Provider: "xAI" }])) as [Page];
  assert.match(key.textContent, /You have no credential that may be sent to api\.x\.ai as authorization: Bearer \{\}\. You’ll sign for the new one, and what you filled in here is lost\./);
  assert.match(variable.textContent, /Reagents and programs can’t read any of your credentials\./);
  // Another address is another place it has to go to.
  await says(key, "Its address", "https://grok.example/v1");
  assert.match(key.textContent, /sent to grok\.example as/);
  // Whoever gives it up has nothing read again as they come back.
  const reads = () => kernel.asked("vault.list").length;
  const before = reads();
  kernel.comes = { state: "closed" };
  for (let time = 0; time < 3; time++) key.button("Add a credential").click();
  await turns();
  happens("focus");
  await turns();
  assert.equal(reads(), before);
  // It is signed for after the form that asks for it is over, and is there once its person is back.
  kernel.comes = { state: "signing" };
  for (let time = 0; time < 2; time++) key.button("Add a credential").click();
  await turns();
  assert.deepEqual(offeredIn(key, "Credential"), ["None fits"]);
  kernel.answers["vault.list"] = vault(VAULT);
  happens("focus");
  await turns();
  assert.deepEqual(offeredIn(key, "Credential"), ["Choose one", "“gateway”, may be sent to *.example"]);
  assert.deepEqual(offeredIn(variable, "Credential"), ["Choose one", "“weather”, may be sent to api.weather.example", "“passwords”"]);
  for (const row of [key, variable]) assert.throws(() => row.button("Add a credential"));
  // It is read once for all of them, and no more once it is there.
  assert.equal(reads(), before + 1);
  happens("focus");
  await turns();
  assert.equal(reads(), before + 1);
  end();
});

test("a credential that was replaced under a form that stands is looked into as it is by now", async () => {
  const [name, GETS, BY_GET] = ["“openai”, may be sent to api.openai.com", { openai: { methods: ["GET"] } }, /^“openai” is sent with GET, and this uses POST\./];
  for (const isChosenAnew of [true, false]) {
    const { made, kernel, end } = await programming();
    kernel.answers["vault.list"] = vault(VAULT, GETS);
    const adding = await thinks(made, "cyfr-codex codex");
    await sets(adding, "Name", "codex");
    const [row] = (await rowsOf(adding, KEYS, "Add a key", [{ Credential: name }])) as [Page];
    await turns();
    const again = async () => {
      if (!isChosenAnew) return;
      await says(row, "Credential", "Choose one");
      await says(row, "Credential", name);
      await turns();
    };
    assert.match(wrongIn(row), BY_GET);
    // Good by now, it is not held to what it was.
    kernel.answers["vault.list"] = vault(VAULT);
    await again();
    assert.equal(wrongIn(row) === "", isChosenAnew);
    // And one that is good no more is let through by nothing it was.
    kernel.answers["vault.list"] = vault(VAULT, GETS);
    await again();
    assert.match(await sendsOf(made, OWN), BY_GET);
    assert.match(wrongIn(row), BY_GET);
    assert.deepEqual(kernel.asked("program.create"), []);
    kernel.answers["vault.list"] = vault(VAULT);
    assert.equal(await sendsOf(made, OWN), "");
    assert.equal(kernel.asked("program.create").length, 1);
    end();
  }
});

test("what is said under a key is of the credential as it is once the form is sent", async () => {
  const { made, kernel, end } = await programming();
  kernel.answers["vault.list"] = vault(VAULT);
  const adding = await thinks(made, "cyfr-codex codex");
  await sets(adding, "Name", "codex");
  const [row] = (await rowsOf(adding, KEYS, "Add a key", [{ Credential: "“openai”, may be sent to api.openai.com" }])) as [Page];
  await turns();
  assert.equal(wrongIn(row), "");
  kernel.answers["vault.list"] = vault(VAULT, { openai: { methods: ["GET"] } });
  const says = await sendsOf(made, OWN);
  assert.match(says, /^“openai” is sent with GET/);
  assert.deepEqual([wrongIn(row), kernel.asked("program.create")], [says, []]);
  end();
});

test("one that could not be looked into is said to be, and is its home's to judge", async () => {
  const { made, kernel, end } = await programming();
  const all = vault(VAULT);
  kernel.answers["vault.list"] = (args: Json) => (args.entry ? refusal("busy", "Not now.", "unavailable") : all(args));
  const adding = await thinks(made, "cyfr-codex codex");
  await sets(adding, "Name", "codex");
  const [row] = (await rowsOf(adding, KEYS, "Add a key", [{ Credential: "“openai”, may be sent to api.openai.com" }])) as [Page];
  await turns();
  assert.match(row.textContent, /couldn’t be read\. This CYFR checks it when you send this\./);
  await sendsOf(made, OWN);
  assert.equal(kernel.asked("program.create").length, 1);
  end();
});

test("nobody is sent to store a key that the program's driver does not take", async () => {
  const { made, end } = await programming();
  const adding = await thinks(made, "cyfr-claude-code claude");
  const [key] = (await rowsOf(adding, KEYS, "Add a key", [{ "Its address": "https://gateway.example" }])) as [Page];
  assert.ok(key.button("Add a credential"));
  await sets(adding, "Command", "cyfr-codex codex");
  assert.match(wrongIn(key), /Choose another provider, or remove this key\./);
  assert.throws(() => key.button("Add a credential"));
  // Nor for one that takes none, from a row that nothing was filled in yet either.
  for (const [use, command] of [["brain", "cyfr-antigravity agy"], ["brain", "bash"], ["terminal", "cyfr-codex codex"]] as const) {
    await thinks(made, "cyfr-codex codex");
    const [blank] = (await rowsOf(adding, KEYS, "Add a key", [{}])) as [Page];
    assert.ok(blank.button("Add a credential"));
    await sets(adding, "Used as", use);
    await sets(adding, "Command", command);
    assert.throws(() => blank.button("Add a credential"), `${use} ${command}`);
    assert.doesNotMatch(blank.textContent, /undefined|You have no credential/);
  }
  end();
});

test("a page that was left reads no credential any more", async () => {
  const { made, kernel, end } = await programming();
  const adding = await thinks(made, "cyfr-opencode opencode");
  const [key] = (await rowsOf(adding, KEYS, "Add a key", [{ Provider: "xAI" }])) as [Page];
  kernel.comes = { state: "signing" };
  key.button("Add a credential").click();
  await turns();
  const before = kernel.asked("vault.list").length;
  end();
  happens("focus");
  await turns();
  assert.equal(kernel.asked("vault.list").length, before);
});

test("a variable is a text or a credential that code may see, and a bundle's says which of it", async () => {
  const { made, kernel, end } = await programming();
  kernel.answers["vault.list"] = vault([...VAULT, stored(10, "logins", { kind: "bundle", disclosable: true, placement: undefined })]);
  const adding = form(made, OWN);
  chooses(adding, "Can connect to", "all");
  await sets(adding, "Name", "shell");
  await sets(adding, "Command", "bash");
  const [row] = (await rowsOf(adding, "Environment variables", "Add a variable", [{ Variable: "TOKEN", Text: "typed first", "What it is": "A credential" }])) as [Page];
  // A credential that nobody chose is asked for, and no text is sent in its place.
  assert.match(await sendsOf(made, OWN), /^Choose the credential for TOKEN\./);
  await says(row, "Credential", "“passwords”");
  assert.match(await sendsOf(made, OWN), /^TOKEN is one value of a bundle\. Choose which\./);
  // What was typed of one bundle is of that one alone.
  await says(row, "Which value of the bundle", "db");
  await says(row, "Credential", "“logins”");
  assert.equal(partIn(row, "Which value of the bundle").value, "");
  await says(row, "Which value of the bundle", "mail");
  await says(row, "Credential", "“weather”, may be sent to api.weather.example");
  assert.throws(() => partIn(row, "Which value of the bundle"));
  assert.deepEqual(kernel.asked("program.create"), []);
  await sendsOf(made, OWN);
  assert.deepEqual(kernel.asked("program.create").at(-1)?.environment, [{ name: "TOKEN", is: { credential: { entry: fixtureId("ent", 7) } } }]);
  end();
});

test("a credential that a program was given stays as its form is opened, also where it cannot be used any more", async () => {
  const is = {
    command: "cyfr-codex codex",
    environment: [{ name: "OLD", is: { credential: { entry: fixtureId("ent", 5) } } }],
    keys: [{ provider: "openai", entry: fixtureId("ent", 5), url: "https://api.openai.com/v1" }, { provider: "anthropic", entry: fixtureId("ent", 9), url: "https://api.anthropic.com" }],
    folder: { scratch: {} },
  };
  const { made, kernel, end } = await programming(() => is);
  // Nor is it lost where the list could not be read, which is read once more by the next form. What was not touched is not looked into.
  for (const answer of [refusal("busy", "Not now.", "unavailable"), vault(VAULT)]) {
    kernel.answers["vault.list"] = answer;
    made.button("Change").click();
    await turns();
    await fill(made, "Change shell", { Command: "cyfr-codex codex" });
    assert.deepEqual(kernel.asked("program.update").at(-1), { program: "shell", seen: 7, ...is });
  }
  made.button("Change").click();
  await turns();
  const [variable, key, gone] = form(made, "Change shell").classed("filled-row") as [Page, Page, Page];
  assert.ok(offeredIn(variable, "Credential").includes("“old openai”, which can’t be used here"));
  assert.deepEqual(offeredIn(key, "Credential"), ["Choose one", "“openai”, may be sent to api.openai.com", "“old openai”, which can’t be used here"]);
  assert.ok(offeredIn(gone, "Credential").includes("No longer in this list"));
  assert.deepEqual(kernel.asked("vault.list").filter(({ entry }) => entry), []);
  // Once it is to go elsewhere, another is asked for: a key is never left out unsaid.
  await says(key, "Its address", "https://gateway.example/v1");
  assert.equal(partIn(key, "Credential").value, "");
  assert.match(await sendsOf(made, "Change shell"), /^Choose the credential for OpenAI, or remove the key/);
  await says(key, "Credential", "“gateway”, may be sent to *.example");
  // So does a command whose driver asks another provider.
  await sets(form(made, "Change shell"), "Command", "cyfr-claude-code claude");
  assert.match(await sendsOf(made, "Change shell"), /^cyfr-claude-code uses a key for Anthropic, not OpenAI\./);
  const sent = kernel.asked("program.update").length;
  key.button("Remove").click();
  await sendsOf(made, "Change shell");
  assert.deepEqual(kernel.asked("program.update").slice(sent).map(({ keys }) => keys), [[is.keys[1]]]);
  end();
});

test("where a program may reach is chosen, and every public host is never what an empty field says", async () => {
  const { made, kernel, end } = await programming();
  const adds = async (which: "all" | "only" | "", names: string[] = []) => {
    chooses(form(made, OWN), "Can connect to", which, names);
    await fill(made, OWN, { Name: "shell", Command: "bash" });
    return form(made, OWN).classed("trouble")[0]?.textContent ?? "";
  };
  assert.match(await adds(""), /^Can connect to is missing/);
  assert.match(await adds("only", [""]), /name at least one/);
  assert.deepEqual(kernel.asked("program.create"), []);
  assert.equal(await adds("all"), "");
  assert.deepEqual(kernel.asked("program.create"), [{ program: "shell", way: "terminal", command: "bash", folder: { scratch: {} }, environment: [], keys: [] }]);
  end();
});

test("a program is changed from how it is, and what was read of it goes back to the letter", async () => {
  const cases: Json[] = [
    { command: "bash", environment: [], keys: [], folder: { scratch: {} } },
    {
      command: " cyfr-claude-code claude ",
      environment: [{ name: "TZ", is: { text: " a, b " } }, { name: "PASSWORD", is: { credential: { entry: ENTRY, field: "the password" } } }, { name: "LANG", is: { text: ENTRY } }, { name: "DEBUG", is: { text: "" } }, { name: "NODE_ENV", is: { text: "a\r\nb\rc" } }, { name: "LC_ALL", is: { text: "two\nlines" } }],
      keys: [{ provider: "anthropic", entry: ENTRY, url: "https://gateway.example/v1" }],
      folder: { kept: { megabytes: 64 } },
      hosts: ["a.example", "b.example"],
    },
    { command: "cd work &&\r\n  make", environment: [], keys: [], folder: { scratch: {} } },
  ];
  let is: Json = {};
  const { made, kernel, end } = await programming(() => is);
  const opens = async () => {
    made.button("Change").click();
    await settle();
    return form(made, "Change shell");
  };
  for (is of cases) {
    await opens();
    await fill(made, "Change shell", {});
    assert.deepEqual(kernel.asked("program.update").at(-1), { program: "shell", seen: 7, ...is });
  }
  // What else is changed leaves the others as they were.
  is = cases[1] as Json;
  const changing = await opens();
  // A field of one line would lose the second.
  assert.equal(changing.tagged("textarea").at(-1)?.value, "two\nlines");
  chooses(changing, "Can connect to", "all");
  changing.tagged("fieldset").find((one) => one.tagged("legend")[0]?.textContent === "Environment variables")?.button("Remove").click();
  await fill(made, "Change shell", {});
  const { hosts: _, ...rest } = is;
  assert.deepEqual(kernel.asked("program.update").at(-1), { program: "shell", seen: 7, ...rest, environment: is.environment.slice(1) });
  end();
});

test("a provider's address is read without what was pasted around it, and a text to the letter", async () => {
  const { made, kernel, end } = await programming();
  kernel.answers["vault.list"] = vault(VAULT);
  const adding = await thinks(made, "cyfr-codex codex");
  await rowsOf(adding, "Environment variables", "Add a variable", [{ Variable: "TZ", Text: " UTC " }]);
  await rowsOf(adding, KEYS, "Add a key", [{ Provider: "OpenAI", "Its address": " https://gateway.example/v1 ", Credential: "“gateway”, may be sent to *.example" }, { Provider: "OpenAI", "Its address": " ", Credential: "“openai”, may be sent to api.openai.com" }]);
  await fill(made, OWN, { Name: "codex" });
  await turns();
  const [asked] = kernel.asked("program.create") as Json[];
  assert.deepEqual(asked?.environment, [{ name: "TZ", is: { text: " UTC " } }]);
  assert.deepEqual(asked?.keys.map(({ url }: Json) => url), ["https://gateway.example/v1", "https://api.openai.com/v1"]);
  end();
});

test("a program that can no longer be used says so, and is there to be removed", async () => {
  const unused = { program: "web", revision: 1, command: "run", folder: { scratch: {} }, environment: [], keys: [], hosts: [], sessions: [], ended: [] };
  // Nothing else there is can be changed.
  const { ground: on, kernel } = await ground({ "schedule.list": { schedules: { schedules: [] } }, "feed.list": { feeds: { feeds: [] } }, "program.list": { programs: { programs: [unused] } }, "program.delete": { deleted: { program: "web" } } });
  const view = programsPage(on);
  const made = await shown(view);
  assert.match(made.says, /Can no longer be used\. You can remove it\./);
  for (const act of ["Open terminal", "Change"]) assert.throws(() => made.button(act), act);
  await twice(made, "Remove this program");
  assert.deepEqual(kernel.asked("program.delete"), [{ program: "web", seen: 1 }]);
  view.end?.();
});

test("a program is removed as its row shows it, and one that took its name meanwhile is shown in its place", async () => {
  const one = { program: "web", way: "terminal", revision: 3, command: "run", folder: { scratch: {} }, environment: [], keys: [], sessions: [], ended: [] };
  let programs: Json[] = [one];
  const { ground: on, kernel } = await ground({
    "program.list": () => ({ programs: { programs } }),
    "program.delete": ({ program, seen }: Json) => {
      if (programs[0]?.revision !== seen) return refusal("program_changed", "The program was changed in the meantime. Look at it again.");
      programs = [];
      return { deleted: { program } };
    },
  });
  const view = programsPage(on);
  const made = await shown(view);
  // Another screen removes it and adds another by its name.
  programs = [{ ...one, revision: 5, command: "run another" }];
  await twice(made, "Remove this program");
  assert.deepEqual(kernel.asked("program.delete"), [{ program: "web", seen: 3 }]);
  assert.equal(made.classed("trouble")[0]?.textContent, "The program was changed in the meantime. Look at it again.");
  assert.match(made.says, /run another/);
  // Whoever has looked at that one removes it.
  await twice(made, "Remove this program");
  assert.deepEqual(kernel.asked("program.delete").at(-1), { program: "web", seen: 5 });
  assert.match(made.says, /No programs yet\./);
  view.end?.();
});

/** One of the programs that CYFR knows, as a person has it. */
const knownOne = (more: Json = {}): Json => ({ program: "claude-code", way: "brain", command: "cyfr-claude-code claude", revision: 3, folder: { kept: { megabytes: 5120 } }, environment: [], keys: [], sessions: [], ended: [], ...more });
/** What the row of a program says of how it stands, and its one button for what is next, where it has one. */
const standsIn = (on: Page, title: string) => {
  const row = rowOf(on, title);
  return [row.classed("pill")[0]?.textContent, row.classed("next-step")[0]?.tagged("button")[0]?.textContent, row.classed("row-says")[0]?.textContent ?? ""];
};
/** The page of `programs`, each asked how it stands as `status` says. */
async function standing(programs: Json[], status: unknown, more: Json = {}, administrator = false) {
  const { ground: on, kernel, gone } = await ground({ "athanor.get": athanor(administrator), "program.list": () => ({ programs: { programs } }), "program.status": status, ...more });
  const view = programsPage(on);
  return { on, made: await shown(view), kernel, gone, view };
}

test("a row says how its program stands by its own word, and has what is next as its one button", async () => {
  const ROWS: [is: Json, word: string, next?: string | undefined, says?: RegExp][] = [
    [{ is: "missing" }, "Not installed", "Install"],
    [{ is: "missing", installs: false }, "Not installed", undefined, /^It can’t be installed from here\. Remove it, then add it with Set up\.$/],
    [{ is: "blocked" }, "Can’t run", undefined, /^Under Programs, open Settings in its row and empty its folder, then install it again\.$/],
    [{ is: "outdated", version: "1.0.0" }, "Needs an update", "Update"],
    [{ is: "unknown" }, "Can’t tell its version", "Refresh"],
    [{ is: "available" }, "Not known yet", "Refresh"],
    [{ is: "available", account: { is: "signed_out" } }, "Needs sign-in", "Sign in"],
    [{ is: "available", account: { is: "signed_in" } }, "Ready"],
    [{ is: "available", account: { is: "signed_in", plan: "Max" } }, "Ready · Max"],
    [{ is: "available", account: { is: "key" } }, "Ready · your API key"],
    [{ is: "available", account: { is: "unknown" } }, "Sign-in unconfirmed", "Sign in"],
  ];
  for (const [is, word, next, says = /^$/] of ROWS) {
    const { made, kernel, view } = await standing([knownOne()], stood(is));
    const [said, button, why] = standsIn(made, "Claude Code");
    assert.deepEqual([said, button], [word, next], JSON.stringify(is));
    assert.match(why ?? "", says);
    // Its terminal opens only once it is there: one that is not installed would only say so and end.
    assert.equal(rowOf(made, "Claude Code").button("Open terminal").disabled, is.is === "missing", JSON.stringify(is));
    assert.deepEqual(kernel.asked("program.status"), [{ program: "claude-code" }]);
    view.end?.();
  }
  // One that was changed elsewhere since this page read it speaks for what it is now.
  const changed = await standing([knownOne()], stood({ is: "missing", revision: 4 }));
  assert.deepEqual(standsIn(changed.made, "Claude Code"), ["Not installed", "Install", ""]);
  changed.view.end?.();
  // One that did not answer says why, in its own words or its home's.
  for (const [answer, says] of [[{ unanswered: { program: "claude-code", why: "failed", says: "no such option" } }, "It said: “no such option”"], [refusal("program_no_room", "There is no room to run it just now.", "unavailable"), "There is no room to run it just now."]] as const) {
    const { made, view } = await standing([knownOne()], answer);
    assert.deepEqual(standsIn(made, "Claude Code"), ["No answer", "Refresh", says]);
    view.end?.();
  }
  // Its driver says why apart from that, and what helps is offered by it.
  for (const [why, word, next] of [["signed_out", "Needs sign-in", "Sign in"], ["missing", "Not installed", "Install"], ["outdated", "Needs an update", "Update"], ["blocked", "Can’t run", undefined]] as const) {
    const { made, view } = await standing([knownOne()], { unanswered: { program: "claude-code", why, says: "no" } });
    assert.deepEqual(standsIn(made, "Claude Code"), [word, next, "It said: “no”"], why);
    view.end?.();
  }
  // One whose models answer without a sign-in is ready where it cannot say that it has one.
  const free = await standing([knownOne({ program: "opencode", command: "cyfr-opencode ~/.opencode/bin/opencode" })], stood({ is: "available", account: { is: "unknown" } }));
  assert.deepEqual(standsIn(free.made, "OpenCode"), ["Ready", undefined, ""]);
  free.view.end?.();
});

test("the program that an Aqua uses is asked first, one at a time, and one whose sign-in is not confirmed leads to asking that Aqua", async () => {
  const waits: Json[] = [];
  const { on, made, kernel, gone, view } = await standing(
    [knownOne(), knownOne({ program: "openai-codex", command: "cyfr-codex codex" }), knownOne({ program: "antigravity", command: "cyfr-antigravity agy" })],
    ({ program }: Json) => new Promise((resolve) => waits.push({ program, says: (is: Json) => resolve(stood(is)({ program })) })),
    { "crew.inspect": { crew: { crew: { name: "ada", title: "Ada", revision: 1, retired: false, offered: false, release: { revision: 1 }, brain: { program: { name: "antigravity" } } } } } },
  );
  const turn = async (is: Json) => {
    waits.at(-1)?.says(is);
    for (let turn = 0; turn < 5; turn++) await settle();
  };
  assert.deepEqual(waits.map(({ program }) => program), ["antigravity"]);
  assert.deepEqual(["Claude Code", "OpenAI Codex", "Antigravity"].map((title) => standsIn(made, title)[0]), ["Checking…", "Checking…", "Checking…"]);
  await turn({ is: "available", account: { is: "unknown" } });
  assert.deepEqual(standsIn(made, "Antigravity"), ["Sign-in unconfirmed", "Ask Aqua", ""]);
  rowOf(made, "Antigravity").button("Ask Aqua").click();
  assert.deepEqual(gone, [{ page: "thread" }]);
  assert.deepEqual(waits.map(({ program }) => program), ["antigravity", "claude-code"]);
  await turn({ is: "available", account: { is: "signed_in" } });
  await turn({ is: "missing" });
  assert.deepEqual(["Claude Code", "OpenAI Codex"].map((title) => standsIn(made, title)[0]), ["Ready", "Not installed"]);
  view.end?.();
  // What they said is kept: whoever comes back to the page starts none of them.
  const again = programsPage(on);
  const back = await shown(again);
  assert.deepEqual([["Claude Code", "OpenAI Codex", "Antigravity"].map((title) => standsIn(back, title)[0]), kernel.asked("program.status").length], [["Ready", "Not installed", "Sign-in unconfirmed"], 3]);
  again.end?.();
});

test("one whose sign-in nobody can confirm is ready on every page once their Aqua answered by it, and no more as its terminal is opened", async () => {
  const antigravity = knownOne({ program: "antigravity", command: "cyfr-antigravity agy" });
  let answered: Json = { answered_at: 9_000_000_000_000 };
  const crew = () => ({ crew: { aqua: { text: "", tools: [], revision: 1, shipped: true, is: "tom" }, members: [member("tom", "Tom Hagen", { program: { name: "antigravity" } }, answered)] } });
  const more = { "crew.list": crew, "program.session": ({ act }: Json) => ((answered = {}), "open" in act ? { opened: { session: "s1", revision: 3 } } : { closed: act.close }) };
  const aqua = await aquaPage({ programs: [antigravity], is: { antigravity: { is: "available", account: { is: "unknown" } } }, brain: { program: { name: "antigravity" } }, more });
  // When it was is said nowhere: a clock that was set back says a time to come.
  assert.deepEqual([aqua.ready(), aqua.made.button("Ask Aqua").disabled, aqua.rows(), rowOf(aqua.crewPart(), "Tom Hagen").textContent], ["Ready", false, [["Tom Hagen", ["Aqua", "Ready"], "Antigravity · Opus", ["Change Tom Hagen’s avatar", "Change"]]], "Tom HagenAntigravity · OpusReadyChange"]);
  aqua.view.end?.();
  const { made, view } = await standing([antigravity], stood({ is: "available", account: { is: "unknown" } }), { "crew.inspect": { crew: { crew: { ...member("tom", "Tom Hagen", { program: { name: "antigravity" } }), offered: false, release: { revision: 1 } } } }, ...more });
  await turnsOf();
  const signs = () => rowOf(made, "Antigravity").classed("row-below")[0]?.tagged("button").map(({ textContent }) => textContent).find((says) => says.startsWith("Sign in"));
  assert.deepEqual([standsIn(made, "Antigravity"), signs()], [["Ready", undefined, ""], "Sign in again"]);
  made.button("Open terminal").click();
  await turnsOf();
  assert.deepEqual([standsIn(made, "Antigravity"), signs()], [["Sign-in unconfirmed", "Ask Aqua", ""], "Sign in"]);
  // Their Aqua answers again once it is closed, and they come back to the page.
  made.button("Close this terminal").click();
  await turnsOf();
  assert.equal(standsIn(made, "Antigravity")[0], "Sign-in unconfirmed");
  answered = { answered_at: 1 };
  comesToFront(false);
  comesToFront(true);
  await turnsOf();
  assert.deepEqual(standsIn(made, "Antigravity"), ["Ready", undefined, ""]);
  view.end?.();
});

test("an installation that goes on is the home's to say: whoever comes back finds it, begins no second one, and is told once it is done", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  let is: Json = { is: "installing", version: "2.1.357" };
  const { made, kernel, view } = await standing([knownOne()], (args: Json) => stood(is)(args));
  assert.deepEqual(standsIn(made, "Claude Code"), ["Installing…", undefined, ""]);
  const isOpenable = () => !rowOf(made, "Claude Code").button("Open terminal").disabled;
  assert.equal(isOpenable(), false);
  // It is asked about again and again, and shown as it goes on meanwhile.
  t.mock.timers.tick(3_000);
  assert.equal(standsIn(made, "Claude Code")[0], "Installing…");
  for (let turn = 0; turn < 5; turn++) await settle();
  assert.equal(kernel.asked("program.status").length, 2);
  is = { is: "available", version: "2.1.358", account: { is: "signed_out" } };
  t.mock.timers.tick(3_000);
  for (let turn = 0; turn < 5; turn++) await settle();
  assert.deepEqual([standsIn(made, "Claude Code"), isOpenable()], [["Needs sign-in", "Sign in", ""], true]);
  t.mock.timers.tick(60_000);
  await settle();
  assert.equal(kernel.asked("program.status").length, 3);
  // One that was begun elsewhere just before is no failure of this press: how it stands is asked.
  is = { is: "missing" };
  made.button("Refresh").click();
  for (let turn = 0; turn < 8; turn++) await settle();
  kernel.answers["program.install"] = refusal("program_being_installed", "It is being installed already.", "conflict");
  is = { is: "installing" };
  made.classed("next-step")[0]?.button("Install").click();
  for (let turn = 0; turn < 8; turn++) await settle();
  // What was pressed stays where it was, and takes no second press.
  assert.deepEqual([standsIn(made, "Claude Code"), made.classed("next-step")[0]?.button("Install").disabled], [["Installing…", "Install", ""], true]);
  view.end?.();
  await settle();
  // Nobody asks for a page that is left.
  const before = kernel.asked("program.status").length;
  t.mock.timers.tick(60_000);
  await settle();
  assert.equal(kernel.asked("program.status").length, before);
});

test("two programs that their maker calls alike are told apart by the names they have here", async () => {
  const { made, kernel, view } = await standing([knownOne(), knownOne({ program: "work" }), knownOne({ program: "opencode", command: "cyfr-opencode opencode" })], stood({ is: "available", account: { is: "signed_in" } }));
  for (const title of ["Claude Code (claude-code)", "Claude Code (work)", "OpenCode"]) assert.ok(rowOf(made, title), title);
  kernel.answers["program.session"] = { opened: { session: "s1", revision: 3 } };
  rowOf(made, "Claude Code (work)").button("Open terminal").click();
  for (let turn = 0; turn < 5; turn++) await settle();
  assert.match(made.classed("terminal")[0]?.textContent ?? "", /^Claude Code \(work\).*Your keys go to Claude Code \(work\)\./s);
  view.end?.();
});

test("where nothing runs programs the page says so once, at its top, and not in each row", async () => {
  const nowhere = refusal("locus_unavailable", "Nothing can run just now.", "unavailable");
  for (const [administrator, tells] of [[true, "run cyfr access status on the computer CYFR runs on"], [false, "tell an administrator"]] as const) {
    const { made, kernel, view } = await standing([knownOne(), knownOne({ program: "openai-codex", command: "cyfr-codex codex" })], nowhere, {}, administrator);
    const said = () => made.classed("handed").map(({ textContent }) => textContent).filter(Boolean);
    assert.deepEqual(said(), [`This CYFR can’t run programs right now. Try again in a few minutes. If that doesn’t help, ${tells}.`]);
    // The one that was asked spoke for the others, and no row says anything of itself.
    assert.equal(kernel.asked("program.status").length, 1);
    assert.deepEqual(["Claude Code", "OpenAI Codex"].map((title) => standsIn(made, title)), [[undefined, undefined, ""], [undefined, undefined, ""]]);
    kernel.answers["program.status"] = stood({ is: "available", account: { is: "signed_in" } });
    made.button("Refresh").click();
    for (let turn = 0; turn < 12; turn++) await settle();
    assert.deepEqual([said(), ["Claude Code", "OpenAI Codex"].map((title) => standsIn(made, title)[0])], [[], ["Ready", "Ready"]]);
    view.end?.();
  }
});

/** The window that stands over `on`, where one does, and what its two steps say: how each stands, in words, what stands in its way, and its button. */
const windowOn = (on: Page) => on.tagged("dialog")[0] as Page;
const stepsIn = (on: Page) => windowOn(on).classed("step").map((step) => [step.getAttribute("data-stands"), step.classed("quiet")[0]?.textContent, step.classed("row-trouble")[0]?.textContent, step.classed("acts")[0]?.tagged("button")[0]?.textContent]);
const turnsOf = async (count = 12) => { for (let turn = 0; turn < count; turn++) await settle(); };
/** The page of a person who has no program yet, whose home adds, installs and signs in as one does. */
async function setting(more: Json = {}, begins: Json[] = []) {
  const held: { programs: Json[]; is: Json } = { programs: begins, is: { is: "missing" } };
  const on = await standing([], (args: Json) => stood({ ...held.is, revision: 1 })(args), {
    "program.list": () => ({ programs: { programs: held.programs } }),
    "program.create": ({ program, command, folder }: Json) => {
      held.programs = [...held.programs, knownOne({ program, command, folder, revision: 1 })];
      return { created: { program, revision: 1 } };
    },
    "program.install": ({ program }: Json) => {
      held.is = { is: "available", version: "2.1.358", account: { is: "signed_out" } };
      return { done: { program, did: "installed", version: "2.1.358" } };
    },
    "program.session": ({ act }: Json) => ("open" in act ? { opened: { session: "s1", revision: 1 } } : { done: { session: "s1" } }),
    "crew.set": { set: { revision: 2 } },
    ...more,
  });
  const sets = async (title: string) => {
    on.made.tagged("button").find((one) => one.getAttribute("aria-label") === `Set up ${title}`)?.click();
    await turnsOf();
  };
  const press = async (label: string) => {
    windowOn(on.made).button(label).click();
    await turnsOf();
  };
  return { ...on, held, sets, press };
}

test("a program that CYFR knows is added, installed and signed in to in one window, and then the person's Aqua uses it", async () => {
  let set: (() => void) | undefined;
  // Nobody is in the crew, and whoever is added first is the Aqua by that.
  const crew: Json[] = [];
  const { made, kernel, gone, held, sets, press, view } = await setting({
    "crew.list": () => ({ crew: { aqua: { text: "You are Aqua.", tools: [], revision: 1, shipped: true, ...(crew[0] && { is: crew[0].name }) }, members: crew } }),
    "crew.inspect": ({ name }: Json) => {
      const one = crew.find((one) => one.name === name);
      return one ? { crew: { crew: { ...one, offered: false, release: { revision: 1 } } } } : refusal("crew_member_not_found", "Nobody in your crew has that name.", "not_found");
    },
    "crew.set": ({ name, title, brain }: Json) => (crew.push(member(name, title, brain)), { set: { revision: 1 } }),
    "crew.make_aqua": ({ name }: Json) => (name === crew[0]?.name ? { made: {} } : { changed: { is: crew[0]?.name } }),
  });
  await sets("Claude Code");
  assert.deepEqual([windowOn(made).open, windowOn(made).tagged("h2")[0]?.textContent], [true, "Set up Claude Code"]);
  assert.deepEqual(stepsIn(made), [["now", "", "", "Install"], ["later", "", "", undefined]]);
  // Its own terminal is no way yet: only what leads somewhere stands among the other ways.
  const ways = () => ((windowOn(made).tagged("footer")[0]?.tagged("p")[0]?.children ?? []) as Page[]).filter((one) => typeof one !== "string" && !one.hidden).map(({ textContent }) => textContent).join("");
  assert.equal(ways(), "Use an API key instead");
  // An install takes as long as it does, and is pressed once.
  const answer = kernel.answers["program.install"] as (args: Json) => Json;
  kernel.answers["program.install"] = (args: Json) => new Promise((done) => (set = () => done(answer(args))));
  await press("Install");
  assert.deepEqual(kernel.asked("program.create"), [{ program: "claude-code", way: "brain", command: "cyfr-claude-code claude", folder: { kept: { megabytes: 5120 } } }]);
  assert.deepEqual(kernel.asked("program.install"), [{ program: "claude-code", seen: 1 }]);
  assert.deepEqual([stepsIn(made)[0], windowOn(made).button("Install").disabled], [["now", "Installing…", "", "Install"], true]);
  // Its button takes no press now. The keyboard is at the step that goes on, and what comes next is after that.
  assert.equal(document.activeElement, windowOn(made).classed("step")[0] as unknown);
  set?.();
  await turnsOf();
  assert.deepEqual(stepsIn(made), [["done", "Version 2.1.358", "", undefined], ["now", "Needs sign-in", "", "Sign in"]]);

  // The program's own sign-in, at the revision that is there, in the place of the steps.
  await press("Sign in");
  assert.deepEqual(kernel.asked("program.session"), [{ program: "claude-code", act: { open: { columns: 80, rows: 24, sign_in: 1 } } }]);
  assert.deepEqual([windowOn(made).tagged("h2")[0]?.textContent, windowOn(made).classed("window-body").map(({ hidden }) => hidden)], ["Sign in to Claude Code", [true, false]]);
  assert.match(windowOn(made).textContent, /Your keys go to Claude Code\. Press Ctrl\+M to leave it\./);
  // It has the keyboard, and Escape is the program's then: the window is closed by it only once somebody left the terminal.
  const escapes = () => {
    let isKept = false;
    windowOn(made).dispatch("cancel", { preventDefault: () => void (isKept = true) });
    return isKept;
  };
  assert.equal(escapes(), true);
  windowOn(made).button("Close").focus();
  assert.equal(escapes(), false);
  (windowOn(made).tagged("textarea")[0] as Page).focus();
  // Once it is done the login ends by itself. How the program stands is asked of the program, and the steps are back.
  held.is = { is: "available", version: "2.1.358", account: { is: "signed_in", plan: "Max" } };
  kernel.says("program.output", { ended: {} }, 1);
  await turnsOf(20);
  assert.deepEqual([windowOn(made).classed("window-body").map(({ hidden }) => hidden), stepsIn(made)[1]], [[false, true], ["done", "Ready · Max", "", undefined]]);

  // The keyboard was in the terminal, which is gone: it is at what the window asks.
  assert.equal(document.activeElement, windowOn(made).button("Use it") as unknown);
  // It is offered to the Aqua: whoever uses it is added to the crew, called as the program is, once it is seen that nobody is known by that name.
  assert.equal(windowOn(made).classed("window-asks")[0]?.tagged("p")[0]?.textContent, "Use Claude Code for your Aqua?");
  await press("Use it");
  assert.deepEqual([kernel.asked("crew.inspect")[0], kernel.asked("crew.set"), kernel.asked("crew.make_aqua")], [{ name: "claude-code" }, [{ name: "claude-code", title: "Claude Code", seen: 0, text: "", brain: { program: { name: "claude-code" } } }], [{ name: "claude-code" }]]);
  // Who has the role by that press is said by name, in the words that Make Aqua has.
  // They were asked for no name, and are called as the program: where that is changed is said once, here.
  assert.equal(windowOn(made).classed("window-asks")[0]?.tagged("p")[0]?.textContent, "Claude Code is your Aqua from your next message. You can change that name under Settings → Your Aqua.");
  // Every page hears of the crew at that press: the line one writes into names who answers with nothing loaded anew.
  assert.equal(aquaCalled(), "Claude Code");
  assert.equal(document.activeElement, windowOn(made).button("Ask Aqua") as unknown);
  await press("Ask Aqua");
  assert.deepEqual([windowOn(made), gone], [undefined, [{ page: "thread" }]]);
  view.end?.();
});

test("the window may be closed at any time: a sign-in ends with it, a terminal and an install go on", async () => {
  const { made, kernel, held, sets, press, view } = await setting();
  await sets("Claude Code");
  let set: (() => void) | undefined;
  kernel.answers["program.install"] = ({ program }: Json) => new Promise((done) => (set = () => ((held.is = { is: "available", account: { is: "signed_out" } }), done({ done: { program, did: "installed" } }))));
  await press("Install");
  await press("Close, finish later");
  assert.deepEqual([windowOn(made), standsIn(made, "Claude Code")[0]], [undefined, "Installing…"]);
  // What opened it went as the program was added. Its person is at the program's row.
  assert.equal(document.activeElement, rowOf(made, "Claude Code").tagged("button")[0] as unknown);
  set?.();
  await turnsOf();
  assert.deepEqual(standsIn(made, "Claude Code"), ["Needs sign-in", "Sign in", ""]);
  // From its row the window opens on that very step.
  rowOf(made, "Claude Code").button("Sign in").click();
  await turnsOf();
  assert.equal(windowOn(made).tagged("h2")[0]?.textContent, "Sign in to Claude Code");
  windowOn(made).close();
  await turnsOf();
  assert.deepEqual(kernel.asked("program.session").map(({ act }: Json) => Object.keys(act)[0]), ["open", "close"]);
  // Its own terminal is its person's, and stays.
  rowOf(made, "Claude Code").button("Sign in").click();
  await turnsOf();
  await press("Close");
  assert.equal(windowOn(made).button("Use its own terminal").hidden, false);
  await press("Use its own terminal");
  await press("Back to the steps");
  assert.deepEqual(kernel.asked("program.session").map(({ act }: Json) => Object.keys(act)[0]), ["open", "close", "open", "close", "open"]);
  // It goes with its page.
  view.end?.();
  await turnsOf();
  assert.equal(windowOn(made), undefined);
});

test("a program that was added in another window since is the one that is set up, and nobody signs for a second", async () => {
  // It was there before the press, or is as the home takes it: the home refuses a second one of a name.
  for (const [isLate, is, step] of [[false, { is: "missing" }, "Needs sign-in"], [true, { is: "missing" }, "Needs sign-in"], [false, { is: "available", version: "2.1.358", account: { is: "signed_in" } }, "Ready"]] as const) {
    const { made, kernel, held, sets, press, view } = await setting();
    await sets("Claude Code");
    const other = knownOne({ revision: 1 });
    held.is = is;
    if (!isLate) held.programs = [other];
    kernel.answers["program.create"] = () => {
      held.programs = [other];
      return refusal("program_exists", "You have a program of this name already.");
    };
    await press("Install");
    assert.deepEqual([kernel.asked("program.create").length, stepsIn(made)[0]?.slice(0, 3), stepsIn(made)[1]?.[1]], [isLate ? 1 : 0, ["done", "Version 2.1.358", ""], step]);
    // One that is installed by then is left as it is.
    assert.equal(kernel.asked("program.install").length, is.is === "missing" ? 1 : 0);
    view.end?.();
  }
  // Where another use has the name by now, that is said, and the next press takes one that is free.
  const { made, kernel, held, sets, press, view } = await setting();
  await sets("Claude Code");
  const adds = kernel.answers["program.create"];
  kernel.answers["program.create"] = () => ((held.programs = [knownOne({ way: "terminal", command: "bash" })]), refusal("program_exists", "You have a program of this name already."));
  await press("Install");
  assert.deepEqual(stepsIn(made)[0], ["now", "", "You have a program of this name already.", "Install"]);
  kernel.answers["program.create"] = adds;
  await press("Install");
  assert.equal(kernel.asked("program.create").at(-1)?.program, "claude-code-2");
  assert.equal(stepsIn(made)[1]?.[1], "Needs sign-in");
  view.end?.();
});

test("what was added, changed or removed in another window is there once this one comes to the front, with whoever is at the page where they were", async () => {
  const { made, kernel, held, sets, view } = await setting();
  const front = async () => {
    comesToFront(false);
    comesToFront(true);
    await turnsOf();
  };
  const opener = () => made.tagged("button").find((one) => one.getAttribute("aria-label") === "Set up Antigravity") as Page;
  opener().focus();
  await front();
  assert.equal(document.activeElement, opener() as unknown);
  // The window that is open goes on with the one that is there by now.
  await sets("Claude Code");
  held.programs = [knownOne({ revision: 1 })];
  held.is = { is: "available", version: "2.1.358", account: { is: "signed_out" } };
  await front();
  assert.deepEqual(stepsIn(made).map((step) => step?.[1]), ["Version 2.1.358", "Needs sign-in"]);
  windowOn(made).close();
  await turnsOf();
  assert.deepEqual(standsIn(made, "Claude Code"), ["Needs sign-in", "Sign in", ""]);
  held.programs = [];
  await front();
  assert.deepEqual([standsIn(made, "Claude Code").slice(0, 2), made.tagged("button").some((one) => one.getAttribute("aria-label") === "Set up Claude Code")], [[undefined, undefined], true]);
  view.end?.();
  const read = kernel.asked("program.list").length;
  await front();
  assert.equal(kernel.asked("program.list").length, read, "a page that is left reads nothing");
});

test("nobody is asked to sign for a program where nothing runs programs, as far as the page knows that", async () => {
  const nowhere = refusal("locus_unavailable", "Nothing can run just now.", "unavailable");
  const { made, kernel, sets, press, view } = await setting({ "program.status": nowhere }, [knownOne({ program: "openai-codex", command: "cyfr-codex codex", revision: 1 })]);
  await sets("Claude Code");
  assert.deepEqual(stepsIn(made)[0], ["now", "", "This CYFR can’t run programs right now. Try again in a few minutes.", "Refresh"]);
  // One that is there says whether any runs.
  kernel.answers["program.status"] = stood({ is: "missing", revision: 1 });
  await press("Refresh");
  assert.deepEqual([stepsIn(made)[0], kernel.asked("program.create")], [["now", "", "", "Install"], []]);
  view.end?.();
});

test("what stands in the way of a step is said at that step, and one that cannot say whether it is signed in is asked by the Aqua", async () => {
  const own = knownOne({ program: "antigravity", way: "terminal", command: "bash" });
  const { made, kernel, gone, held, sets, press, view } = await setting({}, [own]);
  await sets("Antigravity");
  kernel.answers["program.create"] = refusal("programs_full", "You have 32 programs. Remove one first.");
  await press("Install");
  assert.deepEqual(stepsIn(made)[0], ["now", "", "You have 32 programs. Remove one first.", "Install"]);
  // Another program has its name: it is called by the next one that is free.
  kernel.answers["program.create"] = ({ program, command, folder }: Json) => ((held.programs = [own, knownOne({ program, command, folder, revision: 1 })]), { created: { program, revision: 1 } });
  kernel.answers["program.install"] = { not_done: { program: "antigravity-2", why: "failed", says: "no route" } };
  await press("Install");
  assert.equal(kernel.asked("program.create").at(-1)?.program, "antigravity-2");
  assert.deepEqual([stepsIn(made)[0]?.[1], stepsIn(made)[0]?.[3]], ["Not installed", "Install again"]);
  assert.match(stepsIn(made)[0]?.[2] ?? "", /It said: “no route”$/);
  kernel.answers["program.install"] = ({ program }: Json) => ((held.is = { is: "available", account: { is: "unknown" } }), { done: { program, did: "installed" } });
  await press("Install again");
  assert.deepEqual(stepsIn(made)[1], ["now", "Sign-in unconfirmed", "Antigravity can’t say whether it is signed in. Your Aqua’s first answer shows it.", "Sign in"]);
  assert.equal(windowOn(made).classed("window-asks")[0]?.hidden, false);
  await press("Use an API key instead");
  assert.deepEqual([windowOn(made), gone], [undefined, [{ page: "settings", section: "aqua", keys: true }]]);
  view.end?.();
});

test("an install that was not done offers what helps, by why it was not and not by the program's words", async () => {
  for (const [why, next] of [["failed", "Update"], ["signed_out", "Sign in"], ["unsupported", undefined]] as const) {
    const { made, kernel, view } = await standing([knownOne()], stood({ is: "outdated", updates: true, version: "1.0.0" }));
    kernel.answers["program.install"] = { not_done: { program: "claude-code", why, version: "1.0.0", says: "please log in" } };
    rowOf(made, "Claude Code").button("Update").click();
    await turnsOf();
    windowOn(made).close();
    await turnsOf();
    const [said, button, says] = standsIn(made, "Claude Code");
    // It stands as it did, and what came of the install is said beside that.
    assert.deepEqual([said, button], ["Needs an update", next], why);
    assert.match(says ?? "", /It said: “please log in”$/);
    view.end?.();
  }
});

test("an install that has to wait for who is at the program leaves it as it was, and says what for", async () => {
  for (const [is, word, next] of [[{ is: "available", account: { is: "signed_in" } }, "Ready", undefined], [{ is: "outdated", version: "1.0.0" }, "Needs an update", "Update"]] as const) {
    const { made, kernel, view } = await standing([knownOne()], stood(is));
    kernel.answers["program.install"] = refusal("program_in_use", "Its terminal is open. End it first.");
    rowOf(made, "Claude Code").tagged("button").filter(({ textContent }) => textContent === "Update").at(-1)?.click();
    await turnsOf();
    assert.deepEqual(standsIn(made, "Claude Code"), [word, next, "Its terminal is open. End it first."]);
    // It is asked once more, since nobody knows how it stands after that.
    assert.equal(kernel.asked("program.status").length, 2);
    // It is said until somebody asks anew.
    made.button("Refresh").click();
    await turnsOf();
    assert.deepEqual(standsIn(made, "Claude Code"), [word, next, ""]);
    view.end?.();
  }
});

test("an update that finds nothing newer says so in the program's row, and its window is about what is next", async () => {
  const programs = [knownOne(), knownOne({ program: "work" })];
  const { made, kernel, view } = await standing(programs, ({ program }: Json) => stood({ is: "available", version: "2.1.358", account: { is: "signed_out" } })({ program }));
  kernel.answers["program.install"] = ({ program }: Json) => ({ done: { program, did: "unchanged", version: "2.1.358" } });
  const row = rowOf(made, "Claude Code (work)");
  row.button("Settings").click();
  row.button("Update").click();
  await turnsOf();
  assert.deepEqual(standsIn(made, "Claude Code (work)"), ["Needs sign-in", "Sign in", "Claude Code (work) is up to date."]);
  assert.equal(standsIn(made, "Claude Code (claude-code)")[2], "");
  // Nothing of that stands in the way of the sign-in.
  kernel.answers["program.session"] = new Promise(() => {});
  row.tagged("button").find(({ textContent }) => textContent === "Sign in")?.click();
  await turnsOf();
  assert.deepEqual(stepsIn(made).map((step) => step?.[2]), ["", ""]);
  view.end?.();
});

test("a program’s row offers to sign in again only where somebody is signed in to it, and counts its sessions", async () => {
  const open = (count: number) => Array.from({ length: count }, (_, at) => ({ session: `s${at}`, way: "terminal", state: "open", opened_at: at + 1 }));
  for (const [account, signs] of [["signed_in", "Sign in again"], ["signed_out", "Sign in"], ["key", "Sign in"], ["unknown", "Sign in"], ["not_needed", "Sign in"]]) {
    const { made, view } = await standing([knownOne({ sessions: open(1) })], stood({ is: "available", account: { is: account } }));
    assert.deepEqual(rowOf(made, "Claude Code").classed("row-below")[0]?.tagged("button").map(({ textContent }) => textContent).filter((says) => says.startsWith("Sign in")), [signs], account);
    assert.match(rowOf(made, "Claude Code").textContent, /1 session open/);
    view.end?.();
  }
  const { made, view } = await standing([knownOne({ sessions: open(2) })], stood({ is: "missing" }));
  assert.match(rowOf(made, "Claude Code").textContent, /2 sessions open/);
  assert.equal(rowOf(made, "Claude Code").tagged("button").some(({ textContent }) => textContent === "Sign in again"), false);
  view.end?.();
});

test("a program whose models are free is ready without a sign-in, and its window says so", async () => {
  const { made, kernel, held, sets, press, view } = await setting();
  kernel.answers["program.install"] = ({ program }: Json) => ((held.is = { is: "available", version: "2.6.6", account: { is: "unknown" } }), { done: { program, did: "installed" } });
  await sets("OpenCode");
  await press("Install");
  const [, second] = windowOn(made).classed("step");
  assert.equal(second?.getAttribute("data-stands"), "later");
  assert.match(second?.textContent ?? "", /^2Sign inOptionalOpenCode’s free models need no sign-in\. Sign in to use a provider of your own\.Sign in$/);
  assert.equal(windowOn(made).classed("window-asks")[0]?.tagged("p")[0]?.textContent, "Use OpenCode for your Aqua?");
  assert.ok(windowOn(made).button("Done"));
  view.end?.();
});

/** One of the crew as the list has them. */
const member = (name: string, title: string, brain: Json, more: Json = {}): Json => ({ name, title, brain, text: "", tools: [], retired: false, revision: 1, ...more });
/**
 * The page of an Aqua over `programs` and `keys`. Whoever uses `brain` is the first of the crew, called Tom Hagen, and so the
 * Aqua: with none, and no `crew` beside, nobody is. What is named in `down` is refused for as long as it is.
 */
async function aquaPage({ programs = [], is = {}, brain, crew = [], keys = [], offered = [], more = {}, to }: { programs?: Json[]; is?: Record<string, Json>; brain?: Json; crew?: Json[]; keys?: Json[]; offered?: Json[]; more?: Json; to?: "keys" | "crew" } = {}) {
  const held = { keys, members: [...(brain ? [member("tom", "Tom Hagen", brain)] : []), ...crew], is: (brain ? "tom" : crew[0]?.name) as string | undefined, revision: 1 };
  const down = new Set<string>();
  const role = { text: "You are Aqua.", tools: [] };
  const answers: Record<string, (args: Json) => unknown> = {
    "program.list": () => ({ programs: { programs } }),
    "program.status": ({ program }: Json) => stood(is[program] ?? { is: "available", account: { is: "signed_in" } })({ program }),
    "program.models": ({ program }: Json) => ({ models: { program, revision: 3, models: [{ model: "opus", name: "Opus" }, { model: "sonnet", name: "Sonnet" }], default: "opus" } }),
    "crew.list": () => ({ crew: { aqua: { ...role, revision: held.revision, shipped: true, ...(held.is !== undefined && { is: held.is }) }, members: held.members } }),
    "crew.inspect": ({ name }: Json) => {
      const whole = { name, revision: held.revision, retired: false, offered: false };
      if (name === "aqua") return { crew: { crew: { ...whole, release: { revision: 1, ...role } } } };
      if (name === "rules") return { crew: { crew: { ...whole, release: { revision: 1, text: "Be kind." } } } };
      const one = held.members.find((one) => one.name === name);
      if (!one) return refusal("crew_member_not_found", "Nobody in your crew has that name.", "not_found");
      // What they may use is said of one for whom it was chosen.
      const { tools, ...rest } = one;
      return { crew: { crew: { ...rest, ...(tools.length > 0 && { tools }), offered: false, release: { revision: 1 } } } };
    },
    "crew.set": ({ name, title, brain, text, seen }: Json) => {
      if (name === "aqua" || name === "rules") return { set: { revision: ++held.revision } };
      const at = held.members.findIndex((one) => one.name === name);
      const was = held.members[at];
      if (seen !== (was?.revision ?? 0)) return { changed: { revision: was?.revision ?? 0 } };
      const now = member(name, title ?? was?.title ?? name, brain, { text: text ?? "", revision: seen + 1 });
      if (was) held.members[at] = now;
      else held.members.push(now);
      // The first that is added has the role by itself.
      held.is ??= name;
      return { set: { revision: now.revision } };
    },
    "crew.make_aqua": ({ name, was }: Json) => (name === held.is ? { made: {} } : was !== held.is ? { changed: { ...(held.is !== undefined && { is: held.is }) } } : ((held.is = name), { made: {} })),
    "entry.inspect": ({ entry: of }: Json) => ({ entry: { ...(reads("entry.inspect", { entry: of }) as Json).entry, described: { version: "2.1.0", digest: "", manifest: { needs: { api_key: { hosts: ["{base_url}"] } }, defaults: { base_url: of.endsWith("openai") ? "https://api.openai.com" : "https://openrouter.ai/api/v1" } } } } }),
    "vault.list": () => vault(held.keys)({}),
    "share.list": () => ({ shares: { more: false, yours: [], offered } }),
  };
  const { ground: on, kernel, gone } = await ground({ ...Object.fromEntries(Object.entries(answers).map(([op, answer]) => [op, (args: Json) => (down.has(op) ? refusal("busy", "Not now.", "unavailable") : answer(args))])), ...more });
  const view = settings(on, "aqua", to);
  const made = await shown(view);
  await turnsOf();
  const ready = () => made.all.find((one) => one.getAttribute("id") === "aqua-ready")?.textContent;
  const part = (id: string) => made.all.find((one) => one.getAttribute("id") === id) as Page;
  /** The part of the page that is the crew, and what each row of it says: who, the marks beside them, what they use, and the keys of the row by name. */
  const crewPart = () => made.tagged("section").find((one) => one.tagged("h2")[0]?.textContent === "Crew") as Page;
  const rows = () => crewPart().classed("row").map((row) => [row.tagged("strong")[0]?.textContent, [...row.classed("aqua-mark").map((mark) => mark.getAttribute("aria-label")), ...row.classed("pill").map(({ textContent }) => textContent)], row.classed("setting-meta")[0]?.tagged("div")[0]?.textContent, row.tagged("button").filter(({ hidden }) => !hidden).map((one) => one.textContent || one.getAttribute("title"))]);
  return { made, kernel, gone, view, held, down, ready, part, crewPart, rows };
}
/** What a person can choose between where it says what one of the crew uses, and which of that is chosen. */
const offeredTo = (made: Page) => made.classed("choice")[0]?.tagged("select")[0]?.tagged("option").map(({ textContent }) => textContent);
const chosenOf = (made: Page) => {
  const which = made.classed("choice")[0]?.tagged("select")[0];
  return which?.tagged("option").find(({ value }) => value === which.value)?.textContent;
};
/** Chooses what is called `title` in the choice within `on` of what somebody uses, and the `model` where one is named. */
async function choosesTo(on: Page, title: string, model?: string): Promise<void> {
  const choice = on.classed("choice")[0] as Page;
  const [which] = choice.tagged("select") as [Page];
  const option = which.tagged("option").find(({ textContent }) => textContent === title);
  assert.ok(option, `${title} among ${which.tagged("option").map(({ textContent }) => textContent).join(" | ")}`);
  which.value = option.value;
  which.dispatch("change");
  for (let turn = 0; turn < 4; turn++) await settle();
  if (model === undefined) return;
  const named = choice.tagged("label").find((held) => held.tagged("span")[0]?.textContent === "Model")?.tagged("select", "input").find(({ hidden }) => !hidden) as Page;
  named.value = model;
  named.dispatch("input");
}

test("the page of an Aqua that nobody is leads in two steps, and the second, which adds the first of the crew, waits until something is connected", async () => {
  const { made, ready, part, crewPart, view } = await aquaPage();
  assert.equal(ready(), "Not set up");
  const [connect, adds] = [part("aqua-connect"), part("aqua-crew")];
  assert.match(connect.textContent, /^1Connect a program or a keyOne is enough\./);
  assert.deepEqual(connect.classed("row").map((row) => [row.tagged("strong")[0]?.textContent, row.tagged("button")[0]?.textContent]), [["Claude Code", "Set up"], ["OpenAI Codex", "Set up"], ["Antigravity", "Set up"], ["OpenCode", "Set up"], ["Grok Build", "Set up"], ["OpenAI key", "Add key"], ["OpenRouter key", "Add key"]]);
  assert.match(adds.textContent, /^2Add your first crew memberThe first one is your Aqua\. You can add others later\./);
  // What adds one is in the second step, closed until there is something for them to use, and nothing is chosen for an Aqua anywhere.
  const add = form(made, "Add a crew member");
  assert.deepEqual([adds.getAttribute("data-stands"), adds.contains(add), add.open, offeredTo(add), made.classed("fold").length], ["later", true, false, ["Your own reagent"], 0]);
  assert.deepEqual([made.button("Ask Aqua").hidden, crewPart().hidden], [true, true]);
  view.end?.();
});

test("the first of the crew is added in one press, filled in with what is connected, and is the Aqua by that", async () => {
  const codex = knownOne({ program: "openai-codex", command: "cyfr-codex codex" });
  const { made, kernel, ready, part, rows, view, gone } = await aquaPage({
    programs: [knownOne(), codex, knownOne({ program: "antigravity", command: "cyfr-antigravity agy" })],
    // One that is not signed in is none, and one that cannot say is one only where it lists a model.
    is: { "openai-codex": { is: "available", account: { is: "signed_out" } }, antigravity: { is: "available", account: { is: "unknown" } } },
    more: { "program.models": ({ program }: Json) => (program === "antigravity" ? { unanswered: { program, why: "signed_out", says: "sign in first" } } : { models: { program, revision: 3, models: [{ model: "opus", name: "Opus" }, { model: "sonnet", name: "Sonnet" }], default: "opus" } }) },
  });
  const add = form(made, "Add a crew member");
  // Three fields, and the rest behind what is folded: their name as one gives one, what they use, and which model.
  assert.deepEqual([ready(), part("aqua-crew").getAttribute("data-stands"), add.open, add.tagged("input")[0]?.value, offeredTo(add), chosenOf(add)], ["Not set up", "now", true, "Claude Code", ["Claude Code", "Your own reagent"], "Claude Code"]);
  const folded = add.classed("advanced")[0] as Page;
  const isShown = (one: Page | undefined): boolean => !one || one === add || (!one.hidden && isShown(one.parentElement));
  assert.deepEqual([add.tagged("label").filter((one) => !folded.contains(one) && isShown(one)).map((one) => one.tagged("span")[0]?.textContent), folded.open], [["Name", "Uses", "Model"], false]);
  assert.deepEqual(add.classed("advanced")[0]?.tagged("small").map(({ textContent }) => textContent), ["If you leave this empty, only the rules for the whole crew apply.", "If you leave this empty, they can use CYFR’s default tools."]);
  // Asked for its models, it said what it could not say of itself.
  assert.deepEqual(standsIn(made, "Antigravity"), ["Needs sign-in", "Sign in", "It said: “sign in first”"]);
  const model = add.tagged("label").find((held) => held.tagged("span")[0]?.textContent === "Model")?.tagged("select")[0] as Page;
  assert.deepEqual(model.tagged("option").map(({ textContent }) => textContent), ["Its default model, Opus", "Opus", "Sonnet"]);
  await fill(made, "Add a crew member", { Model: "sonnet" });
  await turnsOf();
  // They are known by their name's letters, which nobody is shown.
  assert.deepEqual(kernel.asked("crew.set"), [{ name: "claude-code", title: "Claude Code", seen: 0, text: "", brain: { program: { name: "claude-code", model: "sonnet" } } }]);
  // Then the page is of the crew: who is the Aqua, what they use by its maker's names, and how that stands, in one line, with no key that makes them what they are.
  assert.deepEqual([ready(), made.classed("steps")[0]?.hidden, part("aqua-connect").tagged("h2")[0]?.textContent], ["Ready", true, "Crew"]);
  assert.deepEqual(rows(), [["Claude Code", ["Aqua", "Ready"], "Claude Code · Sonnet", ["Change Claude Code’s avatar", "Change"]]]);
  // The ways to connect another stand under the crew once, as words.
  const ways = part("aqua-connect").tagged("button").filter((one) => one.classList.contains("link"));
  assert.deepEqual(ways.map(({ textContent }) => textContent), ["Programs", "Credentials"]);
  for (const way of ways) way.click();
  made.button("Ask Aqua").click();
  assert.deepEqual(gone, [{ page: "settings", section: "programs" }, { page: "settings", section: "credentials" }, { page: "thread" }]);
  view.end?.();
});

test("the window of a program that was signed for opens, though its page comes to the front as it is read for that", async () => {
  // Both readings are answered, the one for the window first or last.
  for (const order of [[0, 1], [1, 0]]) {
    const reads: (() => void)[] = [];
    let isThere = false;
    const list = (programs: Json[]) => ({ programs: { programs } });
    const { made, view } = await aquaPage({ is: { "claude-code": { is: "missing" } }, more: { "program.list": () => (isThere ? new Promise((resolve) => reads.push(() => resolve(list([knownOne()])))) : list([])), "program.install": () => new Promise(() => {}) } });
    isThere = true;
    view.added?.("claude-code");
    comesToFront(false);
    comesToFront(true);
    assert.equal(reads.length, 2);
    for (const nth of order) {
      reads[nth]?.();
      await turnsOf();
    }
    assert.deepEqual([windowOn(made)?.tagged("h2")[0]?.textContent, stepsIn(made)[0]?.[1]], ["Set up Claude Code", "Installing…"], `${order}`);
    view.end?.();
  }
});

test("what a person filled in themselves goes back to their own form, with all of it, and what one press adds to the window", async () => {
  const own = { program: "claude-code", way: "brain", command: "cyfr-claude-code claude", environment: [], keys: [], folder: { kept: { megabytes: 64 } }, hosts: ["api.anthropic.com"] };
  const { ground: on, kernel } = await ground({ "program.list": { programs: { programs: [] } } }, { op: "program.create", args: own });
  const view = programsPage(on);
  const made = await shown(view);
  await opensAgain(made);
  await turnsOf();
  assert.deepEqual([windowOn(made), form(made, OWN).getAttribute("open")], [undefined, ""]);
  await fill(made, OWN, {});
  assert.deepEqual(kernel.asked("program.create"), [own]);
  view.end?.();
  for (const [programs, steps] of [[[], "Install"], [[knownOne()], "Sign in"]] as [Json[], string][]) {
    const one = { program: "claude-code", way: "brain", command: "cyfr-claude-code claude", folder: { kept: { megabytes: 5120 } } };
    const other = await ground({ "program.list": { programs: { programs } }, "program.status": stood({ is: "available", account: { is: "signed_out" } }) }, { op: "program.create", args: one });
    const back = programsPage(other.ground);
    const page = await shown(back);
    await opensAgain(page);
    await turnsOf();
    assert.ok(windowOn(page).button(steps), steps);
    // Nothing is installed or signed for by that alone.
    assert.deepEqual([other.kernel.asked("program.create"), other.kernel.asked("program.install")], [[], []]);
    back.end?.();
  }
});

test("the window is its page's: there is one at a time, none opens once the page was left, and nothing is read or asked for it then", async () => {
  for (const page of [programsPage, (on: Ground) => settings(on, "aqua")]) {
    const waits: (() => void)[] = [];
    let isLate = false;
    const list = { programs: { programs: [knownOne()] } };
    const { ground: on, kernel } = await ground({
      "program.list": () => (isLate ? new Promise((resolve) => waits.push(() => resolve(list))) : list),
      "program.status": stood({ is: "available", account: { is: "signed_out" } }),
      "program.session": ({ act }: Json) => ("open" in act ? { opened: { session: "s1", revision: 1 } } : { closed: act.close }),
    });
    const view = page(on);
    const made = await shown(view);
    await turnsOf();
    const windows = () => made.tagged("dialog").filter((one) => one.classList.contains("window")).length;
    const set = made.tagged("button").find((one) => one.getAttribute("aria-label") === "Set up Antigravity") as Page;
    set.click();
    rowOf(made, "Claude Code").button("Sign in").click();
    await turnsOf();
    assert.deepEqual([windows(), windowOn(made).tagged("h2")[0]?.textContent], [1, "Sign in to Claude Code"]);
    // It ends with its page: the sign-in too, which is not read on, and nobody is asked how the program stands.
    isLate = true;
    const before = kernel.calls.length;
    view.added?.("claude-code");
    view.end?.();
    await turnsOf();
    for (const answers of waits.splice(0)) answers();
    await turnsOf();
    assert.deepEqual([windows(), kernel.calls.slice(before).filter(([op]) => ["program.status", "program.session"].includes(op)).map(([op, args]) => [op, Object.keys(args.act ?? {})[0]])], [0, [["program.session", "close"]]]);
    assert.ok(kernel.calls.slice(before).filter(([op]) => op === "program.list").length <= 1);
  }
});

test("whoever ends a terminal, wherever that is, finds on the page how its program stands since, and it is asked once for that", async () => {
  const ENDS: Record<string, (made: Page, home: { sessions: Json[] }) => Promise<unknown>> = {
    "its row": (made) => twice(made, `End the one opened ${when(1)}`),
    "the page that watches it": async (made) => {
      made.button(WATCH).click();
      await turnsOf();
      made.button("Close this terminal").click();
    },
    "another window": async (_made, home) => {
      home.sessions = [];
      comesToFront(false);
      comesToFront(true);
    },
  };
  for (const [where, ends] of Object.entries(ENDS)) {
    const home = { sessions: [{ session: "s1", way: "terminal", state: "open", opened_at: 1 }] as Json[] };
    let is: Json = { is: "available", account: { is: "signed_in" } };
    const { made, kernel, view } = await standing([], (args: Json) => stood(is)(args), {
      "program.list": () => ({ programs: { programs: [knownOne({ sessions: home.sessions })] } }),
      "program.session": ({ act }: Json) => ((home.sessions = []), { closed: act.close }),
    });
    await turnsOf();
    assert.deepEqual([standsIn(made, "Claude Code")[0], kernel.asked("program.status").length], ["Ready", 1], where);
    rowOf(made, "Claude Code").button("Settings").click();
    // They signed out there.
    is = { is: "available", account: { is: "signed_out" } };
    await ends(made, home);
    await turnsOf();
    assert.deepEqual([standsIn(made, "Claude Code"), kernel.asked("program.status").length], [["Needs sign-in", "Sign in", ""], 2], where);
    view.end?.();
  }
  // The sign-in of the window is one too.
  const { made, kernel, held, press, view } = await setting({}, [knownOne({ revision: 1 })]);
  held.is = { is: "available", account: { is: "signed_out" } };
  made.button("Refresh").click();
  await turnsOf();
  rowOf(made, "Claude Code").button("Sign in").click();
  await turnsOf();
  const before = kernel.asked("program.status").length;
  held.is = { is: "available", account: { is: "signed_in" } };
  await press("Close");
  assert.deepEqual([stepsIn(made)[1]?.[1], kernel.asked("program.status").length], ["Ready", before + 1]);
  view.end?.();
});

test("that a program can’t say whether it is signed in is said once the home said that it answered nobody", async () => {
  for (const isAnswered of [true, false]) {
    // The crew is read at once as the page opens, and waited for from then on.
    const says: (() => void)[] = [];
    let isLate = false;
    const crew = { crew: { aqua: { text: "", tools: [], revision: 1, shipped: true, is: "tom" }, members: [member("tom", "Tom Hagen", { program: { name: "antigravity" } }, isAnswered ? { answered_at: 1 } : {})] } };
    const { made, kernel, held, sets, press, view } = await setting({ "crew.list": () => (isLate ? new Promise((resolve) => says.push(() => resolve(crew))) : crew) });
    kernel.answers["program.install"] = ({ program }: Json) => ((held.is = { is: "available", account: { is: "unknown" } }), { done: { program, did: "installed" } });
    await sets("Antigravity");
    isLate = true;
    await press("Install");
    assert.deepEqual(stepsIn(made)[1]?.slice(0, 3), ["now", "Checking…", ""]);
    for (const say of says.splice(0)) say();
    await turnsOf();
    assert.deepEqual(stepsIn(made)[1]?.slice(0, 3), isAnswered ? ["done", "Ready", ""] : ["now", "Sign-in unconfirmed", "Antigravity can’t say whether it is signed in. Your Aqua’s first answer shows it."]);
    view.end?.();
  }
});

test("nothing takes the keyboard from a terminal that stands open, and a sign-in is ended once however often that is pressed", async () => {
  let closes: (() => void) | undefined;
  const { made, kernel, press, sets, held, view } = await setting({ "program.session": ({ act }: Json) => ("open" in act ? { opened: { session: "s1", revision: 1 } } : new Promise((done) => (closes = () => done({ closed: act.close })))) });
  await sets("Claude Code");
  await press("Install");
  await press("Sign in");
  const field = windowOn(made).tagged("textarea")[0] as Page;
  assert.equal(document.activeElement, field as unknown);
  // A break of its stream takes the field for a while, as the page is told something of the program.
  field.disabled = true;
  Object.assign(document, { activeElement: document.body });
  held.is = { is: "available", account: { is: "signed_out" } };
  made.button("Refresh").click();
  await turnsOf();
  assert.equal(document.activeElement, document.body);
  const close = windowOn(made).button("Close");
  close.click();
  close.click();
  await turnsOf();
  assert.deepEqual([kernel.asked("program.session").filter(({ act }: Json) => "close" in act).length, close.disabled], [1, true]);
  closes?.();
  await turnsOf();
  assert.equal(windowOn(made).tagged("h2")[0]?.textContent, "Set up Claude Code");
  view.end?.();
});

test("a program that was removed elsewhere is set up no more, and one that was changed is signed in to as it is now", async () => {
  const gone = await setting({}, [knownOne()]);
  rowOf(gone.made, "Claude Code").button("Install").click();
  await turnsOf();
  gone.held.programs = [];
  gone.made.button("Refresh").click();
  await turnsOf();
  assert.equal(windowOn(gone.made), undefined);
  gone.view.end?.();
  const { made, kernel, held, view } = await setting({}, [knownOne()]);
  held.is = { is: "available", account: { is: "signed_out" } };
  made.button("Refresh").click();
  await turnsOf();
  held.programs = [knownOne({ revision: 9 })];
  kernel.answers["program.session"] = ({ act }: Json) => (act.open?.sign_in === 9 ? { opened: { session: "s1", revision: 9 } } : refusal("program_changed", "The program was changed in the meantime. Look at it again."));
  rowOf(made, "Claude Code").button("Sign in").click();
  await turnsOf();
  assert.deepEqual(kernel.asked("program.session").map(({ act }: Json) => act.open.sign_in), [knownOne().revision, 9]);
  assert.equal(windowOn(made).tagged("h2")[0]?.textContent, "Sign in to Claude Code");
  view.end?.();
});

test("how an Aqua is set up is never guessed: what could not be read says so, and what is known of it stands", async () => {
  for (const op of ["crew.inspect", "program.list"]) {
    const { made, down, ready, view } = await aquaPage({ programs: [knownOne()], brain: { program: { name: "claude-code" } } });
    assert.deepEqual([ready(), /How your Aqua is set up couldn’t be read/.test(made.textContent)], ["Ready", false], op);
    // What was known of it stands, and that it may be of before is said.
    down.add(op);
    comesToFront(false);
    comesToFront(true);
    await turnsOf();
    assert.deepEqual([ready(), made.button("Ask Aqua").disabled, /How your Aqua is set up couldn’t be read\./.test(made.textContent), made.classed("steps")[0]?.hidden], ["Ready", false, true, true], op);
    down.clear();
    made.button("Try again").click();
    await turnsOf();
    assert.deepEqual([ready(), /How your Aqua is set up couldn’t be read/.test(made.textContent)], ["Ready", false], op);
    view.end?.();
  }
  // Nothing was read yet: neither that somebody is the Aqua nor that nobody is, and nothing leads.
  const unread = await aquaPage({ programs: [knownOne()], brain: { program: { name: "claude-code" } }, more: { "crew.list": refusal("busy", "Not now.", "unavailable") } });
  assert.deepEqual([unread.ready(), unread.made.button("Ask Aqua").hidden, unread.made.classed("steps")[0]?.hidden], ["", true, true]);
  assert.match(unread.made.textContent, /How your Aqua is set up couldn’t be read\./);
  unread.view.end?.();
  // A key that could not be read is there still.
  const { kernel, ready, rows, view } = await aquaPage({ brain: { model: { reagent: "r:local.openai", model: "gpt-5.2" } }, keys: [stored(2, "openai", { hosts: ["api.openai.com"] })] });
  assert.deepEqual([ready(), rows()[0]?.[1]], ["Ready", ["Aqua", "Key added"]]);
  kernel.answers["vault.list"] = refusal("busy", "Not now.", "unavailable");
  comesToFront(false);
  comesToFront(true);
  await turnsOf();
  assert.deepEqual([ready(), rows()[0]?.[1]], ["Ready", ["Aqua", "Key added"]]);
  view.end?.();
});

test("the role and who has it are apart: what the Aqua is told has no name and uses nothing, and whoever of the crew is changed is changed by their own form", async () => {
  const { made, kernel, held, ready, rows, view } = await aquaPage({ programs: [knownOne()], brain: { program: { name: "claude-code" } }, crew: [member("ada", "Ada", { model: { reagent: "r:local.openai", model: "gpt-5.2" } })], keys: [stored(2, "openai", { hosts: ["api.openai.com"] })] });
  assert.deepEqual([ready(), rows()], ["Ready", [["Tom Hagen", ["Aqua", "Ready"], "Claude Code · Opus", ["Change Tom Hagen’s avatar", "Change"]], ["Ada", ["Key added"], "OpenAI · gpt-5.2", ["Change Ada’s avatar", "Make Aqua", "Change"]]]]);
  // The role's own row is apart from the crew, and its form has what it is told and may use alone.
  const own = rowOf(made, "Your Aqua");
  assert.match(own.textContent, /Instructions: CYFR’s default\. May use: CYFR’s default\./);
  own.button("Change").click();
  await turnsOf();
  const role = form(made, "Change your Aqua");
  assert.deepEqual([role.tagged("fieldset").map((one) => one.tagged("legend")[0]?.textContent), role.classed("choice").length], [["Instructions", "May use"], 0]);
  await fill(made, "Change your Aqua", {});
  await turnsOf();
  assert.deepEqual(kernel.asked("crew.set"), [{ name: "aqua", seen: 1, release: 1 }]);
  // Whoever is the Aqua is changed as one of the crew: their name, and what they use.
  rowOf(made, "Tom Hagen").button("Change").click();
  await turnsOf();
  const toms = form(made, "Change Tom Hagen");
  assert.deepEqual([toms.tagged("input")[0]?.value, chosenOf(toms)], ["Tom Hagen", "Claude Code"]);
  // They stay until another is the Aqua: nothing retires them, and a sentence says why.
  assert.deepEqual([toms.tagged("input").filter((one) => one.getAttribute("type") === "checkbox").length, /Make someone else your Aqua first\./.test(toms.textContent)], [0, true]);
  await fill(made, "Change Tom Hagen", { Name: "Tom", Model: "sonnet" });
  await turnsOf();
  assert.deepEqual(kernel.asked("crew.set").at(-1), { name: "tom", seen: 1, title: "Tom", text: "", brain: { program: { name: "claude-code", model: "sonnet" } } });
  assert.deepEqual([ready(), rows()[0]?.slice(0, 3)], ["Ready", ["Tom", ["Aqua", "Ready"], "Claude Code · Sonnet"]]);
  // The page is read anew as its person signed for something in the kernel's own form: a key that is gone shows in the row of who uses it, with the way to one.
  held.keys = [];
  view.anew?.();
  await turnsOf();
  assert.deepEqual(rows()[1], ["Ada", ["No key"], "OpenAI · gpt-5.2", ["Change Ada’s avatar", "Add key", "Make Aqua", "Change"]]);
  view.end?.();
});

test("one press gives the role to another of the crew and back, what is next about each stands in their row, and who is made it elsewhere meanwhile is not written over", async () => {
  const codex = knownOne({ program: "openai-codex", command: "cyfr-codex codex" });
  const is: Record<string, Json> = { "openai-codex": { is: "available", account: { is: "signed_out" } } };
  const { made, kernel, held, ready, rows, view } = await aquaPage({ programs: [knownOne(), codex], is, brain: { program: { name: "claude-code", model: "sonnet" } }, crew: [member("codex", "Codex", { program: { name: "openai-codex" } }, { text: "You write code." }), member("old", "Old", { program: { name: "claude-code" } }, { retired: true })] });
  const marks = () => rows().map(([title, pills, , keys]) => [title, pills, (keys as string[]).filter((key) => !/^Change/.test(key))]);
  // Whoever is the Aqua has no key for that, each other has one, and nobody who is retired.
  assert.deepEqual([ready(), marks()], ["Ready", [["Tom Hagen", ["Aqua", "Ready"], []], ["Codex", ["Needs sign-in"], ["Sign in", "Make Aqua"]], ["Old", ["Retired", "Ready"], []]]]);
  rowOf(made, "Codex").button("Make Aqua").click();
  await turnsOf();
  assert.deepEqual([kernel.asked("crew.make_aqua"), ready(), marks()], [[{ name: "codex", was: "tom" }], "Needs sign-in", [["Tom Hagen", ["Ready"], ["Make Aqua"]], ["Codex", ["Aqua", "Needs sign-in"], ["Sign in"]], ["Old", ["Retired", "Ready"], []]]]);
  // Codex has instructions of their own, which are not the Aqua's: that is said with who it is, since nothing else would.
  const said = () => made.classed("feedback").map(({ textContent }) => textContent).join("");
  assert.equal(said(), "Codex is your Aqua from your next message. When Codex answers as your Aqua, your Aqua’s instructions apply, not Codex’s own.");
  assert.equal(made.button("Ask Aqua").disabled, true);
  // And back, to one who has none of their own: nothing more is to be said.
  rowOf(made, "Tom Hagen").button("Make Aqua").click();
  await turnsOf();
  assert.equal(said(), "Tom Hagen is your Aqua from your next message.");
  assert.deepEqual([kernel.asked("crew.make_aqua").at(-1), ready(), marks()[0]], [{ name: "tom", was: "codex" }, "Ready", ["Tom Hagen", ["Aqua", "Ready"], []]]);
  // Another was made it in another window: nothing is done here, which is said, and the page shows who is.
  held.is = "old";
  rowOf(made, "Codex").button("Make Aqua").click();
  await turnsOf();
  assert.deepEqual([kernel.asked("crew.make_aqua").at(-1), held.is, marks()], [{ name: "codex", was: "tom" }, "old", [["Tom Hagen", ["Ready"], ["Make Aqua"]], ["Codex", ["Needs sign-in"], ["Sign in", "Make Aqua"]], ["Old", ["Aqua", "Retired", "Ready"], []]]]);
  assert.match(made.textContent, /Your Aqua was changed elsewhere just now, so nothing was done\./);
  view.end?.();
});

test("whoever says not now to a program is at what adds the first of the crew, which is filled in with it by then", async () => {
  const is: Record<string, Json> = { "claude-code": { is: "missing" } };
  const install = ({ program }: Json) => ((is[program] = { is: "available", account: { is: "signed_in" } }), { done: { program, did: "installed" } });
  const { made, view } = await aquaPage({ programs: [knownOne()], is, more: { "program.install": install } });
  rowOf(made, "Claude Code").button("Install").click();
  await turnsOf();
  windowOn(made).button("Not now").click();
  await turnsOf();
  // Its row has nothing more to press.
  const add = form(made, "Add a crew member");
  assert.deepEqual([windowOn(made), rowOf(made, "Claude Code").tagged("button").length, add.open, add.tagged("input")[0]?.value, offeredTo(add), chosenOf(add)], [undefined, 0, true, "Claude Code", ["Claude Code", "Your own reagent"], "Claude Code"]);
  const at = document.activeElement as unknown as Page;
  // The first step is done, and folded: the keyboard is in the first field of what is left.
  assert.deepEqual([at.tagName, add.contains(at)], ["input", true]);
  view.end?.();
});

test("a key that goes where a service is asked connects it, a shared one too, and one that is added is seen at once", async () => {
  const openai = stored(2, "openai", { hosts: ["api.openai.com"] });
  /** What adds the first of the crew, as it stands filled in: whether it is open, their name, what there is to use, what is chosen of that, and the model. */
  const filled = (made: Page) => {
    const add = form(made, "Add a crew member");
    return [add.open, add.tagged("input")[0]?.value, offeredTo(add), chosenOf(add), add.tagged("label").find((held) => held.tagged("span")[0]?.textContent === "Model")?.tagged("input")[0]?.value];
  };
  const own = await aquaPage({ keys: [openai] });
  // A key alone makes nobody the Aqua: the second step is filled in with it, called as its service is.
  assert.deepEqual([own.ready(), own.made.classed("steps")[0]?.hidden, own.part("aqua-connect").getAttribute("data-stands"), filled(own.made)], ["Not set up", false, "done", [true, "OpenAI", ["OpenAI key", "Your own reagent"], "OpenAI key", "gpt-5.2"]]);
  await fill(own.made, "Add a crew member", {});
  await turnsOf();
  assert.deepEqual([own.kernel.asked("crew.set"), own.ready(), own.rows()[0]?.slice(0, 3)], [[{ name: "openai", title: "OpenAI", seen: 0, text: "", brain: { model: { reagent: "r:local.openai", model: "gpt-5.2" } } }], "Ready", ["OpenAI", ["Aqua", "Key added"], "OpenAI · gpt-5.2"]]);
  own.view.end?.();
  const other = await aquaPage();
  other.made.tagged("button").find((one) => one.getAttribute("aria-label") === "Add a key for OpenRouter")?.click();
  other.held.keys = [stored(3, "router", { hosts: ["openrouter.ai"] })];
  await turnsOf();
  // The kernel is asked for its form by the service's name alone: what it fills in is its own to know.
  assert.deepEqual(other.kernel.hosted, [["secret_form", "openrouter"]]);
  assert.match(rowOf(other.made, "OpenRouter key").textContent, /Key added/);
  assert.deepEqual([other.ready(), filled(other.made)], ["Not set up", [true, "OpenRouter", ["OpenRouter key", "Your own reagent"], "OpenRouter key", "openai/gpt-5.2"]]);
  await fill(other.made, "Add a crew member", {});
  await turnsOf();
  assert.deepEqual(other.kernel.asked("crew.set").at(-1)?.brain, { model: { reagent: "r:local.openrouter", model: "openai/gpt-5.2" } });
  assert.equal(other.ready(), "Ready");
  other.view.end?.();
  // One that is shared with them is the first row, and used in one press: that adds whoever uses it, called as its service is.
  const lent = await aquaPage({ offered: [{ share: fixtureId("shr", 1), name: "Studio", kind: "api_key", hosts: ["api.openai.com"], owner: OTHER_PERSON }] });
  const [first] = lent.part("aqua-connect").classed("row") as [Page];
  assert.deepEqual([lent.ready(), first.textContent], ["Not set up", "OpenAI keyShared with you@bob shares it with youUse the key shared with you"]);
  first.button("Use the key shared with you").click();
  await turnsOf();
  assert.deepEqual([lent.kernel.asked("crew.set"), lent.kernel.asked("crew.make_aqua")], [[{ name: "openai", title: "OpenAI", seen: 0, text: "", brain: { model: { reagent: "r:local.openai", model: "gpt-5.2" } } }], [{ name: "openai" }]]);
  assert.deepEqual([lent.ready(), lent.made.classed("steps")[0]?.hidden, lent.rows()], ["Ready", true, [["OpenAI", ["Aqua", "Shared with you"], "OpenAI · gpt-5.2", ["Change OpenAI’s avatar", "Change"]]]]);
  lent.view.end?.();
  // One that is shared for an address of its own is named in the first step, with who shares it and how it is used.
  const apart = await aquaPage({ offered: [{ share: fixtureId("shr", 2), name: "Studio’s model", kind: "api_key", hosts: ["models.studio.test"], owner: OTHER_PERSON }] });
  const studio = rowOf(apart.part("aqua-connect"), "“Studio’s model”");
  assert.deepEqual([apart.ready(), studio.classed("pill")[0]?.textContent, studio.classed("row-says")[0]?.textContent, /An API key for the host models\.studio\.test/.test(studio.textContent)], ["Not set up", "Shared with you", "@bob shares it with you. To use it, set its address in the defaults of r:local.openai under Entries.", true]);
  assert.deepEqual([filled(apart.made)[0], offeredTo(apart.made)], [false, ["Your own reagent"]]);
  apart.view.end?.();
});

test("an Aqua whose program does not answer now says why in a word, and stays set up", async () => {
  const brain = { program: { name: "claude-code" } };
  for (const [is, word, canAsk] of [
    [{ is: "available", account: { is: "signed_out" } }, "Needs sign-in", false],
    [{ is: "outdated" }, "Needs an update", false],
    // Whether it is signed in only its answer shows.
    [{ is: "available", account: { is: "unknown" } }, "Sign-in unconfirmed", true],
  ] as [Json, string, boolean][]) {
    const on = await aquaPage({ programs: [knownOne()], is: { "claude-code": is }, brain });
    assert.deepEqual([on.ready(), on.made.button("Ask Aqua").disabled, on.made.classed("steps")[0]?.hidden], [word, !canAsk, true]);
    on.view.end?.();
  }
  // One that is gone answers for nobody, which is said of whoever uses it: they are the Aqua still.
  const gone = await aquaPage({ brain });
  assert.deepEqual([gone.ready(), gone.made.button("Ask Aqua").disabled, gone.made.classed("steps")[0]?.hidden, gone.rows()[0]?.slice(0, 3)], ["Program removed", true, true, ["Tom Hagen", ["Aqua", "Program removed"], "claude-code · its default model"]]);
  gone.view.end?.();
  const away = await aquaPage({ programs: [knownOne()], brain, more: { "program.status": refusal("locus_unavailable", "Nothing can run just now.", "unavailable") } });
  assert.equal(away.ready(), "Not ready");
  assert.match(away.made.textContent, /This CYFR can’t run programs right now\./);
  away.view.end?.();
});

test("a key that seems to be meant for a service and is for another host says so in the row of that service", async () => {
  const says = (made: Page, title: string) => rowOf(made, title).classed("row-says")[0]?.textContent;
  for (const [keys, openai, openrouter] of [
    // By its domain, or by what it is called.
    [[["work", "openai.com"]], "Your key “work” is for openai.com, not api.openai.com.", undefined],
    [[["My OpenAI key", "gateway.example", "models.example"]], "Your key “My OpenAI key” is for gateway.example and models.example, not api.openai.com.", undefined],
    [[["a", "openai.com"], ["b", "platform.openai.com"], ["c", "api.openrouter.ai"]], "Your key “a” is for openai.com, not api.openai.com. Your key “b” is for platform.openai.com, not api.openai.com.", "Your key “c” is for api.openrouter.ai, not openrouter.ai."],
    // One that goes to another service is meant for that, and any other is for something else.
    [[["OpenAI by OpenRouter", "openrouter.ai"], ["github", "api.github.com"]], undefined, undefined],
    // Where one fits there is nothing to say.
    [[["work", "openai.com"], ["right", "api.openai.com"]], undefined, undefined],
  ] as [string[][], string | undefined, string | undefined][]) {
    const { made, view } = await aquaPage({ keys: keys.map(([name, ...hosts], nth) => stored(nth + 2, name as string, { hosts })) });
    assert.deepEqual([says(made, "OpenAI key"), says(made, "OpenRouter key")], [openai, openrouter], JSON.stringify(keys));
    view.end?.();
  }
});

test("whoever wants a key instead of a program is brought to where one is added: in its row while the page leads, and at the way to the credentials once the Aqua is set up", async () => {
  const leading = await aquaPage({ to: "keys", programs: [knownOne()] });
  await turnsOf();
  assert.equal((document.activeElement as unknown as Page).getAttribute("aria-label"), "Add a key for OpenAI");
  leading.view.end?.();
  const { view } = await aquaPage({ to: "keys", programs: [knownOne()], brain: { program: { name: "claude-code" } } });
  await turnsOf();
  assert.equal((document.activeElement as unknown as Page).textContent, "Credentials");
  view.end?.();
});

test("a program for thinking is installed from its row, and what came of it is said", async () => {
  const { made, kernel, end } = await programming(undefined, { kept: { megabytes: 64 } });
  kernel.answers["program.status"] = stood({ is: "missing" });
  const refresh = async () => {
    made.button("Refresh").click();
    for (let turn = 0; turn < 8; turn++) await settle();
  };
  await refresh();
  const install = async (answer: unknown) => {
    kernel.answers["program.install"] = answer;
    (made.classed("next-step")[0] as Page).tagged("button")[0]?.click();
    for (let turn = 0; turn < 8; turn++) await settle();
    return made.classed("row-says")[0]?.textContent;
  };
  assert.match((await install({ not_done: { program: "shell", why: "failed", says: "Failed to fetch package information" } })) ?? "", /^The install or update failed\. Check that it can connect to its maker’s hosts .* then try again\. It said: “Failed to fetch package information”$/);
  assert.deepEqual(kernel.asked("program.install"), [{ program: "shell", seen: 3 }]);
  assert.deepEqual([standsIn(made, "shell")[0], standsIn(made, "shell")[1]], ["Not installed", "Install again"]);
  // Its last word ends no sentence of the page's, and is said whole.
  const ends = await install({ not_done: { program: "shell", why: "failed", says: ENDS } });
  assert.ok(ends?.endsWith(` It said: ${SAID}`), ends);
  const long = "no room left on the disk; ".repeat(39).trim();
  assert.ok((await install({ not_done: { program: "shell", why: "failed", says: long } }))?.endsWith(` It said: “${long}”`));
  // Once it is done the program says by itself how it stands.
  kernel.answers["program.status"] = stood({ is: "available", version: "1.3.0", account: { is: "signed_out" } });
  assert.equal(await install({ done: { program: "shell", did: "installed", version: "1.3.0" } }), "");
  assert.deepEqual(standsIn(made, "shell"), ["Needs sign-in", "Sign in", ""]);
  assert.match(rowOf(made, "shell").textContent, /Version 1\.3\.0/);
  // It is signed in to by its maker's own way, and has a terminal beside that.
  kernel.answers["program.session"] = { opened: { session: "s1" } };
  for (const label of ["Sign in", "Open terminal"]) {
    made.button(label).click();
    for (let turn = 0; turn < 5; turn++) await settle();
  }
  assert.deepEqual(kernel.asked("program.session").map(({ act }: Json) => act.open), [{ columns: 80, rows: 24, sign_in: 3 }, { columns: 80, rows: 24 }]);
  end();
});

test("a program for thinking that keeps no folder is not installed, and says why", async () => {
  const { made, end } = await programming();
  for (const label of ["Install", "Update", "Sign in"]) assert.throws(() => made.button(label));
  assert.deepEqual(standsIn(made, "shell"), ["Keeps no folder", undefined, "Nothing can be installed and no sign-in is kept. Give it a folder under Programs: open Settings in its row, then press Change."]);
  assert.ok(made.button("Open terminal"));
  end();
});

const [FOLDER, ANOTHER] = ["fld_00112233445566778899aabbccddeeff", "fld_0123456789abcdef0123456789abcdef"];
test("the folder a program keeps is looked at and emptied from its row", async () => {
  const program = (name: string, folder: object) => ({ program: name, way: "terminal", command: "bash", revision: 1, folder, environment: [], keys: [], sessions: [], ended: [] });
  const { ground: on, kernel } = await ground({ "program.list": { programs: { programs: [program("bare", { scratch: {} }), program("shell", { kept: { megabytes: 64 } })] } }, "program.folder": { folder: { program: "shell", folder: FOLDER, megabytes: 64, bytes: 66_000_000 } }, "program.empty": { emptied: { program: "shell" } } });
  const view = programsPage(on);
  const made = await shown(view);
  assert.equal(made.tagged("button").filter((it) => it.textContent === "Its folder").length, 1);
  const panel = () => made.classed("terminal")[0]?.tagged("p")[0]?.textContent;
  made.button("Its folder").click();
  await settle();
  assert.equal(panel(), "It keeps up to 64 megabytes. It holds 62.9 of them.");
  kernel.answers["program.folder"] = { folder: { program: "shell", folder: ANOTHER, megabytes: 64, bytes: 2 ** 20 } };
  await twice(made, "Empty its folder");
  await settle();
  assert.deepEqual(kernel.asked("program.empty"), [{ program: "shell", seen: FOLDER }]);
  // What is in the next one is said of that.
  assert.equal(panel(), "What was in it is gone. It keeps up to 64 megabytes. It holds 1 of them.");
  kernel.answers["program.folder"] = { folder: { program: "shell", folder: ANOTHER, megabytes: 64 } };
  made.button("Its folder").click();
  await settle();
  assert.match(panel() ?? "", /is measured only while the program runs\.$/);
  // Something is never said to be nothing.
  for (const [bytes, says] of [[0, "0"], [1, "less than 0.1"], [4096, "less than 0.1"], [104_857, "less than 0.1"], [104_858, "0.1"]] as const) {
    kernel.answers["program.folder"] = { folder: { program: "shell", folder: ANOTHER, megabytes: 64, bytes } };
    made.button("Its folder").click();
    await settle();
    assert.equal(panel(), `It keeps up to 64 megabytes. It holds ${says} of them.`);
  }
  view.end?.();
});

test("a folder that is emptied late takes no terminal that is typed at meanwhile", async () => {
  const program = (name: string, more: Json = {}) => ({ program: name, way: "terminal", command: "bash", revision: 1, folder: { kept: { megabytes: 64 } }, environment: [], keys: [], sessions: [], ended: [], ...more });
  const programs = [program("shell"), program("other", { sessions: [{ session: "s9", way: "terminal", state: "open", opened_at: 1 }] })];
  let empties = () => {};
  const { ground: on, kernel } = await ground({
    "program.list": { programs: { programs } },
    "program.folder": { folder: { program: "shell", folder: FOLDER, megabytes: 64 } },
    "program.empty": () => new Promise((resolve) => void (empties = () => resolve({ emptied: { program: "shell" } }))),
  });
  const view = programsPage(on);
  const made = await shown(view);
  const below = () => made.classed("terminal")[0] as Page;
  const asks = async () => {
    made.button("Its folder").click();
    await settle();
    await twice(made, "Empty its folder");
  };
  await asks();
  made.button(WATCH).click();
  const field = below().tagged("textarea")[0];
  empties();
  await settle();
  assert.equal(below().tagged("textarea")[0], field);
  assert.ok(kernel.reading.has("program.output"));
  // Closed meanwhile, it stays so.
  await asks();
  made.classed("terminal")[0]?.button("Close").click();
  const looked = kernel.asked("program.folder").length;
  empties();
  await settle();
  assert.deepEqual([below().tagged("h3"), kernel.asked("program.folder").length], [[], looked]);
  view.end?.();
});

test("a folder that is emptied says so where it is shown, also after a terminal that was refused", async () => {
  const shell = { program: "shell", way: "terminal", command: "bash", revision: 1, folder: { kept: { megabytes: 64 } }, environment: [], keys: [], sessions: [], ended: [] };
  for (const [reason, holds] of [["program_folder_full", {}], ["program_no_room", { bytes: 7 * 2 ** 20 }]] as const) {
    const { ground: on, kernel } = await ground({
      "program.list": { programs: { programs: [shell] } },
      "program.folder": { folder: { program: "shell", folder: FOLDER, megabytes: 64, ...holds } },
      "program.session": refusal(reason, "It can’t run now."),
      "program.empty": { emptied: { program: "shell" } },
    });
    const view = programsPage(on);
    const made = await shown(view);
    const panel = () => made.classed("terminal")[0]?.tagged("p")[0]?.textContent;
    made.button("Its folder").click();
    await settle();
    made.button("Open terminal").click();
    await settle();
    // Nothing that is still to come of the folder that was: it is gone at once, and its button with it.
    let looks = (_: unknown) => {};
    kernel.answers["program.folder"] = () => new Promise((resolve) => void (looks = resolve));
    await twice(made, "Empty its folder");
    assert.equal(panel(), "What was in it is gone.");
    assert.throws(() => made.button("Empty its folder"));
    looks({ folder: { program: "shell", folder: ANOTHER, megabytes: 64, bytes: 2 ** 20 } });
    await settle();
    assert.equal(panel(), "What was in it is gone. It keeps up to 64 megabytes. It holds 1 of them.");
    await twice(made, "Empty its folder");
    assert.deepEqual(kernel.asked("program.empty").map(({ seen }) => seen), [FOLDER, ANOTHER]);
    looks({ folder: { program: "shell", folder: FOLDER, megabytes: 64, bytes: 3 * 2 ** 20 } });
    await settle();
    // Asked for once more while it is emptied, it is another panel, and that one says so.
    let empties = () => {};
    kernel.answers["program.empty"] = () => new Promise((resolve) => void (empties = () => resolve({ emptied: { program: "shell" } })));
    await twice(made, "Empty its folder");
    made.button("Its folder").click();
    looks({ folder: { program: "shell", folder: FOLDER, megabytes: 64, bytes: 3 * 2 ** 20 } });
    await settle();
    assert.equal(panel(), "It keeps up to 64 megabytes. It holds 3 of them.");
    empties();
    await settle();
    assert.equal(panel(), "What was in it is gone.");
    // Closed while it is looked at, it stays so.
    made.classed("terminal")[0]?.button("Close").click();
    looks({ folder: { program: "shell", folder: FOLDER, megabytes: 64 } });
    await settle();
    assert.equal(panel(), undefined);
    view.end?.();
  }
});

test("of several readings of a folder the last one is what is said of it, whoever asked for it", async () => {
  const program = (name: string) => ({ program: name, way: "terminal", command: "bash", revision: 1, folder: { kept: { megabytes: 64 } }, environment: [], keys: [], sessions: [], ended: [] });
  const looks: { program: string; answers(folder: string, megabytes: number): Promise<void> }[] = [];
  let empties = async () => {};
  const { ground: on } = await ground({
    "program.list": { programs: { programs: [program("shell"), program("other")] } },
    "program.folder": ({ program }: Json) => new Promise((resolve) => void looks.push({ program, answers: async (folder, holds) => (resolve({ folder: { program, folder, megabytes: 64, bytes: holds * 2 ** 20 } }), settle()) })),
    "program.empty": () => new Promise((resolve) => void (empties = async () => (resolve({ emptied: { program: "shell" } }), settle()))),
  });
  const view = programsPage(on);
  const made = await shown(view);
  const below = () => made.classed("terminal")[0] as Page;
  const says = () => [below().tagged("h3")[0]?.textContent, below().tagged("p")[0]?.textContent];
  const look = (nth: number) => made.tagged("button").filter(({ textContent }) => textContent === "Its folder")[nth]?.click();
  const last = () => looks.at(-1) as (typeof looks)[number];
  const emptied = ["The folder of shell", "What was in it is gone. It keeps up to 64 megabytes. It holds 1 of them."];
  look(0);
  await last().answers(FOLDER, 7);

  // Looked at once more before it is emptied, and answered after.
  look(0);
  const before = last();
  await twice(made, "Empty its folder");
  await empties();
  await last().answers(ANOTHER, 1);
  await before.answers(FOLDER, 7);
  assert.deepEqual(says(), emptied);

  // Closed and asked for again while it is emptied: what is shown then is of the next one as well.
  await twice(made, "Empty its folder");
  below().button("Close").click();
  look(0);
  const again = last();
  await empties();
  await again.answers(ANOTHER, 7);
  assert.deepEqual(says(), [undefined, undefined]);
  await last().answers(FOLDER, 1);
  assert.deepEqual(says(), emptied);

  // Another program's is asked for meanwhile: what is shown until that comes says that it was emptied, and does not come back after.
  await twice(made, "Empty its folder");
  look(1);
  const other = last();
  await empties();
  assert.deepEqual(says(), ["The folder of shell", "What was in it is gone."]);
  assert.throws(() => below().button("Empty its folder"));
  await other.answers(ANOTHER, 3);
  await last().answers(FOLDER, 1);
  assert.deepEqual(says(), ["The folder of other", "It keeps up to 64 megabytes. It holds 3 of them."]);
  assert.deepEqual(looks.map((it) => it.program), ["shell", "shell", "shell", "shell", "shell", "other", "shell"]);
  view.end?.();
});

test("what runs of a program is ended from its row, at a terminal too without anybody watching it, and what a tool said as it crashed is shown", async () => {
  const program = { program: "tools", way: "mcp", command: "serve", revision: 1, folder: { scratch: {} }, environment: [], keys: [], sessions: [{ session: "s1", way: "mcp", state: "open", opened_at: 1 }, { session: "s2", way: "terminal", state: "open", opened_at: 1 }], ended: [{ session: "s0", opened_at: 1, reason: "It ended with status 1." }] };
  const { ground: on, kernel } = await ground({ "program.list": { programs: { programs: [program] } }, "program.session": { closed: { session: "s1" } }, "program.errors": { said: { program: "tools", at: 1, text: "boom: no such file" } } });
  const view = programsPage(on);
  const made = await shown(view);
  await twice(made, `End the one opened ${when(1)} (1 of 2)`);
  await twice(made, `End the one opened ${when(1)} (2 of 2)`);
  assert.deepEqual(kernel.asked("program.session"), ["s1", "s2"].map((session) => ({ program: "tools", act: { close: { session } } })));
  assert.equal(kernel.reading.has("program.output"), false);
  assert.ok(made.button(`${WATCH} (2 of 2)`));
  assert.throws(() => made.button(`${WATCH} (1 of 2)`));
  made.button("Its last errors").click();
  await settle();
  assert.equal(made.classed("terminal")[0]?.tagged("pre")[0]?.textContent, "boom: no such file");
  // What cannot be closed says so beside its button.
  kernel.answers["program.session"] = refusal("session_ended", "The program ended.");
  made.button(`${WATCH} (2 of 2)`).click();
  made.button("Close this terminal").click();
  await settle();
  assert.equal(made.classed("terminal")[0]?.classed("trouble")[0]?.textContent, "The program ended.");
  view.end?.();
});

test("whoever ends a session in its program's row is at the next key there, and stays where they turned to since", async () => {
  const sessions = [1, 2].map((nth) => ({ session: `s${nth}`, way: "terminal", state: "open", opened_at: nth * 86_400_000 }));
  const program = (left: Json[]) => ({ program: "shell", way: "terminal", command: "sh", revision: 1, folder: { kept: { megabytes: 64 } }, environment: [], keys: [], sessions: left, ended: [] });
  for (const isElsewhere of [false, true]) {
    let left = sessions;
    const { ground: on } = await ground({ "program.list": () => ({ programs: { programs: [program(left)] } }), "program.session": ({ act }: Json) => ((left = left.filter(({ session }) => session !== act.close.session)), { closed: act.close }) });
    const view = programsPage(on);
    const made = await shown(view);
    rowOf(made, "shell").button("Settings").click();
    const at = () => (document.activeElement as unknown as Page | null)?.textContent;
    const ends = `End the one opened ${when(86_400_000)}`;
    made.button(ends).click();
    made.button(ends).click();
    const other = made.tagged("summary")[0] as Page;
    if (isElsewhere) other.focus();
    await settle();
    assert.throws(() => made.button(ends));
    assert.equal(at(), isElsewhere ? other.textContent : `Watch the one opened ${when(2 * 86_400_000)}`);
    if (!isElsewhere) {
      await twice(made, `End the one opened ${when(2 * 86_400_000)}`);
      assert.equal(at(), "Its folder");
    }
    view.end?.();
  }
});

test("whoever closes what a program's row showed is at the key they opened it by, or at the next one where that went with it", async () => {
  let sessions: Json[] = [{ session: "s1", way: "terminal", state: "open", opened_at: 1 }];
  const { ground: on } = await ground({
    "program.list": () => ({ programs: { programs: [{ program: "shell", way: "terminal", command: "sh", revision: 1, folder: { kept: { megabytes: 64 } }, hosts: ["a.example"], environment: [], keys: [], sessions, ended: [] }] } }),
    "program.folder": { folder: { program: "shell", folder: "f1", megabytes: 64 } },
    "program.refusals": { refusals: { revision: 1, refusals: [] } },
    "program.session": ({ act }: Json) => ((sessions = []), { closed: act.close }),
  });
  const view = programsPage(on);
  const made = await shown(view);
  const at = () => (document.activeElement as unknown as Page | null)?.textContent;
  const press = async (label: string) => {
    made.button(label).focus();
    made.button(label).click();
    await turnsOf();
  };
  await press("Settings");
  for (const [opens, closes] of [["Its folder", "Close"], ["Hosts it couldn’t reach", "Close"], [WATCH, "Stop watching"]] as const) {
    await press(opens);
    await press(closes);
    assert.equal(at(), opens);
  }
  // Folded meanwhile, the key is out of sight: what can be pressed there has the keyboard.
  await press(WATCH);
  await press("Settings");
  await press("Stop watching");
  assert.equal(at(), "Open terminal");
  await press("Settings");
  await press(WATCH);
  await press("Close this terminal");
  assert.equal(at(), "Open terminal");
  view.end?.();
});

test("a terminal that takes a while to open says so at once, and is opened once however often it is pressed", async () => {
  const program = { program: "shell", way: "brain", command: "sh", revision: 3, folder: { kept: { megabytes: 64 } }, environment: [], keys: [], sessions: [], ended: [] };
  let opens!: (answer: unknown) => void;
  const { ground: on, kernel } = await ground({ "program.list": { programs: { programs: [program] } }, "program.status": stood({ is: "available", account: { is: "signed_out" } }), "program.session": () => new Promise((resolve) => (opens = resolve)) });
  const view = programsPage(on);
  const made = await shown(view);
  const says = () => made.tagged("p").some(({ textContent }) => textContent === "Opening a terminal. The first one takes a few seconds.");
  const isOff = (label: string) => made.button(label).disabled;
  const pressed = made.button("Open terminal");
  assert.equal(says(), false);
  pressed.click();
  assert.deepEqual([says(), pressed.disabled, pressed.textContent], [true, true, "Opening…"]);
  pressed.click();
  // Its row is read again meanwhile, and opens none beside it.
  await settle();
  assert.deepEqual([says(), isOff("Opening…")], [true, true]);
  made.button("Opening…").click();
  assert.equal(kernel.asked("program.session").length, 1);
  opens({ opened: { session: "s1" } });
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual([says(), isOff("Open terminal")], [false, false]);
  assert.ok(kernel.reading.has("program.output"));

  // One that does not open is asked for again.
  made.button("Open terminal").click();
  await settle();
  opens(Promise.reject(new Error("It can’t run now.")));
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual([says(), isOff("Open terminal")], [false, false]);
  view.end?.();
});

test("a terminal that opens once its page was left is read by nobody", async () => {
  let opens!: (answer: unknown) => void;
  const { ground: on, kernel } = await ground({ "program.session": () => new Promise((resolve) => (opens = resolve)) });
  const view = programsPage(on);
  const made = await shown(view);
  made.button("Open terminal").click();
  await settle();
  view.end?.();
  opens({ opened: { session: "s1" } });
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.equal(kernel.reading.has("program.output"), false);
});

test("what is answered late of one program leaves alone what is looked at since", async () => {
  const program = { program: "tools", way: "mcp", command: "serve", revision: 1, folder: { kept: { megabytes: 16 } }, environment: [], keys: [], sessions: ["s1", "s2"].map((session) => ({ session, way: "terminal", state: "open", opened_at: 1 })), ended: [{ session: "s0", opened_at: 1, reason: "It ended with status 1." }] };
  let answers = (_: unknown) => {};
  const later = () => new Promise((resolve) => void (answers = resolve));
  const { ground: on, kernel } = await ground({ "program.list": { programs: { programs: [program, { ...program, program: "shell", way: "terminal", sessions: [], ended: [] }] } }, "program.session": later, "program.errors": later });
  const view = programsPage(on);
  const made = await shown(view);
  const says = () => made.classed("terminal")[0]?.classed("screen")[0]?.getAttribute("aria-label");
  made.button(`${WATCH} (1 of 2)`).click();
  made.button("Close this terminal").click();
  made.button(`${WATCH} (2 of 2)`).click();
  answers({ closed: { session: "s1" } });
  await settle();
  assert.equal(says(), "What tools writes");
  assert.ok(kernel.reading.has("program.output"));
  // One that opens late is watched by whoever still wants to.
  made.button("Open terminal").click();
  const opens = answers;
  made.button("Its last errors").click();
  answers({ unshown: { program: "tools", at: 1 } });
  await settle();
  const reads = kernel.asked("program.list").length;
  opens({ opened: { session: "s3" } });
  await settle();
  assert.match(made.classed("terminal")[0]?.textContent ?? "", /couldn’t be checked for your credentials, so they aren’t shown\./);
  assert.equal(kernel.asked("program.list").length, reads + 1);
  made.button("Its last errors").click();
  made.button(`${WATCH} (1 of 2)`).click();
  answers({ withheld: { program: "tools", at: 1, bytes: 26 } });
  await settle();
  assert.equal(says(), "What tools writes");
  // Asked for alone it is shown, with nothing to do for it: what was written is gone.
  made.button("Its last errors").click();
  answers({ withheld: { program: "tools", at: 1, bytes: 26 } });
  await settle();
  assert.match(made.classed("terminal")[0]?.textContent ?? "", /It wrote 26 bytes of errors, .* They aren’t shown or kept/);
  view.end?.();
});

test("what cannot be taken back says what it comes to before it is done", async () => {
  const { made, kernel } = await serving(() => ({}));
  made.button("Disconnect this server").click();
  assert.deepEqual(kernel.asked("toolserver.delete"), []);
  // It is said at the button, and over the page: nothing there moves, and nothing above the button is said.
  const asks = made.classed("asks")[0] as Page;
  assert.match(asks.textContent, /^Disconnect this server: press again.*stays under Settings → Programs with its folder/);
  assert.deepEqual([asks.parentElement?.button("Disconnect this server").textContent, made.classed("feedback")[0]?.textContent], ["Disconnect this server", ""]);
});

test("a second press counts on the button that was pressed first, and on no other", async () => {
  const entries = ["One", "Two"].map((name, nth) => ({ entry: fixtureId("ent", nth), name, kind: "api_key", state: "live", destination: { scheme: "https", hosts: ["api.example"], port: 443, methods: ["GET"], paths: ["/v1"] } }));
  const { ground: on, kernel } = await ground({ "vault.list": { entries: { entries, more: false } }, "vault.revoke": ({ entry }: Json) => ({ revoked: { entry } }) });
  const made = await shown(settings(on, "credentials"));
  const { title } = words("vault.revoke");
  const [one, two] = made.tagged("button").filter(({ textContent }) => textContent === title) as [Page, Page];
  const asking = () => made.classed("asks").map((note) => note.parentElement?.closest(".row")?.tagged("strong")[0]?.textContent);
  one.click();
  assert.deepEqual([asking(), kernel.asked("vault.revoke")], [["One"], []]);
  // A press on another is a first press there, and takes back the one before.
  one.dispatch("blur");
  two.click();
  assert.deepEqual([asking(), kernel.asked("vault.revoke"), one.says], [["Two"], [], title]);
  two.click();
  await settle();
  assert.deepEqual([made.classed("asks").length, kernel.asked("vault.revoke")], [0, [{ entry: fixtureId("ent", 1) }]]);
});

test("a program's terminal is typed to and watched, and what moves its cursor is not shown", async (t) => {
  const time = clock(t);
  const { ground: on, kernel } = await ground({ "program.session": ({ act }: Json) => ("open" in act ? { opened: { session: "s1" } } : { closed: { session: "s1" } }), "program.input": { taken: {} } });
  const view = programsPage(on);
  const made = await shown(view);
  made.button("Open terminal").click();
  await settle();
  const base64 = (text: string) => Buffer.from(text).toString("base64");
  // Its bytes come in pieces, which part a letter and what moves the cursor alike.
  const bytes = Buffer.from("\u001b[31mred\u001b[0m é\u001b]0;title\u0007!\r\nb");
  for (const [at, byte] of bytes.entries()) kernel.says("program.output", { base64: Buffer.from([byte]).toString("base64") }, at + 1);
  kernel.says("program.output", { missed: 5 }, 99);
  await onScreen(time);
  assert.equal(made.classed("screen")[0]?.textContent.trimEnd(), "red é!\nb");
  assert.ok(made.classed("terminal")[0]?.textContent.includes("5 bytes were written too fast to show."));
  const typed = made.classed("terminal")[0]?.tagged("textarea")[0] as Page;
  typed.types("ls");
  assert.deepEqual(kernel.asked("program.input"), [{ program: "shell", session: "s1", input: { base64: base64("ls") } }]);
  view.end?.();
  assert.equal(kernel.reading.size, 0);
});

test("files are read, put here in pieces and downloaded by the kernel, and a picture's bytes are let go with its page", async (t) => {
  const { ground: on, kernel, gone } = await ground({ "file.write": ({ behind = 0, content }: Json) => ({ written: { revision: 9, size: behind + Buffer.from(content.base64 ?? "", "base64").length } }), "file.delete": { deleted: { files: 1 } } });
  const made = await shown(files(on));
  assert.deepEqual(made.classed("row").map((row) => row.tagged("strong")[0]?.textContent), ["reports/", "notes.md", "pixel.png", "prism-appearance.json"]);
  made.button("Download").click();
  await settle();
  assert.deepEqual(kernel.hosted, [["download", "data/notes.md"]]);
  // That it is saved is said, in the page's quiet place for what was done: the host says where in its own window alone.
  assert.equal(made.classed("feedback")[0]?.textContent, "Check your browser’s downloads.");
  // In the app the host answers once the file is written: there it is saved.
  const { ground: app } = await ground({}, undefined, false);
  const there = await shown(files(app));
  there.button("Download").click();
  await settle();
  assert.equal(there.classed("feedback")[0]?.textContent, "Saved.");
  assert.ok(made.tagged("input").every((input) => input.getAttribute("type") !== "file"));
  kernel.picked = [{ name: "big.bin", media: "", size: 400_000, bytes: new Uint8Array(400_000).fill(7).buffer }];
  made.button("Put files here").click();
  for (let turn = 0; turn < 20; turn++) await settle();
  assert.deepEqual(kernel.picks, [{ accept: [], many: true }]);
  assert.deepEqual(kernel.asked("file.write").map(({ path, behind, seen, content }) => [path, behind, seen, Buffer.from(content.base64, "base64").length]), [["data/big.bin", undefined, 0, 180_000], ["data/big.bin", 180_000, 9, 180_000], ["data/big.bin", 360_000, 9, 40_000]]);

  const [held, revoked]: [Blob[], string[]] = [[], []];
  t.mock.method(URL, "createObjectURL", (blob: Blob) => (held.push(blob), `blob:null/${held.length}`));
  t.mock.method(URL, "revokeObjectURL", (address: string) => void revoked.push(address));
  const view = files(on, "data/pixel.png");
  const picture = (await shown(view)).tagged("img")[0] as Page;
  assert.deepEqual([picture.src, picture.getAttribute("alt"), held[0]?.type, revoked], ["blob:null/1", "pixel.png", "image/png", []]);
  view.end?.();
  assert.deepEqual(revoked, ["blob:null/1"]);

  // Markdown is drawn, and its links ask the kernel.
  const notes = await shown(files(on, "data/notes.md"));
  notes.classed("link")[0]?.click();
  assert.deepEqual(kernel.hosted.at(-1), ["open_link", "https://docs.example/a"]);
  const long = await shown(files(on, "data/reports/long.txt"));
  assert.equal(long.tagged("pre")[0]?.textContent.length, 50_000);
  long.button("Parent folder").click();
  assert.deepEqual(gone.at(-1), { page: "files", path: "data/reports/" });
});

/** A home that holds files as one does: over another revision than was seen it writes nothing. */
function holding(held: Record<string, { revision: number; text: string; isBinary?: true }>) {
  const read = ({ path, from = 0 }: Json) => {
    const there = held[path];
    const next = there && from + 40_000 < there.text.length ? { next: from + 40_000 } : {};
    const piece = there?.text.slice(from, from + 40_000) ?? "";
    return there ? { piece: { content: there.isBinary ? { base64: Buffer.from(piece, "latin1").toString("base64") } : { text: piece }, revision: there.revision, size: there.text.length, ...next } } : refusal("file_not_found", "There is no such file.", "not_found");
  };
  const write = ({ path, seen, behind, content }: Json) => {
    const there = held[path];
    const at = { revision: there?.revision ?? 0, size: there?.text.length ?? 0 };
    const text = content.text ?? Buffer.from(content.base64, "base64").toString();
    // What it has already it is not written again, whatever was seen: that is said of it.
    const isThere = behind ? at.size === behind + text.length && there?.text.endsWith(text) : there?.text === text;
    if (isThere) return { written: { ...at, already: true } };
    if ((seen !== undefined && seen !== at.revision) || (behind && behind !== at.size)) return { changed: at };
    held[path] = { revision: at.revision + 1, text: behind ? there?.text + text : text };
    return { written: { revision: at.revision + 1, size: held[path].text.length } };
  };
  return { "file.read": read, "file.write": write };
}
const picked = (name: string, text: string) => ({ name, media: "", size: text.length, bytes: new Uint8Array(Buffer.from(text)).buffer });

test("a new text file never takes the place of one that is there unless its person says so, and another name is a new file", async () => {
  const held: Json = { "data/notes.md": { revision: 4, text: "old" } };
  const { ground: on } = await ground(holding(held as never));
  const made = await shown(files(on));
  const open = form(made, "New text file");
  await fill(made, "New text file", { File: "data/notes.md", Content: "typed" });
  assert.deepEqual([held["data/notes.md"].text, open.tagged("textarea")[0]?.value], ["old", "typed"]);
  assert.match(open.classed("trouble")[0]?.textContent ?? "", /^There’s already a data\/notes\.md, 3 bytes\./);
  assert.equal(open.tagged("pre")[0]?.textContent, "old");

  // The yes was asked for that file: another name takes the question back, and is asked of anew.
  const name = open.tagged("input")[0] as Page;
  name.value = "data/mine.md";
  name.dispatch("input");
  assert.equal(open.classed("trouble")[0]?.textContent, "");
  held["data/mine.md"] = { revision: 2, text: "also old" };
  open.button("New text file").click();
  await shown({ element: made as never });
  assert.equal(held["data/mine.md"].text, "also old");
  open.button("Replace it").click();
  await shown({ element: made as never });
  assert.deepEqual([held["data/mine.md"], held["data/notes.md"].text], [{ revision: 3, text: "typed" }, "old"]);
});

test("a new text file goes to the very path that stands in its form, which begins as the folder that is open", async () => {
  for (const [at, path] of [["data/", "data/x.txt"], ["data/", "data/data/x.txt"], ["data/a/", "data/a/x.txt"], ["data/a/", "data/a/data/a/x.txt"], ["data/a/", "data/b/x.txt"]] as const) {
    const held: Json = { [path]: { revision: 4, text: "old" } };
    const { ground: on, kernel } = await ground(holding(held as never));
    const made = await shown(files(on, at));
    const open = form(made, "New text file");
    assert.equal(open.tagged("input")[0]?.value, at);
    await fill(made, "New text file", { File: path, Content: "typed" });
    // What is asked about is what is written over.
    assert.ok(open.classed("trouble")[0]?.textContent.startsWith(`There’s already a ${path}, 3 bytes.`), path);
    assert.ok(kernel.asked("file.read").every((asked) => asked.path === path), path);
    open.button("Replace it").click();
    await shown({ element: made as never });
    assert.deepEqual(held, { [path]: { revision: 5, text: "typed" } }, path);
  }
});

test("what would be replaced is shown whole, or says that it is not and is there to be downloaded", async () => {
  const [long, huge] = ["0123456789".repeat(10_000), "h".repeat(2_000_001)];
  const held = { "data/long.txt": { revision: 4, text: long }, "data/a.bin": { revision: 5, text: "\u00ff\u00fe", isBinary: true as const }, "data/huge.txt": { revision: 6, text: huge } };
  const listed = Object.entries(held).map(([path, { revision, text }], at) => ({ file: { name: path.slice(5), revision, size: text.length, written_at: at * 86_400_000 } }));
  const { ground: on, kernel } = await ground({ ...holding(held), "file.list": ({ after }: Json) => ({ files: after ? { files: listed.slice(1) } : { files: listed.slice(0, 1), next: "long.txt" } }) });
  const made = await shown(files(on));
  const open = form(made, "New text file");
  const tries = async (name: string) => {
    await fill(made, "New text file", { File: `data/${name}`, Content: "mine" });
    for (let turn = 0; turn < 60; turn++) await settle();
  };
  await tries("long.txt");
  assert.deepEqual([open.tagged("pre")[0]?.textContent === long, open.classed("send")[0]?.textContent], [true, "Replace it"]);
  open.button("Cancel").click();

  for (const [name, why, at] of [["a.bin", "It isn’t text. It is 2 bytes", 1], ["huge.txt", "It is too long to show here. It is 2.0 MB", 2]] as const) {
    await tries(name);
    const written = new Date(at * 86_400_000).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "short" });
    assert.ok(open.textContent.includes(`${why}, written ${written}. Download it to check it before you replace it.`), name);
    assert.deepEqual(open.tagged("pre"), []);
    open.button("Download the one that is here").click();
    await settle();
    assert.deepEqual(kernel.hosted.at(-1), ["download", `data/${name}`]);
    const reads = kernel.asked("file.write").length;
    open.button("Replace anyway").click();
    await shown({ element: made as never });
    assert.deepEqual([kernel.asked("file.write").length - reads, kernel.asked("file.write").at(-1)?.seen], [1, at + 4]);
  }
});

test("a file whose answer was lost is not said to be missing: it may be there, all of it", async () => {
  const held: Json = {};
  const writes = holding(held as never);
  // The home wrote it, and its answer never came: the host says that nobody knows.
  const { ground: on, kernel } = await ground({ ...writes, "file.write": (args: Json) => (writes["file.write"](args), refusal("uncertain", "This CYFR’s answer was lost, so this may or may not have been done.", "uncertain")) });
  const made = await shown(files(on));
  kernel.picked = [picked("notes.md", "new")];
  made.button("Put files here").click();
  for (let turn = 0; turn < 20; turn++) await settle();
  const waits = made.classed("row").filter((row) => /Leave it out/.test(row.textContent)).map((row) => [row.tagged("strong")[0]?.textContent, row.classed("quiet")[0]?.textContent]);
  assert.deepEqual([waits, held["data/notes.md"]?.text], [[["notes.md", "CYFR didn’t confirm that it was put here. Check the file here before you try again."]], "new"]);
});

test("a file put here never takes the place of one that is there unless its person says so, and none is lost in silence", async () => {
  const held: Json = { "data/notes.md": { revision: 4, text: "old" } };
  const writes = holding(held as never);
  let away = false;
  const { ground: on, kernel } = await ground({ ...writes, "file.write": (args: Json) => (away && (args.path === "data/late.txt" || args.behind) ? refusal("unavailable", "This CYFR is out of reach.") : writes["file.write"](args)) });
  const view = files(on);
  const made = await shown(view);
  const waits = () => made.classed("row").filter((row) => /Leave it out/.test(row.textContent)).map((row) => [row.tagged("strong")[0]?.textContent, row.classed("quiet")[0]?.textContent]);
  const press = async (label: string) => {
    made.button(label).click();
    for (let turn = 0; turn < 20; turn++) await settle();
  };
  const big = "b".repeat(200_000);
  away = true;
  kernel.picked = [picked("notes.md", "new"), picked("late.txt", "late"), picked("big.bin", big), picked("free.txt", "free")];
  await press("Put files here");
  assert.deepEqual(waits(), [
    ["notes.md", "There’s already one here, 3 bytes, and it wasn’t replaced. If you replace it, it’s gone right away, before yours is fully here."],
    ["late.txt", "It wasn’t put here. This CYFR is out of reach."],
    ["big.bin", "Only a part of it was put here. This CYFR is out of reach."],
  ]);
  assert.deepEqual([held["data/notes.md"].text, held["data/free.txt"].text], ["old", "free"]);
  assert.ok(made.tagged("pre").some((shown) => shown.textContent === "old"), "what would be replaced is shown");
  assert.equal(made.classed("feedback")[0]?.textContent, "Not every file was put here: see below.");

  // What was there changed again since it was asked: that is asked too.
  held["data/notes.md"] = { revision: 5, text: "newer" };
  await press("Replace it");
  assert.deepEqual([held["data/notes.md"].text, waits().at(-1)], ["newer", ["notes.md", "There’s already one here, 5 bytes, and it wasn’t replaced. If you replace it, it’s gone right away, before yours is fully here."]]);
  await press("Replace it");
  away = false;
  await press("Try again");
  await press("Try again");
  assert.deepEqual([held["data/notes.md"].text, held["data/late.txt"].text, held["data/big.bin"].text === big, waits()], ["new", "late", true, []]);

  // A page that is left asks for no files any more: what would be chosen then would go nowhere.
  assert.equal(kernel.picking?.aborted, false);
  view.end?.();
  assert.equal(kernel.picking?.aborted, true);
});

test("a piece of an upload goes behind that very upload alone, however alike another file there is", async () => {
  const [first, rest] = ["a".repeat(180_000), "b".repeat(1_000)];
  const held: Json = { "data/big.txt": { revision: 4, text: first }, "data/same.txt": { revision: 2, text: "same" } };
  const home = holding(held as never);
  let meanwhile = () => {};
  const { ground: on, kernel } = await ground({ ...home, "file.write": (args: Json) => (args.behind && meanwhile(), home["file.write"](args)) });
  const view = files(on);
  const made = await shown(view);
  const waits = () => made.classed("row").filter((row) => /Leave it out/.test(row.textContent)).map((row) => row.tagged("strong")[0]?.textContent);
  const press = async (label: string) => {
    made.button(label).click();
    for (let turn = 0; turn < 40; turn++) await settle();
  };
  // Its first piece is all of the file that is there: that is another's, and nothing is hung on it. A file that is the same whole is there.
  kernel.picked = [picked("big.txt", first + rest), picked("same.txt", "same")];
  await press("Put files here");
  assert.deepEqual([held["data/big.txt"].revision, held["data/big.txt"].text.length, waits()], [4, 180_000, ["big.txt"]]);

  // Somebody puts another there between two pieces, as long as all of this one and with the same end.
  const theirs = "c".repeat(180_000) + rest;
  meanwhile = () => {
    held["data/big.txt"] = { revision: 9, text: theirs };
    meanwhile = () => {};
  };
  await press("Replace it");
  assert.equal(held["data/big.txt"].text === theirs, true);
  assert.deepEqual([waits(), made.tagged("pre").some((shown) => shown.textContent === theirs)], [["big.txt"], true]);
  await press("Replace it");
  assert.deepEqual([held["data/big.txt"].text === first + rest, waits()], [true, []]);
});

test("what is downloaded before a file is replaced is the one that was described, or the one there is now is described", async () => {
  const held: Json = { "data/a.bin": { revision: 5, text: "\u00ff\u00fe", isBinary: true } };
  const file = held["data/a.bin"];
  const { ground: on, kernel } = await ground({ ...holding(held as never), "file.list": () => ({ files: { files: [{ file: { name: "a.bin", revision: file.revision, size: file.text.length, written_at: 1 } }] } }) });
  const changes = () => void ((file.revision += 1), (file.text += "\u00ff"));
  const view = files(on);
  const made = await shown(view);
  kernel.picked = [picked("a.bin", "mine")];
  made.button("Put files here").click();
  await shown(view);
  await fill(made, "New text file", { File: "data/a.bin", Content: "typed" });
  await shown(view);
  const open = form(made, "New text file");
  const upload = () => made.classed("row").find((row) => /Leave it out/.test(row.textContent))?.parentElement as Page;
  const download = kernel.download.bind(kernel);
  let size = 2;
  for (const prompt of [() => open, upload]) {
    for (const isDuring of [false, true]) {
      assert.ok(prompt().textContent.includes(`It is ${size} bytes`), `${size}`);
      const saved = kernel.hosted.length;
      if (!isDuring) changes();
      kernel.download = (of) => (isDuring && changes(), download(of));
      prompt().button("Download the one that is here").click();
      for (let turn = 0; turn < 3; turn++) await shown(view);
      size++;
      // One that is another already is not saved at all.
      assert.deepEqual([kernel.hosted.length - saved, prompt().textContent.includes(`It is ${size} bytes`)], [isDuring ? 1 : 0, true]);
      assert.match(made.classed("trouble")[0]?.textContent ?? "", /“a\.bin” changed or was removed while it was saving/);
    }
    // The other prompt is still of the one it was made of: it is not replaced by that.
    if (prompt !== upload) {
      upload().button("Download the one that is here").click();
      for (let turn = 0; turn < 3; turn++) await shown(view);
    }
  }
  upload().button("Replace anyway").click();
  await shown(view);
  assert.deepEqual([kernel.asked("file.write").at(-1)?.seen, held["data/a.bin"].text], [9, "mine"]);
});

test("a file is looked at before it is saved ahead of being replaced, and is asked about then only of whoever still waits for it", async () => {
  const held: Json = { "data/a.bin": { revision: 5, text: "\u00ff", isBinary: true } };
  const holds = holding(held as never);
  let looks: (() => void) | undefined;
  let isHeld = false;
  const { ground: on, kernel } = await ground({
    ...holds,
    "file.read": async (args: Json) => {
      if (isHeld) await new Promise<void>((resolve) => (looks = resolve));
      return holds["file.read"](args);
    },
    "file.list": () => ({ files: { files: [{ file: { name: "a.bin", revision: held["data/a.bin"].revision, size: 1, written_at: 1 } }] } }),
  });
  const view = files(on);
  const made = await shown(view);
  const rest = async () => {
    for (let turn = 0; turn < 3; turn++) await shown(view);
  };
  kernel.picked = [picked("a.bin", "mine")];
  made.button("Put files here").click();
  await rest();
  await fill(made, "New text file", { File: "data/a.bin", Content: "typed" });
  await rest();
  const upload = () => made.classed("row").find((row) => /Leave it out/.test(row.textContent))?.parentElement as Page;
  const trouble = () => made.classed("trouble")[0]?.textContent ?? "";
  /** Presses it, has `meanwhile` happen while the home takes its time over the first look, and says how often the bar asked: here its person says yes at once. */
  const press = async (prompt: Page, meanwhile: () => void) => {
    const asked = kernel.hosted.length;
    isHeld = true;
    prompt.button("Download the one that is here").click();
    for (let turn = 0; turn < 20; turn++) await settle();
    assert.equal(kernel.hosted.length, asked, "nothing is asked, and nothing saved, before the first look was answered");
    meanwhile();
    isHeld = false;
    looks?.();
    await rest();
    return kernel.hosted.length - asked;
  };
  const happened = (type: string, more: Json = {}) => () => happens(type, more);
  for (const prompt of [() => form(made, "New text file"), upload]) {
    // The other prompt still describes what was there before the first one was gone through: it describes it anew.
    if (prompt === upload) assert.equal(await press(prompt(), () => {}), 0);
    // Whoever waits is asked. A key that is still down from the press is no other.
    assert.deepEqual([await press(prompt(), happened("keydown", { repeat: true })), trouble()], [1, ""]);
    // Whoever went on is not, and reads what to do; pressed again, it asks.
    for (const goes of ["keydown", "pointerdown", "focusin"]) assert.deepEqual([await press(prompt(), happened(goes)), trouble()], [0, "You went on to something else, so nothing was saved. Press “Download the one that is here” again."], goes);
    assert.deepEqual([await press(prompt(), () => {}), trouble()], [1, ""]);
    // It is another by then: it is not saved, however quick a yes would be, and what there is now is described.
    assert.equal(await press(prompt(), () => void (held["data/a.bin"].revision += 1)), 0);
    assert.match(trouble(), /“a\.bin” changed or was removed while it was saving/);
  }
});

test("whatever turns a question away does so from the first press on, and what is read by then counts for nothing", async () => {
  const away: [string, (made: Page) => void][] = [
    ["another size", () => happens("resize")],
    ["the button scrolled elsewhere", (made) => {
      made.rect = { ...made.rect, y: made.rect.y - 40 };
      happens("scroll");
      painted();
    }],
    ["something else", (made) => made.dispatch("blur")],
    ["Escape", (made) => made.dispatch("keydown", { key: "Escape" })],
  ];
  for (const [how, turns] of away) {
    const body = page();
    const done: number[] = [];
    let found = () => {};
    let reads = 0;
    const made = sure<number>("Delete this", (seen) => void done.push(seen), { reads: "Counting…", look: () => new Promise((resolve) => (found = () => resolve({ label: "Delete 14 files", seen: ++reads, comes: "All of them." }))) }) as unknown as Page;
    body.append(made);
    const note = () => body.classed("asks").map(({ textContent }) => textContent);
    const press = async () => (made.click(), settle());
    // While it is read, and once it is asked: each is over by it, and the next press is a first one.
    await press();
    // A scroll that was over before the press is told of after it, and moves the button no more.
    happens("scroll");
    painted();
    assert.deepEqual(note(), ["Counting…"], how);
    turns(made);
    found();
    await settle();
    assert.deepEqual([note(), made.says, made.getAttribute("aria-describedby")], [[], "Delete this", null], how);
    await press();
    found();
    await settle();
    assert.deepEqual([note(), made.says, made.getAttribute("aria-describedby")], [["Delete 14 files: press againAll of them."], "Delete 14 files: press again", body.classed("asks")[0]?.getAttribute("id")], how);
    turns(made);
    assert.deepEqual([note(), made.says], [[], "Delete this"], how);
    await press();
    assert.deepEqual([note(), done], [["Counting…"], []], how);
    found();
    await settle();
    await press();
    assert.deepEqual([note(), done], [[], [3]], how);
  }
});

test("a note is read to its end by the keys, and a key that is held down presses once", () => {
  const body = page();
  let done = 0;
  const made = sure("Remove", () => void done++, { comes: "All of it." }) as unknown as Page;
  body.append(made);
  /** Whether the browser is kept from pressing by this one, as it does by each Enter it is told of. */
  const keeps = (more: object) => {
    let is = false;
    made.dispatch("keydown", { ...more, preventDefault: () => (is = true) });
    return is;
  };
  assert.equal(keeps({ key: "Enter", repeat: false }), false);
  made.click();
  assert.deepEqual([keeps({ key: "Enter", repeat: true }), keeps({ key: " ", repeat: true }), done], [true, true, 0]);
  const note = body.classed("asks")[0] as Page;
  assert.equal(keeps({ key: "PageDown" }), false);
  Object.assign(note, { scrollHeight: 900, clientHeight: 300 });
  assert.deepEqual([keeps({ key: "PageDown" }), keeps({ key: "ArrowUp" }), note.scrollTop], [true, true, 230]);
  // The key was let go, and is pressed again.
  assert.equal(keeps({ key: "Enter", repeat: false }), false);
  made.click();
  assert.equal(done, 1);
});

test("a folder that cannot be counted says so at the button that was pressed", async () => {
  let isAway = true;
  const { ground: on } = await ground({ "file.list": ({ whole }: Json) => (whole && isAway ? refusal("busy", "Try again in a moment.") : { files: { files: whole ? [] : [{ folder: "notes" }], ...(whole ? { whole: { files: 2, size: 1, digest: fixtureDigest(1) } } : {}) } }) });
  const view = files(on);
  const made = await shown(view);
  const press = async () => (made.button("Delete this").click(), await shown(view), [made.classed("asks").map(({ textContent }) => textContent), made.classed("trouble").map(({ textContent }) => textContent).filter(Boolean)]);
  assert.deepEqual(await press(), [["Try again in a moment."], []]);
  isAway = false;
  assert.deepEqual(await press(), [["Delete 2 files in “notes/”: press againWhat you delete is gone for good."], []]);
});

test("deleting a folder says how many files go with it, and only those that were counted go", async () => {
  let digest = fixtureDigest(1);
  const { ground: on, kernel } = await ground({
    "file.list": ({ folder, whole }: Json) => (whole ? { files: { files: [], whole: { files: 14, size: 1, digest } } } : { files: { files: folder === "data/" ? [{ folder: "notes" }] : [] } }),
    "file.delete": ({ whole }: Json) => (whole === digest ? { deleted: { files: 14 } } : refusal("folder_changed", "What is in this folder changed since. Look at it again.", "stale")),
  });
  const view = files(on);
  const made = await shown(view);
  const press = async (label: string) => (made.button(label).click(), shown(view));
  await press("Delete this");
  const asked = "Delete 14 files in “notes/”: press again";
  assert.equal(made.classed("asks")[0]?.textContent, `${asked}What you delete is gone for good.`);
  assert.deepEqual([kernel.asked("file.list").at(-1), kernel.asked("file.delete"), made.button(asked) !== undefined], [{ folder: "data/notes/", whole: true }, [], true]);

  // Whoever turns away while it is counted, or after, is asked anew.
  made.button(asked).dispatch("blur");
  made.button("Delete this").click();
  made.button("Delete this").dispatch("blur");
  await shown(view);
  await press("Delete this");
  digest = fixtureDigest(2);
  await press(asked);
  assert.deepEqual([kernel.asked("file.delete"), made.classed("trouble")[0]?.textContent], [[{ path: "data/notes/", whole: fixtureDigest(1) }], "What is in this folder changed since. Look at it again."]);
  await press("Delete this");
  await press(asked);
  assert.equal(kernel.asked("file.delete").at(-1)?.whole, fixtureDigest(2));
});

test("a folder that is gone by the first press is said to be, and leaves the list", async () => {
  let isThere = true;
  const { ground: on, kernel } = await ground({ "file.list": ({ whole }: Json) => ({ files: { files: isThere && !whole ? [{ folder: "notes" }] : [] } }) });
  const view = files(on);
  const made = await shown(view);
  assert.ok(made.textContent.includes("notes/"));
  isThere = false;
  made.button("Delete this").click();
  await shown(view);
  assert.deepEqual([made.classed("feedback")[0]?.textContent, made.classed("row"), kernel.asked("file.delete")], ["“notes/” is already gone.", [], []]);
});

test("a folder that turns out to be gone after its person turned away changes nothing beneath what they pressed since", async () => {
  // Turned away by Escape and then another button, or by that button at once.
  for (const key of ["Escape", undefined]) {
    let answers = () => {};
    const { ground: on, kernel } = await ground({
      "file.list": ({ whole }: Json) => (whole ? new Promise((resolve) => (answers = () => resolve({ files: { files: [] } }))) : { files: { files: [{ folder: "old" }, { file: { name: "report.txt", revision: 3, size: 1, written_at: 1 } }] } }),
      "file.delete": { deleted: { files: 1 } },
    });
    const view = files(on);
    const made = await shown(view);
    const [folder, report] = made.classed("row") as [Page, Page];
    const old = folder.button("Delete this");
    old.click();
    if (key) old.dispatch("keydown", { key });
    old.dispatch("blur");
    const other = report.button("Delete this");
    other.click();
    const stands = () => [made.classed("asks").map(({ textContent }) => textContent), other.says, made.classed("feedback")[0]?.textContent, kernel.asked("file.list").length];
    const before = stands();
    assert.deepEqual([(before[0] as string[]).length, before[1]], [1, "Delete this: press again"]);
    answers();
    await shown(view);
    // The very rows that were there are there.
    assert.ok(made.classed("row").every((row, nth) => row === [folder, report][nth]));
    assert.deepEqual(stands(), before);
    other.click();
    await shown(view);
    assert.deepEqual(kernel.asked("file.delete"), [{ path: "data/report.txt", seen: 3 }]);
  }
});

test("the file that keeps how a person's Prism looks says what it is, and is changed in Settings and not deleted", async () => {
  const file = (name: string) => ({ file: { name, size: 47, revision: 1, written_at: 1 } });
  const { ground: on, gone } = await ground({ "file.list": { files: { files: [file("notes.md"), file("prism-appearance.json")] } } });
  const made = await shown(files(on));
  const [notes, look] = made.classed("row") as [Page, Page];
  assert.ok(notes.button("Delete this"));
  assert.throws(() => look.button("Delete this"));
  assert.match(look.textContent, /Your theme and canvas/);
  look.button("Change in Settings").click();
  assert.deepEqual(gone, [{ page: "settings", section: "appearance" }]);

  // Its own page says what becomes of it, by the names Settings has for them, and no other file's does.
  const its = await shown(files(on, "data/prism-appearance.json"));
  const [theme, lens] = [THEMES.find(({ id }) => id === "system"), LENSES.find(({ id }) => id === "studio")];
  assert.ok(its.textContent.includes(`If you remove or rename it, CYFR goes back to ${theme?.name} and ${lens?.name}.`));
  assert.doesNotMatch((await shown(files(on, "data/notes.md"))).textContent, /Removed or renamed/);
});

test("a prompt goes with the file it is about, and an answer that comes late brings none back", async () => {
  const held: Json = { "data/a.bin": { revision: 5, text: "\u00ff", isBinary: true }, "data/b.bin": { revision: 6, text: "\u00ff\u00ff", isBinary: true } };
  const listed = () => ({ files: { files: Object.entries(held).map(([path, { revision, text }]: [string, Json]) => ({ file: { name: path.slice(5), revision, size: text.length, written_at: 1 } })) } });
  const { ground: on, kernel } = await ground({ ...holding(held as never), "file.list": listed });
  const view = files(on);
  const made = await shown(view);
  const rest = async () => {
    for (let turn = 0; turn < 3; turn++) await shown(view);
  };
  kernel.picked = [picked("a.bin", "mine")];
  made.button("Put files here").click();
  await rest();
  await fill(made, "New text file", { File: "data/a.bin", Content: "typed" });
  await rest();
  const open = form(made, "New text file");
  const upload = () => made.classed("row").find((row) => /Leave it out/.test(row.textContent))?.parentElement as Page;
  const offered = "Download the one that is here";

  // It is gone by the time it is to be downloaded: nothing is saved, and there is nothing to replace.
  delete held["data/a.bin"];
  for (const prompt of [open, upload()]) {
    prompt.button(offered).click();
    await rest();
  }
  assert.deepEqual(kernel.hosted, []);
  assert.throws(() => open.button(offered));
  assert.deepEqual([open.classed("send")[0]?.textContent, open.classed("trouble")[0]?.textContent, open.tagged("textarea")[0]?.value], ["New text file", "This is gone. Nothing was saved, and what you filled in is still here.", "typed"]);
  assert.match(upload().textContent, /The one that was here is gone, and this one wasn’t put here\./);

  // Another name was typed while the one before was still being downloaded, and that changed: what is asked is of the new name alone.
  const path = open.tagged("input")[0] as Page;
  path.value = "data/b.bin";
  path.dispatch("input");
  await fill(made, "New text file", {});
  await rest();
  let come: () => void = () => {};
  const download = kernel.download.bind(kernel);
  kernel.download = async (of) => (await new Promise<void>((resolve) => (come = resolve)), download(of));
  open.button(offered).click();
  await rest();
  path.value = "data/c.txt";
  path.dispatch("input");
  held["data/b.bin"].revision = 7;
  come();
  await rest();
  assert.deepEqual([open.classed("send")[0]?.textContent, open.classed("trouble")[0]?.textContent, made.classed("trouble")[0]?.textContent], ["New text file", "", ""]);
  assert.throws(() => open.button(offered));
});

test("a file that goes or changes as it is downloaded takes its prompt with it, and one that could not be saved keeps it", async () => {
  for (const [refused, isLeft] of [[refusal("file_not_found", "There is no such file.", "not_found"), false], [refusal("file_changed", "That file changed while it was read. Try again."), false], [refusal("piece_invalid", "Nothing is read from there. Read on from what the piece before named.", "invalid_argument"), false], [refusal("too_large", "That file is over 64 MB, more than this page saves.", "invalid_argument"), true]] as const) {
    const held: Json = { "data/a.bin": { revision: 5, text: "\u00ff", isBinary: true } };
    const listed = () => ({ files: { files: Object.entries(held).map(([path, { revision, text }]: [string, Json]) => ({ file: { name: path.slice(5), revision, size: text.length, written_at: 1 } })) } });
    const { ground: on, kernel } = await ground({ ...holding(held as never), "file.list": listed });
    const view = files(on);
    const made = await shown(view);
    const rest = async () => {
      for (let turn = 0; turn < 3; turn++) await shown(view);
    };
    kernel.picked = [picked("a.bin", "mine")];
    made.button("Put files here").click();
    await rest();
    await fill(made, "New text file", { File: "data/a.bin", Content: "typed" });
    await rest();
    const open = form(made, "New text file");
    const upload = () => made.classed("row").find((row) => /Leave it out/.test(row.textContent))?.parentElement as Page;
    // It was still there as the download began, and the kernel found another as it read on.
    kernel.download = async () => {
      if (refused.refusal.reason === "file_not_found") delete held["data/a.bin"];
      if (["file_changed", "piece_invalid"].includes(refused.refusal.reason)) held["data/a.bin"] = { revision: 6, text: "text by now" };
      throw refused;
    };
    for (const prompt of [() => open, upload]) {
      if (!isLeft) Object.assign(held, { "data/a.bin": { revision: 5, text: "\u00ff", isBinary: true } });
      prompt().button("Download the one that is here").click();
      await rest();
      const labels = prompt().tagged("button").map(({ textContent }) => textContent);
      assert.equal(labels.includes("Replace anyway"), isLeft, refused.message);
      assert.match(made.classed("trouble")[0]?.textContent ?? "", isLeft ? /over 64 MB/ : /changed or was removed while it was saving/);
    }
  }
});

test("a tile its Aqua changed is drawn as it is now once the home says the thread's tiles changed, and a thread that is closed reads none", async () => {
  const task = { tile: fixtureId("til", 1), by: ME, holds: "0".repeat(16), key: "T1", revision: 1, tile_kind: "task", title: "Move the blog", text: "", mark: "open", stands: "open", waits: false, asks: "none", after: [], made_at: 1 };
  let held: Json = task;
  const { ground: on, kernel } = await ground({ "tile.list": () => ({ tiles: { tiles: [held] } }) });
  const view = threadView(on, { listed: { id: THREAD, kind: "workspace", title: "Plans", archived: false, at: 1 }, known() {}, changed() {}, update }, THREAD);
  const made = await shown(view);
  kernel.says(THREAD, { tile: { id: fixtureId("til", 1), tile_kind: "task", title: "Move the blog", at: 1, author: { aqua: ME } } }, 1);
  await settle();
  const placed = () => made.classed("tile-head")[0]?.textContent;
  const changed = () => kernel.says(`tiles.changes ${THREAD}`, { item: { refresh: false, data: { id: THREAD, kind: "reset", revision: 2, at: "" } } }, 2);
  assert.deepEqual([kernel.asked("tile.list").length, placed()], [1, "Your AquaTask · T1Move the blog"]);
  held = { ...task, revision: 2, mark: "done", stands: "done", closed_at: 2 };
  changed();
  await settle();
  assert.deepEqual([kernel.asked("tile.list").length, placed(), made.classed("tile-view")[0]?.classed("acts")[0]?.hidden], [2, "Your AquaTask · T1DoneMove the blog", true]);
  // What it is and its title may both be others by then: what is read out of it is what is drawn.
  const called = () => made.classed("tile")[0]?.getAttribute("aria-label");
  assert.equal(called(), "Task: Move the blog");
  held = { ...task, revision: 3, tile_kind: "note", title: "Blog moved" };
  changed();
  await settle();
  assert.deepEqual([placed(), called()], ["Your AquaNote · T1Blog moved", "Note: Blog moved"]);
  // Nothing is read once nobody looks.
  view.end?.();
  changed();
  await settle();
  assert.equal(kernel.asked("tile.list").length, 3);
});

test("a thread is said in, its tiles read and dismissed where they were put, its text copied by the kernel, and what was not said is not lost", async () => {
  const move = { tile: fixtureId("til", 1), by: ME, holds: "0".repeat(16), key: "T1", revision: 1, tile_kind: "note", title: "Moved", text: "", mark: "open", stands: "open", waits: false, asks: "none", after: [], made_at: 1 };
  const sent = { "message.send": { sent: { message: "m9", seq: 9, thread: SHARED } }, "shared_thread.update": { updated: { thread: SHARED } }, "shared_thread.remove": { unseated: { open: true, person: ME, thread: SHARED } }, "tile.list": { tiles: { tiles: [move] } }, "tile.act": { acted: { tiles: [{ tile: fixtureId("til", 1), revision: 2 }] } } };
  const { ground: on, kernel } = await ground(sent);
  const changes: Json[] = [];
  const view = threadView(on, { title: "Plans", known() {}, changed: (change) => void changes.push(change), update: async (change) => void changes.push(change) }, SHARED);
  const made = await shown(view);
  kernel.says(SHARED, { message: { id: "m1", body: "**hello** from bob", at: 1, author: { person: OTHER_PERSON } } }, 1);
  kernel.says(SHARED, { message: { id: "m2", body: "**hi**", at: 1, author: { aqua: OTHER_PERSON } } }, 2);
  kernel.says(SHARED, { tile: { id: fixtureId("til", 1), tile_kind: "note", title: "Moved", at: 1, author: { aqua: ME } } }, 3);
  await settle();
  const items = () => (made.classed("said")[0] as Page).children as Page[];
  assert.deepEqual(items().map((item) => [item.getAttribute("class"), item.textContent]), [["peer", "@bob**hello** from bob"], ["theirs", "@bob’s Aquahi"], ["tile", "Your AquaNote · T1MovedDismiss"]]);
  assert.equal(items()[2]?.classed("by")[0]?.textContent, "Your Aqua");
  const first = items()[0];
  // The tile is the home's: read where it was put, and dismissed there as the one that was read, for everyone who sits here.
  const placed = items()[2] as Page;
  placed.button("Dismiss").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  // This home answers every reading of tiles with the one it has, so it is listed as being inside itself.
  assert.equal(placed.classed("asks")[0]?.textContent, "Dismiss: press againFor everyone in this thread.Dismissed with it:T1 · Moved");
  placed.button("Dismiss: press again").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual([kernel.asked("tile.list")[0], kernel.asked("tile.act")], [{ thread: SHARED, tile: fixtureId("til", 1) }, [{ thread: SHARED, acts: [{ dismiss: { tile: fixtureId("til", 1), seen: 1, holds: "0".repeat(16) } }] }]]);
  assert.equal(placed.classed("tile-said")[0]?.textContent, "Dismissed here for everyone.");
  (items()[1] as Page).button("Copy").click();
  await settle();
  assert.deepEqual(kernel.hosted, [["copy", "**hi**"]]);

  const body = made.classed("composer")[0]?.tagged("textarea")[0] as Page;
  body.value = "hello all";
  body.dispatch("keydown", { key: "Enter", shiftKey: true });
  assert.deepEqual(kernel.asked("message.send"), []);
  body.dispatch("keydown", { key: "Enter" });
  await settle();
  assert.deepEqual([kernel.asked("message.send"), body.value], [[{ thread: SHARED, body: "hello all" }], ""]);
  // What did not change is the element it was.
  assert.equal(items()[0], first);
  assert.equal(items().at(-1)?.getAttribute("class"), "mine");
  kernel.answers["message.send"] = refusal("slow_down", "Wait a moment.");
  body.value = "again";
  body.dispatch("input");
  made.button("Send").click();
  await settle();
  assert.deepEqual([body.value, threadTrouble(made)], ["again", "Wait a moment."]);

  // Whoever sits here is equal, and each may rename it or leave.
  const manage = made.classed("manage")[0] as Page & { open: boolean };
  manage.open = true;
  manage.dispatch("toggle");
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual(manage.classed("row").map((row) => row.textContent), ["YouLeave", "@bobRemove"]);
  (manage.tagged("input")[0] as Page).value = "New plans";
  manage.button("Rename").click();
  await settle();
  // What was written here and not sent goes with the seat, and the first press says so. Removing somebody else loses nothing of one's own.
  manage.button("Remove").click();
  await settle();
  assert.equal(manage.classed("asks")[0]?.textContent, "Remove: press again");
  manage.button("Leave").click();
  await settle();
  assert.equal(manage.classed("asks")[0]?.textContent, "Leave: press againLeaving discards what you haven’t sent in this thread. Copy it first.");
  manage.button("Leave: press again").click();
  await settle();
  assert.deepEqual([kernel.asked("shared_thread.remove"), changes], [[{ thread: SHARED, person: ME }], [{ title: "New plans" }, { gone: true }]]);
  view.end?.();
  assert.equal(kernel.reading.size, 0);
});

test("the panel of a thread closes once it was renamed, and stays open where that was refused or its person closed it and went on", async () => {
  const { ground: on } = await ground();
  let answer = later<Error | undefined>();
  const made = await shown(threadView(on, { title: "Plans", known() {}, changed() {}, async update() {
    const refused = await answer.promise;
    if (refused) throw refused;
  } }, THREAD));
  const manage = made.classed("manage")[0] as Page & { open: boolean };
  const [summary, name, body] = [manage.tagged("summary")[0], manage.tagged("input")[0], made.tagged("textarea")[0]] as [Page, Page, Page];
  const renames = () => {
    answer = later();
    manage.open = true;
    name.value = "Garden";
    name.focus();
    manage.button("Rename").click();
  };
  renames();
  answer.resolve(refusal("unavailable", "This CYFR is out of reach."));
  await settle();
  assert.deepEqual([manage.open, manage.classed("trouble")[0]?.textContent], [true, "This CYFR is out of reach."]);
  renames();
  assert.equal(manage.open, true);
  answer.resolve(undefined);
  await settle();
  assert.deepEqual([manage.open, document.activeElement], [false, summary]);
  renames();
  manage.open = false;
  body.focus();
  answer.resolve(undefined);
  await settle();
  assert.deepEqual([manage.open, document.activeElement], [false, body]);
});

test("files that were attached and not sent are attached still when their person comes back, and are sent with the words", async () => {
  const { ground: on, kernel } = await ground({ "message.send": { sent: { message: "m9", seq: 9, thread: THREAD } } });
  const desk = new Drafts(kernel.as).at(THREAD);
  const open = () => threadView(on, { known() {}, changed() {}, update }, THREAD, true, desk);
  const first = open();
  const made = await shown(first);
  kernel.picked = [{ name: "a.txt", media: "text/plain", size: 2, bytes: new Uint8Array(Buffer.from("hi")).buffer }];
  made.button("Attach files").click();
  await settle();
  first.end?.();
  const again = await shown(open());
  assert.equal(again.classed("chosen")[0]?.textContent, "a.txt ×");
  again.button("Send").click();
  await settle();
  assert.deepEqual([kernel.asked("message.send"), desk.held()], [[{ thread: THREAD, body: "", attachments: [{ name: "a.txt", media_type: "text/plain", base64: "aGk=" }] }], []]);
});

test("a name that comes late is said where the other was: in the lines drawn, the seats and the heading, and nothing typed is lost", async () => {
  const roster = { everyone: { more: false, people: [{ person: ME, name: "me" }, { person: OTHER_PERSON }] as { person: string; name?: string }[] } };
  const { ground: on, kernel } = await ground({ "shared_thread.everyone": () => roster });
  const view = threadView(on, { with: OTHER_PERSON, known() {}, changed() {}, update }, SHARED);
  const made = await shown(view);
  const nameless = `Someone (…${OTHER_PERSON.slice(-4)})`;
  kernel.says(SHARED, { message: { id: "m1", body: "hello", at: 1, author: { person: OTHER_PERSON } } }, 1);
  kernel.says(SHARED, { tile: { id: fixtureId("til", 1), tile_kind: "task", title: "Move it", at: 1, author: { aqua: OTHER_PERSON } } }, 2);
  const items = () => (made.classed("said")[0] as Page).children as Page[];
  const [first, tile] = items();
  const put = () => tile?.classed("by")[0]?.textContent;
  const heading = made.tagged("h1")[0] as Page;
  const manage = made.classed("manage")[0] as Page & { open: boolean };
  manage.open = true;
  manage.dispatch("toggle");
  for (let turn = 0; turn < 3; turn++) await settle();
  const seats = () => manage.classed("row").map((row) => row.textContent);
  assert.deepEqual([first?.textContent, put(), heading.textContent, seats()], [`${nameless}hello`, `${nameless}’s Aqua`, nameless, ["You", nameless]]);
  const body = made.tagged("textarea")[0] as Page;
  body.value = "half a thought";

  roster.everyone.people[1] = { person: OTHER_PERSON, name: "bob" };
  await on.people.refresh();
  // The same line, said anew: nothing was drawn again.
  assert.deepEqual([items()[0], items()[1]], [first, tile]);
  assert.deepEqual([first?.textContent, put(), heading.textContent, seats(), body.value], ["@bobhello", "@bob’s Aqua", "@bob", ["You", "@bob"], "half a thought"]);

  // It stays between the two: nobody is added to it, and nothing offers to.
  assert.equal(manage.classed("acts").find(({ textContent }) => textContent === "Add someone"), undefined);
  assert.ok(manage.textContent.includes("This thread is only for the two of you."));

  // What two people's thread is called by is no title: it has none to send until someone writes one.
  const title = manage.tagged("input")[0] as Page;
  assert.equal(title.value, "");
  manage.button("Rename").click();
  await settle();
  assert.deepEqual(kernel.asked("shared_thread.update"), []);
  // Whatever it is titled, it says under its title that it is two people's, and with whom.
  const kind = made.classed("with")[0] as Page;
  assert.deepEqual([kind.textContent, kind.getAttribute("class")], ["With @bob", "quiet with pair"]);
  view.stands({ with: OTHER_PERSON, title: "Plans" });
  assert.deepEqual([heading.textContent, kind.textContent], ["Plans", "With @bob"]);
  view.end?.();
});

test("whoever is seated or unseated by the person themselves is told to the list at once", async () => {
  const { ground: on, kernel } = await ground({ "shared_thread.remove": { unseated: { open: true, person: OTHER_PERSON, thread: SHARED } }, "shared_thread.add": { seated: { person: OTHER_PERSON, thread: SHARED } } });
  const changes: Json[] = [];
  const made = await shown(threadView(on, { kind: "group", title: "Plans", known() {}, changed: (change) => void changes.push(change), update }, SHARED));
  const manage = made.classed("manage")[0] as Page & { open: boolean };
  manage.open = true;
  manage.dispatch("toggle");
  for (let turn = 0; turn < 3; turn++) await settle();
  // What it comes to is said before it is done.
  assert.ok(manage.textContent.includes("When someone leaves or is removed: They no longer see this thread, unless someone adds them again. Then they can read all of it, also what was said in between. What they share with this thread ends for good. What they said stays."));
  await twice(manage, "Remove");
  await settle();
  assert.deepEqual([kernel.asked("shared_thread.remove"), changes], [[{ thread: SHARED, person: OTHER_PERSON }], [{}]]);
  assert.deepEqual([kernel.asked("shared_thread.add"), changes], [[], [{}]]);
});

test("someone is added to a group by what they are called, of those who are not in it", async () => {
  const [EVE, NEW] = ["usr_01a09fee-045b-770b-b745-a62792bb87e1", "usr_01a09fee-045b-770b-b745-a62792bb87e2"];
  const everyone = { more: false, people: [{ person: ME, name: "me" }, { person: OTHER_PERSON, name: "bob" }, { person: EVE }] as { person: string; name?: string }[] };
  const sits = [ME, OTHER_PERSON];
  const { ground: on, kernel } = await ground({
    "shared_thread.everyone": () => ({ everyone }),
    "shared_thread.people": () => ({ people: { more: false, people: [...sits] } }),
    "shared_thread.add": ({ person }: Json) => (sits.push(person), { seated: { person, thread: SHARED } }),
  });
  const changes: Json[] = [];
  const made = await shown(threadView(on, { kind: "group", title: "Plans", known() {}, changed: (change) => void changes.push(change), update }, SHARED));
  const manage = made.classed("manage")[0] as Page & { open: boolean };
  const opens = async (open: boolean) => {
    manage.open = open;
    manage.dispatch("toggle");
    for (let turn = 0; turn < 5; turn++) await settle();
  };
  await opens(true);
  const who = manage.tagged("select")[0] as Page;
  const words = () => who.tagged("option").map((option) => option.textContent);
  assert.deepEqual(words(), ["Choose one", "Someone (…87e1)"]);
  manage.button("Add someone").click();
  await settle();
  assert.deepEqual([manage.classed("trouble")[0]?.textContent, kernel.asked("shared_thread.add")], ["Choose who to add first.", []]);

  // A name that comes later is said where the other was, and who was chosen stays chosen.
  who.value = EVE;
  who.dispatch("change");
  everyone.people[2] = { person: EVE, name: "eve" };
  await on.people.refresh();
  assert.deepEqual([words(), who.value], [["Choose one", "@eve"], EVE]);
  // What it comes to is asked first, at the button, with who it is.
  manage.button("Add someone").click();
  await settle();
  assert.deepEqual([manage.classed("asks")[0]?.textContent, kernel.asked("shared_thread.add")], ["Add @eve: press againThey can read everything in this thread, also what was said before they joined.", []]);
  manage.button("Add @eve: press again").click();
  for (let turn = 0; turn < 5; turn++) await settle();
  assert.deepEqual([kernel.asked("shared_thread.add"), changes, words(), who.value], [[{ thread: SHARED, person: EVE }], [{}], ["Nobody is left to add."], ""]);

  // Whoever came in since is there as it is opened again.
  everyone.people.push({ person: NEW, name: "new" });
  await opens(false);
  await opens(true);
  assert.deepEqual(words(), ["Choose one", "@new"]);
  assert.doesNotMatch(manage.textContent, /usr_/);
});

test("what is shared is said by the names of the credential, the people and the thread, and one's own name as others here read it", async () => {
  const share = (nth: number, subject: string, audience: Json) => ({ share: fixtureId("shr", nth), subject, audience, caps: {}, state: "live", used_today: 0 });
  const [KEY, GONE] = [fixtureId("ent", 1), fixtureId("ent", 2)];
  const everyone = { more: false, people: [{ person: ME }, { person: OTHER_PERSON }] as { person: string; name?: string }[] };
  const { ground: on } = await ground({
    "shared_thread.everyone": () => ({ everyone }),
    "vault.list": { entries: { more: false, entries: [{ entry: KEY, name: "OpenAI" }] } },
    "shared_thread.list": { threads: { more: false, threads: [{ thread: SHARED, kind: "pair", others: [OTHER_PERSON], seated: 2, archived: true }] } },
    "share.list": { shares: { more: false, offered: [{ share: fixtureId("shr", 5), name: "Team\u202e  key", kind: "api_key", hosts: ["api.example.com", "*.example.org"], owner: OTHER_PERSON }], yours: [share(1, KEY, { person: OTHER_PERSON }), share(2, KEY, { thread: SHARED }), share(3, GONE, { thread: fixtureId("sth", 9) }), share(4, KEY, { everyone: {} })] } },
  });
  const [made, own] = [await shown(settings(on, "shares")), await shown(settings(on, "home"))];
  assert.match(own.textContent, /You have no name here yet\./);
  everyone.people = [{ person: ME, name: "me" }, { person: OTHER_PERSON, name: "bob" }];
  await on.people.refresh();
  const rows = made.classed("row").map((one) => [one.tagged("strong")[0]?.textContent, one.classed("setting-meta")[0]?.textContent?.replace(/ · Shared .*? (\(\d of 4\)) · /, " $1 ")]);
  assert.deepEqual(rows, [
    ["OpenAI", "Shared@bob · No daily limit (1 of 4) 0 uses today"],
    ["OpenAI", "SharedWith @bob alone · No daily limit (2 of 4) 0 uses today"],
    ["A credential you no longer have", "Shareda thread you aren’t in · No daily limit (3 of 4) 0 uses today"],
    ["OpenAI", "Sharedeveryone here · No daily limit (4 of 4) 0 uses today"],
    // What somebody else shares is called as they call it, and said with its kind and where it goes.
    ["Team key", "from @bob · API key · may be sent to api.example.com, *.example.org"],
  ]);
  assert.match(own.textContent, /Others here see you as @me\./);
  assert.equal(made.button("Try again").parentElement?.hidden, true);
  for (const page of [made, own]) assert.doesNotMatch(page.textContent, /usr_|sth_|ent_/);
});

test("a credential goes to one at least of what is asked with it, or it is said where it goes", () => {
  const oneOf = ["/responses", "/chat/completions"];
  const says = (paths: string[]) => misfit({ name: "Files", placement: "authorization: Bearer {}", destination: { hosts: ["api.openai.com"], scheme: "https", port: 443, methods: ["GET", "POST"], paths } } as never, { url: "https://api.openai.com/v1", methods: ["POST"], oneOf, as: "authorization: Bearer {}" });
  for (const paths of [[], ["/"], ["/v1"], ["/v1/"], ["/v1/chat"], ["/v1/files", "/v1/responses"]]) assert.equal(says(paths), undefined, paths.join());
  for (const paths of [["/v1/models"], ["/v1/files"], ["/v1/response"], ["/v1/responses/x"]]) assert.equal(says(paths), `“Files” may only be sent to ${paths}, and a program asks a model of api.openai.com at /v1/responses or /v1/chat/completions. Choose another, or add one that fits under Settings → Credentials.`);
});

test("a credential that is called like other words of the page is taken for none of them, and stands as it is in a row and a field of its own", async () => {
  const name = "Weather, sent to a.example. It";
  const entry = { entry: fixtureId("ent", 1), name, kind: "registry", state: "live", hosts: ["b.example"], placement: "authorization: Bearer {}", revision: 1, disclosable: false };
  const destination = { hosts: ["b.example"], scheme: "https", port: 443, methods: ["GET"], paths: [] };
  assert.deepEqual(fitting([entry] as never, () => true).map(([, words]) => words), ["“Weather, sent to a.example. It”, may be sent to b.example"]);
  assert.deepEqual(fitting([entry] as never, () => false, entry.entry).map(([, words]) => words), ["“Weather, sent to a.example. It”, which can’t be used here"]);
  assert.match(misfit({ ...entry, destination } as never, { url: "https://c.example/", methods: ["GET"], as: "authorization: Bearer {}" }) ?? "", /^“Weather, sent to a\.example\. It” may not be sent to c\.example\./);
  const { ground: on } = await ground({ "vault.list": ({ entry: one }: Json) => (one ? { entry: { entry: { ...entry, destination } } } : { entries: { entries: [entry], more: false } }) });
  const made = await shown(settings(on, "credentials"));
  assert.equal(made.classed("row")[0]?.tagged("strong")[0]?.textContent, name);
  made.button("Change").click();
  for (let turn = 0; turn < 5; turn++) await settle();
  const open = form(made, "Change “Weather, sent to a.example. It”");
  assert.equal(open.tagged("input")[0]?.value, name);
});

test("two credentials whose names read alike between quotes are two choices, and a registry says which of them it uses", async () => {
  const of = (nth: number, name: string) => ({ entry: fixtureId("ent", nth), name, kind: "registry", state: "live", hosts: ["registry.example"], placement: "authorization: Bearer {}", revision: 1, default: false, disclosable: false });
  const entries = [of(2, 'Build "west"'), of(1, "Build 'west'"), of(3, "Other")];
  const words = ["“Build 'west'” (2 of 2), may be sent to registry.example", "“Build 'west'” (1 of 2), may be sent to registry.example", "“Other”, may be sent to registry.example"];
  assert.deepEqual(fitting(entries as never, () => true), entries.map(({ entry }, nth) => [entry, words[nth]]));
  // One that is there still, and cannot be used: it is told from its like too.
  const without = fitting(entries as never, ({ entry }) => entry !== entries[0]?.entry, entries[0]?.entry);
  assert.deepEqual(without.map(([, said]) => said), ["“Build 'west'” (2 of 2), which can’t be used here", ...words.slice(1)]);
  const registries = [{ address: "https://registry.example", credential: fixtureId("ent", 2) }, { address: "https://other.example", credential: fixtureId("ent", 1) }];
  const { ground: on } = await ground({
    "vault.list": { entries: { entries, more: false } },
    "registry.inspect": { registries: { revision: 1, registries, namespaces: [], defaults: { revision: 1, registries: [], namespaces: [] } } },
  });
  const made = await shown(settings(on, "registries"));
  assert.deepEqual(made.classed("pill").map((pill) => pill.textContent).filter((said) => said?.startsWith("Uses")), ["Uses “Build 'west'” (2 of 2)", "Uses “Build 'west'” (1 of 2)"]);
});

test("no two shares stand in the same words, and each row ends the one it says", async () => {
  const people = [OTHER_PERSON, fixtureId("usr", 7), fixtureId("usr", 8), fixtureId("usr", 9)];
  // Two groups that were begun in one moment, whose titles are told apart only past what is said of them, and two keys whose names read alike.
  const groups = ["East", "West"].map((side, nth) => ({ thread: fixtureId("sth", nth + 1), kind: "group", archived: nth === 0, others: people.slice(0, 3), seated: 5, title: `${"\u0958".repeat(6)}${"x".repeat(107)}-${side}` }));
  const entries = [{ entry: fixtureId("ent", 1), name: "OpenAI" }, { entry: fixtureId("ent", 2), name: "OpenAI\u200b" }];
  const yours = [
    ...groups.map(({ thread }) => ({ subject: entries[0]?.entry, audience: { thread } })),
    ...entries.map(({ entry }) => ({ subject: entry, audience: { everyone: {} } })),
    // One key with the same people more than once: with another limit, and with the same.
    ...[{ each_person: 1 }, {}, {}].map((caps) => ({ subject: entries[0]?.entry, audience: { person: OTHER_PERSON }, caps })),
  ].map((share, nth) => ({ caps: {}, ...share, share: fixtureId("shr", nth + 1), state: "live", used_today: 0 }));
  /** What each row says, by the share that its button ends. */
  const ends = async (listed: typeof yours) => {
    const said = new Map<string, string>();
    for (const nth of listed.keys()) {
      const { ground: on, kernel } = await ground({
        "shared_thread.everyone": { everyone: { more: false, people: [ME, ...people].map((person, at) => ({ person, name: `p${at}` })) } },
        "vault.list": { entries: { more: false, entries } },
        "shared_thread.list": { threads: { more: false, threads: groups } },
        "share.list": { shares: { more: false, offered: [], yours: listed } },
        "share.revoke": { revoked: { share: listed[nth]?.share } },
      });
      const row = (await shown(settings(on, "shares"))).classed("row")[nth] as Page;
      const words = row.textContent;
      await twice(row, "Stop sharing");
      const [asked] = kernel.asked("share.revoke") as { share: string }[];
      said.set(asked?.share as string, words);
    }
    return said;
  };
  const said = await ends(yours);
  assert.deepEqual([...said.keys()], yours.map(({ share }) => share));
  assert.equal(new Set(said.values()).size, yours.length);
  assert.match(said.get(fixtureId("shr", 1)) ?? "", /…”, begun .* \(1 of 2\)/);
  assert.match(said.get(fixtureId("shr", 4)) ?? "", /OpenAI \(2 of 2\)/);
  assert.deepEqual([5, 6, 7].map((nth) => /@p1 · (.*?) · Shared/.exec(said.get(fixtureId("shr", nth)) ?? "")?.[1]), ["Each day 1 for each person, no limit in total", "No daily limit", "No daily limit"]);
  // In whatever order they come, each is called the same.
  for (const [share, words] of await ends([...yours].reverse())) assert.equal(words, said.get(share));
});

/** Names of which three are seen the same and one is called as the first of them would be numbered. No two are written alike, and a file or a tool may have any. */
const ALIKE = ["Café", "Cafe\u0301", "Ca\u200bfé", "Café (1 of 3)", "Tea"];
/** What they are called, wherever they stand. */
const APART = ["Café (1 of 3)", "Café (1 of 3) (2)", "Café (2 of 3)", "Café (3 of 3)", "Tea"];
/** A thing of a list, by its id, or by its path or its raw name where that is what it is known by. */
type Thing = { id: string; name: string };
/** A list of one kind: its page, over a home that has the things in it, and what of a call says which of them a row was pressed for. */
interface Kind {
  view: (on: Ground) => View;
  /** What kind of id each has, or that it has a number. */
  ids?: "std" | "ent" | "number";
  answers: (things: Thing[], more: boolean, args: Json) => Json;
  reads: string;
  /** The call that ends one of them, which is pressed for twice, by its own title where `press` says nothing else. */
  ends?: string;
  /** What is pressed for it, or for another call that is of one of them. */
  press?: string;
  call?: string;
  /** What of the call says which. */
  by?: string;
  /** Where a path of it begins. */
  root?: string;
  /** What they are called, where not as the others. */
  called?: string[];
  isPaged?: true;
  first?: (made: Page) => void;
}
const KINDS: Record<string, Kind> = {
  folders: { view: (on) => files(on), reads: "file.list", isPaged: true, answers: (all, more) => ({ files: { files: all.map(({ name }) => ({ folder: name })), ...(more && { next: "x" }) } }), called: ["Café (1 of 3)/", "Café/ (1 of 3)", "Café/ (2 of 3)", "Café/ (3 of 3)", "Tea/"] },
  files: { view: (on) => files(on), reads: "file.list", isPaged: true, answers: (all, more) => ({ files: { files: all.map(({ name }) => ({ file: { name, size: 1, revision: 1, written_at: 1 } })), ...(more && { next: "x" }) } }), ends: "file.delete", by: "path", root: "data/" },
  "files of a scroll": {
    view: (on) => entry(on, "s:local.cyfr"), reads: "entry.inspect", press: "Read", call: "entry.inspect", by: "file",
    answers: (all, _, { file }) => (file ? { held: { version: "1.0.0", digest: fixtureDigest(1), path: file, content: { text: "x" } } } : { entry: { entry: "s:local.cyfr", active: "1.0.0", versions: [{ version: "1.0.0", digest: fixtureDigest(1), origin: "seed", stored_at: 1 }], described: { version: "1.0.0", manifest: {}, digest: fixtureDigest(1), files: { digest: fixtureDigest(1), more: false, files: all.map(({ name }) => ({ path: name, bytes: 1 })) } } } }),
  },
  "files of a source": {
    view: (on) => entry(on, "s:local.mine"), reads: "entry.inspect", isPaged: true, press: "Remove", call: "source.write", by: "path",
    answers: (all, more) => ({ entry: { entry: "s:local.mine", versions: [], source: { revision: 3, more, files: all.map(({ name }) => ({ path: name, bytes: 1 })) } } }),
  },
  "tools of a server": {
    view: (on) => settings(on, "servers"), reads: "toolserver.list", press: "Try it", call: "toolserver.list", by: "tool", first: (made) => made.button("Its tools").click(),
    answers: (all, _, { server, tool }) => (tool ? { tool: { declared: "x", input_schema: {} } } : server ? { tools: { state: "connected", count: all.length, of: "x", tools: all.map(({ name }) => ({ tool: name })) } } : { servers: { servers: [{ server: "search", reached: { url: "https://a.example" }, state: "connected", tools: all.length, revision: 1 }] } }),
  },
  devices: { view: (on) => settings(on, "devices"), reads: "session.list", ids: "std", isPaged: true, answers: (all, more) => ({ listed: { sessions: [], more, devices: all.map(({ id, name }, at) => ({ device: id, name, state: "admitted", at: at * 1e9 })) } }), ends: "pairing.remove", by: "device" },
  "devices to let in": { view: (on) => settings(on, "devices"), reads: "pairing.waiting", ids: "std", answers: (all) => ({ waiting: { devices: all.map(({ id, name }) => ({ device: id, name, at: 1 })) } }) },
  chats: { view: (on) => settings(on, "chats"), reads: "channel.list", ids: "std", isPaged: true, answers: (all, more) => ({ channels: { more, channels: all.map(({ id, name }) => ({ channel: id, label: name, platform: "telegram", chat: id, state: "active", allow_once: false, made_at: 1 })) } }), ends: "channel.revoke", by: "channel" },
  credentials: { view: (on) => settings(on, "credentials"), reads: "vault.list", ids: "ent", isPaged: true, answers: (all, more) => ({ entries: { more, entries: all.map(({ id, name }) => ({ entry: id, name, kind: "api_key", hosts: ["a.example"], placement: "?k={}", state: "live", default: false, disclosable: false, revision: 1 })) } }), ends: "vault.revoke", by: "entry" },
  schedules: { view: (on) => automation(on), reads: "schedule.list", ids: "std", isPaged: true, answers: (all, more) => ({ schedules: { schedules: all.map(({ id, name }, at) => ({ schedule: id, title: name, state: "active", starts: { reagent: "r:local.http" }, when: { at } })), ...(more && { next: all.at(-1)?.id }) } }), ends: "schedule.delete", by: "schedule" },
  feeds: { view: (on) => automation(on), reads: "feed.list", ids: "std", isPaged: true, answers: (all, more) => ({ feeds: { feeds: all.map(({ id, name }) => ({ name: id, revision: 1, label: name, state: "active", entry: "r:local.http", function: "f", every_minutes: 1 })), ...(more && { next: all.at(-1)?.id }) } }), ends: "feed.delete", by: "name" },
  webhooks: { view: (on) => automation(on), reads: "webhook.list", ids: "std", isPaged: true, answers: (all, more) => ({ webhooks: { webhooks: all.map(({ id, name }) => ({ webhook: id, title: name, state: "active", path: `/w/${id}`, starts: { reagent: "r:local.http" } })), ...(more && { next: all.at(-1)?.id }) } }), ends: "webhook.delete", by: "webhook" },
  invitations: { view: (on) => settings(on, "people"), reads: "door.list", ids: "number", answers: (all, _, { show }) => ({ [show]: { more: false, [show]: show === "invitations" ? all.map(({ id, name }) => ({ invitation: id, label: name, expires_at: 1 })) : [] } }), ends: "invitation.revoke", by: "invitation" },
  notes: { view: (on) => settings(on, "aqua"), reads: "note.list", ids: "number", isPaged: true, answers: (all, more) => ({ notes: { notes: all.map(({ id, name }, at) => ({ note: id, body: name, by: "aqua", at })), ...(more && { next: all.at(-1)?.id }) } }), ends: "note.remove", by: "note" },
  memories: { view: (on) => settings(on, "aqua"), reads: "memory.list", ids: "number", isPaged: true, answers: (all, more) => ({ remembered: { memories: all.map(({ id, name }, at) => ({ memory: id, text: name, kind: "fact", at })), ...(more && { next: 7 }) } }), ends: "memory.forget", press: "Delete", by: "memory" },
};

test("whatever a list is of, no two of it are called the same wherever they stand, and each row opens and ends its own", async () => {
  for (const [name, kind] of Object.entries(KINDS)) {
    const { ids, root = "", called = APART, ends, by = "", first } = kind;
    const [press, call] = ends === undefined ? [kind.press, kind.call] : [kind.press ?? words(ends as never).title, ends];
    const things = ALIKE.map((name, nth): Thing => ({ name, id: ids === "number" ? String(nth + 1) : ids ? fixtureId(ids, nth + 1) : `${root}${name}` }));
    /** What each was called, by its key. */
    let was: Map<string, string> | undefined;
    // In whatever order they come, and whichever of them come with a later page.
    for (const listed of [things, [...things].reverse()]) {
      const { ground: on, kernel } = await ground({
        [kind.reads]: (args: Json) => {
          if (!kind.isPaged || ["file", "tool"].some((of) => args[of])) return kind.answers(listed, false, args);
          const isLater = ["after", "before"].some((of) => args[of] !== undefined);
          return kind.answers(isLater ? listed.slice(2) : listed.slice(0, 2), !isLater, args);
        },
        ...(call !== undefined && call !== kind.reads && { [call]: refusal("busy", "Not now.") }),
      });
      const made = await shown(kind.view(on));
      if (kind.isPaged) for (const more of made.tagged("button").filter((it) => it.textContent === "More" && !it.hidden)) more.click();
      first?.(made);
      for (let turn = 0; turn < 5; turn++) await settle();
      const titles = (row: Page) => row.tagged("strong")[0]?.textContent ?? "";
      const rows = made.classed("row").filter((row) => /Café|Tea/.test(titles(row)));
      assert.deepEqual(rows.map(titles).sort(), [...called].sort(), name);
      const now = new Map(listed.map(({ id }, nth) => [id, titles(rows[nth] as Page)]));
      if (was) assert.deepEqual([...now].sort(), [...was].sort(), name);
      was = now;
      if (press === undefined || call === undefined) continue;
      for (const row of rows) {
        row.button(press).click();
        if (ends) row.button(`${press}: press again`).click();
        for (let turn = 0; turn < 5; turn++) await settle();
      }
      const said = kernel.asked(call).map((args) => args[by]).filter((it) => it !== undefined);
      assert.deepEqual(said, listed.map(({ id }) => id), name);
    }
  }
});

test("what is taken off a message, taken from a thread or chosen for a registry is called by itself too", async () => {
  // Files of one name in one draft: each button takes off its own.
  for (const nth of [0, 1]) {
    const { ground: on, kernel } = await ground({ "message.send": { sent: { message: "m1", seq: 1, thread: THREAD } } });
    const made = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
    for (const at of [0, 1]) {
      kernel.picked = [{ name: "report.txt", media: "text/plain", size: 1, bytes: new Uint8Array([65 + at]).buffer }];
      made.button("Attach files").click();
      for (let turn = 0; turn < 5; turn++) await settle();
    }
    const buttons = made.classed("chosen")[0]?.tagged("button") as Page[];
    assert.deepEqual(buttons.map((button) => [button.textContent, button.getAttribute("aria-label")]), ["report.txt (1 of 2)", "report.txt (2 of 2)"].map((name) => [`${name} ×`, `Take ${name} off`]));
    buttons[nth]?.click();
    made.button("Send").click();
    for (let turn = 0; turn < 5; turn++) await settle();
    const sent = kernel.asked("message.send")[0]?.attachments as { base64: string }[];
    assert.deepEqual(sent.map(({ base64 }) => atob(base64)), [nth === 0 ? "B" : "A"]);
  }

  const offers = [fixtureId("ofr", 1), fixtureId("ofr", 2)].map((offer, nth) => ({ offer, files: [{ name: ALIKE[nth], size: 1 }], from: OTHER_PERSON, to: ME, state: "offered", expires_at: nth * 1e9 }));
  const { ground: on, kernel } = await ground({
    "shared_thread.list": { threads: { more: false, threads: [{ thread: SHARED, kind: "pair", archived: false, others: [OTHER_PERSON], seated: 2 }] } },
    "file.offers": { offers: { offers } },
    "file.decline": refusal("busy", "Not now."),
  });
  const offered = await shown(files(on));
  const thread = offered.tagged("select")[0] as Page;
  thread.value = SHARED;
  thread.dispatch("change");
  for (let turn = 0; turn < 5; turn++) await settle();
  const rows = offered.classed("row").filter((row) => row.textContent.includes("Café"));
  assert.deepEqual(rows.map((row) => row.tagged("strong")[0]?.textContent), ["Café (1 byte) (1 of 2)", "Café (1 byte) (2 of 2)"]);
  for (const row of rows) await twice(row, words("file.decline").title);
  assert.deepEqual(kernel.asked("file.decline").map(({ offer }) => offer), offers.map(({ offer }) => offer));

  // A registry says which it uses by the name that one is chosen by.
  const AT = "https://registry.example";
  const keys = ALIKE.map((name, nth) => ({ entry: fixtureId("ent", nth + 11), name, kind: "registry", state: "live", placement: "authorization: Bearer {}", hosts: ["registry.example"] }));
  const { ground: uses } = await ground({ ...chosen(keys.map(({ entry }, nth) => ({ address: `${AT}:${nth + 1}`, credential: entry })), [], []), "vault.list": { entries: { entries: keys, more: false } } });
  const made = await shown(settings(uses, "registries"));
  const said = made.classed("row").flatMap((row) => /Uses (.*?)(?=First|Make first|Remove|$)/.exec(row.textContent)?.[1] ?? []);
  assert.deepEqual([...said].sort(), ["“Café (1 of 3)”", "“Café” (1 of 3)", "“Café” (2 of 3)", "“Café” (3 of 3)", "“Tea”"]);
  const options = form(made, "Choose its credential").tagged("select")[0]?.tagged("option").map((option) => [option.getAttribute("value"), option.textContent?.replace(/, may be sent to .*$/, "")]);
  assert.deepEqual(keys.map(({ entry }) => options?.find(([of]) => of === entry)?.[1]), said);
});

test("what a share names and could not be read is said to be that, and never that it is gone", async () => {
  const KEY = fixtureId("ent", 1);
  let [threads, held]: unknown[] = [refusal("unavailable", "No."), refusal("unavailable", "No.")];
  const { ground: on } = await ground({
    "vault.list": () => held,
    "shared_thread.list": () => threads,
    "share.revoke": { revoked: { share: fixtureId("shr", 1) } },
    "share.list": { shares: { more: false, offered: [], yours: [{ share: fixtureId("shr", 1), subject: KEY, audience: { thread: SHARED }, caps: {}, state: "live", used_today: 0 }] } },
  });
  const view = settings(on, "shares");
  const made = await shown(view);
  const said = () => [made.classed("row")[0]?.tagged("strong")[0]?.textContent, made.classed("setting-meta")[0]?.textContent?.replace(/ · Shared .*? · /, " · "), made.button("Try again").parentElement?.hidden];
  const unread = ["A credential that couldn’t be read", "Shareda thread that couldn’t be read · No daily limit · 0 uses today", false];
  assert.deepEqual(said(), unread);
  assert.ok(made.button("Stop sharing"));
  threads = { threads: { more: false, threads: [{ thread: SHARED, kind: "group", title: "Plans", others: [OTHER_PERSON], seated: 2, archived: false }] } };
  held = { entries: { more: false, entries: [{ entry: KEY, name: "OpenAI" }] } };
  made.button("Try again").click();
  await shown(view);
  assert.deepEqual(said(), ["OpenAI", "SharedGroup with @bob: “Plans” · No daily limit · 0 uses today", true]);
  // A later reading that fails says nothing of what an earlier one had.
  threads = held = refusal("unavailable", "No.");
  await twice(made, "Stop sharing");
  await shown(view);
  assert.deepEqual(said(), unread);
});

test("whoever was chosen and cannot be any more is not added, and is asked for again", async () => {
  const EVE = "usr_01a09fee-045b-770b-b745-a62792bb87e1";
  const here = [{ person: ME, name: "me" }, { person: OTHER_PERSON, name: "bob" }, { person: EVE, name: "eve" }];
  const everyone = { more: false, people: here };
  const sits = [ME];
  const { ground: on, kernel } = await ground({ "shared_thread.everyone": () => ({ everyone }), "shared_thread.people": () => ({ people: { more: false, people: [...sits] } }), "shared_thread.add": { seated: { person: EVE, thread: SHARED } } });
  const made = await shown(threadView(on, { kind: "group", title: "Plans", known() {}, changed() {}, update }, SHARED));
  const manage = made.classed("manage")[0] as Page & { open: boolean };
  const opens = async () => {
    manage.open = true;
    manage.dispatch("toggle");
    for (let turn = 0; turn < 6; turn++) await settle();
  };
  const [who, add] = [manage.tagged("select")[0] as Page, manage.button("Add someone")];
  const picks = (person: string) => ((who.value = person), who.dispatch("change"));
  const trouble = () => manage.classed("trouble")[0]?.textContent;
  // Bob is seated by somebody else meanwhile.
  await opens();
  picks(OTHER_PERSON);
  sits.push(OTHER_PERSON);
  await opens();
  add.click();
  await settle();
  assert.deepEqual([trouble(), kernel.asked("shared_thread.add")], ["The one you chose is no longer in the list. Choose again.", []]);
  // Eve leaves this CYFR.
  picks(EVE);
  everyone.people = here.slice(0, 2);
  await on.people.refresh();
  add.click();
  await settle();
  assert.deepEqual([trouble(), kernel.asked("shared_thread.add")], ["The one you chose is no longer in the list. Choose again.", []]);
  everyone.people = here;
  await on.people.refresh();
  await twice(manage, "Add someone", "Add @eve");
  assert.deepEqual(kernel.asked("shared_thread.add"), [{ thread: SHARED, person: EVE }]);
});

test("nobody is offered a seat before all who sit in a thread were read, and what was not read can be tried again", async () => {
  const EVE = "usr_01a09fee-045b-770b-b745-a62792bb87e1";
  let reads: (after?: string) => unknown = () => new Promise(() => {});
  const { ground: on, kernel } = await ground({
    "shared_thread.everyone": { everyone: { more: false, people: [{ person: ME, name: "me" }, { person: OTHER_PERSON, name: "bob" }, { person: EVE, name: "eve" }] } },
    "shared_thread.people": ({ after }: Json) => reads(after),
  });
  const made = await shown(threadView(on, { kind: "group", title: "Plans", known() {}, changed() {}, update }, SHARED));
  const manage = made.classed("manage")[0] as Page & { open: boolean };
  const rests = async () => {
    for (let turn = 0; turn < 8; turn++) await settle();
  };
  const words = () => (manage.tagged("select")[0] as Page).tagged("option").map((option) => option.textContent);
  const add = manage.button("Add someone");
  manage.open = true;
  manage.dispatch("toggle");
  await rests();
  // The first reading takes its time.
  assert.deepEqual([words(), add.disabled], [["Loading…"], true]);
  // One whose later page fails is no list, though its first page had somebody.
  reads = (after) => (after ? refusal("unavailable", "This CYFR is out of reach.") : { people: { more: true, people: [ME] } });
  manage.dispatch("toggle");
  await rests();
  assert.deepEqual([words(), add.disabled, manage.button("Try again").parentElement?.hidden], [["This list couldn’t be read."], true, false]);
  assert.match(manage.textContent, /This CYFR is out of reach\./);
  reads = () => ({ people: { more: false, people: [ME, OTHER_PERSON] } });
  manage.button("Try again").click();
  await rests();
  assert.deepEqual([words(), add.disabled, manage.button("Try again").parentElement?.hidden], [["Choose one", "@eve"], false, true]);
  // It was read once, and is not now: whoever sits there since would be offered.
  reads = () => refusal("unavailable", "This CYFR is out of reach.");
  manage.dispatch("toggle");
  await rests();
  assert.deepEqual([words(), add.disabled, kernel.asked("shared_thread.add")], [["This list couldn’t be read."], true, []]);
});

test("nobody is added while who sits in a thread is read again, and who was chosen is held to what that comes to", async () => {
  const EVE = "usr_01a09fee-045b-770b-b745-a62792bb87e1";
  let reads: () => unknown = () => ({ people: { more: false, people: [ME] } });
  let come: (answer: unknown) => void = () => {};
  const later = () => new Promise((resolve) => (come = resolve));
  const { ground: on, kernel } = await ground({
    "shared_thread.everyone": { everyone: { more: false, people: [{ person: ME, name: "me" }, { person: OTHER_PERSON, name: "bob" }, { person: EVE, name: "eve" }] } },
    "shared_thread.people": () => reads(),
    "shared_thread.add": { seated: { person: EVE, thread: SHARED } },
  });
  const view = threadView(on, { kind: "group", title: "Plans", known() {}, changed() {}, update }, SHARED);
  const made = await shown(view);
  const manage = made.classed("manage")[0] as Page & { open: boolean };
  const rests = async () => {
    for (let turn = 0; turn < 8; turn++) await settle();
  };
  const [who, add] = [manage.tagged("select")[0] as Page, manage.button("Add someone")];
  const words = () => who.tagged("option").map((option) => option.textContent);
  const presses = async () => {
    // A press that a browser would not let through comes to nothing either, and nor does the one after it.
    for (let times = 0; times < 2; times++) {
      add.dispatch("click");
      await rests();
    }
  };
  const opens = () => ((manage.open = true), manage.dispatch("toggle"));
  opens();
  await rests();
  who.value = OTHER_PERSON;
  who.dispatch("change");

  // Bob was seated by somebody else meanwhile, and the answer that says so takes its time.
  reads = later;
  opens();
  await rests();
  assert.deepEqual([words(), who.value, add.disabled], [["Loading…", "@bob"], OTHER_PERSON, true]);
  await presses();
  come({ people: { more: false, people: [ME, OTHER_PERSON] } });
  await rests();
  assert.deepEqual([words(), add.disabled], [["Choose one", "No longer in this list", "@eve"], false]);
  await presses();
  assert.deepEqual([kernel.asked("shared_thread.add"), manage.classed("trouble")[0]?.textContent], [[], "The one you chose is no longer in the list. Choose again."]);

  // The home goes away while the seats are read: nothing is sent, and who was chosen stays.
  who.value = EVE;
  who.dispatch("change");
  opens();
  await rests();
  view.reach(false, false);
  come({ people: { more: false, people: [ME, OTHER_PERSON] } });
  await rests();
  assert.deepEqual([words(), who.value, add.disabled], [["This list couldn’t be read.", "@eve"], EVE, true]);
  assert.match(manage.textContent, /This CYFR is out of reach\./);
  await presses();
  assert.deepEqual(kernel.asked("shared_thread.add"), []);

  // It is back, and the open list is read again by itself, also where nothing was being read as it went.
  reads = () => ({ people: { more: false, people: [ME, OTHER_PERSON] } });
  for (let times = 0; times < 2; times++) {
    view.reach(true, false);
    await rests();
    assert.deepEqual([words(), who.value, add.disabled], [["Choose one", "@eve"], EVE, false]);
    if (times > 0) break;
    view.reach(false, false);
    assert.deepEqual([words(), who.value, add.disabled], [["This list couldn’t be read.", "@eve"], EVE, true]);
  }
  await presses();
  assert.deepEqual(kernel.asked("shared_thread.add"), [{ thread: SHARED, person: EVE }]);
});

test("what can be done with who sits in a thread is as it is known to be by now: a group's, or two people's", async () => {
  const EVE = "usr_01a09fee-045b-770b-b745-a62792bb87e1";
  const { ground: on, kernel } = await ground({
    "shared_thread.everyone": { everyone: { more: false, people: [{ person: ME, name: "me" }, { person: OTHER_PERSON, name: "bob" }, { person: EVE, name: "eve" }] } },
    "shared_thread.people": { people: { more: false, people: [ME, OTHER_PERSON] } },
    "shared_thread.remove": { unseated: { open: true, person: ME, thread: SHARED } },
    "shared_thread.add": { seated: { person: EVE, thread: SHARED } },
  });
  // Opened by its address: which it is comes with the list of threads.
  const opened = async () => {
    const view = threadView(on, { known() {}, changed() {}, update }, SHARED);
    const made = await shown(view);
    const manage = made.classed("manage")[0] as Page & { open: boolean };
    manage.open = true;
    manage.dispatch("toggle");
    for (let turn = 0; turn < 8; turn++) await settle();
    const has = () => manage.tagged("button").map(({ says }) => says).filter((label) => /^(Leave|Remove|Add someone)/.test(label));
    return { view, manage, has };
  };

  const pair = await opened();
  assert.deepEqual(pair.has(), ["Leave", "Remove", "Add someone"]);
  const [who, add, leave] = [pair.manage.tagged("select")[0] as Page, pair.manage.button("Add someone"), pair.manage.button("Leave")];
  who.value = EVE;
  who.dispatch("change");
  pair.view.stands({ kind: "pair", with: OTHER_PERSON });
  assert.deepEqual([pair.has(), pair.manage.classed("row").map((one) => one.textContent)], [[], ["You", "@bob"]]);
  assert.ok(pair.manage.textContent.includes("This thread is only for the two of you."));
  // A press that was on its way as the list came adds nobody.
  add.click();
  await settle();
  assert.deepEqual([kernel.asked("shared_thread.add"), leave.isConnected], [[], false]);
  assert.equal(pair.manage.tagged("button").some(({ textContent }) => textContent === "Try again"), true);

  // A group stays as it is shown, however often the list is read: who was chosen, and a press that waits for its second.
  const group = await opened();
  const chosen = group.manage.tagged("select")[0] as Page;
  chosen.value = EVE;
  chosen.dispatch("change");
  group.manage.button("Leave").click();
  await settle();
  for (let times = 0; times < 2; times++) group.view.stands({ kind: "group", title: "Plans", others: [OTHER_PERSON], seated: 2 } as Json);
  assert.deepEqual([group.has(), chosen.value], [["Leave: press again", "Remove", "Add someone"], EVE]);
  group.manage.button("Leave: press again").click();
  await settle();
  assert.deepEqual(kernel.asked("shared_thread.remove"), [{ thread: SHARED, person: ME }]);
  for (const { view } of [pair, group]) view.end?.();
});

test("where who is here could not be read, nobody is said to have left, and an open list is read once the home is back", async () => {
  let everyone: unknown = refusal("unavailable", "This CYFR is out of reach.");
  const { ground: on, kernel } = await ground({
    "shared_thread.everyone": () => everyone,
    "shared_thread.list": { threads: { more: false, threads: [{ thread: SHARED, kind: "pair", others: [OTHER_PERSON], seated: 2, archived: false }] } },
    "shared_thread.people": { people: { more: false, people: [ME, OTHER_PERSON] } },
    "file.offers": { offers: { offers: [] } },
  });
  const view = files(on);
  const made = await shown(view);
  const thread = made.tagged("select")[0] as Page;
  thread.value = SHARED;
  thread.dispatch("change");
  await shown(view);
  const open = form(made, "Offer files to someone");
  open.open = true;
  const words = () => (open.tagged("select")[0] as Page).tagged("option").map((option) => option.textContent);
  assert.deepEqual(words(), ["This list couldn’t be read."]);
  assert.match(open.textContent, /This CYFR is out of reach\./);
  // It can be tried again, and is read by itself as well.
  open.button("Try again").click();
  await shown(view);
  assert.deepEqual(words(), ["This list couldn’t be read."]);
  everyone = { everyone: { more: false, people: [{ person: ME, name: "me" }, { person: OTHER_PERSON }] } };
  await on.people.refresh();
  for (let turn = 0; turn < 3; turn++) await shown(view);
  assert.deepEqual([words(), thread.value], [["Choose one", "Someone (…8702)"], SHARED]);
  assert.equal((open.tagged("select")[0] as Page).value, OTHER_PERSON, "there is nobody else to choose");
  // Said by a home that knows: the other one left.
  everyone = { everyone: { more: false, people: [{ person: ME, name: "me" }] } };
  await on.people.refresh();
  await shown(view);
  assert.deepEqual(words(), ["Nobody else is in this thread."]);
  assert.deepEqual(kernel.asked("file.offer"), []);
});

test("nobody is offered a seat while the home is out of reach, and who is not seated is once it is back", async () => {
  const { ground: on } = await ground();
  const view = threadView(on, { kind: "group", title: "Plans", known() {}, changed() {}, update }, SHARED, false);
  const made = await shown(view);
  const manage = made.classed("manage")[0] as Page & { open: boolean };
  const words = async () => {
    manage.open = true;
    manage.dispatch("toggle");
    for (let turn = 0; turn < 8; turn++) await settle();
    return manage.tagged("option").map((option) => option.textContent);
  };
  assert.deepEqual([await words(), manage.button("Add someone").disabled], [["This list couldn’t be read."], true]);
  view.reach(true, false);
  for (let turn = 0; turn < 8; turn++) await settle();
  assert.deepEqual([manage.tagged("option").map((option) => option.textContent), manage.button("Add someone").disabled], [["Nobody is left to add."], false]);
});

test("a title is shown without what nobody sees in it, wherever a thread is named", async () => {
  const { ground: on } = await ground();
  const made = await shown(threadView(on, { kind: "group", title: "Plans", known() {}, changed() {}, update }, SHARED));
  assert.equal(made.tagged("h1")[0]?.textContent, "Plans");
  for (const [written, seen] of [["@b\u200bob", "@bob"], ["\u202esnalP", "snalP"], ["Pl\u00adans\n\tnow", "Plans now"], ["\u2060\u3164\u2800 ", undefined], ["Café ☕", "Café ☕"]] as const) assert.equal(titled(written), seen);
});

test("who is here to choose from is read again where it could not be", async () => {
  let everyone: unknown = refusal("unavailable", "No.");
  const { ground: on } = await ground({ "shared_thread.everyone": () => everyone });
  const made = await shown(threadView(on, { kind: "group", known() {}, changed() {}, update }, SHARED));
  const manage = made.classed("manage")[0] as Page & { open: boolean };
  const words = async () => {
    manage.open = true;
    manage.dispatch("toggle");
    for (let turn = 0; turn < 5; turn++) await settle();
    return manage.tagged("option").map((option) => option.textContent);
  };
  assert.deepEqual(await words(), ["This list couldn’t be read."]);
  everyone = { everyone: { more: false, people: [{ person: ME }, { person: OTHER_PERSON, name: "bob" }, { person: OTHER_PERSON.replace(/.$/, "9"), name: "eve" }] } };
  assert.deepEqual(await words(), ["Choose one", "@eve"]);
});

test("an open group that is titled as a pair is called never looks like the pair", async () => {
  const { ground: on } = await ground();
  const pair = await shown(threadView(on, { kind: "pair", with: OTHER_PERSON, known() {}, changed() {}, update }, SHARED));
  const group = await shown(threadView(on, { kind: "group", title: "@bob", others: [OTHER_PERSON], seated: 3, known() {}, changed() {}, update }, SHARED.replace(/.$/, "1")));
  const says = (made: Page) => [made.tagged("h1")[0]?.textContent, made.classed("with")[0]?.textContent];
  assert.deepEqual([says(pair), says(group)], [["@bob", "With @bob"], ["@bob", "Group with @bob and 1 more"]]);
});

test("an Aqua without a key says so to who reads it: it is led to where a program or a key is connected, and a guest is told who can share one too", async () => {
  for (const [runs, says] of [
    [true, "Your message is in the thread. Your Aqua doesn’t have a key for this model. Connect a program or a key, then ask again."],
    [false, "Your message is in the thread. Your Aqua doesn’t have a key for this model. Connect a program or a key of your own, or ask someone with a key for this model to share access in Settings → Shares. Then ask again."],
  ] as const) {
    const { ground: on, kernel } = await ground({ "athanor.get": athanor(runs) });
    const made = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
    kernel.says(THREAD, { turn: { id: "t", state: "failed", why: "key_missing" } }, 1);
    const turn = made.classed("turn")[0] as Page;
    // Why is said once it is known what is shared with them: the words do not change under their eyes, and nothing says meanwhile that something failed.
    assert.equal(turn.textContent, "");
    await settle();
    // The way on is the same for both: either may connect something of their own.
    assert.deepEqual([turn.textContent.replace("Set up your Aqua", ""), turn.tagged("button").map(({ textContent }) => textContent)], [says, ["Set up your Aqua"]]);
  }
});

test("who writes while the program of their Aqua is being installed is told so by its maker's name for it, and that they can write again once it is there", async () => {
  const known = knownOne();
  for (const [programs, name, called] of [
    [[known], "claude-code", "Claude Code"],
    // Of two of one maker each is told apart, and one that CYFR does not know is what its person calls it.
    [[known, knownOne({ program: "work" })], "work", "Claude Code (work)"],
    [[knownOne({ program: "mine", command: "cyfr-acp mine" })], "mine", "“mine”"],
    [undefined, "claude-code", "“claude-code”"],
  ] as const) {
    const { ground: on, kernel } = await ground({ "athanor.get": athanor(true), "program.list": programs ? { programs: { programs } } : refusal("busy", "Not now.", "unavailable") });
    const made = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
    kernel.says(THREAD, { turn: { id: "t", state: "failed", why: "program_installing", program: name } }, 1);
    const turn = made.classed("turn")[0] as Page;
    // Nothing says meanwhile that something failed.
    assert.equal(turn.textContent, "");
    await turnsOf();
    const way = "Open Programs";
    assert.deepEqual([turn.textContent.replace(way, ""), turn.tagged("button").map(({ textContent }) => textContent)], [`Your message is in the thread. ${called} is being installed or updated. Write again once that’s done.`, [way]]);
  }
});

test("whoever was lent a key that is for another address is told which, and where their Aqua's model is asked", async () => {
  const lent = (name: string, ...hosts: string[]) => ({ share: fixtureId("shr", name.length), name, kind: "api_key", hosts, owner: OTHER_PERSON });
  const model = (changes?: Json) => ({
    "crew.inspect": { crew: { crew: { name: "ada", title: "Ada", revision: 1, retired: false, offered: false, release: { revision: 1 }, brain: { model: { reagent: "r:local.openai", model: "gpt-5.2" } } } } },
    "entry.inspect": { entry: { entry: "r:local.openai", active: "2.1.0", versions: [], described: { version: "2.1.0", digest: "", manifest: { needs: { api_key: { hosts: ["{base_url}"] } }, defaults: { base_url: "https://api.openai.com" } } }, ...(changes ? { changes } : {}) } },
  });
  const ELSE = " Choose a model at that address under Your Aqua, or get a key for api.openai.com. Then ask again.";
  const NONE = "Your message is in the thread. Your Aqua doesn’t have a key for this model. Connect a program or a key of your own, or ask someone with a key for this model to share access in Settings → Shares. Then ask again.";
  for (const [offered, changes, says, way] of [
    // One, by whom, and where it goes.
    [[lent("Studio’s model", "models.studio.test")], undefined, `Your Aqua couldn’t answer. There is no key for api.openai.com, the address of the model. “Studio’s model”, which @bob shares with you, is for models.studio.test.${ELSE}`, "Open Your Aqua"],
    // Several are named together.
    [[lent("Studio", "models.studio.test"), lent("GitHub", "api.github.com", "models.studio.test")], undefined, `Your Aqua couldn’t answer. There is no key for api.openai.com, the address of the model. What is shared with you (“Studio”, “GitHub”) is for models.studio.test, api.github.com.${ELSE}`, "Open Your Aqua"],
    // One that goes where the model is asked was not what was missing there: nothing is said of it.
    [[lent("Studio", "models.studio.test")], { base_url: "https://models.studio.test" }, NONE, "Set up your Aqua"],
    [[], undefined, NONE, "Set up your Aqua"],
  ] as const) {
    // Whoever runs the CYFR may be lent one too, and reads the same of it.
    for (const runs of offered.length > 0 && !changes ? [false, true] : [false]) {
      const { ground: on, kernel } = await ground({ "athanor.get": athanor(runs), "share.list": { shares: { yours: [], offered, more: false } }, ...model(changes) });
      const made = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
      kernel.says(THREAD, { turn: { id: "t", state: "failed", why: "key_missing" } }, 1);
      await settle();
      const turn = made.classed("turn")[0] as Page;
      assert.deepEqual([turn.textContent.replace(way, ""), turn.tagged("button").map(({ textContent }) => textContent)], [says, [way]]);
    }
  }
  // What cannot be read of their Aqua leaves what a missing key says.
  const { ground: on, kernel } = await ground({ "athanor.get": athanor(false), "share.list": { shares: { yours: [], offered: [lent("Studio", "models.studio.test")], more: false } }, "crew.inspect": () => Promise.reject(new Error("away")) });
  const made = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
  kernel.says(THREAD, { turn: { id: "t", state: "failed", why: "key_missing" } }, 1);
  await settle();
  assert.equal((made.classed("turn")[0] as Page).textContent.replace("Set up your Aqua", ""), NONE);
});

test("once files are chosen, or their window is put away, the message box has the keyboard again", async () => {
  const { ground: on, kernel } = await ground();
  const made = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
  const [box, attach] = [made.tagged("textarea")[0] as Page, made.button("Attach files") as unknown as Page];
  const has = () => document.activeElement as unknown as Page;
  const file = { name: "a.txt", media: "text/plain", size: 2, bytes: new Uint8Array(Buffer.from("hi")).buffer };
  // A press leaves the focus on its key. Chosen or put away, what is typed next is the message.
  for (const picked of [[file], []]) {
    kernel.picked = picked;
    attach.focus();
    attach.click();
    await settle();
    assert.equal(has(), box, picked.length ? "chosen" : "put away");
  }
  // While another window is before the page nothing is taken from it: the box has the keyboard as the page does.
  comesToFront(false);
  attach.focus();
  attach.click();
  await settle();
  assert.equal(has(), attach);
  comesToFront(true);
  assert.equal(has(), box);
  // Whoever went on to something else of the page meanwhile keeps that.
  let chosen: (files: (typeof file)[]) => void = () => {};
  kernel.pick = () => new Promise((resolve) => (chosen = resolve));
  attach.focus();
  attach.click();
  await settle();
  const send = made.button("Send") as unknown as Page;
  send.focus();
  chosen([file]);
  await settle();
  assert.equal(has(), send);
});

test("an Aqua that could not answer says why, and leads to where its person puts that right", async () => {
  const { ground: on, kernel, gone } = await ground();
  const made = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
  const told = () => (made.classed("turn")[0] as Page).textContent;
  const ends = (why: string, seq: number) => kernel.says(THREAD, { turn: { id: "t", state: "failed", why } }, seq);
  ends("key_missing", 1);
  await settle();
  assert.match(told(), /^Your message is in the thread\. Your Aqua doesn’t have a key for this model\. Connect a program or a key, then ask again\./);
  made.button("Set up your Aqua").click();
  ends("model_unknown", 2);
  assert.ok(!told().includes("Set up your Aqua"));
  made.button("Open Your Aqua").click();
  // The way to set an Aqua up goes to what is left of that, and the way to look at it to its page.
  assert.deepEqual(gone, [{ page: "settings", section: "aqua", sets: true }, { page: "settings", section: "aqua" }]);
  // What passes by itself leads nowhere, and what goes on again says nothing of the last one.
  kernel.says(THREAD, { turn: { id: "t", state: "failed" } }, 2);
  assert.equal(told(), "Your Aqua couldn’t answer.");
  ends("provider_silent", 3);
  assert.equal(told(), "Your Aqua couldn’t answer. The model’s provider didn’t answer. Ask again in a few minutes.");
  // What kept a program from it is said as the home has it.
  kernel.says(THREAD, { turn: { id: "t", state: "failed", why: "program_failed", says: "The program didn't respond in time." } }, 3);
  assert.equal(told(), "Your Aqua couldn’t answer. The program didn't respond in time. If asking again doesn’t help, check the program under Settings → Programs.Open Programs");
  ends("key_elsewhere", 4);
  assert.match(told(), /No key fits the address you set for this model\. If someone shared a key with you, they may have stopped\./);
  made.button("Add a credential").click();
  await settle();
  assert.deepEqual(kernel.hosted.at(-1), ["secret_form"]);
  kernel.says(THREAD, { turn: { id: "u", state: "working" } }, 5);
  assert.equal(told(), "Your Aqua is working…");
});

/** Who the home says something in a thread is by: Scout as themselves, and Tom Hagen as the person's Aqua. */
const SCOUT = { name: "scout", title: "Scout", as_aqua: false };
const BY_TOM = { name: "tom", title: "Tom Hagen", as_aqua: true };
/** The crew those two are of, as every page knows it once it was read. */
const crewOfTwo = () => crewed([{ name: "scout", title: "Scout" }, { name: "tom", title: "Tom Hagen" }], "tom");

test("what the home says in an Aqua's place, since no turn can begin, is said in the page's words, with the way to who is nobody yet", async () => {
  const { ground: on, kernel, gone } = await ground();
  // Nobody is the Aqua as far as any page has read.
  crewed([], undefined);
  const view = threadView(on, { listed: { id: THREAD, kind: "workspace" as const, title: "Today", archived: false, at: 1 }, known() {}, changed() {}, update }, THREAD);
  const made = await shown(view);
  const lines = () => (made.classed("said")[0] as Page).children.map((line) => [(line as Page).getAttribute("class"), (line as Page).textContent]);
  kernel.says(THREAD, { message: { id: "m1", at: 1, author: { person: ME }, body: "What is due?" } }, 1);
  // The home's own words are for where nothing else has any: here the reason is said as every other is.
  kernel.says(THREAD, { message: { id: "m2", at: 2, author: { aqua: ME }, body: "Nobody answers yet.", waits: "nobody" } }, 2);
  assert.deepEqual(lines()[1], ["home waits", "Your Aqua isn’t set up yet. Your message is kept, and is answered once it is.Set up your Aqua"]);
  made.button("Set up your Aqua").click();
  assert.deepEqual(gone.at(-1), { page: "settings", section: "aqua", sets: true });
  // Whoever is the Aqua and cannot begin is named, and nothing is theirs to put right. The home says of nobody that they wait: it is who answers here, by what they are called once that is read.
  kernel.says(THREAD, { message: { id: "m3", at: 3, author: { aqua: ME }, body: "Not now.", waits: "not_begun" } }, 3);
  assert.deepEqual(lines()[2], ["home waits", "Your Aqua can’t start right now. Your message is kept and will be answered as soon as possible."]);
  crewOfTwo();
  assert.deepEqual(lines()[2], ["home waits", "Tom Hagen can’t start right now. Your message is kept and will be answered as soon as possible."]);
  view.end?.();
});

test("an answer that somebody else gave as the Aqua than the page takes for it has the crew read again, once, and the line one writes into names them", async () => {
  // The role went from Tom Hagen to Scout in another window, which this page did not hear of.
  const now = { aqua: { text: "You are Aqua.", tools: [], revision: 2, shipped: true, is: "scout" }, members: [member("scout", "Scout", { program: { name: "claude-code" } }), member("tom", "Tom Hagen", { program: { name: "claude-code" } })] };
  const { ground: on, kernel } = await ground({ "crew.list": { crew: now } });
  crewOfTwo();
  const view = threadView(on, { listed: { id: THREAD, kind: "workspace" as const, title: "Today", archived: false, at: 1 }, known() {}, changed() {}, update }, THREAD);
  const made = await shown(view);
  const asks = () => made.classed("composer")[0]?.tagged("textarea")[0]?.getAttribute("placeholder");
  const turns = (id: string, state: string, by: Json, seq: number) => kernel.says(THREAD, { turn: { id, state, by } }, seq);
  assert.equal(asks(), "Say something to Tom Hagen");
  // What the one it takes for the Aqua answers has nothing read.
  turns("t1", "working", BY_TOM, 1);
  turns("t1", "answered", BY_TOM, 2);
  for (let turn = 0; turn < 6; turn++) await settle();
  assert.deepEqual([kernel.asked("crew.list"), asks()], [[], "Say something to Tom Hagen"]);
  // Scout answers as the Aqua: the crew is read, and the line names who answers from then on.
  const scout = { name: "scout", title: "Scout", as_aqua: true };
  turns("t2", "working", scout, 3);
  for (let turn = 0; turn < 6; turn++) await settle();
  assert.deepEqual([kernel.asked("crew.list").length, asks()], [1, "Say something to Scout"]);
  // Nothing more is read for that turn, nor for the next by the one the page takes for it by now.
  turns("t2", "answered", scout, 4);
  turns("t3", "working", scout, 5);
  for (let turn = 0; turn < 6; turn++) await settle();
  assert.equal(kernel.asked("crew.list").length, 1);
  // One of the crew who answers as themselves, in a thread of their own, is nobody's Aqua, and nothing is read for that.
  turns("t4", "working", { name: "tom", title: "Tom Hagen", as_aqua: false }, 6);
  for (let turn = 0; turn < 6; turn++) await settle();
  assert.equal(kernel.asked("crew.list").length, 1);
  view.end?.();
});

test("where this CYFR itself is at fault, whoever administers it is told what to look at, and anybody else whom to tell", () => {
  for (const [why, then] of [["nothing_runs", "If that doesn’t help"], ["fault", "If it happens again"]] as const) {
    assert.ok(unanswered(why, true, "Your Aqua").says.endsWith(`${then}, run cyfr access status on the computer CYFR runs on.`), why);
    assert.ok(unanswered(why, false, "Your Aqua").says.endsWith(`${then}, tell an administrator.`), why);
  }
});

test("who used a share is said of the share that was pressed last, under what it is of, and a key that is shared on a later page of the list counts", async () => {
  const [ONE, TWO, KEY] = [fixtureId("shr", 1), fixtureId("shr", 2), fixtureId("ent", 1)];
  const mine = (share: string, audience: Json) => ({ share, subject: KEY, audience, caps: {}, state: "live", used_today: 1 });
  const uses: Record<string, (answer: Json) => void> = {};
  const { ground: on } = await ground({
    "vault.list": { entries: { entries: [{ entry: KEY, name: "OpenAI", kind: "api_key", hosts: ["api.openai.com"], default: false, disclosable: false, revision: 1, state: "live" }], more: false } },
    "share.list": ({ share }: Json) => (share ? new Promise((answer) => (uses[share] = answer)) : { shares: { more: false, offered: [], yours: [mine(ONE, { everyone: {} }), mine(TWO, { person: OTHER_PERSON })] } }),
  });
  const made = await shown(settings(on, "shares"));
  const [first, second] = made.classed("row").filter((row) => row.tagged("button").some(({ textContent }) => textContent === "Who used it")) as [Page, Page];
  const shown_ = () => made.classed("setting-detail")[0]?.textContent;
  first.button("Who used it").click();
  await settle();
  second.button("Who used it").click();
  await settle();
  // The first answers late: it is the second that was asked for, and nothing is shown of either until that one comes.
  uses[ONE]?.({ uses: { share: ONE, uses: [{ person: ME, count: 3 }] } });
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.equal(shown_(), "");
  uses[TWO]?.({ uses: { share: TWO, uses: [] } });
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.match(shown_() ?? "", /^Used today: “OpenAI”Shared with @bob\.No one has used this share today\.$/);

  // What is shared with somebody stands on whichever page of the list: all of them are read before it is said that no key goes to a service.
  const offer = (n: number) => ({ share: fixtureId("shr", n), name: `K${n}`, kind: "api_key", hosts: n === 40 ? ["api.openai.com"] : ["other.example"], owner: OTHER_PERSON });
  const kernel = new FakeKernel({
    "vault.list": { entries: { entries: [], more: false } },
    "share.list": ({ after }: Json) => ({ shares: after === undefined ? { yours: [], offered: [offer(1)], more: true } : { yours: [], offered: [offer(40)], more: false } }),
  });
  const has = await keyFor({ kernel: kernel.as });
  assert.deepEqual([has && "service" in has && has.service.name, kernel.asked("share.list")], ["openai", [{}, { after: fixtureId("shr", 1) }]]);
});

test("a name the page makes for somebody new is never longer than a name may be, with its number", () => {
  const long = "a".repeat(64);
  assert.deepEqual([nameFor("Ada", []), nameFor("Ada", ["ada"]), nameFor("Ada L.", ["ada-l", "ada-l-2"])], ["ada", "ada-2", "ada-l-3"]);
  // One that is as long as a name may be has its number in the place of its last letters.
  assert.deepEqual([nameFor(long, []), nameFor(long, [long]), nameFor(long, [long, `${"a".repeat(62)}-2`])], [long, `${"a".repeat(62)}-2`, `${"a".repeat(62)}-3`]);
  assert.ok([long, ...Array.from({ length: 12 }, (_, nth) => nameFor(long, [long, ...Array.from({ length: nth }, (_, at) => `${"a".repeat(at + 2 < 10 ? 62 : 61)}-${at + 2}`)]))].every(({ length }) => length <= 64));
});

test("the row of whoever uses a model goes by where that model is asked by now, as the head of the page does, and offers the short key form for a service's own address alone", async () => {
  // The reagent is set to ask an OpenAI-compatible service of its person's own.
  const elsewhere = { "entry.inspect": ({ entry }: Json) => ({ entry: { entry, active: "2.1.0", versions: [], changes: { base_url: "https://models.studio.test/v1" }, described: { version: "2.1.0", digest: "", manifest: { needs: { api_key: { hosts: ["{base_url}"] } }, defaults: { base_url: "https://api.openai.com" } } } } }) };
  const ada = member("ada", "Ada", { model: { reagent: "r:local.openai", model: "gpt-5.2" } });
  const rowOfAda = ({ rows }: Awaited<ReturnType<typeof aquaPage>>) => rows().find(([title]) => title === "Ada")?.filter((_, at) => at !== 2);
  // A key for that address is one: the row says so, as the head says Ready.
  const fits = await aquaPage({ crew: [ada], keys: [stored(2, "studio", { hosts: ["models.studio.test"] })], more: elsewhere });
  assert.deepEqual([fits.ready(), rowOfAda(fits)], ["Ready", ["Ada", ["Aqua", "Key added"], ["Change Ada’s avatar", "Change"]]]);
  fits.view.end?.();
  // A key for the service's own address is none for it, and the short form would add another such: the way is to the credentials.
  const stock = await aquaPage({ crew: [ada], keys: [stored(2, "openai", { hosts: ["api.openai.com"] })], more: elsewhere });
  assert.deepEqual(rowOfAda(stock), ["Ada", ["Aqua", "No key"], ["Change Ada’s avatar", "Credentials", "Change"]]);
  stock.view.end?.();
});

test("a key that several people share names none of them, and whoever is added beside an Aqua of another screen is not said to be it", async () => {
  const [ADA, BOB] = [fixtureId("usr", 1), fixtureId("usr", 2)];
  const offer = (n: number, owner: string, hosts = ["api.openai.com"]) => ({ share: fixtureId("shr", n), name: "OpenAI", kind: "api_key", hosts, owner });
  const found = async (offered: Json[]) => {
    const kernel = new FakeKernel({ "vault.list": { entries: { entries: [], more: false } }, "share.list": { shares: { yours: [], offered, more: false } } });
    const has = await keyFor({ kernel: kernel.as });
    return has && keySays(has, (person) => (person === ADA ? "@ada" : "@bob"));
  };
  // One person alone shares one that fits: it is theirs. Of two the home chooses, and no page says whose it takes.
  assert.equal(await found([offer(1, ADA)]), "@ada shares a key for OpenAI with you. Use it, and your Aqua can reply.");
  assert.equal(await found([offer(1, ADA), offer(2, ADA)]), "@ada shares a key for OpenAI with you. Use it, and your Aqua can reply.");
  assert.equal(await found([offer(1, ADA), offer(2, BOB)]), "A key for OpenAI is shared with you. Use it, and your Aqua can reply.");
  // Nobody was the Aqua as the crew was read, and another screen added one before this one: the new member has no role, and nothing says they have.
  const kernel = new FakeKernel({
    "crew.list": { crew: { aqua: { text: "", tools: [], revision: 1, shipped: true }, members: [] } },
    "crew.inspect": refusal("crew_member_not_found", "Nobody in your crew has that name.", "not_found"),
    "crew.set": { set: { revision: 1 } },
    "crew.make_aqua": { changed: { is: "ada" } },
  });
  assert.deepEqual([await uses({ kernel: kernel.as }, { model: { reagent: "r:local.openai", model: "gpt-5.2" } } as never, "OpenAI"), kernel.asked("crew.make_aqua")], [false, [{ name: "openai" }]]);
});

test("whoever uses a program or a key is found by that alone: the Aqua stays, the first of the crew who does is made it as they are, and only where nobody does is one added", async () => {
  const one = (name: string, title: string, brain: Json, more: Json = {}) => member(name, title, brain, more);
  const [CLAUDE, CODEX] = [{ program: { name: "claude-code" } }, { program: { name: "openai-codex" } }];
  const press = async (members: Json[], is: string | undefined, brain: Json, called: string) => {
    const kernel = new FakeKernel({
      "crew.list": { crew: { aqua: { text: "", tools: [], revision: 1, shipped: true, ...(is !== undefined && { is }) }, members } },
      "crew.inspect": refusal("crew_member_not_found", "Nobody in your crew has that name.", "not_found"),
      "crew.set": { set: { revision: 1 } },
      "crew.make_aqua": { made: {} },
    });
    const given = await uses({ kernel: kernel.as }, brain as never, called);
    return [given, kernel.asked("crew.set").map(({ name, title }) => [name, title]), kernel.asked("crew.make_aqua")];
  };
  const tom = one("tom", "Tom Hagen", { program: { name: "claude-code", model: "sonnet" } });
  const luca = one("luca", "Luca", { program: { name: "openai-codex", model: "gpt-5.2", effort: "high", access: "full" } });
  // The Aqua uses it, with a model of their own: nothing changes, and nobody is added beside them.
  assert.deepEqual(await press([tom, luca], "tom", CLAUDE, "Claude Code"), [{ title: "Tom Hagen", isNew: false, hasOwn: false, isAdded: false }, [], []]);
  // One of the crew uses it, with a model, an effort and an access of their own: they are made the Aqua as they are.
  assert.deepEqual(await press([tom, luca], "tom", CODEX, "OpenAI Codex"), [{ title: "Luca", isNew: true, hasOwn: false, isAdded: false }, [], [{ name: "luca", was: "tom" }]]);
  // Where two do, it is the first of them, and the one who is the Aqua before any other.
  const sonny = one("sonny", "Sonny", CODEX);
  assert.deepEqual(await press([tom, luca, sonny], "tom", CODEX, "OpenAI Codex"), [{ title: "Luca", isNew: true, hasOwn: false, isAdded: false }, [], [{ name: "luca", was: "tom" }]]);
  assert.deepEqual(await press([tom, luca, sonny], "sonny", CODEX, "OpenAI Codex"), [{ title: "Sonny", isNew: false, hasOwn: false, isAdded: false }, [], []]);
  // A key is the key of its reagent, whichever model and version one of them has.
  const ada = one("ada", "Ada", { model: { reagent: "r:local.openai:2.0.3", model: "gpt-5.2-mini" } });
  assert.deepEqual(await press([tom, ada], "tom", { model: { reagent: "r:local.openai", model: "gpt-5.2" } }, "OpenAI"), [{ title: "Ada", isNew: true, hasOwn: false, isAdded: false }, [], [{ name: "ada", was: "tom" }]]);
  assert.deepEqual((await press([tom, ada], "tom", { model: { reagent: "r:local.openrouter", model: "x" } }, "OpenRouter")).slice(0, 2), [{ title: "OpenRouter", isNew: true, hasOwn: false, isAdded: true }, [["openrouter", "OpenRouter"]]]);
  // Whoever is retired uses nothing, and only where nobody else does is one added: the first of all has the role by that.
  assert.deepEqual(await press([tom, one("luca", "Luca", CODEX, { retired: true })], "tom", CODEX, "OpenAI Codex"), [{ title: "OpenAI Codex", isNew: true, hasOwn: false, isAdded: true }, [["openai-codex", "OpenAI Codex"]], [{ name: "openai-codex", was: "tom" }]]);
  assert.deepEqual(await press([], undefined, CODEX, "OpenAI Codex"), [{ title: "OpenAI Codex", isNew: true, hasOwn: false, isAdded: true }, [["openai-codex", "OpenAI Codex"]], [{ name: "openai-codex" }]]);
  // Whoever is found has a name of their person's choosing, and may have instructions of their own: what is said after the press goes by both.
  const own = one("luca", "Luca", CODEX, { text: "You write code." });
  const [given] = await press([tom, own], "tom", CODEX, "OpenAI Codex");
  assert.deepEqual(given, { title: "Luca", isNew: true, hasOwn: true, isAdded: false });
  assert.equal(madeAqua("Luca", given as never), "Luca is your Aqua from your next message. When Luca answers as your Aqua, your Aqua’s instructions apply, not Luca’s own.");
  assert.equal(madeAqua("OpenAI Codex", { hasOwn: false, isAdded: true }), "OpenAI Codex is your Aqua from your next message. You can change that name under Settings → Your Aqua.");
  assert.equal(madeAqua("Luca"), "Luca is your Aqua from your next message.");
});

test("once something is connected the first step is its one ticked line, which a press opens again, and the keyboard is in the first field of the second", async () => {
  const nameOf = (made: Page) => form(made, "Add a crew member").tagged("input")[0] as Page;
  /** The first step: whether what there is to connect is in sight, and the key that shows or hides it, as it is told. */
  const firstOf = ({ part }: Awaited<ReturnType<typeof aquaPage>>) => {
    const step = part("aqua-connect");
    const opens = step.tagged("button").find((one) => one.hasAttribute("aria-expanded")) as Page;
    return { opens, stands: [step.getAttribute("data-stands"), step.classed("connects")[0]?.hidden, opens.hidden, opens.textContent, opens.getAttribute("aria-expanded"), opens.getAttribute("aria-label")] };
  };
  // With nothing connected all of it is there, and nothing folds it.
  const bare = await aquaPage();
  assert.deepEqual(firstOf(bare).stands.slice(0, 3), ["now", false, true]);
  // A key is added from its row: the step folds, and its person is where the first of the crew is named.
  const add = bare.made.tagged("button").find((one) => one.getAttribute("aria-label") === "Add a key for OpenAI") as Page;
  add.focus();
  add.click();
  bare.held.keys = [stored(2, "openai", { hosts: ["api.openai.com"] })];
  await turnsOf();
  assert.deepEqual(firstOf(bare).stands, ["done", true, false, "Show", "false", "Show what you can connect"]);
  assert.deepEqual([bare.part("aqua-crew").getAttribute("data-stands"), document.activeElement === (nameOf(bare.made) as unknown)], ["now", true]);
  // A press opens it again, and another folds it.
  firstOf(bare).opens.click();
  assert.deepEqual(firstOf(bare).stands, ["done", false, false, "Hide", "true", "Hide what you can connect"]);
  assert.match(rowOf(bare.made, "OpenAI key").textContent, /Key added/);
  firstOf(bare).opens.click();
  assert.equal(firstOf(bare).stands[1], true);
  bare.view.end?.();
  // Whoever finds something connected as they come, with the keyboard nowhere, is there too.
  Object.assign(document, { activeElement: document.body });
  const come = await aquaPage({ programs: [knownOne()] });
  assert.deepEqual([firstOf(come).stands.slice(0, 2), document.activeElement === (nameOf(come.made) as unknown)], [["done", true], true]);
  come.view.end?.();
  // A key's form ends as its person goes to sign, and the page hears of the key once that is done. Whoever came for a key, with the step open for them, is at what is left all the same.
  const signs = await aquaPage({ to: "keys" });
  await turnsOf();
  signs.kernel.comes = { state: "signing" };
  (document.activeElement as unknown as Page).click();
  await turnsOf();
  assert.deepEqual([signs.kernel.hosted, firstOf(signs).stands.slice(0, 2)], [[["secret_form", "openai"]], ["now", false]]);
  Object.assign(document, { activeElement: document.body });
  signs.held.keys = [stored(2, "openai", { hosts: ["api.openai.com"] })];
  comesToFront(false);
  comesToFront(true);
  await turnsOf();
  assert.deepEqual([firstOf(signs).stands.slice(0, 3), document.activeElement === (nameOf(signs.made) as unknown)], [["done", true, false], true]);
  // So is whoever adds a second one from the step they opened again.
  firstOf(signs).opens.click();
  signs.made.tagged("button").find((one) => one.getAttribute("aria-label") === "Add a key for OpenRouter")?.click();
  await turnsOf();
  Object.assign(document, { activeElement: document.body });
  signs.held.keys = [...signs.held.keys, stored(3, "router", { hosts: ["openrouter.ai"] })];
  comesToFront(false);
  comesToFront(true);
  await turnsOf();
  assert.deepEqual([firstOf(signs).stands.slice(0, 2), document.activeElement === (nameOf(signs.made) as unknown)], [["done", true], true]);
  signs.view.end?.();
  // Nobody is taken from what they are at. Whoever is at something of the first step as a key comes from elsewhere keeps the step open, and whoever is elsewhere on the page stays there as it folds.
  for (const [where, folded] of [["step", false], ["form", true]] as const) {
    const at = await aquaPage();
    const held = (where === "step" ? at.made.tagged("button").find((one) => one.getAttribute("aria-label") === "Add a key for OpenAI") : form(at.made, "Add a crew member").tagged("summary")[0]) as Page;
    held.focus();
    at.held.keys = [stored(3, "router", { hosts: ["openrouter.ai"] })];
    comesToFront(false);
    comesToFront(true);
    await turnsOf();
    const now = document.activeElement as unknown as Page;
    assert.deepEqual([firstOf(at).stands.slice(0, 2), where === "step" ? now.getAttribute("aria-label") : now.tagName], [["done", folded], where === "step" ? "Add a key for OpenAI" : "summary"], where);
    at.view.end?.();
  }
});

test("whoever comes to set their Aqua up with something connected is at the second step, with the keyboard in its form, and nobody else is", async () => {
  const nameOf = (made: Page) => form(made, "Add a crew member").tagged("input")[0] as Page;
  // A program is ready and nobody is the Aqua: what is left is adding the first of the crew.
  const come = await aquaPage({ to: "crew", programs: [knownOne()] });
  assert.deepEqual([come.ready(), come.part("aqua-crew").getAttribute("data-stands"), document.activeElement === (nameOf(come.made) as unknown)], ["Not set up", "now", true]);
  come.view.end?.();
  // With nothing connected the first step is what is next, and the form takes nothing.
  const bare = await aquaPage({ to: "crew" });
  assert.deepEqual([bare.part("aqua-crew").getAttribute("data-stands"), document.activeElement === (nameOf(bare.made) as unknown)], ["later", false]);
  bare.view.end?.();
  // Where somebody is the Aqua already there is no second step, and nothing is taken.
  const set = await aquaPage({ to: "crew", programs: [knownOne()], brain: { program: { name: "claude-code" } } });
  assert.equal([...set.made.tagged("input")].some((one) => (one as unknown) === document.activeElement), false);
  set.view.end?.();
});

test("a question whose turn was stopped says so where it stands, whatever is asked after it and however often the thread is read", async () => {
  const { ground: on, kernel } = await ground();
  const asks = (nth: number, body: string) => ({ message: { id: `m${nth}`, at: nth, author: { person: ME }, body } });
  const lines = (made: Page) => (made.classed("said")[0] as Page).children.map((line) => (line as Page).textContent.replace(/Copy$/, ""));
  const [ONE, OTHER] = ["Your Aqua was stopped before answering.", "Scout was stopped before answering."];
  const reads = () => {
    kernel.says(THREAD, asks(1, "What is due?"), 1);
    kernel.says(THREAD, { turn: { id: "t", state: "stopped" } }, 3);
    kernel.says(THREAD, asks(2, "And tomorrow?"), 4);
  };
  const view = threadView(on, { known() {}, changed() {}, update }, THREAD);
  const made = await shown(view);
  kernel.says(THREAD, asks(1, "What is due?"), 1);
  kernel.says(THREAD, { turn: { id: "t", state: "working" } }, 2);
  assert.deepEqual(lines(made), ["What is due?"]);
  reads();
  kernel.says(THREAD, { turn: { id: "u", state: "working" } }, 5);
  assert.deepEqual([lines(made), made.classed("turn")[0]?.textContent], [["What is due?", ONE, "And tomorrow?"], "Your Aqua is working…"]);
  kernel.says(THREAD, { turn: { id: "u", state: "stopped", by: SCOUT } }, 6);
  assert.deepEqual([lines(made), made.classed("turn")[0]?.textContent], [["What is due?", ONE, "And tomorrow?", OTHER], ""]);
  view.end?.();
  // Its person comes back: the home says of each turn how it changed last, at its place.
  const again = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
  reads();
  assert.deepEqual(lines(again), ["What is due?", ONE, "And tomorrow?"]);
});

test("who answers next in the thread of one of the crew is said by how they stand now, and an old answer only says who gave it", async () => {
  const { ground: on, kernel } = await ground();
  crewOfTwo();
  const listed = { id: THREAD, kind: "crew" as const, member: "scout", title: "Finds", archived: false, at: 1 };
  const retired = { ...listed, retired: true };
  const reads: string[] = [];
  const view = threadView(on, { listed: retired, known() {}, stale: () => void reads.push(THREAD), changed() {}, update }, THREAD);
  const made = await shown(view);
  const told = () => (made.classed("turn")[0] as Page).textContent;
  const INSTEAD = "Scout is retired. Your Aqua answers here instead.";
  // Before anything is said, whoever answered last.
  assert.equal(told(), INSTEAD);
  kernel.says(THREAD, { turn: { id: "t", state: "answered", by: SCOUT } }, 1);
  assert.equal(told(), INSTEAD);
  // Whoever is at work is said by their own name, as the Aqua too.
  kernel.says(THREAD, { turn: { id: "u", state: "working", by: BY_TOM } }, 2);
  assert.equal(told(), `${INSTEAD} Tom Hagen is working…`);
  kernel.says(THREAD, { turn: { id: "u", state: "answered", by: BY_TOM } }, 3);
  // They are brought back: that an Aqua gave the last answer says nothing of the next.
  view.stands({ listed });
  assert.equal(told(), "");
  kernel.says(THREAD, { turn: { id: "v", state: "working", by: SCOUT } }, 4);
  assert.equal(told(), "Scout is working…");
  kernel.says(THREAD, { turn: { id: "v", state: "failed", by: SCOUT, why: "told_to_wait" } }, 5);
  assert.match(told(), /^Scout couldn’t answer\. /);
  assert.deepEqual(reads, []);
  // They were retired elsewhere since, which the turn that begins shows: the list is read again, once.
  kernel.says(THREAD, { turn: { id: "w", state: "working", by: BY_TOM } }, 6);
  kernel.says(THREAD, { turn: { id: "w", state: "waiting", by: BY_TOM } }, 7);
  assert.deepEqual(reads, [THREAD]);
});

test("a turn that waits for its person says so, and is stopped only while it goes on", async () => {
  const { ground: on, kernel } = await ground({ "thread.stop": { stopped: { turn: "t" } } });
  const pressed: unknown[] = [];
  const made = await shown(threadView({ ...on, answers: (way) => void pressed.push(way) }, { known() {}, changed() {}, update }, THREAD));
  const turn = made.classed("turn")[0] as Page;
  const stands = () => [turn.textContent, made.button("Stop").hidden, made.classed("answering")[0]?.hidden];
  const WAITS = "Your Aqua is waiting for your answer.Answer";
  kernel.says(THREAD, { turn: { id: "t", state: "working" } }, 2);
  assert.deepEqual(stands(), ["Your Aqua is working…", false, false]);
  kernel.says(THREAD, { turn: { id: "t", state: "waiting" } }, 3);
  assert.deepEqual(stands(), [WAITS, false, false]);
  // What was put off is asked again from here.
  const way = turn.button("Answer");
  way.click();
  assert.deepEqual([pressed.length, pressed[0] === way], [1, true]);
  made.button("Stop").click();
  await settle();
  assert.deepEqual(kernel.asked("thread.stop"), [{ thread: THREAD }]);
  // Nothing of one that ended there runs, so there is nothing to stop.
  kernel.says(THREAD, { turn: { id: "u", state: "paused" } }, 5);
  assert.deepEqual(stands(), [WAITS, true, false]);
  made.button("Hide messages").click();
  assert.equal(made.classed("pane-toggle")[0]?.getAttribute("title"), "Your Aqua is waiting for your answer");
  // Another is asked meanwhile, and answered or not: that one waits still, and only what goes on is stopped.
  made.classed("pane-toggle")[0]?.click();
  kernel.says(THREAD, { turn: { id: "v", state: "working" } }, 7);
  assert.deepEqual(stands(), ["Your Aqua is working…", false, false]);
  kernel.says(THREAD, { turn: { id: "v", state: "answered" } }, 9);
  assert.deepEqual(stands(), [WAITS, true, false]);
  kernel.says(THREAD, { turn: { id: "w", state: "failed", why: "told_to_wait" } }, 11);
  assert.match(turn.textContent, /^Your Aqua couldn’t answer\. .*Your Aqua is waiting for your answer\.Answer$/);
  assert.equal(made.button("Stop").hidden, true);
  // The answer takes it up, and once it is over nothing waits.
  kernel.says(THREAD, { turn: { id: "u", state: "working" } }, 12);
  assert.deepEqual(stands(), ["Your Aqua is working…", false, false]);
  kernel.says(THREAD, { turn: { id: "u", state: "answered" } }, 14);
  assert.deepEqual(stands(), ["", true, true]);
});

test("each answer has the face of whoever gave it, and so has who is at work, with bubbles until they wait for their person", async () => {
  const { ground: on, kernel } = await ground();
  const listed = { id: THREAD, kind: "crew" as const, member: "scout", title: "Finds", archived: false, at: 1 };
  const made = await shown(threadView(on, { listed, known() {}, changed() {}, update }, THREAD));
  /** Whose face an element has: Aqua's is drawn there, and one of the crew's is a picture that says nothing. */
  const faceIn = (within: Page) => within.children.filter((one): one is Page => typeof one !== "string" && one.classList.contains("face")).map((face) => (face.classList.contains("aqua-face") ? "aqua" : `${face.tagName}${face.getAttribute("alt")}`));
  const lines = () => (made.classed("said")[0] as Page).children.map((line) => [(line as Page).getAttribute("data-by"), ...faceIn(line as Page)]);
  const [at] = made.classed("answering") as [Page];
  const works = () => [at.hidden, ...faceIn(at), !(at.classed("bubbles")[0] as Page | undefined)?.hasAttribute("hidden")];
  const tells = (id: string, seq: number, author: object, by?: object) => kernel.says(THREAD, { message: { id, body: id, at: seq, author, ...(by && { by }) } }, seq);
  const turns = (state: string, seq: number, begun: number, more: object = {}) => kernel.says(THREAD, { turn: { id: idAt("turn", begun), state, ...more } }, seq);
  assert.equal(at.hidden, true);
  tells("find it", 1, { person: ME });
  turns("working", 2, 1, { by: SCOUT });
  assert.deepEqual(works(), [false, "img", true]);
  turns("waiting", 3, 1, { by: SCOUT });
  assert.deepEqual(works(), [false, "img", false]);
  tells("found", 4, { aqua: ME }, SCOUT);
  turns("answered", 5, 1, { by: SCOUT });
  assert.equal(at.hidden, true);
  // Whoever is the Aqua has their own face there too, and Aqua's stands where the home names nobody.
  tells("and you?", 6, { person: ME });
  turns("working", 7, 6, { by: BY_TOM });
  assert.deepEqual(works(), [false, "img", true]);
  tells("here", 8, { aqua: ME }, BY_TOM);
  turns("answered", 9, 6, { by: BY_TOM });
  tells("and now?", 10, { person: ME });
  turns("working", 11, 10);
  assert.deepEqual(works(), [false, "aqua", true]);
  tells("nothing", 12, { aqua: ME });
  tells("It was updated.", 13, { home: {} });
  assert.deepEqual(lines(), [["You"], ["Scout", "img"], ["You"], ["Tom Hagen", "img"], ["You"], ["Your Aqua", "aqua"], ["This CYFR"]]);
});

test("a thread with one of the crew speaks of who answers there, in what is asked, said and placed, and of one's Aqua once that one is retired", async () => {
  const { ground: on, kernel } = await ground({ "tile.list": { tiles: { tiles: [] } } });
  crewOfTwo();
  const listed = { id: THREAD, kind: "crew" as const, member: "scout", title: "Finds", archived: false, at: 1 };
  const view = threadView(on, { listed, fresh: true, known() {}, changed() {}, update }, THREAD);
  const made = await shown(view);
  const asks = () => made.classed("composer")[0]?.tagged("textarea")[0]?.getAttribute("placeholder");
  const blank = made.classed("message-empty")[0] as Page;
  assert.deepEqual([asks(), blank.hidden, blank.textContent], ["Say something to Scout", false, "No messages yetSend a message to start working with Scout."]);
  const says = (id: string, seq: number, by: object = SCOUT) => kernel.says(THREAD, { message: { id, body: id, at: seq, author: { aqua: ME }, by } }, seq);
  const turns = (state: string, seq: number, begun: number, more: object = {}) => kernel.says(THREAD, { turn: { id: idAt("turn", begun), state, ...more } }, seq);
  const by = () => (made.classed("said")[0] as Page).children.map((line) => (line as Page).getAttribute("data-by") ?? (line as Page).classed("by")[0]?.textContent);
  // What is held may begin in the midst of a turn: how that ends says whose it was.
  says("m1", 1);
  turns("answered", 2, 0, { by: SCOUT });
  turns("working", 3, 3, { by: SCOUT });
  // While the messages are out of sight, who is at work is said at the way back to them.
  made.button("Hide messages").click();
  assert.equal(made.classed("pane-toggle")[0]?.getAttribute("title"), "Scout is working");
  made.classed("pane-toggle")[0]?.click();
  kernel.says(THREAD, { tile: { id: fixtureId("til", 1), tile_kind: "task", title: "Water them", at: 4, author: { aqua: ME }, by: SCOUT } }, 4);
  says("m2", 5);
  turns("answered", 6, 3, { by: SCOUT });
  // Retired, whoever is their person's Aqua answers from then on, by their own name: what Scout said stays Scout's.
  view.stands({ listed: { ...listed, retired: true } });
  assert.equal(asks(), "Say something to Tom Hagen");
  turns("working", 7, 7, { by: BY_TOM });
  says("m3", 8, BY_TOM);
  assert.deepEqual(by(), ["Scout", "Scout", "Scout", "Tom Hagen"]);
  view.stands({ listed });
  assert.equal(asks(), "Say something to Scout");
  view.end?.();

  const own = await shown(threadView(on, { listed: { id: THREAD, kind: "workspace", title: "Plans", archived: false, at: 1 }, known() {}, changed() {}, update }, THREAD));
  assert.equal(own.classed("composer")[0]?.tagged("textarea")[0]?.getAttribute("placeholder"), "Say something to Tom Hagen");
});

test("each message shows when it was said, and the first of a day on which day", async () => {
  const at = (day: number, hour: number, minute: number) => new Date(2026, 11, day, hour, minute).getTime();
  const time = (of: number) => new Date(of).toLocaleTimeString(undefined, { timeStyle: "short" });
  for (const thread of [THREAD, SHARED]) {
    const { ground: on, kernel } = await ground({ "tile.list": { tiles: { tiles: [] } } });
    const made = await shown(threadView(on, { known() {}, changed() {}, update }, thread));
    const says = (seq: number, of: number, author: object) => kernel.says(thread, { message: { id: `m${seq}`, body: "Hello", at: of, author } }, seq);
    // The second is heard before the first: what stands first of a day says that, however it came.
    const [first, second, third, next] = [at(29, 9, 5), at(29, 9, 6), at(29, 23, 59), at(30, 0, 1)];
    says(2, second, { aqua: ME });
    says(1, first, { person: thread === SHARED ? OTHER_PERSON : ME });
    says(3, third, { person: ME });
    says(4, next, { aqua: ME });
    const shows = () => (made.classed("said")[0] as Page).children.map((line) => (line as Page).getAttribute("data-at") ?? (line as Page).classed("by")[0]?.getAttribute("data-at"));
    assert.deepEqual(shows(), [when(first), time(second), time(third), when(next)]);
  }
});

test("one's own message shows no time and begins no day before the home said when it was said", async () => {
  const [first, night] = [new Date(2026, 11, 30, 23, 40).getTime(), new Date(2026, 11, 30, 23, 59).getTime()];
  const { ground: on, kernel } = await ground({ "message.send": { sent: { message: "m2", seq: 2, thread: THREAD } } });
  const made = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
  const shows = () => (made.classed("said")[0] as Page).children.map((line) => (line as Page).getAttribute("data-at"));
  kernel.says(THREAD, { message: { id: "m1", body: "Good evening", at: first, author: { aqua: ME } } }, 1);
  const words = made.classed("composer")[0]?.tagged("textarea")[0] as Page;
  words.value = "Good night";
  words.dispatch("input");
  made.button("Send").click();
  await settle();
  assert.deepEqual(shows(), [when(first), null]);
  kernel.says(THREAD, { message: { id: "m2", body: "Good night", at: night, author: { person: ME } } }, 2);
  assert.deepEqual(shows(), [when(first), new Date(night).toLocaleTimeString(undefined, { timeStyle: "short" })]);
});

test("all that comes until the screen is drawn next is drawn at once, each line is put in once, and one that stands is left alone", async (t) => {
  const { ground: on, kernel } = await ground();
  const made = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
  const log = made.classed("said")[0] as Page;
  const puts = t.mock.method(log, "insertBefore");
  const says = (seq: number) => kernel.reading.get(THREAD)?.item({ message: { id: `m${seq}`, body: "Hello", at: seq, author: { aqua: ME } } }, String(seq));
  for (let seq = 1; seq <= 100; seq++) if (seq !== 50) says(seq);
  assert.equal(log.children.length, 0);
  painted();
  assert.deepEqual([log.children.length, puts.mock.callCount()], [99, 99]);
  // One that is heard late stands where it belongs, and nothing else is put anywhere.
  const before = [...log.children] as Page[];
  says(50);
  painted();
  assert.deepEqual([log.children.length, puts.mock.callCount(), before.every((line, nth) => log.children[nth < 49 ? nth : nth + 1] === line && line.isConnected)], [100, 100, true]);
  // What is heard again, as another thing than it was, takes its own place and no other.
  kernel.says(THREAD, { message: { id: "m7", body: "Hello again", at: 7, author: { aqua: ME } } }, 7);
  assert.deepEqual([log.children.length, puts.mock.callCount(), (log.children[6] as Page).textContent.includes("Hello again")], [100, 101, true]);
});

test("what comes is drawn in a window whose screen is not", async (t) => {
  const { ground: on, kernel } = await ground();
  const made = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
  t.mock.method(globalThis, "requestAnimationFrame", () => 0);
  t.mock.timers.enable({ apis: ["setTimeout"] });
  kernel.reading.get(THREAD)?.item({ message: { id: "m1", body: "Hello", at: 1, author: { aqua: ME } } }, "1");
  const lines = () => (made.classed("said")[0] as Page).children.length;
  assert.equal(lines(), 0);
  t.mock.timers.tick(250);
  assert.equal(lines(), 1);
});

test("the words of a message's time are made once, however much comes after it", async (t) => {
  const { ground: on, kernel } = await ground();
  const made = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
  const [time, whole] = [t.mock.method(Date.prototype, "toLocaleTimeString"), t.mock.method(Date.prototype, "toLocaleString")];
  const at = new Date(2026, 11, 29, 9, 0).getTime();
  // Then one that is heard last and stands first of the day: only which of the words are shown changes.
  for (const seq of [...Array.from({ length: 100 }, (_, nth) => nth + 2), 1]) kernel.says(THREAD, { message: { id: `m${seq}`, body: "Hello", at: at + seq * 60_000, author: { aqua: ME } } }, seq);
  assert.deepEqual([time.mock.callCount(), whole.mock.callCount()], [101, 101]);
  const shows = (made.classed("said")[0] as Page).children.map((line) => (line as Page).getAttribute("data-at") ?? "");
  assert.deepEqual([shows[0], shows.slice(1).some((words) => words.includes("2026"))], [when(at + 60_000), false]);
});

test("the times and days of a thread that is open are those of the time zone there is now", async (t) => {
  const before = process.env.TZ;
  t.after(() => void (before === undefined ? delete process.env.TZ : (process.env.TZ = before)));
  process.env.TZ = "UTC";
  // One day in the first zone, and two in the second.
  const [first, second] = [Date.UTC(2026, 11, 29, 9, 0), Date.UTC(2026, 11, 29, 16, 0)];
  const { ground: on, kernel } = await ground({ "tile.list": { tiles: { tiles: [] } } });
  const view = threadView(on, { listed: { id: THREAD, kind: "workspace", title: "Plans", archived: false, at: 1 }, known() {}, changed() {}, update }, THREAD);
  const made = await shown(view);
  kernel.says(THREAD, { message: { id: "m1", body: "Hello", at: first, author: { aqua: ME } } }, 1);
  kernel.says(THREAD, { message: { id: "m2", body: "Hello", at: second, author: { person: ME } } }, 2);
  kernel.says(THREAD, { tile: { id: fixtureId("til", 1), tile_kind: "task", title: "Water them", at: second, author: { aqua: ME } } }, 3);
  const lines = () => (made.classed("said")[0] as Page).children as Page[];
  const shows = () => lines().map((line) => [line.getAttribute("data-at"), line.getAttribute("title")]);
  const time = (of: number) => new Date(of).toLocaleTimeString(undefined, { timeStyle: "short" });
  const drawn = lines();
  assert.deepEqual(shows(), [[when(first), `Your Aqua, ${when(first)}`], [time(second), `You, ${when(second)}`], [null, when(second)]]);
  const was = shows();
  for (const seen of ["focus", "visibilitychange"]) {
    process.env.TZ = "Asia/Tokyo";
    happens(seen);
    assert.deepEqual(shows(), [[when(first), `Your Aqua, ${when(first)}`], [when(second), `You, ${when(second)}`], [null, when(second)]]);
    assert.notDeepEqual(shows(), was);
    // Nothing is drawn anew for it: what is open or typed there stays.
    assert.deepEqual(lines().map((line, nth) => line === drawn[nth]), [true, true, true]);
    process.env.TZ = "UTC";
    happens(seen);
    assert.deepEqual(shows(), was);
  }
  view.end?.();
  process.env.TZ = "Asia/Tokyo";
  happens("focus");
  assert.deepEqual(shows(), was);
});

test("Aqua looks over the edge of what an Aqua asks for as long as that waits, and over nothing of the crew's", async () => {
  const note = { tile: fixtureId("til", 1), by: ME, key: "T1", revision: 1, holds: fixtureDigest(1), tile_kind: "note", title: "Kept", text: "", mark: "open", stands: "open", waits: false, asks: "none", after: [], made_at: 1 };
  const asked = { ...note, tile_kind: "question", title: "Which month?", waits: true, asks: "one", choices: ["October", "November"], question: "3f9a0c1d2e4b5a69" };
  // Whose a tile is the home says as it is placed, whatever the thread is with.
  const cases: [name: string, person: string, by: object | undefined, tile: object, looks: number][] = [
    ["an Aqua that nobody is named for asks", ME, undefined, asked, 1],
    ["somebody else's does", OTHER_PERSON, undefined, { ...asked, by: OTHER_PERSON }, 1],
    ["one of the crew does", ME, SCOUT, asked, 0],
    ["it was answered", ME, undefined, { ...asked, waits: false, answer: { picked: ["October"], words: "", at: 1 } }, 0],
    ["it asks nothing", ME, undefined, note, 0],
  ];
  for (const [name, person, by, held, looks] of cases) {
    const { ground: on, kernel } = await ground({ "tile.list": { tiles: { tiles: [held] } } });
    const view = threadView(on, { known() {}, changed() {}, update }, THREAD);
    const made = await shown(view);
    kernel.says(THREAD, { tile: { id: fixtureId("til", 1), tile_kind: "question", title: "Which month?", at: 6, author: { aqua: person }, ...(by && { by }) } }, 6);
    await shown(view);
    assert.equal(made.classed("tile")[0]?.classed("peek").length, looks, name);
    view.end?.();
  }
});

test("what is said and placed is signed by whoever the home says it is by, by their name alone whether or not they were the Aqua, and by one's Aqua where it names nobody", async () => {
  const says = (id: string, seq: number, by?: object) => [{ message: { id, body: id, at: seq, author: { aqua: ME }, ...(by && { by }) } }, seq] as const;
  const tile = (seq: number, by?: object) => [{ tile: { id: fixtureId("til", seq), tile_kind: "task", title: `T${seq}`, at: seq, author: { aqua: ME }, ...(by && { by }) } }, seq] as const;
  const row = (more: object) => ({ id: THREAD, title: "Finds", archived: false, at: 1, ...more });
  // Whatever the thread is with, whoever of them was retired since, and before that is known.
  for (const listed of [row({ kind: "crew", member: "scout" }), row({ kind: "crew", member: "scout", retired: true }), row({ kind: "workspace" }), undefined]) {
    const { ground: on, kernel } = await ground({ "tile.list": { tiles: { tiles: [] } } });
    const made = await shown(threadView(on, { ...(listed && { listed: listed as never }), known() {}, changed() {}, update }, THREAD));
    for (const [event, seq] of [says("m1", 1, SCOUT), tile(2, SCOUT), says("m2", 3, BY_TOM), tile(4, BY_TOM), says("m3", 5), tile(6)]) kernel.says(THREAD, event, seq);
    const by = (made.classed("said")[0] as Page).children.map((line) => (line as Page).getAttribute("data-by") ?? (line as Page).classed("by")[0]?.textContent);
    assert.deepEqual(by, ["Scout", "Scout", "Tom Hagen", "Tom Hagen", "Your Aqua", "Your Aqua"], JSON.stringify(listed));
  }
});

test("what is attached is read here, no more and no larger than a message carries, and shown again to whoever sent it", async (t) => {
  t.mock.method(URL, "createObjectURL", () => "blob:null/1");
  t.mock.method(URL, "revokeObjectURL", () => {});
  const { ground: on, kernel } = await ground({ "message.send": { sent: { message: "m1", seq: 1, thread: THREAD } } });
  const made = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
  assert.equal(made.button("Send").disabled, true);
  assert.ok(made.tagged("input").every((input) => input.getAttribute("type") !== "file"));
  const pick = async (...files: File[]) => {
    kernel.picked = await Promise.all(files.map(async (file) => ({ name: file.name, media: file.type, size: file.size, bytes: await file.arrayBuffer() })));
    made.button("Attach files").click();
    for (let turn = 0; turn < 5; turn++) await settle();
  };
  await pick(new File([new Uint8Array(344_065)], "big.bin"));
  assert.match(threadTrouble(made), /“big\.bin” is over 344\.1 kB/);
  await pick(new File(["a"], "a"), new File(["b"], "b"), new File(["c"], "c"));
  assert.match(threadTrouble(made), /at most 2 files/);
  await pick(new File([Buffer.from("hi")], "cat.png", { type: "image/png" }), new File(["x"], "x.svg", { type: "image/svg+xml" }));
  assert.deepEqual(kernel.picks, Array.from({ length: 3 }, () => ({ accept: [], many: true })));
  made.button("Take x.svg off").click();
  assert.equal(made.button("Send").disabled, false);
  made.button("Send").click();
  await settle();
  assert.deepEqual(kernel.asked("message.send"), [{ thread: THREAD, body: "", attachments: [{ name: "cat.png", media_type: "image/png", base64: "aGk=" }] }]);
  assert.equal(made.button("Send").disabled, true);
  kernel.says(THREAD, { message: { id: "m1", body: "", at: 1, author: { person: ME }, attachments: [{ name: "cat.png", media_type: "image/png", size: 2 }] } }, 1);
  assert.deepEqual(made.tagged("img").map(({ src }) => src), ["blob:null/1"]);
  assert.ok(made.tagged("figure")[0]?.textContent.includes("cat.png"));
  assert.ok(made.tagged("button").every(({ textContent }) => textContent !== "Copy"));
  // One that somebody else sent is named, and its bytes are read once they are asked for.
  kernel.says(THREAD, { message: { id: "m2", body: "", at: 1, author: { aqua: ME }, attachments: [{ name: "dog.png", media_type: "image/png", size: 2000 }] } }, 2);
  assert.ok((made.classed("said")[0] as Page).textContent.includes("dog.png, 2.0 kB"));
  assert.equal(made.tagged("img").length, 1);
  assert.deepEqual(kernel.asked("message.attachment"), []);
});

test("a picture is shown at once to whoever sent it from here, whichever comes first, the message or the answer to its sending", async (t) => {
  t.mock.method(URL, "createObjectURL", () => "blob:null/1");
  t.mock.method(URL, "revokeObjectURL", () => {});
  const picked = { name: "cat.png", media: "image/png", size: 2, bytes: new Uint8Array([104, 105]).buffer };
  const attachments = [{ name: "cat.png", media_type: "image/png", size: 2 }];
  const id = fixtureId("msg", 1);
  /** A picture on its way to the home, which has not answered. */
  const sends = async () => {
    const answer = later<unknown>();
    const piece = later<unknown>();
    const { ground: on, kernel } = await ground({ "message.send": () => answer.promise, "message.attachment": () => piece.promise });
    const made = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
    kernel.picked = [picked];
    made.button("Attach files").click();
    await turns();
    made.button("Send").click();
    await turns();
    const figure = () => made.tagged("figure")[0] as Page;
    return {
      kernel,
      figure,
      comes: () => kernel.says(THREAD, { message: { id, body: "", at: 1, author: { person: ME }, attachments } }, 1),
      answers: async () => (answer.resolve({ sent: { message: id, seq: 1, thread: THREAD } }), turns()),
      reads: async () => (piece.resolve({ piece: { name: "cat.png", media_type: "image/png", size: 2, base64: "aGk=" } }), turns()),
      stands: () => [figure().tagged("img").length, figure().tagged("button").map(({ textContent }) => textContent)],
    };
  };
  const [SHOWN, NAMED, ASKED] = [[1, ["Save"]], [0, ["Save", "Show"]], [1, ["Save", "Hide"]]];

  const answered = await sends();
  await answered.answers();
  assert.deepEqual(answered.stands(), SHOWN, "the answer comes first");
  answered.comes();
  assert.deepEqual(answered.stands(), SHOWN, "and then the message");

  const said = await sends();
  said.comes();
  assert.deepEqual(said.stands(), NAMED, "the message comes first, and is nobody's of here yet");
  await said.answers();
  assert.deepEqual([said.stands(), said.kernel.asked("message.attachment")], [SHOWN, []], "and then the answer");

  // Its person was quicker: what they asked for is done once, and is theirs to put away.
  for (const isRead of [true, false]) {
    const pressed = await sends();
    pressed.comes();
    pressed.figure().button("Show").click();
    if (isRead) await pressed.reads();
    await pressed.answers();
    if (!isRead) await pressed.reads();
    assert.deepEqual(pressed.stands(), ASKED, `read before the answer: ${isRead}`);
  }
});

test("blank words and an empty file cannot make a message", async () => {
  const { ground: on, kernel } = await ground({ "message.send": { sent: { message: "m1", seq: 1, thread: THREAD } } });
  const made = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
  const body = made.tagged("textarea")[0] as Page;
  body.value = "\uFEFF\u0085\u200B";
  body.dispatch("input");
  assert.equal(made.button("Send").disabled, true);
  const empty = { name: "empty.txt", media: "text/plain", size: 0, bytes: new ArrayBuffer(0) };
  kernel.picked = [empty];
  made.button("Attach files").click();
  await settle();
  assert.match(threadTrouble(made), /empty\.txt is empty/);
  assert.equal(made.button("Send").disabled, true);
  assert.deepEqual(kernel.asked("message.send"), []);

  kernel.picked = [empty, { name: "photo.png", media: "image/png", size: 2, bytes: new Uint8Array([1, 2]).buffer }];
  made.button("Attach files").click();
  await settle();
  assert.match(threadTrouble(made), /empty\.txt is empty/);
  assert.equal(made.button("Send").disabled, false);
  made.button("Send").click();
  await settle();
  assert.deepEqual(kernel.asked("message.send"), [{ thread: THREAD, body: "\uFEFF\u0085\u200B", attachments: [{ name: "photo.png", media_type: "image/png", base64: "AQI=" }] }]);
});

test("a file that was sent without a type is shown as the picture its ending says it is, and one of another type is not", async (t) => {
  const drawn: Blob[] = [];
  t.mock.method(URL, "createObjectURL", (blob: Blob) => (drawn.push(blob), `blob:null/${drawn.length}`));
  t.mock.method(URL, "revokeObjectURL", () => {});
  const untyped = "application/octet-stream";
  const files: [name: string, type: string, shows: string | undefined][] = [
    ["cat.png", untyped, "image/png"],
    ["CAT.JPG", untyped, "image/jpeg"],
    ...["jpeg", "jpe", "jfif", "pjpeg", "pjp"].map((ending): (typeof files)[number] => [`cat.${ending}`, untyped, "image/jpeg"]),
    ["cat.svg", untyped, undefined],
    // An ending that every object in JavaScript has something of is none of a picture's.
    ["cat.constructor", untyped, undefined],
    ["cat", untyped, undefined],
    // A type that says something counts, whatever the ending.
    ["cat.png", "text/plain", undefined],
    ["cat", "image/webp", "image/webp"],
  ];
  const of = (message: string) => files.findIndex((_, nth) => message === fixtureId("msg", nth + 1));
  const { ground: on, kernel } = await ground({ "message.attachment": ({ message }: Json) => {
    const [name, media_type] = files[of(message)] ?? [];
    return { piece: { name, media_type, size: 3, base64: btoa("cat") } };
  } });
  const view = threadView(on, { known() {}, changed() {}, update }, SHARED);
  const made = await shown(view);
  for (const [nth, [name, media_type]] of files.entries()) kernel.says(SHARED, { message: { id: fixtureId("msg", nth + 1), body: "", at: 1, author: { person: OTHER_PERSON }, attachments: [{ name, media_type, size: 3 }] } }, nth + 1);
  for (const [nth, [name, , type]] of files.entries()) {
    const figure = made.tagged("figure")[nth] as Page;
    figure.button("Show").click();
    await shown(view);
    assert.equal(threadTrouble(made), "", name);
    assert.deepEqual([figure.tagged("img").length, figure.tagged("pre").map(({ textContent }) => textContent), drawn.at(-1)?.type], type ? [1, [], type] : [0, ["cat"], drawn.at(-1)?.type], name);
  }
  assert.deepEqual(drawn.map(({ type }) => type), ["image/png", ...Array.from({ length: 6 }, () => "image/jpeg"), "image/webp"]);
});

test("what is called a picture and is none says what it is instead, in a thread and among the files", async (t) => {
  t.mock.method(URL, "createObjectURL", () => "blob:null/1");
  t.mock.method(URL, "revokeObjectURL", () => {});
  const [text, none] = [btoa("a note"), "//4="];
  for (const [base64, tag, says, among = says] of [[text, "pre", /^a note$/], [none, "p", /^This file can’t be shown here\./, /^This file can’t be shown here\./]] as const) {
    const size = atob(base64).length;
    const { ground: on, kernel } = await ground({
      "message.attachment": { piece: { name: "notes.png", media_type: "image/png", size, base64 } },
      "file.read": { file: { path: "notes.png", revision: 1, size, content: { base64 } } },
    });
    const view = threadView(on, { known() {}, changed() {}, update }, SHARED);
    const made = await shown(view);
    kernel.says(SHARED, { message: { id: fixtureId("msg", 1), body: "", at: 1, author: { person: OTHER_PERSON }, attachments: [{ name: "notes.png", media_type: "image/png", size }] } }, 1);
    made.button("Show").click();
    await shown(view);
    const figure = made.tagged("figure")[0] as Page;
    figure.tagged("img")[0]?.dispatch("error");
    assert.deepEqual([figure.tagged("img"), figure.tagged("button").map(({ textContent }) => textContent)], [[], ["Save", "Hide"]]);
    assert.match(figure.tagged(tag)[0]?.textContent ?? "", says);
    const file = el("div", {}, ...preview(Uint8Array.from(atob(base64), (unit) => unit.charCodeAt(0)), "a/notes.png", new Pictures(), on.asks)) as unknown as Page;
    file.tagged("img")[0]?.dispatch("error");
    assert.deepEqual([file.tagged("img").length, file.tagged(tag).length], [0, 1]);
    assert.match(file.textContent, among);
  }
});

test("a file of a message's is shown once it is asked for, as a picture or as its letters, and saved by the kernel", async (t) => {
  const drawn: Blob[] = [];
  t.mock.method(URL, "createObjectURL", (blob: Blob) => (drawn.push(blob), "blob:null/1"));
  t.mock.method(URL, "revokeObjectURL", () => {});
  const [first, second, third] = [fixtureId("msg", 1), fixtureId("msg", 2), fixtureId("msg", 3)] as const;
  const files: Json = { [first]: [["dog.png", "image/png", "dog"], ["a.html", "text/html", "<script>alert(1)</script>"]], [second]: [["a.bin", "application/octet-stream", Buffer.from([255, 254])]] };
  const piece = ({ message, index }: Json) => {
    const [name, media_type, held] = files[message]?.[index] ?? [];
    const whole = Buffer.from(held ?? "");
    return name ? { piece: { name, media_type, size: whole.length, base64: whole.toString("base64") } } : refusal("no_such_attachment", "There is no such file there.", "not_found");
  };
  const { ground: on, kernel } = await ground({ "message.attachment": piece });
  const view = threadView(on, { known() {}, changed() {}, update }, SHARED);
  const made = await shown(view);
  const says = (id: string, seq: number, listed: [string, string][]) => kernel.says(SHARED, { message: { id, body: "", at: 1, author: { person: OTHER_PERSON }, attachments: listed.map(([name, media_type]) => ({ name, media_type, size: 3 })) } }, seq);
  says(first, 1, files[first]);
  says(second, 2, files[second]);
  says(third, 3, [["gone.txt", "text/plain"]]);
  const figure = (nth: number) => made.tagged("figure")[nth] as Page;
  const press = async (nth: number, label: string) => (figure(nth).button(label).click(), shown(view));
  assert.deepEqual([kernel.asked("message.attachment"), made.tagged("img", "pre")], [[], []]);
  for (const nth of [0, 1, 2, 3]) await press(nth, "Show");
  assert.deepEqual(kernel.asked("message.attachment").map(({ thread, message, index }) => [thread, message, index]), [[SHARED, first, 0], [SHARED, first, 1], [SHARED, second, 0], [SHARED, third, 0]]);
  assert.deepEqual([figure(0).tagged("img").map(({ src }) => src), drawn.map(({ type }) => type)], [["blob:null/1"], ["image/png"]]);
  assert.deepEqual([figure(1).tagged("pre")[0]?.children, made.tagged("script")], [["<script>alert(1)</script>"], []]);
  // What the page says of one is no text of a file's, and stands in no box of one.
  assert.deepEqual([figure(2).tagged("pre"), figure(2).tagged("p")[0]?.textContent], [[], "This file can’t be shown here. Save it to open it elsewhere."]);
  assert.equal(threadTrouble(made), "There is no such file there.");
  // What was not read can be asked for again. What is shown is saved all the same, by its place and never its bytes.
  assert.deepEqual(figure(3).tagged("button").map(({ textContent, disabled }) => [textContent, disabled]), [["Save", false], ["Show", false]]);
  await press(1, "Save");
  // Beside what saved it, it says that it is saved.
  assert.equal(figure(1).tagged("span").some((said) => said.textContent === " Check your browser’s downloads."), true);
  assert.deepEqual(kernel.hosted, [["download", `${SHARED} ${first} 1`]]);
  // What was asked to be seen is put away again, and asked for once more.
  assert.deepEqual(figure(1).tagged("button").map(({ textContent }) => textContent), ["Save", "Hide"]);
  await press(1, "Hide");
  assert.deepEqual([figure(1).tagged("pre"), figure(1).tagged("button").map(({ textContent }) => textContent)], [[], ["Save", "Show"]]);
  await press(1, "Show");
  assert.deepEqual([figure(1).tagged("pre")[0]?.children, figure(1).tagged("button").map(({ textContent }) => textContent)], [["<script>alert(1)</script>"], ["Save", "Hide"]]);
  view.end?.();
});

test("whoever reads further up is shown their own message as it is sent, and what others say meanwhile stays below, with a way to it", async () => {
  const { ground: on, kernel } = await ground({ "message.send": { sent: { message: "m9", seq: 3, thread: SHARED } } });
  const view = threadView(on, { known() {}, changed() {}, update }, SHARED);
  const made = await shown(view);
  const says = (id: string, seq: number, person: string) => kernel.says(SHARED, { message: { id, body: id, at: 1, author: { person } } }, seq);
  const [said, below] = [made.classed("said")[0] as Page, made.classed("said-below")[0] as Page];
  says("m1", 1, OTHER_PERSON);
  await shown(view);
  // Scrolled back from the end, far from it.
  Object.assign(said, { scrollHeight: 900, clientHeight: 300 });
  for (const scrollTop of [600, 0]) {
    said.scrollTop = scrollTop;
    scrolled(said);
  }
  assert.equal(below.hidden, true, "nothing came since the end was in view");
  says("m2", 2, OTHER_PERSON);
  await shown(view);
  assert.deepEqual([said.scrollTop, below.hidden, below.textContent], [0, false, "New ↓"]);
  // Their own goes out, and comes back from the home: the end is before them.
  const body = made.classed("composer")[0]?.tagged("textarea")[0] as Page;
  body.value = "mine";
  body.dispatch("keydown", { key: "Enter" });
  await settle();
  says("m9", 3, ME);
  await shown(view);
  assert.deepEqual([kernel.asked("message.send").length, said.scrollTop], [1, 900]);
  // At the end nothing is below. What another says after one's own came leaves the view alone once more.
  Object.assign(said, { scrollTop: 600 });
  scrolled(said);
  assert.equal(below.hidden, true);
  Object.assign(said, { scrollTop: 0 });
  scrolled(said);
  says("m4", 4, OTHER_PERSON);
  await shown(view);
  assert.deepEqual([said.scrollTop, below.hidden], [0, false]);
  below.click();
  assert.equal(said.scrollTop, 900);
  view.end?.();
});

/** A thread of three lines on the screen, of a page that is `tall`, whose lines and own box get another height as they are told to. */
async function laidOut() {
  const { ground: on, kernel } = await ground();
  const view = threadView(on, { known() {}, changed() {}, update }, SHARED);
  const made = await shown(view);
  const said = made.classed("said")[0] as Page;
  let [tall, top] = [300, 0];
  Object.defineProperty(said, "scrollHeight", { get: () => Math.max(tall, said.clientHeight) });
  Object.defineProperty(said, "scrollTop", { get: () => top, set: (to: number) => (top = Math.max(0, Math.min(to, said.scrollHeight - said.clientHeight))) });
  said.clientHeight = 300;
  const says = async (seq: number, more: number) => {
    tall += more;
    kernel.says(SHARED, { message: { id: fixtureId("msg", seq), body: "a line", at: 1, author: { person: OTHER_PERSON } } }, seq);
    await shown(view);
  };
  for (const seq of [1, 2, 3]) await says(seq, 200);
  const line = () => said.children.at(-1) as Page;
  /** Its reader scrolls, or the browser says that the thread was. */
  const scrolls = (to = top) => ((said.scrollTop = to), scrolled(said));
  /** Something in a line gets its height, which the browser tells before it draws it. */
  const grows = (by: number, tells = true) => ((tall += by), tells && line().dispatch("resized"));
  return { view, made, said, says, scrolls, grows, line, isAtEnd: () => top === tall - said.clientHeight, below: made.classed("said-below")[0] as Page, at: () => top };
}

test("whoever came to the end, or left it, in the very moment that something is said is where they went", async () => {
  const { said, says, scrolls, grows, isAtEnd, at, below } = await laidOut();
  /** One more line, which has its height as it is put in. */
  const more = async (seq: number) => {
    await says(seq, 0);
    grows(50);
  };
  // Up, and the page was told.
  scrolls(100);
  await more(4);
  assert.deepEqual([at(), below.hidden], [100, false]);
  // Back to the end by hand: what is said comes before the word of that.
  said.scrollTop = 1e6;
  await more(5);
  assert.deepEqual([isAtEnd(), below.hidden], [true, true]);
  // And up again in the same way: nobody is taken back.
  said.scrollTop = 100;
  await more(6);
  assert.deepEqual([at(), below.hidden], [100, false]);
});

test("whoever goes to what has just grown, lower than the end was, stays there", async () => {
  const { said, scrolls, grows, at } = await laidOut();
  // A question is read and has its height, and its reader goes to it before the thread has heard of that.
  grows(400, false);
  said.dispatch("wheel", { deltaY: 150 });
  scrolls(at() + 150);
  const there = at();
  (said.children.at(-1) as Page).dispatch("resized");
  assert.equal(at(), there);
});

test("a thread that is read at its end stays there as something in it gets its height later", async () => {
  const { view, said, says, scrolls, grows, line, isAtEnd, below } = await laidOut();
  assert.equal(isAtEnd(), true);
  // A picture has its height once it is read, and an answer is laid out in pieces.
  for (const by of [160, 20, 400]) {
    grows(by);
    assert.equal(isAtEnd(), true, `${by} more`);
  }
  // What the page scrolled is told only now, as a line has grown already: nobody went up.
  await says(4, 50);
  grows(160, false);
  scrolls();
  line().dispatch("resized");
  assert.equal(isAtEnd(), true, "the word of an older scroll comes between");
  // What comes next is at the end too, and says of nothing that it is below.
  grows(160, false);
  await says(5, 50);
  assert.deepEqual([isAtEnd(), below.hidden], [true, true]);
  // The box that is written in takes some of its room.
  said.clientHeight = 200;
  said.dispatch("resized");
  assert.equal(isAtEnd(), true, "the thread itself is made smaller");
  // Out of sight it has no size, and once it is back it is at its end.
  said.clientHeight = 0;
  said.dispatch("resized");
  said.clientHeight = 200;
  said.dispatch("resized");
  assert.equal(isAtEnd(), true);
  view.end?.();
});

/** The browser moves the thread by `by` as something in it grows by `grown`, which its person has no part in, and says so a frame later. */
const pulls = async ({ said, scrolls, grows, line }: Awaited<ReturnType<typeof laidOut>>, by: number, grown = 200) => {
  said.scrollTop += by;
  grows(grown, false);
  scrolls();
  line().dispatch("resized");
};

test("whoever is at the end stays there as the browser moves the thread and something grows before it says so, whatever their hand did meanwhile", async () => {
  const its = await laidOut();
  const { said, isAtEnd, at } = its;
  // The box that is written in gives back its room: there is less to scroll, and the thread is pulled up.
  const was = at();
  said.clientHeight += 70;
  said.scrollTop = was;
  assert.ok(at() < was);
  await pulls(its, 0);
  assert.equal(isAtEnd(), true);
  const field = new Page("textarea");
  (said.children[0] as Page).append(field);
  for (const [what, does] of [
    ["nothing", () => {}],
    ["the wheel, down", () => said.dispatch("wheel", { deltaY: 40 })],
    ["the wheel, to make the page larger", () => said.dispatch("wheel", { deltaY: -40, ctrlKey: true })],
    ["a finger that draws the thread down", () => [200, 180].forEach((clientY) => said.dispatch("touchmove", { touches: [{ clientY }] }))],
    ["a key down", () => happens("keydown", { key: "End", target: said })],
    ["a key in a field", () => happens("keydown", { key: "ArrowUp", target: field })],
    ["Tab to what is elsewhere", () => happens("keydown", { key: "Tab", target: said })],
  ] as [string, () => void][]) {
    does();
    await pulls(its, -60);
    assert.equal(isAtEnd(), true, what);
  }
  // The browser holds a line in its place, and the thread goes down by less than it grew.
  const other = await laidOut();
  other.grows(200, false);
  await pulls(other, 46, 0);
  assert.equal(other.isAtEnd(), true);
});

test("whoever goes up by their own hand is away at once, however little that is and whatever grows meanwhile", async () => {
  for (const [what, does] of [
    ["the wheel", ({ said }) => said.dispatch("wheel", { deltaY: -4 })],
    ["a finger", ({ said }) => [200, 204].forEach((clientY) => said.dispatch("touchmove", { touches: [{ clientY }] }))],
    ["a key, with the keyboard in the thread", ({ said }) => happens("keydown", { key: "PageUp", target: said })],
    ["Space with Shift", ({ said }) => happens("keydown", { key: " ", target: said, shiftKey: true })],
    ["Tab to something further up", ({ said }) => (happens("keydown", { key: "Tab", target: said }), said.dispatch("focusin"))],
    ["Tab to that, as WebKit on Linux says it", ({ said }) => (happens("keydown", { ...BACK_ON_LINUX, target: said }), said.dispatch("focusin"))],
    ["the scroll bar", ({ said }) => said.dispatch("pointerdown")],
  ] as [string, (its: Awaited<ReturnType<typeof laidOut>>) => void][]) {
    const its = await laidOut();
    does(its);
    const to = its.at() - 4;
    await pulls(its, -4);
    assert.equal(its.at(), to, what);
    its.grows(50);
    assert.equal(its.at(), to, `${what}: and stays away`);
  }
  // So slowly that each look finds less than it can tell from nothing.
  const its = await laidOut();
  its.said.dispatch("wheel", { deltaY: -1 });
  const from = its.at();
  for (let step = 1; step < 4; step++) its.scrolls(from - step);
  its.grows(50);
  assert.equal(its.at(), from - 3);
  // Back at the end by their own hand they follow it again.
  its.said.dispatch("wheel", { deltaY: 90 });
  its.scrolls(1e6);
  its.grows(50);
  assert.equal(its.isAtEnd(), true);
});

test("whoever goes up where no hand is seen, as by a search or a screen reader, is away, and a flick that ends near the end does not bring them back", async () => {
  const { scrolls, grows, at, said } = await laidOut();
  scrolls(at() - 200);
  const there = at();
  grows(50);
  assert.equal(at(), there);
  scrolls(1e6);
  said.dispatch("wheel", { deltaY: -4 });
  scrolls(at() - 4);
  // It goes on by itself, a while after the finger.
  const now = performance.now;
  performance.now = () => now.call(performance) + 5_000;
  try {
    scrolls(at() - 6);
    const rests = at();
    grows(50);
    assert.equal(at(), rests);
  } finally {
    performance.now = now;
  }
});

test("whoever reads further up stays where they are as something below gets its height, until they are at the end again", async () => {
  const { view, says, scrolls, grows, isAtEnd, below, at } = await laidOut();
  scrolls(250);
  grows(160);
  assert.equal(at(), 250);
  await says(4, 50);
  grows(400);
  assert.deepEqual([at(), below.hidden], [250, false]);
  // Nor does going down some of the way bring them to the end.
  scrolls(300);
  grows(20);
  assert.equal(at(), 300);
  below.click();
  assert.equal(isAtEnd(), true);
  grows(160);
  assert.equal(isAtEnd(), true, "they followed the way to the end");
  scrolls(100);
  scrolls(100_000);
  grows(20);
  assert.equal(isAtEnd(), true, "or scrolled there");
  view.end?.();
});

/** What CYFR comes with for what a person's Aqua may use. */
const CAME = { tools: ["note.add"] };
/** What one of the crew uses where a test says nothing of it. */
const USES = { model: { reagent: "r:local.openai:2.0.3", model: "gpt-5.2" } };
/** What is no member of the crew: the role of the Aqua, and the rules. */
const isRole = (name: string) => name === "aqua" || name === "rules";
/** The role, the rules or one of the crew whole, with what its person chose in `has`: the first two over what a `release` has for them, and a member, who is called by their name with a capital, with what they use and no words but their own. */
const whole = (name: string, revision: number, has: Json, release: Json = CAME): Json => ({ name, revision, retired: false, offered: false, ...(isRole(name) ? { release: { revision: 1, ...release } } : { title: `${name.charAt(0).toUpperCase()}${name.slice(1)}`, brain: USES, release: { revision: 1 } }), ...has });
/** Who is the Aqua beside whomever a test is about. */
const TOM = whole("tom", 1, { title: "Tom Hagen", text: "", brain: { program: { name: "claude-code" } } });
/** What the list says of the crew: Tom Hagen, who is the Aqua, and `one` where that is one of the crew. */
const crewWith = (one?: Json): Json => ({ crew: { aqua: { text: "You are Aqua.", tools: [], revision: 1, shipped: true, is: "tom" }, members: [TOM, ...(one && !isRole(one.name) ? [one] : [])].map((listed) => ({ text: "", tools: [], ...listed })) } });
/** What the home says of each by name, with `one` as it is by then. Nobody is known by any other name. */
const looksAt = (one: () => Json | undefined = () => undefined) => ({ name }: Json) => {
  const found = name === one()?.name ? one() : name === "tom" ? TOM : isRole(name) ? whole(name, 1, {}, name === "rules" ? { text: "Be kind." } : { ...CAME, text: "You are Aqua." }) : undefined;
  return found ? { crew: { crew: found } } : refusal("crew_member_not_found", "Nobody in your crew has that name.", "not_found");
};
/** What is asked of the home once the form of `one` was filled in with `values`, and what the form says. */
async function changesCrew(one: Json, values: Json, programs: Json[] = []) {
  const { ground: on, kernel } = await ground({
    "crew.list": crewWith(one),
    "crew.inspect": looksAt(() => one),
    "crew.set": { set: { revision: 9 } },
    // The programs there are, each of which says that it is ready and lists two models.
    "program.list": { programs: { programs } },
    "program.status": ({ program }: Json) => stood({ is: "available", account: { is: "signed_in" } })({ program }),
    "program.models": ({ program }: Json) => ({ models: { program, revision: 3, models: [{ model: "opus", name: "Opus" }, { model: "sonnet", name: "Sonnet" }], default: "opus" } }),
  });
  const made = await shown(settings(on, "aqua"));
  for (let turn = 0; turn < 12; turn++) await settle();
  const title = `Change ${one.name === "aqua" ? "your Aqua" : one.title}`;
  made.button(title).click();
  for (let turn = 0; turn < 12; turn++) await settle();
  const open = form(made, title);
  const labels = open.tagged("label").map((label) => label.tagged("span")[0]?.textContent);
  await fill(made, title, values);
  return { sent: kernel.asked("crew.set"), trouble: open.classed("trouble")[0]?.textContent, labels };
}

const PINNED = "r:local.openai:2.0.3";
const digestOf = (version: string) => `sha256:${version.replaceAll(".", "").padStart(64, "0")}`;
const thinksBy = (reagent: string) => ({ model: { reagent, model: "gpt-5.2" } });
/** The crew's page with `one` in it, and `held` the versions of its reagent, the latest first. What `there` has may be changed while it is open. */
async function crewOf(one: Json, held: string[] = ["2.1.0", "2.0.3"], active: string | undefined = "2.1.0") {
  const there = { one, active, held: undefined as Promise<void> | undefined, answer: { set: { revision: 9 } } as Json };
  const versions = held.map((version) => ({ version, digest: digestOf(version), origin: "seed", stored_at: 1 }));
  const { ground: on, kernel } = await ground({
    "crew.list": () => crewWith(there.one),
    "crew.inspect": looksAt(() => there.one),
    "crew.set": () => there.answer,
    "entry.inspect": async () => {
      await there.held;
      return { entry: { entry: "r:local.openai", ...(there.active && { active: there.active }), versions } };
    },
  });
  const made = await shown(settings(on, "aqua"));
  /** Has every reading of the reagent wait until what this returns is called. */
  const holds = () => {
    let goes = () => {};
    there.held = new Promise((resolve) => void (goes = resolve));
    return async () => {
      goes();
      there.held = undefined;
      for (let turn = 0; turn < 5; turn++) await settle();
    };
  };
  const press = async (label: string) => {
    made.button(label).click();
    for (let turn = 0; turn < 5; turn++) await settle();
  };
  return { there, made, kernel, press, holds };
}
const [USE, GO] = ["Use the version in use", "Use it"];

test("whoever is asked by one version of a reagent goes by the one in use once their person saw what changes, and keeps all else as it was chosen", async () => {
  for (const [one, rest] of [
    // What nobody chose is left out, and stays chosen by nobody.
    [whole("ada", 3, { text: "You count." }), { text: "You count." }],
    [whole("ada", 3, { text: "You count.", tools: [], retired: true }), { text: "You count.", tools: [], retired: true }],
    [whole("ada", 3, { text: "Mine.", tools: ["file.read"] }), { text: "Mine.", tools: ["file.read"] }],
  ] as [Json, Json][]) {
    const { made, kernel, press } = await crewOf({ ...one, brain: thinksBy(PINNED) });
    assert.match(made.textContent, /Ada is set to version 2\.0\.3 of r:local\.openai\. Version 2\.1\.0 is here\./);
    await press(USE);
    assert.match(made.textContent, /Nowgpt-5\.2, through r:local\.openai:2\.0\.3Thengpt-5\.2, through r:local\.openai, at the version in use: 2\.1\.0 now, and whichever you choose later/);
    assert.match(made.textContent, /Everything else stays as it is\./);
    assert.deepEqual(kernel.asked("crew.set"), []);
    await press(GO);
    assert.deepEqual(kernel.asked("crew.set"), [{ name: one.name, seen: 3, title: "Ada", ...rest, brain: thinksBy("r:local.openai"), in_use: digestOf("2.1.0") }]);
  }
});

test("going by the version in use can be left, and is not done to what was changed since it was shown", async () => {
  const ada = whole("ada", 3, { text: "You count.", brain: thinksBy(PINNED) });
  const { made, kernel, press, there } = await crewOf(ada);
  await press(USE);
  await press("Leave it");
  assert.match(made.textContent, /Version 2\.1\.0 is here\./);
  assert.throws(() => made.button(GO));
  // Someone whose row is not as they are by now is read again, and is offered nothing before that.
  there.one = { ...ada, revision: 4, text: "You count twice.", brain: { model: { reagent: PINNED, model: "gpt-5.2-mini" } } };
  await press(USE);
  assert.throws(() => made.button(GO));
  assert.match(made.textContent, /Ada was changed in the meantime, so nothing was done\./);
  // What else was changed is sent as it is now.
  there.one = { ...there.one, revision: 5, text: "You count thrice." };
  await press(USE);
  assert.match(made.textContent, /Nowgpt-5\.2-mini, through/);
  there.answer = { changed: { revision: 6 } };
  await press(GO);
  assert.deepEqual(kernel.asked("crew.set"), [{ name: "ada", seen: 5, title: "Ada", text: "You count thrice.", brain: { model: { reagent: "r:local.openai", model: "gpt-5.2-mini" } }, in_use: digestOf("2.1.0") }]);
  assert.match(made.textContent, /Ada or the version in use changed in the meantime, so nothing was done\./);
  // Someone who names no version by now has nothing to go over to, and neither has one whose reagent was switched off.
  for (const now of [{ one: { ...ada, brain: thinksBy("r:local.openai") } }, { active: undefined }]) {
    const { made, kernel, press, there: held } = await crewOf(ada);
    Object.assign(held, now);
    await press(USE);
    assert.match(made.textContent, /changed in the meantime, so nothing was done\./);
    assert.throws(() => made.button(GO));
    assert.throws(() => made.button(USE));
    assert.deepEqual(kernel.asked("crew.set"), []);
  }
});

test("the preview takes the focus only of whoever is still where they pressed, and never puts it on what saves", async () => {
  const ada = whole("ada", 3, { text: "You count.", brain: thinksBy(PINNED) });
  for (const isElsewhere of [false, true]) {
    const { made, press, holds } = await crewOf(ada);
    const [change, lets] = [made.button("Change Ada"), holds()];
    await press(USE);
    if (isElsewhere) change.focus();
    await lets();
    assert.equal(document.activeElement, isElsewhere ? change : made.button("Leave it"));
    assert.ok(made.button(GO));
    const says = made.tagged("div").find((one) => one.getAttribute("role") === "group" && one.getAttribute("aria-label")?.startsWith("What changes for Ada"));
    assert.match(says?.getAttribute("aria-label") ?? "", /Now: gpt-5\.2, through r:local\.openai:2\.0\.3\. Then: gpt-5\.2, through r:local\.openai, at the version in use: 2\.1\.0 now/);
  }
});

test("a card that comes while a preview is read, or as it is left, keeps the keyboard, and the page goes on where it was once that is gone", async () => {
  const { made, press, holds } = await crewOf(whole("ada", 3, { text: "You count.", brain: thinksBy(PINNED) }));
  for (const [pressed, then] of [[USE, "Leave it"], ["Leave it", USE]] as const) {
    const lets = holds();
    await press(pressed);
    // A browser gives the focus of what is gone to the body.
    if (!document.activeElement?.isConnected) document.body.focus();
    comesToFront(false);
    await lets();
    assert.notEqual(document.activeElement, made.button(then), pressed);
    comesToFront(true);
    assert.equal(document.activeElement, made.button(then), pressed);
  }
});

test("nothing is sent of a preview once it was left, nor twice, and whoever changed meanwhile is shown as they are", async () => {
  const ada = whole("ada", 3, { text: "You count.", brain: thinksBy(PINNED) });
  const { there, made, kernel, press, holds } = await crewOf(ada);
  await press(USE);
  const [go, leave, lets] = [made.button(GO), made.button("Leave it"), holds()];
  leave.click();
  // At once, and while the page reads anew.
  assert.throws(() => made.button(GO));
  go.click();
  for (let turn = 0; turn < 5; turn++) await settle();
  go.click();
  await lets();
  go.click();
  await settle();
  assert.deepEqual(kernel.asked("crew.set"), []);
  assert.ok(made.button(USE));

  await press(USE);
  there.one = { ...ada, revision: 4, brain: { model: { reagent: "r:local.openrouter:2.1.0", model: "m-1" } } };
  await press("Leave it");
  assert.match(made.textContent, /m-1, through r:local\.openrouter:2\.1\.0/);
  assert.doesNotMatch(made.textContent, /r:local\.openai:2\.0\.3/);

  const twice = await crewOf(ada);
  await twice.press(USE);
  const once = twice.made.button(GO);
  once.click();
  once.click();
  for (let turn = 0; turn < 5; turn++) await settle();
  assert.equal(twice.kernel.asked("crew.set").length, 1);
});

test("a later version is told of only where one is, and is gone over to only where a later one is in use", async () => {
  const ada = (reagent: string) => whole("ada", 3, { text: "You count.", brain: thinksBy(reagent) });
  for (const active of [undefined, "2.0.3"]) {
    const { there, made } = await crewOf(ada(PINNED), ["2.1.0", "2.0.3"], "2.1.0");
    Object.assign(there, { active });
    made.button(USE).click();
    for (let turn = 0; turn < 5; turn++) await settle();
    assert.match(made.textContent, /Version 2\.1\.0 is here\. Choose it under Entries first\./);
    assert.throws(() => made.button(USE));
  }
  // An earlier one that is in use is none to go over to, as the page is read or by the time it is pressed.
  const back = await crewOf(ada("r:local.openai:2.0.3"), ["2.1.0", "2.0.3", "2.0.2"], "2.0.2");
  assert.match(back.made.textContent, /Choose it under Entries first/);
  assert.throws(() => back.made.button(USE));
  const moved = await crewOf(ada("r:local.openai:2.0.3"), ["2.1.0", "2.0.3", "2.0.2"], "2.1.0");
  Object.assign(moved.there, { active: "2.0.2" });
  await moved.press(USE);
  assert.throws(() => moved.made.button(GO));
  for (const [reagent, held] of [["r:local.openai:2.1.0", ["2.1.0", "2.0.3"]], ["r:local.openai", ["2.1.0", "2.0.3"]], [PINNED, ["2.1.0"]]] as [string, string[]][]) {
    const { made } = await crewOf(ada(reagent), held);
    assert.doesNotMatch(made.textContent, /is here/);
    assert.throws(() => made.button(USE));
  }
});

test("what nobody chose of what an Aqua is told and may use is as CYFR comes with it still, and whoever of the crew is changed keeps what was not changed", async () => {
  const labels = words("crew.set").labels as Record<"title" | "text" | "tools" | "brain" | "retired", string>;
  const release = { ...CAME, text: "You are Aqua." };
  const aqua = (has: Json = {}) => whole("aqua", 2, has, release);
  const as = { name: "aqua", seen: 2, release: 1 };
  const own = { name: "aqua", seen: 2 };
  const sends = async (has: Json, values: Json) => (await changesCrew(aqua(has), values)).sent;
  assert.deepEqual(await sends({}, {}), [as]);
  // Another sentence is their own, and chooses no tools.
  assert.deepEqual(await sends({}, { [labels.text]: "Be brief." }), [{ ...own, text: "Be brief." }]);
  assert.deepEqual(await sends({}, { [labels.tools]: "file.read, note.add" }), [{ ...as, tools: ["file.read", "note.add"] }]);
  assert.deepEqual(await sends({ tools: ["note.add"] }, { [labels.tools]: "" }), [{ ...as, tools: [] }]);
  // The role has no name, uses nothing and is never retired: its form has none of that, and nothing of it is sent.
  const mine = { text: "Mine.", tools: ["file.read"] };
  const aquas = await changesCrew(aqua(mine), { [labels.text]: "Be brief." });
  assert.deepEqual([aquas.sent, [labels.title, "Uses", labels.retired].filter((label) => aquas.labels.includes(label))], [[{ ...own, ...mine, text: "Be brief." }], []]);

  // Each of the crew has a name and the choice of what they use in their form: what is in use is chosen, and stays as it is with all that goes with it while nobody chooses another.
  const ada = (has: Json = {}) => whole("ada", 3, { text: "Be brief.", ...has });
  const adas = { name: "ada", seen: 3, title: "Ada", text: "Be brief.", brain: USES };
  const to = async (has: Json, values: Json) => (await changesCrew(ada(has), values)).sent;
  const program = { name: "claude", model: "opus", effort: "high", access: "plan" };
  assert.deepEqual(await to({ brain: { program } }, { [labels.tools]: "note.add" }), [{ ...adas, tools: ["note.add"], brain: { program } }]);
  // What they are called is changed, and what they are known by stays.
  assert.deepEqual(await to({}, { [labels.title]: "Ada Lovelace" }), [{ ...adas, title: "Ada Lovelace" }]);
  // Another model of the same program keeps how hard it thinks and what it may do. Another program begins with its own.
  const ready = [knownOne({ program: "claude" }), knownOne({ program: "codex", command: "cyfr-codex codex" })];
  assert.deepEqual(await to({ brain: { program } }, { Model: "sonnet" }), [{ ...adas, brain: { program: { ...program, model: "sonnet" } } }]);
  assert.deepEqual((await changesCrew(ada({ brain: { program } }), { Uses: "program codex" }, ready)).sent, [{ ...adas, brain: { program: { name: "codex" } } }]);
  assert.deepEqual((await changesCrew(ada({ brain: { program } }), { Uses: "program codex", Model: "sonnet" }, ready)).sent, [{ ...adas, brain: { program: { name: "codex", model: "sonnet" } } }]);
  // A reagent of their own, at one of its versions, with the model that is written.
  assert.deepEqual(await to({}, { Uses: "own", Reagent: "r:local.openrouter", Version: "2.0.4", Model: "m-1" }), [{ ...adas, brain: { model: { reagent: "r:local.openrouter:2.0.4", model: "m-1" } } }]);
  const half = await changesCrew(ada(), { Uses: "own", Reagent: "r:local.openrouter", Version: "2.0.4", Model: "" });
  assert.deepEqual([half.sent, half.trouble], [[], "Enter a model."]);
  // It begins as the one that asks the model in use.
  const gpt = { brain: { model: { reagent: "r:local.openai:2.0.3", model: "gpt-5" } } };
  assert.deepEqual(await to(gpt, { Model: "gpt-5.2" }), [{ ...adas, brain: { model: { reagent: "r:local.openai:2.0.3", model: "gpt-5.2" } } }]);
  assert.deepEqual((await changesCrew(ada(gpt), { Uses: "program claude" }, ready)).sent, [{ ...adas, brain: { program: { name: "claude" } } }]);
  // One of the crew has no words but their own, and may be retired.
  const retired = await changesCrew(ada(), { [labels.retired]: true });
  assert.equal(retired.labels.filter((label) => label === "Use").length, 1);
  assert.deepEqual(retired.sent, [{ ...adas, retired: true }]);
});

test("a part is its person's own or as CYFR comes with it by the choice that is shown, whatever was typed", async () => {
  const labels = words("crew.set").labels as Record<"text" | "tools", string>;
  /** What is sent of the words and the tools, once each was typed in or chosen as `does` says. */
  const sends = async (has: Json, does: (choice: Page, typed: Page) => void) => {
    const one = whole("aqua", 2, has, { ...CAME, text: "You are Aqua." });
    const { ground: on, kernel } = await ground({ "crew.list": crewWith(), "crew.inspect": looksAt(() => one), "crew.set": { set: { revision: 9 } } });
    const made = await shown(settings(on, "aqua"));
    made.button("Change your Aqua").click();
    for (let turn = 0; turn < 3; turn++) await settle();
    const open = form(made, "Change your Aqua");
    const parts = open.tagged("fieldset").filter((part) => part.classed("target").length === 0);
    assert.equal(parts.length, 2);
    for (const part of parts) does(part.tagged("select")[0] as Page, part.tagged("input", "textarea")[0] as Page);
    await fill(made, "Change your Aqua", {});
    const { text, tools, release } = kernel.asked("crew.set")[0] as Json;
    return { text, tools, release };
  };
  const types = (typed: Page, value: string) => ((typed.value = value), typed.dispatch("input"));
  const chooses = (choice: Page, value: string) => ((choice.value = value), choice.dispatch("change"));
  const release = { text: undefined, tools: undefined, release: 1 };
  assert.deepEqual(await sends({}, () => {}), release);
  // Whoever types has words of their own, and the choice says so. Chosen again, the release's are had, and what was typed is a draft.
  assert.deepEqual(await sends({}, (choice, typed) => (types(typed, "note.list"), assert.equal(choice.value, "own"))), { text: "note.list", tools: ["note.list"], release: undefined });
  assert.deepEqual(await sends({}, (choice, typed) => (types(typed, "note.list"), chooses(choice, "release"))), release);
  // Nothing is typed, and what is there is to stay as it is.
  assert.deepEqual(await sends({}, (choice) => chooses(choice, "own")), { text: "You are Aqua.", tools: ["note.add"], release: undefined });
  const mine = { text: "Mine.", tools: ["file.read"] };
  assert.deepEqual(await sends(mine, () => {}), { ...mine, release: undefined });
  assert.deepEqual(await sends(mine, (choice) => chooses(choice, "release")), release);
  assert.ok(labels.text && labels.tools);
});

/** The function a model is asked by. */
const CHAT: string = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/model_chat.json", import.meta.url), "utf8")).calls.find(({ function: called }: Json) => called.endsWith("#chat")).function;
/** What a home says of these reagents, each in use at one version, by the functions it has. */
const reagentsOf = (held: Record<string, string[]>) => ({
  "entry.search": { entries: { more: false, entries: Object.keys(held).map((entry) => ({ entry, active: "1.0.0", description: "", origin: "seed" })) } },
  "entry.inspect": ({ entry, functions }: Json) => (functions ? { functions: { version: "1.0.0", digest: digestOf("1.0.0"), document: { functions: held[entry.split(":").slice(0, 2).join(":")]?.map((name) => ({ name, json: true, params: [] })) } } } : { entry: { entry, active: "1.0.0", versions: [{ version: "1.0.0", digest: digestOf("1.0.0"), origin: "seed", stored_at: 1 }] } }),
});

test("one who is added to the crew uses what is connected first, unless something else is chosen, and is told and given only what is named", async () => {
  const labels = words("crew.set").labels as Record<"title" | "text" | "tools", string>;
  const { ground: on, kernel } = await ground({
    "crew.list": crewWith(),
    "crew.inspect": looksAt(),
    "crew.set": { set: { revision: 1 } },
    "program.list": { programs: { programs: [knownOne()] } },
    "program.status": ({ program }: Json) => stood({ is: "available", account: { is: "signed_in" } })({ program }),
    "program.models": ({ program }: Json) => ({ models: { program, revision: 3, models: [{ model: "opus", name: "Opus" }], default: "opus" } }),
    ...reagentsOf({ "r:local.openai": [CHAT] }),
  });
  const made = await shown(settings(on, "aqua"));
  for (let turn = 0; turn < 12; turn++) await settle();
  const ADD = "Add a crew member";
  // What they use is chosen of what there is: what is ready by its maker's name, or a reagent of one's own. What is connected first is chosen.
  assert.deepEqual([offeredTo(form(made, ADD)), chosenOf(form(made, ADD))], [["Claude Code", "Your own reagent"], "Claude Code"]);
  const uses = { brain: { program: { name: "claude-code" } } };
  await fill(made, ADD, { [labels.title]: "Bo" });
  await fill(made, ADD, { [labels.title]: "Bo Peep", [labels.text]: "Help.", [labels.tools]: " " });
  await fill(made, ADD, { [labels.title]: "Bo Peep", [labels.text]: "Help.", [labels.tools]: "file.read note.add" });
  // They are known by the letters of what they are called, once it was seen that nobody is known so.
  assert.deepEqual(kernel.asked("crew.inspect").map(({ name }) => name).filter((name) => name.startsWith("bo")), ["bo", "bo-peep", "bo-peep"]);
  assert.deepEqual(kernel.asked("crew.set"), [{ name: "bo", title: "Bo", seen: 0, text: "", ...uses }, { name: "bo-peep", title: "Bo Peep", seen: 0, text: "Help.", ...uses }, { name: "bo-peep", title: "Bo Peep", seen: 0, text: "Help.", tools: ["file.read", "note.add"], ...uses }]);
  // Half of what was chosen is said, and nobody is made to use another.
  const named = { [labels.title]: "Bo", [labels.text]: "Help." };
  for (const [half, why] of [[{ Uses: "own", Model: "m-1" }, /^Choose a reagent\.$/], [{ Uses: "own", Reagent: "r:local.openai", Model: "" }, /^Enter a model\.$/]] as const) {
    await fill(made, ADD, { ...named, ...half });
    assert.match(form(made, ADD).classed("trouble")[0]?.textContent ?? "", why);
  }
  assert.equal(kernel.asked("crew.set").length, 3);
  for (const [whole, brain] of [[{ Uses: "own", Reagent: "r:local.openai", Model: "m-1" }, { model: { reagent: "r:local.openai", model: "m-1" } }], [{ Uses: "program claude-code" }, { program: { name: "claude-code" } }], [{ Uses: "program claude-code", Model: "opus" }, { program: { name: "claude-code", model: "opus" } }]] as const) {
    await fill(made, ADD, { ...named, ...whole });
    assert.deepEqual(kernel.asked("crew.set").at(-1)?.brain, brain);
  }
  // Sent, the form is as it began.
  assert.equal(chosenOf(form(made, ADD)), "Claude Code");
});

/** The crew's page over `held`: each reagent's versions, the latest first, by whether each asks a model, and the one in use. What `waits` holds is not answered before that is over. */
const [ADDED, CHANGED] = ["Add a crew member", "Change Ada"] as const;
/** Chooses a reagent of their person's own in the form `made`, where that is not chosen. */
function owns(made: Page): void {
  const which = made.classed("choice")[0]?.tagged("select")[0] as Page;
  if (which.value === "own") return;
  which.value = "own";
  which.dispatch("change");
}
async function choosing(held: Record<string, { active?: string; versions: Record<string, boolean | "busy"> }>, { is, waits = {} }: { is?: string; waits?: Record<string, Promise<void>> } = {}) {
  // Who uses no reagent of their person's own has none chosen as that is said of them.
  const ada = whole("ada", 3, { text: "You count.", brain: is ? thinksBy(is) : { program: { name: "claude-code" } } });
  const load = { now: 0, most: 0 };
  const { ground: on, kernel } = await ground({
    "crew.list": crewWith(ada),
    "crew.inspect": looksAt(() => ada),
    "crew.set": { set: { revision: 9 } },
    "entry.search": { entries: { more: false, entries: Object.entries(held).map(([entry, { active }]) => ({ entry, ...(active ? { active } : {}), description: "", origin: "seed" })) } },
    "entry.inspect": async ({ entry: asked, functions }: Json) => {
      const [kind, name, at] = asked.split(":");
      const entry = `${kind}:${name}`;
      const { active, versions } = held[entry] as (typeof held)[string];
      if (!functions) return { entry: { entry, ...(active ? { active } : {}), versions: Object.keys(versions).map((version) => ({ version, digest: digestOf(version), origin: "seed", stored_at: 1 })) } };
      load.most = Math.max(load.most, ++load.now);
      await (waits[entry] ?? settle());
      load.now--;
      const version = at ?? active ?? "";
      // One that lists its models and describes them is not asked for an answer.
      return versions[version] === "busy" ? refusal("unavailable", "Busy.", "unavailable") : { functions: { version, digest: digestOf(version), document: { functions: ["#describe", "#models", ...(versions[version] ? ["#chat"] : [])].map((one) => ({ name: CHAT.replace("#chat", one), json: true, params: [] })) } } };
    },
  });
  const made = await shown(settings(on, "aqua"));
  const rests = async () => {
    for (let turn = 0; turn < 80; turn++) await settle();
  };
  await rests();
  made.button(CHANGED).click();
  await rests();
  // A reagent is there to choose once it is said that they use one of their person's own.
  for (const title of [ADDED, CHANGED]) owns(form(made, title));
  await rests();
  const field = (title: string, label: string) => form(made, title).tagged("label").find((one) => one.tagged("span")[0]?.textContent === label)?.tagged("select")[0] as Page;
  const offered = (title: string, label: string) => field(title, label).tagged("option").map((option) => option.getAttribute("value"));
  const isLooking = (title: string) => form(made, title).tagged("small").some((one) => one.textContent === "Looking for others…" && !one.hidden);
  return { made, kernel, load, rests, field, offered, isLooking };
}

test("a model's reagent is chosen among those that ask one, and what is chosen already or cannot be looked at is among them", async () => {
  const [IN_USE, OFF, OLDER, BUSY] = ["r:local.openai", "r:local.archive", "r:local.older", "r:local.busy"];
  const { load, offered, isLooking } = await choosing({
    [OFF]: { versions: { "2.0.0": false, "1.0.0": true } },
    "r:local.zip": { versions: { "2.0.0": false, "1.0.0": false } },
    "r:local.files": { active: "1.0.0", versions: { "1.0.0": false } },
    "r:local.http": { active: "1.0.0", versions: { "1.0.0": false } },
    [OLDER]: { active: "2.0.0", versions: { "3.0.0": false, "2.0.0": false, "1.0.0": true } },
    [IN_USE]: { active: "1.0.0", versions: { "1.0.0": true } },
    [BUSY]: { active: "1.0.0", versions: { "1.0.0": "busy" } },
    ...Object.fromEntries(Array.from({ length: 60 }, (_, at) => [`r:local.many-${at}`, { active: "1.0.0", versions: { "1.0.0": false } }])),
  }, { is: "r:local.http" });
  assert.deepEqual(offered(ADDED, "Reagent"), ["", OFF, OLDER, IN_USE, BUSY]);
  assert.deepEqual(offered(CHANGED, "Reagent"), ["", OFF, "r:local.http", OLDER, IN_USE, BUSY]);
  assert.equal(isLooking(ADDED), false);
  // Beside each other, and never so many that the page has no place for another call.
  assert.ok(load.most > 1 && load.most <= 16, `${load.most} at once`);
});

test("a reagent that asks a model can be chosen while others are still looked at, and stays chosen as they are known", async () => {
  let goes = () => {};
  const waits = { "r:local.slow": new Promise<void>((resolve) => (goes = resolve)) };
  const { made, kernel, rests, field, offered, isLooking } = await choosing({ "r:local.slow": { active: "1.0.0", versions: { "1.0.0": true } }, "r:local.openai": { active: "1.0.0", versions: { "1.0.0": true } } }, { waits });
  assert.deepEqual([offered(ADDED, "Reagent"), isLooking(ADDED)], [["", "r:local.openai"], true]);
  field(ADDED, "Reagent").value = "r:local.openai";
  field(ADDED, "Reagent").dispatch("change");
  await rests();
  goes();
  await rests();
  assert.deepEqual([offered(ADDED, "Reagent"), field(ADDED, "Reagent").value, isLooking(ADDED)], [["", "r:local.slow", "r:local.openai"], "r:local.openai", false]);
  const labels = words("crew.set").labels as Record<"title" | "text" | "brain", string>;
  await fill(made, ADDED, { [labels.title]: "Bo", [labels.text]: "Help.", Uses: "own", Model: "gpt-5.2" });
  assert.deepEqual(kernel.asked("crew.set").at(-1)?.brain, thinksBy("r:local.openai"));
});

test("what a reagent can be asked is that of the version in use as it is chosen, whichever was as the page was opened", async () => {
  const ENTRY = "r:local.openai";
  for (const [was, now] of [["1.0.0", "2.0.0"], ["2.0.0", "1.0.0"]] as const) {
    const held = { [ENTRY]: { active: was as string, versions: { "2.0.0": false, "1.0.0": true } } };
    const { made, kernel, rests, field, offered } = await choosing(held);
    assert.deepEqual(offered(ADDED, "Reagent"), ["", ENTRY]);
    held[ENTRY] = { active: now, versions: { "2.0.0": false, "1.0.0": true } };
    field(ADDED, "Reagent").value = ENTRY;
    field(ADDED, "Reagent").dispatch("change");
    await rests();
    const labels = words("crew.set").labels as Record<"title" | "text" | "brain", string>;
    await fill(made, ADDED, { [labels.title]: "Bo", [labels.text]: "Help.", Uses: "own", Model: "gpt-5.2" });
    const isModel = now === "1.0.0";
    assert.deepEqual([kernel.asked("crew.set").map(({ brain }) => brain), form(made, ADDED).classed("trouble")[0]?.textContent], isModel ? [[thinksBy(ENTRY)], ""] : [[], `The version of ${ENTRY} in use isn’t for models. Choose one of its versions.`]);
  }
});

test("a reagent whose version in use asks no model is asked by one of those that do, and no other version is there to choose", async () => {
  const OLDER = "r:local.older";
  const { made, kernel, rests, field, offered } = await choosing({ [OLDER]: { active: "2.0.0", versions: { "3.0.0": false, "2.0.0": false, "1.1.0": true, "1.0.0": true } } }, { is: `${OLDER}:2.0.0` });
  // Whoever thinks by another stays as they are while nobody chooses anew.
  assert.deepEqual([field(CHANGED, "Version").value, offered(CHANGED, "Version")], ["2.0.0", ["", "2.0.0", "1.1.0", "1.0.0"]]);
  field(ADDED, "Reagent").value = OLDER;
  field(ADDED, "Reagent").dispatch("change");
  await rests();
  assert.deepEqual([offered(ADDED, "Version"), field(ADDED, "Version").tagged("option")[0]?.textContent], [["", "1.1.0", "1.0.0"], "Choose one of its versions"]);
  const labels = words("crew.set").labels as Record<"title" | "text" | "brain", string>;
  await fill(made, ADDED, { [labels.title]: "Bo", [labels.text]: "Help.", Uses: "own", Model: "gpt-5.2" });
  assert.deepEqual([form(made, ADDED).classed("trouble")[0]?.textContent, kernel.asked("crew.set")], [`The version of ${OLDER} in use isn’t for models. Choose one of its versions.`, []]);
  await fill(made, ADDED, { Version: "1.0.0" });
  assert.deepEqual(kernel.asked("crew.set").at(-1)?.brain, thinksBy(`${OLDER}:1.0.0`));
});

test("whoever chooses what one of the crew uses is told where the address of a model is changed", async () => {
  const { ground: on } = await ground();
  const add = form(await shown(settings(on, "aqua")), "Add a crew member");
  // It is said where a reagent of one's own is chosen, under that.
  await choosesTo(add, "Your own reagent");
  const own = add.classed("choice-reagent")[0] as Page;
  assert.deepEqual([own.hidden, own.tagged("small").at(-1)?.textContent], [false, "To use another service that works like OpenAI, set its address in the defaults of r:local.openai under Entries, and add a key for it under Credentials."]);
});

test("a model's reagent and its version are chosen of what there is, alike for one who is added and one who is changed", async () => {
  const [Thinks, Model] = ["Uses", "Model"];
  const held: Record<string, string[]> = { "r:local.openai": ["2.1.0", "2.0.3"], "r:local.openrouter": ["2.0.4"] };
  const ada = whole("ada", 3, { text: "You count.", brain: thinksBy("r:local.openai:1.9.0") });
  let isRead = true;
  const { ground: on, kernel } = await ground({
    "crew.list": crewWith(ada),
    "crew.inspect": looksAt(() => ada),
    "crew.set": { set: { revision: 9 } },
    "entry.search": { entries: { more: false, entries: Object.keys(held).map((entry) => ({ entry, active: held[entry]?.[0], description: "Asks a model.", origin: "seed" })) } },
    "entry.inspect": ({ entry }: Json) => (isRead ? { entry: { entry, active: held[entry]?.[0], versions: held[entry]?.map((version) => ({ version, digest: digestOf(version), origin: "seed", stored_at: 1 })) } } : refusal("unavailable", "Busy.", "unavailable")),
  });
  const made = await shown(settings(on, "aqua"));
  const rests = async () => {
    for (let turn = 0; turn < 5; turn++) await settle();
  };
  const field = (title: string, label: string) => form(made, title).tagged("label").find((one) => one.tagged("span")[0]?.textContent === label)?.tagged("select")[0] as Page;
  const offered = (title: string, label: string) => field(title, label).tagged("option").map((option) => option.getAttribute("value"));
  const chooses = async (title: string, label: string, value: string) => {
    field(title, label).value = value;
    field(title, label).dispatch("change");
    await rests();
  };
  const [ADD, CHANGE] = ["Add a crew member", "Change Ada"];
  made.button(CHANGE).click();
  await rests();
  owns(form(made, ADD));
  await rests();
  // Whoever is changed stands as they are, by a version that is here no more too.
  assert.deepEqual([field(CHANGE, "Reagent").value, field(CHANGE, "Version").value, offered(CHANGE, "Version")], ["r:local.openai", "1.9.0", ["", "1.9.0", "2.1.0", "2.0.3"]]);
  assert.deepEqual(offered(ADD, "Version"), [""]);
  for (const title of [ADD, CHANGE]) {
    // What was chosen of one reagent is chosen of no other.
    await chooses(title, "Reagent", "r:local.openrouter");
    assert.deepEqual([field(title, "Version").value, offered(title, "Version")], ["", ["", "2.0.4"]]);
    await chooses(title, "Reagent", "r:local.openai");
    assert.deepEqual([offered(title, "Reagent"), offered(title, "Version")], [["", "r:local.openai", "r:local.openrouter"], ["", "2.1.0", "2.0.3"]]);
  }
  // Versions that cannot be read are said to be, and read when that is asked.
  isRead = false;
  await chooses(ADD, "Reagent", "r:local.openrouter");
  isRead = true;
  const unread = () => form(made, ADD).classed("unread").find((one) => one.textContent.startsWith("Its versions couldn’t be read.")) as Page;
  assert.deepEqual([unread().hidden, offered(ADD, "Version")], [false, [""]]);
  unread().button("Try again").click();
  await rests();
  assert.deepEqual([unread().hidden, offered(ADD, "Version")], [true, ["", "2.0.4"]]);
  await chooses(ADD, "Reagent", "r:local.openai");

  await chooses(ADD, "Version", "2.0.3");
  await fill(made, ADD, { [words("crew.set").labels.title as string]: "Bo", [words("crew.set").labels.text as string]: "Help.", [Thinks]: "own", [Model]: "gpt-5.2" });
  await chooses(CHANGE, "Version", "2.0.3");
  await fill(made, CHANGE, {});
  assert.deepEqual(kernel.asked("crew.set").map(({ name, title, brain }) => [name, title, brain]), [["bo", "Bo", thinksBy("r:local.openai:2.0.3")], ["ada", "Ada", thinksBy("r:local.openai:2.0.3")]]);
  // The one in use, whichever that comes to be, is named by none.
  assert.deepEqual((await changesCrew(ada, { Reagent: "r:local.openai", Version: "" })).sent[0]?.brain, thinksBy("r:local.openai"));
  assert.deepEqual((await changesCrew(ada, { [words("crew.set").labels.text as string]: "You count twice." })).sent[0]?.brain, thinksBy("r:local.openai:1.9.0"));
});

test("one of the crew may think by an exact version of a reagent that is switched off, which starts nothing by itself", async () => {
  const labels = words("crew.set").labels as Record<"title" | "text" | "brain", string>;
  const [OFF, ON] = ["r:local.archive", "r:local.openai"];
  const versions = (...held: string[]) => held.map((version) => ({ version, digest: digestOf(version), origin: "seed", stored_at: 1 }));
  const held: Record<string, Json> = { [OFF]: { versions: versions("1.1.0", "1.0.0") }, [ON]: { active: "2.1.0", versions: versions("2.1.0") } };
  // One that somebody writes and never built has no version to think by.
  const found = [{ entry: OFF, description: "Asks an old model.", origin: "seed" }, { entry: ON, active: "2.1.0", description: "", origin: "seed" }, { entry: "r:local.unbuilt", description: "" }];
  const answers = {
    "crew.set": { set: { revision: 9 } },
    "entry.search": { entries: { more: false, entries: found } },
    "entry.inspect": ({ entry }: Json) => ({ entry: { entry, ...held[entry] } }),
  };
  const ada = whole("ada", 3, { text: "You count.", brain: thinksBy(OFF) });
  const { ground: on, kernel } = await ground({ ...answers, "crew.list": crewWith(ada), "crew.inspect": looksAt(() => ada) });
  const made = await shown(settings(on, "aqua"));
  const [ADD, CHANGE] = ["Add a crew member", "Change Ada"];
  made.button(CHANGE).click();
  for (let turn = 0; turn < 5; turn++) await settle();
  for (const title of [ADD, CHANGE]) owns(form(made, title));
  for (let turn = 0; turn < 5; turn++) await settle();
  const field = (title: string, label: string) => form(made, title).tagged("label").find((one) => one.tagged("span")[0]?.textContent === label)?.tagged("select")[0] as Page;
  const offered = (title: string, label: string) => field(title, label).tagged("option").map(({ textContent }) => textContent);
  const chooses = async (title: string, label: string, value: string) => {
    field(title, label).value = value;
    field(title, label).dispatch("change");
    for (let turn = 0; turn < 5; turn++) await settle();
  };
  const filled = { [ADD]: { [labels.title]: "Bo", [labels.text]: "Help.", Uses: "own", Model: "gpt-5.2" }, [CHANGE]: {} };
  for (const title of [ADD, CHANGE] as const) {
    await chooses(title, "Reagent", ON);
    assert.deepEqual(offered(title, "Version"), ["Whichever is in use", "2.1.0"], title);
    await chooses(title, "Reagent", OFF);
    assert.deepEqual([offered(title, "Reagent"), offered(title, "Version")], [["None", `${OFF}, switched off: Asks an old model.`, ON], ["Choose one of its versions", "1.1.0", "1.0.0"]], title);
    // None of it is in use: nothing is sent before a version is chosen.
    const sent = kernel.asked("crew.set").length;
    await fill(made, title, filled[title] as Record<string, string>);
    assert.deepEqual([form(made, title).classed("trouble")[0]?.textContent, kernel.asked("crew.set").length], [`${OFF} is switched off. Choose one of its versions.`, sent], title);
    await chooses(title, "Version", "1.0.0");
    await fill(made, title, {});
    assert.deepEqual(kernel.asked("crew.set").at(-1)?.brain, thinksBy(`${OFF}:1.0.0`), title);
  }
  // Whoever thinks by it since before it was switched off stays as they are while nobody chooses anew.
  made.button(CHANGE).click();
  for (let turn = 0; turn < 5; turn++) await settle();
  await fill(made, CHANGE, { [labels.text]: "You count twice." });
  assert.deepEqual([kernel.asked("crew.set").at(-1)?.text, kernel.asked("crew.set").at(-1)?.brain], ["You count twice.", thinksBy(OFF)]);

  const { ground: starts } = await ground(answers);
  const automatic = await shown(automation(starts));
  for (const title of ["New schedule", "New feed", "New webhook"]) {
    const reagent = form(automatic, title).tagged("select").find((one) => one.getAttribute("aria-label") === "Reagent") as Page;
    assert.deepEqual(reagent.tagged("option").map((option) => option.getAttribute("value")), ["", ON], title);
  }
});

test("the words a release has for a changed Aqua or its rules stand beside them, to be taken or put back", async () => {
  const tools = ["file.read"];
  const held: Json = {
    rules: { ...whole("rules", 4, { text: "Be kind." }, { text: "Be careful." }), offered: true },
    aqua: whole("aqua", 2, { text: "Mine.", tools }, { ...CAME, text: "You are Aqua." }),
  };
  const { ground: on, kernel } = await ground({
    "crew.list": crewWith(),
    "crew.inspect": ({ name }: Json) => looksAt(() => held[name])({ name }),
    "crew.set": { set: { revision: 9 } },
  });
  const made = await shown(settings(on, "aqua"));
  const opens = async (label: string) => {
    made.button(label).click();
    for (let turn = 0; turn < 3; turn++) await settle();
    return made.classed("ships")[0] as Page;
  };
  const rules = await opens("Change the rules");
  assert.deepEqual([rules.tagged("h3")[0]?.textContent, rules.tagged("pre")[0]?.textContent], ["A new release has new words", "Be careful."]);
  assert.match(form(made, "Change rules").textContent, /follows each new release/);
  await twice(rules, "Use CYFR’s default instructions");
  const own = await opens("Change your Aqua");
  assert.equal(own.tagged("h3")[0]?.textContent, "CYFR’s default words");
  await twice(own, "Use CYFR’s default instructions");
  await twice(await opens("Change your Aqua"), "Reset all to CYFR’s default");
  assert.deepEqual(kernel.asked("crew.set"), [{ name: "rules", seen: 4, release: 1 }, { name: "aqua", seen: 2, release: 1, tools }, { name: "aqua", seen: 2, release: 1 }]);
});

test("one's own words are given up at a second press alone, which says what is lost, and the rules say whose they are", async () => {
  for (const [has, takes, puts] of [
    [{ text: "Mine.", tools: ["note.add"] }, "You lose what you wrote.", "You lose what you wrote and the tools you chose."],
    [{ tools: ["note.add"] }, undefined, "You lose the tools you chose."],
    [{ text: "Mine." }, "You lose what you wrote.", undefined],
  ] as const) {
    const aqua = whole("aqua", 2, has, { ...CAME, text: "You are Aqua." });
    const { ground: on, kernel } = await ground({ "crew.list": crewWith(), "crew.inspect": looksAt(() => aqua) });
    const made = await shown(settings(on, "aqua"));
    made.button("Change your Aqua").click();
    for (let turn = 0; turn < 3; turn++) await settle();
    const ships = made.classed("ships")[0] as Page;
    for (const [label, comes] of [["Use CYFR’s default instructions", takes], ["Reset all to CYFR’s default", puts]] as const) {
      const isThere = ships.tagged("button").some(({ textContent }) => textContent === label);
      assert.equal(isThere, comes !== undefined, label);
      if (!isThere) continue;
      ships.button(label).click();
      await settle();
      assert.equal(ships.classed("asks").at(-1)?.textContent, `${label}: press again${comes}`);
    }
    assert.deepEqual(kernel.asked("crew.set"), []);
  }
  for (const [has, whose] of [[{}, "CYFR’s default"], [{ text: "Be brief." }, "Your own words"]] as const) {
    const { ground: on } = await ground({ "crew.list": crewWith(), "crew.inspect": looksAt(() => whole("rules", 4, has, { text: "Be kind." })) });
    const row = (await shown(settings(on, "aqua"))).classed("row").find((one) => one.textContent.startsWith("Rules for the whole crew"));
    assert.equal(row?.classed("setting-meta")[0]?.textContent, whose);
  }
});

test("words a release has brought since are shown before they are taken", async () => {
  let held: Json = { ...whole("rules", 4, { text: "Be kind." }, { text: "Be careful." }), offered: true };
  const aqua = whole("aqua", 2, {}, { ...CAME, text: "You are Aqua." });
  const { ground: on, kernel } = await ground({
    "crew.list": crewWith(),
    "crew.inspect": ({ name }: Json) => looksAt(() => (name === "rules" ? held : aqua))({ name }),
    "crew.set": ({ release }: Json) => (release === held.release.revision ? { set: { revision: 5 } } : { changed: { revision: 4 } }),
  });
  const made = await shown(settings(on, "aqua"));
  made.button("Change the rules").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  held = { ...held, release: { revision: 5, text: "Be very careful." } };
  const take = async () => {
    await twice(made.classed("ships")[0] as Page, "Use CYFR’s default instructions");
    for (let turn = 0; turn < 5; turn++) await settle();
  };
  await take();
  assert.equal(made.classed("ships")[0]?.tagged("pre")[0]?.textContent, "Be very careful.");
  assert.match(made.classed("trouble").map((one) => one.textContent).join(), /changed in the meantime, so nothing was done/);
  await take();
  assert.deepEqual(kernel.asked("crew.set"), [{ name: "rules", seen: 4, release: 1 }, { name: "rules", seen: 4, release: 5 }]);
  assert.equal(made.classed("ships").length, 0);
});

test("all that was changed elsewhere of a program is shown before it is written over, and only what was changed here is", async () => {
  const [Text, Tools] = [words("crew.set").labels.text as string, words("crew.set").labels.tools as string];
  const at = (revision: number, program: Json, more: Json = {}) => whole("ada", revision, { text: "Be brief.", brain: { program: { name: "claude", ...program } }, ...more });
  /** What is sent over what is there by then, once `values` were filled in. */
  const saves = async (values: Json) => {
    let held = at(3, { model: "opus", effort: "low" });
    const { ground: on, kernel } = await ground({
      "crew.list": crewWith(held),
      "crew.inspect": looksAt(() => held),
      "crew.set": ({ seen }: Json) => (seen === held.revision ? { set: { revision: seen + 1 } } : { changed: { revision: held.revision } }),
    });
    const made = await shown(settings(on, "aqua"));
    made.button("Change Ada").click();
    for (let turn = 0; turn < 3; turn++) await settle();
    held = at(4, { model: "sonnet", effort: "high", access: "plan" }, { tools: ["file.read"], text: "Be thorough." });
    await fill(made, "Change Ada", values);
    const open = form(made, "Change Ada");
    assert.deepEqual(open.tagged("dd").map((of) => of.textContent), ["Be thorough.", "file.read", "the program claude, model sonnet, effort high, access plan"]);
    open.button("Save mine over it").click();
    for (let turn = 0; turn < 5; turn++) await settle();
    return kernel.asked("crew.set").at(-1);
  };
  const now = { name: "ada", seen: 4, title: "Ada", text: "Be thorough.", tools: ["file.read"], brain: { program: { name: "claude", model: "sonnet", effort: "high", access: "plan" } } };
  assert.deepEqual(await saves({ [Text]: "Be kind." }), { ...now, text: "Be kind." });
  assert.deepEqual(await saves({ [Tools]: "note.list" }), { ...now, tools: ["note.list"] });
  // Another model of the program it uses still: how hard that thinks and what it may do are as they were set elsewhere since.
  assert.deepEqual(await saves({ Model: "haiku" }), { ...now, brain: { program: { ...now.brain.program, model: "haiku" } } });
  assert.deepEqual(await saves({ Uses: "program codex" }), { ...now, brain: { program: { name: "codex" } } });
  assert.deepEqual(await saves({ [words("crew.set").labels.retired as string]: true }), { ...now, retired: true });
});

test("the words that are taken are those the form shows, whatever a look that was let go finds after", async () => {
  const at = (release: number) => ({ ...whole("rules", 4, { text: "Be kind." }, { text: `Release ${release}.` }), release: { revision: release, text: `Release ${release}.` }, offered: true });
  const looks: ((held: Json) => void)[] = [];
  let isHeld = false;
  const { ground: on, kernel } = await ground({
    "crew.list": crewWith(),
    "crew.inspect": () => (isHeld ? new Promise((resolve) => looks.push((held) => resolve({ crew: { crew: held } }))) : { crew: { crew: at(1) } }),
    "crew.set": ({ release }: Json) => (release === 3 ? { set: { revision: 5 } } : { changed: { revision: 4 } }),
  });
  const made = await shown(settings(on, "aqua"));
  made.button("Change the rules").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  isHeld = true;
  const open = form(made, "Change rules");
  const choice = open.tagged("fieldset")[0]?.tagged("select")[0] as Page;
  choice.value = "release";
  await fill(made, "Change rules", {});
  // The form is folded: that look is let go of, and the next one finds the second release.
  open.tagged("summary")[0]?.click();
  await fill(made, "Change rules", {});
  assert.equal(looks.length, 2);
  looks[1]?.(at(2));
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual(open.tagged("dd").map((of) => of.textContent), ["Release 2."]);
  looks[0]?.(at(3));
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual(open.tagged("dd").map((of) => of.textContent), ["Release 2."]);
  open.button("Save mine over it").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual(kernel.asked("crew.set").map(({ release }) => release), [1, 1, 2]);
});

test("no late answer opens a form over what is typed in another", async () => {
  const rules: Json = { ...whole("rules", 4, { text: "Be kind." }, { text: "Be careful." }), offered: true };
  const aqua = whole("aqua", 2, { text: "Mine." }, { ...CAME, text: "You are Aqua." });
  for (const how of ["changed", "set", "read"] as const) {
    let answers: ((answer: Json) => void) | undefined;
    const late = () => new Promise<Json>((resolve) => (answers = resolve));
    let looks = 0;
    const { ground: on } = await ground({
      "crew.list": crewWith(),
      // The list of the rules reads them first.
      "crew.inspect": ({ name }: Json) => (name === "rules" && ++looks === 2 && how === "read" ? late() : looksAt(() => (name === "rules" ? rules : aqua))({ name })),
      "crew.set": late,
    });
    const made = await shown(settings(on, "aqua"));
    made.button("Change the rules").click();
    for (let turn = 0; turn < 3; turn++) await settle();
    if (how !== "read") await twice(made.classed("ships")[0] as Page, "Use CYFR’s default instructions");
    made.button("Change your Aqua").click();
    for (let turn = 0; turn < 3; turn++) await settle();
    const typed = form(made, "Change your Aqua").tagged("textarea")[0] as Page;
    typed.value = "A draft.";
    typed.dispatch("input");
    answers?.(how === "read" ? { crew: { crew: rules } } : how === "set" ? { set: { revision: 5 } } : { changed: { revision: 5 } });
    for (let turn = 0; turn < 5; turn++) await settle();
    assert.equal((form(made, "Change your Aqua")?.tagged("textarea")[0] as Page | undefined)?.value, "A draft.", how);
    assert.equal(form(made, "Change rules"), undefined, how);
  }
});

test("an editor holds still while a button of its own is on its way, and closes with nothing that was typed in it", async () => {
  const mine = { text: "Mine.", tools: ["file.read"] };
  const release = { ...CAME, text: "You are Aqua." };
  for (const label of ["Use CYFR’s default instructions", "Reset all to CYFR’s default"]) {
    for (const [draft, how] of [["haiku", "set"], ["haiku", "changed"], ["haiku", "refused"], [undefined, "set"]] as const) {
      const on_ = `${label}, ${draft}, ${how}`;
      let held = whole("aqua", 2, mine, release);
      let answers: ((answer: unknown) => void) | undefined;
      const { ground: on, kernel } = await ground({
        "crew.list": crewWith(),
        "crew.inspect": looksAt(() => held),
        "crew.set": () => new Promise((resolve) => (answers = resolve)),
      });
      const made = await shown(settings(on, "aqua"));
      made.button("Change your Aqua").click();
      for (let turn = 0; turn < 3; turn++) await settle();
      // What is typed is what it may use: its form has nothing else that is one line.
      const model = () => form(made, "Change your Aqua")?.tagged("label").find((one) => one.tagged("span")[0]?.textContent === "May use")?.tagged("input")[0];
      const types = (text: string) => (model()?.selects(0, model()?.value.length), model()?.types(text));
      if (draft) types(draft);
      await twice(made, label);
      // Nothing is typed, sent or pressed while that is on its way.
      types("sonnet");
      assert.equal(model()?.value, draft ?? "file.read", on_);
      for (const other of ["Change your Aqua", "Use CYFR’s default instructions"]) made.classed("setting-detail")[0]?.button(other).click();
      await settle();
      assert.equal(kernel.asked("crew.set").length, 1, on_);

      if (how === "set") held = whole("aqua", 3, label.startsWith("Use") ? { tools: mine.tools } : {}, release);
      if (how === "changed") held = whole("aqua", 3, { ...mine, text: "Another." }, release);
      answers?.(how === "set" ? { set: { revision: 3 } } : how === "changed" ? { changed: { revision: 3 } } : refusal("unavailable", "Not just now."));
      for (let turn = 0; turn < 8; turn++) await settle();
      if (!draft) {
        assert.equal(form(made, "Change your Aqua"), undefined, on_);
        continue;
      }
      // The draft is there, can be typed on, and is saved over what is there by now.
      assert.equal(model()?.value, draft, on_);
      if (how === "set") assert.match(made.classed("feedback").map((one) => one.textContent).join(), /What you filled in for your Aqua is still here and not saved/, on_);
      types("sonnet");
      assert.equal(model()?.value, "sonnet", on_);
      if (how !== "set") continue;
      made.classed("setting-detail")[0]?.button("Change your Aqua").click();
      await settle();
      answers?.({ changed: { revision: 3 } });
      for (let turn = 0; turn < 8; turn++) await settle();
      made.button("Save mine over it").click();
      await settle();
      assert.deepEqual(kernel.asked("crew.set").at(-1), { name: "aqua", seen: 3, release: 1, tools: ["sonnet"] }, on_);
    }
  }
});

test("nothing takes the place of an editor that stands filled in: another is opened once it is sent or closed", async () => {
  const aqua = whole("aqua", 2, { text: "Mine." }, { ...CAME, text: "You are Aqua." });
  let looks = 0;
  let reads!: (one: Json) => void;
  const { ground: on } = await ground({
    "crew.list": crewWith(),
    // It is read with its page and as it is opened, and once more as its words were taken.
    "crew.inspect": ({ name }: Json) => (name !== "aqua" ? looksAt()({ name }) : ++looks <= 2 ? { crew: { crew: aqua } } : new Promise((resolve) => (reads = (one) => resolve({ crew: { crew: one } })))),
    "crew.set": { set: { revision: 3 } },
  });
  const made = await shown(settings(on, "aqua"));
  made.button("Change your Aqua").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  const model = form(made, "Change your Aqua").tagged("label").find((one) => one.tagged("span")[0]?.textContent === "May use")?.tagged("input")[0] as Page;
  model.types("haiku");
  await twice(made, "Use CYFR’s default instructions");
  for (let turn = 0; turn < 3; turn++) await settle();
  // The rules are asked for while something stands filled in for the Aqua: that stays, and the page says why nothing was opened.
  made.button("Change the rules").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.deepEqual([made.tagged("details").some((one) => one.tagged("summary")[0]?.textContent === "Change rules"), model.value], [false, "note.addhaiku"]);
  assert.match(made.textContent, /Change your Aqua is filled in and not sent\. Send it or press Cancel first\./);
  reads({ ...aqua, revision: 3 });
  for (let turn = 0; turn < 5; turn++) await settle();
  // Cancelled, it is nobody's any more, and the rules open.
  form(made, "Change your Aqua").button("Cancel").click();
  made.button("Change the rules").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  assert.ok(form(made, "Change rules"));
});

test("a crew member who was changed elsewhere is not saved over unseen: what was typed stays, and what is there now is shown", async () => {
  const labels = words("crew.set").labels as { text: string; tools: string };
  const at = (revision: number, text: string) => whole("ada", revision, { text });
  let held = at(3, "Be brief.");
  const { ground: on, kernel } = await ground({
    "crew.list": crewWith(held),
    "crew.inspect": looksAt(() => held),
    "crew.set": ({ seen, text }: Json) => (seen === held.revision ? ((held = at(seen + 1, text)), { set: { revision: held.revision } }) : { changed: { revision: held.revision } }),
  });
  const made = await shown(settings(on, "aqua"));
  made.button("Change Ada").click();
  for (let turn = 0; turn < 3; turn++) await settle();
  held = at(4, "Be thorough.");

  await fill(made, "Change Ada", { [labels.text]: "Be kind." });
  const open = form(made, "Change Ada");
  const typed = open.tagged("textarea")[0] as Page;
  assert.deepEqual([open.getAttribute("open"), typed.value, held], ["", "Be kind.", at(4, "Be thorough.")]);
  assert.match(open.classed("trouble")[0]?.textContent ?? "", /^Ada was changed elsewhere since you opened this\. Nothing was saved/);
  assert.deepEqual([open.tagged("dt").map((of) => of.textContent), open.tagged("dd").map((of) => of.textContent)], [[labels.text], ["Be thorough."]]);
  assert.throws(() => open.button("Change Ada"));

  // Whoever folds the form there has agreed to nothing: it is asked anew.
  open.tagged("summary")[0]?.click();
  open.open = true;
  await fill(made, "Change Ada", {});
  assert.deepEqual(held, at(4, "Be thorough."));
  open.button("Save mine over it").click();
  await settle();
  assert.deepEqual([held, kernel.asked("crew.set").map(({ seen }) => seen)], [at(5, "Be kind."), [3, 3, 4]]);
  assert.equal(form(made, "Change Ada"), undefined);
});

test("a file of a source that was changed elsewhere is not removed, and the page says so", async () => {
  const { ground: on, kernel } = await ground({ "source.write": { changed: { revision: 9 } } });
  const made = await shown(entry(on, "t:local.weather-lookup"));
  const read = kernel.asked("entry.inspect").length;
  made.button("Remove").click();
  await settle();
  assert.match(made.classed("trouble")[0]?.textContent ?? "", /changed elsewhere, so nothing was done/);
  assert.equal(kernel.asked("entry.inspect").length, read);
});

test("a picker shows what it is handed by its words, finds in a long list, and keeps no choice that is there no more", async () => {
  page();
  const choices = new Choices("You have none.");
  let chosen = 0;
  const free = picker("Thread", choices, { chose: () => void chosen++ });
  const kept = picker("Thread", choices, { value: "gone", optional: true });
  const [one, other] = [free, kept].map(({ element }) => element as unknown as Page) as [Page, Page];
  const shows = (of: Page) => of.tagged("option").map((option) => option.textContent);
  const pick = (value: string) => {
    const select = one.tagged("select")[0] as Page;
    select.value = value;
    select.dispatch("change");
  };
  assert.deepEqual([shows(one), shows(other), kept.read()], [["Loading…"], ["Loading…", "Loading…"], "gone"]);

  await choices.offer(() => Promise.resolve([["a", "Garden"], ["b", "Plans"]]));
  assert.deepEqual([shows(one), shows(other)], [["Choose one", "Garden", "Plans"], ["None", "No longer in this list", "Garden", "Plans"]]);
  assert.deepEqual([free.read(), kept.read(), one.tagged("input")], [undefined, "gone", []]);
  pick("b");
  assert.deepEqual([free.read(), chosen], ["b", 1]);

  const many = Array.from({ length: 20 }, (_, at): Choice => [`t${at}`, `Thread ${at}`]);
  await choices.offer(() => Promise.resolve([...many, ["b", "Plans"]]));
  // A choice is of the list it was made from: of another, none is made yet.
  assert.deepEqual([free.read(), shows(one).length], [undefined, 22]);
  pick("b");
  const find = one.tagged("input")[0] as Page;
  find.value = "THREAD 1";
  find.dispatch("input");
  // What is chosen stays in sight, whatever is looked for.
  assert.deepEqual(shows(one), ["Choose one", "Thread 1", ...Array.from({ length: 10 }, (_, at) => `Thread ${at + 10}`), "Plans"]);
  assert.equal(free.read(), "b");

  // An older reading that comes late is not shown over a newer one, and one that failed does not say that there are none.
  let late: (choices: Choice[]) => void = () => {};
  const older = choices.offer(() => new Promise((come) => (late = come)));
  await choices.offer(() => Promise.resolve([["a", "Garden"]]));
  late([["b", "Plans"]]);
  await older;
  assert.deepEqual([shows(one), free.read()], [["Choose one", "Garden"], undefined]);
  await choices.offer(() => Promise.reject(new Error("away")));
  assert.deepEqual([shows(one), shows(other), kept.read()], [["This list couldn’t be read."], ["This list couldn’t be read.", "This list couldn’t be read."], "gone"]);
  await choices.offer(() => Promise.resolve([]));
  assert.deepEqual([shows(one), kept.read()], [["You have none."], "gone"]);
});

test("a thread in which nothing was offered says so, and where the files are that were sent in it", async () => {
  const garden = "sth_01a09fee-045b-770b-b745-a62792bb8701";
  const { ground: on, gone } = await ground({
    "shared_thread.list": { threads: { more: false, threads: [{ thread: garden, title: "Garden", archived: false, others: [OTHER_PERSON], seated: 2 }] } },
    "shared_thread.people": { people: { more: false, people: [ME, OTHER_PERSON] } },
    "file.offers": { offers: { offers: [] } },
  });
  const view = files(on);
  const made = await shown(view);
  // Offered and sent are two things, and the part says so before a thread is chosen.
  const sent = "Files sent with a message aren’t listed here. They’re in the thread.";
  assert.ok(made.textContent.includes(`Choose a shared thread to see the copies of files offered to you or by you in it, or to offer some. ${sent}`), made.textContent);
  const thread = made.tagged("select")[0] as Page;
  thread.value = garden;
  thread.dispatch("change");
  await shown(view);
  assert.ok(made.textContent.includes(`No copy of a file was offered to you or by you in this thread. ${sent}`), made.textContent);
  made.button("Open the thread").click();
  assert.deepEqual(gone.at(-1), { page: "thread", thread: garden });
});

test("files are offered to whoever was chosen of the thread that is chosen, and to nobody while who sits there is not known", async () => {
  const [garden, plans] = ["sth_01a09fee-045b-770b-b745-a62792bb8701", "sth_01a09fee-045b-770b-b745-a62792bb8702"];
  const seats = { people: { more: false, people: [ME, OTHER_PERSON, fixtureId("usr", 5)] } };
  const everyone = [ME, OTHER_PERSON, fixtureId("usr", 5)].map((person, nth) => ({ person, name: ["me", "bob", "eve"][nth] }));
  let sits: unknown = seats;
  let come: (offers: unknown) => void = () => {};
  const { ground: on, kernel } = await ground({
    "shared_thread.list": { threads: { more: false, threads: [garden, plans].map((thread, at) => ({ thread, title: ["Garden", "Plans"][at], archived: false, others: [OTHER_PERSON], seated: 2 })) } },
    "shared_thread.everyone": { everyone: { more: false, people: everyone } },
    "shared_thread.people": () => sits,
    "file.offers": ({ thread }: Json) => (thread === garden ? { offers: { offers: [] } } : new Promise((resolve) => (come = resolve))),
    "file.offer": { offered: { offer: "ofr_1", expires_at: 1 } },
  });
  const view = files(on);
  const made = await shown(view);
  const thread = made.tagged("select")[0] as Page;
  const chooses = async (id: string) => {
    thread.value = id;
    thread.dispatch("change");
    await shown(view);
  };
  await chooses(garden);
  const open = form(made, "Offer files to someone");
  open.open = true;
  const to = open.tagged("select")[0] as Page;
  to.value = OTHER_PERSON;
  to.dispatch("change");

  // Who sits in the next thread is still being read, and then was not.
  let late: (people: unknown) => void = () => {};
  for (const next of [new Promise((resolve) => (late = resolve)), refusal("unavailable", "This CYFR is out of reach.")]) {
    sits = next;
    await chooses(plans);
    open.button("Offer files to someone").click();
    await shown(view);
    assert.deepEqual([to.value, kernel.asked("file.offer")], ["", []]);
    assert.match(open.classed("trouble")[0]?.textContent ?? "", /^To is missing/);
    late(seats);
    await shown(view);
    // The same person sits there too, and was chosen for the other thread.
    assert.equal(to.value, "");
  }

  // The offers of a thread that is chosen no more are not shown when they come.
  await chooses("");
  come({ offers: { offers: [{ offer: "ofr_2", files: [{ name: "a.txt", size: 1 }], from: OTHER_PERSON, to: ME, state: "offered", expires_at: 1 }] } });
  await shown(view);
  assert.ok(!made.textContent.includes("a.txt"));
  assert.equal(open.hidden, true);
});

test("shared threads that read alike are told apart by who sits there, and then by when they were begun, and never by an id", async () => {
  const id = (hour: number, end: string) => `sth_${(Date.UTC(2027, 0, 31, hour)).toString(16).padStart(12, "0").replace(/^(.{8})/, "$1-")}-770b-b745-a62792bb87${end}`;
  const [garden, one, other, third] = [id(8, "01"), id(9, "02"), id(10, "03"), id(11, "04")];
  const { ground: on, kernel } = await ground({
    "shared_thread.list": { threads: { more: false, threads: [[garden, "Garden"], [one, "Plans"], [other, "Plans"], [third, "Plans"]].map(([thread, title]) => ({ thread, title, archived: false, others: thread === third ? [] : [OTHER_PERSON], seated: thread === third ? 1 : 2 })) } },
  });
  const words = (await shown(files(on))).tagged("select")[0]?.tagged("option").map((option) => option.textContent) ?? [];
  const at = (hour: number) => new Date(Date.UTC(2027, 0, 31, hour)).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "medium" });
  assert.deepEqual(words, ["Choose one", "Group with @bob: “Garden”", `Group with @bob: “Plans”, begun ${at(9)}`, `Group with @bob: “Plans”, begun ${at(10)}`, "Group with nobody else: “Plans”"]);
  // Who sits there comes with the list: nothing more is asked for the choices.
  assert.deepEqual(kernel.asked("shared_thread.people"), []);
});

test("no two choices read alike, whatever people and threads are called and whenever they were begun", async () => {
  // Three threads of one title, begun in the same second: two with somebody called alike, and one with the same person as the first.
  const id = (end: string) => `sth_01a09fee-045b-770b-b745-a62792bb87${end}`;
  const [EVE, OTHER_EVE] = ["usr_01a09fee-045b-770b-b745-a62792bb87e1", "usr_01a09fee-045b-770b-b745-a62792bb87e2"];
  const everyone = { more: false, people: [{ person: ME, name: "me" }, { person: EVE, name: "eve" }, { person: OTHER_EVE, name: "eve" }] };
  const sits: Record<string, string[]> = { [id("01")]: [EVE], [id("02")]: [OTHER_EVE], [id("03")]: [EVE], [id("04")]: [EVE, OTHER_EVE] };
  const { ground: on, kernel } = await ground({
    "shared_thread.list": { threads: { more: false, threads: [...Object.keys(sits)].reverse().map((thread) => ({ thread, title: "Plans", archived: false, others: sits[thread], seated: 1 + (sits[thread]?.length ?? 0) })) } },
    "shared_thread.people": ({ thread }: Json) => ({ people: { more: false, people: sits[thread] ?? [] } }),
    // Two people hold one name: where a person becomes words they are told apart, by the end of their ids and by no account.
    "shared_thread.everyone": () => ({ everyone }),
    "file.offers": { offers: { offers: [] } },
  });
  const view = files(on);
  const made = await shown(view);
  const thread = made.tagged("select")[0] as Page;
  const words = (of: Page) => of.tagged("option").map((option) => option.textContent);
  const begun = new Date(0x01a09fee045b).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "medium" });
  assert.deepEqual(words(thread), [
    "Choose one",
    "Group with @eve (…87e1), @eve (…87e2): “Plans”",
    `Group with @eve (…87e1): “Plans”, begun ${begun} (2 of 2)`,
    "Group with @eve (…87e2): “Plans”",
    `Group with @eve (…87e1): “Plans”, begun ${begun} (1 of 2)`,
  ]);
  thread.value = id("04");
  thread.dispatch("change");
  await shown(view);
  assert.deepEqual(words(form(made, "Offer files to someone").tagged("select")[0] as Page), ["Choose one", "@eve (…87e1)", "@eve (…87e2)"]);
  assert.equal(kernel.asked("file.offers").length, 1);
  // Whoever is called something else by now is so in both lists, and what was chosen stays.
  everyone.people[2] = { person: OTHER_EVE, name: "ada" };
  await on.people.refresh();
  assert.deepEqual([words(form(made, "Offer files to someone").tagged("select")[0] as Page), thread.value], [["Choose one", "@eve", "@ada"], id("04")]);
  assert.equal(words(thread)[1], "Group with @eve, @ada: “Plans”");
});

test("an open form of Files says who somebody is as that changes, and keeps who was chosen and what was written", async () => {
  const [EVE, OTHER_EVE] = ["usr_01a09fee-045b-770b-b745-a62792bb8702", "usr_01a09fee-045b-770b-b745-a62792ba8702"];
  const [pair, group, late] = [fixtureId("sth", 1), fixtureId("sth", 2), fixtureId("sth", 3)];
  const everyone = { more: false, people: [{ person: ME, name: "me" }, { person: EVE, name: "eve" }, { person: OTHER_EVE }] as { person: string; name?: string }[] };
  let come: (people: unknown) => void = () => {};
  const { ground: on, kernel } = await ground({
    "shared_thread.everyone": () => ({ everyone }),
    "shared_thread.list": { threads: { more: false, threads: [{ thread: pair, kind: "pair", archived: false, others: [EVE], seated: 2 }, { thread: group, kind: "group", title: "Plans", archived: false, others: [EVE, OTHER_EVE], seated: 3 }, { thread: late, kind: "group", title: "Late", archived: false, others: [EVE], seated: 2 }] } },
    "shared_thread.people": ({ thread }: Json) => (thread === late ? new Promise((resolve) => (come = resolve)) : { people: { more: false, people: [ME, EVE, OTHER_EVE] } }),
    "file.offers": { offers: { offers: [] } },
    "file.offer": { offered: { offer: fixtureId("ofr", 1), expires_at: 1 } },
    "file.list": ({ folder }: Json) => ({ files: { files: folder === "data/" ? [{ folder: "plans" }] : [{ file: { name: "week.md", revision: 1, size: 1, written_at: 1 } }] } }),
  });
  const view = files(on);
  const made = await shown(view);
  const thread = made.tagged("select")[0] as Page;
  const chooses = async (from: Page, of: string) => {
    from.value = of;
    from.dispatch("change");
    await shown(view);
  };
  await chooses(thread, group);
  const open = form(made, "Offer files to someone");
  open.open = true;
  const to = open.tagged("select")[0] as Page;
  const chosen = () => open.classed("chosen")[0]?.tagged("button").map(({ textContent }) => textContent);
  await chooses(to, EVE);
  open.dispatch("toggle");
  await shown(view);
  await chooses(open.tagged("select")[1] as Page, "data/plans/week.md");
  const words = (of: Page) => of.tagged("option").map((option) => option.textContent);
  const nobody = "Someone (…8702)";
  assert.deepEqual([words(thread), words(to)], [["Choose one", "With @eve alone", `Group with @eve, ${nobody}: “Plans”`, "Group with @eve: “Late”"], ["Choose one", "@eve", nobody]]);

  // Somebody else holds the same name by now: both are told apart, in either list.
  everyone.people[2] = { person: OTHER_EVE, name: "eve" };
  await on.people.refresh();
  assert.deepEqual([words(thread), words(to)], [["Choose one", "With @eve (…b8702) alone", "Group with @eve (…b8702), @eve (…a8702): “Plans”", "Group with @eve (…b8702): “Late”"], ["Choose one", "@eve (…b8702)", "@eve (…a8702)"]]);
  assert.deepEqual([thread.value, to.value, chosen(), open.open], [group, EVE, ["plans/week.md ×"], true]);
  open.button("Offer files to someone").click();
  await shown(view);
  assert.deepEqual(kernel.asked("file.offer"), [{ thread: group, to: EVE, files: ["data/plans/week.md"] }]);

  // While who sits in another thread is still being read, a name that changes brings back nobody of the last one.
  await chooses(thread, late);
  everyone.people[2] = { person: OTHER_EVE, name: "ada" };
  await on.people.refresh();
  assert.deepEqual([words(to), to.value, words(thread)[1]], [["Loading…"], "", "With @eve alone"]);
  come({ people: { more: false, people: [ME, EVE] } });
  await shown(view);
  assert.deepEqual(words(to), ["Choose one", "@eve"]);
});

test("a choice keeps apart from others however any of them is called, a number of the picker's own among them", async () => {
  page();
  const choices = new Choices("You have none.");
  const made = picker("Thread", choices, { optional: true }).element as unknown as Page;
  const shows = () => made.tagged("option").map((option) => option.textContent);
  const listed: Choice[] = [["c", "Plans"], ["a", "Plans"], ["b", "Plans (1 of 2)"], ["d", " Plans  (2 of 2) "], ["e", "Plans (2 of 2)"], ["f", "None"], ["g", "Caf\u00e9"], ["h", "Cafe\u0301"]];
  await choices.offer(() => Promise.resolve(listed));
  const words = shows();
  assert.deepEqual([words.length, new Set(words.map((one) => one.replace(/\s+/g, " ").trim().normalize("NFC"))).size], [9, 9]);
  // Each is called the same whatever order they come in.
  const called = Object.fromEntries(listed.map(([of], nth) => [of, words[nth + 1]]));
  await choices.offer(() => Promise.resolve([...listed].reverse()));
  assert.deepEqual(shows().slice(1), [...listed].reverse().map(([of]) => called[of]));
  assert.deepEqual([called.b, called.a], ["Plans (1 of 2)", "Plans (1 of 2) (2)"]);
});

test("a choice is found by its name however its accents are spelled", async () => {
  page();
  const choices = new Choices("You have none.");
  const made = picker("Thread", choices).element as unknown as Page;
  await choices.offer(() => Promise.resolve([...Array.from({ length: 12 }, (_, at): Choice => [`t${at}`, `Thread ${at}`]), ["c", "Cafe\u0301"]]));
  const find = made.tagged("input")[0] as Page;
  for (const asked of ["Cafe\u0301", "caf\u00e9", "  CAFE\u0301 "]) {
    find.value = asked;
    find.dispatch("input");
    assert.deepEqual(made.tagged("option").map((option) => option.textContent), ["Choose one", "Caf\u00e9"], asked);
  }
});

test("two threads whose titles are one word spelled in two ways are told apart as any two alike", async () => {
  const [one, other] = ["sth_01a09fee-045b-770b-b745-a62792bb8701", "sth_01a09fee-045b-770b-b745-a62792bb8702"];
  const { ground: on } = await ground({
    "shared_thread.list": { threads: { more: false, threads: [{ thread: one, title: "Caf\u00e9", archived: false, others: [OTHER_PERSON], seated: 2 }, { thread: other, title: "Cafe\u0301", archived: false, others: [OTHER_PERSON], seated: 2 }] } },
  });
  const begun = new Date(0x01a09fee045b).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "medium" });
  assert.deepEqual((await shown(files(on))).tagged("select")[0]?.tagged("option").map((option) => option.textContent), ["Choose one", ...[1, 2].map((nth) => `Group with @bob: “Caf\u00e9”, begun ${begun} (${nth} of 2)`)]);
});

test("files that were taken stand in the folder at once, and the page says where they are", async () => {
  const offer = fixtureId("ofr", 2);
  const folder = `data/${offer}/`;
  const other = `data/${offer}-2/`;
  const at = (folder: string, ...names: string[]) => names.map((name) => ({ name, path: `${folder}${name}` }));
  for (const [landed, says, ways] of [
    [at(folder, "a.txt"), `Saved. “a.txt” is in ${folder}`, [folder]],
    [at(folder, "a.txt", "b.txt", "c.txt"), `Saved. “a.txt”, “b.txt” and “c.txt” are in ${folder}`, [folder]],
    [at(folder, "a.txt", "b.txt", "c.txt", "d.txt"), `Saved. 4 files are in ${folder}`, [folder]],
    // Each is said to be where it is, and what is on its way to be nowhere yet.
    [[{ name: "a.txt" }, ...at(folder, "b.txt"), ...at(other, "c.txt")], `Saved. “a.txt” is still on the way: look in Files again in a moment.“b.txt” is in ${folder}“c.txt” is in ${other}`, [folder, other]],
    [[{ name: "a.txt" }, { name: "b.txt" }], "Saved. “a.txt” and “b.txt” are still on the way: look in Files again in a moment.", []],
    // What whoever offered it called it ends no sentence of the page's.
    [at(folder, ENDS), `Saved. ${SAID} is in ${folder}`, [folder]],
  ] as const) {
    let state = "offered";
    const { ground: on, gone } = await ground({
      "shared_thread.list": { threads: { more: false, threads: [{ thread: SHARED, title: "Garden", archived: false, others: [], seated: 1 }] } },
      "file.offers": () => ({ offers: { offers: [{ offer, files: landed.map(({ name }) => ({ name, size: 1 })), from: OTHER_PERSON, to: ME, state, expires_at: 1 }] } }),
      "file.list": () => ({ files: { files: state === "accepted" && ways.length > 0 ? [{ folder: offer }] : [] } }),
      "file.accept": () => ((state = "accepted"), { accepted: { offer, files: landed } }),
    });
    const view = files(on);
    const made = await shown(view);
    const thread = made.tagged("select")[0] as Page;
    thread.value = SHARED;
    thread.dispatch("change");
    await shown(view);
    assert.equal(made.classed("nothing-said")[0]?.tagged("strong")[0]?.textContent, "No files yet");
    made.button(words("file.accept").title).click();
    await shown(view);
    const [said] = made.classed("feedback").filter(({ textContent }) => textContent.startsWith("Saved."));
    assert.equal(said?.textContent, says);
    assert.deepEqual(made.classed("listing")[0]?.classed("row").map((row) => row.tagged("strong")[0]?.textContent), ways.length > 0 ? [`${offer}/`] : []);
    for (const way of ways) {
      said?.button(way).click();
      assert.deepEqual(gone.at(-1), { page: "files", path: way });
    }
  }
});

test("the shared thread that is chosen stands whole under its list, by what it is called by now", async () => {
  const [one, other] = [fixtureId("sth", 1), fixtureId("sth", 2)];
  let name = "bob";
  const { ground: on } = await ground({
    "shared_thread.list": { threads: { more: false, threads: [[one, "Spring brochure"], [other, "Spring brochure, proofs"]].map(([thread, title]) => ({ thread, title, archived: false, others: [OTHER_PERSON], seated: 2 })) } },
    "shared_thread.everyone": () => ({ everyone: { more: false, people: [{ person: ME, name: "me" }, { person: OTHER_PERSON, name }] } }),
  });
  const view = files(on);
  const made = await shown(view);
  const list = made.tagged("select")[0] as Page;
  const says = () => (list.parentElement?.parentElement as Page).tagged("p").map(({ textContent }) => textContent).filter((text) => text.startsWith("Group with"));
  assert.deepEqual(says(), []);
  for (const [thread, title] of [[one, "Spring brochure"], [other, "Spring brochure, proofs"]] as const) {
    list.value = thread;
    list.dispatch("change");
    await shown(view);
    assert.deepEqual(says(), [`Group with @bob: “${title}”`]);
  }
  name = "robert";
  await on.people.refresh();
  assert.deepEqual(says(), ["Group with @robert: “Spring brochure, proofs”"]);
  list.value = "";
  list.dispatch("change");
  await shown(view);
  assert.deepEqual(says(), []);
});

test("what is done of an offer once its thread is chosen no more reads nothing of no thread", async () => {
  const offer = fixtureId("ofr", 2);
  let come: (answer: unknown) => void = () => {};
  const { ground: on, kernel } = await ground({
    "shared_thread.list": { threads: { more: false, threads: [{ thread: SHARED, title: "Garden", archived: false, others: [], seated: 1 }] } },
    "file.offers": { offers: { offers: [{ offer, files: [{ name: "a.txt", size: 1 }], from: OTHER_PERSON, to: ME, state: "offered", expires_at: 1 }] } },
    "file.accept": () => new Promise((resolve) => (come = resolve)),
  });
  const view = files(on);
  const made = await shown(view);
  const thread = made.tagged("select")[0] as Page;
  const chooses = async (id: string) => {
    thread.value = id;
    thread.dispatch("change");
    await shown(view);
  };
  await chooses(SHARED);
  made.button(words("file.accept").title).click();
  await chooses("");
  assert.deepEqual(kernel.asked("file.accept").map((call) => call.offer), [offer]);
  come({ accepted: { offer, files: [] } });
  await shown(view);
  assert.equal(kernel.asked("file.offers").length, 1);
  assert.ok(made.classed("trouble").every((trouble) => trouble.textContent === ""));
});

test("a chat is listed by the name of its app, whichever it is, and one of the person's own choosing by what they called it", async () => {
  const chat = (platform: string, more: Json = {}) => ({ channel: `std_${platform}`, platform, state: "active", allow_once: false, made_at: 1, ...more });
  const channels = [...["telegram", "slack", "discord", "whatsapp"].map((platform) => chat(platform)), chat("external", { label: "Matrix" })];
  const { ground: on } = await ground({ "channel.list": { channels: { channels, more: false } } });
  const made = await shown(settings(on, "chats"));
  assert.deepEqual(made.classed("row").map((row) => row.tagged("strong")[0]?.textContent), ["Telegram", "Slack", "Discord", "WhatsApp", "Matrix"]);
  assert.deepEqual(made.classed("pill").map((label) => label.textContent), Array(5).fill("Active"));
});

/** The page of tool servers over one that stands as `is`, with what it offers. */
async function offering(is: Json, more: Json = {}) {
  const stands = { state: "connected", names: [] as string[], ...is };
  const { ground: on, kernel } = await ground({
    "toolserver.list": ({ server, after }: Json) => {
      if (after && (stands as Json).busy) return refusal("busy", "This CYFR is busy. Try again.");
      const { state, reason, names, count = names.length } = stands as Json;
      if (!server) return { servers: { servers: [{ server: "search", reached: { url: MCP }, state, reason, tools: count, revision: 1 }] } };
      const from = after ? names.indexOf(after) + 1 : 0;
      return { tools: { state, reason, count, of: names.join(), tools: names.slice(from, from + 64).map((tool: string) => ({ tool })), next: names[from + 64] && names[from + 63] } };
    },
    ...more,
  });
  const view = settings(on, "servers");
  const made = await shown(view);
  const says = () => {
    const [summary, part] = [made.classed("setting-meta")[0] as Page, made.classed("part").at(-1) as Page];
    return { pill: summary.classed("pill")[0]?.textContent, summary: summary.textContent, rows: part.classed("row").length, empty: part.classed("empty")[0]?.textContent, notice: part.classed("list-error")[0]?.tagged("span")[0]?.textContent, retry: !part.button("Retry").hidden };
  };
  const presses = async (label: string) => {
    made.tagged("button").filter((it) => it.textContent === label && !it.hidden).at(-1)?.click();
    for (let turn = 0; turn < 5; turn++) await settle();
    return says();
  };
  return { stands: stands as Json, view, kernel, says, presses };
}

test("a server that has not answered, or that fails, is not said to offer nothing, and is asked again by Retry", async () => {
  const { stands, kernel, presses } = await offering({ state: "unasked" }, { "toolserver.check": () => ({ checked: Object.assign(stands, becomes) && { server: "search", state: stands.state } }) });
  let becomes: Json = {};
  const unasked = await presses("Its tools");
  assert.deepEqual([unasked.pill, unasked.empty, unasked.notice, unasked.retry], ["Connecting", undefined, "It hasn’t answered yet. Its tools are listed once it has.", true]);
  becomes = { state: "failing", reason: "unreachable" };
  const failing = await presses("Retry");
  assert.deepEqual(kernel.asked("toolserver.check"), [{ server: "search" }]);
  assert.deepEqual([failing.pill, failing.rows, failing.empty], ["Failing", 0, undefined]);
  for (const said of [failing.summary, failing.notice]) assert.match(said ?? "", /Nothing answers at its address\. Check that it is running/);
  // The two say the same once it is back.
  becomes = { state: "connected", reason: undefined, names: ["search"] };
  const back = await presses("Retry");
  assert.deepEqual([back.pill, back.rows, back.notice, back.retry], ["Connected", 1, "", false]);
  assert.match(back.summary, /1 tool$/);
  Object.assign(stands, { names: [] });
  assert.equal((await presses("Its tools")).empty, "This server offers no tools, or none of those you chose.");
});

test("more of a server's tools stands with those before it only where they are of one list", async () => {
  const names = Array.from({ length: 65 }, (_, n) => `t${String(n).padStart(2, "0")}`);
  const { stands, presses } = await offering({ state: "failing", reason: "troubled", names });
  const first = await presses("Its tools");
  assert.deepEqual([first.rows, first.retry], [64, true]);
  const all = await presses("More");
  assert.deepEqual([all.rows, all.retry, all.notice], [65, true, first.notice]);
  await presses("Its tools");
  Object.assign(stands, { state: "connected", reason: undefined, names: [] });
  const none = await presses("More");
  assert.deepEqual([none.rows, none.pill, none.retry, none.empty], [0, "Connected", false, "This server offers no tools, or none of those you chose."]);
});

test("while a server is asked again it is said one thing of, however its tools are looked at meanwhile", async () => {
  let ends = () => {};
  const { stands, view, says, presses } = await offering({ state: "failing", reason: "unreachable" }, {
    "toolserver.check": () => new Promise((resolve) => void (ends = () => resolve({ checked: { server: "search", state: "connected" } }))),
  });
  const comesBack = async () => {
    Object.assign(stands, { state: "connected", reason: undefined, names: ["search"] });
    ends();
    for (let turn = 0; turn < 8; turn++) await settle();
    const { pill, rows, notice, retry } = says();
    assert.deepEqual([pill, rows, notice, retry], ["Connected", 1, "", false]);
  };
  for (const meanwhile of [() => presses("Its tools"), async () => (view.reach?.(false, false), view.reach?.(true, true))]) {
    Object.assign(stands, { state: "failing", reason: "unreachable", names: [] });
    view.reach?.(true, true);
    for (let turn = 0; turn < 5; turn++) await settle();
    await presses("Its tools");
    await presses("Retry");
    await meanwhile();
    await comesBack();
  }
});

test("Retry reads again the piece that could not be read, and asks the server nothing", async () => {
  const names = Array.from({ length: 65 }, (_, n) => `t${String(n).padStart(2, "0")}`);
  const { stands, kernel, presses } = await offering({ names, busy: true }, { "toolserver.check": { checked: { server: "search", state: "connected" } } });
  await presses("Its tools");
  const busy = await presses("More");
  assert.deepEqual([busy.rows, busy.retry, busy.notice], [64, true, "This CYFR is busy. Try again."]);
  stands.busy = false;
  const all = await presses("Retry");
  assert.deepEqual([all.rows, all.retry], [65, false]);
  assert.deepEqual(kernel.asked("toolserver.check"), []);
  assert.deepEqual(kernel.asked("toolserver.list").slice(-2), Array(2).fill({ server: "search", after: "t63" }));
  // A check that could not be made is made again.
  Object.assign(stands, { state: "failing", reason: "troubled" });
  await presses("Its tools");
  kernel.answers["toolserver.check"] = refusal("busy", "This CYFR is busy. Try again.");
  assert.equal((await presses("Retry")).notice, "This CYFR is busy. Try again.");
  await presses("Retry");
  assert.equal(kernel.asked("toolserver.check").length, 2);
});

test("what is shown of a server and of its tools is read anew where it stands", async () => {
  const { stands, view, says, presses } = await offering({});
  await presses("Its tools");
  const comes = async () => {
    assert.equal(view.anew?.(), true);
    for (let turn = 0; turn < 5; turn++) await settle();
    return says().pill;
  };
  Object.assign(stands, { state: "failing", reason: "program" });
  assert.equal(says().pill, "Connected");
  assert.equal(await comes(), "Failing");
  assert.match(says().notice ?? "", /Its program didn’t start, stopped, or gave no answer\. See how it ended under Programs/);
  Object.assign(stands, { state: "connected", reason: undefined });
  assert.equal(await comes(), "Connected");
  assert.equal(says().retry, false);
});

test("a server that is still to answer is followed until it has, and nothing else on the page moves meanwhile", async (at) => {
  at.mock.timers.enable({ apis: ["setTimeout"] });
  const { stands, view, kernel, says, presses } = await offering({ state: "unasked" });
  const asked = () => kernel.asked("toolserver.list").filter(({ server }) => server === undefined).length;
  const waits = async () => {
    at.mock.timers.tick(3000);
    for (let turn = 0; turn < 8; turn++) await settle();
  };
  await presses("Its tools");
  const made = view.element as unknown as Page;
  // A press that waits for its second is let be, and so is what is read of its tools while it stands as it did.
  made.button("Disconnect this server").click();
  const [before, tools] = [asked(), kernel.asked("toolserver.list").length];
  await waits();
  assert.deepEqual([asked() - before, kernel.asked("toolserver.list").length - tools, says().pill], [1, 1, "Connecting"]);
  assert.ok(made.button("Disconnect this server: press again"));
  // One whose program takes its time is no server that fails.
  Object.assign(stands, { state: "failing", reason: "starting" });
  await waits();
  assert.equal(says().pill, "Connecting");
  for (const said of [says().summary, says().notice]) assert.match(said ?? "", /Its program is still starting\. A first start can take minutes, and CYFR tries again automatically\./);
  // A home that does not answer for a moment ends nothing.
  const list = kernel.answers["toolserver.list"];
  kernel.answers["toolserver.list"] = refusal("busy", "This CYFR is busy. Try again.");
  await waits();
  kernel.answers["toolserver.list"] = list;
  Object.assign(stands, { state: "connected", reason: undefined, names: ["search"] });
  await waits();
  const { pill, rows, notice, retry, summary } = says();
  assert.deepEqual([pill, rows, notice, retry], ["Connected", 1, "", false]);
  assert.match(summary, /1 tool$/);
  assert.ok(made.button("Disconnect this server: press again"));
  // Nothing is asked once each has answered.
  const last = kernel.calls.length;
  await waits();
  assert.equal(kernel.calls.length, last);
});

test("a server that Retry finds starting is followed from there", async (at) => {
  at.mock.timers.enable({ apis: ["setTimeout"] });
  const { stands, kernel, says, presses } = await offering({ state: "failing", reason: "program" }, { "toolserver.check": () => (Object.assign(stands, { reason: "starting" }), { checked: { server: "search", state: "failing", reason: "starting" } }) });
  const waits = async () => {
    at.mock.timers.tick(3000);
    for (let turn = 0; turn < 8; turn++) await settle();
  };
  await presses("Its tools");
  assert.equal(says().pill, "Failing");
  const before = kernel.calls.length;
  await waits();
  assert.equal(kernel.calls.length, before, "one that fails is asked about by its person alone");
  assert.equal((await presses("Retry")).pill, "Connecting");
  // It is given up, which ends the following as well.
  Object.assign(stands, { reason: "program" });
  await waits();
  assert.deepEqual([says().pill, says().rows], ["Failing", 0]);
  const last = kernel.calls.length;
  await waits();
  assert.equal(kernel.calls.length, last);
  await presses("Retry");
  Object.assign(stands, { state: "connected", reason: undefined, names: ["search"] });
  await waits();
  assert.deepEqual([says().pill, says().rows, says().notice], ["Connected", 1, ""]);
});

test("what an earlier reading of the servers says late changes nothing of a later one", async (at) => {
  at.mock.timers.enable({ apis: ["setTimeout"] });
  const { stands, view, kernel, says, presses } = await offering({ state: "failing", reason: "program" });
  const turns = async () => {
    for (let turn = 0; turn < 8; turn++) await settle();
  };
  const list = kernel.answers["toolserver.list"] as (args: Json) => Json;
  const late: (() => void)[] = [];
  /** Has what is asked for next be answered as it is now, once that is let go. */
  const holds = (args: Json) => {
    const answer = list(args);
    kernel.answers["toolserver.list"] = list;
    return new Promise((resolve) => late.push(() => resolve(answer)));
  };
  kernel.answers["toolserver.list"] = holds;
  view.anew?.();
  Object.assign(stands, { reason: "starting" });
  view.anew?.();
  await turns();
  assert.equal(says().pill, "Connecting");
  late.shift()?.();
  await turns();
  assert.equal(says().pill, "Connecting");
  // Its tools were asked for as it was starting, and are told of after the list said otherwise.
  Object.assign(stands, { state: "failing", reason: "starting", names: [] });
  kernel.answers["toolserver.list"] = holds;
  await presses("Its tools");
  Object.assign(stands, { state: "connected", reason: undefined, names: ["search"] });
  at.mock.timers.tick(3000);
  await turns();
  assert.equal(says().pill, "Connected");
  late.shift()?.();
  await turns();
  assert.deepEqual([says().pill, says().rows, says().notice], ["Connected", 1, ""]);
});

test("whoever leaves the page of tool servers has it ask nothing more", async (at) => {
  at.mock.timers.enable({ apis: ["setTimeout"] });
  const { view, kernel } = await offering({ state: "unasked" });
  const before = kernel.calls.length;
  view.end?.();
  at.mock.timers.tick(9000);
  await settle();
  assert.equal(kernel.calls.length, before);
});

test("what stood open of a tool server goes with it, and what stood open of another stays", async () => {
  const there = ["search", "weather"];
  const { ground: on } = await ground({
    "toolserver.list": ({ server }: Json) => (server ? { tools: { state: "connected", count: 0, of: "", tools: [] } } : { servers: { servers: there.map((server) => ({ server, reached: { url: MCP }, state: "connected", tools: 0, revision: 1 })) } }),
    "toolserver.delete": ({ server, seen }: Json) => {
      if (seen !== 1) return refusal("server_changed", "The server was changed in the meantime. Look at it again.");
      there.splice(there.indexOf(server), 1);
      return { deleted: { server } };
    },
  });
  const made = await shown(settings(on, "servers"));
  const offers = () => made.tagged("h2").map(({ textContent }) => textContent).filter((title) => title.startsWith("Tools of "));
  rowOf(made, "search").button("Its tools").click();
  await settle();
  await twice(rowOf(made, "weather"), "Disconnect this server");
  assert.deepEqual(offers(), ["Tools of search"]);
  await twice(rowOf(made, "search"), "Disconnect this server");
  assert.deepEqual(offers(), []);
});

test("a tool server is disconnected as its row shows it, and one that took its name meanwhile is shown in its place", async () => {
  const one = { server: "search", reached: { url: MCP }, state: "connected", tools: 0, revision: 3 };
  let there: Json[] = [one];
  const { ground: on, kernel } = await ground({
    "toolserver.list": () => ({ servers: { servers: there } }),
    "toolserver.delete": ({ server, seen }: Json) => {
      if (there[0]?.revision !== seen) return refusal("server_changed", "The server was changed in the meantime. Look at it again.");
      there = [];
      return { deleted: { server } };
    },
  });
  const view = settings(on, "servers");
  const made = await shown(view);
  // Another screen disconnects it and connects another by its name.
  there = [{ ...one, revision: 5, reached: { url: "https://another.example/mcp" } }];
  await twice(made, "Disconnect this server");
  assert.deepEqual(kernel.asked("toolserver.delete"), [{ server: "search", seen: 3 }]);
  assert.equal(made.classed("trouble")[0]?.textContent, "The server was changed in the meantime. Look at it again.");
  assert.match(rowOf(made, "search").textContent, /another\.example/);
  // Whoever has looked at that one disconnects it.
  await twice(made, "Disconnect this server");
  assert.deepEqual(kernel.asked("toolserver.delete").at(-1), { server: "search", seen: 5 });
  assert.match(made.says, /No tool servers yet/);
  view.end?.();
});

test("whatever is asked for twice says at the first press what it comes to", async () => {
  const { ground: on } = await ground();
  // What is asked for once goes out at that press, and nothing is made of it here.
  const kernel = Object.assign(Object.create(on.kernel), { call: async () => undefined });
  const lists = new Lists({ ...on, kernel }, "Everything");
  const made = lists.element as unknown as Page;
  const ops = Object.values(families).flatMap(({ operations }) => Object.keys(operations)) as Operation[];
  const says = new Map<string, string>();
  for (const op of ops) {
    const pressed = lists.act(op, {} as never) as unknown as Page;
    made.append(pressed);
    pressed.click();
    await settle();
    const [asks] = made.classed("asks");
    if (asks) says.set(op, asks.textContent.replace(/^.*?: press again/, ""));
    pressed.dispatch("blur");
    pressed.remove();
  }
  assert.deepEqual([...says].filter(([, comes]) => comes === ""), []);
  assert.equal(says.get("vault.revoke"), "CYFR no longer uses it, and its shares end. Whatever used it works only if another credential fits. It still works where you got it, until you revoke it there.");
  assert.match(says.get("door.demote") ?? "", /^They can no longer invite, allow or remove members/);
});

test("a chat that is active and silent says why, and what brings it back", async () => {
  const chat = { channel: "std_1", platform: "telegram", state: "active", reason: "token_unfit", allow_once: false, made_at: 1 };
  const { ground: on } = await ground({ "channel.list": { channels: { channels: [chat], more: false } } });
  const made = await shown(settings(on, "chats"));
  assert.match(made.classed("row")[0]?.textContent ?? "", /Token can’t be used.*Replace its token under Credentials, or connect the chat again/);
});

test("toolchains that are not known yet are not said to be none", async () => {
  const { ground: on } = await ground({ "build.toolchains": { unknown: {} } });
  const made = await shown(entries(on));
  const toolchains = made.classed("part").find((section) => section.tagged("h2")[0]?.textContent === "Build tools");
  assert.match(toolchains?.textContent ?? "", /Listed while something of yours builds or runs, and shortly after\. You can build at any time\./);
  assert.doesNotMatch(toolchains?.textContent ?? "", /no build toolchains/);
});

test("a list refusal stays with that list, and Retry reads it again", async () => {
  let available = false;
  const { ground: on, kernel } = await ground({
    "entry.search": (args: Json) => available ? reads("entry.search", args) : refusal("unavailable", "Entries couldn’t be read."),
  });
  const made = await shown(entries(on));
  const installed = made.classed("part").find((section) => section.tagged("h2")[0]?.textContent === "Installed entries");
  const toolchains = made.classed("part").find((section) => section.tagged("h2")[0]?.textContent === "Build tools");
  assert.ok(installed && toolchains);
  const error = installed.classed("list-error")[0] as Page;
  const message = error.tagged("span")[0] as Page;
  const retry = error.button("Retry");
  assert.deepEqual([message.getAttribute("role"), message.textContent, retry.hidden], ["status", "Entries couldn’t be read.", false]);
  assert.deepEqual(made.classed("trouble").map((alert) => alert.textContent).filter(Boolean), []);
  assert.equal(toolchains.classed("row")[0]?.tagged("strong")[0]?.textContent, "rust");
  assert.equal(toolchains.button("Retry").hidden, true);

  available = true;
  retry.click();
  await settle();
  assert.deepEqual(kernel.asked("entry.search"), [{}, {}]);
  assert.deepEqual([message.textContent, retry.hidden, installed.classed("row").length], ["", true, 2]);
});

test("what a page calls a thing by is a person's word for it, or says what the word means", async () => {
  const listed = { entry: fixtureId("ent", 1), name: "OpenAI", kind: "api_key", hosts: ["api.openai.com"], default: true, disclosable: false, revision: 1, state: "live" };
  const destination = { hosts: ["api.openai.com"], scheme: "https", port: 443, methods: ["POST"], paths: ["/v1"] };
  const { ground: on, kernel } = await ground({
    "vault.list": ({ entry }: Json) => (entry ? { entry: { entry: { ...listed, destination } } } : { entries: { entries: [listed], more: false } }),
  });
  const credentials = await shown(settings(on, "credentials"));
  credentials.button("Change").click();
  await settle();
  const paths = form(credentials, "Change “OpenAI”").tagged("label").find((label) => label.tagged("span")[0]?.textContent.startsWith("Paths"));
  // It says what the rule does: whole parts of a path, and a wildcard that covers what is taken out beside it.
  assert.match(paths?.tagged("small")[0]?.textContent ?? "", /\/v1\/chat, and not \/v10/);
  assert.match(form(credentials, "Change “OpenAI”").textContent, /api\.example\.com stays allowed for as long as that is here/);
  // The last path is not taken away: with none it could go anywhere, and here it is only ever let go to fewer places.
  for (const none of ["", " \n "]) {
    await fill(credentials, "Change “OpenAI”", { "Paths, one on each line": none });
    assert.deepEqual([kernel.asked("vault.update"), form(credentials, "Change “OpenAI”").classed("trouble")[0]?.textContent], [[], "One path has to stay. With none, it could be sent anywhere on those hosts."]);
  }

  for (const made of [await shown(entries(on)), await shown(entry(on, "r:local.http"))]) {
    assert.ok(made.textContent.includes("came with CYFR"));
    assert.doesNotMatch(made.textContent, /\bseed\b/);
  }
});

test("each entry is called what it is, each kind is explained once where the page begins, and each is found by its kind", async () => {
  const found = ["r:local.http", "s:local.cyfr", "t:local.kanban"].map((entry) => ({ entry, active: "1.0.0", description: "One.", origin: "seed" }));
  const { ground: on, kernel } = await ground({ "entry.search": ({ kind }: Json) => ({ entries: { more: false, entries: found.filter(({ entry }) => !kind || entry[0] === kind[0]) } }) });
  const made = await shown(entries(on));
  for (const [kind, times] of [["reagent", 2], ["scroll", 2], ["tincture", 1]] as const) assert.equal(made.textContent.split(`A ${kind} is `).length, times, kind);
  const installed = made.classed("part").find((section) => section.tagged("h2")[0]?.textContent === "Installed entries") as Page;
  const listed = () => installed.classed("row").map((row) => [row.classed("mono")[0]?.textContent, row.classed("pill")[0]?.textContent]);
  assert.deepEqual(listed(), [["r:local.http", "Reagent"], ["s:local.cyfr", "Scroll"], ["t:local.kanban", "Tincture"]]);

  const kind = installed.tagged("select")[0] as Page;
  assert.deepEqual(kind.tagged("option").map((option) => option.textContent), ["All kinds", "Reagents", "Scrolls", "Tinctures"]);
  kind.value = "scroll";
  kind.dispatch("change");
  await settle();
  assert.deepEqual(kernel.asked("entry.search"), [{}, { kind: "scroll" }]);
  assert.deepEqual(listed(), [["s:local.cyfr", "Scroll"]]);
  kind.value = "tincture";
  kind.dispatch("change");
  await settle();
  assert.deepEqual(kernel.asked("entry.search").at(-1), { kind: "tincture" });
  assert.deepEqual(listed(), [["t:local.kanban", "Tincture"]]);
  // What one is, and that none opens yet, is said where one is looked for and where one is shown.
  found.length = 0;
  kind.dispatch("change");
  await settle();
  assert.equal(installed.classed("empty")[0]?.textContent, "No tinctures match. A tincture is a page. CYFR can’t open these yet.");
  assert.match((await shown(entry((await ground({})).ground, "t:local.kanban"))).textContent, /This tincture is a page\. CYFR can’t open it yet\./);
});

test("the defaults that may be changed are named, and none are offered where there are none", async () => {
  let defaults: Json | undefined = { days: 3, base_url: "https://a.example", prompt: "x".repeat(200) };
  const { ground: on } = await ground({
    "entry.inspect": (args: Json) => {
      const { entry: held } = reads("entry.inspect", args) as Json;
      return { entry: { ...held, active: "0.5.0", follows: "pinned", described: { ...held.described, manifest: { title: "One", ...(defaults ? { defaults } : {}) } } } };
    },
  });
  const said = form(await shown(entry(on, "r:local.http")), "Change its defaults").classed("quiet")[0]?.textContent ?? "";
  assert.ok(said.startsWith('Its defaults: days (3), base_url ("https://a.example"), prompt ("xxx'), said);
  assert.ok(said.endsWith("x…). Write each one you want to change, by its name, and keep the changes you made before: one you leave out goes back to its default."), said);
  assert.ok(said.length < 340, said);
  // What is no object is refused with one of these as the example.
  const made = await shown(entry(on, "r:local.http"));
  await fill(made, "Change its defaults", { "Changed defaults": "https://b.example" });
  assert.match(made.textContent, /Changed defaults can’t be read\. It must be a JSON object, like \{"days": 3\}\./);
  for (defaults of [{}, undefined]) assert.equal(form(await shown(entry(on, "r:local.http")), "Change its defaults"), undefined);
});

test("what was changed for another version can be taken back where the one in use has no defaults", async () => {
  const { ground: on, kernel } = await ground({
    "entry.inspect": { entry: { entry: "r:local.asks", active: "1.0.0", changes: { days: 4 }, described: { version: "1.0.0", digest: `sha256:${"0".repeat(64)}`, manifest: {} }, versions: [] } },
    "entry.activate": { activated: { entry: "r:local.asks:1.0.0", revision: 2 } },
  });
  const made = await shown(entry(on, "r:local.asks"));
  assert.match(form(made, "Change its defaults").textContent, /Write \{\} to go back to its defaults/);
  await fill(made, "Change its defaults", { "Changed defaults": "{}" });
  assert.deepEqual(kernel.asked("entry.activate"), [{ entry: "r:local.asks:1.0.0", changes: {} }]);
});

test("the defaults a form offers are those of the version it writes to, whichever version the page is of", async () => {
  const of: Record<string, Json | undefined> = { "1.0.0": undefined, "2.0.0": { weeks: 3 } };
  let isRead = true;
  const { ground: on, kernel } = await ground({
    "entry.inspect": ({ entry: asked }: Json) => {
      const { entry: held } = reads("entry.inspect", {}) as Json;
      const version = asked.split(":")[2] ?? "2.0.0";
      if (version === "2.0.0" && !isRead) return refusal("store_unavailable", "Not just now.", "unavailable");
      const defaults = of[version];
      return { entry: { ...held, entry: "t:local.mine", active: "2.0.0", described: { ...held.described, version, manifest: { title: "Mine", ...(defaults ? { defaults } : {}) } } } };
    },
    "entry.activate": ({ entry }: Json) => ({ activated: { entry } }),
  });
  const page = async () => form(await shown(entry(on, "t:local.mine:1.0.0")), "Change its defaults");
  assert.match((await page()).textContent, /Its defaults: weeks \(3\)\./);
  await fill(await shown(entry(on, "t:local.mine:1.0.0")), "Change its defaults", { "Changed defaults": '{"weeks": 4}' });
  await settle();
  assert.deepEqual(kernel.asked("entry.activate"), [{ entry: "t:local.mine:2.0.0", changes: { weeks: 4 } }]);
  // The other way round: one that this page's version alone has is offered to no other.
  [of["1.0.0"], of["2.0.0"]] = [of["2.0.0"], undefined];
  assert.equal(await page(), undefined);
  of["2.0.0"] = { weeks: 3 };
  isRead = false;
  const made = await shown(entry(on, "t:local.mine:1.0.0"));
  assert.equal(form(made, "Change its defaults"), undefined);
  assert.match(made.textContent, /Not just now\.|couldn’t be read/);
});

test("only the last reading of an entry draws its page, however late one before it is answered", async () => {
  const [first, second] = ["t:local.mine:1.0.0", "t:local.mine:2.0.0"];
  // The entry itself, or the defaults of the version in use; and that it is answered, or refused.
  for (const late of [first, second]) for (const isRefused of [false, true]) {
    let active: string | undefined = "1.0.0";
    let isHeld = false;
    let answers: (() => void) | undefined;
    const { ground: on } = await ground({
      "entry.inspect": ({ entry: asked }: Json) => {
        const { entry: held } = reads("entry.inspect", {}) as Json;
        const version = asked.split(":")[2];
        const versions = ["2.0.0", "1.0.0"].map((version) => ({ version, digest: `sha256:${"a".repeat(64)}`, origin: "forked", stored_at: 1 }));
        const { active: _, ...rest } = held;
        const said = { entry: { ...rest, entry: "t:local.mine", ...(active ? { active } : {}), versions, described: { ...held.described, version, manifest: { defaults: { days: 3 } } } } };
        if (!isHeld || asked !== late) return said;
        isHeld = false;
        return new Promise((resolve) => (answers = () => resolve(isRefused ? refusal("store_unavailable", "Not just now.", "unavailable") : said)));
      },
      "entry.activate": ({ entry }: Json) => ((active = "2.0.0"), { activated: { entry } }),
      "entry.deactivate": ({ entry }: Json) => ((active = undefined), { deactivated: { entry } }),
    });
    const made = await shown(entry(on, first));
    isHeld = true;
    rowOf(made, "2.0.0").button("Use this version").click();
    await turns();
    // What is on the screen can still be used.
    const off = form(made, "Switch this off");
    off.setAttribute("open", "");
    off.button("Switch this off").click();
    await turns();
    assert.equal(form(made, "Switch this off"), undefined);
    assert.ok(answers, late);
    answers();
    await turns();
    assert.equal(active, undefined);
    assert.deepEqual([form(made, "Switch this off"), form(made, "Change its defaults")], [undefined, undefined], late);
    assert.doesNotMatch(made.textContent, /Not just now|couldn’t be read/, late);
  }
});

/** An entry of two versions, of which `active` is in use, and what each says of itself. */
const versioned = (entry: string, active: string | undefined, more: Json = {}) => ({
  "entry.inspect": ({ entry: asked }: Json) => {
    const version = asked.split(":")[2] ?? active;
    const versions = ["0.2.0", "0.1.1"].map((version) => ({ version, digest: fixtureDigest(1), origin: "pulled", stored_at: 1 }));
    return { entry: { entry, versions, origin: "pulled", ...(active ? { active, follows: "pinned" } : {}), ...(version ? { described: { version, digest: fixtureDigest(1), manifest: { title: `As of ${version}`, defaults: { days: 3 } } } } : {}), ...more } };
  },
  "entry.activate": ({ entry }: Json) => ({ activated: { entry, revision: 2 } }),
});

test("what was always allowed is said to go on with another version, which is chosen with one press", async () => {
  const says = (made: Page) => made.textContent.includes("What you always allowed it still counts for another version from the same maker. If that version needs anything else, it asks you.");
  // Nothing was allowed where none is in use, nor a scroll at any time, and with one version there is no other.
  const one = { version: "0.1.1", digest: fixtureDigest(1), origin: "pulled", stored_at: 1 };
  for (const [named, active, more, isSaid] of [["r:alice.weather", "0.1.1", {}, true], ["r:alice.weather", undefined, {}, false], ["s:alice.pack", "0.1.1", {}, false], ["r:alice.weather", "0.1.1", { versions: [one] }, false]] as [string, string | undefined, Json, boolean][]) {
    const { ground: on } = await ground(versioned(named, active, more));
    assert.equal(says(await shown(entry(on, named))), isSaid, `${named} ${active}`);
  }
  for (const label of ["Use this version", "Use 0.2.0"]) {
    const { ground: on, kernel } = await ground(versioned("r:alice.weather", "0.1.1", { offered: "0.2.0" }));
    (await shown(entry(on, "r:alice.weather"))).button(label).click();
    await settle();
    assert.deepEqual(kernel.asked("entry.activate"), [{ entry: "r:alice.weather:0.2.0" }], label);
  }
});

test("a version that may be chosen shows what it says of itself before it is, beside the one in use too", async () => {
  const headings = (made: Page) => made.tagged("h2").map(({ textContent }) => textContent).filter((said) => said.startsWith("Manifest"));
  const opens = async (named: string, active: string | undefined, more: Json = {}) => {
    const { ground: on, kernel } = await ground(versioned("r:alice.weather", active, more));
    return { made: await shown(entry(on, named)), kernel };
  };
  // None is in use: the newest, until another is asked for.
  const { made } = await opens("r:alice.weather", undefined);
  assert.deepEqual(headings(made), ["Manifest of 0.2.0"]);
  assert.deepEqual([form(made, "Run"), form(made, "Change its defaults")], [undefined, undefined]);
  rowOf(made, "0.1.1").button("Manifest").click();
  await turns();
  assert.deepEqual([headings(made), made.textContent.includes("As of 0.1.1"), made.textContent.includes("As of 0.2.0")], [["Manifest of 0.1.1"], true, false]);

  // One is in use: the one that is offered stands beside it, and one that is not is a press away.
  const offered = await opens("r:alice.weather", "0.1.1", { offered: "0.2.0" });
  assert.deepEqual(headings(offered.made), ["Manifest of 0.2.0", "Manifest"]);
  assert.ok(offered.made.textContent.includes("As of 0.2.0") && offered.made.textContent.includes("As of 0.1.1"));
  const used = await opens("r:alice.weather", "0.2.0");
  assert.deepEqual(headings(used.made), ["Manifest"]);
  assert.throws(() => rowOf(used.made, "0.2.0").button("Manifest"));
  rowOf(used.made, "0.1.1").button("Manifest").click();
  await turns();
  assert.deepEqual(headings(used.made), ["Manifest of 0.1.1", "Manifest"]);
  // The one the page was come to by is the one that is considered.
  assert.deepEqual(headings((await opens("r:alice.weather:0.1.1", "0.2.0")).made), ["Manifest of 0.1.1"]);
});

test("what somebody opened, typed or turned to on an entry's page stays as an answer comes late, and the page is drawn once they let go", async (at) => {
  at.mock.timers.enable({ apis: ["setTimeout"] });
  const looks = async () => {
    at.mock.timers.tick(250);
    await turns();
  };
  const headings = (made: Page) => made.tagged("h2").map(({ textContent }) => textContent);
  const version = (version: string) => ({ version, digest: fixtureDigest(1), origin: "built", stored_at: 1 });
  // A build ends, and its person asks for another version: either way the entry is read again.
  for (const way of ["build", "press"]) for (const how of ["form", "focus", "now"]) {
    let held: ReturnType<typeof later<unknown>> | undefined;
    let isLate = false;
    let state: Json = { active: "0.1.0", versions: [version("0.1.0"), version("0.0.9")], build: { build: fixtureId("exec", 1), entry: "r:local.mine:0.2.0", state: "queued" } };
    const said = () => ({ entry: { entry: "r:local.mine", origin: "built", described: { version: state.active, digest: fixtureDigest(1), manifest: {} }, ...state } });
    const { ground: on } = await ground({
      "entry.inspect": () => {
        if (!isLate) return said();
        isLate = false;
        held = later<unknown>();
        return held.promise;
      },
      "entry.activate": ({ entry }: Json) => ((state = { ...state, active: "0.0.9" }), { activated: { entry, revision: 2 } }),
    });
    const view = entry(on, "r:local.mine");
    const made = await shown(view);
    if (way === "press") {
      isLate = true;
      const use = rowOf(made, "0.0.9").button("Use this version");
      use.focus();
      use.click();
      await turns();
    } else {
      state = { ...state, versions: [version("0.2.0"), ...state.versions], build: { ...state.build, state: "built" } };
      // The watcher's own look is answered, and the page's reading after it is not yet.
      const finished = said();
      const inspects = kernelOf(on).answers["entry.inspect"] as () => unknown;
      let watched = 0;
      kernelOf(on).answers["entry.inspect"] = () => (++watched === 1 ? finished : watched === 2 ? ((held = later<unknown>()), held.promise) : inspects());
      at.mock.timers.tick(3000);
      await turns();
    }
    assert.ok(held, way);
    const run = form(made, "Run");
    const typed = run.tagged("input")[0] as Page;
    if (how === "focus") rowOf(made, "0.1.0").parentElement?.tagged("button")[0]?.focus();
    else [run.open, typed.value] = [true, "api#mine"];
    held.resolve(said());
    await turns();
    await looks();
    assert.deepEqual([run.isConnected, headings(made)[0]], [true, way === "build" ? "Built" : "Changed"], `${way} ${how}`);
    if (how === "now") made.button("Show now").click();
    else if (how === "form") run.button("Cancel").click();
    if (how !== "now") (document.body as unknown as Page).focus();
    await turns();
    await looks();
    assert.deepEqual([run.isConnected, headings(made)[0]], [false, "Version in use"], `${way} ${how}`);
    view.end?.();
  }
});

test("Show it draws what was read already, and takes nothing that is opened after it", async (at) => {
  at.mock.timers.enable({ apis: ["setTimeout"] });
  const version = (version: string) => ({ version, digest: fixtureDigest(1), origin: "built", stored_at: 1 });
  for (const label of ["Show now", "Show the new version"]) {
    let isBuilt = false;
    const { ground: on, kernel } = await ground({
      "entry.inspect": () => ({ entry: { entry: "r:local.mine", active: "0.1.0", origin: "built", described: { version: "0.1.0", digest: fixtureDigest(1), manifest: {} }, versions: [...(isBuilt ? [version("0.2.0")] : []), version("0.1.0")], build: { build: fixtureId("exec", 1), entry: "r:local.mine:0.2.0", state: isBuilt ? "built" : "queued" } } }),
    });
    const view = entry(on, "r:local.mine");
    const made = await shown(view);
    form(made, "Switch this off").open = true;
    isBuilt = true;
    at.mock.timers.tick(3000);
    await turns();
    const asked = kernel.asked("entry.inspect").length;
    assert.equal(rowOf(made, "0.2.0"), undefined);
    made.button(label).click();
    // It stands there as the press is over: there is no answer to wait for that could come later.
    assert.ok(rowOf(made, "0.2.0"), label);
    const run = form(made, "Run");
    run.open = true;
    (run.tagged("input")[0] as Page).value = "api#mine";
    at.mock.timers.tick(3000);
    await turns();
    assert.deepEqual([kernel.asked("entry.inspect").length, run.isConnected, run.tagged("input")[0]?.value], [asked, true, "api#mine"], label);
    view.end?.();
  }
});

test("the version that its person looks at stays theirs, as a page that waited is drawn and as one is read meanwhile", async (at) => {
  at.mock.timers.enable({ apis: ["setTimeout"] });
  const version = (version: string) => ({ version, digest: fixtureDigest(1), origin: "built", stored_at: 1 });
  const considered = (made: Page) => made.tagged("h2").map(({ textContent }) => textContent).filter((said) => /^Manifest of .+$/.test(said));
  for (const isLate of [false, true]) {
    let isBuilt = false;
    const late = later<unknown>();
    const { ground: on } = await ground({
      "entry.inspect": ({ entry: asked }: Json) => {
        const of = asked.split(":")[2];
        const said = { entry: { entry: "r:local.mine", active: "0.1.0", origin: "built", ...(isBuilt ? { offered: "0.2.0" } : {}), described: { version: of ?? "0.1.0", digest: fixtureDigest(1), manifest: {} }, versions: [...(isBuilt ? [version("0.2.0")] : []), version("0.1.0"), version("0.0.9")], build: { build: fixtureId("exec", 1), entry: "r:local.mine:0.2.0", state: isBuilt ? "built" : "queued" } } };
        return isLate && of === "0.0.9" ? late.promise.then(() => said) : said;
      },
    });
    const view = entry(on, "r:local.mine");
    const made = await shown(view);
    const run = form(made, "Run");
    run.open = true;
    const asks = async () => {
      rowOf(made, "0.0.9").button("Manifest").click();
      await turns();
    };
    // Asked for while the page waits to be drawn, or before it was read again and answered only after.
    if (isLate) await asks();
    isBuilt = true;
    at.mock.timers.tick(3000);
    await turns();
    if (!isLate) await asks();
    late.resolve(undefined);
    await turns();
    assert.deepEqual(considered(made), ["Manifest of 0.0.9"]);
    run.button("Cancel").click();
    (document.body as unknown as Page).focus();
    at.mock.timers.tick(250);
    await turns();
    assert.ok(rowOf(made, "0.2.0"));
    assert.deepEqual(considered(made), ["Manifest of 0.0.9"]);
    view.end?.();
  }
});

test("a file that was asked for takes the place of none that was typed in meanwhile", async () => {
  const home = writes("r:local.mine", { revision: 3, origin: "built" });
  home.files.set("a.txt", "a").set("b.txt", "b");
  const { ground: on, kernel } = await ground(home.answers);
  const made = await shown(entry(on, "r:local.mine"));
  rowOf(made, "a.txt").button("Edit").click();
  await turns();
  const [inspects, late] = [kernel.answers["entry.inspect"] as (args: Json) => unknown, later<unknown>()];
  kernel.answers["entry.inspect"] = (args: Json) => (args.file ? late.promise : inspects(args));
  rowOf(made, "b.txt").button("Edit").click();
  areaOf(made).value = "mine";
  late.resolve({ file: { path: "b.txt", revision: 3, content: { text: "b" } } });
  await turns();
  assert.deepEqual([areaOf(made).value, made.textContent.includes("What you typed in “a.txt” isn’t saved.")], ["mine", true]);
});

test("a row that somebody turned to while a list was read again stays until they leave it, and one reading is of one filter", async (at) => {
  at.mock.timers.enable({ apis: ["setTimeout"] });
  const of = (n: number, state: string): Json => ({ run: fixtureId("exec", n), entry: "r:local.http:2.0.4", function: "api#fetch", origin: "interactive", started_at: n, state });
  const answers: unknown[] = [{ runs: { runs: [of(2, "parked")], next: fixtureId("exec", 2) } }, { runs: { runs: [of(1, "completed")] } }];
  const { ground: on, kernel } = await ground({ "run.list": () => answers.shift() });
  const view = automation(on);
  const made = await shown(view);
  const runs = made.classed("part").find((part) => part.tagged("h2")[0]?.textContent === "Runs") as Page;
  runs.button("More").click();
  await turns();
  const late = later<unknown>();
  answers.push(late.promise, { runs: { runs: [of(1, "completed")] } });
  kernel.says("runs.changes", { item: { refresh: false, data: { kind: "completed" } } }, 1);
  at.mock.timers.tick(1000);
  await turns();
  // Meanwhile a filter is typed and not sent, and somebody turns to a row.
  const filter = runs.tagged("input")[0] as Page;
  filter.value = "another";
  filter.dispatch("input");
  const details = runs.button("Details");
  details.focus();
  late.resolve({ runs: { runs: [of(2, "completed")], next: fixtureId("exec", 2) } });
  await turns();
  assert.deepEqual(kernel.asked("run.list").slice(-2), [{}, { before: fixtureId("exec", 2) }]);
  const states = () => runs.classed("row").map((row) => row.classed("pill")[0]?.textContent);
  assert.deepEqual([details.isConnected, states()], [true, ["Waiting for you", "Completed"]]);
  (document.body as unknown as Page).focus();
  at.mock.timers.tick(250);
  await turns();
  assert.deepEqual([details.isConnected, states()], [false, ["Completed", "Completed"]]);
  assert.match(runs.textContent, /Updated .+\./);
  view.end?.();
});

test("the way to a key to publish with stands beside the signature that was pasted", async () => {
  const digest = fixtureDigest(1);
  let isKeyless = false;
  const { ground: on } = await ground({
    "entry.inspect": ({ release: looks }: Json) => (!looks ? { entry: { entry: "r:alice.weather", active: "1.0.0", described: { version: "1.0.0", digest, manifest: {} }, versions: [{ version: "1.0.0", digest, origin: "built", stored_at: 1 }, { version: "0.9.0", digest, origin: "pulled", stored_at: 1 }] } } : isKeyless ? refusal("registry_credential_missing", "The home's own words.") : { release: { entry: "r:alice.weather:1.0.0", registry: "https://registry.cyfr.run", digest, to_sign: true } }),
    "entry.activate": ({ entry }: Json) => ({ activated: { entry, revision: 2 } }),
  });
  const made = await shown(entry(on, "r:alice.weather"));
  const pasted = () => made.tagged("textarea").find((one) => one.getAttribute("aria-label") === "Signature")?.value;
  const publishes = async () => {
    made.button("Publish this").click();
    await turns();
  };
  await publishes();
  (made.tagged("textarea").find((one) => one.getAttribute("aria-label") === "Signature") as Page).value = "my bundle";
  isKeyless = true;
  await publishes();
  assert.ok(made.button("cyfr.run/account/publishing").isConnected);
  assert.equal(pasted(), "my bundle");
  // With a key it is asked for no more, and the paste counts though the page was drawn again since.
  isKeyless = false;
  rowOf(made, "0.9.0").button("Use this version").click();
  await turns();
  await publishes();
  assert.match(made.classed("asks")[0]?.textContent ?? "", /with the signature you pasted/);
  assert.throws(() => made.button("cyfr.run/account/publishing"));
});

test("the page of a run says how it stands as its events say it, also where it waits for its person", async (at) => {
  at.mock.timers.enable({ apis: ["setTimeout"] });
  const named = fixtureId("exec", 1);
  let state = "running";
  const { ground: on, kernel } = await ground({ "run.get": () => ({ run: { run: { run: named, entry: "r:local.http:2.0.4", function: "api#fetch", origin: "interactive", started_at: 1, state }, uncertain: [] } }) });
  const view = run(on, named);
  const made = await shown(view);
  const stands = () => made.tagged("dd").map(({ textContent }) => textContent).find((said) => ["Running", "Waiting for you", "Completed"].includes(said));
  const says = async (next: string) => {
    state = next;
    kernel.says(named, { state: { state } }, 1);
    at.mock.timers.tick(1000);
    await turns();
  };
  // Whoever is at Stop keeps it until they leave it.
  const stop = made.button("Stop this run");
  stop.focus();
  await says("parked");
  assert.deepEqual([stop.isConnected, stands()], [true, "Running"]);
  (document.body as unknown as Page).focus();
  at.mock.timers.tick(250);
  await turns();
  assert.deepEqual([stop.isConnected, stands()], [false, "Waiting for you"]);
  for (const [next, said] of [["running", "Running"], ["completed", "Completed"]] as const) {
    await says(next);
    assert.equal(stands(), said);
  }
  // What it went through before comes all at once as the page opens, and is read once.
  const asked = kernel.asked("run.get").length;
  for (const before of ["admitted", "running", "parked"]) kernel.says(named, { state: { state: before } }, 1);
  at.mock.timers.tick(1000);
  await turns();
  assert.equal(kernel.asked("run.get").length, asked + 1);
  kernel.says(named, { state: { state: "running" } }, 2);
  view.end?.();
  at.mock.timers.tick(1000);
  await turns();
  assert.equal(kernel.asked("run.get").length, asked + 1);
});

test("a version from a registry shows its release’s digest beside the one it is stored under, and whether its signature was checked", async () => {
  const [here, theirs] = [fixtureDigest(1), fixtureDigest(2)];
  const versions = [true, false].map((signed, at) => ({ version: `0.${2 - at}.0`, digest: here, origin: "pulled", pulled: { digest: theirs, signed }, stored_at: 1 }));
  const { ground: on } = await ground(versioned("r:alice.weather", "0.1.0", { versions: [...versions, { version: "0.0.1", digest: here, origin: "forked", stored_at: 1 }] }));
  const made = await shown(entry(on, "r:alice.weather"));
  const [signed, unchecked, own] = ["0.2.0", "0.1.0", "0.0.1"].map((version) => rowOf(made, version).textContent) as [string, string, string];
  for (const row of [signed, unchecked]) assert.ok(row.includes(`Stored here as ${here.slice(0, 19)}…`) && row.includes(`The release’s digest: ${theirs}`), row);
  assert.ok(signed.includes("It came signed with its namespace’s signing key."));
  assert.ok(unchecked.includes("Its namespace had no signing key when it came, so no signature was checked.") && !/unsigned/i.test(unchecked));
  assert.ok(!own.includes("The release’s digest") && !own.includes("namespace"), own);
});

test("changing the defaults says that the release chooses the version no more, where it did", async () => {
  for (const follows of ["release", "pinned"]) {
    const { ground: on } = await ground(versioned("r:local.http", "0.1.1", { follows }));
    const says = form(await shown(entry(on, "r:local.http")), "Change its defaults").textContent;
    assert.equal(says.includes("From then on you choose its versions yourself: a new one is offered, and no release changes it automatically."), follows === "release", follows);
  }
});

test("a copy is named as the page says to, with or without its kind, and what is no name is answered with one", async () => {
  const { ground: on, kernel, gone } = await ground({ ...versioned("r:local.http", "0.1.1"), "entry.fork": ({ into }: Json) => ({ forked: { entry: `${into}:0.1.1` } }) });
  const made = await shown(entry(on, "r:local.http"));
  for (const [wrong, why] of [
    ["my-http", "Put a namespace and a dot before the name"],
    ["Alice.http", "“Alice” may only have lowercase letters, digits and hyphens"],
    ["alice.http-", "“http-” begins or ends with a hyphen"],
    ["alice--dev.http", "The namespace “alice--dev” has two hyphens in a row"],
    [`${"a".repeat(40)}.http`, "The namespace has more than 39 characters"],
    ["10.0.0.1.http", "A namespace is a name, not an IP address"],
    ["r:alice.http:1.0.0", "Leave out the version"],
    ["x:alice.http", "Start with r, s or t and a colon, for its kind, not “x”"],
    ["alice.", "A dot needs something on both sides"],
    [`${"a.".repeat(120)}http`, "It has more than 200 characters"],
  ] as const) {
    await fill(made, "Make your own copy", { "Your copy": wrong });
    const says = form(made, "Make your own copy").classed("trouble")[0]?.textContent ?? "";
    assert.equal(says, `${why}. Write it like yourname.thing, or like local.thing for one that stays on this CYFR.`, wrong);
  }
  assert.deepEqual(kernel.asked("entry.fork"), []);
  for (const right of ["alice.http", "local.my--http", "r:alice--dev.example.http"]) await fill(made, "Make your own copy", { "Your copy": right });
  assert.deepEqual(kernel.asked("entry.fork").map(({ into }) => into), ["r:alice.http", "r:local.my--http", "r:alice--dev.example.http"]);
  // The page it goes to is the entry's, and not that of the one version there is.
  assert.deepEqual(gone, ["r:alice.http", "r:local.my--http", "r:alice--dev.example.http"].map((entry) => ({ page: "entries", entry })));
  // What is written here is local: a name of one's own is come to by a copy.
  const list = await shown(entries(on));
  await fill(list, "Write your own", { Kind: "r", Name: "alice.http" });
  assert.match(form(list, "Write your own").classed("trouble")[0]?.textContent ?? "", /Give the last part alone.*Make your own/);
  assert.deepEqual(kernel.asked("source.write"), []);
});

test("Entries leads to the guide to writing a reagent, open in the scroll that is here", async () => {
  const { ground: on, gone } = await ground();
  (await shown(entries(on))).button("How to write a reagent").click();
  const place = gone[0] as { page: "entries"; entry: string; file: string };
  assert.equal(place.entry, "s:local.cyfr");
  const shipped = readdirSync(new URL("../../../../seed/entries/local/s/cyfr/", import.meta.url));
  for (const version of shipped) assert.ok(existsSync(new URL(`../../../../seed/entries/local/s/cyfr/${version}/${place.file}`, import.meta.url)), version);

  // It is open there, also where no version of the scroll is in use, and is not opened again as the page is read anew.
  for (const active of ["0.1.1", undefined]) {
    const { "entry.inspect": inspects, ...rest } = versioned("s:local.cyfr", active);
    const { ground: on, kernel } = await ground({
      ...rest,
      "entry.inspect": (args: Json) => {
        const version = args.entry.split(":")[2];
        if (args.file) return { held: { version, digest: fixtureDigest(1), path: args.file, content: { text: "How a reagent is written" } } };
        const { entry } = inspects(args) as Json;
        return { entry: { ...entry, ...(entry.described ? { described: { ...entry.described, files: { digest: fixtureDigest(1), files: [{ path: "SKILL.md", bytes: 1 }], more: true } } } : {}) } };
      },
    });
    const made = await shown(entry(on, place.entry, place.file));
    await turns();
    assert.ok(made.classed("file-preview")[0]?.textContent.includes("How a reagent is written"), active);
    rowOf(made, active === undefined ? "0.1.1" : "0.2.0").button("Use this version").click();
    await turns();
    assert.equal(kernel.asked("entry.inspect").filter(({ file }) => file).length, 1);
  }
});

test("what comes of a press is brought into sight, and what a page reads by itself moves nobody", async () => {
  const seen: string[] = [];
  const watched = (made: Page) => {
    seen.length = 0;
    // The page's own two, under its head: each form has some too.
    for (const line of (made.children as Page[]).filter(({ classList }) => classList.contains("trouble") || classList.contains("feedback"))) (line as unknown as { scrollIntoView(): void }).scrollIntoView = () => void seen.push(line.textContent);
  };
  let isThere = true;
  const { ground: on } = await ground({
    ...chosen([], [], ["https://registry.cyfr.run"]),
    "registry.search": { published: { registry: "https://registry.cyfr.run", entries: [{ entry: "r:alice.weather:1.0.0", description: "Weather" }] } },
    "entry.pull": refusal("registry_has_none", "The registry has no such version."),
    "registry.inspect": () => (isThere ? (chosen([], [], ["https://registry.cyfr.run"]) as Json)["registry.inspect"] : refusal("store_unavailable", "Not just now.", "unavailable")),
    "entry.search": (args: Json) => (isThere ? reads("entry.search", args) : refusal("store_unavailable", "Not just now.", "unavailable")),
  });
  const made = await shown(entries(on));
  watched(made);
  made.button("Get").click();
  await settle();
  assert.deepEqual(seen, ["The registry has no such version. Check the entry’s name and version."]);

  // A list and the registries that cannot be read as the page is, or as its home is back, say so where they are.
  isThere = false;
  const view = entries(on);
  watched(view.element as unknown as Page);
  const failed = await shown(view);
  view.anew?.();
  await settle();
  assert.ok(failed.textContent.includes("Not just now."));
  assert.deepEqual(seen, []);
  // Nor do pages that read one thing as they open.
  for (const [op, opens] of [["registry.inspect", (on) => settings(on, "registries")], ["usage.read", (on) => settings(on, "usage")], ["file.read", (on) => files(on, "data/notes.md")], ["run.get", (on) => run(on, RUN)], ["entry.inspect", (on) => entry(on, "r:local.http")]] as [string, (on: Ground) => View][]) {
    const { ground: on } = await ground({ [op]: refusal("store_unavailable", "Not just now.", "unavailable") });
    const view = opens(on);
    watched(view.element as unknown as Page);
    assert.ok((await shown(view)).textContent.includes("Not just now."), op);
    assert.deepEqual(seen, [], op);
    view.end?.();
  }
  // Asked for once more, it is said in sight.
  watched(failed);
  failed.button("Try again").click();
  await settle();
  assert.deepEqual(seen, ["Not just now."]);

  // What went well is as much in sight.
  const home = writes("r:local.mine", { revision: 3, origin: "built" });
  home.files.set("src/lib.rs", "a");
  const mine = await shown(entry((await ground(home.answers)).ground, "r:local.mine"));
  watched(mine);
  mine.button("Check this source").click();
  await turns();
  assert.deepEqual(seen, ["cyfr-manifest.json and the names in it are in order, for r:local.mine:0.1.0. Only a build shows whether the code works."]);
});

test("what opens once an answer has come takes the keyboard from no card that came meanwhile", async () => {
  const home = writes("r:local.mine", { revision: 3, origin: "built" });
  home.files.set("src/lib.rs", "a");
  const signed = {
    "entry.inspect": ({ entry: named, release: looks }: Json) => (looks ? { release: { entry: named, registry: "https://registry.cyfr.run", digest: fixtureDigest(1), to_sign: true } } : { entry: { entry: "r:alice.weather", active: "1.0.0", versions: [{ version: "1.0.0", digest: fixtureDigest(1), origin: "built", stored_at: 1 }] } }),
  };
  // The file that is to be changed, and the place for a signature.
  for (const [answers, named, label] of [[home.answers, "r:local.mine", "Edit"], [signed, "r:alice.weather", "Publish this"]] as [Record<string, unknown>, string, string][]) {
    const { ground: on } = await ground(answers);
    const view = entry(on, named);
    const made = await shown(view);
    const pressed = made.button(label);
    pressed.focus();
    pressed.click();
    comesToFront(false);
    await turns();
    const field = areaOf(made);
    assert.ok(field, label);
    assert.equal(document.activeElement, pressed, label);
    comesToFront(true);
    assert.equal(document.activeElement, field, label);
    view.end?.();
  }
});

test("the runs are read again as one begins or ends, as far as they are shown, and not under whoever is at a row", async (at) => {
  at.mock.timers.enable({ apis: ["setTimeout"] });
  let state = "parked";
  const of = (n: number, state: string): Json => ({ run: fixtureId("exec", n), entry: "r:local.http:2.0.4", function: "api#fetch", origin: "interactive", started_at: n, state });
  const { ground: on, kernel } = await ground({
    "run.list": ({ before, named }: Json) => ({ runs: before ? { runs: [of(1, "completed")] } : named ? { runs: [of(2, state)] } : { runs: [of(2, state)], next: fixtureId("exec", 2) } }),
  });
  const view = automation(on);
  const made = await shown(view);
  const runs = made.classed("part").find((part) => part.tagged("h2")[0]?.textContent === "Runs") as Page;
  const states = () => runs.classed("row").map((row) => row.classed("pill")[0]?.textContent);
  const asked = () => kernel.asked("run.list").length;
  const wait = async () => {
    at.mock.timers.tick(1000);
    await turns();
  };
  const changes = (item: Json) => kernel.says("runs.changes", item, 1);
  assert.deepEqual(states(), ["Waiting for you"]);
  // What the stream begins with is read once, when it has said all of it.
  for (let n = 0; n < 5; n++) changes({ item: { refresh: true, data: { kind: "completed" } } });
  await wait();
  assert.equal(asked(), 1);
  changes({ snapshot: { at: 1, revision: 1 } });
  await wait();
  assert.equal(asked(), 2);

  runs.button("More").click();
  await turns();
  assert.deepEqual([states(), asked()], [["Waiting for you", "Completed"], 3]);
  // The question was answered elsewhere. However often that is said by then, both pages are read once.
  state = "completed";
  for (let n = 0; n < 5; n++) changes({ item: { refresh: false, data: { kind: "completed" } } });
  await wait();
  assert.deepEqual([states(), asked()], [["Completed", "Completed"], 5]);

  // Whoever is at a row of the page keeps it until they leave it.
  const [details] = runs.classed("row").map((row) => row.button("Details")) as [Page];
  details.focus();
  changes({ item: { refresh: false, data: { kind: "started" } } });
  await wait();
  assert.deepEqual([asked(), details.isConnected], [5, true]);
  (document.body as unknown as Page).focus();
  await wait();
  assert.equal(asked(), 7);

  // Other runs that are looked for are listed from their first page on.
  const filter = runs.tagged("input")[0] as Page;
  filter.value = "http";
  filter.dispatch("change");
  await turns();
  assert.equal(asked(), 8);
  // The page is left, and nothing more is read.
  changes({ item: { refresh: false, data: { kind: "started" } } });
  view.end?.();
  await wait();
  assert.deepEqual([asked(), kernel.reading.has("runs.changes")], [8, false]);
});

test("removing an entry names what is paused with it", async () => {
  const std = (n: number) => `std_01a09fee-07cc-791f-a598-e7f90608c9e${n}`;
  const at = { cron: { expression: "0 8 * * *", zone: 0 } };
  const schedule = (n: number, title: string, starts: Json, state = "active") => ({ schedule: std(n), title, state, starts, when: at });
  const answers: Record<string, (args: Json) => Json> = {
    // In two pages, the one that counts in the second.
    "schedule.list": ({ after }) => ({
      schedules: after
        ? { schedules: [schedule(2, "Morning", { reagent: "r:local.http:2.0.4" }), schedule(3, "Paused", { reagent: "r:local.http" }, "paused")] }
        : { schedules: [schedule(0, "Another", { reagent: "r:local.https" }), schedule(1, "A note", { thread: "thr_01a09fee-045b-770b-b745-a62792bb8798" })], next: std(1) },
    }),
    "feed.list": () => ({ feeds: { feeds: [{ feed: std(4), name: "rain", label: "Rain", state: "active", entry: "r:local.http:2.0.4", function: "api#fetch", every_minutes: 5 }] } }),
    "webhook.list": () => ({ webhooks: { webhooks: [{ webhook: std(5), title: "Pushed", state: "active", starts: { reagent: "r:local.http" }, path: "/hooks/a" }] } }),
  };
  const removal = async (named: string, others: typeof answers = {}) => {
    const { ground: on, kernel } = await ground({ ...answers, ...others });
    const made = await shown(entry(on, named));
    await settle();
    const removes = made.classed("part").find((section) => section.tagged("h2")[0]?.textContent === "Remove entry") as Page;
    return { said: removes.classed("quiet").map((line) => line.textContent), kernel };
  };
  const { said, kernel } = await removal("r:local.http");
  assert.match(said[0] ?? "", /every version of this entry, its source, its builds and everything you allowed it\. Anything that starts it automatically is paused/);
  assert.equal(said[1], "What starts it now: the schedule “Morning”, the feed “Rain”, the webhook “Pushed”.");
  // What somebody called one of them ends no sentence of the page's.
  const titles = await removal("r:local.http", {
    "schedule.list": () => ({ schedules: { schedules: [schedule(2, ENDS, { reagent: "r:local.http" })] } }),
    "feed.list": () => ({ feeds: { feeds: [{ feed: std(4), name: "rain", label: ENDS, state: "active", entry: "r:local.http:2.0.4", function: "api#fetch", every_minutes: 5 }] } }),
    "webhook.list": () => ({ webhooks: { webhooks: [{ webhook: std(5), title: ENDS, state: "active", starts: { reagent: "r:local.http" }, path: "/hooks/a" }] } }),
  });
  assert.equal(titles.said[1], `What starts it now: the schedule ${SAID}, the feed ${SAID}, the webhook ${SAID}.`);
  assert.deepEqual(kernel.asked("schedule.list"), [{}, { after: std(1) }]);

  assert.equal((await removal("r:local.other")).said[1], "Nothing starts it automatically now.");
  answers["feed.list"] = () => {
    throw new Error("away");
  };
  assert.equal((await removal("r:local.http")).said[1], "What starts it couldn’t be read. See Automation.");
});

test("an entry in use is switched off, and a scroll has no defaults to change and nothing to run", async () => {
  const defaults = "Change its defaults";
  for (const [named, has, not] of [
    ["r:local.http", [defaults, "Run"], []],
    ["t:local.weather-lookup", [defaults], ["Run"]],
    ["s:local.cyfr", [], [defaults, "Run"]],
  ] as [string, string[], string[]][]) {
    let active: string | undefined = "0.5.0";
    const { ground: on, kernel } = await ground({
      "entry.inspect": (args: Json) => {
        const { entry: held } = reads("entry.inspect", args) as Json;
        const { defaults: _, ...manifest } = held.described.manifest;
        return { entry: { ...held, active, ...(named.startsWith("s:") ? { described: { ...held.described, manifest } } : {}) } };
      },
      "entry.deactivate": ({ entry }: Json) => ((active = undefined), { deactivated: { entry } }),
    });
    const made = await shown(entry(on, named));
    for (const title of has) assert.ok(form(made, title), `${named}: ${title}`);
    for (const title of not) assert.equal(form(made, title), undefined, `${named}: ${title}`);
    assert.equal(made.textContent.includes("Show its functions"), named.startsWith("r:"), named);

    // It says what is lost before it is done, and either way out of that does nothing.
    const off = form(made, "Switch this off");
    const said = off.classed("quiet")[0]?.textContent ?? "";
    assert.match(said, /What you always allowed it is removed for good/);
    assert.match(said, /no release changes it automatically/);
    off.setAttribute("open", "");
    off.button("Cancel").click();
    assert.equal(off.getAttribute("open"), null);
    off.setAttribute("open", "");
    off.dispatch("keydown", { key: "Escape", stopPropagation: () => {} });
    assert.equal(off.getAttribute("open"), null);
    await settle();
    assert.deepEqual([kernel.asked("entry.deactivate"), active], [[], "0.5.0"]);

    off.setAttribute("open", "");
    off.button("Switch this off").click();
    await settle();
    assert.deepEqual(kernel.asked("entry.deactivate"), [{ entry: named }]);
    // It is read again, and what is off is switched off no more.
    assert.equal(kernel.asked("entry.inspect").filter(({ entry }) => entry === named).length, 2);
    assert.equal(form(made, "Switch this off"), undefined);
    assert.equal(form(made, defaults), undefined);
  }
});

test("each version of a scroll has its files read, whole and as they are, and none is changed there", async () => {
  const paths = ["skills/a/SKILL.md", "skills/a/art.bin", "skills/a/notes.txt"];
  const texts: Record<string, string[]> = { "skills/a/SKILL.md": ["---\nname: a\nhooks: {}\n---\n# How to", " begin\n\nRead **this**."], "skills/a/notes.txt": ["---\nname: plain"] };
  const versions = ["1.0.0", "1.1.0"].map((version) => ({ version, digest: `sha256:${"a".repeat(64)}`, origin: "seed", stored_at: 1 }));
  const of = (version: string) => fixtureDigest(version === "1.0.0" ? 1 : 2);
  const { ground: on, kernel } = await ground({
    "entry.inspect": ({ entry, file, from, after }: Json) => {
      const version = entry.split(":")[2] ?? "1.0.0";
      if (file?.endsWith(".bin")) return { held: { version, digest: of(version), path: file, content: { base64: "/wA=" } } };
      if (file) return { held: { version, digest: of(version), path: file, content: { text: texts[file]?.[from ? 1 : 0] }, ...(!from && texts[file]?.[1] ? { next: 9 } : {}) } };
      const files = (after ? paths.slice(1) : paths.slice(0, 1)).map((path) => ({ path, bytes: 10 }));
      return { entry: { entry: "s:local.cyfr", active: "1.0.0", versions, described: { version, digest: "", manifest: {}, files: { digest: of(version), files, more: !after } } } };
    },
  });
  const view = entry(on, "s:local.cyfr");
  const made = await shown(view);
  const titles = () => made.tagged("h2").map(({ textContent }) => textContent);
  assert.ok(titles().includes("Files of 1.0.0") && !titles().includes("Source"));
  made.button("More").click();
  await settle();
  const listed = () => made.classed("what").map((row) => row.tagged("strong")[0]?.textContent ?? "").filter((name) => name.startsWith("skills/"));
  assert.deepEqual(listed(), paths);
  assert.deepEqual(kernel.asked("entry.inspect").at(-1), { entry: "s:local.cyfr:1.0.0", after: "skills/a/SKILL.md", digest: of("1.0.0") });

  const open = async (path: string) => {
    const row = made.classed("row").find((row) => row.tagged("strong")[0]?.textContent === path) as Page;
    row.button("Read").click();
    for (let turn = 0; turn < 5; turn++) await settle();
    return made.classed("file-preview")[0] as Page;
  };
  const read = await open("skills/a/SKILL.md");
  // What it says of itself stands before the text, as it is written.
  assert.equal(read.tagged("pre")[0]?.textContent, "name: a\nhooks: {}");
  assert.equal(read.tagged("h1", "h2", "h3", "h4", "h5").at(-1)?.textContent, "How to begin");
  assert.equal(read.tagged("strong")[0]?.textContent, "this");
  assert.deepEqual(read.tagged("textarea"), []);
  assert.equal((await open("skills/a/notes.txt")).tagged("pre")[0]?.textContent, "---\nname: plain");
  assert.match((await open("skills/a/art.bin")).textContent, /can’t be shown here/);

  // One that is not used is read before it is chosen.
  const stored = made.classed("row").find((row) => row.tagged("strong")[0]?.textContent === "1.1.0") as Page;
  stored.button("Its files").click();
  await settle();
  assert.ok(titles().includes("Files of 1.1.0") && !titles().includes("Files of 1.0.0"));
  await open("skills/a/SKILL.md");
  assert.deepEqual(kernel.asked("entry.inspect").at(-1), { entry: "s:local.cyfr:1.1.0", file: "skills/a/SKILL.md", from: 9, digest: of("1.1.0") });
  assert.deepEqual(kernel.asked("entry.activate"), []);
  view.end?.();
});

/** A scroll of two files whose version is made again when a test says so, and the home's word that it was. */
function remade() {
  const state = { at: "one" };
  const answers = {
    "entry.inspect": ({ file, from, digest: seen }: Json) => {
      const version = "1.0.0";
      const digest = fixtureDigest(state.at === "one" ? 1 : 2);
      if (seen && seen !== digest) return refusal("version_replaced", "This version was removed and made again.", "stale");
      if (file) return { held: { version, digest, path: file, content: { text: `${state.at} ${from ? "end" : "begin"} ` }, ...(from ? {} : { next: 9 }) } };
      return { entry: { entry: "s:local.pack", active: version, versions: [], described: { version, digest: "", manifest: {}, files: { digest, files: [{ path: `${state.at}.txt`, bytes: 1 }, { path: "a.txt", bytes: 1 }], more: state.at === "one" } } } };
    },
  };
  return { state, answers };
}

test("a scroll that is made again while it is read is read from its start, and never a mix of the two", async () => {
  const { state, answers } = remade();
  const { ground: on, kernel } = await ground(answers);
  const inspects = answers["entry.inspect"];
  const made = await shown(entry(on, "s:local.pack"));
  const open = async (press: () => void) => {
    press();
    for (let turn = 0; turn < 12; turn++) await settle();
    return made.classed("file-preview")[0] as Page;
  };
  const reads = () => (made.classed("row").find((row) => row.tagged("strong")[0]?.textContent === "a.txt") as Page).button("Read").click();
  // Between two pieces.
  kernel.answers["entry.inspect"] = (args: Json) => {
    const answer = inspects(args);
    if (args.file && !args.from) state.at = "two";
    return answer;
  };
  const file = await open(reads);
  assert.equal(file.tagged("pre")[0]?.textContent, "two begin two end ");
  // It is of the very files that are listed now.
  assert.deepEqual(kernel.asked("entry.inspect").filter(({ file }) => file).slice(-2).map(({ digest }) => digest), [fixtureDigest(2), fixtureDigest(2)]);
  assert.match(made.classed("feedback")[0]?.textContent ?? "", /removed and made again/);
  assert.ok(made.textContent.includes("two.txt") && !made.textContent.includes("one.txt"));

  // Between the list and what is opened of it, and between two pages of it.
  for (const press of [reads, () => made.button("More").click()]) {
    state.at = "one";
    kernel.answers["entry.inspect"] = inspects;
    const again = await shown(entry(on, "s:local.pack"));
    made.replaceChildren(...again.children);
    state.at = "two";
    await open(press);
    assert.ok(made.textContent.includes("two.txt") && !made.textContent.includes("one.txt"));
  }
});

test("an answer that comes after its person went on to something else changes nothing", async () => {
  const kept: string[] = [];
  const { createObjectURL } = URL;
  URL.createObjectURL = () => (kept.push("blob:a"), "blob:a");
  try {
    const versions = ["1.0.0", "1.1.0"].map((version) => ({ version, digest: "sha256:a", origin: "seed", stored_at: 1 }));
    const late: ((of: unknown) => void)[] = [];
    const { ground: on } = await ground({
      "entry.inspect": ({ entry, file, after }: Json) => {
        const version = entry.split(":")[2] ?? "1.0.0";
        if (file || after) return new Promise((resolve, reject) => late.push((of) => (of instanceof Error ? reject(of) : resolve(of))));
        return { entry: { entry: "s:local.pack", active: "1.0.0", versions, described: { version, digest: "", manifest: {}, files: { digest: fixtureDigest(version === "1.0.0" ? 1 : 2), files: [{ path: "a.png", bytes: 1 }], more: true } } } };
      },
    });
    const gone = refusal("version_replaced", "This version was removed and made again.", "stale");
    const picture = { held: { version: "1.0.0", digest: fixtureDigest(1), path: "a.png", content: { base64: "AAAA" } } };
    const wait = async () => { for (let turn = 0; turn < 8; turn++) await settle(); };
    for (const [press, answer] of [["Read", gone], ["Read", picture], ["Read", refusal("unavailable", "Not now.")], ["More", gone]] as [string, unknown][]) {
      for (const leaves of press === "More" ? ["1.1.0"] : ["1.1.0", "Close"]) {
        const view = entry(on, "s:local.pack");
        const made = await shown(view);
        const row = (name: string) => made.classed("row").find((row) => row.tagged("strong")[0]?.textContent === name) as Page;
        if (leaves === "Close") {
          // One is open, and another is asked for as it is closed.
          row("a.png").button("Read").click();
          await wait();
          late.shift()?.(picture);
          await wait();
        }
        const shownThen = kept.length;
        if (press === "More") made.button("More").click();
        else row("a.png").button("Read").click();
        await wait();
        if (leaves === "Close") made.button("Close").click();
        else row(leaves).button("Its files").click();
        await wait();
        const stands = made.textContent;
        late.shift()?.(answer);
        await wait();
        assert.equal(made.textContent, stands, `${press} ${leaves}`);
        assert.equal(kept.length, shownThen, `${press} ${leaves}`);
        view.end?.();
      }
    }
  } finally {
    Object.assign(URL, { createObjectURL });
  }
});

test("a picture that is closed, or in whose place another file stands, is let go of", async () => {
  const kept = new Set<string>();
  const { createObjectURL, revokeObjectURL } = URL;
  URL.createObjectURL = () => { const address = `blob:${kept.size}-${Math.random()}`; kept.add(address); return address; };
  URL.revokeObjectURL = (address) => void kept.delete(address);
  try {
    const files = [{ path: "a.png", bytes: 1 }, { path: "b.png", bytes: 1 }];
    const versions = ["1.0.0", "1.1.0"].map((version) => ({ version, digest: "sha256:a", origin: "seed", stored_at: 1 }));
    const { ground: on } = await ground({
      "entry.inspect": ({ entry, file }: Json) => {
        const version = entry.split(":")[2] ?? "1.0.0";
        return file ? { held: { version, digest: fixtureDigest(1), path: file, content: { base64: "AAAA" } } } : { entry: { entry: "s:local.pack", active: "1.0.0", versions, described: { version, digest: "", manifest: {}, files: { digest: fixtureDigest(1), files, more: false } } } };
      },
    });
    const view = entry(on, "s:local.pack");
    const made = await shown(view);
    const press = async (path: string, label: string) => {
      (made.classed("row").find((row) => row.tagged("strong")[0]?.textContent === path) as Page).button(label).click();
      for (let turn = 0; turn < 5; turn++) await settle();
    };
    for (const path of ["a.png", "b.png", "a.png"]) {
      await press(path, "Read");
      assert.equal(kept.size, 1, path);
    }
    made.button("Close").click();
    assert.equal(kept.size, 0);
    await press("a.png", "Read");
    await press("1.1.0", "Its files");
    assert.equal(kept.size, 0);
    await press("a.png", "Read");
    view.end?.();
    assert.equal(kept.size, 0);
  } finally {
    Object.assign(URL, { createObjectURL, revokeObjectURL });
  }
});

/** A home that keeps one entry of a person's own: its source, its builds and its versions. It answers as a home does. */
function writes(entry: string, held: Json = {}) {
  const files = new Map<string, string>();
  // An athanor counts all its sources together, so none begins at 1.
  const state: Json = { last: 40, revision: 0, versions: [], logs: {}, ...held };
  const isThere = () => state.revision > 0 || state.versions.length > 0;
  const answers = {
    "source.write": ({ at, path, content, remove }: Json) => {
      // What a file holds already is not written again, whichever revision it was seen at.
      if (state.revision > 0 && files.get(path) === content?.text) return { written: { revision: state.revision } };
      if (at !== state.revision) return { changed: { revision: state.revision } };
      if (remove) files.delete(path);
      else files.set(path, content.text);
      return { written: { revision: (state.revision = ++state.last) } };
    },
    "entry.search": ({ after }: Json) => ({ entries: after ? { entries: [{ entry: "r:local.http", origin: "seed", active: "2.0.4" }, { entry, origin: "built" }], more: false } : { entries: [{ entry: "r:local.begun" }], more: true } }),
    "entry.inspect": ({ entry: asked, file, log }: Json) => {
      if (asked === "r:local.http") return { entry: { entry: asked, active: "2.0.4", versions: ["2.1.0", "2.0.4"].map((version) => ({ version, digest: fixtureDigest(1), origin: "seed", stored_at: 1 })) } };
      if (log) return { log: { build: log, text: state.logs[log] } };
      if (!isThere()) return refusal("entry_not_found", "There is no such entry here.", "not_found");
      if (file) return files.has(file) ? { file: { path: file, revision: state.revision, content: { text: files.get(file) } } } : refusal("file_not_found", "The source has no such file.", "not_found");
      const { revision, versions, origin, build } = state;
      const source = { revision, more: false, files: [...files].map(([path, { length }]) => ({ path, bytes: length })) };
      return { entry: { entry, versions, ...(origin ? { origin } : {}), ...(build ? { build } : {}), ...(revision ? { source } : {}) } };
    },
    "build.compile": () => ({ build: (state.build = { build: fixtureId("exec", ++state.last), entry: `${entry}:0.1.0`, state: "queued" }) }),
    "build.validate": () => ({ valid: { entry: `${entry}:0.1.0`, toolchain: "rust" } }),
  };
  return { files, state, answers };
}
/** Has a build of the entry on the page have a reagent built in, chosen of those there are and by its version. */
async function buildsIn(made: Page): Promise<void> {
  const [row] = (await rowsOf(form(made, "Build this"), "Libraries", "Add a reagent", [{ Reagent: "r:local.http" }])) as [Page];
  assert.deepEqual([offeredIn(row, "Reagent"), offeredIn(row, "Version")], [["Choose one", "r:local.http", "r:local.mine"], ["Choose one", "2.1.0", "2.0.4, in use"]]);
  await says(row, "Version", "2.0.4, in use");
}
const read = (path: string) => readFileSync(new URL(`../../../../seed/entries/local/s/cyfr/1.2.9/skills/builder/${path}`, import.meta.url), "utf8");
const turns = async (count = 8) => { for (let turn = 0; turn < count; turn++) await settle(); };
const rowOf = (on: Page, name: string) => on.classed("row").find((row) => row.tagged("strong")[0]?.textContent === name) as Page;
const areaOf = (on: Page) => on.classed("source")[0] as Page;

test("a person begins an entry of their own with files that build as they are", async () => {
  for (const [kind, named, paths] of [["r", "r:local.my-thing", ["cyfr-manifest.json", "wit/world.wit", "src/lib.rs"]], ["s", "s:local.my-thing", ["cyfr-manifest.json", "SKILL.md"]]] as [string, string, string[]][]) {
    const home = writes(named);
    const { ground: on, kernel, gone } = await ground(home.answers);
    const made = await shown(entries(on));
    await fill(made, "Write your own", { Kind: kind, Name: "My Thing" });
    assert.match(form(made, "Write your own").textContent, /lowercase letters, digits and hyphens/);
    assert.deepEqual(kernel.asked("source.write"), []);
    await fill(made, "Write your own", { Kind: kind, Name: "my-thing" });
    await turns();
    assert.deepEqual([...home.files.keys()], paths);
    // Each at what the one before it was answered.
    assert.deepEqual(kernel.asked("source.write").map(({ entry, at }) => [entry, at]), paths.map((_, at) => [named, at && 40 + at]));
    const manifest = JSON.parse(home.files.get("cyfr-manifest.json") ?? "");
    assert.deepEqual([manifest.name, manifest.publisher, manifest.version, "scroll" in manifest], ["my-thing", "local", "0.1.0", kind === "s"]);
    assert.deepEqual(gone, [{ page: "entries", entry: named }]);
  }
  // A reagent's are the first example the guide that ships shows.
  const guide = read("SKILL.md");
  assert.ok(guide.includes(WORLD.replace("starter", "my-thing")) && guide.includes(PROGRAM));
});

test("an entry that is there is opened by its name and never begun again, whatever of it was changed", async () => {
  for (const [kind, named, path] of [["r", "r:local.my-thing", "src/lib.rs"], ["s", "s:local.my-thing", "SKILL.md"]] as [string, string, string][]) {
    const home = writes(named);
    const { ground: on, kernel, gone } = await ground(home.answers);
    const made = await shown(entries(on));
    const begins = async () => {
      await fill(made, "Write your own", { Kind: kind, Name: "my-thing" });
      await turns();
    };
    await begins();
    // The manifest stays as it was begun, which is the usual case.
    home.files.set(path, "what I wrote");
    const [before, asked] = [new Map(home.files), kernel.asked("source.write").length];
    await begins();
    assert.deepEqual(home.files, before);
    assert.equal(kernel.asked("source.write").length, asked);
    assert.deepEqual(gone, Array(2).fill({ page: "entries", entry: named }));
    // So is one that has versions and no source.
    Object.assign(home.state, { revision: 0, origin: "seed", versions: [{ version: "1.0.0", digest: "sha256:a", origin: "seed", stored_at: 1 }] });
    await begins();
    assert.equal(kernel.asked("source.write").length, asked);
    assert.equal(gone.length, 3);
  }
});

test("an entry that was begun and not built is listed as that, and its page says what comes next", async () => {
  const named = "r:local.my-thing";
  const home = writes(named, { revision: 7 });
  home.files.set("src/lib.rs", "a");
  const { ground: on } = await ground({ ...home.answers, "entry.search": { entries: { more: false, entries: [{ entry: named, description: "" }, { entry: "r:local.http", active: "2.0.4", description: "", origin: "seed" }] } } });
  const list = await shown(entries(on));
  assert.deepEqual([named, "r:local.http"].map((name) => /Not built yet/.test(rowOf(list, name)?.textContent ?? list.classed("row").find((row) => row.textContent.includes(name))?.textContent ?? "")), [true, false]);
  const made = await shown(entry(on, named));
  assert.equal(made.tagged("h2")[0]?.textContent, "Not built yet");
  assert.ok(form(made, "Build this") && !form(made, "Make your own"));
  assert.match(made.textContent, /Removes its source, its builds and everything you allowed it\./);
});

test("an entry of one's own that has no source is given one, and none that came from elsewhere is", async () => {
  const version = (origin: string) => ({ version: "2.3.4", digest: `sha256:${"a".repeat(64)}`, origin, stored_at: 1 });
  for (const origin of ["seed", "pulled"]) {
    const { ground: on } = await ground(writes("r:local.http", { origin, versions: [version(origin)] }).answers);
    const made = await shown(entry(on, "r:local.http"));
    assert.equal(made.tagged("h2").some(({ textContent }) => textContent === "Source"), false, origin);
    assert.match(form(made, "Make your own copy").textContent, /A copy has no source/);
  }
  for (const begins of ["example", "file", "late"]) {
    const home = writes("r:local.mine", { origin: "forked", versions: [version("forked")] });
    const { ground: on, kernel } = await ground(home.answers);
    const made = await shown(entry(on, "r:local.mine:2.3.4"));
    assert.equal(form(made, "Build this"), undefined);
    if (begins === "late") {
      // It was begun in another tab since, and changed there.
      home.files.set("src/lib.rs", "what I wrote there");
      home.state.revision = 50;
    }
    if (begins === "file") await fill(made, "New file", { File: "src/lib.rs", Content: "a" });
    else made.button("Begin with an example").click();
    await turns();
    if (begins === "late") {
      assert.deepEqual([kernel.asked("source.write"), home.files.get("src/lib.rs")], [[], "what I wrote there"]);
    } else assert.equal(kernel.asked("source.write")[0]?.at, 0);
    // The version it makes is none that is stored.
    if (begins === "example") assert.equal(JSON.parse(home.files.get("cyfr-manifest.json") ?? "").version, "2.4.0");
    assert.ok(form(made, "Build this") && !made.textContent.includes("It has no source here"), begins);
  }
});

test("a source is built as the version its manifest names, and the page says how that goes without losing what is written", async (at) => {
  at.mock.timers.enable({ apis: ["setTimeout"] });
  const home = writes("r:local.mine", { revision: 3, origin: "built" });
  home.files.set("src/lib.rs", "a");
  const { ground: on, kernel } = await ground(home.answers);
  const view = entry(on, "r:local.mine");
  const made = await shown(view);
  made.button("Check this source").click();
  await turns();
  assert.match(made.classed("feedback").map(({ textContent }) => textContent).join(), /in order, for r:local\.mine:0\.1\.0\. Only a build/);
  await buildsIn(made);
  await fill(made, "Build this", {});
  assert.deepEqual(kernel.asked("build.compile"), [{ entry: "r:local.mine", libraries: ["r:local.http:2.0.4"] }]);

  rowOf(made, "src/lib.rs").button("Edit").click();
  await turns();
  // Whoever writes it themselves is told what is still to do, and not what the person of a turn is asked to look at.
  for (const title of ["Edit src/lib.rs", "New file"]) assert.equal(form(made, title)?.classed("quiet")[0]?.textContent, "Nothing runs this until you build it and use that version.", title);
  areaOf(made).value = "what I wrote";
  const last = () => made.classed("part").find((part) => part.tagged("h2")[0]?.textContent === "Last build") as Page;
  const wait = async () => {
    at.mock.timers.tick(3000);
    await turns();
  };
  assert.match(last().textContent, /Waiting for the builder/);
  home.state.build = { ...home.state.build, state: "running" };
  await wait();
  assert.match(last().textContent, /Building/);
  assert.equal(last().button("Show the new version").hidden, true);
  home.state.build = { ...home.state.build, state: "built" };
  await wait();
  assert.equal(last().button("Show the new version").hidden, false);
  last().button("Show the new version").click();
  await turns();
  assert.equal(areaOf(made).value, "what I wrote");
  const asked = kernel.asked("entry.inspect").length;
  await wait();
  assert.equal(kernel.asked("entry.inspect").length, asked);
  view.end?.();
});

test("an entry's page is drawn with its new version as the build ends, and says that there is one where its person is at something", async (at) => {
  at.mock.timers.enable({ apis: ["setTimeout"] });
  const headings = (made: Page) => made.tagged("h2").map(({ textContent }) => textContent);
  for (const isTyping of [false, true]) {
    const home = writes("r:local.mine", { revision: 3 });
    home.files.set("src/lib.rs", "a");
    const { ground: on } = await ground(home.answers);
    const view = entry(on, "r:local.mine");
    const made = await shown(view);
    await fill(made, "Build this", {});
    await turns();
    assert.equal(headings(made)[0], "Not built yet");
    if (isTyping) {
      const fresh = form(made, "New file");
      fresh.open = true;
      (fresh.tagged("textarea")[0] as Page).value = "what I wrote";
    }
    Object.assign(home.state, { origin: "built", versions: [{ version: "0.1.0", digest: fixtureDigest(1), origin: "built", stored_at: 1 }], build: { ...home.state.build, state: "built" } });
    at.mock.timers.tick(3000);
    await turns();
    if (isTyping) {
      assert.equal(headings(made)[0], "Built");
      assert.match(made.textContent, /Version 0\.1\.0 is built\./);
      assert.equal(form(made, "New file").tagged("textarea")[0]?.value, "what I wrote");
      made.button("Show now").click();
      await turns();
    }
    assert.ok(!headings(made).includes("Not built yet") && !headings(made).includes("Built"));
    assert.ok(rowOf(made, "0.1.0").button("Use this version"));
    view.end?.();
  }
});

test("a build is of what is saved: what is not is said, and is saved and built at one press", async () => {
  const home = writes("r:local.mine", { revision: 3, origin: "built" });
  home.files.set("src/lib.rs", "a").set("b.txt", "b");
  const { ground: on, kernel } = await ground(home.answers);
  const view = entry(on, "r:local.mine");
  const made = await shown(view);
  rowOf(made, "src/lib.rs").button("Edit").click();
  await turns();
  areaOf(made).value = "what I wrote";
  await fill(made, "Build this", {});
  await turns();
  const build = form(made, "Build this");
  assert.match(build.textContent, /What you typed in “src\/lib\.rs” isn’t saved/);
  assert.deepEqual(kernel.asked("build.compile"), []);
  // Nor is it lost to another file that is opened, written or removed meanwhile.
  rowOf(made, "b.txt").button("Edit").click();
  await turns();
  assert.equal(areaOf(made).value, "what I wrote");
  await fill(made, "New file", { File: "c.txt", Content: "c" });
  await turns();
  assert.deepEqual([home.files.get("c.txt"), areaOf(made).value], ["c", "what I wrote"]);

  await buildsIn(made);
  await fill(made, "Build this", {});
  await turns();
  form(made, "Build this").button("Save and build").click();
  await turns();
  // Though the source is at another revision than it was opened at: this page moved it.
  assert.equal(home.files.get("src/lib.rs"), "what I wrote");
  assert.deepEqual(kernel.asked("build.compile"), [{ entry: "r:local.mine", libraries: ["r:local.http:2.0.4"] }]);
  assert.equal(areaOf(made), undefined);
  assert.match(made.textContent, /Waiting for the builder/);

  // One that somebody else changed is not saved, and so not built.
  rowOf(made, "src/lib.rs").button("Edit").click();
  await turns();
  areaOf(made).value = "more of mine";
  home.files.set("src/lib.rs", "theirs");
  home.state.revision = ++home.state.last;
  await fill(made, "Build this", {});
  await turns();
  form(made, "Build this").button("Save and build").click();
  await turns();
  assert.deepEqual([kernel.asked("build.compile").length, home.files.get("src/lib.rs"), areaOf(made).value], [1, "theirs", "more of mine"]);
  view.end?.();
});

test("a reagent may have an earlier version of itself built in", async () => {
  const home = writes("r:local.mine", { revision: 3, origin: "built", versions: [{ version: "0.1.0", digest: fixtureDigest(1), origin: "built", stored_at: 1 }] });
  home.files.set("src/lib.rs", "a");
  const { ground: on, kernel } = await ground(home.answers);
  const view = entry(on, "r:local.mine");
  const made = await shown(view);
  await rowsOf(form(made, "Build this"), "Libraries", "Add a reagent", [{ Reagent: "r:local.mine", Version: "0.1.0" }]);
  await fill(made, "Build this", {});
  assert.deepEqual(kernel.asked("build.compile"), [{ entry: "r:local.mine", libraries: ["r:local.mine:0.1.0"] }]);
  view.end?.();
});

test("what was saved and could not be built is said to be saved, with what to do about the build", async () => {
  const home = writes("r:local.mine", { revision: 3, origin: "built", versions: [{ version: "0.1.0", digest: `sha256:${"a".repeat(64)}`, origin: "built", stored_at: 1 }] });
  home.files.set("src/lib.rs", "a").set("b.txt", "b").set("cyfr-manifest.json", "0.1.0");
  const { "build.compile": builds, ...answers } = home.answers;
  const stored = refusal("version_exists", "This version is already stored.", "conflict");
  const { ground: on, kernel } = await ground({ ...answers, "build.compile": () => (home.files.get("cyfr-manifest.json") === "0.1.0" ? stored : builds()) });
  const view = entry(on, "r:local.mine");
  const made = await shown(view);
  const types = async (path: string, text: string) => {
    rowOf(made, path).button("Edit").click();
    await turns();
    areaOf(made).value = text;
    await buildsIn(made);
    await fill(made, "Build this", {});
    await turns();
    form(made, "Build this").button("Save and build").click();
    await turns(16);
  };
  await types("src/lib.rs", "what I wrote");
  assert.equal(home.files.get("src/lib.rs"), "what I wrote");
  const build = form(made, "Build this");
  assert.notEqual(build.getAttribute("open"), null);
  assert.match(build.textContent, /“src\/lib\.rs” is saved\./);
  assert.match(build.textContent, /This version already exists\. Give cyfr-manifest\.json a new one, such as 0\.2\.0, and build again\./);
  assert.doesNotMatch(made.textContent, /isn’t saved|Save and build/);
  assert.equal(areaOf(made), undefined);
  // The source is listed as it is by now, so what is done with it next is done.
  assert.match(rowOf(made, "src/lib.rs").textContent, /12 bytes/);
  rowOf(made, "b.txt").button("Remove").click();
  rowOf(made, "b.txt").button("Remove").click();
  await turns();
  assert.equal(home.files.has("b.txt"), false);

  // Raised, it is saved and built, and nothing of the time before is said any more.
  await types("cyfr-manifest.json", "0.2.0");
  const libraries = ["r:local.http:2.0.4"];
  assert.deepEqual(kernel.asked("build.compile"), [{ entry: "r:local.mine", libraries }, { entry: "r:local.mine", libraries }]);
  assert.equal(form(made, "Build this").getAttribute("open"), null);
  assert.doesNotMatch(form(made, "Build this").textContent, /is saved|stored already/);
  assert.match(made.textContent, /Waiting for the builder/);
  view.end?.();
});

test("an edit that was cancelled is given up, and one whose build was cancelled is saved and not built", async () => {
  const home = writes("r:local.mine", { revision: 3, origin: "built" });
  home.files.set("src/lib.rs", "a").set("b.txt", "b");
  let answers: (() => void) | undefined;
  let isHeld = false;
  const { "source.write": saves, ...others } = home.answers;
  const { ground: on, kernel } = await ground({ ...others, "source.write": (args: Json) => (isHeld ? new Promise((resolve) => (answers = () => resolve(saves(args)))) : saves(args)) });
  const view = entry(on, "r:local.mine");
  const made = await shown(view);
  const types = async (path: string, text: string) => {
    rowOf(made, path).button("Edit").click();
    await turns();
    areaOf(made).value = text;
  };
  await types("src/lib.rs", "what I wrote");
  form(made, "Edit src/lib.rs").button("Cancel").click();
  await turns();
  // Nothing stands in the way of another file, or of a build of what is saved.
  await types("b.txt", "b");
  assert.equal(form(made, "Edit src/lib.rs"), undefined);
  await fill(made, "Build this", {});
  await turns();
  assert.deepEqual([kernel.asked("build.compile").length, home.files.get("src/lib.rs")], [1, "a"]);

  await types("src/lib.rs", "what I wrote");
  await fill(made, "Build this", {});
  await turns();
  isHeld = true;
  form(made, "Build this").button("Save and build").click();
  await turns();
  form(made, "Build this").button("Cancel").click();
  await turns();
  answers?.();
  await turns(16);
  assert.deepEqual([kernel.asked("build.compile").length, home.files.get("src/lib.rs"), areaOf(made)], [1, "what I wrote", undefined]);
  view.end?.();
});

test("what could not be saved is not built, and the form that was pressed says why", async () => {
  const home = writes("r:local.mine", { revision: 3, origin: "built" });
  home.files.set("src/lib.rs", "a");
  const { ground: on, kernel } = await ground({ ...home.answers, "source.write": () => refusal("source_too_large", "It is too large.", "invalid_argument") });
  const view = entry(on, "r:local.mine");
  const made = await shown(view);
  rowOf(made, "src/lib.rs").button("Edit").click();
  await turns();
  areaOf(made).value = "what I wrote";
  await fill(made, "Build this", {});
  await turns();
  form(made, "Build this").button("Save and build").click();
  await turns();
  assert.match(form(made, "Build this").textContent, /What you typed in “src\/lib\.rs” isn’t saved.*“src\/lib\.rs” couldn’t be saved\. The reason is shown where you edit it\./);
  assert.match(form(made, "Edit src/lib.rs").textContent, /It is too large\./);
  assert.deepEqual([kernel.asked("build.compile"), areaOf(made).value], [[], "what I wrote"]);
  view.end?.();
});

test("a build shows its own log and never the one before it, and says in words what to do where it made nothing", async (at) => {
  at.mock.timers.enable({ apis: ["setTimeout"] });
  const home = writes("r:local.mine", { revision: 3, origin: "built", build: { build: fixtureId("exec", 1), entry: "r:local.mine:0.1.0", state: "built" }, logs: { [fixtureId("exec", 1)]: "Compiling\nFinished", [fixtureId("exec", 41)]: "error: no such thing" } });
  home.files.set("src/lib.rs", "a");
  const { ground: on } = await ground(home.answers);
  const view = entry(on, "r:local.mine");
  const made = await shown(view);
  const log = () => made.classed("log").find((it) => !it.hidden)?.textContent;
  assert.equal(log(), undefined);
  made.button("Log").click();
  await turns();
  assert.equal(log(), "Compiling\nFinished");
  await fill(made, "Build this", {});
  await turns();
  assert.equal(log(), undefined);
  home.state.build = { ...home.state.build, state: "refused", reason: "failed" };
  at.mock.timers.tick(3000);
  await turns();
  assert.equal(log(), "error: no such thing");
  assert.match(made.textContent, /The source doesn’t build\. Its log says why: fix it, and build again\./);
  view.end?.();
  // None is the bare name of a reason.
  for (const [reason, says] of Object.entries(BUILT_NOTHING)) assert.ok(/^[A-Z].*[.:] .+\.$/.test(says) && !says.includes("_"), reason);
});

test("a source file that changes while it is read is not opened to be edited", async () => {
  let revision = 3;
  let moves = true;
  const { ground: on, kernel } = await ground({
    "entry.inspect": ({ entry, file, from }: Json) => {
      if (file) return { file: { path: file, revision: from && moves ? ++revision : revision, content: { text: from ? "end" : "begin " }, ...(from ? {} : { next: 6 }) } };
      return { entry: { entry, versions: [], source: { revision, files: [{ path: "a.md", bytes: 9 }], more: false } } };
    },
    "source.write": () => ({ written: { revision: revision + 1 } }),
  });
  const made = await shown(entry(on, "s:local.mine"));
  const edit = async () => {
    made.button("Edit").click();
    for (let turn = 0; turn < 5; turn++) await settle();
  };
  const area = () => made.classed("source")[0] as Page | undefined;
  await edit();
  assert.equal(area(), undefined);
  assert.match(made.textContent, /changed while it was read/);
  moves = false;
  await edit();
  assert.equal(area()?.value, "begin end");
  made.button("Save").click();
  await settle();
  assert.deepEqual(kernel.asked("source.write"), [{ entry: "s:local.mine", path: "a.md", at: revision, content: { text: "begin end" } }]);
});

test("a source that is saved as it was opened keeps every character, a mark of the encoding too", async () => {
  const text = "\ufeffone\n\ufefftwo";
  const { ground: on, kernel } = await ground({
    "entry.inspect": ({ entry, file }: Json) => file ? { file: { path: file, revision: 3, content: { text } } } : { entry: { entry, versions: [], source: { revision: 3, files: [{ path: "a.md", bytes: 9 }], more: false } } },
    "source.write": () => ({ written: { revision: 3 } }),
  });
  const made = await shown(entry(on, "s:local.mine"));
  made.button("Edit").click();
  for (let turn = 0; turn < 5; turn++) await settle();
  made.button("Save").click();
  await settle();
  assert.equal(kernel.asked("source.write")[0]?.content.text, text);
});

test("a form announces its own error and Cancel or Escape returns focus to its summary", async () => {
  const { ground: on, kernel } = await ground();
  const title = "Get an entry from a registry";
  const made = await shown(entries(on));
  const folded = form(made, title);
  const summary = folded.tagged("summary")[0] as Page;
  const field = folded.tagged("input")[0] as Page;
  const error = folded.classed("trouble")[0] as Page;

  folded.setAttribute("open", "");
  field.focus();
  folded.button(title).click();
  await settle();
  assert.deepEqual(kernel.asked("entry.pull"), []);
  assert.deepEqual([error.getAttribute("role"), error.textContent, folded.getAttribute("open")], ["alert", "Entry is missing or can’t be read.", ""]);
  assert.ok(made.classed("trouble").filter((alert) => alert !== error).every((alert) => alert.textContent === ""));

  folded.button("Cancel").click();
  assert.deepEqual([folded.getAttribute("open"), error.textContent, document.activeElement], [null, "", summary]);

  folded.setAttribute("open", "");
  field.focus();
  let stopped = false;
  folded.dispatch("keydown", { key: "Escape", stopPropagation: () => void (stopped = true) });
  assert.deepEqual([folded.getAttribute("open"), stopped, document.activeElement], [null, true, summary]);
});

test("a form that closes under a card of the kernel's, or behind another window, takes the keyboard from neither: its summary has it once the page does, unless something else there got it first", async () => {
  const { ground: on } = await ground();
  const made = await shown(entries(on));
  const folded = form(made, "Get an entry from a registry");
  const [summary, field] = [folded.tagged("summary")[0], folded.tagged("input")[0]] as [Page, Page];
  for (const isElsewhere of [false, true]) {
    folded.setAttribute("open", "");
    field.focus();
    comesToFront(false);
    folded.button("Cancel").click();
    assert.deepEqual([folded.getAttribute("open"), document.activeElement], [null, field]);
    const other = made.tagged("select", "button")[0] as Page;
    if (isElsewhere) other.focus();
    comesToFront(true);
    assert.equal(document.activeElement, isElsewhere ? other : summary);
  }
});

test("nothing of the application moves the focus but by the one way that leaves it with whoever has it", () => {
  const src = new URL("../src/", import.meta.url);
  const moves = readdirSync(src, { recursive: true, encoding: "utf8" }).filter((file) => file.endsWith(".ts") && /\.focus\(/.test(readFileSync(new URL(file, src), "utf8")));
  assert.deepEqual(moves, ["dom.ts"]);
});

const details: [string, string, (on: Ground) => View, string][] = [
  ["entry", "entry.inspect", (on) => entry(on, "t:local.weather-lookup"), "Version in use"],
  ["run", "run.get", (on) => run(on, RUN), "r:local.http:2.0.4"],
  ["file", "file.read", (on) => files(on, "data/notes.md"), "See the docs"],
];
for (const [name, op, open, recovered] of details) {
  test(`Try again recovers the ${name} detail after a refused read`, async () => {
    let available = false;
    const { ground: on, kernel } = await ground({
      [op]: (args: Json) => available ? reads(op, args) : refusal("unavailable", "The read was refused."),
    });
    const view = open(on);
    const made = await shown(view);
    assert.equal(made.classed("trouble")[0]?.textContent, "The read was refused.");
    assert.equal(made.textContent.includes(recovered), false);

    available = true;
    made.button("Try again").click();
    await settle();
    // The very same is asked once more, whatever else is read once it is answered.
    const asked = kernel.asked(op).map((args) => JSON.stringify(args));
    assert.deepEqual([asked[1], asked.filter((args) => args === asked[0]).length], [asked[0], 2]);
    assert.equal(made.classed("trouble")[0]?.textContent, "");
    assert.ok(made.textContent.includes(recovered));
    assert.throws(() => made.button("Try again"));
    view.end?.();
  });
}

test("the Settings sections toggle controls its panel and returns focus after Escape", async () => {
  const { ground: on, gone } = await ground();
  const made = await shown(settings({ ...on, posture: () => "hand" }, "credentials"));
  const navigation = made.classed("settings-nav")[0] as Page;
  const sections = navigation.classed("sections")[0] as Page;
  const toggle = navigation.button("Settings sections");
  assert.deepEqual([toggle.getAttribute("aria-controls"), toggle.getAttribute("aria-expanded"), navigation.getAttribute("data-expanded")], [
    sections.getAttribute("id"), "false", null,
  ]);

  toggle.click();
  assert.deepEqual([toggle.getAttribute("aria-expanded"), navigation.getAttribute("data-expanded")], ["true", ""]);
  sections.button("Devices").click();
  assert.deepEqual(gone, [{ page: "settings", section: "devices" }]);
  toggle.click();
  assert.deepEqual([toggle.getAttribute("aria-expanded"), navigation.getAttribute("data-expanded")], ["false", null]);

  toggle.click();
  sections.button("Devices").focus();
  navigation.dispatch("keydown", { key: "Escape" });
  assert.deepEqual([toggle.getAttribute("aria-expanded"), navigation.getAttribute("data-expanded"), document.activeElement], ["false", null, toggle]);
});

test("a list is read anew where it stands, and what was typed beside it stays", async () => {
  let names = ["one"];
  const { ground: on } = await ground();
  const made = new Lists(on, "Lists");
  let asked = 0;
  const outer = made.list(async () => (asked++, { items: names }), (name) => el("div", { class: "row" }, name), "None.");
  const beside = el("input", {}) as unknown as Page;
  made.add(outer.element, beside as unknown as HTMLElement);
  const shows = await shown({ element: made.element });
  const read = async () => {
    const is = made.anew();
    for (let turn = 0; turn < 3; turn++) await settle();
    return [is, asked, shows.classed("row").map(({ textContent }) => textContent).join()];
  };
  beside.value = "typed";
  beside.dispatch("input");
  names = ["one", "two"];
  assert.deepEqual([await read(), beside.value, beside.isConnected], [[true, 2, "one,two"], "typed", true]);
});

test("an entry that was got by its name says at the top of the page which version came, and leads to it", async () => {
  const { ground: on, kernel, gone } = await ground({ ...chosen([], [], ["https://registry.cyfr.run"]), "registry.search": { published: { registry: "https://registry.cyfr.run", entries: [] } }, "entry.pull": { pulled: { entry: "r:alice.weather:1.2.0", registry: "https://registry.cyfr.run", digest: "", signed: false } } });
  const made = await shown(entries(on));
  // The page's own, under its head: each form has one too.
  const feedback = (made.children as Page[]).find((one) => one.classList.contains("feedback")) as Page;
  let seen = 0;
  (feedback as unknown as { scrollIntoView(): void }).scrollIntoView = () => void seen++;
  await fill(made, "Get an entry from a registry", { Entry: "r:alice.weather" });
  // Asked for by its name alone, it says the version that came.
  assert.deepEqual([kernel.asked("entry.pull"), feedback.textContent, seen], [[{ entry: "r:alice.weather" }], "You have r:alice.weather 1.2.0 now. Choose that version on its page to use it. Open r:alice.weather", 1]);
  feedback.button("Open r:alice.weather").click();
  assert.deepEqual(gone, [{ page: "entries", entry: "r:alice.weather" }]);
});

test("the registry on the screen is the one that is asked, for a search and each further page of it", async () => {
  const [MINE, HOMES] = ["https://mine.example", "https://registry.cyfr.run"];
  const one = { entry: "r:alice.weather:1.0.0", description: "Weather", deprecated: "use 2.0.0" };
  const { ground: on, kernel } = await ground({
    ...chosen([{ address: MINE }], [], [HOMES]),
    "registry.search": ({ registry, text, from }: Json) => ({ published: { registry, entries: text || registry === HOMES ? [] : [one], ...(text || registry === HOMES || from ? {} : { next: 50 }) } }),
    "entry.pull": { pulled: { entry: one.entry, registry: MINE, digest: "", signed: false } },
  });
  const made = await shown(entries(on));
  const part = made.classed("part").find((held) => held.tagged("h2")[0]?.textContent === "Entries you can get") as Page;
  const [where, text] = [part.tagged("select")[0] as Page, part.tagged("input")[0] as Page];
  assert.deepEqual(where.tagged("option").map(({ textContent }) => textContent), [MINE, HOMES]);
  assert.ok(part.textContent.includes("It gets what you search for"));
  const asked = () => kernel.asked("registry.search").at(-1);
  // Opened, it asks the one that is named, with no words.
  assert.deepEqual(kernel.asked("registry.search"), [{ registry: MINE }]);
  assert.ok([one.entry, "Weather", "Deprecated", "use 2.0.0"].every((words) => part.textContent.includes(words)), part.textContent);
  // Words that are typed go nowhere until they are searched for, and a further page is of the search it is under.
  text.value = "rain";
  part.button("More").click();
  await settle();
  assert.deepEqual(asked(), { registry: MINE, from: 50 });
  part.button("Get").click();
  await settle();
  assert.deepEqual(kernel.asked("entry.pull"), [{ entry: one.entry, registry: MINE }]);
  assert.deepEqual(made.classed("feedback").map(({ textContent }) => textContent).filter(Boolean), ["You have r:alice.weather 1.0.0 now. Choose that version on its page to use it. Open r:alice.weather"]);
  part.button("Search").click();
  await settle();
  assert.deepEqual(asked(), { registry: MINE, text: "rain" });
  assert.ok(part.textContent.includes(`Nothing at ${MINE} matches.`));

  [where.value, text.value] = [HOMES, ""];
  part.button("Search").click();
  await settle();
  assert.deepEqual(asked(), { registry: HOMES });
  assert.ok(part.textContent.includes(`${HOMES} has no entries yet.`));
  assert.equal(/copy|build/i.test(part.textContent), false);
});

test("words that are typed go to no registry before they are searched for, when another is chosen or one is asked again", async () => {
  const [MINE, HOMES] = ["https://mine.example", "https://registry.cyfr.run"];
  const waits: ((answer: unknown) => void)[] = [];
  const { ground: on, kernel } = await ground({ ...chosen([{ address: MINE }], [], [HOMES]), "registry.search": () => new Promise((resolve) => waits.push(resolve)) });
  const made = await shown(entries(on));
  const part = made.classed("part").find((held) => held.tagged("h2")[0]?.textContent === "Entries you can get") as Page;
  const [where, text] = [part.tagged("select")[0] as Page, part.tagged("input")[0] as Page];
  const asked = () => kernel.asked("registry.search");
  const gets = () => part.tagged("button").filter(({ textContent }) => textContent === "Get").length;
  const answers = async (registry: string, entries: Json[]) => (waits.shift()?.({ published: { registry, entries } }), shown({ element: made } as unknown as View));
  await answers(MINE, [{ entry: "r:alice.weather:1.0.0", description: "" }]);
  assert.equal(gets(), 1);

  // Another that is chosen is looked through by no words, and what the first has cannot be got under its name.
  [where.value, text.value] = [HOMES, "a draft"];
  where.dispatch("change", {});
  await settle();
  assert.deepEqual(asked(), [{ registry: MINE }, { registry: HOMES }]);
  assert.deepEqual([gets(), text.value], [0, "a draft"]);
  await answers(HOMES, [{ entry: "r:cyfr.clock:1.0.0", description: "" }]);
  assert.equal(gets(), 1);

  // An Enter that ends a word of an input method is still typing.
  text.value = "rain";
  for (const more of [{ isComposing: true }, { keyCode: 229 }]) text.dispatch("keydown", { key: "Enter", ...more });
  await settle();
  assert.equal(asked().length, 2);

  // What failed is asked again as it was, whatever the field says by then.
  text.dispatch("keydown", { key: "Enter" });
  waits.shift()?.(Promise.reject(refusal("registry_unreachable", "No.")));
  await shown({ element: made } as unknown as View);
  text.value = "another draft";
  part.button("Retry").click();
  await settle();
  assert.deepEqual(asked().slice(2), [{ registry: HOMES, text: "rain" }, { registry: HOMES, text: "rain" }]);
  await answers(HOMES, []);
  assert.ok(part.textContent.includes(`Nothing at ${HOMES} matches.`));
});

test("a registry that was taken away is told as such where it is searched, and none at all asks nothing", async () => {
  const { ground: on, kernel } = await ground({ ...chosen([], [], ["https://registry.cyfr.run"]), "registry.search": refusal("registry_not_chosen", "No.") });
  const made = await shown(entries(on));
  assert.ok(made.textContent.includes(REFUSED.registry_not_chosen));
  assert.deepEqual(kernel.asked("registry.search"), [{ registry: "https://registry.cyfr.run" }]);
  const { ground: bare, kernel: quiet } = await ground(chosen([], [], []));
  assert.ok((await shown(entries(bare))).textContent.includes("No registry is chosen. Add one in Settings → Registries."));
  assert.deepEqual(quiet.asked("registry.search"), []);
});

test("no entry offers to be published", async () => {
  const { ground: on } = await ground();
  for (const named of ["t:local.weather-lookup", "r:alice.weather"]) {
    const made = await shown(entry(on, named));
    assert.ok(made.textContent.includes("Versions"), named);
    assert.equal(/publish/i.test(made.textContent), false, named);
  }
});

const REGISTRY = "ent_01a09fee-045b-770b-b745-a62792bb8798";
const OLD_REGISTRY_CREDENTIAL = fixtureId("ent", 2);
/** What a home answers of registries, whatever each change of them asks for. */
const KEPT = { entry: REGISTRY, name: "Work registry", kind: "registry", state: "live", hosts: ["registry.example", "more.example"], placement: "authorization: Bearer {}" };
const OLD_KEPT = { ...KEPT, entry: OLD_REGISTRY_CREDENTIAL, name: "Old", state: "suspended", hosts: ["old.example"] };
const chosen = (registries: Json[], namespaces: Json[], defaults: string[], theirs: Json[] = [], more: Json[] = [], to: Record<string, Json> = {}) => {
  const everyones = { revision: 3, registries: defaults, namespaces: theirs };
  const standing = { registries: { revision: 7, registries, namespaces, defaults: everyones } };
  return {
    ...Object.fromEntries(["inspect", "set", "add"].map((name) => [`registry.${name}`, standing])),
    ...Object.fromEntries(["defaults", "offer"].map((name) => [`registry.${name}`, { defaults: everyones }])),
    "vault.list": ({ after, entry }: Json) => (entry ? vault([KEPT, ...more], to)({ entry }) : { entries: after ? { entries: [KEPT, ...more], more: false } : { entries: [{ entry: fixtureId("ent", 1), name: "OpenAI", kind: "api_key", state: "live", hosts: [] }, OLD_KEPT], more: true } }),
  };
};

test("whoever chose no registry is told which are used, and never that there are and are not any", async () => {
  for (const [defaults, own, everyones] of [
    [["https://registry.cyfr.run"], "You have none, so the default registries below are used.", "https://registry.cyfr.run"],
    [[], "You have none.", "There are none. To get an entry, someone chooses a registry first."],
  ] as const) {
    const { ground: on } = await ground(chosen([], [], [...defaults]));
    const made = await shown(settings(on, "registries"));
    const [yours, theirs] = made.classed("part") as [Page, Page];
    assert.ok(yours.textContent.includes(own), own);
    assert.ok(theirs.textContent.includes(everyones), everyones);
  }
});

test("a registry is used with a credential chosen by its name, and nobody types an id", async () => {
  const AT = "https://registry.example";
  const OLD = { address: "https://old.example", credential: OLD_REGISTRY_CREDENTIAL };
  const USED = { address: AT, credential: REGISTRY };
  const PLACED = { namespace: "alice", registry: AT, signer: "a key" };
  const HOMES = "https://registry.cyfr.run";
  const { ground: on, kernel } = await ground(chosen([USED, OLD], [PLACED], [HOMES]));
  const made = await shown(settings(on, "registries"));
  assert.ok(made.textContent.includes("Uses “Work registry”") && made.textContent.includes("Its credential can no longer be used"));
  assert.equal(made.textContent.includes("ent_"), false);
  const using = form(made, "Use a registry");
  const NOBODYS = "None: public entries need none";
  assert.deepEqual(offeredIn(using, "Credential"), ["Choose one", NOBODYS, "“Work registry”, may be sent to registry.example, more.example"]);
  // One that cannot be used any more is there by its name, and stays until another is chosen.
  const [, old] = made.tagged("details").filter((one) => one.tagged("summary")[0]?.textContent === "Choose its credential") as [Page, Page];
  assert.deepEqual([offeredIn(old, "Credential"), partIn(old, "Credential").value], [["Choose one", NOBODYS, "“Old”, which can’t be used here"], OLD_REGISTRY_CREDENTIAL]);

  // Another address is added by itself, which its person signs for.
  await sets(using, "Address", "https://more.example");
  await says(using, "Credential", "“Work registry”, may be sent to registry.example, more.example");
  await sendsOf(made, "Use a registry");
  assert.deepEqual(kernel.asked("registry.add"), [{ address: "https://more.example", entry: REGISTRY }]);
  // Anything else is what was read with one thing changed, at the revision it was read at.
  const whole = { seen: 7, registries: [USED, OLD], namespaces: [PLACED] };
  const last = () => kernel.asked("registry.set").at(-1);
  await says(form(made, "Choose its credential"), "Credential", NOBODYS);
  await sendsOf(made, "Choose its credential");
  assert.deepEqual(last(), { ...whole, registries: [{ address: AT }, OLD] });
  await fill(made, "Choose where a namespace comes from", { Namespace: "bob", Registry: HOMES });
  assert.deepEqual(last(), { ...whole, namespaces: [PLACED, { namespace: "bob", registry: HOMES }] });
  // Each change is made to all that was read, and what is read then takes the place of every form. So while one stands filled in, a row's key and another form say so and change nothing: what was typed stays, and is sent as it was read.
  const FILLED = "Choose where a namespace comes from is filled in and not sent. Send it or press Cancel first.";
  const [sets_, reads] = [kernel.asked("registry.set").length, kernel.asked("registry.inspect").length];
  const typed = form(made, "Choose where a namespace comes from").tagged("input")[0] as Page;
  typed.types("carol");
  made.button("Make first").click();
  await settle();
  assert.deepEqual([kernel.asked("registry.set").length, kernel.asked("registry.inspect").length, typed.isConnected, typed.value, made.textContent.includes(FILLED)], [sets_, reads, true, "carol", true]);
  await sendsOf(made, "Choose its credential");
  assert.deepEqual([kernel.asked("registry.set").length, typed.isConnected, form(made, "Choose its credential").classed("trouble")[0]?.textContent], [sets_, true, FILLED]);
  // Once it is cancelled, the row's key does what it says, without a signature, and each registry keeps its credential.
  form(made, "Choose where a namespace comes from").button("Cancel").click();
  made.button("Make first").click();
  await settle();
  assert.deepEqual(last(), { ...whole, registries: [OLD, USED] });
  assert.equal(kernel.asked("registry.add").length, 1);
});

test("whoever administers a CYFR holds a namespace to a key for everyone, at the revision they saw, and nobody else is offered that", async () => {
  const [AT, OTHER] = ["https://registry.example", "https://other.example"];
  const TITLE = "Choose the default registry for a namespace";
  const KEY = "-----BEGIN PUBLIC KEY-----\nabc\n-----END PUBLIC KEY-----";
  const bob = { namespace: "bob", registry: OTHER, signer: "another key" };
  // Their own choices are left out of it, and it is made of the default registries alone.
  const { ground: on, kernel } = await ground(chosen([{ address: "https://mine.example" }], [{ namespace: "mine", registry: "https://mine.example" }], [AT, OTHER], [bob]));
  const made = await shown(settings(on, "registries"));
  const [, theirs] = made.classed("part") as [Page, Page];
  assert.deepEqual(form(theirs, TITLE).tagged("option").map(({ textContent }) => textContent), [AT, OTHER]);
  const { revision } = (kernel.answers["registry.inspect"] as Json).registries.defaults;
  const sent = () => kernel.asked("registry.defaults").at(-1);
  await fill(made, TITLE, { Namespace: "saskia", Registry: AT, "Signing key (public), if its entries must be signed": KEY });
  assert.deepEqual(sent(), { seen: revision, registries: [AT, OTHER], namespaces: [bob, { namespace: "saskia", registry: AT, signer: KEY }] });
  // One that is there is changed where it stands.
  await fill(made, TITLE, { Namespace: "bob", Registry: AT, "Signing key (public), if its entries must be signed": KEY });
  assert.deepEqual(sent(), { seen: revision, registries: [AT, OTHER], namespaces: [{ namespace: "bob", registry: AT, signer: KEY }] });
  assert.deepEqual(kernel.asked("registry.set"), []);

  const { ground: another } = await ground({ ...chosen([], [], [AT], []), "athanor.get": athanor(false) });
  assert.equal(form(await shown(settings(another, "registries")), TITLE), undefined);
  // With no registry for everyone there is none for a namespace to come from.
  const { ground: none } = await ground(chosen([], [], [], []));
  assert.equal(form(await shown(settings(none, "registries")), TITLE), undefined);
});

test("a default registry is given a credential from its own row, which makes it one of its person's, and one that is theirs already has the choice in their row alone", async () => {
  const [HOMES, NONE] = ["https://registry.example", "None: public entries need none"];
  const { ground: on, kernel } = await ground(chosen([], [], [HOMES, "https://other.example"]));
  const made = await shown(settings(on, "registries"));
  const [, theirs] = made.classed("part") as [Page, Page];
  const chooses = form(theirs, "Choose its credential");
  assert.deepEqual(offeredIn(chooses, "Credential"), ["Choose one", NONE, "“Work registry”, may be sent to registry.example, more.example"]);
  // None is what it is asked with already: nothing is sent for that.
  await says(chooses, "Credential", NONE);
  await sendsOf(theirs, "Choose its credential");
  assert.deepEqual(kernel.asked("registry.add"), []);
  assert.ok(chooses.textContent.includes("Choose a credential. Public entries need none."));
  await says(chooses, "Credential", "“Work registry”, may be sent to registry.example, more.example");
  await sendsOf(theirs, "Choose its credential");
  assert.deepEqual([kernel.asked("registry.add"), kernel.asked("registry.defaults")], [[{ address: HOMES, entry: REGISTRY }], []]);
  // Once it is theirs, one row has the choice.
  const { ground: own } = await ground(chosen([{ address: HOMES, credential: REGISTRY }], [], [HOMES]));
  const after = await shown(settings(own, "registries"));
  const [mine, everyones] = after.classed("part") as [Page, Page];
  assert.deepEqual([form(mine, "Choose its credential") !== undefined, form(everyones, "Choose its credential")], [true, undefined]);
});

test("a registry's credential is one that its address reads, and one that was chosen for another address is chosen no more", async () => {
  const NEAR = { ...KEPT, entry: fixtureId("ent", 7), name: "Near", hosts: ["near.example"] };
  const adds = async (to: Json = {}) => {
    const { ground: on, kernel } = await ground(chosen([], [], [], [], [NEAR], { "Work registry": to }));
    const made = await shown(settings(on, "registries"));
    const using = form(made, "Use a registry");
    await sets(using, "Address", "https://registry.example");
    await says(using, "Credential", "“Work registry”, may be sent to registry.example, more.example");
    await turns();
    return { made, kernel, using };
  };
  for (const [to, why] of [
    [{ methods: ["GET", "POST"] }, /^“Work registry” is sent with GET, POST, and this uses GET and HEAD\./],
    [{ paths: ["/different"] }, /^“Work registry” may only be sent to \/different, and this asks under \/v2\/\./],
    [{ port: 5000 }, /^“Work registry” is for https at port 5000/],
    [{ paths: ["/v2"] }, undefined],
    [{ paths: ["/v2/alice"] }, undefined],
    [{ paths: ["/"] }, undefined],
  ] as [Json, RegExp | undefined][]) {
    const { made, kernel, using } = await adds(to);
    const said = [wrongIn(using), await sendsOf(made, "Use a registry")];
    if (why) for (const says of said) assert.match(says, why);
    else assert.deepEqual(said, ["", ""]);
    assert.equal(kernel.asked("registry.add").length, why ? 0 : 1, JSON.stringify(to));
  }

  const { ground: bare } = await ground({ ...chosen([], [], []), "vault.list": { entries: { entries: [], more: false } } });
  assert.match(form(await shown(settings(bare, "registries")), "Use a registry").textContent, /You have no credential for a registry\. Add one under/);
  const { made, kernel, using } = await adds();
  await sets(using, "Address", "https://near.example");
  assert.deepEqual([offeredIn(using, "Credential"), partIn(using, "Credential").value], [["Choose one", "None: public entries need none", "“Near”, may be sent to near.example"], ""]);
  assert.match(await sendsOf(made, "Use a registry"), /^That credential isn’t for this address\. Choose another, or none\./);
  assert.deepEqual(kernel.asked("registry.add"), []);
  await sets(using, "Address", "https://far.example");
  assert.match(using.textContent, /You have no credential for far\.example\. Add one under Settings → Credentials\./);
  await says(using, "Credential", "None: public entries need none");
  await sendsOf(made, "Use a registry");
  assert.deepEqual(kernel.asked("registry.add"), [{ address: "https://far.example" }]);
});

test("a registry goes with what comes from it said first, and each of that is placed or let go in the same step", async () => {
  const [AT, OTHER] = ["https://registry.example", "https://other.example"];
  const signed = { namespace: "alice", registry: AT, signer: "a key" };
  const elsewhere = { namespace: "bob", registry: OTHER };
  for (const own of [true, false]) {
    const [mine, theirs] = own ? [[AT, OTHER], []] : [[], [AT, OTHER]];
    const placed = [signed, elsewhere];
    const { ground: on, kernel } = await ground(chosen(mine.map((address) => ({ address })), own ? placed : [], theirs, own ? [] : placed));
    const made = await shown(settings(on, "registries"));
    const asked = () => {
      const { registries, namespaces } = kernel.asked(own ? "registry.set" : "registry.defaults").at(-1) as Json;
      return { registries: registries.map((one: Json | string) => (typeof one === "string" ? one : one.address)), namespaces };
    };
    const gone = form(made, "Remove");
    assert.ok(gone.textContent.includes("alice comes from here. Choose where from once it is removed."));
    await fill(made, "Remove", { "From then on": OTHER });
    assert.deepEqual(asked(), { registries: [OTHER], namespaces: [{ ...signed, registry: OTHER }, elsewhere] });
    await fill(made, "Remove", { "From then on": "" });
    assert.deepEqual(asked(), { registries: [OTHER], namespaces: [elsewhere] });
  }
});

test("one's own registry goes with what comes from it said first, also where this CYFR has it for everyone", async () => {
  const [AT, OTHER] = ["https://registry.example", "https://other.example"];
  const alice = { namespace: "alice", registry: AT, signer: "a key" };
  const mine = [{ address: AT, credential: REGISTRY }, { address: OTHER }];
  const { ground: on, kernel } = await ground(chosen(mine, [alice], ["https://home.example", AT]));
  const made = await shown(settings(on, "registries"));
  const gone = form(made, "Remove");
  assert.ok(gone.textContent.includes("alice comes from here."));
  assert.deepEqual((gone.tagged("select")[0] as Page).tagged("option").map(({ textContent }) => textContent), [
    OTHER, "https://home.example", `${AT}, as everyone here uses it`, "No registry of its own, and no signing key",
  ]);
  for (const [to, namespaces] of [[OTHER, [{ ...alice, registry: OTHER }]], [AT, [alice]], ["", []]] as const) {
    await fill(made, "Remove", { "From then on": to });
    assert.deepEqual(kernel.asked("registry.set").at(-1), { seen: 7, registries: [{ address: OTHER }], namespaces });
  }
});

test("what was changed elsewhere meanwhile is said, and what was filled in is still there", async () => {
  const AT = "https://registry.example";
  const { ground: on, kernel } = await ground({ ...chosen([{ address: AT }], [], []), "registry.set": { changed: { revision: 8 } } });
  const made = await shown(settings(on, "registries"));
  await fill(made, "Choose where a namespace comes from", { Namespace: "bob", Registry: AT });
  const filled = form(made, "Choose where a namespace comes from");
  assert.ok(filled.textContent.includes("This changed elsewhere since you opened it. Nothing was saved, and what you filled in is still here. Open the page again to see it now."));
  assert.equal((filled.tagged("input")[0] as Page).value, "bob");
  // It is not read again under what its person still has open, and no row's key changes anything under it.
  made.button("Remove").click();
  await settle();
  assert.ok(made.textContent.includes("Choose where a namespace comes from is filled in and not sent. Send it or press Cancel first."));
  assert.deepEqual([kernel.asked("registry.inspect").length, kernel.asked("registry.set").length], [1, 1]);
});

test("a version of one's own is published by a second press at its button, to the release's digest that the first press read and showed, and signed outside CYFR first where its namespace is held to a key", async () => {
  // What a version is stored under is not what its release hashes to: the release's is what is shown and sent.
  const [stored, digest, later] = ["a", "b", "c"].map((letter) => `sha256:${letter.repeat(64)}`) as [string, string, string];
  const at = "https://registry.cyfr.run";
  let [toSign, release] = [false, digest];
  let refuses: Json | undefined;
  const { ground: on, kernel } = await ground({
    "entry.inspect": ({ entry: named, release: looks }: Json) => (looks ? { release: { entry: named, registry: at, digest: release, to_sign: toSign } } : { entry: { entry: named.split(":").slice(0, 2).join(":"), active: "1.0.0", versions: [{ version: "1.0.0", digest: stored, origin: "built", stored_at: 1 }, { version: "0.9.0", digest: stored, origin: "pulled", stored_at: 1 }] } }),
    "entry.publish": (args: Json) => refuses ?? { published: { entry: args.entry, registry: at, digest: args.digest, signed: args.signature !== undefined } },
  });
  // What is called local is offered no publishing, and says how it comes to be publishable. A namespace that only begins so is one as any other.
  const local = await shown(entry(on, "r:local.weather"));
  const offered = (page: Page) => page.tagged("button").filter(({ textContent }) => textContent === "Publish this").length;
  assert.deepEqual([offered(local), local.textContent.includes("An entry in the local namespace stays on this CYFR.")], [0, true]);
  const domain = await shown(entry(on, "r:local.example.com.weather"));
  assert.deepEqual([offered(domain), domain.textContent.includes("An entry in the local namespace stays on this CYFR.")], [1, false]);

  // Of one's own under a namespace, only what was built or made here is: not what came from a registry.
  const made = await shown(entry(on, "r:alice.weather"));
  assert.equal(offered(made), 1);
  // Two digests stand there, and each says what it is of.
  assert.deepEqual(made.tagged("div").map(({ textContent }) => textContent).filter((said) => said.startsWith("Stored here as")), [`Stored here as ${stored.slice(0, 19)}…`, `Stored here as ${stored.slice(0, 19)}…`]);
  assert.deepEqual([made, domain, local].map(({ textContent }) => textContent.includes("A published release has a digest of its own.")), [true, true, false]);
  const publish = made.tagged("button").find(({ textContent }) => textContent === "Publish this") as Page;
  const note = () => made.classed("asks").map(({ textContent }) => textContent).join("");
  const press = async () => (publish.click(), settle());
  const sent = () => kernel.asked("entry.publish");
  const looked = () => kernel.asked("entry.inspect").filter(({ release: looks }: Json) => looks);
  const field = () => made.tagged("textarea").find((one) => one.getAttribute("aria-label") === "Signature") as Page | undefined;
  // The first press sends nothing: it reads where the release would go, and says at the button the registry, the version, the release's whole digest and what cannot be taken back.
  await press();
  assert.deepEqual([looked(), sent()], [[{ entry: "r:alice.weather:1.0.0", release: {} }], []]);
  assert.equal(note(), `Make it public: press againVersion 1.0.0 goes to ${at} as ${digest}, unsigned. That is the release’s digest. Anyone can get it from the registry, and copies they got can't be taken back. This CYFR asks you to sign for it on a card that says the same. Everyone can read its name, its description and the rest of its manifest, its functions and its WIT, and gets the program. Its source stays here. To publish it signed, give your namespace a signing key first, in Settings → Registries.`);
  await press();
  assert.deepEqual(sent(), [{ entry: "r:alice.weather:1.0.0", registry: at, digest }]);
  assert.ok(made.textContent.includes(`Version 1.0.0 is public at ${at} as ${digest}. You sent no signature this time.`));

  // Held to a key here: the first press says how its digest is signed, and takes the signature for the next.
  toSign = true;
  const before = looked().length;
  await press();
  assert.deepEqual([looked().length, sent().length, note()], [before + 1, 1, ""]);
  const lines = () => made.tagged("pre").map(({ textContent }) => textContent).find((text) => text.includes("cosign attest-blob")) ?? "";
  assert.ok(lines().includes(`{"sha256":"${"b".repeat(64)}"}`) && lines().includes("--statement release.json --bundle release.sigstore.json --new-bundle-format") && !lines().includes("sha256:"), lines());
  assert.ok(made.textContent.includes(digest));
  // Pressed with nothing pasted, it asks for it again and sends nothing as public.
  await press();
  assert.equal(sent().length, 1);
  const bundle = '{"mediaType":"application/vnd.dev.sigstore.bundle.v0.3+json"}';
  (field() as Page).value = ` ${bundle} `;
  await press();
  assert.equal(note(), `Make it public: press againVersion 1.0.0 goes to ${at} as ${digest}, with the signature you pasted, which is checked before anything is sent. That is the release’s digest. Anyone can get it from the registry, and copies they got can't be taken back. This CYFR asks you to sign for it on a card that says the same. Everyone can read its name, its description and the rest of its manifest, its functions and its WIT, and gets the program. Its source stays here.`);
  // What the home refuses of a signature is said in a publisher's words, and the signature stays to be mended.
  refuses = refusal("signature_refused", "This isn’t signed by the key its namespace is held to.", "forbidden");
  await press();
  assert.ok(made.textContent.includes("This signature isn’t from the namespace’s signing key, or isn’t for this digest."));
  assert.equal(field()?.value.includes("sigstore"), true);
  refuses = undefined;

  // The release is another by the next press: what was pasted signs the one before. It is taken out with a word, the new digest is shown to sign, and nothing is sent.
  release = later;
  await press();
  assert.deepEqual([sent().length, note(), field()?.value], [2, "", ""]);
  assert.ok(made.textContent.includes("Version 1.0.0 is a different release now, so what you pasted signed the earlier one and was removed."));
  assert.ok(lines().includes("c".repeat(64)) && !made.textContent.includes(digest));
  // The namespace is held to no key any more: the signing step goes, with a word of what was pasted, and publishing unsigned is a press of its own.
  (field() as Page).value = bundle;
  toSign = false;
  await press();
  assert.deepEqual([sent().length, note(), field(), lines()], [2, "", undefined, ""]);
  assert.ok(made.textContent.includes("This namespace no longer has a signing key here, so version 1.0.0 is published without a signature, and what you pasted isn’t sent."));
  await press();
  assert.match(note(), /as sha256:c{64}, unsigned\. /);
  await press();
  assert.deepEqual(sent().at(-1), { entry: "r:alice.weather:1.0.0", registry: at, digest: later });

  // Signed and sent: the digest and the signature that were shown.
  toSign = true;
  await press();
  (field() as Page).value = bundle;
  await press();
  await press();
  assert.deepEqual(sent().at(-1), { entry: "r:alice.weather:1.0.0", registry: at, digest: later, signature: bundle });
  assert.ok(made.textContent.includes(`Version 1.0.0 is public at ${at} as ${later}, with its signature.`));
  // A key that is not sent to publish, no key at all, and what a registry said or did not say of a release are said with what to do.
  toSign = false;
  // It is signed for on the kernel's card, and comes back once that is over unsigned: nothing of it is said to be public.
  refuses = refusal("confirmation_required", "Confirm this change first.", "confirmation_required");
  await press();
  await press();
  assert.ok(made.textContent.includes("This wasn’t signed, so nothing was published."));
  for (const [reason, says] of [
    ["destination_mismatch", "can’t publish"],
    ["signature_not_published", "its signature isn’t with it yet. Publish it again to finish."],
    ["release_not_taken", "The registry took this version down"],
    ["signature_unknown", "it’s not known whether it was added. Publish it again to make sure."],
    // The same call again, of which the home cannot say what the first came to: never that it was done.
    ["call_in_progress", "This CYFR is still publishing this. Check the registry in a minute before you publish it again."],
    ["answer_lost", "It isn’t known whether this was published. Check whether the registry has this version before you publish it again."],
    ["done_elsewhere", "Another window published this, and shows the result. Check whether the registry has this version before you publish it again."],
  ] as const) {
    refuses = refusal(reason, "The home's own words.");
    await press();
    await press();
    assert.ok(made.textContent.includes(says), reason);
  }

  // Where there is no key, the way to one stands under the versions, as an address to press, whichever press met it.
  const missing = refusal("registry_credential_missing", "The home's own words.");
  const keyless = async () => {
    await turns();
    assert.deepEqual([note(), made.textContent.includes("Publishing needs a publishing key. For registry.cyfr.run, make one at cyfr.run/account/publishing; for another registry, make it there.")], ["", true]);
    kernel.hosted.length = 0;
    made.button("cyfr.run/account/publishing").click();
    assert.deepEqual(kernel.hosted, [["open_link", "https://cyfr.run/account/publishing"]]);
  };
  refuses = missing;
  await press();
  await press();
  await keyless();
  const fresh = await ground({ "entry.inspect": ({ release: looks }: Json) => (looks ? missing : { entry: { entry: "r:alice.weather", versions: [{ version: "1.0.0", digest: stored, origin: "built", stored_at: 1 }] } }) });
  const none = await shown(entry(fresh.ground, "r:alice.weather"));
  none.button("Publish this").click();
  await turns();
  assert.deepEqual([none.classed("asks").length, none.button("cyfr.run/account/publishing").textContent], [0, "cyfr.run/account/publishing"]);
});

test("before a scroll is published its page says that every file in it can be read", async () => {
  const { ground: on } = await ground({
    "entry.inspect": ({ release: looks, entry: named }: Json) => (looks ? { release: { entry: named, registry: "https://registry.cyfr.run", digest: fixtureDigest(1), to_sign: false } } : { entry: { entry: "s:alice.pack", active: "1.0.0", versions: [{ version: "1.0.0", digest: fixtureDigest(1), origin: "built", stored_at: 1 }] } }),
  });
  const made = await shown(entry(on, "s:alice.pack"));
  made.button("Publish this").click();
  await settle();
  const says = made.classed("asks")[0]?.textContent ?? "";
  assert.ok(says.includes("the rest of its manifest, and every file in it.") && !says.includes("source"), says);
});

test("whoever's key a registry refuses is told that what is public needs none", async () => {
  const { ground: on } = await ground({ ...chosen([], [], ["https://registry.cyfr.run"]), "registry.search": refusal("registry_refused", "The home's own words.") });
  assert.ok((await shown(entries(on))).textContent.includes("The registry refused the credential chosen for it. Choose another in Settings → Registries, or none, which is enough for public entries."));
});

test("every reason a registry is refused for is told with what to do, and in the home's words where no catalog file has it", async () => {
  for (const [reason, says] of Object.entries(REFUSED)) {
    // What happened, and then what to do.
    assert.ok(/[.] .+[.]$/.test(says), reason);
    const { ground: on } = await ground({ "entry.pull": refusal(reason, "The home's own words.") });
    const made = await shown(entries(on));
    await fill(made, "Get an entry from a registry", { Entry: "r:alice.weather" });
    assert.ok(form(made, "Get an entry from a registry").textContent.includes(says), reason);
    assert.equal(made.textContent.includes("The home's own words."), false, reason);
  }
  // Some addresses are never reached, whoever allows what: no one is said to.
  assert.equal(/can allow|private/.test(REFUSED.registry_address_refused), false);
  const { ground: on } = await ground({ "entry.pull": refusal("disk_full", "The disk is full.") });
  const made = await shown(entries(on));
  await fill(made, "Get an entry from a registry", { Entry: "r:alice.weather" });
  assert.ok(made.textContent.includes("The disk is full."));
});

/** A person's files with one shared thread, whose other people are `seated`; `held` are the files, by their paths, and what is written becomes one. */
async function sharing(held: Record<string, number>, seated: string[] = [OTHER_PERSON]) {
  const isIn = (folder: string) => (path: string) => path.startsWith(folder);
  const list = ({ folder, after = "" }: Json) => {
    const names = [...new Set(Object.keys(held).filter(isIn(folder)).map((path) => path.slice(folder.length).replace(/\/.*/, "/")))].sort().filter((name) => name > after);
    const files = names.slice(0, 200).map((name) => (name.endsWith("/") ? { folder: name.slice(0, -1) } : { file: { name, revision: 1, size: held[folder + name], written_at: 1 } }));
    return { files: { files, ...(names.length > 200 && { next: names[199] }) } };
  };
  return ground({
    "shared_thread.list": { threads: { more: false, threads: [{ thread: SHARED, kind: seated.length === 1 ? "pair" : "group", title: "Plans", archived: false, others: seated, seated: seated.length + 1 }] } },
    "shared_thread.people": () => ({ people: { more: false, people: [ME, ...seated] } }),
    "file.offers": { offers: { offers: [] } },
    "file.offer": { offered: { offer: fixtureId("ofr", 1), expires_at: 1 } },
    "file.list": list,
    "file.read": { piece: { revision: 1, size: 3, content: { text: "old" } } },
    "file.write": ({ path, behind = 0 }: Json) => (path in held && behind === 0 ? { changed: { revision: 4 } } : ((held[path] = 1), { written: { revision: 1 } })),
  });
}
const OFFER = "Offer files to someone";
const labels = (of: Page | undefined) => of?.tagged("option").map((option) => option.textContent).slice(1);
const picks = async (from: Page, of: string) => {
  from.value = of;
  from.dispatch("change");
  await turns();
};

test("files are offered by choosing them of those that are there, several at once and whatever is in a name, and the only other person is filled in", async () => {
  const shot = "Screenshot from 2027-01-01 05-22-36, 2.png";
  const { ground: on, kernel } = await sharing({ [`data/${shot}`]: 1, "data/notes.md": 1, "data/a/deep/one.txt": 1, "data/b/two.txt": 1 });
  const made = await shown(files(on));
  await picks(made.tagged("select")[0] as Page, SHARED);
  const open = form(made, OFFER);
  assert.equal(kernel.asked("file.list").length, 1, "what there is to choose is read once somebody offers");
  open.open = true;
  await turns();
  const [to, paths] = open.tagged("select") as [Page, Page];
  assert.equal(to.value, OTHER_PERSON);
  assert.deepEqual(labels(paths), [shot, "notes.md", "b/two.txt", "a/deep/one.txt"], "the nearest first, by what they are called");
  assert.ok(open.tagged("input").every((field) => field.getAttribute("type") === "search"), "nobody types a path");
  open.button(OFFER).click();
  await turns();
  assert.match(open.classed("trouble")[0]?.textContent ?? "", /^Files is missing/);
  for (const path of [`data/${shot}`, "data/a/deep/one.txt", "data/notes.md"]) await picks(paths, path);
  open.button("notes.md ×").click();
  open.button(OFFER).click();
  await turns();
  assert.deepEqual(kernel.asked("file.offer"), [{ thread: SHARED, to: OTHER_PERSON, files: [`data/${shot}`, "data/a/deep/one.txt"] }]);
  assert.deepEqual([to.value, open.classed("chosen")[0]?.hidden], [OTHER_PERSON, true], "and once it is sent, for the next");
});

test("whoever is filled in stands there only while there is nobody else, and whoever was chosen stays", async () => {
  const seated = [OTHER_PERSON];
  await sharing({});
  const whom = new Choices("Nobody else.", { ofPeople: true, takesOnly: true });
  const one = picker("To", whom);
  const select = (one.element as unknown as Page).tagged("select")[0] as Page;
  const reads = () => whom.again(async () => seated.map((person): Choice => [person, person]));
  await reads();
  assert.equal(select.value, OTHER_PERSON);
  seated.push("another");
  await reads();
  assert.equal(select.value, "", "its person says to whom");
  select.value = OTHER_PERSON;
  select.dispatch("change");
  seated.pop();
  await reads();
  seated.push("another");
  await reads();
  assert.equal(select.value, OTHER_PERSON);
});

test("there are only so many files to choose from, which is said, and a folder of its own has its own", async () => {
  const many = Object.fromEntries(Array.from({ length: 1_300 }, (_, nth) => [`data/f${String(nth).padStart(4, "0")}`, 1]));
  const { ground: on, kernel } = await sharing({ ...many, "data/z/last.txt": 1 });
  const says = async (at?: string) => {
    const made = await shown(files(on, at));
    await picks(made.tagged("select")[0] as Page, SHARED);
    const open = form(made, OFFER);
    open.open = true;
    await turns(30);
    return [labels(open.tagged("select")[1])?.length, open.textContent.includes("There are more files than are listed here.")];
  };
  assert.deepEqual(await says(), [1_000, true]);
  assert.equal(kernel.asked("file.list").length, 6, "the page's own, and five of 200");
  assert.deepEqual(await says("data/z/"), [1, false]);
  // One that was just put there is among them, wherever it stands in that order.
  const puts = { files: [{ name: "zz.jpg", media: "", size: 3, bytes: new ArrayBuffer(3) }], thread: SHARED };
  const made = await shown(files(on, undefined, puts));
  await turns(40);
  assert.deepEqual(form(made, OFFER).classed("chosen")[0]?.tagged("button").map(({ textContent }) => textContent), ["zz.jpg ×"]);
});

test("a picture too large for a message goes to Files at a press, and is ready there to be offered to the thread it was for", async () => {
  const large = (name: string, size = 344_065) => ({ name, media: "image/jpeg", size, bytes: new ArrayBuffer(size) });
  const held: Record<string, number> = {};
  const { ground: on, kernel, gone } = await sharing(held);
  const thread = await shown(threadView(on, { known() {}, changed() {}, update }, SHARED));
  const attaches = async (...picked: PickedFile[]) => {
    kernel.picked = picked;
    thread.button("Attach files").click();
    await turns();
  };
  await attaches(large("IMG 1.jpg"), large("small.jpg", 3));
  assert.equal(threadTrouble(thread), "“IMG 1.jpg” is over 344.1 kB, the limit for a message.");
  assert.ok(thread.button("Take small.jpg off"), "what fits is attached");
  thread.button("Put it in Files and offer it here").click();
  const place = gone.at(-1) as Extract<Place, { page: "files" }>;
  assert.deepEqual([place.page, place.puts?.thread, place.puts?.files.map(({ name }) => name)], ["files", SHARED, ["IMG 1.jpg"]]);
  const made = await shown(files(on, place.path, place.puts));
  await turns(20);
  const open = form(made, OFFER);
  assert.deepEqual([held["data/IMG 1.jpg"], open.open, open.hidden, (made.tagged("select")[0] as Page).value], [1, true, false, SHARED]);
  assert.equal(made.classed("feedback")[0]?.textContent, "“IMG 1.jpg” is in Files. Offer it under Offered files.");
  assert.deepEqual([(open.tagged("select")[0] as Page).value, open.classed("chosen")[0]?.tagged("button").map(({ textContent }) => textContent)], [OTHER_PERSON, ["IMG 1.jpg ×"]]);
  open.button(OFFER).click();
  await turns();
  assert.deepEqual(kernel.asked("file.offer"), [{ thread: SHARED, to: OTHER_PERSON, files: ["data/IMG 1.jpg"] }]);
  // Two are one press as well, and where one is there already its person is asked: nothing is written over, and it is not chosen meanwhile.
  await attaches(large("IMG 1.jpg"), large("IMG 2.jpg"));
  assert.equal(threadTrouble(thread), "2 files are over 344.1 kB, the limit for a message.");
  thread.button("Put them in Files and offer them here").click();
  const { puts } = gone.at(-1) as typeof place;
  const again = await shown(files(on, undefined, puts));
  await turns(20);
  assert.deepEqual(form(again, OFFER).classed("chosen")[0]?.tagged("button").map(({ textContent }) => textContent), ["IMG 2.jpg ×"]);
  assert.match(again.textContent, /There’s already one here/);
  // A thread of one's own has nobody to offer it to.
  const own = await shown(threadView(on, { known() {}, changed() {}, update }, THREAD));
  kernel.picked = [large("IMG 3.jpg")];
  own.button("Attach files").click();
  await turns();
  own.button("Put it in Files").click();
  assert.equal((gone.at(-1) as typeof place).puts?.thread, undefined);
  const alone = await shown(files(on, undefined, (gone.at(-1) as typeof place).puts));
  await turns(20);
  assert.equal(alone.classed("feedback")[0]?.textContent, "“IMG 3.jpg” is in Files.");
});

test("offering files is acknowledged in the quiet status area", async () => {
  const { ground: on, kernel } = await ground({
    "file.offer": { offered: { offer: "ofr_1", expires_at: 1 } },
    "file.offers": { offers: { offers: [] } },
    "shared_thread.list": { threads: { more: false, threads: [{ thread: SHARED.replace("8798", "8799"), title: "Garden", archived: false, others: [], seated: 1 }, { thread: SHARED, kind: "pair", title: "Plans", archived: false, others: [OTHER_PERSON], seated: 2 }, { thread: "sth_2", title: "Attic", archived: true, others: [], seated: 1 }] } },
  });
  const offered = await shown(files(on));
  const thread = offered.tagged("select")[0] as Page;
  assert.equal(form(offered, "Offer files to someone").hidden, true);
  thread.value = SHARED;
  thread.dispatch("change");
  for (let turn = 0; turn < 5; turn++) await settle();
  const to = form(offered, "Offer files to someone").tagged("select")[0] as Page;
  // Everyone who sits there but the person themself, by what they are called and never by an id.
  assert.deepEqual([thread, to].map((of) => of.tagged("option").map((option) => option.textContent)), [["Choose one", "Group with nobody else: “Garden”", "With @bob alone: “Plans”"], ["Choose one", "@bob"]]);
  await fill(offered, "Offer files to someone", { To: OTHER_PERSON, Files: "data/notes.md" });
  assert.deepEqual(kernel.asked("file.offer"), [{ thread: SHARED, to: OTHER_PERSON, files: ["data/notes.md"] }]);
  const feedback = offered.classed("feedback")[0];
  assert.deepEqual([feedback?.getAttribute("role"), feedback?.textContent], ["status", "Offered."]);
  assert.ok(offered.classed("trouble").every((alert) => alert.textContent === ""));
});

test("the appearance is chosen from a picture of each theme, drawn in that theme, and from one for each way to walk a thread", async () => {
  const written: Json[] = [];
  const { ground: on, kernel } = await ground({
    "file.read": refusal("file_not_found", "There is no such file.", "not_found"),
    "file.write": ({ content }: Json) => (written.push(JSON.parse(content.text)), { written: { revision: written.length, size: 1 } }),
  });
  const view = settings(on, "appearance");
  const made = await shown(view);
  const looks = made.classed("look");
  assert.deepEqual(made.classed("look-sample").map((sample) => sample.getAttribute("data-theme")), THEMES.map(({ id }) => id));
  assert.deepEqual(looks.map((look) => look.classed("look-name")[0]?.textContent), [...THEMES.map(({ name }) => name), ...LENSES.map(({ name, kind }) => `${name} (${kind})`)]);
  // What one shows of a theme is a picture of it: its name and what it is are what is read out.
  assert.ok(made.classed("look-sample").every((sample) => sample.getAttribute("aria-hidden") === "true" && sample.tagged("button").length === 0));
  const pressed = () => looks.filter((look) => look.getAttribute("aria-pressed") === "true").map((look) => look.classed("look-name")[0]?.textContent);
  const kept = made.classed("look-kept")[0] as Page;
  assert.deepEqual([pressed(), kept.textContent], [["CYFR Classic", "Studio (2D)"], ""]);
  // One athanor and no roles, here as anywhere: in what is read, and in what is only said aloud.
  for (const words of [made.textContent, ...made.all.flatMap((part) => ["title", "aria-label"].flatMap((name) => part.getAttribute(name) ?? []))]) assert.doesNotMatch(words, /switch|workspace|role|owner|member/i);

  looks[3]?.click();
  assert.deepEqual([pressed(), (document.documentElement as unknown as Page).getAttribute("data-theme")], [["Grand Line", "Studio (2D)"], "grand-line"]);
  await shown(view);
  assert.equal(kept.textContent, "Saved to this CYFR");
  looks[7]?.click();
  await shown(view);
  assert.deepEqual([pressed(), written], [["Grand Line", "Voxel World (3D)"], [{ version: 1, theme: "grand-line", lens: "studio" }, { version: 1, theme: "grand-line", lens: "voxel" }]]);
  assert.ok(kernel.asked("file.write").every(({ path }) => path === APPEARANCE_PATH));

  on.appearance.reach(false);
  looks[5]?.click();
  assert.match(kept.textContent, /^This CYFR can’t be reached\. Your choice is saved once it is back\./);
  assert.deepEqual(pressed(), ["Citadel Dusk", "Voxel World (3D)"]);
  // A page that is looked at no more hears of nothing.
  view.end?.();
  on.appearance.setTheme("light");
  assert.deepEqual(pressed(), ["Citadel Dusk", "Voxel World (3D)"]);
});

test("a message of files alone is said by their names, and none of those ends the sentence", () => {
  const files = [ENDS, "cat.png"].map((name) => ({ name, media_type: "image/png", size: 2 }));
  assert.equal(spokenText({ body: "", attachments: files }), `Attached ${SAID}, “cat.png”.`);
  assert.equal(spokenText({ body: "Look.", attachments: files }), "Look.");
  assert.equal(spokenText({ body: "" }), "");
});

function feedAt(revision: number, label: string) {
  return {feed:STD, name:"weather",revision,state:"active",label,entry:"r:local.http:2.0.4",function:"api#fetch",every_minutes:15,last:{at:2_000,run:RUN,came_to:"failed"}};
}

test("a list of feeds that comes once the page is left reads nothing more for it", async () => {
  const {ground:on,kernel} = await ground({"feed.list":{feeds:{feeds:[feedAt(7,"Oslo")]}}});
  const view = automation(on);
  const made = await shown(view);
  assert.ok(kernel.reading.has("feed.values"));
  let answers: (list: Json) => void = () => {};
  const late = new Promise<Json>((resolve) => void (answers = resolve));
  const before = kernel.asked("feed.list").length;
  kernel.answers["feed.list"] = () => late;
  made.button("Refresh").click();
  await settle();
  assert.ok(kernel.asked("feed.list").length > before);
  view.end!();
  assert.ok(!kernel.reading.has("feed.values"));
  answers({feeds:{feeds:[feedAt(8,"London")]}});
  for(let turn=0;turn<5;turn++) await turns();
  assert.equal(kernel.reading.has("feed.values"), false,"feed.values was opened again after end");
});

/** What the feeds returned, as the page shows it. */
const returned = (made: Page) => made.classed("feed-values")[0]?.textContent ?? "";
const snow = { feed: STD, name: "weather", label: "Oslo", revision: 1, at: 1_000, result: { value: "Snow" } };
const passes = async () => {
  for (let turn = 0; turn < 5; turn++) await turns();
};

test("a result is shown once the list of feeds says that it is kept, whichever of the two comes first", async () => {
  for (const [kept_at, says] of [[1_000, /Snow/], [undefined, /^$/]] as const) {
    let answers: (list: Json) => void = () => {};
    const late = new Promise<Json>((resolve) => void (answers = resolve));
    const { ground: on, kernel } = await ground({ "feed.list": () => late });
    const made = await shown(automation(on));
    kernel.says("feed.values", snow, 1);
    assert.equal(returned(made), "");
    answers({ feeds: { feeds: [{ ...feedAt(8, "London"), ...(kept_at ? { kept_at } : {}) }] } });
    await passes();
    assert.match(returned(made), says);
  }
});

test("a result of the feed as it was, which comes after the list says otherwise, is not shown, and the list is read once more for it", async () => {
  const { ground: on, kernel } = await ground({ "feed.list": { feeds: { feeds: [feedAt(8, "London")] } } });
  const made = await shown(automation(on));
  assert.match(rowOf(made, "London").textContent, /Nothing from it yet/);
  const before = kernel.asked("feed.list").length;
  kernel.says("feed.values", snow, 1);
  await passes();
  assert.equal(returned(made), "");
  assert.equal(kernel.asked("feed.list").length, before + 1);
});

test("of many results that the list does not speak of yet, it is read again once, and what stood there stays until then", async () => {
  const names = ["fog", "rain", "weather"];
  const feeds = names.map((name, nth) => ({ ...feedAt(7, name), name, feed: fixtureId("std", nth + 2), kept_at: 1_000 }));
  const { ground: on, kernel } = await ground({ "feed.list": () => ({ feeds: { feeds: feeds.map((one) => ({ ...one })) } }) });
  const made = await shown(automation(on));
  const says = (at: number) => names.forEach((name, nth) => kernel.says("feed.values", { ...snow, name, label: name, at, result: { value: `${name} ${at}` } }, at + nth));
  says(1_000);
  const values = () => (made.classed("feed-values")[0] as Page).tagged("code").map(({ textContent }) => textContent);
  const at = (when: number) => names.map((name) => `"${name} ${when}"`);
  assert.deepEqual(values(), at(1_000));
  const before = kernel.asked("feed.list").length;
  for (const one of feeds) one.kept_at = 2_000;
  says(2_000);
  assert.deepEqual(values(), at(1_000));
  await passes();
  assert.deepEqual(values(), at(2_000));
  // The first of them has the list read, and it is read once more for those that came meanwhile.
  assert.ok(kernel.asked("feed.list").length <= before + 2);
});

test("a result of a feed beyond the first page of the list comes with More, and goes with the feed", async () => {
  const list = Array.from({ length: 50 }, (_, i) => ({ ...feedAt(i + 1, `Count ${i}`), name: `a${String(i).padStart(2, "0")}`, feed: fixtureId("std", i + 2) }));
  const weather = { ...feedAt(80, "Oslo"), kept_at: 1_000, state: "paused" };
  const wind = { ...feedAt(81, "Wind"), feed: fixtureId("std", 88), name: "wind" };
  let isGone = false;
  const { ground: on, kernel } = await ground({
    "feed.list": ({ after }: Json) => ({ feeds: after ? { feeds: isGone ? [wind] : [weather, wind] } : { feeds: list, next: "a49" } }),
    "feed.delete": () => ((isGone = true), { deleted: { name: "weather" } }),
  });
  const made = await shown(automation(on));
  kernel.says("feed.values", snow, 1);
  await passes();
  assert.equal(returned(made), "");
  made.classed("more").find((one) => one.textContent === "More" && !one.hidden)?.click();
  await passes();
  assert.match(returned(made), /Snow/);
  // Read again, the list goes as far as it was shown.
  made.button("Refresh").click();
  kernel.says("feed.values", snow, 1);
  await passes();
  assert.match(returned(made), /Snow/);
  await twice(rowOf(made, "Oslo"), "End this feed");
  await passes();
  assert.deepEqual(kernel.asked("feed.delete"), [{ name: "weather", seen: 80 }]);
  assert.equal(returned(made), "");
  assert.ok(rowOf(made, "Wind"));
});

test("Try again reads the list with the results: what a feed returned that was deleted meanwhile goes, and the list that cannot be read shows none", async () => {
  for (const [list, says] of [[{ feeds: { feeds: [] } }, ""], [refusal("busy", "Not now.", "unavailable"), ""], [{ feeds: { feeds: [{ ...feedAt(7, "Oslo"), kept_at: 1_000 }] } }, "Snow"]] as const) {
    const { ground: on, kernel } = await ground({ "feed.list": { feeds: { feeds: [{ ...feedAt(7, "Oslo"), kept_at: 1_000 }] } } });
    const view = automation(on);
    const made = await shown(view);
    kernel.says("feed.values", snow, 1);
    kernel.stops("feed.values", "ended");
    const notice = made.all.find((part) => part.getAttribute("role") === "status" && part.tagged("button").some((button) => button.textContent === "Try again")) as Page;
    assert.match(notice.textContent, /stopped sending/);
    assert.match(returned(made), /Snow/);
    kernel.answers["feed.list"] = list;
    notice.button("Try again").click();
    await passes();
    assert.ok(kernel.reading.has("feed.values"));
    assert.equal(returned(made).includes("Snow"), says !== "");
    view.end?.();
  }
});

test("a list of feeds that is overtaken by a newer one holds nothing back: a result that the newer one does not speak of has it read again", async () => {
  let at = 1_000;
  const list = () => ({ feeds: { feeds: [{ ...feedAt(7, "Oslo"), kept_at: at }] } });
  const { ground: on, kernel } = await ground({ "feed.list": list });
  const view = automation(on);
  const made = await shown(view);
  let answers: (list: Json) => void = () => {};
  const late = new Promise<Json>((resolve) => void (answers = resolve));
  const old = list();
  kernel.answers["feed.list"] = () => late;
  made.button("Refresh").click();
  await passes();
  kernel.answers["feed.list"] = list;
  made.button("Refresh").click();
  await passes();
  kernel.says("feed.values", snow, 1);
  assert.match(returned(made), /Snow/);
  at = 2_000;
  kernel.says("feed.values", { ...snow, at, revision: 2, result: { value: "Rain" } }, 2);
  await passes();
  assert.match(returned(made), /Rain/);
  answers(old);
  await passes();
  assert.match(returned(made), /Rain/);
  view.end?.();
});
