// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { test } from "node:test";
import { GUARD_MS, Guard } from "../src/guard.ts";
import { type FakeElement, fakeDocument, hand, known, watchedBy } from "./fakes.ts";

/** A page that is only read: how often its Close was pressed is counted, and it stays. */
function pageWithClose() {
  const document = fakeDocument();
  const page = document.createElement("window");
  const window = watchedBy(page);
  let [now, count] = [0, 0];
  const guard = known(new Guard(() => now));
  guard.watch(window, () => window.away);
  const close = guard.button("Close", () => void count++, {}, "guard") as unknown as FakeElement;
  close.focus();
  now += GUARD_MS;
  return { body: document.body, window, guard, wait: () => void (now += GUARD_MS), page, close, list: document.createElement("select"), input: hand(page), count: () => count };
}

test("the first Enter after a menu of the browser's is a press, where WebKit says nothing of how the second button came up", () => {
  const { input, close, count } = pageWithClose();
  input.moves(close);
  input.down(close, 1, 2);
  input.mouse(close, 2);
  input.moves(close);
  input.release(close, "Escape");
  input.moves(close);
  input.enter(close);
  input.release(close, "Enter");
  assert.equal(count(), 1);
});

test("and so is the first tap, as WebKit tells of a finger", () => {
  const { page, body, close, input, count } = pageWithClose();
  input.moves(body);
  input.down(body, 1, 2);
  input.mouse(body, 2);
  close.blur();
  input.moves(body);
  input.release(body, "Escape");
  input.moves(close);
  input.down(close, 2);
  input.off(close, 2);
  // WebKit reports the finger's click as a mouse click after the finger came up.
  page.dispatch("mousedown", { target: close, button: 0, buttons: 0 });
  close.focus();
  page.dispatch("mouseup", { target: close, button: 0, buttons: 0 });
  close.dispatch("click", { detail: 1, button: 0, pointerId: 1 });
  assert.equal(count(), 1);
});

test("the first press is one, by whatever it is made, once what was pressed before has ended and the page was come back to", () => {
  type Setup = ReturnType<typeof pageWithClose>;
  const before: Record<string, (its: Setup) => void> = {
    none: () => {},
    "list closed, free motion": ({ input, list, close }) => {
      input.moves(list);
      input.down(list);
      input.mouse(list);
      input.moves(close);
    },
    "mouse cancelled": ({ input, list }) => {
      input.down(list);
      input.mouse(list);
      input.off(list, 1, "pointercancel");
    },
    "touch cancelled": ({ input, list }) => {
      input.down(list, 10);
      input.off(list, 10, "pointercancel");
    },
    "two fingers lifted": ({ input, list }) => {
      input.down(list, 10);
      input.down(list, 11);
      input.off(list, 11);
      input.off(list, 10);
    },
    "two fingers cancelled": ({ input, list }) => {
      input.down(list, 10);
      input.down(list, 11);
      input.off(list, 11, "pointercancel");
      input.off(list, 10, "pointercancel");
    },
  };
  const returns: Record<string, (its: Setup) => void> = {
    unchanged: () => {},
    "window back": ({ window, wait }) => {
      window.away = true;
      window.blur();
      window.soon();
      window.away = false;
      window.focus();
      wait();
    },
    "page shown": ({ page, wait }) => {
      page.dispatch("pageshow");
      wait();
    },
    "fresh view": ({ guard, wait }) => {
      guard.arm();
      wait();
    },
  };
  const ways: Record<string, (its: Setup) => void> = {
    mouse: ({ input, close }) => {
      input.down(close);
      input.mouse(close);
      input.up(close);
    },
    touch: ({ input, close }) => {
      input.down(close, 12);
      input.up(close, 12);
    },
    Enter: ({ input, close }) => {
      input.enter(close);
      input.release(close, "Enter");
    },
    Space: ({ input, close }) => {
      input.space(close);
      input.release(close, " ");
    },
  };
  for (const [first, prepare] of Object.entries(before))
    for (const [then, returnToPage] of Object.entries(returns))
      for (const [last, press] of Object.entries(ways)) {
        const its = pageWithClose();
        prepare(its);
        returnToPage(its);
        const old = its.count();
        press(its);
        assert.equal(its.count() - old, 1, [first, then, last].join(", "));
      }
});

test("a mouse and a finger are two, though their browser gives both one number", () => {
  const { page, body, close, count } = pageWithClose();
  const says = (type: string, pointerType: string, target: FakeElement) => page.dispatch(type, { pointerId: 0, pointerType, target, button: 0, buttons: 1 });
  const taps = () => {
    says("pointerdown", "touch", close);
    says("pointerup", "touch", close);
    close.dispatch("click", { detail: 1, button: 0, pointerId: 0 });
  };
  says("pointerdown", "mouse", body);
  page.dispatch("mousedown", { target: body, button: 0, buttons: 1 });
  taps();
  assert.equal(count(), 0, "the mouse is held");
  says("pointerup", "mouse", body);
  taps();
  assert.equal(count(), 1);
});

test("what was down before a page could be pressed is there yet: nothing beside it is a press, and neither is it", () => {
  for (const beside of ["finger", "Enter"]) {
    const { guard, wait, input, close, count } = pageWithClose();
    input.down(close);
    input.mouse(close);
    guard.arm();
    wait();
    if (beside === "finger") (input.down(close, 2), input.up(close, 2));
    else (input.enter(close), input.release(close, "Enter"));
    assert.equal(count(), 0, beside);
    input.up(close);
    assert.equal(count(), 0, beside);
    input.down(close);
    input.mouse(close);
    input.up(close);
    assert.equal(count(), 1, `${beside}, and then the mouse alone`);
  }
});

test("what waits for nothing is not pressed by what was down as the page changed", () => {
  const { guard, wait, input } = pageWithClose();
  let pressed = 0;
  const cancel = guard.button("Cancel", () => void pressed++, {}, "nothing") as unknown as FakeElement;
  input.down(cancel);
  guard.arm();
  wait();
  input.up(cancel);
  assert.equal(pressed, 0);
  input.down(cancel);
  input.up(cancel);
  assert.equal(pressed, 1);
});
