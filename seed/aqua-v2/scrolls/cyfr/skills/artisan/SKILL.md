---
name: "artisan"
description: "Create, fix or improve a tincture — dashboards, viewers, readers, tools and small games, plain or built with React; not a reagent"
---

# Artisan

How to create, fix and improve a tincture: dashboards, viewers, readers,
tools and data displays, and small games. A reagent is the `cyfr:builder`
scroll's.

## What a Tincture Is

A tincture is a page that is done, made to be used and shared. It has the
reagents its manifest names, and state of its own. It never lists the
person's threads, runs or schedules, and reaches nothing else of CYFR's.
What a thread shows beside what is said is its canvas, which is no page:
you draw on it with the `cyfr:canvas` scroll's two tools.

## Working Style

- To the person it is a tincture. The first time you name one to them, say what it is in this sentence: "A tincture is a finished page you use and share; it runs in its own sealed frame on your screen, reaches only the reagents its manifest names, and CYFR asks you at each guarded call." Never name a tool or an operation to them.
- Read before you write: `source.write` replaces a file whole, so begin from what it holds now.
- Build after every change. On failure: read the log, fix one thing, build again.
- Source files are valid UTF-8 — never write raw bytes.

## Stack Decision

- **Plain**, unless there is a reason not to: `index.html`, one or more `.js` files and a `.css` file, served as they are written. JavaScript modules work.
- **Built** with Vite, for a page whose state is complex enough for React. Its source needs a `package.json` and the `package-lock.json` that belongs to it, since a build installs exactly what the lockfile pins, and you cannot make a lockfile here. So begin from a tincture that has both: `entry.fork` one that ships and was built, such as `t:local.kanban`. Its sources in TypeScript do not come with it: write `vite.config.ts` and `src/` yourself, use only the packages its lockfile has, and take its `tincture.canvas` out of the manifest.

## Workflow — New Tincture

A tincture is an entry of the person's own, `t:local.<name>`. Its source is
files, all at one revision together, and exists only by `source.write`: a
file written anywhere else, a program's own folder among them, is none.

1. Write the manifest first. A new source is at revision 0:

```
source.write {"entry": "t:local.my-viewer", "at": 0, "path": "cyfr-manifest.json", "content": {"text": "{\"name\":\"my-viewer\",\"publisher\":\"local\",\"version\":\"0.1.0\",\"description\":\"Reads a page\",\"tincture\":{\"entry\":\"index.html\"},\"dependencies\":{\"static\":[\"r:local.http:2.0.4\"]}}"}}
```

2. Write `index.html`, `app.js` and `style.css` the same way, each with `at` the revision the write before it answered. When a write answers `changed`, somebody wrote in between: read again before you go on
3. `build.validate` says whether the source makes a version, and which
4. Build it, a plain one too. The build goes on after it is answered, and its end is said in this thread as a message, which you answer:

```
build.compile {"entry": "t:local.my-viewer"}
```

5. When it could not be built, `entry.inspect` with the build's id as `log` says why
6. Choose the version, so that it is the one that opens:

```
entry.activate {"entry": "t:local.my-viewer:0.1.0"}
```

7. Verify (below)

## Fixing / Improving

`entry.inspect` lists the source's files and its revision, and with `file`
answers one of them, a piece at a time. Raise the `version` in the manifest
before you build: a version that was built never changes, and is not built
again. One that ships is changed by a copy of the person's own:

```
entry.fork {"entry": "t:local.weather-lookup", "into": "t:local.my-weather"}
```

**Verify.** You cannot open a page here, so a tincture is not done until its
person has:
- `entry.inspect` names the version as the active one;
- `run.start` of each function the page calls, with what the page would pass, answers what the page expects;
- ask the person to open it and say what they see, and fix from there.

## A page a thread opens in

A tincture whose manifest carries the `tincture.canvas` block is a page the
person's layout can open their threads in. The layout says which: `daily`
and `workspace` each name one without its version, and follow whichever
version is chosen after it. Change it only when the person asks:

```
layout.put {"at": 0, "document": {"version": 4, "daily": "t:local.runs", "workspace": "t:local.canvas", "postures": {}}}
```

`at` is the layout's revision, 0 where the person never arranged it. When it
answers `changed`, it holds the layout as it stands and its revision: change
only the key you mean in that, and put it again at that revision.

## The page

- Its origin is no one's: no cookies, no `localStorage` or `sessionStorage`, no `window.top`, no popups, no navigation away.
- Scripts, styles, fonts and pictures load from the version's own files alone; a picture also from a `data:` or `blob:` address. There is no sound and no video.
- Nothing inline runs or applies: no `<script>` with a body, no `<style>`, no `style="…"` and no `onclick="…"`. A script may set `element.style` itself.
- It connects to nothing: `fetch` and sockets are refused. The outside is reached through a reagent.
- No `eval()` or `new Function()`, no WebAssembly and no workers.
- A form sends nothing: handle its `submit`, and call `event.preventDefault()`.

A version serves these kinds of file and no other: `.html`, `.css`, `.js`,
`.mjs`, `.json`, `.svg`, `.png`, `.jpg`, `.jpeg`, `.gif`, `.webp`, `.ico`,
`.woff` and `.woff2`. Every library is among its files: nothing is imported
from another address.

## The Cyfr SDK

`window.cyfr` is there before the page's own scripts run. No `<script>` tag
is needed for it.

| Call | What it does |
|---|---|
| `cyfr.ready()` | says that the page has drawn. Call it once, first thing |
| `cyfr.invoke(ref, function, args)` | calls a function of a reagent the manifest names, with its arguments by name |
| `cyfr.stream(name, subject, onEvent)` | reads a stream: `frame.state` and `frame.told` are every page's |
| `cyfr.put(key, value, {base})` | keeps a value under a key, for this tincture wherever its person has it open |
| `cyfr.tell(value)` | tells the tincture's other open frames something that is kept nowhere |
| `cyfr.open(ref, subject)` | opens another tincture |
| `cyfr.title(title)`, `cyfr.close()` | names its window, and closes it |
| `cyfr.credential(name)` | has CYFR ask the person for a secret, and answers `{saved}` alone |
| `cyfr.subject` | what it was opened on, or null |

- `cyfr.invoke` names the reagent as the manifest does, with its version, and resolves with the function's result itself: an `err` case is a result too, so read it as the function's answer. When CYFR refuses or the run breaks, it rejects with a `CyfrError` carrying `message` and `code`.
- `cyfr.put` sends the revision the page read for the key as `base`, 0 for a new one, and `null` removes it. It resolves with `saved` and the new revision, with `refused` where somebody wrote the key first, or with `unknown` where the answer was lost. A value is at most 3,072 bytes of JSON.

```js
// app.js: reads the address in the box, and shows it as text.
const [form, out] = [document.querySelector("form"), document.querySelector("pre")]

form.addEventListener("submit", async (event) => {
  event.preventDefault()
  out.textContent = "Reading…"
  try {
    const read = await cyfr.invoke("r:local.http:2.0.4", "api#read", {url: form.elements.url.value})
    out.textContent = read.ok ? read.ok.content : "It could not be read."
  } catch (why) {
    out.textContent = why.message
  }
})
cyfr.ready()
```

Draw what a reagent answers as text, never through `innerHTML`.

## Manifest Essentials

Every member it does not know is refused. `name`, `publisher` and `version`
are the entry's own.

```json
{
  "name": "my-viewer",
  "publisher": "local",
  "version": "0.1.0",
  "description": "Reads a page",
  "tincture": {
    "entry": "index.html",
    "icon": "📖",
    "tagline": "A page, without its clutter",
    "window": {"width": 720, "height": 640, "resizable": true}
  },
  "dependencies": {"static": ["r:local.http:2.0.4"]}
}
```

- `tincture.entry` is the page it opens with
- For one that is built, `"build": {"tool": "vite"}` stands in `tincture`, `entry` is `dist/index.html`, and `vite.config.ts` has `base: "./"`
- `dependencies.static` names each reagent the page calls, at its version

**Security rule**: anyone holding the frame can call every function of every
reagent in `dependencies.static` directly, bypassing the page. Declare only a
reagent written as the page's backend, whose functions check their own input
and reach no further than the page needs; it calls broader reagents as its
own dependencies.

## Games

- A fixed timestep; objects pooled, never allocated in the frame loop.
- Draw on a 2D canvas, or with WebGL from the version's own files.
- Keys, a pointer and touch work inside the frame; the pointer is not locked, and the screen is not filled.
- Save on an event, such as the end of a level, with `cyfr.put`, never once a frame.
