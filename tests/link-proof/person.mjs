// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// What the people of tests/link-proof/run.sh do at their CYFR, one action a run,
// said on standard input. Each has a browser on the server itself, and the CYFR
// app on a computer of theirs, whose device comes by that computer's cyfr-dial
// (`link-proof through`).
//
//   setup     draws both accounts, publishes them to the local directory
//             stand-in, and has alice set the home up with the setup token.
//   join      has `who` join by an invitation that alice makes them.
//   expect    has `who` say that they add a computer of theirs, for which the
//             link then lets a hello of theirs through (pairing.expect).
//   add       has `who`'s device say hello from there, and `who` let it in
//             there, by their passkey.
//   use       has the device say hello and ask the home something: it stands
//             without anybody's answer.
//   follow    has the device say hello and stay, until the home tells it of
//             another link, which is said last.
//   remove    has `who` remove their device (pairing.remove).
//   told      has the device say hello, which is told that it was removed,
//             where, and how it comes back, and waits.
//   back      has the device say hello and `who` let it back in there.
//   replace   has `who` replace everything of their account, whatever they have
//             open at the home, and the device say hello by the key it had.
//   anew      has the device say hello by the key it has since, and `who` let it
//             in there, by the passkey they have since.
//
// Before a device says anything on its computer's way to the home, it has the
// home show which one it is.

import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { createPrivateKey } from "node:crypto";
import { readFileSync } from "node:fs";
import { createServer } from "node:net";

import { asksWhose, greetDevice, letsIn } from "../browser/device.mjs";
import { accountsIn, accountsOf, published, replaced } from "../lib/accounts.mjs";
import { Home, passkeyAnswers } from "../lib/home.mjs";

const WITHIN_MS = 30_000;
const cfg = JSON.parse(readFileSync(0, "utf8"));
const home = new Home({ origin: cfg.origin, at: cfg.at });

function deviceOf({ device: { kid, seed, public: pub } }) {
  const privateKey = createPrivateKey({ key: { kty: "OKP", crv: "Ed25519", d: seed, x: pub }, format: "jwk" });
  return { name: "link-proof device", privateKey, pub, kid, clientId: null, certificate: null };
}

/** How a device of this process is on `computer`: each connection of its is one of the computer's installation to the home. */
async function on({ container, installation, origin, key, home_key }) {
  const programs = new Set();
  const local = createServer((socket) => {
    const program = spawn("docker", ["exec", "-i", container, "/link-proof", "through", installation], { stdio: ["pipe", "pipe", "inherit"] });
    programs.add(program);
    program.on("close", () => (programs.delete(program), socket.destroy()));
    for (const end of [socket, program.stdin, program.stdout]) end.on("error", () => socket.destroy());
    socket.on("close", () => program.stdin.destroy());
    socket.pipe(program.stdin);
    program.stdout.pipe(socket);
  });
  await new Promise((resolve) => local.listen(0, "127.0.0.1", resolve));
  const there = new Home({ origin, at: `http://127.0.0.1:${local.address().port}` });
  const upgrades = async () => {
    await asksWhose(there, { key: home_key, peer: key });
    return there.upgrade("/device/websocket");
  };
  return {
    options: { base: origin, peer: key, upgrades },
    leaves() {
      local.close();
      for (const program of programs) program.kill();
    },
  };
}

const inTime = (what, outcome) => Promise.race([
  outcome,
  new Promise((_, reject) => setTimeout(() => reject(new Error(`${what}: nothing within ${WITHIN_MS} ms`)), WITHIN_MS).unref()),
]);

async function stands(what, outcome) {
  const it = await inTime(what, outcome);
  assert.ok(it.channel, `${what}: ${it.code} ${JSON.stringify(it.refused)} ${JSON.stringify(it.log)}`);
  return it.channel;
}

/** Asks the home something over the device's channel, and ends it. */
async function asks(what, channel) {
  const said = await channel.intent("athanor.get");
  channel.close();
  assert.ok(said.ok, `${what}: the home does not answer it: ${JSON.stringify(said.error)}`);
}

/** Has the device, which was removed, say hello from its computer, and hear so. */
async function isTold(one) {
  const computer = await on(cfg.computer);
  try {
    const { channel, outcome } = greetDevice(one.device, { ...computer.options, identifier: one.account.identifier });
    const told = await inTime("the removed device", Promise.race([channel.waits, outcome.then((it) => `it does not wait: ${JSON.stringify(it.refused ?? it.code)}`)]));
    assert.match(told, /^This device was removed here, .* Confirm with your passkey, on this device, to let it back in\.$/);
    channel.close();
  } finally {
    computer.leaves();
  }
  return { device: one.device.kid };
}

/** Has the device say hello from its computer, `meanwhile` be done on its channel, and `then` once it stands. */
async function saysHello(one, { meanwhile = async () => {}, then = (channel) => asks("the device", channel) } = {}) {
  const computer = await on(cfg.computer);
  try {
    const { channel, outcome } = greetDevice(one.device, { ...computer.options, identifier: one.account.identifier });
    await meanwhile(channel);
    return { device: one.device.kid, ...(await then(await stands("the device", outcome))) };
  } finally {
    computer.leaves();
  }
}

/** Has the device say hello by a key that its account lists no more, which is told nothing and waits for nobody. */
async function isNobodys(one) {
  const computer = await on(cfg.computer);
  try {
    const { channel, outcome } = greetDevice(one.device, { ...computer.options, identifier: one.account.identifier });
    const { code, refused } = await inTime("the device by its old key", outcome);
    assert.equal(refused?.class, "unauthenticated", `the home does not refuse the old key: ${code}`);
    assert.deepEqual(channel.told, [], "the old key waits");
  } finally {
    computer.leaves();
  }
}

/** Has the device say hello and its person let it in there, where what they sign says whether they had `removed` it, and `says` is how what it shows them begins. */
const comesIn = (one, removed, says = "") => saysHello(one, {
  async meanwhile(channel) {
    assert.ok((await inTime("the device", channel.waits)).startsWith(says), channel.told[0]);
    const { request } = await letsIn(channel, (request) => passkeyAnswers(one.account, request), { timeoutMs: WITHIN_MS });
    assert.equal(request.removed ?? false, removed);
  },
});

/** The link the home tells the device of over `channel`, for as long as that is open, that `finds` holds for. */
async function toldLink(channel, finds, within = WITHIN_MS) {
  let isOver = false;
  void channel.closed.then(() => (isOver = true));
  for (const until = Date.now() + within; ;) {
    const link = channel.ways?.link;
    if (link && finds(link)) return link;
    if (isOver || Date.now() > until) break;
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
  throw new Error(`the device is told no such link ${isOver ? "before its channel is over" : `within ${within} ms`}: ${JSON.stringify(channel.log.slice(-5))}`);
}

const acts = {
  async setup() {
    const [alice, bob] = accountsOf(cfg.accounts_file, cfg.directory, ["alice", "bob"]);
    for (const account of [alice, bob]) await published(cfg.stand_in, account);
    return { identifier: alice.identifier, cookie: (await home.setUp(alice, cfg.setup_token)).cookie };
  },
  async join({ account, owner }) {
    const { invited } = await owner.confirmed("invitation.create", { label: cfg.who });
    return { identifier: account.identifier, cookie: (await home.join(account, invited.code)).cookie };
  },
  async expect({ session, device }) {
    const { expected } = await session.call("pairing.expect", { open: true });
    assert.ok(expected?.links.app?.includes("/open#1/") && expected.links.app.endsWith(`/${cfg.computer.home_key}`), "the page is given no plain link of the home's");
    return { device: device.kid };
  },
  add: (one) => comesIn(one, false),
  use: (one) => saysHello(one),
  follow: (one) => saysHello(one, {
    async then(channel) {
      const had = await toldLink(channel, () => true);
      console.log(JSON.stringify({ follows: one.device.kid }));
      const link = await toldLink(channel, (now) => now !== had, 5 * 60_000);
      // It said that it has that, which is on its way yet, and would be lost with the way it takes. The home answers in the order it hears.
      await asks("the device that was told another link", channel);
      return { link };
    },
  }),
  async remove({ session, device }) {
    const { removed } = await session.confirmed("pairing.remove", { device: device.kid });
    assert.equal(removed?.device, device.kid);
    return { device: device.kid };
  },
  told: (one) => isTold(one),
  back: (one) => comesIn(one, true),
  async replace(one) {
    await published(cfg.stand_in, replaced(cfg.accounts_file, cfg.who));
    await isNobodys(one);
    return { device: one.device.kid };
  },
  anew: (one) => comesIn(one, false, "This computer has a new key."),
};

if (!Object.hasOwn(acts, cfg.action)) {
  console.error(`unknown action: ${cfg.action}`);
  process.exit(64);
}
const people = cfg.action === "setup" ? {} : accountsIn(cfg.accounts_file);
const account = people[cfg.who];
console.log(JSON.stringify(await acts[cfg.action]({
  account,
  owner: cfg.owner_cookie && home.session(cfg.owner_cookie, people.alice),
  session: cfg.cookie && home.session(cfg.cookie, account),
  device: account && deviceOf(account),
})));
