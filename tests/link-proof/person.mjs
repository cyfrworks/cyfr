// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// What the person and their device do in tests/link-proof/run.sh:
//
//   setup   draws alice's account, publishes it to the local directory
//           stand-in, and sets up the home with the setup token.
//   admit   opens an invitation so the tunnel peer reaches Joining, runs a
//           real device hello through the peer's tailcat tunnel proxy, settles
//           the waiting device with pairing.settle (admitting the device and
//           recording the peer as Standing), and revokes the invitation.
//   remove  removes the admitted device via pairing.remove, which drops the
//           bound link peer in Sanctum and tells cyfr-link to cut it off.

import assert from "node:assert/strict";
import { createPrivateKey } from "node:crypto";
import { readFileSync } from "node:fs";

import { channel } from "../browser/device.mjs";
import { accountsIn, accountsOf, published } from "../lib/accounts.mjs";
import { Home } from "../lib/home.mjs";

const cfg = JSON.parse(readFileSync(0, "utf8"));
const home = new Home({ origin: cfg.origin, at: cfg.at });

function deviceOf(account) {
  const { kid, seed, public: pub } = account.device;
  const privateKey = createPrivateKey({ key: { kty: "OKP", crv: "Ed25519", d: seed, x: pub }, format: "jwk" });
  return { name: "link-proof device", privateKey, pub, kid, clientId: null, certificate: null };
}

if (cfg.action === "setup") {
  const [alice] = accountsOf(cfg.accounts_file, cfg.directory, ["alice"]);
  await published(cfg.stand_in, alice);
  const session = await home.setUp(alice, cfg.setup_token);
  console.log(JSON.stringify({ identifier: alice.identifier, cookie: session.cookie }));
} else if (cfg.action === "admit") {
  const { alice } = accountsIn(cfg.accounts_file);
  const session = home.session(cfg.cookie, alice);
  const device = deviceOf(alice);

  const { invited } = await session.confirmed("invitation.create", { label: "link-proof" });
  assert.ok(invited?.invitation, `no invitation created: ${JSON.stringify(invited)}`);

  const through = new Home({ origin: cfg.tunnel_origin, at: cfg.tunnel_at });
  const ch = channel(device, {
    base: cfg.tunnel_origin,
    home: cfg.tunnel_origin,
    upgrades: () => through.upgrade("/device/websocket"),
    hello: { identifier: alice.identifier, admission: null },
  });

  // Wait until the device appears in pairing.waiting (its hello reached cyfrd through the tunnel).
  const deadline = Date.now() + 30_000;
  let seen = false;
  while (Date.now() < deadline) {
    const { waiting } = await session.call("pairing.waiting", {});
    if (waiting?.devices?.some((d) => d.device === device.kid)) {
      seen = true;
      break;
    }
    await new Promise((r) => setTimeout(r, 200));
  }
  assert.ok(seen, `device ${device.kid} never appeared in pairing.waiting; log=${JSON.stringify(ch.log)}`);

  const settled = await session.confirmed("pairing.settle", { device: device.kid, verdict: "admit" });
  assert.equal(settled.admitted?.device, device.kid);

  const opened = await Promise.race([
    ch.opened,
    new Promise((_, reject) => setTimeout(() => reject(new Error(`device channel did not open: ${JSON.stringify(ch.log)}`)), 20_000)),
  ]);
  const clientId = opened?.standing?.client_id ?? opened?.client_id;
  assert.ok(clientId, `device did not connect after settle: ${JSON.stringify(opened)}`);
  ch.close();

  await session.call("invitation.revoke", { invitation: invited.invitation });
  console.log(JSON.stringify({ device: device.kid, client_id: clientId }));
} else if (cfg.action === "remove") {
  const { alice } = accountsIn(cfg.accounts_file);
  const session = home.session(cfg.cookie, alice);
  const removed = await session.confirmed("pairing.remove", { device: cfg.device });
  assert.equal(removed.removed?.device, cfg.device);
  console.log(JSON.stringify({ removed: removed.removed.device }));
} else {
  console.error(`unknown action: ${cfg.action}`);
  process.exit(64);
}
