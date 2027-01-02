// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The application's frame and its one port. The application asks and the
// kernel decides what is carried: an operation or a stream the catalog
// keeps to the kernel is refused here, before the home hears of it.

import { may } from "./allow.ts";
import type { Asset, Assets } from "./assets.ts";
import type { Bar } from "./bar.ts";
import { fromBase64 } from "./bytes.ts";
import type { Confirmations } from "./confirm.ts";
import { el } from "./dom.ts";
import type { Forms } from "./forms.ts";
import { showOwn } from "./own.ts";
import type { Browser } from "./shell.ts";
import { type Outcome, copied, unreadable } from "./outcome.ts";
import type { Seq, Sync } from "./sync.ts";
import type { Rejection, Saved, ToApp, Whereabouts } from "../../shared/src/port.ts";
import { type Fault, type FromHost, LIMITS, type ToHost, count, fault, isEntry, isObject, isWithinAPick, readToHost } from "./wire/port.ts";
import { refused } from "./wire/rejection.ts";

/** What a bridge stands between. */
export interface Between {
  sync: Sync;
  /** Makes the application's calls as it makes the kernel's own: one the home answers once is sent once, and one answered with a card is held until the card is over. */
  calls: Confirmations;
  forms: Forms;
  bar: Bar;
  assets: Assets;
  /** What of the browser the kernel uses for the application, and never hands it. */
  host: Pick<Browser, "copy" | "save">;
  /** Says something to the application, and hands over the bytes that are in it. */
  tell(message: FromHost, bytes?: ArrayBuffer[]): void;
  /** Holds what its person has not sent yet. */
  draft(draft: string): void;
  /** Holds which page of the application its person is on. */
  page(place: Whereabouts): void;
  /** Asks again the cards that were set aside. */
  cards(): void;
  /** Whether something is there that its person has not seen. */
  unread(unread: boolean): void;
  /** Which application this is, by the name its home gives it: a call of its that is signed for is its own to hear of afterwards. */
  app: string;
}

/** What is open under a number of the application's: a call, a stream by the socket's number for it, or an `asset` or a `host`, which can be called off. */
type Request = { is: "call" | "waits"; off: AbortController };
type Open = Request | { is: "stream"; held: number | undefined };
/** The most of each that is open at once. */
const MOST: Record<Open["is"], number> = { call: 56, stream: 60, waits: 128 };

/** What a request to the kernel itself comes to: an answer, and the bytes in it. */
type Reply = Outcome & { bytes?: ArrayBuffer[] };
const cancelled: Reply = { ok: { cancelled: {} } };
/** How large a file is, as the page that lists it says it. */
export const weighs = (size: number) => (size < 1000 ? `${size} ${size === 1 ? "byte" : "bytes"}` : size < 1_000_000 ? `${(size / 1000).toFixed(1)} kB` : `${(size / 1_000_000).toFixed(1)} MB`);

/** What a file is saved as: the last name of its `path`, with nothing in it that a screen or a disk reads as more than letters. */
export const savedAs = (path: string) => path.replace(/^.*\//s, "").replace(/[\p{C}\\/:*?"<>|]|^[. ]+|[. ]+$/gu, "_") || "file";

/** The kernel's end of the port to one page of the application. */
export class Bridge {
  readonly #on: Between;
  readonly #open = new Map<number, Open>();
  #epoch = 0;
  /** Why nothing is taken now, where nothing is. */
  #shut: Fault | undefined = "epoch_over";
  /** The number of the last request there was in this epoch. */
  #last = -1;
  /** The shared threads its person sits in, as far as the pages of their list were read. */
  #listed: unknown[] = [];

  constructor(between: Between) {
    this.#on = between;
  }

  /** The home has a session, its `epoch`th here, and what the one before it was asked is over. */
  raise(epoch: number): void {
    this.over();
    [this.#epoch, this.#last] = [epoch, -1];
  }

  /** Takes what the application says: the home and this page are of one catalog. */
  enable(): void {
    this.#shut = undefined;
  }

  /** Takes nothing more, for `why`. */
  shut(why: Fault): void {
    this.#shut = why;
  }

  /** Ends all there is under this epoch, and says so. */
  over(): void {
    this.#listed = [];
    for (const [id, open] of [...this.#open]) {
      if (open.is === "stream") {
        this.#leave(open);
        this.#end(id, open, "session");
      } else {
        this.#ret(id, open, { refusal: fault("uncertain") });
        open.off.abort();
      }
    }
  }

  /** Takes a message, or refuses it under its unused request number, if any. */
  heard(data: unknown): Fault | undefined {
    const message = this.#shut ?? readToHost(data, this.#epoch);
    if (typeof message === "string") {
      const { epoch, msg } = (data ?? {}) as { epoch?: number; msg?: { id?: unknown } };
      const id = msg?.id;
      if (epoch === this.#epoch && count(id) && id && id > this.#last) this.#tell({ t: "ret", id, refusal: fault(message) });
      return message;
    }
    switch (message.t) {
      case "draft":
        return void this.#on.draft(message.draft);
      case "page":
        return void this.#on.page({ page: message.page, ...(message.thread !== undefined && { thread: message.thread }) });
      case "unread":
        return void this.#on.unread(message.unread);
      case "unsub":
      case "credit":
      case "cancel":
        return void this.#of(message);
    }
    // Two asks are never under one number: the answer to one would be taken for the other's.
    if (message.id <= this.#last) return "number_reused";
    this.#last = message.id;
    const is = message.t === "op" ? "call" : message.t === "sub" ? "stream" : "waits";
    const busy = [...this.#open.values()].filter((open) => open.is === is).length >= MOST[is];
    if (message.t === "sub") return void this.#sub(message, busy);
    const open: Request = { is: is as Request["is"], off: new AbortController() };
    this.#open.set(message.id, open);
    const reply: Promise<Reply> = busy ? Promise.resolve({ refusal: fault("busy") }) : message.t === "op" ? this.#call(message, open) : this.#does(message, open.off.signal);
    void reply.then((came) => this.#ret(message.id, open, came));
    return undefined;
  }

  /** What names a number names something open of its own kind, and does nothing otherwise. */
  #of(message: ToHost & { t: "unsub" | "credit" | "cancel" }): void {
    const open = this.#open.get(message.id);
    if (message.t === "cancel") {
      if (open?.is !== "waits") return;
      this.#open.delete(message.id);
      return open.off.abort();
    }
    if (open?.is !== "stream" || open.held === undefined) return;
    if (message.t === "credit") return this.#on.sync.credit(open.held, message.n);
    this.#open.delete(message.id);
    this.#leave(open);
  }

  /** Reads a stream no further, and gives out nothing on the strength of it. */
  #leave({ held }: Open & { is: "stream" }): void {
    if (held === undefined) return;
    this.#on.sync.unsub(held);
    this.#on.assets.uncovered(held);
  }

  #tell(msg: ToApp, bytes?: ArrayBuffer[]): void {
    this.#on.tell({ epoch: this.#epoch, msg }, bytes);
  }

  /** Answers what is open as `open` under `id`, once. What was called off or is over is answered no more. */
  #ret(id: number, open: Open, { bytes, ...reply }: Reply): void {
    if (this.#open.get(id) !== open) return;
    this.#open.delete(id);
    this.#tell({ t: "ret", id, ...reply }, bytes);
  }

  #end(id: number, open: Open, reason: string): void {
    if (this.#open.get(id) !== open) return;
    this.#open.delete(id);
    this.#tell({ t: "end", id, reason });
  }

  #sub({ id, stream, args, credit, cursor }: ToHost & { t: "sub" }, busy: boolean): void {
    const open: Open = { is: "stream", held: undefined };
    this.#open.set(id, open);
    if (busy || !may("streams", stream)) return this.#end(id, open, busy ? "busy" : "refused");
    const { sync, assets } = this.#on;
    const ev = (seq: Seq, data: unknown) => {
      if (this.#open.get(id) !== open) return;
      assets.covered(held as number, stream, args.thread);
      this.#tell({ t: "ev", id, seq: String(seq), data });
    };
    const held = sync.sub(stream, args, { ev, end: (reason) => (assets.uncovered(held as number), this.#end(id, open, reason)) }, credit, cursor);
    if (held === undefined) return this.#end(id, open, "refused");
    open.held = held;
  }

  async #call({ id, op, args, idem }: ToHost & { t: "op" }, open: Request): Promise<Outcome> {
    // The broker alone reads an asset, over the door it is read at.
    if (may("http", op)) return { refusal: fault("use_asset") };
    if (!may("operations", op)) return { refusal: fault("kernel_only") };
    const { calls, assets } = this.#on;
    const outcome = await calls.held(op, args, idem, open.off.signal, this.#on.app);
    if (this.#open.get(id) === open) {
      if ("ok" in outcome) this.#seats(op, args, outcome.ok);
      else if (typeof args.thread === "string" && ["forbidden", "not_found"].includes(outcome.refusal.class)) assets.ended(args.thread);
    }
    return outcome;
  }

  /** What an answer says of the shared threads its person sits in: one they were taken out of, or that isn’t in their list once all of it was read, is given out nothing of. */
  #seats(op: string, { thread, after }: Record<string, unknown>, ok: unknown): void {
    if (op === "shared_thread.remove") return this.#on.assets.ended(String(thread));
    const page = isObject(ok) && ok.threads;
    // A page is of the reading whose last page it goes on from.
    if (op !== "shared_thread.list" || !isObject(page) || !Array.isArray(page.threads) || (after !== undefined && after !== this.#listed.at(-1))) return;
    if (after === undefined) this.#listed.length = 0;
    this.#listed.push(...page.threads.filter(isObject).map((listed) => listed.thread));
    if (page.more === false) this.#on.assets.seated(new Set(this.#listed));
  }

  /** What is open over whatever is asked of its person now, and would hide it. */
  #covered(): Rejection | undefined {
    const { forms } = this.#on;
    return forms.asked() ? fault("card_open") : forms.dialog.open ? fault("form_open") : undefined;
  }

  /** Why nothing is asked of its person now: something else is. What came over it would hide it, and what took its place would be answered as it. */
  #busy(): Rejection | undefined {
    return this.#covered() ?? (this.#on.bar.asks ? fault("question_open") : undefined);
  }

  /** What the application asked of the kernel itself: an asset, or something of the browser by its person's click, or one of the kernel's own forms, of which it learns the end and never what was typed. */
  async #does(message: ToHost & { t: "asset" | "host" }, called: AbortSignal): Promise<Reply> {
    if (message.t === "asset") {
      const came: Asset | Fault = await this.#on.assets.ask(message.thread, message.blob, called);
      if (typeof came === "string") return { refusal: fault(came) };
      // What is handed over is gone from here: the application is given a copy.
      const bytes = came.bytes.slice().buffer;
      return { ok: { media: came.media, size: bytes.byteLength, bytes }, bytes: [bytes] };
    }
    const refusal = this.#busy();
    if (refusal) return { refusal };
    const { forms, bar, host, calls } = this.#on;
    switch (message.act) {
      case "download":
        return this.#download(message.arg, called);
      case "open_link":
        return (await new Promise<boolean>((done) => called.addEventListener("abort", bar.link(message.arg, done)))) ? { ok: { opened: {} } } : cancelled;
      case "copy": {
        // How much there is stands before it: what is past the box it is shown in isn’t copied unseen.
        const lines = message.arg.split(/\r\n|[\n\v\f\r\u0085\u2028\u2029]/).length;
        const long = lines > 1 ? `${lines} lines` : message.arg.length > 120 ? `${message.arg.length} characters` : "";
        const box = el("q", {}, message.arg);
        const asked = this.#asks([long ? `Copy all of it, ${long}? Scroll to read it. ` : "Copy ", box], "Copy", called);
        // Letters may be so wide that few of them are more than the box shows.
        if (!long && box.scrollHeight > box.clientHeight) box.before("all of it? Scroll to read it. ");
        if (!(await asked)) return cancelled;
        return copied(host.copy(message.arg));
      }
      case "pick":
        return this.#pick(message.arg, called);
      case "cards":
        this.#on.cards();
        return { ok: { shown: {} } };
      case "security":
        return { ok: await showOwn(forms, () => !this.#busy(), called) };
      case "secret_form":
        return { ok: await forms.secret(called, message.arg === undefined ? {} : isEntry(message.arg) ? { entry: message.arg } : { service: message.arg }) };
      case "homes":
        // A browser's page is of one, and another is at its own address.
        return { ok: await forms.ask("This CYFR", `${calls.origin}. Another of yours is at its own address.`, [], undefined, { called }) };
      default:
        return { ok: await forms[({ pair_form: "pair", share_form: "share" } as const)[message.act]](called) };
    }
  }

  /** Has its person choose files of this device, once they said so in the bar. Their names and their bytes are handed over, and never where they are. */
  async #pick({ accept, many }: { accept: string[]; many: boolean }, called: AbortSignal): Promise<Reply> {
    if (!(await this.#asks([many ? "Choose files from this device?" : "Choose a file from this device?"], "Choose", called))) return cancelled;
    const input = el("input", { type: "file", accept: accept.join(","), hidden: "", ...(many ? { multiple: "" } : {}) });
    // Some browsers say nothing of one that is on no page.
    document.body.append(input);
    const files = await new Promise<File[]>((resolve) => {
      input.onchange = input.oncancel = () => resolve(Array.from(input.files ?? []));
      input.click();
    });
    input.remove();
    if (files.length === 0) return cancelled;
    if (!isWithinAPick(files.map(({ size }) => size))) return { refusal: fault("too_large") };
    try {
      const picked = await Promise.all(files.map(async (file) => ({ name: file.name, media: file.type, size: file.size, bytes: await file.arrayBuffer() })));
      return { ok: { picked }, bytes: picked.map(({ bytes }) => bytes) };
    } catch {
      return { refusal: refused("unavailable", "not_read", "This browser couldn’t read that file.") };
    }
  }

  /**
   * Saves a file, once its person said so in the bar. The bar asks as they press, with *Cancel* there at once, and *Save*
   * once the file's name and size were read: a question that came only then would take the keyboard from whatever they went
   * on to. A no is answered at once, whatever is still read.
   */
  async #download(saved: Saved, called: AbortSignal): Promise<Reply> {
    const what = el("span", {}, "Reading the file…");
    const save = el("button", { type: "button", class: "approve", hidden: "" }, "Save");
    let stands = true;
    let off = () => {};
    const said = new Promise<boolean>((done) => {
      off = this.#on.bar.ask([what], save, (yes) => ((stands = false), done(yes)));
    });
    called.addEventListener("abort", off);
    const reads = this.#saves(saved, called, (name, size) => {
      if (stands) {
        what.replaceChildren("Save ", el("strong", {}, name), `, ${weighs(size)}?`);
        save.hidden = false;
        this.#on.forms.guard.arm();
      }
      return said;
    });
    const came = await Promise.race([reads, said.then((yes) => (yes ? reads : cancelled))]);
    off();
    return came;
  }

  /** Reads a file of the home, whole and of one revision, and saves it once `asks` said yes to its name and its size: its bytes are never the application's word. */
  async #saves({ kind, ...of }: Saved, called: AbortSignal, asks: (name: string, size: number) => Promise<boolean>): Promise<Reply> {
    let name = "";
    const pieces: (string | Uint8Array<ArrayBuffer>)[] = [];
    let first: unknown;
    const fromFile = kind === "file";
    for (let from: number | undefined = 0; from !== undefined; ) {
      const outcome = await this.#on.sync.call(fromFile ? "file.read" : "message.attachment", from === 0 ? of : { ...of, from }, crypto.randomUUID());
      if ("refusal" in outcome || called.aborted) return outcome;
      const piece = isObject(outcome.ok) && isObject(outcome.ok.piece) ? outcome.ok.piece : {};
      // What is attached to a message never changes: it is of no revision, and its piece holds its bytes itself.
      const { content = piece, revision = fromFile ? undefined : 0, next, size } = piece;
      if (!isObject(content)) return { refusal: unreadable() };
      const bytes = typeof content.base64 === "string" ? fromBase64(content.base64) : content.text;
      if (
        // What is attached has a name of its own.
        (!fromFile && typeof piece.name !== "string") ||
        !(typeof bytes === "string" || bytes instanceof Uint8Array) ||
        !count(size) ||
        !count(revision) ||
        // What is left begins further on, and within the file.
        (next !== undefined && (!count(next) || next <= from || next > size))
      ) {
        return { refusal: unreadable() };
      }
      // This page holds all of it until it is saved.
      if (size > LIMITS.download_bytes) return { refusal: refused("invalid_argument", "too_large", "That file is over 64 MB, more than this page saves.") };
      name ||= savedAs(String("path" in of ? of.path : piece.name));
      if (from === 0) {
        // A card or a form may have come while it was read.
        const refusal = this.#covered();
        if (refusal) return { refusal };
        if (!(await asks(name, size))) return cancelled;
      }
      if (revision !== (first ??= revision)) return { refusal: refused("conflict", "file_changed", "That file changed while it was read. Try again.") };
      pieces.push(bytes as string);
      from = next;
    }
    // Bytes of no type: a browser saves them, and shows them as no page of the home's.
    this.#on.host.save(name, new Blob(pieces, { type: "application/octet-stream" }));
    return { ok: { saved: {} } };
  }

  /** Asks its person `question` in the bar, and resolves within the click that answers it. Called off, it is taken back. */
  #asks(question: (Node | string)[], yes: string, called: AbortSignal): Promise<boolean> {
    return new Promise((done) => called.addEventListener("abort", this.#on.bar.ask(question, el("button", { type: "button", class: "approve" }, yes), done)));
  }
}

/** The application's frame: sandboxed, with no permission and one port. `came` says that it has loaded all it was going to, whether or not that is an application. */
export function mount(stage: HTMLElement, app: string, heard: (data: unknown) => void, came = () => {}): { tell(message: FromHost, bytes?: ArrayBuffer[]): void; focused(): boolean; focus(): void; unmount(): void } {
  const frame = el("iframe", { sandbox: "allow-scripts", allow: "", referrerpolicy: "no-referrer", title: "CYFR", src: `/_app/${app}/index.html` });
  const { port1: port, port2: theirs } = new MessageChannel();
  port.onmessage = (event) => heard(event.data);
  // An opaque origin has no name to post to. The port goes to the first page the frame loads.
  frame.addEventListener("load", () => (frame.contentWindow?.postMessage({ cyfr: "port" }, "*", [theirs]), came()), { once: true });
  stage.prepend(frame);
  return {
    tell: (message, bytes = []) => port.postMessage(message, bytes),
    // Whether what is typed goes to the application: its frame has the focus of this page.
    focused: () => document.activeElement === frame,
    focus: () => frame.focus(),
    // Its port first, then its page.
    unmount() {
      port.close();
      frame.remove();
    },
  };
}
