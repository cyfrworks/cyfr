# The approval proof

`run.sh` proves that a run uses a credential when its person says so: the one
they were shown, where they were told, and for as long as they said. A person
runs a reagent that ships, it asks for a credential of theirs, and a card waits
for their answer. What was allowed is told by what a server outside was sent,
and by nothing the home says of itself.

It is one of the consent proofs, and
[`tests/identity-proof/README.md`](../identity-proof/README.md#what-the-consent-proofs-have-in-common)
says what they have in common: how a home is asked, how to run one and what a
run leaves.

## What runs

| Part | What it is |
|---|---|
| the home | `cyfrd` and `cyfr-teller` as they are released, with two people in it, Alice, who administers it, and Bob. `cyfr-fixture` wrote them before it was opened |
| its Locus | the runtime role of this tree's `cyfr-locus` and its runner, in their test build (`scripts/locus-bins.sh`). It runs the reagent |
| the world outside | `world.mjs`, a server of the run's own at `https://api.openai.com`, in a container with an address on Docker's own network. The home, its teller and its Locus find that name there and nowhere else, and believe an authority that vouches for that name alone |
| the reagent | `r:local.openai`, as the seed has it. Its `models` asks the provider for the models a key reaches: `GET https://api.openai.com/v1/models` |

The world outside answers two models. One is named by the first of what the key
it was called with hashes to, which tells the proof whose key was sent. The other
is named by the key itself, as a careless service might, and so is a header. It
writes a line for each request it was made, and the proof reads those.

`proof.mjs` runs on this machine, and people sign in with their accounts' own
keys. `runs.mjs` starts a run and answers its card, which it hears on a socket
that is open (`/sync`). There is no browser.

## The card

A card names one credential, the one that would be used, and says which others
would fit. Its person answers by `allow_once`, `allow_always` or `deny`. Which
credential comes first is theirs to say, by `vault.update`.

## Steps

Each step prints one line once it holds. The proof stops at the first that does
not.

| Step | What holds |
|---|---|
| `credentials` | Alice stores four keys: OpenAI Work, OpenAI Home and "A key of my own" may be sent to `api.openai.com`, and Elsewhere to another host |
| `asked` | the run waits at a card that names the reagent, `api.openai.com` and OpenAI Home. Under "Other credentials that fit (not used)" are the other two that may be sent there, and Elsewhere is not. Nothing was sent |
| `others` | Bob is refused the card with the same words as one that never was. Alice is refused a verdict it does not offer (`verdict_not_allowed_here`) |
| `allow_once` | OpenAI Home is sent, once. No standing answer is left, and the card takes no second answer (`card_settled`) |
| `deny` | the next run asks anew. Denied, it sends nothing, and is told that the person said no |
| `waits` | `r:local.http`, which has 30 seconds for its own work, asks for a request. Its card is open for five minutes. Alice allows it after 35 seconds, and the run goes on and completes |
| `default` | OpenAI Work is made the first. The next card names it, and it is the one that is sent |
| `allow_always` | the standing answer names the reagent, and no version of it, the key and the host. The next run asks nobody and sends that key, and so does the one after, when no key is marked and OpenAI Home comes first by its name |
| `first` | OpenAI Home is made the first. The next card names it, though OpenAI Work is always allowed. Denied, nothing is sent, and the standing answer stays. With none marked again, OpenAI Work is sent and nobody is asked |
| `forget` | the answer is taken back (`system.forget`), and the next run asks again |
| `revoke` | OpenAI Home is ended, and the standing answer about it goes along. The next card names OpenAI Work, which is ended while the card waits. The card is withdrawn, the run asks again and is told that no credential fits, and nothing is sent, nor any other key in its place |

At the end no key is in any card, list or run's output that Alice was answered,
though the one it was sent to said it. None is in a log of the home or of its
Locus.

## Running it

```bash
scripts/heavy-check.sh -- tests/approval-proof/run.sh
```

It needs Go beside what every consent proof needs.

## What it cannot prove

- **A real provider.** No account of one and no key of one is used.
- **How a card looks.** The proof reads what a card says, and draws none.
- **Every other thing a run may ask.** This is one line of one kind, a
  credential. `crates/sanctum/tests/home/cards.rs` has a line of each kind, and
  `tests/card-proof/` answers cards of other kinds in a running home.
- **What Locus's own image keeps a run from.** The Locus here is a test build in
  a container of its own, and starts each runner itself.
  `tests/locus-runtime-image/` tests the image.
