// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What the desktop is told to show of the app on Linux, its notices and the
// number at its icon, for proof.mjs. `notices.py` stands in for what shows them
// there, and writes down what it is told. A Mac and a Windows of GitHub's show
// nobody a notice.

import assert from "node:assert/strict";

import { pages, SAYS } from "./pages.mjs";
import { until } from "./waits.mjs";

const TOLD = "/tmp/notices";
/** What CYFR says of itself: that it has something to say, as where it asks them to sign in, that they are signed in, and that something is asked. */
const WORD = ["CYFR", SAYS.word];
const SIGNED_IN = ["CYFR", SAYS.signedInAgain];
const ASKS = ["CYFR", "A card is waiting for you."];
/** The window in which it asks that, as a hand tells of it. The app's own has the CYFR's name in its title. */
export const ASKING = "prism: CYFR";
/** What it says of an answer in a thread of its person's own, which is as little as it says of anything that a home has. */
export const ANSWERED = (host) => [host, "New message."];

/** Whether what a notice says is one of these, as whoever took the application over would word none. */
export const isOurs = (says, hosts) => [WORD, ASKS, ...hosts.map(ANSWERED)].some((own) => own.join() === says.join());

/** Has the desktop show its notices so, and answers what its person has of them. */
export async function shown({ root, ada, text }) {
  await ada("--unit=notices", "python3", "/notices.py", TOLD);
  const told = async () => (await text(root(`cat ${TOLD}`))).split("\n").filter(Boolean).map((line) => JSON.parse(line));
  await until("what shows notices", () => told().catch(() => undefined));
  const given = async () => (await told()).flatMap(({ gives }) => (gives ? [gives] : []));
  let looked = 0;
  return {
    /** What each says, by its title and its words, that was given since this was last asked. */
    async news() {
      const all = await given();
      return all.slice(looked, (looked = all.length)).map(([, ...says]) => says);
    },
    /** Those that stand, each with its number before what it says. */
    async standing() {
      const taken = (await told()).map(({ takes }) => takes);
      return (await given()).filter(([number]) => !taken.includes(number));
    },
    icon: async () => (await told()).findLast((it) => "icon" in it)?.icon ?? 0,
    presses: (number) => ada("--pipe", "--wait", "busctl", "--user", "call", "org.freedesktop.Notifications", "/org/freedesktop/Notifications", "test.Presses", "Press", "u", `${number}`),
  };
}

/** The one notice that stands, once one does, which says `what`. */
export async function one({ notices }, what) {
  const [[number, ...says], ...more] = await until(`the notice: ${what.join(", ")}`, async () => ((all) => all.length > 0 && all)(await notices.standing()));
  assert.deepEqual([says, more], [what, []]);
  return number;
}

/** They hear of the app, which is not in front, by the one notice of it, which says `what`. */
export const hears = (desk, what) => one(desk, ["CYFR", what]);

/**
 * Nobody's press started the app, and they heard that it is there. Where the
 * browser handed on no press as they came back, they heard so again, and else
 * of nothing. Each was gone as they came.
 */
export async function ready({ notices, isHandedOn }, said) {
  await until("no notice any more", async () => (await notices.standing()).length === 0);
  assert.deepEqual(await notices.news(), isHandedOn ? [WORD] : [WORD, WORD]);
  said(`the desktop says that CYFR has something for them as nobody's press started it${isHandedOn ? "" : ", and as the browser hands on none"}, and no more once its person has come`);
}

/** They signed in again, and heard that they are signed in where they were at the browser yet, and else of nothing. */
export async function openAgain({ notices, isHandedOn }) {
  await until("no notice any more", async () => (await notices.standing()).length === 0);
  assert.deepEqual(await notices.news(), isHandedOn ? [] : [SIGNED_IN]);
}

/** Their Aqua answered at `host`, which is not shown: they go there by the notice of that, and may write at once. */
export async function answered(desk, host, said) {
  const { notices } = desk;
  const shows = async () => (await desk.shows()).split("\n");
  const number = await one(desk, ANSWERED(host));
  assert.deepEqual([await notices.news(), await notices.icon()], [[ANSWERED(host)], 1]);
  await until("the title saying that something is new", async () => (await shows()).some((line) => line.startsWith("frame: ") && line.endsWith(SAYS.newElsewhere)));
  await notices.presses(number);
  await desk.sees(SAYS.live(host));
  await desk.sees(SAYS.named(host));
  await until("nothing new any more", async () => (await notices.icon()) === 0);
  assert.deepEqual([await notices.standing(), await notices.news()], [[], []]);
  await desk.writes("Thanks");
  await until("their answer in the message", async () => (await shows()).some((line) => line.startsWith("entry: Message") && line.endsWith("Thanks")));
  await desk.picture("come-by-a-notice");
  await desk.keys("ctrl+a", "BackSpace");
  await until("nothing unsent", async () => !(await shows()).some((line) => line.startsWith("entry: ") && line.endsWith("Thanks")));
  said("the desktop tells of a new message at that home, and not what it says, and the title that something is new; a press on the notice leads there, what they type goes into their message, and once it is seen nothing is new");
}

/** Something is asked while they are at their browser, by `asks`: no window of CYFR's comes before them, and they hear of it. */
export async function asksElsewhere(desk, asks, said) {
  const { notices } = desk;
  const app = pages(desk);
  await desk.goesToBrowser();
  const { front } = await desk.before();
  await asks();
  await one(desk, ASKS);
  assert.deepEqual([await notices.news(), await notices.icon()], [[ASKS], 1]);
  assert.equal((await desk.before()).front, front, "they are at their browser still");
  // The app says so too, in a line that is not seen, for whoever hears it: its page is dimmed and has no words for it.
  await app.saysThatACardIsOpen();
  assert.ok(!(await desk.shows()).includes(SAYS.request), "what is asked waits for them");
  await desk.picture("asked-elsewhere");
  await desk.goesToApp();
  await until("the keyboard at the window that asks", async () => (await desk.before()).front === ASKING);
  await desk.sees(SAYS.request);
  await until("nothing asked of them elsewhere", async () => (await notices.standing()).length === 0);
  await app.allows();
  said("what is asked while they are at their browser comes before nobody: the desktop says that CYFR waits for an answer, and not for what, and so does the app to whoever hears its page, and that is gone as they come");
}
