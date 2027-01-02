// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// tests/lib/home.mjs against the vectors the home and its teller are held to,
// with no home there: node --test tests/lib/home-test.mjs

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash, createPublicKey, verify, webcrypto } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { createServer as createFront } from "node:https";
import { createServer as listener } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

import { channel, newDevice, readCard } from "../browser/device.mjs";
import { ENDS_WITHIN_MS, Home, Refused, canonical, endsInTime, passkeySigns, sealed, virtualCredential } from "./home.mjs";

const vectors = (path) => JSON.parse(readFileSync(new URL(`../../${path}`, import.meta.url), "utf8"));
const wire = vectors("contracts/vectors/directory_wire.json");
const passkey = wire.keys["alice-passkey"];
const sha256 = (bytes) => createHash("sha256").update(bytes).digest();
const account = {
  identifier: `per_${sha256(wire.entries["genesis-alice"]).toString("hex")}`,
  directory: "https://dir.test",
  passkey: { private: passkey.private, public: passkey.public, credential_id: passkey.credential_id },
};

test("what is signed is what an account's page signs, by its passkey and at its own origin", () => {
  const document = canonical({ return: "https://home.test/login", challenge: "c2l4dGVlbiBieXRlcw", purpose: "sign_in" });
  const answer = JSON.parse(Buffer.from(passkeySigns(account, Buffer.from(document).toString("base64url")), "base64url"));
  assert.deepEqual(Object.keys(answer), ["authenticator_data", "challenge", "client_data", "credential_id", "identifier", "signature"]);
  assert.equal(answer.challenge, "c2l4dGVlbiBieXRlcw");
  const [client, data] = [answer.client_data, answer.authenticator_data].map((it) => Buffer.from(it, "base64url"));
  assert.deepEqual(JSON.parse(client), { type: "webauthn.get", challenge: sha256(document).toString("base64url"), origin: "https://dir.test", crossOrigin: false });
  assert.deepEqual(data.subarray(0, 32), sha256("dir.test"));
  const point = Buffer.from(passkey.public, "base64url");
  const jwk = { kty: "EC", crv: "P-256", x: point.subarray(1, 33).toString("base64url"), y: point.subarray(33).toString("base64url") };
  const key = createPublicKey({ key: jwk, format: "jwk" });
  assert.ok(verify("sha256", Buffer.concat([data, sha256(client)]), key, Buffer.from(answer.signature, "base64url")));
  assert.throws(() => passkeySigns(account, Buffer.from("{}").toString("base64url")), /no request/);
  assert.equal(virtualCredential(account).userHandle, sha256(wire.entries["genesis-alice"]).toString("base64"));
});

test("a secret is sealed byte for byte as the teller's vectors have it", async () => {
  const { intake, cases } = vectors("contracts/vectors/teller_intake.json");
  assert.ok(cases.length > 0);
  for (const { why, binding, aad, document, ephemeral, sealed: vector } of cases) {
    const point = Buffer.from(vector.enc, "base64url");
    const [x, y] = [point.subarray(1, 33), point.subarray(33)].map((it) => it.toString("base64url"));
    const [open, curve] = [{ kty: "EC", crv: "P-256", x, y }, { name: "ECDH", namedCurve: "P-256" }];
    const privateKey = await webcrypto.subtle.importKey("jwk", { ...open, d: ephemeral.private_key }, curve, false, ["deriveBits"]);
    const publicKey = await webcrypto.subtle.importKey("jwk", open, curve, true, []);
    assert.equal(canonical(binding), aad, why);
    assert.deepEqual(await sealed(intake, canonical(binding), document, { privateKey, publicKey }), vector, why);
  }
});

test("the text of a value is its canonical form", () => {
  assert.equal(canonical({ b: [1, { d: null, c: "é\n" }], a: true }), '{"a":true,"b":[1,{"c":"é\\n","d":null}]}');
});

test("a home is asked by its own name, and a refusal is told as it was written", async () => {
  const heard = [];
  const server = createServer((asked, answer) => {
    heard.push({ host: asked.headers.host, origin: asked.headers.origin, proto: asked.headers["x-forwarded-proto"] });
    answer.writeHead(403, { "content-type": "application/json" }).end('{"class":"forbidden","reason":"not_admitted"}');
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  try {
    const { port } = server.address();
    for (const origin of ["https://cyfr.test", `http://localhost:${port}`]) {
      const refused = await new Home({ origin, port }).signIn(account).catch((why) => why);
      assert.ok(refused instanceof Refused);
      assert.deepEqual([refused.status, refused.rejection.reason], [403, "not_admitted"]);
    }
    assert.deepEqual(heard, [
      { host: "cyfr.test", origin: "https://cyfr.test", proto: "https" },
      { host: `localhost:${port}`, origin: `http://localhost:${port}`, proto: undefined },
    ]);
  } finally {
    server.close();
  }
});

/** The port of a listener that does `meets` with each socket, and is gone with all of them however the test `t` ends. */
async function stalling(t, meets) {
  const sockets = new Set();
  const stalls = listener((socket) => {
    sockets.add(socket);
    meets(socket.on("error", () => {}));
  });
  t.after(() => {
    stalls.close();
    for (const socket of sockets) socket.destroy();
  });
  await new Promise((resolve) => stalls.listen(0, "127.0.0.1", resolve));
  return stalls.address().port;
}
const somebody = (port) => new Home({ origin: `http://localhost:${port}`, port, within: 200 }).session("cookie", account);

test("a home that never upgrades, or upgrades and says nothing, is given up in time", async (t) => {
  const upgraded = "HTTP/1.1 101 Switching Protocols\r\nupgrade: websocket\r\nconnection: Upgrade\r\n\r\n";
  for (const [how, answers] of [["accepts and says nothing", ""], ["upgrades and says nothing", upgraded]]) {
    const port = await stalling(t, (socket) => socket.once("data", () => answers && socket.write(answers)));
    const began = performance.now();
    await assert.rejects(somebody(port).first("system.cards", {}, () => undefined), /did not say it within 200 ms/, how);
    const took = performance.now() - began;
    assert.ok(took >= 190 && took < 5_000, `${how}: given up after ${took} ms`);
  }
});

test("a home that begins to refuse a socket and never ends is let go of at once", async (t) => {
  const partial = "HTTP/1.1 503 Service Unavailable\r\ncontent-length: 100\r\n\r\nnot all of it";
  let closed;
  const port = await stalling(t, (socket) => {
    closed = new Promise((resolve) => socket.once("close", () => resolve("closed")));
    socket.once("data", () => socket.write(partial));
  });
  await assert.rejects(somebody(port).first("system.cards", {}, () => undefined), /\/sync answered 503/);
  const kept = new Promise((resolve) => setTimeout(resolve, 1_000, "still open").unref());
  assert.equal(await Promise.race([closed, kept]), "closed");
});

test("a home behind a front is asked at the front, by its own name and under the authority that vouches for it", async (t) => {
  const folder = mkdtempSync(join(tmpdir(), `${process.env.PROOF_RUN_PREFIX ?? ""}cyfr-home-front-`));
  t.after(() => rmSync(folder, { recursive: true, force: true }));
  const [key, cert] = [join(folder, "key.pem"), join(folder, "cert.pem")];
  execFileSync("openssl", ["req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes", "-days", "1", "-subj", "/CN=cyfr.test", "-addext", "subjectAltName=DNS:cyfr.test", "-keyout", key, "-out", cert], { stdio: "ignore" });
  const heard = [];
  const front = createFront({ key: readFileSync(key), cert: readFileSync(cert) }, ({ headers, socket }, answer) => {
    heard.push([socket.servername, headers.host, headers["x-forwarded-proto"], headers["x-proof"]]);
    answer.writeHead(200, { "content-type": "application/json" }).end("{}");
  });
  await new Promise((resolve) => front.listen(0, "127.0.0.1", resolve));
  t.after(() => (front.closeAllConnections(), front.close()));
  const at = `https://127.0.0.1:${front.address().port}`;
  const authority = readFileSync(cert, "utf8");
  await new Home({ origin: "https://cyfr.test", at, authority, headers: { "x-proof": "yes" } }).post("/x", {});
  // A front says what it passes on by itself, and nothing is said for it.
  assert.deepEqual(heard, [["cyfr.test", "cyfr.test", undefined, "yes"]]);
  await assert.rejects(new Home({ origin: "https://cyfr.test", at }).post("/x", {}), { code: "DEPTH_ZERO_SELF_SIGNED_CERT" });
  await assert.rejects(new Home({ origin: "https://other.test", at, authority }).post("/x", {}), { code: "ERR_TLS_CERT_ALTNAME_INVALID" });
  assert.throws(() => new Home({ origin: "https://cyfr.test", at: "ftp://127.0.0.1" }), /is not asked at/);
});

test("a listener elsewhere is asked where it is, with what a proof has said of the request", () => {
  const home = new Home({ origin: "https://cyfr.test", at: "http://[::1]:4000", headers: { "x-forwarded-for": "203.0.113.7", "x-forwarded-proto": null } });
  assert.deepEqual([home.port, home.headers, home.cookieName], [4000, { host: "cyfr.test", "x-forwarded-for": "203.0.113.7" }, "__Host-cyfr_session"]);
  assert.equal(new Home({ origin: "http://localhost:4000", port: 4000 }).cookieName, "cyfr_session");
});

/** One frame of a server's, as text or a close with its code. */
const framed = (kind, payload) => Buffer.concat([Buffer.from([0x80 | kind]), payload.length < 126 ? Buffer.from([payload.length]) : Buffer.from([126, payload.length >> 8, payload.length & 255]), payload]);
const READY = { t: "ready", activation: "act_1", session_id: "ses_1", session_expires: 1, app: "" };

/** A home's /sync that is `ready` at a hello and does as the test says: what it heard, and what it says. */
async function opened(t) {
  const heard = [];
  let to;
  const said = [];
  const port = await stalling(t, (socket) => {
    to = socket;
    let held = Buffer.alloc(0);
    socket.once("data", () => {
      socket.write("HTTP/1.1 101 Switching Protocols\r\nupgrade: websocket\r\nconnection: Upgrade\r\n\r\n");
      socket.on("data", (chunk) => {
        held = Buffer.concat([held, chunk]);
        while (held.length >= 6) {
          const long = (held[1] & 0x7f) === 126;
          const [length, from] = [long ? held.readUInt16BE(2) : held[1] & 0x7f, long ? 4 : 2];
          if (held.length < from + 4 + length) return;
          const mask = held.subarray(from, from + 4);
          const frame = JSON.parse(Buffer.from(held.subarray(from + 4, from + 4 + length).map((byte, at) => byte ^ mask[at % 4])));
          held = held.subarray(from + 4 + length);
          heard.push(frame);
          said.splice(0).forEach((wakes) => wakes());
          if (frame.t === "hello") says(READY);
        }
      });
    });
  });
  const says = (...frames) => to.write(Buffer.concat(frames.map((frame) => framed(1, Buffer.from(JSON.stringify(frame))))));
  const hears = async (kind, nth = 1) => {
    for (;;) {
      const found = heard.filter(({ t }) => t === kind);
      if (found.length >= nth) return found[nth - 1];
      await new Promise((resolve) => said.push(resolve));
    }
  };
  const sync = await somebody(port).sync({ resume: "act_0" });
  t.after(() => sync.close());
  const item = (id, seq, data) => ({ t: "ev", id, seq, data });
  const breaks = () => to.write(framed(1, Buffer.from("{")));
  return { sync, heard, says, hears, item, breaks, closes: (code) => to.end(framed(8, Buffer.from([code >> 8, code & 255]))) };
}

test("one socket carries every stream and call of a proof, and each hears its own", async (t) => {
  const { sync, heard, says, hears, item } = await opened(t);
  assert.deepEqual([heard[0], sync.ready.activation], [{ t: "hello", v: 1, resume: "act_0" }, "act_1"]);
  const cards = sync.sub("system.cards");
  const events = sync.sub("thread.events", { thread: "thr_1" }, { cursor: 7 });
  assert.deepEqual([await hears("sub", 1), await hears("sub", 2)], [{ t: "sub", id: 1, stream: "system.cards", args: {} }, { t: "sub", id: 2, stream: "thread.events", args: { thread: "thr_1" }, cursor: 7, credit: 1024 }]);

  const waits = events.until(({ n }) => (n === 3 ? "three" : undefined));
  says({ t: "ping" }, item(2, 8, { n: 1 }), item(1, 1, { card: "a" }), item(2, 9, { n: 2 }), item(2, 10, { n: 3 }));
  assert.equal(await waits, "three");
  await hears("pong");
  assert.deepEqual([cards.items, events.items.map(({ seq }) => seq)], [[{ seq: 1, data: { card: "a" } }], [8, 9, 10]]);
  // What was heard is found again, and what came before it; from here on, only what comes.
  assert.equal(await events.until((_, seq) => (seq === 9 ? seq : undefined)), 9);
  assert.deepEqual((await events.before(({ n }) => n === 3 || undefined, { from: 1 })).map(({ data }) => data.n), [2]);
  const { here } = events;
  const next = events.until(({ n }) => n, { from: here });
  says(item(2, 11, { n: 4 }));
  assert.equal(await next, 4);

  const [done, refused] = [sync.call("note.add", { body: "x" }, { idem: "k1" }), sync.call("system.settle", {}, { idem: "k2", confirmation: "card_1" })];
  assert.deepEqual(await hears("call", 2), { t: "call", id: 4, op: "system.settle", args: {}, idem: "k2", confirmation: "card_1" });
  says({ t: "ret", id: 4, refusal: { class: "conflict", reason: "card_settled" } }, { t: "ret", id: 3, ok: { added: {} } });
  assert.deepEqual(await done, { added: {} });
  await assert.rejects(refused, (why) => why instanceof Refused && why.rejection.reason === "card_settled");

  says({ t: "end", id: 2, reason: "revoked" });
  assert.equal(await events.ended, "revoked");
  await assert.rejects(events.until(() => undefined), /the stream thread\.events ended: revoked/);
  cards.unsub();
  assert.deepEqual([await hears("unsub"), await cards.ended], [{ t: "unsub", id: 1 }, "closed"]);
});

test("what is said of a stream after its end is kept as that, unless its reader ended it", async (t) => {
  const { sync, says, hears, item } = await opened(t);
  const [ended, left, beside] = [sync.sub("a.b"), sync.sub("c.d"), sync.sub("e.f")];
  left.unsub();
  await hears("unsub");
  says(item(1, 1, "before"), { t: "end", id: 1, reason: "revoked" }, item(1, 2, "after"), item(2, 1, "crossed"), item(3, 1, "beside"));
  await beside.until((data) => data);
  const heard = ({ items, late }) => [items, late].map((all) => all.map(({ data }) => data));
  assert.deepEqual([await ended.ended, await left.ended], ["revoked", "closed"]);
  assert.deepEqual([ended, left, beside].map(heard), [[["before"], ["after"]], [[], []], [["beside"], []]]);
});

test("a stream is asked for more as it is read, and one that is given credit has that and no more", async (t) => {
  const { sync, heard, says, hears, item } = await opened(t);
  const [read, held] = [sync.sub("a.b"), sync.sub("c.d", {}, { credit: 2 })];
  assert.equal((await hears("sub", 2)).credit, 2);
  says(item(2, 1, 1), item(2, 2, 2), ...Array.from({ length: 512 }, (_, at) => item(1, at, at)));
  assert.deepEqual(await hears("credit"), { t: "credit", id: 1, n: 512 });
  assert.deepEqual([read.here, held.here], [512, 2]);
  held.credit(1);
  assert.deepEqual(await hears("credit", 2), { t: "credit", id: 2, n: 1 });
  // Whoever is told of the item that would have had more sent may read no more by then.
  const last = read.until((_, seq) => (seq === 1023 ? read.unsub() : undefined));
  says(...Array.from({ length: 512 }, (_, at) => item(1, at + 512, at)));
  await assert.rejects(last, /ended: closed/);
  await hears("unsub");
  held.credit(1);
  await hears("credit", 3);
  assert.deepEqual(heard.filter(({ t }) => t === "credit").map(({ id }) => id), [1, 2, 2]);
});

test("what a device asked over a channel that ends is answered so, and what it asks after", async (t) => {
  const port = await stalling(t, (socket) => {
    socket.once("data", () => {
      socket.write("HTTP/1.1 101 Switching Protocols\r\nupgrade: websocket\r\nconnection: Upgrade\r\n\r\n");
      // It stands at the device's first word, and is closed at the call that follows its capabilities.
      let heard = 0;
      socket.on("data", () => {
        if (++heard === 1) socket.write(framed(1, Buffer.from('{"type":"standing"}')));
        else setTimeout(() => socket.end(framed(8, Buffer.from([4403 >> 8, 4403 & 255]))), 20);
      });
    });
  });
  const home = new Home({ origin: `http://localhost:${port}`, port });
  const ch = channel(newDevice(), { base: home.origin, upgrades: () => home.upgrade("/device/websocket") });
  await ch.opened;
  const told = [await readCard(ch, "cnr_x"), await readCard(ch, "cnr_x")].map(({ error }) => [error.class, error.message]);
  assert.deepEqual(told, Array(2).fill(["closed", "the channel is over: 4403"]));
});

test("what a right that is gone held open ends in time, or is said to have been open still", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  for (const [after, says] of [[ENDS_WITHIN_MS - 1, "revoked"], [ENDS_WITHIN_MS + 1, undefined]]) {
    const ends = endsInTime(new Promise((resolve) => setTimeout(resolve, after, "revoked")));
    const told = says ? ends.then((why) => assert.equal(why, says)) : assert.rejects(ends, /it was open 5000 ms after its right was gone/);
    t.mock.timers.tick(after);
    await told;
  }
});

test("whoever waits is told when the session or the socket is over, and nobody waits after", async (t) => {
  for (const [ends, over, why] of [
    [({ says, closes }) => (says({ t: "revoke", reason: "ended" }), closes(1000)), { revoked: "ended", code: 1000 }, /the session is over: ended/],
    [({ closes }) => closes(1001), { revoked: undefined, code: 1001 }, /the home closed its socket/],
    // What cannot be read is no close of the home's.
    [({ says, breaks }) => (says({ t: "revoke", reason: "ended" }), breaks()), { revoked: "ended", code: undefined, why: "SyntaxError" }, /the session is over: ended/],
  ]) {
    const here = await opened(t);
    const cards = here.sync.sub("system.cards");
    const waits = [cards.until(() => undefined), here.sync.call("note.add", {})].map((it) => assert.rejects(it, why));
    ends(here);
    const { revoked, code, why: broke } = await here.sync.over;
    assert.deepEqual([{ revoked, code, why: broke?.name }, await cards.ended], [{ why: undefined, ...over }, "closed"]);
    await Promise.all(waits);
    await assert.rejects(here.sync.sub("system.cards").until(() => undefined), why);
    await assert.rejects(here.sync.call("note.add", {}), why);
  }
  const { sync } = await opened(t);
  await assert.rejects(sync.sub("system.cards").until(() => undefined, { within: 20 }), /system\.cards did not say it within 20 ms/);
});
