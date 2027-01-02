// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A person's own files, under `data/`: what is in a folder, one of them on
// the screen, and copies offered to someone in a shared thread.

import { APPEARANCE_PATH } from "./appearance.ts";
import { Pictures, fromBase64, joined, pictureType, textOf, toBase64 } from "./blobs.ts";
import { words } from "./catalog.ts";
import { type View, button, el, focuses, sure } from "./dom.ts";
import type { FileAcceptAnswer, FileOffersAnswer, Offer } from "./gen/file.ts";
import { type Kernel, Refused } from "./kernel.ts";
import { type Asks, drawn } from "./markdown.ts";
import { Choices, type Ground, type Listing, Page, Rows, SAVED, bytes, part, picker, pickers, pill, row, when } from "./parts.ts";
import { nothingYet } from "./nothing.ts";
import type { Puts } from "./places.ts";
import { SHOWN, there } from "./there.ts";
import { why } from "./thread.ts";
import { seated, sharedChoices } from "./threads.ts";
import { type Choice, quoted } from "../../shared/src/names.ts";

/** Where a person's files begin. */
/** Saves the file at `path` on its person's computer, and says what came of it as far as it is known (`SAVED`). */
async function saves(page: Page, { kernel, bar }: Ground, path: string): Promise<void> {
  if (await page.does(() => kernel.download({ kind: "file", path }))) page.feedback(SAVED(bar));
}

export const ROOT = "data/";
/** How many files that are in one place are each said by name. */
const NAMED = 3;
/** The most of a file one call writes: its base64 is a third longer, and a call holds no more. */
const PIECE = 180_000;

const nameOf = (path: string) => path.slice(path.lastIndexOf("/", path.length - 2) + 1);
const parentOf = (path: string) => path.slice(0, path.lastIndexOf("/", path.length - 2) + 1);

/** The most files that are listed to choose from, and the most often that a folder is read for them. */
const [MOST, READS] = [1_000, 50];

export function files(ground: Ground, at = ROOT, puts?: Puts): View {
  return at.endsWith("/") ? folder(ground, at, puts) : file(ground, at);
}

/** The files in `folder` and in the folders of it, the nearest first, and whether those are all. */
async function under(kernel: Kernel, folder: string): Promise<{ paths: string[]; isAll: boolean }> {
  const paths: string[] = [];
  const folders = [folder];
  let reads = 0;
  // Those that are found on the way are read after those that are nearer.
  for (const at of folders) {
    for (let after: string | undefined, more = true; more; more = after !== undefined) {
      if (paths.length >= MOST || reads++ === READS) return { paths, isAll: false };
      const { files } = await kernel.call("file.list", { folder: at, ...(after ? { after } : {}) });
      for (const listed of files.files) {
        if ("folder" in listed) folders.push(`${at}${listed.folder}/`);
        else paths.push(`${at}${listed.file.name}`);
      }
      after = files.next;
    }
  }
  return { paths, isAll: true };
}

function folder(ground: Ground, at: string, puts?: Puts): View {
  const { kernel, go } = ground;
  const page = new Page(ground, "Files", "Browse your files and offer copies in shared threads.", "Put files here for your Aqua and your reagents to work with. To give someone a copy, choose a shared thread under Offered files.");
  const list: Listing = page.list(
    async (after) => {
      const { files } = await kernel.call("file.list", { folder: at, ...(after ? { after } : {}) });
      return { items: files.files, next: files.next };
    },
    (listed, again, called) => {
      if ("folder" in listed) {
        const inner = `${at}${listed.folder}/`;
        // Everything in it goes: how much that is is said first, and only that goes.
        const look = async () => {
          const counted = await kernel.call("file.list", { folder: inner, whole: true }).catch((error: unknown) => ({ trouble: why(error, "This folder couldn’t be counted.") }));
          if ("trouble" in counted) return counted;
          const { whole } = counted.files;
          if (whole) return { label: `Delete ${whole.files.toLocaleString()} ${whole.files === 1 ? "file" : "files"} in ${quoted(called)}`, seen: whole.digest, comes: words("file.delete").sentence };
          return {
            instead() {
              page.feedback(`${quoted(called)} is already gone.`);
              again();
            },
          };
        };
        const remove = async (whole: string) => {
          if (await page.does(() => kernel.call("file.delete", { path: inner, whole }))) again();
        };
        return row(called, pill("Folder"), button("Open", () => go({ page: "files", path: inner })), sure(words("file.delete").title, remove, { look, reads: "Counting…" }));
      }
      const { name, size, revision, written_at } = listed.file;
      const path = `${at}${name}`;
      const isLook = path === APPEARANCE_PATH;
      return row(
        called,
        el("div", { class: "metadata numeric" }, el("div", {}, bytes(size)), el("div", {}, when(written_at)), isLook && el("div", { class: "metadata-detail" }, "Your theme and canvas, as you chose them in Settings")),
        button("Show", () => go({ page: "files", path })),
        button("Download", () => saves(page, ground, path)),
        // Without it a person's Prism would look another way everywhere: that is chosen where they chose it.
        isLook ? button("Change in Settings", () => go({ page: "settings", section: "appearance" })) : page.act("file.delete", { path, seen: revision }, again),
      );
    },
    () => (at === ROOT ? nothingYet("No files yet", "Put some here for your Aqua and your reagents to work with. What they make for you is kept here too.", button("Put files here", () => put.click(), { class: "primary" })) : "This folder is empty."),
    (listed) => ("folder" in listed ? [`${listed.folder}/`, `${listed.folder}/`] : [listed.file.name, listed.file.name]),
  );
  /** What is at `path`. What is no text, or too long, is not shown: it says what it is, and is downloaded to be looked at. `anew` asks once more, about what is there by then. */
  const stood = (path: string, anew: () => Promise<boolean>, says: (size: number) => string) =>
    there({
      piece: async (from) => (await kernel.call("file.read", { path, ...(from > 0 ? { from } : {}) })).piece,
      says,
      send: "Replace it",
      async unshown(why, size, revision) {
        const written = when(await writtenAt(kernel, path, revision));
        // The kernel saves whatever is there then. No revision comes back, so what is at this one before and after was this one throughout.
        const isStill = () => kernel.call("file.read", { path }).then(({ piece }) => piece.revision === revision, isAnother);
        const save = async () => {
          const isThere = stays();
          const isIt = await page.does(async () => {
            let waits = false;
            if (!(await isStill().finally(() => void (waits = isThere())))) return false;
            // The kernel's bar takes the keyboard as it asks. That is so of whoever waits for it, and of nobody who types something else by now.
            if (!waits) return void page.say(`You went on to something else, so nothing was saved. Press ${quoted(DOWNLOAD)} again.`);
            return (await kernel.download({ kind: "file", path }).then(() => true, isAnother)) && isStill();
          });
          // A prompt that is there no more is asked about no more, whatever became of its file.
          if (isIt === false && (await anew())) page.say(`${quoted(nameOf(path))} changed or was removed while it was saving. What was saved, if anything, may not be what was described. This is how it is now.`);
        };
        return {
          shown: [el("p", {}, `${why}. It is ${bytes(size)}, written ${written}. Download it to check it before you replace it.`), button(DOWNLOAD, save)],
          send: "Replace anyway",
        };
      },
    });
  const left = new AbortController();
  const waiting = el("div", { class: "rows" });
  /** Keeps `file` in a row of its own, which says why it did not get here and asks what is to become of it. */
  const waits = (file: Placed, says: string, act: string, ...shown: Node[]) => {
    const over = (): void => {
      asked.remove();
      focuses(put);
    };
    const asked: HTMLElement = el("div", {}, row(file.name, says, button(act, () => (over(), place(file))), button("Leave it out", over)), ...shown);
    waiting.append(asked);
    page.feedback("Not every file was put here: see below.");
    return asked;
  };
  /** Whether nobody knows what became of a call: it was sent, and its answer was lost. */
  const isLost = (error: unknown) => error instanceof Refused && error.refusal.class === "uncertain";
  // A write whose answer was lost may have been done, all of it: that is said, and not that it was not.
  const fails = (file: Placed, error: unknown) => waits(file, isLost(error) ? "CYFR didn’t confirm that it was put here. Check the file here before you try again." : `${file.isPart ? "Only a part of it was put here." : "It wasn’t put here."} ${why(error, "")}`.trim(), "Try again");
  /** Asks whether `file` is to take the place of another, which is there: it is replaced once its person was shown it, and then that very one. */
  const asks = async (file: Placed): Promise<void> => {
    let asked: HTMLElement | undefined;
    const anew = async () => {
      if (!asked?.isConnected) return false;
      asked.remove();
      await asks(file).catch((error) => fails(file, error));
      return true;
    };
    const now = await stood(file.path, anew, (size) => `There’s already one here, ${bytes(size)}, and it wasn’t replaced. If you replace it, it’s gone right away, before yours is fully here.`);
    file.seen = now?.revision ?? 0;
    asked = now?.now ? waits(file, now.now.says, now.now.send ?? "Replace it", ...now.now.shown) : waits(file, "The one that was here is gone, and this one wasn’t put here.", "Put it here");
  };
  /** Puts `files` here, each whatever became of the one before. */
  const place = async (...files: Placed[]): Promise<void> => {
    page.feedback("");
    for (const file of files) {
      try {
        if (await write(kernel, file)) file.placed?.();
        else await asks(file);
      } catch (error) {
        fails(file, error);
      }
    }
    if (left.signal.aborted) return;
    await Promise.all([list.again(), offered.again()]);
  };
  const put: HTMLButtonElement = button("Put files here", async () => {
    put.disabled = true;
    // A question about a page that was left is about nothing any more: it is taken back.
    const chosen = await page.does(() => kernel.pick({ accept: [], many: true }, left.signal), "Files couldn’t be chosen.");
    if (chosen?.length) await place(...chosen.map(({ name, bytes }) => ({ name, path: `${at}${name}`, content: new Uint8Array(bytes), seen: 0, isPart: false })));
    put.disabled = false;
  }, { class: "primary" });
  page.actions(put);
  const offered = offers(ground, page, at, list, puts?.thread);
  page.add(
    el(
      "div",
      { class: "page-columns" },
      part(
        "Current folder",
        el("div", { class: "acts filter-bar", role: "group", "aria-label": "Folder path" },
          at !== ROOT && button("Up", () => go({ page: "files", path: parentOf(at) }), { class: "back-link" }),
          el("code", {}, at),
        ),
        waiting,
        list.element,
        el(
          "div",
          { class: "part-actions" },
          page.form("file.write", [{ name: "path", value: at, names: true }, { name: "content", kind: "long" }], ({ path, content }, over = 0) => ({ path, content: { text: content }, seen: over }), () => list.again(), "New text file", undefined, {
            of: ({ path }) => path ?? "",
            over: {
              there: async ({ path }, anew) =>
                (await stood(path, anew, (size) => `There’s already a ${path}, ${bytes(size)}. Nothing was written, and what you typed is still here. Rename this one, or replace that one.`)) ?? { revision: 0 },
            },
          }),
          page.form("file.move", [{ name: "path", value: at }, { name: "to", value: at }], ({ path, to }) => ({ path, to }), () => list.again(), "Move or rename", undefined, { of: () => at }),
        ),
      ),
      offered.element,
    ),
  );
  if (puts) {
    const { files, thread } = puts;
    const [them, are, it] = files.length === 1 ? [quoted(files[0]?.name ?? ""), "is", "it"] : [`${files.length} files`, "are", "them"];
    let there = 0;
    put.disabled = true;
    void place(...files.map(({ name, bytes }) => {
      const path = `${at}${name}`;
      return { name, path, content: new Uint8Array(bytes), seen: 0, isPart: false, placed: () => (there++, offered.chooses(path)) };
    })).finally(() => {
      put.disabled = false;
      if (there === files.length) page.feedback(`${them} ${are} in Files.${thread === undefined ? "" : ` Offer ${it} under Offered files.`}`);
    });
    page.feedback(`Putting ${them} in Files…`);
  }
  return { element: page.element, anew: () => page.anew(), end: () => left.abort() };
}

/** What saves the file that another would replace. */
const DOWNLOAD = "Download the one that is here";

/** Begins as something is pressed, and says once what came of it is there whether its person waits for that: they pressed no key, nothing else, and went nowhere on the page since. */
function stays(): () => boolean {
  let is = true;
  const goes = (event: Event) => void (is &&= (event as KeyboardEvent).repeat === true);
  const ways = ["keydown", "pointerdown", "focusin"];
  for (const way of ways) addEventListener(way, goes, true);
  return () => {
    for (const way of ways) removeEventListener(way, goes, true);
    return is;
  };
}

/** Takes a refusal that a file is gone, was changed as it was read, or ends before where it was to be read on from, for its being another than was asked for. */
function isAnother(error: unknown): false {
  if (error instanceof Refused && ["file_not_found", "file_changed", "piece_invalid"].includes(error.refusal.reason)) return false;
  throw error;
}

/** When what is at `path` was written, at the revision it was read of. */
async function writtenAt(kernel: Kernel, path: string, revision: number): Promise<number> {
  for (let after: string | undefined, more = true; more; more = after !== undefined) {
    const { files } = await kernel.call("file.list", { folder: parentOf(path), ...(after ? { after } : {}) });
    for (const listed of files.files) if ("file" in listed && listed.file.name === nameOf(path) && listed.file.revision === revision) return listed.file.written_at;
    after = files.next;
  }
  throw new Error("changed as it was read");
}

/** A file on its way to its place. */
interface Placed {
  name: string;
  path: string;
  content: Uint8Array;
  /** The revision that is there as far as its person was shown, or 0 for none: over another nothing is written. */
  seen: number;
  /** What is there is a beginning of it. */
  isPart: boolean;
  /** Told once all of it is there. */
  placed?: () => void;
}

/** Writes `file` a piece behind the other, each behind the one this very upload wrote. Resolves to whether all of it is there: where it is not, what is there is another than was seen. */
async function write(kernel: Kernel, file: Placed): Promise<boolean> {
  const { path, content } = file;
  for (let behind = 0; behind === 0 || behind < content.length; behind += PIECE) {
    const isLast = behind + PIECE >= content.length;
    const piece = { base64: toBase64(content.subarray(behind, behind + PIECE)) };
    const answer = await kernel.call("file.write", { path, seen: file.seen, content: piece, ...(behind > 0 ? { behind } : {}) });
    const written = "written" in answer ? answer.written : undefined;
    // What was there already is somebody else's, however alike, unless it is the one that was seen. All of the file at once is the same whoever put it there.
    const isTheirs = written?.already === true && written.revision !== file.seen && !(isLast && behind === 0);
    file.isPart = written !== undefined && !isTheirs && !isLast;
    if (!written || isTheirs) return false;
    file.seen = written.revision;
  }
  return true;
}

/** What `whole`, the bytes of the file at `path`, looks like: its picture, its Markdown or its text. What is called a picture and is none is what else it is. */
export function preview(whole: Uint8Array<ArrayBuffer>, path: string, pictures: Pictures, asks: Asks): HTMLElement[] {
  const type = pictureType(path);
  return type ? [pictures.show(whole, type, nameOf(path), () => asText(whole, path, asks))] : asText(whole, path, asks);
}

function asText(whole: Uint8Array<ArrayBuffer>, path: string, asks: Asks): HTMLElement[] {
  const text = textOf(whole);
  if (text === undefined) return [el("p", {}, "This file can’t be shown here.")];
  if (!/\.(?:md|markdown)$/i.test(path)) return [el("pre", {}, text)];
  // What a text says of itself before it begins is settings, and no Markdown.
  const [head = "", settings] = /^---\r?\n(?=[\w-]+:)([^]*?)\r?\n---(?:\r?\n|$)/.exec(text) ?? [];
  return [...(settings === undefined ? [] : [el("pre", {}, settings)]), el("div", { class: "markdown" }, ...drawn(text.slice(head.length), asks))];
}

/** A file on the screen: its picture, its Markdown or its text. */
function file(ground: Ground, path: string): View {
  const { kernel, go } = ground;
  const page = new Page(ground, nameOf(path), path);
  const pictures = new Pictures();
  const shown = el("div", { class: "file file-preview" });
  let over = false;
  const read = async (isAsked = false): Promise<void> => {
    shown.replaceChildren(el("p", { class: "quiet", role: "status" }, "Loading…"));
    const parts: Uint8Array<ArrayBuffer>[] = [];
    let first: number | undefined;
    for (let from: number | undefined = 0; from !== undefined; ) {
      const start: number = from;
      const answer = await page[isAsked ? "does" : "reads"](() => kernel.call("file.read", { path, ...(start > 0 ? { from: start } : {}) }), "That file couldn’t be read.");
      if (over) return;
      if (!answer) return shown.replaceChildren(button("Try again", () => read(true)));
      const { content, next, revision, size } = answer.piece;
      if (size > SHOWN) return shown.replaceChildren(el("p", {}, `It is ${bytes(size)}: download it to look at it.`));
      if (revision !== (first ??= revision)) return shown.replaceChildren(el("p", {}, "It changed while it was read. Open it again."));
      parts.push("text" in content ? new TextEncoder().encode(content.text) : fromBase64(content.base64));
      from = next;
    }
    shown.replaceChildren(...preview(joined(parts), path, pictures, ground.asks));
  };
  page.actions(
    button("Parent folder", () => go({ page: "files", path: parentOf(path) }), { class: "back-link" }),
    button("Download", () => saves(page, ground, path), { class: "primary" }),
  );
  if (path === APPEARANCE_PATH) page.add(el("p", { class: "quiet" }, "This keeps your theme and canvas from Settings. If you remove or rename it, CYFR goes back to CYFR Classic and Studio."));
  page.add(shown);
  void read();
  return {
    element: page.element,
    end() {
      over = true;
      pictures.end();
    },
  };
}

type Offers = Extract<FileOffersAnswer, { offers: unknown }>["offers"]["offers"];

/** What the list of offers does not show, and where that is. */
/** How a copy that was offered stands, in words. */
const OFFERED: Record<Offer["state"], readonly [says: string, tone?: "good" | "wait"]> = { offered: ["Offered", "wait"], accepted: ["Accepted", "good"], declined: ["Declined"], withdrawn: ["Withdrawn"], ended: ["Ended"] };
const SENT = "Files sent with a message aren’t listed here. They’re in the thread.";

/** Copies offered in a shared thread: to someone, and to this person, who has them put in the folder `at`, whose list is `here`. The thread is chosen already where it is `named`. */
function offers(ground: Ground, page: Page, at: string, here: Listing, named?: string): { element: HTMLElement; again(): Promise<void>; chooses(path: string): void } {
  const { kernel, people, go } = ground;
  const threads = new Choices("You’re not in any shared thread.");
  const whom = new Choices("Nobody else is in this thread.", { ofPeople: true, takesOnly: true });
  const selects = () => {
    // What is still being read is of the thread that was chosen before.
    reading++;
    offer.hidden = thread.read() === undefined;
    reads();
    if (offer.hidden) return shown.replaceChildren();
    const chosen = thread.read() as string;
    void whom.offer(() => seated(ground, chosen));
    return read();
  };
  const thread = picker("Shared thread", threads, { ...(named !== undefined && { value: named }), chose: selects });
  /** The thread that is chosen, whole: a narrow list shows the beginning alone, which another may have too. */
  const whole = el("p", { class: "quiet" });
  const reads = () => void (whole.textContent = threads.now.find(([of]) => of === thread.read())?.[1] ?? "");
  threads.watch(reads);
  void threads.offer(() => sharedChoices(ground));
  // Somebody may be called something else by now, or somebody else what they are, and a home that was away is back.
  people.says(thread.element, () => {
    threads.anew();
    if (thread.read() !== undefined) whom.anew();
  });
  const shown = el("div", { class: "rows" });
  let reading = 0;
  /** Shows what was taken where it is, and says of each file where that is. What is not in its place yet the home puts there by itself. */
  const taken = async ({ accepted: { files } }: FileAcceptAnswer) => {
    await Promise.all([read(), here.again()]);
    const at = new Map<string | undefined, string[]>();
    for (const { name, path } of files) {
      const folder = path === undefined ? undefined : parentOf(path);
      at.set(folder, [...(at.get(folder) ?? []), quoted(name)]);
    }
    const are = (names: string[]) => (names.length === 1 ? `${names[0]} is` : names.length <= NAMED ? `${names.slice(0, -1).join(", ")} and ${names.at(-1)} are` : `${names.length} files are`);
    const says = [...at].flatMap(([folder, names]) => [
      el("br"),
      ...(folder === undefined ? [`${are(names)} still on the way: look in Files again in a moment.`] : [`${are(names)} in `, button(folder, () => go({ page: "files", path: folder }), { class: "link" })]),
    ]);
    page.arrived("Saved.", el("span", {}, ...says));
  };
  const read = async () => {
    const mine = ++reading;
    const found: Offers = [];
    const chosen = thread.read();
    // What was done of a thread that is chosen no more is read of none.
    if (chosen === undefined) return shown.replaceChildren();
    const of = { thread: chosen };
    shown.replaceChildren(el("p", { class: "quiet", role: "status" }, "Loading…"));
    for (let before: string | undefined, more = true; more; more = before !== undefined) {
      const answer = await page.does(() => kernel.call("file.offers", { ...of, ...(before ? { before } : {}) }));
      if (mine !== reading) return;
      if (!answer) return shown.replaceChildren(button("Try again", read));
      found.push(...answer.offers.offers);
      before = answer.offers.next;
    }
    // Offered and sent are two things: whoever looks here for what was sent with a message is told where that is.
    if (found.length === 0) return shown.replaceChildren(el("p", { class: "quiet", role: "status" }, "No copy of a file was offered to you or by you in this thread. ", SENT), button("Open the thread", () => go({ page: "thread", thread: chosen })));
    const rows = new Rows<Offers[number]>(shown, ({ offer, from, to, state, expires_at }, what) => {
      const open = state === "offered";
      const mine = from === people.me?.person;
      const context = el("div", { class: "metadata" }, pill(...OFFERED[state]), el("div", {}, people.shows(from), " to ", people.shows(to)), open && el("div", { class: "numeric" }, `Until ${when(expires_at)}`));
      return row(what, context, open && !mine && page.act("file.accept", { ...of, offer, folder: at }, taken), open && !mine && page.act("file.decline", { ...of, offer }, read), open && mine && page.act("file.withdraw", { ...of, offer }, read));
    }, ({ offer, files }) => [offer, files.map(({ name, size }) => `${name} (${bytes(size)})`).join(", ")]);
    rows.set(found);
  };
  // Nobody types a path: whoever offers a file chooses it of those that are here, each called as it is under the folder of all.
  const paths = new Choices("No files here.");
  const more = el("span", { class: "quiet", role: "status" });
  const put = new Set<string>();
  const again = () => paths.again(async () => {
    const { paths: found, isAll } = await under(kernel, at);
    more.textContent = isAll ? "" : "There are more files than are listed here. Open a folder first, and offer from there.";
    return [...new Set([...put, ...found])].map((path): Choice => [path, path.slice(ROOT.length)]);
  });
  const chosen = pickers(words("file.offer").labels.files ?? "Files", paths);
  const offer = page.form("file.offer", [
    { name: "to", kind: "pick", choices: whom },
    { name: "files", make: () => ({ ...chosen, element: el("span", {}, chosen.element, more), read: () => (chosen.read().length > 0 ? chosen.read() : undefined) }) },
  ], ({ to, files }) => ({ thread: thread.read() as string, to, files }), async () => {
    await read();
    page.feedback("Offered.");
  }, "Offer files to someone") as HTMLElement as HTMLDetailsElement;
  offer.addEventListener("toggle", () => void (offer.open && again()));
  offer.hidden = true;
  if (named !== undefined) {
    void selects();
    offer.open = true;
  }
  return {
    element: part("Offered files", el("p", { class: "quiet" }, `Choose a shared thread to see the copies of files offered to you or by you in it, or to offer some. ${SENT}`), thread.element, whole, shown, offer),
    again: async () => void (offer.open && (await again())),
    chooses(path) {
      put.add(path);
      chosen.choose(path);
    },
  };
}
