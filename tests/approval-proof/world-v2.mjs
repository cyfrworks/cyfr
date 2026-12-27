// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// What the approval and the share proofs have outside their homes on V2: a
// server at https://api.openai.com that lists its models, as the shipped
// reagent `r:local.openai` asks for them. It says which key it was called with
// by the first of what that hashes to, and once with the key itself, as a
// careless service would: nobody at the home may read it there.
//
//   node world-v2.mjs            in the container `proof_world` starts
//
// /world has its key and certificate. Each request it was made is a line of
// /world/asked, and /world/ready is there once it serves.

import { createHash } from "node:crypto";
import { appendFileSync, readFileSync, writeFileSync } from "node:fs";
import { createServer } from "node:https";

const key = readFileSync("/world/tls.key");
const cert = readFileSync("/world/tls.crt");
writeFileSync("/world/asked", "");
createServer({ key, cert }, ({ method, url, headers }, answer) => {
  const bearer = /^Bearer (.+)$/.exec(headers.authorization ?? "")?.[1] ?? "";
  const by = createHash("sha256").update(bearer).digest("hex").slice(0, 16);
  appendFileSync("/world/asked", `${JSON.stringify({ method, host: headers.host, url, by })}\n`);
  const data = [{ id: `called-by-${by}` }, { id: `called with ${bearer}` }];
  answer.writeHead(200, { "content-type": "application/json", "x-seen": bearer }).end(JSON.stringify({ object: "list", data }));
}).listen(443, "0.0.0.0", () => writeFileSync("/world/ready", ""));
process.on("SIGTERM", () => process.exit());
