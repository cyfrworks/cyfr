# The share proof

`run.sh` proves that a key is used by whom its owner shares it with, as often as
they said and for as long, and is seen by none of them. The owner shares a key,
others run a reagent that uses it, and the owner caps it, moves it to other
people and ends it.

It is one of the consent proofs, and
[`tests/identity-proof/README.md`](../identity-proof/README.md#what-the-consent-proofs-have-in-common)
says what they have in common: how a home is asked, how to run one and what a
run leaves.

## What runs

The home, its Locus, the reagent and the world outside are those of
[the approval proof](../approval-proof/README.md#what-runs), and so are the runs
(`tests/approval-proof/runs.mjs`) and the card each raises. One person is in the
home as it opens, who administers it and owns the keys. Ana and Bea come in while
it is open.

A use is a run that sent the key. It is told by what the world outside was sent
and by what `share.list` counts.

A cap is of one day, by UTC. A run that begins less than two minutes before
midnight waits for the next day first, so that no count begins anew in the
middle.

## Steps

Each step prints one line once it holds. The proof stops at the first that does
not.

| Step | What holds |
|---|---|
| `people` | Ana comes in by an invitation. Bea is refused (`not_admitted`) until the administrator allows her account |
| `stored` | a key with no bound on its paths cannot be shared (`credential_unbounded`), and neither can one that code may be shown (`credential_disclosable`) |
| `shared` | sharing is refused until its owner signed for it. Shared with everyone, at two uses a day each and three in all, the key is offered to both, who are told whose it is, its name, its kind and its hosts, and nothing else of it. Neither has anything of it in their own vault, and neither can end it or see its use |
| `used` | Ana is asked whether her run uses it, and her use is counted as hers. Bea is asked too, says no, and nothing is sent or counted |
| `capped` | Ana's third use of the day is sent nowhere and counted nowhere, however often it is tried, and so is Bea's second, which would be the fourth of all. Neither is asked, and each run is told that the key was used as often as its owner allows in a day |
| `own_first` | Bea's own key is named before the one she is offered, which the card lists as one that would fit |
| `audience` | another key is shared with those who sit in a thread, and is offered to Ana, who does, and not to Bea. Moved to Bea alone, which its owner signs for, it is out of Ana's reach, though she always allowed it |
| `seat` | shared with the thread again, Ana's answer still holds. She leaves the thread, and uses it no more |
| `revoked` | the share is ended while a card that names it waits. Allowed then, nothing is sent |
| `owner` | the key is shared with the thread once more, and Ana uses it. She takes its owner out and seats Bea: neither uses it again, and its owner sees that the share ended. Seated again, its owner shares nothing there |
| `denied` | Bea is denied at the door while her run waits for the key. She is signed out at once and let in no more, and her run sends nothing |

At the end no key is in any card or run's output that Ana or Bea was answered,
though the one it was sent to said it. None is in a log of the home or of its
Locus.

## Running it

```bash
scripts/heavy-check.sh -- tests/share-proof/run.sh
```

It needs Go beside what every consent proof needs.

## What it cannot prove

- **That a count begins anew the next day.** That is
  `crates/sanctum/tests/home/shares.rs`, which moves the clock.
- **Aqua's use of a share.** No turn is run, and no brain is asked.
- **A real provider, how a page looks, and what Locus's own image keeps a run
  from.** The same as for
  [the approval proof](../approval-proof/README.md#what-it-cannot-prove).
