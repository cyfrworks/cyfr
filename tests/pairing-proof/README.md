# The pairing proof

`run.sh` proves what a person's device may do at their homes. One account sets
up two homes, and a device is added to it. Each home lets the device in by what
its person signed for that home and for no other. It signs for a change they
asked for, renews its certificate, and is out at both homes once its key is gone
from the account, until its person signs for letting it back in. A home that was put
back from a backup lets in no device from before.

It is one of the consent proofs, and
[`tests/identity-proof/README.md`](../identity-proof/README.md#what-the-consent-proofs-have-in-common)
says what they have in common: how a home is asked, how to run one and what a
run leaves.

## What runs

| Part | Name | What it is |
|---|---|---|
| X and Y | `https://x.test`, `https://y.test` | two homes, each `cyfrd` and `cyfr-teller` as they are released. Nobody was put in either. Each reads the account every 15 seconds (`account_poll_ms`) |
| the account service | `https://dir.test`, at a port of the run's own | the stand-in for cyfr.run (`tests/registry-stand-in/`), serving this tree's account pages |
| the person | | a browser context of Chromium with their passkeys |
| the device | | `proof.mjs` itself (`tests/browser/device.mjs`). It makes an Ed25519 key in memory and speaks to each home over `/device/websocket`, frame by frame, through the front the browsers come by |

A home lets no device in by the account alone. One whose key the account lists
says hello and waits, and its person signs there that it is let in: the device
opens `/account/sign` with what the home asks it for, and brings the home the
passkey's answer. One that is out is let in again by that and by nothing else,
whatever the account lists by then. A home lists one whose own key was taken off
the account as removed (`removed`), and as one that may ask to come back
(`key_gone`) from when it reads that the key is listed again.

## Steps

Each step prints one line once it holds. The proof stops at the first that does
not.

| Step | What holds |
|---|---|
| `account` | `@pair-a` is made, and sets up both homes by their setup links |
| `page` | a device the account does not list is refused (`4401`). Its person's passkey signs for its key at `/account/device`, which hands that to its app and writes nothing itself; the device puts the signed entry on the account, and then waits at each home. The page it opens says which home and which code, and X lets it in by what was signed there. Y knows nothing of that until its person signs for Y |
| `device_confirm` | a chat app's token, asked for in the browser at X, waits for a signature. The device reads the card by its reference and signs it, and the token is made once. Another key's signature is refused, and Y shows the same device nothing of X's card (`not_found`) |
| `renewal` | the device's certificate is renewed on its open channel: for the same client, and longer. The channel goes on |
| `remove_key` | the key is removed at the devices page. Both homes close the device's channel (`4403`) and list it as removed, and X refuses its hello |
| `back` | the key is added again. The device waits at X, which lists it as `key_gone` and asks its person nothing where they are signed in, until they sign for it on the page it opens, which says that it was removed. Y, where nobody says hello, lists it as `key_gone` once it has read the account, and lets it in no more than before |
| `readd` | the key is removed and added again between two of X's readings, while the channel is open. X closes the channel all the same (`4403`) and lists the device as `key_gone`, which waits until its person signs for it again. Let back in, it goes on through X's next reading |
| `restore` | X is closed, its restore is declared (`cyfrd admin restore-declare`) and it is opened again. The device's certificate and the browser's session are refused. The account's log is as it was. Its person signs in again, and X lists the device as suspended, where Y lists it as `key_gone` still. It says hello and waits, and is let in once they sign for it |

A home has 20 seconds to close a channel: one poll, and 5 seconds for a reading
on a machine that has other work.

## Running it

```bash
scripts/heavy-check.sh -- tests/pairing-proof/run.sh
```

## What it cannot prove

- **A real device.** The key is made in the proof's own process, and no screen,
  no `cyfr` and no app takes part.
- **A device that its person refuses.** That is the `devices` case of
  `tests/release-boot/boot.sh`.
- **Two requests that race at one home.** Nothing outside a home can time them
  against each other. `crates/sanctum/tests/home/accounts.rs` does, for the
  readings of an account.
- **The real account service.** The stand-in checks no signature. The handle
  proof (`tests/handle-proof/`) runs cyfr.run itself.
- **Firefox and WebKit.** Playwright has an authenticator to give a passkey to
  in Chromium alone.
