// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The front the proof's homes reach cyfr.run at, as Caddy stands before it
// where it is deployed: TLS for each of its names, under the certificate the
// run's authority issued for that name, and every request passed on to the one
// gateway. It is a container of the run's own network, so it listens on port
// 443 of an address that is no loopback's.
//
//   node front.mjs UPSTREAM NAME...
//
// UPSTREAM is the gateway, as `http://HOST:PORT`. Each NAME has
// /authority/NAME.pem and /authority/NAME.key.

import { request } from "node:http";
import { createServer } from "node:https";
import { readFileSync } from "node:fs";
import { createSecureContext } from "node:tls";

const [upstream, ...names] = process.argv.slice(2);
if (!upstream || names.length === 0) {
  console.error("usage: node front.mjs UPSTREAM NAME...");
  process.exit(64);
}
const to = new URL(upstream);
const held = new Map(names.map((name) => [name, { cert: readFileSync(`/authority/${name}.pem`), key: readFileSync(`/authority/${name}.key`) }]));
const contexts = new Map([...held].map(([name, pair]) => [name, createSecureContext(pair)]));

const front = createServer({
  ...held.get(names[0]),
  // A name that is none of cyfr.run's gets no certificate, and so no answer.
  SNICallback: (name, done) => (contexts.has(name) ? done(null, contexts.get(name)) : done(new Error(`no certificate for ${name}`))),
}, (req, res) => {
  const own = Object.fromEntries(Object.entries(req.headers).filter(([name]) => !name.startsWith("x-forwarded-") && name !== "x-real-ip"));
  const from = req.socket.remoteAddress ?? "";
  const outbound = request({
    host: to.hostname, port: Number(to.port), method: req.method, path: req.url,
    headers: { ...own, "x-real-ip": from, "x-forwarded-for": from, "x-forwarded-proto": "https", "x-forwarded-host": req.headers.host },
  }, (answered) => {
    res.writeHead(answered.statusCode, answered.rawHeaders);
    answered.pipe(res);
  });
  outbound.on("error", (error) => {
    if (res.headersSent) return res.destroy();
    res.writeHead(502, { "content-type": "text/plain" });
    res.end(`front: cyfr.run does not answer: ${error.message}`);
  });
  req.pipe(outbound);
});

front.listen(443, "0.0.0.0");
for (const signal of ["SIGTERM", "SIGINT"]) process.on(signal, () => process.exit(0));
