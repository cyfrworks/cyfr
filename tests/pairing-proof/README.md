# The pairing proof

`run.sh` proves, on the browser harness (`tests/browser/`), that a
person's devices join their account and every CYFR that admits them: a
device is added to the account at the account pages with a passkey; each CYFR admits
it by its hello alone; a device confirms a change its person asked for
in the browser and renews its certificate on its open channel; a key removed from the account ends its device's channel
at every CYFR within the bound; a key removed and added again is
retired and admitted afresh; and a declared restore suspends a CYFR's
own bindings and no key of the account, a device coming back by its
hello. Each is on a `.test` name behind the harness's TLS front:

| Server | Name | Configured |
|---|---|---|
| the account service | `dir.test` | the cyfr.run stand-in (`tests/registry-stand-in/`, `identity_standin dir.test` in `tests/identity-proof/front.sh`): every account's log, the names beside it and this tree's account pages, reached by the browsers as a routed name |
| X, Y | `x.test`, `y.test` | `cyfr` releases on SQLite cells of their own (`browser_home`), CYFRs the person sets up in the browser; read accounts at `CYFR_DIRECTORY_URL=https://dir.test` and names at `CYFR_REGISTRY_URL=dir.test`; a `CYFR_SETUP_TOKEN` of the run's own each; `CYFR_IDENTITY_FRESHNESS_SECONDS` short (20, `PAIRING_PROOF_FRESHNESS`) |

The CYFRs reach the account service through the identity proof's front
(`tests/identity-proof/front.sh` and `cells.sh`, on the run's own
loopback address). No
DNS, `/etc/hosts`, trust store or other configuration outside the scratch
directory is read or changed. Everything the run starts (the cells'
servers, the account service and its front, the Playwright container) and the scratch directory,
with the run's authority key and the setup tokens, is removed when it
ends, whether it succeeds or fails.

## The browser and the devices

The person's passkey is made and used by Chromium's virtual WebAuthn
authenticator over CDP (`tests/browser/account.mjs`); Firefox and WebKit
offer Playwright none, so the proof runs in Chromium alone. The devices
whose channel a step proves are test devices (`tests/browser/device.mjs`),
clients of the CYFRs' device channel `proof.mjs` drives frame by frame,
their keys made in that process: every frame either way is logged by
type, and each close with its code; no argument, signature or token is
kept.

## Steps

`run.sh` answers the proof's asks for the CYFRs' part (`ask-N.json`,
answered `answer-N.json`); the asks that carried a setup token are deleted
once read. Each step is one row; the proof stops at the first row a later
one rests on.

| Step | What holds |
|---|---|
| `account` | `@pair-a` is made at `dir.test`'s pages and sets up X and Y by signing in with it through each one's setup link |
| `page` | a test device's key is added at `/account/add` with the passkey, the page showing the device's short code; the device's hello, with no capability, admits it at X and at Y, each answering its sign-in request against the log and standing its channel, and each holds it as an active paired client by its kid |
| `device_confirm` | an API key the browser asks for at X waits on a fresh confirmation; the first test device reads it over its channel (`confirmation.pending`), asks X's `confirm` request for it (`confirmation.request`), signs the request's digest with its key and answers it (`confirmation.confirm`), and the waiting page makes the key |
| `renewal` | the first test device, on its open channel at X, sends `renew`, signs X's `renew` challenge and takes the certificate X answers: for the same client, living longer than the one it replaced; the channel's `standing` names the replacement's expiry, and the device's next intent is answered under it |
| `remove_key` | the test device's key removed at the devices page: X and Y each close its channel `4403` within their freshness bound (plus six seconds for the device's two-second asks), and neither holds it standing |
| `readd` | added again at the page, the device's hello admits it at X as a new client; then, while it waits, its key is removed and added again, both entries landing between two of X's refreshes: X retires it all the same (`4403`), although the account lists it, and its next hello admits it once more as another client |
| `restore` | x.test stopped, its restore declared as `cyfr restore` declares one (`bin/cyfr eval` of `tests/fixtures/restore_barrier.json`'s `declare_expr`, which answers a `rst_` id) and started again: the device's certificate, presented on a connection of its own, is refused, the browser's next page at x.test lands on the sign-in page, and x.test holds no client of the person standing, while the account's log is as it was; the device's hello admits it again as a new client, and the passkey signs in afresh |

The device's closes are observed by an intent every two seconds, which is
what makes a CYFR read the account's log again past its bound, so each
includes up to one ask past the moment the CYFR retired the device.

A certificate racing a refresh is refused by the issuance fence
(`Sanctum.IdentityFreshness`, `Arca.DirectoryHeads`): a write naming a
head that is no longer the cached one. Two requests at one CYFR cannot be
timed against each other from outside it, so that race is the Elixir
suites' to prove, not this proof's.

## On V2

With `RELEASE_BOOT_STACK=v2`, `run.sh` is `run-v2.sh`, and X and Y are homes of
`cyfrd` that read the account every 15 seconds (`account_poll_ms`). The device
speaks to `/device/websocket` as above (`tests/browser/device.mjs`), and its
person answers for it in the session their browser has. Nothing of the screen is
pressed, and none of a home's rows is read.

A home lets no device in by the account alone. One whose key the account lists
says hello and waits for its person to let it in there (`pairing.settle`). One
that was removed is let in again only once they sign for it
(`pairing.readmit`), whatever the account lists by then.

| Step | What holds |
|---|---|
| `account` | one account sets up both homes |
| `page` | a device the account does not list is refused; once its key is added at `/account/add` it waits at each home, and each lets it in on its person's word there and on no other home's |
| `device_confirm` | a change asked for in the browser is signed for on the device, by the card's reference; another key's signature is refused, and Y knows nothing of X's card |
| `renewal` | the device's certificate is renewed on its open channel, which goes on |
| `remove_key` | the key removed at the devices page, both homes close its channel, `4403`, within one poll and the time a reading takes, and list the device as removed |
| `readmit` | the key added again, the device is refused until its person signs for it, at X alone; Y goes on refusing it |
| `readd` | the key removed and added again between two of X's readings, X closes the device's channel all the same, `4403`, within the bound of `remove_key`, and refuses the device until its person signs for it again; let back in, it goes on through X's next reading |
| `restore` | X closed, its restore declared by `cyfrd admin restore-declare` and opened again: the device's certificate and the browser's session are refused, the account's log and Y are as they were, and the device is let in once its person has signed in and signs for it |
