// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The kernel's own forms in the desktop app: every call goes by the host,
// which lets each form make those of its row in the vectors' table and no
// other, so a form that calls anything beside its row, or a row that has
// what its form never calls, fails here.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { native } from "../../shared/src/native.ts";
import { fixtureId } from "../../test/fixture-names.ts";
import { FILLED } from "../src/confirm.ts";
import { GUARD_MS } from "../src/guard.ts";
import { type FakeElement, type Json, until } from "./fakes.ts";
import { ANSWERS, HELD } from "./held.ts";
import { reads } from "./stub-roster.ts";
import { alice, settle, surfaced, vectors } from "./surfaced.ts";

const ACCOUNTS = "accounts.example";
const { intake } = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/teller_intake.json", import.meta.url), "utf8"));
const KEY = "sk-typed-by-a-person";
const refused = (reason: string, message = "No.") => ({ refusal: { class: "conflict", reason, message, stage: "handler" } });

/** What a home there is one of everything in answers. */
const ANSWER: Record<string, (args: Json) => Json> = {
  "vault.intake": () => ({ intake: { home: "abcdefghijklmnop", athanor: fixtureId("ath", 1), ...intake } }),
  "vault.providers": () => ({ providers: { providers: [{ provider: "github.com" }], more: false } }),
  "registry.inspect": (args) => reads("registry.inspect", args)!,
  "shared_thread.everyone": (args) => reads("shared_thread.everyone", args)!,
  "shared_thread.list": () => ({ threads: { more: false, threads: [] } }),
  "athanor.get": (args) => reads("athanor.get", args)!,
  "system.answers": ({ after }) => ({ answers: after ? { answers: ANSWERS.slice(1), more: false } : { answers: [ANSWERS[0]], more: true } }),
  "invitation.create": () => ({ invited: { code: "K7Q2M", expires_at: Date.now() + 7 * 86_400_000 } }),
};
const CREDENTIAL = { entry: fixtureId("ent", 1), name: "OpenAI", kind: "api_key", hosts: ["api.openai.com"], state: "live", shareable: "now", disclosable: false, revision: 1 };
const LISTS = (args: Json) => (args.entry ? { entry: { entry: { ...CREDENTIAL, destination: { hosts: ["api.openai.com"], scheme: "https", port: 443, methods: ["POST"], paths: [] }, placement: "authorization: Bearer {}" } } } : { entries: { more: false, entries: [CREDENTIAL, { ...CREDENTIAL, entry: fixtureId("ent", 2), name: "Bot", kind: "chat", shareable: undefined }] } });

/** A form that is open over a home that answers all it reads, unless `answers` says otherwise. */
async function opened(form: string, { more = {}, answers = {}, home = alice }: { more?: Json; answers?: Record<string, (args: Json) => Json | undefined>; home?: typeof alice } = {}) {
  const calls: Json[] = [];
  let silent = false;
  const surface = surfaced((said) => {
    if (said.t !== "call") return;
    calls.push(said);
    const came = answers[said.op] ? answers[said.op]!(said.args) : { ok: ANSWER[said.op]?.(said.args) ?? HELD[said.op] ?? { done: {} } };
    if (came && !silent) queueMicrotask(() => surface.says({ t: "ret", token: said.token, id: said.id, ...came }));
  });
  const token = surface.shows({ t: "page", page: { page: "form", form, accounts: ACCOUNTS, ...more } }, home);
  await settle();
  // What was drawn once its home had answered waits anew.
  surface.wait(GUARD_MS);
  const fields = (tag: string) => surface.form().querySelectorAll(tag);
  /** Chooses `value` in the first list that offers it. */
  const choose = async (value: string) => {
    const list = fields("select").find((made) => made.querySelectorAll("option").some((option) => option.getAttribute("value") === value)) as FakeElement;
    list.value = value;
    list.dispatch("change");
    await settle();
    // Other fields stand there now, and all waits anew.
    surface.wait(GUARD_MS);
  };
  /** Types into the fields that ask for something, each by what it is called. */
  const types = (typed: Record<string, string>) => {
    for (const [label, text] of Object.entries(typed)) {
      const field = fields("label").find((made) => made.textContent.startsWith(label))!.querySelectorAll("input, textarea")[0] as FakeElement;
      field.value = text;
      field.dispatch("input");
    }
  };
  const press = async (label: string) => {
    surface.button(label).click();
    await settle();
    surface.wait(GUARD_MS);
  };
  /** What stands beside the keys of the form. */
  const status = () => surface.form().all.find((made) => made.getAttribute("class") === "status")?.textContent;
  return { ...surface, token, calls, fields, choose, types, press, status, silence: () => void (silent = true) };
}
/** The home as the app reaches it by its private link. */
const LINKED = { ...alice, origin: "http://h-hm66mhqsq43xng7g77b4uinxcp.localhost:4000" };
const listing = { "vault.list": (args: Json) => ({ ok: LISTS(args) }) };

/** The private link of a home, as its directory's page hands it out. */
const PLAIN = "https://cyfr.run/open#1/4000/tcAA/key";
/** How one's own link gets to one's other computer. */
const TO_YOURSELF = "Send it to yourself, in a message or an email, and open it on the other computer. It lets nobody in without your passkey.";
const BOB = `per_${"b0".repeat(32)}`;
const UNTIL = new Date(new Date().getFullYear() + 1, 0, 7, 14, 32).getTime();
/** A home that is reached by its private link, where the door for a new computer opens and closes. */
const DOORS: Record<string, (args: Json) => Json> = {
  "settings.ways": () => ({ ok: { ways: { app: true } } }),
  "door.list": () => ({ ok: { people: { people: [{ account: BOB, name: "bob", admitted: true, administrator: false, person: fixtureId("usr", 2), revision: 1, state: "live", bytes: 0, erasable: false }, { account: `per_${"c0".repeat(32)}`, admitted: false, administrator: false, person: fixtureId("usr", 3), revision: 1, state: "live", bytes: 0, erasable: false }], more: false } } }),
  "pairing.expect": ({ open }) => ({ ok: open ? { expected: { links: { app: PLAIN }, expires_at: UNTIL } } : { called_off: {} } }),
  "door.expect": ({ open, account }) => ({ ok: open ? { expected: { account, links: { app: PLAIN }, expires_at: UNTIL } } : { called_off: { account } } }),
};

const [CAROL, DAN, ERIN, EVE] = ["ca", "da", "e1", "e0"].map((of) => `per_${of.repeat(32)}`) as [string, string, string, string];
/** A home with people who were removed, each with another thing left of what they had, and an account that never came in and is blocked. */
const OUT: Record<string, (args: Json) => Json> = {
  ...DOORS,
  "door.list": ({ show }) => {
    const gone = (account: string, name: string, state: string, revision: number) => ({ account, name, admitted: false, administrator: false, person: fixtureId("usr", revision), revision, state, bytes: 0, erasable: false });
    const here = { ...gone(BOB, "bob", "live", 1), admitted: true };
    return { ok: show === "rules" ? { rules: { rules: [{ account: BOB, person: fixtureId("usr", 1), rule: "allow" }, { account: CAROL, person: fixtureId("usr", 7), rule: "deny" }, { account: EVE, rule: "deny" }], more: false } } : { people: { people: [here, gone(CAROL, "carol", "archived", 7), gone(DAN, "dan", "erased", 9), gone(ERIN, "erin", "purging", 4)], more: false } } };
  },
  "door.allow": ({ account }) => ({ ok: { allowed: { account } } }),
};

/** What a script's token came to, which is shown once. */
const TOKEN = { op: "channel.create", args: { label: "My script" }, title: "My script", ok: { created: { channel: "std_1", token: "a-token" } } };

/** Every way there is through each form, which between them make every call it has. */
const WAYS: Record<string, () => Promise<Json[]>> = {
  async secret() {
    const key = await opened("secret");
    key.types({ Name: "OpenAI", "API key": KEY, Hosts: "api.openai.com" });
    await key.press("Continue");
    await until(() => key.calls.length === 2);
    const account = await opened("secret");
    await account.choose("oauth");
    account.types({ Name: "GitHub", Hosts: "api.github.com" });
    await account.press("Continue");
    const registry = await opened("secret");
    await registry.choose("registry");
    const again = await opened("secret", { more: { entry: CREDENTIAL.entry }, answers: listing });
    assert.match(again.form().textContent, /Replace “OpenAI”/);
    const linked = await opened("secret", { home: LINKED });
    return [key, account, registry, again, linked].flatMap(({ calls }) => calls);
  },
  async pair() {
    const own = await opened("pair", { answers: listing });
    await own.choose("external");
    own.types({ Name: "My script" });
    await own.press("Continue");
    const bot = await opened("pair", { answers: listing });
    await bot.press("Continue");
    const linked = await opened("pair", { home: LINKED, more: { done: TOKEN } });
    return [own, bot, linked].flatMap(({ calls }) => calls);
  },
  async share() {
    const shared = await opened("share", { answers: listing });
    await shared.choose(CREDENTIAL.entry);
    await shared.choose("everyone");
    await shared.press("Continue");
    return shared.calls;
  },
  async security() {
    const first = await opened("security");
    const rows = first.form().all.filter((made) => made.getAttribute("class") === "row").length;
    await first.press("Invite someone");
    first.types({ "Who it is for": "Sam" });
    await first.press("Continue");
    const linked = await opened("security", { home: LINKED });
    await linked.press("Invite someone");
    // The door for a new computer: one's own, and somebody else's, each opened and closed again.
    const own = await opened("security", { answers: DOORS });
    await own.press("Add another computer");
    await own.press("Get a link");
    await own.press("Cancel the link");
    const theirs = await opened("security", { answers: DOORS });
    await theirs.press("Let someone add a computer");
    await theirs.choose(BOB);
    await theirs.press("Get a link");
    await theirs.press("Cancel the link");
    const again = await opened("security", { answers: OUT });
    await again.press("Allow someone again");
    await again.choose(CAROL);
    await again.press("Allow again");
    const calls = [...first.calls, ...linked.calls, ...own.calls, ...theirs.calls, ...again.calls];
    for (let row = 0; row < rows; row++) {
      for (let nth = 0; nth < 2; nth++) {
        const page = await opened("security");
        page.form().all.filter((made) => made.getAttribute("class") === "row")[row]?.querySelectorAll("button")[nth]?.click();
        await settle();
        calls.push(...page.calls);
      }
    }
    return calls;
  },
};

test("what goes with a card that is cancelled is the same on both hosts: every change of a form that is filled in, and none of the Security page's", () => {
  const changes = (is: boolean) => vectors.forms.filter(({ form }: Json) => (form !== "security") === is).flatMap(({ operations }: Json) => operations).filter((op: string) => FILLED.has(op));
  assert.deepEqual([[...new Set(changes(true))].sort(), changes(false)], [[...FILLED].sort(), []]);
});

test("a form that asks many things at once reads them all of a host that takes each in a task of its own", async () => {
  const page = globalThis as { __TAURI_INTERNALS__?: unknown };
  const taken: number[] = [];
  let runs = 0;
  let form: Awaited<ReturnType<typeof surfaced>>;
  // What is run later is there first, and a number that comes after a higher one is refused.
  const invoke = async (_command: string, { message }: { message: string }) => {
    await new Promise((resolve) => setTimeout(resolve, runs++ % 2 === 0 ? 3 : 0));
    const { t, token, id, op, args } = JSON.parse(message);
    if (t !== "call") return;
    const came = id > Math.max(0, ...taken) ? { ok: ANSWER[op]?.(args) ?? HELD[op] ?? { done: {} } } : refused("number_reused");
    taken.push(id);
    form.says({ t: "ret", token, id, ...came });
  };
  page.__TAURI_INTERNALS__ = { invoke };
  const host = native()!;
  delete page.__TAURI_INTERNALS__;
  form = surfaced((said) => void host.invoke("system_call", { message: JSON.stringify(said) }));
  form.shows({ t: "page", page: { page: "form", form: "security", accounts: ACCOUNTS } });
  await until(() => /Sign out of this app/.test(form.form().textContent));
  assert.deepEqual([taken.length > 9, taken], [true, [...taken].sort((one, other) => one - other)]);
  assert.doesNotMatch(form.form().textContent, /couldn’t be read/);
});

for (const { form, operations } of vectors.forms as { form: string; operations: string[] }[]) {
  test(`the form ${form} makes every call of its row, and none beside`, async () => {
    const calls = await WAYS[form]!();
    assert.deepEqual([...new Set(calls.map(({ op }) => op))].sort(), operations);
  });
}

test("the door for a new computer is opened from Security where a private link is on: for one's own, and by an administrator for somebody else's, with the link, until when, and the way to close it", async () => {
  const words = (surface: Awaited<ReturnType<typeof opened>>) => surface.form().querySelectorAll("h2, p").filter((made) => !made.hidden && made.textContent !== "").map((made) => made.textContent);
  const at = new Date(UNTIL).toLocaleTimeString(undefined, { timeStyle: "short" });

  const own = await opened("security", { answers: DOORS });
  await own.press("Add another computer");
  // Nothing is opened before its person says so.
  assert.deepEqual([own.calls.filter(({ op }) => op === "pairing.expect"), words(own).slice(0, 2)], [[], ["Add another computer", "You get a link to open on the new computer. For ten minutes, one new computer of yours can ask to be let in with it. You confirm there with your passkey."]]);
  await own.press("Get a link");
  assert.deepEqual(own.calls.filter(({ op }) => op === "pairing.expect").map(({ args }) => args), [{ open: true }]);
  assert.deepEqual(words(own), ["Open this link on the new computer", "It opens in the CYFR app, or says where to get the app.", PLAIN, TO_YOURSELF, `One new computer of yours can ask to be let in with this link until ${at}.`]);
  assert.deepEqual(own.form().querySelectorAll("button").map((made) => made.textContent), ["Cancel the link", "Close", "Copy"]);
  await own.press("Cancel the link");
  assert.deepEqual([own.calls.filter(({ op }) => op === "pairing.expect").map(({ args }) => args), words(own)], [[{ open: true }, { open: false }], ["Cancelled", "The link for adding your computer was cancelled. If a computer already asked, it’s still waiting to be let in."]]);

  const theirs = await opened("security", { answers: DOORS });
  await theirs.press("Let someone add a computer");
  assert.deepEqual(words(theirs).slice(0, 2), ["Let someone add a computer", "For a member with a new computer and no other device to add it from. You get a link to send them. For ten minutes, one new computer of theirs can ask to be let in with it. The link alone lets nobody in: they confirm with their own passkey. While it works, their Security page shows that an administrator made it."]);
  // Whoever is let in is offered, by the name and the end of the account that every page says them by, and nobody else.
  assert.deepEqual(theirs.fields("option").map((made) => made.textContent), ["Choose one", "@bob (…b0b0b0b0)"]);
  await theirs.choose(BOB);
  await theirs.press("Get a link");
  assert.deepEqual(theirs.calls.filter(({ op }) => op === "door.expect").map(({ args }) => args), [{ account: BOB, open: true }]);
  assert.deepEqual(words(theirs), ["Send them this link", "They open it on their new computer. It opens in the CYFR app, or says where to get the app.", PLAIN, `One new computer of @bob (…b0b0b0b0) can ask to be let in with this link until ${at}.`, "The link alone lets nobody in: they confirm with their own passkey. While it works, their Security page shows that an administrator made it."]);
  await theirs.press("Cancel the link");
  assert.deepEqual([theirs.calls.filter(({ op }) => op === "door.expect").map(({ args }) => args).at(-1), words(theirs)], [{ account: BOB, open: false }, ["Cancelled", "The link for adding a computer of @bob (…b0b0b0b0) was cancelled. If a computer already asked, it’s still waiting to be let in."]]);
});

test("somebody who was removed or blocked is allowed again on the Security page alone, as they stood when it was said what comes of that", async () => {
  const words = (page: Awaited<ReturnType<typeof opened>>) => page.form().querySelectorAll("h2, p").filter((made) => !made.hidden && made.textContent !== "").map((made) => made.textContent);
  const asked = (page: Awaited<ReturnType<typeof opened>>) => page.calls.filter(({ op }) => op === "door.allow").map(({ args }) => args);
  const page = await opened("security", { answers: OUT });
  await page.press("Allow someone again");
  // Whoever is here is not offered, nor is somebody while what they kept is being erased.
  assert.deepEqual(page.fields("option").map((made) => made.textContent), ["Choose one", "@carol (…cacacaca)", "@dan (…dadadada)", "(…e0e0e0e0)"]);
  await page.press("Allow again");
  assert.deepEqual([asked(page), words(page)], [[], ["Allow someone again"]]);
  for (const [who, says] of [[EVE, /^They can sign in to this CYFR/], [DAN, /^What they had here was erased, and they start again\./], [CAROL, /^They get back their threads, files, memory and credentials/]] as const) {
    await page.choose(who);
    assert.match(words(page)[1] ?? "", says);
  }
  await page.press("Allow again");
  assert.deepEqual([asked(page), words(page)], [[{ account: CAROL, seen: 7 }], ["@carol (…cacacaca) is allowed again", "They can sign in here again."]]);

  const never = await opened("security", { answers: OUT });
  await never.press("Allow someone again");
  await never.choose(EVE);
  await never.press("Allow again");
  assert.deepEqual(asked(never), [{ account: EVE, seen: 0 }]);

  // Somebody else did something about them meanwhile: nothing that was said of them is done.
  const late = await opened("security", { answers: { ...OUT, "door.allow": () => ({ ok: { changed: { revision: 8 } } }) } });
  await late.press("Allow someone again");
  await late.choose(CAROL);
  await late.press("Allow again");
  assert.deepEqual([late.status(), words(late)[0]], ["Something about them changed since you opened this page. Nothing was done. Open it again.", "Allow someone again"]);

  const nobody = await opened("security", { answers: { ...OUT, "door.list": ({ show }) => ({ ok: { [show]: { [show]: [], more: false } } }) } });
  await nobody.press("Allow someone again");
  assert.deepEqual(words(nobody), ["Allow someone again", "Nobody here is removed or blocked."]);
  const unread = await opened("security", { answers: { ...OUT, "door.list": () => refused("busy") } });
  await unread.press("Allow someone again");
  assert.equal(unread.status(), "Who was removed or blocked couldn’t be read. Open this page again.");
});

test("Security says each way a new computer comes by: the address where there is one, the private link's door where there may be one, and no door where the home says that it has no link", async () => {
  const says = async (ways: Json | undefined, home = alice) => {
    const page = await opened("security", { home, answers: { ...DOORS, "settings.ways": () => (ways ? { ok: { ways } } : refused("not_found")) } });
    const buttons = page.form().querySelectorAll("button").map((made) => made.textContent);
    return [buttons.includes("Add another computer"), buttons.includes("Let someone add a computer"), page.form().querySelectorAll("p").map((made) => made.textContent).find((said) => /new computer|another computer/.test(said))];
  };
  // Both ways are on: the address is said first, since nothing has to be opened for it.
  assert.deepEqual(await says({ app: true, browser: "https://cyfr.example" }), [true, true, "A new computer signs in at https://cyfr.example, or with a link from here."]);
  assert.deepEqual(await says({ app: true }, LINKED), [true, true, "A new computer of yours needs a link from here."]);
  // The home says that it has no link: there is no door to open.
  assert.deepEqual(await says({ app: false, browser: "https://cyfr.example" }), [false, false, "A new computer signs in at https://cyfr.example."]);
  assert.deepEqual(await says({ app: false, network: "https://cyfr.tail.ts.net" }), [false, false, "A new computer signs in at https://cyfr.tail.ts.net."]);
  assert.deepEqual(await says({ app: false }, { ...alice, origin: "http://localhost:4000" }), [false, false, "To add another computer, this CYFR first needs an address others can reach. Run “cyfr access” on the computer it runs on."]);
  // Who does not administer the home is not told how it is reached. The address is the one their page is at, and they are led to no link as if there were one.
  assert.deepEqual(await says(undefined), [true, false, `A new computer signs in at ${alice.origin}, or with a link from here, if this CYFR has a private link.`]);
  // Whoever came by the link knows that there is one.
  assert.deepEqual(await says(undefined, LINKED), [true, false, "A new computer of yours needs a link from here."]);
  // An answer that brings no link: what was opened for it is closed again, and then that is said.
  const guest = await opened("security", { answers: { ...DOORS, "settings.ways": () => refused("not_found"), "pairing.expect": ({ open }) => ({ ok: open ? { expected: { links: { browser: "https://cyfr.example" }, expires_at: UNTIL } } : { called_off: {} } }) } });
  await guest.press("Add another computer");
  // Nothing promises them a link before it is known that there is one.
  assert.equal(guest.form().querySelectorAll("p")[0]?.textContent, "If this CYFR has a private link, you get a link to open on the new computer. For ten minutes, one new computer of yours can ask to be let in with it. You confirm there with your passkey.");
  await guest.press("Get a link");
  assert.deepEqual([guest.calls.filter(({ op }) => op === "pairing.expect").map(({ args }) => args), guest.form().querySelectorAll("h2, p").filter((made) => made.textContent !== "").map((made) => made.textContent)], [[{ open: true }, { open: false }], ["This CYFR has no private link", "A new computer signs in at https://cyfr.example."]]);
});

test("a door that stands open is said on Security with the way to call it off, whoever opened it, and a page whose door's time is up says so and has nothing left to call off", async () => {
  const expected = { at: UNTIL - 600_000, until: UNTIL, by: "administrator" };
  const page = await opened("security", { answers: { ...DOORS, "pairing.waiting": () => ({ ok: { waiting: { devices: [], expected } } }) } });
  const row = page.form().all.filter((made) => made.getAttribute("class") === "row").find((made) => /made a link/.test(made.textContent))!;
  assert.deepEqual([row.querySelectorAll("p")[0]?.textContent, row.querySelectorAll("button").map((made) => made.textContent)], [`An administrator made a link for a new computer of yours. It works until ${new Date(UNTIL).toLocaleTimeString(undefined, { timeStyle: "short" })}.`, ["Cancel the link"]]);
  // Where the home refuses, the page says so: its person did not ask for that link, and has to know that it still works.
  const busy = await opened("security", { answers: { ...DOORS, "pairing.waiting": () => ({ ok: { waiting: { devices: [], expected } } }), "pairing.expect": () => ({ refusal: { class: "unavailable", reason: "busy", message: "Try again in a moment.", stage: "room" } }) } });
  await busy.press("Cancel the link");
  assert.deepEqual([busy.status(), busy.form().querySelectorAll("h2")[0]?.textContent, busy.form().textContent.includes("made a link for a new computer of yours")], ["Try again in a moment.", "Security", true]);
  await page.press("Cancel the link");
  // Its person's own press closes whatever anybody opened for their account.
  assert.deepEqual([page.calls.filter(({ op }) => op === "pairing.expect").map(({ args }) => args), page.form().querySelectorAll("h2, p").filter((made) => made.textContent !== "").map((made) => made.textContent)], [[{ open: false }], ["Cancelled", "The link for adding your computer was cancelled. If a computer already asked, it’s still waiting to be let in."]]);

  const over = await opened("security", { answers: { ...DOORS, "pairing.expect": () => ({ ok: { expected: { links: { app: PLAIN }, expires_at: Date.now() - 1 } } }) } });
  await over.press("Add another computer");
  await over.press("Get a link");
  await until(() => over.form().textContent.includes("time is up"));
  const shown = over.form().all.filter((made) => made.getAttribute("class") === "row").at(-1)!;
  assert.deepEqual([shown.querySelectorAll("p")[0]?.textContent, shown.querySelectorAll("button")], ["This link’s time is up.", []]);
  // How to get the link there goes with it: it would open nothing.
  assert.equal(over.form().querySelectorAll("p").some((made) => made.textContent === TO_YOURSELF), false);
});

test("a door whose page was closed before the home answered is shown with its link all the same, since it stands open", async () => {
  const back = (done: Json) => opened("security", { more: { done } });
  const words = (page: Awaited<ReturnType<typeof opened>>) => page.form().querySelectorAll("h2, p").filter((made) => made.textContent !== "").map((made) => made.textContent);
  const at = new Date(UNTIL).toLocaleTimeString(undefined, { timeStyle: "short" });
  const own = await back({ op: "pairing.expect", args: { open: true }, ok: { expected: { links: { app: PLAIN }, expires_at: UNTIL } } });
  assert.deepEqual([words(own).slice(0, 5), own.form().querySelectorAll("button").map((made) => made.textContent).includes("Cancel the link")], [["Open this link on the new computer", "It opens in the CYFR app, or says where to get the app.", PLAIN, TO_YOURSELF, `One new computer of yours can ask to be let in with this link until ${at}.`], true]);
  // Whose it is, is said by their account where the page that knew their name is gone.
  const theirs = await back({ op: "door.expect", args: { account: BOB, open: true }, ok: { expected: { account: BOB, links: { app: PLAIN }, expires_at: UNTIL } } });
  assert.deepEqual(words(theirs).slice(0, 4), ["Send them this link", "They open it on their new computer. It opens in the CYFR app, or says where to get the app.", PLAIN, `One new computer of (…b0b0b0b0) can ask to be let in with this link until ${at}.`]);
  // One that was called off has nothing to show.
  const off = await back({ op: "pairing.expect", args: { open: false }, ok: { called_off: {} } });
  assert.equal(words(off)[0], "Security");
});

test("no page that has to do with a new computer says door: that is our own name for what the link does", async () => {
  const said: string[] = [];
  const reads = (page: Awaited<ReturnType<typeof opened>>) => void said.push(page.form().textContent);
  const expected = { at: UNTIL - 600_000, until: UNTIL, by: "server" };
  for (const ways of [{ app: true, browser: "https://cyfr.example" }, { app: false, browser: "https://cyfr.example" }, { app: false }, undefined]) {
    const page = await opened("security", { answers: { ...DOORS, "settings.ways": () => (ways ? { ok: { ways } } : refused("not_found")), "pairing.waiting": () => ({ ok: { waiting: { devices: [], expected } } }) } });
    reads(page);
    if (ways?.app === false) continue;
    await page.press("Add another computer");
    reads(page);
    await page.press("Get a link");
    reads(page);
    await page.press("Cancel the link");
    reads(page);
  }
  const theirs = await opened("security", { answers: DOORS });
  await theirs.press("Let someone add a computer");
  reads(theirs);
  await theirs.choose(BOB);
  await theirs.press("Get a link");
  reads(theirs);
  await theirs.press("Cancel the link");
  reads(theirs);
  const none = await opened("security", { answers: { ...DOORS, "settings.ways": () => refused("not_found"), "pairing.expect": () => ({ ok: { expected: { links: {}, expires_at: UNTIL } } }) } });
  await none.press("Add another computer");
  await none.press("Get a link");
  reads(none);
  assert.deepEqual([said.length, said.filter((words) => /\bdoors?\b/i.test(words))], [14, []]);
});

test("there is a way for every form of the table, and a form for every way", () => {
  assert.deepEqual(vectors.forms.map(({ form }: Json) => form).sort(), Object.keys(WAYS).sort());
});

test("an app that came by the private link names no address of its own to a provider, a script or whoever is invited", async () => {
  const ways = (said: Json) => ({ "settings.ways": () => ({ ok: { ways: said } }) });
  const invited = (links: Json) => ({ done: { op: "invitation.create", args: { label: "Sam" }, title: "Invite Sam", ok: { invited: { code: "K7Q2M", expires_at: Date.now() + 7 * 86_400_000, links } } } });
  const page = "https://cyfr.run/open#1/4000/tcAA/key/invite/K7Q2M";
  for (const [links, ...said] of [
    [{ browser: `${alice.origin}/invite#K7Q2M`, app: page }, `${alice.origin}/invite#K7Q2M`],
    [{ app: page, network: "https://cyfr.tail.ts.net/invite#K7Q2M" }, page, "It opens in the CYFR app, or says where to get the app."],
    [{ network: "https://cyfr.tail.ts.net/invite#K7Q2M" }, "https://cyfr.tail.ts.net/invite#K7Q2M", "It opens only for people in this CYFR’s Tailscale network."],
  ] as const) {
    const { form } = await opened("security", { home: LINKED, more: invited(links) });
    const words = form().querySelectorAll("p").map((made) => made.textContent).join(" ");
    for (const it of said) assert.ok(words.includes(it), `${it} in ${words}`);
    assert.doesNotMatch(words, /\.localhost/);
  }
  const shown = (surface: Awaited<ReturnType<typeof opened>>) => surface.form().querySelectorAll("p, dd, small").filter((made) => !made.hidden).map((made) => made.textContent).join(" ");
  for (const [said, script, provider] of [
    [{ app: true, browser: alice.origin }, `${alice.origin}/api/v2/call/message.send`, `Give the provider this address to send people back to: ${alice.origin}/auth/oauth/callback`],
    [{ app: true, network: "https://cyfr.tail.ts.net" }, "https://cyfr.tail.ts.net/api/v2/call/message.send", "https://cyfr.tail.ts.net/auth/oauth/callback"],
    [{ app: true }, "This CYFR has no address a script or chat app can reach.", "This CYFR has no browser address for the provider to send you back to."],
  ] as const) {
    const token = shown(await opened("pair", { home: LINKED, more: { done: TOKEN }, answers: ways(said) }));
    assert.ok(token.includes(script), token);
    const client = await opened("secret", { home: LINKED, answers: ways(said) });
    await client.choose("oauth_client");
    assert.ok(shown(client).includes(provider), shown(client));
    for (const text of [token, shown(client)]) assert.doesNotMatch(text, /\.localhost/);
  }
});

test("a secret is sealed in this window: the host is handed what is sealed and never what was typed, and nothing is left of it", async () => {
  const { types, press, says, calls, answered, form, token } = await opened("secret");
  types({ Name: "OpenAI", "API key": KEY, Hosts: "api.openai.com" });
  const field = form().querySelectorAll("input").find((made) => made.getAttribute("type") === "password") as FakeElement;
  // No browser is there that would offer to keep it.
  assert.equal(field.getAttribute("autocomplete"), "off");
  await press("Continue");
  await until(() => calls.some(({ op }) => op === "vault.put"));
  await settle();
  const { args, id } = calls.at(-1)!;
  assert.deepEqual([args.name, args.kind, args.sealed.kid, id > calls[0]!.id], ["OpenAI", "api_key", intake.kid, true]);
  assert.equal(JSON.stringify(answered).includes(KEY), false);
  // It was stored, so the form is over, which the host is told once. It stands until the host has it go.
  assert.deepEqual([field.value, form().open, answered.filter(({ t }) => t === "closed")], ["", true, [{ t: "closed", token }]]);
  says({ t: "close", token, why: "answered" });
  assert.equal(form().open, false);
});

test("an account is connected by a page that brings its person back to the app, whose address the host alone has", async () => {
  const url = "https://github.com/login/oauth/authorize?state=n.x";
  const { choose, types, press, calls } = await opened("secret");
  await choose("oauth");
  types({ Name: "GitHub", Hosts: "api.github.com" });
  await press("Continue");
  assert.equal(calls.at(-1)?.args.returns, "native");
  const signed = await opened("secret", { more: { done: { op: "vault.authorize", args: { ...calls.at(-1)!.args }, title: "Connect an account", ok: { authorizing: { entry: CREDENTIAL.entry, url, expires_at: 1 } } } } });
  assert.match(signed.form().textContent, /Sign in at github\.com.*at github\.com\. You come back here afterwards\./);
  await signed.press("Continue");
  const visit = () => signed.answered.at(-1)!;
  assert.deepEqual({ ...visit(), id: 0 }, { t: "visit", id: 0, token: signed.token });
  // The host held it back: nothing is open, and it says so. It is pressed again.
  assert.match(signed.form().textContent, /Sign in at github\.com/);
  signed.says({ t: "ret", token: signed.token, id: visit().id, ...refused("guarded", "Try again.") });
  await settle();
  assert.match(signed.form().textContent, /Sign in at github\.com.*Try again\./);
  signed.button("Continue").click();
  await signed.press("Continue");
  assert.deepEqual([signed.answered.length, /Go on in/.test(signed.form().textContent)], [2, false]);
  signed.says({ t: "ret", token: signed.token, id: visit().id, ok: {} });
  await settle();
  assert.match(signed.form().textContent, /Continue in your browserAllow it at github\.com\. Your browser brings you back\./);
  signed.wait(GUARD_MS);
  await signed.press("Close");
  assert.deepEqual(signed.answered.at(-1), { t: "closed", token: signed.token });
});

test("whoever removed a device hears where else one that is lost has to be shut out, and is led to their account's devices, whose address the host alone has", async () => {
  const device = "sha256:4985612640f088a1ffffffffffffffffffffffffffffffffffffffffffffffff";
  const done = { op: "pairing.remove", args: { device }, title: "Remove this device", ok: { removed: { device } } };
  const { form, press, answered, says, token } = await opened("security", { more: { done } });
  const words = /That device can’t open this CYFR anymoreIs it lost or stolen\? Then remove it everywhere:At accounts\.example, under “Your devices”, remove 4985 6126 40f0 88a1 too\. Then it can’t open any of your CYFRs, usually within five minutes\.Sign it out of your Google or Apple account or password manager\. Your passkey may be in there, and would let it in again\./;
  assert.match(form().textContent, words);
  await press("Open “Your devices”");
  const visit = answered.at(-1)!;
  assert.deepEqual({ ...visit, id: 0 }, { t: "visit", id: 0, token });
  says({ t: "ret", token, id: visit.id, ok: {} });
  await settle();
  // The steps stand there still: the second is for after it.
  assert.match(form().textContent, words);
  assert.match(form().textContent, /It is open in your browser\./);
});

test("what a signed call came to is said in the browser's words, at the home's own address, and copied by the host", async () => {
  const done = { op: "invitation.create", args: { label: "Sam" }, title: "Invite Sam", ok: { invited: { code: "K7Q2M", expires_at: Date.now() + 7 * 86_400_000 } } };
  const { form, press, answered, says, token } = await opened("security", { more: { done } });
  assert.match(form().textContent, new RegExp(`Send them this link.*${alice.origin}/invite#K7Q2M`));
  await press("Copy");
  const { id, ...copy } = answered.at(-1)!;
  assert.deepEqual(copy, { t: "copy", text: `${alice.origin}/invite#K7Q2M`, token });
  says({ t: "ret", token, id, ok: {} });
  await settle();
  assert.match(form().textContent, /Copied\./);
  await press("Copy");
  // The host says why not, as that it held the press back: another may do it.
  says({ t: "ret", token, id: answered.at(-1)!.id, ...refused("guarded", "Press it again.") });
  await settle();
  assert.match(form().textContent, /Press it again\./);
  await press("Copy");
  says({ t: "ret", token, id: answered.at(-1)!.id, ...refused("not_copied", "This computer didn’t.") });
  await settle();
  assert.match(form().textContent, /This computer didn’t\. Select it and copy it\./);
  const no = await opened("share", { more: { done: { op: "share.create", args: {}, title: "Share OpenAI", ...refused("stale", "It changed.") } } });
  assert.match(no.form().textContent, /That wasn’t done.*It changed\./);
});

test("a call that nobody signed for says how it ended on the page that comes back, and where it has no words for that the form stands there again", async () => {
  const back = (done: Json, form = "security") => opened(form, { more: { done } });
  const invited = await back({ op: "invitation.create", args: { label: "Sam" }, ok: ANSWER["invitation.create"]!({}) });
  assert.match(invited.form().textContent, /Send them this link.*invite#K7Q2M/);
  const refusedToo = await back({ op: "session.end", args: {}, ...refused("stale", "It changed.") });
  assert.match(refusedToo.form().textContent, /That wasn’t done.*It changed\./);
  // The page itself says who is signed in where, and is read for that.
  const ended = await back({ op: "session.end", args: {}, ok: { ended: {} } });
  assert.match(ended.form().textContent, /Where you’re signed in.*this app/);
  assert.equal(ended.answered.some(({ t }) => t === "closed"), false);
  assert.equal(ended.calls.filter(({ op }) => op === "session.list").length > 0, true);
  // What was signed for is over once it is done, words or none.
  const signed = await back({ op: "session.end", args: {}, title: "Sign out there", ok: { ended: {} } });
  assert.deepEqual(signed.answered, [{ t: "closed", token: signed.token }]);
});

test("the list of sign-ins is read anew as the host says that it moved, and said to be old while it cannot be heard", async () => {
  const { form, says, calls, token } = await opened("security");
  const read = () => calls.filter(({ op }) => op === "session.list").length;
  const before = read();
  says({ t: "changes", token, lost: true });
  assert.match(form().textContent, /This page may be out of date\./);
  says({ t: "changes", token, lost: false });
  await settle();
  // For the devices and for the sign-ins, as the page was read at first.
  assert.deepEqual([read(), form().textContent.includes("out of date")], [before + 2, false]);
  assert.match(form().textContent, /at https:\/\/home\.example, this app/);
});

test("signing out of the app stands on its Security page, and is asked of the host", async () => {
  const { press, says, form, answered, token } = await opened("security");
  await press("Sign out of this app");
  const { id, ...asked } = answered.at(-1)!;
  assert.deepEqual(asked, { t: "sign_out", token });
  says({ t: "ret", token, id, ...refused("guarded", "Try again.") });
  await settle();
  assert.match(form().textContent, /Try again\./);
});

test("a form says that it reads, is called off meanwhile, and says so where its home could not be read", async () => {
  const reading = await opened("share", { answers: { "vault.list": () => undefined } });
  assert.match(reading.form().textContent, /Share.*Reading…/);
  await reading.press("Cancel");
  assert.deepEqual([reading.answered.at(-1), reading.form().open], [{ t: "closed", token: reading.token }, true]);
  const none = await opened("pair", { answers: { "vault.list": () => refused("unavailable") } });
  assert.match(none.form().textContent, /Your credentials couldn’t be read\. Close this and try again\./);
});

test("what a form began is asked under its own token, and of nobody once it is gone", async () => {
  const { types, press, calls, silence, says, token, answered, shows, form } = await opened("secret");
  silence();
  types({ Name: "OpenAI", "API key": KEY, Hosts: "api.openai.com" });
  await press("Continue");
  const [{ id }] = calls as [Json];
  // Its session is over before the key to seal to came, and another form stands there by then.
  says({ t: "close", token, why: "revoked" });
  const next = shows({ t: "page", page: { page: "form", form: "pair", accounts: ACCOUNTS } });
  says({ t: "ret", token, id, ok: ANSWER["vault.intake"]!({}) });
  says({ t: "ret", token: next, id, ok: ANSWER["vault.intake"]!({}) });
  await settle();
  assert.deepEqual([calls.map(({ op }) => op), form().textContent.includes("Connect a chat")], [["vault.intake", "vault.list"], true]);
  assert.equal(JSON.stringify(answered).includes(KEY), false);
});

test("a form that holds what its person typed says so before it is closed, by its key and by Escape, and closes at the next", async () => {
  const says = /Press Cancel again to discard what you typed\./;
  const closed = (answered: Json[]) => answered.filter(({ t }) => t === "closed").length;
  for (const by of ["key", "Escape", "a browser"]) {
    const { form, types, button, answered, wait } = await opened("secret");
    const leaves = async () => {
      if (by === "key") button("Cancel").click();
      else if (by === "Escape") form().dispatch("cancel");
      else form().close();
      await settle();
      wait(GUARD_MS);
    };
    types({ Name: "OpenAI", "API key": KEY });
    await leaves();
    assert.deepEqual([form().open, closed(answered)], [true, 0], by);
    assert.match(form().textContent, says);
    // What they type since is more than they were told of.
    types({ Hosts: "api.openai.com" });
    await leaves();
    assert.deepEqual([form().open, closed(answered)], [true, 0], by);
    await leaves();
    assert.equal(closed(answered), 1, by);
    assert.equal(form().querySelectorAll("input").every(({ value }) => value === ""), true);
  }
  // One that holds nothing, or nothing any more, closes at once.
  const empty = await opened("secret");
  empty.types({ Name: "O" });
  empty.types({ Name: "" });
  await empty.press("Cancel");
  assert.equal(closed(empty.answered), 1);
});

test("two presses that are meant as one, and an Escape that is held, close no form that holds what its person typed", async () => {
  const warning = "Press Cancel again to discard what you typed.";
  for (const by of ["a double click", "Escape twice", "Escape held", "a browser that closes at Escape all the same"]) {
    const { form, status, types, button, answered, wait, hand } = await opened("secret");
    types({ Name: "OpenAI" });
    for (let nth = 0; nth < 20; nth++) {
      if (by === "a double click" && nth < 2) button("Cancel").click();
      else if (by === "Escape twice" && nth < 2) hand.escape(form());
      else if (by.startsWith("Escape held") || by.startsWith("a browser")) hand.escape(form(), nth > 0);
      if (by.startsWith("a browser")) form().close();
      await settle();
      wait(by === "a double click" || by === "Escape twice" ? (GUARD_MS - 1) / 20 : 50);
    }
    assert.deepEqual([status(), form().open, answered.some(({ t }) => t === "closed")], [warning, true, false], by);
    // Let go of, and once the words have stood, one press closes it.
    hand.release(form(), "Escape");
    wait(GUARD_MS);
    hand.escape(form());
    await settle();
    assert.equal(answered.some(({ t }) => t === "closed"), true, by);
  }
});

test("a window that is closed with something typed in it says so first, and the host knows before it is whether there is anything to say", async () => {
  const { form, status, types, says, token, press, answered, wait, looks } = await opened("secret");
  const typed = () => {
    looks();
    return answered.filter(({ t }) => t === "typed").map(({ is }) => is);
  };
  assert.deepEqual(typed(), []);
  types({ Name: "OpenAI" });
  assert.deepEqual([typed(), typed()], [[true], [true]], "it is said once");
  says({ t: "leaves", token });
  assert.deepEqual([status(), form().open], ["Close this window again to discard what you typed.", true]);
  assert.deepEqual(typed(), [true, false], "they were told");
  types({ Name: "OpenAI 2" });
  assert.deepEqual([status(), typed()], ["", [true, false, true]]);
  // Shown anew under another token the host knows nothing of it, and is told again.
  says({ t: "page", showing: { token: "anew", seq: 9, home: alice }, page: { page: "form", form: "secret", accounts: ACCOUNTS } });
  assert.deepEqual([typed(), answered.at(-1)], [[true, false, true, true], { t: "typed", is: true, token: "anew" }]);
  // Whichever way they were told, either closes it from then on.
  says({ t: "leaves", token: "anew" });
  wait(GUARD_MS);
  says({ t: "arm", token: "anew" });
  await press("Cancel");
  assert.equal(answered.at(-1)?.t, "closed");
  // One in which nothing is typed any more has nothing to say.
  const empty = await opened("secret");
  empty.says({ t: "leaves", token: empty.token });
  await settle();
  assert.deepEqual(empty.answered.filter(({ t }) => t !== "call"), [{ t: "closed", token: empty.token }]);
});

test("whoever goes on with a form that they were about to close is told so no more, and told anew before the next press closes it", async () => {
  const warning = "Press Cancel again to discard what you typed.";
  const busy = { class: "unavailable", reason: "busy", message: "This CYFR is busy.", stage: "handler" };
  const came: Json = { refusal: busy };
  const { form, status, types, press, button, answered, calls } = await opened("secret", { answers: { "vault.put": () => came } });
  const isClosed = () => answered.some(({ t }) => t === "closed");
  types({ Name: "OpenAI", "API key": KEY, Hosts: "api.openai.com" });
  await press("Cancel");
  assert.equal(status(), warning);
  types({ Name: "OpenAI 2" });
  assert.equal(status(), "", "the words go as they type on");
  await press("Cancel");
  assert.deepEqual([status(), isClosed()], [warning, false]);
  // They send it after all, and it is refused: that is said, and stays as they mend what they typed.
  button("Continue").click();
  assert.equal(status(), "", "and as they send it");
  await until(() => calls.some(({ op }) => op === "vault.put"));
  await until(() => status() !== "");
  types({ Name: "OpenAI 3" });
  assert.equal(status(), busy.message);
  // The words of the home are no warning: the next press gives one.
  await press("Cancel");
  assert.deepEqual([status(), isClosed(), form().open], [warning, false, true]);
  // With everything taken out again there is nothing to be told of.
  for (const field of form().querySelectorAll("input, textarea")) {
    field.value = "";
    field.dispatch("input");
  }
  assert.equal(status(), "");
  await press("Cancel");
  assert.equal(isClosed(), true);
});

test("a card takes the place of the form whose call it is for, and what was signed for is at work until it is said how it ended", async () => {
  const { types, press, says, token, card, form, shows, answered } = await opened("secret", { answers: { "vault.put": () => undefined } });
  types({ Name: "OpenAI", "API key": KEY, Hosts: "api.openai.com" });
  await press("Continue");
  await until(() => answered.some(({ op }) => op === "vault.put"));
  const asked = form();
  says({ t: "close", token, why: "answered" });
  assert.equal(form().open, false);
  shows({ t: "card", card: vectors.exchanges[0].steps[0].card });
  // The call is answered to nobody, and how it ends is for the host to say: the form that asked it says nothing more.
  await settle();
  assert.deepEqual([card.open, form().open, asked.open, asked.textContent], [true, false, false, ""]);
  shows({ t: "page", page: { page: "works" } });
  assert.match(form().textContent, /This CYFR is working on it….*You can close this\. You’ll see how it ended\./);
  shows({ t: "page", page: { page: "form", form: "secret", accounts: ACCOUNTS, done: { op: "vault.put", args: { name: "OpenAI" }, title: "Store this credential", ok: { stored: {} } } } });
  // That it is stored has no page of its own: the form is done with, and the host is told that nothing stands there.
  assert.doesNotMatch(form()?.textContent ?? "", /Stored/);
  assert.equal(answered.some(({ t }) => t === "closed"), true);
});

test("an invitation that runs out while its page stands says so, by itself and where its link is about to be copied", async (t) => {
  const code = "A".repeat(43);
  const until = new Date(2027, 0, 7, 9, 30).getTime();
  const day = 86_400_000;
  t.mock.timers.enable({ apis: ["Date", "setInterval"], now: until - day });
  const shows = () => opened("security", { more: { done: { op: "invitation.create", args: { label: "Sam" }, ok: { invited: { code, links: { browser: `${alice.origin}/invite#${code}` }, expires_at: until } } } } });
  const over = /^This invitation has expiredCloseInvite someone$/;
  // The window comes back before any clock of the page's goes on.
  const back = await shows();
  t.mock.timers.setTime(until);
  back.document.tell("focus");
  assert.match(back.form().textContent, /This invitation has expired/);
  t.mock.timers.setTime(until - day);

  const { form, press, answered } = await shows();
  const says = () => form().textContent.slice(form().textContent.indexOf("This invitation"));
  assert.match(form().textContent, /Send them this link.*It works until Jan 7, 2027, 9:30.AM\./);
  // The computer slept over it, and the page was not looked at yet.
  t.mock.timers.setTime(until);
  await press("Copy");
  assert.equal(answered.some(({ t }) => t === "copy"), false);
  assert.match(says(), over);
  // Nobody presses anything.
  t.mock.timers.setTime(until - day);
  const again = await shows();
  t.mock.timers.tick(day - 1);
  assert.match(again.form().textContent, /Send them this link/);
  t.mock.timers.tick(1_000);
  assert.match(again.form().textContent, /This invitation has expired/);
});

test("no form asks how the CYFR is reached for somebody who does not administer it: their own page would show that as refused", async () => {
  for (const administrator of [true, false]) {
    const answers = { ...listing, "athanor.get": () => ({ ok: { athanor: { administrator } } }) };
    const pages = [await opened("security", { answers }), await opened("pair", { home: LINKED, more: { done: TOKEN }, answers }), await opened("secret", { home: LINKED, answers })];
    assert.deepEqual(pages.map(({ calls }) => calls.some(({ op }) => op === "settings.ways")), Array(3).fill(administrator), `${administrator}`);
  }
});

test("the page with the link for another computer of one's own says that it is in, by its name, and has one key then", async () => {
  const laptop = { at: 1, here_at: 1, device: "k1", name: "Old laptop", state: "admitted" };
  const come = { at: 2, here_at: 2, device: "k2", name: "edda-pc", state: "admitted" };
  let devices: Json[] = [laptop];
  const page = await opened("security", { answers: { ...DOORS, "session.list": () => ({ ok: { listed: { more: false, sessions: [], devices } } }) } });
  await page.press("Add another computer");
  await page.press("Get a link");
  const title = () => page.form().querySelectorAll("h2")[0]?.textContent;
  const hears = async () => {
    page.says({ t: "changes", token: page.token, lost: false });
    await settle();
  };
  // Somebody signed in, or it only waits yet: nobody new is in.
  for (const now of [[laptop], [laptop, { ...come, state: "removed" }]]) {
    devices = now;
    await hears();
    assert.equal(title(), "Open this link on the new computer");
  }
  devices = [laptop, come];
  await hears();
  assert.deepEqual([title(), page.form().querySelectorAll("button").map((made) => made.textContent)], ["“edda-pc” is in.", ["Done"]]);
  // It says so once, and its key closes it.
  const read = page.calls.length;
  await hears();
  assert.equal(page.calls.length, read);
  page.wait(GUARD_MS);
  await page.press("Done");
  assert.equal(page.answered.at(-1)?.t, "closed");
});
