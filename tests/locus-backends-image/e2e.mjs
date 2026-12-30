// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The person's half of tests/locus-backends-image/e2e.py: sets up a home
// through its real routes (tests/lib/home.mjs, tests/lib/accounts.mjs),
// stores a canary credential sealed with HPKE and confirmed by passkey,
// defines the probe MCP program and toolserver, calls its tools, and reads
// back its definition. Nothing is written to disk beyond the accounts file
// in the caller's scratch directory.

import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { readFileSync } from "node:fs";

import { accountsIn, accountsOf, published } from "../lib/accounts.mjs";
import { Home, Refused, canonical, sealed } from "../lib/home.mjs";

function uuidv7() {
  const bytes = randomBytes(16);
  bytes.writeUIntBE(Date.now(), 0, 6);
  bytes[6] = 0x70 | (bytes[6] & 0x0f);
  bytes[8] = 0x80 | (bytes[8] & 0x3f);
  return bytes.toString("hex").replace(/^(.{8})(.{4})(.{4})(.{4})(.{12})$/, "$1-$2-$3-$4-$5");
}

const config = JSON.parse(readFileSync(0, "utf8"));
const home = new Home({ origin: config.origin, at: config.at });

if (config.action === "setup") {
  const [alice] = accountsOf(config.accounts_file, config.directory, ["alice"]);
  await published(config.stand_in, alice);
  const session = await home.setUp(alice, config.setup_token);

  const destination = { hosts: ["fixture.test"], scheme: "https", port: 443, methods: ["GET", "POST"], paths: [] };
  // Unconfirmed vault.put must be refused with confirmation_required and hold no canary.
  const { intake } = await session.call("vault.intake", {});
  const probeEntry = `ent_${uuidv7()}`;
  const probeBound = {
    entry: probeEntry,
    revision: 1,
    kind: "api_key",
    destination,
    placement: "authorization: Bearer {}",
    disclosable: true,
  };
  const probeSecret = await sealed(
    intake,
    canonical({ home: intake.home, athanor: intake.athanor, ...probeBound }),
    canonical({ value: config.canary }),
  );
  let refused = null;
  try {
    await session.call("vault.put", { ...probeBound, name: config.entry_name, sealed: probeSecret });
  } catch (err) {
    refused = err;
  }
  assert.ok(refused instanceof Refused, "unconfirmed vault.put must be refused");
  assert.equal(refused.rejection.class, "confirmation_required");
  assert.ok(!JSON.stringify(refused.rejection).includes(config.canary), "refusal leaked canary");

  // Store the disclosable canary credential under passkey confirmation.
  const stored = await session.stores({
    name: config.entry_name,
    kind: "api_key",
    fields: { value: config.canary },
    destination,
    disclosable: true,
  });
  assert.ok(stored.entry.startsWith("ent_"), `unexpected stored entry: ${JSON.stringify(stored)}`);

  const created = await session.confirmed("program.create", {
    program: "e2e-probe",
    way: "mcp",
    command: config.command,
    folder: { scratch: {} },
    environment: [
      { name: "PROBE_SECRET", is: { credential: { entry: stored.entry } } },
      { name: "LOG_LEVEL", is: { text: config.literal } },
    ],
  });
  assert.equal(created.created?.program, "e2e-probe");

  const server = await session.confirmed("toolserver.create", {
    server: "e2e-probe",
    at: { program: "e2e-probe" },
  });
  assert.equal(server.created?.server, "e2e-probe");

  // Wait for async tool discovery before calling tools.
  const listDeadline = Date.now() + 20_000;
  let listed = null;
  let tools = [];
  while (Date.now() < listDeadline) {
    listed = await session.call("toolserver.list", { server: "e2e-probe" });
    tools = (listed.tools?.tools ?? []).map((t) => t.tool);
    if (tools.includes("echo_env")) break;
    await new Promise((r) => setTimeout(r, 200));
  }
  const echoed = await session.call("toolserver.call", {
    server: "e2e-probe",
    tool: "echo_env",
    arguments: { name: "PROBE_SECRET", stderr: true },
  });
  const literal = await session.call("toolserver.call", {
    server: "e2e-probe",
    tool: "echo_env",
    arguments: { name: "LOG_LEVEL" },
  });

  console.log(JSON.stringify({
    cookie: session.cookie,
    entry: stored.entry,
    echoed,
    literal,
    tools,
  }));
} else if (config.action === "provider") {
  const { alice } = accountsIn(config.accounts_file);
  const session = home.session(config.cookie, alice);
  const provider = new URL(config.provider);
  const attached = await session.stores({
    name: "Image proof provider key",
    fields: { value: config.provider_key },
    disclosable: false,
    destination: { hosts: [provider.hostname], scheme: "https", port: Number(provider.port), methods: ["POST"], paths: ["/v1/responses"] },
  });
  const program = "e2e-keyed-brain";
  const created = await session.confirmed("program.create", {
    program,
    way: "brain",
    command: config.command,
    folder: { kept: { megabytes: 64 } },
    environment: [{ name: "PROBE_SECRET", is: { credential: { entry: config.control_entry } } }],
    keys: [{ provider: "openai", url: config.provider, entry: attached.entry }],
  });
  assert.equal(created.created?.program, program);
  // What nobody chose of their Aqua is left out, and stays so.
  const look = async () => (await session.call("crew.inspect", { name: "aqua" })).crew.crew;
  const { revision, release, text, tools } = await look();
  const { set } = await session.call("crew.set", {
    name: "aqua",
    seen: revision,
    ...(text === undefined ? { release: release.revision } : { text }),
    ...(tools === undefined ? {} : { tools }),
    brain: { program: { name: program } },
  });
  const now = await look();
  assert.deepEqual([now.revision, now.brain], [set?.revision, { program: { name: program } }]);
  const { sent } = await session.call("message.send", { body: "Check the provider attachment." });
  const body = await session.first("thread.events", { thread: sent.thread }, ({ message }) =>
    message?.author.aqua ? message.body : undefined);
  assert.equal(body, "Provider echoed [REDACTED].");
  console.log(JSON.stringify({ entry: attached.entry }));
} else if (config.action === "calls") {
  const { alice } = accountsIn(config.accounts_file);
  const session = home.session(config.cookie, alice);

  let failed;
  try {
    failed = await session.call("toolserver.call", {
      server: "e2e-probe",
      tool: "fail",
      arguments: { name: "PROBE_SECRET" },
    });
  } catch (err) {
    if (!(err instanceof Refused)) throw err;
    failed = { refused: err.rejection };
  }

  const ran = await session.call("toolserver.call", {
    server: "e2e-probe",
    tool: "run",
    arguments: { argv: ["/bin/sh", "-c", 'echo "$PROBE_SECRET"; echo "Bearer $PROBE_SECRET" >&2'] },
  });
  const who = await session.call("toolserver.call", {
    server: "e2e-probe",
    tool: "whoami",
    arguments: {},
  });
  const programs = await session.call("program.list", {});

  console.log(JSON.stringify({ failed, ran, who, programs }));
} else {
  console.error(`unknown action: ${config.action}`);
  process.exit(64);
}
