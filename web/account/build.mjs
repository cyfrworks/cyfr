// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Builds the account pages into dist/, which is tracked: one script, its
// service worker, six pages and a stylesheet, which an account service serves
// at /account/*. Beside them it builds the page a CYFR's private link is sent
// as, which the same service serves at /open, and that page's own script. A
// home serves none of them. Every file has the build's mark in it, by which a
// page tells the script of another (src/build_mark.js).
//
//   node build.mjs           writes dist/
//   node build.mjs --check   writes nothing, and fails where dist/ is not what
//                            src/ builds to

import { createHash } from "node:crypto";
import { mkdir, readFile, readdir, rm, writeFile } from "node:fs/promises";
import { basename, join } from "node:path";
import { fileURLToPath } from "node:url";

import { build } from "esbuild";

const at = (path) => fileURLToPath(new URL(path, import.meta.url));
const SRC = at("src");
const DIST = at("dist");

const BANNER = `// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
// Built from web/account/src by web/account/build.mjs: @build`;
/** What stands in the source for the build's mark. */
const MARK = "@build";

/** Of a wire's vectors, which are far more than a page needs, the build takes the limits, and by which scheme the app is come back to. */
const CONTRACTS = {
  name: "contracts",
  setup({ onLoad }) {
    onLoad({ filter: /contracts\/vectors\/[a-z_]+\.json$/ }, async ({ path }) => {
      const { limits, scheme } = JSON.parse(await readFile(path, "utf8"));
      return { contents: JSON.stringify({ limits, scheme }), loader: "json" };
    });
  },
};

/** What the source builds to: each file's bytes, by its name. */
const built = async () => {
  const { outputFiles } = await build({
    absWorkingDir: SRC,
    entryPoints: [
      { in: "main.js", out: "account" },
      { in: "sw.js", out: "sw" },
      { in: "open.js", out: "open" },
      ...["new", "sign", "device", "recover", "devices", "publishing", "open"].map((page) => `${page}.html`),
      "account.css",
    ],
    bundle: true,
    format: "iife",
    target: "es2020",
    entryNames: "[name]",
    loader: { ".html": "copy" },
    banner: { js: BANNER, css: `/* ${BANNER.replaceAll("// ", "")} */` },
    outdir: DIST,
    write: false,
    plugins: [CONTRACTS],
  });
  const files = outputFiles.map(({ path, text }) => [basename(path), text]).sort(([one], [other]) => (one < other ? -1 : 1));
  const unmarked = files.filter(([, text]) => !text.includes(MARK));
  if (unmarked.length > 0) throw new Error(`no mark of the build in ${unmarked.map(([name]) => name).join(", ")}`);
  const digest = createHash("sha256").update(JSON.stringify(files)).digest("hex").slice(0, 16);
  return new Map(files.map(([name, text]) => [name, Buffer.from(text.replaceAll(MARK, digest))]));
};

/** What of dist/ is not `files`: one that differs, is not there, or is no file of the build. */
const astray = async (files) => {
  const held = await readdir(DIST).catch(() => []);
  const differs = async (name) => {
    if (!files.has(name) || !held.includes(name)) return true;
    return !files.get(name).equals(await readFile(join(DIST, name)));
  };
  const names = [...new Set([...held, ...files.keys()])].sort();
  const found = await Promise.all(names.map(differs));
  return names.filter((_, nth) => found[nth]).map((name) => join(DIST, name));
};

const files = await built();
if (process.argv.includes("--check")) {
  const wrong = await astray(files);
  for (const path of wrong) console.error(`not what web/account/src builds to: ${path}`);
  if (wrong.length > 0) process.exitCode = 1;
} else {
  await rm(DIST, { recursive: true, force: true });
  await mkdir(DIST);
  for (const [name, bytes] of files) await writeFile(join(DIST, name), bytes);
}
