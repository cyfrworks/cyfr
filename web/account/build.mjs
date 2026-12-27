// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Builds the account pages into dist/, which is tracked: one script, its
// service worker, five pages and a stylesheet, which an account service serves
// at /account/*. A home serves none of them.
//
// There is one source of them, apps/cyfr/assets/account, and `mix esbuild
// account` builds the same bytes of it into apps/cyfr/priv/static/account.
//
//   node build.mjs           writes dist/
//   node build.mjs --check   writes nothing, and fails where dist/ or that
//                            other build is not what the source builds to

import { mkdir, readFile, readdir, rm, writeFile } from "node:fs/promises";
import { basename, join } from "node:path";
import { fileURLToPath } from "node:url";

import { build } from "esbuild";

const at = (path) => fileURLToPath(new URL(path, import.meta.url));
const ASSETS = at("../../apps/cyfr/assets");
const DIST = at("dist");
const OTHER = at("../../apps/cyfr/priv/static/account");

const BANNER = `// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
// Built from apps/cyfr/assets/account by \`mix esbuild account\`.`;

/** What the source builds to: each file's bytes, by its name. */
const built = async () => {
  const { outputFiles } = await build({
    absWorkingDir: ASSETS,
    entryPoints: [
      { in: "account/main.js", out: "account" },
      { in: "account/sw.js", out: "sw" },
      ...["new", "sign", "add", "recover", "devices"].map((page) => `account/${page}.html`),
      "account/account.css",
    ],
    bundle: true,
    format: "iife",
    target: "es2020",
    entryNames: "[name]",
    loader: { ".html": "copy", ".css": "copy" },
    banner: { js: BANNER },
    outdir: DIST,
    write: false,
  });
  return new Map(outputFiles.map(({ path, contents }) => [basename(path), Buffer.from(contents)]));
};

/** What of `folder` is not `files`: one that differs, is not there, or is no file of the build. */
const astray = async (folder, files) => {
  const held = await readdir(folder).catch(() => []);
  const differs = async (name) => {
    if (!files.has(name) || !held.includes(name)) return true;
    return !files.get(name).equals(await readFile(join(folder, name)));
  };
  const names = [...new Set([...held, ...files.keys()])].sort();
  const found = await Promise.all(names.map(differs));
  return names.filter((_, nth) => found[nth]).map((name) => join(folder, name));
};

const files = await built();
if (process.argv.includes("--check")) {
  const wrong = [...(await astray(DIST, files)), ...(await astray(OTHER, files))];
  for (const path of wrong) console.error(`not what apps/cyfr/assets/account builds to: ${path}`);
  if (wrong.length > 0) process.exitCode = 1;
} else {
  await rm(DIST, { recursive: true, force: true });
  await mkdir(DIST);
  for (const [name, bytes] of files) await writeFile(join(DIST, name), bytes);
}
