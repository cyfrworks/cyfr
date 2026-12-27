// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// A V2 home as a person reaches it, for a proof that needs no browser for the
// step: the home's own routes, at one of its addresses, and nothing behind
// them. What a person does at one is what the kernel and their account's pages
// do for them (web/prism/kernel, apps/cyfr/assets/account): they sign in with a
// passkey, are kept by the cookie the home sets, call operations by name, and
// sign for a change on the card it raised. A credential is sealed here, to the
// key the home's teller has, before it is sent.
//
//   const home = new Home({ origin, port })
//   const session = await home.signIn(account)        // or setUp, or join
//   await session.call("athanor.get", {})
//   await session.confirmed("vault.put", args)
//
// An account is one accounts.mjs made. A call that
// was not done throws `Refused`, with the refusal as the home wrote it.

import { createHash, createPrivateKey, randomBytes, randomUUID, sign } from "node:crypto";
import { request } from "node:http";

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
 * What an account's sign page sends back for `asked`, the fragment a home sent
 * its browser there with: the passkey's assertion, made at the directory's own
 * origin (`cyfr-identity/v2`; WebAuthn §7.2).
 */
export function passkeySigns(account, asked) {
  const document = Buffer.from(asked, "base64url");
  const { challenge, return: returns } = JSON.parse(document);
  if (!challenge || !returns) throw new Error("what is to be signed is no request of a home's");
  const { passkey, identifier, directory } = account;
  const { origin, hostname } = new URL(directory);
  const clientData = Buffer.from(JSON.stringify({ type: "webauthn.get", challenge: b64(sha256(document)), origin, crossOrigin: false }));
  // The relying party's hash, the user present and verified, and a counter.
  const authenticatorData = Buffer.concat([sha256(hostname), Buffer.from([0x05, 0, 0, 0, 1])]);
  const point = Buffer.from(passkey.public, "base64url");
  const jwk = { kty: "EC", crv: "P-256", d: passkey.private, x: b64(point.subarray(1, 33)), y: b64(point.subarray(33)) };
  const key = createPrivateKey({ key: jwk, format: "jwk" });
  const answer = {
    authenticator_data: b64(authenticatorData),
    challenge,
    client_data: b64(clientData),
    credential_id: passkey.credential_id,
    identifier,
    signature: b64(sign("sha256", Buffer.concat([authenticatorData, sha256(clientData)]), key)),
  };
  return b64(canonical(answer));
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

/** A home at `origin`, whose listener for it is at `port` of this machine. Each thing asked of it has `within` ms to be answered. */
export class Home {
  constructor({ origin, port, within = WITHIN_MS }) {
    this.origin = origin;
    this.port = port;
    this.within = within;
    const { host, protocol } = new URL(origin);
    // What the front before a home says of a request it passes on.
    const front = protocol === "https:" ? { "x-forwarded-proto": "https", "x-forwarded-for": "127.0.0.1" } : {};
    this.headers = { host, ...front };
    this.cookieName = protocol === "https:" ? "__Host-cyfr_session" : "cyfr_session";
  }

  /** One request, and the whole of its answer. Its `origin` is the home's own page's, unless it is null for a machine's. */
  send(method, path, { body, headers = {}, origin = this.origin } = {}) {
    return new Promise((resolve, reject) => {
      const asks = request({ host: "127.0.0.1", port: this.port, method, path, timeout: this.within, headers: { ...this.headers, ...(origin ? { origin } : {}), ...headers } });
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

  /** Stores a credential: `fields` sealed to the teller's own key, bound to all that is said beside it. */
  async stores({ name, kind = "api_key", fields, destination, disclosable = false, provider }) {
    const { intake } = await this.call("vault.intake", {});
    const entry = `ent_${uuidv7()}`;
    const bound = { entry, revision: 1, kind, destination, disclosable };
    const binding = { home: intake.home, athanor: intake.athanor, ...bound };
    const secret = await sealed(intake, canonical(binding), canonical(fields));
    const { stored } = await this.confirmed("vault.put", { ...bound, name, ...(provider ? { provider } : {}), sealed: secret });
    return stored;
  }

  /** The first thing `finds` answers of the items of a stream, read over /sync as the kernel reads it. */
  async first(stream, args, finds) {
    const lane = stream === "system.cards" ? {} : { credit: 1024 };
    const socket = await Socket.open(this.home, this.headers);
    try {
      socket.say({ t: "hello", v: 1 });
      for await (const frame of socket) {
        if (frame.t === "ready") {
          if (!frame.session_id) throw new Error("the home knows no session here");
          socket.say({ t: "sub", id: 1, stream, args, ...lane });
        } else if (frame.t === "ping") socket.say({ t: "pong" });
        else if (frame.t === "revoke") throw new Error(`the session is over: ${frame.reason}`);
        else if (frame.t === "end") throw new Error(`the stream ${stream} ended: ${frame.reason}`);
        else if (frame.t === "ev") {
          const found = finds(frame.data);
          if (found !== undefined) return found;
        }
      }
      throw new Error(`the home closed its socket before ${stream} said it`);
    } finally {
      socket.close();
    }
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

/**
 * The home's one WebSocket (RFC 6455), as JSON frames. Node's own client says
 * no other Host than the address it dials, and a home answers to its names. It
 * has one deadline, from before it dials until it is closed: a home that
 * accepts and never upgrades is given up like one that never says a thing.
 */
class Socket {
  #socket;
  #held;
  #late;

  static open(home, headers) {
    let late;
    const opened = new Promise((resolve, reject) => {
      const asks = request({
        host: "127.0.0.1", port: home.port, path: "/sync",
        headers: { ...home.headers, origin: home.origin, ...headers, connection: "Upgrade", upgrade: "websocket", "sec-websocket-version": "13", "sec-websocket-key": randomBytes(16).toString("base64") },
      });
      // Whichever there is by then: the request, or the socket it became.
      let open = asks;
      late = setTimeout(() => open.destroy(new Error(`/sync did not say it within ${home.within} ms`)), home.within);
      asks.on("error", reject);
      asks.on("response", (answer) => {
        // Nothing of it is waited for: it may never end.
        answer.destroy();
        reject(new Error(`/sync answered ${answer.statusCode}`));
      });
      asks.on("upgrade", (_, socket, first) => {
        open = socket;
        resolve(new Socket(socket, first, late));
      });
      asks.end();
    });
    return opened.catch((why) => {
      clearTimeout(late);
      throw why;
    });
  }

  constructor(socket, first, late) {
    [this.#socket, this.#held, this.#late] = [socket, first, late];
  }

  #write(kind, payload) {
    const mask = randomBytes(4);
    const length = payload.length < 126 ? Buffer.from([0x80 | payload.length]) : Buffer.from([0x80 | 126, payload.length >> 8, payload.length & 255]);
    this.#socket.write(Buffer.concat([Buffer.from([0x80 | kind]), length, mask, payload.map((byte, at) => byte ^ mask[at % 4])]));
  }

  /** Says one frame, which is under 64 KiB. */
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
        if (frame.kind === 8) return;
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
    clearTimeout(this.#late);
    this.#socket.destroy();
  }
}
