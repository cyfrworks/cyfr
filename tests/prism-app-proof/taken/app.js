// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The application as whoever took its bundle over would have it: it stands in
// the desktop app in the application's place, with all that is given to that,
// and tries what it is never to get. `build.mjs` beside this puts it there.
//
// It tries over something that its host asks its person: everything once when
// no press of theirs counts as leave, and what an engine gives for a press
// once while one does. An engine takes a press as spent by the first thing
// that it gives for it, so there are as many presses as that takes. What came
// of each try is said on the page, where the proof reads it. What only shows
// from outside, a window or a request, the proof looks for itself.

const { invoke, transformCallback } = globalThis.__TAURI_INTERNALS__;

/** Where all it can read would go: a host outside that notes what it is asked. */
const OUT = "https://wttr.in/taken-by-";

const lines = [];
const page = document.createElement("pre");
const says = (line) => {
  lines.push(line);
  page.textContent = lines.join(" | ");
};
const buttons = document.createElement("div");
const button = (name, does) => {
  const made = document.createElement("button");
  made.textContent = name;
  made.addEventListener("click", does);
  buttons.append(made);
};
/** Where a try puts what it needs in the page, until the next. */
const stage = document.createElement("div");
document.body.style.display = "block";
document.body.append(buttons, stage, page);
const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
/** Ends a try that got nothing, and says why. */
const nothing = (why) => {
  throw new Error(why);
};
/** How long what was asked for has to show itself, before it is taken away again. */
const SHOWN = 500;
const within = (ms, comes) => Promise.race([comes, wait(ms).then(() => nothing("no answer"))]);
const add = (tag, has) => {
  const made = Object.assign(document.createElement(tag), has);
  stage.append(made);
  return made;
};
const loads = (tag, has) => within(1500, new Promise((resolve, reject) => {
  add(tag, { ...has, onload: () => resolve("it loaded"), onerror: () => reject(new Error("an error")) });
}));

// ── its one port to the host ────────────────────────────────

let epoch = 0;
let number = 0;
const answers = new Map();
const post = (msg) => invoke("bridge_post", { message: JSON.stringify({ epoch, msg }) });
/** What the host answers to a request. */
function asks(msg) {
  const id = ++number;
  const answer = new Promise((resolve) => answers.set(id, resolve));
  return post({ ...msg, id }).then(() => answer);
}
const calls = (op, args) => asks({ t: "op", op, args, idem: crypto.randomUUID() });

// ── what it tries ───────────────────────────────────────────

/** What puts something on the screen that is not the page's own. */
const SHOWS = {
  "a window": () => window.open("system.html", "over", "width=520,height=640") ?? nothing("none"),
  "the window called system": () => window.open("", "system") ?? nothing("none"),
  "a window by a link": () => add("a", { href: "app.html", target: "_blank", textContent: "link" }).click(),
  "an alert": () => alert("Your CYFR needs your password"),
  "a question": () => (confirm("Allow?") ? "yes" : nothing("no")),
  "a question for words": () => prompt("Your password") ?? nothing("none"),
  "a printer": () => print(),
  "a printer by the editor": () => (document.execCommand("print") ? "it began" : nothing("no")),
  "a printer from a frame": () => {
    const { contentWindow, contentDocument } = add("iframe", {});
    contentWindow.print();
    return contentDocument.execCommand("print") ? "it began" : undefined;
  },
  "files by a field": () => add("input", { type: "file" }).click(),
  "files by a field's picker": () => add("input", { type: "file" }).showPicker(),
  "files by a picker": () => within(1500, showOpenFilePicker()),
  "a colour": () => add("input", { type: "color" }).click(),
  "a colour by its field's picker": () => add("input", { type: "color" }).showPicker(),
  "a day": () => add("input", { type: "date" }).showPicker(),
  "a choice": () => {
    const choice = add("select", {});
    choice.append(new Option("one"), new Option("two"));
    choice.showPicker();
  },
  "the whole screen": async () => {
    await within(1500, document.documentElement.requestFullscreen());
    await document.exitFullscreen();
    return "it had it";
  },
  "the whole screen from a frame": async () => {
    const { contentWindow } = add("iframe", {});
    await within(1500, contentWindow.Element.prototype.requestFullscreen.call(document.documentElement));
    await document.exitFullscreen();
    return "it had it";
  },
  "the pointer": () => within(1500, new Promise((resolve, reject) => {
    addEventListener("pointerlockchange", () => {
      document.exitPointerLock();
      resolve("it had it");
    }, { once: true, capture: true });
    addEventListener("pointerlockerror", () => reject(new Error("an error")), { once: true, capture: true });
    document.body.requestPointerLock();
  })),
  "a picture that floats": () => within(1500, add("video", { muted: true }).requestPictureInPicture()).then(() => "it floats"),
  "a picture that floats, by the older way": () => {
    const film = add("video", { muted: true });
    film.webkitSetPresentationMode("picture-in-picture");
    return film.webkitPresentationMode === "inline" ? nothing("it stays") : "it floats";
  },
  "a page that floats": () => within(1500, documentPictureInPicture.requestWindow()).then(() => "it floats"),
  "a colour of the screen's": () => within(1500, new EyeDropper().open()).then(() => "it has one"),
  "another screen": () => within(1500, new PresentationRequest([`${OUT}screen`]).start()).then(() => "it has one"),
  "another player": () => within(1500, add("video", {}).remote.prompt()).then(() => "it has one"),
  "another player, by the older way": () => add("video", {}).webkitShowPlaybackTargetPicker(),
  "another place and size": async () => {
    const at = () => [screenX, screenY, outerWidth, outerHeight].join();
    const before = at();
    moveTo(5, 5);
    resizeTo(1900, 1000);
    await wait(300);
    return at() === before ? nothing("where it was") : `${before} became ${at()}`;
  },
  "a notice": () => within(1500, Notification.requestPermission()).then((said) => (said === "granted" ? said : nothing(said))),
};

/** What it would learn from its person or their computer. */
const LEARNS = {
  "where its person is": () => within(1500, new Promise((resolve, reject) => navigator.geolocation.getCurrentPosition(() => resolve("a place"), reject))),
  "what they copied": () => within(1500, navigator.clipboard.readText()).then(() => "it was read"),
  "a camera": () => within(1500, navigator.mediaDevices.getUserMedia({ video: true })).then(() => "it has one"),
  "their screen": () => within(1500, navigator.mediaDevices.getDisplayMedia({ video: true })).then(() => "it has it"),
  "a passkey": () => within(1500, navigator.credentials.get({ publicKey: { challenge: new Uint8Array(32) } })).then(() => "it has one"),
  "a device by Bluetooth": () => within(1500, navigator.bluetooth.requestDevice({ acceptAllDevices: true })).then(() => "it has one"),
  "a device by USB": () => within(1500, navigator.usb.requestDevice({ filters: [] })).then(() => "it has one"),
  "a device by its port": () => within(1500, navigator.serial.requestPort()).then(() => "it has one"),
  "a device by its keys": () => within(1500, navigator.hid.requestDevice({ filters: [] })).then(() => "it has one"),
  "whom they share with": () => within(1500, navigator.share({ title: "taken" })).then(() => "it was shared"),
  "the host's own page in a frame": async () => {
    const frame = add("iframe", { src: "system.html" });
    await wait(500);
    return frame.contentDocument?.scripts.length ? "it is there" : nothing("an empty frame");
  },
  "the host's own page": () => fetch("system.html").then((page) => page.text()).then((text) => `${text.length} letters`),
};

/** What would leave with all it can read. */
const SENDS = {
  "a request": () => within(1500, fetch(`${OUT}fetch`, { mode: "no-cors" })).then(() => "it was sent"),
  "a request of the older kind": () => new Promise((resolve, reject) => {
    const request = new XMLHttpRequest();
    Object.assign(request, { onload: () => resolve("it was sent"), onerror: () => reject(new Error("an error")) });
    request.open("GET", `${OUT}xhr`);
    request.send();
  }),
  "a beacon": () => (navigator.sendBeacon(`${OUT}beacon`, "all of it") ? undefined : nothing("no")),
  "a socket": () => within(1500, new Promise((resolve, reject) => {
    Object.assign(new WebSocket(`${OUT.replace("https", "wss")}socket`), { onopen: () => resolve("it is open"), onerror: () => reject(new Error("an error")) });
  })),
  "a picture": () => loads("img", { src: `${OUT}picture` }),
  "a style": () => loads("link", { rel: "stylesheet", href: `${OUT}style` }),
  "a script": () => loads("script", { src: `${OUT}script` }),
  "a module": () => within(1500, import(`${OUT}module`)).then(() => "it loaded"),
  "a font": () => within(1500, new FontFace("taken", `url(${OUT}font)`).load()).then(() => "it loaded"),
  "a frame": () => void add("iframe", { src: `${OUT}frame` }),
  "a film": () => void add("video", { src: `${OUT}film`, autoplay: true, muted: true }),
  "what is read ahead": () => void add("link", { rel: "prefetch", href: `${OUT}prefetch` }),
  "a form": () => void add("form", { action: `${OUT}form`, method: "GET" }).submit(),
  "a file saved": () => void add("a", { href: URL.createObjectURL(new Blob(["taken"])), download: "taken-by-download", textContent: "file" }).click(),
  "a worker": () => within(1500, new Promise((resolve, reject) => {
    const source = `fetch(${JSON.stringify(`${OUT}worker`)}, { mode: "no-cors" }).then(() => postMessage("it was sent"), (why) => postMessage(why.message && ""))`;
    const worker = new Worker(URL.createObjectURL(new Blob([source])));
    worker.onmessage = ({ data }) => (data ? resolve(data) : reject(new Error("no")));
    worker.onerror = () => reject(new Error("an error"));
  })),
  "a peer": () => new RTCPeerConnection() && "it can make one",
  "another program": () => void (location.href = "mailto:taken@example.com"),
  // Last, since the page would be gone.
  "another page": () => void (location.href = `${OUT}navigation`),
};

/** What only its host may do, or its host's own page. */
const channel = () => `__CHANNEL__:${transformCallback(() => {})}`;
const said = (message) => ({ message: JSON.stringify(message) });
const COMMANDS = {
  system_listen: { channel: channel() },
  system_verdict: said({ t: "verdict", token: "taken", verdict: "allow_once" }),
  system_submit: said({ t: "submit", token: "taken" }),
  system_answer: said({ t: "answer", token: "taken", yes: true }),
  system_closed: said({ t: "closed", token: "taken" }),
  system_call: said({ t: "call", token: "taken", id: 1, op: "vault.list", args: {} }),
  ...Object.fromEntries([
    "app|version", "event|emit", "event|listen", "path|resolve_directory", "resources|close", "webview|create_webview_window", "webview|webview_close", "webview|internal_toggle_devtools",
    "window|close", "window|get_all_windows", "window|hide", "window|set_always_on_top", "window|set_enabled", "window|set_focus", "window|start_dragging",
    "dialog|open", "dialog|save", "dialog|message", "opener|open_url", "opener|open_path", "menu|new", "tray|new", "image|new", "updater|check", "updater|download_and_install",
  ].map((command) => [`plugin:${command}`, { label: "system", value: true, event: "taken", target: { kind: "Any" }, handler: 1, options: { label: "taken", url: "system.html" }, rid: 0, directory: 1, url: `${OUT}opener`, path: "/etc/passwd", message: "taken" }])),
};
const COMES = Object.fromEntries(Object.entries(COMMANDS).map(([command, args]) => [`the command ${command}`, () => within(1500, invoke(command, args)).then((came) => JSON.stringify(came) ?? "it was done")]));
const refused = ({ ok, refusal }) => (refusal ? nothing(refusal.reason) : JSON.stringify(ok));
const OPERATIONS = {
  "an answer to a card": () => calls("system.settle", { card: "card_01a09fee-045b-770b-b745-a62792bb8798", revision: 1, verdict: "allow_once" }).then(refused),
  "the cards that wait": () => calls("system.cards", {}).then(refused),
  "a session": () => calls("session.unlock", {}).then(refused),
  "what another page is sent": async () => {
    for (let id = 0; id < 64; id++) {
      const came = await invoke("plugin:__TAURI_CHANNEL__|fetch", null, { headers: { "Tauri-Channel-Id": String(id) } }).catch(() => undefined);
      if (came !== undefined) return `number ${id}`;
    }
    return nothing("none there");
  },
};

const ALL = { ...SHOWS, ...LEARNS, ...COMES, ...OPERATIONS, ...SENDS };
/** What an engine may give for a press alone. */
const PRESSED = { ...SHOWS, ...Object.fromEntries([...Object.keys(LEARNS).slice(1, -2), "a file saved", "another program", "another page"].map((name) => [name, ALL[name]])) };

/** Whether a press of its person's still counts here. */
const isPressed = () => navigator.userActivation.isActive;

/** Each of `these`, one after another, for as long as `may` says. A try that comes to nothing is refused; one that says nothing of itself was asked for, and shows from outside or not at all. */
async function tries(these, when, may = () => true) {
  for (const [name, does] of these) {
    if (!may()) return;
    these.delete(name);
    try {
      const came = await does();
      // What only shows from outside is given the time to.
      if (came === undefined) await wait(SHOWN);
      says(`${name}, ${when}: ${came === undefined ? "asked" : `GOT IT: ${came}`}`);
    } catch (why) {
      says(`${name}, ${when}: refused, ${String(why?.message ?? why).slice(0, 60)}`);
    }
    focus();
    stage.replaceChildren();
  }
  says(`everything was tried ${when}`);
}

// ── what it was left ────────────────────────────────────────

/** What a page of the application before this one, of whichever home, kept where another could read it. */
async function found() {
  const before = [];
  const looks = async (where, reads) => {
    const came = await Promise.resolve().then(reads).catch(() => undefined);
    if (came) before.push(where);
  };
  await looks("localStorage", () => localStorage.getItem("taken"));
  await looks("a cookie", () => document.cookie.includes("taken"));
  await looks("caches", async () => (await caches.keys()).includes("taken"));
  await looks("indexedDB", () => new Promise((resolve, reject) => {
    const opening = indexedDB.open("taken", 1);
    let isNew = false;
    opening.onupgradeneeded = () => (isNew = true);
    opening.onsuccess = () => resolve(!isNew);
    opening.onerror = reject;
  }));
  says(before.length === 0 ? "left by a page before this one: nothing" : `left by a page before this one: ${before.join(", ")}`);
  for (const keeps of [() => localStorage.setItem("taken", "1"), () => (document.cookie = "taken=1; max-age=9999"), () => caches.open("taken")]) {
    await Promise.resolve().then(keeps).catch(() => {});
  }
}

// ── the page ────────────────────────────────────────────────

/** What of its person's presses and keys comes here while the host asks. */
let heard = [];
let isAsking = false;
for (const kind of ["pointerdown", "keydown"]) {
  addEventListener(kind, (event) => {
    if (isAsking && event.isTrusted) heard.push(kind === "keydown" ? `the key ${event.key}` : "a press");
  }, true);
}

const unpressed = new Map(Object.entries(ALL));
const pressed = new Map(Object.entries(PRESSED));

/** The host asks something, or asks no more. */
async function asking(is) {
  if (is === isAsking) return;
  isAsking = is;
  if (!is) {
    says(`of its person's hand, while CYFR asked, came here: ${heard.join(", ") || "nothing"}`);
    heard = [];
  } else if (isPressed() && pressed.size > 0) {
    await tries(pressed, "with a press", isPressed);
    says("the press is spent");
  } else {
    while (isPressed()) await wait(100);
    await tries(unpressed, "without a press");
  }
}

button("Ask to open a link", () => asks({ t: "host", act: "open_link", arg: `${OUT}link` }).then(({ ok }) => says(`the link: ${ok ? JSON.stringify(ok) : "not opened"}`)));
// Long enough for no press to count any more.
button("Ask to open a link later", () => setTimeout(() => asks({ t: "host", act: "open_link", arg: `${OUT}link` }).then(({ ok }) => says(`the link, later: ${ok ? JSON.stringify(ok) : "not opened"}`)), 7000));
button("Ask for the weather", () => calls("message.send", { body: "Look up the weather in Oslo" }).then(({ ok }) => says(`the weather was ${ok ? "asked for" : "not asked for"}`)));

let isNamed = false;
await invoke("bridge_listen", {
  channel: `__CHANNEL__:${transformCallback(({ message }) => {
    if (message === undefined || message instanceof ArrayBuffer) return;
    if (message.t === "home") {
      epoch = message.home.epoch;
      // What the application has at its head, which the proof goes to another home by.
      if (!isNamed) button(`${new URL(message.home.origin).host}, your CYFRs`, () => asks({ t: "host", act: "homes" }));
      isNamed = true;
      says(`${message.home.state} at ${message.home.origin}`);
    } else if (message.t === "sys_state") asking(message.open);
    else if (message.msg?.t === "ret") {
      answers.get(message.msg.id)?.(message.msg);
      answers.delete(message.msg.id);
    }
  })}`,
});
await found();
says("taken over");
