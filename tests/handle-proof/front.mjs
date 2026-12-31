// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// cyfr.run's front for the homes (front.sh): a TLS listener on port 443 of the
// proof's own loopback address, presenting the certificate the run's authority
// issued for the name, and forwarding each request to PORT of 127.0.0.1 as a
// proxy in front of cyfr.run does (X-Forwarded-For, -Proto and -Host). Beside it
// `GET http://ADDRESS:9443/health` answers TOKEN once it listens, so that
// front.sh takes readiness from its own container alone.
//
//   node front.mjs ADDRESS CERT KEY PORT TOKEN

import { createServer, request } from "node:http";
import { createServer as createTls } from "node:https";
import { readFileSync } from "node:fs";

const [address, cert, key, port, token] = process.argv.slice(2);
if (!token) {
  console.error("usage: node front.mjs ADDRESS CERT KEY PORT TOKEN");
  process.exit(64);
}

const front = createTls({ cert: readFileSync(cert), key: readFileSync(key) }, (req, res) => {
  const own = Object.fromEntries(Object.entries(req.headers).filter(([name]) => !name.startsWith("x-forwarded-")));
  const outbound = request({
    host: "127.0.0.1", port: Number(port), method: req.method, path: req.url,
    headers: { ...own, "x-forwarded-for": "127.0.0.1", "x-forwarded-proto": "https", "x-forwarded-host": req.headers.host },
  }, (upstream) => {
    res.writeHead(upstream.statusCode, upstream.rawHeaders);
    upstream.pipe(res);
  });
  outbound.on("error", (error) => {
    if (res.headersSent) return res.destroy();
    res.writeHead(502, { "content-type": "text/plain" });
    res.end(`front: cyfr.run does not answer: ${error.message}`);
  });
  req.pipe(outbound);
});

const control = createServer((req, res) => {
  res.writeHead(req.url === "/health" ? 200 : 404, { "content-type": "text/plain" });
  res.end(req.url === "/health" ? token : "");
});

front.listen(443, address, () => control.listen(9443, address));
for (const signal of ["SIGTERM", "SIGINT"]) process.on(signal, () => process.exit(0));
