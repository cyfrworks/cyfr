// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { test } from "node:test";

import { GUARD_MS } from "../src/guard.ts";

const SRC = new URL("../src/", import.meta.url);
const sources = readdirSync(SRC).filter((name) => name.endsWith(".ts")).sort().map((name) => [name, readFileSync(new URL(name, SRC), "utf8")] as const);

/** The arguments of the call that opens at `from` in `text`, each as it is written. */
function written(text: string, from: number): string[] {
  const parts: string[] = [];
  let [depth, start, quote] = [0, from + 1, ""];
  for (let at = from; at < text.length; at++) {
    const letter = text[at] as string;
    if (quote) {
      if (letter === "\\") at++;
      else if (letter === quote) quote = "";
    } else if (text.startsWith("//", at)) at = text.indexOf("\n", at);
    else if (letter === '"' || letter === "`") quote = letter;
    else if ("([{".includes(letter)) depth++;
    else if (")]}".includes(letter) && --depth === 0) return [...parts, text.slice(start, at).trim()].filter(Boolean);
    else if (letter === "," && depth === 1) [parts[parts.length], start] = [text.slice(start, at).trim(), at + 1];
  }
  throw new Error(`a call that doesn’t end, at ${from}`);
}

/** Every control the kernel has its guard make or hear, with what it is said to wait for: `all` where nothing is said. */
const guarded = sources.flatMap(([name, text]) =>
  [...text.matchAll(/[gG]uard\.(button|on)\(/g)].map((made) => {
    const said = written(text, made.index + made[0].length - 1);
    const waits = said.slice(1).find((one) => /"(guard|nothing)"/.test(one) && !one.includes("=>")) ?? '"all"';
    return [name, said[0], waits] as const;
  }),
);

test("whatever of the kernel's says yes, sends or changes something waits for who is signed in: each control that does not is one that says no, closes, or looks", () => {
  // What waits for less than everything, each with why. A control that is not here waits for the guard and for the kernel's line.
  const less = [
    // Calls off what the bar asks.
    ["bar.ts", '"Cancel"', '"nothing"'],
    // Sets a card aside: it answers nothing, and waits as a no does.
    ["card.ts", '"Later"', '"guard"'],
    // An answer of a card's own: a safe one says no, and waits as a no does.
    ["card.ts", "words[verdict]", 'safe(verdict) ? "guard" : "all"'],
    // Has the device removed that a card tells of: it only takes something away, and is signed for next.
    ["card.ts", "`Remove ${quoted(card.device.name, MOST_ON_A_KEY)}`", '"guard"'],
    // Shows all of what a file is written with, or its first lines again: it answers nothing, and what does waits anew as it is pressed.
    ["card.ts", "closed", '"nothing"'],
    // Closes a form: one with nothing to send is the word of how something ended, and that is read first.
    ["form.ts", "closes", 'submit ? "nothing" : "guard"'],
    // What there is to do after a form is over: it opens another form, copies or leaves for a provider's page, and sends nothing itself. It has the focus as its page comes.
    ["form.ts", "...next", '"guard"'],
    // Changes what is typed in a form, and sends nothing.
    ["forms.ts", '"Remove"', '"nothing"'],
    ["forms.ts", '"Add another"', '"nothing"'],
    // Closes the door that was opened for a new computer: it only takes something away.
    ["forms.ts", '"Cancel the link"', '"guard"'],
    // What its person does about one thing on the Security page: what only takes something away waits as a no does.
    ["own.ts", "label", 'takes ? "guard" : "all"'],
    // Takes up again the cards that were set aside: it answers none of them.
    ["shell.ts", '""', '"nothing"'],
    // Asks again who is signed in.
    ["shell.ts", '"Try again"', '"nothing"'],
  ];
  assert.deepEqual(guarded.filter(([, , waits]) => waits !== '"all"'), less);
  // And there are controls that wait for everything: the bar's own key, a form's, what opens, asks, renames or removes a CYFR in the desktop app or has everything removed there, and no fewer.
  assert.deepEqual(guarded.filter(([, , waits]) => waits === '"all"').map(([name, what]) => [name, what]), [["bar.ts", "act"], ["form.ts", "send"], ["signin.ts", '"Remove everything from this computer"'], ["surface.ts", "label"], ["yours.ts", '"Rename"'], ["yours.ts", '"Remove"']]);
});

test("the way on has the focus on a page that gives nothing away by it, each of which is named here with when it does", () => {
  const onward = sources.flatMap(([name, text]) => [...text.matchAll(/sends: ("[^"]+")[^}]*onward: ([^,}]+?)(?:,| \})/g)].map((made) => [name, made[1], made[2]]));
  assert.deepEqual(onward, [
    // Opens the account's page in the browser, where a passkey is asked for.
    // Begins the making anew under the same name, where the passkey that began it is gone: nothing is made before the system has its person there.
    ["making.ts", '"Start again"', "true"],
    // Has the system ask for a passkey: nothing is signed before its person is there for it.
    ["making.ts", '"Continue"', "true"],
    // Begins the making anew: nothing is made before the system has its person there for a passkey.
    ["making.ts", '"Try again"', "true"],
    ["signin.ts", '"Sign in"', "true"],
    ["signin.ts", '"Try again"', "true"],
    // Fetches a newer app, which its own signature is held to before anything is put in its place. Where something is not sent it goes with that, and the key that stays has the focus. It is the same once it did not become it.
    ["surface.ts", '"Try again"', "page.unsent.length === 0"],
    ["surface.ts", '"Update"', "page.unsent.length === 0"],
    // Puts on the clipboard the command that the page shows.
    ["surface.ts", '"Copy"', "true"],
  ]);
  assert.equal(sources.flatMap(([, text]) => [...text.matchAll(/onward: /g)]).length, onward.length);
});

test("nothing of the kernel's is pressed past its guard, but what signs in, signs out and opens its own page", () => {
  const clicked = sources.flatMap(([name, text]) => [...text.matchAll(/(\w+(?:\.\w+)*)\.addEventListener\("click"/g)].map((made) => [name, made[1]]));
  assert.deepEqual(clicked, [
    // The guard's own hearing of a press.
    ["guard.ts", "control"],
    // Leaves for the account's pages, from the middle of the page: nobody is signed in.
    ["shell.ts", "on"],
    // Opens the kernel's own page, which changes nothing by being opened.
    ["shell.ts", "security"],
    // Ends the session.
    ["shell.ts", "signOut"],
  ]);
});

test("on the Security page only what takes something away is done before the line says who is signed in", () => {
  const [, own] = sources.find(([name]) => name === "own.ts") as readonly [string, string];
  const acts = [...own.matchAll(/\["([^"]+)", "([a-z_.]+)", \{[^}]*\}(, "takes")?\]/g)].map(([, label, op, takes]) => [label, op, Boolean(takes)]);
  assert.deepEqual(acts, [
    ["Pause", "channel.update", true],
    ["Use again", "system.reenable", false],
    ["Resume", "channel.update", false],
    ["Remove", "pairing.remove", true],
    ["Remove", "pairing.remove", true],
    ["Sign out", "session.end", true],
    ["Sign out", "session.revoke", true],
    ["Sign out everywhere else", "session.revoke_others", true],
    ["Use again", "system.reenable", false],
    ["Allow for any reagent", "system.broaden", false],
    ["Remove", "system.forget", true],
    ["Stop it allowing cards", "channel.update", true],
    ["Let it allow cards once", "channel.update", false],
    ["Use again", "system.reenable", false],
  ]);
});

test("the guard takes as long as the native host's, by the vectors both are held to", () => {
  const { limits } = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/system_port.json", import.meta.url), "utf8"));
  assert.equal(GUARD_MS, limits.guard_ms);
});
