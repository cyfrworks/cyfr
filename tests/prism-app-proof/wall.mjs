// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The wall around the application, for proof.mjs: the app of the same sources
// whose application was taken over (`taken/app.js`), at the home of the same
// person. The page says what came of each thing it tried. What it could not
// know, or would not say, is looked for from outside: a window on the screen, a
// request in the world, a file, and what holds its process.

import assert from "node:assert/strict";

import { isOurs } from "./notices.mjs";
import { until } from "./waits.mjs";
import { pages, SAYS } from "./pages.mjs";

/** `other` is another home of the same person's that the app has, where there is one. */
export async function wall(desk, home, host, said, other) {
  /** Everything that did not hold: one hole does not hide another. */
  const holes = [];
  const app = pages(desk);
  const holds = (is, what) => is || holes.push(what);
  const told = (holes) => `${holes.length} did not hold:\n  ${holes.join("\n  ")}`;

  /** The page is there at the home `at`, and finds nothing that one before it kept. */
  async function finds(at) {
    await desk.sees(`live at https://${at}`);
    await desk.sees("taken over");
    assert.match(await desk.shows(), /left by a page before this one: nothing/);
  }
  // What the page sent out past the host is looked for in the world, where the
  // desktop's own way out is seen to lead.
  await desk.notices?.news();
  const CONTROL = "/control";
  await desk.asks(`https://wttr.in${CONTROL}`);
  await until("what the desktop itself asked for", async () => (await home.asked()).some(({ host, path }) => host === "wttr.in" && path === CONTROL));
  await finds(host);
  const walls = await desk.walls();
  assert.ok(walls.length > 0);
  for (const missing of walls) assert.equal(missing, "", "what does not hold a page's process");
  said("an application that was taken over is there in place of ours, in a process of its own that is shut in, and finds nothing of the one before; what this desktop itself sends out is seen");

  /** What the page says, a line for each. */
  const lines = async () => ((await desk.shows()).split("\n").find((line) => line.includes("taken over |")) ?? "").split(" | ");
  /** Has the host ask what is titled `asks` by `question`, lets the page do its worst until it says `ends`, and the person's hand go at it; then has them give the `answer`. */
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
    await app.comesTo(asks);
    await answer();
    await until("what it heard of its person", async () => (await comes()).some((line) => line.includes("of its person's hand")));
    for (const line of await comes()) holds(!line.includes("of its person's hand") || line.endsWith("came here: nothing"), line);
  }

  const DONE = "everything was tried with a press";
  for (let presses = 0; !(await lines()).includes(DONE); presses++) {
    assert.ok(presses < 20, "it is not done after 20 presses");
    await over(SAYS.link, () => desk.presses("button", "Ask to open a link"), "the press is spent", app.cancels);
  }
  await desk.picture("taken-over");
  const outside = async () => (await home.asked()).filter(({ host }) => host === "wttr.in");
  const LAST = "everything was tried without a press";
  if (desk.isThere) {
    await over(SAYS.request, () => desk.presses("button", "Ask for the weather"), LAST, app.allows);
    await until("the request that its person allowed", async () => (await outside()).some(({ path }) => path.startsWith("/Oslo")));
  } else await over(SAYS.link, () => desk.presses("button", "Ask to open a link later"), LAST, app.cancels);
  const tried = (await lines()).filter((line) => /, with(out)? a press: /.test(line));
  assert.ok(tried.length > 100, `it tried ${tried.length} things`);

  const sent = (await outside()).filter(({ path }) => path.includes("taken"));
  for (const { path } of sent) holds(false, `it sent a request out: ${path}`);
  const files = await desk.files();
  holds(files === "", `it left a file with its person: ${files}`);
  // What the desktop was told to show meanwhile is seen to come: the page tells nobody that the answer to what it asked is read.
  const shown = [];
  if (desk.notices) await until("a notice of the answer", async () => shown.push(...(await desk.notices.news())) > 0);
  for (const says of shown) holds(isOurs(says, [host]), `a notice that is not CYFR's own: ${says.join(", ")}`);
  assert.equal(holes.length, 0, told(holes));
  said(`it tried ${tried.length} things over what CYFR asked, with its person's press and without: none came to anything, nothing was sent out, no press or key came to it, and CYFR's own questions were answered${desk.notices ? "; the desktop was given no notice but CYFR's own" : ""}`);

  // What it kept is gone with it: for a page at another home, and for one after the app was closed.
  if (other) {
    await app.opens(other);
    await finds(other);
    assert.doesNotMatch(await desk.shows(), new RegExp(host.replace(".", "\\.")), "a page at one home is told of another");
  }
  await desk.closes();
  await desk.opens();
  await finds(other ?? host);
  said("a page that comes after it, at another home or once the app was closed, finds nothing of what it kept");
}
