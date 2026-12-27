# The join proof

`run.sh` proves, on the browser harness (`tests/browser/`), that people
join a CYFR someone else runs with their accounts: its operator sets it
up by signing in with their own account, a newcomer redeems the
operator's invitation in the browser by getting their @name at the
account pages, and the CYFR confirms a newcomer's change by their
passkey. Both are on `.test` names behind the harness's TLS front:

| Server | Name | Configured |
|---|---|---|
| the account service | `dir.test` | the cyfr.run stand-in (`tests/registry-stand-in/`, `identity_standin dir.test` in `tests/identity-proof/front.sh`): every account's log, the names beside it and this tree's account pages, reached by the browsers as a routed name |
| H | `h.test` | a `cyfr` release on a SQLite cell of its own (`browser_home`), the CYFR people join; reads accounts at `CYFR_DIRECTORY_URL=https://dir.test` and names at `CYFR_REGISTRY_URL=dir.test`; a `CYFR_SETUP_TOKEN` of the run's own, under which its operator sets it up |

H reaches the account service through the identity proof's front
(`tests/identity-proof/front.sh` and `cells.sh`, on the run's own
loopback address). No
DNS, `/etc/hosts`, trust store or other configuration outside the scratch
directory is read or changed. Everything the run starts (H's server, the
account service and its front, the Playwright container) and the scratch directory,
with the run's authority key and the setup token, is removed when it
ends, whether it succeeds or fails.

## Chromium alone

Every passkey is made and used by Chromium's virtual WebAuthn
authenticator over CDP (`tests/browser/account.mjs`); Firefox and WebKit
offer Playwright none, so the proof runs in Chromium alone. Each person is
a browser context of their own with their own passkeys.

## Steps

`proof.mjs` drives the browsers; `run.sh` answers its asks
for H's part (`ask-N.json`, answered `answer-N.json`), and the ask that
carried the setup token is deleted once read. Each step is one row; the
proof stops at the first row a later one rests on.

| Step | What holds |
|---|---|
| `operator` | `@join-op` is made at `dir.test`'s pages and sets H up through its setup link by signing in with the account (`admission` `setup`) |
| `invited` | the operator makes an invitation on H's People page, in Settings; a newcomer with no account opens the link, which names no code on the page, and taps "Get your @name": the new page, holding H's sign-in request, makes `@join-b`, shows and saves its code, makes its passkey and then signs H's request with it ("Open your CYFR"); H admits the account under the invitation (`admission` `invitation`) and signs them in |
| `spent` | the same link a second time says it can no longer be used |
| `confirm` | the newcomer asks for an API key at H, which waits on a fresh confirmation: "Confirm with a passkey" opens the sign page in a new tab, which names the change ("Make the API key join-proof"); the passkey signs it, the tab returns to H, whose return page confirms the record, the tab closes itself, and the waiting page makes the key |

The refusals of a sign-in or confirmation answer (another browser's
binding, a replay, another audience, no user verification, another
person's confirmation, an expired request) are the Elixir suites' to
prove, not this proof's. An externally operated account service is not
provided: the one here is the disposable stand-in the run starts.

## On V2

With `RELEASE_BOOT_STACK=v2`, `run.sh` is `run-v2.sh`, and H is a home of
`cyfrd`. The account's pages are driven as above, and the home is asked at its
doors, `/auth/*` and `/api/v2/call/*`, as its own page asks: nothing of the
screen is pressed, and none of the home's rows is read. There is no API key to
ask for. The change that is confirmed is a token for a chat app,
`channel.create`, which its person signs for each time.

| Step | What holds |
|---|---|
| `operator` | the operator makes an account, sets H up by its setup link and administers it |
| `invited` | a newcomer with no account opens the home's own request at `/account/new`, makes their account there and is let in under the invitation; the home names two people, one of them its administrator |
| `spent` | the invitation is listed no more; another account that brings it is refused, `not_admitted`, and is let in by one of its own |
| `confirm` | a browser that holds no passkey of theirs signs for nothing, and nothing is made; the newcomer's does, in the tab that asked, and the token is made once |
