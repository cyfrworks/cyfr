// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The canvas as it is bundled, every package it draws with included, held to
// the build's own rule: nothing in it is a way to a network. The names are
// read from the build itself, so this holds whatever the build holds.

import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

import { build } from "esbuild";

const ROOT = fileURLToPath(new URL("../../", import.meta.url));

/** A list of names the build writes as `const NAME = [...]`. */
async function listed(name: string): Promise<string[]> {
  const written = new RegExp(`^const ${name} = (\\[.*\\]);$`, "m").exec(await readFile(`${ROOT}build.mjs`, "utf8"))?.[1];
  assert.ok(written, `the build names no ${name}`);
  return JSON.parse(written) as string[];
}

test("the canvas, the bridge and all they bundle name no way to a network, and the 3D layer is not run until it is asked for", async () => {
  const [network, owners] = [await listed("NETWORK"), await listed("OWNERS")];
  assert.ok(network.includes("fetch") && network.includes("WebSocket") && owners.includes("globalThis."));
  const mark = (name: string) => `__reaches_${name.replace(".", "_")}__`;
  const { outputFiles, metafile } = await build({
    absWorkingDir: ROOT,
    entryPoints: ["app/src/canvas/board.ts", "app/src/bridge.ts"],
    bundle: true,
    format: "esm",
    minify: true,
    target: "es2023",
    define: Object.fromEntries(network.flatMap((name) => owners.map((owner) => [`${owner}${name}`, mark(name)]))),
    metafile: true,
    write: false,
    outdir: "out",
    loader: { ".wasm": "binary" },
    logLevel: "silent",
  });
  const code = outputFiles.map(({ text }) => text).join("\n");
  assert.deepEqual(network.filter((name) => code.includes(mark(name))), []);
  // The whole of three's renderer is in it, and only the application's own files, its packages, and what it shares with the kernel, which imports nothing.
  const inputs = Object.keys(metafile.inputs);
  assert.ok(inputs.some((file) => file.startsWith("node_modules/three/")));
  assert.deepEqual(inputs.filter((file) => !file.startsWith("app/src/") && !file.startsWith("shared/src/") && !file.startsWith("node_modules/")), []);
  // What draws 3D is reached by one import that waits: nothing of three is named by a module that is read at the start.
  const eager = (file: string, seen = new Set<string>()): Set<string> => {
    if (seen.has(file)) return seen;
    seen.add(file);
    for (const { path, kind } of metafile.inputs[file]?.imports ?? []) if (kind !== "dynamic-import") eager(path, seen);
    return seen;
  };
  assert.deepEqual([...eager("app/src/canvas/board.ts")].filter((file) => file.includes("three") || (file.endsWith("3d.ts") && !file.endsWith("viewport3d.ts"))), []);
});

test("bundled in pieces, the board's own piece holds nothing of three, and the piece that does is fetched only by the import that waits", async () => {
  const { metafile } = await build({ absWorkingDir: ROOT, entryPoints: ["app/src/canvas/board.ts"], bundle: true, format: "esm", splitting: true, minify: true, target: "es2023", metafile: true, write: false, outdir: "out", loader: { ".wasm": "binary" }, logLevel: "silent" });
  const pieces = Object.entries(metafile.outputs);
  const holdsThree = ([, piece]: (typeof pieces)[number]) => Object.keys(piece.inputs).some((file) => file.startsWith("node_modules/three/"));
  const [entry] = pieces.filter(([, piece]) => piece.entryPoint === "app/src/canvas/board.ts");
  assert.ok(entry);
  /** Every piece the entry reads at the start, by what each imports without waiting. */
  const atStart = (name: string, seen = new Set<string>()): Set<string> => {
    if (seen.has(name)) return seen;
    seen.add(name);
    for (const { path, kind } of metafile.outputs[name]?.imports ?? []) if (kind === "import-statement") atStart(path, seen);
    return seen;
  };
  const first = atStart(entry[0]);
  const heavy = pieces.filter(holdsThree).map(([name]) => name);
  assert.equal(heavy.length, 1);
  assert.deepEqual([heavy.some((name) => first.has(name)), entry[1].imports.some(({ path, kind }) => kind === "dynamic-import" && path === heavy[0])], [false, true]);
  // The piece read at the start is a small part of the whole.
  const bytes = (names: Iterable<string>) => [...names].reduce((sum, name) => sum + (metafile.outputs[name]?.bytes ?? 0), 0);
  assert.ok(bytes(first) * 4 < bytes(heavy), `${bytes(first)} at the start, ${bytes(heavy)} waiting`);
});
