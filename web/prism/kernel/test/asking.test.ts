// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Who has the keyboard in whatever its person is asked: Tab goes round what
// can be seen and pressed there, and where that which had it is gone, nobody
// is left with the keyboard at nothing.

import assert from "node:assert/strict";
import { test } from "node:test";

import { BACK_ON_LINUX } from "../../test/pressed.ts";
import { Asking } from "../src/asking.ts";
import { el, trapFocus } from "../src/dom.ts";
import { Guard } from "../src/guard.ts";
import { type FakeElement, fakeDocument, settle } from "./fakes.ts";

const key = (name: string) => el("button", {}, name) as unknown as FakeElement;
const row = (...keys: FakeElement[]) => el("div", {}, ...(keys as unknown as Node[])) as unknown as FakeElement;

/** A dialog that is open, with a row for each of `names`, and the keyboard at the one named `at`. */
function asked(names: string, at: string) {
  const page = fakeDocument();
  const dialog = el("dialog") as unknown as FakeElement;
  page.body.append(dialog);
  new Asking(new Guard(() => 0), [dialog as unknown as HTMLDialogElement], () => undefined, () => {});
  trapFocus(dialog as unknown as HTMLElement);
  dialog.append(...[...names].map((name) => row(key(name))));
  dialog.showModal();
  const named = (name: string) => dialog.querySelectorAll("button").find((made) => made.textContent === name) as FakeElement;
  named(at).focus();
  /** What has the keyboard: a key by its name, the dialog itself, or nothing of it. */
  const has = () => (page.activeElement === dialog ? "the dialog" : dialog.contains(page.activeElement) ? page.activeElement?.textContent : "nothing");
  /** Where Tab goes from there, and back. */
  const goes = (pressed: object = { key: "Tab" }) => (assert.equal(dialog.dispatch("keydown", pressed).defaultPrevented, true), has());
  return { dialog, named, has, goes, page };
}

test("Tab goes round what can be seen and pressed, and past what is disabled, hidden or in a part that is closed", () => {
  const { dialog, named, goes } = asked("ABCDEF", "A");
  named("B").disabled = true;
  named("C").hidden = true;
  (named("D").parent as FakeElement).hidden = true;
  const more = el("details", {}, el("summary", {}, "More"), el("button", {}, "G")) as unknown as FakeElement;
  dialog.append(more);
  assert.deepEqual([goes(), goes(), goes(), goes()], ["E", "F", "More", "A"]);
  assert.deepEqual([goes(BACK_ON_LINUX), goes(BACK_ON_LINUX), goes(BACK_ON_LINUX), goes(BACK_ON_LINUX)], ["More", "F", "E", "A"]);
  more.setAttribute("open", "");
  assert.deepEqual([goes(BACK_ON_LINUX), goes(BACK_ON_LINUX)], ["G", "More"]);
});

test("where what has the keyboard can have it no more the dialog has it in that step, no other key, and Tab goes on from where that stood", async () => {
  const ways: [string, string, (its: ReturnType<typeof asked>) => void, next: string, before: string][] = [
    ["hidden", "B", ({ named }) => (named("B").hidden = true), "C", "A"],
    ["hidden with its row", "B", ({ named }) => ((named("B").parent as FakeElement).hidden = true), "C", "A"],
    ["taken away", "B", ({ named }) => named("B").remove(), "C", "A"],
    ["taken away with its row", "B", ({ named }) => named("B").parent?.remove(), "C", "A"],
    ["disabled", "B", ({ named }) => (named("B").disabled = true), "C", "A"],
    ["the first, taken away", "A", ({ named }) => named("A").remove(), "B", "D"],
    ["the last, hidden", "D", ({ named }) => (named("D").hidden = true), "A", "C"],
    ["the last, and the one before it", "D", ({ named }) => ["C", "D"].forEach((name) => named(name).remove()), "A", "B"],
    ["drawn anew with its row, while the others stand", "B", ({ named }) => named("B").parent?.replaceChildren(key("B")), "B", "A"],
    ["all of another page", "B", ({ dialog }) => dialog.replaceChildren(row(key("X")), row(key("Y")), row(key("Z"))), "X", "Z"],
  ];
  for (const [what, at, goneBy, next, before] of ways) {
    for (const [pressed, to] of [[{ key: "Tab" }, next], [BACK_ON_LINUX, before]] as const) {
      const its = asked("ABCD", at);
      goneBy(its);
      // What a browser does of itself: what is gone from the page has the keyboard no more.
      if (!its.page.body.contains(its.page.activeElement)) its.page.activeElement = its.page.body;
      await settle();
      assert.equal(its.has(), "the dialog", what);
      assert.equal(its.goes(pressed), to, `${what}, ${JSON.stringify(pressed)}`);
    }
  }
});

test("what was disabled or hidden has the keyboard again once it can, unless its person went on meanwhile", async () => {
  for (const name of ["disabled", "hidden"] as const) {
    const { named, has, goes } = asked("ABCD", "B");
    named("B")[name] = true;
    await settle();
    named("B")[name] = false;
    await settle();
    assert.equal(has(), "B", name);
    named("B")[name] = true;
    await settle();
    assert.equal(goes(), "C");
    named("B")[name] = false;
    await settle();
    assert.equal(has(), "C", name);
  }
});
