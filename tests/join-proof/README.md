# The join proof

`run.sh` proves that somebody who has no account joins a home by its operator's
invitation, once, and then signs for a change of theirs with their passkey.

It is one of the consent proofs, and
[`tests/identity-proof/README.md`](../identity-proof/README.md#what-the-consent-proofs-have-in-common)
says what they have in common: how a home is asked, how to run one and what a
run leaves.

## What runs

| Part | Name | What it is |
|---|---|---|
| the home | `https://h.test` | `cyfrd` and `cyfr-teller` as they are released. Nobody was put in it: its operator has a setup link |
| the account service | `https://dir.test`, at a port of the run's own | the stand-in for cyfr.run (`tests/registry-stand-in/`), serving this tree's account pages |
| three people | | the operator, the newcomer and a stranger, each a browser context of Chromium with their own passkeys |

`proof.mjs` drives the account's pages as a person does
(`tests/browser/account.mjs`), and asks the home as its own page asks.

## Steps

Each step prints one line once it holds. The proof stops at the first that does
not.

| Step | What holds |
|---|---|
| `operator` | the operator makes the account `@join-op`, sets the home up by its setup link and is the one person it names, its administrator |
| `invited` | the operator makes an invitation. A newcomer with no account opens the home's own request at `/account/sign`, presses "Get your @name", makes `@join-b` there, and presses "Open https://h.test", which signs that request with the new passkey. With the invitation's code the home lets them in: a live athanor, no administrator, one session at `https://h.test`. The home then names two people, one of them its administrator |
| `spent` | the invitation is listed no more. Another account that brings it is refused (`not_admitted`), and is let in by an invitation of its own |
| `confirm` | the newcomer asks for a token for a chat app (`channel.create`), which its person signs for each time. A browser with no passkey of theirs signs for nothing, and nothing is made. Theirs does, in the tab that asked, and the token is made once |

## Running it

```bash
scripts/heavy-check.sh -- tests/join-proof/run.sh
```

## What it cannot prove

- **That a forged, late or repeated answer to a sign-in is refused.** That is
  `crates/sanctum/tests/home.rs`,
  `a_sign_in_is_believed_only_as_asked_as_signed_and_once`.
- **Anything of the home's own screen.** The page a browser comes back to is an
  empty one of the home's origin, and the proof posts the answer from there. No
  invitation is opened as a link, and nothing is pressed at the home.
- **The real account service.** The stand-in checks no signature. The handle
  proof (`tests/handle-proof/`) runs cyfr.run itself.
- **Firefox and WebKit.** Playwright has an authenticator to give a passkey to
  in Chromium alone.
