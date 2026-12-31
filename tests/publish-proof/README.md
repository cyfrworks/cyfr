# The publish proof

`run.sh` proves that a person publishes an entry under their name at the real
cyfr.run, unsigned and signed, and that another home gets what they published.
Every step is done as a person does it: on cyfr.run's account pages and in the
screens a home serves, with a passkey of their own, and with `cosign` as it is
released for the signature.

It is one of the consent proofs, and
[`tests/identity-proof/README.md`](../identity-proof/README.md#what-the-consent-proofs-have-in-common)
says what they have in common: how to run one and what a run leaves. It is the
one among them that presses the screens a home serves.

## What runs

| Part | Name | What it is |
|---|---|---|
| A and B | `https://a.test`, `https://b.test` | two homes, each `cyfrd` and `cyfr-teller` as they are released, with Prism and the entries a home comes with. Nobody was put in either |
| cyfr.run | `https://run.test`, `https://registry.run.test` | its own image, built from one commit of the checkout `CYFR_RUN_DIR` names (`git archive`): the one it is at, or the one `CYFR_RUN_COMMIT` names. `DOMAIN=run.test`, on a PostgreSQL 16 of the run's own |
| Zot | | the image cyfr.run's own stack names (`docker-compose.prod.yml`), with that stack's local configuration (`zot-config.json`). Only cyfr.run reaches it |
| the front | | `front.mjs`, in a container of the run's network: TLS for both names under the run's authority, passed on to cyfr.run, as Caddy stands before it where it is deployed |
| the people | | two browser contexts of Chromium with their own passkeys: `@proof`, who publishes at A, and `@reader`, who gets at B |
| `cosign` | | v3.1.7, by its digest, in a container without a network. `run.sh` runs the lines the page prints as they are |

The account pages are the ones cyfr.run's checkout has, not this tree's.

The browsers reach cyfr.run's pages through the harness's proxy, as they reach
the homes. A home reads accounts and sends to the registry over TLS itself, so
it finds both names at the front, whose address is no loopback's: a home's
teller sends a credential to no loopback address.

## Steps

Each step prints one line once it holds. The proof stops at the first that does
not.

| Step | What holds |
|---|---|
| `account` | `@proof` and `@reader` are made at cyfr.run's pages |
| `key` | at `/account/publishing`, `@proof`'s person uses their passkey, names a key and makes it. It is shown once, as `cyfr_pt_…` |
| `settings` | at A, in Settings: the key is stored as a registry login that is a publishing key, for `registry.run.test`, and the registry is used with it. Each is signed for on the kernel's card, with the passkey on the account's page, and back |
| `unsigned` | a copy of the reagent `http` is made as `r:proof.http`. *Publish this* says where it goes and its digest. The second press raises the card, which says the entry, the registry, that digest and "Signed no". Back from signing, the kernel says "The version is public" and "You sent no signature this time". What cyfr.run hands anybody for that version hashes to that digest |
| `signed` | the namespace `proof` is held to a public key that `cosign generate-key-pair` made. A copy of `openai` shows the digest, where `cosign` comes from and two lines; `run.sh` runs them, and what `release.sigstore.json` holds is pasted. The card says "Signed yes", and the kernel "Published, signed". What cyfr.run hands out hashes to the digest that was signed |
| `pull` | at B, held to a key that `cosign` made for somebody else: the signed release is refused as not signed by that key. Held to the publisher's: it is got, the page says so, and the unsigned one is refused as not signed. Held to no key, B gets the unsigned one too |
| `end` | at `/account/publishing` the key is ended, with the passkey. A copy of `openrouter` is then signed for at A and refused in a publisher's words, as by a key that may have been ended and for no other reason, and cyfr.run has no such version |

## The pictures

`proof.mjs` takes a picture of each page a person meets on the way, at a desk's
width (1280 by 860) and at a phone's (390 by 844), into `pictures/` of the
proof's output folder. Set `PROOF_OUT` to keep them: without it they go with the
run. Nothing compares them. They are for whoever looks, and a change to one of
these pages is looked at there.

## Running it

```bash
CYFR_RUN_DIR=<cyfr.run checkout> PROOF_OUT=<folder> scripts/heavy-check.sh -- tests/publish-proof/run.sh
```

Only a commit is built, so a change in that checkout has to be committed to be
proved. Without `CYFR_RUN_DIR` the script says that it did not run and exits 69,
which counts as not passed.

GitHub has no such checkout, so no workflow runs it. The verification host's
nightly does, on `main`'s head (`scripts/nightly.sh`).

A run removes the containers of cyfr.run, Zot, the database and the front, with
their volumes, cyfr.run's image and the run's network, beside what every consent
proof removes. With `PROOF_OUT`, what cyfr.run and the front wrote is kept there
as `cyfr.run.log` and `front.log`.

## What it cannot prove

- **A pull that carries no credential.** A home sends what carries none by its
  own sender, which believes the public authorities alone, and the run's
  registry is vouched for by the run's. So `@reader` asks with a key of their
  own name, kept as a login that only gets, and the request goes by the teller.
- **That cyfr.run refuses what it should.** Everyone here is honest but for the
  ended key. Its own tests prove its refusals.
- **The cyfr.run that is deployed.** This is its code, on this machine.
- **A registry that lists a signature late, or answers nothing.** Zot here
  answers at once. `crates/compendium/tests/compendium/registry.rs` has those.
- **Firefox and WebKit.** Playwright has an authenticator to give a passkey to
  in Chromium alone.
