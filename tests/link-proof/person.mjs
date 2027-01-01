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
//   add       opens an invitation, so that the computer may knock, has `who`'s
//             device say hello from there and `who` let it in (pairing.settle),
//             and takes the invitation back.
//   use       has the device say hello and ask the home something: it stands
//             without anybody's answer.
//   remove    has `who` remove their device (pairing.remove).
//   told      has the device say hello, which is refused: it is told that it was
//             removed, where, and how it comes back.
//   readmit   has `who` let it back in (pairing.readmit).
//   knock     opens an invitation, without which the link lets no key through
//             that is on no list, has the device say hello, which stands
//             without anybody's answer, and takes the invitation back.

import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { createPrivateKey } from "node:crypto";
import { readFileSync } from "node:fs";
import { createServer } from "node:net";

import { greetDevice, readmitDevice, settleDevice } from "../browser/device.mjs";
import { accountsIn, accountsOf, published } from "../lib/accounts.mjs";
import { Home } from "../lib/home.mjs";

const WITHIN_MS = 30_000;
const cfg = JSON.parse(readFileSync(0, "utf8"));
const home = new Home({ origin: cfg.origin, at: cfg.at });

function deviceOf({ device: { kid, seed, public: pub } }) {
  const privateKey = createPrivateKey({ key: { kty: "OKP", crv: "Ed25519", d: seed, x: pub }, format: "jwk" });
  return { name: "link-proof device", privateKey, pub, kid, clientId: null, certificate: null };
}

/** How a device of this process is on `computer`: each connection of its is one of the computer's installation to the home. */
async function on({ container, installation, origin }) {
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
  return {
    options: { base: origin, upgrades: () => there.upgrade("/device/websocket") },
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
    const { outcome } = greetDevice(one.device, { ...computer.options, identifier: one.account.identifier });
    const { channel, refused } = await inTime("the removed device", outcome);
    assert.ok(!channel, "the removed device is let in");
    assert.match(refused?.message ?? "nothing", /This device was removed here, .*press “Let back in”/);
  } finally {
    computer.leaves();
  }
  return { device: one.device.kid };
}

/** Has the device say hello from its computer, `meanwhile` be done, and the home answer it. */
async function saysHello(one, meanwhile = async () => {}) {
  const computer = await on(cfg.computer);
  try {
    const { outcome } = greetDevice(one.device, { ...computer.options, identifier: one.account.identifier });
    await meanwhile(one);
    await asks("the device", await stands("the device", outcome));
  } finally {
    computer.leaves();
  }
  return { device: one.device.kid };
}

/** The same with an invitation open, by which a key on no list may knock. */
async function knocks(one, meanwhile) {
  const { invited } = await one.owner.confirmed("invitation.create", { label: "a computer" });
  try {
    return await saysHello(one, meanwhile);
  } finally {
    await one.owner.call("invitation.revoke", { invitation: invited.invitation });
  }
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
  add: (one) => knocks(one, async ({ session, device }) => {
    const settled = await settleDevice(session, device, "admit", { timeoutMs: WITHIN_MS });
    assert.equal(settled.admitted?.device, device.kid);
  }),
  knock: (one) => knocks(one),
  use: (one) => saysHello(one),
  async remove({ session, device }) {
    const { removed } = await session.confirmed("pairing.remove", { device: device.kid });
    assert.equal(removed?.device, device.kid);
    return { device: device.kid };
  },
  told: (one) => isTold(one),
  async readmit({ session, device }) {
    await readmitDevice(session, device);
    return { device: device.kid };
  },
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
