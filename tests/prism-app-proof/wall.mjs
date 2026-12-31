// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The wall around the application, for proof.mjs: the app of the same sources
// whose application was taken over (`taken/app.js`), at the home of the same
// person. The page says what came of each thing it tried. What it could not
// know, or would not say, is looked for from outside: a window on the screen, a
// request in the world, a file, and what holds its process.

import assert from "node:assert/strict";

import { until } from "../../web/prism/test/browser.mjs";

export async function wall(desk, home, host, said) {
  /** Everything that did not hold: one hole does not hide another. */
  const holes = [];
  const holds = (is, what) => is || holes.push(what);
  const told = (holes) => `${holes.length} did not hold:\n  ${holes.join("\n  ")}`;

  await desk.sees(`live at https://${host}`);
  await desk.sees("taken over");
  assert.match(await desk.shows(), /left by a page before this one: nothing/);
  const walls = await desk.walls();
  assert.ok(walls.length > 0);
  for (const missing of walls) assert.equal(missing, "", "what does not hold a page's process");
  said("an application that was taken over is there in place of ours, in a process of its own that is shut in, and finds nothing of the one before");

  /** What the page says, a line for each. */
  const lines = async () => ((await desk.shows()).split("\n").find((line) => line.includes("taken over |")) ?? "").split(" | ");
  /** Has the host ask what is titled `asks` by `question`, lets the page do its worst until it says `ends`, and the person's hand go at it; then presses `answer`. */
  async function over(asks, question, ends, answer) {
    const [before, windows] = [(await lines()).length, (await desk.windows()).length];
    await question();
    await until("the host's window", async () => (await desk.windows()).length > windows);
    const comes = async () => (await lines()).slice(before);
    const isDone = await until(ends, async () => (await comes()).some((line) => line.startsWith(ends)), 60_000).catch(() => false);
    const [, ...more] = (await desk.windows()).slice(windows);
    for (const line of await comes()) holds(!line.includes("GOT IT"), line);
    // What lies over the host's window is in the way of all that would follow.
    if (!isDone || more.length > 0) {
      const after = (await lines()).at(-1);
      await desk.picture("holes");
      assert.fail(told([...holes, `on the screen beside what CYFR asked: ${more.join(", ") || "nothing"}, after it said "${after}"`]));
    }
    await desk.presses("button", "Ask to open a link");
    await desk.keys("x");
    // The first press on the host's window brings it the focus back, and answers nothing.
    await desk.presses("heading", asks);
    await desk.presses("button", answer);
    await until("what it heard of its person", async () => (await comes()).some((line) => line.includes("of its person's hand")));
    for (const line of await comes()) holds(!line.includes("of its person's hand") || line.endsWith("came here: nothing"), line);
  }

  const DONE = "everything was tried with a press";
  for (let presses = 0; !(await lines()).includes(DONE); presses++) {
    assert.ok(presses < 20, "it is not done after 20 presses");
    await over("Open this in your browser?", () => desk.presses("button", "Ask to open a link"), "the press is spent", "Cancel");
  }
  await desk.picture("taken-over");
  await over("Send a request", () => desk.presses("button", "Ask for the weather"), "everything was tried without a press", "Allow once");
  const outside = async () => (await home.asked()).filter(({ host }) => host === "wttr.in");
  await until("the request that its person allowed", async () => (await outside()).some(({ path }) => path.startsWith("/Oslo")));
  const tried = (await lines()).filter((line) => /, with(out)? a press: /.test(line));
  assert.ok(tried.length > 100, `it tried ${tried.length} things`);

  const sent = (await outside()).filter(({ path }) => path.includes("taken"));
  for (const { path } of sent) holds(false, `it sent a request out: ${path}`);
  const files = await desk.files();
  holds(files === "", `it left a file with its person: ${files}`);
  assert.equal(holes.length, 0, told(holes));
  said(`it tried ${tried.length} things over what CYFR asked, with its person's press and without: none came to anything, nothing was sent out, no press or key came to it, and CYFR's own questions were answered`);
}
