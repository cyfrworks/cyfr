// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The kernel's pages and the application's look alike: each role the kernel
// takes for its look is one the application has, by the same name and to the
// same value, in light and in dark.
//
//   node --test test/look.test.ts

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const read = (file: string) => readFileSync(fileURLToPath(new URL(file, import.meta.url)), "utf8").replace(/\/\*[^]*?\*\//g, "");

/** Every custom property that the rules of `css` for one of `selectors` set, the later over the earlier. A rule within another, as one for a kind of screen is, is not among them. */
function roles(css: string, selectors: string[]): Map<string, string> {
  const found = new Map<string, string>();
  let depth = 0;
  let from = 0;
  let of = "";
  for (let at = 0; at < css.length; at += 1) {
    if (css[at] === "{") {
      if (depth === 0) of = css.slice(from, at).trim();
      depth += 1;
      if (depth === 1) from = at + 1;
    } else if (css[at] === "}") {
      depth -= 1;
      if (depth === 0 && selectors.includes(of) && !css.slice(from, at).includes("{")) {
        for (const [, name = "", value = ""] of css.slice(from, at).matchAll(/(--[\w-]+):\s*([^;]+);/g)) found.set(name, value.trim().replace(/\s+/g, " "));
      }
      if (depth === 0) from = at + 1;
    }
  }
  return found;
}

test("each role of the kernel's look is the application's, value for value", () => {
  const kernel = roles(read("../kernel/src/tokens.css"), [":root"]);
  // A theme's scope begins from the application's roles: what stands there outside of any theme is what the kernel has.
  const application = roles(read("../app/static/app.css"), [":root", ":root, [data-theme]"]);
  assert.ok(kernel.size >= 50, `${kernel.size} roles`);
  for (const [name, value] of kernel) assert.equal(value, application.get(name), name);
  // The surfaces, the inks, what acts and the focus are among them: no page of the kernel's has a colour for one of its own.
  for (const name of ["--surface-ground", "--surface-raised", "--ink-primary", "--ink-muted", "--action-bg", "--action-ink", "--border-default", "--accent", "--status-bad", "--wait-accent", "--font-sans", "--radius-pill"]) assert.ok(kernel.has(name), name);
  // The kernel's rules name roles alone, but for the shade behind a card and for the letters on a CYFR's tile, whose ground is that CYFR's own colour.
  const rules = read("../kernel/src/kernel.css");
  const own = roles(rules, [":root"]);
  assert.deepEqual([...own.keys()], ["--behind", "--on-tile"]);
  assert.deepEqual([...rules.matchAll(/#[0-9a-f]{3,8}\b|rgba?\(/g)].map(([found]) => found).filter((found) => ![...own.values()].some((value) => value.includes(found))), []);
  for (const [, name = ""] of rules.matchAll(/var\((--[\w-]+)\)/g)) assert.ok(kernel.has(name) || own.has(name), name);
  // Every role the application's rules name is one that is there: a name that nothing defines draws nothing, and says so nowhere.
  const sheet = read("../app/static/app.css");
  // A swatch has its colour from the page that draws it, on the element itself.
  const defined = new Set(["--swatch", ...[...sheet.matchAll(/(--[\w-]+)\s*:/g)].map(([, name = ""]) => name)]);
  assert.deepEqual([...new Set([...sheet.matchAll(/var\((--[\w-]+)[,)]/g)].map(([, name = ""]) => name))].filter((name) => !defined.has(name)), []);
  // Aqua is drawn in one file for both, by roles: the kernel has each of them, so that no picture of it is without a colour on a page of the kernel's.
  for (const [, name = ""] of read("../shared/src/aqua.ts").matchAll(/var\((--[\w-]+)\)/g)) assert.ok(kernel.has(name), name);
});
