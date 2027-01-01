// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What the build takes of a drawing for the faces of a crew: shapes in plain
// colours, written anew, and a drawing with anything else in it fails the
// build and is named.

import assert from "node:assert/strict";
import { cp, mkdir, mkdtemp, readFile, readdir, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { pathToFileURL } from "node:url";

// It is written in plain JavaScript, and says no types.
const { drawings, read } = await import(new URL("../drawings.mjs", import.meta.url).href);

const HEAD = 'xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512" data-place="canvas"';
const drawing = (inside: string, more = "") => `<svg ${HEAD}${more}>${inside}</svg>\n`;

test("the control: a drawing of shapes is read, with the paint of its svg", () => {
  const { attributes, children } = read(drawing('<g fill="none"><path d="M0 0L1 1" stroke="var(--glow, #55d5ef)" data-from="48"/></g>', ' data-main="#82384c" stroke-linecap="round"'), "hat/cap.svg");
  assert.deepEqual([attributes, children.length], [[["stroke-linecap", "round"]], 1]);
});

test("a drawing with anything more in it than shapes in plain colours is refused by its name", () => {
  for (const [what, text] of [
    ["script", drawing("<script>alert(1)</script>")],
    ["handler", drawing('<path d="M0 0" onload="alert(1)"/>')],
    ["link", drawing('<a href="https://evil.example"><path d="M0 0"/></a>')],
    ["picture", drawing('<image href="https://evil.example/x.png"/>')],
    ["reference", drawing('<path d="M0 0" fill="url(#x)"/>')],
    ["address in a shape", drawing('<path d="url(https://evil.example)"/>')],
    ["stylesheet", drawing("<style>path{fill:red}</style>")],
    ["style", drawing('<path d="M0 0" style="fill:red"/>')],
    ["colour nobody knows", drawing('<path d="M0 0" fill="var(--other, #000000)"/>')],
    ["text", drawing("<g>words</g>")],
    ["comment", drawing("<!-- words -->")],
    ["shape that is left open", `<svg ${HEAD}><g></svg>`],
    ["second drawing", drawing("") + drawing("")],
    ["place of its own", drawing("").replace("0 0 512 512", "0 0 24 24")],
    ["attribute without its marks", drawing("<path d=M0/>")],
  ] as const) assert.throws(() => read(text, "hat/cap.svg"), /^Error: hat\/cap\.svg /, what);
});

test("the faces are drawn from the one version of the scroll there is", async (t) => {
  const scroll = await mkdtemp(join(tmpdir(), "prism-scroll-"));
  t.after(() => rm(scroll, { recursive: true, force: true }));
  const at = pathToFileURL(`${scroll}/`);
  await assert.rejects(drawings(at), /holds 0 versions/);
  for (const version of ["1.0.0", "1.0.1"]) await mkdir(join(scroll, version));
  await assert.rejects(drawings(at), /holds 2 versions/);
});

test("a set whose colour is anything but six hexadecimal digits fails the build, and so does a name that is no name", async (t) => {
  const real = new URL("../../../seed/entries/local/s/cyfr/", import.meta.url);
  const [version] = await readdir(real);
  for (const [what, spoils] of [
    ["a swatch", (set: any) => void (set.swatches[0].colour = "red")],
    ["a swatch without a name", (set: any) => void (set.swatches[0] = "#82384c")],
    ["a light", (set: any) => void (set.arcane.swatches[1].colour = "#55d5ef\"/><script>")],
    ["a light's title", (set: any) => void (set.arcane.swatches[1].title = "<b>Sky</b>")],
    ["a fur", (set: any) => void (set.palette.choices[0].colours.fur = "url(#x)")],
    ["an upper-case colour", (set: any) => void (set.swatches[0].colour = "#82384C")],
    ["a fur's name", (set: any) => void (set.palette.choices[0].name = "Logo tan")],
  ] as const) {
    const scroll = await mkdtemp(join(tmpdir(), "prism-set-"));
    t.after(() => rm(scroll, { recursive: true, force: true }));
    await cp(new URL(`${version}/skills/avatars/`, real), join(scroll, "1.0.0/skills/avatars"), { recursive: true });
    const record = join(scroll, "1.0.0/skills/avatars/set.json");
    const set = JSON.parse(await readFile(record, "utf8"));
    spoils(set);
    await writeFile(record, JSON.stringify(set));
    await assert.rejects(drawings(pathToFileURL(`${scroll}/`)), /^Error: set\.json /, what);
  }
});
