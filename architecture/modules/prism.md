# Prism: the one client

> **Path:** `apps/prism/` (native host), `web/prism/` (`kernel/` browser host and system document, `app/` application and canvas renderer) · **Layer:** Client (trusted host; constrained application) · **Language:** Rust, TypeScript, thin Swift and Kotlin · **CI lane:** `kernel-fortress.yml` (`apps/prism/`, `web/prism/kernel/`), `fast-product.yml` (`web/prism/app/`)
>
> **Related:** [README](../README.md) · [Architecture](../ARCHITECTURE.md) · [Security](../SECURITY.md) · [Verification](../VERIFICATION.md) · [Contracts](contracts.md) · [Canvas](canvas.md) · [Emissary](emissary.md) · [Sanctum](sanctum.md) · [Teller](teller.md)

## 1. Purpose and non-goals

Prism is CYFR's client: one TypeScript application and canvas renderer, run by one of two trusted hosts. The native host is a Tauri 2 program for macOS, Windows, Linux, iOS, and Android *(no release ships it; mobile targets, plugins, and the packages for handhelds are Not built yet)*. The browser host is a small document a home serves at its own origin, so a person joins a shared thread from a link with nothing installed. Both hosts run the same application bundle, the application serves one home at a time, and it reaches that home only through its host.

| Layer | What it is | Holds | Trusts |
|---|---|---|---|
| **Trusted host** | The native Rust host, or the browser's kernel document | The credential, the `/sync` socket, the system surface, secret intake, the device key (native) | The home alone |
| **Application** | `web/prism/app/`: threads, canvas renderer, settings | One port to its host | Nothing; asks its host |

Everything a model, a reagent, or another person contributes to a thread reaches the application as data. Prism executes no page, script, or shader that a thread carries.

**Owns**

- **The native host (`apps/prism/`):** `/sync` and `system.cards` for every enrolled home, the switcher between them, the `cyfr-device/v1` channel, the device key and its user-presence check, asset reads, the system surface, packaging, and update *(state machines, the network to homes and to the account service, and shell window/command boundaries are built, and each desktop's key store, lock watch, and user presence (§4.9); mobile targets and the packages for handhelds are Not built yet)*.
- **The browser host (`web/prism/kernel/`):** the session cookie's origin, `/sync`, the system surface as a top-layer dialog, secret sealing, asset reads, and the passkey redirect.
- **The application (`web/prism/app/`):** every page a person works in, and the client-side renderer of a thread's canvas: 2D board, structured surfaces, and 3D viewport.
- **The `HostBridge` seam** between them (§3.1).

**Never owns**

- **Server crates or the canvas contract.** [Emissary](emissary.md) serves `/sync`, the device channel, and the browser host's static files. The `canvas` family—document, operations, streams, asset inspection, `Pointing`, `Where`, layout, and bounds—is specified in [canvas.md](canvas.md); Prism draws it, casts the ray, and lays nothing out.
- **Authorization decisions or card text.** The system surface shows Sanctum's cards verbatim and relays the person's verdict ([sanctum.md](sanctum.md) §4.10).
- **Credentials the application can read.** No session, certificate, device key, or typed secret is ever present in the application's JavaScript realm.
- **The account pages** (`web/account/`): registration, passkeys, device lists, recovery, and the keys a CYFR publishes with.
- **Server operations.** Starting, updating, backing up, and linking a home belong to the `cyfr` CLI (`apps/codex`).
- **Tinctures and `FrameRequest`.** Prism loads no tincture, in a thread or alone, and opens no frame for one. The system surface renders four card kinds—`Line`, `Ask`, `FreshConfirmation`, and `RestoreChecklist`—and shows a card of no other kind.
- **Delivery while closed.** Prism shows a card when it is running; reaching a person whose client is closed is a chat channel's job.

## 2. Layer, language, binary, and dependency rules

| Property | Value |
|---|---|
| Native binary | `prism` (shipped as the CYFR app), Tauri 2: desktop `.dmg`, an NSIS installer (`.exe`), `.deb`/`.rpm`; mobile `.ipa`, `.aab`/`.apk` *(mobile packages and targets, and shipping: Not built yet; handheld builds are refused at compile time)* |
| Native source | `apps/prism/`, its own Cargo workspace and lockfile, outside the home's |
| Web source | `web/prism/kernel/`, `web/prism/app/` |
| Browser delivery | `cyfrd` loads and verifies `/_k/<hash>.js` (kernel) and `/_app/<hash>/*` (application) at startup, then serves them as immutable assets |
| Native delivery | The same `app/` build and the kernel's system document, embedded in the program from `web/prism/native/`, which `web/prism/build.mjs` writes beside what a home serves *(no signed package yet)*. A home never supplies code to a native client. |
| Rendering engines | WebKitGTK (Linux), `WKWebView` (macOS, iOS), WebView2 (Windows), Android System WebView on Android 12 (API 31) or later; Chromium, Firefox, and WebKit browsers for the browser host |
| Enforced budgets | `app/` first load ≤ 300 kB gzip and its lazy 3D chunk ≤ 800 kB gzip (**Default**) |
| Application framework | **Default:** Preact with signals; **override:** any framework, as nothing outside `app/` depends on it |

```
apps/prism/
  host/        prism-host   Rust library. /sync, homes, device-proof helpers, sign-in, key holder and presence
                            traits, presentation ledger, asset broker, bridge router.
                            No Tauri type, no window.
  net/         prism-net    What carries the traffic: each home's /sync, HTTP door, and device channel, and
                            the account service's logs. It does what the host says, and decides nothing.
  platform/    prism-platform   What each system brings, a folder for each: the key store, the lock watch,
                            and user presence, and on macOS the browser's window for a sign-in, by Swift
                            in swift/. The handheld system surface, with Swift (iOS) and Kotlin (Android),
                            is Not built yet.
  shell/       prism        The Tauri 2 program: desktop windows, capability files, commands, and in
                            src/rest/ a file for each kind of act that is neither a window's, a home's
                            traffic, nor a prompt (sidecar, and mobile gen/apple, gen/android
                            are Not built yet).
web/prism/
  kernel/      Zero runtime dependencies. Two entries: main.ts, the kernel document a home serves,
               and system.ts, the desktop app's system document.
  app/         The application. src/gen/ (generated client), src/canvas/ (renderer), test/.
  shared/      What both read from: how a list is typed into a field and read again,
               what people and the threads they share are called, with two that read alike told apart,
               and how a page of the desktop app reaches its host (native.ts).
```

**Names are told apart, not rows.** The things of a list are given their names first, by `apart` (`shared/src/names.ts`): each as it is seen, with nothing in it that nobody sees, and with a number by the order of their keys where two are the same, though all else that is said of them differs. No number is one that another of them is called by. Every row, option, button and spoken label is then made with that name. `Choices` does it for every picker of the application and `choice` for the kernel's; `Rows`, which `Page.list` draws by, for the rows of a list, one that comes with a later page too; and the kernel's own page for each of its parts. A credential among other words is named between quotes, and told apart as that (`lendable`). A run and a share have no name, and go by when they started or were made. A thread goes by who sits in it, its title, and when it was begun where those are the same.

| Package | May depend on | Never depends on |
|---|---|---|
| `prism-host` | `prima` (codecs and pure rules), its own generated files, the I/O and crypto crates on its reviewed list | Any other home crate; Tauri; any windowing or WebView crate |
| `prism-net` | `prism-host`; HTTP and TLS at the home's own versions; the system's certificate verifier | `prima` directly; Tauri; a list of certificate authorities of its own |
| `prism-platform` | `prism-host`'s traits; OS frameworks, WebView2's interface among them (`webview2-com`, of the version Tauri has it in) | `prima` directly; Tauri; the application |
| `prism` (shell) | `prism-host`, `prism-net`, `prism-platform`, Tauri, and these first-party plugins at exact versions: `updater`, `single-instance`, `opener`, `dialog`, which brings `fs`; `fs` is never registered | Any other plugin; any plugin permission granted to a WebView (§5.2) |
| `shared/` | Nothing | Anything: it is a part of the kernel, whatever else reads it |
| `kernel/` | Its own files, `kernel/src/gen/`, and `shared/` | Any npm package at runtime; `app/` |
| `app/` | npm packages on its pinned list; `app/src/gen/`; `shared/` | `kernel/`; `shared/src/native.ts` outside `src/host/tauri.ts`, and any name of Tauri's; any browser network or storage API |

`prism-host`, `prism-net`, and the shell forbid `unsafe`. `prism-platform` alone may have some, for what a system has no safe way to: its own lints deny it, so each such place stands by itself and says why it is sound. The workspace check holds the crate to those lints, no file of it may lift one for itself, and clippy, which has two of them, runs on macOS and Windows as on Linux. The pure device codecs (`cyfr-device/v1`, certificates, proofs, unlock) live in `prima`, so Sanctum and the host read one implementation.

**Workspace rules for `apps/prism/`.** The workspace stands apart because Tauri's dependency tree, mobile targets, and platform code have no place in `cyfrd`'s lockfile or layer check. It is held to its own contract:

- **One edge into the home's workspace.** `prism-host` depends on `prima` by path and on nothing else there. The edge is an entry of the workspace check's roster ([ARCHITECTURE.md](../ARCHITECTURE.md) §2.2), and a change to `prima` runs this workspace's tests.
- **Locked and reviewed.** `Cargo.lock` is committed and every build passes `--locked`. `deny.toml` admits crates.io alone, no git source, the home workspace's license list, and no open advisory. The lint table and `rust-version` equal the home workspace's; the workspace check compares them. What each crate and its build script is built of, on every system and on one, is a reviewed list, with each feature (`apps/prism/host/tests/shell_boundary.rs`); a crate more is a change of it too.
- **One library for TLS.** `aws-lc-rs`, as in the home. `prism-net` provides it to the process as its first act, and what else connects, the updater with it, uses that: neither names one of its own, and without it neither connects.
- **Platform code.** The Swift that macOS needs (`platform/swift/`) is compiled by the crate's own build script with Apple's compiler, for the oldest macOS the package is for (`tauri.conf.json`). It uses no package, and a warning ends the build. Gradle, with dependency verification and a lockfile, and Swift for iOS are Not built yet.
- **The web side.** `package-lock.json` is committed and builds run `npm ci`. `app/`'s runtime dependency list and its build inventory (§5.3) change only by review.
- **Generated files.** `contracts-gen` writes `apps/prism/host/src/gen/` (the `kernel_only` list, the `door: http` list, the catalog digest, and the card kinds). The lane classifier sorts each fragment by its owning family ([VERIFICATION.md](../VERIFICATION.md) §6.1).

Every shape that crosses a seam is generated from the catalog or pinned by a vector ([contracts.md](contracts.md)).

## 3. Public contracts and owned state

Prism owns no table in a home. On the device the native host keeps the device's key (§4.9) and one file, `kept.json`, in the app's own folder of its person's local data and for that person alone. It holds the account and whether it is signed in, at most one pending sign-in attempt, and each enrolled home under the account it was added by, with its name and the id that home calls this device by. Neither proves anything without the key, and no certificate is kept. It is read whole or not at all and written whole or not at all. Where it does not read, nobody is signed in: the app says so, and its person signs in and adds their homes again. It names a home no longer than the home is kept: not as the one that was shown last either. Where it cannot be written, the person is told once, before the list of homes or the sign-in's page that stands there, it is tried again every 30 seconds while the app is open, and until then the next start goes by the one before. A sign-out that cannot be written takes the file away, so that no start signs anybody in again. The session, every asset, and everything the application reads live in memory and end with the process. The application keeps nothing between launches on any host (§4.15).

### 3.1 `HostBridge`: application ↔ host

The application's only way out is the `Kernel` class (`web/prism/app/src/kernel.ts`), over whichever transport its host hands it. One application realm serves exactly one home, on every host: a browser page is its home's, and a native `main` WebView is created for one home and destroyed before another is shown (§4.12). The bridge therefore names no home in either direction. The browser host transfers one `MessagePort`; the native host offers one command and one channel (`src/host/tauri.ts`). The messages are identical on both and pinned by `contracts/vectors/host_bridge.json`.

```ts
// Every message names the epoch of this realm's one home, in both directions and on both hosts.
type FromApp  = { epoch: number; msg: ToHost };
type FromHost =
  | { epoch: number; msg: ToApp }
  | { t: "home"; home: Home; bar?: true; draft?: string; page?: Page; refused?: { op: string; args: object } } // this realm's home, whenever anything of it changes; `bar`, `draft` and `page` in the first alone, `refused` once
  | { t: "sys_state"; open: boolean; waiting: number }; // that the host is asking, never what; `waiting` counts this home's cards

type Home = {
  origin: string;   // the home's exact origin
  name: string;     // as the person named it on the host's page
  epoch: number;    // counts this home's sessions on this host
  activation: string; // the home's activation, as its last `ready` named it
  state: "live" | "lost" | "locked" | "key_locked" | "mismatch" | "signed_out";
};

type ToHost =
  | { t: "op"; id: number; op: string; args: object; idem: string }
  | { t: "sub"; id: number; stream: string; args: object; cursor?: string; credit: number }
  | { t: "unsub"; id: number }
  | { t: "credit"; id: number; n: number }
  | { t: "asset"; id: number; thread: string; blob: string }
  | { t: "cancel"; id: number }                          // an `asset` or `host` request still waiting
  | { t: "draft"; draft: string }                        // what the person has not sent yet, for the host to hold (§4.12)
  | { t: "page"; page: Page }                            // which page the person is on, by its name alone, for the host to hold
  | { t: "unread"; unread: boolean }                     // whether something is there that the person has not seen, and never what (§4.12)
  | { t: "host"; id: number; act: "secret_form"; arg?: string }   // with a credential's ID: for what it holds instead
  | { t: "host"; id: number; act: "pair_form" | "share_form" | "security" | "homes" }
  | { t: "host"; id: number; act: "cards" }                       // to ask again what was set aside (§4.5)
  | { t: "host"; id: number; act: "open_link" | "copy"; arg: string }
  | { t: "host"; id: number; act: "download"; arg: Saved }
  | { t: "host"; id: number; act: "pick"; arg: { accept: string[]; many: boolean } };

type Saved =
  | { kind: "file"; path: string }                       // a path among the person's files in that home, as `file.read` takes one
  | { kind: "attachment"; thread: string; message: string; index: number };

type ToApp =
  | { t: "ret"; id: number; ok: unknown }
  | { t: "ret"; id: number; refusal: Refusal }
  | { t: "ev"; id: number; seq: string; data: unknown }
  | { t: "end"; id: number; reason: string };
```

**Home binding.**

- **One realm, one home.** Everything a realm sends is for its own home and everything it receives is of that home. It is told nothing of any other: not that one exists, its name, its state, or its cards.
- **A new request brings a new number.** `op`, `sub`, `asset`, and `host` each introduce an `id`, and those rise strictly within one epoch; one that does not is refused (`number_reused`). `unsub`, `credit`, and `cancel` name a number already introduced: `unsub` and `credit` an open `sub`, `cancel` a waiting `asset` or `host`. One that names anything else is dropped, and none of the three is answered.
- **A new session** for a home raises its `epoch`. The host then ends every stream of the old epoch (`end`, `session`), answers its waiting requests `uncertain`, and delivers nothing more under it. A message naming an epoch that is over is refused.
- **A new activation** under the same session means the home restarted (§4.4). The host ends every stream of that home (`end`, `activation_changed`) before it sends `home` with the new `activation`, and resumes none from a cursor. Whatever the application was reading, it reads again from the start; an answer that arrives for a reading begun under the earlier activation is dropped by its reader.
- **`bar`** says in the first `home` message that this host has a bar of its own, where its person finds *Security* and the count of what they set aside, as a browser host does. Of a host that says nothing of it the application shows the ways there itself (§4.12).
- **`draft`** is opaque to the host, at most 64 KiB, and answered by nothing; the newest replaces the one before.
- **`refused`** is a call of the application's own that its person signed for and the home itself then refused, also where it was too busy or closing to read it, with the arguments it was sent with and why in the home's words (`why`), so that a form need not be filled in again. A host gives it in a `home` message, to the application that made the call and in the session it was made in, once nothing of the host's own is open over the application: an application that is taken down before it heard is told as it is loaded anew. The host keeps nothing of it once it was heard. The application takes its person to the page of the form the call was sent from, for the forms that make and change a program and a tool server and the one that makes a webhook, and keeps it with that page until it is opened again or let go. Whoever is on that page already sees it said there in place, and whoever typed something on another page stays there and is told where it is kept: nothing that was typed is lost for it. The page says under its name, before anything else, that the change was not made and why, with *Open it again* and *Let it go*: it opens, fills in and scrolls nothing by itself. Opened again, the form is as it was sent only where nothing moved: the very thing at the revision it was sent for, a webhook's function at the digest it was sent with, and every credential it names still the same entry. Where anything moved the form opens on what is there now, or as the form for a new one where the thing is gone, unfilled, and what was sent stands above it as text to take over by hand, each credential by its name and one that is there no more said as that. It is not opened before what it stands over was read, nor over a form that stands open, be it to change a thing, to add one or to try a tool, also one opened while it was read: the page says why, and keeps it. Whoever leaves the page or lets the call go while that is read ends the opening: nothing opens after, and the call is there again only for whoever left. What a webhook gives its reagent's function is sent only as it stands in the form, with the digest of what the form showed. A call that nobody took up stays over a lost connection and a home that began again, and goes with the session it was handed back in, and one that no form of the application sends is said on no page. No other application is told of it, and nothing the host asked for itself is ever in it. Nor is a call that was done, that may have been done, that waits for another card, that another window did, or that the host could not keep or whose answer it could not read.
- **`page`** is one of `thread`, `entries`, `automation`, and `files`, or a section of the settings, each by its name as `settings.registries`, and answered by nothing; the newest replaces the one before. It names the page and nothing the page shows. A host gives it back in the first `home` message, so an application that is loaded anew, after a signature in a browser or a WebView that died, opens where its person was. A browser host keeps it in the tab's session storage, over the visit to the account's pages too.
- **`entry`** stands beside the page `entries` in that first message where its person left to sign for a publication (`entry.publish`) that this very application asked for: the entry of that call, so that they are back on its page, under the host's word of how it ended. It is read from the call the host holds for the signature, is told until the application says which page it is on, and is kept nowhere else.
- **`signed`** says that a call its person signed for on the account's pages is done, whether the application or the host asked for it. A browser host says it too of what was done on its own pages that nothing was signed for: a chat that was paused, an answer that was forgotten, an invitation. It says it once the last of them has closed, and of what was still on its way by then once that is done. A page that was opened and closed again says nothing. It is not said of a call that was refused, that another card is asked for, or of which it is not known how it ended. The application is loaded while that call is still on its way, so what it read may be of before it.
- **What may be of before is read anew,** by one rule for every page: once a signed call is done (`signed`), and once the home is back that was out of reach or began again. The page its person is on is read anew, and stays scrolled where it was. Where they typed or pressed something, or are in it by the keyboard, that and the answer to it stay: what the page lists is read anew where it stands. Registries, Usage, This CYFR, Appearance, the page of an entry and one of a file show more than lists, and say that they may still show what was there before. What the forms of any page offer to choose from is read as the page is opened, and not again then. A thread and a run hear of what is new by their streams.
- Switching away from a home, and removing it, ends its realm (§4.12).

**Requests and their answers.**

| `Kernel` member | Message | Host rule | `ok` |
|---|---|---|---|
| `call(op, args)` | `op` | Carried as a `/sync` `call`. Refused when the catalog marks the operation `kernel_only`, and refused for one that declares `door: http`, as `canvas.asset` does: only the broker reads it (§4.11). | The operation's answer |
| `sub`, `follow` | `sub`, `unsub`, `credit` | Carried on the stream's declared lane against the application's credit. A `kernel_only` stream is ended `refused`. `follow` rereads after `gap`. | — |
| `asset(thread, blob)` | `asset` | §4.11 | `{media: string; size: number; bytes: ArrayBuffer}` |
| `form(act)`, `replace(entry)` | `host` | Opens one of the host's own pages on the system surface. For a credential that is there, the host reads what is known of it itself: the application names it and says nothing else of it | `{state: "done" \| "signing" \| "closed"}` and nothing typed |
| `cards()` | `host` | Asks again the cards that were set aside, the first of them first. The application knows how many wait and nothing else of them, and names none | `{shown: {}}` |
| `openLink(url)` | `host` | §4.10 | `{opened: {}}` or `{cancelled: {}}` |
| `copy(text)` | `host` | §4.10 | `{copied: {}}` or `{cancelled: {}}` |
| `download(saved)` | `host` | §4.10 | `{saved: {}}` or `{cancelled: {}}` |
| `pick(accept, many)` | `host` | §4.10 | `{picked: {name: string; media: string; size: number; bytes: ArrayBuffer}[]}` or `{cancelled: {}}` |

**Bytes travel inside the `ret` that answers their request**, so a payload is correlated by that `id` and nothing else. In a browser the buffers are the message's transferables. Natively the `ret` is one binary channel message: a four-byte big-endian length, the JSON envelope with each `bytes` member written as `{"$bytes": [offset, length]}`, then the bytes.

| Limit | Value |
|---|---|
| One message as JSON; its depth | 256 KiB; 64 |
| An `op` message, the one exception | Its `args` up to 1 MiB, and 4 KiB beside them. The host sends it over the HTTP door when its `/sync` frame would pass 256 KiB. |
| `open_link` address; `copy` text; `Saved.path` | 2,048; 65,536; 1,024 characters |
| `download` | 64 MB |
| `pick` | 16 files, 20 MB each, 64 MB together; 16 `accept` entries |
| `asset` | 20 MB ([canvas.md](canvas.md) §4.4) |

**Refusals a host gives itself**, each with its `prima::Refusal` class in `host_bridge.json`: `kernel_only`, `use_asset`, `malformed`, `unsendable`, `number_reused`, `epoch_over`, `too_large`, `busy`, `card_open`, `form_open`, `question_open`, `not_granted`, `asset_corrupt`, `catalog_mismatch`, and `uncertain`. A `Saved.path` names nothing on the device: a native host never takes a path of its own file system from the application.

No message carries HTML for a host to render, a credential, a card's content, or a device signature.

### 3.2 The system port: native host ↔ system document

The native host renders nothing itself. It shows the kernel's system document (`system.ts`) in a surface the application cannot reach (§4.5) and speaks to it over a private port, pinned by `contracts/vectors/system_port.json`:

```ts
type Showing  = { token: string; seq: number; home: HomeFace | null };  // token: 32 random bytes, base64url, one use
type HomeFace = { name: string; origin: string; account: AccountFace }; // the host's own record of the home
type AccountFace = { id: string; name?: string };                       // the account it is signed in to; the document has the words

type ToSystem =
  | { t: "card"; showing: Showing; card: Card; own?: true; again?: true } // a stored card record, unchanged; own: a call made in this app waits for it; again: in the place of one that was signed
  | { t: "page"; showing: Showing; page: Page }
  | { t: "ask";  showing: Showing; ask: "open_link" | "download"; facts: Fact[] }
  | { t: "arm";  token: string }                                         // the guard elapsed with nothing changed
  | { t: "wait"; token: string }                                         // a sign was taken; presence is being asked
  | { t: "say";  token: string; field?: string; refusal: Refusal }       // a submit was not taken, and why
  | { t: "ret";  token: string; id: number; ok: object }                 // what a form's call came to, as the home said it
  | { t: "ret";  token: string; id: number; refusal: Refusal }
  | { t: "changes"; token: string; lost: boolean }                       // what the form follows said something, or cannot be heard for now
  | { t: "close"; token: string; why: Why };

type Why = "answered" | "settled_elsewhere" | "withdrawn" | "expired" | "revoked" | "replaced";

type FromSystem =
  | { t: "verdict"; token: string; verdict: Verdict }
  | { t: "submit";  token: string; submit: Submit }
  | { t: "answer";  token: string; yes: boolean }
  | { t: "closed";  token: string }                                       // done with a page or a question; of a card: set aside
  | { t: "call";    token: string; id: number; op: string; args: object } // a form's call to the home it is of
  | { t: "copy";    token: string; id: number; text: string }             // answered `ret` with `{}`
  | { t: "visit";   token: string; id: number }                           // the provider's page the last answer named; answered likewise, once it is open
  | { t: "sign_out"; token: string; id: number };                         // of the account, on this device; the page closes, or it is answered why not
```

`Card`, `Fact`, and `Verdict` are the catalog's (`system.yaml`).

**Registration is not a response.** The document's first act is `system_listen`, which hands the host its channel. It carries no token, because none exists yet: the host authenticates it by the document instance alone and takes it once (§5.2). Until then the host sends nothing, so no presentation and no token precede the channel. Every message of `FromSystem` comes by one command, and needs the live token of the presentation it is of (§4.6). The first four are responses. The last four are a form's alone and all come by `system_call`: each has a number, is answered under it, and does not spend the token.

**Pages.** `Page` and `Submit` are closed unions with one shape for each page. The host's own pages hold what the host knows, and a submission is that page's own fields, never a free map:

| `page` | `Page`, from the host | `Submit`, from the document |
|---|---|---|
| `homes` | `homes: {home, name, origin, state, note?, waiting, shown}[]`: each home's connection state, what else there is to say of it (`note`, §4.12), how many of its cards wait, and which one the application shows | `act`: `{show: {home}}`, `{add: {address}}`, `{rename: {home, name}}`, `{remove: {home}}`, `{browse: {home}}`, or `{unlock: {}}`, which has what keeps the device's key asked to open where a row's state is `key_locked` |
| `sign_in` | `step: "start" \| "waiting" \| "confirm_account" \| "failed"`, with `name` and `code` while waiting, `account` to confirm, `why` when failed | `act`: `{start: {}}`, `{cancel: {}}`, or `{confirm: {}}` |
| `form` | `form: "secret" \| "pair" \| "share" \| "security"`, `accounts`: the host of the account service, `entry?`: the credential a `secret` replaces, `done?: {op, args, title, ok}` or `{op, args, title, refusal}` | None: a form calls its home |
| `works` | Nothing: that what was signed for is being done | None |
| `notice` | `notice: "card"` with `title` and `why: "settled_elsewhere" \| "withdrawn" \| "expired"`, `notice: "late"` with `title` and `says`, the home's own words, or `notice: "not_finished"` | None: it is only read |
| `update` | `step: "asks"`, with `this` and `newer`, the two releases, `older` and `unknown`, homes by their names, and `why`, what came of it before, or null; `"fetching"` or `"installing"`, with `newer`; `"fetched"`, with `newer` and the `command` by which its person installs it | Nothing beside `page`: at `asks` to begin, at `fetched` to have the command on the clipboard. At the other two nothing is taken, and the page is only closed |

| Bound | Value |
|---|---|
| A name; an address | 80; 2,048 characters |
| Any list the host gives | 200 entries |
| A form's calls on their way at once | 32, each with arguments of at most 1 MiB |

A `submit` that is not its page's shape, names another page than the one presented, or passes a bound is not taken: nothing is called, the token stays live, and the host answers `say`, naming the field. A `submit` that is taken spends the token.

**A form is the kernel's own, on both hosts.** What a form reads of a home, asks, checks, seals, sends, and says after is written once (`forms.ts`, `own.ts`, `intake.ts`, `placement.ts`). In a browser it calls the home over the kernel's own session. In the native host it asks Rust, by `call`, which holds the session and the key and decides:

- **One table says which operations each form may call**, and which stream it follows (`prism_host::system::form`). The vector has the same table, and a test runs every form of the kernel's against it, so neither side has an entry the other lacks. A call the table does not have is answered `kernel_only`. No form has `system.settle`, `system.cards`, `session.unlock`, or `session.lock`: those stay Rust's.
- **What changes something waits for the guard.** An operation the catalog marks `effect: read` may be called while the form stands. Any other only once the presentation is armed; before that it is answered `guarded` and nothing is sent.
- **The home is Rust's to say.** A call names none. It goes to the home the form was opened for, in the session it was opened in, with an idempotency key the host draws. A number is used once, each higher than the last. The host takes each command in a task of its own, so either page of the app runs one once the host has answered the one before (`web/prism/shared/src/native.ts`).
- **A call that has to be signed for** ends the form: the host keeps the call as it was made and shows its card next. Once it is signed the host makes the call again, and then shows the same form with `done`: what was asked, what its card was called, and what it came to. The kernel's words for that are the browser's.
- **What is at work keeps nobody waiting.** Until it is known how such a call ended, `works` says that it is being done, and only while nothing else is there to show. Its person may close it. It goes for good as a card, a page or a question of any home comes, and as its own home is out of reach: one home that is slow, or says nothing, is in no other's way. How it ended is said all the same, once it is known.
- **A provider's page** is opened by `visit`, which is answered once it is: only then does the form say to go on in the browser, and it closes as its person comes back. The host has its address from the home's answer to `vault.authorize`, which has to say `returns: "native"`, and takes none from the document (§4.8).
- **Each form is of one presentation.** What it began is asked under that token alone and answered to nobody once the form is gone, nor where its page is shown anew: the calls of each presentation are its own, whatever their numbers. While it reads its home it says so and can be called off, and where nothing could be read it says that. The Security page has *Sign out of this app* there, which in a browser stands in the bar.
- **Closing** a form answers whoever asked for it: `done` where something was changed in it, `closed` where nothing was, and `signing` where it ended in a card. Where something was changed, or what was signed for is done, the application's next `home` message says `signed`.

The browser host needs no such port: its kernel document renders the same card and form modules in its own realm.

### 3.3 Contracts with a home and the account service

| Contract | Pinned by | Used by |
|---|---|---|
| `/sync` frames, lanes, credit, cursors, liveness, and `ready` with `catalog` and `release` | `sync_wire.json` ([emissary.md](emissary.md) §4.2) | Both hosts |
| The catalog digest | `catalog_digest.json` (§4.4) | Both hosts, `cyfrd`, the generator |
| The HTTP door, `POST /api/v2/call/<op>` | [emissary.md](emissary.md) §3.2 | Both hosts: asset pieces, and a call too large for one frame |
| The `canvas` family and its shapes (`NodeView`, `Change`, `Present`, `Where`, `Pointing`, `Pick`) | `canvas_scene.json`, `canvas_ops.json`, `canvas_pointing.json`, `canvas_layout.json` ([canvas.md](canvas.md) §3.7, §7) | The application |
| `system.cards`, `system.settle`, card records | `system_cards.json`, `contracts/authority.json` | Both hosts |
| Secret intake | `teller_intake.json` ([teller.md](teller.md)) | Both hosts |
| Fresh-confirmation records and digests | `confirmation.json` | Both hosts |
| A home's account directory | `login_directory.json` (`data-account-directory` on `GET /login`) | Both hosts |
| `cyfr-device/v1`, certificates, proofs | `device.json`, `device_cert.json` ([emissary.md](emissary.md) §4.9) | Native host |
| `session.unlock`, `session.lock`, and the one-use ticket | `device_unlock.json` | Native host |
| Native sign-in on the account pages | `native_sign_in.json` (§4.2) | Native host, `web/account/` |
| The return of a provider grant | `oauth_return.json` (§4.8) | Both hosts, Emissary, Sanctum |
| Browser sign-in | `sign_in.json`, `POST /auth/sign-in` | Browser host |

## 4. Core mechanics and invariants

### 4.1 Boot

**Browser host.**

1. `GET /` (or `/login`, `/setup`, `/invite`) returns the kernel document: static markup, one script, no user data.
2. The kernel opens `/sync` and sends `hello`. With a session the home answers `ready`; without one it answers `revoke {reason: "no_session"}` and the kernel shows sign-in.
3. Sign-in runs on the account pages. Only the kernel reads the return fragment, at `/login` alone, and exchanges it for an `HttpOnly`, `SameSite=Strict`, host-only cookie. A tab that left with a setup token or an invitation code and comes back with nothing signed, as when its person took longer to get an `@name` than a request lasts, offers the same door again: the tab keeps the word, through a reload too, until that door is handed it or `/` is opened. The word it kept is offered once the home has said that nobody is signed in, since a browser may bring back a tab's storage as it was before the word was used. A page the browser brings back from its memory loads again. While nobody is signed in, the page says in its middle what there is to do, with the same way on there as in the bar. A page a setup or invitation link opened says what the link does, that its person signs in on the account pages and comes back, and that whether the link is still good is checked once they are signed in: the home tells nobody who is not signed in what a word is worth. Any other page says that its administrators let people in, and to ask one of them to be let in: that holds for somebody who was never let in and for somebody who was removed, whom an invitation does not bring back. A link is told as ended only for the home's own word of it, with what to do: a setup link that opens nothing (`setup_closed`), or an invitation that let nobody in (`not_admitted`) because it was used, taken back or ran out, or because its account may not come in, which the home does not tell apart. Anything else passes and leaves the link as good as it was, with its button to press again: a home that was not reached or is busy, a signature whose time ran out, an answer that did not read. The first request, for what to sign, carries no word of a link and judges none.
4. Once `ready` agrees (§4.4), the kernel subscribes to `system.cards`, loads `/_app/<app>/` into its sandboxed frame, and transfers the port. A later `ready` naming a new `app` hash reloads the frame once nothing is presented.

**Native host.** One app holds one account at a time, for every home it enrolls. Nothing below happens while the app is signed out (§4.2).

1. **Account.** With no account, or signed out, the host shows sign-in on the system surface and runs §4.2. It goes on only once that ends signed in.
2. **A home.** The host goes to a home it is new to by the home's `GET /login`, whose `data-account-directory` it reads without running script: one that names another directory than the account's, or none, is told as that and gone no further with. It dials `/device/websocket` and says `hello`, which brings the key's ID, its account, its `holder_kind`, what the device calls itself, as the account pages are told it, and any setup token or invitation code. The device signs the home's sign-in request, and the home, which reads the key itself from the account's log, admits it. Where its person has to let it in first, the home says `waits` with a message, and that message is all the app shows of the home until they have. Each time the device does not come in, whoever adds the home is told, by the home's own words where it gave any, and the home is tried again. A setup token or invitation code is good once: where the device signed a hello that brought one and heard nothing of it, the next goes without it, and it is brought again only once the home has said that it did not let the device in. The host keeps what the home calls the device, with the key it was called so by, and nothing else of it: by another key of its own the device is a new one there, and says hello. On every later channel, and halfway through each certificate on an open one, it asks for a new certificate (`renew`) and proves its key, which is all a home goes by: the certificate itself is dropped as it comes. A home that takes the key no more is said hello to again, and says why.
3. **A session.** Over the device channel the host calls `session.unlock`, posts the one-use ticket to `POST /auth/device/complete` itself, and keeps the resulting session in process memory. It dials `/sync` under that session with the home's exact `Origin`. The session goes on while the home sees the device. The channel is asked whether it is there once nothing came over it for 10 s, and is taken for lost where nothing comes for 30 s more, which a home may take to read an account, and before it takes the device for gone. One that is lost is dialed again at the reconnect delay (§4.4), or when the home says it may be (`retry_after_s`), and a session the home still has goes on over it. Another is unlocked only where `/sync` says that this one is over.
4. **The application.** Steps 2 and 3 run for every enrolled home, and each home's `/sync` and `system.cards` stay up whichever home is shown. The host creates the `main` WebView for one of them, the home last shown, loads the embedded bundle, sends `home`, and enables the bridge once that home's `ready` agrees (§4.12).

### 4.2 Native account sign-in

`cyfr-native-sign-in/v1`, pinned by `native_sign_in.json`, is the one protocol between the native host and the account pages. The account's passkey is used only in the operating system's own browser context, never in a WebView of the app.

```text
 host                                  account pages (system browser)             account log
  │ draw attempt, make offered key           │                                         │
  │ show device name and code                │                                         │
  ├─ open /account/device#<request> ────────►│ show device name and code               │
  │                                          │ person confirms they match, uses passkey│
  │                                          ├─ add the offered key as a device ──────►│
  │◄─ run.cyfr.app:/account/done?attempt ────┤                                         │
  ├─ read and verify the log ─────────────────────────────────────────────────────────►│
  │ adopt the key, or destroy it                                                        │
```

1. **Initiation.** The host draws `attempt`, 32 random bytes, and makes a fresh Ed25519 key in the holder as *pending* (§4.9). It keeps `{attempt, kid, expires_at, account?}` with the pending key, so a return after the process died is still matched. `account` is there from the start when the app already has an account and its person asks for no other (step 12), and is written when a `done` is accepted. One attempt is open at a time and lives 10 minutes.
2. **The request** is the fragment of `<account origin>/account/device`, so no server receives it: `{v, attempt, key, kid, code, name, holder_kind, expires_at, account, known}`. `kid` is the key's identifier as `identity.json` derives it from the public key. `code` is the key's short code: the first 16 lowercase hexadecimal digits of the `kid` after `sha256:` (carried as 16 plain hexadecimal digits in the request, and displayed in groups of four on screen). `name` is the device's display name: what the computer is called, on one line, without what nobody sees, and cut to 64 bytes. A name of more, or with a control character or one of Unicode's bidirectional controls, is none, as at a home. `expires_at` is the attempt's own. `account` is the account the app has, or absent where it has none or its person asks for another, and `known` the `kid` of a key this device already holds and that opened since the app started (§4.9), or absent. The page derives `kid` from `key` and `code` from `kid` itself and refuses a request whose own differ. The request names no return address: the page returns only to the fixed link of step 5.
3. **Explicit enrollment.** The page shows the device name and code and asks the person to confirm that the app shows the same, then asks for the passkey with user verification. The host's system surface shows the same name and code for as long as the attempt is open. The page does nothing without that confirmation, whatever opened it. Each of the two stands under a label of the page's own, and the name in quotation marks as what the device calls itself: whoever wrote the link wrote it. Somebody with no account, or with a recovery code and no passkey, goes from here to the page that makes one, which takes the request along and leads back here with it. The making of an account is not stopped by the request's time: it ends with the @name, and with the way back to the app where the time is over by then.
4. **What the page writes.** Where the request names an `account`, a passkey of any other is refused before it signs, in words that say whose the app is. If the account's log already lists `known` as a device of this account, the page adds nothing. Otherwise it appends the offered key as a device key, signed by the passkey's account key.
5. **Return.** The page navigates to `run.cyfr.app:/account/done?attempt=…&account=…&kid=…`, or to `run.cyfr.app:/account/none?attempt=…` when the person cancels. Where no passkey was used, or none was accepted, the page says so and asks again. It offers the link it navigates to as a button too, since a browser may hold back one that nobody pressed. An answered request leaves the page's address, so that neither a reload nor the browser's history asks it again.
   - **In time.** From `expires_at` on the page asks for nothing and writes nothing: it looks before the passkey, after it, and right before it sends the entry. It then says that the sign-in ran out of time and leads back to the app to begin again. The browser runs on the app's own computer, so both read one clock, and a wrong one is wrong for both alike. On a computer whose clock is set while an attempt is open, or for a link opened on another computer, the page may be early or late: early, the person begins again; late, the app takes no answer by its own time, and the key is one that nobody holds, as in step 11. Neither the home's clock nor the account service's decides anything here.
   - **With an outcome unknown.** Where an entry was sent and no answer came, whoever cancels, or is late, is not told that nothing happened: the page reads the log, says that the device is on the account or may be, by its code, and leads to the account's devices. It does so too where the entry landed as the time ended.
6. **The return is transport, not evidence** (§4.3). The host accepts a return only for the attempt that is open, compared in constant time, once, before `expires_at`. Its `kid` must be the offered key's or `known`, exactly. A `done` that names another account than the request did adopts nothing: it ends the attempt, and the person is told so. An accepted `done` writes its `account` into the pending record and prompts the read of step 7; it completes nothing by itself.
7. **Key reconciliation.** An account's log is read by its account, never found from a `kid` (`directory_wire.json`). The host reads the log of the account the attempt is for and verifies every entry itself (`identity.json`). What comes of a read that nothing waits for any more decides nothing. A read settles which key this device holds, and nothing more:

   | Outcome | When | What becomes of the keys |
   |---|---|---|
   | Listed | The verified log lists the offered key, compared by its public key, as a device of that account | The pending key is adopted as the device's key |
   | Listed as `known` | The verified log lists `known` and not the offered key | The pending seed and its record are destroyed at once; the device keeps the key it had |
   | Absent | The log verifies up to its current head and lists neither | The attempt ends and the pending key is destroyed |
   | Not trusted | An entry fails verification, or the log forks from or is shorter than a head the host holds | Nothing is adopted, the attempt ends, the pending key is destroyed, and the host says the account's record could not be trusted |
   | Unreachable | The directory does not answer | Nothing is decided. The pending key and its record are kept, and the read is tried again at the reconnect delay and at each start, for at most 24 hours past `expires_at`; then the key is destroyed |

8. **Authorization to connect is a separate thing.** Holding a key that an account lists does not sign the app in. The app becomes signed in only when all three hold, in this order: the host accepted a `done` for the attempt that is open; the read that `done` prompted ended *listed* or *listed as `known`*; and the person then confirmed, on the system surface, the account the host shows them, by its name and the end of its id. The confirmation is asked after either successful outcome alike. Until it is given the host connects to no home, opens no device channel, and unlocks no session.
9. **Cancellation, `none`, expiry, and restart leave the app signed out.** The person can cancel on the system surface at any time. On cancel, on `none`, at expiry, and at a start that finds a pending key, a host that holds an account for the attempt makes the read of step 7 once more, since a `done` may have been lost after the page had written. That read reconciles the key and stops there: it asks for no confirmation and signs nothing in. A device that was signed out stays signed out, however many of its keys the log lists, until a new attempt completes step 8.
10. **A return that starts the app comes first.** At a start that finds a pending key, the host takes the link the process was started with before it decides anything about that key. A `done` or `none` matching the kept, unexpired attempt is a return like any other: steps 6 to 8 run on it. Only a start that brought no matching return goes on to step 9 or 11.
11. **A lost first return.** An attempt that named no account and whose `done` never arrived leaves the host with no log it can ask about its key. It does not guess one. On cancel, at expiry, and at a start that brought no matching return, the host destroys the key and its record, stays signed out, and sign-in begins a new enrollment session on the account pages with a new attempt and a new key. If the page had enrolled the lost key, it stays in that account's device list under its code, a device nobody holds, for its person to remove there.
12. **Another account.** While nobody is signed in, the sign-in's page names the account the app has and offers *Use another account*. That is an attempt like any other, whose request names no account, and the browser says for which it is. Until that account's log lists the key, the app is of the account it had, and whoever cancels finds it so. From then on it is the other's, which begins with no homes. The first one's homes stay in the record and are shown to nobody, until its person signs in with it again the same way or has them forgotten: the sign-in's page says that homes of another account are kept, and has *Forget them* beside it. It has *Forget this account* too, which takes the account the app has, its homes, and the device's key off this computer. Both are asked once more, and where a key cannot be deleted its account is not forgotten, which the person is told. Where that is because their keyring is locked, the press has its window ask them. Where it is for anything else, they are told to remove this computer from the account's devices. Either way the press has the account's log read, though nobody is signed in: once that lists the key no more, the account is forgotten here too, also by whoever lost their keyring's password. A home and the account's log go on listing the device until its person removes it there. This device then has a new key, by which each of those homes lets it in as it does a new device of a person it knows (§4.1).

No pending key outlives its attempt except while its directory is unreachable, none is ever adopted without a verified listing, and no listing signs the app in without the person's confirmation.

**Recovery.** A recovery code is typed on the account pages alone. The host has no page for one: whoever lost every passkey comes back to their account there first, and then signs in to the app.

### 4.3 Return links

A return link brings the person back from the system browser. It is delivered by the operating system, which any other program may imitate or intercept, so it carries nothing that is usable without what the host already holds, and the host treats it as untrusted input.

- **The scheme** is the reverse-domain private-use scheme `run.cyfr.app` (RFC 8252 §7.1), registered by each package. It is used for three paths alone: `/account/done` and `/account/none` (§4.2), and `/oauth` (§4.8). A home may be anywhere, and a package can claim only addresses named as it is built: so an invitation, a setup link, and an address are pasted into *Add a CYFR* (§4.12), and a thread's link opens in the browser.
- **Parsing.** The host parses a link in Rust, accepts only those three paths with their exact parameter names and lengths, and never hands a link to the application. A link comes to Rust as the program's one argument, which a second start hands to the running program, or on macOS as the framework's own event for it. The `deep-link` plugin is not used: it tells each link as an event of the framework's, to whatever may listen. A link that comes before the host is there is kept for it. One that is none of these changes nothing.
- **In front.** The browser comes before the app, and the app before the browser, by the press of its person that asked for it, and by nothing else: a start that nobody pressed for leaves them where they are, and the desktop says that CYFR is ready.
  - *Linux:* a desktop brings a window to the front for a token of the last press. The app gives the browser one as it opens a page, by the desktop's own way and not by `xdg-open`, which has none. A start of the app has one in its environment. `single-instance` hands on arguments alone, so that start goes on from there with the token as an argument beside the link (`--press=`), and the program that runs brings its window to the front with it. A desktop gives no token to a browser whose entry does not say `StartupNotify`.
  - *Windows:* the start that was pressed for has the right to the front and hands it on. The app asks for the front and takes it by no trick.
  - *macOS:* the system does both, with the page and with the link.
- **One program.** On Windows and Linux a second start hands its argument to the first by the framework's `single-instance`, and ends before it opens the key's store or a home. macOS starts no second one. What comes this way is any program's of the same user, and is untrusted like every link. **Stated limit:** on Windows the second start gives up after 10 seconds, so a link is lost that comes while the first is held up for longer, as by making its first window on a slow computer. Its code is not used by then, and the button on its page brings it again.

| Platform | Opened in | An existing process | A cold start | Cancellation |
|---|---|---|---|---|
| macOS; iOS *(Not built yet)* | `ASWebAuthenticationSession` with the scheme as its callback (`Platform::sessions`), in the person's own browser and with what they are signed in to there. The system asks them first, naming the page's host, whether CYFR may | The session's completion handler, in process; the scheme is not consulted system-wide, and no other program that claims it hears of the link | No link survives: the session ends with the process. The next start runs the pending-key check (§4.2). | The session reports it |
| Android | A Custom Tab | `onNewIntent` of the single-task activity | The launch intent, matched against the kept attempt | The activity resumes with no link; the host offers Cancel |
| Windows, Linux | The default browser | The second process hands its argument to the first through `single-instance` and exits | The first process reads its own argument | No signal; the host offers Cancel, and the attempt expires. Where no browser takes the address the attempt is cancelled |

On Windows the installer registers the scheme, for the person who installs the app and for nobody else; on Linux the package's desktop entry does. `apps/prism/package/links.json` names it to them, and a test holds that to the host's own.

**On a Mac** a page that is let go of, because another is opened, closes in the browser. The system's own question before it does not: it stays until its person answers it, and the answer is nobody's.

### 4.4 The host's `/sync` and catalog agreement

Both hosts implement one behavior: the native host in `prism-host`, the browser host in `kernel/src/sync.ts`.

- **One socket per home**, multiplexed over the `system`, `interactive`, and `bulk` lanes. The host tracks credit per subscription on lanes 1 and 2 and resumes each stream from its cursor. Lane 0 (`system.cards`) takes no credit.
- **Gaps and revocation.** `end {reason: "gap"}` is passed to the application, which rereads. On `revoke` the host ends the home's epoch, closes what the system surface shows of it, and drops what it kept. The browser host then shows sign-in, and the native host unlocks another session over its device channel (§4.1).
- **Liveness** (**Default**, per [emissary.md](emissary.md)). The host reports the home `lost` at once when the socket closes or after 10 s without a frame. It redials after 250 ms, doubling to 8 s with jitter, and immediately when the operating system reports the network or the app returning.
- **How the native host reaches a home** (`prism-net`). Over TLS, by whom the system's own store trusts, as its browser does; in the clear only on this computer (`localhost`, `127.0.0.1`, and names below `localhost`, which are asked of no resolver), and a home elsewhere at an `http` address is not enrolled. Who answers and is not vouched for is told nothing, and the person is told that, and not that nobody answers, of a home they add as of one they have; whom the system trusts is read again for the next try. Addresses of both families are tried a quarter of a second apart. No answer is followed elsewhere, no proxy is used, and nothing is read past a bound: 64 KiB of a head, 256 KiB of a frame or a page, 512 KiB of a call's answer. A request goes once: it is sent again only where its connection had closed before any of it went. When the device channel is taken for lost, §4.1 says. A call at the HTTP door goes with its home: as `/sync` is lost its request is given up, since a connection that leads nowhere does not say so, and the call is over or repeated as one on the socket is.
- **Calls answered once.** An operation the catalog marks `replay: never` is sent a single time; a lost answer is reported as uncertain and never resent.
- **Bounded calls, and what that buys.** Lane 0 is first in, first out: a call's answer and a card wait in one line, and a card has no priority in it. The home accepts 32 pending lane-0 frames for a socket and closes the socket on the enqueue of a 33rd ([emissary.md](emissary.md) §4.11). A host therefore has at most 8 calls of a home awaiting their answer on `/sync` (**Default**); the rest queue in order, the host's own first. An answer is at most one 256 KiB frame, so a card waits behind at most 8 answers and 2 MiB of them, and a host's own calls alone never fill the line. More than 24 cards pending beside them can still close the socket: the host reconnects and `system.cards` resumes from its cursor, so a card is delayed and never lost. `canvas.read` pages are read one at a time for a canvas.
- **A busy home** (browser host). A home refuses what it has no place for with `429` `too_many_at_once` before it reads it ([emissary.md](emissary.md) §4.11), so nothing was done and nothing is spent. For that reason alone the kernel posts the same thing to a door again, every 3 s and ten times in all, and says that the home is busy. Any other `429`, as `rate_limited`, may have been read, and what was signed is spent: the kernel waits as long as `Retry-After` says, with its button held, and asks for something new to sign. In both cases a link to set up or join is still good, and its button asks the same door. A sign-out is posted once for each press. An application that has loaded and says nothing for 3 s is taken for one whose files were refused: its frame is made anew, and each next one is given twice as long, up to a minute.
- **Large calls go by the HTTP door:** an `op` whose `/sync` frame would pass 256 KiB, with arguments up to 1 MiB, and every operation the catalog gives `door: http`.
- **A new activation.** A `ready` naming another `activation` under the same session means the home restarted. Once it agrees, the host ends every stream of that home toward the application (`end`, `activation_changed`), sends `home` with the new `activation` when that home is the one shown, and resumes none of those streams from a cursor. Its own lane 0 is opened again from the start, and waiting calls are repeated with their `idem` as after any reconnect.
- **Cards are heard of for as long as the session goes on.** Whatever lane 0 ended for, the host opens it again from the start. The native host does so at once. So does the browser host after a `gap` and where the home began again (`activation_changed`). After any other end, as when the home could not read its rows, it waits 1 s, then 5 s, then 30 s each time, and begins at 1 s again once one has stood for a minute. A `ready` that comes meanwhile, as of a new connection, opens it at once.

**Catalog agreement.** A client and a home work together only on the same wire catalog.

- **The digest.** `catalog_digest` is `sha256:` and 64 lowercase hexadecimal characters: SHA-256 over the canonical JSON (RFC 8785) of `{"v": 1, "families": {…}}`, where each family, by name, is the **projection** of its catalog file. `contracts-gen` computes it once and writes the same constant into `cyfrd`, both hosts, and the application.
- **The projection** is the family's file as JSON, changed in two ways and no other:
  1. **Defaults are written out.** Every member of an operation or a stream that `catalog.schema.json` gives a default—`reduces_authority`, `recorded`, and any other the schema names—is set to that default where the file leaves it out. Saying a default and leaving it out are then one catalog. A member the schema gives no default is never added.
  2. **Documentation is removed at these positions, named by path:** `operations.<name>.summary`, `operations.<name>.words` (the operation's own title, sentence, and labels), `operations.<name>.cases`, `streams.<name>.summary`, `streams.<name>.cases`, and the `examples` keyword where it stands as a keyword of a schema.
- **Everything else is the wire and stays.** A payload property that happens to be called `words`, `summary`, `examples`, or `cases` is a member of some `properties` and is kept with its schema. So is every type, bound, `required` list, and `$ref`; `x-rust`, `x-document`, and `x-sealed`; `kernel_only`, `fresh`, `replay`, `turn_card`, and every other authority member; `door`; and each stream's lane, kind, and replay window.
- **Pinned in pairs.** `catalog_digest.json` holds a base catalog, its projection, and its digest, with two sets of edits. Edits that keep the digest: an operation's `summary`, its `words`, its `cases`, a stream's `summary` and `cases`, a schema's `examples`, a default written out, and reordered members. Edits that change it: the type of a payload property named `words`, an `x-document` limit, `x-sealed`, `x-rust`, `door`, `kernel_only`, a `maxLength`, and a `required` entry.
- **The wire.** Every `ready` carries `catalog`, that digest, and `release`, the home's version. Both are required.
- **Before anything else.** On each `ready`, first connect and every reconnect alike, a host checks in this order: the frame is whole; `catalog` equals its own; `session_id` against the one it held. Only then does it reopen lane 0, repeat waiting calls with their `idem`, reopen the other streams from their cursors (or end them, when the activation is new), start HTTP reads, and enable the home's bridge. Nothing of an earlier connection is resent before the check has passed.
- **Fail closed.** A `ready` without `catalog`, or with another digest, leaves the home in state `mismatch`: the host closes the socket, sends nothing, and holds its bridge shut. It says which side is older by comparing `release` with its own as versions, and names neither when they compare equal. A native host keeps its other homes working, says which side is older and what to update in its list of homes (§4.12), opens that list where the home is the one shown, and offers to open the home in the browser, which it serves with its own kernel. A browser kernel reloads its own document once, since the home that answered serves the matching kernel, and shows the fault if the digests still differ.
- **Session identity.** Nothing pending is replayed across a `ready` that names another `session_id`: the epoch ends first.

### 4.5 The system surface

The system surface is where CYFR itself asks the person something: every card, every host page, and every host question. Its content is one implementation—the kernel's card and page modules—shown in a container the application cannot draw in, script, or send input to.

| Host | Container | While it is open |
|---|---|---|
| Browser | A single `<dialog>` in the kernel document, opened with `showModal()`: the browser's top layer | The application frame is `inert`, which also removes it from the accessibility tree |
| Desktop (macOS, Windows, Linux) | A second operating-system window with the WebView `system`, owned by and modal to the main window, loading the system document under its own capability | The main window takes no pointer and no key. Windows disables it, which keeps accessibility focus out too. On Linux the system window is modal to the program. On macOS, where AppKit disables a window by a sheet that would lie over the system window too, the host drops every pointer and key event of every window of the program's but the system's and a file panel of its own, and closes what belongs to a window it holds, such as the one a day is chosen in, as it comes *(accessibility focus on macOS and Linux: Not built yet)* |
| iOS *(Not built yet)* | A host view controller presented full screen over the app, non-dismissible, holding a separate `WKWebView` with the system document, with `accessibilityViewIsModal` | The main WebView's user interaction is off and its accessibility elements are hidden |
| Android *(Not built yet)* | A host full-screen dialog holding a separate `WebView` with the system document | The main WebView is not focusable and is hidden from accessibility with its descendants |

**Rules common to every container:**

- **Separate from the canvas by construction.** The canvas is drawn inside the application's WebView or frame. The system surface is a different window, view, or top layer, so no 2D or 3D content can paint over it, and the application holds no command that moves, resizes, raises, hides, or closes it. On a handheld it covers the whole screen, so no canvas pixel is visible beside a card.
- **Plain text only.** Card copy comes verbatim from the stored record and is written as text. The system document composes no prose, and accepts no HTML. The build refuses a source of any ring that names what reads text as markup, and where the engine knows Trusted Types they are on as well.
- **No decision logic.** Cards show one at a time in stream order with only the verdicts their record offers this surface. The application learns `sys_state` and never a card's content.
- **Later.** A card that comes to its person can be set aside: one of a run, a turn, a schedule, another tab or another device. A card whose call waits in this very tab cannot: its person has just asked for it here, and *Cancel* takes them back to what they asked it from. So a tab never holds a call of its own beside a card that is set aside, and a card for which such a call comes to wait is set aside no more. *Later* settles nothing and stops no deadline: the home hears nothing of it, and the card waits as before. It is a safe answer, taken as a refusal is. The host asks the next card that was not set aside, and a card that comes anew is asked as it comes. What was set aside is counted in the host's own bar, with how long the first of it may still be answered, where one runs out; pressing the count asks them again, the first of them first. A card stays set aside for the page it was set aside on, over a gap in the stream of cards and over a new connection of the same session, and until the card is over, the session ends, or the page is loaded anew: each tab keeps this for itself. `sys_state` counts what was set aside among what waits. The desktop app keeps the same rule in its host, for every home at once. There a card is its app's own while a call the application or a form made waits for it (`own`), *Later* says `closed` of the card, which the host takes as an answer, once armed, and a card stays set aside until it is over, its home's session ends, or the program does. The count stands at the application's way to the cards that wait and in the program's menu; either asks them again, the first of them first.
- **How long a card may be answered.** A card that runs out says until when, above its answers, and the count in the browser host's bar says the same: as a time of day, and in seconds that count down once less than two minutes are left. Both go by the clock of the computer they are shown on. Once that says the time is over they say so, and that what came of it is the home's to say, however long that takes: the home alone ends a card, by its own clock. A computer whose clock is wrong shows another time, and the home takes its answers, or refuses them, as anybody's. Each has room from the first for the longest it says, so that no answer, nothing beside the count and nothing of the page beneath it moves as one takes the place of another.
- **The host's own line.** Every presentation stands under a line the host writes from its own record (`HomeFace`): the home's name, its whole origin, and the account that is signed in. Nothing a card, a form, or the application says is in that line or changes it. The account is said by the last eight letters of its id, always, and by the name it holds at its registry where the home knows one; of a name the home has not read yet the line says that it is not known yet, and never that there is none. The eight letters tell apart two accounts of one name, and two that have none, unless their ids end alike, which the line cannot show: it says who is signed in to somebody who knows their own, and proves nothing of it. Both hosts say it in the same words (`account()` in `web/prism/shared/src/names.ts`). The native host holds the account itself, so it says that account's id and the name its registry last gave, on *Is this you?* as on the line, and has nothing to ask a home for. The registry is asked beside each read of the account's log and decides nothing by its answer: a name it does not say leaves the last one there, and where there is none the account is said by its id alone. A browser host shows its own origin, says the id its home knows the person by, and asks the home who is signed in (`athanor.get`) as a session begins, again as each card or page is shown, and again after a while where the home did not say or does not know the name yet. Only the newest answer of the session there is counts. Until the account stands on the line nothing of the host's that says yes, sends or changes something is taken: no verdict that says yes, no submission, and no change made from a page's own rows. The guard (§4.6) restarts as it comes to stand or changes. The rule is the default of every control the host makes; only what says no or takes something away, *Later*, and what closes or looks do not wait for it, each named as such. Where the home does not say, the line says so and offers to ask again. The line stays in view while what is under it scrolls, keeps its height whatever it says, and is part of the dialog's accessible description. What gets the focus is scrolled to below it.
- **What was begun elsewhere waits to be taken up.** A card to sign that no call of this host's own waits for, since somebody began it in a browser, in the app or on another device, starts set aside: it is counted with what waits and does not come up by itself. Every other card is asked as it comes. Taken up, it is a card as any, and may be signed here: a signature is the person's, wherever what it is for was begun.
- **CYFR takes the keyboard from no other program.** Whose the keyboard is, the shell knows from its own windows alone, in one place: each says when it has it and when it has it no more. It is CYFR's while one of them has it, where one had it as it went, however it went, and at a start: on Linux only at one that its person pressed for. Where it is not, a window of CYFR's, the application's as much as the one it asks in, opens without the focus, and the system is asked to call for its person's attention. Once they come to it, its page has the keyboard and takes their first press. An application window that stands for one that was put away, whose page ended by itself, is put away as that was. The focus goes only between CYFR's own two windows: where it comes to the application's while CYFR asks, by a press on that window or as another program's goes, it goes on to the window that asks, and is not handed on again where the desktop gives it straight back.
- **The answers stay in view.** Whatever is asked is as long as it is, and scrolls between the host's own line and the row of its answers, which both stay in view: there is always something to press. A card that is longer than its window opens at its beginning, says over its answers that there is more, and takes no answer that approves until its end has been before its person once; what says no, and *Later*, wait for no reading. What a card would send is part of its length and no box of its own to scroll. The end is looked for again as the window or the type changes size, and an answer that does not count yet is in colours of its own that are read as well as any text, says so to a screen reader, and answers a press with that sentence. The window the desktop app asks in is no higher than its screen has room for, and what it shows scrolls in it as in any other. In a low window the line and the answers go with the text, which has the room. Both hosts have it by the one rule of the card's own module.
- **One thing at a time.** Nothing opens over what is presented. A host request from the application meanwhile is refused (`card_open`, `form_open`, or `question_open`).
- **The keyboard is the surface's.** While a card or a page is presented, what is typed goes to it alone. No browser engine keeps a frame that its person has pressed in from taking the focus by a script, whatever its parent sets on it and whether it is drawn or not. So the browser host decides as its page loses the focus: where its window still has it, only the application can have taken it, and the application's frame is taken down at once, whoever has the focus a moment later. An engine that reports only a moment later that its window kept the focus is asked once more then. Another window that takes the focus is told to the page in the same way, and may give it back before that second look: it is known by what had the focus in the dialog still having it in the page, which a frame that takes the focus ends, and takes nothing down. Where nothing of the dialog had the focus, the page reads the same after another window as after a frame, so that second look is not made: the event's own word decides, and the look every 50 ms. A form that takes another's place in a dialog that stands open takes the focus as one that opens does. While a dialog is open something of it has the focus: where the control that had it is disabled, taken away or drawn anew, the dialog itself has it from that same step on, before the page hears of anything else, and the control has it again once it can. What takes the focus while nothing is presented may have it, as a browser gives it back to the application whenever a dialog closes, and is not asked about under what is presented next. The host also looks every 50 ms, for a frame that had the focus before anything was presented. The focus goes back to where it was, the dialog itself says what happened, and the application is loaded anew when the last dialog closes. A page that a secret is typed into takes no such chance: the application is taken down by that page itself before it is drawn, whoever opens it, and is loaded anew afterwards on the page its person was on.

**Android** *(Not built yet)* requires API 31. The surface's window hides non-system overlay windows (`setHideOverlayWindows`), so no other app draws over a card. Two backstops remain for anything the system still lets through: a touch delivered while the window is fully obscured is filtered, and one flagged as partially obscured is dropped by the host. A secret page adds `FLAG_SECURE`.

The card kinds and who may settle each come from [sanctum.md](sanctum.md) §4.10. Sanctum enforces the surface ceiling whatever a client sends. Both hosts know a kind and what it may be answered from one table, which `contracts-gen` writes into each from the settlements of `contracts/authority.json`; a card that offers anything else is none, and is not shown. Nor is one that offers *sign* with nothing to sign, or an ask that waits and does not say what exactly would be done.

### 4.6 Presentation lifecycle

A **presentation** is one showing of one card, page, or question. The host owns its lifecycle on every platform; the system document only reports input.

```text
 queued ─► shown (guarded) ─► armed ─┬─ a verdict other than sign ─► settling ─► closed: answered
              ▲    │             │   └─ sign ─► deciding (a pending decision) ─► settling ─► closed: answered
              └────┴─ transition ┘                  │
                                                    └─ presence cancelled or failed ─► shown again, as a new presentation
 any state ─► closed: settled_elsewhere | withdrawn | expired | revoked | replaced
```

- **Token.** Each presentation has a fresh one-use token bound to its document instance, home, session, and subject: a card's ID and revision, a page, or a question. Every `verdict`, `submit`, and `answer` must echo it. A token dies when it is used and when its presentation is replaced, its surface is torn down, or its session changes. A message with a dead token is dropped.
- **Guard.** A presentation is shown with every answer of a card dead, the safe choice too, with whatever else gives something to somebody: a form's key, and what says yes to a question. It is armed 400 ms later by the host's clock. What only takes back what was not yet sent gives nothing and answers no card: a form's *Cancel* and a question's *Cancel* need a fresh activation and do not wait. The *Close* of a page that has nothing to send waits for the guard as a no does: such a page is only read, and may be all that is ever said of how something ended. So does what there is to do after it, as *Copy* and *Continue*.
- **What has the focus as it comes** is one rule on both hosts, since Return presses it. On a card it is the safe answer, or the dialog itself where the card offers none, and on a question *Cancel*. A form has it in its first field. On a page with nothing to fill in the way on has it where that gives nothing away: *Sign in* and *Try again*, and what there is to do after something is over. Each page whose yes is such a way on is named as one where it is made. A page that is only read has it on *Close*. Where closing it calls off what is under way, the dialog itself has it, and Return does nothing: while a sign-in waits for the browser, while a form reads its home, and on *Is this you?*, where whose account it is, is said by whoever read it.
- **What waits looks so.** Each control says what it waits for (`data-waits`), and the page which of these are held back now (`data-held`), by the guard's own word: what a press does nothing to yet is dimmed, from the step that holds it back, and its mark goes within 50 ms of the guard's end, from when it brightens for 120 ms: a press is taken from the guard's end on, whatever is still to be seen of that. What waits for the line to say who is signed in stays dimmed until it does. The marks show what the guard decides and decide nothing. In the desktop app the document has a guard of its own beside the host's, by the same rules and for the same time, and is held back until the host says that its own is over (`arm`). An answer the host did not take, since something it alone sees came between, as a move of the window, may be given again once it says so anew, and the document says that it was not taken.
- **A question has the keys.** As a question is asked its *Cancel* has the focus, and Escape is *Cancel*. The browser host asks it in its bar, where an Escape that was held down since before the question is none, and however it ends the application has the focus again, unless something of the host's own is open by then, and gives it to what had it there as the question was asked.
- **Transitions disarm.** Gaining or losing window focus, a move of the window or of any control of what is asked, a resize, being covered or uncovered, and the app returning to the foreground each cancel input in progress and restart the guard of a presentation that is shown or armed. The window's focus is meant: in a browser the application's frame holding the focus is the window holding it, and nothing the application calls keeps a window's leaving from the guard. While that frame holds the focus the browser host learns of the window's by looking every 50 ms. A window that has the focus for less than one look is not seen then, and need not be: nobody presses anything in another window so soon.
- **A fresh activation.** A verdict counts only when both its start and its end—press and release, or key down and key up—fall on the same control while armed, with no transition between. A key or button already held when the presentation armed counts for nothing until released. A repeating key never activates. There is one activation at a time: another key or pointer that goes down in between ends it and begins none itself, each of the two Enter keys is a key of its own, and a space typed into a field is a letter. A key that comes up is let go wherever it comes up. Any other key that goes down ends an activation, as a second button of a mouse does. So does a key that goes down while the command key is held, whose release an operating system may never report: it begins none. Enter or Space that belongs to an input method is left to it. A form of the kernel is sent by an activation of its submit control, or of Enter in one of its fields, and by nothing else: the browser's own submission is always refused, so the click a browser makes of an Enter that commits composed text, or of one on a list to choose from, sends nothing. What is kept of that Enter ends when it comes up, when an ordinary key goes down, and when the window loses focus; Enter that opened a list comes up in the list, so there it ends with whatever key comes up next and with a pointer that goes down, as every held key's activation does. An activation that arrives whole, with no press of a key or pointer, is what assistive technology makes: it counts once armed. In a browser that is a click whose `detail` is 0; one a pointer made counts only as that pointer's press, and Enter and Space make none, since the host activates for them as they come up.
- **One validation.** When a `verdict` arrives, the host checks, once and together: the token is live, the sender is the surface's own document (§5.2), the presentation is armed, and the verdict is one the record offers this surface. Passing spends the token in that same step. Nothing downstream checks the token, the guard, or the armed state again.
- **A verdict other than *sign*** goes straight to settlement: `system.settle {card, revision, verdict}`.
- ***Sign* becomes a pending decision.** The same step that spends the token creates one private, host-owned **pending decision** holding the card's ID, revision, and record digest, its home and epoch, and a deadline of 60 s. The document is told `wait` and its controls stay dead. The host asks for presence for exactly that decision (§4.9). A signature and its settlement, `system.settle {card, revision, verdict: "sign", signed}`, consume the pending decision exactly once; they require that it is still live and nothing else.
- **A pending decision is cancelled**, and can never sign afterwards, when the home says the card is settled, expired, or withdrawn; when its home goes out of reach (desktop app); on `revoke` and when the epoch ends; when the surface is torn down; when the device locks or suspends (§4.9); at its deadline; and when presence is cancelled or fails. After a cancelled or failed presence check the card is shown again as a new presentation, with a new token and its guard. A card that comes back unsigned says why, by `say`, unless its person put the check off themselves: they were not recognized, the system takes no more tries, it has no way to ask them (and they can sign in their browser), or the key did not open.
- **The home's word ends a card.** A `system.cards` item saying the card is `settled`, `expired`, or `withdrawn` closes its presentation whatever the person was doing, and says why in one line: answered on another device, timed out, or no longer asked. An answer that comes to a card that is over is refused by its home, which says what became of the card: the browser says those words on the card, and the desktop app on a page of its own (`late`), so that nobody reads that somebody answered where the card ran out or was taken back. One refused because the card changed (`card_changed`) is said nothing of: the card comes again as it is now. In the desktop app that line is a page of its own (`notice`), under the home's line and before anything else is asked, where the card was before its person as it ended; one that only waited goes unsaid. One that is asked in the place of a card its person signed says that nothing was done. While a home is out of reach the desktop app presents no card of it: the one that stands is taken down, whatever its person was doing with it, its pending decision is cancelled, and an answer that was on its way stays so. The cards wait, counted, and are asked again once the home is reached; one whose answer was on its way only if the home did not take that. So no card holds the window over a person's other homes with an answer that goes nowhere, as in a browser a card goes with its connection.
- **The next card** is a new presentation: focus returns to its own safe choice, the guard starts over, and it is announced as a new dialog. Nothing replaces a presentation that is deciding or settling.
- **What is shown goes by the host's word.** The native host's document takes nothing away by itself, so its window never stands empty while the host still asks. What its person is done with stands, with nothing typed in it and taking nothing more, until the host's `close`. A question and a page say `closed`, which the host takes before its guard is over too; a sign-in that is under way is called off by `cancel`, which it takes once armed. Where the host did not take it, being at work or guarded, the document says it again at the next `arm`.
- **Dismissal by the system.** A surface the operating system dismissed while its card still waits is presented again, guarded. A page or question so dismissed is `closed`.

### 4.7 Host pages and secrets

Host pages are not cards. Entering a secret, pairing a chat, choosing a share's audience, the Security page (where its person is signed in, devices, standing answers, suspended items, invitations, sign-out), and the list of homes are pages of the system document. While the Security page is open it follows `session.changes`, and reads where its person is signed in again whenever that says so. Submitting one makes an ordinary call through the Gate, which raises a `FreshConfirmation` when required. An invitation's link is shown once, on a page that says it lets in one person, whoever signs in with it first, that it is to be sent privately, and until when it works. The page warns where the home's address is one that only its own computer answers at, `localhost` and every name under it among them, and copies the link at a press.

**`kernel_only` operations**—`system.settle`, `system.cards`, `vault.intake`, `vault.put`, `vault.authorize`, and every other the catalog marks—are called only by a host's own code, from a generated list embedded in each host.

**A typed secret** is sealed where it is typed, by WebCrypto in the document whose form it is, the same code on both hosts. `teller_intake.json` holds it to the message, byte for byte, for every kind a person can enter.

| Part | Value |
|---|---|
| Key | Asked with `vault.intake` for every seal, never kept from an earlier one: `{home, athanor, kid, public_key}` |
| Suite | HPKE base mode: DHKEM(P-256, HKDF-SHA256), HKDF-SHA256, AES-256-GCM |
| `info` | `cyfr-teller/v1/intake` followed by the `kid` |
| Associated data | The canonical JSON of the `Binding` (`prima::teller`): `{home, athanor, entry, revision, kind, destination, placement?, disclosable}`, and `oauth` for an `oauth_client` alone |
| Plaintext | The canonical JSON of the kind's own document, below |
| Sent | `vault.put {entry, revision, name, kind, provider?, client?, destination?, placement?, disclosable, sealed: {kid, enc, ciphertext}}` |

| `kind` | Document that is sealed | `oauth` in the binding |
|---|---|---|
| `api_key`, `chat`, `signing`, `registry` | `{"value": <secret>}` | Absent |
| `bundle` | One member for each field of the page, by its `key`, each a string | Absent |
| `oauth_client` | `{"client_secret": <secret>}` | `{client_id, token_endpoint}`: the page's `client.id` and `client.exchange_url` |

An `oauth` entry, an account its person signed in to, is never sealed by a host: Teller seals what it redeemed (§4.8).

- **The binding is not the arguments.** `home` and `athanor` come from `vault.intake` and are in the binding alone. `name`, `provider`, and `client` are arguments alone. `entry`, `revision`, `kind`, `destination`, `placement`, and `disclosable` are both, and the host writes each once and uses that one value in both places. `destination` is in `prima::dest`'s one form, and `placement`, where in a request the secret goes, in `prima::placement`'s: the page shows both as they are bound, whatever was typed. A `bundle` and a `signing` secret are sent nowhere: their call names neither, and the binding says `prima::dest`'s `nowhere`, with no host, method, or path, and no placement. The home builds the same binding from the arguments it receives, so a message sealed for anything else does not open.
- **The page asks for what the home uses of a kind**, and says what becomes of it ([sanctum.md](sanctum.md) §4.9), and under each field of where it goes what that holds CYFR to and what leaving it empty means: no addresses for a `bundle` or a `signing` secret, whether code may see it for an `api_key` alone, and whom an `oauth_client` serves. What the kind's document cannot hold (a space in a key) is said before anything is sent.
- **Where in a request it goes** is asked for what the home sends with its requests: an `api_key`, a `chat`, a `registry`, and an account. The page fills in the place that the service at the hosts typed reads, where it knows it, and none for a bot whose app it does not know. What the home would refuse as a place it refuses as it is typed, by the same vectors (`placements.json`), before anything is sealed or signed.
- **Which registry a publishing key is for** is filled in where this home can know it: the host of the one registry that its person or the home uses under the host of the account directory (`registry.inspect`), for a key that begins as an account service's keys do (`cyfr_pt_`) or is ticked as a publishing key, and only while its person named no host. Where there is no such registry, or more than one, the page says that it does not know it, and that the page the key was made on names the host.
- **One submission is of one moment.** Nothing on the page can be changed while its call is on its way, and only Cancel can be pressed: what is sealed is what was checked and is shown. A `vault.put` refused before a card is raised leaves the page open with what was typed. Once there is a card, what was typed is gone, also where the host could not keep the call the card is for.
- **Replacing.** For a credential its person has, the page opens on all that `vault.list` says of it, asks for the secret, and for its place in a request where it says none, and stores it under the same entry at its next revision. What the person leaves alone is sent exactly as it is stored. Paths are typed one on each line, and a comma belongs to the path. Its kind is fixed. An account is connected again (§4.8). The tool servers and programs that have it go on with the new one where that is of use to them, and the card names each ([sanctum.md](sanctum.md) §4.9).
- **Rotation.** A message is sealed once, to the key asked for as the page is sent. [Teller](teller.md) §4.3 says how long it opens and what becomes of one that comes too late.
- **The field** disables autofill, prediction, and spell-check.
- **Where plaintext exists.** Only in the system surface's document, from the field to the sealed message. Neither the application, nor the native host's own process, nor `cyfrd` ever holds it ([teller.md](teller.md)). §4.9 states what cannot be guaranteed erased.

### 4.8 Connecting a provider account

A provider grant (`vault.authorize`) keeps one shape on both hosts. The provider's registered redirect is always the home's own `https://<home>/auth/oauth/callback`: a native client adds no redirect at any provider.

```text
 host ─ vault.authorize {…, returns} ─► Sanctum ─ begin ─► Teller keeps the PKCE verifier
   ◄── authorizing {entry, url, expires_at} ┘               Sanctum keeps the pending grant
 host opens url in the system browser ─► provider ─► GET <home>/auth/oauth/callback?state&code
                                                       └ kernel document, static, reads no cookie
   browser host:  the kernel posts {state, code} under its own session cookie
   native host:   the kernel offers "Return to the CYFR app" ─► run.cyfr.app:/oauth?state&code ─► host posts them
 POST /auth/oauth/callback ─► Sanctum checks the grant ─► Teller redeems the code with the verifier
```

- **What Sanctum binds.** The pending grant holds its person, the `session_id` that asked, the entry, the provider client, and its expiry, 10 minutes. `returns` (`browser` or `native`) is said by `state`, which is `n.` for a native grant or `b.` for a browser one, followed by 32 random bytes as 43 characters of unpadded base64url: 45 characters, none of which a URL escapes. The home stores its hash, and it is good once. The prefix tells the static callback page which way to return without its reading anything else.
- **PKCE.** Teller makes the verifier and never releases it; the provider URL carries only the challenge. A code brought by anyone else, for any other request, fails the exchange.
- **The callback page** clears its own address at once. For `b.` it posts `state` and `code` itself, under the session cookie. For `n.` it shows one button, because a browser opens a private-use link only after a press, and the link carries `state` and `code` and nothing else.
- **The answer** is `authorizing {entry, url, expires_at}`: the entry being connected, the provider's page, and when the grant lapses.
- **The native host takes `state` from `url`.** It parses the address, requires `https` and exactly one `state` query parameter, percent-decodes it, and requires the 45-character `n.` form. Anything else ends the attempt before a browser opens. It keeps `{home, epoch, entry, state, expires_at}` in memory. It accepts an `/oauth` link only when the link's `state` matches one of those in constant time, unexpired and unused, and posts `{state, code}` to that home's `POST /auth/oauth/callback` under its session and exact `Origin`.
- **What the home checks.** The posting session is the session that asked, the grant is pending and unexpired, and the `state` is unused. Anything else is refused and the grant stays pending until it expires.
- **Why interception gains nothing.** Another program that receives the link holds a `state` it cannot post, lacking the session, and a `code` it cannot redeem, lacking the verifier and the client's secret.
- **Once.** A link that comes again after its code was handed on does nothing: the button on its page may be pressed twice. Where the home did not take the code, the link may bring it again. Once the home took the code the application's next `home` message says `signed`, and it reads its accounts again.
- **Cold start.** A grant is bound to the session that asked, and a session ends with its process. A link that starts the app finds no pending grant: the host says that the account was not connected, and where to connect it again. The home's grant expires unredeemed.
- **Cancellation.** Closing the browser tells nobody anything. The form that sent its person there stays open and says to go on in the browser, or that no browser opened; closed, it takes nothing back, and a link that comes in the grant's time still connects the account.

The account pages take no part in a grant. Return delivery on each platform is §4.3's.

### 4.9 The device key and fresh confirmations

A native client holds one Ed25519 device key for its account, as `device.json` and the account log define it. **Hardware seals the seed at rest; signing is software.** The seed is opened into host memory for one signature and overwritten, and no platform key store signs with it. *(`prism-host` defines and consumes the `Holder`, `LockWatch`, `Presence`, and `Transport` traits and enforces fail-closed lock-state checks. What fills the first three is `prism-platform`'s; where a platform is marked below, it is Not built yet.)*

| Platform | How the seed is kept at rest | `holder_kind` the home is told | Without the hardware |
|---|---|---|---|
| macOS | Encrypted to a non-exportable Secure Enclave key, this device only, in a file its person alone may read. No keychain has it, so the app needs no entitlement. | `chip` | Every Mac the app is for has an Enclave. One without makes no key: the device is not enrolled |
| iOS *(Not built yet)* | Encrypted to a non-exportable Secure Enclave key, this device only | `chip` | — |
| Android *(Not built yet)* | Encrypted under a non-exportable Keystore key. The host reads the key's reported security level. | `chip` for StrongBox or a trusted execution environment | A key the system reports as software-level is refused: the device is not enrolled |
| Windows | Sealed by the machine's TPM 2.0 under its storage root key, and what comes of that under the user's own data-protection key, in a file of theirs | `chip` | Without a TPM 2.0, under the data-protection key alone: `software`. Where there is one and it fails, no key is made and none opened |
| Linux | In the desktop's keyring, by the Secret Service, as an item that goes by the key's public half. Its strength is that of the password the keyring opens with, and one without a password protects nothing at rest. A file of the app's own, with the public half alone, says which key is the device's | `software` | Where there is no keyring the app says so and offers the browser. So it does with one that asks its person for each item, as KeePassXC does: a device proves its key with nobody there |

**The host owns the lock.** No platform's key store is trusted to refuse while the screen is locked: a Mac's Secure Enclave and a Windows data-protection key each open for their user whether or not the session is locked. `prism-platform` therefore watches the device's state itself, and `prism-host` holds the key to it:

| Platform | What the host watches |
|---|---|
| Windows | What the session answers at each call: that it is unlocked, and shown at a screen or to a remote one. Its change notices say when to ask. The machine sleeps from the notice before a suspend until two seconds after the one that it runs again, which does not say whether anybody is there |
| macOS | The window server, asked at each signature whether the screen is locked and whose session is shown. The notifications of the lock, the unlock, sleep, wake, and a switch of the user say when to look; what is remembered of them is a sleep, which cannot be asked, until 2 s after the wake, and a lock that the window server did not say |
| Linux | The login manager (`logind`), of the session the person has a screen in: whether that is locked, was asked to lock, or is not the one in front, and whether the machine is about to sleep, which waits until the app knows of it. Beside it the lockers of Cinnamon, MATE, and Xfce, which are asked themselves on the person's own bus. `swaylock`, `hyprlock`, and whatever else tells neither are **not covered**: the app goes on signing behind them, and a session that `loginctl` was asked to lock there stays locked in the app until it is started again. While the keyring is locked, so is the device (`KeyLocked`) |
| iOS *(Not built yet)* | Protected data becoming unavailable and available |
| Android *(Not built yet)* | Screen off, user present, and the keyguard's own answer when asked |

```rust
pub trait LockWatch: Send + Sync {
    fn state(&self) -> DeviceState;                                  // Unlocked | Locked | KeyLocked | Suspended | Unknown
    fn watch(&self, on: Box<dyn Fn(DeviceState) + Send + Sync>) -> Result<(), WatchError>;
}
```

- **Fail closed.** The holder opens the seed and signs only while the state is `Unlocked`, asked at the call and once more after the seed was opened, right before it signs. What nobody can be asked for is remembered from what the system says of it: on Windows and a Mac that the machine sleeps, and on Linux that the session was asked to lock and that the keyring is locked, where a signal counts from the owner of its service alone. `Unknown` counts as locked, and with a watch that cannot be registered nothing is ever signed. The sign-in's page then says that and nothing else (`why: lock_unwatched`), to a person who is signed in too, and takes no sign-in.
- **On lock or suspend** `prism-host` locks each home's session by the `session.lock` the device signed as it unlocked it, closes every channel, and cancels every pending decision and presence prompt (§4.6). Nothing is dialed and no signature is made until the state is `Unlocked` again. A lock or an unlock its platform does not tell is seen all the same: the host's tick, at least once a minute, compares the state with what it last acted on.
- **Where the platform also refuses**—an iPhone's Secure Enclave key or a Keystore key bound to the unlocked device—that is a second wall, not the rule.

**The seed is open for one signature**, on every platform: unsealed, used, overwritten, with no prompt of the key store's own. A store hands it to `prism_host::keys::Seed`, which signs once and is overwritten as it is dropped, with the key that is made of it. It is opened once besides, as a key is made, to see that it opens. What a store's work with a seed left on the stack of its thread is overwritten as the store is done, on macOS and Windows in one place (`leaving_no_seed`). On Linux the keyring is asked on threads of their own, which that does not reach: the two measures at the end of this section stand there in its place. So there is nothing to overwrite at a lock, a suspend, a user switch, sign-out, or quit, and nothing for a person to unlock but, on Linux, a keyring that their sign-in to the computer left locked: its own window asks them, as the app starts and again whenever a key is to be made or deleted. The app waits for neither, and one they dismiss stays locked. A sign-in that meets a locked one ends with that as its reason (`why: key_locked`), and can be begun again.

- **Locked.** While the device is locked it has no channel and no session, and each home shows `locked`, or `key_locked` where the device is open and what keeps its key is not. Where the lock's word did not reach the home, the session lapses there within 60 s. Unlocking resumes §4.1 from step 2 and asks nothing. Where the key alone is locked, the host can have its person asked again (`Holder::asks_to_open`).
- **A key that does not open.** A seed that another computer's hardware sealed opens nowhere else, and comes along where a person moves to a new computer with all their files. So the host tries the key after each start, as soon as the device is unlocked, by a signature that nobody is shown. A key store may only be late, and does not say which it is: the key is tried five times within four seconds. Where it does not open, the app shows sign-in and says why. That is not written down, so a key that opens at the next unlock, at a press of the page, or at the next start has its person in again without a sign-in. One that is begun meanwhile names no `known`, and gives this computer a key of its own. The other key stays on the account, since the computer it was made on may still use it. A store that is locked is waited for, and once a key has opened, what its store refuses is tried again: neither signs anybody out.
- **Signing out** of the account ends every session with `session.lock`, closes every channel, ends the application's realm, and hides every home. The host records that it is signed out. The sealed key stays until a sign-in brings another in its place, and the next one offers it as `known`; its being listed in the account's log reconnects nothing, at a restart or ever, until a sign-in is completed and confirmed (§4.2).
- **Removal.** A home that closes the channel as `standing_ended` is gone to no more, and what it called the device is dropped. The host reads the account's log then, and at each start. When a log that follows from the one it knew lists the key no more, the host destroys the key record, drops every home, clears the application's storage (§4.15), and shows sign-in. An account that the directory says is closed ends the sign-in and nothing else: nobody signs that word, and a home takes the account back once its log is served again ([sanctum.md](sanctum.md) §4.7), so the key and what is kept of the homes stay for the next sign-in.

**Two ways to sign, kept apart by type** (`prism-host`):

```rust
pub trait Holder: Send + Sync {
    fn kind(&self) -> HolderKind;                                    // Chip | Software
    fn key(&self) -> Option<PublicKey>;                              // the device's own, locked or not; the one record of it
    fn create_pending(&self, attempt: &Attempt) -> Result<PublicKey, HolderError>;
    fn adopt(&self) -> Result<(), HolderError>;                      // a pending key the account's log lists
    fn destroy_pending(&self) -> Result<(), HolderError>;            // pending key only; never touches an enrolled key
    fn destroy_device(&self) -> Result<(), HolderError>;             // enrolled device key alone, by its person; one that stays is the device's still
    fn disown_device(&self);                                         // the same key, once its account's log lists it no more, whether or not it can be destroyed
    fn asks_to_open(&self);                                          // the key store's own window, where that alone is locked
    fn sign_unattended(&self, what: Unattended<'_>) -> Result<Signature, HolderError>;
    fn sign_confirmation(&self, attended: Attended, record: &ConfirmRecord) -> Result<Signature, HolderError>;
}

pub enum Unattended<'a> { Proof(&'a Proof), SignIn(&'a SignInRequest) }   // connect, renew, unlock, lock; a home's sign-in

pub trait Presence: Send + Sync {
    fn available(&self) -> PresenceKind;                             // Biometric | DeviceCredential | None
    fn confirm<'a>(&'a self, face: &'a CardFace) -> BoxFuture<'a, Result<Attended, PresenceError>>;
}                                                                    // Cancelled | Failed | LockedOut | Unavailable; dropped, it takes its prompt away
```

- **Unattended signatures have a typed purpose.** `sign_unattended` takes a parsed proof or sign-in request and nothing else. It refuses anything that parses as a confirmation, so no reconnect path can sign one.
- **Presence is bound to one pending decision.** `Presence::confirm` is called for a pending decision (§4.6), shows its card's title in the operating system's own prompt where that takes one (polkit does not: the title stays on the system surface), over the window its person pressed in, and returns an `Attended` holding that card's ID, revision, and record digest. A platform counts its 30 s by the host's own clock, which it is given as it is opened. The host takes a prompt back by letting go of what it waits for, so none goes up for a decision that is over. An `Attended` is not copyable, lasts 30 s, and is consumed by one `sign_confirmation`, which refuses a record whose digest is not the one it holds and refuses once its pending decision was cancelled.
- **Presence is the host's check, not the key store's.** The same seed answers reconnect proofs unattended, so no key-store policy can demand a person for one signature and not another. Malware running as the person on an unlocked device is outside this boundary ([SECURITY.md](../SECURITY.md) §1.3).
- **What stands in for presence.** On a Mac, Touch ID, its password, or whatever else its person lets unlock it, by one policy of the system's (`deviceOwnerAuthentication`), whose prompt says that CYFR is trying to sign the card's title. On Windows, Windows Hello: a face, a finger, or the PIN that stands behind both. On iOS and Android *(Not built yet)*, Face ID, Touch ID, or the class-3 biometric prompt, and where none is enrolled the device's own passcode or PIN. On Linux, polkit asked for an action of CYFR's own that its person authorizes as themselves, by their login password or a fingerprint (`run.cyfr.app.policy`, which the package installs), at the active screen alone and each time anew. Whoever polkit would let through without asking, by a rule of the computer's owner or as root, is shown to be there by nothing, and nothing is signed. Where a device offers none of these, the card offers only *cancel* and a link to a surface that can sign.

**Signing a `FreshConfirmation`.** The card arrives on lane 0 and is presented (§4.6). A validated *sign* becomes a pending decision; presence is asked for it; the host signs the stored record (`confirmation.json`) and settles with `system.settle {card, revision, verdict: "sign", signed}`. The host then repeats the waiting call with the same `idem`, naming the card. Answered with another card, because what was signed for stands otherwise by then, the call waits for that one as it did for the first. The waiting call is kept in host memory, bound to its home, epoch, and (for an application's call) WebView generation, and ends with any of them; if its card is cancelled or expires while the generation is still live, the application receives the home's `confirmation_required` refusal.

**In a browser** the account pages sign, so the kernel's document is replaced on the way:

- **What is kept.** The kernel writes `{op, args, idem, session_id, deadline, title, from}` under the card's ID in its own tab's session storage: the call, the session that made it, once the card is heard of the card's own deadline and title, and which application asked for it, where one did. `args` are exactly what was sent: for a secret, the sealed message. No plaintext, signature, or cookie is kept, and none of it is logged.
- **On return** the kernel clears the fragment, then requires that this tab holds an entry for the card the signed fragment names and that `ready` names the same `session_id`. Whether the signature is late is the home's to say, by the home's clock: the kernel holds no time of its own against it. It settles with `signed`, then repeats the call with its `idem` and the card, and says what came of it: what the call gave where that is something to pass on, otherwise the card's title with what its answer says became of it. A return that fails a requirement settles nothing, makes no call, and says why. So does one whose card was over before its signature came: it ran out, was withdrawn, or was answered elsewhere. The home's words for what became of the card are shown alone, the call is not repeated, since the home would raise a new card for a change whose card ended unsigned, and the entry is dropped.
- **Two windows, one card.** The home answers the same change by the same person with the same card, so two windows may each hold a call for it. The home takes the signature once, for whichever window repeats its call first. A window that hears on the stream that the card was signed repeats its call too, is told `confirmation_used`, says only that it was done in another window, and drops its call: it is never made a second time, and no second signature is asked for. A window that comes back with a signature of its own after the card was settled says what the home said of the card and makes no call: the window that settled it does.
- **Another card for the same call.** Whatever answers a repeated call with a card has it kept under that card, to the letter, and under none before it: back from the account pages, and where the card was signed on another screen while an application's call waits. The card says that nothing was done, since something changed after its person signed or too long passed, and shows how it stands now. The call is done once, by the card that was signed last.
- **While it is at work, and how it ended.** Back from the account pages the browser host says in its bar and in a dialog over the page that it is doing what was signed for. The dialog is marked busy (`aria-busy`), has no key, and stays until the call has ended, Escape or not: whatever its person began meanwhile would be in the way of how it ended, or have a card over it. Of a publication it says that it can take a few minutes, and to leave this tab open and go on in another. While the connection is lost, however long, the dialog says so as the bar does, and not that anything is at work; the call goes on once it is back. Every operation that is signed for has a word for each answer it has, which takes the place of the first. Nothing that was begun before that word could be read closes it, by whatever key, for the guard's time from its coming: not Escape, nor a second one, and not Enter or Space on its *Close*, which has the focus. A key that was on its way to the dialog before would close what may be shown this once. A browser may say only after that time that the dialog closed: the word Escape came to is kept all the same, once, and not one that took its place. A repeated call whose first is still at work (`call_in_progress`) is told as that: it is not said to be refused, and is not handed back.
- **How a publication ended.** Back from the account pages, a publication says more than done or not done (`published` in `forms.ts`): that it is public, where, as which entry and digest, and whether this call put its signature beside it, sent none ("You sent no signature this time"), did not get it there (`signature_not_published`, `signatures_full`), or is not known (`signature_unknown`); that the registry took the version down or has it no more; and, of a call made again of which the home cannot say what the first came to (`call_in_progress`, `answer_lost`, `release_unknown`, `send_uncertain`, or a signature another window used), that it is not known and to look at the registry before publishing again. An ending that left nothing public is said as not done, with why. It is the one operation that is signed for and can end half done.
- **Ownership.** Only the tab that made the call signs and settles its card. Any other tab shows the card, says where it waits, and offers *cancel*.
- **The entry ends** when the card is settled, cancelled, withdrawn, or expired, when the home refuses its signature for what it is, on `revoke`, and when the session changes. A card may end while no page is open. So when the cards are read from their start, at a page's load and after a gap in the stream, an entry whose card's deadline is an hour past by the browser's clock is thrown away, since that clock may be minutes wrong and the home says what is late, and so is one that was kept as that reading began and whose card is not among those that wait once all of them were told: an entry made since is for a card raised since. The entry a page came back to sign for is left to the home.

A browser session alone signs nothing.

**What can and cannot be erased.** `prism-host` zeroizes the buffers it owns of what was typed on its pages and of OAuth codes on drop. A typed secret never reaches it: it is sealed in the document, whose copies are script's and cannot be overwritten. The seed is overwritten after each signature. `prism-net` holds each home's session in memory alone and overwrites its own copy as the home is left; the copies its HTTP library makes of a request it does not. No memory page is locked. Even where built, the host cannot promise erasure for copies it does not own: a secret's characters inside the system WebView and the keyboard that typed them, the WebView's own message buffers, the platform key store's working memory, and swap. On Linux the keyring and the app agree on a key for each visit, under which a seed passes between them, so that the bus client's buffers hold none, and the process forbids its memory to be dumped or read by the person's other programs.

### 4.10 Host actions

| Action | Browser host | Native host |
|---|---|---|
| `open_link` | Shows the site in the kernel bar; opens with `noopener` after a click there | Asks on the system surface naming the site; opens in the default browser |
| `copy` | Writes plain text after a click in the kernel bar | Writes plain text to the clipboard at once, while the application's window has the focus and nothing of the host's own is open |
| `download` | Asks at the press, with *Cancel* there at once; reads the file itself, says its name and size, and offers *Save* then; saves under the home's filename | Reads the first piece itself, and asks on the system surface with the name and size it says; then the operating system's save panel, under the home's filename |
| `pick` | Opens the browser file picker after a click in the kernel bar | Opens the operating system's picker |

No host reads the clipboard for the application. A picked file's bytes go to the application; its path does not. An address that is not a plain `https` (or loopback `http`) page, or that carries credentials, is `malformed`. The site is the host as a browser writes it, a number as the address it leads to, and the port where it is not the scheme's own. Both hosts are held to the same cases (`sites` of `host_bridge.json`).

What the device itself did not do is refused as `unavailable`, by a reason and in words of that host's own: `not_opened` where the native host found no browser that takes the address, `not_copied` where its clipboard cannot be had, `not_read` where a picked file cannot be read, `not_saved` where a file cannot be written where its person said. The native host calls the framework's opener and its file windows and registers neither: registered, each would run a script in every document.

The native host has one of the system's file windows open at a time, over the application's, and until that closes answers whatever else the application asks of the host itself `question_open`, also where the application called it off meanwhile. It reads what was picked only within the bounds of §3.1, and only plain files. That window knows a file by its ending alone, so it shows every file unless each entry of `accept` is one, as `.png`; and `media` is empty.

**A file is saved whole or not at all.** Either host reads it of the home itself, one revision of it, and saves it once it has all of it; the native host reads on once its person said where it goes, and saves one file at a time. It writes the file beside its place and then gives it its name in one step, so nobody finds half of it or an empty one. Only on a disk that has neither such a step nor links, as an exFAT stick on a Mac, is the name taken by an empty file first, once the whole one is written: that replaces it at once, and where it cannot the empty one is removed and nothing is saved. It takes the place of another only where the system's panel asked its person: a file that came there since is left, and nothing is saved. Where the system has one, what is saved carries the mark of what was downloaded, so that a program somebody attached is not run without a word. A file's name loses what a screen or a disk reads as more than letters, by the same cases on both hosts (`saves` of `host_bridge.json`).

### 4.11 Assets

Every picture, model, and texture a canvas shows is an asset of its thread, reached only as `(thread, blob)`, where `blob` is its content hash ([canvas.md](canvas.md) §4.11). The application asks its host by `asset(thread, blob)`.

**Transport.**

- **The HTTP door, on both hosts, always.** The host's broker reads pieces with `POST /api/v2/call/canvas.asset` under its session and the home's exact `Origin`. `canvas.asset` is not `kernel_only`, yet no host carries it over `/sync`: the catalog gives it `door: http`, the generator writes that into both hosts' routing, the bridge refuses it as an `op` (`use_asset`), and Emissary refuses it on `/sync`.
- **Four pieces.** One host has at most four pieces outstanding with one home, over all its threads and assets together. Requests beyond that queue, oldest asset first, and a cancelled or revoked request leaves the queue at once. The home keeps its own line beside that; a piece it answers `rate_limited` is asked again after the host's reconnect delay (§4.4).
- **Pieces**, exactly as [canvas.md](canvas.md) §4.11 freezes them. `blob` is `sha256:` and 64 lowercase hexadecimal digits. `from` is a multiple of 131,072 below the asset's size, and absent for the first piece. An answer is `piece {media, size, base64, next?}`: `media` is `glb`, `vrm`, `png`, `jpeg`, `webp`, or `ktx2`; `base64` is standard and padded, at most 174,764 characters, holding the 131,072 bytes from `from` or what is left; `next` is where the next piece begins and is absent on the last. A piece whose `media` or `size` differs from the first, whose length is not what its place requires, or whose `next` is not the next multiple fails the read.
- **Whole or nothing.** The host checks the length against `size`, the whole against the hash it asked for, and the container signature against `media`, and only then hands over bytes. A refused piece or a failed check hands over nothing (`asset_corrupt`).
- **Delivery.** §3.1.

**Authorization is not the cache.**

- **Bytes** are kept in memory by content hash alone (**Default:** 256 MiB on a desk, 64 MiB in a hand) and mean nothing without a grant. The cache is the realm's: it is emptied when the realm ends, so no byte read for one home is held when another is shown.
- **A grant** is the host's record that the home admitted a `canvas.asset` piece for `(home, epoch, thread, blob)`. Bytes are handed to the application only against a live grant for the very tuple it asked with. Bytes cached for one thread are never handed out for another until that thread's own first piece has been admitted.
- **A grant lives only under a stream.** It is live only while a `canvas.changes` or `canvas.presence` stream that the home admitted for that `(home, epoch, thread)` is open on this session's live connection; one admitted piece of a blob then stands for the rest of that stream. The home ends those streams with the right, so their end is the notice, and a connection that has brought nothing for 10 s is not live. No grant lives on a timer of the host's.
- **A grant ends at once** when the last such stream ends for any reason, when the socket is lost, when the home is `mismatch`, on `revoke`, when the epoch ends, when the home refuses any call for that thread as forbidden or not found, when the thread leaves the person's thread list, and when the home is removed. Ending a grant cancels its reads in flight and drops their partial buffers.
- **With no stream over the thread, every handing over is asked again.** The host reads one piece of the blob, any of them, and gives out what it kept only once that piece was admitted with the same `media` and `size`, for that one request.
- **Eviction.** Bytes no grant names are evicted.
- **Stated limit.** Bytes already handed to the application cannot be recalled.

A host decodes nothing: every decoder runs in the application.

### 4.12 The application

The application implements the workspace on the generated client: the thread list of its one home (a person's own threads beside the shared threads they are seated in there), a thread with its transcript and canvas, entries, automation, files, and settings.

- **The thread list is told of its changes.** The application follows `thread.changes` ([aqua.md](aqua.md) §3.2) and reads the list at its first number, and after others at most once a second and always once after the last. It reads the person's own threads as far as they had read on in them, and with them the row of the thread that is open where it is in none of those pages, or of the days since the page was opened while it is not known which thread it is. An answer counts for nothing once a later asking was answered. What somebody else makes, titles, or changes the seats of is shown without a reload, in the heading of the thread that is open and in who sits there, which is read whole where the row leaves some out.
- **The ways to what is the host's own.** Where the host has no bar of its own (`bar`, §3.1), the strip has them: *Security* and *Your CYFRs* at its foot, and over the pages how many cards wait, while any do, which asks them again. In a window under 720 wide they have one line at the top. As the host is done with what one of them opened, the keyboard is back there, or on the page where the last card was answered. Whoever is sent to Security elsewhere on a page is told where it is on the host they are on.
- **What is unread is the home's to say, and seen once it was in view.** A thread of `thread.unread` has a mark in the list, or at the way to it where the list does not show it: at Older, or at what shows those put away or in use. "Unread" is said of that button to whoever does not see the mark. The tab's title, or the window's in the app, begins with "•" while there is any in the session there is, with no name and no word, since it stands where others see it. A thread counts as seen as far as its stream has said it, once its end is in view: in a window that is visible and has the focus, with its messages not behind the canvas and with nothing of the page's own over them: neither the list of threads nor a panel that floats (`isCovered` in `dom.ts`), and not in the half second after one closes, as it does under a press that goes elsewhere. What a send answers is no part of that, since what others said before it may still be on its way. The application says so with `thread.seen` where that covers what the home said was unread, at most once in ten seconds for the thread that is open, and once more as its person leaves it: each is a recorded write. One that fails is tried again, and the mark goes when the home names the thread no more.
- **So is the list of runs.** Automation follows `runs.changes` ([opus.md](opus.md)) and reads the list, as far as it is shown, when the stream has said how the runs stand and as one begins or ends, at most once a second. It waits while the focus is at a row of the page, so that no second press falls on another row than the first. The page of one run is read again as `run.events` says that it stands otherwise, also where it waits for its person.
- **The application has the focus where nothing of the kernel's does.** The kernel gives it to the frame once the application has said its first word, and as a dialog of its own closes, if nothing has it and no dialog is open. What is shown is before its person's eyes, without a press. The application takes it from nothing: what it opens, closes, or draws anew meanwhile has the focus once the page has it again, unless something else there got it first (`focuses` in `dom.ts`).
- **An answer that comes late takes nothing from its person.** What it brings is drawn once they have let go of what it would replace: a form they have open, or a control they turned to since it was asked for. That is looked for as the page is drawn (`onceFree` in `parts.ts`), for a list, an entry, a run, and the file that is edited. An entry's page says that it waits, with a button that draws it at once. What was typed of a source and not saved is kept by its entry while the application is open, at the revision it was typed against.
- **Nothing is kept here.** A thread is read from its streams and a canvas from `canvas.read` and `canvas.changes` (§4.13); both are read again after a `gap`. What a person has written in a thread and not sent stays on the device, for each thread apart, and comes back with the thread (`drafts.ts`). A draft is one thing, with its files, what it points at and whom it is for: it is sent, given back where it did not go, and dropped whole, and is never part of another. Files are the draft's from when they are asked for: it is not sent before they are there, or its person lets go of them. It is dropped once its person sits in the thread no more. A canvas's drafts end with the page.
- **No HTML from data.** `dom.ts` builds elements and text and refuses any attribute that could run or load something. Markdown is read into a tree and drawn from it: markup is text, an image is an asset, a link is a button that asks the host.
- **A canvas carries no authority.** Using a canvas control sends `canvas.act`: an attributed statement to the thread, never an operation of its own and never a settlement ([canvas.md](canvas.md) §4.8).
- **Postures.** One layout for a desk and one for a hand, chosen by viewport and pointer, on every host.

**One generation, one home.** A native client enrolls several homes and shows one. Each showing is a **generation** of the `main` WebView, and a generation serves the home it was created for and no other, as a browser page serves its origin.

- **The host keeps every home live.** `prism-host` holds each enrolled home's `/sync` state machine, session ID, and `system.cards` state whichever home is shown, and its device channel (`channel.rs`); `prism-net` carries both. A card of any home is presented on the system surface when it arrives, under that home's own line (§4.5).
- **The host owns the switcher.** It is the `homes` page of the system surface, also opened from the desktop app's own menu and by the application's `host {act: "homes"}`. It lists each home's name, origin, connection state, and waiting cards, and no application code draws or reads it. No third WebView exists for it.
- **Adding a home.** Its person pastes an address, an invitation's link, or the setup link that `cyfr up` prints. The host reads it as people write addresses: without a scheme, in capitals, or with the path of some page there. Only an address of this computer goes without TLS. A setup token or an invitation's code goes with the first `hello` and is written down nowhere. The page stands until the home has said something of this device: that it is let in, and then the home is shown; that it waits for its person, and then the home is kept and its row says so; or why it does not let the device in, and then nothing is kept. A try that came to nothing is said there too, by the home's own words where it gave any, and the tries go on beside the page, which keeps what is typed in it. What was given is brought once: whoever sends the same again only has the home tried at once, since it may have let them in unheard. Whoever closes the page meanwhile, or sends something else, has added nothing. Before there is any home the page says to run `cyfr up`.
- **A keyring that is locked** is no locked computer: the rows say that it is the keyring, a line over them says so with *Unlock keyring*, which has the system's own window for it come again (`Keys::asks_to_open`), and adding a home says the same and not that the computer is to be unlocked. The press that adds has that window come too, and is pressed again once the keyring is open: with no CYFR yet there is no row, and so no line.
- **What a row says.** Beside its connection a home's row says what only its person can settle: that it waits for them to let the device in, that it cannot for now, that this computer does not trust its certificate, that it did not or does no more, that no home or one of another account directory answers there, that it and the app are of different catalogs and which is older, or that its application stopped again and again on this computer. A home's own words stand in quotation marks as what it says, on one line, without what nobody sees, and cut to 200 characters. From there its person asks again or opens the home in the browser.
- **The program has a menu of the host's own.** *Security*, *Your CYFRs*, how many cards wait that were set aside, *Sign out*, and *Quit CYFR*: the entries the application's strip has, by the same names, and the two it has not. Which there are, what each is called and what it does is `prism_host::system::menu` and `Homes::pressed`; the shell draws them and hands a press on, and no WebView is told of one. Nothing of it opens over what is presented, and *Security* is of the home that is shown. On a Mac the menu is the program's, there whatever window is, and has what cuts, copies and pastes, which no key does there without a menu that says so. On Windows and Linux it stands in the application's window, and the host's own window has none.
- **Switching destroys before it creates.** The host closes the bridge, ends the realm's streams and waiting requests, empties its byte cache and grants, and asks the platform to destroy the non-persistent `main` WebView window. On desktop, `apps/prism/shell` waits for window destruction (`WindowEvent::Destroyed`) before raising the generation and creating the next `main` WebView under the same label and capability; independent verification of underlying web-content process termination (`tests/prism-app-proof`) is *(Not built yet)*.
- **A page that ends by itself is made again, and not for ever.** The engine says when a page's process ended or never began. The shell takes its window away then, and the host makes another a moment later, each time after longer. One that ends soon after it began counts as a try, and after five of them it is given up. The count begins anew only once nothing went wrong for a minute, or when its person asks for it: the focus that comes to the window beneath is brought about by that very end, and says nothing. Where the application is given up, the list of homes opens. The home's row says that it stopped again and again, and from there its person opens it again, in the browser, or another home. The system window follows the same rule, with one more: only a person closes something. Where its page ended, nothing was answered, set aside or cancelled. The host presents the same thing anew, under a new token and guard, also where that is the only window there is, as at a sign-in. What was typed in the page is gone with it, and an answer that was on its way stays so. Where a person closes the window itself, the shell tells the host that, and it counts as the page's own way out: a page or a question closes, and a card is set aside where it can be. Where the system window is given up, a window of the system's own says so. Over the application a card waits then for its person to take it up from there, and nothing is refused for its sake; where there is no application, the program ends. On Linux the framework keeps a context for each window, and the engine a network process for each context: the shell lets one go as soon as no window is of it, so that what the app has shown costs nothing once it is gone.
- **Android switches by restarting** *(Not built yet — mobile builds are refused at compile time)*. One process has one WebView profile and one renderer there, so a new WebView alone would not be a new realm. A switch takes the wipe-and-restart path of §4.15: the process ends and the next one starts on the chosen home. Every home's connection is made again, unattended, as at any start.
- **A draft for each home.** What the person has typed and not sent would otherwise end with the realm. The application hands it to the host as `draft`: the words of each thread, and whether they are for the person's own Aqua alone, without the files that go with them. Where the host holds less than all of them, those written longest ago are left out, whatever became of them since. The host keeps the newest for that home, in memory alone, and gives it back in the first `home` message of that home's next generation and to no other. It is dropped when the home is removed, at sign-out, and when the process ends, an Android switch included. A browser host, whose page ends at every visit to the account's pages, keeps it in the tab's session storage as well, with the ID of the session it was written in: a visit, a reload, and a home that comes back as another release lose none of it. There it is dropped once nothing is unsent, as the session ends, when the next page is of another session or of none, and as a link that sets up a home or invites to it is opened. It ends with the tab, but where a browser opens a closed tab again it is there for the same session. What is typed into a form of the kernel's is never in it.
- **One renderer.** There is one WebGL2 context and one allocation ledger at a time, on every device.
- **How long a switch takes** is measured on the reference devices and recorded with the release (§6.4); no figure is promised here.

### 4.13 The canvas renderer

The renderer draws one thread's canvas document ([canvas.md](canvas.md) §4.1–§4.2).

**Reading and converging** ([canvas.md](canvas.md) §4.9).

- **A reading.** The renderer reads the document in pages with `canvas.read` (no `of`, then `after` each page's `next`), and opens `canvas.changes` after the first page's `revision`. The pages and the stream together, until it starts over, are one reading.
- **Items.** A stream item is a `Change`: `{batch}`, whose `Batch` holds `revision`, `by`, `at`, `nodes`, `gone`, and `assets`, or `{reread: true}` alone.
- **One rule merges them.** For each node ID the reducer keeps the highest revision it was told anything at: the `changed` of a `NodeView`, or the revision a `gone` carries. It takes a view or a `gone` only at a higher revision than that, whichever way it came, page or item.
- **A removal leaves its revision behind.** A page that was on its way when a node was removed therefore cannot bring it back. The reducer forgets those revisions once the reading's last page is in.
- **A reused ID.** A node's `made` says which node an ID names. A view with a later `made` is a new node under the same rule, and nothing local—selection, draft, or pick—carries over to it.
- **A reused asset ID.** An asset's ID is free again once the home releases its file ([canvas.md](canvas.md) §4.7), and may name another later. The facts of a file are kept with the node whose view brought them. Whatever is made of a file, and why one is not drawn, is kept by its `blob` and never by its ID, a material's picture included.
- **Attribution is the node's.** A node's own `changed` and `by` say who wrote it last. A batch's `by` says only who made that revision.
- **Every page makes progress.** The home bounds each node together with the asset facts it names, so that any one node fits a page ([canvas.md](canvas.md) §3.7, §4.4). A page that brings no node and no end is a fault of the home: the renderer shows it and does not ask again in a loop.
- **A reading starts over**, from the first page and with nothing kept, on `gap`, on `{reread: true}`, when a stream that ended is opened again without a cursor, and when the home's activation changed, which the host reports by ending the stream as `activation_changed` (§3.1). Each reading has its own number, and an answer an earlier reading asked for is dropped.

**Writing.** A person's edits go through `canvas.apply` against the revision on the screen and show at once. One `canvas.apply` is in flight per canvas; what the hand does meanwhile folds into the next. Each edit is told how its own batch ended: a note a person writes stays in its field until the home has written it, and what they type meanwhile, or bring back with Undo or Redo, stays after that. `applied {revision, replaced, more}` confirms the edit and names what it wrote over. `changed {revision, newer, more}` means it was not done: `newer` holds up to 64 `Newer {node, what, revision, by}`, where `what` is a property, or `gone`, `there`, `place`, `kind`, or `locked`, and `more` counts the rest. The renderer withdraws its optimistic edit of every node named and reconciles to the home: from the stream, where the items up to `revision` bring those nodes; and by reading them again (`canvas.read` with `of: {nodes}`) when `more` is not zero or the stream has not reached `revision`. It says which edit was not kept and why, in the words of `what`. A hand's write is never answered `asked`: only a turn's is ([canvas.md](canvas.md) §4.6).

**Controls and forms** ([canvas.md](canvas.md) §4.8).

- **A form's fields stay on the device until it is sent.** Typing, choosing, and leaving a field write a local draft and nothing else: no `canvas.act`, no `canvas.apply`, no presence. Pressing the form's own send control makes one `canvas.act {thread, node, seen, did}` carrying every field at once.
- **A slider, a toggle, and a button** act when the person lets go, with `{moved: integer}`, `{switched: boolean}`, or `{pressed: {}}`; a form sends `{sent: [Filled]}`. A slider being dragged is shown to others only as presence (`moves`).
- **`seen` is the control's `face`.** The home computes a `face` digest for every control and gives it in `NodeView.face`. The renderer sends the `face` of the view it drew, computes none itself, and never sends a newer one than the person had in front of them.
- **A control that changed.** When a control's `face` changes under a draft, the draft is kept, marked as written for an earlier form, and laid against the new fields; values for fields that are gone are listed as not sent. Sending then takes a fresh press. An act answered `changed` publishes nothing, redraws the control, and keeps the draft the same way.
- **In a shared thread a press starts nobody's Aqua, and never looks dead.** The act stands on the node. The strip shows, from the node's `acted`, who pressed, moved, switched, or sent last and when, and the full list is one press away (`canvas.read` with `of: {acts}`).
- **Ask my Aqua.** Beside a shared thread's control the renderer offers *Ask my Aqua*. It opens the composer on a message to the person's own Aqua, sent aside the thread, with that control as its `Pointing`. Nothing is sent until the person sends it, and their Aqua then works beside the thread under their own seat. No press, the person's own or anyone else's, starts a turn by itself. In a person's own thread a press tells their Aqua as [canvas.md](canvas.md) §4.8 says, and the offer is not shown.
- **Who drew it and who will see it** are shown in a strip the renderer draws outside the node's own content: the author from the node's `by`, and the audience from the thread's membership—everyone seated in a shared thread, or the person and their Aqua in their own. Nothing a node says alters the strip.
- **A composing input method** is never re-rendered under the caret.

**Presence** ([canvas.md](canvas.md) §4.9).

- **A screen is a subscription.** Opening `canvas.presence` makes this screen, and the stream's first `Present` names it in `you`.
- **Who is there comes first, in as many items as it takes.** Every screen there as the stream opened is in exactly one `here`, each item is at most 65,536 bytes, and the last of them has `done: true` (`Present.done`), also when nobody is there. No item before it tells of a move or has a `left`; what changes meanwhile comes after. The renderer applies every item in stream order by one rule: each screen in `here` replaces what it held of that screen, and each in `left` is removed. Until `done` it treats the list as incomplete: it shows who it has and says of nobody that they are absent. Every `canvas.tell {thread, screen, now}` names that `screen`; the renderer tells nothing before it has one.
- **What is told.** `now` is a whole `Where` each time, with exactly its members: `cursor`, `picked` (up to 32 node IDs), `drags` (up to 16 nodes held before they are let go), `moves` (a slider before it is let go), and `view`. `view` is sent only while the person lets others follow; otherwise camera and zoom never leave the device. Hover, drafts, and form values are never told.
- **Pace.** One `canvas.tell` at a time, each at most 8 KiB, at most 20 a second, and none while the app is hidden.
- **What is shown.** Other screens come from each `Present`'s `here` and go with its `left`; the person on a screen is the one the home names, never a member of `Where`. A reference to a node the document does not hold is ignored. Every other screen is cleared when the stream ends and at once when the home is `lost`.
- **Reconnecting makes a new screen.** Nothing is resumed: the renderer forgets every other screen, opens the stream again, takes its new `you`, and tells its place once. A lost seat ends the stream and the screen with it.

**Placement** ([canvas.md](canvas.md) §4.3). Each node is drawn at the `rect` the home resolved, which is the only one; the renderer computes no layout, so every screen shows the same board. Real text is measured only to draw it: content that outgrows its rectangle scrolls inside it, and no measurement is ever written back as a size. Lengths arrive as integers and are converted at the renderer's edge: one metre is 1,000,000 units in a scene.

**Nothing vanishes.** Each node kind maps to one fixed component. A node or asset over a budget, and an asset the renderer refuses, are each drawn as a labeled placeholder saying why. A picture on the board is decoded once for each file, however many nodes show it, and let go of once no node that shows it is near the view. None is read while the board is drawn below a legible size, or for the list a hand opens with. One there is no room for says so, and is read again once there is, those on the screen first; one that cannot be read while the home is away says so until it can. A chart says its names along its foot and round figures at its side, as far as they fit, and beside each colour what it stands for. It is drawn only while it is on the screen, and where there is no room for its surface its figures stand in its place. A chart's surface and a scene's last picture show the part that is on the screen and that the boxes around it leave, at the device pixel ratio below, and are at most 2,048 pixels on their longest side. Where there is no room for a scene's last picture it is made smaller, down to an eighth of its sides, and a scene that a box cuts away whole has none. Where a scene is not drawn and none of its last picture is on the screen, the part of it that is seen says so until it is drawn, or the picture is on the screen again. A scene that fails as it is drawn is let go of and says so in its place. What drew it may still hold it, so that is given up with its context. The others are made anew for what takes its place, with their last pictures shown until then, and the one that failed is tried again once it is itself made anew.

**Layer 1 — the board (Canvas2D and SVG).** A pan-and-zoom plane over the board's whole range: grid, shapes, connectors, freehand ink, selection marquee, and minimap. Below a legible size a node is drawn as a level-of-detail proxy. The board redraws only what changed.

**Layer 2 — semantic DOM.** The transcript and the structured catalog (boxes, tables, forms, charts, sliders, inspectors, Markdown) are real elements placed over the board, so selection, copy and paste, input methods, and assistive technology work natively.

- **What a mouse on them does.** On a control, a scrollbar, and a locked node it is theirs. On any other words it moves their node, picked out or not. A double click selects all the node says, and a drag then selects some of it, from where it begins, until that node is moved by its line, or a click selects nothing, or another is picked out. Under a finger the words of a node are always its own. The line above a node, which says who drew it, always moves it.
- **Taking away, and taking back.** *Remove* in the line above a node takes it off the canvas, and so does Delete for all that is picked out, on the board or in the outline. A locked node stays. *Undo* in the bar takes back what this person or their Aqua did on the canvas since this page of it was opened, the last first and each once ([canvas.md](canvas.md) §4.7). What could not be taken back is said, and the next press goes on to what was done before it. A press and a sent form change nothing and are passed over. An undo goes alone, after what is on its way.
- Only nodes near the viewport are mounted. A flat **outline** of every node (name and kind, virtualized) stays mounted, so keyboard and screen-reader users reach nodes that are culled or drawn only in Layer 1 or 3.
- The catalog has no field for a secret and no control styled as a host surface.
- In the hand posture a canvas opens as a single column of its nodes in outline order, with the board, at the home's rectangles, one tap away.
- WCAG AA contrast, visible focus, full keyboard operation, and `prefers-reduced-motion` hold for every component.

**Layer 3 — the 3D viewport (Three.js, loaded on first use).** WebGL2 is the baseline. WebGPU is used only on an engine whose row of §6.2 has passed with it.

- **One context.** A single renderer and canvas serve every visible 3D scene through scissored viewports, and the same context fills the canvas area in stage mode. Rendering is on demand: frames are drawn while something animates or is being manipulated.
- **What it draws.** The scene kinds of the document—`solid`, `voxels` as instanced blocks, `light`, `camera`, `measure`, and materials—and each `model`'s `.glb` or `.vrm` asset (`@pixiv/three-vrm`), read through `asset()`. A `model` the document marks stale keeps its last result on the screen, marked, until the new one lands. A morph target that turns only normals moves no point: it is drawn with places of zeros.
- **Parsed from bytes.** Any `uri` on a buffer or picture is refused, `data:` included. Only shaders shipped in the bundle compile: no asset or node supplies GLSL or WGSL.

**glTF extensions.** The renderer supports exactly the list the home's inspector admits ([canvas.md](canvas.md) §4.11), and each has a loader in the bundle:

`KHR_materials_unlit`, `KHR_materials_emissive_strength`, `KHR_materials_ior`, `KHR_materials_specular`, `KHR_materials_clearcoat`, `KHR_materials_sheen`, `KHR_materials_transmission`, `KHR_texture_basisu`, `KHR_texture_transform`, `VRM`, `VRMC_vrm`, `VRMC_materials_mtoon`, `VRMC_springBone`, `VRMC_node_constraint`.

- An entry of `extensionsRequired` outside the list refuses the asset.
- An extension that is used but not required, and is outside the list, is ignored: no loader is registered for it, and the asset draws from core glTF as if the extension were absent.
- Quantized and compressed geometry are on neither list, so the bundle carries no mesh decoder.

**Preflight.** The home's inspector has passed every asset and every batch against [canvas.md](canvas.md) §4.4. The renderer checks the same bounds itself, with checked arithmetic, and draws a placeholder for whatever fails: first from the document and the asset's facts (`Asset` and `ModelFacts`, [canvas.md](canvas.md) §3.7), before any bytes are asked for, then from the file's own header, before anything is decoded or uploaded. The inspector's structural counts—accessors, meshes, primitives, materials, textures, skins, animation channels, keyframes, and a VRM's springs and colliders—are checked at the same figures as [canvas.md](canvas.md) §4.11 gives.

| Checked | Desk: the home's bound | Hand |
|---|---|---|
| One asset's bytes; assets of a canvas; their bytes together | 20 MB; 64; 200 MB | The same |
| Rendering cost per asset; per scene ([canvas.md](canvas.md) §4.4) | 1,000,000; 3,000,000 | 400,000; 800,000 |
| Vertices per asset | 1,000,000 | 400,000 |
| glTF nodes; morph targets of a mesh | 4,096; 128 | The same |
| Adjustments to starting positions per model file ([canvas.md](canvas.md) §4.11) | 8,000,000 | The same |
| Movements; joints per skin | 64; 256 | 32; 128 |
| Scenes; nodes in one; lights in one | 8; 1,000; 8 | The same |
| Copies by one `again`; by one scene | 10,000; 50,000 | 2,000; 10,000 |
| `voxels`: fills; edge; blocks left standing | 300; 256; 262,144 | 300; 256; 65,536 |
| Picture or texture edge | 4,096 px | 2,048 px, downscaled on decode |
| Texture memory per asset; per scene | 192 MiB; 256 MiB | 64 MiB; 96 MiB |
| Geometry memory per asset; per scene | 96 MiB; 256 MiB | 32 MiB; 96 MiB |
| Device pixel ratio | `min(dpr, 2)`, and 1 once that is too slow (§4.14, *What is too slow*) | The same |

- **KTX2**, by the home's own rules ([canvas.md](canvas.md) §4.11): a 2D picture (`pixelDepth` 0, `layerCount` 0, `faceCount` 1) of 1 to 13 levels, no more than its longer edge can have, with both edges a multiple of 4 and within the edge budget; `vkFormat` undefined; `KTXorientation` `rd` or absent and `KTXswizzle` `rgba` or absent; every level inside the file. A level `l` is `max(1, w >> l)` by `max(1, h >> l)` and has `⌈w_l ÷ 4⌉ × ⌈h_l ÷ 4⌉` blocks. The two encodings are checked apart:

  | Encoding | `supercompressionScheme` | Every level's `uncompressedByteLength` |
  |---|---|---|
  | ETC1S under BasisLZ | 1, with its global data inside the file | 0, as KTX2 requires. The size once decoded comes from the dimensions alone. |
  | UASTC, plain | 0 | Its blocks × 16, and `byteLength` the same |
  | UASTC under Zstandard | 2 | Its blocks × 16. The decoder stops at that size and refuses a stream that is longer or shorter. |

  Any other encoding is refused.

- **What a texture is charged.** The home's `texture_bytes` counts a picture once for each way its file's materials read it, as the ledger does, and a KTX2 picture at 16 bytes a block, the most a block-compressed format takes. The ledger charges the format this device picked: 16 bytes a block for BC7, ASTC 4 × 4, and ETC2 with alpha; 8 for BC1, ETC1, and ETC2 without; and 64 where the device has only plain pixels. The charge is made from the header, with checked arithmetic, before transcoding starts. PNG, JPEG, and WebP are charged at 4 bytes a pixel and a third more.
- **What a morph is charged.** A graphics card holds a primitive's morph targets as one texture: a layer for each target, and a texel of 16 bytes for each position and each normal, with positions of zeros where targets have only normals. The home's `geometry_bytes` counts them so ([canvas.md](canvas.md) §4.11), and the header check holds a file to the geometry budgets by that same sum. A layer longer than the longest edge this device's textures may have takes as many rows of that length as it needs, and the last counts whole. No home knows that edge: the ledger charges those rows, and no file is refused for them.
- **Embedded textures, before a byte.** `ModelFacts.max_texture_edge` is the longest edge of any picture inside a model, in pixels, or 0. A handheld decides from it, from `texture_bytes`, and from its own target format whether the model fits and what it would scale down, before it asks for the file.
- **Counts before buffers.** Accessor counts, animation channels, and keyframes are read from the JSON chunk and summed against the budgets before any typed array is made.
- **The allocation ledger.** The renderer keeps one running total of the geometry and texture bytes it has uploaded, across every mounted scene, of each picture the board has decoded, and of the surfaces charts and scenes' last pictures are drawn on (**Default:** 512 MiB on a desk, 192 MiB in a hand, as the window is now). A picture's bytes are taken before it is decoded, and are its own until the decoding has ended, even if nobody looks at it by then. It is decoded at the size they were taken for, even if the window is another by the time its file has come. What would pass the total first releases what is not on the screen, and of that what was viewed longest ago: a scene to its poster, a picture to a placeholder. A poster is on the screen while some of what it shows is, wherever the rest of its scene stands. A picture, a chart, or a poster on the screen releases nothing else that is on it, a picture only near the screen releases nothing, and a scene may release anything. If that would not be enough, nothing is released, it is not made, and its place says so.

**Textures.** KTX2 is transcoded to the device's compressed format (or plain RGBA pixels when no compressed format fits) by the Basis transcoder WebAssembly module in the build inventory (§5.3), which also unpacks Zstandard for UASTC+Zstd textures. PNG, JPEG, and WebP are decoded by the engine. Transcoding runs in a worker started from the bundle's own source.

**Pointing.** What a person picks out is one `Pointing` ([canvas.md](canvas.md) §4.10), which the renderer fills and `message.send` carries with their words:

| Member | The renderer writes |
|---|---|
| `revision` | The canvas revision on the screen when the pick was made |
| `nodes` | Up to 32 selected node IDs, the one last picked first |
| `spot`, `row` | A place on the board; a row of the first node when it is a table, by its key. The row's identity stays with the home. |
| `pick.asset` | Of a `model`: the `blob` hash of the asset drawn at that moment |
| `pick.geometry` | Of a `solid` or `voxels`: the `NodeView.geometry` that was on the screen |
| `pick.node_index` | The picked part: the integer index of its node in that file's `nodes` |
| `pick.part_name` | That node's name as the file gives it, when it has one of at most 128 characters. For reading only: it identifies nothing. |
| `pick.surface` | `{index, form}`, when the asset tags its faces |
| `pick.world` | Only for a ray hit: where the ray met the drawing, in the scene's space, in micrometres |
| `pick.point`, `pick.normal` | Only for a ray hit on a part at rest: the same place, and which way the face looks, in the node's own space—the asset's root space, before `pose`—in micrometres and millionths |

- **A part is a node index inside one immutable asset.** An index is unique within a file and an asset's bytes never change, so `pick.asset`, `pick.node_index`, and `revision` together name one part of one drawing. Names may repeat or be absent and take no part in identity.
- **A shape has a name of its own.** `NodeView.geometry` is the home's digest of what a `solid` or `voxels` is made of. The renderer copies the one from the view it drew into `pick.geometry` and computes none; a model's pick uses `pick.asset` and has no `geometry`. The home compares it with the node as it is now, so no pick depends on undo history, and where evidence is missing the home gives the lesser answer.
- **The ray.** A press in a viewport casts a ray on the page's main thread against the geometry as drawn at that frame, movements included and what is hidden left out. A part that is skinned or morphed is held against it in patches of triangles, which are made on that same thread when the file is made ready, and its lines or dots whole. Whether such a part is in the picture, and so drawn, goes by the same bounds, from where its joints are and how much of each morph there is at that frame, be it more than the whole of one or less than none: a press never meets one that is not drawn. A file's joint weights are taken as they are, whatever they add up to, and a press meets each point where the graphics card's sum of them puts it. A host's build may give a cast of its own in place of this one, from a hierarchy built off the main thread; without it there is no such hierarchy. A press changes nothing of what is drawn.
- **A part that was not at rest.** On a part that is skinned, morphed, or moved by `plays` when it is hit, the pick carries `world` alone of the three: no point of the file corresponds to the place, so `point` and `normal` are left out.
- **A face.** When the mesh carries `sculta_surfaces` and its primitive `sculta_tri_surfaces` ([canvas.md](canvas.md) §4.13), the hit triangle's run gives `surface.index`, its place in the list from 1, and the entry's `k` gives `form` (`cyl` is `cylinder`). The renderer reads the tags only when the asset's facts say they are whole (`ModelFacts.surfaces`) and its own check agrees: the runs add up to the primitive's triangles and every code names an entry of the list. Broken tags are ignored as a whole, and the pick marks no face.
- **Without a pointer.** Each model's parts and tagged faces are listed in the outline. Choosing one there fills `asset`, `node_index`, `part_name`, and `surface`, and leaves `point`, `normal`, and `world` out: a keyboard selection never invents a place that was hit.
- **The home resolves it.** The renderer sends what it drew and guesses nothing about what changed since: `canvas.read` with `of: {pointed}` answers `first` as `same`, `changed`, `remade`, or `gone`, and the renderer keeps of a pick only what `still` returns.

### 4.14 Engines and handhelds

The renderer holds on every engine in §2:

- **Context loss.** On `webglcontextlost` the renderer prevents the default, stops its loop, and shows each viewport's last poster, or says there is none to show. A viewport that comes into view before the context is back says so too. On `webglcontextrestored` it rebuilds GPU state from the document and asks its host for the assets again. Three losses within a minute, or none restored within 5 s, leave posters with a control to resume.
- **Background.** A hidden app stops rendering at once and, in a hand, releases GPU resources after 30 s.
- **Keyboard and insets.** The composer follows `visualViewport`; layout honors `safe-area-inset-*`. In a browser the kernel sizes the application frame to the visual viewport, because a frame sees neither.
- **Touch.** On the board, one finger on empty space pans; on a selected node that is painted, and on the line above one that is an element, it drags; on the words of an element it scrolls and selects them. Two fingers pinch and pan. A 3D viewport takes gestures only once focused by a tap: one finger orbits, two dolly and pan. Outside the board and a focused viewport, native scrolling is untouched.
- **No pointer lock, no element fullscreen.** Orbiting uses pointer capture. The browser frame's sandbox grants neither, and the native main WebView has both off (§5.3), so the application behaves the same on every host.
- **What is too slow.** While a scene plays or is turned, and while a world is shown, the time from each frame to the next is taken (`pace.ts`). Where the median of a second is over 34 ms, one pixel is drawn for each of the page's from then on. Where it is over 100 ms with that, slower than ten frames a second, the last picture stands in its place: up to there a picture can still be turned, and a still one is a loss. It says that this computer draws it too slowly, and offers to try again and, in the app, to open the home in the person's browser; a world offers the way back to Studio too. A scene that stands still beside it is let be. What is being made or read meanwhile, a page that was away, and frames that nothing asked for say nothing of the pace. However long it took, one frame alone is a pause, and two that follow one another are a pace: the slowest computers take longer than a second for each. 34 ms leaves a screen that is given thirty frames a second as it is.
- **Linux.** WebKitGTK names the same graphics chip whether there is one or not, so that it renders by software is known by its pace alone, and is said as any slow drawing is.
- **Offline.** While a home is `lost` the application shows what it last drew of it, read-only. A canvas write made offline is refused locally; nothing is queued for later.

### 4.15 Packaging, update, storage, and local homes

*(The packages for handhelds, the `cyfr` CLI sidecar, and Android storage handling below are Not built yet, and no release ships the native client.)*

**How a package is made.** `desktop.yml`, started by hand, builds `web/prism` once, on Linux, and hands every system's app that one build by its digest *(embedding it: Not built yet)*. It makes a package in three jobs, each on a machine of its own. The first compiles the app, and so runs what every dependency's build script does; it has no signing key, and hands on the unsigned app and its digest. The second takes the app by that digest and, by Apple's own tools alone, signs, notarises, and staples it and the image it makes of it (`apps/prism/package/mac/package.sh`), under the hardened runtime and with no entitlement; it runs for `main` and for release tags alone. The third has no signing key either: it holds the image to all of that, has Gatekeeper judge it, and opens the app (`package/mac/check.sh`). `package/tauri.sh` runs Tauri's command for every system, pinned by the lockfile beside it, and gives the app the version of the tree's release. macOS 14 on Apple silicon is the oldest a Mac may have. The workflow makes no release: each package is kept with its run for a day, and whoever is signed in to GitHub can fetch it there.

**Linux.** Three jobs like those make a `.deb` and an `.rpm` for each processor, amd64 and arm64. No job has a key, since neither package is signed: whoever fetches one holds it to the release's `checksums.txt`. The second makes both with the systems' own tools (`package/linux/package.sh`). A package repository of CYFR's own, by which the system updates the app and checks who made it, is *(Not built yet)*.

- **For whom.** Ubuntu 24.04, Debian 13, and Fedora 40, or later. The program is compiled on Ubuntu 24.04, and the `.deb` asks for the libraries it is linked with in the versions it uses, so a system without them refuses the package when it is installed, not the app when it is opened.
- **What they ask for.** WebKitGTK 4.1 and what else the program is linked with; `bubblewrap` and `xdg-dbus-proxy`, which the engine's sandbox is made with, and without which the program opens no page (§5.2); `desktop-file-utils`, by which the system learns that the app opens the links of its scheme; and polkit, which asks whether the person is there, and without which the login manager refuses the app its delay before a sleep, and the key stays shut (§4.9).
- **What they bring.** The program `/usr/bin/prism`, its icon in the usual sizes, AppStream metadata for a software centre (name, maker, licence, what it is, and this release), a desktop entry that registers the scheme of §4.3, and the action that polkit asks the person for (§4.9). A pre-release sorts before the release it precedes. The `.deb` adds an AppArmor profile, which is loaded as it is installed and unloaded as it is removed.
- **Removal** leaves nothing outside the person's own folders, where the app's data stays until they delete it.

`package/linux/check.sh` holds each package to this on Ubuntu 24.04 and 26.04, Debian 13, and Fedora, on both processors: it installs the package, opens the app by a link of the scheme, looks from outside at the sandbox around the page's process, and removes it.

| Platform *(updates, and the packages for iOS and Android: Not built yet)* | Package and signing | Update |
|---|---|---|
| macOS | Developer ID-signed, notarized `.dmg` | The host's updater, verifying the release signature against a key in the binary |
| Windows | NSIS installer for amd64 and for arm64, of one person and without an administrator, Authenticode-signed *(by CYFR's own certificate: Not built yet)* | The host's updater, the same check |
| Linux | `.deb` and `.rpm`, unsigned, on the release's page | The person installs the newer package over the older one. The app says that there is one, names the CYFRs that are too old for it, and shows the command |
| iOS | App Store and TestFlight | The store |
| Android | Play (`.aab`) and a signed `.apk` | The store, or the signed `.apk` |

- **For Windows** the same three jobs run on each processor. The second has Tauri sign and pack the app (`package/windows/package.sh`): the app, its uninstaller, the installer, and what the installer runs are each signed and timestamped, by a certificate which that job makes for itself and which no Windows trusts ([SECURITY.md](../SECURITY.md) §12 says what CYFR's own takes). The installer brings Microsoft's own installer of WebView2, for a Windows without it, and is made only where Microsoft's signature on that holds. It puts the app in `%LOCALAPPDATA%\CYFR`, with a shortcut in the start menu and one on the desktop, and goes over a newer version only where its person has it remove that one first. The third job runs it as a person who is no administrator (`package/windows/as-person.ps1`, `check.ps1`): it installs, opens the app, opens it by a link, updates an older version, is refused as the older one, and removes the app twice, each time listing what is left.
- **What a removal leaves on Windows.** The app, its shortcuts, its scheme, its entries in the registry, and what WebView2 had on disk for it go. What the host keeps on the device stays in `%LOCALAPPDATA%\run.cyfr.app`, so that the app installed again finds its key and its homes, unless the person ticks *Delete the application data*. The account lists the device until it is removed there. Three things stay in either case and hold nothing of the person's: the copy of itself the uninstaller runs as, in the folder for temporary files, and Windows' own notes that the program ran and that its scheme was opened. On arm64, where Windows runs both by emulation, every run of the installer and of the uninstaller also leaves in that folder the one or two plugins of its own that it unpacked. WebView2 itself stays where the installer had to bring it: it is Microsoft's, and other programs' too.
- **The updater is the host's.** The application can neither start an update nor name its source, and no WebView is granted a command of it. As it starts, and once a day from then on, the program reads the list of CYFR's releases at GitHub, saying of itself only that it is CYFR, and takes the newest by the rule that `cyfr update` has (`release_manifest.json`, `selection`). A program that was built without a key looks for none.
  - **It asks first,** on one page of the host's own (§3.2, `update`), which opens only while no card, form or prompt is up. The page names both versions, the homes that are of an older release than the newer one, and those that have not said which they are, as it stands while it is shown: an app and a home of two releases may have two catalogs, and then neither does anything with the other. A release is asked about once its package for this system is there. A still newer one takes its place on the page. Whoever closes the page is not asked about that release again before the program starts anew.
  - **One at a time.** The page stays while the update is fetched and put in place, so that nothing else is begun that the restart would end. Closing it while it is fetched leaves everything as it was.
  - **What it takes.** The release's `latest.json` gives a signature for each package that an app updates by. The program makes each address itself, by the names of `app_packages.json`, asks by HTTPS alone, and takes no more than a bounded number of bytes within a bounded time. What came is held to the key in the program, and the signature has to name this very file. So a release that is no newer, another version's file under a newer number, and the app of another system are each refused, though the same key signed them.
  - **On a Mac and on Windows** the app then puts the newer one in its place and starts as it.
  - **On Linux** the system installs the app. The package is fetched and verified in the same way and kept in the person's own folder, and the page gives the one command that installs that file, by `apt` or by `dnf`. The system itself checks no signature of a package that is installed by hand; whoever fetches one without the app holds it to `checksums.txt`.
  - **Where it comes to nothing,** at the network, the signature, the disk, or the system, the page says which it was, and its person may try again.
  - **After it** the homes, the account, and the key are on the device as before. The draft of each home is not kept across the restart *(Not built yet)*.
- **Digests.** Every desktop artifact's digest is a line of the release's signed `checksums.txt` ([SECURITY.md](../SECURITY.md) §12).
- **Homes.** The list of homes is a host page, and the switcher (§4.12). Each is called by its host until its person names it, and its origin stands beside every name. Removing one ends its realm if it is shown, locks its session, and drops its draft and what it called this device. The home goes on listing the device until its person removes it there: taking a device off a home is signed for (`pairing.remove`). Signing out of the account hides every home until the same account signs in again and confirms it.
- **A home on this computer** is started by `cyfr up`, whose setup link its person pastes into the app; the device's first `hello` there brings the setup token. The app starts no home itself *(a `cyfr` CLI carried by desktop packages, which only the host runs, is Not built yet)*.

**The application's storage.** The application keeps nothing between launches or between generations, and each platform is held to that in its own way. On a desktop and on iOS *(Not built yet)* the store below is made new for each generation and destroyed with it:

| Host | How |
|---|---|
| Browser | The frame's origin is opaque: it has no cookies and no storage |
| macOS, iOS *(iOS: Not built yet)* | A non-persistent website data store |
| Windows | An in-private WebView2 profile |
| Linux | An ephemeral WebKitGTK session |
| Android *(Not built yet)* | Below: the system WebView has no non-persistent mode |

On every host the build also refuses an application bundle that names a storage API.

**Android** *(Not built yet — mobile builds are refused at compile time)*. One process has one WebView profile, shared by every WebView in it, and a profile that is in use cannot be deleted from under its WebViews. The host is held to what that allows:

- **Turned off.** For the main WebView: DOM storage, the database API, cookies, and the HTTP cache. Service workers are refused through the service-worker controller. The platform's autofill is excluded for the main WebView and the system WebView with all their descendants (`IMPORTANT_FOR_AUTOFILL_NO_EXCLUDE_DESCENDANTS`), so it neither saves nor offers what is typed. No WebView setting is relied on for saved form data: Android has ignored that setting since API 26.
- **The system WebView** lives in the same process and profile. It is served from an origin of its own, uses no storage API, and has the same features off, so the application and the system document share no stored state.
- **Cleanup before reuse.** At every start the host deletes the WebView data directory before any WebView, cookie manager, or web storage object exists in the process. That is the only moment the whole profile can be removed.
- **At a switch of home, sign-out, an account change, and the removal of the home that is shown**, the host destroys the main WebView, clears what the live profile lets it clear (web storage, cookies, cache), records that a wipe is owed, and ends the process. The app starts again in a fresh process, which makes the deletion above before anything loads, so neither stored data nor a compromised renderer passes from one home's realm to the next.
- **Not immediate erasure.** When the process dies by itself, whatever the profile had on disk stays there, inside the app's private storage, until the next start removes it. An honest bundle writes nothing. A compromised package can write through the engine's indexed storage, which no setting turns off; that data lasts until the next start and is read by nothing after it.

## 5. Security rules

### 5.1 Threats and containment

| Threat | Containment |
|---|---|
| **Malicious canvas payload** (model output, a hostile member's edit, a crafted asset) | It is data. No node kind runs code, loads an address, compiles a shader, or takes a secret; assets are verified by the host and parsed under preflight. It can draw a look-alike only inside the canvas region, where no press reaches a host command. **Stated limit:** a parser flaw in an engine or decoder is contained only by the next row. |
| **Compromised npm package in the application** (either host) | Reads what the session may read and draws inside the application's surface. It cannot settle a card, read a secret, the session, a certificate, or the device key, open a socket, or reach the system surface. **Stated limits:** in the home its realm serves it can call any operation that is not `kernel_only`, unprompted; runs and turns keep their read-scope card. By asking for entries it can tell a registry that its person or the home chose whatever fits in an entry's name, about 200 bytes, or in the words of a search, up to 800, a request, and no other address anything. A package that shipped in the bundle runs in every home's realm in turn, and can send out what it reads where an engine leaves peer connections open (§5.4); both are limits of [SECURITY.md](../SECURITY.md) §1.3. |
| **A hostile home** (a hub whose operator skips its own inspector and serves a crafted asset that takes over the engine's renderer) | It takes over the realm of that home alone. In the browser host each page serves its own origin; in `apps/prism/shell` the `main` WebView holds two commands bound to its own home (§5.2) and is destroyed with its non-persistent data store before the next home opens *(Android process-restart cleanup is Not built yet)*. Of `prism-net` it gets one way of its own, with its own session, connections, and TLS memory: none of it is part of a request to another home, and no answer of a home's is followed to another place. |
| **Compromised main WebView** (engine exploit, native) | `apps/prism/shell` enforces the two bridge commands of §5.2, capability files granting no file, shell, HTTP, clipboard-read, window, or updater access, and `kernel_only` checks in Rust (`shell_boundary.rs`); packaged native releases are *(Not built yet)*. On Linux, where the engine has a sandbox only if it is asked for one, no page is given anything outside of it (§5.2). **Stated limits:** while its person works in its window it can put a text on the clipboard (§4.10); escaping the engine's sandbox is the next row. |
| **Compromised native host process** | Out of containment: it holds the session and can open the device key while the device is unlocked ([SECURITY.md](../SECURITY.md) §1.3). The key's removal at the account ends it. |
| **Spoofed card** | A look-alike is confined to the application's surface and settles nothing. Real cards appear only in the system surface, which the application cannot position, cover, or script, under the host's own line saying which home asks *(browser host active; the handheld surface is Not built yet)*. |
| **Clickjacking and tap-jacking** | The application is inert while the surface is open, and a verdict needs a fresh activation after the guard (§4.6; implemented in the browser kernel and `prism-host`). Android overlay hiding and obscured-touch filtering are *(Not built yet — mobile builds are refused at compile time)*. The kernel document sends `frame-ancestors 'none'`. |
| **A page that asks its engine**: for the camera, the microphone, a screen, the person's place, notices, or the clipboard | Refused in both native WebViews on every desktop engine, whatever was pressed, and nobody is asked: an engine's own question would stand beside the system surface, and some engines grant without one. `DOCUMENT_START` leaves a page no name for cameras, microphones, and screens, for devices, for the clipboard, for the system's share menu, for passkeys, for keeping the pointer, or for taking the whole screen, where it could draw a desktop around the system surface (§5.3). What a person copies or picks goes by the host (§4.10). |
| **Credential theft** | Browser: the cookie is `HttpOnly`, `SameSite=Strict`, host-only, and `/sync` verifies `Origin`. Native: `prism-host` enforces fail-closed lock-state checks and never serializes credentials toward a WebView, and `prism-net` gives a session's cookie back to the home that set it and to no other, over TLS or on this computer. |
| **Hostile or intercepted return link** | `prism-host` parses return links and enforces attempt/session matching, verified-log reconciliation, and confirmation rules (§4.2, §4.8). |
| **A device enrolled by trickery** | `/account/device` adds a key only once the person has said that the app shows the same name and code, and signs with their passkey alone. `prism-host` enforces verified-log adoption and account confirmation before connecting. |
| **Client and home on different catalogs** | Nothing is sent before the digests agree (§4.4). |
| **Tampered update or bundle** | The authenticated image digest covers the browser assets, and signed `checksums.txt` lets an operator verify the served kernel. `cyfrd` checks the loaded assets' hashes at startup to detect damaged or mixed files. The app for macOS is signed and notarised (§4.15). The host's updater takes only what the key in the program signed as a newer release's package for its own system (§4.15). The application bundle in the signed binary is *(Not built yet)*. |

### 5.2 Native command boundary

The main WebView reaches two application commands and the system WebView five. That is a property of the packaged program, established six ways.

**1. Every application command is declared.** Tauri leaves a command registered with `invoke_handler` open to every WebView unless the application declares its commands. `shell/build.rs` therefore declares all eight through the application manifest, which makes each one deny-by-default behind its own permission. A command that is registered but not declared fails the build. The roster is closed: eight, and no other.

**2. Each capability attaches to one WebView.** `shell/capabilities/` holds exactly two files. Each is local only, names no remote origin, lists its one label under `webviews`, and leaves `windows` empty, so a capability never spreads to every WebView of a window. The shell creates exactly one WebView in each window and sets `withGlobalTauri` off.

| WebView | Effective application commands | Everything else |
|---|---|---|
| `main` (application) | `bridge_post`, `bridge_listen` | Denied: every other application command, every `core:` permission, every plugin command |
| `system` (desktop system document) | `system_listen`, `system_verdict`, `system_submit`, `system_answer`, `system_closed`, `system_call` | Denied likewise |

No capability includes `core:default`. The updater, opener, dialog, and single-instance plugins are called from Rust alone and granted to no WebView.

**3. The framework's channel transport is a second inventory, pinned apart.** `bridge_listen` and `system_listen` each hand the host a Tauri `ipc::Channel`. Tauri delivers a small channel message by running it into the WebView, and a large one—every asset—by having the WebView fetch it through an internal transport command of its own, which Tauri dispatches outside the permission tables. That command is not an application command and no capability grants it. It is held to this:

- It is exactly the one transport command of the Tauri version in `Cargo.lock`. `apps/prism/host/tests/shell_boundary.rs` pins the Tauri version in `Cargo.toml` and `Cargo.lock` to `TRANSPORT`, and `tests/prism-app-proof` *(Not built yet)* checks the transport command in the packaged program.
- It returns only a payload the host queued for a channel, once, by a per-WebView sequential identifier issued by Tauri 2.13.1 for that payload. It takes no argument that names a command, a home, a file, or a token.
- A payload queued for one WebView's channel is never fetched by the other. A WebView's queued payloads are discarded when its document is torn down.

**4. Rust checks the sender itself.** The permission tables are not the only wall. Every application command takes its calling WebView and refuses unless its label is the command's own, it is the instance the host created (by a generation the host raises each time it creates one), and its document is the embedded one at the app's own origin. Beyond that:

| Command | Also requires |
|---|---|
| `bridge_listen` | The caller is this generation's own document. What the host sends on the channel is of that generation's home alone. A second call is a page that was loaded anew: what the page before it had asked for ends unanswered, the pages and questions of the host's that it had opened close, and the new one is told its home first, with the draft and the page its person was on. |
| `bridge_post` | The caller's generation is the current one, the epoch is that generation's home's current epoch, and its bridge is enabled. The command takes a message and names no home: the host routes it to the generation's home and nowhere else. |
| `system_listen` | No channel is registered for this instance yet. **No token**: this is the registration that makes tokens possible (§3.2). A second call, from this instance or any other, tears the surface down. |
| `system_verdict`, `system_submit`, `system_answer`, `system_closed` | A token that is live for this document instance (§4.6) |
| `system_call` | The same, and that what is presented is a form. A call is one its row of the table has. One that changes something, and each of the other three, needs the presentation armed, and is answered `guarded` before that (§3.2). |

`bridge_post` validates each message's shape and size, refuses `kernel_only` and `door: http` names from the generated lists, and has no variant that settles, seals, signs, or names a path.

**5. A generation is one home's.** The `main` label and its capability file are static, and the WebView behind them is replaced whole for each home shown (§4.12). A call from an earlier generation cannot arrive, because that WebView is destroyed before the next is created, and is refused by its generation if it does.

**6. The system document has one identity and one lifetime.** The host creates the system WebView when the first presentation is queued and destroys it when none remains. Its order of life is fixed: created, `system_listen` once, then presentations. Nothing but the embedded `system.html` loads there. Both WebViews refuse every navigation away from their embedded document and every new window, and the application's policy forbids frames, which matters because Tauri cannot tell a frame's call from its window's on Linux and Android.

**On a handheld** *(Not built yet)*, the system WebView is not Tauri's. `prism-platform` creates it with one script message handler and no Tauri IPC, and the main WebView has no handler of that name. The handler's first message is the registration; every later one needs a token.

**Package verification *(Not built yet)*.** `tests/prism-app-proof` *(Not built yet)* inspects both inventories in the built, signed program:

- **Application commands.** It reads the resolved permissions and compares them with the table. It then calls, from each WebView, every registered command, every `core:` command, and every command of every linked plugin, and requires exactly the table's set to answer.
- **Channel transport.** It delivers a 20 MB asset to the application and checks it arrives whole. It names the transport command the package contains and requires it to be the pinned one. From each WebView it tries to fetch a payload queued for the other, a payload already fetched, and a payload of a torn-down document, and requires each to fail.
- **Bootstrap and teardown.** `system_listen` succeeds once without a token and never again; a response sent before any presentation, or after the surface is torn down, is dropped.

**7. On Linux a page's process is shut in, or no page is given anything.** macOS and Windows always run a page's process in the engine's sandbox. WebKitGTK does so only where it is asked before it starts, needs `bubblewrap` and `xdg-dbus-proxy` for it, and leaves it out without a word where it takes the system for one that cannot have it. So the program starts itself again in its own place with the asking in its environment, whatever that said before. When a page first calls (`bridge_listen`, `system_listen`), the shell reads from outside, in `/proc`, that every page's process sees other files, processes, and networks than the program and is under a filter of system calls; otherwise it registers no channel and ends. Where the engine cannot build the sandbox it ends the whole program, so until the first page was seen to be shut in the program runs a second time as a witness, which says why no window came and what is missing. `platform/proof/linux/run.sh sandbox` holds the app to it, with one case for each way it can fail.

### 5.3 Content policies

| Document | Policy |
|---|---|
| Kernel document (browser) | `default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; frame-src 'self'; frame-ancestors 'none'; form-action 'none'; base-uri 'none'; require-trusted-types-for 'script'` |
| Application (browser frame) | `<iframe sandbox="allow-scripts">`, empty `allow`. `sandbox allow-scripts; default-src 'none'`; `script-src` its own `/_app/<hash>/` and `'wasm-unsafe-eval'`; `style-src`, `font-src` its own path; `img-src blob: data:`; `worker-src blob:`; `connect-src 'none'; frame-src 'none'; form-action 'none'; base-uri 'none'` |
| Application (native main WebView) | Same directives without `sandbox allow-scripts` (Tauri rejects `Origin: null` from a sandboxed document): `default-src 'none'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self'; font-src 'self'; img-src blob: data:; worker-src blob:; connect-src` naming Tauri's IPC endpoint alone; `frame-src 'none'; form-action 'none'; base-uri 'none'`. Navigation, popups, and downloads are refused by the shell (`on_navigation`, `on_new_window`, `on_download`), and `DOCUMENT_START` removes peer-connection constructors and freezes `alert`/`confirm`/`prompt`/`print`, and `execCommand`, which prints too, as no-ops so a compromised bundle cannot open engine dialogs outside the system surface. No WebView opens a window of the system's either, whatever its person pressed: the next table says what each engine is told. Picking files is the host's alone (§4.10). |
| System document (native) | `default-src 'none'; script-src 'self'; style-src 'self'; connect-src` its IPC endpoint alone; `require-trusted-types-for 'script'` |

**What each native engine is told**, for both WebViews and before a page is left open (`shell/src/refuse.rs`, `shell/src/windows.rs`). What an engine has no word for has no name in a page (`DOCUMENT_START`), which WebView2 runs in every document that a page can make. WebKit does not run it in the empty one that stands in a frame until its own has come, and that stands there for good where the policy keeps its own out. So a name alone holds nothing there, and the engine is told of each: what it offers is off, or what it asks is answered with no. An engine that cannot be told gets no page: its window goes, and after a few tries the program says so in the system's own dialog, with where a newer one is, and ends.

| Of a page | WebKitGTK | `WKWebView` | WebView2 |
|---|---|---|---|
| A window to pick files in | Its signal is answered with none | Its delegate gives none | DevTools is told to pass the question on, to nobody. A WebView2 that refuses that has its window closed |
| A screen to share | Asked leave for, and denied; and no name | Off, and no name | No name |
| The share menu, a passkey | It has none | Off, and no name | No name |
| Speech, a payment | It has none | Off | Speech is denied, and it has no payment |
| Files without a field, a colour of the screen, a device by USB, HID, serial or Bluetooth | It has none | It has none | No name |
| The engine's own menu, by a right press | Where one types and on what is selected (`DOCUMENT_START`): elsewhere it would offer to go back or to load the page anew | The same | The same |
| A list, a menu, or a day, by its person's press; what a field offers to who types | Theirs to open. It goes as the host asks. GTK tells of one that comes later as it comes, and it is gone before it is drawn (`shell/src/popups.rs`). What an input method offers has no owner in the program, and stays | The same (`platform/swift/Hold.swift`), by AppKit's word of a window before it comes. A menu does not say whose it is. WebKit lays a plain view into the web view that a list is opened from: a list is the asking window's where that one has it and no other, a screen reader's too, and its right-press menu where it was pressed for one a moment ago. Should WebKit lay none one day, or always one, CYFR's own lists go too. **Limit:** what comes in the second after a right press on the asking window passes for its menu. A right-press menu that the application's page had held back until then stands over what the host asks, until its person presses beside it; so would a list of a page's, should WebKit lay no such view | Theirs to open. It goes as the system window takes the focus. A menu is given no leave from before that window is made (`platform/src/windows/refuse.rs`): one that came while the engine makes it would stay over it. Nothing else of these comes until that is over |
| One of them by a script | No name | No name, and a list's is off | No name |
| A window to pick a colour in | Its signal is answered with none | Not told: it opened none where it was tried | Theirs to open. It goes as the system window takes the focus, and none comes until that is over |
| Print | Its signal is answered with none, and no name | No name, and the delegate prints nothing | No name. Its person still has the engine's own key for it |
| `alert`, `confirm`, `prompt` | Their signal is answered with none, and no name | The delegate shows none, and no name | No name, and off |
| The question before a page is left | The same signal, answered with no: the page stays | The delegate asks none | Off |
| The page as the whole screen | Its signal is answered with no, and no name | Off, and no name | No name |
| The pointer kept from its person | Asked leave for, and denied; and no name | No name, and off. Before macOS 26 WebKit has no switch for it, so the name is there in a frame whose own document is kept out: it comes to nothing, since the delegate gives none | No name |
| A picture that floats | It has none | Off, and no name | No name |
| A screen to play on (AirPlay), by a script | It has none | Off, and no name | It has none |
| Camera, microphone, place, notices | Denied | Denied | Denied |
| What its person copied | Denied, and no name | Off, and no name: WebKit would ask by a menu of its own, *Paste*, beside the pointer, and does so for the editor's command too | Denied, and no name |
| A peer connection | Off, and no name | Off, and no name. A WebKit that cannot be told so has its window closed | No name |
| Any other network | By a proxy that nobody listens at. Looking a name up early is off | By a proxy that nobody listens at. A connection asked for early is off, and so is looking a name up | No host is found. It sends a navigation's request before it asks the shell |

**What the policy enforces, and what it does not.**

- `'wasm-unsafe-eval'` lets the application compile WebAssembly. It does not say which module. `worker-src blob:` lets it start workers from blobs. It does not say which source. A worker started from a blob inherits this same policy.
- Neither directive opens a network path or reaches a host command: `connect-src`, the sandbox, and §5.2 hold with or without them. A compromised package gains from them only computation it could already do in script.
- The frame keeps its opaque origin: no cookies, no storage, no same-origin access to the home. Its sandbox grants `allow-scripts` and nothing else—no pointer lock, popups, top navigation, forms, or modals.

**What the build pins.** Which WebAssembly and which workers ship is a property of the build, not of the browser. `app/inventory.json` lists the Basis transcoder WebAssembly module (including Zstandard unpacking) and each worker source, each by SHA-256. The build fails when the bundle contains a module or a worker source outside the inventory, or when a listed digest changes without the inventory changing.

Emissary serves the two browser policies verbatim, pinned by `frame_policy.json` ([emissary.md](emissary.md) §4.5): `crates/emissary/tests/emissary/http.rs` verifies Emissary's emitted headers against `frame_policy.json`, `web/prism/test/isolation.mjs` (`scripts/rings.sh`) verifies the exact policies against its stub home, and `scripts/stack-smoke.sh --browsers` verifies that the Compose-started `cyfr` image emits a `Content-Security-Policy` header matching `/script-src/` and blocks script injection. `/_app/` allows uncredentialed cross-origin reads for module loads and neither reads nor sets a cookie. A request that browser fetch metadata marks as a frame navigation to any other route is refused `403` before a session is read.

### 5.4 Engine egress

The application has no legitimate network path. `web/prism/test/isolation.mjs` (`scripts/rings.sh`) checks the first two rows in Chromium, Firefox, and WebKit; full per-engine egress recording (including native WebViews and peer-connection probes) belongs to `tests/trusted-path-proof` *(Not built yet)*:

| Channel | Chromium, WebView2, Android WebView | Firefox | WebKit, `WKWebView`, WebKitGTK |
|---|---|---|---|
| `fetch`, XHR, WebSocket, foreign script, image, frame, form | Blocked | Blocked | Blocked |
| A connection, or a name looked up, asked for early (`<link rel="preconnect">`, `dns-prefetch`) | Not blocked by policy in a browser; blocked in WebView2 (§5.3) | None made | Not blocked by policy in a browser; blocked in the native WebViews (§5.3) |
| Popup, top navigation, cookies, storage | Blocked | Blocked | Blocked |
| Peer connection packets | Recorded per engine; in WebView2 no page has a name for one (§5.3) | Not blocked by policy | Not blocked by policy in a browser; off in both native WebViews (§5.3) |

**Stated limit:** where an engine exempts peer connections, or what is asked for early, from policy, a compromised application package can send out what its session reads. The second carries no request: what goes out is the address, a name of up to 253 characters that is looked up and connected to, as often as the page likes. The build refuses a bundle that names a network API, which is defense in depth, not a boundary. The native host turns peer connections off in WebKit, and in WebView2 takes their name from every document. A malicious canvas payload gains nothing here, because it never executes.

### 5.5 Rules

1. A host never parses a canvas document or decodes an asset, and links no application dependency.
2. The application never holds a credential and never calls a `kernel_only` name.
3. The system document never renders anything but stored card records and the host's own pages.
4. A return link is never evidence. Completion is decided by the account's log, or by the home under the asking session.
5. Nothing is sent to a home whose catalog digest differs.
6. One realm serves one home. Nothing of a realm outlasts it except the draft and the name of the page its person was on, which its host returns to that same home in its first message.
7. A listed key signs nobody in. Connecting takes a completed attempt and the person's confirmation of the account.
8. Widening a capability file, the declared command list, the `kernel_only` or `door: http` lists, the glTF extension list, the build inventory, or the application's npm list is a stated decision recorded in [SECURITY.md](../SECURITY.md) first.

## 6. Testing and speed budget

### 6.1 Levels

| Level | Scope | Command | Budget |
|---|---|---|---|
| Host rules | Frame codec, lanes, credit, cursor resume; catalog agreement and its ordering; both generated lists; the presentation state machine with every transition of §4.6, a sign's pending decision consumed once and each way it is cancelled; tokens; grants with and without a covering stream; the lock watch failing closed; request numbers; link parsing; every `Page` and `Submit` with its bounds and refusals; what each form may call, when, and what its call comes to; device proofs, `native_sign_in.json`, `oauth_return.json`, and both sets of pairs in `catalog_digest.json` | `cargo test -p prism-host --lib` | Under 1 s |
| Host crate | Sign-in (done, `known`, none, cancel, expiry, each outcome of a log read, confirmation asked after both successful outcomes, a lost first return, a return that starts the app, a pending key at start, and a signed-out device with a listed key that stays signed out through each of them); homes (every home's cards arriving while another is shown, a switch that ends one realm before the next, a draft returned to its own home alone, a message under an earlier generation); unlock, lock and suspend, reconnect, mismatch, a new activation, revoke, epoch change, a grant's return (existing process, cold start, cancel, wrong session), and asset reads (HTTP only, four outstanding across threads, a wrong hash, a seat lost midway, a cached blob asked from another thread, a stream that ends under a grant) against an in-process stub home and `FakeHolder` | `cargo test -p prism-host` | Under 10 s |
| Kernel rules | The same rules in the browser host, including that nothing is resent before agreement and that a redirect's pending call is recovered only under its session; card and page rendering for both entries (plain Node) | `npm test --prefix web/prism/kernel` | Under 1 s |
| Bridge and port conformance | `host_bridge.json` replayed through both hosts, refusals included; `system_port.json` replayed through the native host | In the runs above | — |
| Application | Stores; the scene reducer against `canvas_scene.json` and `canvas_ops.json` (late pages, a `gone` and its revision, a reused ID, a reading that starts over, `{reread: true}`); forms that stay local until sent, and `seen` as `face`; a `changed` with each `Newer.what`, reconciled from the stream and by reading again; a shared thread's press shown with who and when, and *Ask my Aqua* sending nothing by itself; presence under a new `you`, with a first picture in several items up to `done`; `pick.geometry`; KTX2 by encoding; `Pointing`, a part not at rest, and whole and broken Sculta tags against `canvas_pointing.json`; every rectangle of `canvas_layout.json` drawn as given; preflight and the ledger; culling, level of detail, gesture and context-loss state machines, components; all against a fake bridge and no GPU | `npm test --prefix web/prism/app` | Under 10 s |
| Build | Bundle budgets, the inventory, the network scan, a command registered but not declared | `npm run build --prefix web/prism`; `cargo build --locked --workspace` in `apps/prism` | In the lane |
| Browser proofs | Kernel sign-in and cards, the desktop app's system document over a stand-in host, application and live 2D/3D Canvas, storage isolation, and ring isolation in headless Chrome against the stub home; ring isolation across Chromium, Firefox, and WebKit | `npm run proof --prefix web/prism`; `scripts/rings.sh` | ~1 min (`npm run proof`); under 60 s per engine (`scripts/rings.sh`) |
| Trusted path *(Not built yet)* | §6.2 (native and browser hosts) | `tests/trusted-path-proof/run.sh` *(Not built yet)* | Under 60 s per engine |

### 6.2 Trusted-path and engine proof matrix

Browser ring isolation runs via `scripts/rings.sh` (`web/prism/test/isolation.mjs` against a stub home in Chromium, Firefox, and WebKit) and `npm run proof --prefix web/prism` (Chrome). The native and full-engine proof suites below are *(Not built yet)*:

`tests/trusted-path-proof` *(Not built yet)* plants a hostile application bundle and a hostile canvas payload against a stub home, with a positive control that the real surface settles. It asserts that:

- no command settles, seals, or signs, and a dead or foreign token is dropped;
- nothing draws over, scripts, or sends input to the system surface, and assistive focus cannot enter the application while it is open;
- a press begun before arming, a held key, a repeating key, and a press spanning a transition each settle nothing;
- a card settled elsewhere, withdrawn, or expired closes with its reason, and the next card starts guarded;
- no window, navigation, pointer lock, or element fullscreen opens;
- the emitted content policies equal §5.3, and each §5.4 row matches.

`tests/engine-proof` *(Not built yet)* drives the renderer: a 200,000-triangle `.glb` beside a 500-node board, forced context loss, keyboard and inset changes, and touch gestures.

`tests/prism-app-proof` *(Not built yet)* runs the packaged program: both inventories of §5.2, with a large binary delivery, the bootstrap, and teardown; on every platform, that locking or suspending the device stops every signature and renewal and lets the session lapse, with Windows driven through its session-change notifications; sign-in and a provider grant through the real account pages, each from an existing process, from a cold start, and cancelled; two homes, with their names on every presentation, where a hostile bundle shown one home can reach nothing of the other, and where after a switch the earlier generation's WebView, data store, and web content process are gone (on Android, the process itself); the time a switch takes, recorded; an update; and, for storage, that nothing the application wrote is readable after a restart, an account change, or the removal of a home, with what Android leaves on disk between a process death and the next start recorded.

| Engine | Driver | Runs |
|---|---|---|
| Chromium, Firefox, WebKit browsers | Chrome DevTools (Chromium) and Playwright (Firefox, WebKit) via `scripts/rings.sh`; full `tests/trusted-path-proof` *(Not built yet)* | Changes to `web/prism/app/`, `web/prism/kernel/{src,static,test}/` (excluding `kernel/src/gen/`), shared `web/prism/` files, or `scripts/rings.sh` |
| WebKitGTK (X11 and Wayland) *(Not built yet)* | `tauri-driver` over WebKitWebDriver | Every change to `apps/prism/` or `web/prism/` |
| WebView2 *(Not built yet)* | `tauri-driver` over Edge WebDriver | The same |
| `WKWebView`, macOS *(Not built yet)* | XCUITest | The same |
| `WKWebView`, iOS simulator; Android emulator *(Not built yet)* | XCUITest; UI Automator | After merge |
| iOS and Android hardware (biometrics, key-store level, real context loss, memory pressure, process death) *(Not built yet)* | By hand, recorded | Before a release |

Full-stack proofs on the real stack: `scripts/stack-smoke.sh --browsers` starts the built `cyfr` container image via Compose and connects Chromium, Firefox, and WebKit to it. In CI (`suites.yml`), `tests/multi-home-smoke` (three browsers via the `tests/browser/` harness; `cyfr-hostd` built from `enterprise/` unless `HOSTED_IMAGE` is set), the `tests/browser/` consent proofs (`tests/identity-proof`, `tests/join-proof`, `tests/pairing-proof`), and the headless consent proofs (`tests/approval-proof`, `tests/share-proof`, `tests/file-offer-proof`) unpack `cyfrd`, `cyfr-teller`, Prism, and seed from `cyfr:ci` (`RELEASE_BOOT_IMAGE`); `tests/handle-proof` runs via `tests/browser/` on the host nightly against Cargo-built release binaries. `tests/shared-thread-proof` and `tests/card-proof` build release binaries from the checkout (`tests/release-boot/release.sh`) into headless test cells, and `tests/slice-proof` builds `cyfrd`, `cyfr-teller`, Locus, and Prism on the host, mounts them into `node:22-slim` containers, and drives them in Chrome (including chat, cards, and a live canvas form). Against a stub home, `scripts/rings.sh` runs `web/prism/test/isolation.mjs` in Chromium (DevTools), Firefox, and WebKit (Playwright).

### 6.3 Acceptance

| Criterion | Passes when |
|---|---|
| Keyboard and screen reader | Every page, card, and canvas node operates by keyboard; a card is announced as a modal dialog labeled by its question; the outline reaches every node. |
| Text | A 10,000-line transcript selects and copies natively; Chinese and Japanese composition loses and duplicates nothing in the composer or a canvas form. |
| Handheld | At 360 px width nothing scrolls sideways; the composer stays above the keyboard. |
| Frame time | On each engine's reference device, orbiting the 200,000-triangle scene holds a median of 50 frames per second with the 95th-percentile frame under 33 ms. |
| Recovery | Reloading or returning from the background restores the same thread, canvas, and pending card; a lost context returns within 2 s without a reload. |
| Offline | A dropped socket shows at once on close and within 10 s on a silent stall, and resumes without a reload. |

### 6.4 Native platform gate

A platform ships the native client only while all five rows hold for it. Each row is measured on the packaged, signed program, never a development build, and a simulator or emulator closes none of them.

**Reference devices** (**Default**): two Linux machines in three configurations—one on integrated graphics (Intel N100 class, 8 GB, Mesa) under X11 and again under Wayland, and one on NVIDIA's proprietary driver under Wayland; macOS on an 8 GB Apple-silicon laptop; Windows on integrated graphics (Iris Xe class, 8 GB); an iPhone with 4 GB and Face ID; an Android 12 phone with 6 GB and a class-3 fingerprint sensor.

**Evidence kept with the release for every row:** the package's digest, the device model, the operating system and engine versions, the renderer string the engine reports, the frame-time trace, the time a switch of home took, and a screen recording of each biometric and return-link step.

| # | Row | Passes when |
|---|---|---|
| 1 | **Linux WebKitGTK, 200,000 triangles** | After 10 s of warm-up, a scripted 60 s orbit holds §6.3's frame-time row in all three Linux configurations, with a hardware renderer reported; first frame within 2 s of the bytes; a pick resolves within 50 ms. |
| 2 | **Handheld context loss, memory, and presence** | On both phones: after 60 s in the background under memory pressure the viewport returns within 2 s with no black frame; after 20 forced losses the ledger and the JavaScript heap are within 10 % of their values after the first, and resident memory has grown by no more than 50 MB; a `FreshConfirmation` signs with Face ID on the iPhone and with a fingerprint on the Android phone; a cancelled prompt settles nothing on either; locking either phone stops its signatures; Android reports a hardware-backed key. |
| 3 | **The pick-to-edit loop** | Aqua writes a parametric part; a reagent emits its `.glb`; a person presses a face; Aqua receives the part and surface and changes the parameter; a second seated member sees the new part within 1 s of its commit, measured over 20 runs; removing the first member's seat mid-run stops the write; a pick made before the part was made again resolves as `remade`, never keeping the face. |
| 4 | **Input methods and accessibility** | §6.3's text and keyboard rows hold on all five native engines, and VoiceOver, TalkBack, NVDA, and Orca each complete row 3 without a pointer. |
| 5 | **Trusted path and returns** | `tests/trusted-path-proof` *(Not built yet)* and `tests/prism-app-proof` *(Not built yet)* pass on macOS, Windows, Linux (X11 and Wayland), iOS, and Android, and the trusted-path proof on the three browsers. |

## 7. Test doubles and integration contracts

| Sibling | Builds against |
|---|---|
| Application and renderer | The generated client and a fake `Kernel` transport replaying recorded `ret`, `ev`, `end`, and asset answers; `canvas_scene.json`, `canvas_ops.json`, `canvas_pointing.json`, and `canvas_layout.json` ([canvas.md](canvas.md) §7) |
| Browser host | `/sync` frame vectors, recorded `system.cards` payloads, and a stub home (`web/prism/kernel/test/stub-home.ts`) |
| `prism-host` | The same vectors, an in-process stub home, `FakeHolder` (no key, a pending one, and its own), and `FakePresence` (each `PresenceKind` and `PresenceError`), and a scripted `LockWatch` |
| `prism` shell | `prism-host` with a scripted bridge; a fake system port replaying `system_port.json` |
| `prism-platform` | `prism-host`'s `Holder`, `LockWatch`, and `Presence` traits, proven per platform by §6.2 |
| `web/account/` | `native_sign_in.json` |
| Emissary, Sanctum, Teller | `sync_wire.json` with `catalog` and `release`, `catalog_digest.json`, `oauth_return.json`, the device vectors, card record types, and `system.settle` in `contracts/catalog` |

**Frozen contracts:** the envelopes, `ToHost`, `ToApp`, `Home`, `Saved`, `draft`, the answers, limits, and refusals of §3.1 (`host_bridge.json`); the system port of §3.2 (`system_port.json`); the two capability files of §5.2; the `Holder`, `Presence`, and `LockWatch` traits of §4.9; the eight declared commands and the pinned channel transport; `cyfr-native-sign-in/v1`; the `/oauth` return; and the catalog digest with its place in `ready`.
