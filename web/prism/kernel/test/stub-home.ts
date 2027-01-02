// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A stub home for Prism's tests and its development loop: the kernel and
// the application's routes and headers, `/sync` with a scripted
// roster behind it, and the account's sign page on an origin of its own.
// It holds a teller's intake key, so a secret the kernel seals is opened
// here under the binding the call's own arguments spell, as a home's teller
// opens it. Nothing here is a part of CYFR: it stands where Emissary,
// Sanctum, Teller and the account's pages stand.

import { createHash, randomBytes } from "node:crypto";
import { readFile } from "node:fs/promises";
import { type IncomingMessage, type Server, type ServerResponse, createServer } from "node:http";
import type { AddressInfo } from "node:net";
import type { Duplex } from "node:stream";

import { fromBase64Url, toBase64Url, utf8 } from "../src/bytes.ts";
import { CATALOG_DIGEST } from "../src/gen/catalog_digest.ts";
import { canonical } from "../src/jcs.ts";
import { CallArgumentsError, callProblem } from "../../test/call-arguments.ts";
import { messageSendHasWords } from "../../app/src/gen/message.ts";
import { ME, OTHER_PERSON, reads } from "./stub-roster.ts";
import { type StubProgram, StubPrograms } from "./stub-programs.ts";
import { curve, open } from "./teller.ts";

type Json = Record<string, any>;

export interface Options {
  /** Where `node build.mjs` wrote Prism. */
  dist: string;
  /** Every socket is a signed-in session's, whatever it carries. */
  signedIn?: boolean;
  /** Its person came in by an invitation, and runs nothing of it. */
  guest?: boolean;
  /** Its person has said nothing here yet, and there is no thread. Nobody is their Aqua unless it is given a `crew`, and what is said to nobody waits. */
  unused?: boolean;
  /** It holds nothing of its person's yet but their threads. */
  bare?: boolean;
  /** Its person's crew by their names, in place of the roster's one, the last of them retired. Their Aqua itself is first. */
  crew?: string[];
  /** A key is shared with its person that is for another address than their Aqua's model is asked at. */
  lent?: boolean;
  /** A key is shared with its person that goes where OpenAI's models are asked. */
  shared?: boolean;
  /** It is known where their Aqua's model is asked, and so that no key of theirs goes there: what is said to it fails for want of one. */
  keyless?: boolean;
  /** The crew that a home with programs of its own begins with, the first of them the person's Aqua. */
  members?: { name: string; title: string; brain: Json }[];
  /** Its person's programs, in place of the roster's one, each of which is installed, signed in to and asked as a home's are. */
  programs?: StubProgram[];
  /** Begins what its person's program `claude` does at each terminal that is opened, which `writes` there and may end. */
  runs?: (at: AtTerminal) => void;
  port?: number;
  accountPort?: number;
  /** Where the account's pages are, when they are on a site of their own: whoever opens the home there answers for them, with `signPage`. */
  accounts?: string;
}

/** A terminal of a program, as the program has it. */
export interface AtTerminal {
  /** How large it was opened. */
  size: { columns: number; rows: number };
  writes(text: string | Uint8Array): void;
  ends(reason: string): void;
  /** Who is told of what is typed there, and of another size. */
  typed?: (text: string) => void;
  resized?: (size: { columns: number; rows: number }) => void;
}

/** A secret the stub's teller opened, and the binding it opened under. */
export interface Opened {
  binding: Json;
  fields: Json;
}

export interface StubHome {
  origin: string;
  accounts: string;
  /** What `/account/sign` serves there. */
  signPage: string;
  /** Every secret stored, opened as a teller opens it. */
  opened: Opened[];
  /** Every text frame a kernel sent over `/sync`, in order. */
  heard: string[];
  /** The canvas page returned for today's thread. */
  get canvas(): Json | undefined;
  set canvas(page: Json | undefined);
  /** Keeps fixture bytes and returns their blob name for the canvas page's assets. */
  storeAsset(bytes: Uint8Array): string;
  /** How long this home takes to answer a call from now on, as one far away does. */
  late: number;
  /** Has no entry be in its person's place for `ms` from now, as in a place that was made this moment: each is refused as not found until then. */
  entriesIn(ms: number): void;
  /** How long this home takes to serve a file of the application's from now on: its frame stands that long with no document of its own. */
  slow: number;
  /** Every request under `/probe/` that reached the home or the account's pages: its address, whether a session's cookie came with it, and the status it was answered. */
  probes: { url: string; cookie: boolean; status?: number }[];
  /** Has something happen in a thread, today's where none is named: said by whomever, a tile placed, a turn. A message carries `files`, each with its bytes in base64, which the home hands out as any it was sent. */
  say(data: Json, thread?: string, files?: Json[]): void;
  /** The message `id` says `body` from now, or is gone where none is given, to whoever reads its thread from its start. */
  amends(id: string, body?: string): void;
  /** Whoever reads a thread fell too far behind: each is told so, and reads it from its start. */
  fallBehind(): void;
  /** Has somebody else begin a shared thread with this person in it, or change one: its title, or who sits there. */
  shares(thread: Json): void;
  /** Raises a card of any kind as Sanctum would, and resolves to what its person answered. */
  raise(card: Json): Promise<string>;
  /** Has the person answer the tile that is called `title` on another of their screens, with `words`. */
  answersTile(title: string, words: string): void;
  /** Has the person answer the open card that is called `title` on another of their screens. */
  answers(title: string, verdict: string): void;
  /** The word of an invitation's link, which lets one person in. */
  invite(): string;
  /** A device's one-time ticket, as its shell gets one over the device channel. */
  ticket(): string;
  /** Its person's programs, where it was given any. */
  programs: StubPrograms | undefined;
  /** Ends every session: each kernel is told, and no cookie is one any more. */
  signOut(): void;
  /** The home is out of reach, or back: every socket falls, and none is taken until it is. */
  away(is: boolean): void;
  /** Reads `dist` again, and makes every kernel connect again. */
  reload(): Promise<void>;
  close(): Promise<void>;
}

const HOME = "abcdefghijklmnop";
const ATHANOR = "ath_01a09fee-045b-770b-b745-a62792bb8798";
const KID = "k1";
const TYPES: Record<string, string> = {
  html: "text/html; charset=utf-8",
  js: "text/javascript; charset=utf-8",
  css: "text/css; charset=utf-8",
  json: "application/json",
  wasm: "application/wasm",
};
const ASSET_PIECE_BYTES = 131_072;

function id(prefix: string): string {
  const bytes = randomBytes(16);
  bytes.writeUIntBE(Date.now(), 0, 6);
  bytes[6] = 0x70 | (bytes[6]! & 0x0f);
  bytes[8] = 0x80 | (bytes[8]! & 0x3f);
  const hex = bytes.toString("hex");
  return `${prefix}_${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}

const refusal = (cls: string, reason: string, message: string, stage: string, card?: string) => ({
  class: cls,
  reason,
  message,
  stage,
  ...(card ? { card } : {}),
});

/** One `/sync` socket, as RFC 6455 frames it: text in, text out. */
class Socket {
  onText: (text: string) => void = () => {};
  onClose: () => void = () => {};
  #buffer = Buffer.alloc(0);
  readonly #stream: Duplex;

  constructor(stream: Duplex) {
    this.#stream = stream;
    stream.on("data", (chunk: Buffer) => this.#read(chunk));
    stream.on("close", () => this.onClose());
    stream.on("error", () => stream.destroy());
  }

  send(frame: Json): void {
    this.#write(1, Buffer.from(JSON.stringify(frame)));
  }

  close(): void {
    this.#write(8, Buffer.alloc(0));
    this.#stream.end();
  }

  #write(opcode: number, payload: Buffer): void {
    if (this.#stream.destroyed) return;
    const head =
      payload.length < 126
        ? Buffer.from([0x80 | opcode, payload.length])
        : payload.length < 65536
          ? Buffer.from([0x80 | opcode, 126, payload.length >> 8, payload.length & 0xff])
          : Buffer.concat([Buffer.from([0x80 | opcode, 127]), Buffer.from(new BigUint64Array([BigInt(payload.length)]).buffer).reverse()]);
    this.#stream.write(Buffer.concat([head, payload]));
  }

  #read(chunk: Buffer): void {
    this.#buffer = Buffer.concat([this.#buffer, chunk]);
    for (;;) {
      const buffer = this.#buffer;
      if (buffer.length < 2) return;
      let length = buffer[1]! & 0x7f;
      let at = 2;
      if (length === 126) {
        if (buffer.length < 4) return;
        length = buffer.readUInt16BE(2);
        at = 4;
      } else if (length === 127) {
        if (buffer.length < 10) return;
        length = Number(buffer.readBigUInt64BE(2));
        at = 10;
      }
      if (buffer.length < at + 4 + length) return;
      const mask = buffer.subarray(at, at + 4);
      const payload = Buffer.from(buffer.subarray(at + 4, at + 4 + length));
      for (let i = 0; i < payload.length; i++) payload[i]! ^= mask[i % 4]!;
      this.#buffer = buffer.subarray(at + 4 + length);
      const opcode = buffer[0]! & 0x0f;
      if (opcode === 1) this.onText(payload.toString("utf8"));
      else if (opcode === 8) this.close();
      else if (opcode === 9) this.#write(10, payload);
    }
  }
}

interface Reading {
  socket: Socket;
  id: number;
  stream: string;
  /** The thread it reads, where it reads one. */
  of?: string | undefined;
  /** Lane 0 has none. */
  credit?: number;
  waiting: Json[];
  /** The last number it was told, of a stream that says no more. */
  change?: number;
}

export async function stubHome(options: Options): Promise<StubHome> {
  const teller = await crypto.subtle.generateKey(curve, true, ["deriveBits"]);
  const intakeKey = toBase64Url(new Uint8Array(await crypto.subtle.exportKey("raw", teller.publicKey)));
  const activation = id("act");
  let manifest: Json = {};
  let origin = "";
  let accounts = "";

  const opened: Opened[] = [];
  const heard: string[] = [];
  const invalidCalls: string[] = [];
  const invalid = (op: string, args: unknown) => {
    const why = callProblem(op, args);
    if (why) {
      if (!invalidCalls.includes(why)) {
        invalidCalls.push(why);
        console.error(why);
      }
      return refusal("invalid_argument", "malformed_arguments", why, "shaped");
    }
  };
  const probes: { url: string; cookie: boolean; status?: number }[] = [];
  /** Notes a request a ring was planted to make, and how it was answered once it is. */
  const probed = (request: IncomingMessage, at: string, response?: ServerResponse) => {
    if (!request.url?.startsWith("/probe/")) return;
    const cookie = /(?:^|; )cyfr_session=([^;]+)/.exec(request.headers.cookie ?? "")?.[1] ?? "";
    const probe: (typeof probes)[number] = { url: `${at}${request.url}`, cookie: sessions.has(cookie) };
    probes.push(probe);
    response?.on("finish", () => void (probe.status = response.statusCode));
  };
  const sockets = new Set<Socket>();
  /** No socket is taken: the home is out of reach. */
  let isAway = false;
  const readings = new Set<Reading>();
  /** Each session's id, by the token its cookie carries. */
  const sessions = new Map<string, string>();
  /** The one every socket is of where whoever asks is signed in. */
  const own = options.signedIn ? id("ses") : undefined;
  const challenges = new Set<string>();
  const tickets = new Set<string>();
  const invitations = new Set<string>();
  // The home's own state, which outlasts a socket and a page.
  const cards = new Map<string, Json>();
  const journals = new Map<string, { seq: number; data: Json }[]>();
  /** The tiles an Aqua put in a thread, each as `tile.list` says it. */
  const tiles = new Map<string, { thread: string; tile: Json }>();
  let tilesSeq = 0;
  const settled = new Map<string, (verdict: string) => void>();
  const confirmations = new Map<string, { op: string; args: string; idem: string; challenge: string; signed: boolean }>();
  /** The credentials it holds, as it lists them. */
  const entries = new Map<string, Json>();
  /** What a home says of whether a credential can be shared. */
  const shareable = ({ kind, state, disclosable, destination }: Json): { shareable?: "now" | "narrowed" } => {
    if (kind !== "api_key" || state !== "live" || disclosable) return {};
    const paths = (destination?.paths ?? []) as string[];
    return { shareable: paths.length === 0 || paths.includes("/") ? "narrowed" : "now" };
  };
  const used = new Set<string>();
  const thread = id("thr");
  const day = Math.floor(Date.now() / 86_400_000);
  /** The shared threads begun here, as `shared_thread.list` has them. */
  const sharedThreads: Json[] = [];
  let canvas: Json | undefined;
  let late = 0;
  let slow = 0;
  /** The nodes there were before each revision that a hand made here. */
  const drawnBefore = new Map<number, Json[]>();
  const assets = new Map<string, Buffer>();
  let screen = 0;
  /** What each message carries, by its id. */
  const attached = new Map<string, Json[]>();
  /** What each of the crew wears whose person chose it, and the revision that left them at. */
  const faces = new Map<string, { revision: number; avatar?: Json }>();
  /** From when its person's place has its entries. */
  let entriesFrom = 0;
  /** The crew of a home whose programs are its own: each member by name, and who of them is the person's Aqua. The first that is added is. */
  const crewed = new Map<string, { revision: number; title: string; brain: Json; text: string; tools?: string[]; avatar?: Json; retired: boolean }>((options.members ?? []).map(({ name, title, brain }) => [name, { revision: 1, title, brain, text: "", retired: false }]));
  const role = { revision: 1, is: options.members?.[0]?.name as string | undefined };
  /** The person's own threads, today's first. */
  const today = (): Json => ({ id: thread, kind: "daily", title: "", day, archived: false, at: Date.now() });
  const threads: Json[] = options.unused ? [] : [today()];
  /** What was written among the person's files since the home began, by its path. */
  const written = new Map<string, { bytes: Buffer; revision: number }>();
  /** The terminals that are open, or were, each with all that was written there. */
  const terminals = new Map<string, { at: AtTerminal; wrote: Json[]; since: number; isOver: boolean }>();
  const PROGRAM = { program: "claude", command: "cyfr-claude-code claude", way: "brain", environment: [], keys: [], folder: { kept: { megabytes: 2048 } }, revision: 1, ended: [] };
  const NO_SESSION = { refusal: refusal("not_found", "session_not_found", "The program has no such session.", "handler") };
  function opens(size: AtTerminal["size"], runs = options.runs): string {
    const session = id("run");
    const writes = (item: Json) => {
      const held = terminals.get(session);
      if (!held || held.isOver) return;
      held.isOver = "ended" in item;
      held.wrote.push(item);
      publish("program.output", held.wrote.length, item, session);
    };
    const at: AtTerminal = {
      size,
      // At most 32,000 bytes of it at a time.
      writes(text) {
        const bytes = typeof text === "string" ? Buffer.from(text) : Buffer.from(text);
        for (let from = 0; from < bytes.length; from += 32_000) writes({ base64: bytes.subarray(from, from + 32_000).toString("base64") });
      },
      ends: (reason) => writes({ ended: { reason } }),
    };
    terminals.set(session, { at, wrote: [], since: Date.now(), isOver: false });
    runs?.(at);
    return session;
  }
  const programs = options.programs && new StubPrograms(options.programs, opens, (session) => terminals.get(session)?.isOver !== false);
  let cardSeq = 0;
  let listsSeq = 0;
  let turn: { id: string; card?: string; by?: Json } | undefined;

  const load = async () => {
    manifest = JSON.parse(await readFile(`${options.dist}/manifest.json`, "utf8"));
  };
  await load();

  // ── streams ────────────────────────────────────────────────

  function deliver(reading: Reading, seq: number, data: Json): void {
    if (reading.credit === 0) {
      reading.waiting.push({ seq, data });
      return;
    }
    if (reading.credit !== undefined) reading.credit--;
    reading.socket.send({ t: "ev", id: reading.id, seq, data });
  }

  function publish(stream: string, seq: number, data: Json, of?: string): void {
    for (const reading of readings) if (reading.stream === stream && reading.of === of) deliver(reading, seq, data);
  }

  function showCard(card: Json): void {
    cards.set(card.card, card);
    publish("system.cards", ++cardSeq, card);
  }

  const knows = (of: unknown) => threads.some(({ id }) => id === of) || sharedThreads.some(({ thread }) => thread === of);

  const journalOf = (of: string) => journals.get(of) ?? (journals.set(of, []), journals.get(of)!);

  /** What a tile's `holds` names: every tile inside it, however deep, each at its revision. */
  const within = (outer: string): Json[] => [...tiles.values()].filter(({ tile }) => tile.inside === outer).flatMap(({ tile }) => [tile, ...within(tile.tile)]);
  const holds = (outer: string) => createHash("sha256").update(JSON.stringify(within(outer).map(({ tile, revision }) => [tile, revision]))).digest("hex").slice(0, 16);

  /** Puts a tile in a thread, and answers what the thread says of it: the rest is read with `tile.list`. */
  function put(of: string, { tile_kind, title, ...more }: Json): Json {
    const [tile, at] = [id("til"), Date.now()];
    const asks = more.asks ?? "none";
    const question = asks === "none" ? {} : { question: createHash("sha256").update(JSON.stringify([title, more.text ?? "", asks, more.choices ?? []])).digest("hex").slice(0, 16) };
    tiles.set(tile, { thread: of, tile: { tile, by: ME, key: `T${tiles.size + 1}`, revision: 1, tile_kind, title, text: "", mark: "open", stands: "open", waits: asks !== "none", asks, after: [], made_at: at, ...more, ...question } });
    tilesChanged(of);
    return { id: tile, at, author: { aqua: ME }, tile_kind, title };
  }

  /** Says to whoever follows a thread's tiles that they changed: what they are is read with `tile.list`. */
  function tilesChanged(of: string): void {
    publish("tiles.changes", ++tilesSeq, { item: { refresh: false, data: { id: of, kind: "reset", revision: tilesSeq, at: new Date().toISOString() } } }, of);
  }

  /** How far the person has seen each thread, and those with something after that which is not theirs, with the place of the last of it. What an Aqua is at work on is none yet. */
  const seen = new Map<string, number>();
  const unread = () => [...journals].sort(([one], [other]) => (one < other ? -1 : 1)).flatMap(([of, journal]) => {
    const last = journal.findLast(({ seq, data }) => seq > (seen.get(of) ?? 0) && !(turn && of === thread) && ((data.message && data.message.author.person !== ME) || data.turn?.state === "failed"));
    const archived = [...threads, ...sharedThreads].find((held) => (held.id ?? held.thread) === of)?.archived ?? false;
    return last ? [{ thread: of, seq: last.seq, archived }] : [];
  });

  /** Tells whoever follows the lists that they may be others, by the next number. */
  function listsChanged(): void {
    for (const reading of readings) if (reading.stream === "thread.changes") deliver(reading, ++listsSeq, { item: { refresh: false, data: { change: (reading.change = (reading.change ?? 1) + 1) } } });
  }

  function say(data: Json, of = thread): number {
    const journal = journalOf(of);
    const seq = journal.length + 1;
    const placed = data.tile ? { tile: put(of, data.tile) } : data;
    journal.push({ seq, data: placed });
    publish("thread.events", seq, placed, of);
    listsChanged();
    return seq;
  }

  /** Raises a card, and resolves to what its person answered. */
  function raise(asked: Json): { card: string; verdict: Promise<string> } {
    const card = id("card");
    showCard({ card, revision: 1, state: "open", facts: [], ...asked });
    return { card, verdict: new Promise((resolve) => settled.set(card, resolve)) };
  }

  const line = (title: string, sentence: string, facts: Json[]) =>
    raise({ kind: "line", title, sentence, facts, verdicts: ["deny", "allow_once", "allow_always"] });

  function end(card: string, state: string, verdict?: string): void {
    const held = cards.get(card);
    if (!held || held.state !== "open") return;
    if (verdict === "allow_always") allowed.push({ answer: id("ans"), line: "http", caller: "Your Aqua and everyone in your crew", about: held.title, may_be_for_any: false });
    showCard({ ...held, state, ...(verdict ? { verdict } : {}) });
  }

  /** What the person always allows, each from the card they answered so. */
  const allowed: Json[] = [];

  /** Ends a card with its person's answer, on whichever screen they gave it. */
  function settle(card: string, verdict: string): void {
    end(card, "settled", verdict);
    settled.get(card)?.(verdict);
    settled.delete(card);
  }

  // ── operations ─────────────────────────────────────────────

  /** A change its person signs for: a card the first time, the change once the card is signed. */
  function fresh(call: Json, title: string, sentence: string, facts: Json[]): Json | undefined {
    const asked = { op: call.op, args: canonical(call.args), idem: call.idem };
    const named = call.confirmation ? confirmations.get(call.confirmation) : undefined;
    // A signature is used once: the call it was for is not answered twice.
    if (used.has(call.confirmation)) return { refusal: refusal("conflict", "already_answered", "That was already answered.", "once") };
    if (named) {
      const same = named.op === asked.op && named.args === asked.args && named.idem === asked.idem;
      if (same && named.signed) {
        confirmations.delete(call.confirmation);
        used.add(call.confirmation);
        return undefined;
      }
      return { refusal: refusal("forbidden", "confirmation_mismatch", "That is not what was signed.", "fresh") };
    }
    const card = id("card");
    const challenge = toBase64Url(randomBytes(32));
    const request = {
      audience: origin,
      challenge,
      expires_at: Date.now() + 300_000,
      protocol: "cyfr-sign-in/v1",
      purpose: "confirm",
      return: `${origin}/login`,
      subject: `sha256:${createHash("sha256").update(asked.args).digest("hex")}`,
      title,
    };
    confirmations.set(card, { ...asked, challenge, signed: false });
    showCard({
      card,
      revision: 1,
      kind: "fresh_confirmation",
      state: "open",
      title,
      sentence,
      facts,
      verdicts: ["cancel", "sign"],
      signing: toBase64Url(utf8(canonical(request))),
    });
    return { refusal: refusal("confirmation_required", "confirmation_required", "Confirm this change first.", "fresh", card) };
  }

  const fact = (label: string, value: unknown, untrusted = false) => ({ label, value: String(value), untrusted });

  async function call(frame: Json): Promise<Json> {
    const { op, args } = frame;
    const bad = invalid(op, args);
    if (bad) return { refusal: bad };
    const taken = programs?.refuses(op, args);
    if (taken) return taken;
    if (programs && op === "program.create") {
      const waits = fresh(frame, "Add this program", "It runs whatever it was written to do, with what you give it here.", [
        fact("Called", args.program),
        fact("Command", args.command),
        fact("Can connect to", args.hosts?.join(", ") ?? "Every public host"),
        fact("Folder", "kept" in args.folder ? `Kept, up to ${args.folder.kept.megabytes.toLocaleString("en-GB")} megabytes` : "None kept"),
      ]);
      if (waits) return waits;
    }
    const ofPrograms = await programs?.answers(op, args);
    if (ofPrograms) return ofPrograms;
    switch (op) {
      case "vault.intake":
        return { ok: { intake: { home: HOME, athanor: ATHANOR, kid: KID, public_key: intakeKey } } };
      case "vault.put": {
        const waits = fresh(frame, "Store this credential", "Below is where CYFR sends it, and who can read it.", [
          fact("Name", args.name),
          fact("Kind", args.kind === "api_key" ? "API key" : args.kind === "chat" ? "Chat bot token" : args.kind),
          ...(args.destination ? [fact("CYFR sends it only to", args.destination.hosts.join(", ")), fact("With these kinds of request", args.destination.methods.join(", ")), fact("At these paths, and all below them", args.destination.paths.length === 0 || args.destination.paths.includes("/") ? "Every path" : args.destination.paths.join(", "))] : []),
          ...(args.placement ? [fact("Sent as, with {} for the credential", args.placement)] : []),
          fact("Whether code may see it", args.disclosable ? "Yes" : "No"),
        ]);
        if (waits) return waits;
        const { entry, revision, kind, destination = { hosts: [], scheme: "https", port: 443, methods: [], paths: [] }, placement, disclosable, client, sealed } = args;
        const oauth = client ? { oauth: { client_id: client.id, token_endpoint: client.exchange_url } } : {};
        const binding = { home: HOME, athanor: ATHANOR, entry, revision, kind, destination, ...(placement ? { placement } : {}), disclosable, ...oauth };
        try {
          const plain = await open(
            teller,
            utf8(`cyfr-teller/v1/intake${sealed.kid}`),
            utf8(canonical(binding)),
            fromBase64Url(sealed.enc)!,
            fromBase64Url(sealed.ciphertext)!,
          );
          opened.push({ binding, fields: JSON.parse(new TextDecoder().decode(plain)) });
        } catch {
          return { refusal: refusal("invalid_argument", "binding_mismatch", "That secret was sealed for something else.", "handler") };
        }
        const { provider } = args;
        entries.set(entry, { default: false, disclosable, entry, hosts: destination.hosts, ...(args.destination ? { destination } : {}), ...(placement ? { placement } : {}), kind, name: args.name, revision, state: "live", ...(provider ? { provider } : {}), ...(client ? { client } : {}) });
        return { ok: { stored: { entry, revision } } };
      }
      case "vault.providers":
        return { ok: { providers: { providers: [], more: false } } };
      case "vault.list":
        if (args.entry) {
          const held = entries.get(args.entry);
          const { hosts: _, ...entry } = held ?? {};
          return held ? { ok: { entry: { entry } } } : { refusal: refusal("not_found", "credential_not_found", "There is no such credential in your vault.", "handler") };
        }
        return { ok: { entries: { entries: [...entries.values()].map(({ destination, client: _, ...listed }) => ({ ...listed, ...shareable({ destination, ...listed }) })), more: false } } };
      case "channel.pair": {
        // Only a stored chat credential is a bot.
        if (entries.get(args.bot)?.kind !== "chat") return { refusal: refusal("invalid_argument", "not_a_chat_credential", "That credential is not a chat bot's.", "handler") };
        // One app is connected to with a token of its own, and another signs what it posts.
        if ((args.opened_with !== undefined) !== (args.platform === "slack") || (args.signed_with !== undefined) !== (args.platform === "whatsapp")) {
          return { refusal: refusal("invalid_argument", "channel_credentials_mismatch", "Slack is paired with a token to connect with, WhatsApp with a signing secret, and no other chat app with either.", "fresh") };
        }
        const waits = fresh(frame, "Connect a chat", "Whoever sends this code to your bot can talk to your Aqua as you.", [
          fact("Chat app", args.platform),
          fact("Bot", args.bot),
        ]);
        if (waits) return waits;
        return { ok: { unpaired: { channel: id("std"), code: "PAIR-4729", expires_at: Date.now() + 600_000, ...(args.signed_with ? { verify_token: "verify-0123456789-abcdef" } : {}) } } };
      }
      case "share.create": {
        const lent = entries.get(args.subject);
        if (!lent || shareable(lent).shareable !== "now") return { refusal: refusal("invalid_argument", "credential_unbounded", "Whoever you share this with could reach everything there. Name a path below / that it may be sent to first, such as /v1.", "fresh") };
        const [[kind, who] = ["everyone", {}]] = Object.entries(args.audience);
        const whom = kind === "everyone" ? "this CYFR" : who;
        const waits = fresh(frame, "Share this", "They can use it, and see its name, kind and hosts, also after you change them, and that it is yours. They never see the secret. You can stop sharing at any time.", [fact("What", args.subject), fact("With", `${kind}: ${whom}`)]);
        if (waits) return waits;
        return { ok: { shared: { share: id("shr") } } };
      }
      case "system.answers":
        return { ok: { answers: { answers: allowed, more: false } } };
      case "system.settle": {
        const card = cards.get(args.card);
        if (!card || card.state !== "open" || card.revision !== args.revision || !card.verdicts.includes(args.verdict)) {
          return { refusal: refusal("conflict", "card_moved", "That card is no longer open.", "handler") };
        }
        const waits = confirmations.get(args.card);
        if (args.verdict === "sign") {
          const answer = JSON.parse(new TextDecoder().decode(fromBase64Url(String(args.signed)) ?? utf8("{}")));
          if (!waits || answer.challenge !== waits.challenge) {
            return { refusal: refusal("forbidden", "signature_invalid", "That signature is not for this card.", "handler") };
          }
          waits.signed = true;
        } else if (waits) {
          confirmations.delete(args.card);
        }
        settle(args.card, args.verdict);
        return { ok: { settled: { card: args.card, revision: args.revision, verdict: args.verdict } } };
      }
      case "tile.list": {
        const held = [...tiles.values()].filter((held) => held.thread === (args.thread ?? thread)).map(({ tile }) => tile);
        const inside = args.inside && within(args.inside);
        const asked = held.filter((tile) => (args.tile ? tile.tile === args.tile : inside ? inside.includes(tile) && tile.stands !== "dropped" : (tile.stands !== "open") === (args.closed ?? false)));
        if ((args.tile && asked.length === 0) || (args.inside && !held.some(({ tile }) => tile === args.inside))) return { refusal: refusal("not_found", "tile_not_found", "This is in the thread no more.", "handler") };
        return { ok: { tiles: { tiles: asked.slice(0, 15).map((tile) => ({ ...tile, holds: holds(tile.tile) })) } } };
      }
      case "tile.act": {
        const acted: Json[] = [];
        for (const [at, act] of (args.acts as Json[]).entries()) {
          const held = tiles.get((act.answer ?? act.dismiss ?? act.change).tile);
          if (!held || held.thread !== args.thread) return { refusal: refusal("not_found", "tile_not_found", "This is in the thread no more.", "handler") };
          const { tile } = held;
          if (tile.stands !== "open") return { refusal: refusal("conflict", "tile_closed", "This tile is closed.", "handler") };
          if (act.answer ? act.answer.question !== tile.question : (act.change?.base ?? act.dismiss.seen) !== tile.revision || (act.dismiss && act.dismiss.holds !== holds(tile.tile))) return { ok: { refused: { reason: "stale", at, revision: tile.revision } } };
          if (act.answer && tile.answer) return { refusal: refusal("conflict", "tile_answered", "This was answered already.", "handler") };
          if (act.answer) Object.assign(tile, { waits: false, answer: { picked: (act.answer.picked ?? []).map((nth: number) => tile.choices[nth]), words: act.answer.words ?? "", at: Date.now() } });
          if (act.dismiss) for (const dropped of [tile, ...within(tile.tile)]) Object.assign(dropped, { waits: false, stands: "dropped" });
          if (act.change) Object.assign(tile, act.change.set);
          acted.push({ tile: tile.tile, revision: ++tile.revision });
        }
        tilesChanged(args.thread);
        return { ok: { acted: { tiles: acted } } };
      }
      case "message.send": {
        const message = id("msg");
        // What is asked of one's Aqua alone, beside a shared thread, is said in today's.
        const of = args.aside ? thread : (args.thread ?? thread);
        // Today's is there from the first thing said in it.
        if (of === thread && !knows(thread)) {
          threads.unshift(today());
          listsChanged();
        }
        if (args.attachments) attached.set(message, args.attachments);
        const attachments = args.attachments?.map(({ name, media_type, base64 }: Json) => ({ name, media_type, size: Buffer.from(base64, "base64").length }));
        const seq = say({ message: { at: Date.now(), author: { person: ME }, body: args.body, id: message, ...(attachments ? { attachments } : {}) } }, of);
        // In a shared thread nobody's Aqua answers what was said to everyone.
        if (of.startsWith("thr_")) void answer(args.body, of);
        return { ok: { sent: { message, seq, thread: of } } };
      }
      case "message.attachment": {
        const file = attached.get(args.message)?.[args.index];
        if (!file) return { refusal: refusal("not_found", "no_such_attachment", "There is no such file there.", "handler") };
        const [whole, from] = [Buffer.from(file.base64, "base64"), args.from ?? 0];
        const piece = whole.subarray(from, from + 32_768);
        const next = from + piece.length;
        return { ok: { piece: { name: file.name, media_type: file.media_type, size: whole.length, base64: piece.toString("base64"), ...(next < whole.length ? { next } : {}) } } };
      }
      case "crew.list": {
        const listed = reads(op, args) as Json;
        const [one] = listed.crew.members;
        const wears = (name: string) => (faces.has(name) ? { avatar: faces.get(name)?.avatar, revision: faces.get(name)?.revision } : {});
        const aqua = { text: "You are Aqua.", tools: [], revision: role.revision, shipped: true };
        if (programs) return { ok: { crew: { aqua: { ...aqua, ...(role.is !== undefined && { is: role.is }) }, members: [...crewed].map(([name, { text, tools = [], ...member }]) => ({ ...member, name, text, tools })) } } };
        // Whoever has said nothing here yet has nobody in their crew, and so no Aqua.
        if (options.unused && !options.crew) return { ok: { crew: { aqua, members: [] } } };
        return { ok: options.crew ? { crew: { aqua: { ...aqua, is: options.crew[0] }, members: options.crew.map((name, nth) => ({ ...one, name, title: titled(name), retired: nth === (options.crew?.length ?? 0) - 1 && nth > 0, ...wears(name) })) } } : listed };
      }
      // A face that was chosen is kept, as a home keeps it: each choice is a revision.
      case "crew.inspect": {
        if (programs && args.name !== "rules") {
          if (args.name === "aqua") return { ok: { crew: { crew: { name: "aqua", revision: role.revision, retired: false, offered: false, release: { revision: 1, text: "You are Aqua.", tools: [] } } } } };
          const member = crewed.get(args.name);
          if (!member) return { refusal: refusal("not_found", "crew_member_not_found", "Nobody in your crew has that name.", "handler") };
          return { ok: { crew: { crew: { ...member, name: args.name, offered: false, release: { revision: 1 } } } } };
        }
        const { crew } = (reads(op, { name: "ada" }) as Json).crew;
        const held = faces.get(args.name);
        return options.crew?.includes(args.name) ? { ok: { crew: { crew: { ...crew, name: args.name, title: titled(args.name), text: `You are ${args.name}.`, revision: held?.revision ?? 1, ...(held?.avatar ? { avatar: held.avatar } : {}) } } } } : { ok: reads(op, args) };
      }
      case "crew.set": {
        if (programs && args.name === "aqua") return { ok: { set: { revision: ++role.revision } } };
        if (programs && args.name !== "rules") {
          const member = crewed.get(args.name);
          if (args.seen !== (member?.revision ?? 0)) return { ok: { changed: { revision: member?.revision ?? 0 } } };
          if (!args.brain) return { refusal: refusal("invalid_argument", "crew_brain_needed", "Choose what they use.", "handler") };
          const revision = (member?.revision ?? 0) + 1;
          crewed.set(args.name, { revision, title: args.title ?? member?.title ?? args.name, brain: args.brain, text: args.text ?? "", tools: args.tools, avatar: args.avatar, retired: args.retired ?? false });
          // The first that is added has the role by itself.
          role.is ??= args.name;
          return { ok: { set: { revision } } };
        }
        if (!options.crew?.includes(args.name)) return { ok: reads(op, args) };
        const revision = (faces.get(args.name)?.revision ?? 1) + 1;
        if (args.seen !== revision - 1) return { ok: { changed: { revision: revision - 1 } } };
        faces.set(args.name, { revision, avatar: args.avatar });
        return { ok: { set: { revision } } };
      }
      case "crew.make_aqua": {
        if (!crewed.has(args.name)) return { refusal: refusal("not_found", "crew_member_not_found", "Nobody in your crew has that name.", "handler") };
        if ("was" in args && args.was !== role.is) return { ok: { changed: { ...(role.is !== undefined && { is: role.is }) } } };
        [role.is, role.revision] = [args.name, role.revision + 1];
        return { ok: { made: {} } };
      }
      case "thread.list":
        return { ok: { threads: { threads: threads.filter(({ archived }) => archived === (args.archived ?? false)) } } };
      case "thread.unread":
        return { ok: { unread: { threads: unread().filter((news) => args.after === undefined || news.thread > args.after), more: false } } };
      case "thread.seen":
        if (!knows(args.thread)) return { refusal: refusal("not_found", "no_such_thread", "There is no such thread.", "handler") };
        seen.set(args.thread, Math.max(seen.get(args.thread) ?? 0, Math.min(args.seq, journalOf(args.thread).length)));
        listsChanged();
        return { ok: { seen: {} } };
      case "run.start":
        return { ok: { started: { run: (reads("run.list", {}) as Json).runs.runs[0].run } } };
      case "thread.create": {
        const made = { id: id("thr"), kind: args.member ? "crew" : "workspace", title: args.title, archived: false, at: Date.now(), ...(args.member ? { member: args.member } : {}) };
        threads.splice(1, 0, made);
        listsChanged();
        return { ok: { created: { thread: made.id } } };
      }
      case "thread.update": {
        const held = threads.find(({ id }) => id === args.thread);
        if (!held) return { refusal: refusal("not_found", "no_such_thread", "There is no such thread.", "handler") };
        const { thread: _, ...change } = args;
        Object.assign(held, change);
        listsChanged();
        return { ok: { updated: { thread: held } } };
      }
      case "shared_thread.create": {
        const made = { thread: id("sth"), kind: "group", title: args.title, seated: 1, others: [], archived: false, aqua_listens: false };
        sharedThreads.push(made);
        listsChanged();
        return { ok: { created: { thread: made.thread } } };
      }
      case "shared_thread.list":
        return { ok: { threads: { threads: sharedThreads, more: false } } };
      case "shared_thread.update": {
        const held = sharedThreads.find(({ thread }) => thread === args.thread);
        if (!held) return { refusal: refusal("not_found", "no_such_thread", "There is no such thread.", "handler") };
        Object.assign(held, args);
        listsChanged();
        return { ok: { updated: { thread: args.thread } } };
      }
      case "thread.stop": {
        if (!turn) return { ok: { idle: {} } };
        const stopped = turn;
        turn = undefined;
        if (stopped.card) end(stopped.card, "withdrawn");
        say({ turn: { id: stopped.id, state: "stopped", ...stopped.by } }, args.thread);
        return { ok: { stopped: { turn: stopped.id } } };
      }
      case "file.list": {
        const { files } = options.bare ? { files: [] } : (reads(op, args) as Json).files;
        const kept = [...written].filter(([path]) => path.startsWith(args.folder) && !path.slice(args.folder.length).includes("/")).map(([path, { bytes, revision }]) => ({ file: { name: path.slice(args.folder.length), revision, size: bytes.length, written_at: 1 } }));
        const nameOf = (one: Json) => one.folder ?? one.file.name;
        const all = [...files.filter((one: Json) => !kept.some(({ file }) => file.name === nameOf(one))), ...kept].filter((one) => nameOf(one) > (args.after ?? ""));
        return { ok: { files: { files: all.sort((one, other) => (nameOf(one) < nameOf(other) ? -1 : 1)) } } };
      }
      case "file.read": {
        const held = written.get(args.path);
        const ok = held ? { piece: { content: { base64: held.bytes.toString("base64") }, revision: held.revision, size: held.bytes.length } } : reads(op, args);
        return ok ? { ok } : { refusal: refusal("not_found", "file_not_found", "There is no such file.", "handler") };
      }
      case "file.write": {
        const held = written.get(args.path);
        // One that the home began with stands at the revision it is read at, until it is written over.
        const first = options.bare ? undefined : (reads("file.read", { path: args.path }) as Json | undefined)?.piece;
        const at = { revision: held?.revision ?? first?.revision ?? 0, size: held?.bytes.length ?? first?.size ?? 0 };
        if (args.seen !== undefined && args.seen !== at.revision) return { ok: { changed: at } };
        const bytes = "text" in args.content ? Buffer.from(args.content.text) : Buffer.from(args.content.base64, "base64");
        written.set(args.path, { bytes, revision: at.revision + 1 });
        return { ok: { written: { revision: at.revision + 1, size: bytes.length } } };
      }
      case "canvas.read":
        if (!knows(args.thread)) return { refusal: refusal("not_found", "not_found", "There is nothing here.", "handler") };
        return { ok: { canvas: (args.thread === thread ? canvas : undefined) ?? { revision: 0, nodes: [], assets: [] } } };
      case "canvas.apply": {
        if (args.thread !== thread || !canvas) return { refusal: refusal("not_found", "not_found", "There is nothing here.", "handler") };
        // A hand adds a node, says where one stands or what it comes after, takes one away, or takes back what it did last. Whoever follows the canvas is told.
        const revision = canvas.revision + 1;
        const was: Json[] = canvas.nodes;
        const now = args.ops.reduce((nodes: Json[], { add, set, place, remove, undo }: Json) => {
          if (undo) return drawnBefore.get(undo) ?? nodes;
          if (remove) return nodes.filter(({ node }) => node !== remove);
          if (add) return [...nodes, { ...add, order: 0, made: revision, by: { person: ME, through: "hand" } }];
          if (place) {
            const beside = nodes.filter(({ node, inside }) => node !== place.node && inside === place.at.inside).sort((one, other) => one.order - other.order || (one.node < other.node ? -1 : 1));
            const put = nodes.find(({ node }) => node === place.node) as Json;
            beside.splice(beside.findIndex(({ node }) => node === place.at.after) + 1, 0, put);
            return nodes.map((one) => (beside.includes(one) && beside.indexOf(one) !== one.order ? { ...one, order: beside.indexOf(one) } : one));
          }
          return nodes.map((one) => (one.node === set.node ? { ...one, rect: { ...one.rect, ...set.rect } } : one));
        }, was);
        drawnBefore.set(revision, was);
        // What is another by it, or there again, is of this revision.
        const nodes = now.filter((one: Json) => !was.includes(one)).map((one: Json) => ({ ...one, changed: revision }));
        canvas = { ...canvas, revision, nodes: now.map((one: Json) => nodes.find(({ node }: Json) => node === one.node) ?? one) };
        const gone = was.filter(({ node }) => !now.some((one: Json) => one.node === node)).map(({ node }) => ({ node, at: revision }));
        publish("canvas.changes", revision, { batch: { revision, by: { person: ME, through: "hand" }, at: Date.now(), nodes, gone, assets: [] } }, args.thread);
        return { ok: { applied: { revision, replaced: [], more: 0 } } };
      }
      case "canvas.act":
        if (args.thread !== thread || !canvas) return { refusal: refusal("not_found", "not_found", "There is nothing here.", "handler") };
        return { ok: { acted: { revision: canvas.revision, told: true } } };
      case "canvas.tell":
        if (!knows(args.thread)) return { refusal: refusal("not_found", "not_found", "There is nothing here.", "handler") };
        return { ok: { told: {} } };
      case "toolserver.create": {
        const waits = fresh(frame, "Connect this server", "What it offers can be used for you, and what is sent to it leaves this CYFR.", [fact("Called", args.server)]);
        if (waits) return waits;
        // One name is taken here: the home says so only once the change was signed for.
        if (args.server === "taken") return { refusal: refusal("conflict", "server_exists", "You have a server called that already.", "handler") };
        return { ok: { created: { server: args.server, revision: 1 } } };
      }
      case "program.list": {
        if (!options.runs) break;
        const sessions = [...terminals].filter(([, { isOver }]) => !isOver).map(([session, { since }]) => ({ session, opened_at: since, state: "open", way: "terminal" }));
        return { ok: { programs: { programs: [{ ...PROGRAM, sessions }] } } };
      }
      case "program.session": {
        const { open, close } = args.act as Record<string, Json | undefined>;
        if (!options.runs && !programs) break;
        if (open) return { ok: { opened: { session: opens({ columns: open.columns, rows: open.rows }), revision: 1 } } };
        const { session } = close as { session: string };
        const held = terminals.get(session);
        if (!held) return NO_SESSION;
        held.at.ends("It was closed.");
        return { ok: { closed: { session } } };
      }
      case "program.input": {
        const { base64, size } = args.input as { base64?: string; size?: { columns: number; rows: number } };
        if (!options.runs && !programs) break;
        const held = terminals.get(args.session);
        if (!held || held.isOver) return NO_SESSION;
        if (base64 !== undefined) held.at.typed?.(Buffer.from(base64, "base64").toString());
        if (size) held.at.resized?.(size);
        return { ok: { taken: {} } };
      }
      case "athanor.get": {
        const { athanor } = reads(op, args) as Json;
        return { ok: { athanor: { ...athanor, administrator: !options.guest, ...(options.guest && { invited_by: OTHER_PERSON }) } } };
      }
    }
    if (op === "entry.inspect" && Date.now() < entriesFrom) return { refusal: refusal("not_found", "entry_not_found", "There is no such entry.", "handler") };
    // What is shared with its person is theirs in a home that holds nothing else of theirs too.
    const ok = lent(op, args) ?? (options.bare ? nothing[op] : undefined) ?? reads(op, args);
    return ok ? { ok } : { refusal: refusal("not_found", "not_offered_here", "This CYFR can't do that.", "known") };
  }

  /** What is read where nothing of the person's is there yet. */
  const nothing: Record<string, Json> = {
    "channel.list": { channels: { more: false, channels: [] } },
    "feed.list": { feeds: { feeds: [] } },
    "program.list": { programs: { programs: [] } },
    "run.list": { runs: { runs: [] } },
    "schedule.list": { schedules: { schedules: [] } },
    "share.list": { shares: { more: false, yours: [], offered: [] } },
    "toolserver.list": { servers: { servers: [] } },
    "usage.read": { usage: { yours: [], others: [] } },
    "webhook.list": { webhooks: { webhooks: [] } },
  };

  /** What is read where it matters which key fits: where the person's Aqua's model is asked, and the key that is shared with them, where one is. */
  function lent(op: string, args: Json): Json | undefined {
    if (options.shared && op === "share.list" && !args.share) return { shares: { more: false, yours: [], offered: [{ share: "shr_01a09fee-045b-770b-b745-a62792bb8772", name: "Studio’s OpenAI", kind: "api_key", hosts: ["api.openai.com"], owner: OTHER_PERSON }] } };
    if (!options.lent && !options.unused && !options.keyless && !programs) return undefined;
    if (options.lent && op === "share.list" && !args.share) return { shares: { more: false, yours: [], offered: [{ share: "shr_01a09fee-045b-770b-b745-a62792bb8771", name: "Studio’s model", kind: "api_key", hosts: ["models.studio.test"], owner: OTHER_PERSON }] } };
    if (op !== "entry.inspect" || args.entry !== "r:local.openai" || args.file || args.webhook || args.functions) return undefined;
    return { entry: { ...(reads(op, args) as Json).entry, described: { version: "2.1.0", digest: "", manifest: { needs: { api_key: { hosts: ["{base_url}"] } }, defaults: { base_url: "https://api.openai.com" } } } } };
  }

  /** What one of a crew that is given by its names is called. */
  const titled = (name: string) => `${name.slice(0, 1).toUpperCase()}${name.slice(1)}`;

  /** One turn of the Aqua's: a model call its person is asked about, then its answer. */
  async function answer(body: string, of: string): Promise<void> {
    const mine = { id: id("turn") } as { id: string; card?: string; by?: Json };
    // In the thread of one of the crew it is they who answer.
    const { member } = threads.find((thread) => thread.id === of) ?? {};
    // Who of the crew answers: the one the thread is with, as themselves, or whoever is the Aqua, as that. Nobody, while nobody is the Aqua.
    const is = programs ? role.is : (options.crew?.[0] ?? (options.unused ? undefined : "ada"));
    const titleOf = (name: string) => (programs ? (crewed.get(name)?.title ?? name) : titled(name));
    const who = member !== undefined ? { name: member, title: titleOf(member), as_aqua: false } : is !== undefined ? { name: is, title: titleOf(is), as_aqua: true } : undefined;
    const by = who ? { by: who } : {};
    // Where nobody is the Aqua no turn begins: the home says so in its place, and what was said waits.
    if (!who) return void say({ message: { at: Date.now(), author: { aqua: ME }, body: "Your Aqua isn’t set up yet. Set it up under Settings → Your Aqua. Your message is kept, and is answered then.", id: id("msg"), waits: "nobody" } }, of);
    mine.by = by;
    turn = mine;
    say({ turn: { id: mine.id, state: "working", ...by } }, of);
    // An Aqua that uses a program is answered by that, as it stands now: one that is not there or not signed in answers nobody, and the turn says which.
    const program: string | undefined = programs && !member && role.is !== undefined ? crewed.get(role.is)?.brain?.program?.name : undefined;
    if (programs && program !== undefined) {
      const stands = programs.standsOf(program);
      const why = !stands ? "program_missing" : stands.is !== "available" ? "program_not_ready" : stands.account?.is === "signed_out" ? "program_signed_out" : undefined;
      turn = undefined;
      if (why) return void say({ turn: { id: mine.id, state: "failed", why, program, ...by } }, of);
      say({ message: { at: Date.now(), author: { aqua: ME }, body: `You said: ${body}`, id: id("msg"), ...by } }, of);
      return void say({ turn: { id: mine.id, state: "answered", ...by } }, of);
    }
    if (options.keyless) {
      turn = undefined;
      return void say({ turn: { id: mine.id, state: "failed", why: "key_missing", ...by } }, of);
    }
    const asked = line("Send your OpenAI key?", "Your Aqua asks a model to answer.", [
      fact("To", "https://api.openai.com/v1/chat/completions"),
      fact("With", "OpenAI key"),
      fact("Asked by", "r:local.openai:2.1.0"),
    ]);
    mine.card = asked.card;
    say({ turn: { id: mine.id, state: "waiting", ...by } }, of);
    const verdict = await asked.verdict;
    if (turn !== mine) return;
    turn = undefined;
    if (verdict === "deny") return void say({ turn: { id: mine.id, state: "failed", why: "provider_silent", ...by } }, of);
    const reply = messageSendHasWords(body) ? `You said: ${body}` : "You sent an attachment.";
    say({ message: { at: Date.now(), author: { aqua: ME }, body: reply, id: id("msg"), ...by } }, of);
    say({ turn: { id: mine.id, state: "answered", ...by } }, of);
  }

  // ── /sync ──────────────────────────────────────────────────

  function sync(socket: Socket, session: string | undefined): void {
    sockets.add(socket);
    socket.onClose = () => {
      sockets.delete(socket);
      for (const reading of readings) if (reading.socket === socket) readings.delete(reading);
    };
    socket.onText = (text) => {
      heard.push(text);
      const frame: Json = JSON.parse(text);
      const mine = [...readings].find((reading) => reading.socket === socket && reading.id === frame.id);
      switch (frame.t) {
        case "hello":
          if (!session) {
            socket.send({ t: "revoke", reason: "no_session" });
            return socket.close();
          }
          return socket.send({ t: "ready", activation, catalog: CATALOG_DIGEST, release: "2.0.0", session_id: session, session_expires: Date.now() + 3_600_000, app: manifest.app.hash });
        case "sub": {
          const reading: Reading = { socket, id: frame.id, stream: frame.stream, waiting: [] };
          if (frame.stream === "system.cards") {
            readings.add(reading);
            for (const card of cards.values()) if (card.state === "open") deliver(reading, ++cardSeq, card);
          } else if (["thread.events", "tiles.changes", "canvas.changes", "canvas.presence"].includes(frame.stream) && knows(frame.args.thread)) {
            const of: string = frame.args.thread;
            reading.of = of;
            reading.credit = frame.credit ?? 0;
            readings.add(reading);
            if (frame.stream === "thread.events") {
              // Without a cursor, from the first that is kept.
              for (const { seq, data } of journalOf(of)) if (frame.cursor === undefined || seq > Number(frame.cursor)) deliver(reading, seq, data);
            } else if (frame.stream === "tiles.changes") {
              // The tiles as they stand, and from then on that they changed and nothing else.
              for (const { thread: at, tile } of tiles.values()) if (at === of) deliver(reading, ++tilesSeq, { item: { refresh: true, data: { ...tile, id: tile.tile, kind: "tile" } } });
              deliver(reading, ++tilesSeq, { snapshot: { at: Date.now(), revision: tilesSeq } });
            } else if (frame.stream === "canvas.presence") {
              deliver(reading, 1, { you: ++screen, done: true, here: [], left: [] });
            }
          } else if (frame.stream === "program.output" && terminals.has(frame.args.session)) {
            reading.of = frame.args.session as string;
            reading.credit = frame.credit ?? 0;
            readings.add(reading);
            for (const [nth, item] of (terminals.get(reading.of)?.wrote ?? []).entries()) if (frame.cursor === undefined || nth + 1 > Number(frame.cursor)) deliver(reading, nth + 1, item);
          } else if (frame.stream === "thread.changes") {
            reading.credit = frame.credit ?? 0;
            readings.add(reading);
            deliver(reading, ++listsSeq, { item: { refresh: true, data: { change: 1 } } });
            deliver(reading, ++listsSeq, { snapshot: { at: Date.now(), revision: 0 } });
          } else if (frame.stream === "session.changes") {
            // Whoever reads where they are signed in is told at once to read it, and nothing here changes it.
            readings.add(reading);
            deliver(reading, 1, { item: { refresh: false, data: {} } });
          } else {
            socket.send({ t: "end", id: frame.id, reason: "refused" });
          }
          return;
        }
        case "unsub":
          if (mine) readings.delete(mine);
          return;
        case "credit":
          if (mine?.credit === undefined) return;
          mine.credit += frame.n;
          while (mine.credit > 0 && mine.waiting.length > 0) {
            const { seq, data } = mine.waiting.shift()!;
            deliver(mine, seq, data);
          }
          return;
        case "call":
          return void call(frame).then((outcome) => {
            const answers = () => socket.send({ t: "ret", id: frame.id, ...outcome });
            if (late) setTimeout(answers, late);
            else answers();
          });
      }
    };
  }

  function upgrade(request: IncomingMessage, stream: Duplex): void {
    probed(request, origin);
    const key = request.headers["sec-websocket-key"];
    const here = request.headers.origin === origin || own !== undefined;
    if (new URL(request.url ?? "/", origin).pathname !== "/sync" || !key || !here || isAway) return void stream.destroy();
    const accept = createHash("sha1").update(`${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`).digest("base64");
    stream.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);
    sync(new Socket(stream), sessionOf(request));
  }

  /** Every session is over. */
  function ended(): void {
    sessions.clear();
    for (const socket of sockets) {
      socket.send({ t: "revoke", reason: "ended" });
      socket.close();
    }
  }

  // ── routes ─────────────────────────────────────────────────

  const shared = { "x-content-type-options": "nosniff", "referrer-policy": "no-referrer" };
  const sessionOf = (request: IncomingMessage) =>
    own ?? sessions.get(/(?:^|; )cyfr_session=([^;]+)/.exec(request.headers.cookie ?? "")?.[1] ?? "");
  const lower = "connect-src 'none'; frame-src 'none'; form-action 'none'; base-uri 'none'";
  const kernelPolicy =
    "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; frame-src 'self'; frame-ancestors 'none'; form-action 'none'; base-uri 'none'; require-trusted-types-for 'script'";

  async function file(response: ServerResponse, path: string, headers: Record<string, string>, change?: (text: string) => string): Promise<void> {
    try {
      const bytes = await readFile(path);
      const type = TYPES[path.slice(path.lastIndexOf(".") + 1)] ?? "application/octet-stream";
      response.writeHead(200, { ...shared, "content-type": type, ...headers });
      response.end(change ? change(bytes.toString("utf8")) : bytes);
    } catch {
      response.writeHead(404, shared).end();
    }
  }

  async function body(request: IncomingMessage): Promise<Json> {
    let text = "";
    for await (const chunk of request) text += chunk;
    return JSON.parse(text || "{}");
  }

  async function route(request: IncomingMessage, response: ServerResponse): Promise<void> {
    probed(request, origin, response);
    const { pathname } = new URL(request.url ?? "/", origin);
    const framed = ["iframe", "frame"].includes(String(request.headers["sec-fetch-dest"]));
    const app = `/_app/${manifest.app.hash}/`;

    if (request.method === "GET" && pathname.startsWith(app) && !pathname.includes("..")) {
      if (slow) await new Promise((served) => setTimeout(served, slow));
      const policy = `sandbox allow-scripts; default-src 'none'; script-src ${origin}${app} 'wasm-unsafe-eval'; style-src ${origin}${app}; font-src ${origin}${app}; img-src blob: data:; worker-src blob:; ${lower}`;
      return file(response, `${options.dist}${pathname}`, { "content-security-policy": policy, "access-control-allow-origin": "*", "cache-control": "public, max-age=31536000, immutable" });
    }
    // No other route opens in a frame, before any session is read.
    if (framed) return void response.writeHead(403, shared).end();

    if (request.method === "GET" && ["/", "/login", "/setup", "/invite", "/auth/oauth/callback"].includes(pathname)) {
      const headers = { "content-security-policy": kernelPolicy, "cross-origin-opener-policy": "same-origin", "cache-control": "no-cache" };
      return file(response, `${options.dist}/index.html`, headers, (page) => page.replace("{{account_directory}}", accounts));
    }
    if (request.method === "GET" && /^\/_k\/[0-9a-f]+\.js$/.test(pathname)) {
      return file(response, `${options.dist}${pathname}`, { "cache-control": "public, max-age=31536000, immutable" });
    }
    if (request.method === "POST" && ["/auth/sign-in", "/auth/invite"].includes(pathname)) {
      if (request.headers.origin !== origin) return void response.writeHead(403, shared).end();
      const { signed, code } = await body(request);
      if (signed === undefined) {
        const challenge = toBase64Url(randomBytes(32));
        challenges.add(challenge);
        const asked = { audience: origin, challenge, expires_at: Date.now() + 300_000, protocol: "cyfr-sign-in/v1", purpose: "sign_in", return: `${origin}/login` };
        response.writeHead(200, { ...shared, "content-type": TYPES.json });
        return void response.end(JSON.stringify({ request: toBase64Url(utf8(canonical(asked))) }));
      }
      const answer = JSON.parse(new TextDecoder().decode(fromBase64Url(String(signed)) ?? utf8("{}")));
      if (!challenges.delete(answer.challenge)) return void response.writeHead(401, shared).end();
      if (pathname === "/auth/invite" && !invitations.delete(code)) return void response.writeHead(401, shared).end();
      const token = toBase64Url(randomBytes(32));
      sessions.set(token, id("ses"));
      response.writeHead(200, { ...shared, "content-type": TYPES.json, "set-cookie": `cyfr_session=${token}; HttpOnly; SameSite=Strict; Path=/` });
      return void response.end("{}");
    }
    const op = /^\/api\/v2\/call\/([^/]+)$/.exec(pathname)?.[1];
    if (request.method === "POST" && op) {
      const send = (status: number, value: Json) =>
        void response.writeHead(status, { ...shared, "content-type": TYPES.json }).end(JSON.stringify(value));
      if (request.headers.origin !== origin) return send(403, refusal("forbidden", "another_origin", "This request is from another origin.", "surface"));
      if (op !== "session.end" && !sessionOf(request)) return send(401, refusal("unauthenticated", "no_session", "Sign in first.", "surface"));
      const asked = await body(request);
      const bad = invalid(op, asked);
      if (bad) return send(400, bad);
      if (op === "session.end") {
        // It ends the session it is told, and no other.
        if (asked.session !== sessionOf(request)) return void response.writeHead(409, shared).end();
        response.writeHead(200, { ...shared, "content-type": TYPES.json, "set-cookie": "cyfr_session=; Max-Age=0; HttpOnly; SameSite=Strict; Path=/" }).end('{"ended":{}}');
        return ended();
      }
      if (op !== "canvas.asset") return send(404, refusal("not_found", "not_offered_here", `There is no ${op} here.`, "known"));
      const asset = asked.thread === thread && canvas?.assets?.find((asset: Json) => asset.blob === asked.blob);
      const bytes = asset && assets.get(asked.blob);
      if (!bytes) return send(404, refusal("not_found", "not_found", "There is nothing here.", "handler"));
      const from = asked.from ?? 0;
      if (!Number.isInteger(from) || from < 0 || from >= bytes.length || from % ASSET_PIECE_BYTES !== 0) {
        return send(400, refusal("invalid_argument", "asset_piece_unknown", "A piece begins at a multiple of 131,072 below the asset's size.", "handler"));
      }
      const next = from + ASSET_PIECE_BYTES;
      return send(200, { piece: { media: asset.media, size: bytes.length, base64: bytes.subarray(from, next).toString("base64"), ...(next < bytes.length ? { next } : {}) } });
    }
    if (request.method === "GET" && pathname === "/auth/device/complete") {
      return void response.writeHead(405, { ...shared, allow: "POST" }).end();
    }
    if (request.method === "POST" && pathname === "/auth/device/complete") {
      // The ticket alone in a form, from this home's own page, spent by being read.
      let form = "";
      for await (const chunk of request) form += chunk;
      const typed = request.headers["content-type"] === "application/x-www-form-urlencoded";
      const spent = request.headers.origin === origin && typed && tickets.delete(new URLSearchParams(form).get("ticket") ?? "");
      if (!spent) return void response.writeHead(403, shared).end();
      const token = toBase64Url(randomBytes(32));
      sessions.set(token, id("ses"));
      return void response.writeHead(204, { ...shared, "set-cookie": `cyfr_session=${token}; HttpOnly; SameSite=Strict; Path=/` }).end();
    }
    response.writeHead(404, shared).end();
  }

  // The account's sign page: it reads the request from its fragment and
  // answers in the fragment of the request's `return`, as the real one does.
  // What a real passkey signs, this one only names.
  const signPage = `<!doctype html><meta charset="utf-8"><title>Sign</title><h1 id="what"></h1><button id="sign">Sign</button><script>
const text = (b) => new TextDecoder().decode(Uint8Array.from(atob(b.replaceAll("-", "+").replaceAll("_", "/")), (c) => c.charCodeAt(0)));
const request = JSON.parse(text(location.hash.slice(1)));
document.getElementById("what").textContent = request.purpose === "sign_in" ? "Sign in to " + request.audience : request.title;
document.getElementById("sign").onclick = () => {
  const answer = btoa(JSON.stringify({ challenge: request.challenge })).replaceAll("+", "-").replaceAll("/", "_").replaceAll("=", "");
  location.replace(request.return + "#" + answer);
};
</script>`;

  const listen = (server: Server, port: number) =>
    new Promise<number>((resolve) => server.listen(port, "127.0.0.1", () => resolve((server.address() as AddressInfo).port)));
  const home = createServer((request, response) => void route(request, response));
  home.on("upgrade", upgrade);
  const account = createServer((request, response) => {
    probed(request, accounts, response);
    const found = new URL(request.url ?? "/", accounts).pathname === "/account/sign";
    response.writeHead(found ? 200 : 404, { "content-type": TYPES.html! }).end(found ? signPage : "");
  });
  origin = `http://127.0.0.1:${await listen(home, options.port ?? 0)}`;
  accounts = options.accounts ?? `http://127.0.0.1:${await listen(account, options.accountPort ?? 0)}`;

  return {
    programs,
    origin,
    accounts,
    signPage,
    opened,
    heard,
    probes,
    get canvas() {
      return canvas;
    },
    set canvas(page: Json | undefined) {
      canvas = page;
    },
    get late() {
      return late;
    },
    entriesIn(ms) {
      entriesFrom = Date.now() + ms;
    },
    set late(ms: number) {
      late = ms;
    },
    get slow() {
      return slow;
    },
    set slow(ms: number) {
      slow = ms;
    },
    storeAsset(bytes) {
      const blob = `sha256:${createHash("sha256").update(bytes).digest("hex")}`;
      assets.set(blob, Buffer.from(bytes));
      return blob;
    },
    answersTile(title, words) {
      const { thread: of, tile } = [...tiles.values()].find((held) => held.tile.title === title)!;
      Object.assign(tile, { waits: false, answer: { picked: [], words, at: Date.now() }, revision: tile.revision + 1 });
      tilesChanged(of);
    },
    say(data, of, files) {
      if (!files) return void say(data, of);
      attached.set(data.message.id, files);
      say({ message: { ...data.message, attachments: files.map(({ name, media_type, base64 }) => ({ name, media_type, size: Buffer.from(base64, "base64").length })) } }, of);
    },
    amends(id, body) {
      const journal = journalOf(thread);
      const at = journal.findIndex(({ data }) => data.message?.id === id);
      const { seq, data } = journal[at]!;
      journal.splice(at, 1, ...(body === undefined ? [] : [{ seq, data: { ...data, message: { ...data.message, body } } }]));
    },
    fallBehind() {
      for (const reading of [...readings].filter(({ stream }) => stream === "thread.events")) {
        readings.delete(reading);
        reading.socket.send({ t: "end", id: reading.id, reason: "gap" });
      }
    },
    shares(thread) {
      const held = sharedThreads.find((other) => other.thread === thread.thread);
      if (held) Object.assign(held, thread);
      else sharedThreads.push({ kind: "group", seated: 2, others: [OTHER_PERSON], archived: false, aqua_listens: false, ...thread });
      listsChanged();
    },
    raise: (card) => raise(card).verdict,
    answers: (title, verdict) => settle([...cards.values()].find((card) => card.title === title && card.state === "open")!.card, verdict),
    invite() {
      const code = toBase64Url(randomBytes(32));
      invitations.add(code);
      return code;
    },
    ticket() {
      const ticket = toBase64Url(randomBytes(32));
      tickets.add(ticket);
      return ticket;
    },
    signOut: ended,
    away(is) {
      isAway = is;
      if (is) for (const socket of sockets) socket.close();
    },
    async reload() {
      await load();
      for (const socket of sockets) socket.close();
    },
    async close() {
      for (const socket of sockets) socket.close();
      for (const server of [home, account]) {
        server.closeAllConnections();
        await new Promise((resolve) => server.close(resolve));
      }
      if (invalidCalls.length) throw new CallArgumentsError(invalidCalls.join("\n"));
    },
  };
}
