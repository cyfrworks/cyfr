// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a function is given, as the page checks it: held to the vectors that
// whoever runs it is held to.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { fault, form, given } from "../src/given.ts";
import { Missing } from "../src/parts.ts";
import { type Page, page } from "./page.ts";

type Json = Record<string, any>;
/** A number that a page reads as another, or as one that is spelled otherwise: what it was is known to nobody here, and is turned away as it is typed. */
const SPELLED = "a number of another spelling";
const VECTORS = JSON.parse(readFileSync(new URL("../../../../contracts/vectors/json_form.json", import.meta.url), "utf8"), (_, value, { source }: { source?: string } = {}) => (typeof value === "number" && String(value) !== source ? SPELLED : value)) as Json;

test("a value is of a type here where it is for whoever runs the function", () => {
  let [accepted, refused] = [0, 0];
  for (const { type, schema, accept = [], refuse = [] } of VECTORS.types as Json[]) {
    if (schema === null) continue;
    assert.ok(form(type), JSON.stringify(type));
    for (const { json, text } of accept) {
      if (text !== undefined || JSON.stringify(json).includes(SPELLED)) continue;
      assert.equal(fault(type, json, "it"), undefined, `${JSON.stringify(type)} takes ${JSON.stringify(json)}`);
      accepted++;
    }
    for (const { json, text } of refuse) {
      if (text !== undefined || JSON.stringify(json).includes(SPELLED)) continue;
      assert.notEqual(fault(type, json, "it"), undefined, `${JSON.stringify(type)} does not take ${JSON.stringify(json)}`);
      refused++;
    }
  }
  assert.ok(accepted > 60 && refused > 60, `${accepted} and ${refused}`);
});
test("what has to be there and is plain has a field, and the rest begins with what its reagent shows", () => {
  page();
  const subject = { variant: { name: "subject", cases: [{ name: "pull-request", type: "u32" }, { name: "branch", type: "string" }] } };
  const watch = { name: "api#watch", params: [{ name: "repository", type: "string" }, { name: "follow", type: subject }, { name: "often", type: "u8" }, { name: "all", type: "bool" }, { name: "state", type: { enum: { name: "state", cases: [{ name: "passed" }, { name: "failed" }] } } }, { name: "workflow", type: { option: "string" } }] };
  const example = { repository: "python/cpython", follow: { branch: "main" }, workflow: "Tests" };
  const made = given(watch, undefined, example);
  const labels = (made.elements as unknown as Page[]).map((one) => one.tagged("span")[0]?.textContent);
  assert.deepEqual(labels, ["repository", "often", "all", "state", "And with"]);
  const [repository, often, all, state, more] = (made.elements as unknown as Page[]).map((one) => one.tagged("input", "select", "textarea")[0]) as [Page, Page, Page, Page, Page];
  // Nothing that has to be there is sent as somebody else's.
  assert.deepEqual([repository.value, repository.getAttribute("placeholder"), JSON.parse(more.value)], ["", "python/cpython", { follow: { branch: "main" } }]);
  assert.match(made.elements.at(-1)?.textContent ?? "", /follow: \{"pull-request": number\} or \{"branch": text\}\. workflow, which may be left out: text\./);
  const fails = (why: RegExp) => assert.throws(() => made.read(), (error) => error instanceof Missing && why.test(error.refusal.message));
  fails(/^repository is missing/);
  repository.value = "me/mine";
  often.value = "256";
  fails(/^often has to be a whole number from 0 to 255/);
  often.value = "5";
  fails(/^all is missing/);
  all.value = "false";
  state.value = "failed";
  for (const [typed, why] of [['{"follow": {"branch": 1}}', /^follow, branch, has to be text/], ['{"follow": {"tag": "x"}}', /^follow has to be \{"pull-request"/], ["{}", /^follow is missing/], ['{"follow": {"branch": "x"}, "of": 1}', /^of is nothing it takes/], ["{", /cannot be read/]] as const) {
    more.value = typed;
    fails(why);
  }
  more.value = '{"follow": {"pull-request": 7}}';
  assert.deepEqual(made.read(), { follow: { "pull-request": 7 }, repository: "me/mine", often: 5, all: false, state: "failed" });
  // Where its reagent shows nothing it begins with the first there is.
  const bare = given(watch, undefined).elements.at(-1) as unknown as Page;
  assert.deepEqual(JSON.parse((bare.tagged("textarea")[0] as Page).value), { follow: { "pull-request": 0 } });
  assert.equal(given({ name: "api#ping" }, undefined).elements[0]?.textContent, "api#ping is given nothing.");
  // What a webhook starts is given what was sent, though its person fills nothing in.
  const hook = { name: "api#hook", params: [{ name: "webhook", type: "string" }] };
  assert.equal(given(hook, undefined, {}, "webhook").elements[0]?.textContent, "api#hook is given the delivery, and nothing else.");
});

test("an argument that is given twice is said, and neither of the two is taken", () => {
  page();
  const fetch = { name: "api#fetch", params: [{ name: "url", type: "string" }, { name: "method", type: { option: "string" } }] };
  const { elements, read } = given(fetch, undefined);
  const [url, more] = (elements as unknown as Page[]).map((one) => one.tagged("textarea")[0]) as [Page, Page];
  url.value = "https://a.example/";
  more.value = '{"url": "https://b.example/", "method": "post"}';
  assert.throws(read, (error) => error instanceof Missing && /^url is given twice/.test(error.refusal.message));
  more.value = '{"method": "post"}';
  assert.deepEqual(read(), { method: "post", url: "https://a.example/" });
});

test("a text keeps its lines, and one that may itself be none is written so that the two are told apart", () => {
  page();
  const write = { name: "api#write-text", params: [{ name: "content", type: "string" }, { name: "n", type: { option: { option: "u32" } } }] };
  const { elements, read } = given(write, undefined);
  const [content, more] = (elements as unknown as Page[]).map((one) => one.tagged("textarea")[0]) as [Page, Page];
  content.value = "line one\nline two\n";
  assert.deepEqual(read(), { content: "line one\nline two\n" });
  assert.match(elements[1]?.textContent ?? "", /n, which may be left out: \{"some": number or null\}\./);
  for (const [typed, why] of [['{"n": 5}', /^n has to be \{"some": number or null\} or null/], ['{"n": {"some": "a"}}', /^n, some, has to be a whole number/], ['{"n": {"some": 1, "more": 2}}', /^n has to be/]] as const) {
    more.value = typed;
    assert.throws(read, (error) => error instanceof Missing && why.test(error.refusal.message));
  }
  for (const n of [null, { some: null }, { some: 5 }]) {
    more.value = JSON.stringify({ n });
    assert.deepEqual(read(), { content: "line one\nline two\n", n });
  }
  // What was there and nobody touches goes back with the line ends it had, which no browser shows.
  const is = { content: "a\r\nb\r\n" };
  const kept = given(write, is);
  assert.deepEqual([kept.isUntouched(), kept.read()], [true, is]);
});
