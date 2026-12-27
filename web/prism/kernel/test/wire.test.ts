// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The kernel's end of `/sync` against the vectors both ends are held to
// (contracts/vectors/sync_wire.json): what it writes, byte for byte, what
// it reads of a home's frames, and each exchange from its side.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { CREDIT, FRAME_BYTES, SILENCE_MS } from "../src/sync.ts";
import { CATALOG_DIGEST } from "../src/gen/catalog_digest.ts";
import { BUILT, type Json, settle, wired } from "./fakes.ts";

const written: string = readFileSync(new URL("../../../../contracts/vectors/sync_wire.json", import.meta.url), "utf8");
/** The digest the vectors name is of no catalog there is: it stands for the one both ends were built of. */
const vectors: Json = JSON.parse(written.replaceAll(JSON.parse(written).home[0].reads.catalog, CATALOG_DIGEST));
/** A home's first word, as an exchange that shows nothing else has it. */
const FIRST: string = vectors.home[0].frame;
const { activation: ACTIVATION, session_id: SESSION } = JSON.parse(FIRST);

/** A kernel that is played to: `told` is all it read of its home, each thing as the vectors spell what is read. */
function played() {
  const { sync, home, clock, told: hooks } = wired();
  const told: Json[] = [];
  const heard = (text: string) => home.last.heard.message(text);
  /** All it read since it was last asked: what streams and calls were told first, and then what its hooks were. */
  const read = (): Json[] => {
    // That it is told of a ready at all is that the home's catalog was its own.
    for (const { activation, session_id, session_expires, app } of hooks.ready.splice(0)) told.push({ t: "ready", activation, ...BUILT, session_id, session_expires, app });
    for (const reason of hooks.revoked.splice(0)) told.push({ t: "revoke", reason });
    for (const [frame_id, msg] of hooks.frames.splice(0)) told.push({ t: "frame", frame_id, msg: JSON.stringify(msg) });
    return told.splice(0);
  };
  /** The number the kernel gives what it asks next. */
  let next = 1;
  /** Has it give the numbers before `id` to calls that no frame holds, and so are never sent. */
  const from = (id: number) => {
    for (; next < id; next++) void sync.call("none", { none: 0n }, "k");
  };
  const on = (id: number) => ({
    ev: (seq: unknown, data: unknown) => void told.push({ t: "ev", id, seq, data: JSON.stringify(data) }),
    end: (reason: string) => void told.push({ t: "end", id, reason }),
  });
  const calls = (id: number, { op, args, idem, confirmation }: Json) => {
    void sync.call(op, args, idem, confirmation).then((outcome) => {
      const [ok, refusal] = "ok" in outcome ? [JSON.stringify(outcome.ok), null] : [null, outcome.refusal];
      told.push({ t: "ret", id, ok, refusal });
    });
    next++;
  };
  const reads = (id: number, { stream, args, credit, cursor }: Json) => {
    if (sync.sub(stream, args, on(id), credit, cursor) !== undefined) next++;
  };
  /** Does what has a kernel write `frame`, and gives back what it wrote. */
  const writes = (text: string): string[] => {
    const frame: Json = JSON.parse(text);
    const before = home.last.texts.length;
    switch (frame.t) {
      case "hello":
        home.last.heard.open();
        break;
      case "sub":
        reads(next, frame);
        break;
      case "unsub":
        sync.unsub(frame.id);
        break;
      case "credit":
        sync.credit(frame.id, frame.n);
        break;
      case "call":
        calls(next, frame);
        break;
      case "frame":
        sync.frame(frame.frame_id, frame.msg);
        break;
      case "pong":
        heard('{"t":"ping"}');
        break;
    }
    return home.last.texts.slice(before);
  };
  /** Greets it, as a socket is that says nothing of its own first. */
  const greeted = () => {
    sync.start();
    home.last.heard.open();
    heard(FIRST);
    read();
  };
  return { sync, home, clock, hooks, heard, read, from, reads, calls, writes, greeted };
}

/** What the vectors say is read of `frame`, with its kind. */
const reading = ({ frame, reads }: Json): Json => ({ t: JSON.parse(frame).t, ...reads });

test("the kernel counts on the bounds the wire has", () => {
  const { frame_bytes, credit, silence_ms } = vectors.limits;
  assert.deepEqual([FRAME_BYTES, CREDIT, SILENCE_MS], [frame_bytes, credit, silence_ms]);
});

test("the kernel writes each of its frames to the byte", () => {
  const kinds = new Set<string>();
  // A cursor the application hands back is its digits, and the kernel writes it as it is.
  const digits = vectors.kernel_read.filter(({ frame }: Json) => /"cursor":"/.test(frame));
  assert.equal(digits.length, 1);
  for (const { why, frame } of [...vectors.kernel, ...digits]) {
    const { t, id, resume }: Json = JSON.parse(frame);
    const kernel = played();
    kinds.add(t);
    if (t !== "hello") kernel.greeted();
    else {
      // One that was here before is one whose socket was lost.
      kernel.sync.start();
      if (resume) {
        kernel.home.last.heard.open();
        kernel.heard(FIRST.replace(ACTIVATION, resume));
        kernel.home.last.heard.close();
        kernel.clock.advance(250);
      }
    }
    // What is said of a stream is said of one that is read.
    if (id !== undefined) kernel.from(id);
    if (t === "unsub" || t === "credit") kernel.reads(id, { stream: "thread.events", args: {}, credit: 0 });
    assert.deepEqual(kernel.writes(frame), [frame], why);
    if (id !== undefined) kernel.sync.stop("done");
  }
  assert.deepEqual([...kinds].sort(), [...vectors.frames.kernel].sort());
});

/** A kernel that waits for what `frame` numbers: a stream or a call. */
function waiting(frame: Json) {
  const kernel = played();
  if (frame.t === "ready") {
    kernel.sync.start();
    kernel.home.last.heard.open();
    return kernel;
  }
  kernel.greeted();
  if (typeof frame.id === "number") kernel.from(frame.id);
  if (frame.t === "ev" || frame.t === "end") kernel.reads(frame.id, { stream: "thread.events", args: {}, credit: 1 });
  if (frame.t === "ret") kernel.calls(frame.id, { op: "message.send", args: {}, idem: "k1" });
  return kernel;
}

test("the kernel reads each of a home's frames as what it says, and every kind and reason there is", async () => {
  const [kinds, ends, revokes] = [new Set<string>(), new Set<string>(), new Set<string>()];
  for (const { why, frame, reads } of vectors.home) {
    const said: Json = JSON.parse(frame);
    const kernel = waiting(said);
    kernel.heard(frame);
    await settle();
    kinds.add(said.t);
    if (said.t === "end") ends.add(said.reason);
    if (said.t === "revoke") revokes.add(said.reason);
    const { closed } = kernel.home.last;
    if (said.t === "ping") {
      // It is answered, and nobody is told.
      assert.deepEqual([kernel.read(), kernel.home.last.texts.at(-1)], [[], '{"t":"pong"}'], why);
    } else if (said.t === "ready" && reads.session_id === null) {
      // Who carries a chat has no kernel document: here there is no session.
      assert.deepEqual([kernel.read(), closed], [[{ t: "revoke", reason: "no_session" }], true], why);
    } else {
      assert.deepEqual([kernel.read(), closed], [[reading({ frame, reads })], said.t === "revoke"], why);
    }
  }
  // A kind or a reason that is added is one this kernel is shown.
  assert.deepEqual([kinds, ends, revokes], [vectors.frames.home, vectors.ends, vectors.revokes].map((all) => new Set(all)));
});

/** Whether `text` opens a socket of a home that names another catalog than this kernel's, or none. */
function isOfAnother(text: string): boolean {
  let frame: Json;
  try {
    frame = JSON.parse(text);
  } catch {
    return false;
  }
  return frame?.t === "ready" && "activation" in frame && frame.catalog !== CATALOG_DIGEST;
}

test("a home that names another catalog, or none, is asked for nothing and come back to no more", async () => {
  const another = FIRST.replace(CATALOG_DIGEST, `sha256:${"0".repeat(64)}`);
  const unnamed: string[] = vectors.home_refused.map(({ frame }: Json) => frame).filter(isOfAnother);
  assert.equal(unnamed.length, 5);
  for (const frame of [another, ...unnamed]) {
    for (const isReady of [false, true]) {
      const kernel = played();
      if (isReady) {
        kernel.greeted();
      } else {
        kernel.sync.start();
        kernel.home.last.heard.open();
      }
      kernel.reads(1, { stream: "thread.events", args: {}, credit: 4 });
      kernel.calls(2, { op: "message.send", args: {}, idem: "k1" });
      const wrote = [...kernel.home.last.texts];
      kernel.heard(frame);
      await settle();
      assert.deepEqual([kernel.home.last.texts, kernel.home.last.closed], [wrote, true], frame);
      assert.deepEqual(kernel.read().map((it) => [it.t, it.reason ?? it.refusal.reason]).sort(), ["end", "ret", "revoke"].map((kind) => [kind, "mismatch"]), frame);
      kernel.clock.advance(10_000);
      assert.equal(kernel.home.sockets.length, 1, frame);
    }
  }
});

test("what is no frame of a home's is passed over, and what comes after it is read", async () => {
  for (const { why, frame } of vectors.home_refused) {
    if (isOfAnother(frame)) continue;
    for (const isReady of [false, true]) {
      const kernel = played();
      if (isReady) {
        kernel.greeted();
        kernel.reads(1, { stream: "thread.events", args: {}, credit: 4 });
        kernel.calls(2, { op: "message.send", args: {}, idem: "k1" });
      } else {
        kernel.sync.start();
        kernel.home.last.heard.open();
      }
      const wrote = [...kernel.home.last.texts];
      const connected = [...kernel.hooks.connected];
      kernel.heard(frame);
      await settle();
      assert.deepEqual([kernel.read(), kernel.home.last.texts, kernel.hooks.connected, kernel.home.last.closed], [[], wrote, connected, false], why);

      const after = isReady ? ['{"t":"ev","id":1,"seq":1,"data":{}}', '{"t":"ret","id":2,"ok":null}'] : [FIRST];
      for (const text of after) kernel.heard(text);
      await settle();
      assert.deepEqual(kernel.read().map(({ t }) => t), after.map((text) => JSON.parse(text).t), why);
      kernel.sync.stop("done");
    }
  }
});

test("an answer that says neither what was done nor why not ends its call, and nothing it holds is acted on", async () => {
  for (const { why, id, frame, reads } of vectors.rets_refused) {
    const kernel = waiting({ t: "ret", id });
    kernel.heard(frame);
    await settle();
    const [{ refusal, ...ret }, ...more] = kernel.read() as [Json];
    assert.deepEqual([ret, more], [{ t: "ret", id, ok: null }, []], why);
    assert.deepEqual([refusal.class, refusal.reason, "card" in refusal], [reads.class, reads.reason, false], why);
    // The call is over: a second answer is nobody's.
    kernel.heard(`{"t":"ret","id":${id},"ok":null}`);
    await settle();
    assert.deepEqual(kernel.read(), [], why);
  }
});

/**
 * The exchanges that hold a step this kernel does not write, each with where the first of them is and why it does not. They are played as far
 * as that step. The others are played to their end.
 */
const UNWRITTEN: Record<string, [step: number, why: string]> = {
  // What no kernel does that keeps to the wire.
  "nothing is heard before a hello": [0, "it asks nothing before its home is ready"],
  "a hello is of the one version": [0, "it has the one version"],
  "a hello is said once": [2, "it says hello as a socket opens"],
  "what is no frame ends the socket": [2, "there is no such frame"],
  "a number that is in use is nobody's to give": [3, "it gives each number once"],
  // What another kernel may do and this one does not.
  "no credit is no item": [4, "a stream it asks for with no credit is one of the first lane, and is given none"],
  "a stream with no room falls behind what is sent again, and ends with a gap once there is room": [6, "it gives a stream that ended no room"],
  "a stream that is read no more says nothing, and its number is free": [5, "it gives a stream it reads no more no room"],
  "a right that ends ends what is read by it, before another item": [6, "it gives a stream that ended no room"],
  // A chat's, whose carrier is no kernel document: this one is told there is no session, and asks nothing.
  "a chat is told the opening alone, and calls and reads as a kernel does": [3, "it has no session"],
  "a chat has opened no frame, and what it says one asks is refused": [3, "it has no session"],
};

test("each exchange is what the kernel says and reads, as far as it says it", async () => {
  const unwritten: Record<string, number> = {};
  for (const { why, steps } of vectors.exchanges as { why: string; steps: Json[] }[]) {
    const kernel = played();
    kernel.sync.start();
    const hello: Json = JSON.parse(steps.find((step) => "kernel" in step)?.kernel);
    if (hello.resume) {
      // It was here before, in a session, and has a call and a stream that wait.
      kernel.home.last.heard.open();
      kernel.heard(FIRST.replace(ACTIVATION, hello.resume));
      kernel.read();
      kernel.reads(1, { stream: "thread.events", args: {}, credit: 1 });
      kernel.calls(2, { op: "message.send", args: {}, idem: "k1" });
      kernel.home.last.heard.close();
      kernel.clock.advance(250);
    }
    let isOver = false;
    for (const [at, step] of steps.entries()) {
      const where = `${why}: step ${at}`;
      if (step.kernel !== undefined) {
        if (kernel.writes(step.kernel).join("\n") !== step.kernel) {
          unwritten[why] = at;
          break;
        }
        await settle();
        assert.deepEqual(kernel.read(), [], where);
      } else if (step.home !== undefined) {
        const said: Json = JSON.parse(step.home);
        const wrote = kernel.home.last.texts.length;
        kernel.heard(step.home);
        await settle();
        const { t, ...rest } = said;
        // Every member is what is said, but for what is read as the text of its JSON, and what a ret leaves out.
        const read: Json = { t, ...rest, ...(t === "ret" ? { ok: "ok" in said ? JSON.stringify(said.ok) : null, refusal: said.refusal ?? null } : {}) };
        for (const name of ["data", "msg"]) if (name in read) read[name] = JSON.stringify(read[name]);
        if (isOver) {
          assert.deepEqual(kernel.read(), [], where);
        } else if (t === "ready" && !("session_id" in said)) {
          isOver = true;
          assert.deepEqual(kernel.read(), [{ t: "revoke", reason: "no_session" }], where);
        } else if (t === "ready" && hello.resume) {
          const changed = said.session_id !== SESSION;
          const told = kernel.read();
          const ended = told.filter((it) => it.t !== "ready");
          assert.deepEqual(told.filter((it) => it.t === "ready"), [read], where);
          const another = said.activation !== hello.resume;
          // In the same session what waits is asked again, and what was read goes on unless the home runs anew. In another nothing of the last one is left to ask.
          assert.deepEqual(ended.map((it) => [it.t, it.reason ?? it.refusal.reason]).sort(), changed ? ["end", "ret", "revoke"].map((kind) => [kind, "session_changed"]) : another ? [["end", "activation_changed"]] : [], where);
          assert.deepEqual(kernel.home.sent.slice(wrote).map((frame) => frame.t), changed ? [] : another ? ["call"] : ["call", "sub"], where);
        } else {
          isOver = t === "revoke";
          assert.deepEqual(kernel.read(), [read], where);
        }
      } else if (step.closes !== undefined) {
        const { length } = kernel.home.sockets;
        kernel.home.last.heard.close();
        kernel.clock.advance(250);
        await settle();
        // A close says nothing is over: only a home that said so is not come back to.
        assert.deepEqual([kernel.read(), kernel.home.sockets.length], [[], isOver ? length : length + 1], where);
      } else {
        assert.ok("happens" in step, where);
      }
    }
    kernel.sync.stop("done");
  }
  assert.deepEqual(unwritten, Object.fromEntries(Object.entries(UNWRITTEN).map(([why, [step]]) => [why, step])));
});
