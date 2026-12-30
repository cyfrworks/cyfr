// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict";
import { test } from "node:test";

import { Drafts } from "../src/drafts.ts";

/** A host that holds `most` letters. */
function host(most = Infinity) {
  let held = "";
  const drafts = new Drafts({ draft: (text) => text.length <= most && ((held = text), true) });
  return { drafts, held: () => held };
}
const words = (text: string) => ({ text, aside: false, files: [] });

test("files stay with the words they go with, for as long as the page is open, and the host is given the words alone", () => {
  const { drafts, held } = host();
  const files = [{ name: "a.txt", media_type: "text/plain", base64: "aGk=" }];
  drafts.of("one").keep({ ...words("see this"), files });
  drafts.of("two").keep({ ...words(""), files });
  assert.deepEqual([drafts.of("one").read()?.files, drafts.of("two").read()?.files, held()], [files, files, '[["one","see this",false]]']);
  drafts.of("one").keep(words(""));
  assert.deepEqual([drafts.of("one").read(), held()], [undefined, ""]);
});

test("where the host holds less than all of them, those written longest ago are not held", () => {
  const { drafts, held } = host(40);
  for (const thread of ["one", "two", "one", "three"]) drafts.of(thread).keep(words(`in ${thread}`));
  assert.equal(held(), '[["three","in three",false]]');
  assert.equal(drafts.of("two").read()?.text, "in two");
  // One that is more than it holds leaves nothing that was written before in its place.
  drafts.of("four").keep(words("x".repeat(60)));
  assert.equal(held(), "");
});

test("what the host held in another shape is taken for no words", () => {
  for (const held of ["half a thought", "{}", '["one"]', '[["one",1,false]]', '[["one","text"]]']) {
    const { drafts } = host();
    drafts.restore(held);
    assert.equal(drafts.of("one").read(), undefined, held);
  }
});
