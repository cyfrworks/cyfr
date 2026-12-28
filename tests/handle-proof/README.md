# The handle proof

`run.sh` proves that an account made at the real cyfr.run, under a name of its
person's, is who they are at every home that lets them in. Every other proof has
a stand-in for cyfr.run, which checks no signature. This one runs cyfr.run
itself: its account service, its names and its account pages.

It is one of the consent proofs, and
[`tests/identity-proof/README.md`](../identity-proof/README.md#what-the-consent-proofs-have-in-common)
says what they have in common: how a home is asked, how to run one and what a
run leaves.

## What runs

| Part | Name | What it is |
|---|---|---|
| A and B | `https://a.test`, `https://b.test` | two homes, each `cyfrd` and `cyfr-teller` as they are released. Nobody was put in either |
| cyfr.run | `https://registry.test` | its own image, built from the commit `CYFR_RUN_DIR` is at (`git archive HEAD`), on a PostgreSQL 16 of the run's own, with `DOMAIN=registry.test`. Nothing stands behind it for the entries it publishes, which nobody here asks for |
| the people | | browser contexts of Chromium with their own passkeys: `@proof`'s person, whose passkey a second browser has too, as one that was synced; the person who sets B up; and one whose account ends up with no name |

The account pages are the ones cyfr.run's checkout has, not this tree's.

The browsers reach cyfr.run through the harness's proxy, as they reach the homes.
A home reads it over TLS itself, and an account says that it is at
`https://registry.test`, with no port. So `front.sh` starts a front for the homes
(`front.mjs`): a container that listens on port 443 of a loopback address made
of the run's process id, shows the certificate the run's authority issued for
the name, and passes each request on to cyfr.run. Two runs at once never share
an address.

## What it relies on

- An account's identifier is `per_` and the SHA-256 of its log's first entry,
  its genesis, which names the account service it is at.
- A name is no part of an account. Whoever sends a name first has it, and an
  account can go by none.
- `GET /v1/handles/{name}` answers anyone with the account a name is of, and
  where that account's log is.

`contracts/vectors/identity.json`, `directory_wire.json` and
`registry_wire.json` beside it pin these for both sides.

## Steps

Each step prints one line once it holds. The proof stops at the first that does
not. What cyfr.run keeps is read over its own addresses, as anyone may, and what
a home knows by the session its person has there.

| Step | What holds |
|---|---|
| `claim` | nobody has the name `proof`. `@proof` is made at cyfr.run's pages, which then answers the name with the account. Its log has its genesis and its passkey, and one recovery key |
| `setup` | its person sets A up by signing in. A names one person, its administrator, of that account |
| `collision` | two people choose the name `me`. The one who sends it first has it. The other's page asks for another name, and their account is there and goes by none |
| `allow` | B is set up by `@me`'s person. It refuses `@proof`'s person (`not_admitted`). Its administrator then allows two accounts: the one cyfr.run says the name `proof` is of, and the one with no name |
| `sign_in` | `@proof`'s passkey, synced to another browser, signs its person in at B with no address typed: somebody there, and no administrator. The account with no name signs in too. B names three people, and A still one |

## Running it

```bash
CYFR_RUN_DIR=<cyfr.run checkout> scripts/heavy-check.sh -- tests/handle-proof/run.sh
```

Only a commit is built, so a change in that checkout has to be committed to be
proved. Without `CYFR_RUN_DIR` the script says that it did not run and exits 69,
which counts as not passed.

GitHub has no such checkout, so no workflow runs it. The verification host's
nightly does, on `main`'s head (`scripts/nightly.sh`).

A run removes cyfr.run's container and image and its database, with its volume,
beside what every consent proof removes. If cyfr.run's image does not build, or
it does not serve, the last lines of its log are printed.

## What it cannot prove

- **That cyfr.run refuses what it should.** Everyone here is honest. Its own
  tests prove its refusals.
- **The cyfr.run that is deployed.** This is its code, on this machine.
- **What cyfr.run publishes.** No entry is pushed or pulled.
- **Firefox and WebKit.** Playwright has an authenticator to give a passkey to
  in Chromium alone.
