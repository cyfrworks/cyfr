// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A person's own files, under `data/`: what is in a folder, one of them on
// the screen, and copies offered to someone in a shared thread.

import { Pictures, fromBase64, pictureType, toBase64 } from "./blobs.ts";
import { type View, button, el } from "./dom.ts";
import type { FileOffersAnswer } from "./gen/file.ts";
import { drawn } from "./markdown.ts";
import { type Ground, Page, bytes, part, row, several, when } from "./parts.ts";

/** Where a person's files begin. */
export const ROOT = "data/";
/** The most of a file that is shown. One that is longer is downloaded. */
const SHOWN = 2_000_000;
/** The most of a file one call writes: its base64 is a third longer, and a call holds no more. */
const PIECE = 180_000;

const nameOf = (path: string) => path.slice(path.lastIndexOf("/", path.length - 2) + 1);
const parentOf = (path: string) => path.slice(0, path.lastIndexOf("/", path.length - 2) + 1);

export function files(ground: Ground, at = ROOT): View {
  return at.endsWith("/") ? folder(ground, at) : file(ground, at);
}

function folder(ground: Ground, at: string): View {
  const { kernel, go } = ground;
  const page = new Page(ground, "Files", at);
  const list = page.list(
    async (after) => {
      const { files } = await kernel.call("file.list", { folder: at, ...(after ? { after } : {}) });
      return { items: files.files, next: files.next };
    },
    (listed, again) => {
      if ("folder" in listed) return row(`${listed.folder}/`, "folder", button("Open", () => go({ page: "files", path: `${at}${listed.folder}/` })), page.act("file.delete", { path: `${at}${listed.folder}/` }, again));
      const { name, size, revision, written_at } = listed.file;
      const path = `${at}${name}`;
      return row(name, `${bytes(size)}, ${when(written_at)}`, button("Show", () => go({ page: "files", path })), button("Download", () => page.does(() => kernel.download(path))), page.act("file.delete", { path, seen: revision }, again));
    },
    "This folder is empty.",
  );
  const picked = el("input", { type: "file", multiple: "", hidden: "", "aria-label": "Files to put here" });
  const put = button("Put files here", () => picked.click());
  picked.addEventListener("change", async () => {
    const chosen = [...(picked.files ?? [])];
    picked.value = "";
    put.disabled = true;
    for (const one of chosen) if (!(await page.does(() => write(ground, `${at}${one.name}`, one)))) break;
    put.disabled = false;
    void list.again();
  });
  page.add(
    el("div", { class: "acts" }, at !== ROOT && button("Up", () => go({ page: "files", path: parentOf(at) })), put, picked),
    list.element,
    page.form("file.write", [{ name: "path", label: "Called", like: "notes.md" }, { name: "content", kind: "long" }], ({ path, content }) => ({ path: `${at}${path}`, content: { text: content } }), () => list.again(), "New text file"),
    page.form("file.move", [{ name: "path", value: at }, { name: "to", value: at }], ({ path, to }) => ({ path, to }), () => list.again(), "Move or rename"),
    offers(ground, page, at),
  );
  return { element: page.element };
}

/** Writes `from` at `path`, a piece behind the other. Resolves to true once all of it is written. */
async function write({ kernel }: Ground, path: string, from: Blob): Promise<true> {
  const content = new Uint8Array(await from.arrayBuffer());
  let seen: number | undefined;
  for (let behind = 0; behind === 0 || behind < content.length; behind += PIECE) {
    const piece = { base64: toBase64(content.subarray(behind, behind + PIECE)) };
    const answer = await kernel.call("file.write", { path, content: piece, ...(behind > 0 ? { behind } : {}), ...(seen === undefined ? {} : { seen }) });
    if (!("written" in answer)) throw new Error("changed");
    seen = answer.written.revision;
  }
  return true;
}

/** A file on the screen: its picture, its Markdown or its text. */
function file(ground: Ground, path: string): View {
  const { kernel, go } = ground;
  const page = new Page(ground, nameOf(path), path);
  const pictures = new Pictures();
  const shown = el("div", { class: "file" }, el("p", { class: "quiet" }, "Reading…"));
  let over = false;
  const read = async () => {
    const parts: Uint8Array<ArrayBuffer>[] = [];
    let first: number | undefined;
    for (let from: number | undefined = 0; from !== undefined; ) {
      const start: number = from;
      const answer = await page.does(() => kernel.call("file.read", { path, ...(start > 0 ? { from: start } : {}) }), "That file could not be read.");
      if (over || !answer) return shown.replaceChildren();
      const { content, next, revision, size } = answer.piece;
      if (size > SHOWN) return shown.replaceChildren(el("p", {}, `It is ${bytes(size)}: download it to look at it.`));
      if (revision !== (first ??= revision)) return shown.replaceChildren(el("p", {}, "It changed while it was read. Open it again."));
      parts.push("text" in content ? new TextEncoder().encode(content.text) : fromBase64(content.base64));
      from = next;
    }
    const whole = new Uint8Array(parts.reduce((sum, { length }) => sum + length, 0));
    let at = 0;
    for (const piece of parts) {
      whole.set(piece, at);
      at += piece.length;
    }
    shown.replaceChildren(...draw(whole));
  };
  function draw(whole: Uint8Array<ArrayBuffer>): HTMLElement[] {
    const type = pictureType(path);
    if (type) return [pictures.show(whole, type, nameOf(path))];
    let text: string;
    try {
      text = new TextDecoder("utf-8", { fatal: true }).decode(whole);
    } catch {
      return [el("p", {}, "It is no text and no picture this page shows. Download it to open it elsewhere.")];
    }
    if (/\.(?:md|markdown)$/i.test(path)) return [el("div", { class: "markdown" }, ...drawn(text, ground.asks))];
    return [el("pre", {}, text)];
  }
  page.add(el("div", { class: "acts" }, button("Its folder", () => go({ page: "files", path: parentOf(path) })), button("Download", () => page.does(() => kernel.download(path)))), shown);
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
  const thread = el("input", { "aria-label": "Shared thread, by its id", placeholder: "sth_…" });
  const shown = el("div", { class: "rows" });
  const read = async () => {
    const found: Offers = [];
    for (let before: string | undefined, more = true; more; more = before !== undefined) {
      const answer = await page.does(() => kernel.call("file.offers", { thread: thread.value.trim(), ...(before ? { before } : {}) }));
      if (!answer) return;
      found.push(...answer.offers.offers);
      before = answer.offers.next;
    }
    const of = { thread: thread.value.trim() };
    shown.replaceChildren(
      ...found.map(({ offer, files, from, to, state, expires_at }) => {
        const open = state === "offered";
        const mine = from === people.me?.person;
        const what = files.map(({ name, size }) => `${name} (${bytes(size)})`).join(", ");
        return row(what, `${people.name(from)} to ${people.name(to)}, ${state}${open ? ` until ${when(expires_at)}` : ""}`, open && !mine && page.act("file.accept", { ...of, offer, folder: at }, read), open && !mine && page.act("file.decline", { ...of, offer }, read), open && mine && page.act("file.withdraw", { ...of, offer }, read));
      }),
      ...(found.length === 0 ? [el("p", { class: "quiet" }, "None is offered there.")] : []),
    );
  };
  return part(
    "Offered files",
    el("div", { class: "acts" }, thread, button("Look", read)),
    shown,
    page.form("file.offer", [{ name: "thread", like: "sth_…" }, { name: "to", like: "usr_…" }, { name: "files", value: at }], ({ thread, to, files }) => ({ thread, to, files: several(files) }), () => page.say("Offered."), "Offer files to someone"),
  );
}
