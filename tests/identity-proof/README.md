# The identity proof

`run.sh` proves that a home follows the accounts of its people. One person
makes an account at an account service, sets a home up with it, and then
changes the account: a second recovery code, a passkey taken away, every key
replaced, and at last the account closed for good. The home hears of each
change by reading the account, though nobody signs in. It also proves what a
home does while the account service answers nobody.

`lib.sh` holds what this proof has in common with the other consent proofs,
and [its section below](#what-the-consent-proofs-have-in-common) says it once
for all of them.

## What runs

| Part | Name | What it is |
|---|---|---|
| the home | `https://a.test` | `cyfrd` and `cyfr-teller` as they are released, each under a user of its own (`tests/release-boot/release.sh`). Nobody was put in it: its operator has a setup link |
| the account service | `https://dir.test`, at a port of the run's own | the stand-in for cyfr.run (`tests/registry-stand-in/`), serving this tree's account pages (`web/account/dist`) |
| the person | | three browser contexts of Chromium, each with passkeys of its own: the laptop, the phone and a new computer |

The home reads an account every 5 seconds (`account_poll_ms`) and believes what
it read for 15 (`account_freshness_ms`). Both are far shorter than what a home
does when nothing is said of them, five minutes and a day, so that each is seen.

`proof.mjs` drives the account's pages as a person does
(`tests/browser/account.mjs`), and asks the home as its own page asks. That a
session ended is heard on a socket the session has open (`/sync`).

## Steps

Each step prints one line once it holds. The proof stops at the first that does
not.

| Step | What holds |
|---|---|
| `account` | `@identity-a` is made at `/account/new`. The account's log has its genesis and the passkey's `add_key`, and one recovery key. The account service answers the name with the account's identifier. The passkey is of `dir.test`, and its user handle is the hash the identifier is. Neither the recovery code nor its secret is in the page's storage, its address or any request the proxy saw |
| `sign_in` | the sign page asks "Sign in to https://a.test", and the setup link and the account set the home up. The home names one person, its administrator, of that account, in one session at `https://a.test`. The link opens nothing a second time (`setup_closed`) |
| `app` | at `/account/app`, which the app opens with a number of its own, the passkey is used once. Its answer over that number, with the account's identifier, goes back by the app's own link, and the account's log is as it was |
| `refused_passkey` | a browser with no passkey of the account's is offered an `@name` and the recovery code, before a passkey is asked for and again once it was refused. The way to each carries the home's own request |
| `second_code` | the recovery page, opened with the first code, adds another (`add_recovery`), which opens the page as the first does |
| `remove_key` | the phone adds a passkey with the second code and signs in as the same person. The laptop removes that passkey at the passkeys page: the phone's open socket is told that its session is over, and its next call is refused (`not_signed_in`). The laptop's session is the one that is left |
| `recover` | "Replace everything" leaves the account no key and one recovery code, and ends the laptop's session. The first code and the old passkey open nothing. A passkey added with the new code signs in as the same person, with the same athanor |
| `directory_down` | with the account service down, whoever is here goes on, and a sign-in that was signed before is let in by the keys the home read last. Once they are too old to believe, and not before, the person is paused and another such sign-in is refused, both `directory_unread`. Once the service answers again the same session goes on |
| `gone` | the account service closes the account, and its log answers `410 gone`. The person's session ends, which their open socket is told, though nobody signs in. With the service down right after, a sign-in signed before is refused (`directory_unread`), though the home read the account's keys less than its freshness ago. With the service up, nobody signs in by the account (`account_unknown`) |

A change has 10 seconds to be seen: one poll, and 5 seconds for a reading on a
machine that has other work. An account nobody can read pauses its person within
25: the freshness, one poll and a reading.

## Running it

```bash
scripts/heavy-check.sh -- tests/identity-proof/run.sh
```

It needs what [every consent proof needs](#running-one), and no more.

## What it cannot prove

- **That a bad signature is refused by an account service.** The stand-in
  checks none. The home does: it verifies every entry of a log it reads. The
  handle proof (`tests/handle-proof/`) runs the real cyfr.run.
- **That a forged, late or repeated sign-in is refused by a home.** That is
  `crates/sanctum/tests/home.rs`,
  `a_sign_in_is_believed_only_as_asked_as_signed_and_once`.
- **Anything of the home's own screen.** Nothing of it is pressed.
- **Firefox and WebKit.** Playwright has an authenticator to give a passkey to
  in Chromium alone.
- **An invitation, and a device.** Those are the join proof's
  (`tests/join-proof/`) and the pairing proof's (`tests/pairing-proof/`).

## What the consent proofs have in common

They are `tests/identity-proof/`, `tests/join-proof/`, `tests/pairing-proof/`,
`tests/share-proof/`, `tests/file-offer-proof/`, `tests/approval-proof/`,
`tests/handle-proof/` and `tests/publish-proof/`. Each one's `run.sh` names itself in `PROOF`, sources
`tests/identity-proof/lib.sh` and has a `proof.mjs` beside it.

**Whom they ask.** A home is asked at its public doors alone: `/auth/*`,
`/api/v2/call/*`, `/sync` and `/device/websocket`, and in the publish proof by
the screens it serves. None of its rows is read. No
program has a way in for a proof: what a home starts with is written before it
is opened, by `cyfr-fixture`, which is in no release, or it starts empty and its
operator is given a setup link.

**Two ways to run.** `proof_in_browser` runs `proof.mjs` in Playwright's image,
for a proof whose people are browsers: identity, join, pairing, handle and
publish.
`proof_at_home` runs it on this machine, for one whose people sign in with their
accounts' own keys, as their browsers would (`tests/lib/home.mjs`): share,
file-offer and approval. [`tests/browser/README.md`](../browser/README.md) says
how the browsers reach a home.

**What is asked of `run.sh`.** A proof in a browser asks for the operator's part
of a step through a folder they share: `ask-N.json`, answered `answer-N.json`.
An ask is gone once it is answered, and an answer that has a token once it is
read.

**How each ends** (`proof_ends`). Every home is closed and has to end with 0.
Then the logs of each home and of its Locus are searched for the secrets
`run.sh` knows of: the setup links' tokens, the secret a home shares with its
Locus, and each credential a `proof_at_home` made. One that is there fails the
run.

### Running one

It needs Docker, Rust, Node 26, Python 3, OpenSSL and `curl`. The approval and
share proofs need Go too, for Locus.

| Variable | What it does |
|---|---|
| `RELEASE_BOOT_SKIP_BUILD=1` | reuses the release an earlier run built, which is refused unless the tree is still the one it was built from |
| `RELEASE_BOOT_IMAGE=cyfr:ci` | takes the programs, Prism and the seed out of that image. `cyfr-fixture`, which is in no image, is still built |
| `RELEASE_BOOT_KEEP=1` | keeps the scratch folder, and says where it is |
| `PROOF_OUT` | the folder the proof and `run.sh` share. It is in the scratch folder unless this names another |

GitHub runs all of them but the handle and publish proofs on the image of the change, in the
`consent` suite of `.github/workflows/suites.yml`.

### What a run leaves

Everything it started is removed however it ends: the homes, their tellers and
Loci, the account service, the browsers and the scratch folder, with the run's
authority key. What it built stays in the checkout, where git ignores it, and so
does Playwright's library, in `_build/browser-node-modules`. The images it
pulled stay too. No name server, `/etc/hosts` or trust store is read or changed.

One that fails says what did not hold, and prints the last 30 lines of each
home's log and of its Locus's. A proof in a browser also prints the address of
every page that was open and the beginning of its text. Every secret the proof
knows of is replaced first by `[secret]` (`redact` in `tests/browser/lib.mjs`),
and a log that cannot be so redacted is not printed.
