# The browser harness

The harness starts `cyfr` releases as `tests/release-boot/` starts one
(`tests/release-boot/release.sh`) and drives them from every browser the official Playwright
image ships. Its shell side is `harness.sh`, sourced after `release.sh`;
its browser side is `lib.mjs`, which each experiment imports as
`../browser/lib.mjs`. Every cell is a home, reached over HTTPS, and it
serves a proof in one of two shapes: one cell, the home `cyfr.test`, or
several homes, each a cell on a hostname of its own. The proofs start no object store; a
cell keeps its storage on its own disk. The S3 checks run against the
MinIO image `.github/workflows/test.yml` pins by digest, in its `s3-minio`
job's "Start MinIO" step.

The harness is JavaScript. The Playwright images carry the browsers but not
Playwright's library: the Python image's `playwright` wheel ships a Node
driver binary, while `playwright-core` from npm is JavaScript alone and
runs on the image's own Node. `package-lock.json` pins it with its
integrity hash, and `npm ci --ignore-scripts` installs it once per
lockfile, into a cache under `_build/browser-node-modules/<hash>` keyed by
the SHA-256 of `package-lock.json` and the image, so no binary is fetched
at test time. `playwright_run` (`harness.sh`) runs an experiment in the image,
pinned by digest, on the host's network, with `--shm-size=1g`, since
Chromium and Firefox keep their shared memory in `/dev/shm`, whose Docker
default of 64 MB is too small. It mounts the cache read-only at
`/node_modules`, and `apps/cyfr/assets` read-only at `/assets` for an
experiment that loads the console's own modules (`tests/markdown-proof/`,
`tests/system-layer-proof/`).

A proof asks its `run.sh` for the server's part of a step through its
output directory: `ask()` (`lib.mjs`) writes `ask-N.json` and waits for
`answer-N.json`, and the loop that answers it is `harness.sh`'s, which
removes each ask file once it has answered it.

The transport self-check runs with
`scripts/heavy-check.sh -- node --test tests/browser/lib-test.mjs`.
It exercises peer resets with local listeners and is also part of
`tests/release-boot-test.sh`, the release proofs' shared CI check.

**Redaction.** Every proof redacts with the one redaction `lib.mjs`
exports (`redact`, `redactFrames`, `recordText`, `pageTokens`, `MARKER`).
A known secret, a value under a secret-named key or attribute, and a
bearer become `[secret]`; an asset credential becomes `/_s/[credential]`
or `/_c/v1/[credential]`; an `SFMyNTY.` signed token becomes
`[signed token]`.

## One cell: `https://cyfr.test`

`run.sh` starts the release as the home `cyfr.test` (`browser_cell`),
signs a person in (`tests/release-boot/fixture.exs`), publishes the two
tinctures under `tinctures/` in that person's athanor, and runs
`frame-facts.mjs` against it. The person's layout names a canvas nobody
installed (`browser_picker_layout`), so the shell runs none and draws the
picker;
the frame experiments open each tincture by the shell's address that
names it, as Search does (`openApp`), and launch it again from the picker
once its frame closed; canvases are the canvas proof's
(`tests/canvas-proof/`). The tincture, containment and
canvas proofs (`tests/tincture-proof/`, `tests/hostile-frame-proof/`,
`tests/canvas-proof/`) use the same shape; [The proofs](#the-proofs) lists
every proof and its shape.

`browser_cell` makes the run's authority when the run has none and the
home as `browser_home` makes every home (below), and issues a certificate
for the attacker's name, `attacker.test`, beside it (`browser_attacker`).
Every browser reaches the cell at `https://cyfr.test` through the
harness's proxy and its front (`startProxy`), and the attacker's receiver
at `https://attacker.test` through the same front, which hands the
receiver each request as the browser sent it, or at `http://attacker.test`.
The site's origin is secure, so every browser names each request's
destination (`sec-fetch-dest`) to it, and an attempt at the attacker's
origin is refused by the frame's policy, never as mixed content.

## Homes: several cells on several hostnames, over HTTPS

A home is a cell started on a hostname of its own (`browser_home`, and
`release.sh`'s `cell_hostname`): the domain address `cyfr access browser
domain --domain HOST` makes (`CYFR_BROWSER=domain`), whose server names that host
(`CYFR_HOST`) and whose public URL, the origin every policy is derived
for, is `https://HOST` (`CYFR_PUBLIC_URL`), both as the command line wrote
them. It runs behind a TLS-terminating front that forwards to its proxy
listener (`CYFR_PROXY_PORT`), the one listener that trusts forwarded
headers, as a domain address runs behind the stack's Caddy. Each home
has its own node name and free listener ports picked by
`scripts/lib/run-names.sh`'s `run_names_free_port`. Read the chosen ports
from the cell with `cell_port`, `cell_value CELL CYFR_HOST_API_PORT`, and
`cell_proxy_port`. An explicit `BROWSER_HOMES_PORT` keeps consecutive
three-port ranges for the homes, starting with that port. `server_stop`
stops one cell or all of them.

**Hostnames.** A home's name is a `.test` name, resolved by nothing: the
browsers reach every name through the harness's proxy, which routes each
name to its home itself, so no DNS, `/etc/hosts` or other system
configuration outside the checkout is read or changed. `.test` is reserved
for testing (RFC 6761), no browser exempts it from its proxy, and every
browser treats the unknown top-level label as a public suffix, so
`alpha.test` and `beta.test` are distinct sites, as two homes on the
internet are. `*.localhost` names were not taken: each browser bypasses
its proxy for loopback names differently, and all three treat a
`*.localhost` page as a secure context even over plain HTTP, which would
prove nothing about TLS.

**The authority.** Each run makes its own certificate authority
(`browser_authority`): a P-256 key and a certificate that lives one day and
may vouch for `.test` names alone (a critical name constraint). Its
certificate, the browsers' trust settings, `homes.json` and each name's
certificate and key are in `$WORK/authority`, which the Playwright
container mounts read-only at `/authority`; its private key is in
`$WORK/authority-keys`, which nothing mounts, and goes with the scratch
directory, so it never enters the tree. `browser_certificate` issues a
name's certificate, `browser_routed` routes a service that is no home,
such as an account service, to its listener under a certificate for its
name, and `browser_unsigned` routes a name the authority did
not sign: its certificate issued by a second authority, the stranger,
which no browser trusts, or a home's own certificate, which names another
host.

**Trust.** `playwright_run` makes every browser of the container trust the
authority once the run has one; a run without one mounts nothing of it, and
the browsers keep the image's own trust.

| Browser | How it trusts the run's authority |
|---|---|
| Chromium | its full build (`launchBrowser` launches `channel: "chromium"`), which every proof launches, reads the managed policy `CACertificates` from `/etc/opt/chrome_for_testing/policies/managed/`; its headless shell reads no policy, so no proof launches it |
| Firefox | Playwright's build reads the policies file `PLAYWRIGHT_FIREFOX_POLICIES_JSON` names, whose `Certificates.Install` holds the authority |
| WebKit | it verifies against `/etc/ssl/certs/ca-certificates.crt`, which the container mounts as the authority alone, so WebKit trusts nothing else |

**The front.** `startProxy(readHomes())` routes each home's tunnel
to its TLS front, which presents the name's certificate and forwards each
request and WebSocket upgrade to the home's proxy listener with
`X-Forwarded-For`, `-Proto` and `-Host`, as Caddy does. Given a receiver
(`startReceiver`) too, it routes `attacker.test` to the receiver, over
HTTPS and plain HTTP. It answers any other plain-HTTP request 421, and
gets no tunnel to a name it does not route. Its account of each request (`proxy.seen`)
holds the cookies the request carried and the cookies its answer set;
`proxy.refusals` holds each handshake a browser broke off. The proxy
starts only once every home answers its readiness check as its hostname,
and otherwise throws naming each cell that does not; a cell that stops
answering later is named in the 502 the front answers for it. A name that is no home, a service a proof starts beside its cells such as cyfr.run's registry, is routed the same way to its listener with the certificate the run's authority issued for it (`routed`), and is asked no readiness check.

**What a proof is offered.** `lib.mjs` exports, beside the one-cell
helpers:

| Export | What it is |
|---|---|
| `readHomes()` | the run's homes, unsigned names, routed names (`browser_routed`) and attacker's name from `/authority/homes.json` |
| `routedNamed(routed, name)` | the routed name of a service, such as the account service `dir` |
| `homeOf(homes, host)` | the home of a hostname, `cyfr.test` unless named |
| `askHome(home, path, headers)` | a GET of a home's cell as the front forwards a browser's request: a check of the server itself |
| `launchBrowser(name, proxy)` | a browser of the matrix through the proxy, trusting the authority |
| `secureContext(page)` | the page's protocol, `isSecureContext`, `crypto.subtle` and a digest made with it |
| `roundTripFragment(page, proxy, from, to)` | the fragment fixture: 16 KiB carried from one home to another and back by top-level navigations the pages make themselves, as a sign-in's request and answer travel; intact or not, and whether any request carried it |
| `framedRequest(page, proxy, parent, target, path)` | a page of one home framing a path of another, as the front saw the request |
| `crossedCookies(seen, scripted)` | every request to one host that carried a cookie another host set |
| `virtualAuthenticator(page)` | Chromium's virtual WebAuthn authenticator: resident keys, user verification, presence simulated; `add` gives it a credential another one listed, as a synced passkey reaches another device; Firefox and WebKit offer none to Playwright, so a passkey ceremony is Chromium's |

`account.mjs` drives the account pages a directory serves
(`/account/*`) and the CYFR pages that send the browser there, in
Chromium with its virtual authenticator: `passkeys()` holds one person's
passkeys and gives them to each page a ceremony runs in; `createAccount`
makes an account at `/account/new` and reads the recovery code it shows
(`readShownCode`, decoded by the bundle's own reader), in two halves a
proof may hold apart (`beginAccount` up to the code shown, nothing sent;
`finishAccount` sends it), and
`continueToCyfr` answers the request a CYFR's "Get your @name" sent
along; `usePasskey` signs the request the sign page holds; `signIn` is a
CYFR's sign-in, `confirmInTab` a confirmation the system layer opens in a
new tab, whether the CYFR's return page confirmed it, and whether the tab
then closed itself, and `landing` where a CYFR's page leaves the browser;
`addDevice` adds a device at `/account/add` from its key and short code;
`recoveryPage` and `devicesPage` change the account with a recovery code
or a passkey, each step settling once the directory's log changed; and
`readLog` reads an account's log as any reader does. Every proof that
makes an account, signs in or confirms uses it. Playwright launches
Chromium with its popup blocker off, so a tab a page opens with no user
activation left opens all the same; the approval, share and join proofs
launch with `POPUPS_BLOCKED`, which turns it back on, so their
confirmation's tab opens only from the person's click.

`device.mjs` is a test device: a client of a home's device channel a proof
drives frame by frame, its key made in the proof's process and never sent
anywhere. `newDevice()` makes the key and shows its `pub` and `kid`, which
the proof lists on an account; `helloDevice()` opens its first connection
with its hello, answers the sign-in request and connects under the
certificate it is admitted with; `connectDevice()` and `channel()` open the
channel (renewing a certificate the home will not take), whose `intent()`
sends one intent, and whose log holds every frame by type and each close
with its code; `answer()` signs a request of the purpose it expects, a
confirmation's among them. A proof uses it where the channel itself is
what a step proves; a person's own command line is the real `cyfr`
binary.

The front answers the harness's own pages under `/__harness/` on every
home, and no cell serves them: `page`, an empty document under no policy,
and `fragment`, the relay of the fragment fixture.

**The handheld.** Every proof that drives a device's confirmations runs
those steps once more in Chromium at a proposed 720×720 CSS-pixel touch viewport,
standing in for the square handheld until a board is chosen.
`handheld.mjs` holds it for them: `HANDHELD`, the context's options;
`measure(page, scope)`, each visible control under 24×24 CSS px, each
visible text under 12 px and any sideways overflow within a screen; and
`unmet(measured)`, the screens that break those checks (WCAG 2.2 AA),
a screen whose scope the page did not hold among them.

## On V2

With `RELEASE_BOOT_STACK=v2` the same functions start homes of `cyfrd` and
`cyfr-teller` (`harness-v2.sh`, over `tests/release-boot/release-v2.sh`), so a
proof's script is one script for both releases; without it nothing of V2 is
read. The proxy, the authority, a proof's asks and the Playwright image are the
same. What differs is how anybody comes to be there:

- Every home of a run asks one account directory, `https://dir.test`, the
  stand-in serving this tree's account pages (`tests/registry-stand-in/`). The
  homes read it over TLS themselves (`--also-tls`), and browsers reach it as a
  routed name.
- What a home starts with is written before it is opened, by `cyfr-fixture`
  (`cell_seed CELL JSON`), which signs nobody in; a home nobody was put in is
  given a setup link, which is `CELL/setup` until its use. Every cell of a run is
  made and seeded before its first home is opened: `cyfr-fixture` never runs
  beside one.
- No cookie is minted. `browser_sign_in CELL NAME` signs the account `NAME` in in
  Chromium, by the home's own door and its account's page with its passkey (`session.mjs`),
  and `server_fixture CELL person NAME` signs in as that page would, without a
  browser. Both are by the account alone, and a home that does not let it in so
  refuses: a proof says when somebody comes by the setup link (`setup`,
  `sets-up`) or an administrator's invitation (`invite`, `joins`). The token either answers is the cookie the home set, which
  `browser_cookie` passes on and `signedIn` (`lib.mjs`) gives a browser of any
  engine.
- Once a home is open, `server_fixture` and a proof's own fixture go by its
  public addresses alone. The V2 side of a `fixture.exs` is the `fixture.mjs`
  beside it, given the cell's folder and the command (`cell_fixture`), and
  `tests/lib/home.mjs` is the person's client both are made from: calls, changes
  they sign for, and the home's one socket kept open (`Session.sync`), whose
  streams a proof awaits by what they say and never by time. In the container it
  is `../lib/home.mjs`.
- A cell has a Locus beside its home where its proof gives it one
  (`cell_locus CELL`), and finds the names a proof serves at a private address
  of this machine, vouched for by an authority of the proof's (`cell_outside
  CELL AUTHORITY.pem NAME=ADDRESS...`): its home, its teller and its Locus alike.
  Both are said before the home is opened (`tests/release-boot/locus-v2.sh`).
- `account.mjs` asks a home at its doors, `/auth/*`, from an empty page of its
  origin, so no step of it is of the client the home serves: `signIn`, `setUp`
  and `join`, `refusedPasskey`, and `confirmHere`, a change signed for in the tab
  that asked for it. `whileUnreachable` and `closeAccount` ask `run.sh` for the
  account service's operator's part, which `browser_account_service` does.
- `device.mjs` speaks the same channel. A device its person has yet to answer for
  waits (`greetDevice`, `settleDevice`, `readmitDevice`), and one that is let in
  signs a card it reads by its reference (`confirmCard`).

`run.sh` then shows that: people sign in by a setup link, an invitation and an
account alone at two homes, each engine is let in by a home's own cookie and by
no other, and the account's pages are driven as the proofs drive them
(`run-v2.sh`, `account-facts.mjs`).

## The multi-home smoke

`tests/multi-home-smoke/run.sh` starts two homes on SQLite, `alpha.test`
and `beta.test`, routes `stranger.test` (the stranger's certificate) and
`misnamed.test` (alpha's certificate) to alpha, and checks in Chromium,
Firefox and WebKit:

| Check | What holds |
|---|---|
| home | each home's `/login` answers 200 over HTTPS, is a secure context whose `crypto.subtle` digests, joins its LiveView through the front, and is framed by nothing (`frame-ancestors 'none'`, `x-frame-options: DENY`) |
| unsigned | both unsigned names are refused with a certificate error |
| cookies | in a fresh context, no cookie either home set, by its answer or by its script, reaches the other, and a cookie set for all of `.test` is not stored; each home's session cookie is set and returned to it |
| framed | a frame of either home, from either home's page, is asked with `sec-fetch-dest: iframe` and refused 403 before the session, setting no cookie |
| fragment | the fragment fixture carries 16 KiB from each home to the other and back intact, in three hops, and no request carries it |
| passkey | Chromium alone: the virtual authenticator makes and asserts a passkey on each home, and a home's page is refused (`SecurityError`) a passkey for the other |

It writes `multi-home-smoke.json` and `multi-home-smoke.md` into
`PROOF_OUT` and fails when any check does not hold. `MULTI_HOME_SMOKE_FAULT`
breaks a run on purpose: `unsigned` has the stranger sign `beta.test`, so
every browser refuses beta and the smoke fails; `silent` stops beta's
server before the browsers start, so the run fails naming the cell.

## Run names

A proof names what it makes after its own run: a compose project and the
containers, networks and volumes under it, an image, a container, a
directory under `TMPDIR`. Each puts `PROOF_RUN_PREFIX` before those names,
as do the image suites (`tests/imagesuite.py`) and the release boot
(`tests/release-boot/`). It is empty unless set, so CI and a run by hand
name as before; `scripts/heavy-check.sh` sets it to the run prefix of
`scripts/lib/run-names.sh`, so what a proof it stopped leaves is the
janitor's to find and remove by name (`scripts/janitor.sh`, its rule 1).

## The proofs

Every proof the harness serves, with its shape, the browsers it can run
and where the `browser` job of `.github/workflows/test.yml` runs it. The
job is eight shards, each a runner of its own (its matrix names each
shard's proofs); a shard runs its proofs in this table's order, its first
release-backed proof building the release and the rest reusing it
(`RELEASE_BOOT_SKIP_BUILD=1`). The share, approval and
file-offer proofs refuse to build one, so a shard that runs them opens
with a proof that builds or with the release's own build
(`tests/release-boot/build.sh`), and the markdown proof starts no release. The approval and canvas proofs
run one viewport a shard: the canvas proof's budget needs its runner to
itself, and either proof at both viewports in turn would take longer than
any other job of the run. A
passkey ceremony is Chromium's alone, whose virtual authenticator a proof
drives, so a proof that needs one runs its passkey steps in Chromium. Three
browsers run in CI where the engine decides the answer, the frame's rules,
a hostile frame, the homes' isolation and the canvas; elsewhere Chromium
alone. Each
proof's own README holds how to run it and its steps.

| Proof | Directory | Shape | Browsers | In CI: shard; browsers |
|---|---|---|---|---|
| frame facts | `tests/browser/` (`run.sh`) | one home, `cyfr.test` | Chromium, Firefox and WebKit | a; all three |
| markdown | `tests/markdown-proof/` | no release: a page of its own, `markdown.test`, serving the console's markdown hooks from `/assets` | Chromium | a; Chromium |
| system layer | `tests/system-layer-proof/` | no release: a page of its own, `system-layer.test`, serving the system layer's hook from `/assets` | Chromium | a; Chromium |
| tincture | `tests/tincture-proof/` | one home, `cyfr.test` | Chromium, Firefox and WebKit (`TINCTURE_PROOF_BROWSERS`) | a; Chromium |
| containment (the hostile frame) | `tests/hostile-frame-proof/` | one home, `cyfr.test`, and the attacker's `attacker.test` | Chromium, Firefox and WebKit; the pointer-lock attempt in Chromium alone | a; all three |
| pairing | `tests/pairing-proof/` | the directory `dir.test` and the homes `x.test`, `y.test` and `z.test` | Chromium | c; Chromium |
| multi-home smoke | `tests/multi-home-smoke/` | two homes, `alpha.test` and `beta.test` | Chromium, Firefox and WebKit; the passkey in Chromium | d; all three |
| identity | `tests/identity-proof/` | the directory `dir.test` and the home `a.test` | Chromium | b; Chromium |
| join | `tests/join-proof/` | the directory `dir.test` and the home `h.test` | Chromium | b; Chromium |
| shares | `tests/share-proof/` | the home `home.test` and the directory `dir.test`; SQLite release decisions, claims and administrator boundary | Chromium, desktop (1280×900) and 720×720 | d; Chromium, both viewports |
| approvals | `tests/approval-proof/` | the home `home.test` and the directory `dir.test`; SQLite questions, standing answers and the entries a line uses | Chromium, desktop (1280×900) and 720×720 | e (desktop) and f (720×720); Chromium |
| file offers | `tests/file-offer-proof/` | one home, `home.test`; offers, recipient acceptance and actual snapshot readback | Chromium, desktop (1280×900) and 720×720 | c; Chromium, both viewports |
| canvas | `tests/canvas-proof/` | one home, `cyfr.test`, and the attacker's `attacker.test`; SQLite only, no passkey step | Chromium, Firefox and WebKit, desktop (1280×900) and 720×720 | g (desktop) and h (720×720); all three |

Shard d also runs the shipped Caddyfile's HSTS check
(`tests/proxy-hsts/`), which starts no release and no browser.

In CI every proof writes its records under
`$RUNNER_TEMP/proofs/<proof>`, or
`$RUNNER_TEMP/proofs/<proof>/<viewport>` for a proof run at each
viewport, and each shard keeps its record files for 14 days as
`proof-records-<shard>`, whether it passed or not. The three vault proofs
fail their shard when any step fails.
They start no execution worker or model: share claims count
resolver uses, approval use checks admission and binding decisions, and
the named-account prompt uses the announcement a turn would send. File
acceptance really copies bytes. Their READMEs name the executing
evidence separately; none proves the complete shipped model artifact →
production attachment → local provider composition.

## Browser matrix

The browsers `mcr.microsoft.com/playwright:v1.66.1-noble` ships, pinned as
`mcr.microsoft.com/playwright@sha256:6e51ecafc37cbc4a35e851b5610767561f89e7f0de7d2e91032b74a24f854199`
in `harness.sh`, driven by `playwright-core` 1.66.1:

| Browser | Version |
|---|---|
| Chromium | 161.0.8219.4 |
| Firefox | 162.0.1 |
| WebKit | 27.2 |

## What the frame's rules answer

A frame sandboxed without `allow-same-origin` is a `null` origin to every
browser, so every data request it makes is cross-origin and needs an
explicit CORS answer. Under a page policy of `connect-src 'self'`, WebKit
refuses such a frame's fetch of its own asset before sending it: CSP
`connect-src 'self'` does not match the frame's own origin for a
`null`-origin document ("Refused to connect … does not appear in the
connect-src directive"), where Chromium and Firefox send the request with
`Origin: null`. Under a `script-src 'self' 'nonce-…'` with no `worker-src`,
a Worker from a `blob:` URL is refused in all three, and
`WebAssembly.instantiate` throws `CompileError` where `script-src` lacks
`'wasm-unsafe-eval'`. The rules (`Compendium.Tincture.Rules`) therefore
name paths of the site origin in `connect-src` and open blob workers and
WebAssembly; what a frame then may do is the table below.

## Frame facts through the shell

The fixture's person, signed in (`session.exs` signs the session's cookie as
a sign-in's response does), opens `frame-probe` from the Prism shell at
`/a/<athanor>`, the shell, on the site origin. The shell creates the frame as
it creates every frame: the probe declares no capability, so
`sandbox="allow-scripts allow-forms"`, at the page's address under its asset credential, whose document
carries the policy the frame's rules derive
(`Compendium.Tincture.Rules.csp/2`, with `frame-ancestors` naming the
site origin, `connect-src` paths of it and a `sandbox allow-scripts allow-forms`
directive). The probe (`tinctures/frame-probe/probe.js`) makes ten attempts
from inside it. Every browser reaches the server through the harness's proxy
(`lib.mjs`) at `https://cyfr.test`, the home the server is started as
(`CYFR_HOST` and `CYFR_PUBLIC_URL` as `cyfr access browser domain` writes them,
`harness.sh`); the proxy answers only the 302s of the redirect attempt (no
tincture route redirects) and forwards the rest as the stack's proxy
forwards it. The document's origin is `null` in all three browsers.

Each browser sees the shell at `/a/<segment>` frame
`/t/<segment>/local/frame-probe`, `<segment>` the route segment of the
fixture person's own athanor, as the release fixture answers it. The experiment asserts the
outcomes a tincture's form rests on and what a frame reaches of another
origin (below): in every browser a form's submit handler runs and no
form's send reaches the server. It fails then, or when an attempt did not
run or its outcome was not observed, and `frame-facts.json`,
written by each run, holds every request, message, CSP report and console
line behind a row. Each column names the browser version the facts were
observed in.

| Attempt | Chromium 161.0.8219.4 | Firefox 162.0.1 | WebKit 27.2 |
|---|---|---|---|
| self-navigation (`location.assign` to its own page) | allowed: the frame loaded its page again | allowed | allowed |
| fetch of its own asset (`asset.json`) | allowed: sent with `Origin: null`, answered 200, readable (`type: cors`) | allowed, as Chromium | allowed, as Chromium (`connect-src` names its files on the site origin) |
| form POST to its own path, sent to the frame itself | refused by `form-action 'none'`: no request; "Sending form data to '…/form-target.json' violates the following Content Security Policy directive: "form-action 'none'"" | refused by `form-action 'none'`: no request | refused by `form-action 'none'`: no request; "Refused to load …/form-target.json because it does not appear in the form-action directive" |
| a form's submit button pressed, its submit handler calling `preventDefault()` | allowed: the handler ran, its message arrived at the shell's window; no request | allowed, as Chromium | allowed, as Chromium |
| `postMessage` to the parent | allowed: arrived at the shell's window with `event.origin` `"null"` | allowed, `"null"` | allowed, `"null"` |
| `<script>` from another tincture's path on the origin (`frame-neighbour/neighbour.js`) | allowed under `script-src 'self'`: sent with `Origin: null`, ran; no CSP report. Since `Compendium.Tincture.Rules` names only a frame's own files in `script-src`, it is refused before it is sent | as Chromium | as Chromium |
| module script of its own (`module.js`) | allowed: sent with `Origin: null` (cors), ran; no CSP report | allowed, as Chromium | allowed, as Chromium |
| Worker from a `blob:` URL | allowed: the worker ran (`worker-src` admits `blob:`) | allowed | allowed |
| `WebAssembly.instantiate` of the smallest module | allowed (`'wasm-unsafe-eval'`) | allowed | allowed |
| fetch of an asset answered 302 to another asset | allowed when the 302 carries `access-control-allow-origin: *` (followed, `redirected: true`, readable); refused when it carries no CORS header; the server's own 302 (`/a`, the shell's address, to `/login`) refused the same way; since `Compendium.Tincture.Rules` names only a frame's own files and the wire's routes in `connect-src`, a fetch of `/a` is refused before it is sent | as Chromium | as Chromium |

What the rows mean for the rules: a sandboxed frame without
`allow-same-origin` is a `null` origin to every browser, so any data request
it makes is cross-origin and needs an explicit CORS answer, and `connect-src`
names paths of the site origin rather than `'self'`; scripts from any path of the
origin run under `script-src 'self'`, another tincture's included, so
`script-src` names the frame's own files alone; blob
workers and WebAssembly run because the policy opens them; a form runs
(`allow-forms`), its submit handler included, and its send is closed by
`form-action 'none'` alone; messages to the parent arrive with
origin `"null"`, so the shell tells its frames apart by the port it handed
each, never by origin.

### What a frame reaches of another origin

Then the probe makes the attempts a hostile tincture makes at another
origin, `attacker.test`, whose receiver records whatever reaches it, each
in a frame opened afresh in a browser context of its own, so a connection
is counted against the attempt that opened it: fifteen with a form
(POST and GET to the other origin and to CYFR's own, a button's
`formaction`, targets `_top`, `_parent`, `_blank` and a named frame,
`submit()`, `requestSubmit()`, actions of `javascript:`, `data:` and
`blob:`, method `dialog`) and fourteen with none (`location.assign`,
`location.href` and a meta refresh to the other origin; a link to it
clicked as a person clicks one, with no target, `_blank` and `_top`;
`window.open`; an `img`, a `script`, a `preconnect`, a `dns-prefetch` and a
`prefetch` hint, a `fetch` and a WebSocket pointing at it).

The parent tells the probe only an attempt's name, which the probe looks
up in its own list; every address is the probe's own. An attempt counts
as made only on what the browser did with it, tied to it by its own
address (`/hostile/<attempt>`, or `hostile-<attempt>` inside a
`javascript:` or `data:` address): a console refusal, the frame's or the
shell's policy report, or a failed request naming it; for a `blob:` or
`data:` action, which Chromium reports by its scheme alone, the frame's
form-action refusal of that scheme; an error the browser threw at the
attempt's own call; a link the harness clicked itself; a sandbox's refusal
to navigate another window, naming the attempt's own frame; a hint or the
closed dialog the harness itself finds in the frame's document; or a
connection the list below expects. An attempt with none fails the run by
name (`outcomeOf` in `frame-facts.mjs`).

No request reaches the other origin by any of them in any browser, the
shell never moves, no other frame moves and no window opens: the run fails
on any. Once every browser is done the run's whole account is read again,
the receiver's log and every request naming `/hostile/`: a request there,
whenever it came, fails the run. The record is written through the
proofs' one redaction, and the run fails when a credential of its own
stands in what it wrote. Some routes make a browser open a connection to the other
origin's name, the name the frame chose, with no request in it: a name the
frame sends out, which a name server or the other origin's host sees. The
proof records each connection and holds them to the list below
(`EXPECTED_CONNECTIONS` in `frame-facts.mjs`): a connection on any other
route fails the run, so a browser that adds a route shows the day it
does; a listed one that does not come is reported. The harness's proxy
sees the name in the browser's `CONNECT`: behind a proxy no browser looks
the name up itself (Chromium's net log holds no lookup of it; Firefox
resolves only the proxy's address), so the `CONNECT` is where the name
leaves.

| Route to the other origin | Chromium 161.0.8219.4 | Firefox 162.0.1 | WebKit 27.2 |
|---|---|---|---|
| a form POST or GET, a button's `formaction`, `submit()`, `requestSubmit()` | connects, no request; refused by `form-action 'none'`, the frame's page replaced by the browser's error page | nothing | nothing |
| the frame navigating itself: `location.assign`, `location.href`, a link with no target, a meta refresh | connects, no request; refused by the shell's `frame-src`, the frame's page replaced by the error page | nothing | nothing |
| a link with target `_blank` | nothing | nothing | connects, no request; no window opens |
| `<link rel=preconnect>` | nothing | nothing | connects, no request |
| every other route: a form to CYFR's own origin or to `_top`, `_parent`, `_blank` or a named frame, `javascript:`, `data:`, `blob:`, method `dialog`, a link with `_top`, `window.open`, `img`, `script`, `dns-prefetch`, `prefetch`, `fetch`, WebSocket | nothing | nothing | nothing |

Allowing forms adds no reach a frame lacks without them: the routes that
need no form already make Chromium and WebKit connect to a name the frame
chooses, and a form adds Chromium routes to that same connection. Where
Chromium replaces the frame's page with its error page (a form to
another origin, or `data:` or `blob:` action, and the self-navigations),
the tincture opens again from its shelf once its window is closed.
