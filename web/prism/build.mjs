// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Builds browser Prism into dist/, as a home serves it:
//
//   dist/index.html             the kernel document (GET /, /login)
//   dist/_k/<hash>.js           the kernel's script
//   dist/_app/<hash>/           the application: what is read at the start,
//                               the pieces that wait until they are asked
//                               for, and its inventory
//   dist/manifest.json          which is which, and what each weighs
//
// The kernel document names its account directory as the one token
// {{account_directory}}, which a home writes its own into, HTML-escaped.
// The kernel and the application are held to their budgets here,
// and each ring to what it may import: a build over one, or past the other,
// fails. The application is built in pieces: what draws 3D waits in a piece
// of its own, and no piece names a way to a network, or holds a module or
// a worker its inventory does not list.
//
//   node build.mjs

import { createHash } from "node:crypto";
import { mkdir, readFile, readdir, rm, writeFile } from "node:fs/promises";
import { dirname, join, relative, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { gzipSync } from "node:zlib";

import { build as bundle, transform } from "esbuild";

const ROOT = fileURLToPath(new URL(".", import.meta.url));

/**
 * The most the kernel may be: lines of the source that is written by hand,
 * and bytes gzipped of all of it. What the catalog generates into
 * `kernel/src/gen/`, its lists and its digest, is read by nobody line for
 * line: it counts towards the bytes alone. Nothing else is set apart,
 * whatever folder it is in.
 */
export const KERNEL_LINES = 2600;
const GENERATED = "kernel/src/gen/";
export const KERNEL_GZIP_BYTES = 20_000;
/** The most the application may be, gzipped: what a page reads as it opens, and what waits until 3D is drawn. */
export const APP_GZIP_BYTES = 300_000;
export const APP_LAZY_GZIP_BYTES = 800_000;
/** The package that draws 3D: nothing of it is read at the start. */
const WAITS = "node_modules/three/";

const hashOf = (...parts) => {
  const hash = createHash("sha256");
  for (const part of parts) hash.update(part);
  return hash.digest("hex").slice(0, 16);
};
const gzipped = (bytes) => gzipSync(bytes, { level: 9 }).length;

/** A stylesheet's text, minified, for the script that adopts it. */
const styleText = {
  name: "style-text",
  setup(build) {
    build.onLoad({ filter: /\.css$/ }, async ({ path }) => {
      const { code } = await transform(await readFile(path, "utf8"), { loader: "css", minify: true });
      return { contents: code, loader: "text" };
    });
  },
};

/** The modules of a folder, in the order of their names: `gathered:<folder>`, from beside whatever imports it. */
const gathered = {
  name: "gathered",
  setup(build) {
    build.onResolve({ filter: /^gathered:/ }, ({ path, resolveDir }) => ({ path: join(resolveDir, path.slice("gathered:".length)), namespace: "gathered" }));
    build.onLoad({ filter: /.*/, namespace: "gathered" }, async ({ path }) => {
      const names = (await readdir(path)).filter((name) => name.endsWith(".ts")).sort();
      const imports = names.map((name, nth) => `import * as m${nth} from ${JSON.stringify(`./${name}`)};`);
      return { resolveDir: path, loader: "js", contents: `${imports.join("\n")}\nexport default [${names.map((_, nth) => `m${nth}`)}];` };
    });
  },
};

/**
 * What reaches a network from a page, by each name the application's code
 * could call it by. A frame's policy is what stops one. That none is written
 * is held here, in the application and in every package it bundles.
 */
const NETWORK = ["fetch", "WebSocket", "EventSource", "XMLHttpRequest", "WebTransport", "RTCPeerConnection", "navigator.sendBeacon"];
const OWNERS = ["", "window.", "self.", "globalThis.", "top.", "parent.", "frames."];
const mark = (name) => `__reaches_${name.replace(".", "_")}__`;
const marked = Object.fromEntries(NETWORK.flatMap((name) => OWNERS.map((owner) => [`${owner}${name}`, mark(name)])));
/**
 * What compiles a module, and what starts a worker, by each name the
 * application's code could call it by. Which modules and which workers a
 * build holds is its inventory's to say (`app/inventory.json`), and so is
 * which of the application's files may make one: each entry lists them as
 * `by`. A file that names one of these while the inventory lists nothing of
 * that kind, or lists the file under none of that kind, fails the build.
 * Each file is read for them by itself, apart from what is bundled: nothing
 * is written into the bundle to find them.
 */
const MAKERS = { wasm: ["WebAssembly"], workers: ["Worker", "SharedWorker"] };
const made = (name) => `__makes_${name}__`;
const making = Object.fromEntries(Object.values(MAKERS).flat().flatMap((name) => OWNERS.map((owner) => [`${owner}${name}`, made(name)])));
const MAKES = new RegExp(Object.values(MAKERS).flat().join("|"));
/** Notes, for each file the application bundles, which of the makers its code names. */
const makers = (root, found) => ({
  name: "makers",
  setup(build) {
    build.onLoad({ filter: /\.[cm]?[jt]sx?$/ }, async ({ path }) => {
      const source = await readFile(path, "utf8");
      // A name that is nowhere in a file is named by none of its code.
      if (!MAKES.test(source)) return undefined;
      const { code } = await transform(source, { loader: /\.[cm]?tsx?$/.test(path) ? "ts" : "js", define: making });
      const names = Object.values(MAKERS).flat().filter((name) => code.includes(made(name)));
      if (names.length > 0) found.set(relative(root, path), names);
      // The file is bundled as it is: this only read it.
      return undefined;
    });
  },
});
/** What a file of the application's is in its inventory as, where it is a module or a worker's source. */
const inventoried = (file) => (file.endsWith(".wasm") ? "wasm" : /\.worker\.[cm]?[jt]s$/.test(file) ? "workers" : undefined);
const sha256 = (bytes) => createHash("sha256").update(bytes).digest("hex");

const TAURI_ADAPTER = "app/src/host/tauri.ts";
const TAURI_API = /^@tauri-apps\/api(?:\/|$)/;

/** An import as it is written: at the start of a line, for its types alone or not, or in the midst of one. */
const IMPORTED = /(?:^\s*(?:import|export)\b(?:[^"'`;]*?\bfrom)?\s*|\bimport\s*\(\s*)["'\x60]([^"'\x60\n]+)["'\x60]/gm;

/** The release all of it is of: the one the home's own programs are built as. */
const RELEASE = /^\[workspace\.package\]\n(?:(?!\[).*\n)*?version = "([^"\n]+)"$/m.exec(await readFile(new URL("../../Cargo.toml", import.meta.url), "utf8"))?.[1];
if (!RELEASE) throw new Error("Cargo.toml names no release");

/** What every ring is bundled as. */
const BUNDLED = { bundle: true, minify: true, target: "es2023", legalComments: "none", banner: { js: "// SPDX-License-Identifier: Apache-2.0\n// Copyright 2026 CYFR Works Inc." }, metafile: true, write: false, logLevel: "silent" };

/**
 * What a ring holds that it may not. A ring is made of its own files, and
 * the application of npm packages beside: whatever else was bundled, by
 * whichever way it was named, is wrong. What is imported for its types
 * alone is in no bundle, and is read from the source.
 */
async function strays(root, ring, metafile) {
  const isApp = ring === "app";
  const mayHold = (file) => file.startsWith(`${ring}/src/`) || (isApp && file.startsWith("node_modules/"));
  const wrong = Object.keys(metafile.inputs)
    .map((file) => (file.startsWith("gathered:") ? relative(root, file.slice("gathered:".length)) : file))
    .filter((file) => !mayHold(file))
    .map((file) => `${ring}/ bundles ${file}`);
  if (isApp) {
    for (const [from, { imports }] of Object.entries(metafile.inputs)) {
      if (!from.startsWith("app/src/") || from === TAURI_ADAPTER) continue;
      for (const { original, path } of imports) {
        if (TAURI_API.test(original ?? "") || path.startsWith("node_modules/@tauri-apps/api/")) wrong.push(`${from} imports ${original ?? path}`);
      }
    }
  }
  const language = isApp ? /\.[cm]?[jt]sx?$/ : /\.ts$/;
  for (const { path, text } of await sources(root, `${ring}/src/`, language)) {
    const from = relative(root, path);
    for (const [, named] of text.matchAll(IMPORTED)) {
      const file = named.startsWith(".") ? relative(root, resolve(dirname(path), named)) : undefined;
      const tauri = TAURI_API.test(named) && from !== TAURI_ADAPTER;
      if (tauri || (file === undefined ? !isApp && !named.startsWith("gathered:") : !file.startsWith(`${ring}/src/`))) wrong.push(`${from} imports ${named}`);
    }
  }
  return wrong;
}

/** The kernel's script, one file read whole. */
async function kernelScript(root) {
  const { outputFiles, metafile } = await bundle({ ...BUNDLED, absWorkingDir: root, entryPoints: ["kernel/src/main.ts"], format: "iife", plugins: [styleText, gathered], define: { CYFR_RELEASE: JSON.stringify(RELEASE) } });
  const wrong = await strays(root, "kernel", metafile);
  if (wrong.length > 0) throw new Error(`out of its ring:\n${[...new Set(wrong)].join("\n")}`);
  return outputFiles[0].contents;
}

/**
 * The application's scripts, from its `src/main.ts`, in pieces: `app.js`
 * and what it reads as it begins, and the pieces that wait for an import
 * that asks for them. What draws 3D is among those that wait. Every piece is
 * held to the application's ring and to naming no way to a network, and all
 * of them together to the inventory.
 */
async function application(root) {
  const naming = new Map();
  const { outputFiles, metafile } = await bundle({ ...BUNDLED, absWorkingDir: root, entryPoints: { app: "app/src/main.ts" }, outdir: "app/out", format: "esm", splitting: true, chunkNames: "[name]-[hash]", loader: { ".wasm": "binary" }, define: marked, plugins: [makers(root, naming)] });
  const wrong = await strays(root, "app", metafile);
  const named = (path) => path.slice(path.lastIndexOf("/") + 1);
  const files = Object.fromEntries(outputFiles.map(({ path, contents }) => [named(path), contents]));
  const code = outputFiles.map(({ text }) => text).join("\n");
  wrong.push(...NETWORK.filter((name) => code.includes(mark(name))).map((name) => `app/ reaches a network by ${name}`));

  // What a page reads as it opens: the entry, and every piece it imports without waiting.
  const first = new Set();
  const reads = (output) => {
    if (first.has(output)) return;
    first.add(output);
    for (const { path, kind } of metafile.outputs[output].imports) if (kind === "import-statement") reads(path);
  };
  reads("app/out/app.js");
  for (const output of first) if (Object.keys(metafile.outputs[output].inputs).some((file) => file.startsWith(WAITS))) wrong.push(`app/ reads ${WAITS.slice(0, -1)} at the start, in ${named(output)}`);

  // The inventory: every module and every worker's source that is bundled, by its digest, and no other; and each file that may make one.
  const pinned = JSON.parse(await readFile(join(root, "app/inventory.json"), "utf8"));
  const held = { wasm: [], workers: [] };
  const bundled = Object.keys(metafile.inputs).sort();
  for (const [kind, names] of Object.entries(MAKERS)) {
    const what = kind === "wasm" ? "module" : "worker";
    const listed = Array.isArray(pinned[kind]) ? pinned[kind] : [];
    for (const path of bundled.filter((file) => inventoried(file) === kind)) {
      const digest = sha256(await readFile(join(root, path)));
      const entry = listed.find((one) => one.path === path);
      if (!entry) wrong.push(`app/ bundles ${path}, which its inventory does not list`);
      else if (entry.sha256 !== digest) wrong.push(`app/ bundles ${path} as ${digest}, and its inventory lists ${entry.sha256}`);
      else held[kind].push({ path, sha256: digest, by: Array.isArray(entry.by) ? entry.by : [] });
    }
    for (const { path } of listed) if (!bundled.includes(path)) wrong.push(`app/'s inventory lists ${path}, which is not bundled`);
    // Who may make one: the files its entries name, each of which is bundled. Where the inventory lists none of the kind, nobody.
    const may = new Set(held[kind].flatMap(({ by }) => by));
    for (const file of may) if (!bundled.includes(file)) wrong.push(`app/'s inventory lets ${file} make a ${what}, and it is not bundled`);
    for (const [file, named] of naming) {
      for (const name of names.filter((one) => named.includes(one))) {
        if (held[kind].length === 0) wrong.push(`app/ names ${name} in ${file}, and its inventory lists no ${what}`);
        else if (!may.has(file)) wrong.push(`app/ names ${name} in ${file}, which its inventory lets make no ${what}`);
      }
    }
  }
  if (wrong.length > 0) throw new Error(`out of its ring:\n${[...new Set(wrong)].join("\n")}`);
  return { files, first: [...first].map(named).sort(), inventory: held };
}

/** Every TypeScript file under `directory`. */
async function sources(root, directory, language = /\.ts$/) {
  const found = (await readdir(join(root, directory), { recursive: true, withFileTypes: true })).filter((entry) => entry.isFile() && language.test(entry.name));
  return Promise.all(found.map(async ({ parentPath, name }) => ({ path: join(parentPath, name), text: await readFile(join(parentPath, name), "utf8") })));
}

/** Builds everything under `root` into `out`, and resolves to the manifest it wrote. */
export async function build(out = join(ROOT, "dist/"), root = ROOT) {
  const at = (path) => join(root, path);
  const [kernel, app, appStyle, appPage, nunito, nunitoLicense, kernelPage, kernelSource] = await Promise.all([
    kernelScript(root),
    application(root),
    readFile(at("app/static/app.css"), "utf8").then((css) => transform(css, { loader: "css", minify: true })),
    readFile(at("app/static/index.html")),
    readFile(at("app/static/nunito.woff2")),
    readFile(at("app/static/OFL.txt")),
    readFile(at("kernel/static/index.html"), "utf8"),
    sources(root, "kernel/src/"),
  ]);
  const kernelLines = kernelSource.filter(({ path }) => !path.startsWith(at(GENERATED))).reduce((total, { text }) => total + text.split("\n").length - 1, 0);
  const appFiles = { ...app.files, "app.css": Buffer.from(appStyle.code), "index.html": appPage, "nunito.woff2": nunito, "inventory.json": Buffer.from(`${JSON.stringify(app.inventory, null, 2)}\n`) };
  const appNames = Object.keys(appFiles).sort();
  const appHash = hashOf(...appNames.flatMap((name) => [name, appFiles[name]]));
  const weighs = (names) => names.reduce((total, name) => total + gzipped(appFiles[name]), 0);
  const waiting = appNames.filter((name) => name.endsWith(".js") && !app.first.includes(name));

  const manifest = {
    kernel: {
      document: "index.html",
      account_directory: "{{account_directory}}",
      script: `_k/${hashOf(kernel)}.js`,
      gzip_bytes: gzipped(kernel),
      source_lines: kernelLines,
    },
    app: { hash: appHash, root: `_app/${appHash}/`, files: appNames, first: app.first, gzip_bytes: weighs([...app.first, "app.css", "index.html", "nunito.woff2"]), waiting, waiting_gzip_bytes: weighs(waiting) },
  };
  const over = [
    [manifest.kernel.gzip_bytes, KERNEL_GZIP_BYTES, "the kernel's script, gzipped bytes, which stay under it", true],
    [manifest.kernel.source_lines, KERNEL_LINES, "the kernel's source written by hand, lines"],
    [manifest.app.gzip_bytes, APP_GZIP_BYTES, "what the application reads as it opens, gzipped bytes"],
    [manifest.app.waiting_gzip_bytes, APP_LAZY_GZIP_BYTES, "what of the application waits until it is asked for, gzipped bytes"],
  ].filter(([is, most, , strictly]) => (strictly ? is >= most : is > most));
  if (over.length > 0) {
    throw new Error(over.map(([is, most, what]) => `over budget: ${what}: ${is} of ${most}`).join("\n"));
  }

  await rm(out, { recursive: true, force: true });
  await mkdir(`${out}/_k`, { recursive: true });
  await mkdir(`${out}/${manifest.app.root}`, { recursive: true });
  await Promise.all([
    writeFile(`${out}/index.html`, kernelPage.replace("{{kernel_script}}", manifest.kernel.script)),
    writeFile(`${out}/${manifest.kernel.script}`, kernel),
    ...Object.entries(appFiles).map(([name, bytes]) => writeFile(`${out}/${manifest.app.root}${name}`, bytes)),
    // The font's license accompanies the bundle outside the served files.
    writeFile(`${out}/OFL.txt`, nunitoLicense),
    writeFile(`${out}/manifest.json`, `${JSON.stringify(manifest, null, 2)}\n`),
  ]);
  return manifest;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const started = performance.now();
  const { kernel, app } = await build();
  const kB = (bytes) => `${(bytes / 1000).toFixed(2)} kB`;
  console.log(`kernel  ${kernel.script}  ${kB(kernel.gzip_bytes)} gzip of ${kB(KERNEL_GZIP_BYTES)}, ${kernel.source_lines} lines of ${KERNEL_LINES}`);
  console.log(`app     ${app.root}  ${kB(app.gzip_bytes)} gzip of ${kB(APP_GZIP_BYTES)} at the start, ${kB(app.waiting_gzip_bytes)} gzip of ${kB(APP_LAZY_GZIP_BYTES)} waiting in ${app.waiting.length}`);
  console.log(`built in ${Math.round(performance.now() - started)} ms`);
}
