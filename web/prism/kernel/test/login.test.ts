// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The kernel document as `/login` serves it, against the carried vector the
// CYFR app's reader is held to (contracts/vectors/login_directory.json): the
// account directory is named once, on the page's root, before any script.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { pagesOf } from "../src/confirm.ts";

const vector = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/login_directory.json", import.meta.url), "utf8"));
const page = readFileSync(new URL("../static/index.html", import.meta.url), "utf8");
const NAME: string = vector.attribute;
/** A home at its own address, as any but one tried on a single machine is. */
const HOME = "https://home.example";

/** As a home writes a value into an attribute. */
const escaped = (value: string) => value.replaceAll("&", "&amp;").replaceAll('"', "&quot;").replaceAll("<", "&lt;").replaceAll(">", "&gt;");
const unescaped = (value: string) => value.replaceAll("&quot;", '"').replaceAll("&lt;", "<").replaceAll("&gt;", ">").replaceAll("&amp;", "&");

/** Every value the attribute has in `html`, counting attributes of start tags as HTML reads them, and where each tag starts. */
function named(html: string): { value: string; at: number }[] {
  const found = [];
  for (const tag of html.matchAll(/<[a-zA-Z][^\s/>]*((?:\s+[^\s"'<>/=]+(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s"'=<>`]+))?)*)\s*\/?>/g)) {
    for (const [, name, double, single, bare] of (tag[1] ?? "").matchAll(/([^\s"'<>/=]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?/g)) {
      if (name?.toLowerCase() === NAME) found.push({ value: unescaped(double ?? single ?? bare ?? ""), at: tag.index });
    }
  }
  return found;
}

/** What is discovered of a page: its directory and the origin the kernel itself goes to sign at (`pagesOf`), or why not. */
function discovered(html: string): { directory?: string; origin?: string; refused?: string } {
  const values = named(html);
  if (values.length !== 1) return { refused: values.length === 0 ? "missing" : "duplicate" };
  const directory = values[0]?.value ?? "";
  const origin = pagesOf(directory, HOME);
  return origin ? { directory, origin } : { refused: "invalid" };
}

test("the kernel takes and refuses a page's directory as the vector does, case by case", () => {
  assert.equal(vector.path, "/login");
  assert.ok(vector.pages.length >= 15);
  for (const { name, html, directory, origin, refused } of vector.pages) {
    assert.deepEqual(discovered(html), refused ? { refused } : { directory, origin }, name);
  }
});

test("the kernel document names each directory once, on its root, before its script, and the kernel leaves for that origin", () => {
  assert.deepEqual(named(page), [{ value: "{{account_directory}}", at: page.indexOf("<html") }]);
  assert.equal(page.split("{{account_directory}}").length, 2);
  for (const directory of [...vector.rendered, "https://accounts.example.com:8443/a&b"]) {
    const served = page.replace("{{account_directory}}", escaped(directory));
    const [found, ...more] = named(served);
    assert.deepEqual([found?.value, more], [directory, []], directory);
    assert.ok((found?.at ?? Infinity) < served.indexOf("<script"), "before any script");
    assert.equal(served.indexOf("<script"), served.lastIndexOf("<script"), "one script");
    // Where the kernel goes to sign is where the app's reader says the account's pages are.
    assert.deepEqual(discovered(served), { directory, origin: pagesOf(directory, HOME) }, directory);
    assert.equal(pagesOf(directory, HOME), new URL(directory).origin);
  }
  // A home that names none, or what is no address the app would take, has nowhere to sign in.
  const refused = vector.pages.filter((page: { refused?: string }) => page.refused === "invalid").map((page: { html: string }) => named(page.html)[0]?.value);
  assert.ok(refused.some((value: string) => value === "http://cyfr.run") && refused.length >= 6);
  const LOCAL = "http://127.0.0.1:4780";
  const none = [...refused, "{{account_directory}}", "accounts.example.com", "//accounts.example.com", "https://cyfr.run#", "https://cyfr.run/a?", "https://cyfr.run/a#b", "https://cyfr.run/a/", "https://cyfr.run//", "http://localhost:1", "http://127.0.0.1.evil.example", "ftp://127.0.0.1"];
  for (const directory of none) for (const kernel of [HOME, LOCAL]) assert.equal(pagesOf(directory, kernel), "", `${directory} at ${kernel}`);

  // Plain http at this machine is named only by a home that is itself served so: tried on one machine, and nowhere else.
  assert.equal(pagesOf("http://127.0.0.1:4781", LOCAL), "http://127.0.0.1:4781");
  assert.equal(pagesOf("https://accounts.example.com", LOCAL), "https://accounts.example.com");
  for (const kernel of [HOME, "https://127.0.0.1", "https://127.0.0.1:4780", "http://localhost:4780", "http://home.example", "http://127.0.0.1.evil.example", "", "null"]) {
    assert.equal(pagesOf("http://127.0.0.1:4781", kernel), "", kernel);
  }
});
