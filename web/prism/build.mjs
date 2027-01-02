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
// and beside it into native/, for the desktop app and no home, which has both
// in its own program (apps/prism/shell/tauri.conf.json):
//
//   native/app.html             the application's document, with the same
//                               files beside it as a home serves
//   native/system.html          the system document
//   native/system.js            that document's script
//   licences.json               whose each part of others is, for the list that
//                               a package of that app has
//
// The kernel document names its account directory as the one token
// {{account_directory}}, which a home writes its own into, HTML-escaped.
// The application is held to its budgets here, and each ring to what it
// may import: a build over one, or past the other, fails. The application
// is built in pieces: what draws 3D waits in a piece of its own, and so does
// what keeps the screen of a terminal. No
// piece names a way to a network, or holds a module or a worker its
// inventory does not list.
//
//   node build.mjs

import { createHash } from "node:crypto";
import { mkdir, readFile, readdir, rm, writeFile } from "node:fs/promises";
import { dirname, join, relative, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { gzipSync } from "node:zlib";

import { build as bundle, transform } from "esbuild";

import { drawings } from "./drawings.mjs";

const ROOT = fileURLToPath(new URL(".", import.meta.url));

/** The most the application may be, gzipped: what a page reads as it opens, and what waits until it is asked for. */
export const APP_GZIP_BYTES = 300_000;
export const APP_LAZY_GZIP_BYTES = 800_000;
/** The packages that draw 3D and keep the screen of a terminal: nothing of either is read at the start. */
const WAITS = ["node_modules/three/", "node_modules/@xterm/"];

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

/** What the faces of a crew are drawn from: `drawings:`, read from the seed (`drawings.mjs`). */
const DRAWN = "drawings:seed";
const drawn = {
  name: "drawings",
  setup(build) {
    build.onResolve({ filter: /^drawings:$/ }, () => ({ path: "seed", namespace: "drawings" }));
    build.onLoad({ filter: /.*/, namespace: "drawings" }, async () => ({ loader: "json", contents: JSON.stringify(await drawings()) }));
  },
};

/**
 * What reaches a network from a page, by each name the application's code
 * could call it by. A frame's policy is what stops one. That none is written
 * is held here, in the application and in every package it bundles.
 */
const NETWORK = ["fetch", "WebSocket", "EventSource", "XMLHttpRequest", "WebTransport", "RTCPeerConnection", "navigator.sendBeacon"];
/** What keeps something in a browser past the page, in the same way: what the application keeps, its home does. */
const STORAGE = ["localStorage", "sessionStorage", "indexedDB", "caches", "cookieStore", "openDatabase", "document.cookie", "navigator.storage"];
const OWNERS = ["", "window.", "self.", "globalThis.", "top.", "parent.", "frames."];
const mark = (name) => `__reaches_${name.replace(".", "_")}__`;
const marked = Object.fromEntries([...NETWORK, ...STORAGE].flatMap((name) => OWNERS.map((owner) => [`${owner}${name}`, mark(name)])));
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

/** What reaches the desktop app's host, and the one file of each ring that may read from it. What the framework puts in a page is named there and nowhere else. */
const NATIVE = "shared/src/native.ts";
const ADAPTERS = ["app/src/host/tauri.ts", "kernel/src/system.ts"];
const INTERNALS = "__TAURI";
/** What reads text as markup, by each name a source could call it by. No engine the app runs on stops all of them, so none is written. */
const MARKUP = /\b(?:(?:inner|outer)HTML|insertAdjacentHTML|insertHTML|setHTML(?:Unsafe)?|parseHTMLUnsafe|createContextualFragment|DOMParser|srcdoc|document\.write(?:ln)?)\b/;

/** An import as it is written: at the start of a line, for its types alone or not, or in the midst of one. */
const IMPORTED = /(?:^\s*(?:import|export)\b(?:[^"'`;]*?\bfrom)?\s*|\bimport\s*\(\s*)["'\x60]([^"'\x60\n]+)["'\x60]/gm;

/** The release all of it is of: the one the home's own programs are built as. */
const RELEASE = /^\[workspace\.package\]\n(?:(?!\[).*\n)*?version = "([^"\n]+)"$/m.exec(await readFile(new URL("../../Cargo.toml", import.meta.url), "utf8"))?.[1];
if (!RELEASE) throw new Error("Cargo.toml names no release");

/** What every ring is bundled as. */
const BUNDLED = { bundle: true, minify: true, target: "es2023", legalComments: "none", banner: { js: "// SPDX-License-Identifier: Apache-2.0\n// Copyright 2026 CYFR Works Inc." }, metafile: true, write: false, logLevel: "silent" };

/** What a package has in it that is another maker's, by where it lies there. */
const BROUGHT = {
  "node_modules/three/examples/jsm/libs/basis/": { name: "Basis Universal, with Zstandard", licence: "Apache-2.0 AND BSD-3-Clause", from: "https://github.com/BinomialLLC/basis_universal", texts: ["licences/basis.txt", "../../LICENSES/Apache-2.0.txt", "licences/zstd.txt"] },
  "node_modules/@xterm/": { name: "Visual Studio Code, in @xterm", licence: "MIT", from: "https://github.com/microsoft/vscode", texts: ["licences/vscode.txt"] },
};
/** The terms of a package that brings none itself. */
const TERMS = { "@xterm/headless": ["licences/xterm.txt"] };

/** Whose everything is that `bundled` has of others here, with its terms, for the desktop app's list (apps/prism/package/licences.py). */
async function parts(bundled) {
  const read = (path) => readFile(join(ROOT, path), "utf8");
  const others = bundled.filter((file) => file.startsWith("node_modules/"));
  // A module is compiled of a source that no package's own licence speaks of.
  const brought = (file) => Object.keys(BROUGHT).find((at) => file.startsWith(at));
  for (const file of others) if (file.endsWith(".wasm") && !brought(file)) throw new Error(`nobody says whose ${file} is`);
  const packages = [...new Set(others.map((file) => /^node_modules\/(?:@[^/]+\/)?[^/]+/.exec(file)[0]))].sort();
  const npm = await Promise.all(
    packages.map(async (at) => {
      const { name, version, license } = JSON.parse(await read(`${at}/package.json`));
      const terms = (await readdir(join(ROOT, at))).filter((file) => /^(?:licen[cs]e|copying|notice)(?:\.|$)/i.test(file)).sort();
      return { name, version, licence: license ?? "", from: `https://www.npmjs.com/package/${name}/v/${version}`, texts: await Promise.all([...terms.map((file) => `${at}/${file}`), ...(terms.length > 0 ? [] : (TERMS[name] ?? []))].map(read)) };
    }),
  );
  const held = [...new Set(others.map(brought).filter(Boolean))].map((at) => BROUGHT[at]);
  const font = { name: "Nunito", licence: "OFL-1.1", from: "https://github.com/googlefonts/nunito", texts: ["app/static/OFL.txt"] };
  const beside = await Promise.all([...held, font].map(async (one) => ({ ...one, version: "", texts: await Promise.all(one.texts.map(read)) })));
  return [...npm, ...beside];
}

/** What both rings read from. It reads from nothing itself. */
const SHARED = "shared/src/";

/** What of `text`, the source `from`, reads text as markup. */
const markup = (from, text) => (MARKUP.exec(text) ?? []).map((name) => `${from} names ${name}`);

/**
 * What a ring holds that it may not. A ring is made of its own files and of
 * what both share, and the application of npm packages and of the seed's drawings beside: whatever else
 * was bundled, by whichever way it was named, is wrong. What is imported for its types
 * alone is in no bundle, and is read from the source.
 */
async function strays(root, ring, metafile) {
  const isApp = ring === "app";
  const isIts = (file) => file.startsWith(`${ring}/src/`) || file.startsWith(SHARED);
  const mayHold = (file) => isIts(file) || (isApp && (file === DRAWN || file.startsWith("node_modules/")));
  const wrong = Object.keys(metafile.inputs)
    .map((file) => (file.startsWith("gathered:") ? relative(root, file.slice("gathered:".length)) : file))
    .filter((file) => !mayHold(file))
    .map((file) => `${ring}/ bundles ${file}`);
  for (const [from, { imports }] of Object.entries(metafile.inputs)) {
    if (!ADAPTERS.includes(from) && imports.some(({ path }) => path === NATIVE)) wrong.push(`${from} imports ${NATIVE}`);
  }
  const language = isApp ? /\.[cm]?[jt]sx?$/ : /\.ts$/;
  for (const { path, text } of await sources(root, `${ring}/src/`, language)) {
    const from = relative(root, path);
    if (text.includes(INTERNALS)) wrong.push(`${from} names ${INTERNALS}`);
    wrong.push(...markup(from, text));
    for (const [, named] of text.matchAll(IMPORTED)) {
      const file = named.startsWith(".") ? relative(root, resolve(dirname(path), named)) : undefined;
      if ((file === NATIVE && !ADAPTERS.includes(from)) || (file === undefined ? !isApp && !named.startsWith("gathered:") : !isIts(file))) wrong.push(`${from} imports ${named}`);
    }
  }
  for (const { path, text } of await sources(root, SHARED)) {
    const from = relative(root, path);
    if (from !== NATIVE && text.includes(INTERNALS)) wrong.push(`${from} names ${INTERNALS}`);
    wrong.push(...markup(from, text));
    for (const [, named] of text.matchAll(IMPORTED)) wrong.push(`${from} imports ${named}`);
  }
  return wrong;
}

/** A script of the kernel's from its `entry`, one file read whole: the document a home serves (`main.ts`), or the desktop app's system document (`system.ts`). */
async function kernelScript(root, entry) {
  const { outputFiles, metafile } = await bundle({ ...BUNDLED, absWorkingDir: root, entryPoints: [`kernel/src/${entry}`], format: "iife", plugins: [styleText, gathered], define: { CYFR_RELEASE: JSON.stringify(RELEASE) } });
  const wrong = await strays(root, "kernel", metafile);
  if (wrong.length > 0) throw new Error(`out of its ring:\n${[...new Set(wrong)].join("\n")}`);
  return outputFiles[0].contents;
}

/**
 * The application's scripts, from its `src/main.ts`, in pieces: `app.js`
 * and what it reads as it begins, and the pieces that wait for an import
 * that asks for them. What draws 3D and what keeps the screen of a terminal are among those that wait. Every piece is
 * held to the application's ring and to naming no way to a network or a browser's storage, and all
 * of them together to the inventory.
 */
async function application(root) {
  const naming = new Map();
  const { outputFiles, metafile } = await bundle({ ...BUNDLED, absWorkingDir: root, entryPoints: { app: "app/src/main.ts" }, outdir: "app/out", format: "esm", splitting: true, chunkNames: "[name]-[hash]", loader: { ".wasm": "binary" }, define: { ...marked, CYFR_RELEASE: JSON.stringify(RELEASE) }, plugins: [makers(root, naming), drawn] });
  const wrong = await strays(root, "app", metafile);
  const named = (path) => path.slice(path.lastIndexOf("/") + 1);
  const files = Object.fromEntries(outputFiles.map(({ path, contents }) => [named(path), contents]));
  const code = outputFiles.map(({ text }) => text).join("\n");
  wrong.push(...NETWORK.filter((name) => code.includes(mark(name))).map((name) => `app/ reaches a network by ${name}`));
  wrong.push(...STORAGE.filter((name) => code.includes(mark(name))).map((name) => `app/ keeps something in the browser by ${name}`));

  // What a page reads as it opens: the entry, and every piece it imports without waiting.
  const first = new Set();
  const reads = (output) => {
    if (first.has(output)) return;
    first.add(output);
    for (const { path, kind } of metafile.outputs[output].imports) if (kind === "import-statement") reads(path);
  };
  reads("app/out/app.js");
  for (const output of first) for (const waits of WAITS) if (Object.keys(metafile.outputs[output].inputs).some((file) => file.startsWith(waits))) wrong.push(`app/ reads ${waits.slice(0, -1)} at the start, in ${named(output)}`);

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
  return { files, first: [...first].map(named).sort(), inventory: held, bundled };
}

/** Every TypeScript file under `directory`. */
async function sources(root, directory, language = /\.ts$/) {
  const found = (await readdir(join(root, directory), { recursive: true, withFileTypes: true })).filter((entry) => entry.isFile() && language.test(entry.name));
  return Promise.all(found.map(async ({ parentPath, name }) => ({ path: join(parentPath, name), text: await readFile(join(parentPath, name), "utf8") })));
}

/** The application whole, the same on both hosts: its document, each file that reads beside it by its name, which of them it reads at the start, its inventory, the license of its font, and every file it is bundled of. */
async function applied(root) {
  const at = (path) => join(root, "app/static", path);
  const [{ files, first, inventory, bundled }, style, page, nunito, license] = await Promise.all([
    application(root),
    readFile(at("app.css"), "utf8").then((css) => transform(css, { loader: "css", minify: true })),
    readFile(at("index.html")),
    readFile(at("nunito.woff2")),
    readFile(at("OFL.txt")),
  ]);
  return { page, files: { ...files, "app.css": Buffer.from(style.code), "nunito.woff2": nunito }, first, inventory: Buffer.from(`${JSON.stringify(inventory, null, 2)}\n`), license, bundled };
}

/** Builds everything a home serves under `root` into `out`, and resolves to the manifest it wrote. */
export async function build(out = join(ROOT, "dist/"), root = ROOT, applying = applied(root)) {
  const [kernel, app, kernelPage] = await Promise.all([kernelScript(root, "main.ts"), applying, readFile(join(root, "kernel/static/index.html"), "utf8")]);
  const appFiles = { ...app.files, "index.html": app.page, "inventory.json": app.inventory };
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
    },
    app: { hash: appHash, root: `_app/${appHash}/`, files: appNames, first: app.first, gzip_bytes: weighs([...app.first, "app.css", "index.html", "nunito.woff2"]), waiting, waiting_gzip_bytes: weighs(waiting) },
  };
  const over = [
    [manifest.app.gzip_bytes, APP_GZIP_BYTES, "what the application reads as it opens, gzipped bytes"],
    [manifest.app.waiting_gzip_bytes, APP_LAZY_GZIP_BYTES, "what of the application waits until it is asked for, gzipped bytes"],
  ].filter(([is, most]) => is > most);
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
    writeFile(`${out}/OFL.txt`, app.license),
    writeFile(`${out}/manifest.json`, `${JSON.stringify(manifest, null, 2)}\n`),
  ]);
  return manifest;
}

/** Builds the desktop app's two documents under `root` into `out`, and resolves to the system document's script. */
export async function native(out = join(ROOT, "native/"), root = ROOT, applying = applied(root)) {
  const [script, page, app] = await Promise.all([kernelScript(root, "system.ts"), readFile(join(root, "kernel/static/system.html")), applying]);
  const files = { ...app.files, "app.html": app.page, "OFL.txt": app.license, "system.html": page, "system.js": script };
  await rm(out, { recursive: true, force: true });
  await mkdir(out, { recursive: true });
  await Promise.all(Object.entries(files).map(([name, bytes]) => writeFile(join(out, name), bytes)));
  return script;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const started = performance.now();
  const applying = applied(ROOT);
  const [{ kernel, app }, script, { bundled }] = await Promise.all([build(undefined, undefined, applying), native(undefined, undefined, applying), applying]);
  await writeFile(join(ROOT, "licences.json"), `${JSON.stringify(await parts(bundled), null, 1)}\n`);
  const kB = (bytes) => `${(bytes / 1000).toFixed(2)} kB`;
  console.log(`kernel  ${kernel.script}  ${kB(kernel.gzip_bytes)} gzip`);
  console.log(`app     ${app.root}  ${kB(app.gzip_bytes)} gzip of ${kB(APP_GZIP_BYTES)} at the start, ${kB(app.waiting_gzip_bytes)} gzip of ${kB(APP_LAZY_GZIP_BYTES)} waiting in ${app.waiting.length}`);
  console.log(`system  native/system.js  ${kB(gzipped(script))} gzip`);
  console.log(`built in ${Math.round(performance.now() - started)} ms`);
}
