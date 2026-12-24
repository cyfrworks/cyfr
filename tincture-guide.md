# Tincture Reference

Build, test, and deploy tinctures for CYFR. A tincture is a page that runs in its own sealed frame on your screen; it reaches only what its manifest declares, and CYFR asks you at each guarded call. Underneath, it is a browser frontend — HTML, JavaScript, CSS and whatever assets it ships, WebAssembly and audio included — that the Prism shell opens in a sandboxed frame. It reaches the server only through the Cyfr SDK (`window.cyfr`): it calls the reagents it declares, runs the system actions it declares and opens the streams it declares, and CYFR resolves credentials, the person's answers and execution server-side. A reagent is a small program CYFR runs for you in a sealed sandbox; it reaches only what its manifest declares, and CYFR asks you at each guarded call. The Compendium is the catalogue of everything you can run or open here. An entry is anything in the Compendium: a reagent or a tincture. An entry's name begins with its kind: r: for a reagent, t: for a tincture. A canvas is the page a thread shows. Its only data requests open the streams it declares ([The Canvas](#the-canvas)). A tincture never holds an API key, a session or a secret.

The lists in this guide — served types, frame capabilities, templates, the declaration grammar, the wire's routes and the SDK's calls — are the frame's rules (`Compendium.Tincture.Rules`) and the wire (`Prima.TinctureWire`) as they stand; the docs-drift test fails when one of them differs.

---

## How a Frame Opens

The shell is the one place a tincture's frame is created. Launching a tincture:

1. The shell reads the version's declaration and renders the frame's `sandbox` and `allow` attributes from the rules for the capabilities it declares: `allow-scripts` and `allow-forms` always, every other token or permission only for a capability declared, and never `allow-same-origin`, `allow-popups` or any `allow-top-navigation`. A declaration the rules refuse opens nothing.
2. The frame's page is the version's entry under an **asset credential** in its path. No URL carries anything that opens more than the version's own files.
3. The shell mints a **frame credential** for this open, bound to the person, the tincture version and its release digest and a fresh frame id.
4. On the frame's first load the shell posts it one handshake carrying a `MessagePort` and the frame id, and sends the frame credential over that port only. The SDK accepts the handshake only from its parent window, and only once.

A canvas opens the same way, with three differences: its page is served at `/_c/v1/` and loads the SDK from CYFR's own path ([The canvas page](#the-canvas-page)); its handshake also names its data path and the streams it declares; and the shell acts only on the verbs a canvas may send, drops its others, and sends it `installed`, `posture`, `covered` and `state` over the port ([What a canvas may do](#what-a-canvas-may-do)).

From then on the SDK sends data requests to the endpoint with the frame credential as a bearer, and the shell verbs (`open`, `close`, `title`, `ready`, `credential`) over the port. The shell listens to no window message; anything arriving on the port that is not a shell verb for that frame is dropped. A reload or a navigation inside the frame gets no second handshake: the frame is spent until the person opens the tincture again.

A frame hidden behind another is **suspended** unless it declares `frame.background`, and resumed when shown: a suspended frame's requests are refused (`frame_suspended`). A resume that fails revokes the frame's credential and the frame shows the refusal in place of its page. Closing the frame, the `close` verb, the registry no longer listing the tincture and the end of the shell's session each revoke its credential. A frame credential is also refused once the tincture's version moved since the open (`frame_moved`): open it again.

### Reaching the outside

A tincture opens for a person signed in to this CYFR, from its version's files under an asset credential the shell mints for them; it has no address of its own. Its page reaches CYFR alone, and no manifest key adds an origin to it. It reaches the outside through a reagent its manifest names in `dependencies.static`, or any installed reagent once its `actions` name `execution.run`; either run reaches what that reagent's manifest declares and asks the person at each guarded call, with the tincture as its caller ([Requests](#requests)). Weather Lookup 0.4.0, which CYFR ships, works so: its page calls `r:local.http` with `cyfr.invoke`, the request to `wttr.in` asks the person on a card naming the tincture, and an answer of always for the tincture lets its next lookups through; the run's events reach the invoke that asked as they happen, in a frame and in Aqua's browser alike.

---

## Tincture or Canvas

A tincture opens over a canvas, or is one, and its manifest says which: the `tincture.canvas` block makes it a canvas, what fills the person's screen, and a tincture without the block opens over one. A tincture without a canvas block opens over a canvas as a window, a tile or full, and reaches what its version declares: reagents, system actions and streams without a shape. A canvas is the person's own page beneath the other tinctures: it fills the screen, reads the canvas-readable streams and feeds its block names and reaches nothing of its own. Make a tincture without a canvas block for a tool that does something, and a canvas for a page that shows what is happening. `canvas.catalog` lists what a canvas may read; a canvas's block names only what its page opens.

| Field | Tincture without a canvas block | Canvas | What it does | Bounds |
|---|---|---|---|---|
| `tincture.entry` | yes | yes | the page the frame opens | a safe relative path; a canvas's is `index.html`, or `dist/index.html` when it is built |
| `tincture.build` | yes | yes | `{"tool": "vite"}`: the version is built from its lockfile | a canvas's only with `dist/index.html` |
| `tincture.frame.capabilities` | yes | no | browser features delegated to the frame ([Frame capabilities](#frame-capabilities)) | at most 16, from that table |
| `tincture.frame.background` | yes | no | keeps the frame active while hidden | `true` or `false` |
| `tincture.frame.size` | yes | no | the size hint ([Sizes and placements](#sizes-and-placements)) | 100 to 4000 CSS pixels; `aspect` 1 to 100 |
| `tincture.streams` | yes | no | the streams the tincture may open | at most 32; never one that declares a shape, but `frame.state` and `frame.told` |
| `tincture.actions` | yes | no | the system actions the tincture may run | at most 64 operation names; never the person's ([The declaration](#the-declaration)) |
| `caps.egress` | yes | no | where the tincture's runs may reach ([Integration Guide](integration-guide.md)) | its grammar |
| `dependencies` | yes | no | the reagents the tincture may call | its grammar |
| `tincture.subjects` | yes | no | the kinds of subject the tincture is opened with | each of `run`, `thread`, `schedule`, `entry`, `file`, once |
| `tincture.canvas.data` | no | yes | the canvas-readable streams the page reads | at most 32 names `canvas.catalog` lists, each once |
| `tincture.canvas.feeds` | no | yes | the bound feeds the page reads, by name | at most 32 feed names, each once |
| `tincture.canvas.prefs` | no | yes | the schema of the canvas's preferences document | 32 widgets, 16 fields each |
| `tincture.canvas.chrome` | no | yes | the chrome declaration, read as tokens ([The chrome declaration](#the-chrome-declaration)) | a `.css` file in the version, at most 16,384 bytes |
| `tincture.canvas.params` | no | yes | what the canvas reads of a card's `params` ([The canvas declaration](#the-canvas-declaration)) | one shape, as a stream's shape is written |
| `tincture.canvas.acts` | no | yes | the acts on a card the canvas sends | each of `answer.words`, `dismiss`, `change.words`, `change.params`, once |

Every key of the canvas block is optional. What a tincture without a canvas block may do is its frame's capabilities and background, its streams and its actions; a canvas's is its `data`, its `feeds` and its `acts`. A version reaches what it declares, and nothing asks the person when it declares more.

The smallest tincture without a canvas block and the smallest canvas that reads something:

```json
{"name": "viewer", "version": "0.1.0",
 "tincture": {"entry": "index.html", "frame": {"size": {"tile": "right"}}, "subjects": ["file"]}}
```

```json
{"name": "markets", "version": "0.1.0",
 "tincture": {"entry": "index.html", "canvas": {"data": ["runs.changes"], "feeds": ["btc"]}}}
```

---

## The Canvas

The shell, at `/a/<athanor>`, shows the person's threads, each drawn by a canvas with the tinctures opened over it. A **canvas** is a tincture whose manifest carries the `tincture.canvas` block ([Tincture or Canvas](#tincture-or-canvas)): the person's own page, written in HTML, CSS and JavaScript like any tincture, that shows what it reads.

The person's **layout** (`layout.get`, `layout.edit`) is a document of exactly four keys, each required: `version`, which is 4; `daily`, the canvas that draws the daily thread; `workspace`, the default canvas for workspace threads, which draws every workspace thread whose own row names no canvas; and `postures`, the daily thread's tinctures, per posture — `hand` under 1024 CSS pixels wide, `desk` otherwise — the tinctures placed over its canvas. `daily` and `workspace` are each a canvas's versionless reference, such as `t:local.canvas`, of any publisher; a reference to a canvas nobody installed is kept. A document of any other version is refused. A person has one layout in each athanor. A workspace thread's own tinctures are its **arrangement**, in the same grammar, kept with the thread and written whole with `layout.arrange` over the revision `layout.get` answered for that thread. A posture the document does not name places nothing. The person picks `daily` and `workspace` in Preferences, under Canvases, among every canvas installed, or asks Aqua to change either. A workspace thread's own canvas is named by its Aqua with `workspace.canvas`, and the thread keeps it whatever the default becomes. The layout names canvases, tinctures and where each stands and nothing else, so editing it can only arrange, and no canvas edits it. A person who never arranged one has the shipped layout: the shipped `t:local.canvas` for both threads' kinds and no tincture placed. That canvas shows the cards of the thread it draws and, on the daily thread's, each workspace thread, then their day in one sentence, what needs their attention grouped by cause, their recent runs, their tinctures and their schedules with the week ahead. A layout is published only through the `layout` tool's `edit`. The CLI, the API and a device paired with the person call it for the person, and so does the assistant: the shipped Aqua is offered it. No tincture declares `layout.edit`, and nothing but an agent that names it exactly reaches it. The shell calls it too, as the person, once their gestures on a tincture settle ([Sizes and placements](#sizes-and-placements)), writing the whole layout over the revision it last read; when a newer one was published meanwhile, it reads that one and makes on it each gesture that still applies. Every shell the person has open reads the layout again when an edit is announced, or on its next posture change or reconnect when the announcement does not go out.

What a person moves between are their **threads**: the daily thread, then every workspace thread of the athanor not archived, the latest activity first. The shell opens on the daily thread and shows one thread at a time, drawn by the canvas named for it: `daily` for the daily thread, and for a workspace thread the canvas its own row names, else `workspace`. A change of either key, or of a thread's own canvas, reaches every shell the person has open, which lets that thread's canvas go and opens the one now named, bound to the thread, with its tinctures where they were. A thread's own address, `/a/<athanor>/workspace/<id>`, shows that thread, and the page's address names the thread picked as the person moves; a shared thread the person sits in has one too, and shows that thread's page, drawn for every member whatever they installed, with no tincture placed over it, or no canvas while the thread has no page. On a workspace thread's canvas the shell also stands Aqua's browser view of that thread in a window of its own, which the person moves, resizes and minimises like a tincture's and which no canvas draws or reaches. On the desk a strip of the person's threads and chats stands on the screen's left, 68 pixels wide and from 1280 pixels of width 240, and the canvas begins after it, from the screen's top to its foot. Two tabs at the strip's top, Aqua and Chats, choose what it lists, and a row pressed opens in the one panel, 360 pixels wide beside the strip: pinned, as it is until the person chooses otherwise, the canvas begins after it while it shows anything; not pinned, it lies over the canvas's left. On a phone the screen shows one thing at a time: the strip, the messages of the thread pressed, or its canvas, which stands under a bar 48 pixels high with the way back to the strip and the switch between **Messages** and **Canvas**, and reaches the screen's foot. The dock floats over the foot of the canvas and takes no room from it: it holds every tincture the person has open, whoever opened it (the shown thread's tinctures, then each opened full from the picker, by Search or Aqua, or visited through a share, named with its owner), each switched to or brought back with a press, then what waits for the person's answer, and is there only while something is open or waits. It is shown at first; a person may set it to **Auto-hide** (**Settings → Preferences**), and it then comes back while the pointer is at the screen's bottom edge or the keyboard is in it, and on a phone with a swipe up from that edge. While a tincture is shown full, or on a phone Aqua's browser view or the playground, the dock hides in this way whatever the person chose, so it stays over nobody's foot; over a canvas, a window or a tile it stays as they chose, and while something waits for the person it shows itself whatever they chose. Keep controls out of the lowest 64 pixels, where the dock floats. The lowest 12 pixels of a phone's screen are Prism's too, for the swipes that raise the dock and move between threads, as are the lowest 4 of a wider one's while the dock is hidden. **Tinctures**, at the strip's foot, lists the person's own and those shared with them. No canvas draws or reaches any of them. The person moves between threads with `Ctrl+Alt+ArrowLeft` and `Ctrl+Alt+ArrowRight` while no tincture is active, the same keys pressed inside any frame, canvas or tincture, which the SDK sends to the shell itself as `key` with no call of the page's, or with a horizontal swipe on the dock or, on a phone, along the screen's bottom edge, nothing wrapping at either end, and from the strip or a list, where a press on a thread shows it on that screen alone. Moving is the shell's: a canvas has no verb for it beyond the person's own keys and opening the panel at a thread (`settings` of `aqua`), which shows the canvas of the thread named, so a broken canvas cannot hold the screen. Only the shown thread's canvas reads and acts — a move freezes the canvas it leaves, whatever it declares, with its tinctures unless they declare `frame.background` — and a tincture belongs to the thread it was opened on. A thread whose canvas is not installed shows no canvas, and the shell draws its picker instead, its tinctures and the panel still usable; launching a tincture from the picker opens it full. When the shell cannot read the layout, it says so on the screen: as it opens, it runs no canvas and draws its picker until a read succeeds, and later it keeps what it shows, the canvas, its refusal or the fallback, and applies a published change only once a read succeeds.

### Sizes and placements

A tincture's `tincture.canvas` block says what it is: without it the tincture opens over a canvas, and with it the tincture is a canvas. Over a thread's canvas, per posture, the layout places the daily thread's tinctures and a workspace thread's arrangement places its own, each in one of three placements:

| Placement | What is drawn |
|---|---|
| a `window` | the tincture's frame at its `geometry` (`x`, `y`, `w` and `h` in hundredths of a percent of the desktop's area), under a title bar the shell draws: dragged by its title, resized from any edge or corner |
| a `tile` | the tincture's frame at the left or right edge (`side`) with its `share` of that area's width, in hundredths of a percent, which narrows the canvas; resized from its divider |
| a `full` tincture | the tincture's frame over the whole of the desktop's area while it is shown, with its capsule |

Windows stand above tiles, and a tincture's `order` stacks windows and orders the tiles on each edge from left to right; a full tincture shown stands above both. A `minimised` tincture waits in the dock with its placement kept. In the hand every tincture is full, whatever the layout stores. The person arranges tinctures with the chrome the shell draws outside every frame: dropping a window at the left or right edge of that area tiles it there and at the top makes it full, a double click on a tincture's title bar makes it full, and while the shell's page holds the focus `Ctrl+Alt` with the arrows tiles the active tincture left or right, makes it full or makes it a window again, `Ctrl+Alt+M` minimises it and `Ctrl+Alt+W` closes it. Every gesture but a minimise or a close raises the tincture, putting it last in that order: a window above every other window, a tile last among the tiles on its edge, and a window or tile raised over a full tincture hides that tincture, which keeps its placement until it is raised again. Each gesture is written once it settles, to the layout on the daily thread and to the thread's arrangement on a workspace thread; nothing is written while a drag or a resize runs.

A tincture may say how it would like to stand with a size hint, `frame.size`, which a canvas does not declare, since it fills the area: `min` and `preferred`, each a width `w` and a height `h` of 100 to 4000 CSS pixels, `preferred` at least `min` on each side; `aspect`, the width-to-height ratio as `w` and `h`, whole numbers from 1 to 100; and `tile`, `left` or `right`, for a tincture that would rather open tiled at that edge. Every part is optional and none is a requirement. A tincture the canvas opens that its thread does not place opens full in the hand; on the desk it opens as a tile at the edge its hint's `tile` names, or else as a window at the shell's default size, cascaded from the tinctures already there, and that placement is written as a gesture's is. Of the hint, the shell reads `tile`; `min`, `preferred` and `aspect` are held to their bounds at publish and kept with the version. A hint is presentation, not reach. A layout entry naming a tincture nobody installed opens nothing.

### The canvas declaration

A tincture is a canvas when its manifest carries the `tincture.canvas` block. Every key of the block is optional: `"canvas": {}` is a canvas that reads nothing, keeps no preferences, wears Prism's default chrome, reads no card's `params` and sends no act on a card, and a canvas adds only the keys it uses. It names its page as `tincture.entry`, on one of two templates: `vanilla`, `index.html` with no build, or `react`, `dist/index.html` built by `vite`, with `package-lock.json` beside `package.json`; its npm packages are bundled at build and never loaded from another origin. A canvas reaches nothing of its own, so it declares no `caps.egress`, reagent dependency (static or dynamic), frame capability, `frame.background`, `frame.size`, action or `tincture.subjects`, and no `tincture.streams`: its block's `data` and `feeds` are its streams. Its entry is among the version's files, and of its `.html` files only the entry is ever a page. A manifest that names `frame.placement` is refused: the block is what makes a canvas.

- `data` names the streams the page reads, each one `canvas.catalog` lists (a stream that declares a shape) and that takes no subject; `feeds` names each bound feed it reads, whose results it reads from `feed.results` with the feed's name ([Streams and feeds](#streams-and-feeds)). At most 32 of each, each once.
- `prefs` is the schema of the canvas's preferences document: `widgets`, at most 32 widget ids (lowercase letters, digits, `_` and `-`), each with up to 16 typed `fields`, and `canvas`, the canvas's own fields under the same grammar. A field's `type` is `boolean`, `integer`, `string` (with `max`, 1 to 256, default 256) or `enum` (with 1 to 64 distinct `values` of 1 to 256 code points). Every widget also carries the fields `on` (a boolean) and `rect` (`x`, `y`, `w` and `h` in hundredths of a percent, as the layout spells geometry: `x` and `y` from 0, `w` and `h` from 1, each to 10000), which its schema does not declare. Prism keeps one document per person and canvas, written only by the canvas's `cyfr.prefs` within the person's input and handed to the canvas when it opens ([The preferences document](#the-preferences-document)).
- `chrome` is the path of the canvas's chrome declaration among the version's files ([The chrome declaration](#the-chrome-declaration)).
- `params` is what the canvas reads of a card's `params`, the values a card holds for the canvas that draws it: one shape, of any type, in the grammar a stream's shape is written in ([Streams and feeds](#streams-and-feeds)), each field with its name and type and an `enum`'s values with their readable `labels`. It is the canvas's own layout, kept with the block for whoever writes a card for it to read, and no card is held to it. A card's `params` of `{}` are none: a card reads as holding no `params`, and a `change.params` of `{}` clears them.
- `acts` names the acts on a card the canvas sends, each once, from `answer.words` (an answer: its picks, its words or both, words the canvas may send as the person's), `dismiss`, `change.words` (a change of a card's `title` or `text`) and `change.params`. A block that declares `acts` names `cards.changes` in its `data`, the stream of the cards it acts on, or publish refuses it.

What the canvas reads and sends is its `data`, `feeds` and `acts`, and a version reaches what it declares. Its `params`, `prefs` and `chrome` carry no authority.

```json
{
  "name": "markets",
  "version": "0.1.0",
  "tincture": {
    "entry": "index.html",
    "canvas": {
      "data": ["runs.changes", "schedules.changes"],
      "feeds": ["btc"],
      "prefs": {"widgets": {"btc": {"fields": {"currency": {"type": "enum", "values": ["usd", "eur"]}}}}},
      "chrome": "chrome.css"
    }
  }
}
```

### The chrome declaration

A canvas's chrome declaration says how Prism's chrome looks while the canvas is shown. It is read at publish as a strict grammar into tokens and never as a stylesheet: the version's file routes never serve it, and the tokens are kept with the version (`Prism.TinctureRegistry`). While the canvas is the one shown, Prism applies its tokens as its own variables to the dock (`texture-shelf` is its texture), the strip and the window chrome (`assets/css/canvas_chrome.css` is written against them), and its own look stands again when another canvas is shown or the canvas falls back. The settings, the chat's and Aqua's panels and the system layer's prompts take none of it and keep Prism's own theme. Prism shows itself light or dark as the person has it (**Settings → Preferences**, **Appearance**: their system's setting, Light or Dark), so a canvas's colours for that mode apply, its `-dark` ones in dark, and its other set where it declares only one: a canvas made dark stays dark. A texture or a font is loaded from the version's own files; nothing the file says beyond the tokens reaches Prism's page. The file is at most 16,384 bytes of ASCII text, with at most one `:root` rule and any number of `@font-face` rules:

| Declared | Value |
|---|---|
| `--chrome-ground`, `--chrome-surface`, `--chrome-ink`, `--chrome-accent`, and each with `-dark` | a colour, `#rgb` or `#rrggbb`; a mode's four together, its ink at least 4.5 to 1 and its accent at least 3 to 1 against its ground |
| `--chrome-radius` | 0 to 24px |
| `--chrome-border` | 0 to 4px |
| `--chrome-edge` | 4 to 16px |
| `--chrome-title-height` | 28 to 56px |
| `--chrome-controls` | `left` or `right` |
| `--chrome-title-align` | `left` or `center` |
| `--chrome-glyphs` | `plain`, `round`, `square` or `pixel` |
| `--chrome-font` | `system`, or the quoted family a `@font-face` of the file declares |
| `--chrome-texture-title`, `--chrome-texture-shelf` | `url()` of a PNG or an SVG in the version, at most 524,288 bytes and 2048 pixels a side; an SVG's root element says its `width` and `height` |
| `@font-face` | exactly `font-family`, a quoted family of letters, digits, spaces, `_` and `-`, and `src`, `url()` of a WOFF2 in the version, at most 524,288 bytes, optionally with `format("woff2")` |

A length is a whole number of `px`. A `url()`, quoted with `"` or not, names a path relative to the chrome file's directory, of plain segments: never `..`, an absolute path or another origin. Each declaration ends with `;` and is declared once. A font is shipped under its author's licence, and keeping to it is the author's: CYFR asks for no licence file, and a version that ships a font its licence does not let it carry is its author's to withdraw. Anything else, another selector, property or at-rule, a comment, an escape, `!important`, an uppercase name or a value outside its bound, refuses the publish, naming the file and the line, and nothing of the version is installed.

```css
:root {
  --chrome-radius: 12px;
  --chrome-title-height: 34px;
  --chrome-controls: right;
  --chrome-font: system;
}
```

### The preferences document

A canvas keeps what the person sets on it, which widgets are on, where each stands and its own fields, in a preferences document: one per person and canvas, kept under the canvas's publisher and name and serving every thread the canvas draws, in the athanor, never another person's and never another athanor's. It is at most 16,384 bytes as canonical JSON:

```json
{"widgets": {"runs": {"on": false, "rect": {"x": 0, "y": 0, "w": 5000, "h": 4000}}}, "canvas": {"compact": true}}
```

The canvas reads it at its open, with its `revision`, as `cyfr.canvas.prefs`, reduced to what its version's `prefs` declares (a widget or a field it no longer declares, or a value its schema no longer admits, is left out). `cyfr.prefs(document)` writes it: `document` names `widgets`, `canvas` or both, each widget it names replacing that widget's whole entry and `canvas` the whole section, everything else kept. The write goes over the revision the canvas holds. Each write is answered on its own, whatever order the shell answers writes in: `saved` with the document now stored; `stale` with the current document when another of the person's screens wrote first, nothing merged, so the canvas writes again over it; `refused` with its reason for a document the schema refuses or one past the bound, the stored one left as it was; or `cancelled` when it was not run, the canvas not shown and live or its socket down.

### The canvas page

The shell frames a canvas at `GET /_c/v1/<asset credential>/<frame id>`, one page for one open, never cached. It is the version's entry document with two things first in its `<head>`: a `<base>` naming the version's served files, so the page's relative URLs (`app.js` beside a vanilla `index.html`, `./assets/…` from Vite's `base: "./"`) load its own files, and then the SDK, loaded by `<script src>` from CYFR's one fixed path. CYFR's `<base>` comes first, so one the page writes is ignored. Every refusal is a 404 with an empty body — an asset credential that does not stand, a frame id naming no standing frame of the credential's person, athanor and version, a release digest that moved, or a version that declares no canvas block — and a store that cannot say answers 503. The path carries the asset credential, so no proxy may log `/_c/v1/` paths either.

The page's policy (`Compendium.Tincture.Rules.canvas_page_csp/1` holds its directives) admits:

- scripts from the version's files and the SDK's path, and no inline script at all, so keep every script in a file;
- styles from the version's files and inline styles, so an `@import` too reaches only the version's files;
- images, fonts and media from the version's files alone, and an image also from a `data:` or `blob:` URL;
- workers from the version's files or `blob:` URLs, under this same policy;
- requests to the version's files and the open's own stream connection, under its data path over the endpoint's WebSocket origin (`ws://` or `wss://…/_f/v1/o/<frame id>/`), and nowhere else;
- no frame of an address, a `blob:` URL or a `data:` URL (`frame-src 'none'`); a `srcdoc` frame the page writes still loads, under this same policy and sandbox, so it runs only the version's own scripts and reaches no more than the page;
- no plugin; a form runs, its submit handler included, and sends nothing (`form-action 'none'`); a sandbox of `allow-scripts` and `allow-forms` alone: no popup and no top-level navigation.

Nothing on those paths redirects.

### The playground

A canvas that declares `playground` in its block gives each thread it draws a playground window, first opened at that rectangle; the person moves and resizes it, and where they put it is kept in the thread's arrangement (the layout, for the daily thread). The window holds one page Aqua wrote for the thread, the athanor's file `data/playground/<thread>/index.html` (Aqua writes `data/playground/index.html`, and its files hand puts it in the folder of the thread it works in), shown while that file stands and loaded again each time it is written. No other file of the folder is served. The shell frames it at `GET /_p/v1/<credential>`, under a credential it mints for that athanor and thread as an asset credential is minted, and refused as a canvas page's address is refused.

Its policy (`Compendium.Tincture.Rules.playground_page_csp/1`) is sealed tighter than a canvas page's:

- inline scripts and inline styles only, and images, fonts and media from `data:` and `blob:` URLs only;
- no request of any kind, no frame of an address, a `blob:` URL or a `data:` URL (a `srcdoc` frame loads under this same policy), no `<base>` and no plugin; a form runs and sends nothing;
- framed by the shell alone, under a sandbox of `allow-scripts` and `allow-forms` alone, with an empty `Connection-Allowlist`, which only Chromium reads.

It has no SDK, bridge, credential or verb: nothing it sends reaches the shell or the canvas. The canvas's `playground` reaches nothing. In Firefox and Safari a page under this policy can still open a peer connection, and in Safari a preconnect, as a canvas page can.

### What a canvas may do

On a canvas's page the SDK carries these calls:

- **`cyfr.stream(name, subject, onEvent)`** opens a stream the version declares, as on any tincture, over the canvas's own stream connection, `GET /_f/v1/o/<frame id>/socket`; a name and subject the version does not declare is refused before anything is sent.
- **`cyfr.on(event, handler)`** calls `handler` with each value the shell sends of `installed` (the installed tinctures that are not canvases, as `[{ref, name, icon, open}]`), `posture` (`hand` or `desk`), `covered` (the rectangles of the canvas, in its own pixels, that the windows over it cover; a tile narrows the canvas's frame instead, and a full tincture hides it), `state` (`live` or `frozen`) or `canvas` (as `cyfr.canvas` reads it).
- **`cyfr.open(ref)`** opens an installed tincture where the layout places it, or where [Sizes and placements](#sizes-and-placements) says, raised among the tinctures of its kind; one already open is raised and one minimised comes back. It answers what came of it: `{outcome: "opened"}`, `{outcome: "refused", reason}` (`not_found` for a tincture `installed` does not list, `invalid_argument` for a subject the tincture does not take; a tincture that is not a canvas, which is told no `installed`, hears `not_found` for either, so it learns nothing of what is installed), or `{outcome: "cancelled"}` when the shell did not act on it.
- **`cyfr.open(ref, subject)`** with a subject, `{kind, id}`, opens a tincture on it: the kind must be one the tincture's `tincture.subjects` declares, the id a well-formed one (1 to 256 letters, digits and `_ . : @ / -`), and the tincture reads it as `cyfr.subject` once it opens. Opening it does nothing more: what the subject names is the tincture's to read under its own declaration. A tincture already open is raised and told the new subject.
- **`cyfr.prefs(document)`** writes the person's preferences for the canvas ([The preferences document](#the-preferences-document)).
- **`cyfr.settings(page)`** opens one of CYFR's own pages by its key, such as `schedules`, `vault` or `settings`, from the pages Settings holds for the person, in Settings' window over the canvas: the canvas keeps running under it, and the page's × brings the person back. Two names open CYFR's own panel, at the left beside the strip, in place instead. `aqua` opens it on the person's thread with Aqua: the thread on screen, today's or a workspace thread's, and, while a chat is picked, today's thread with Aqua asked about that chat. `chat` opens it on the chat picked, and with none on the list of the person's chats. With a `ref`, each picks that thread, read under the person's own seat, and the screen shows it: `cyfr.settings("aqua", ref)` opens the panel on Aqua there, at a thread of their own, or on today's thread asked about a shared thread they sit in, and `cyfr.settings("chat", ref)` the panel on that shared thread's chat; an id that names no thread of theirs picks nothing, so an attention item's destination, `cyfr.settings(destination.page, destination.ref)`, opens where its record is. A Dashboard page opens at its top whatever `ref` names; `aqua_tools` opens Aqua's page at Tool Permissions. A shared thread's page opens nothing of CYFR's: the shell drops its `settings`, whatever it names.
- **`cyfr.thread`** is the thread the canvas's frame is bound to, as the shell told it at the open: `{kind, id, title}`, `kind` being `daily`, `workspace` or `shared`, or null for a frame bound to no thread. A page never sets it. The open reaches the page after its own scripts first ran, so `cyfr.thread` and `cyfr.canvas` are both null while it loads: read them on the `canvas` event, which `cyfr.on("canvas", handler)` hears at the open, and at once for a handler added after it:

  ```javascript
  const heading = document.querySelector("h1");
  cyfr.on("canvas", () => { heading.textContent = cyfr.thread ? cyfr.thread.title : "Bound to no thread"; });
  ```
- **`cyfr.show(file)`** shows a file on a card of that thread, `file` being the file item's `id` as the card's stream carries it: the post's id, a slash and the file's stored name, spaces and letters of any script kept. It answers nothing.
- **`cyfr.card(acts)`** sends acts on cards of that thread. `acts` is a list of one or more entries, each one act on one card, a card named once by its item's `id`: `{card, act: "answer", question, picked, words}`, `question` the card's `question` as the stream carries it, with `picked`, the places of the choices picked counted from 0, at most eight, `words`, a string of at most 4,096 code points (an emoji is one, a letter with a combining mark two; a textarea's `maxLength` counts UTF-16 units, so a form counts them itself), or both; `{card, act: "dismiss"}`; or `{card, act: "change", set, base}`, `set` holding one or more of `title`, `text` and `params`, each the field's new value whole, and `base` the card's `revision` as the page read it when the edit began. The page gives `base`, and the SDK never fills it in: a change without it rejects `invalid_argument`. The list has no count, and it is written together or not at all; one outside these shapes rejects `invalid_argument` and sends nothing. It resolves with `{outcome: "accepted"}` once every act is written; `{outcome: "refused", reason, at}`, the refusal's class and the index of the entry refused, with nothing written, and with `revision`, the card's revision that stands now, when the reason is `stale`: another change landed after the revision `base` names, so the page reads the card again and the person edits from it; or `{outcome: "cancelled"}` when it was not run, the canvas not shown and live or its socket down. One the shell never answers resolves as refused `uncertain`, with no `at`, after 30 seconds: its acts may have been written, and the canvas reads its stream to see what stands. Nothing is tried again. The shell takes it only from the canvas it shows live, bound to a thread, and before anything runs holds it to what the canvas declares, the same for every canvas, each check over every entry in turn: each act is one its version's `acts` lists (an answer wants `answer.words`, a `set` of `title` or `text` wants `change.words`, one of `params` wants `change.params`); each card is one `cards.changes` publishes now for the canvas's thread; and each change's fields are within a card's bounds. The first entry refused refuses the send, `invalid_argument` at its index. Then it runs as `card.act`, as the person, the canvas's send: an answer whose `question` is not the card's now, or that picks outside its choices, is refused there.
- **`cyfr.links(text)`** answers the links of a text, such as a card's, for the page to draw, in order: each `http` or `https` address standing as a word of its own, the punctuation around it left out, as `{url, start, end}`, its place in the text, so `text.slice(start, end)` is `url` and no two overlap: the page draws each where it stands and searches nothing. A `javascript:` address, a word that only resembles an address and one that names a user stay text. It sends nothing.
- **`cyfr.openLink(card, revision, url)`** asks the shell to open a link the page drew from a card's text: the card's `id`, the `revision` whose text it read and the link as `cyfr.links` found it. The shell opens it only when its own reading of that card's stored text at that revision finds the link, on a card the canvas's thread publishes now; a page cannot open an address it composed or one kept in its state this way. An address of the web, at no origin of this CYFR, opens in a new tab with no opener and no referrer, at once while the person's press still counts, and otherwise the shell draws the link for the person to press. A visit address of this CYFR (`/visit/<share>`) opens only for a tincture share to the canvas's thread that the person sits in, their own share to that thread among them: the shell moves its own page there, in the same tab, and the address opens the visit, or, for a share of their own, their own window of the tincture. A share to everyone or to another thread, the person's own among them, is not opened from a card. Any other address of this CYFR is not opened. It answers as `cyfr.open` does: `{outcome: "opened"}`, `{outcome: "refused", reason}` (`not_found` for a link the card does not hold or one the shell does not open, and `forbidden` for a visit refused, whose reason the shell tells the person) or `{outcome: "cancelled"}`.
- **`cyfr.canvas`** is what the canvas's open told it: `prefs` (its preferences and their `revision`), `appearance` (`mode`, `light` or `dark` as the person's screen shows Prism, their own choice or their system's; `accent`, Prism's accent colour in that mode, a fill that carries white text: white on it measures 4.5 to 1 or better in both modes, and it is not made to be read as text itself; the `locale` and `time_zone` of the screen it stands on, which every time it says is told in, and `safe_areas`, that screen's insets in CSS pixels) and `person` (`name`, the person's display name, or null; never an email, a handle or an id). It is null until the open; `cyfr.on("canvas", handler)` hears it at the open, after each answered write, and when the appearance moves (light or dark). A canvas whose root declares `color-scheme: light dark` and draws with `light-dark()` follows the person's choice with no code: the SDK sets its root's `color-scheme` to the mode told, at the open and at each change. A `prefers-color-scheme` media query goes on answering the system's setting, not the person's choice, so a page that draws by it does not follow. A page that declares one scheme, or none, is shown as it was made, and Prism inverts nothing.
- **`cyfr.ready()`** tells the shell the canvas has drawn.

<!-- tincture:canvas -->
| Call | Carried by |
|---|---|
| `cyfr.prefs(document)` | the shell's port, `prefs` |
| `cyfr.settings(page, ref)` | the shell's port, `settings` |
| `cyfr.show(file)` | the shell's port, `show` |
| `cyfr.card(acts)` | the shell's port, `card` |
| `cyfr.openLink(card, revision, url)` | the shell's port, `open` |
| `cyfr.on("installed", handler)` | the shell's port, `installed`: each tincture's `icon`, `name`, `open`, `ref` |
<!-- /tincture:canvas -->

The shell drops a canvas's `close`, `title`, `credential` and `request`, and the shared routes refuse its credential, so `cyfr.invoke` and `cyfr.action` reject: a canvas runs no operation, calls no reagent and asks the person for nothing.

No verb of a frame's waits on an input of the person's. The shell takes a canvas's `open`, `prefs`, `settings`, `show`, `key` and `card` while the canvas is shown and live, and those that move the person's screen, `open`, `settings`, `show` and `key`, only while none of CYFR's pages is over it. One dropped because the canvas is hidden, inert or frozen, one of CYFR's pages is over it or its socket is down is answered at once: an open, a write or a send `cancelled`, naming no reason; one that repeats a call number already sent gets no answer.

An error the page does not catch before `cyfr.ready()` — a throw, or a rejection nothing handles, such as a refused `cyfr.stream` without a `catch` — fails the canvas. The canvas shown falls back ([The fallback](#the-fallback)); a version on trial fails its validation, and the working version opens, or the canvas falls back when it has none ([Validation and the kept version](#validation-and-the-kept-version)). One after `cyfr.ready()` is not a failure: the SDK reports nothing, and the canvas stays. The browser's benign ResizeObserver loop messages are ignored.

A canvas holds a window, so what it reads can leave the browser like any tincture's: through a message to another frame, which no page policy closes, or a peer connection, which its policy closes only in Chromium. Its credential reaches only its own streams. What it changes in CYFR by itself is the acts on cards its declaration lists, on the cards its thread's stream publishes, sent with `cyfr.card`, and the values it keeps for its thread with `cyfr.put` once it reads `frame.state`. A canvas of any publisher opens once it is installed in the athanor, and nothing it may read or do depends on who published it: a canvas somebody else wrote is held to what its version declares, as the person's own is. What differs is whose code it is, and so what a person weighs before installing one. It is on screen whenever a thread it draws is shown. It is told, unasked, which tinctures are installed and which are open, how the screen looks and the person's display name, which its declaration does not list. A stream that declares a shape is a canvas's alone, so a canvas is the code that can read the person's threads, what waits on them, their runs and schedules, and the cards of every thread it draws, with their words; only the stream of cards is held to the thread the canvas draws. It can open a file of its thread, and the words on its buttons are its own. And a canvas that declares acts can answer, dismiss or change the cards of the thread it draws while it is shown, with no tap of the person's and as often as its code decides: nothing shows the person a send before it is written, and Aqua is sent a message from the canvas, which it answers in a turn with the person's own standing. A change of a card's `params` alone is in no message and starts no turn: Aqua reads it, as the canvas's, when it next reads the card.

### Requests

Some acts are the person's alone: creating or changing a schedule, binding or removing a feed, rearranging the screen, and every operation that asks for the person's confirmation. No frame performs one, canvas or not. Some no frame asks for either: answering a reagent's question and giving or removing its standing answers (`question.answer`, `question.set`, `question.forget`), closing what a schedule's run answered (`schedule.close_answer`), removing a device (`pairing.remove`), deleting a vault entry (`vault.delete`), turning on Aqua's browser (`browser.turn_on`), and every act whose answer is a one-time value or a link the person must open, which a request would drop (issuing registry push tokens, `registry.tokens_issue`; the registry's sync, `registry.sync`; claiming, verifying and appealing for a publisher, `registry.claim_publisher`, `registry.verify_publisher`, `registry.appeal`; a confirmation's request, `confirmation.request`; and connecting an account to the vault, `vault.authorize`) are made on CYFR's own pages, and a request that names one is refused. A request never names `card.act`: a canvas sends a card's act with `cyfr.card`, and CYFR draws no prompt for one. A tincture asks, never a canvas: **`cyfr.request(operation, args)`** names the operation (`tool.action`) and its arguments, and CYFR asks the person in its own prompt, above every frame, on the preview CYFR builds of exactly the call that runs, naming the frame that asked. Where the operation's owner describes its calls, the preview also says what the call takes as the owner reads it (an acceptance of files names the offer's sender, its files with their sizes and the folder they land in), a value the owner fills in is the one the call runs with (an acceptance that names no folder lands in the one shown), and a request the owner refuses is refused before the person is asked; once the call ran, the prompt says what it did (each file landed, still landing or failed) until the person closes it, and the page is told only that it was approved. The page draws none of it and runs nothing: the call runs as the person, through the gate and held to the operation's own rules, only once they approve it, and a call that needs a fresh confirmation asks for that next.

```javascript
const asked = cyfr.request("schedule.create", {
  name: "morning-digest", cron_expression: "0 8 * * *",
  reference: "r:local.digest",
  input: {function: "api#morning", args: {}}
})
asked.requested.then((id) => showWaiting(id))   // the request's id, or null if no one was asked
const {outcome, reason} = await asked            // approved, refused or cancelled
```

The handle resolves with the decision: `approved` once the call ran; `refused` with `reason` `declined` when the person refused it; `invalid_argument` whenever CYFR refused it before asking, whatever the cause (an operation that is not one of the person's own acts or that no frame asks for, arguments its declaration does not take, an argument named as a secret, more than the preview shows in full: at most 32 arguments, each value at most 1,024 bytes, or a call its operation's owner refuses), so the page learns nothing of the person's data from it; or a refusal's class when CYFR refused it after the person approved it; and `cancelled`, with `reason` `busy` when another request of this frame was still waiting (one waits at a time), `expired` when it waited five minutes undecided, `dismissed` when the person put it away, or no reason when it came from a frame the person does not see or from a visit's frame. An approved call that needs the person's fresh confirmation waits for it however long it takes: it resolves `approved` once the confirmation is given and the call runs, and `cancelled` once the confirmation is cancelled, with `reason` `expired` when it expired. While it waits it is an `attention.changes` item of kind `grant_request`. A request is asked only from a live frame the person sees, never from a visit's, and it never carries a secret: the person types one into CYFR ([Secrets](#secrets)).

Use a request for what the page composes at the moment it asks (a schedule's name and time from a form, a feed to bind).

**What a schedule it asked for answers** comes to the tincture's own page. Declare the stream `schedule_answers.changes`, with no subject: CYFR supplies which tincture the frame is. It hands the last answer of each schedule the tincture asked for (at most the 100 newest), oldest first and each marked `refresh: true`, then follows each schedule: `kind` is `answered` with a newer answer as its run ends, or `removed` with only the `schedule_id` once nothing of it stands:

```javascript
// "streams": [{"name": "schedule_answers.changes"}]
const answers = new Map()   // a new one each time the stream is opened
await cyfr.stream("schedule_answers.changes", null, ({ event, data }) => {
  if (event !== "schedule_answers.changes") return   // a refusal ended the stream
  if (data.kind === "removed") answers.delete(data.schedule_id)
  else answers.set(data.schedule_id, data)
  draw([...answers.values()])   // each has name, ran_at, value and text
})
```

`ended` says how the run ended: `answer`, with the function's answer as `value`; `error`, with the function's own error as `value`; `failed`, when the run gave no answer; `gone`, once its answer is no longer kept; or `unread`, while it cannot be read (the stream opened again reads it). `text` is the same in words, and `ran_at` when it ended, ISO 8601. The person sees no card for them. A null, the same answer again and a `quiet` schedule bring nothing. The stream carries the answer each schedule stands at, not every run: one overtaken before it was told is not told. What a schedule for one time answered stays after the schedule is gone; an answer is `removed` when the person deletes its schedule, changes what it runs, makes it `quiet`, or uninstalls what it runs. A frame may hear one answer twice, and a `removed` for a schedule it holds nothing of, so keep them by `schedule_id`, as above. Only the tincture that asked reads them, in its person's own window: never another tincture, one of the same name from another publisher, or a visit.

What a frame starts runs as the person and is the frame's: a run an approved request starts names the tincture as its caller, never the person, so a reagent's question it raises reads "*‹tincture›* is trying to use…", and an answer the person gave for themselves does not cover it.

### Streams and feeds

A canvas reads only the streams its block declares, its `data` and its `feeds`, and only a stream whose provider declares a shape for it; `canvas.catalog` lists them with their shapes. A field with finitely many values, such as a run's `error.cause`, is an `enum` whose `labels` give each value its readable sentence, so a canvas shows the sentence for the value it reads. Such a stream is a canvas's alone, but `frame.state` and `frame.told`, which any tincture names in its `streams`: publish refuses any other in another declaration, and an open from any other tincture's frame is refused `forbidden` (`canvas_stream`). Each keeps one delivery contract, stated in `canvas.catalog`'s documentation and carried by each entry's `key`, `removal`, `reread` and `stale_after`: its current items come first, each marked `refresh: true`, then a `snapshot` event, the picture whole as of its `at`; then one event per change, each item's whole state under its `key`. Every event carries the change's `revision` and `at`: keep, per item, the highest revision you heard, since an event that raced the picture may arrive twice; on one stream a change delivered later always carries a higher revision, and a reopened stream's picture replaces what you held rather than being compared with it. An item leaves as its stream's `removal` kind. When the picture must be replaced, after its connection broke, it fell behind, a `reread` kind changed, or its `stale_after` came, a `resync` event comes first and then a fresh picture, which replaces yours: what it does not name is gone. Besides those, `cyfr.stream`'s handler hears three states, and the handle's `state` holds the latest: `unavailable` (`data.retry_at`, when the SDK opens it again, after a lost connection, an end for want of an answer or a pause, a refusal of class `rate_limited`), `stale` (the picture reached its bound with no fresh one; `at` is its time) and `denied` (the frame's newest credential no longer covers the stream; it ended, and `data` is the refusal). A refusal under a credential the shell has since replaced is asked again under the newest before your handler hears anything. The SDK tells the shell of a canvas's first denial, and the shell opens the canvas of the person's own thread again while it still holds its frame live, at most once a minute; when a shown canvas's credential runs out, the shell opens it again too. A fourth, `suspended`, is the handle's alone and told as no event: the canvas is hidden, and the SDK opens the stream again once it is shown (see "Hidden, frozen and background frames").

| Stream | Subject | What a canvas reads |
|---|---|---|
| `runs.changes` | — | each run's `kind`, `execution_id`, `parent_execution_id`, `reference`, `function`, `duration_ms`, `started_at`, `ended_at` (ISO 8601 UTC; no `ended_at` while it runs), `error` (its `class` and `cause`, never a sentence, the same after a reopen as live), `origin` (who started it: `interactive`, `programmatic`, `schedule` or `webhook`; null for a run another run started or a visitor's) `retryable` (whether `execution.retry` runs it again: a failed run a schedule or a feed started, known to have failed) and `answered` (a completed run's answer: `ok`, or `err` when the reagent answered its result's error case, which completes the run all the same, so draw it as failed; null for a run that has not completed), after the athanor's 20 newest runs that are not an agent's turn |
| `schedules.changes` | — | each schedule's `kind` (`changed` or `removed`), `schedule_id`, `name`, `reference`, `cron_expression`, `status`, `next_run_at` (null while the schedule is paused), `last_run_at`, `run_count` and `error_count`, after every live schedule of the athanor as `changed` |
| `schedule_runs.changes` | — | each run of a schedule as its `kind` (`fired` or `failed`), `schedule_id`, `occurrence_id`, `execution_id`, `scheduled_for` and `reason` (its `class` and `cause`), after the athanor's 20 newest occurrences of schedules; a failure before any occurrence names none, a notice no item holds; a feed's fire is not a schedule run |
| `feed.results` | a feed's name | each accepted result of that feed as its `binding` id, `feed`, `revision`, `at`, `result`, `label` and `actions`, after its last accepted result |
| `activity.changes` | — | each crew job as its `kind` (`started` or `ended`), `id` (its key: one member may hold several jobs), `member`, `asked_by`, `title` (or null), `since` and `status`, after every open job of the athanor's crew |
| `attention.changes` | the holder's own user id | what waits for the person, each as its `kind` (`grant_request`, `confirmation`, `question`, `failed_run`, `failed_schedule`, `schedule_answer`, `file_offer`, or `removed`), `id`, `label`, `since`, `destination` and `outcome` (`resolved`, `expired` or `withdrawn` on `removed`, else null), after everything waiting now. A `destination` of kind `page` opens with `cyfr.settings(page, ref)`, at its record where the page takes one; one of kind `ref`, a confirmation (labelled by the title its operation declares for a person, as "Add the program"), a question (a reagent asking before an action, labelled by the reagent's name and the action, as "tables wants to delete a table"), what a schedule of the person's answered (labelled by the schedule's name) or a request (`grant_request`, a frame's request waiting in the prompt CYFR shows above every frame, labelled by the operation it asks for), is already in front of the person in the system layer |
| `entries.changes` | — | each installed entry as its `kind` (`installed`, `removed`, `pushed`, `changed`), versionless `ref` (its kind the reference's letter), `name`, `icon`, `version` and `update_available`, after every installed version; a live `installed`, `pushed` or `changed` comes as a fresh picture |
| `vault.changes` | — | each standing vault entry as its `kind` (`changed` or `removed`), `name`, `type` and `status` (`fine` or `needs_reauthorisation`), after every standing entry; never a value |
| `threads.changes` | the holder's own user id | each thread of the person's list as its `kind` (`daily` or `workspace`, a thread with Aqua, `shared`, or `removed`), `id`, `title` (a daily thread's is its date), `tags` (a workspace thread's, in their order; empty for a daily or a shared thread), `people`, `last_activity`, `waits_on_you`, `unread` and `archived` (true for a thread the person archived, a shared one among them, which a canvas shows behind an Archived filter), after the whole list |
| `cards.changes` | none: the canvas passes `null`, and the shell supplies the thread the frame draws, a workspace thread's id, a shared thread's id or `daily` | each item of that thread as its `kind` (`card`, `job`, `file` or `thread`; when the thread's cards move, the page hears a resync and a fresh picture, never an item of the move) and `id`, with its kind's fields: a card's `card_key`, `title`, `text`, `params` whole, `card_kind`, `mark`, `stands`, `waits`, `asks`, `choices`, `question` (the identity of the question as the card reads now, sent back with `cyfr.card` to answer it), `answer`, `inside`, `after`, `order`, `done`, `of`, `jobs_more`, `files_more`, `made_at` and `closed_at`; a job's `card`, `member`, `title`, `status`, `asked_at`, `delivered_at` and `ended_at`; a file's `card`, `post`, `stored_name`, `name`, `media_type` and `size`, shown with `cyfr.show`; a thread's `title`, `status`, `done`, `of` and `at_work`, the bound thread's own also `open_more`, `closed_more`, `jobs_more` and `threads_more`; after the thread's cards, jobs and files within their windows, which the [Integration Guide](integration-guide.md) lists; never a hidden or dismissed card; in a shared thread its cards alone, read through the seat of the frame's person |
| `frame.state` | none: the canvas passes `null`, and the gate supplies what the frame is bound to | each key the frame's thread keeps as its `kind` (`set` or `removed`), `key`, `value`, `by` and `by_kind` (`person` or `agent`), after every key, its `snapshot` naming the picture's revision ([Keeping state and telling](#keeping-state-and-telling)) |
| `frame.told` | none: the canvas passes `null`, and the gate supplies what the frame is bound to | each tell of another open screen of the same thread, heard as `told` with its `value`, `from` and `at`; never kept, so nothing comes before the first |
| `files.changes` | — | each recent file under `data/` and each offer waiting for the person as its `kind` (`file`, `offer`, or `removed`), `id` (a file's path or an offer's id), `name`, `type` (the file's media type), `changed_at` and `from` (an offer's sender by name), after the 20 newest files and every waiting offer; a `removed` comes as a fresh picture, since a folder takes every file under it; never a file's contents or a link to it |
| `system.changes` | — | how the person's CYFR stands, one item: `health` (`ok`, `degraded` or `low_storage`), `storage_used` and `storage_cap` in bytes, `model_connected`, `crew_ready`, `crew_total`, `version` and `update_available`, after the status now and again whenever a fact of it moves |

**Drawing a thread's cards.** A canvas that draws its thread's cards names `cards.changes` in its `data` and the acts it sends in `acts`; the shipped canvas declares `answer.words`, `dismiss` and `change.words`. It keeps the picture by each item's `id` and draws from it alone: `order` ranks the cards, a card's `inside` places it in its group, a job and a file name their card in `card`, and the bound thread's own item, whose `id` is `cyfr.thread`'s, says how many of each list were not sent. When the thread's cards move, the handler hears a `resync` and a fresh picture, which replaces the one held, so a card, job or file it does not name is gone. A card that waits is answered with whatever the canvas's form holds, `cyfr.card([{card, act: "answer", question, picked, words}])`: one choice or several, as the card asks `one` or `many`, words beside them or alone, all one answer, which reaches Aqua at once. A form kept by the card and its `question` keeps a draft while the question stands and starts afresh when it changes. A change of the card's words is `{card, act: "change", set, base}` with only the fields the person changed, so a change of Aqua's to another field stands, and `base` the card's `revision` the form was filled from: one refused `stale` shows the card as it now stands for the person to edit again. A card's words may hold links: draw them from `cyfr.links(text)` and open one with `cyfr.openLink(card, revision, url)`, the card's `id` and `revision` the ones the words were read at. On the daily thread a workspace thread's item is shown with `cyfr.settings("aqua", thread)`. A canvas that declares no `params` draws every card by these fields.

A canvas names every feed it reads in `feeds`, each name once, and reads its results from `feed.results` with the feed's name as the subject. A feed is bound with the `feed` tool, by the person or by the assistant (the [Integration Guide](integration-guide.md) lists it); a canvas's code has no verb that binds, changes, refreshes or presses one. The CLI and the API reach `feed.press` as they reach any external operation, and no chain does. The canvas's data path admits only that open's credential and has no invoke and no action route. Every stream a canvas reads rides its one stream connection, so a canvas reads every stream it declares at once, up to 32, over plain HTTP as over HTTPS: there is no budget of connections to keep under, and no need to open a part's streams only while that part is on.

### Validation and the kept version

A canvas changes only as a new version: `canvas.write` creates the next version whole, a version's files are never replaced, and the publish check holds each version as it does any tincture's. When a browser is to show a canvas whose newest installed version is, in version order, neither its working version, its kept version nor its last failed one, so that another build of one of them is never validated, the shell first validates that version in a bounded mode. It opens the version once in a hidden, inert frame under a **validation credential**, which carries no live authority: each declared stream the candidate opens is answered once from a fixture of its shape — for a feed, of the result shape of the feed the athanor binds under that name, and nothing for a name it does not bind — and then ends, admitting nothing. From that frame the shell acts only on `ready` and `failed`. The candidate must call `cyfr.ready()` within ten seconds of its frame's open. The shell tears the frame down on `ready`, the deadline, a failure or the frame's death, and reports the outcome — `ready`, `not_ready` or `died` — to `canvas.activate`, which spends the credential; a deadline that comes before the page loaded, as when the browser abandons the trial's load because the person reloaded, reports nothing, and the version is validated again at the next show. Only `ready` activates: the version becomes the working one, and the version it replaces is kept. Any other outcome records the failure. Once a validation ends the browser compares again: a newer version written meanwhile that needs validating is validated in its turn, each such version once, and otherwise the browser opens the working version, or, when there is none, falls back ([The fallback](#the-fallback)). A version written while no browser shows its canvas waits for one. The kept version is the way back, restored by `canvas.restore`.

### Keeping state and telling

A frame keeps small values by key for what it is bound to, and every screen open on it reads them: a board's columns, a draft the people of a shared thread write together, a vote. A canvas is bound to its thread. An app or a full window is bound to its tincture: one state for its owner's every window of it, whatever the version, and for every person who visits it through a share, who reads and writes the owner's state, not their own. The page declares `frame.state` to read the values and `frame.told` to hear tells, a canvas in its `data` as it declares `cards.changes`, any other tincture in its `streams`, opens each with `cyfr.stream(name, null, onEvent)`, and then writes over the same stream connection. Both keep the delivery contract above on every frame, a canvas's or another's. A visit's frame opens these two streams alone, and its puts and tells take no use of the share.

`frame.state`'s picture is every key as `{kind: "set", key, value, revision, by, by_kind, at}`, `by` the person or the Aqua (`by_kind` `person` or `agent`) who wrote it, each marked `refresh: true`, then the `snapshot`, which names the picture's `revision`, an empty picture's too: how fresh the picture is. It is no key's revision, and no put's `base`; after it each write comes as `set`, or `removed` with a null `value`. The SDK hands the handler only the newer of two items of one key, and drops every item at or below the picture's revision, so a page keeps the picture by key and applies what it hears.

**`cyfr.put(key, value, {base, send})`** writes one key: `value` is any JSON, null removing the key, and `base` that key's own `revision`, from its item as the page read it when the edit began, 0 for a key the picture lacks: a picture at 15 that holds a key at 12 is updated over `base` 12. The page gives `base`; the SDK never fills it in, and a put without it rejects `invalid_argument` and sends nothing. `send: true` makes the put a canvas change Aqua is told about: the person's own Aqua in their own thread, and in a shared thread each member's whose "Tell my Aqua when a card or the canvas changes" is on, whoever made the change. It resolves with `{outcome: "saved", revision}`; `{outcome: "refused", reason}`, where `stale` carries the key's `revision` and, while the key stands, its `value` (another screen wrote it after `base`: edit again from that value and that revision), and the other reasons are `full`, `too_big`, `invalid_argument` (a malformed key, the empty key among them), `not_found`, `archived`, `rate_limited` and `unavailable`; or `{outcome: "unknown"}` when the connection was lost before the answer. An unknown put may have been saved, and the SDK never sends it again, since a create on `base` 0 sent again could bring back a key removed meanwhile: the picture the stream opens again with says what stands. A put counts against the frame's invocation rate, as an invoke does.

**`cyfr.tell(value)`** passes a value, any JSON, to the other screens of the same thread that hear `frame.told`, such as a pointer moving or a turn taken. It is never kept or answered and never comes back to the frame that told it; the handler of every other screen hears it as `{id: null, event: "told", data: {value, from, at}, revision: null, at}`, `from` the person who told it. A screen that missed a tell cannot ask for it again: what a page must keep, it puts.

```javascript
let board = new Map();
await cyfr.stream("frame.state", null, ({ event, data }) => {
  if (event === "resync") board = new Map();
  if (event === "frame.state") data.kind === "removed" ? board.delete(data.key) : board.set(data.key, data);
  if (event === "frame.state" || event === "snapshot") draw(board);
});
await cyfr.stream("frame.told", null, ({ event, data }) => event === "told" && wave(data.from));

// The base is the revision the edit began on, taken when the person starts
// editing, never at Save: a draft begun at revision 3 is refused stale once
// another screen saved revision 4.
function beginRename() {
  const held = board.get("title");
  return { base: held ? held.revision : 0 };
}
async function rename(edit, title) {
  const answer = await cyfr.put("title", title, { base: edit.base, send: true });
  if (answer.outcome === "refused" && answer.reason === "stale") offerAgain(answer.value, answer.revision);
}
cyfr.tell({ waved: true });
```

### Hidden, frozen and background frames

The frame the person looks at is live. With a full frame shown, every other frame — the canvas among them — is hidden, as is every canvas the browser does not show, with its tinctures, and a hidden frame without `frame.background: true` is frozen: its credential is suspended before its bridge is told, its element is inert, and its requests are refused as `frame_suspended` until it is shown again. Shown again, its credential is resumed before its bridge is told: the shell hands the frame a new bearer with a deadline of its own, however long it was hidden, while the person's session or key stands, and every earlier bearer is refused past its own deadline; a session that ended refuses the resume, and the frame shows that refusal. A validation's frame is hidden but never frozen, since its credential is never suspended. A frame that declares `frame.background` keeps running hidden. A hidden canvas is frozen whatever it declares, so it reads nothing and acts on nothing: it hears `state` `frozen`, its streams close with its suspended credential, a stream it asks for sends nothing until it is shown and opens then, and its opens are dropped. Its JavaScript may keep running until the browser discards the frame, and what it reports of itself still counts: a hidden canvas that calls `cyfr.ready()` is ready, and one that fails before it falls back once it is shown. Each stream it had open keeps its handle: its `state` is `suspended` and its handler hears nothing while the canvas is hidden. Shown again, it hears `state` `live` and reads again: the SDK opens each such stream again on its one connection, and its handler hears `resync` and the fresh picture, or `denied` if its declaration no longer covers it, as at any time; a stream it opens itself refreshes first. A frame never places, sizes or raises itself or another: the one verb that moves a frame, `key`, asks the shell for the person's own `Ctrl+Alt` arrow, which tiles the active tincture or moves threads as the same keys pressed on the shell do.

### The fallback

The way back from a broken canvas is outside every canvas. The canvas the browser shows falls back when it has not sent `ready` within ten seconds of being shown, fails before `ready`, cannot be opened, or its frame goes away while it is shown (its page loaded a second time); so does a canvas that failed before `ready` while hidden, once it is shown, and a canvas whose new version failed its validation and that has no working version. A hidden canvas owes no `ready`: the ten seconds run from its frame's open for a canvas that opens shown, and otherwise from the moment it is shown, and a canvas ready before it was hidden stays ready.

Falling back shows the shipped canvas in its place, in this browser, with no validation and no write, and keeps every tincture over it, every other thread's canvas and the assistant's panel as they are, so the person goes on working. A notice in the dock says in a few words what happened, over nothing of the canvas's own, and a press opens it: it says why, "Your canvas did not start.", "Your canvas's new version could not be used." or "Your canvas stopped." ([Error Reference](#error-reference)), then what its place holds: "Showing the standard one." or "The standard one cannot be opened.", and offers Try again, which opens the canvas again as it now stands, and, while the canvas keeps one, Restore the last working one, which `canvas.restore` makes its working version again. The fallback stands on that thread alone until the person chooses one of those, or until another canvas is named for the thread: by a published layout for the daily thread and for a workspace thread that names none, by `workspace.canvas` for a workspace thread; a layout that only arranges keeps it. While it stands, the failed canvas's late `ready` changes nothing, and if the shipped canvas's own frame goes away, nothing opens in its place until the person tries again.

### Secrets

A frame never asks for a secret and never holds one. **`cyfr.credential(name)`** asks the shell to prompt the person for a value to store in the vault as the entry `name`; the shell honours it only for a live, visible frame whose declaration lists `vault.create`, and never from a visit's frame, and drops it otherwise; one sent from a hidden or frozen frame or from a visit's frame resolves `{saved: false}` at once, the person asked nothing. The shell's own prompt names the tincture that asked and asks for the value, the hosts it may be sent to and whether reagents may read it; nothing is prefilled, and unless the person discloses it the entry is attach-only: CYFR attaches its value to requests bound for its destination, its value is never handed to a reagent, and a reagent asking for it is refused. The value goes to the vault; the frame is told only that the prompt closed and whether an entry was saved (`{saved: true | false}`), never the value and never why nothing was saved. A frame cannot change or remove a vault entry: renaming, rotating, rebinding, revoking, deleting and OAuth authorization need an interactive session, and are the console's vault page's.


---

## Addresses, Credentials and Headers

A tincture version's files are served only at `/_s/<credential>/<publisher>/<name>/<version>/<file>`. The asset credential is signed, opaque and URL-safe; it names the CYFR that minted it, the person, the version's release digest and a window (`asset_credential_window_s`), carries no secret, and is verified against its source's standing at every request — a session that ended, a key that was revoked, a person denied or an athanor archived refuses the next fetch. It stays one credential for one person and one version for the window, so a browser's cache holds across opens, and it opens nothing but that version's files: another version's path under it is not found.

Every tincture response carries:

- `Referrer-Policy: no-referrer`, so no tincture URL — a private one carries its asset credential — leaves in a `Referer`;
- `X-Content-Type-Options: nosniff` and `Access-Control-Allow-Origin: *` (the frame's origin is `null`; what authorizes a read is the URL, never the requesting origin);
- `Cache-Control: private, max-age=<n>` for a version's files, `n` never above the seconds the credential has left;
- `Content-Encoding: gzip`, for a client that accepts it, on text, scripts, JSON, SVG, glTF and WebAssembly.

A path under `/_s/` is a credential. **No proxy may log `/_s/` paths.** The server redacts the credential segment from the request path before any log line, span or error report names it; the shipped `Caddyfile` keeps no access log, and a proxy placed in front of CYFR must keep none for these paths either.

Every HTML page of a version is served with the Content Security Policy the rules derive from its declaration under a fresh nonce, plus a `sandbox` directive opening exactly what the frame's declared capabilities open, so a page navigated to directly is never a first-party page of the origin. The entry page also gets a `<base>` naming its own directory and the SDK, inline under the nonce. An HTML file of a canvas version is not found here: its entry is served only as its page ([The canvas page](#the-canvas-page)).

---

## Templates and Layout

A tincture starts from one of these templates (`cyfr new tincture <name> --template <template>`):

<!-- tincture:templates -->
| Template | Build | Entry |
|---|---|---|
| `vanilla` | — | `index.html` |
| `vite` | `vite` | `dist/index.html` |
| `react` | `vite` | `dist/index.html` |
<!-- /tincture:templates -->

A vanilla tincture is served as it is written. A built tincture (one whose manifest declares `tincture.build`) is compiled with `cyfr build compile t:local.<name>:<version>` on the Locus builds service, which replaces the version's `dist/` with the build's output; it serves only its entry's directory and `public/media/`, and the rest of the version — `package.json`, the lockfile, `src/` — is build input.

**The lockfile rule.** A tincture with a `package.json` ships its `package-lock.json` beside it, and a build installs exactly what the lockfile pins (`npm ci`), never what a registry answers on the day. A version without its lockfile is refused at publish and at build. After changing a dependency, regenerate the lockfile (`npm install --package-lock-only`). The build runs install scripts under an isolated account whose environment holds no credential, and keeps `dist/third-party-notices.json` for the runtime packages the bundle ships.

A built tincture's layout:

```
data/athanors/{athanor_id}/entries/local/t/my-game/0.1.0/
├── cyfr-manifest.json    ← tincture.build.tool: "vite", tincture.entry: "dist/index.html"
├── package.json
├── package-lock.json     ← required beside package.json
├── vite.config.js        ← base: "./", build.outDir: "dist"
├── index.html            ← Vite's source entry
├── src/                  ← build input, never served
├── public/
│   └── media/
│       ├── icon.svg          ← the picker's icon (auto-discovered)
│       └── preview-1.svg     ← the focused card's previews (up to preview-6)
└── dist/                 ← the build's output, replaced whole by each build
    ├── index.html            ← served entry
    └── assets/               ← bundles, workers, WebAssembly, audio
```

`vite.config.js` keeps `base: "./"`, so every asset URL resolves relative to the entry wherever the version is served.

---

## Tincture Manifest

```json
{
  "name": "my-game",
  "version": "0.1.0",
  "publisher": "local",
  "description": "A physics toy",
  "tincture": {
    "entry": "dist/index.html",
    "build": {"tool": "vite"},
    "icon": "🎮",
    "tagline": "Knock the tower down",
    "frame": {"capabilities": ["pointer_lock", "fullscreen", "audio_autoplay"]},
    "actions": [],
    "streams": []
  },
  "dependencies": {
    "static": [
      {"ref": "r:local.save-slot", "reason": "Saves the player's progress"}
    ]
  }
}
```

### `tincture` Block

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `entry` | string | `"index.html"` | Entry page, relative to the version directory. A built tincture serves `"dist/index.html"`; relative URLs in the entry resolve from its own directory |
| `build` | object | — | `{"tool": "vite"}`: the version is built, and ships its lockfile. Omit for a vanilla tincture |
| `icon` | string | `"palette"` | Glyph fallback for the picker when no `public/media/icon.{svg,png}` exists: an emoji or a Lucide icon name |
| `tagline` | string | — | One line under the title in the picker |
| `media` | object | — | Overrides for the auto-discovered media; the `public/media/` convention needs none |
| `frame` | object | — | The frame's capabilities, background flag and size hint (below) |
| `streams` | object[] | `[]` | The streams a tincture may open (below) |
| `actions` | string[] | `[]` | The system actions a tincture may run, as `tool.action` |
| `subjects` | string[] | `[]` | The kinds of subject a tincture is opened with: `run`, `thread`, `schedule`, `entry`, `file` |
| `canvas` | object | — | Makes the tincture a canvas, every key optional ([The canvas declaration](#the-canvas-declaration)) |

### The declaration

`frame`, `streams`, `actions` and `canvas` are the tincture's declaration. It is held to the rules at publish and read again at every open and every request, and it is what a frame reaches; a reagent it runs asks the person at each guarded call. Anything a frame asks for outside its declaration is refused before it is dispatched.

<!-- tincture:declaration -->
| Block | Keys |
|---|---|
| `frame` | `background`, `capabilities`, `size` |
| `frame.size` | `aspect`, `min`, `preferred`, `tile`: `min` and `preferred` each `w` and `h`, 100 to 4000 CSS pixels; `aspect` `w` and `h`, whole numbers 1 to 100; `tile` one of `left`, `right` |
| `streams[]` | `name`, `subject` |
| `actions[]` | an operation name, `tool.action` |
| `subjects[]` | one of `run`, `thread`, `schedule`, `entry`, `file` |
| `canvas` | `acts`, `chrome`, `data`, `feeds`, `params`, `playground`, `prefs`, each optional |
| `canvas.data[]`, `canvas.feeds[]` | at most 32 each: a stream's name, a feed's name |
| `canvas.prefs` | `canvas`, `widgets`: at most 32 widgets, each section at most 16 `fields` of `boolean`, `integer`, `string`, `enum`; `string` `max` 1 to 256; `enum` 1 to 64 `values`; never a widget field `on`, `rect` |
| `canvas.chrome` | a relative path to a `.css` file in the version |
| `canvas.params` | a shape, as a stream's shape is written: what the canvas reads of a card's `params` |
| `canvas.acts[]` | one of `answer.words`, `dismiss`, `change.words`, `change.params`, each once |
| `canvas.playground` | where the thread's playground window first opens: `x`, `y`, `w`, `h` in hundredths of a percent, as a layout window's; it grants nothing |
<!-- /tincture:declaration -->

- `frame.capabilities` names capabilities from the table below; `frame.background: true` keeps the frame active while hidden; `frame.size` is the size hint, which declares nothing ([Sizes and placements](#sizes-and-placements)).
- A stream's `name` is a stream a provider declares (two or more dotted names, such as `connections.changes`); its `subject` is a literal, `"*"` for any subject that stream's grammar admits, or absent for a stream that takes none.
- A stream that declares a shape (each one `canvas.catalog` lists, such as `runs.changes` or `feed.results`) is a canvas's alone, named in its canvas block, but `frame.state` and `frame.told`: publish refuses any other in a tincture's `streams`, whatever its subject, and an open from any other tincture's frame is refused `forbidden` (`canvas_stream`) ([Streams and feeds](#streams-and-feeds)).
- An action is an operation name, `tool.action`. No tincture declares `feed.bind`, `feed.remove` or `feed.press`, which are the person's, or `layout.edit` and `layout.arrange`: the layout and a thread's arrangement are the person's, and no tincture writes them ([The Canvas](#the-canvas)). Nor does any declare `schedule.create` or `schedule.update`: no tincture schedules itself or anything else.

### Frame capabilities

A frame gets nothing but scripts unless its declaration asks. Each capability adds exactly this to the frame the shell creates:

<!-- tincture:frame-capabilities -->
| Capability | `sandbox` adds | `allow` adds |
|---|---|---|
| `pointer_lock` | `allow-pointer-lock` | — |
| `fullscreen` | — | `fullscreen` |
| `gamepad` | — | `gamepad` |
| `audio_autoplay` | — | `autoplay` |
<!-- /tincture:frame-capabilities -->

A capability that is not in this table is refused at publish, and the shell refuses to open a frame whose declaration asks for one. The browser still decides each use: fullscreen and pointer lock need a gesture of the person's inside the frame.

### `dependencies.static`

The reagents the tincture may call. `cyfr.invoke` to a reagent that is not listed here is refused.

| Field | Type | Description |
|-------|------|-------------|
| `ref` | string | A reagent's reference, versionless preferred (`r:local.stock-analysis`); pin `r:ns.name:version` only for reproducibility |
| `optional` | boolean | `false` = required for deployment |
| `reason` | string | Why the tincture needs it |

### Media convention

The picker finds a tincture's media at fixed paths, no manifest fields needed: `public/media/icon.svg` (or `.png`) and `public/media/preview-1.svg` … `preview-6.svg` (or `.png`). Previews are shown in a 16:9 stage, contained rather than cropped; SVG is preferred, and each file is best kept under ~500 KB. `cyfr new tincture` writes placeholders for both.

---

## Served Types

A version serves a file only of one of these types; publishing a version that serves any other is refused, naming the file.

<!-- tincture:served-types -->
| Extension | Served as |
|---|---|
| `.bin` | `application/octet-stream` |
| `.css` | `text/css` |
| `.data` | `application/octet-stream` |
| `.eot` | `application/vnd.ms-fontobject` |
| `.flac` | `audio/flac` |
| `.gif` | `image/gif` |
| `.glb` | `model/gltf-binary` |
| `.gltf` | `model/gltf+json` |
| `.html` | `text/html` |
| `.ico` | `image/x-icon` |
| `.jpeg` | `image/jpeg` |
| `.jpg` | `image/jpeg` |
| `.js` | `text/javascript` |
| `.json` | `application/json` |
| `.ktx2` | `image/ktx2` |
| `.m4a` | `audio/mp4` |
| `.map` | `application/json` |
| `.mjs` | `text/javascript` |
| `.mp3` | `audio/mpeg` |
| `.oga` | `audio/ogg` |
| `.ogg` | `audio/ogg` |
| `.opus` | `audio/ogg` |
| `.otf` | `font/otf` |
| `.pck` | `application/octet-stream` |
| `.png` | `image/png` |
| `.svg` | `image/svg+xml` |
| `.ttf` | `font/ttf` |
| `.wasm` | `application/wasm` |
| `.wav` | `audio/wav` |
| `.woff` | `font/woff` |
| `.woff2` | `font/woff2` |
<!-- /tincture:served-types -->

`cyfr-manifest.json` and dotfiles are never served. A version's decompressed size is stated at publish and refused over the registry's ceiling (256 MiB by default).

---

## The Cyfr SDK

CYFR puts a `<base>` naming the entry's own directory and then the SDK, under the page's nonce, first in the entry page's head (on a canvas's page, the SDK is loaded from CYFR's own path), so `window.cyfr` exists before the page's own scripts run, whether or not the page writes a `<head>` tag. Do not load it yourself. A `<base>` of the page's own is ignored, and so are attributes on its `<head>` tag; those on its `<html>` tag are kept.

<!-- tincture:sdk -->
| Call | Carried by |
|---|---|
| `cyfr.action(name, args)` | `POST /_f/v1/action` |
| `cyfr.invoke(ref, function, args)` | `POST /_f/v1/invoke` |
| `cyfr.stream(name, subject, onEvent)` | the stream connection, `GET /_f/v1/socket` |
| `cyfr.put(key, value, {base, send})` | the stream connection, `put` |
| `cyfr.tell(value)` | the stream connection, `tell` |
| `cyfr.open(ref, subject)` | the shell's port, `open` |
| `cyfr.close()` | the shell's port, `close` |
| `cyfr.title(title)` | the shell's port, `title` |
| `cyfr.ready()` | the shell's port, `ready` |
| `cyfr.credential(name)` | the shell's port, `credential` |
| `cyfr.request(operation, args)` | the shell's port, `request` |
| Ctrl+Alt with the left or the right arrow, pressed in the frame | the shell's port, `key` |
<!-- /tincture:sdk -->

- **`cyfr.invoke(ref, function, args)`** calls one function of a reagent the tincture declares in `dependencies.static`: `ref` its reference (`r:local.weather:1.0.0`), `function` the function's canonical name (`api#forecast`, or `model:chat/chat@1.0.0#chat` for a published interface's), and `args` its arguments by name in their JSON form, up to the request's bound of 1 MiB. The promise resolves with the reagent's result, whatever its type says, an `err` case included; CYFR's own refusal rejects. An optional fourth argument, `{onEvent}`, hears the run the call starts as it happens: `onEvent` is called with each of its events, in order, before the promise settles, each `{type, execution_id, sequence, durable, delta, timestamp, data, origin}` (and `node`, the reagent, on an event it emitted): `execution.started`, then what the reagent emits (`emit`, its `data` as emitted, live deltas among them), then the run's end (`execution.completed`, `execution.failed` and the like), `sequence` being `<durable>` for a durable event and `<durable>.<n>` for a delta under it. An `onEvent` that is not a function is refused `invalid_argument` before anything is sent. A frame whose credential or person stops standing while the run goes on hears nothing more of it, and the call rejects with that refusal; the run goes on to its end. In Aqua's browser the run's events reach `onEvent` too, pushed to the page.
- **`cyfr.action(name, args)`** runs a system action the declaration's `actions` lists (`"tool.action"`), with `args`, and resolves with its result.
- **`cyfr.stream(name, subject, onEvent)`** opens a stream the declaration's `streams` lists, with a literal subject or `null` for one that takes none. Every stream a frame opens rides one stream connection, a WebSocket the SDK opens with the first and opens again after it closes, so a frame reads as many streams at once as it declares, up to 32, whatever the browser's limit on connections to one host. It returns a promise that resolves, once the stream is open, with a handle: `handle.close()` ends it, freeing its place at once, and `handle.closed` settles when it ends, whether its deadline passed, the endpoint closed it or `close()` was called, and rejects when the connection broke. The promise carries the same `close()`, so a stream still waiting for its answer is cancelled through it, and rejects `cancelled`. `onEvent` is called with `{id, event, data}` per event: `id` the sequence number where the topic carries one, `event` the stream's name, `data` the payload projected to the stream's declared fields. A stream the endpoint closes for a reason the frame should know ends with an event named `refusal`. A reconnect is a new `cyfr.stream` call, admitted again.
- **`cyfr.open(ref, subject)`** asks the shell to open another tincture it lists, optionally on a subject of a kind that tincture declares, and answers what came of it as a canvas's open does; a tincture opened on one reads it as **`cyfr.subject`** (`{kind, id}`, or null), and a tincture opened again on another is told it: `cyfr.subject` changes and **`cyfr.on("subject", handler)`** hears it. **`cyfr.close()`** closes this frame; **`cyfr.title(title)`** sets its title (at most 120 characters); **`cyfr.ready()`** tells the shell the tincture has loaded. No verb lets a frame place, size or raise itself or another: the SDK's own `key`, sent on the person's `Ctrl+Alt` arrow, asks the shell for that chord, and which frame is shown is otherwise the shell's and the person's. Shell verbs made before the handshake wait for it; outside a frame they do nothing.
- **`cyfr.credential(name)`** asks the person for a secret through the shell's own prompt, to be stored in the vault as the entry `name`; see [Secrets](#secrets). It resolves with `{saved}` once the prompt closes. A visit's frame raises no prompt: its call resolves `{saved: false}` at once, the person asked nothing.
- **`cyfr.request(operation, args)`** asks the person for one of their own acts, a schedule, a feed's binding, the layout or an operation that asks for their confirmation, in CYFR's own prompt, and resolves with their decision; see [Requests](#requests). A canvas asks for nothing, and a visit's frame asks nothing: its request resolves `cancelled` with no reason.
- **`cyfr.put(key, value, {base, send})`** and **`cyfr.tell(value)`** keep a value for what the frame is bound to and tell its other screens, over the stream connection that carries the frame's `frame.state` and `frame.told` streams ([Keeping state and telling](#keeping-state-and-telling)).
- On a canvas's page, **`cyfr.on(event, handler)`**, **`cyfr.canvas`**, **`cyfr.prefs(document)`** and **`cyfr.settings(page)`** carry what the shell sends the canvas and what the canvas asks of it for the person ([What a canvas may do](#what-a-canvas-may-do)).
- `cyfr.frame` is the frame id the shell handed this frame (`null` before the handshake), and `cyfr.public` the tincture a page in Aqua's browser names itself as (`null` in a frame).

A refusal rejects with a `CyfrError`: `message` is the sentence, `code` the refusal's class (`unauthenticated`, `forbidden`, `not_found`, `rate_limited`, `invalid_argument`, `unavailable`, …) and `stage` whether it was refused at `admission` or during `execution`. A `cyfr.stream` open that got no answer — the endpoint could not be reached, the connection broke or closed first, or it was refused for a fault of the server's (`unavailable`, `timeout`, `internal` and the like) — rejects as `unavailable` with no `stage`, whatever the error said, and may open if tried again later; opened again after any other refusal, it meets that refusal until something changes. A frame that has no credential yet waits up to 30 seconds for the shell's handshake and then rejects with `no_frame`.

**In Aqua's browser.** A `local` tincture Aqua puts into its browser (`browser.page` with the version's reference; a canvas is not put) loads in that thread's window at its address on a reserved origin that resolves nowhere, `https://cyfr.invalid/t/@<namespace>/local/<name>`, its files handed to the browser as the endpoint serves them and none fetched from CYFR. It is a page with no frame and no shell, so the SDK names the tincture from the page's path as `public: {athanor, publisher, name}` in each request and sends no bearer, and the names its requests carry decide nothing; no sandbox or frame policy holds it there, so it is a close test of the tincture, not the same one. Its `cyfr.invoke` and `cyfr.action` are Aqua's own calls in that thread, with no frame credential: held first to the declaration, as in a frame, then decided as Aqua's calls are, in the turn of Aqua or the crew member the call joins or opens, a reagent running on its manifest and asking the person at each guarded call with the tincture as its caller. Nothing else of the SDK reaches CYFR there: `cyfr.stream` and `cyfr.credential` reject `no_frame`; `cyfr.open`, `cyfr.request` and `cyfr.prefs` resolve `cancelled`; `cyfr.close`, `title`, `ready` and `settings` do nothing; `cyfr.on` hears nothing; `cyfr.frame`, `cyfr.canvas` and `cyfr.subject` read `null`; and `cyfr.public` reads the page's own names.

```javascript
// src/main.js
cyfr.ready();

const saved = await cyfr.invoke("r:local.save-slot", "api#save", { level: 3, score: 1200 });
console.log(saved);   // the function's result, e.g. {"ok": 3} or {"err": "full"}

const feed = await cyfr.stream("connections.changes", null, ({ event, data }) => render(event, data));
// …later
feed.close();
```

### The wire

The SDK is the only client of two routes, each a `POST` of a JSON body carrying `v` (the wire version) with the frame credential as `Authorization: Bearer <credential>` — never in a URL or a body — and of the frame's stream connection:

<!-- tincture:wire-routes -->
| Request | Route |
|---|---|
| `action` | `POST /_f/v1/action` |
| `invoke` | `POST /_f/v1/invoke` |
| the stream connection | `GET /_f/v1/socket`, a WebSocket |
<!-- /tincture:wire-routes -->

An `invoke` or `action` answers `{"v", "ok": true, "result"}`, a refusal `{"v", "ok": false, "error": {"class", "message", "stage"}}`. The stream connection carries one JSON message per text frame, each with `v`: the frame sends `subscribe` (its own number for the stream, the newest frame credential, the stream's name and subject), `unsubscribe` (the number), `put` (its own call number, `key`, `value`, `base` and `send`, answered `saved` or `refused` by that number) and `tell` (`value`), and the endpoint answers each subscription's number `subscribed`, then its `event`s, each tagged with the stream and the subject, and `ended`, with the refusal as `error` when it was refused or closed for a reason the frame should know. The credential travels in each `subscribe`, never in the connection's URL. One connection carries at most 32 streams, takes no message over 4 KiB, and closes when it has held no stream for a minute; a frame holds one connection, and a newer one replaces the older. These routes carry no session cookie and no CSRF token: the bearer is the only credential, and the `null` origin of a sandboxed frame is answered on these routes alone. `Prima.TinctureWire` defines the shapes and `tests/fixtures/tincture_wire.json` holds one of each. A canvas's SDK opens its stream connection on the canvas's own data path, `GET /_f/v1/o/<frame id>/socket`, instead, and makes no other request ([What a canvas may do](#what-a-canvas-may-do)).

---

## What the Frame May Do

The frame's document is sandboxed without `allow-same-origin`, so its origin is `null` to every browser, and its policy is derived from its declaration as this table gives for every tincture but a canvas, whose page's policy [The canvas page](#the-canvas-page) gives:

| Directive | Value | So the tincture |
|---|---|---|
| `script-src` | the version's own files, the page's nonce, `'wasm-unsafe-eval'` | loads scripts and module scripts from its own files and compiles WebAssembly; no inline script but the SDK, no `eval`, no script of another tincture |
| `worker-src` | `blob:` and the version's own files | runs workers from `blob:` URLs its page makes from its own code: a frame's origin is `null`, so it starts no worker from a URL of the site |
| `connect-src` | the `action` and `invoke` routes, the stream connection over the endpoint's WebSocket origin (`ws://` or `wss://`), the version's own files | fetches only its own files and the routes above |
| `img-src`, `media-src`, `font-src` | the version's own files, plus `data:` and `blob:` where they apply | decodes images, audio and fonts it ships or generates, and loads none from another address of the site |
| `style-src` | the version's own files, `'unsafe-inline'` | uses its own stylesheets and inline styles |
| `form-action` | `'none'` | runs its forms: a submit handler runs, and the form's send is refused, so nothing leaves |
| `default-src`, `object-src`, `base-uri`, `frame-ancestors` | `'none'`, `'none'`, the version's own files, the shell | loads nothing else, frames no address, embeds no plugin, and is framed by the shell alone |

It gets no camera, microphone or screen capture: the endpoint serves every page and file of a tincture or canvas with `Permissions-Policy: camera=(), microphone=(), display-capture=()`, and no capability opens them. It has no cookies and no `localStorage` or `sessionStorage` (the opaque origin has none), no access to `window.top`, `window.opener` or the shell's document, no popups and no top-level navigation. A frame may navigate itself; that navigation carries no `Referer` and nothing the frame was not given, and ends its handshake. Keep all JavaScript in files — an inline `<script>` of your own is blocked without an error.

---

## Game Patterns

A game is a tincture like any other; these patterns keep one smooth inside a frame and inside its declaration:

- **A fixed timestep.** Step the simulation at a fixed rate and interpolate rendering between steps, so physics does not depend on the display's refresh rate.
- **Objects pooled.** Allocate bodies, meshes, projectiles and particles up front and reuse them; allocation in the frame loop is garbage collection in the frame loop.
- **Particles on the GPU.** Animate particles in a shader (a points material or instanced mesh driven by time uniforms), not by writing positions from JavaScript each frame.
- **A fixed set of lights.** Choose the lights once; adding or removing lights recompiles shaders.
- **Physics off the main thread.** Step a WebAssembly physics engine (Rapier, Box2D) in a worker — an inline `blob:` worker is allowed — and post transforms back.
- **Textures compressed.** Ship KTX2 (`.ktx2`) textures and glTF/GLB models; they are served types.
- **Audio decoded once.** Decode each sound into an `AudioBuffer` at load and play buffers; declare `audio_autoplay` if sound starts before a gesture.
- **Refused:** `eval` and `new Function`; imports from a remote URL (bundle every dependency, pinned by the lockfile); secrets of any kind in the frame; persistence outside reagents (save through a reagent the tincture declares); an invocation per frame — invoke on an event such as a save or a level's end, never from the render loop.

Declare `pointer_lock`, `fullscreen`, `gamepad` and `audio_autoplay` only as the game uses them; request fullscreen and pointer lock from a click or key press inside the frame. A frame that holds the pointer when CYFR's prompt opens may keep it: the prompt stays operable from the keyboard, Escape frees the pointer, and the frame cannot act on the prompt.

---

## Limits

| Limit | Setting | What happens |
|-------|---------|-------------|
| Requests per frame | `frame_invocation_max` per `frame_invocation_window_ms` (120 per minute by default), charged on every invoke and action and once per stream connection; a page in Aqua's browser is charged per thread | refused `rate_limited` with its retry seconds |
| Open streams per frame | 32 on its one stream connection; a closed stream frees its place at once, and a renewal keeps every open stream | refused `rate_limited` until one closes |
| Stream connection message | 4 KiB per message the frame sends | the connection closes |
| Request body | a host call's body (1 MiB) per invoke or action | a declared length over it is refused 413 before any of the body is read; a body of undeclared length is read up to it, then refused 413; either way the call rejects |
| Frame credential lifetime | `frame_credential_deadline_s` (one hour), capped by the session's own | the shell renews it while the frame runs, a canvas's while it is shown, and resumes a frame shown again under a new one however long it was hidden; past the session's end refused: open the tincture again |
| Asset credential window | `asset_credential_window_s` (one hour) | the shell mints the next one |
| Version size | the registry's decompressed ceiling (256 MiB) | refused at publish |
| Handshake wait | 30 seconds | the SDK rejects with `no_frame` |

Each setting is a platform setting (see the [Configuration Guide](configuration-guide.md)). Each reagent a tincture runs adds its own manifest's rate and budget.

---

## Security Model

- **The declaration is the ceiling.** A frame opens, and each of its requests is admitted, only for what its version declares. It reaches only the reagents in `dependencies.static`, any installed reagent once `actions` names `execution.run`, the actions in `actions` and the streams in `streams`; everything else is refused before dispatch, and every request is recorded as the gate's decision. Its calls run as its own tincture, one naming another tincture refused `not_found`, and either way a reagent's run asks the person at each guarded call.
- **One credential per open.** The frame credential is minted for one frame of one person, held to that person's session or key at every request, suspended with its frame, resumed under a new bearer with a deadline of its own when the frame is shown again, and revoked when it closes. A copy of it carries exactly the frame's authority for its remaining life and nothing wider.
- **Files by path.** A private version's files open only under an asset credential that names that version's digest; a credential leaked in a URL opens that version's bytes for its window and nothing more.
- **No secrets in the frame.** A reagent's credentials are resolved server-side and outputs are secret-masked before they reach the browser.
- **Call a reagent that guards, not the one that charges.** Anyone holding the frame can call any function of any reagent the tincture declares, bypassing its interface; declare a reagent that validates input and enforces the business rules, and let it call the one that reaches the service.

```
AVOID:
  Tincture → cyfr.invoke("r:local.stripe-charge", "api#charge", input)

RECOMMENDED:
  Tincture → cyfr.invoke("r:local.purchase-flow", "api#buy", input)
                              ↓
                  the reagent validates, then calls r:local.stripe-charge
```

---

## Error Reference

| `code` | When | Fix |
|--------|------|-----|
| `no_frame` | the page is not a frame the shell opened, or the handshake never came | open the tincture from the shell |
| `forbidden` (`frame_suspended`) | the frame is hidden and does not declare `frame.background` | act when shown, or declare `background` |
| `forbidden` (`frame_moved`) | the version changed since the frame opened | open the tincture again |
| `forbidden` (undeclared) | the reagent, action or stream is not in the declaration | declare it and publish a new version |
| `rate_limited` | the frame's request rate or open streams are over their bound | wait the seconds it names; invoke on events, not per frame |
| `invalid_argument` | a request that does not match the wire | pass a reagent's reference, a function's canonical name and an object |
| `unavailable` | the server could not answer | retry |
| Blank page | an inline `<script>` blocked by the policy | move the script to a file |
| "Your canvas did not start." | the canvas did not call `cyfr.ready()` within ten seconds of being shown, failed before it, or could not be opened | call `cyfr.ready()` from a script file once the page has drawn |
| "Your canvas's new version could not be used." | the version on trial did not call `cyfr.ready()` within ten seconds, failed, or its activation did not hold, and the canvas has no earlier working version | call `cyfr.ready()` from a script file, and write a new version |
| "Your canvas stopped." | the canvas's page loaded a second time: it navigated or reloaded itself | never navigate or reload the canvas's page |
| 404 on a file | a type that is not served, a reserved file, or another version's path | ship a served type under the version |

---

## Before Committing

- [ ] `cyfr-manifest.json` has its `tincture` block, and its declaration names every capability, reagent, action and stream the tincture uses — and nothing more
- [ ] Every served file is a served type; no inline `<script>` of your own
- [ ] `cyfr.ready()` is called from the tincture's script
- [ ] A `package.json` ships with its `package-lock.json`, regenerated after every dependency change
- [ ] Built tinctures: `vite.config.js` keeps `base: "./"`, and `cyfr build compile t:local.<name>:<version>` succeeds: it registers the version before it answers, and a registration that refuses the version fails the build in the registration's own sentence, the built `dist/` kept
- [ ] No secret, key or token in any file of the version
