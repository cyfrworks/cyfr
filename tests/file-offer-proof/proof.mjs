// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The file-offer proof, run in the official Playwright image by run.sh
// against a `cyfr` release behind the harness's HTTPS front (README.md).
// Three people, each signed in in a Chromium context of their own at the
// run's viewport: the sender and the recipient sit together in one shared
// thread, and the outsider sits in no thread with them. Every step a person
// takes is taken on the Files page and the dock over it, as that person
// sees it.
// Each step is one row of the record; the proof fails when a row does not
// hold, and stops at the first row a later one rests on.
//
//   picker     the sender's picker lists the recipient alone, never the
//              outsider, each time it opens
//   offered    three offers of one file each, sent from the picker: each
//              row offered from the sender to the recipient; after each,
//              every snapshot offered so far holds its file's original
//              bytes; the sender's usage grown by each
//   notice     each offer reaches the recipient's open Files page, its
//              Inbox and the dock's count, without a reload
//   edited     the sender edits the first offered original and saves it:
//              the store holds the edit, every snapshot its original
//   withdrawn  the sender withdraws the third before the recipient acts on
//              it, every open snapshot holding its original just before:
//              it leaves the recipient's page, nothing lands, and the
//              sender's usage returns by its snapshot
//   accepted   the recipient accepts the first into the default folder
//              the form shows, both open snapshots holding their originals
//              just before: it lands at data/inbox/<sender slug>/<offer
//              id>/<filename>, its bytes the original's at offer time, not
//              the edit; the sender's usage returns by the snapshot, and
//              the recipient's holds the file once, its custody released
//   declined   the recipient declines the second, its snapshot holding its
//              original just before: it ends declined, nothing lands, and
//              the sender's usage returns by it
//   outsider   the outsider's open Files page shows no offer at any step,
//              no offer row names them, the recipient's picker lists the
//              sender alone, and a picker edited in the sender's browser to
//              name the outsider is refused, writing nothing
//   avatar     every control of a crew member's face, pressed (`checkAvatar`)
//   storage    the storage counts over the whole run, step by step, as the
//              offer's lifecycle states
//
// A snapshot "holds its original" when the fixture, reading what is
// stored under the offer's `payloads/offers/<offer id>/` as the sender,
// finds that one file, of the original's size and SHA-256, computed from
// the bytes read there and compared with the bytes this proof uploaded,
// never with the digest the offer row records (`snapshotsHold`).
//
// The server's part of a step — writing the sender's files, and reading
// the rows, the storage counts, and the snapshots' and the accepted
// copy's digests — is run.sh's, asked for through OUT_DIR (`ask-N.json`,
// answered `answer-N.json`). OUT_DIR also holds run.sh's `setup.json`:
// the people, the thread, the viewport and the cases shown elsewhere.
//
// Usage: node proof.mjs HOMES_FILE OUT_DIR SENDER_COOKIE RECIPIENT_COOKIE OUTSIDER_COOKIE

import { createHash, randomBytes } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { ask as askRunSh, launchBrowser, readHomes, startProxy, waitFor } from "../browser/lib.mjs";

const [homesFile, outDir, senderCookie, recipientCookie, outsiderCookie] = process.argv.slice(2);
if (!homesFile || !outDir || !senderCookie || !recipientCookie || !outsiderCookie) {
  console.error("usage: node proof.mjs HOMES_FILE OUT_DIR SENDER_COOKIE RECIPIENT_COOKIE OUTSIDER_COOKIE");
  process.exit(64);
}
mkdirSync(outDir, { recursive: true });

const setup = JSON.parse(readFileSync(join(outDir, "setup.json"), "utf8"));
const VIEWPORTS = { desktop: { width: 1280, height: 900 }, "720x720": { width: 720, height: 720 } };
const viewport = VIEWPORTS[setup.viewport];
if (!viewport) {
  console.error(`no viewport named ${JSON.stringify(setup.viewport)}: desktop or 720x720`);
  process.exit(64);
}

const { sender: SENDER, recipient: RECIPIENT, outsider: OUTSIDER } = setup.people;
const FOLDER = "data/reports";
const STEPS = ["picker", "offered", "notice", "edited", "withdrawn", "accepted", "declined", "outsider", "storage", "thread_scroll", "chat_escape", "ask_aqua", "long_words", "avatar"];

// Each file is one line of ASCII of an exact length, so every count is
// exact and the editor carries it unchanged.
const line = (label, size) => (`${label} `.repeat(Math.ceil(size / (label.length + 1)))).slice(0, size - 1) + ".";
const ORIGINAL = {
  "alpha.txt": line("alpha, as it was offered", 1536),
  "beta.txt": line("beta, as it was offered", 2560),
  "gamma.txt": line("gamma, as it was offered", 3584),
};
const EDITED = line("alpha, edited by its sender after the offer", 1024);
const size = (text) => Buffer.byteLength(text, "utf8");
const sha256 = (text) => createHash("sha256").update(text, "utf8").digest("hex");

// The default folder of an offer from the sender, `data/inbox/<sender
// slug>`: the slug is their namespace when it is one storage path segment,
// their person id otherwise.
const segmentName = (name) => typeof name === "string" && name !== "" && name !== "." && name !== ".." &&
  !name.includes("/") && !name.includes("\\");
const SENDER_SLUG = segmentName(SENDER.namespace) ? SENDER.namespace : SENDER.user_id;
const INBOX = `data/inbox/${SENDER_SLUG}`;

const { homes } = readHomes(homesFile);
const base = homes[0].origin;
const rows = [];
const record = { viewport: { name: setup.viewport, ...viewport }, steps: {} };

function row(step, held, what, detail) {
  rows.push({ step, held: !!held, what, detail });
  console.log(`${held ? "held  " : "FAILED"} ${step}: ${what} — ${JSON.stringify(detail).slice(0, 4000)}`);
  return !!held;
}

const ask = (request, options) => askRunSh(request, { outDir, refuseError: true, ...options });

// ---------------------------------------------------------------------------
// The people's pages
// ---------------------------------------------------------------------------

const filesUrl = (person, path = "") =>
  `${base}/a/${encodeURIComponent(person.segment)}/files${path ? `?p=${encodeURIComponent(path)}` : ""}`;

// A person's own browser context, signed in as their session's cookie, at
// the run's viewport.
async function personPage(browser, person, cookie) {
  const context = await browser.newContext({ viewport });
  await context.addCookies([{
    name: "_cyfr_key", value: cookie, url: base, httpOnly: true, secure: new URL(base).protocol === "https:",
    sameSite: "Lax",
  }]);
  const page = await context.newPage();
  const view = { person, context, page, loads: 0, marker: null };
  page.on("load", () => { view.loads += 1; });
  return view;
}

// The Files page at `path`, its socket joined and its offers read, then
// marked: a reload of the document drops the mark, a live update does not.
async function openFiles(view, path = "") {
  await view.page.goto(filesUrl(view.person, path));
  await view.page.waitForSelector(".phx-connected", { timeout: 30_000 });
  await view.page.waitForFunction(() => {
    const offers = document.querySelector("#files-offers");
    return offers && !/Loading…/.test(offers.textContent);
  }, null, { timeout: 30_000 });
  await view.page.waitForFunction(() => !document.querySelector("#files-page")?.textContent.includes("Loading…"),
    null, { timeout: 30_000 });
  view.marker = randomBytes(8).toString("hex");
  view.loads = 0;
  await view.page.evaluate((mark) => { window.__fileOfferProof = mark; }, view.marker);
}

// Whether the page is still the document `openFiles` marked.
async function sameDocument(view) {
  const mark = await view.page.evaluate(() => window.__fileOfferProof ?? null);
  return mark === view.marker && view.loads === 0;
}

// What the Files page shows of offers, and of the folder in view: the
// offers waiting in its Inbox (their files and the folder the accept form
// shows), the receipts still landing, the offers sent with their status
// and whether they can be withdrawn, the dock's count, and the listing.
function shown(view) {
  return view.page.evaluate(() => {
    const text = (el) => (el ? el.textContent.replace(/\s+/g, " ").trim() : null);
    const visible = (el) => {
      if (!el) return false;
      const box = el.getBoundingClientRect();
      const style = getComputedStyle(el);
      return box.width > 0 && box.height > 0 && style.visibility !== "hidden" && style.display !== "none";
    };
    const offers = document.querySelector("#files-offers");
    const files = (el) => [...el.querySelectorAll("li")].map((li) => text(li.querySelector(".font-mono")));
    const badge = document.querySelector("#file-offers");
    return {
      inbox: [...offers.querySelectorAll('[id^="offer-"]')].map((el) => ({
        id: el.id.slice("offer-".length),
        files: files(el),
        from: text(el.querySelector('[data-test="offer-who"]')),
        folder: el.querySelector('input[name="folder"]')?.value ?? null,
      })),
      receipts: [...offers.querySelectorAll("[data-receipt]")].map((el) => ({
        id: el.getAttribute("data-receipt"), text: text(el),
      })),
      sent: [...offers.querySelectorAll('[id^="sent-"]')].map((el) => ({
        id: el.id.slice("sent-".length),
        files: files(el),
        to: text(el.querySelector('[data-test="offer-who"]')),
        status: text(el.querySelector('[data-test="sent-status"]')),
        withdraw: !!el.querySelector('[phx-click="withdraw"]'),
      })),
      nothing_waiting: /Nothing is waiting for you\./.test(offers.textContent),
      nothing_sent: /You have sent no copies\./.test(offers.textContent),
      unreadable: /could not be read/.test(offers.textContent),
      badge: badge ? { text: text(badge), visible: visible(badge) } : null,
      listing: [...document.querySelectorAll("#files-entries tr")].map((tr) => text(tr.querySelector("td span.font-mono"))),
    };
  });
}

// What the page answers an action with, matching `pattern` (and of `kind`,
// info or error, when one is named), at `where`: the part of the page the
// answer stands inside (a row's answer, `[data-test="row-answer"]`, within
// that selector), or NOTICE where nothing is left to say it beside, the
// notice then dismissed as a person clicks it away. The one answer of
// that pattern must stand there: one said anywhere else is not found.
const NOTICE = "notice";
async function flash(view, pattern, what, where, kind = null) {
  const found = await waitFor(async () => {
    const said = await view.page.evaluate((where) => {
      const text = (el) => (el ? el.textContent.replace(/\s+/g, " ").trim() : "");
      const inPlace = [...document.querySelectorAll('#files-page [data-test="row-answer"]')].flatMap((el) =>
        [...el.querySelectorAll('[role="alert"], [role="status"]')].map((line) => ({
          kind: el.getAttribute("data-kind") === "refused" ? "error" : "info", text: text(line), notice: false,
          here: where !== "notice" && el.closest(where) !== null,
        })));
      const notices = [...document.querySelectorAll('[id^="flash-"]')]
        .map((el) => ({
          kind: el.id.slice("flash-".length), text: text(el.querySelector("span")), notice: true, here: where === "notice",
        }));
      return [...inPlace, ...notices];
    }, where);
    const answers = said.filter((f) => pattern.test(f.text) && (kind === null || f.kind === kind));
    // The answer stands where it was asked for and nowhere else.
    return answers.length === 1 && answers[0].here ? { ...answers[0], where } : null;
  }, { what: `${what} at ${where}` });
  if (found.notice) await view.page.locator(`#flash-${found.kind}`).click({ timeout: 5_000 }).catch(() => {});
  return found;
}

// The folder an accepted offer's own card says it landed in.
async function landedIn(view, offerId, what) {
  return waitFor(() => view.page.evaluate((id) => {
    const card = document.querySelector(`#accepted-${CSS.escape(id)}`);
    const said = card ? card.textContent.replace(/\s+/g, " ").trim() : "";
    const folder = card?.querySelector("span.font-mono")?.textContent.trim() ?? null;
    return / landed in /.test(said) && folder ? { text: `Accepted into ${folder}`, card: said } : null;
  }, offerId), { what });
}

// Tick `paths` in the listing, open the picker, and read who it offers.
async function openPicker(view, paths) {
  for (const path of paths) {
    await view.page.locator(`#files-entries input[type="checkbox"][phx-value-path="${path}"]`).check();
  }
  await view.page.waitForFunction((n) => document.querySelector("#files-selection")?.textContent.includes(`${n} selected`),
    paths.length, { timeout: 30_000 });
  await view.page.locator("#files-send-copy").click();
  await view.page.waitForSelector("#send-copy", { timeout: 30_000 });
  return view.page.evaluate(() => [...document.querySelectorAll('#send-copy-form input[name="to"]')]
    .map((input) => ({
      user_id: input.value,
      // The row's words: the person's name, its label, then their email.
      label: document.querySelector(`label[for="${CSS.escape(input.id)}"]`)
        ? input.parentElement.textContent.replace(/\s+/g, " ").trim() : null,
    })));
}

async function closePicker(view) {
  await view.page.locator('#send-copy button[phx-click="close_picker"]').click();
  await view.page.waitForSelector("#send-copy", { state: "detached", timeout: 30_000 });
  await view.page.locator('#files-selection button[phx-click="clear_selection"]').click();
  await view.page.waitForSelector("#files-selection", { state: "detached", timeout: 30_000 });
}

// The text the open file shows, once it is `path`'s.
async function opened(view, path) {
  await view.page.locator(`#files-entries button[phx-click="open"][phx-value-path="${path}"]`).click();
  await view.page.waitForFunction((p) => document.querySelector("#files-open span.font-mono")?.textContent.trim() === p,
    path, { timeout: 30_000 });
  const content = await view.page.locator("#files-open pre").textContent({ timeout: 30_000 });
  return content;
}

async function closeFile(view) {
  await view.page.locator('#files-open button[phx-click="close"]').click();
  await view.page.waitForSelector("#files-open", { state: "detached", timeout: 30_000 });
}

// The rows, counts and bytes the server holds now.
const facts = () => ask({ op: "facts" });
const offerRows = (fact, offerId) => [...fact.outbox, ...fact.inbox].filter((r) => r.offer_id === offerId)
  .filter((r, i, all) => all.findIndex((o) => o.offer_id === r.offer_id && o.filename === r.filename) === i);
// Whether the snapshot of each offer of `names` holds exactly its file with
// the bytes this proof uploaded: what is stored under the offer's
// `payloads/offers/<offer id>/`, hashed by the fixture from the bytes read
// there, never the digest the offer row records.
function snapshotsHold(fact, offers, names) {
  const checked = names.map((name) => {
    const offerId = offers[name];
    const stored = fact.snapshot_files[offerId] ?? {};
    const file = stored[name];
    const bytes = !file ? "absent" : file.sha256 === sha256(ORIGINAL[name]) ? "the original" :
      file.sha256 === sha256(EDITED) ? "the sender's edit" : "other bytes";
    return {
      file: name, offer_id: offerId, stored: Object.keys(stored), bytes,
      size: file?.size ?? null, sha256: file?.sha256 ?? null, original_sha256: sha256(ORIGINAL[name]),
      held: Object.keys(stored).length === 1 && bytes === "the original" && file.size === size(ORIGINAL[name]),
    };
  });
  return { held: checked.length > 0 && checked.every((c) => c.held), checked };
}

// Whether the snapshot of an ended offer is gone: nothing stored under it.
const released = (fact, offerId) => fact.snapshots[offerId] === 0 &&
  Object.keys(fact.snapshot_files[offerId] ?? {}).length === 0;

// What a snapshot check shows, in a row's detail.
const hashed = (check) => check.checked.map((c) => `${c.file}: ${c.bytes}${c.held ? "" : ` (${c.sha256}, ${c.size} bytes, stored ${JSON.stringify(c.stored)})`}`);

const totals = (fact) => ({
  sender: fact.usage.sender.total, recipient: fact.usage.recipient.total, outsider: fact.usage.outsider.total,
});

// The outsider's page and rows, at every step: nothing offered, nothing
// listed, nothing counted.
const outsiderChecks = [];
async function checkOutsider(when, outsiderView, fact) {
  const seen = await shown(outsiderView);
  const check = {
    when,
    same_document: await sameDocument(outsiderView),
    page_inbox: seen.inbox.length,
    page_receipts: seen.receipts.length,
    page_sent: seen.sent.length,
    nothing_waiting: seen.nothing_waiting,
    nothing_sent: seen.nothing_sent,
    unreadable: seen.unreadable,
    badge: seen.badge,
    rows: fact.outsider_inbox.length + fact.outsider_outbox.length + fact.outsider_receipts.length,
    named: [...fact.outbox, ...fact.inbox].some((r) => r.recipient_user_id === OUTSIDER.user_id ||
      r.sender_user_id === OUTSIDER.user_id),
    usage: fact.usage.outsider.total,
  };
  check.held = check.same_document && check.page_inbox === 0 && check.page_receipts === 0 &&
    check.page_sent === 0 && check.nothing_waiting && check.nothing_sent && !check.unreadable &&
    check.badge === null && check.rows === 0 && !check.named &&
    (outsiderChecks.length === 0 || check.usage === outsiderChecks[0].usage);
  outsiderChecks.push(check);
  return check;
}

// The storage counts, step by step: what each person's whole tree holds,
// and what the step should have moved it by.
const timeline = [];
function counted(step, fact, expected, previous) {
  const now = totals(fact);
  const entry = { step, totals: now, moved: {}, expected, held: true };
  for (const who of ["sender", "recipient", "outsider"]) {
    entry.moved[who] = now[who] - previous[who];
    if (entry.moved[who] !== (expected[who] ?? 0)) entry.held = false;
  }
  entry.payloads = { sender: fact.usage.sender.payloads, recipient: fact.usage.recipient.payloads };
  entry.cap = { sender: fact.usage.sender.cap, recipient: fact.usage.recipient.cap, outsider: fact.usage.outsider.cap };
  timeline.push(entry);
  return entry;
}

// The latest post can be in the page while still clipped by the message list.
async function threadPosition(page, post) {
  await page.waitForFunction((post) => {
    const last = document.querySelector("#shared-messages > div:last-child > div > p + p");
    return last?.textContent === post;
  }, post);
  return page.locator("#shared-messages").evaluate((list) => {
    const box = list.getBoundingClientRect();
    const post = list.lastElementChild.querySelector("p + p").getBoundingClientRect();
    return {
      top: list.scrollTop,
      end: list.scrollHeight - list.clientHeight,
      visible: post.top >= box.top && post.bottom <= box.bottom,
    };
  });
}

// The one panel (PrismWeb.AquaPanelLive): the chat while it says `chat`,
// today's thread with the chat named over it while it says `aqua`.
const present = (page, selector) => page.locator(selector).count().then((n) => n > 0);
const chatPane = '#aqua-panel-sheet[data-to="chat"]';
const aquaPane = '#aqua-panel-sheet[data-to="aqua"]';

// The shared thread pressed on the strip, under Chats, its chat shown. In
// the hand, where a thread takes the screen, the way back in its head is to
// the strip.
async function openShared(page) {
  await page.waitForSelector("#aqua-strip-doors", { state: "attached" });
  const back = page.locator('[data-test="to-strip"]:visible');
  if (await back.count()) await back.click();
  await page.locator("#aqua-strip-chats").click();
  await page.locator("#aqua-strip-threads").getByText(setup.thread.title, { exact: true }).first().click();
  await page.waitForSelector(`${chatPane} #shared-messages`);
}

// The chat put away: by the panel's × on the desk, and in the hand by the
// switch to the thread's canvas.
async function closeChat(page) {
  const canvas = page.locator('[data-test="sides"] [phx-value-side="canvas"]:visible');
  await ((await canvas.count()) ? canvas : page.locator("#aqua-panel-close")).click();
  await page.waitForSelector("#aqua-panel-root:not([data-open])", { state: "attached" });
}

// Where the canvas begins and ends beside the open panel: on the desk the
// panel stands at the strip's right edge and the canvas begins at the
// panel's; in the hand the panel is the whole screen, and the canvas under
// it has that but for the head it stands under.
const canvasEdge = (page) => page.evaluate(() => {
  const box = (el) => (el ? el.getBoundingClientRect() : null);
  const strip = box(document.getElementById("aqua-strip"));
  const panel = box(document.getElementById("aqua-panel-sheet"));
  const canvas = box(document.querySelector(".canvas-shell"));
  return {
    hand: window.innerWidth < 1024, screen: [window.innerWidth, window.innerHeight], strip_right: strip && strip.right,
    panel_left: panel && panel.left, panel_right: panel && panel.right, panel_top: panel && panel.top, panel_bottom: panel && panel.bottom,
    canvas_left: canvas && canvas.left, canvas_right: canvas && canvas.right, canvas_top: canvas && canvas.top, canvas_bottom: canvas && canvas.bottom,
  };
});
const afterStrip = (e) =>
  e.hand
    ? e.panel_left === 0 && e.panel_top === 0 && e.panel_right === e.screen[0] && e.panel_bottom === e.screen[1] &&
      e.canvas_left === 0 && e.canvas_right === e.screen[0] && e.canvas_top === 48 && e.canvas_bottom === e.screen[1]
    : e.strip_right > 0 && Math.abs(e.panel_left - e.strip_right) <= 1 && Math.abs(e.canvas_left - e.panel_right) <= 1;

async function checkThreadScroll(sender, recipient) {
  const views = [sender, recipient];
  const send = async (post) => {
    await sender.page.locator("#shared-input").fill(post);
    await sender.page.locator("#shared-composer button[type=submit]").click();
  };

  const edges = [];
  for (const { page, person } of views) {
    await page.goto(`${base}/a/${encodeURIComponent(person.segment)}`);
    await page.waitForSelector(".phx-connected");
    await openShared(page);
    edges.push(await canvasEdge(page));
  }

  const history = Array.from({ length: 40 }, (_, i) => `Line ${i + 1} of earlier history`).join("\n");
  const latest = "The newest post before closing the panel";
  const files = Array.from({ length: 10 }, (_, i) => ({
    name: `${"m".repeat(17)}-${i}.txt`,
    mimeType: "text/plain",
    buffer: Buffer.from("Thread scroll proof"),
  }));
  await sender.page.locator("#shared-composer input[type=file]").setInputFiles(files);
  await send(history);
  await threadPosition(sender.page, history);
  await send(latest);
  await Promise.all(views.map(({ page }) => threadPosition(page, latest)));
  for (const { page } of views) {
    await closeChat(page);
    await openShared(page);
  }
  const reopened = await Promise.all(views.map(({ page }) => threadPosition(page, latest)));

  await sender.page.locator("#shared-messages").evaluate(async (list) => {
    if (list.scrollTop === 0) return;
    await new Promise((resolve) => {
      list.addEventListener("scroll", resolve, { once: true });
      list.scrollTop = 0;
    });
  });

  const next = "Sent while reading earlier history";
  await send(next);
  const posted = await Promise.all(views.map(({ page }) => threadPosition(page, next)));

  for (const { page } of views) {
    await page.reload();
    await page.waitForSelector(".phx-connected");
    // In the hand the chat's address comes up on its messages, a moment after
    // the strip is drawn.
    if (viewport.width < 1024) await page.waitForSelector(`${chatPane} #shared-messages`);
    await openShared(page);
  }
  const reloaded = await Promise.all(views.map(({ page }) => threadPosition(page, next)));

  // Narrowed to a phone's window, the panel takes its whole screen: the
  // file rows wrap taller where the panel was wider than the phone (the
  // desk's at 360 pixels, the hand's at 720x720), and the message list grows
  // shorter where it was taller: either moves what stands above the newest
  // post.
  const fileRow = "#shared-messages ul";
  const wide = await recipient.page.evaluate((fileRow) => ({
    row: document.querySelector(fileRow)?.offsetHeight ?? 0,
    list: document.getElementById("shared-messages")?.clientHeight ?? 0,
  }), fileRow);
  await recipient.page.setViewportSize({ width: 320, height: 480 });
  await recipient.page.waitForFunction(({ fileRow, wide }) =>
    document.querySelector(fileRow)?.offsetHeight > wide.row ||
      document.getElementById("shared-messages")?.clientHeight < wide.list, { fileRow, wide });
  // The list goes back to its end a frame after its height has changed.
  const drawn = () => recipient.page.evaluate(() => new Promise((resolve) => {
    requestAnimationFrame(() => requestAnimationFrame(resolve));
  }));
  await drawn();
  const narrowed = await threadPosition(recipient.page, next);

  // At the phone's window, the newest post stays in sight with the chat's
  // menu open and either of its controls focused: the switch, its
  // words whole, and the add form's field.
  await recipient.page.locator("#aqua-panel-more").click();
  await drawn();
  const switchCut = await recipient.page.locator("#shared-tell-aqua").evaluate((el) => el.scrollWidth > el.clientWidth);
  await recipient.page.locator("#shared-tell-aqua").focus();
  const switchFocused = await threadPosition(recipient.page, next);
  await recipient.page.locator('#shared-add input[name="person"]').focus();
  const addFocused = await threadPosition(recipient.page, next);

  // With the menu shut again, what the person writes with is under the hand: the first choice of Insert's list, then Attach and Send
  // beside a draft of five lines. Each is asked of the page at its centre
  // before any press, which would scroll it into sight.
  const hit = (selector) => recipient.page.locator(selector).first().evaluate((el) => {
    const r = el.getBoundingClientRect();
    const at = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
    return { top: r.top, bottom: r.bottom, hit: !!at && el.contains(at) };
  });
  // Shut as a person shuts it from its field: Escape. The dots stand under
  // the sheet the open menu lays over everything else, as the rest does.
  await recipient.page.locator('#shared-add input[name="person"]').press("Escape");
  await recipient.page.locator("#shared-more").waitFor({ state: "hidden" });
  await recipient.page.locator("#shared-insert").press("Enter");
  await recipient.page.waitForSelector("#shared-insert-list", { state: "attached" });
  const reached = { insert_choice: await hit('#shared-insert-list button[phx-click="insert"]') };
  await recipient.page.locator("#shared-insert").press("Enter");
  await recipient.page.waitForSelector("#shared-insert-list", { state: "detached" });
  await recipient.page.locator("#shared-input").fill("milk\ntea\nrye\njam\noil");
  await recipient.page.waitForFunction(() => document.getElementById("shared-input").offsetHeight > 100);
  reached.attach = await hit("#shared-composer label");
  reached.send = await hit("#shared-composer button[type=submit]");
  await recipient.page.locator("#shared-input").fill("");

  row("thread_scroll", !switchCut && Object.values(reached).every((r) => r.hit) && edges.every(afterStrip) && [...reopened, ...posted, ...reloaded, narrowed, switchFocused, addFocused].every(
    ({ top, end, visible }) => end > 0 && end - top <= 1 && visible,
  ), "the canvas begins after the strip and the open panel on the desk, and in the hand the panel is the whole screen; the shared thread pressed on the strip shows its newest post after reopening the panel, Send from earlier history, reload, narrowing the window, and focusing the state switch, its words whole, and the add field there, in the chat's menu; with it shut again, the centre of Insert's first choice is the choice's, and beside a draft of five lines Attach's and Send's are theirs",
  { edges, reopened, posted, reloaded, narrowed, switchCut, switchFocused, addFocused, reached });
}

// chat_escape: on the desk Escape pressed with the focus inside the
// panel's chat closes the panel and gives the focus back to Aqua's tab on
// the strip, as its × does: from the chat's write box and from the ×. With
// the focus outside the panel, on that tab, Escape leaves it open. In the
// hand Escape, and the way back in the chat's head, are to the strip, the
// focus on the chat's row.
async function checkChatEscape({ page }) {
  const becomes = (read, what, timeoutMs = 5_000) =>
    waitFor(async () => ((await read()) ? true : null), { what, timeoutMs }).then(() => true, () => false);
  const focused = () => page.evaluate(() => {
    const at = document.activeElement;
    return at?.id || at?.closest("[id^=aqua-strip-thread-]")?.id || null;
  });

  if (viewport.width < 1024) {
    const back = [];
    for (const by of ["Escape", '[data-test="to-strip"]']) {
      await openShared(page);
      await page.locator("#shared-input").focus();
      if (by === "Escape") await page.keyboard.press("Escape");
      else await page.locator(`${by}:visible`).click();
      const strip = await becomes(() => page.locator("#aqua-strip-threads").isVisible(), `the strip by ${by}`);
      const onRow = await becomes(async () => (await focused()) === `aqua-strip-thread-${setup.thread.id}`, "the focus on the chat's row");
      back.push({ by, strip, on_row: onRow, focus_after: await focused() });
    }
    return row("chat_escape", back.every((b) => b.strip && b.on_row),
      "in the hand Escape in the chat, and the way back in its head, show the strip with the focus on the chat's row", { back });
  }

  const closes = () => becomes(async () => !(await present(page, "#aqua-panel-sheet")), "the panel closed");
  const escapeFrom = async (selector) => {
    await openShared(page);
    await page.locator(selector).first().focus();
    const at = await focused();
    await page.keyboard.press("Escape");
    return { from: selector, focused_at_press: at, closed: await closes(), focus_after: await focused() };
  };
  const inside = [await escapeFrom("#shared-input"), await escapeFrom("#aqua-panel-close")];

  await openShared(page);
  await page.locator("#aqua-panel-button").focus();
  await page.keyboard.press("Escape");
  const outside = {
    from: "#aqua-panel-button",
    open_after: !(await becomes(async () => !(await present(page, "#aqua-panel-sheet")), "the panel closed by Escape from outside it", 2_000)),
  };
  await closeChat(page);

  row("chat_escape",
    inside.every((i) => i.closed && i.focus_after === "aqua-panel-button") && outside.open_after,
    "Escape with the focus inside the panel's chat, or on its ×, closes the panel, the focus back on Aqua's tab; outside the panel it leaves it open",
    { inside, outside });
}

// ask_aqua: one draft typed in the chat and one in today's thread, reached
// by the chat's "Ask Aqua about this chat", which names the chat over it,
// and left by "Back to the chat": one box seen each time, each draft kept
// where it was typed, and each, sent, found there: the chat's in the shared
// thread, Aqua's in Aqua's own thread. The chat's box is as wide as Aqua's.
async function checkAskAqua({ page }) {
  const boxes = () => page.locator("#aqua-panel-sheet textarea:visible").count();
  const turn = async (button, selector) => {
    await page.locator(button).click();
    await page.waitForSelector(selector);
    return boxes();
  };
  const toAqua = () => turn("#aqua-panel-ask-aqua", aquaPane);
  const toChat = () => turn("#aqua-panel-to-chat", chatPane);
  const chatDraft = "A draft for the people in the thread";
  const aquaDraft = "A draft for Aqua alone";

  await openShared(page);
  const ask = (await page.locator("#aqua-panel-ask-aqua").innerText()).trim();
  await page.locator("#shared-input").fill(chatDraft);
  const wide = (box) => page.locator(box).evaluate((el) => el.offsetWidth);
  const widths = { chat: await wide("#shared-input") };
  const counts = [await boxes()];
  counts.push(await toAqua());
  const about = (await page.locator("#aqua-panel-about").innerText()).replace(/\s+/g, " ").trim();
  widths.aqua = await wide("#aqua-panel-pane-textarea");
  await page.locator("#aqua-panel-pane-textarea").fill(aquaDraft);
  counts.push(await toChat());
  const keptChat = await page.locator("#shared-input").inputValue();
  await page.locator("#shared-composer button[type=submit]").click();
  await threadPosition(page, chatDraft);

  counts.push(await toAqua());
  const keptAqua = await page.locator("#aqua-panel-pane-textarea").inputValue();
  await page.locator("#aqua-panel-pane-composer button[type=submit]").click();
  const inAqua = await waitFor(async () => ((await page.locator("#aqua-panel-pane-thread").innerText()).includes(aquaDraft) ? true : null),
    { what: "Aqua's draft in Aqua's thread" }).then(() => true, () => false);
  const aquaText = await page.locator("#aqua-panel-pane-thread").innerText();

  counts.push(await toChat());
  const chatText = await page.locator("#shared-messages").innerText();
  await closeChat(page);

  const where = {
    chat_in_chat: chatText.includes(chatDraft), aqua_in_chat: chatText.includes(aquaDraft),
    aqua_in_aqua: inAqua, chat_in_aqua: aquaText.includes(chatDraft),
  };
  row("ask_aqua",
    widths.chat === widths.aqua && counts.every((n) => n === 1) && keptChat === chatDraft && keptAqua === aquaDraft &&
      ask === "Ask Aqua about this chat" && about.startsWith(`About ${setup.thread.title}`) && about.endsWith("Back to the chat") &&
      where.chat_in_chat && !where.aqua_in_chat && where.aqua_in_aqua && !where.chat_in_aqua,
    "a draft typed in the chat and one typed to Aqua, asked about this chat, each stay where they were typed as the person goes to Aqua and back, one box shows each time, the chat's as wide as Aqua's, and each, sent, lands where it was typed",
    { said: { ask, about }, widths, counts, kept: { chat: keptChat, aqua: keptAqua }, where });
}

// long_words: a word no line holds, in each place a person or another
// party writes one, at a phone's 390 pixels: an address of 130 characters
// in the chat's newest line, a file's name of 94 beside it, the chat's
// title of 90, and what an OAuth server's refusal says on the page after a
// sign-in. Each is drawn, and neither the page nor the part that holds it
// is wider than it shows.
async function checkLongWords({ page }) {
  const letters = "a".repeat(90);
  const post = `See https://example.com/${"b".repeat(100)} today`;
  const refusal = `${"permission_".repeat(7)}denied`;
  const fits = (selector) => page.evaluate((selector) => {
    const part = document.querySelector(selector);
    return { page: document.documentElement.scrollWidth, part: part && [part.scrollWidth, part.clientWidth], words: part ? part.innerText : "" };
  }, selector);
  const holds = (at, words) => at.page <= 390 && at.part && at.part[0] <= at.part[1] && at.words.includes(words);

  await openShared(page);
  await page.setViewportSize({ width: 390, height: 844 });
  await page.locator("#shared-composer input[type=file]").setInputFiles([{ name: `${letters}.txt`, mimeType: "text/plain", buffer: Buffer.from("A long name") }]);
  await page.locator("#shared-input").fill(post);
  await page.locator("#shared-composer button[type=submit]").click();
  await threadPosition(page, post);
  const chat = await fits("#shared-messages");
  const send = await page.locator("#shared-composer button[type=submit]").evaluate((el) => el.offsetHeight);

  await page.locator("#aqua-panel-more").click();
  await page.locator("#shared-rename").click();
  await page.locator('#shared-rename-form input[name="title"]').fill(letters);
  await page.locator("#shared-rename-form button[type=submit]").click();
  await page.waitForFunction((letters) => document.getElementById("shared-title")?.textContent.includes(letters), letters);
  await page.locator("#aqua-panel-more").click();
  const title = await fits("#shared-more");

  await page.goto(`${base}/auth/oauth/callback?error=${refusal}`);
  const oauth = await fits(".card");
  row("long_words", holds(chat, `${letters}.txt`) && holds(title, letters) && holds(oauth, refusal) && send >= 40,
    "at 390 pixels an unbroken address and a file's name in the chat, a chat's title and an OAuth server's refusal are drawn whole in their place, which is no wider for them, nor is the page; Send is 40 pixels high or more",
    { chat: { ...chat, words: undefined }, title: { ...title, words: undefined }, oauth, send });
}

// avatar: a crew member's face on Aqua's page, changed by every control its
// picker has, each pressed as a person presses it, since a browser and not
// the server decides what a press of a button or a colour field sends: a
// colour offered and one typed, a part, a colour of that part's, a file
// added and taken away again, Shuffle, and Start over. After each the row's
// face is read back out of the image the page shows. The light's row, with none
// chosen, shows its first colour as chosen, which is the one the face is lit
// in, and does again after another was chosen and Start over.
async function checkAvatar({ page, person }) {
  await ask({ op: "crew", name: "web" });
  await page.setViewportSize(viewport);
  await page.goto(`${base}/a/${encodeURIComponent(person.segment)}/aqua`);
  const src = "#aqua-card-web img";
  const picker = "#aqua-avatar-web";
  await page.waitForSelector(src, { timeout: 30_000 });
  const face = () => page.locator(src).first().evaluate((img) => atob(img.src.split(",")[1]));
  const steps = [];
  let before = await face();
  // `act` done, the face it leaves, and whether that one is another and `holds`.
  const change = async (what, act, holds = () => true) => {
    const was = before;
    await act();
    const now = await waitFor(async () => { const now = await face(); return now !== was && holds(now) ? now : null; },
      { what: `the face after ${what}`, timeoutMs: 10_000 }).catch(() => null);
    steps.push({ what, changed: now !== null });
    if (now !== null) before = now;
    return now;
  };
  const press = (selector) => page.locator(selector).first().click();
  const typed = (selector, colour) => page.locator(`${selector} input[type=color]`).fill(colour);
  // The first colour offered under `part` that is not the one chosen, pressed.
  const swatch = async (part) => {
    const button = page.locator(`${picker}-${part} button[phx-value-colour^="#"][aria-pressed=false], ${picker}-${part} button[title][aria-pressed=false]`).first();
    const colour = await button.evaluate((el) => { const [r, g, b] = getComputedStyle(el).backgroundColor.match(/\d+/g); return "#" + [r, g, b].map((n) => Number(n).toString(16).padStart(2, "0")).join(""); });
    return { colour, press: () => button.click() };
  };

  await press("#aqua-card-web-edit");
  await press(`${picker}-toggle`);
  await page.waitForSelector(`${picker}-palette`);
  const plain = before;
  // The lights offered and the one shown as chosen, once that is `want`.
  const lights = () => page.locator(`${picker}-arcane button[phx-value-of=arcane]`).evaluateAll((all) =>
    all.map((b) => ({ colour: b.getAttribute("phx-value-colour"), chosen: b.getAttribute("aria-pressed") === "true" })));
  const chosenLight = async (want) => {
    const chosen = async () => (await lights()).filter((l) => l.chosen).map((l) => l.colour).join();
    await waitFor(async () => (await chosen()) === want, { what: `${want} chosen in the light's row`, timeoutMs: 10_000 }).catch(() => null);
    return chosen();
  };
  const first = (await lights())[0].colour;
  const light = { first, opened: await chosenLight(first), lit: plain.includes(first) };
  const coat = await swatch("palette");
  await change("a colour offered", coat.press, (now) => now.includes(coat.colour));
  await change("a colour typed", () => typed(`${picker}-palette-own`, "#123456"), (now) => now.includes("#123456"));

  // The first slot that may be bare: a part of it, that part's colours, bare.
  const tabs = await page.locator(`${picker} [role=tab]`).evaluateAll((all) => all.map((tab) => tab.id));
  let slot = null;
  for (const tab of tabs) {
    await press(`#${tab}`);
    await page.waitForSelector(`#${tab}[aria-selected=true]`);
    if (await page.locator(`${picker}-none`).count()) { slot = tab; break; }
  }
  if (await page.locator(`${picker}-none[aria-pressed=false]`).count()) await change("nothing worn", () => press(`${picker}-none`));
  await change("a part picked", () => press(`${picker} button[phx-value-ref*=":"][aria-pressed=false]`));
  // The one light of the face, chosen beside the coat, on what is lit.
  await press(`${picker}-tab-palette`);
  await page.waitForSelector(`${picker}-arcane`);
  const other = await swatch("arcane");
  await change("a light offered", other.press, (now) => now.includes(other.colour) && !now.includes(first));
  light.other = other.colour;
  light.picked = await chosenLight(other.colour);
  await change("a light typed", () => typed(`${picker}-arcane-own`, "#13579b"), (now) => now.includes("#13579b"));
  await press(`#${slot}`);
  await page.waitForSelector(`${picker}-main`);
  const tone = await swatch("main");
  await change("the part's colour offered", tone.press, (now) => now.includes(tone.colour));
  await change("the part's colour typed", () => typed(`${picker}-main-own`, "#ab12cd"), (now) => now.includes("#ab12cd"));
  await change("the part as drawn", () => press(`${picker}-main button[phx-value-colour=""]`), (now) => !now.includes("#ab12cd"));

  const own = `<?xml version="1.0"?>\n<!DOCTYPE svg>\n<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 9 9"><path d="M0 0H9V9Z" fill="#0fedcb"/></svg>`;
  const added = await change("a file added",
    () => page.locator(`${picker}-add input[type=file]`).setInputFiles([{ name: "My own.svg", mimeType: "image/svg+xml", buffer: Buffer.from(own) }]),
    (now) => now.includes("#0fedcb"));
  await change("the file's part removed", async () => {
    await press(`${picker}-remove`);
    await page.locator('#system-layer [data-test="ask-act"]').click();
  }, (now) => !now.includes("#0fedcb"));
  const gone = !(await page.locator(`${picker} button[phx-value-ref="mine:my-own"]`).count());
  await change("Shuffle", () => press(`${picker}-shuffle`));
  await change("Start over", () => press(`${picker}-start-over`), (now) => now === plain);
  await press(`${picker}-tab-palette`);
  await page.waitForSelector(`${picker}-arcane`);
  light.after = await chosenLight(first);
  const pressed = [
    "a colour offered", "a colour typed", "a part picked", "a light offered", "a light typed",
    "the part's colour offered", "the part's colour typed", "the part as drawn",
    "a file added", "the file's part removed", "Shuffle", "Start over",
  ].every((what) => steps.some((s) => s.what === what && s.changed));
  const lit = light.lit && light.opened === first && light.picked === other.colour && light.after === first;

  row("avatar", slot !== null && added !== null && gone && lit && pressed && steps.every((s) => s.changed),
    "on Aqua's page every control of a crew member's picker changes the face its row shows, as pressed in the browser: a colour offered and one typed, a light offered and one typed, a part, that part's colours, a file added and removed, Shuffle, and Start over, which gives back the first face; with no light chosen the light's row shows its first colour as chosen and the face is lit in it, before another is chosen and after Start over",
    { steps, light });
}

async function main() {
  const proxy = await startProxy(readHomes(homesFile));
  const browser = await launchBrowser("chromium", proxy);
  record.browser = `Chromium ${browser.version()}`;
  record.at = new Date().toISOString();
  const sender = await personPage(browser, SENDER, senderCookie);
  const recipient = await personPage(browser, RECIPIENT, recipientCookie);
  const outsider = await personPage(browser, OUTSIDER, outsiderCookie);

  try {
    // -----------------------------------------------------------------------
    // The sender's originals, and each person's Files page open
    // -----------------------------------------------------------------------
    for (const [name, content] of Object.entries(ORIGINAL)) {
      await ask({ op: "file", path: `${FOLDER}/${name}`, content });
    }
    await openFiles(sender, FOLDER);
    await openFiles(recipient);
    await openFiles(outsider);
    const start = await facts();
    record.start = { facts: start, sender: await shown(sender), recipient: await shown(recipient) };
    let previous = totals(start);
    counted("start", start, {}, previous);
    const outsiderAtStart = await checkOutsider("start", outsider, start);
    if (start.outbox.length || start.inbox.length || start.receipts.length || !outsiderAtStart.held) {
      row("start", false, "the run began with an offer or a receipt already in place", { start, outsiderAtStart });
      return;
    }

    // -----------------------------------------------------------------------
    // picker, offered, notice
    // -----------------------------------------------------------------------
    const offers = {};
    const pickers = [];
    const notices = [];
    const offered = [];
    for (const [n, name] of Object.keys(ORIGINAL).entries()) {
      const path = `${FOLDER}/${name}`;
      const sentBefore = new Set((await shown(sender)).sent.map((s) => s.id));
      const picker = await openPicker(sender, [path]);
      pickers.push({ file: name, picker });
      if (!picker.some((p) => p.user_id === RECIPIENT.user_id)) {
        row("picker", false, "the sender's picker did not list the recipient", { pickers });
        return;
      }
      await sender.page.locator(`#send-copy-form input[name="to"][value="${RECIPIENT.user_id}"]`).check();
      await sender.page.locator('#send-copy-form button[type="submit"]').click();
      const said = await flash(sender, /^Offered a copy of /, `the sender's offer of ${name}`, "#files-sent");
      const sent = await waitFor(async () => (await shown(sender)).sent.find((s) => !sentBefore.has(s.id)),
        { what: `the sender's offer of ${name} in Sent` });
      const offerId = sent.id;
      offers[name] = offerId;

      // The recipient's page, open since before the offer, shows it.
      const arrived = await waitFor(async () => {
        const seen = await shown(recipient);
        const entry = seen.inbox.find((o) => o.id === offerId);
        return entry && seen.badge && seen.badge.text === `${n + 1} ${n === 0 ? "file offer" : "file offers"}` ? { seen, entry } : null;
      }, { what: `the recipient's notice of ${name}` }).catch((error) => ({ error: error.message }));
      const recipientSeen = arrived.seen ?? await shown(recipient);
      notices.push({
        file: name, offer_id: offerId, same_document: await sameDocument(recipient),
        entry: arrived.entry ?? null, badge: recipientSeen.badge, waiting: recipientSeen.inbox.map((o) => o.id),
        error: arrived.error ?? null,
      });

      const fact = await facts();
      const rowsOf = offerRows(fact, offerId);
      offered.push({
        file: name, offer_id: offerId, flash: said.text, sent, rows: rowsOf, snapshot: fact.snapshots[offerId],
        snapshots: snapshotsHold(fact, offers, Object.keys(offers)),
        step: counted(`offer ${name}`, fact, { sender: size(ORIGINAL[name]) }, previous),
      });
      previous = totals(fact);
      await checkOutsider(`offer ${name}`, outsider, fact);
    }
    record.steps.picker = pickers;
    record.steps.offered = offered;
    record.steps.notice = notices;

    if (!row("picker",
      pickers.every(({ picker }) => picker.length === 1 && picker[0].user_id === RECIPIENT.user_id),
      "the sender's picker lists the recipient alone, never the outsider or the sender, each time it opens",
      { pickers: pickers.map(({ file, picker }) => ({ file, listed: picker })) })) return;

    const offeredHeld = offered.every((o) => {
      const [only] = o.rows;
      return o.rows.length === 1 && only.filename === o.file && only.status === "offered" &&
        only.size === size(ORIGINAL[o.file]) && only.digest === `sha256:${sha256(ORIGINAL[o.file])}` &&
        only.sender_user_id === SENDER.user_id && only.recipient_user_id === RECIPIENT.user_id &&
        o.snapshot === size(ORIGINAL[o.file]) && o.snapshots.held && o.step.held && o.sent.status === "waiting" &&
        o.sent.withdraw;
    }) && new Set(offered.map((o) => o.offer_id)).size === 3;
    if (!row("offered", offeredHeld,
      "three offers of one file each, sent from the picker: offered from the sender to the recipient; after each, every snapshot offered so far holds its file's original bytes, hashed where they are stored; the sender's usage grown by each",
      offered.map((o) => ({
        file: o.file, offer_id: o.offer_id, rows: o.rows.map((r) => `${r.filename} ${r.status} ${r.size}`),
        snapshot: o.snapshot, hashed: hashed(o.snapshots), sender_moved: o.step.moved.sender,
        expected: o.step.expected.sender, sent: o.sent.status,
      })))) return;

    row("notice",
      notices.every((n) => n.same_document && n.entry && n.entry.files.length === 1 && n.entry.files[0] === n.file &&
        n.badge && n.badge.visible && n.entry.folder === INBOX && !n.error),
      "each offer reaches the recipient's open Files page, its Inbox and the dock's count, without a reload",
      notices.map((n) => ({
        file: n.file, same_document: n.same_document, files: n.entry?.files, from: n.entry?.from,
        folder: n.entry?.folder, badge: n.badge, error: n.error,
      })));

    // -----------------------------------------------------------------------
    // edited
    // -----------------------------------------------------------------------
    const alpha = `${FOLDER}/alpha.txt`;
    const before = await opened(sender, alpha);
    await sender.page.locator('#files-open button[phx-click="edit"]').click();
    await sender.page.locator('#files-editor textarea[name="content"]').fill(EDITED);
    await sender.page.locator('#files-editor button[type="submit"]').click();
    const saved = await flash(sender, /^Saved /, "the sender's save", "#files-open");
    await closeFile(sender);
    const after = await opened(sender, alpha);
    await closeFile(sender);
    const editFact = await facts();
    const editStep = counted("edit alpha.txt", editFact, { sender: size(EDITED) - size(ORIGINAL["alpha.txt"]) }, previous);
    const editSnapshots = snapshotsHold(editFact, offers, Object.keys(offers));
    previous = totals(editFact);
    await checkOutsider("edit alpha.txt", outsider, editFact);
    record.steps.edited = {
      before: sha256(before), after: sha256(after), saved, facts: editFact, step: editStep, snapshots: editSnapshots,
    };
    if (!row("edited",
      before === ORIGINAL["alpha.txt"] && after === EDITED && /alpha\.txt/.test(saved.text) &&
        editFact.snapshots[offers["alpha.txt"]] === size(ORIGINAL["alpha.txt"]) && editSnapshots.held &&
        editFact.usage.sender.data - start.usage.sender.data === size(EDITED) - size(ORIGINAL["alpha.txt"]) &&
        editStep.held && (await sameDocument(sender)),
      "the sender edits the offered original on the Files page; reopened, it reads the edit, and every snapshot still holds its original bytes",
      {
        opened_before: before === ORIGINAL["alpha.txt"] ? "the original" : before.slice(0, 60),
        reopened: after === EDITED ? "the edit" : after.slice(0, 60), saved: saved.text,
        snapshot: editFact.snapshots[offers["alpha.txt"]], hashed: hashed(editSnapshots),
        sender_moved: editStep.moved.sender,
      })) return;

    // -----------------------------------------------------------------------
    // withdrawn
    // -----------------------------------------------------------------------
    const gamma = offers["gamma.txt"];
    // Every snapshot still open, the third's included, just before the
    // withdrawal releases the third's.
    const beforeWithdraw = snapshotsHold(await facts(), offers, ["alpha.txt", "beta.txt", "gamma.txt"]);
    await sender.page.locator(`#sent-${gamma} button[phx-click="withdraw"]`).click();
    const withdrawnSaid = await flash(sender, /^Withdrawn/, "the sender's withdrawal", `#sent-${gamma}`);
    const senderSent = await waitFor(async () => {
      const entry = (await shown(sender)).sent.find((s) => s.id === gamma);
      return entry && entry.status === "withdrawn" ? entry : null;
    }, { what: "the withdrawn offer in Sent" }).catch(() => null);
    const left = await waitFor(async () => {
      const seen = await shown(recipient);
      return !seen.inbox.some((o) => o.id === gamma) && seen.badge?.text === "2 file offers" ? seen : null;
    }, { what: "the withdrawn offer gone from the recipient's Inbox" }).catch(() => null);
    const withdrawFact = await facts();
    const withdrawStep = counted("withdraw gamma.txt", withdrawFact, { sender: -size(ORIGINAL["gamma.txt"]) }, previous);
    previous = totals(withdrawFact);
    await checkOutsider("withdraw gamma.txt", outsider, withdrawFact);
    const gammaRows = offerRows(withdrawFact, gamma);
    record.steps.withdrawn = {
      before: beforeWithdraw, flash: withdrawnSaid, sent: senderSent, recipient: left, facts: withdrawFact,
      step: withdrawStep,
    };
    if (!row("withdrawn",
      beforeWithdraw.held && gammaRows.length === 1 && gammaRows[0].status === "withdrawn" && senderSent &&
        !senderSent.withdraw &&
        left && (await sameDocument(recipient)) &&
        withdrawFact.receipts.every((r) => r.offer_id !== gamma) && released(withdrawFact, gamma) &&
        withdrawFact.custody[gamma] === 0 && withdrawStep.held &&
        offerRows(withdrawFact, offers["alpha.txt"])[0].status === "offered" &&
        offerRows(withdrawFact, offers["beta.txt"])[0].status === "offered",
      "the sender withdraws the third offer before the recipient acts on it, its snapshot holding the original's bytes until then: it leaves the recipient's open page, nothing lands, the sender's usage returns by its snapshot",
      {
        rows: gammaRows.map((r) => r.status), sender_sees: senderSent?.status, withdraw_left: senderSent?.withdraw,
        recipient_waiting: left?.inbox.map((o) => o.id), recipient_badge: left?.badge,
        hashed_before: hashed(beforeWithdraw), snapshot: withdrawFact.snapshots[gamma],
        sender_moved: withdrawStep.moved.sender,
      })) return;

    // -----------------------------------------------------------------------
    // accepted
    // -----------------------------------------------------------------------
    const alphaOffer = offers["alpha.txt"];
    const landedAt = `${INBOX}/${alphaOffer}/alpha.txt`;
    const form = await shown(recipient);
    const shownFolder = form.inbox.find((o) => o.id === alphaOffer)?.folder ?? null;
    // Both snapshots still open, just before the acceptance releases the
    // first's.
    const beforeAccept = snapshotsHold(await facts(), offers, ["alpha.txt", "beta.txt"]);
    await recipient.page.locator(`#accept-${alphaOffer} button[type="submit"]`).click();
    // The accepted card itself says where it landed; no notice repeats it.
    const acceptedSaid = await landedIn(recipient, alphaOffer, "the recipient's acceptance");
    const afterAccept = await waitFor(async () => {
      const seen = await shown(recipient);
      return !seen.inbox.some((o) => o.id === alphaOffer) && seen.badge?.text === "1 file offer" ? seen : null;
    }, { what: "the accepted offer gone from the recipient's Inbox" }).catch(() => null);
    const senderSaw = await waitFor(async () => {
      const entry = (await shown(sender)).sent.find((s) => s.id === alphaOffer);
      return entry && entry.status === "accepted" ? entry : null;
    }, { what: "the accepted offer in the sender's Sent" }).catch(() => null);
    const acceptFact = await facts();
    const acceptStep = counted("accept alpha.txt", acceptFact,
      { sender: -size(ORIGINAL["alpha.txt"]), recipient: size(ORIGINAL["alpha.txt"]) }, previous);
    previous = totals(acceptFact);
    await checkOutsider("accept alpha.txt", outsider, acceptFact);
    const receipts = acceptFact.receipts.filter((r) => r.offer_id === alphaOffer);
    const landed = acceptFact.landed.find((l) => l.offer_id === alphaOffer) ?? null;
    const liveAccept = await sameDocument(recipient);

    // The recipient opens what landed.
    await openFiles(recipient, `${INBOX}/${alphaOffer}`);
    const landedListing = (await shown(recipient)).listing;
    const landedShown = await opened(recipient, landedAt);
    await closeFile(recipient);
    record.steps.accepted = {
      before: beforeAccept, shown_folder: shownFolder, flash: acceptedSaid, recipient: afterAccept, sender: senderSaw, facts: acceptFact,
      step: acceptStep, listing: landedListing, landed_shown: sha256(landedShown),
    };
    if (!row("accepted",
      beforeAccept.held && shownFolder === INBOX && acceptedSaid.text === `Accepted into ${INBOX}/${alphaOffer}/` &&
        afterAccept && liveAccept &&
        senderSaw && !senderSaw.withdraw &&
        offerRows(acceptFact, alphaOffer).every((r) => r.status === "accepted") &&
        receipts.length === 1 && receipts[0].status === "completed" && receipts[0].attempt_path === landedAt &&
        landed && landed.path === landedAt && landed.size === size(ORIGINAL["alpha.txt"]) &&
        landed.sha256 === sha256(ORIGINAL["alpha.txt"]) && landed.sha256 !== sha256(EDITED) &&
        landedShown === ORIGINAL["alpha.txt"] &&
        JSON.stringify(landedListing) === JSON.stringify(["alpha.txt"]) &&
        released(acceptFact, alphaOffer) && acceptFact.custody[alphaOffer] === 0 &&
        acceptFact.usage.recipient.payloads === start.usage.recipient.payloads && acceptStep.held,
      "the recipient accepts the first offer into the folder the form shows: it lands at data/inbox/<sender slug>/<offer id>/alpha.txt holding the original's bytes at offer time, not the edit; the sender's usage returns by the snapshot, and the recipient's holds the file once, its custody released",
      {
        hashed_before: hashed(beforeAccept), folder_shown: shownFolder, flash: acceptedSaid.text,
        expected_path: landedAt,
        receipt: receipts.map((r) => ({ status: r.status, attempt_path: r.attempt_path })),
        landed: landed && { path: landed.path, size: landed.size, sha256: landed.sha256 },
        landed_bytes: !landed ? "none" : landed.sha256 === sha256(ORIGINAL["alpha.txt"]) ? "the original at offer time" :
          landed.sha256 === sha256(EDITED) ? "the sender's later edit" : "neither the original nor the edit",
        original_sha256: sha256(ORIGINAL["alpha.txt"]), edited_sha256: sha256(EDITED),
        recipient_opened: landedShown === ORIGINAL["alpha.txt"] ? "the original" :
          landedShown === EDITED ? "the edit" : landedShown.slice(0, 60),
        snapshot: acceptFact.snapshots[alphaOffer], custody: acceptFact.custody[alphaOffer],
        sender_moved: acceptStep.moved.sender, recipient_moved: acceptStep.moved.recipient,
        sender_sees: senderSaw?.status,
      })) return;

    // -----------------------------------------------------------------------
    // declined
    // -----------------------------------------------------------------------
    const beta = offers["beta.txt"];
    // The second's snapshot, the one still open, just before the decline
    // releases it.
    const beforeDecline = snapshotsHold(await facts(), offers, ["beta.txt"]);
    await recipient.page.locator(`#offer-${beta} button[phx-click="decline"]`).click();
    const declinedSaid = await flash(recipient, /^Declined/, "the recipient's decline", NOTICE);
    const afterDecline = await waitFor(async () => {
      const seen = await shown(recipient);
      return seen.inbox.length === 0 && seen.nothing_waiting && seen.badge === null ? seen : null;
    }, { what: "the recipient's Inbox empty" }).catch(() => null);
    const senderSawDecline = await waitFor(async () => {
      const entry = (await shown(sender)).sent.find((s) => s.id === beta);
      return entry && entry.status === "declined" ? entry : null;
    }, { what: "the declined offer in the sender's Sent" }).catch(() => null);
    const declineFact = await facts();
    const declineStep = counted("decline beta.txt", declineFact, { sender: -size(ORIGINAL["beta.txt"]) }, previous);
    previous = totals(declineFact);
    await checkOutsider("decline beta.txt", outsider, declineFact);
    await openFiles(recipient, INBOX);
    const inboxListing = (await shown(recipient)).listing;
    const senderEnd = await shown(sender);
    record.steps.declined = {
      before: beforeDecline, flash: declinedSaid, recipient: afterDecline, sender: senderEnd, facts: declineFact, step: declineStep,
      inbox_listing: inboxListing,
    };
    const statusOf = (id) => senderEnd.sent.find((s) => s.id === id)?.status ?? null;
    if (!row("declined",
      beforeDecline.held && offerRows(declineFact, beta).every((r) => r.status === "declined") && afterDecline &&
        senderSawDecline && declineFact.receipts.every((r) => r.offer_id === alphaOffer) && released(declineFact, beta) &&
        declineFact.custody[beta] === 0 && declineStep.held &&
        JSON.stringify(inboxListing) === JSON.stringify([`${alphaOffer}/`]) &&
        statusOf(alphaOffer) === "accepted" && statusOf(beta) === "declined" && statusOf(gamma) === "withdrawn" &&
        senderEnd.sent.every((s) => !s.withdraw) && (await sameDocument(sender)),
      "the recipient declines the second offer, its snapshot holding the original's bytes until then: it ends declined, nothing lands for it or the withdrawn one, and the sender's usage returns by its snapshot",
      {
        hashed_before: hashed(beforeDecline), rows: offerRows(declineFact, beta).map((r) => r.status),
        flash: declinedSaid.text,
        recipient_inbox_folder: inboxListing, sender_sees: senderEnd.sent.map((s) => `${s.files.join(",")} ${s.status}`),
        snapshot: declineFact.snapshots[beta], sender_moved: declineStep.moved.sender,
        recipient_moved: declineStep.moved.recipient,
      })) return;

    // -----------------------------------------------------------------------
    // outsider
    // -----------------------------------------------------------------------
    // The recipient's picker, from the copy that landed.
    await openFiles(recipient, `${INBOX}/${alphaOffer}`);
    const recipientPicker = await openPicker(recipient, [landedAt]);
    await closePicker(recipient);

    // A picker edited in the sender's browser to name the outsider.
    const senderPicker = await openPicker(sender, [`${FOLDER}/beta.txt`]);
    const sentBeforeForged = (await shown(sender)).sent.map((s) => s.id);
    await sender.page.evaluate((outsiderId) => {
      const form = document.getElementById("send-copy-form");
      for (const input of form.querySelectorAll('input[name="to"]')) input.checked = false;
      const forged = document.createElement("input");
      forged.type = "radio";
      forged.name = "to";
      forged.value = outsiderId;
      forged.checked = true;
      form.prepend(forged);
    }, OUTSIDER.user_id);
    await sender.page.locator('#send-copy-form button[type="submit"]').click();
    // The refusal names the person the submission carried, so it shows the
    // outsider's id reached the server and was refused there.
    const notShared = `You share no thread with ${OUTSIDER.user_id} — an offer goes to someone you share a thread with`;
    const refused = await flash(sender, /./, "the refusal of the edited picker", "#send-copy-form", "error").catch(() => null);
    const sentAfterForged = (await shown(sender)).sent.map((s) => s.id);
    await closePicker(sender);
    const forgedFact = await facts();
    const forgedStep = counted("an offer to the outsider, refused", forgedFact, {}, previous);
    previous = totals(forgedFact);
    const outsiderAtEnd = await checkOutsider("end", outsider, forgedFact);
    record.steps.outsider = {
      checks: outsiderChecks, recipient_picker: recipientPicker, sender_picker: senderPicker, refused,
      sent_before: sentBeforeForged, sent_after: sentAfterForged, facts: forgedFact, step: forgedStep,
    };
    row("outsider",
      outsiderChecks.every((c) => c.held) && outsiderAtEnd.held &&
        recipientPicker.length === 1 && recipientPicker[0].user_id === SENDER.user_id &&
        senderPicker.length === 1 && senderPicker[0].user_id === RECIPIENT.user_id &&
        refused && refused.text === notShared &&
        JSON.stringify(sentAfterForged) === JSON.stringify(sentBeforeForged) &&
        forgedFact.outbox.length === 3 && forgedStep.held,
      "the outsider's open Files page shows no offer at any step and no row names them; the recipient's picker lists the sender alone; a picker edited to name the outsider is refused and writes nothing",
      {
        outsider_page: outsiderChecks.map((c) => `${c.when}: ${c.held ? "nothing" : JSON.stringify(c)}`),
        recipient_picker: recipientPicker, sender_picker: senderPicker,
        edited_picker: refused ? `${refused.kind}: ${refused.text}` : "no answer",
        expected_refusal: notShared,
        offers_after: forgedFact.outbox.length, sender_moved: forgedStep.moved.sender,
      });

    // -----------------------------------------------------------------------
    // storage
    // -----------------------------------------------------------------------
    const end = totals(forgedFact);
    const first = totals(start);
    record.steps.storage = timeline;
    row("storage",
      timeline.every((t) => t.held) &&
        end.sender - first.sender === size(EDITED) - size(ORIGINAL["alpha.txt"]) &&
        end.recipient - first.recipient === size(ORIGINAL["alpha.txt"]) && end.outsider === first.outsider &&
        forgedFact.usage.sender.payloads === start.usage.sender.payloads &&
        forgedFact.usage.recipient.payloads === start.usage.recipient.payloads,
      "each person's whole tree, as the storage cap counts it, moved by each step as the offer's lifecycle states, and no snapshot or custody copy is left",
      timeline.map((t) => `${t.step}: ${["sender", "recipient", "outsider"].map((w) => `${w} ${t.moved[w] >= 0 ? "+" : ""}${t.moved[w]} (expected ${t.expected[w] ?? 0})`).join(", ")}${t.held ? "" : " FAILED"}`));

    await checkThreadScroll(sender, recipient);
    await checkChatEscape(sender);
    await checkAskAqua(sender);
    await checkLongWords(sender);
    await checkAvatar(sender);
  } catch (error) {
    console.error(error);
    for (const view of [sender, recipient, outsider]) {
      await view.page.screenshot({ path: join(outDir, `${view.person === SENDER ? "sender" : view.person === RECIPIENT ? "recipient" : "outsider"}.png`), fullPage: true }).catch(() => {});
    }
    rows.push({ step: "error", held: false, what: "the proof stopped on an error", detail: String(error && error.stack || error) });
  } finally {
    await browser.close();
    await proxy.close();
    const result = {
      viewport: record.viewport,
      browser: record.browser,
      at: record.at,
      people: setup.people,
      thread: setup.thread,
      rows,
      shown_elsewhere: setup.shown_elsewhere,
      record,
    };
    writeFileSync(join(outDir, "file-offer-proof.json"), JSON.stringify(result, null, 2));
    const table = [
      `Viewport: \`${setup.viewport}\` (${viewport.width}×${viewport.height}), ${record.browser ?? "Chromium"}, ${record.at ?? ""}.`,
      "",
      "| Step | Held | What |",
      "|---|---|---|",
      ...rows.map((r) => `| \`${r.step}\` | ${r.held ? "held" : "FAILED"} | ${r.what} |`),
      "",
      "Shown elsewhere (not run by this proof):",
      "",
      "| Claim | Test file | Test name | Owner |",
      "|---|---|---|---|",
      ...setup.shown_elsewhere.map((s) => `| ${s.claim} | \`${s.file}\` (line ${s.line}) | \`${s.test}\` | ${s.owner} |`),
    ].join("\n");
    writeFileSync(join(outDir, "file-offer-proof.md"), table + "\n");
    console.log(table);
  }
}

main()
  .then(() => process.exit(rows.length === STEPS.length && rows.every((r, i) => r.held && r.step === STEPS[i]) ? 0 : 1))
  .catch((error) => {
    console.error(error);
    process.exit(1);
  });
