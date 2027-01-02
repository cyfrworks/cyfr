// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The application's one way out. Requests and streams go through the
// same HostBridge on the browser and native hosts.

import { HostBridge, type Bridged, type Page, type ToHost, type Transport } from "./bridge.ts";
import type { Answer, Args, Operation, Streams } from "./catalog.ts";
import { focused, focuses } from "./dom.ts";
import { isWithSession } from "./stopped.ts";

/** An asset's bytes, whole. */
export interface AssetBytes {
  media: "glb" | "vrm" | "png" | "jpeg" | "webp" | "ktx2";
  size: number;
  bytes: ArrayBuffer;
}

/** Why something was not done, as the home or the kernel said it. */
export interface Refusal {
  class: string;
  reason: string;
  /** A sentence for a person. */
  message: string;
  stage: string;
}

/** The classes of trouble of a home's own, which may pass: those `contracts/vectors/rejection.json` names so, which the home's `Class::is_trouble` is held to as well. */
const TROUBLE = ["unauthenticated", "rate_limited", "not_owner", "unavailable", "corrupt", "timeout", "cancelled", "internal"];
/** Whether `refusal` says nothing of what became of the call, which can be made again as it was: trouble that met it before its owner had it, as that the same call is still being answered. What its owner refused is refused (`GateRejection::says_nothing`). */
export const saysNothing = ({ class: kind, stage }: Refusal): boolean => TROUBLE.includes(kind) && stage !== "handler";

export class Refused extends Error {
  readonly refusal: Refusal;

  constructor(refusal: Refusal) {
    super(refusal.message);
    this.name = "Refused";
    this.refusal = refusal;
  }
}
/** Whether `error` is the home refusing for that very `reason`. */
export const isRefusedFor = (error: unknown, reason: string): error is Refused => error instanceof Refused && error.refusal.reason === reason;

/** A file of a message's: the thread it is in, the message, and its place among that message's files. */
export type FileOf = { thread: string; message: string; index: number };
/** What a person saves: a file of their own, or one of a message's. */
export type Saved = { kind: "file"; path: string } | ({ kind: "attachment" } & FileOf);

/** What the host hands over from a file its person picked. */
export interface PickedFile {
  name: string;
  media: string;
  size: number;
  bytes: ArrayBuffer;
}

/** How one of the kernel's own forms ended. */
export interface Filled {
  state: "done" | "signing" | "closed";
}

/** Who hears a stream. */
export interface Listener<Item> {
  /** One item, and its place in the stream. */
  item(item: Item, seq: string): void;
  end(reason: string, message?: string): void;
}

/** Who follows a stream past what the home replays, and past the session it was read in: `reread` drops what was read, which the stream then says anew. */
export interface Follower<Item> {
  item(item: Item, seq: string): void;
  reread(): void;
  /** It is over, and neither for having fallen behind nor with its session. One the home refused says why. */
  end(reason: string, message?: string): void;
}

export interface Told {
  /** That the kernel shows a card, and how many wait. Never what one says. */
  sysState?(open: boolean, waiting: number): void;
  home?: Bridged["home"];
}

/** What a stream may still be sent before the application grants more: no more than its home holds of the largest there are (`emissary.md` §4.11). */
export const CREDIT = 32;

type Unnumbered<Message> = Message extends { id: number } ? Omit<Message, "id"> : never;
type Request = Unnumbered<Extract<ToHost, { t: "op" | "asset" | "host" }>>;

export class Kernel {
  #next = 1;
  readonly #asked = new Map<number, { resolve(answer: unknown): void; reject(why: Refused): void }>();
  readonly #streams = new Map<number, { on: Listener<unknown>; unspent: number }>();
  /** What reads again whatever ended with its session, once there is another. */
  readonly #resumes = new Set<() => void>();
  readonly #bridge: HostBridge;
  readonly #told: Told;
  /** Whether the host asks its person something, and how many cards wait. */
  #asked_now = { open: false, waiting: 0 };
  /** Who waits for a card to be over, each with the most that waited since. */
  readonly #cards = new Set<{ most: number; over(): void }>();

  constructor(transport: Transport, told: Told = {}) {
    this.#told = told;
    this.#bridge = new HostBridge(transport, {
      home: (home, more) => {
        told.home?.(home, more);
        if (home.state !== "live") return;
        // Whoever was told of the home may have stopped reading.
        const resumes = [...this.#resumes];
        this.#resumes.clear();
        for (const reads of resumes) reads();
      },
      heard: (message) => this.#heard(message),
      closed: (refusal) => {
        for (const id of [...this.#asked.keys(), ...this.#streams.keys()]) this.#heard({ t: "ret", id, refusal });
      },
    });
  }

  /**
   * Calls an operation. Rejects with `Refused` when it was not done, and with one of the class `uncertain` when it was
   * sent and its answer was lost: nobody knows then whether it was. Whoever makes the same call again after an answer
   * that was lost gives the `key` it was made under: the home then answers as it answered the first, and does it once.
   */
  call<Name extends Operation>(op: Name, args: Args<Name>, key: string = crypto.randomUUID()): Promise<Answer<Name>> {
    return this.#ask({ t: "op", op, args, idem: key }) as Promise<Answer<Name>>;
  }

  /** Reads a stream, after `cursor` when one is given. Returns what ends the reading. */
  sub<Name extends keyof Streams>(
    stream: Name,
    subject: Streams[Name]["subject"],
    on: Listener<Streams[Name]["item"]>,
    cursor?: string,
  ): () => void {
    const id = this.#next++;
    this.#streams.set(id, { on: on as Listener<unknown>, unspent: CREDIT });
    this.#bridge.post({ t: "sub", id, stream, args: subject, credit: CREDIT, ...(cursor === undefined ? {} : { cursor }) });
    return () => {
      if (this.#streams.delete(id)) this.#bridge.post({ t: "unsub", id });
    };
  }

  /**
   * Reads a stream for as long as there is one. Fallen behind what the home
   * replays (`gap`), or where the home was started again
   * (`activation_changed`), it is read again from what the home still holds.
   * One that ends with its session is read again in the next, and what was
   * read stays until then: how the home stands is the workspace's to say. A
   * reader that begins again on the home announcement resumes by itself, and
   * is told of both. Returns what ends the reading.
   */
  follow<Name extends keyof Streams>(
    stream: Name,
    subject: Streams[Name]["subject"],
    on: Follower<Streams[Name]["item"]>,
    { resumes = true } = {},
  ): () => void {
    let stop: () => void;
    let over = false;
    const read = () => {
      stop = this.sub(stream, subject, {
        item: (item, seq) => on.item(item, seq),
        end: (reason, message) => {
          if (resumes && isWithSession(reason)) return void this.#resumes.add(again);
          if (reason !== "gap" && !(resumes && reason === "activation_changed")) return on.end(reason, message);
          again();
        },
      });
    };
    const again = () => {
      on.reread();
      if (!over) read();
    };
    read();
    return () => {
      over = true;
      this.#resumes.delete(again);
      stop();
    };
  }

  /** Asks for an asset of a thread's canvas by its hash. The host reads it of the home, and hands over the whole once it has checked it. */
  asset(thread: string, blob: string, called?: AbortSignal): Promise<AssetBytes> {
    return this.#ask({ t: "asset", thread, blob }, called) as Promise<AssetBytes>;
  }

  /** Asks the kernel for one of its own forms. The application learns only how it ended. */
  form(act: "secret_form" | "pair_form" | "share_form" | "security" | "homes"): Promise<Filled> {
    return this.#ask({ t: "host", act }) as Promise<Filled>;
  }

  /** Has the cards asked again that its person set aside. */
  async cards(): Promise<void> {
    await this.#ask({ t: "host", act: "cards" });
  }

  /** Whether the host asks its person something now, as the card that a form was just filled in for. Tells `over` once that is over: the host asks nothing any more, or fewer cards wait than did. */
  asksNow(over: () => void): boolean {
    const { open, waiting } = this.#asked_now;
    if (open) this.#cards.add({ most: waiting, over });
    return open;
  }

  /** Asks the kernel for its form for a key of the service it knows as `service`: it fills in what it knows of that one itself. */
  keyOf(service: string): Promise<Filled> {
    return this.#ask({ t: "host", act: "secret_form", arg: service }) as Promise<Filled>;
  }

  /** Asks the kernel for its form for what the credential `entry` holds instead. */
  replace(entry: string): Promise<Filled> {
    return this.#ask({ t: "host", act: "secret_form", arg: entry }) as Promise<Filled>;
  }

  /** Asks to open a web page in a tab of its own, which its person allows in the kernel's bar. Resolves to whether they did. */
  async openLink(url: string): Promise<boolean> {
    return "opened" in ((await this.#asks({ t: "host", act: "open_link", arg: url })) as object);
  }

  /** Asks to copy plain text, which its person allows in the kernel's bar. Resolves to whether they did. */
  async copy(text: string): Promise<boolean> {
    return "copied" in ((await this.#asks({ t: "host", act: "copy", arg: text })) as object);
  }

  /** Asks the host to pick local files, until `called` calls it off. A cancelled picker gives no files. */
  async pick(arg: { accept: string[]; many: boolean }, called?: AbortSignal): Promise<PickedFile[]> {
    const answer = (await this.#asks({ t: "host", act: "pick", arg }, called)) as { picked?: PickedFile[] };
    return answer.picked ?? [];
  }

  /** Hands the host the unsent composer text. */
  draft(text: string): boolean {
    return this.#bridge.draft(text);
  }

  /** Tells the host which page its person is on: where they come back to when the application is loaded anew. */
  page(page: Page, thread?: string): void {
    this.#bridge.page(page, thread);
  }

  /** Tells the host whether something is there that its person has not seen. */
  unread(unread: boolean): void {
    this.#bridge.unread(unread);
  }

  /** Asks to save a file, which its person allows in the kernel's bar. The kernel reads it of the home itself. Resolves to whether they did. */
  async download(file: Saved): Promise<boolean> {
    return "saved" in ((await this.#asks({ t: "host", act: "download", arg: file })) as object);
  }

  /**
   * Asks for what its person answers in the kernel's bar, which has the keyboard meanwhile. Whoever asked may hold its button
   * back until that is answered, and such a button cannot have the keyboard again as the page does (`keepsFocus`): it has it
   * once it is let go of, unless something else here has it by then.
   */
  async #asks(message: Request, called?: AbortSignal): Promise<unknown> {
    const had = focused();
    try {
      return await this.#ask(message, called);
    } finally {
      setTimeout(() => {
        if (had !== document.body && focused() === document.body) focuses(had as HTMLElement, { preventScroll: true });
      });
    }
  }

  #heard(data: Parameters<Bridged["heard"]>[0]): void {
    if (data.t === "sys_state") {
      const { open, waiting } = data;
      this.#asked_now = { open, waiting };
      for (const card of this.#cards) {
        if (open && waiting >= card.most) card.most = waiting;
        else if (this.#cards.delete(card)) card.over();
      }
      return this.#told.sysState?.(open, waiting);
    }
    const { id } = data;
    switch (data.t) {
      case "ret": {
        const asked = this.#asked.get(id);
        this.#asked.delete(id);
        if ("refusal" in data) {
          asked?.reject(new Refused(data.refusal));
          const stream = this.#streams.get(id);
          this.#streams.delete(id);
          stream?.on.end(data.refusal.reason, data.refusal.message);
        } else asked?.resolve(data.ok);
        return;
      }
      case "ev": {
        const stream = this.#streams.get(id);
        if (!stream) return;
        if (--stream.unspent <= CREDIT / 2) {
          const n = CREDIT - stream.unspent;
          stream.unspent = CREDIT;
          this.#bridge.post({ t: "credit", id, n });
          if (!this.#streams.has(id)) return;
        }
        stream.on.item(data.data, data.seq);
        return;
      }
      case "end": {
        const stream = this.#streams.get(id);
        this.#streams.delete(id);
        stream?.on.end(data.reason);
      }
    }
  }

  /**
   * Asks the kernel for something, by a number of its own. Where `called`
   * calls it off while it waits, the kernel is told to cancel it, nothing
   * answers that, and whoever asked is refused here.
   */
  #ask(message: Request, called?: AbortSignal): Promise<unknown> {
    const id = this.#next++;
    return new Promise((resolve, reject) => {
      const cancelled = () => new Refused({ class: "cancelled", reason: "cancelled", message: "That was cancelled.", stage: "application" });
      if (called?.aborted) return reject(cancelled());
      const off = () => {
        if (!this.#asked.delete(id)) return;
        this.#bridge.post({ t: "cancel", id });
        reject(cancelled());
      };
      this.#asked.set(id, {
        resolve(answer) {
          called?.removeEventListener("abort", off);
          resolve(answer);
        },
        reject(why) {
          called?.removeEventListener("abort", off);
          reject(why);
        },
      });
      called?.addEventListener("abort", off, { once: true });
      this.#bridge.post({ ...message, id });
    });
  }
}
