// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// A home as a person reaches it, for a proof that needs no browser for the
// step: the home's own routes, at one of its addresses, and nothing behind
// them. What a person does at one is what the kernel and their account's pages
// do for them (web/prism/kernel, web/account/src): they sign in with a
// passkey, are kept by the cookie the home sets, call operations by name, and
// sign for a change on the card it raised. A credential is sealed here, to the
// key the home's teller has, before it is sent.
//
//   const home = new Home({ origin, port })
//   const session = await home.signIn(account)        // or setUp, or join
//   await session.call("athanor.get", {})
//   await session.confirmed("vault.put", args)
//   const sync = await session.sync()                 // the home's one socket, kept open
//   const cards = sync.sub("system.cards")
//   await cards.until((card) => card.kind === "ask" ? card : undefined)
//
// An account is one accounts.mjs made. A call that
// was not done throws `Refused`, with the refusal as the home wrote it.

import { createHash, createPrivateKey, randomBytes, randomUUID, sign } from "node:crypto";
import { request } from "node:http";
import { request as secureRequest } from "node:https";

const WITHIN_MS = 30_000;
const b64 = (bytes) => Buffer.from(bytes).toString("base64url");
const sha256 = (bytes) => createHash("sha256").update(bytes).digest();

/** What a home answered instead of doing what it was asked. */
export class Refused extends Error {
  constructor(what, status, rejection) {
    super(`${what}: ${status} ${rejection?.reason ?? "with no reason"}`);
    this.status = status;
    this.rejection = rejection ?? {};
  }
}

/** The JSON of a value with its members in order (RFC 8785, for text, whole numbers and what is made of them). */
export function canonical(value) {
  if (Array.isArray(value)) return `[${value.map(canonical).join(",")}]`;
  if (value === null || typeof value !== "object") return JSON.stringify(value);
  return `{${Object.keys(value).sort().map((name) => `${JSON.stringify(name)}:${canonical(value[name])}`).join(",")}}`;
}

/**
 * What the passkey of `account` answers `request`, which a home made: its
 * assertion, made at the directory's own origin (`cyfr-identity/v2`; WebAuthn
 * §7.2).
 */
export function passkeyAnswers(account, request) {
  const { passkey, identifier, directory } = account;
  const { origin, hostname } = new URL(directory);
  const clientData = Buffer.from(JSON.stringify({ type: "webauthn.get", challenge: b64(sha256(Buffer.from(canonical(request)))), origin, crossOrigin: false }));
  // The relying party's hash, the user present and verified, and a counter.
  const authenticatorData = Buffer.concat([sha256(hostname), Buffer.from([0x05, 0, 0, 0, 1])]);
  const point = Buffer.from(passkey.public, "base64url");
  const jwk = { kty: "EC", crv: "P-256", d: passkey.private, x: b64(point.subarray(1, 33)), y: b64(point.subarray(33)) };
  const key = createPrivateKey({ key: jwk, format: "jwk" });
  return {
    authenticator_data: b64(authenticatorData),
    challenge: request.challenge,
    client_data: b64(clientData),
    credential_id: passkey.credential_id,
    identifier,
    signature: b64(sign("sha256", Buffer.concat([authenticatorData, sha256(clientData)]), key)),
  };
}

/** What an account's sign page sends back for `asked`, the fragment a home sent its browser there with. */
export function passkeySigns(account, asked) {
  const request = JSON.parse(Buffer.from(asked, "base64url"));
  if (!request.challenge || !request.return) throw new Error("what is to be signed is no request of a home's");
  return b64(canonical(passkeyAnswers(account, request)));
}

/** One credential of an authenticator, as Chromium's virtual one is given it, for a browser that signs with the same passkey. */
export function virtualCredential(account) {
  const { passkey, identifier, directory } = account;
  const point = Buffer.from(passkey.public, "base64url");
  const jwk = { kty: "EC", crv: "P-256", d: passkey.private, x: b64(point.subarray(1, 33)), y: b64(point.subarray(33)) };
  return {
    credentialId: Buffer.from(passkey.credential_id, "base64url").toString("base64"),
    isResidentCredential: true,
    rpId: new URL(directory).hostname,
    privateKey: createPrivateKey({ key: jwk, format: "jwk" }).export({ type: "pkcs8", format: "der" }).toString("base64"),
    // The account the passkey is of, by the hash its identifier is.
    userHandle: Buffer.from(identifier.replace(/^per_/, ""), "hex").toString("base64"),
    signCount: 1,
  };
}

/**
 * A home that browsers find at `origin`, asked where this machine finds it: at
 * its own listener on `port` of loopback, or at `at`, an address of whatever is
 * before it, `https://127.0.0.1:8443` for a front that ends TLS or
 * `http://172.16.241.130:4000` for a listener elsewhere. A front's certificate
 * is held to the origin's name, and to `authority`, a PEM, where the public ones
 * do not vouch for it. Each request says the origin's host, and what a front
 * says of one it passes on where none stands between; `headers` are said beside
 * them, and one that is null is not said. Each thing asked of it has `within` ms
 * to be answered.
 */
export class Home {
  #dials;

  constructor({ origin, port, at = `http://127.0.0.1:${port}`, authority, headers = {}, within = WITHIN_MS }) {
    const [{ host, hostname, protocol }, dialed] = [new URL(origin), new URL(at)];
    if (!["http:", "https:"].includes(dialed.protocol)) throw new Error(`a home is not asked at ${at}`);
    const isFront = dialed.protocol === "https:";
    this.origin = origin;
    this.port = Number(dialed.port) || (isFront ? 443 : 80);
    this.within = within;
    const front = protocol === "https:" && !isFront ? { "x-forwarded-proto": "https", "x-forwarded-for": "127.0.0.1" } : {};
    this.headers = Object.fromEntries(Object.entries({ host, ...front, ...headers }).filter(([, said]) => said !== null));
    this.cookieName = protocol === "https:" ? "__Host-cyfr_session" : "cyfr_session";
    // An address in brackets is dialed without them.
    const where = { host: dialed.hostname.replace(/^\[|\]$/g, ""), port: this.port };
    this.#dials = (options) => (isFront ? secureRequest({ ...where, servername: hostname, ...(authority ? { ca: authority } : {}), ...options }) : request({ ...where, ...options }));
  }

  /** One request, and the whole of its answer. Its `origin` is the home's own page's, unless it is null for a machine's. */
  send(method, path, { body, headers = {}, origin = this.origin } = {}) {
    return new Promise((resolve, reject) => {
      const asks = this.#dials({ method, path, timeout: this.within, headers: { ...this.headers, ...(origin ? { origin } : {}), ...headers } });
      asks.on("timeout", () => asks.destroy(new Error(`${method} ${path}: no answer within ${this.within} ms`)));
      asks.on("error", reject);
      asks.on("response", (answer) => {
        const pieces = [];
        answer.on("data", (piece) => pieces.push(piece)).on("error", reject);
        answer.on("end", () => resolve({ status: answer.statusCode, headers: answer.headers, body: Buffer.concat(pieces) }));
      });
      asks.end(body);
    });
  }

  /** The WebSocket at `path`, as `{ socket, head }`. Once `signal` is aborted it is given up for the reason, before it is one and after. */
  upgrade(path, { headers = {}, signal } = {}) {
    return new Promise((resolve, reject) => {
      const asks = this.#dials({
        path,
        headers: { ...this.headers, origin: this.origin, ...headers, connection: "Upgrade", upgrade: "websocket", "sec-websocket-version": "13", "sec-websocket-key": randomBytes(16).toString("base64") },
      });
      // Whichever there is by then: the request, or the socket it became.
      let open = asks;
      signal?.addEventListener("abort", () => open.destroy(signal.reason), { once: true });
      asks.on("error", reject);
      asks.on("response", (answer) => {
        // Nothing of it is waited for: it may never end.
        answer.destroy();
        reject(new Error(`${path} answered ${answer.statusCode}`));
      });
      asks.on("upgrade", (_, socket, head) => {
        open = socket;
        resolve({ socket, head });
      });
      asks.end();
    });
  }

  /** Posts JSON, and answers the JSON that came back, with the headers beside it. */
  async post(path, value, headers = {}, origin = this.origin) {
    const { status, headers: said, body } = await this.send("POST", path, { origin, body: JSON.stringify(value), headers: { "content-type": "application/json", ...headers } });
    let read;
    try {
      read = JSON.parse(body);
    } catch {
      throw new Refused(path, status);
    }
    if (status !== 200) throw new Refused(path, status, read);
    return { read, headers: said };
  }

  /** Goes through one of the home's doors: asks what to sign, signs it and brings what is `beside` it. */
  async #door(path, account, beside = {}) {
    const { read } = await this.post(path, {});
    const { headers } = await this.post(path, { signed: passkeySigns(account, read.request), ...beside });
    const set = (headers["set-cookie"] ?? []).map((line) => line.split(";")[0].split("="));
    const kept = set.find(([name]) => name === this.cookieName);
    if (!kept) throw new Error(`${path} let ${account.identifier} in and set no session cookie`);
    return new Session(this, kept[1], account);
  }

  signIn(account) {
    return this.#door("/auth/sign-in", account);
  }
  /** Sets the home up by the token of its operator's setup link. */
  setUp(account, token) {
    return this.#door("/auth/setup", account, { token });
  }
  /** Comes in by an invitation's code. */
  join(account, code) {
    return this.#door("/auth/invite", account, { code });
  }
  /** The session a cookie this home set is of, which nobody here opened. */
  session(cookie, account) {
    return new Session(this, cookie, account);
  }
}

/** Someone signed in, by the cookie their home set. */
export class Session {
  constructor(home, cookie, account) {
    [this.home, this.cookie, this.account] = [home, cookie, account];
  }

  get headers() {
    return { cookie: `${this.home.cookieName}=${this.cookie}` };
  }

  /** Calls an operation, and answers what it did. */
  async call(op, args, { idem = randomUUID(), confirmation } = {}) {
    const beside = { "idempotency-key": idem, ...(confirmation ? { "cyfr-confirmation": confirmation } : {}) };
    const { read } = await this.home.post(`/api/v2/call/${op}`, args, { ...this.headers, ...beside });
    return read;
  }

  /**
   * Calls an operation its person signs for: the home raises a card and does
   * nothing, the card's own request is signed with their passkey, and the very
   * same call is made again, naming the card.
   */
  async confirmed(op, args) {
    const idem = randomUUID();
    let card;
    try {
      return await this.call(op, args, { idem });
    } catch (why) {
      card = why instanceof Refused && why.rejection.class === "confirmation_required" ? why.rejection.card : undefined;
      if (!card) throw why;
    }
    await this.signs(card);
    return this.call(op, args, { idem, confirmation: card });
  }

  /** Signs the card `card` as it stands now. `alters` may change the signature, for a proof that a wrong one is refused. */
  async signs(card, alters = (signed) => signed) {
    const { revision, signing } = await this.card(card);
    if (!signing) throw new Error(`the card ${card} has nothing to sign`);
    const signed = alters(passkeySigns(this.account, signing));
    return this.call("system.settle", { card, revision, verdict: "sign", signed });
  }

  /** The card `card`, as the stream the System Layer reads has it. */
  card(card) {
    return this.first("system.cards", {}, (item) => (item.card === card ? item : undefined));
  }

  /** Stores a credential: `fields` sealed to the teller's own key, bound to all that is said beside it. A bundle and a secret that signs are given no `destination`: neither is sent anywhere. One that is sent goes in the `authorization` header, unless `placement` says where else, and a client's secret in no request a home asks for. */
  async stores({ name, kind = "api_key", fields, destination, placement = "authorization: Bearer {}", disclosable = false, provider }) {
    const { intake } = await this.call("vault.intake", {});
    const entry = `ent_${uuidv7()}`;
    const goes = destination && kind !== "oauth_client";
    const bound = { entry, revision: 1, kind, ...(destination ? { destination } : {}), ...(goes ? { placement } : {}), disclosable };
    const nowhere = { hosts: [], scheme: "https", port: 443, methods: [], paths: [] };
    const binding = { home: intake.home, athanor: intake.athanor, destination: nowhere, ...bound };
    const secret = await sealed(intake, canonical(binding), canonical(fields));
    const { stored } = await this.confirmed("vault.put", { ...bound, name, ...(provider ? { provider } : {}), sealed: secret });
    return stored;
  }

  /** Adds one of its person's crew, who thinks with CYFR's own OpenAI reagent unless `brain` says what else. The first one added is their Aqua. */
  async adds({ name = "first", title = "First", text, brain = { model: { model: "gpt-5.2", reagent: "r:local.openai" } } } = {}) {
    const { set } = await this.call("crew.set", { name, seen: 0, title, text, brain });
    return set;
  }

  /** The first thing `finds` answers of the items of a stream, read over a socket of its own. */
  async first(stream, args, finds) {
    const sync = await this.sync();
    try {
      return await sync.sub(stream, args).until(finds);
    } finally {
      sync.close();
    }
  }

  /** A socket of this session's to its home, as a kernel has one, open until it is closed. `resume` names the opening it was at before. */
  sync({ resume } = {}) {
    return Sync.open(this.home, this.headers, resume);
  }
}

function uuidv7() {
  const bytes = randomBytes(16);
  bytes.writeUIntBE(Date.now(), 0, 6);
  bytes[6] = 0x70 | (bytes[6] & 0x0f);
  bytes[8] = 0x80 | (bytes[8] & 0x3f);
  return bytes.toString("hex").replace(/^(.{8})(.{4})(.{4})(.{4})(.{12})$/, "$1-$2-$3-$4-$5");
}

/** `document` sealed to the intake key `intake` names and bound to `aad`, by what the kernel seals with. */
export async function sealed(intake, aad, document, ephemeral) {
  // A run that stores nothing needs none of the kernel's source.
  const { seal } = await import("../../web/prism/kernel/src/hpke.ts");
  const bytes = (text) => new TextEncoder().encode(text);
  const { enc, ciphertext } = await seal(new Uint8Array(Buffer.from(intake.public_key, "base64url")), bytes(`cyfr-teller/v1/intake${intake.kid}`), bytes(aad), bytes(document), ephemeral);
  return { kid: intake.kid, enc: b64(enc), ciphertext: b64(ciphertext) };
}

// ── /sync ──────────────────────────────────────────────────────────────────

/** The items a stream is asked for ahead, unless its reader says how many: the most there may be (contracts/vectors/sync_wire.json). */
const CREDIT = 1024;
/** The streams of the first lane, which take no credit. */
const FIRST_LANE = ["system.cards"];

/** How long a stream or a socket may be open still once the right it stands on is gone (architecture/ARCHITECTURE.md §6.5). */
export const ENDS_WITHIN_MS = 5_000;

/** What `ending`, a stream's `ended` or a socket's `over`, comes to, where that is in time from now on: whoever calls was just told that the right it stands on is gone. */
export function endsInTime(ending) {
  let timer;
  const late = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error(`it was open ${ENDS_WITHIN_MS} ms after its right was gone`)), ENDS_WITHIN_MS);
  });
  return Promise.race([ending, late]).finally(() => clearTimeout(timer));
}

/**
 * One stream as it was heard, from its first item on. Nothing here sleeps and
 * looks again: whoever waits is told by the item, the end or the socket that
 * settles it.
 *
 * That something did *not* come is only known by what came after it: the home
 * says the items of one stream in their order, and an answer to a call may
 * overtake them. So a proof has something happen that the stream is sure to
 * tell of, and looks at what came `before` it.
 */
export class Stream {
  /** Every item heard, `{ seq, data }`. */
  items = [];
  /** What the home said of it after it had ended it, which is nothing where the home keeps its word. */
  late = [];
  /** Why it ended, once it has: the home's reason, or `closed` with its socket or by its reader. */
  ended;
  #ends;
  #why;
  #waits = new Set();
  #ahead;
  #says;

  /** `ahead` is how many items are to be on their way, which are asked for anew as they come; `says` says a frame of this stream's. */
  constructor(name, { ahead, within, says }) {
    [this.name, this.within, this.#ahead, this.#says] = [name, within, ahead, says];
    this.ended = new Promise((resolve) => (this.#ends = resolve));
  }

  /** How many were heard: what comes from here on is `{ from }` this. */
  get here() {
    return this.items.length;
  }

  /** What `finds(data, seq)` first answers that is not undefined, of the items from the `from`th on: those that were heard, and then those that come. */
  async until(finds, options) {
    return (await this.#found(finds, options)).found;
  }

  /** The items from the `from`th on that came before the first one `finds` answers something for. */
  async before(finds, { from = 0, ...options } = {}) {
    const { at } = await this.#found(finds, { from, ...options });
    return this.items.slice(from, at);
  }

  /** Has the home send `n` more. A stream that was asked for with `credit` alone has what it is given here and no more. */
  credit(n) {
    this.#says({ t: "credit", n });
  }

  /** Reads it no more. */
  unsub() {
    if (this.#why) return;
    this.#says({ t: "unsub" });
    this.over("closed");
  }

  /** An item of it, as its socket heard it. */
  hears({ seq, data }) {
    if (this.#why) return void this.late.push({ seq, data });
    const at = this.items.push({ seq, data }) - 1;
    for (const wait of [...this.#waits]) wait(at);
    // By half at a time, as a kernel does, unless whoever waited for this one reads no more.
    if (!this.#why && this.#ahead && (at + 1) % (this.#ahead / 2) === 0) this.credit(this.#ahead / 2);
  }

  /** It has ended, for `reason`: whoever waits is told `why`. */
  over(reason, why = new Error(`the stream ${this.name} ended: ${reason}`)) {
    if (this.#why) return;
    this.#why = why;
    this.#ends(reason);
    for (const wait of [...this.#waits]) wait();
  }

  #found(finds, { from = 0, within = this.within } = {}) {
    return new Promise((resolve, reject) => {
      const settles = (how, value) => {
        clearTimeout(late);
        this.#waits.delete(looks);
        how(value);
        return true;
      };
      // At an item, or with none once there are no more to come.
      const looks = (at) => {
        if (at === undefined) return settles(reject, this.#why);
        if (at < from) return false;
        try {
          const found = finds(this.items[at].data, this.items[at].seq);
          return found !== undefined && settles(resolve, { found, at });
        } catch (why) {
          return settles(reject, why);
        }
      };
      const late = setTimeout(() => settles(reject, new Error(`${this.name} did not say it within ${within} ms`)), within);
      this.#waits.add(looks);
      for (let at = from; at < this.items.length; at++) if (looks(at)) return;
      if (this.#why) looks();
    });
  }
}

/**
 * The home's one socket, for as long as a proof needs it: any number of streams
 * and calls over it, each frame answered as it comes. It hears of its own end
 * and of nobody's silence: it is not opened again, which a proof that wants it
 * does itself, with `resume` and each stream's last `seq` as its cursor.
 */
export class Sync {
  /** The home's first word: its activation, the session and when that ends. */
  ready;
  /** How it ended, once it has: `{ revoked, code, why }`, each where there is one. */
  over;
  #socket;
  #home;
  #next = 1;
  #streams = new Map();
  #calls = new Map();
  #ended;

  /** Dials, says hello and waits for the home's first word, all within the time one thing has. */
  static async open(home, headers, resume) {
    const giving = new AbortController();
    const late = setTimeout(() => giving.abort(new Error(`/sync did not say it within ${home.within} ms`)), home.within);
    let socket;
    try {
      const { socket: upgraded, head } = await home.upgrade("/sync", { headers, signal: giving.signal });
      socket = new Socket(upgraded, head);
      socket.say({ t: "hello", v: 1, ...(resume ? { resume } : {}) });
      const frames = socket[Symbol.asyncIterator]();
      for (;;) {
        const { done, value: frame } = await frames.next();
        if (done) throw new Error("the home closed its socket before it was ready");
        if (frame.t === "revoke") throw new Error(`the session is over: ${frame.reason}`);
        if (frame.t === "ping") socket.say({ t: "pong" });
        if (frame.t !== "ready") continue;
        if (!frame.session_id) throw new Error("the home knows no session here");
        return new Sync(home, socket, frames, frame);
      }
    } catch (why) {
      socket?.close();
      throw giving.signal.aborted ? giving.signal.reason : why;
    } finally {
      clearTimeout(late);
    }
  }

  constructor(home, socket, frames, { t, ...ready }) {
    [this.#home, this.#socket, this.ready] = [home, socket, ready];
    this.over = this.#reads(frames);
  }

  /** Reads `stream`, from after `cursor` where there is one. With `credit` the home sends that many and waits for more to be given; without, as many as come. */
  sub(stream, args = {}, { cursor, credit } = {}) {
    const id = this.#next++;
    const ahead = credit === undefined && !FIRST_LANE.includes(stream) ? CREDIT : undefined;
    const says = (frame) => {
      // What crosses its reader's last word on the way is nobody's to hear. One the home ends is listened to still.
      if (frame.t === "unsub") this.#streams.delete(id);
      this.#socket.say({ ...frame, id });
    };
    const read = new Stream(stream, { ahead, within: this.#home.within, says });
    if (this.#ended) {
      read.over("closed", this.#ended);
      return read;
    }
    this.#streams.set(id, read);
    const asked = { cursor, credit: credit ?? ahead };
    this.#socket.say({ t: "sub", id, stream, args, ...Object.fromEntries(Object.entries(asked).filter(([, said]) => said !== undefined)) });
    return read;
  }

  /** Calls an operation over the socket, as `Session.call` does at the home's door. One the socket ended under may or may not have been done. */
  call(op, args, { idem = randomUUID(), confirmation } = {}) {
    return new Promise((resolve, reject) => {
      if (this.#ended) return reject(this.#ended);
      const id = this.#next++;
      const settles = (how, value) => {
        clearTimeout(late);
        this.#calls.delete(id);
        how(value);
      };
      const late = setTimeout(() => settles(reject, new Error(`${op}: no answer within ${this.#home.within} ms`)), this.#home.within);
      this.#calls.set(id, { op, resolve: (ok) => settles(resolve, ok), reject: (why) => settles(reject, why) });
      this.#socket.say({ t: "call", id, op, args, idem, ...(confirmation ? { confirmation } : {}) });
    });
  }

  close() {
    this.#socket.close();
  }

  async #reads(frames) {
    let [revoked, why] = [];
    try {
      for (;;) {
        const { done, value: frame } = await frames.next();
        if (done) break;
        if (frame.t === "revoke") revoked = frame.reason;
        else this.#hears(frame);
      }
    } catch (broke) {
      why = broke;
    }
    this.#ended = new Error(revoked ? `the session is over: ${revoked}` : "the home closed its socket");
    for (const stream of this.#streams.values()) stream.over("closed", this.#ended);
    for (const { reject } of [...this.#calls.values()]) reject(this.#ended);
    this.#socket.close();
    return { revoked, code: this.#socket.code, why };
  }

  #hears(frame) {
    const stream = this.#streams.get(frame.id);
    switch (frame.t) {
      case "ping":
        return this.#socket.say({ t: "pong" });
      case "ev":
        return stream?.hears(frame);
      case "end":
        return stream?.over(frame.reason);
      case "ret": {
        const call = this.#calls.get(frame.id);
        return "refusal" in frame ? call?.reject(new Refused(call.op, "refused", frame.refusal)) : call?.resolve(frame.ok);
      }
    }
  }
}

/**
 * One WebSocket (RFC 6455) as JSON frames. Node's own client says no other Host
 * than the address it dials, and a home answers to its names.
 */
class Socket {
  /** What the home closed it with, where it did. */
  code;
  #socket;
  #held;

  constructor(socket, first) {
    [this.#socket, this.#held] = [socket, first];
  }

  #write(kind, payload) {
    const mask = randomBytes(4);
    const length = payload.length < 126 ? Buffer.from([0x80 | payload.length]) : payload.length < 65_536 ? Buffer.from([0x80 | 126, payload.length >> 8, payload.length & 255]) : Buffer.alloc(9, 0x80 | 127);
    if (length.length === 9) length.writeBigUInt64BE(BigInt(payload.length), 1);
    // One that is gone takes nothing, and its end is told where it is read.
    if (this.#socket.destroyed) return;
    this.#socket.write(Buffer.concat([Buffer.from([0x80 | kind]), length, mask, payload.map((byte, at) => byte ^ mask[at % 4])]));
  }

  /** Says one frame. */
  say(frame) {
    this.#write(1, Buffer.from(JSON.stringify(frame)));
  }

  /** The next WebSocket frame that is whole, taken out of what is held. */
  #next() {
    const held = this.#held;
    if (held.length < 2) return undefined;
    let [length, from] = [held[1] & 0x7f, 2];
    if (length === 126) [length, from] = held.length < 4 ? [Infinity, 4] : [held.readUInt16BE(2), 4];
    else if (length === 127) [length, from] = held.length < 10 ? [Infinity, 10] : [Number(held.readBigUInt64BE(2)), 10];
    if (held.length < from + length) return undefined;
    this.#held = held.subarray(from + length);
    return { last: (held[0] & 0x80) !== 0, kind: held[0] & 0x0f, payload: held.subarray(from, from + length) };
  }

  async *[Symbol.asyncIterator]() {
    let text = [];
    const reads = this.#socket[Symbol.asyncIterator]();
    for (;;) {
      for (let frame = this.#next(); frame; frame = this.#next()) {
        if (frame.kind === 8) {
          this.code = frame.payload.length < 2 ? undefined : frame.payload.readUInt16BE(0);
          return;
        }
        if (frame.kind === 9) this.#write(10, frame.payload);
        if (frame.kind > 1) continue;
        text.push(frame.payload);
        if (!frame.last) continue;
        yield JSON.parse(Buffer.concat(text));
        text = [];
      }
      const { done, value } = await reads.next();
      if (done) return;
      this.#held = Buffer.concat([this.#held, value]);
    }
  }

  close() {
    this.#socket.destroy();
  }
}
