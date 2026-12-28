# The file-offer proof

`run.sh` proves that a file reaches another person only by an offer they accept,
as it was when it was offered, and that nobody else sees or ends that offer. It
also proves what each of the two keeps while an offer goes from open to its end.
[`architecture/modules/opus.md`](../../architecture/modules/opus.md) §4.13 says
what an offer is.

It is one of the consent proofs, and
[`tests/identity-proof/README.md`](../identity-proof/README.md#what-the-consent-proofs-have-in-common)
says what they have in common: how a home is asked, how to run one and what a
run leaves.

## What runs

One home, `cyfrd` and `cyfr-teller` as they are released, and an account
directory of its own, the stand-in for cyfr.run (`tests/registry-stand-in/`).
`cyfr-fixture` writes four people into the home before it is opened. The sender,
who administers it, the recipient and the other sit in one shared thread, Files.
The outsider sits in none with them.

`proof.mjs` runs on this machine. The recipient's calls go over the socket their
client has open (`/sync`), and everyone else's by the home's door
(`/api/v2/call/*`). There is no browser.

The sender offers three files of random bytes, one offer each: `alpha.bin`
(1,536 bytes), `beta.bin` (2,560) and `gamma.bin` (3,584). What a person keeps is
what `athanor.get` counts, and what landed is told by its SHA-256.

## Steps

Each step prints one line once it holds. The proof stops at the first that does
not.

| Step | What holds |
|---|---|
| `offered` | each offer grows what its sender keeps by the file's size, and what the recipient keeps by nothing. It stands for seven days, and its two people see the same of it |
| `outsider` | the other in the thread sees no offer, and the outsider no thread. Neither can accept, decline or withdraw one. Nor can the sender accept it, or the recipient withdraw it. None is made to somebody who does not sit in the thread (`recipient_not_seated`), or of a file that is not there (`file_not_found`) |
| `edited` | the sender writes 1,024 other bytes over `alpha.bin` and deletes `beta.bin`. The offers are as they were |
| `withdrawn` | the sender takes back `gamma.bin`'s offer and keeps its copy no more. The recipient cannot accept it (`offer_withdrawn`) |
| `accepted` | `alpha.bin` lands in a folder of its own, named by the offer, beside what the recipient has there, byte for byte as it was offered. Accepted again, into another folder, it is where it is and nothing more lands. The sender's own file is still the edited one, and they can take nothing back (`offer_accepted`) |
| `declined` | nothing of `beta.bin` lands, and it cannot be accepted after (`offer_declined`) |
| `unseated` | an offer to somebody who loses their seat ends, and stays ended when they sit there again (`offer_ended`) |
| `storage` | in the end the sender keeps what they changed, the recipient the one copy and the file of their own, and the other two nothing more than before |
| `again` | the home is closed and opened again: the copy and the end of each offer are there |

## Running it

```bash
scripts/heavy-check.sh -- tests/file-offer-proof/run.sh
```

## What it cannot prove

- **What a person sees of an offer.** A picker, a notice, an editor and whatever
  else a client draws are the client's to prove.
- **An acceptance that is cut short.** `crates/opus/tests/opus/files/crash.rs`
  ends the home's process at each of its writes, and opens it again.
- **An offer whose seven days are over, and a recipient with no room.** Those are
  `crates/opus/tests/opus/files/offers.rs`. Nobody here comes near a cap, so the
  proof shows what is counted, and never a refusal for it.
- **That what is received can run.** A file that lands is bytes. Nothing is
  installed, and no run is started.
