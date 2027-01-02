// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A long thread in a real browser. What it costs is held by counts and by no
// clock: each line is put in once, and the thread is drawn no more often than
// the screen is. What it keeps: the end stays the end, and whoever reads
// further up stays at the line they read, whatever comes and wherever they
// go, also where the thread is read from its start because they fell behind;
// what they selected stays selected; every line is found; an answer that they
// are writing there stays under their hands; and a picture that they send is
// seen whole.
//
//   node build.mjs && node test/long.mjs                   this machine's Chrome
//   ENGINE=firefox node test/long.mjs                      Playwright's Firefox
//   ENGINE=webkit node test/long.mjs                       Playwright's WebKit

import assert from "node:assert/strict";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { ME } from "../kernel/test/stub-roster.ts";
import { click, proof } from "./browser.mjs";
import { ENGINE, engine } from "./engines.mjs";
import { APP, person } from "./person.mjs";

const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(login)?(#.*)?$/;
const LINES = 400;
/** Of many heights, so that no guess of how high one is holds for all. */
const BODIES = [
  "Yes, please.",
  "I read the three quotes. The second is the cheapest, and it leaves out the tiles.",
  "Here is what I found:\n\n- **Oak**: 2,400\n- *Beech*: 1,900\n- Pine: `1,150`\n\nI would take the beech.",
  "The letter is written. It asks for the deposit back by the end of the month, names the two repairs that were agreed on in March, and has both invoices with it. Read it once more before it goes out.\n\n```\nDear Mr. Ott,\n\nthe flat was handed over on 2 March.\n```\n\nShall I send it today, or do you want to look at it tonight? I can also put it among your files.",
];
let passed = 0;
const step = (what) => console.log(`ok  ${++passed}  ${what}`);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

await proof(async (keep) => {
  const home = keep(await stubHome({ dist: fileURLToPath(new URL("../dist", import.meta.url)) }));
  const page = keep(await engine());
  await page.resize(1280, 860);
  await page.goto(`${home.origin}/login`);
  await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
  await page.call(KERNEL, click, "button", "Sign in");
  const { sign, pressOnceFree } = person(page, KERNEL);
  await sign();
  await page.waitFor(APP, "today's thread", () => document.querySelector(".composer textarea") !== null);

  // ── it opens ────────────────────────────────────────────────
  assert.equal(await page.call(APP, click, ".rail button", "Entries"), true);
  await page.waitFor(APP, "the entries", () => document.querySelector(".said") === null);
  const from = Date.now() - LINES * 60_000;
  const says = (nth, body = `${BODIES[nth % BODIES.length]}${nth % 50 === 7 ? ` The word is marigold-${nth}.` : ""}`) => home.say({ message: { id: `msg_${nth}`, at: from + nth * 60_000, author: nth % 4 === 0 ? { person: ME } : { aqua: ME }, body } });
  /** A turn that was begun right before `at` has ended. */
  const ends = (at, thread) => home.say({ turn: { id: `trn_${(at - 1000).toString(16).padStart(12, "0").replace(/^.{8}/, "$&-")}-7000-8000-000000000001`, state: "answered" } }, thread);
  for (let nth = 0; nth < LINES; nth++) says(nth);
  // From before the thread is there: each line that is put in or taken out, in how many goes, and how often the screen was drawn meanwhile.
  await page.call(APP, () => {
    const seen = (globalThis.seen = { added: 0, removed: 0, goes: 0, frames: 0, since: performance.now() });
    const counts = (log) => new MutationObserver((changes) => {
      seen.goes++;
      for (const { addedNodes, removedNodes } of changes) [seen.added, seen.removed] = [seen.added + addedNodes.length, seen.removed + removedNodes.length];
    }).observe(log, { childList: true });
    const looks = new MutationObserver(() => {
      const log = document.querySelector(".said");
      if (!log) return;
      looks.disconnect();
      seen.added = log.children.length;
      counts(log);
    });
    looks.observe(document.querySelector("main"), { childList: true });
    const frame = () => (seen.frames++, requestAnimationFrame(frame));
    requestAnimationFrame(frame);
  });
  await page.call(APP, () => [...document.querySelectorAll(".thread-link")].find((made) => made.textContent.includes("Today")).click());
  await page.waitFor(APP, "every line", (lines) => document.querySelectorAll(".said > li").length === lines, LINES);
  await sleep(400);
  const opened = await page.call(APP, () => ({ ...globalThis.seen, took: performance.now() - globalThis.seen.since }));
  assert.deepEqual([opened.added, opened.removed], [LINES, 0], "each line is put in once");
  // Where the screen is drawn more seldom than four times a second, a clock draws as often as that.
  assert.ok(opened.goes <= opened.frames + Math.ceil(opened.took / 250) + 1 && opened.goes < LINES / 2, `drawn ${opened.goes} times in ${opened.frames} frames and ${Math.round(opened.took)} ms`);
  const end = () => {
    const log = document.querySelector(".said");
    const last = log.lastElementChild.getBoundingClientRect();
    const box = log.getBoundingClientRect();
    return { at: log.scrollHeight - log.scrollTop - log.clientHeight < 2, seen: last.bottom <= box.bottom + 1 && last.bottom > box.top };
  };
  assert.deepEqual(await page.call(APP, end), { at: true, seen: true });
  step(`a thread of ${LINES} opens at its end, with each line put in once, and drawn no more often than the screen is`);

  // ── one more ────────────────────────────────────────────────
  await page.call(APP, () => {
    const line = document.querySelector(".said").children[390];
    Object.assign(globalThis, { line, word: line.querySelector("p") ?? line });
    getSelection().selectAllChildren(globalThis.word);
  });
  const selected = () => [globalThis.line.isConnected, getSelection().toString() !== "" && globalThis.word.contains(getSelection().anchorNode)];
  const more = async (nth, body) => {
    const had = await page.call(APP, () => Object.assign(globalThis.seen, { added: 0, removed: 0 }) && document.querySelectorAll(".said > li").length);
    says(nth, body);
    await page.waitFor(APP, "the next line", (lines) => document.querySelectorAll(".said > li").length === lines, had + 1);
    await sleep(150);
    return page.call(APP, () => [globalThis.seen.added, globalThis.seen.removed]);
  };
  assert.deepEqual(await more(LINES, BODIES[3]), [1, 0]);
  assert.deepEqual([await page.call(APP, end), await page.call(APP, selected)], [{ at: true, seen: true }, [true, true]]);
  step("one more line is the one that is put in: the end stays the end, and what was selected stays selected");

  // ── further up ──────────────────────────────────────────────
  /** The line in the middle of what is in view: which it is, and where it stands. */
  const reads = () => {
    const log = document.querySelector(".said");
    const box = log.getBoundingClientRect();
    const lines = [...log.children];
    const nth = lines.findIndex((line) => line.getBoundingClientRect().bottom > box.top + box.height / 2);
    return { nth, top: lines[nth].getBoundingClientRect().top };
  };
  const stands = (nth) => document.querySelector(".said").children[nth].getBoundingClientRect().top;
  /** Goes up by `goes` turns of a wheel: what is read then moves by as much, and by nothing of itself. */
  const climbs = async (goes) => {
    const jumps = [];
    for (let go = 0; go < goes; go++) {
      const { nth, top } = await page.call(APP, reads);
      await page.call(APP, () => void (document.querySelector(".said").scrollTop -= 300));
      await sleep(40);
      jumps.push(Math.round((await page.call(APP, stands, nth)) - top - 300));
    }
    assert.ok(jumps.every((jump) => Math.abs(jump) <= 2), `what is read moves by itself: ${jumps.join(" ")}`);
  };
  await climbs(50);
  const held = await page.call(APP, reads);
  for (let nth = 1; nth < 6; nth++) assert.deepEqual(await more(LINES + nth, BODIES[nth % 4]), [1, 0]);
  assert.ok(Math.abs((await page.call(APP, stands, held.nth)) - held.top) <= 1, "what comes moves nobody who reads further up");
  assert.equal(await page.call(APP, () => document.querySelector(".said-below").checkVisibility()), true);
  step("whoever goes further up stays at the line they read, as they go and as more is said");

  // ── what gets its height later ──────────────────────────────
  // Each goes by the wheel, as a person does.
  const rect = (selector) => {
    const { x, y, width, height } = document.querySelector(selector).getBoundingClientRect();
    return [x, y, width, height];
  };
  const [[frameX, frameY], [x, y, width, height]] = [await page.call(KERNEL, rect, "iframe"), await page.call(APP, rect, ".said")];
  /** Turns the wheel over the middle of the messages, or `high` up in them, and waits until that was drawn: a busy machine draws seldom. */
  const turns = async (by, high = height / 2) => {
    await page.turns(frameX + x + width / 2, frameY + y + high, by);
    await draws();
  };
  const draws = () => page.call(APP, async () => {
    for (let frame = 0; frame < 2; frame++) await new Promise(requestAnimationFrame);
  });
  /** Has the line at `nth` get higher by 220 pixels, or by 8 again and again until it is told to end. */
  const grows = (nth, isSteady) => {
    const made = document.querySelector(".said").children[nth].appendChild(document.createElement("div"));
    let high = isSteady ? 0 : 220;
    made.style.height = `${high}px`;
    if (isSteady) globalThis.growing = setInterval(() => (made.style.height = `${(high += 8)}px`), 100);
  };
  // A picture above what they read: the browser holds their line, where the page never told it to hold none. WebKit ends that for good where the
  // thread is measured while a scroll is told of and something in it waits to be laid out. So something does with each: an empty piece of the last line.
  const holds = () => getComputedStyle(document.querySelector(".said")).overflowAnchor;
  const waits = () => document.addEventListener("scroll", ({ target }) => target.lastElementChild?.append(document.createElement("i")), true);
  await page.call(APP, waits);
  for (let turn = 0; turn < 4; turn++) await turns(-110);
  await sleep(500);
  await draws();
  const quiet = await page.call(APP, reads);
  const told = [await page.call(APP, holds)];
  // One that is out of sight: where a line that is in view gets higher, what is under it moves.
  const first = await page.call(APP, () => {
    const log = document.querySelector(".said");
    return [...log.children].findIndex((line) => line.getBoundingClientRect().bottom > log.getBoundingClientRect().top);
  });
  await page.call(APP, grows, first - 2);
  await draws();
  const shift = (await page.call(APP, stands, quiet.nth)) - quiet.top;
  assert.ok(Math.abs(shift) <= 1, `a picture above what they read moves it by ${shift}`);
  // And at the end, where they go up by a few pixels at a time as something there grows.
  await page.call(APP, () => document.querySelector(".said-below").click());
  await sleep(200);
  assert.deepEqual([...told, await page.call(APP, holds)], ["auto", "auto"]);
  await page.call(APP, grows, (await page.call(APP, () => document.querySelectorAll(".said > li").length)) - 1, true);
  for (let turn = 0; turn < 60; turn++) await turns(-4);
  await sleep(300);
  await page.call(APP, () => clearInterval(globalThis.growing));
  const away = await page.call(APP, () => Math.round(document.querySelector(".said").scrollHeight - document.querySelector(".said").scrollTop - document.querySelector(".said").clientHeight));
  assert.ok(away > 200, `they are ${away} from the end`);
  step("whoever reads further up stays at their line as a picture above it comes, and whoever goes up slowly gets away, whatever grows");

  // ── found ───────────────────────────────────────────────────
  /** Searches as the browser does, and goes to what it found. */
  const finds = (word) => {
    getSelection().removeAllRanges();
    const isFound = find(word);
    getSelection().anchorNode?.parentElement?.scrollIntoView({ block: "center" });
    return isFound;
  };
  const isSeen = (word) => {
    const box = document.querySelector(".said").getBoundingClientRect();
    const at = getSelection().getRangeAt(0).getBoundingClientRect();
    return getSelection().toString() === word && at.top >= box.top && at.bottom <= box.bottom;
  };
  for (const nth of [7, 207, 357]) {
    assert.equal(await page.call(APP, finds, `marigold-${nth}`), true, `marigold-${nth}`);
    await sleep(150);
    assert.equal(await page.call(APP, isSeen, `marigold-${nth}`), true, `marigold-${nth}, in view`);
  }
  step("a word is found in a line that was out of sight, and brought into view");

  await page.call(APP, () => document.querySelector(".said-below").click());
  await sleep(200);
  assert.deepEqual(await page.call(APP, end), { at: true, seen: true });
  step("and one press leads back to the end");

  // ── read from its start ─────────────────────────────────────
  const lines = () => page.call(APP, () => document.querySelectorAll(".said > li").length);
  /** Until all of it is there again, with `gone` lines less. */
  const anew = async (gone = 0) => {
    const has = (await lines()) - gone;
    await page.call(APP, () => document.querySelectorAll(".said > li").forEach((line) => line.setAttribute("data-before", "")));
    home.fallBehind();
    await page.waitFor(APP, "every line, drawn anew", (has) => document.querySelectorAll(".said > li:not([data-before])").length === has && document.querySelector("[data-before]") === null, has);
    await sleep(200);
  };
  // As most threads are: a turn ends after an Aqua's word, which is another line once that is known.
  for (let nth = LINES + 6; nth < LINES + 106; nth++) {
    says(nth);
    if (nth % 4 === 3) ends(from + nth * 60_000);
  }
  await page.waitFor(APP, "the lines with their turns", (lines) => document.querySelectorAll(".said > li").length === lines, LINES + 106);
  await anew();
  assert.deepEqual(await page.call(APP, end), { at: true, seen: true });
  await climbs(30);
  const further = await page.call(APP, reads);
  await anew();
  assert.ok(Math.abs((await page.call(APP, stands, further.nth)) - further.top) <= 1, "the line that is read stands where it stood");
  assert.equal(await page.call(APP, () => document.querySelector(".said-below").checkVisibility()), false, "nothing is new to them");
  await climbs(3);
  // So is what they read of a file, and a line that comes moves neither.
  const file = Array.from({ length: 200 }, (_, nth) => `line ${nth}`).join("\n");
  home.say({ message: { id: "msg_01a09fee-045b-770b-b745-a62792bb87b1", at: Date.now(), author: { person: ME }, body: "The list." } }, undefined, [{ name: "list.txt", media_type: "text/plain", base64: Buffer.from(file).toString("base64") }]);
  await page.call(APP, () => document.querySelector(".said-below").click());
  await page.waitFor(APP, "the keyboard at Show", () => {
    const show = [...document.querySelectorAll("figure button")].find((made) => made.textContent === "Show");
    show?.focus();
    return show !== undefined && document.activeElement === show;
  });
  await page.type("\n");
  await page.waitFor(APP, "the file, and the keyboard where it was", () => document.querySelector("figure pre") !== null && document.activeElement.textContent === "Hide");
  const filed = () => {
    const text = document.querySelector("figure pre");
    return [Math.round(text.scrollTop), Math.round(text.getBoundingClientRect().top)];
  };
  await page.call(APP, () => void (document.querySelector("figure pre").scrollTop = 1500));
  // Over the line before the file: over its text the wheel would move that.
  await turns(-150, 20);
  await sleep(300);
  const open = await page.call(APP, filed);
  assert.equal(open[0], 1500);
  await anew();
  assert.deepEqual(await page.call(APP, filed), open);
  await page.call(APP, () => void (document.querySelector("figure pre").scrollTop = 300));
  await more(LINES + 106, BODIES[1]);
  assert.deepEqual(await page.call(APP, filed), [300, open[1]]);
  await page.call(APP, () => document.querySelector(".said-below").click());
  await sleep(100);
  assert.deepEqual(await page.call(APP, end), { at: true, seen: true });
  step("where the thread is read from its start, whoever was at its end is there, and whoever read further up, or in the middle of a file, is at the same line");

  // ── what they read is another ───────────────────────────────
  // A long answer, and they are far down in it as it is taken back.
  const LETTER = "msg_letter";
  home.say({ message: { id: LETTER, at: Date.now(), author: { aqua: ME }, body: Array.from({ length: 60 }, (_, nth) => `Paragraph ${nth} of a long letter, which says something of its own.`).join("\n\n") } });
  for (let nth = LINES + 107; nth < LINES + 127; nth++) says(nth);
  await page.waitFor(APP, "the lines after it", (lines) => document.querySelectorAll(".said > li").length === lines, LINES + 129);
  const letter = LINES + 108;
  await page.call(APP, (nth) => {
    const log = document.querySelector(".said");
    log.scrollTop += log.children[nth].getBoundingClientRect().top - log.getBoundingClientRect().top + 1500;
  }, letter);
  await sleep(100);
  const edge = () => {
    const log = document.querySelector(".said");
    return [...log.children].findIndex((line) => line.getBoundingClientRect().bottom > log.getBoundingClientRect().top + 1);
  };
  assert.equal(await page.call(APP, edge), letter);
  home.amends(LETTER, "It was taken back.");
  await anew();
  assert.equal(await page.call(APP, edge), letter, "the line that came back shorter is before them, and all that follows it");
  home.amends(LETTER);
  await anew(1);
  assert.equal(await page.call(APP, edge), letter, "and the next one, once it is gone");
  await page.call(APP, () => document.querySelector(".said-below")?.click());
  step("where the line that is read comes back shorter, or not at all, nobody is taken past what they have not read");

  // ── another width ───────────────────────────────────────────
  // Each line is as high as it is in this one: the end is the end, and the way up is as even.
  await page.resize(620, 860);
  await sleep(500);
  assert.deepEqual(await page.call(APP, end), { at: true, seen: true });
  await climbs(25);
  step("in a window of another width the end is the end, and whoever goes up stays at their line");

  // ── a window that holds it all ──────────────────────────────
  // They read at its beginning as an answer comes and is signed, and then make the window higher: nothing moves by that, and nothing is left to scroll to.
  const SHORT = "sth_01a09fee-045b-770b-b745-a62792bb8799";
  home.shares({ thread: SHORT, title: "Errands" });
  const tells = (nth) => home.say({ message: { id: `msg_short_${nth}`, at: from + nth * 60_000, author: nth % 4 === 0 ? { person: ME } : { aqua: ME }, body: BODIES[nth % 4] } }, SHORT);
  for (let nth = 0; nth < 14; nth++) tells(nth);
  await page.resize(1280, 860);
  await page.waitFor(APP, "the short thread", () => [...document.querySelectorAll(".thread-link")].some((made) => made.textContent.includes("Errands")));
  await page.call(APP, () => [...document.querySelectorAll(".thread-link")].find((made) => made.textContent.includes("Errands")).click());
  await page.waitFor(APP, "its lines", () => document.querySelectorAll(".said > li").length === 14);
  await sleep(200);
  await page.call(APP, () => void (document.querySelector(".said").scrollTop = 0));
  await sleep(100);
  tells(14);
  tells(15);
  await page.waitFor(APP, "the answer", () => document.querySelectorAll(".said > li").length === 16);
  ends(from + 15 * 60_000, SHORT);
  await sleep(200);
  const isMore = () => document.querySelector(".said-below").checkVisibility();
  assert.equal(await page.call(APP, isMore), true);
  await page.resize(1280, 3200);
  await page.waitFor(APP, "nothing further down", () => !document.querySelector(".said-below").checkVisibility());
  tells(16);
  await page.waitFor(APP, "one more line", () => document.querySelectorAll(".said > li").length === 17);
  await page.resize(1280, 860);
  await sleep(300);
  assert.deepEqual([await page.call(APP, end), await page.call(APP, isMore)], [{ at: true, seen: true }, false]);
  step("whoever has all of a thread before them is at its end, and follows it");

  // ── an answer that is being written ─────────────────────────
  home.say({ tile: { tile_kind: "question", title: "When?", asks: "one", choices: ["May", "June"] } }, SHORT);
  await page.waitFor(APP, "what Aqua asks", () => document.querySelector(".said textarea") !== null);
  await page.call(APP, () => {
    document.querySelectorAll(".said .tile-choice input")[1].click();
    document.querySelector(".said textarea").focus();
  });
  await page.type("The first day");
  await page.call(APP, () => document.querySelector(".said textarea").setSelectionRange(9, 9));
  const answer = () => {
    const field = document.querySelector(".said textarea");
    return [field.value, field.selectionStart, document.activeElement === field, [...document.querySelectorAll(".said .tile-choice input")].map(({ checked }) => checked)];
  };
  assert.deepEqual(await page.call(APP, answer), ["The first day", 9, true, [false, true]]);
  await anew();
  await page.type(" Mon");
  assert.deepEqual(await page.call(APP, answer), ["The first Mon day", 13, true, [false, true]]);
  step("an answer that is being written stays as it is where the thread is read from its start, with the keyboard at the same letter");

  // ── a picture of their own ──────────────────────────────────
  // The home's answer takes longer than what was said: that it is on its way is said over the box, and goes as the picture comes, which has its height a moment later.
  await page.call(KERNEL, () => {
    HTMLInputElement.prototype.click = function () {
      const ink = Object.assign(document.createElement("canvas"), { width: 320, height: 200 });
      ink.getContext("2d").fillRect(0, 0, 320, 200);
      const bytes = Uint8Array.from(atob(ink.toDataURL("image/png").split(",")[1]), (letter) => letter.charCodeAt(0));
      const chosen = new DataTransfer();
      chosen.items.add(new File([bytes], "cat.png", { type: "image/png" }));
      this.files = chosen.files;
      this.dispatchEvent(new Event("change"));
    };
  });
  await page.call(APP, () => document.querySelector(".said-below").click());
  await page.call(APP, () => document.querySelector('.composer [title="Attach files"]').click());
  await page.waitFor(KERNEL, "the host asking for files", () => !document.querySelector("header aside").hidden && document.querySelector("header aside").textContent.includes("Choose files from this device?"));
  await pressOnceFree("header aside button", "Choose");
  await page.waitFor(APP, "the picture beside the words", () => document.querySelector(".composer .chosen").textContent.includes("cat.png"));
  home.late = 1_500;
  await page.call(APP, () => document.querySelector(".composer .send").click());
  await page.waitFor(APP, "the picture", () => document.querySelector('.said img[alt="cat.png"]')?.naturalWidth === 320);
  await sleep(300);
  assert.deepEqual([await page.call(APP, end), await page.call(APP, isMore)], [{ at: true, seen: true }, false]);
  const isWhole = () => {
    const [log, picture] = [document.querySelector(".said"), document.querySelector('.said img[alt="cat.png"]')].map((made) => made.getBoundingClientRect());
    return picture.height > 100 && picture.top >= log.top && picture.bottom <= log.bottom;
  };
  assert.equal(await page.call(APP, isWhole), true);
  home.late = 0;
  step("whoever sends a picture sees all of it, whatever goes from above the box as it comes");

  // ── what answers them is longer than there is room for ──────
  const replies = async (body) => {
    const had = await page.call(APP, () => document.querySelectorAll(".said > li").length);
    home.say({ message: { id: `msg_reply_${had}`, at: Date.now(), author: { aqua: ME }, body } }, SHORT);
    await page.waitFor(APP, "the reply", (lines) => document.querySelectorAll(".said > li").length === lines, had + 1);
    await sleep(200);
  };
  const writes = async (words) => {
    await page.call(APP, () => document.querySelector(".composer textarea").focus());
    await page.type(words);
    await page.call(APP, () => document.querySelector(".composer .send").click());
    await page.waitFor(APP, "what they said", (words) => document.querySelector(".said > li:last-child").textContent.includes(words), words);
    await sleep(200);
  };
  /** How far the line that is `back` from the last begins below the edge of the messages. */
  const begins = (back) => Math.round([...document.querySelectorAll(".said > li")].at(-1 - back).getBoundingClientRect().top - document.querySelector(".said").getBoundingClientRect().top);
  await replies("In a word: yes.");
  assert.deepEqual(await page.call(APP, end), { at: true, seen: true }, "a short one is read at the end");
  await replies(Array.from({ length: 60 }, (_, nth) => `${nth + 1}. One more thing that I can do for you.`).join("\n"));
  assert.ok(Math.abs(await page.call(APP, begins, 0)) <= 2, `it begins ${await page.call(APP, begins, 0)} px below the edge`);
  assert.deepEqual([(await page.call(APP, end)).at, await page.call(APP, isMore)], [false, true]);
  await replies("And one thing more.");
  assert.ok(Math.abs(await page.call(APP, begins, 1)) <= 2, "what comes then leaves it where it is");
  await writes("Thank you");
  assert.deepEqual(await page.call(APP, end), { at: true, seen: true });
  step("an answer that is longer than there is room for is read from its beginning, and what its person says next brings them to the end");

  // One that is a few pixels too long as well: its first line would be cut off.
  const PLAN = Array.from({ length: 12 }, (_, nth) => `${nth + 1}. One more thing that I can do for you.`).join("\n");
  /** How much higher the last line is than there is room for. */
  const over = () => {
    const [log, line] = [document.querySelector(".said"), document.querySelector(".said > li:last-child")].map((made) => made.getBoundingClientRect());
    return Math.round(line.height - (line.bottom - log.top));
  };
  await replies(PLAN);
  await page.resize(1280, 860 + (await page.call(APP, over)) - 24);
  await sleep(300);
  assert.deepEqual(await page.call(APP, end), { at: true, seen: true }, "what was read already is where it was");
  await replies(PLAN);
  assert.ok(Math.abs((await page.call(APP, over)) - 24) <= 2 || Math.abs(await page.call(APP, begins, 0)) <= 2, `${await page.call(APP, over)} px too high`);
  assert.ok(Math.abs(await page.call(APP, begins, 0)) <= 2, `it begins ${await page.call(APP, begins, 0)} px below the edge`);
  await page.resize(1280, 860);

  // ── a thread where others write most ────────────────────────
  const OTHERS = "sth_01a09fee-045b-770b-b745-a62792bb8798";
  home.shares({ thread: OTHERS, title: "Move" });
  const others = (nth) => home.say({ message: { id: `msg_move_${nth}`, at: from + nth * 60_000, author: nth % 60 === 0 ? { person: ME } : { aqua: ME }, body: BODIES[nth % BODIES.length] } }, OTHERS);
  for (let nth = 0; nth < LINES; nth++) others(nth);
  await page.waitFor(APP, "that thread", () => [...document.querySelectorAll(".thread-link")].some((made) => made.textContent.includes("Move")));
  await page.call(APP, () => [...document.querySelectorAll(".thread-link")].find((made) => made.textContent.includes("Move")).click());
  await page.waitFor(APP, "all of it", (lines) => document.querySelectorAll(".said > li").length === lines, LINES);
  await writes("I have the keys.");
  for (let nth = 0; nth < 6; nth++) {
    await anew();
    assert.deepEqual(await page.call(APP, end), { at: true, seen: true }, `read from its start, ${nth + 1}`);
  }
  for (let nth = LINES; nth < LINES + 40; nth++) others(nth);
  await page.waitFor(APP, "what came at once", (lines) => document.querySelectorAll(".said > li").length === lines, LINES + 41);
  await sleep(200);
  assert.deepEqual(await page.call(APP, end), { at: true, seen: true }, "many short ones at once");
  step("whoever wrote in a thread and is at its end stays there, also where it is read from its start and as others write much at once");
  console.log(`\n${passed} steps passed in ${ENGINE}`);
});
