# The pairing proof

`run.sh` proves what a person's device may do at their homes. One account sets
up two homes. Each home lets a device in by what a passkey signed for that home
and for no other, and remembers it by itself: the account never knows of it. The
device signs for a change its person asked for and renews its certificate. It is
out at both homes once the passkey that let it in is gone from the account, or
everything of that is replaced, and comes back by another of theirs, with nobody's
help. A home that was put back from a backup asks for the passkey once.

It is one of the consent proofs, and
[`tests/identity-proof/README.md`](../identity-proof/README.md#what-the-consent-proofs-have-in-common)
says what they have in common: how a home is asked, how to run one and what a
run leaves.

## What runs

| Part | Name | What it is |
|---|---|---|
| X and Y | `https://x.test`, `https://y.test` | two homes, each `cyfrd` and `cyfr-teller` as they are released. Nobody was put in either. Each reads the account every 15 seconds (`account_poll_ms`) |
| the account service | `https://dir.test`, at a port of the run's own | the stand-in for cyfr.run (`tests/registry-stand-in/`), serving this tree's account pages |
| the person | | three browsers of Chromium, each with a passkey of theirs |
| the device | | `proof.mjs` itself (`tests/browser/device.mjs`). It makes an Ed25519 key in memory and speaks to each home over `/device/websocket`, frame by frame, through the front the browsers come by |

A device says hello by its key, and not whose it is. Where the home has not let it
in, it waits, and its person signs there that it is let in: the device opens
`/account/sign` with what the home asks it for, and brings the home the passkey's
answer. One that is out comes back by that and by nothing else. A home lists it as
removed (`removed`) until then, or as suspended after a restore (`suspended`).

## Steps

Each step prints one line once it holds. The proof stops at the first that does
not.

| Step | What holds |
|---|---|
| `account` | `@pair-a` is made in one browser, sets up both homes by their setup links, and has a second passkey in another |
| `page` | the device waits at X. The page it opens says which home and which code, and X lets it in by what was signed there. Y knows nothing of that, refuses the same answer and has the device come again (`4408`), and lets it in once its person signs for Y. The account's log is as it was |
| `device_confirm` | a chat app's token, asked for in the browser at X, waits for a signature. The device reads the card by its reference and signs it, and the token is made once. Another key's signature is refused, and Y shows the same device nothing of X's card (`not_found`) |
| `renewal` | the device's certificate is renewed on its open channel: for the same client, and longer. The channel goes on |
| `remove_passkey` | the passkey that let it in is removed at the account's page, with the other. Both homes close the device's channel (`4403`) and list it as removed. The browser's sessions, which the other passkey opened, go on |
| `back` | the device waits at X and is let back in by the other passkey, on a page that says that it was removed. Y lets it in no more than before |
| `replace` | everything of the account is replaced with its recovery code. X closes the channel (`4403`). By the passkey that the account is given next the device is let back in, and goes on through X's next reading |
| `restore` | X is closed, its restore is declared (`cyfrd admin restore-declare`) and it is opened again. The device's certificate is refused. Its person signs in again, and X lists the device as suspended. It says hello and waits, and is let in once they sign for it. The account's log is as it was |

A home has 20 seconds to close a channel: one poll, and 5 seconds for a reading
on a machine that has other work.

## Running it

```bash
scripts/heavy-check.sh -- tests/pairing-proof/run.sh
```

## What it cannot prove

- **A real device.** The key is made in the proof's own process, and no screen,
  no `cyfr` and no app takes part.
- **A device that its person removes,** or another person's passkey on it. That is
  the `devices` case of `tests/release-boot/boot.sh`, and by a home's private link
  `tests/link-proof`.
- **Two requests that race at one home.** Nothing outside a home can time them
  against each other. `crates/sanctum/tests/home/letting.rs` does, for what
  changes while an account is read.
- **The real account service.** The stand-in checks no signature. The handle
  proof (`tests/handle-proof/`) runs cyfr.run itself.
- **Firefox and WebKit.** Playwright has an authenticator to give a passkey to
  in Chromium alone.
