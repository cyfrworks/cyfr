// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
const fs = require("fs"), path = require("path");
const target = path.join("dist", process.argv[1]);
const lock = JSON.parse(fs.readFileSync("package-lock.json", "utf8"));
const out = [];
for (const [dir, entry] of Object.entries(lock.packages || {})) {
  if (!dir.startsWith("node_modules/") || entry.dev || entry.link) continue;
  let names;
  try { names = fs.readdirSync(dir); } catch { continue; }
  const notices = names
    .filter((name) => /^(licen[cs]e|notice|copying)/i.test(name))
    .sort()
    .flatMap((name) => {
      const file = path.join(dir, name);
      const stat = fs.lstatSync(file);
      if (!stat.isFile() || stat.size > 65536) return [];
      return [{ file: name, text: fs.readFileSync(file, "utf8") }];
    });
  const name = entry.name || dir.slice(dir.lastIndexOf("node_modules/") + 13);
  out.push({ name, version: entry.version, license: entry.license || null, notices });
}
if (out.length > 0 && !fs.existsSync(target)) {
  fs.writeFileSync(target, JSON.stringify(out, null, 2) + "\n");
}
