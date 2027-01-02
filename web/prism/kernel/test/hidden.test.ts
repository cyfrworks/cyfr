// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Every field of ours that takes a secret, wherever it stands: it is the one
// that `hidden` makes, which no browser offers to keep. A field that is new
// and says that it takes one is found here.

import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { test } from "node:test";

const WEB = new URL("../../../", import.meta.url);
const sources = ["prism/kernel/src/", "prism/kernel/static/", "prism/app/src/", "prism/app/static/", "prism/shared/src/", "account/src/"].flatMap((folder) =>
  readdirSync(new URL(folder, WEB), { recursive: true, encoding: "utf8" })
    .filter((name) => /\.(ts|js|mjs|html)$/.test(name))
    .map((name) => ({ path: `${folder}${name}`, text: readFileSync(new URL(`${folder}${name}`, WEB), "utf8") })),
);
/** What each source has of `pattern`, as its first group says it. */
const found = (pattern: RegExp) => sources.flatMap(({ path, text }) => [...text.matchAll(pattern)].map(([, said]) => `${path}: ${said}`));

test("a password's field is made in one place", () => {
  assert.deepEqual(found(/\btype\W{1,4}(password)\b/g), ["prism/kernel/src/form.ts: password"]);
});

test("what is labelled as a secret is known, and all but these takes one", () => {
  const labels = found(/\b(?:field|told)\(\s*["`]([^"`]*\b(?:secret|password|passcode|passphrase|token|key|code|pin|value)\b[^"`]*)["`]/gi);
  assert.deepEqual([...new Set(labels)].sort(), [
    "prism/kernel/src/forms.ts: API key",
    "prism/kernel/src/forms.ts: Client secret",
    "prism/kernel/src/forms.ts: Name of this value",
    "prism/kernel/src/forms.ts: Password or token",
    "prism/kernel/src/forms.ts: Signing secret",
    "prism/kernel/src/forms.ts: Token",
    "prism/kernel/src/forms.ts: Value",
  ]);
});

test("a recovery code is typed in sight, from paper, in a field of several lines that no browser keeps", () => {
  const tags = found(/(<(?:input|textarea)\b[^>]*\bid="[^"]*(?:secret|password|token|key|code)[^"]*"[^>]*>)/g);
  assert.deepEqual(tags.map((tag) => tag.replace(/ rows=.*/, "")).sort(), ['account/src/new.html: <textarea id="resume-code"', 'account/src/recover.html: <textarea id="code-input"']);
  for (const tag of tags) assert.match(tag, / autocomplete="off" .*spellcheck="false"/);
});
