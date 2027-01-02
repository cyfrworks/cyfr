# The browser harness

The harness drives homes from the browsers people have. It starts each home as
it is released (`tests/release-boot/release.sh`), gives it a hostname of its own
over HTTPS, and runs a proof's script in Playwright's official image, which has
Chromium, Firefox and WebKit.

| File | What it is |
|---|---|
| `harness.sh` | the shell's side, sourced after `release.sh`: homes on hostnames, the run's certificate authority, signing in, a proof's asks, and the container the browsers are in |
| `lib.mjs` | the browsers' side, which a proof imports as `../browser/lib.mjs`: the proxy, launching a browser, the harness's own pages, asks and redaction |
| `launch.mjs` | how each browser is started, by the proofs here, by Prism's and by the stack's |
| `account.mjs` | the account's pages, driven as a person drives them, and a home's doors |
| `device.mjs` | a device, as a client of a home's device channel |
| `session.mjs` | one sign-in in a browser, for `browser_sign_in` |
| `run.sh` | proves the harness itself ([below](#what-the-harness-proves-of-itself)) |

## Playwright

The image has the browsers and no Playwright. `package-lock.json` pins
`playwright-core`, which is JavaScript alone, with its integrity hash.
`browser_node_modules` installs it once for each lockfile and image, with no
script of a package run, into `_build/browser-node-modules/<hash>`. Nothing else
is fetched while a proof runs.

`playwright_run DIR SCRIPT ARGUMENT...` runs `tests/DIR/SCRIPT` in the image,
which `harness.sh` pins by digest. The container is on the host's network, and
has 1 GB of shared memory: Chromium and Firefox keep theirs in `/dev/shm`, and
Docker's 64 MB is too little for them. The script finds `tests/browser/`,
`tests/lib/`, the account pages (`web/account/`) and the vectors these read
(`contracts/vectors/`) where they are in the checkout, and what it writes to
`/out` is in the proof's output folder.

| Browser | Version in `mcr.microsoft.com/playwright:v1.66.1-noble` |
|---|---|
| Chromium | 161.0.8219.4 |
| Firefox | 162.0.1 |
| WebKit | 27.2 |

`playwright-core` is 1.66.1, the version whose browsers these are, so the two
move together.

## How a browser reaches a home

`browser_home CELL HOST` makes a home that answers at `https://HOST`, on
listener ports picked free (`cell_port`, `cell_proxy_port`). `browser_cell CELL`
makes the one home of a proof that needs no more, `cyfr.test`. Several homes run
at once.

**Hostnames.** A home's name is a `.test` name, and nothing resolves it. Every
browser asks the harness's proxy for it, and the proxy knows where each name
goes, so no name server or `/etc/hosts` is read or changed. `.test` is reserved
for testing (RFC 6761). No browser goes past its proxy for it, and every browser
takes an unknown last label for a public suffix, so `alpha.test` and `beta.test`
are two sites, as two homes on the internet are. Names under `localhost` would
not do: each browser goes past its proxy for them in its own way, and all three
take a page there for a secure one even over plain HTTP, which would prove
nothing of TLS.

**The authority.** Each run makes a certificate authority of its own
(`browser_authority`). It lives a day and can vouch for `.test` names alone. The
container is given its certificate and those of the names, at `/authority`. Its
key stays outside, in the scratch folder, and goes with it. `browser_certificate`
makes a name's certificate, and two functions add names that are no home's:

- `browser_routed NAME HOST PORT`, a service at a port of `127.0.0.1`, such as
  an account service;
- `browser_unsigned HOST CELL stranger|misnamed`, a name every browser is to
  refuse: its certificate is signed by an authority nobody trusts, or is the
  home's own, which names another host.

**Trust.** Each browser takes the authority in its own way:

| Browser | How |
|---|---|
| Chromium | the full build reads a managed policy, `CACertificates`, from `/etc/opt/chrome_for_testing/policies/managed/`. `launchBrowser` launches that build, since the headless shell reads no policy |
| Firefox | Playwright's build reads the policies file `PLAYWRIGHT_FIREFOX_POLICIES_JSON` names, whose `Certificates.Install` has the authority |
| WebKit | it goes by `/etc/ssl/certs/ca-certificates.crt`, which the container has as the authority alone. So WebKit trusts nothing else |

**The front.** `startProxy(readHomes())` answers a browser's tunnel to a name
with that name's certificate, and passes each request and each WebSocket on to
the home's proxy listener, the one that trusts forwarded headers. It says
`X-Forwarded-For`, `-Proto` and `-Host`, as Caddy does. A name it does not know
gets no tunnel, and nothing is answered over plain HTTP. It starts once every
home answers its readiness as its hostname, and otherwise says which does not.

What went through it is there to be read: `proxy.seen` has each request, with
the cookies it carried and those its answer set, and `proxy.refusals` each
handshake a browser broke off.

It answers two pages of the harness's own on every home, under `/__harness/`,
which no home serves: `page`, an empty document under no policy, and `fragment`,
which hands its fragment on.

## Who is asked of accounts

Every home of a run asks one account directory, `https://dir.test`, which is the
stand-in for cyfr.run (`tests/registry-stand-in/`) with this tree's account
pages. Browsers reach it through the proxy, as the routed name `directory`. The
homes read it over TLS themselves and believe the run's authority. Its port is
part of its address, and so of every account's.

The handle proof has the real cyfr.run in its place
([`tests/handle-proof/README.md`](../handle-proof/README.md)).

## How somebody comes to be signed in

No session is made up. A cookie here is always one a home set.

- `browser_sign_in CELL NAME [setup | invite TOKEN]` signs the account `NAME` in
  in Chromium: the home's door, the account's sign page, their passkey, and
  back.
- `server_fixture CELL person NAME` does the same without a browser. It signs
  with the account's key as the sign page would
  (`tests/release-boot/fixture.mjs`).

Both come in by the account alone, and a home that does not let it in so refuses.
A proof says when somebody comes by the setup link (`setup`, or the fixture's
`sets-up`) or by an administrator's invitation (`invite`, or `joins`). The
`token` in the answer is the session's cookie, and `signedIn` (`lib.mjs`) gives
it to a browser of any engine.

What a home starts with is written before it is opened, by `cyfr-fixture`
(`cell_seed CELL JSON`), which signs nobody in. A home nobody was put in has a
setup link instead, in `CELL/setup` until it is used. Every home of a run is made
and seeded before the first is opened.

Once a home is open, a proof goes by its public addresses alone.
`tests/lib/home.mjs` is a person's client for that: calls, changes they sign for,
and the home's one socket, whose streams a proof awaits by what they say and not
by time.

## What a proof is offered

`lib.mjs`, beside what is above:

| Export | What it is |
|---|---|
| `readHomes()` | the run's homes, unsigned names and routed names |
| `homeOf(homes, host)`, `routedNamed(routed, name)` | one of them, or a failure that names it |
| `askHome(home, path)` | a GET of the home itself, as the front would pass it on |
| `launchBrowser(name, proxy)` | a browser that goes through the proxy. `BROWSERS` are the three names |
| `virtualAuthenticator(page)` | an authenticator that has passkeys and verifies its user. Playwright has one in Chromium alone, so whatever needs a passkey runs there |
| `secureContext(page)` | whether the page is a secure context, and whether its `crypto.subtle` digests |
| `roundTripFragment(page, proxy, from, to)` | 16 KiB carried in a fragment from one home to another and back, as a sign-in's request and answer travel: whether it arrived whole, and whether any request had it |
| `framedRequest(page, proxy, parent, target, path)` | what a page of one home that frames a path of another is answered |
| `crossedCookies(seen, scripted)` | every request that carried a cookie another host had set |
| `ask(request, { outDir })` | the operator's part of a step, asked of `run.sh`: `ask-N.json`, answered `answer-N.json` (`answer_asks` and `proof_await` in `harness.sh`) |
| `redact(text, secrets)` | the one redaction of every proof |

`account.mjs`, which is Chromium's alone:

| Export | What it does |
|---|---|
| `passkeys()` | one person's passkeys, which each page a ceremony runs in is given. Given those of another, it is a browser they were synced to |
| `createAccount`, or `beginAccount` and `finishAccount` | makes an account at `/account/new` and reads the recovery code it shows. In two halves, nothing is sent before the second |
| `usePasskey`, `refusedPasskey`, `continueToCyfr` | signs what the sign page asks; is refused there and looks at the ways on; signs a home's request with a new account |
| `recoveryPage`, `devicesPage`, `addDevice` | changes an account's keys, each step done once the account's log has it. `addDevice` is the app too: it writes what the page has signed |
| `readLog` | an account's log, as any reader reads it |
| `signIn`, `setUp`, `join` | comes in at a home by one of its doors, `/auth/*` |
| `confirmHere` | a change its person signs for in the tab they asked in |
| `letsInHere` | a device let in by its person, on the page its app opens |
| `whileUnreachable`, `closeAccount` | the account service's operator's part, which `browser_account_service` does: it answers nobody, or closes an account for good |

A home is asked at its doors from an empty page of its own origin. So no step
here is one of the screen the home serves, and none proves anything of that.
The publish proof alone goes on from there to the screens a home serves
([`tests/publish-proof/README.md`](../publish-proof/README.md)).

`device.mjs` makes its key in the proof's own process, and speaks
`/device/websocket` frame by frame. A device that is not let in waits
(`greetDevice`) until its person signs there that it is (`letsIn`) or refuses it
where they are signed in (`refuseDevice`), and one that is let in signs a card it
reads by its reference (`confirmCard`). Its log has every frame's type and each
close with its code, and no argument, signature or token.

**Redaction.** `redact` replaces each secret it is given by `[secret]`, and the
beginning of one where a text was cut short in it. It does the same to what
hides itself, whoever knows of it: a member that names a secret, a bearer's
credential, what is behind the `#` of a link that opens something, a private
link and its code to scan, and cookies. `redact.mjs` is the same for a shell's
pipe, and `../lib/redaction.json` the cases that it and the image suites' own,
which have no Node, are held to.

## What the harness proves of itself

```bash
scripts/heavy-check.sh -- tests/browser/run.sh
```

The `consent` suite of `.github/workflows/suites.yml` runs it, on the image's
programs, with the proofs of accounts and devices.

It starts two homes that ask one directory: `https://cyfr.test`, which nobody
was put in, and `https://other.test`, which `cyfr-fixture` wrote.

- One person sets the first home up by its setup link, somebody they invite
  joins it, and the first person signs in at the second by their account alone.
  Each does so in a browser, on the account's page, with their passkey.
- `home-facts.mjs`, in each of the three browsers: a cookie opens the home that
  set it. Without one, or with another home's, a browser is offered sign-in. No
  script reads the cookie. A browser signed in at both homes at once sends each
  its own and no other.
- `account-facts.mjs`, in Chromium: a change is signed for in the tab that asked
  and is made once; a browser with no passkey of the account's signs for nothing;
  nobody signs in while the account service answers nobody, and they do once it
  does; somebody told to wait at a sign-up reads for how long, and goes on after;
  a recovery code saved during such a wait works once it is over; a key to
  publish with is shown once, is gone from the page a browser put aside and shows
  again, and is ended;
  and nobody signs in by an account that was closed.
- Both homes end with 0, and no log has a session's cookie.

It needs what [a consent proof](../identity-proof/README.md#running-one) needs,
without Go, takes the same variables, and `BROWSER_OUT` in place of `PROOF_OUT`.
It takes about a minute once the release is built. One that fails prints the last
30 lines of each home's log, redacted, and like one that passes leaves nothing it
started. No workflow runs it, so run it by hand after a change here.

What the proxy does when a peer goes away, and the redaction, are tested without
a container or a browser:

```bash
node --test tests/browser/lib-test.mjs
```

## The multi-home smoke

`tests/multi-home-smoke/run.sh` starts two homes, `alpha.test` and `beta.test`,
under one real `cyfr-hostd` (`tests/multi-home-smoke/hosted.sh`), whose router is
all that is between the harness's front and the homes. The homes read their
accounts from the stand-in over plain HTTP, on this machine's loopback. One
person sets both up, so what keeps their two sessions apart is the homes and not
who they are. Each of the three browsers then finds:

| Check | What holds |
|---|---|
| `home` | each home's page is a secure context whose `crypto.subtle` digests, nothing may frame it (`frame-ancestors 'none'`), and it tells the browser once to keep to TLS |
| `unsigned` | `stranger.test` and `misnamed.test`, which the run's authority did not sign for, are refused for their certificates |
| `unknown` | `nobody.test`, which is signed for and is no home's, is misdirected (421), sets no cookie and says nothing of TLS |
| `passkey` | each home lets its person in and knows them by the cookie it then set. What they signed for the other home is refused and sets none |
| `cookies` | a session's cookie is its own host's alone, and no script reads it. Neither it nor a cookie a home's script sets reaches the other home, and one for all of `.test` is not kept. Taken to the other home all the same, a session is refused (401) |
| `framed` | either home, framed from either home's page, is refused (403) and sets no cookie |
| `fragment` | 16 KiB in a fragment go from each home to the other and back whole, in three hops, and no request has them |

Last, with both homes closed, a name that is no home's opens neither, the daemon
ends well, and none of the run's secrets is in its log.

The signature is made in the proof's process with the account's key, as the
account's page would have it made. That is how the check runs in Firefox and
WebKit too.

It writes `multi-home-smoke.json` and `multi-home-smoke.md` into `PROOF_OUT`. It
needs what the harness's own proof needs, and Go, for the daemon.
`MULTI_HOME_SMOKE_FAULT` breaks a run on purpose: with `unsigned` the stranger
signs `beta.test`, and with `silent` the operator holds beta closed before the
browsers start. Either has to fail.

## Run names

A proof names what it makes after its own run: containers, networks, volumes,
images, and folders under `TMPDIR`. It puts `PROOF_RUN_PREFIX` before each name,
and so do the image suites (`tests/imagesuite.py`) and the release boot
(`tests/release-boot/`). The prefix is empty unless it is set.
`scripts/heavy-check.sh` sets it to that of `scripts/lib/run-names.sh`, so
`scripts/janitor.sh` finds what a proof it stopped left, and removes it by name.

## The proofs

| Proof | Where | Homes | Browsers | On GitHub (`suites.yml`) |
|---|---|---|---|---|
| the harness itself | `tests/browser/` | `cyfr.test`, `other.test` | all three, and Chromium for the passkey | |
| identity | [`tests/identity-proof/`](../identity-proof/README.md) | `a.test` | Chromium | `consent` |
| join | [`tests/join-proof/`](../join-proof/README.md) | `h.test` | Chromium | `consent` |
| pairing | [`tests/pairing-proof/`](../pairing-proof/README.md) | `x.test`, `y.test` | Chromium | `consent` |
| handle | [`tests/handle-proof/`](../handle-proof/README.md) | `a.test`, `b.test` | Chromium | none: the host's nightly |
| publish | [`tests/publish-proof/`](../publish-proof/README.md) | `a.test`, `b.test` | Chromium | none: the host's nightly |
| multi-home smoke | `tests/multi-home-smoke/` | `alpha.test`, `beta.test` | all three | `homes` |

The share, file-offer and approval proofs are of the same family, start no
browser, and sign people in by their accounts' own keys.

Two scripts take the image and the library this folder pins, and none of the
harness: `scripts/rings.sh`, which holds Prism's rings apart in the three
browsers, and `scripts/stack-smoke.sh --browsers`, which meets the stack as it is
deployed in each.
