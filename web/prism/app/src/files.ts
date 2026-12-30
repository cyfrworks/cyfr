// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A person's own files, under `data/`: what is in a folder, one of them on
// the screen, and copies offered to someone in a shared thread.

import { APPEARANCE_PATH } from "./appearance.ts";
import { Pictures, fromBase64, joined, pictureType, textOf, toBase64 } from "./blobs.ts";
import { words } from "./catalog.ts";
import { type View, button, el, sure } from "./dom.ts";
import type { FileOffersAnswer } from "./gen/file.ts";
import { type Asks, drawn } from "./markdown.ts";
import { type Choice, Choices, type Ground, Page, bytes, part, picker, pill, row, several, when } from "./parts.ts";
import { SHOWN } from "./there.ts";
import { seated, sharedChoices } from "./threads.ts";

/** Where a person's files begin. */
export const ROOT = "data/";
/** The most of a file one call writes: its base64 is a third longer, and a call holds no more. */
const PIECE = 180_000;

const nameOf = (path: string) => path.slice(path.lastIndexOf("/", path.length - 2) + 1);
const parentOf = (path: string) => path.slice(0, path.lastIndexOf("/", path.length - 2) + 1);

export function files(ground: Ground, at = ROOT): View {
  return at.endsWith("/") ? folder(ground, at) : file(ground, at);
}

function folder(ground: Ground, at: string): View {
  const { kernel, go } = ground;
  const page = new Page(ground, "Files", "Browse your files and offer copies in shared threads.");
  const list = page.list(
    async (after) => {
      const { files } = await kernel.call("file.list", { folder: at, ...(after ? { after } : {}) });
      return { items: files.files, next: files.next };
    },
    (listed, again) => {
      if ("folder" in listed) {
        const inner = `${at}${listed.folder}/`;
        // Everything in it goes: how much that is is said first, and only that goes.
        const look = async () => {
          const counted = await page.does(() => kernel.call("file.list", { folder: inner, whole: true }));
          const whole = counted?.files.whole;
          if (counted && !whole) {
            page.feedback(`${listed.folder}/ is gone already.`);
            again();
          }
          return whole && { label: `Delete ${whole.files.toLocaleString()} ${whole.files === 1 ? "file" : "files"} in ${listed.folder}/`, seen: whole.digest };
        };
        const remove = async (whole: string) => {
          if (await page.does(() => kernel.call("file.delete", { path: inner, whole }))) again();
        };
        return row(`${listed.folder}/`, pill("Folder"), button("Open", () => go({ page: "files", path: inner })), sure(words("file.delete").title, remove, look));
      }
      const { name, size, revision, written_at } = listed.file;
      const path = `${at}${name}`;
      const isLook = path === APPEARANCE_PATH;
      return row(
        name,
        el("span", { class: "metadata numeric" }, el("span", {}, bytes(size)), el("span", {}, when(written_at)), isLook && el("span", { class: "metadata-detail" }, "Your theme and thread view, as you chose them in Settings")),
        button("Show", () => go({ page: "files", path })),
        button("Download", () => page.does(() => kernel.download({ kind: "file", path }))),
        // Without it a person's Prism would look another way everywhere: that is chosen where they chose it.
        isLook ? button("Change in Settings", () => go({ page: "settings", section: "appearance" })) : page.act("file.delete", { path, seen: revision }, again),
      );
    },
    "This folder is empty.",
  );
  let over = false;
  const put = button("Put files here", async () => {
    put.disabled = true;
    const chosen = await page.does(() => kernel.pick({ accept: [], many: true }), "Files could not be picked.");
    if (over) return;
    for (const one of chosen ?? []) if (!(await page.does(() => write(ground, `${at}${one.name}`, one.bytes)))) break;
    put.disabled = false;
    if (!over && chosen?.length) void list.again();
  }, { class: "primary" });
  page.actions(put);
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
        list.element,
        el(
          "div",
          { class: "part-actions" },
          page.form("file.write", [{ name: "path", label: "Called", like: "notes.md", names: true }, { name: "content", kind: "long" }], ({ path, content }) => ({ path: `${at}${path}`, content: { text: content } }), () => list.again(), "New text file", undefined, { of: ({ path }) => `${at}${path ?? ""}` }),
          page.form("file.move", [{ name: "path", value: at }, { name: "to", value: at }], ({ path, to }) => ({ path, to }), () => list.again(), "Move or rename", undefined, { of: () => at }),
        ),
      ),
      offers(ground, page, at),
    ),
  );
  return { element: page.element, end: () => void (over = true) };
}

/** Writes `from` at `path`, a piece behind the other. Resolves to true once all of it is written. */
async function write({ kernel }: Ground, path: string, from: ArrayBuffer): Promise<true> {
  const content = new Uint8Array(from);
  let seen: number | undefined;
  for (let behind = 0; behind === 0 || behind < content.length; behind += PIECE) {
    const piece = { base64: toBase64(content.subarray(behind, behind + PIECE)) };
    const answer = await kernel.call("file.write", { path, content: piece, ...(behind > 0 ? { behind } : {}), ...(seen === undefined ? {} : { seen }) });
    if (!("written" in answer)) throw new Error("changed");
    seen = answer.written.revision;
  }
  return true;
}

/** What `whole`, the bytes of the file at `path`, looks like: its picture, its Markdown or its text. */
export function preview(whole: Uint8Array<ArrayBuffer>, path: string, pictures: Pictures, asks: Asks): HTMLElement[] {
  const type = pictureType(path);
  if (type) return [pictures.show(whole, type, nameOf(path))];
  const text = textOf(whole);
  if (text === undefined) return [el("p", {}, "It is no text and no picture this page shows.")];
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
  const read = async () => {
    shown.replaceChildren(el("p", { class: "quiet", role: "status" }, "Reading the file…"));
    const parts: Uint8Array<ArrayBuffer>[] = [];
    let first: number | undefined;
    for (let from: number | undefined = 0; from !== undefined; ) {
      const start: number = from;
      const answer = await page.does(() => kernel.call("file.read", { path, ...(start > 0 ? { from: start } : {}) }), "That file could not be read.");
      if (over) return;
      if (!answer) return shown.replaceChildren(button("Try again", read));
      const { content, next, revision, size } = answer.piece;
      if (size > SHOWN) return shown.replaceChildren(el("p", {}, `It is ${bytes(size)}: download it to look at it.`));
      if (revision !== (first ??= revision)) return shown.replaceChildren(el("p", {}, "It changed while it was read. Open it again."));
      parts.push("text" in content ? new TextEncoder().encode(content.text) : fromBase64(content.base64));
      from = next;
    }
    shown.replaceChildren(...preview(joined(parts), path, pictures, ground.asks));
  };
  page.actions(
    button("Its folder", () => go({ page: "files", path: parentOf(path) }), { class: "back-link" }),
    button("Download", () => page.does(() => kernel.download({ kind: "file", path })), { class: "primary" }),
  );
  if (path === APPEARANCE_PATH) page.add(el("p", { class: "quiet" }, "This keeps your theme and thread view, as you chose them in Settings. Removed or renamed, it is not found the next time Prism looks, and Prism goes back to CYFR Classic and the Studio view."));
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

/** Copies offered in a shared thread: to someone, and to this person. */
function offers(ground: Ground, page: Page, at: string): HTMLElement {
  const { kernel, people } = ground;
  const threads = new Choices("You share no threads.");
  const whom = new Choices("Nobody else sits in this thread.");
  const thread = picker("Shared thread", threads, {
    chose: () => {
      // What is still being read is of the thread that was chosen before.
      reading++;
      offer.hidden = thread.read() === undefined;
      if (offer.hidden) return shown.replaceChildren();
      void whom.offer(others());
      return read();
    },
  });
  void threads.offer(sharedChoices(ground));
  const others = async (): Promise<Choice[]> => (await seated(ground, thread.read() as string)).map(({ person, words }) => [person, words]);
  const shown = el("div", { class: "rows" });
  let reading = 0;
  const read = async () => {
    const mine = ++reading;
    const found: Offers = [];
    const chosen = thread.read();
    // What was done of a thread that is chosen no more is read of none.
    if (chosen === undefined) return shown.replaceChildren();
    const of = { thread: chosen };
    shown.replaceChildren(el("p", { class: "quiet", role: "status" }, "Reading the offers…"));
    for (let before: string | undefined, more = true; more; more = before !== undefined) {
      const answer = await page.does(() => kernel.call("file.offers", { ...of, ...(before ? { before } : {}) }));
      if (mine !== reading) return;
      if (!answer) return shown.replaceChildren(button("Try again", read));
      found.push(...answer.offers.offers);
      before = answer.offers.next;
    }
    shown.replaceChildren(
      ...found.map(({ offer, files, from, to, state, expires_at }) => {
        const open = state === "offered";
        const mine = from === people.me?.person;
        const what = files.map(({ name, size }) => `${name} (${bytes(size)})`).join(", ");
        const context = el("span", { class: "metadata" }, pill(state), el("span", {}, `${people.name(from)} to ${people.name(to)}`), open && el("span", { class: "numeric" }, `Until ${when(expires_at)}`));
        return row(what, context, open && !mine && page.act("file.accept", { ...of, offer, folder: at }, read), open && !mine && page.act("file.decline", { ...of, offer }, read), open && mine && page.act("file.withdraw", { ...of, offer }, read));
      }),
      ...(found.length === 0 ? [el("p", { class: "quiet", role: "status" }, "No files are offered in this thread.")] : []),
    );
  };
  const offer = page.form("file.offer", [{ name: "to", kind: "pick", choices: whom }, { name: "files", value: at }], ({ to, files }) => ({ thread: thread.read() as string, to, files: several(files) }), async () => {
    await read();
    page.feedback("Offered.");
  }, "Offer files to someone");
  offer.hidden = true;
  return part("Offered files", el("p", { class: "quiet" }, "Choose a shared thread to see the files offered in it, or to offer some."), thread.element, shown, offer);
}
