# Locus: where untrusted work runs

> **Path:** `apps/locus/keeper`, `tests/locus-backends-image` · **Layer:** separate service · **Language:** Go · **CI lane:** `suites.yml`
>
> **Related:** [README](../README.md) · [Architecture](../ARCHITECTURE.md) · [Security](../SECURITY.md) · [Verification](../VERIFICATION.md) · [Opus](opus.md) · [Enterprise](enterprise.md)

This document covers what a Locus holds of each home and person, and a person's VM on a Locus with KVM: what holds it, what it gives back while its programs wait, and how it sleeps on an encrypted volume and wakes. The service's roles, pools, wires and egress rules are described in [ARCHITECTURE.md](../ARCHITECTURE.md) and in the package comments of `apps/locus/keeper`.

## 1. Homes and their people

One Locus runs for any number of homes. Everything it holds is one home's, and most of it one person's of that home.

| What | How it is one home's |
|---|---|
| Its credential | `homes/<home id>.json` in the folder the keeper is given (`--homes`). The keeper alone reads it, and answers a role's `home_key` with the one key made for that role (`internal/wire/locushomes`) |
| An athanor | Called `<home id>/<athanor id>` by the keeper. A home sends only its own half; the role that verified its request puts the home before it |
| A build, a program session, a runner | Placed for that athanor, and refused where its home is not known |
| A person's disk | `<kept root>/<home id>/<person>`, a folder or an `.img`, with a UID no other disk of any home has |
| The disks' records, the packs | `<kept root>/<home id>/.disks` and `.packs`: that one folder is all a Locus keeps of a home |
| A person's VM and its checkpoints | One for each `(home, person)`, made under the credential the home had |
| The list of disks with the kept folders on each, the counters of use | Asked for by home, and answered with that home's alone |

- **How long a home is known.** `internal/homekeys` is one role's knowledge of its homes. A role asks the keeper after a home when a request names it, and again every 4 seconds while the home has anything there. The keeper looks at each file every 2 seconds itself. Whichever sees first that a file is gone or another ends that home's part, with no grace but what is left of one that runs already, and leaves every other home's as it is. A file that is there and not as it should be ends the home's part the same, but the home has not gone: once the file is mended by the same secret, no opening earlier than its last one comes in. Only a home whose file was gone, or one by another secret, begins anew.
- **The programs role holds a home apart.** Each home has its own table of owners, sessions, generations, and nonces there, so one home's opening, reconcile, or release says nothing of another's.
- **The builds role's health report comes from startup.** It checks the read-only image's toolchains before serving. A compiler that exits with an error reports Rust unavailable. The Rust probe has 30 seconds, plus at most 1 second for its pipes to close. A probe that times out or cannot be waited for fails the role's start. The keeper starts that role again after 1 second while the other roles keep running.
- **What one home may take of the builds and programs roles.** What its requests hold there, and what the programs role answers it with, is at most its own share of the role's room. An answer it does not take and a body it does not send end within 15 seconds, and at once when its credential does. What the programs role keeps for a home is bounded for that home alone: one that reaches a bound is refused, or loses its oldest record, and no other home is. The programs role keeps at most 8,192 live nonces per owner version and 65,536 per home. A withdrawn claim leaves the expiry queue immediately.
- **What a run is sent passes a piece at a time.** The runtime role hands a runner what comes for it, from its home or from an address it asked, as it comes: in pieces of at most 64 KiB, one at once for each runner, which the runner puts together. A piece is taken from where it comes in the runner's turn, and nobody waits for more to come in that turn. What stands still, a runner that does not read or a home that does not send, holds one piece, and nobody waits for it. A runner that reads slowly has all the time its call or its run has, and an order of the role's (`cancel_child`) goes between two pieces. The role opens one thing of an answer that is not its own: what admits a child, a small sealed document of the home's before the answer to an `admit_child`, with the child's assignment and its keys. The answer beside it passes sealed, and the runner refuses one that names another attempt. An answer's heads, any interim ones (1xx) and the last together, are at most 32 KiB as they lie in memory: their text, and 128 bytes for each line of it, the status line and the empty one at the end among them. One past that ends the request `response_headers_too_large`.
- **A fetch is charged for what its connection may hold.** A runner has 42 places for its connections; one over http takes 3 and one over https 7, so 14 or 6 are open at once. The runner waits for a fetch's places before it asks for its pin, which lives 30 seconds, so a wait is never told as a refusal; it holds nothing meanwhile that other homes wait for, and gives up at its run's deadline, where the error of that run, and of each that called it, says that a request still waited for a connection: the runs of one runner share its places, so what a run keeps open is not there for those it calls. An attached fetch, whose connection is its home's, takes none.
- **What a server may have its connection hold is bounded** (`runtime/secured.go`). It may say 16 KiB until its handshake is through, its certificates above all; 4 KiB after that for TLS alone before some of its answer comes; and 16 timestamps of its certificate. One that says more ends the request `http_error`. TLS is handed one record at a time, and once a certificate was checked only its public key is kept, so TLS holds at most 96 KiB of a connection.
- **Handshakes have a room of their own.** Certificates hold up to 75 times their length as they are read, so ten handshakes are under way at once for all homes and three for one, 1.25 MiB each. One waits for its turn with what its server said unread, and that wait is not counted as the server's time to connect. One that has had its turn for 2 seconds gives way to what waits, its own home's or that of a home with more than an even part, and ends `connect_timeout`: so servers that trickle hold up nobody for longer than ones that stop.
- **What a run asks is let go of once it was sent.** A request's body comes from its runner a piece at a time too, the next once the server took the last. From when it begins to come until it was sent it has room, 18 MiB for all homes and a quarter of that for one (`runtime/room.go`); a frame of up to 4 KiB has its own. What admits a child has the same room where it is longer than 4 KiB, until it was read. Where there is none left, what has stood still for 5 seconds gives way to what waits, the longest first: a home that takes none of a call or sends no more of an admission, or a server that takes none of a request. It is the asking home's own, or that of a home which has more than an even part of the room. A home whose requests trickle has its quarter: up to three such homes make only their own wait, and four leave 1 MiB for the longer requests of every other.
- **What a home asks is charged before it is read,** all of it, and nobody waits for a place. A question has room of what is on its way while it comes, its home's quarter as its runs' requests have, and gives it back once it was read; a start keeps it until it has a runner, for 50 ms at the most. One that still waits for a runner then holds its text once, in a room of the starts' own, and one that has its runner is of what that one may hold, which has no call open yet. A question that waits for its room has a place of 16 KiB; and a kill has a place that nothing else takes, and waits for no reading (`runtime/places.go`). Of each a home has a quarter at the most, and one more is answered 503 `unavailable` at once. A start is told so with a reason of its own (`no_room`), from which its home knows that nothing of it ran: the run ends as one that never began, and not as uncertain. The sentence beside it is the operator's, and in the role's log: as many starts as the home may have, no room in time, one that gave way, or one that did not come whole. Where all homes' together are taken, the longest there of the home that has most gives way so, so that no homes, however many, leave none for another. A question of a home's with a header is refused.
- **What is read is what is needed of it.** JSON of small values holds some fifty times its length once it is read. The role reads the envelope of what a home or a runner sends, of at most so many values, and checks a guest's document inside it without building it (`wirejson.Outline`).
- **The runtime role's memory is added up, not guessed.** With every runner there can be at every call and fetch it may have open, all that the role holds fits what Go keeps its process to (`go_bytes` of `locus_roles.json`), and that, the kernel's part and the processes that start the role fit what the other roles' counts leave of the services' memory. What those roles and the keeper have while idle is not taken off that: with every role at its fullest at once the services can pass their part by some 90 MB, which comes out of what is kept for core. The sum has all that homes ask and send, and not each home's connection itself, one for a home. `tests/locus-runtime-image/runners.py` names each part (`at_the_fullest`). A home's stream is lent what its running runners can use, 192 KiB for each.
- **A secret is sealed to whoever reads it here.** A runner draws a key pair for each attempt that asks for one, and the programs role draws one as it starts; no private half leaves its process. The Locus signs the public half with the Ed25519 key that `public/locus.json` names. The runtime role, which has that key to answer homes with, signs for a runner of its own: one key for each attempt that the runner holds, with the facts the role itself placed it by. A runner can say that it started a child of its home's, and never that its root, or a child it holds, is another attempt. The programs role never has it, and asks the keeper (`vouch`), which signs for that role alone, under the start it is (`internal/wire/recipient`). The home carries the key and the signature to its Teller, which seals to no other ([teller.md](teller.md) §4.6).
- **The builds and the programs role are taken by their keeper's word.** Each draws an Ed25519 key, whose private half never leaves its process, and asks the keeper to certify it (`certify`, `internal/certified`). The keeper answers with a certificate of that key for the role whose channel asked, by the key that `public/locus.json` names, and answers the runtime role with none. That role has the Locus's key itself, so it could make one, and is trusted that far. A certificate is good for 24 hours, and from a minute before it was made. The role looks each second, by the machine's clock, and once half of the time is over it draws another key and has that certified, so that a key somebody took is good for no longer than its day; where the keeper does not answer it asks again each minute. One that ran out ends no connection and makes none. The role's log says once why it is not renewed, and once that no home can connect. A stranger's connection is told once an hour for each reason. Nobody asks either in the clear ([SECURITY.md](../SECURITY.md) §11).
- **Unread output is one bound for all homes.** Past it, the home whose sessions hold most together loses its oldest lines. A home that floods its own sessions drops nothing of a home that holds less. The programs role masks each session's output outside the shared buffer lock. A status masks its snapshot outside the home's table lock and holds back an unfinished credential at the end of its stderr tail.
- **What a program was refused by name is said to its home.** The guard tells the keeper each hostname that a space held to its hosts asked for and does not reach, and why, before it answers the space, and the keeper says all of it before it says that a process ended; a VM's own guard tells the VM's keeper, which tells this one. The programs role says them in that session's answers, 16 at most. A name that spells a value the session was shown, in any case or encoding, is not said.
- **What a program sees** does not name its home: its folder is at `<kept root>/<person>/programs/<id>` in its space. The keeper restores that folder to mode `0700` when it prepares the home, before a size check for a new session, and when the session opens it.
- **A kept root of one home.** Where disks stand directly in the kept root, they are of the one home that is known here. The keeper moves them into its folder as it starts, and refuses to start where more than one home, or none, could have them.
- **Counters are one table for all homes.** At its most, the home that has the most counters makes room for another's. A home with many athanors loses its own oldest and costs no other home its count.
- **Room is shared.** Homes draw on one pool, which charges each runner, build, and session on the host what its group holds. It also takes 6 MiB for each one's relay, the process of Locus's own that carries its streams, from the admission until the relay has ended. That is the machine's cost alone: no person's ceiling, counter or holding has it. The services' own 800 MiB (`LOCUS_SERVICE_BYTES`) have no relay in them: what the counts of the builds and programs roles let them hold, and Go's heap at twice that, is 388 MiB, and the runtime role needs the rest. So the smallest container that takes one session on the host is 1,236 MiB: those 800, the warm floor's 46, and the session's 384 with its relay's 6. The ledger (`internal/admission`) bounds each runner, build, and person, and no home's share as a whole *(Not built yet)*. So one home can hold every build slot. Two or three homes that take their whole shares of the builds or programs role's room together leave none over. If a relay does not accept an input frame within 5 seconds, the programs role answers `unavailable` when the request delivered no complete frame, or `uncertain` when it may have. Readers hear `stdin_timeout` when the fault ends their session. The relay's pipes stay open while the keeper retires the leader, so an independent exit or a line already found too long still counts. What a message to a program holds is given back once the program has read it or ended, and what a build's request holds once the build has ended: neither has a time of its own. Another home's request waits meanwhile, has the next turn however many asks of theirs wait beside (`internal/count`), and is refused if no room came within 15 seconds.

## 2. A person's VM

Where the keeper grants the VM wall, for which it needs more than KVM ([SECURITY.md](../SECURITY.md) §1.3, item 10), every session of a person runs in one Firecracker VM of their own (`internal/serve/machine_linux.go`, `internal/vm`). Three processes matter:

| Process | Runs as | Holds |
|---|---|---|
| The keeper (`cyfr-locus serve`) | root with `SETUID`, `SETGID` and `KILL` alone | Admission, every VM's lifetime, each disk's record |
| The VMM (Firecracker) | The uid of the person's disk, in a space of its own | The person's disk image, its own folder, `/dev/kvm`, one route |
| The guest's first process (`cyfr-guest`) | root in the guest | The guest's keeper, the relay, the guest's memory, its rest |

Rules that hold throughout:

- **One disk, one VM.** An image is mounted by its person's guest alone. The host never mounts it; it reads the image's bytes only. A start that comes once the person's VM has ended, or was told to, is their next VM's, which boots when the last one is released.
- **One group, in the VMs' own branch.** A person's VMM runs in a group named for its disk's user, in its role's `machines` and beside the spawns' groups. The keeper puts nothing else there, and the stage of a spawn refuses to be: so whoever hosts homes on the machine counts VMs there, by where the kernel says each process is (`locus_groups.json`, [enterprise.md](enterprise.md) §4.9).
- **Disk flushes.** Firecracker's `Writeback` cache mode carries the guest's disk flushes through to the host's backing file. Programs that flush each write wait for the storage on each flush. When work waits for a VM to get its memory back, it has 20 seconds in all, including time spent retrying requests delayed by a flush.
- **One charge.** The pool is charged for a VM by its VMM's group's reading. A session in it is a subject under that charge, never an addition to it.
- **Reserve first.** Memory is reserved in the ledger (`internal/admission`) before a VM is given it.
- **The guest's word decides nothing about others.** It is clamped to what the VM may hold.

## 3. What a VM left alone gives back

A VM is *at rest* while every program in it waits for its next message, as Opus says of each (`rest`). Work of any kind makes it active again.

| Left alone for | What happens | Its next message |
|---|---|---|
| 15 s | Memory plugged beyond the boot's goes, and the balloon takes what the guest does not use | Waits until the balloon is empty and the memory is back |
| 180 s, or sooner where another start needs its room | It sleeps: it is saved to the checkpoint volume and its VMM ends | Waits until the VM has woken |
| 10 min with no session in it | It is shut down, its disk synced | Boots a VM |

A VM that holds no session is never saved: there is nothing in it to come back to. Nor is any VM of a keeper with no encrypted checkpoint volume; there a program that waits is asked to end where its room is needed.

## 4. The checkpoint volume

A saved VM's memory holds whatever its programs held, their keys among it. The VMM maps that file directly, so it cannot be encrypted by the keeper: the volume under it must be.

- **The setting.** `LOCUS_CHECKPOINT_DIR` names the folder an operator mounted the volume at, inside the Locus container. It is an absolute path no space sees, such as `/var/lib/cyfr-checkpoints`. It is the keeper's alone, and no role reads it.
- **The proof.** `internal/checkpoint` opens the volume's folder once and keeps it open. It asks the kernel which block device that open folder is on, and what that device is (`/sys/dev/block/*/dm/uuid`). It accepts a dm-crypt device, or one that stands on dm-crypt devices alone, such as a logical volume on LUKS. dm-verity and dm-integrity encrypt nothing and are refused. The store's own folders, and each VM's, must be on that very device and mount: anything mounted below the volume is refused, a folder of the same device too. What the keeper does there it does from the folders it opened and proved, so what is mounted at a path meanwhile, the volume's own among them, is neither read, written nor emptied. A signed checkpoint is taken back unless its four files are found at their paths, each on the volume. The VMM's space is not built on another folder than the one proved, nor on one with anything mounted in it. It is asked at the keeper's start, before each saving and before each waking.
- **No proof, no writing.** Without the setting, where the proof fails, or where the keeper cannot read what a checkpoint is bound to, it says so in its log and saves nothing.
- **Size.** Before freezing the guest, the store reserves space for its boot memory, its plugged memory rounded up to whole slots plus 256 MiB for scattering, its VMM state and its manifest. A reservation credits the blocks the VMM has already written because the volume counts those blocks as used. Admission leaves an eighth of the volume free. The reservation lasts through a successful save or until the partial files have been discarded and the VMM has stopped writing.
- **Backups.** The volume is apart from the kept homes, so no backup of those holds a checkpoint. It needs none of its own: no checkpoint outlives the keeper that wrote it.

```text
<volume>/machines/<uid>-<random>/   0700, the VM's uid's: memory, vmstate (0600), which its VMM writes
<volume>/manifests/<person>-<n>/    0700, the keeper's: manifest.json, manifest.mac (0600)
```

The keeper holds no capability over files, so what the VMM writes is the VMM's uid's. The VMM's space is given its own folder of `machines/` and nothing else of the volume. The keeper trusts nothing of what a VMM left there: it follows no link, waits for no pipe, reads no file past the size it may be, and removes whatever stands there but what is mounted, which it neither changes nor empties.

## 5. What a checkpoint is bound to

`manifest.json` is authenticated under a random key drawn at the keeper's start and kept nowhere. Nothing of a checkpoint is given to a VMM until its code verifies and every line equals what the keeper finds at that moment:

- the athanor, the kept homes and every session: its spawn, subject, kind, home and pack digest;
- the disk's **incarnation**, the uuid its filesystem was made with, and a digest of the disk's extents, holes and size;
- the digests of `memory` and `vmstate`;
- the image's digest, which covers the VMM and the guest's kernel, the host's kernel and processor, and the VM's configuration;
- the VM's own name (§9), the guest's boot, the keeper's boot and the checkpoint's **sequence**.

The incarnation, the sequence and whether the checkpoint may still be resumed are in the disk's own record (`home.Disk`), written and synced by the keeper.

**A checkpoint is resumed once.** The record says it is spent before any VMM is started with it, and its files are removed once that VMM has mapped them. Whatever fails after that, it is never tried again. Removing one is tried again a few times where it fails. A VM that runs on while its checkpoint may still be resumed, or is still signed, sleeps no more; one that ended is not released, and its person's next VM waits until the keeper starts again. An image whose incarnation is not the record's starts no VM.

## 6. To sleep

One goroutine per VM takes it to sleep and back (`internal/serve/machine_sleep_linux.go`), so one VM is never saved and woken at once.

1. The host holds what it would send. The guest freezes every program's group and holds what they wrote.
2. Both sides count each stream's bytes until they agree that nothing is on its way.
3. The VM's route is closed. The guest syncs and freezes the person's disk, and expects its connections to end.
4. The VM is paused and written whole, within one minute.
5. The record takes the next sequence, the manifest is published whole or not at all, and the record then says it may be resumed.
6. The VMM is asked to end by `SIGTERM`, and counts as a saved one only if that is what ended it. It is reaped, its route and group go, and the ledger lets its room go.

**Work that comes first wins.** So does the VM's end, which waits from step 4 on until what was written is whole or gone, so no VM is released with a checkpoint left behind. A VMM that ended by itself, and not as the keeper ended it to sleep, is such an end. Before step 6 work has the VM go on as it was, from whichever step it reached; the VM's end lets nothing of it go on. A step that fails has it go on too, and that VM is not tried again until it has had work: until then its programs are asked to end where their room is needed. A guest that held its programs and does not confirm that they go on ends its VM.

A session's streams to its role stay open while its VM sleeps. The session is told nothing.

## 7. To wake

1. All the memory the VM may hold is reserved, in its turn among the starts that wait. Where there is none within a start's wait, the work that came is refused and the VM sleeps on.
2. The manifest, every digest and the record are verified, and the record says the checkpoint is spent. The VM's end cancels verification and prevents the checkpoint from loading.
3. A new VMM, with a new route that allows nothing yet, loads the checkpoint and stands still.
4. The guest goes on with every program frozen. The host gives it fresh entropy, the time and its card's address. The guest credits the entropy, reseeds its generator and proves it by an HMAC under that entropy over bytes it drew after.
5. The control, memory and stream connections are made again, and each stream goes on from the byte it was at.
6. The route allows what the sessions may reach. The guest's keeper speaks again and releases every session that was released while the VM slept or as it woke. The host waits until each is released, its whole group gone, not only its first process.
7. The programs go on.

Outside a rest the host asked for, the end of the control or memory connection ends what it always did.

## 8. What ends a VM asleep

| What | Outcome |
|---|---|
| A checkpoint that is corrupt, spent, or not of what is there now | The VM ends, and every session in it. The keeper's log says why, and the next session boots the disk |
| A disk's removal, or the keeper's end | The VM ends and its checkpoint is removed. No VMM is started |
| The end of the home's credential it was made under, gone or changed (§1, [Security](../SECURITY.md)) | The VM ends and its checkpoint is removed, on its way to sleep or back too, before a program of it goes on. The next session boots the disk |
| A session's release | That session ends at once and its programs never run again. The last one's release ends the VM |
| The guard's loss | Nothing: a VM asleep has no route |

A session that ends with its VM exits by `SIGKILL` with no memory cause. The reason is in the keeper's log alone: the keeper protocol carries no word for it.

A home and its Locus are of one release. Where they are not, the home reaches no Locus and its log says why, a build and a program are refused with that reason, and Locus's log names the home once.

The keeper says with each exit whether it made the end itself, as it released the session, lost the guard or ended the person's VM: only where the process had not ended by then. An end that the keeper made is no crash of the program. Each crash of a program within 10 minutes makes its next start wait longer, 1 second after the first and 16 from the fifth on, and none refuses it: whether it is started again is its home's to say. The wait is for programs that are started by themselves, such as a tool server: a person who opens a terminal again after a crash waits for nothing. One that has its VM hang is ended by the keeper and not counted. A program that takes none of its input for 5 seconds is released at once, and what else ends it meanwhile counts.

A process that writes a line longer than 1 MiB is ended for it, and its home hears only that it ended: whoever waited is told that the program stopped, and the reason is with the keeper alone.

A session does not outlive the keeper.

## 9. What is said of a VM

A home that finds a session of its where it left it cannot tell by that whether the VM is the one it was. So the Locus signs what each VM is, with the Ed25519 key its homes know it by (§1), and the home goes by that ([Opus](opus.md) §4.17).

- **What is signed** is a label and the facts, one on each line (`internal/wire/attested`, `locus_backends.json`): the home, the athanor as that home knows it, the disk's identity, the sequence of its last checkpoint, which VM it is, what the Locus is called, the start of the backends service that asked, the opening of the home it asked for, and what that home drew for this one question (`nonce`).
- **Each VM has a name of its own** (`vm_id`): 128 bits that the keeper draws as it boots. It is in the VM's checkpoints, so one that slept has it still, and every other VM of the disk has another, whether or not a checkpoint was made between them.
- **The keeper alone can.** It holds the key, reads the disk's identity and sequence from its own record, and names the VM. The backends service asks for the VM of a session, names itself, the opening and the nonce, and carries the answer. It can make none.
- **It is of a VM that runs.** The answer to an `open` has it as `vm`, once the VM is awake. The report of an owner in a `status` has it where the VM runs, and wakes none: of one asleep, or on its way there or back, nothing is said. Where there is no VM there is no `vm`. If the process had ended before anything was said, the `open` is answered with the status `ended` and no `vm`: nothing is given to it, and only what a terminal showed is read ([Opus](opus.md) §4.17). If the keeper cannot say, the `open` is refused as `unavailable` and nothing ends.
- **No signature is good for another.** One for another home, athanor, start of the service, opening, or question does not verify, so the service that carries it can tell nothing twice.

## 10. Verification

| Claim | Where |
|---|---|
| What a home is known by, how soon that is over, and who is asked meanwhile | `internal/homekeys` |
| Two homes whose people have one id: a disk, a VM, packs, a report and an end each | `internal/serve/homes_apart_linux_test.go`, `internal/home/homes_linux_test.go` |
| Two homes at the builds and the backends role: keys, nonces, sessions, output, and an end that is one's alone | `internal/builds/homes_test.go`, `internal/backends/parts_test.go` |
| Two homes' programs on one real Locus: apart in all they keep and are told, and one's end within 5 seconds with the other's going on | `tests/locus-backends-image/homes.py` |
| The same of two homes' builds, and of two people's VMs | `tests/builder-image/isolation.py`, `tests/locus-backends-image/vm.py two_homes_in_vm` |
| Which volumes are taken as encrypted | `internal/checkpoint` |
| Sleep, waking, single use, tampering, releases, room | `internal/serve/machine_sleep_linux_test.go` |
| The order of seed, connections and thaw in the guest; streams byte for byte across rests | `cmd/cyfr-guest/rest_linux_test.go` |
| A VM's end with the credential it was made under: asleep, being saved, waking, booting and running | `internal/serve/homes_machine_linux_test.go` |
| What is signed of a VM, as both ends have it | `internal/wire/attested`, `internal/wire/locusbackends`, `locus_backends.json` |
| Whose VM is attested, when it is, that asking wakes none, and that another VM of the disk has another name | `internal/serve/attest_linux_test.go`, `internal/backends/attest_test.go` |
| The ledger's reservations | `internal/admission/sleep_test.go` |
| A real VM on a real dm-crypt volume: no process or group while asleep, no plaintext under the volume, programs where they were, and the Locus's word for it before and after | `tests/locus-backends-image/vm.py sleeps_and_wakes` |
| The same for another's room, a tampered checkpoint refused, and the next VM said to be another | `tests/locus-backends-image/vm.py sleeps_for_anothers_room` |
| A real VM asleep and one that runs, over within 5 seconds of the credential's end, the disk whole | `tests/locus-backends-image/vm.py ends_with_its_homes_secret` |
| A volume that is not encrypted | `tests/locus-backends-image/vm.py unencrypted_saves_nothing` |
