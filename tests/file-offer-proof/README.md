# The file-offer proof

`run.sh` proves, on the browser harness (`tests/browser/`), that a file
reaches another person only by an offer they accept (`ARCHITECTURE.md`
§5.1), as a snapshot taken when it was offered, and that the storage counts
move as the offer's lifecycle states (`Arca.FileOffers` holds both). The home is one
`cyfr` release on a SQLite cell, `home.test`, behind the harness's HTTPS
front (`browser_home`). `fixture.exs` signs three people in through the
release fixture (`tests/release-boot/fixture.exs` `person`): the sender,
the installation's first person and so its administrator, made by setup,
who opens the door to newcomers (`door.switch` on), which admits the
other two; the recipient, seated with the sender in a
shared thread the sender makes (`shared_thread.create`, `shared_thread.add`);
and the outsider, who sits in no thread with them. It writes the sender's
three files under `data/reports/` (`file.write`), each call through the
gate under the person's own session, and waits until each person's own
athanor is filled and holds Aqua's seed (`Aqua.Files.Seed.ensure`, which it
calls as a page's first read of Aqua's agents would), since the fill and
the seed each write into the tree the counts are read from.

`proof.mjs` drives the three people in Chromium, each in a browser context
of their own, on the Files page and the dock over it, as each sees them: picking
files and the person in the picker (`send_copy`), the recipient's Inbox and
the dock's count, `accept` with the folder the form shows, `decline`, the
sender's `withdraw`, and the sender's `edit` and `save` of an offered
original. It asks `run.sh` for the home's part of a step through its output
directory (`ask-N.json`, answered `answer-N.json`): writing the sender's
files, making their crew member, and reading back, under each person's own actor, the offer and
receipt rows, each athanor's storage usage, each snapshot's and custody
copy's byte count, every file each snapshot stores, as the size and
SHA-256 of the bytes read there, and the accepted copy's bytes at the path
its receipt records, as a digest and a size. Those reads are
`fixture.exs`'s, which answers digests and sizes and serializes no file's
bytes.

An offer and an acceptance copy bytes in the release itself, so the
harness's lack of an execution engine and a model costs this proof
nothing: no step starts a run, and nothing received is executed. A received
reagent or script is bytes, installed and granted by nothing, and this
proof makes no claim to run one.

The release is built by hand, as `tests/release-boot/release.sh`'s
`release_build` builds it but without fetching dependencies
(`MIX_ENV=prod MIX_BUILD_PATH=_build/prod_release_boot
mix compile && mix assets.deploy && mix release cyfr --overwrite`), and the proof runs with `RELEASE_BOOT_SKIP_BUILD=1`.
`VAULT_PROOF_VIEWPORT` is `desktop` (1280×900, the default) or `720x720`;
every person's browser context has that viewport, and the result records
it. `run.sh` writes `file-offer-proof.json` and `file-offer-proof.md` into
`PROOF_OUT`.

## Steps

Each step is one row; the proof fails when a row does not hold, and stops at
the first row a later one rests on. The sender offers three files, one
offer each: `alpha.txt` (1,536 bytes), `beta.txt` (2,560) and `gamma.txt`
(3,584). Every count is the whole tree of the person's own athanor, as the
storage cap walks it. The sender slug of the default folder
`data/inbox/<sender slug>` is the sender's namespace when it is one storage
path segment, and their person id otherwise.

**What is hashed, and when.** A snapshot *holds its original* when the
fixture, reading as the sender everything stored under the offer's
`payloads/offers/<offer id>/`, finds exactly that offer's one file, whose
size and SHA-256, computed from the bytes it read there, are those of the
bytes the proof uploaded. The digest the offer row records is checked as
the row's own fact, never as the snapshot's. Every snapshot still open is
hashed:

- after each offer: `alpha.txt`'s; then `alpha.txt`'s and `beta.txt`'s;
  then all three;
- after the sender's edit of `alpha.txt`: all three;
- just before each offer's end releases its snapshot: all three before
  the withdrawal of `gamma.txt`, `alpha.txt`'s and `beta.txt`'s before the
  acceptance of `alpha.txt`, and `beta.txt`'s before its decline.

After each end, the offer's snapshot stores nothing. The accepted copy is
hashed once it has landed, at the path its receipt records. The proof has
no expiry step.

| Step | What holds |
|---|---|
| `picker` | the sender's picker, each of the three times it opens, lists the recipient alone: never the outsider, never the sender |
| `offered` | each offer, sent from the picker, is one `file_offers` row, `offered`, from the sender to the recipient, with the file's size and the original's digest; after each offer, every snapshot offered so far holds its original; the sender's usage grows by exactly the file's size; the sender's page lists it waiting, with its withdraw |
| `notice` | each offer reaches the recipient's Files page, open since before it was made, without a reload: its Inbox lists it with its file and the default folder `data/inbox/<sender slug>`, and the dock counts it among what waits (1, 2, then 3 offers) |
| `edited` | the sender opens `alpha.txt`, already offered, edits it to 1,024 other bytes and saves it; reopened, it reads the edit; every snapshot, `alpha.txt`'s included, still holds its original, and the sender's usage moves by the edit alone |
| `withdrawn` | the sender withdraws `gamma.txt`'s offer before the recipient acts on it, every open snapshot holding its original just before: its row ends `withdrawn`, it leaves the recipient's open page (2 offers), no receipt or custody copy is written for it, its snapshot is released and the sender's usage returns by it |
| `accepted` | the recipient accepts `alpha.txt`'s offer into the folder the form shows, both open snapshots holding their originals just before: its rows end `accepted`; one receipt, `completed`, records `data/inbox/<sender slug>/<offer id>/alpha.txt`; the bytes there, read back under the recipient's actor and opened on the recipient's page, are the original's at offer time, not the sender's edit; the snapshot is released and the sender's usage returns by it; the recipient's usage grows by the file once, its custody copy released; the sender's page shows it accepted, with no withdraw |
| `declined` | the recipient declines `beta.txt`'s offer, its snapshot holding its original just before: its row ends `declined`, the recipient's Inbox is empty and the count gone, the snapshot is released and the sender's usage returns by it; `data/inbox/<sender slug>/` holds the accepted offer's folder alone, so nothing landed for the declined or the withdrawn one; the sender's page, never reloaded, shows each offer's end |
| `outsider` | the outsider's Files page, open from the start and never reloaded, shows no offer, no receipt and no count at any step; no row names them and their usage never moves; the recipient's picker lists the sender alone; a picker edited in the sender's browser to name the outsider is refused, and no offer, row or snapshot is written |
| `storage` | step by step, each person's usage moved as above and by nothing else, ending with the sender's moved by the edit alone, the recipient's by the accepted file once and the outsider's not at all, and no snapshot or custody copy left |
| `thread_scroll` | on the desk the open panel stands at the strip's right edge and the canvas begins at the panel's; in the hand the panel is the whole screen, and the canvas under it has that but for its head; both people press their shared thread on the strip, under Chats, and see its newest post after reopening the panel, a Send from earlier history, and reloading and opening it again. The newest post stays visible when the recipient narrows the window to a phone's, the file rows wrapping taller or the message list growing shorter, and there with the chat's menu open and the state switch focused, its words whole, and with the add field focused; there too, with the menu shut again and before any press, the centre of the first choice of Insert's list is that choice's, and with a draft of five lines the centres of Attach and Send are theirs |
| `chat_escape` | the sender presses Escape with the focus in the chat's write box in the panel, then on the panel's ×: on the desk each time the panel closes and the focus is back on Aqua's tab on the strip. With the focus on that tab, outside the panel, Escape leaves the panel open. At `720x720`, where a thread takes the screen, Escape in the chat and the way back in its head each show the strip, the focus on the chat's row |
| `ask_aqua` | at the run's viewport (the desk's, or the hand's at `720x720`), the sender types one draft in the chat, presses "Ask Aqua about this chat", which shows today's thread under "About <the chat>", types one draft there and goes back by "Back to the chat": one write box shows each time, the chat's as wide as Aqua's, and each draft stays where it was typed; sent, the chat's draft lands in the shared thread and not in Aqua's, and Aqua's in Aqua's own thread and not in the shared one |
| `long_words` | at 390 pixels, an address of 130 characters and a file's name of 94 in the chat, a chat's title of 90 letters, and the refusal an OAuth server names on the page after a sign-in are each drawn whole, and neither the page nor the part that holds them is wider than it shows; the chat's Send is 40 pixels high or more |
| `avatar` | on Aqua's page, every control of a crew member's avatar picker, pressed in the browser, changes the face the member's row shows, read out of its image: a colour offered and one typed, a light offered and one typed, a part picked, that part's colours offered, typed and as drawn, an SVG added from a file and removed, Shuffle, and Start over, after which the face is the first one; with no light chosen, the light's row shows its first colour as chosen and the face is lit in it, before another is chosen and after Start over |

## Shown elsewhere

The cases this proof cannot reach through the browser: the race, crash,
uncertain-publication and custody cases of an acceptance
(`Arca.FileOffers`), each a test of its owner's, which this proof neither
runs nor claims. `run.sh` finds each in the tree, by file and test name,
before the run, and the result lists them with the line found.

| Claim | Test file | Test name | Owner |
|---|---|---|---|
| race: a completer paused past its lease and a successor publish the transfer once, and the stale one, refused at its next row write, publishes and releases nothing | `apps/arca/test/arca/file_offers_test.exs` | `a stale completer cannot publish or release another claimant's custody` | `Arca.FileOffers` |
| crash and uncertain publication: a kill at each of the four points between the acceptance's commit and `completed` is finished by the receipts sweep from the recorded path, the offered snapshot landing once and the custody copy released | `apps/cyfr/test/arca/providers/files_test.exs` | `acceptance publishes the offered snapshot once across a crash and retry` | `Arca.FileOffers` |
| custody: the sender deleting the offered file between the commit and publication, the transfer completes from the recipient's custody copy, beside a file of the recipient's own and never over it | `apps/cyfr/test/cyfr/files_test.exs` | `accepted custody survives the sender deleting the file, without overwriting recipient bytes` | `Arca.FileOffers` |

None of the three is a case of the storage cap, whose own cases are
`apps/cyfr/test/arca/providers/files_test.exs`'s "an acceptance past the
recipient's cap is refused: nothing written, the offer open" and "a
publication the cap refuses waits as a receipt, then lands once space
frees", and `apps/arca/test/arca/file_offers_test.exs`'s "copies each file
into the sender's snapshot, under the sender's cap, until it ends". This
proof's cell sets no storage cap, so it shows what the cap counts, never a
refusal.

## On V2

With `RELEASE_BOOT_STACK=v2`, `run.sh` is `run-v2.sh`: a home of `cyfrd` with four
people in it, of whom the sender, the recipient and another sit in one thread.
`proof-v2.mjs` runs on this machine; the recipient's calls go over the socket
their client has open, and the others' by the home's door. The files are of the
sizes above, and what each person keeps is what `athanor.get` counts. None of the
home's rows is read, and nothing of a screen is shown here: a picker, a notice, an
editor and what else a client draws of an offer are the client's to prove.

| Step | What holds |
|---|---|
| `offered` | each offer grows what its sender keeps by the file's size and the recipient's by nothing, stands for seven days, and is seen alike by its two people |
| `outsider` | the other in the thread sees no offer, and somebody outside it no thread; neither can end one, and nor can the sender take it or the recipient take it back; none is made to somebody who does not sit there, or of a file that is not there |
| `edited` | the sender changes one file and deletes another, and the offers are as they were |
| `withdrawn` | taken back, it is refused to the recipient, and the sender keeps its copy no more |
| `accepted` | the copy lands in a folder of its own beside what the recipient has there, byte for byte as offered; accepting again, elsewhere, answers where it is and lands nothing; the sender cannot read it or take it back |
| `declined` | nothing lands, and it cannot be accepted after |
| `unseated` | an offer to somebody who loses their seat ends, and stays ended when they sit there again |
| `storage` | the sender keeps what they changed, the recipient the one copy, and nobody else anything |
| `again` | the home closed and opened again, the copy and the end of each offer are there |

The race, the crashes and the custody of an acceptance are cases of the home's
own suite (`crates/opus/tests/opus/files/`).
