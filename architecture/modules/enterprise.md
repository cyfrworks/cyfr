# Enterprise: many homes on one node

> **Path:** `enterprise/` · **Layer:** Hosting (Fair Source) · **Language:** Go · **CI lane:** `kernel-fortress.yml`
>
> **Related:** [README](../README.md) · [Architecture](../ARCHITECTURE.md) · [Security](../SECURITY.md) · [Verification](../VERIFICATION.md) · [cyfr-host](cyfr-host.md) · [Teller](teller.md) · [Arca](arca.md) · [Opus](opus.md) · [Prism](prism.md)

## 1. Purpose and non-goals

Enterprise is the multi-home hosting daemon: `cyfr-hostd`, the single long-lived process on a hosting node. One machine hosts many homes, and each home has the same isolation footprint it would on a private server: one `cyfrd` process, one `cyfr-teller` process, and one dedicated directory tree on disk, in the node's one Locus by a credential of its own.

**Owns**

- Routing from hostname to a home's socket, plus TLS termination for those hostnames.
- Each home's lifecycle: waking on demand, draining when idle, and restarting after a fault.
- Each home's host isolation boundary: directories, two dedicated UIDs, cgroups, and sockets.
- Starting each home's `cyfr-teller` on demand, and giving and taking the credential the home and the node's Locus know each other by.
- The operator commands for creating, managing, and removing hosted homes.
- The relay between a home and the hosting group's object storage, and the operator's key to that storage.
- Moving a home from one node of the hosting group to another, having one node stand by for a home of another, and which nodes this one trusts.
- Being the external rollback witness of each hosted home (§4.8).
- Which node of the group a home's virtual machines run on, and when a node's machine may be taken away (§4.9).

**Never owns**

- **Home content.** `cyfr-hostd` is strictly **content-free**: it inspects only the request's hostname, parses no body, stores no path, query, or header, and holds no session, keyring, or signing key belonging to any home. It holds the operator's key to the group's object storage and relays a home's bytes to it unread. The one thing it reads there is a home's claim, which names a home and nodes, and nobody and nothing in the home.
- **Home decisions or cards.** It admits no operations and renders no cards. After a declared restore, each affected person receives their own `News`, raised by `cyfrd` through Sanctum and shown only to that person once they sign back in. `cyfr-hostd`'s tables never name a person, an athanor, or a thread.
- **Home-internal schema or multi-tenancy inside `cyfrd`.** It owns no tables inside a home's database and introduces no multi-tenant branches into `cyfrd`: the same `cyfrd` binary runs self-hosted and hosted, serving only the single home named in its description ([cyfr-host.md](cyfr-host.md)).

## 2. Layer, language, binary, and dependency rules

`cyfr-hostd` lives in an isolated Fair Source Go module at the hosting layer so no Apache-licensed component can depend on it.

| Property | Value |
|---|---|
| Language | Go |
| Source | `enterprise/` (standalone Go module); binary at `enterprise/cmd/cyfr-hostd` |
| License | Fair Source, per `FAIR_SOURCE.md` at the repository root; every file carries its SPDX header |
| Image | `cyfr-enterprise`, containing `cyfr-hostd`, `cyfrd`, and `cyfr-teller` |
| Layer | Hosting (top-level; no other layer references or depends on it) |

Package layout under `enterprise/`:

```
enterprise/
  cmd/cyfr-hostd/      main: serve, and the operator's subcommands
  internal/store/      hostd.db
  internal/identity/   the node's key, and the messages nodes sign with it
  internal/route/      listener, TLS, Host → socket
  internal/homes/      state machine, spawn, drain, fault backoff, the teller's start
  internal/control/    the description it writes and the status lines it reads
  internal/operator/   the operator's commands: of homes, of nodes, of transfers and of standbys
  internal/homesock/   a socket one user is answered at, and the frames on it
  internal/locusdir/   the folder the node's Locus and the homes find each other in
  internal/replica/    object storage: S3, its probe, the relay to each home, the claim
  internal/letters/    what one node tells another by the bucket: signed, and read by a pinned key
  internal/transfer/   a home's way from one node to another, and what the two say to each other
  internal/standby/    a node that stands by for another's home: custody, the watch, the takeover
  internal/witness/    the rollback witness of each home: its socket, and how far the home has come
  internal/place/      which node a home's virtual machines run on: its socket, and what the nodes say
  internal/places/     where a home keeps something on other nodes, and who signed it over, beside its claim
  locus.compose.yml    how an operator runs the node's Locus
```

**Allowed dependencies:** Go's standard library, `golang.org/x/sys`, `golang.org/x/crypto/acme`, and one pure-Go SQLite driver.

**Forbidden dependencies:**

- Any import of CYFR's Apache-licensed Go code (`apps/codex`, `apps/locus/keeper`).
- Any generated operation client: a `cyfr-hostd` capable of constructing requests to a home's API would cease to be content-free.
- Any dependency on `enterprise/` from `crates/`, `web/`, `apps/`, or `contracts/`. The license boundary check (`tests/license_boundary_test.py`, `scripts/ci/license-boundary.py`) enforces this boundary.

**Deployment mode:**

- **Default:** `cyfr-hostd` runs as a host service installed from the image. It has no access to the machine's container engine: the operator runs the node's Locus, from the compose files the image has (§4.6).
- **Override:** Run `cyfr-hostd` inside the `cyfr-enterprise` container, on the machine's own network, with its root and the Locus folder mounted.
- In either mode, `cyfr-hostd` retains only the capabilities needed to bind its ports, change a child's UID, own home directories, and manage cgroups, and it never runs home code inside its own process.

## 3. Public contracts and owned state

### 3.1 `hostd.db`

`hostd.db` is a single SQLite file under the hosting root, opened exclusively by `cyfr-hostd`. It stores no data that a home uses for authorization or application decisions. It carries its layout's number. A release refuses a file of any other layout, and one that holds something and carries none, before it changes a byte, a mode, or a journal of it.

| Table | Columns | Holds |
|---|---|---|
| `homes` | `id`, `host` (unique), `state`, `uid_cyfrd`, `uid_teller`, `folder`, `next_wake`, `activation`, `node_id`, `reported`, `leased`, `declared`, `held`, `replicated`, `witness_generation`, `witness_authority_rev` | One row per home on this node; `reported` holds an operator-only fault hold across restarts; `leased` is how long a lease the home did not give back may stand, `declared` a restore its next opening runs, `held` a home that was put back and whose restore is not declared, and `replicated` a home kept in object storage as well (§4.8); the last two are how far the home has come, as this node knows it as the home's rollback witness: two numbers, none below zero, that no statement lowers. |
| `nodes` | `id`, `public_key`, `dials`, `address`, `kvm`, `capacity_bytes`, `available_bytes`, `cpu_capacity`, `active_vms`, `reserved_bytes`, `hibernated_vms`, `hibernated_bytes`, `kept_disks`, `disk_free_bytes`, `state` (`ready`, `draining`, `offline`), `report_epoch`, `reported_at`, `held` | One row per node of the hosting group that this node's operator trusts. One that is `held` is not trusted before they say so again: `hostd.db` was put back (§4.7). `public_key` is the 32-byte Ed25519 key pinned by `node trust`, and `id` is worked out of it. The rest is what the node last reported of its own capacity, as totals, none below zero. A report that arrives after a later one is passed over, and so is one of the same moment that says something else. A report makes no row and changes no key. `dials` is where the node's `cyfr-hostd` is asked, as this node's operator typed it: no report changes that either. `address` is the host at which homes of other nodes dial its Locus. |
| `credentials` | `home_id`, `node_id`, `by_node`, `term`, `epoch`, `live`, `opening`, `silent` | One row per home and node where the home is, or was, known to the Locus of a node that is not its own; both nodes have it. On the node where the home is known, `by_node` says whose word counts for the home there and for what it keeps. It becomes another only by what the node it names has signed, or by the operator of the node where the home is known (§4.9). `term` counts there how often that became another's, and `epoch` what is said within a term; the node that has the home has the two as it was told and as it said last. `opening` is the last opening of the home that `by_node` said is its own, and `silent` is set where it has yet to say one since its word came to count without it. The row is never deleted: within a term `epoch` only rises, is on the disk before anything is said or done by it, and stays when the credential has ended and when the home is removed. On the node that has the home, the rows are the list of where the home may keep something. A home that comes brings that list with it, and a row of it is deleted only once the other node has said that nothing is left there. The secret is in neither. What of the home is there, for whom, and how many is written down nowhere. |
| `pool` | `drain` (`ready`, `draining`, `drained`), `report_epoch` | This node itself, as one that runs virtual machines. |
| `run` | `number`, `misses` | Which opening of this file was the last, as `hostd.run` beside it says too. `misses` is set where it was put back, until this node has looked for the homes that are on the one of two nodes and are the other's by their claims (§4.7). |
| `transfers` | `id`, `home_id`, `host`, `from_node`, `to_node`, `state` (`preparing`, `draining`, `shipped`, `handed_off`, `claimed`, `routed`, `done`, `abandoned`), `predecessor_generation`, `claimed_generation`, `kid`, `without_programs`, `started_at`, `restored` | One row per home transfer, on each of its two nodes (§4.8); a unique index holds each home to one that is neither `done` nor `abandoned`, and neither of those is ever left. A row is never deleted. `kid` names the import key the keyring is sealed to, and `without_programs` is the operator's word that retained program directories stay behind. Where a home's state and its transfer's change together, one transaction writes both. An unfinished transfer resumes from its recorded step after a restart, but not one that `restored` says is from before `hostd.db` was put back: what the home is by now takes its place (§4.7). |
| `standbys` | `id`, `home_id`, `host`, `primary_node`, `standby_node`, `state` (`naming`, `named`, `clearing`, `standing`, `taking`, `leaving`, `taken`, `cleared`), `kid`, `holds_generation`, `holds_revision`, `now_generation`, `now_revision`, `covers_generation`, `seq`, `witness_seq`, `pinned_version`, `started_at`, `restored` | One row per home that a node stands by for, on each of the two nodes (§4.8); a unique index holds each home to one that is neither `taken` nor `cleared`, and neither of those is ever left. A row is never deleted. `holds_*` is what the standby has imported of the home's Teller and `now_*` what that Teller keeps, each by its floor and its revision; `covers_generation` is the last opening of the home's claim that `now_*` was so after, and `seq` counts each change of the two. `witness_seq` counts in the same way what was said of how far the home has come. `pinned_version` is the version of the claim that a takeover replaces, and is there exactly while the row is `taking`. `kid` names the import key the standby waits by. No sealed byte is in it. |

**Whether it was put back is not in it.** `hostd.db` is one of the paths that a restore puts back. It then says what was so before, and cannot know that. So it carries a number (`run`), and `<root>/hostd.run` beside it (`0600`), which no backup has, says the same one. Whoever opens `hostd.db`, the daemon or a command, holds it alone, and gives both another number each time, before anything else is done with it.

- **The number is looked for in the bytes of `hostd.db` alone,** before SQLite opens it. What SQLite keeps beside the file, its log above all, is of the one that was left here, and is still there after a crash. Beside another file it would be written into that, with the number in it. So where the number is not found, what is beside the file is put out of the way first (`hostd.db-wal.before`), and is never read into it. The number is written into the file itself as it is given, on a page of its own, so no log holds it afterwards.
- **If the two agree,** this is the `hostd.db` that was left here. **If they do not, or there is no such file, it was put back,** and every home in it and the trust in every other node is held (§4.7). Whoever finds that out says so and what is held: `cyfr-hostd` in its log, and a command beside its answer. That is so whether or not anybody said that a restore begins.
- The homes are held in the transaction that writes the new number. If the same backup is put back once more, it brings its own rows and its own number, so it is found out again, and what was declared since counts for nothing.
- While the numbers change the file says both, and `hostd.db` has either. So an end at any point is found out by the next opening as what it was: a machine that is well is never taken for a restored one, nor the other way about.
- A `cyfr-hostd` in whose hands the file is replaced, by renaming or by copying over it, writes nothing any more, says so, and leaves the file as it was put there. It ends as failed, and the next one finds out the rest.
- A copy of the whole of `<root>` with `hostd.run` in it, and a volume that was put back as a whole, are not to be told from the one that was left. Whoever puts one back deletes that file before `cyfr-hostd` starts, as README says. `node parts` does not list it.
- A copy that was made of `hostd.db` while a `cyfr-hostd` had it open has the number of that opening. Put back before the next opening, it passes for the one that was left. So a machine is stopped before it is backed up, also where the backup is a snapshot of its volume.

**The node's identity is not in it.** A node is known to the others of its group by an Ed25519 key in `<root>/node.key`: a file of mode `0400` that is made once, whole or not at all, is refused under any other mode, owner, or content, and is never replaced. A snapshot carries `hostd.db` and never `node.key`, so a copy of a node's database is not that node. A message between nodes is signed whole (sender, recipient, kind, subject, and body) in one canonical form, and is refused unless the key pinned for the sender it names signed it for this node. Nodes speak so while a home moves and while one stands by for another's (§4.8), and where one runs another's virtual machines (§4.9). The node's id, by which a home's claim names it, is the first 16 bytes of a SHA-256 over its public key.

### 3.2 A home's directory layout

Each home gets an isolated directory tree whose permissions separate `cyfrd` from `cyfr-teller`:

```
<root>/homes/<home_id>/        owned by root, mode 0711: siblings, as cyfr-host.md §4.1,
                               so neither uid passes through a folder of the other's
    loci.json                  root, 0444, only on a node started with --place, while the home
                               is open: whose word its teller takes (§4.6)
    home/                      uid_cyfrd, 0700: home.db and its log, blobs/, reserve, lock, and
                               home.db.aside while one that is behind is set aside (§4.7)
    teller/                    uid_teller, 0700: keyring.json, floor, policy.json
    import.bundle              root, 0600, only while an import into teller/ is not over: what it
                               is of, sealed to the key in that folder (§4.7)
    incoming/                  uid_teller, 0700, only on a node that stands by: where the next
                               of those arrives, before it takes teller/'s place
    run/                       home group, 1770: admin.sock (cyfrd, 0600),
                               http.sock (hostd's listener, handed to cyfrd),
                               teller.sock (the teller's), replica.sock (hostd's, 0600, given to
                               uid_cyfrd), witness.sock (hostd's, 0600, given to uid_cyfrd),
                               place.sock (hostd's, 0600, given to uid_cyfrd), on a node started with --place
```

Each home receives two dedicated UIDs used by nothing else on the node and a separate cgroup for each of its two processes (constraining memory, process count, and CPU weight).

### 3.3 The hand-off to `cyfrd`

The process-control protocol is defined in [cyfr-host.md](cyfr-host.md) (§3.2 to §3.4, §4.5) and pinned by `host_control.json`, which both `cyfr-hostd`'s fake home and `cyfrd`'s fake host read.

| Descriptor | Content |
|---|---|
| 3 | The home description as a single JSON document read once: home ID, directory path, hostname, Teller socket path, where its Locus has its runs, its builds and its programs, with the file that says who that is and the secret the two share, resource limits, for a home kept in object storage the relay's socket, this node's id, the id of the node that stands by, and, where this node takes the home over, the version of the claim in whose place it does; the socket of its rollback witness, which every hosted home is told of; and, on a node that places homes, the socket it asks for a place at. Never passed via environment variables or CLI arguments. |
| 4 | The `HomeSocket` listener (`http.sock`), bound by `cyfr-hostd` before spawn so requests arriving during wake queue in the socket backlog. |
| 5 | The status pipe, carrying one JSON object per line from home to `cyfr-hostd` only: `ready` (with activation), `busy`, `idle` (with next wake), and `exit` (with next wake and highest generation). |

To drain a home, `cyfr-hostd` sends `SIGTERM` and nothing else. A home whose status pipe loses its reader drains and exits `0` on its own (§4.4). `cyfr-hostd` handles process exit codes as follows:

| Exit | `cyfr-hostd` action |
|---|---|
| 0 | Leaves the home closed until a request, a due wake, or an operator command arrives. |
| 70 (fault) | Restarts on demand, subject to exponential backoff. |
| 75 (lease held, Teller did not answer, or object storage did not acknowledge in time) | Retries. |
| 76 (another node has the home) | Does not restart; reports it to the operator. |
| 78 (refused by description, schema release, restore barrier, or floor) | Does not restart; reports the failure to the operator. |

### 3.4 Teller

Per [teller.md](teller.md) §2.1, `cyfr-hostd` starts `cyfr-teller` on demand beside `cyfrd` under its own UID and cgroup. A client that finds the socket absent retries for up to 5 s.

```
cyfr-teller --dir <root>/homes/<home_id>/teller --socket <root>/homes/<home_id>/run/teller.sock --home-uid <uid_cyfrd> \
    --locus-identities <locus-dir>/public/locus.json
```

Exit `0` signals an idle exit; exit `78` signals a refused configuration, which `cyfr-hostd` reports to the operator. `cyfr-hostd` keeps a `cyfr-teller` running beside every open home and restarts it cold whenever it exits `0`, matching Compose's `restart: always` behavior. A cold `cyfr-teller` has loaded no keys yet. The last option is there where the node has a Locus (§4.6): Teller seals a disclosed secret to no key that this Locus did not sign for ([teller.md](teller.md) §4.6). On a node started with `--place` it names the home's own `loci.json` instead, whether or not the node has a Locus.

### 3.5 Operator commands

These subcommands expose host-level home management directly and through `cyfr`.

Each is of the hosting that `--root` names, `/var/lib/cyfr-hostd` where it is not given. Where no `cyfr-hostd` has served homes yet it is refused, and not answered as by a hosting without any.

| Command | Action | Guard |
|---|---|---|
| `cyfr-hostd home create --address https://<name>` | Allocates UIDs and directories, inserts the row as `closed`, and prints the home ID and a setup link. | Hostname is unused; node has capacity. |
| `cyfr-hostd home setup-link <id>` | Prints a fresh setup link and invalidates the previous one. | State is not `barred`, `moving`, `standby`, or `removed`. |
| `cyfr-hostd home open <id>` | Wakes the home. | State is not `barred`, `moving`, `standby`, or `removed`. |
| `cyfr-hostd home close <id>` | Drains the home; the next request or due wake reopens it. | — |
| `cyfr-hostd home replicate <id>` | Keeps the home in the group's object storage as well from now on (§4.8). Closes it once, opens it claimed, and answers when a whole copy is there. If it neither opens nor was claimed, it is as it was. | `serve` was started with `--replica-bucket`; a `cyfr-hostd` serves the homes. |
| `cyfr-hostd home transfer <id> --to <node> [--without-programs]` | Has the home go to another node (§4.8), and prints the transfer's id once it is written down. It goes on by itself from there. | The home is kept in object storage, this node owns it, and nothing holds it; the node is trusted; the home's programs keep nothing here, or `--without-programs` says that it may be deleted; no node stands by for the home; a `cyfr-hostd` serves the homes. |
| `cyfr-hostd home remove <id>` | Has what the home's programs keep on other nodes be deleted there where this node owns the home (§4.9), then deletes what object storage has of it where this node owns it, what its programs keep in the node's Locus, its directories, and finally its database row. A node that does not say that it is done is named, and all that is here of the home stays, `removed`, until the command is typed again; so do its disks where object storage does not take the removal. A node that knows the home by the word of one that did not sign it over to this one refuses, and is named with `node rebind` (§4.9). Of a home that went to another node, and has been open there by its claim, only what is here goes, once that node has said that it has the home, and that node is named (§4.7). A home whose keyring is here, and may be the last, by an import that was cut off is removed only by a second word: its hostname typed once more, or `--last-keyring` (§4.7). | State is `closed`, `barred` or `removed`; no active lease stands; the home is in no transfer, but for one by which it has been open on the other node, and no node stands by for it. |
| `cyfr-hostd home list` | Lists each home's ID, hostname, state, disk usage, and next wake time. A home whose folders do not read is in it all the same, with why in the place of its disk usage (`disk_bytes` is `null`, and `disk_why` says it). | — |
| `cyfr-hostd transfer list` | Lists each transfer, those that are over too: its state, and what it waits for or why it was given up, or why the home is `barred` here since it was done. | — |
| `cyfr-hostd transfer abandon <id>` | Has the home stay on the source, `closed`, or `barred` where it is held, and the target delete what it made for it. Prints what becomes of the home. | Typed on the source, before the home was handed off, or once the target says that it does not have it. Typed on the target, before the claim names that: of a home that is offered to it already the source is asked first (§4.8). A `cyfr-hostd` serves the homes, also while a restore is under way. Once the home was handed off the source has it back only as a takeover would: where the target does not say that it has the home, and the claim has stood still for 20 seconds (§4.7). If the target says nothing at all, it is done only by the home's hostname, typed at a terminal, or by `--yes`. Else what is here is `barred`. |
| `cyfr-hostd standby set <id> --to <node>` | Has another node stand by for the home (§4.8), and answers once the home's claim names it. Closes the home once. | As `home transfer`, but for the programs: what they keep here is not in object storage and is lost with this node. |
| `cyfr-hostd standby clear <id>` | Has no node stand by any more, and answers once the claim says so. The other node deletes what it made for the home, its keys too, and leaves what the home's programs keep there. The command says so before it is done. On the primary it waits 15 seconds for the copy to go. Where it has not, the answer and `standby list` there say what is still at the standby, why, and what is to be typed there, until it has gone, or until `node untrust` of that machine, as where it is gone for good: the standby takes the `dismiss` away last, and says `refused` with why it keeps its copy. Typed on the standby it does that there, and the primary clears its claim once it hears. What opens the home goes only by the rule of §4.7: where the primary does not say within 15 seconds that it has the home, all stays, the home is `barred`, and the answer names what leads out. The standby's row is `leaving`, and the primary is told, before anything is deleted: what is left goes by itself, also after a restart, and as the command is typed again, also while a restore is under way. Each time the claim is asked first, whichever of the two nodes ends the standby: a home that is this node's by then is let be. No transfer of the home here and no other standby begins before this one is over: whoever asks is asked to wait. | Object storage answers; on the standby, no takeover that began can still land; a `cyfr-hostd` serves the homes, also while a restore is under way. |
| `cyfr-hostd standby list` | Lists each standby, those that are over too: its state, whether the standby has the Teller's current files, and, on the standby, how long the claim has stood unchanged. | — |
| `cyfr-hostd standby takeover <id>` | Has the home be this node's, and answers once it is open here. | Typed on the standby; everything in §4.8's table holds. Or this node took the home over before `hostd.db` was put back, the claim names it and no node that stands by, and the Teller's files are here (§4.7). |
| `cyfr-hostd node bar <id> …` | Closes the homes named and holds each while its files are put back, and the others go on (§4.7). | None of them is `moving`, `standby`, or `removed`. |
| `cyfr-hostd node unbar [<id> …]` | Asks for the claim of every home that is held, or of the ones named, and declares the restore of each that is not another node's by that. Prints them as `restore_barrier.json` has it, and names the others. | The home is `barred`, or `moving` and held. Without a name, one is, or another node is held, or there is no home at all. A home with a claim opens by what its Teller kept, and by no keys made anew: where its Teller says that nothing of that is here it stays `barred`. An import of that which was cut off is done again first (§4.7). A home of which no file is here has no restore to declare: it opens by what object storage has, and is named. One without its keys that is named is refused. Else it is told of beside those that were declared, holds up no other home, and no restore waits for it. A home that fails for a reason of its own holds up no other either, and is named at the end: it is `held` still. |
| `cyfr-hostd node identity` | Prints this node's id and public key. | — |
| `cyfr-hostd node trust <id> <public-key> [--at <host:port>]` | Pins the key of another node, and where it is asked for room (§4.9). | The id is that of the key, and not this node's own. |
| `cyfr-hostd node untrust <id>`, `node list` | Takes a pinned node away, and with it what its homes are known to this node's Locus by. What homes keep here by that node's word stays, and nothing that it signed gives it to another any more: each such home is named, for `node rebind`. `node list` lists the nodes, each with its room, its virtual machines and disks, and how long ago it was heard. | No unfinished transfer is to or from the node, and neither stands by for a home of the other's. One that is `held`, since `hostd.db` was put back, goes whatever was under way with it (§4.7). |
| `cyfr-hostd node rebind <home-id> <node>` | Has a home of another node, which keeps something here, be placed here by the word of that node from now on, and by no other's (§4.9). What it runs here by the old one's word ends first. It is for where the old one did not sign the home over, or is trusted here no more, and also says whose something is that is kept here and of which nothing says so. | Typed on the node that keeps it; the node is trusted; the home was placed here before, or something is kept for it; it is not this node's own, and this node does not stand by for it, nor is it on its way here, but from that node (§4.9). |
| `cyfr-hostd node drain`, `node undrain` | Has nothing new come to this node, as one that runs virtual machines, or has it be as any other again (§4.9). | Typed on the node itself; it was started with `--kvm-listen`, or is drained. |
| `cyfr-hostd node drained <id>` | Prints `CYFR_NODE_DRAINED=<id>` if the node says, signed, that it is drained and nothing of any home is left on it. Its machine may be taken away then, and on no other word. | Typed on the node itself, it drains it: the node is draining, and has nothing (§4.9). Typed on another, it asks for that word and changes nothing. |

For a home that is kept in object storage, a setup link is made only under its claim and is there before it is printed; a node that does not own the home makes none (`76`). `cyfr-hostd` starts the home's Teller beside the command, which asks it for its floor: the claim raises the generation, which would otherwise hide that the home was put back.

A setup link is a credential: the home mints it via `cyfrd admin setup-link` under its own UID, and `cyfr-hostd` relays it to the operator's terminal once without retaining a copy.

## 4. Core mechanics and invariants

### 4.1 The home state machine

A home occupies one of eight states: `closed`, `waking`, `open`, `draining`, `barred`, `moving`, `standby`, or `removed`. The authoritative state lives in `homes.state` in `hostd.db` and is written and synced before `cyfr-hostd` acts on it. `barred`, `moving`, and `standby` are **held states**: nothing changes them except the specific event that ends them, and a restart of `cyfr-hostd` does not (§4.4). A `standby` home is another node's, which this one stands by for (§4.8): requests for it receive `503` with `Retry-After`, and nothing opens it but its takeover.

| Transition | Trigger | Guard and effect |
|---|---|---|
| `closed → waking` | Inbound request for its hostname, due `next_wake`, or `home open` | Not `barred`, `moving`, `standby`, or `removed`; below the node's open-home ceiling (otherwise returns `503` with `Retry-After`). `cyfr-hostd` binds the listeners and starts `cyfr-teller` and `cyfrd`. |
| `waking → open` | `ready` status line received and `/api/health/ready` responds on `http.sock` | The 15 s wake deadline covers the 10 s an opening may wait for Teller. A replicated home has 30 minutes more to fetch its file or finish a copy required to serve. Requests to a replicated home still opening after 15 s get `503` with `Retry-After`. `cyfr-hostd` records the activation. |
| `waking → closed` | Wake deadline expires without `ready`, or process exits | Queued requests receive `503`; the exit code determines follow-up action. |
| `open → draining` | Quiet window expires, `home close`, or stack shutdown | Quiet means no active connection through `cyfr-hostd` and the last status line is `idle`. `cyfr-hostd` sends `SIGTERM`; a home never closes itself unilaterally. |
| `draining → closed` | Process exits | `cyfr-hostd` stores `next_wake` and the generation, then stops `cyfr-teller`. A home exceeding the 40 s drain deadline (against its own 30 s bound) is killed and its lease lapses on its own. |
| `open → closed` | Process exits unexpectedly | Handled per §4.4. |
| `closed ⇄ barred` | Restore starts / restore is declared for that home | Every home of a `hostd.db` that was put back is barred as that is first opened (§3.1), and one that `node bar` names before its files are. A declared home's next opening consumes the marker before its Gate opens. |
| `closed → moving` | Transfer drain finishes on the source node (§4.8) | No request, due wake, or operator `open` can wake a `moving` home; requests for it receive `503` with `Retry-After`. |
| `barred → moving` | A transfer is known again that this node began after the backup it was put back from (§4.7) | Nobody opens it before it is known what the home is by now. |
| `standby → barred` | The home is this node's by its claim, which took it over before it was put back (§4.7) | By `standby clear`: nobody opens it before its restore is declared. |
| `standby → barred`, `removed → barred` | The node is to stand by no more, or was taking the home away as a backup was made, and nobody has just said that they have the home (§4.7) | What opens the home is here, and stays. |
| `→ moving` | The target node takes a home that is to come to it (§4.8) | Its hostname, users, and folder are reserved. |
| `moving → open` | The home answers on the target for the first time | Only the transfer starts it, once the home was handed off. If it ends before it answers, it is still `moving`. |
| `moving → removed` | The home is open on the target, by that node's word (§4.7), or does not come there after all | The copy on this node is deleted; object storage keeps what it has. What the home's programs keep here is deleted on the source alone. The row goes last (§4.9). |
| `moving → closed` | Transfer is abandoned and the source wins back the claim (§4.8) | Only after reclaiming may the source wake the home again. |
| `moving → barred` | The same, of a home that is held for a restore (§4.7) | Nobody opens it before its restore is declared. |
| `→ standby` | Another node appoints this one (§4.8) | The home's hostname, users, and folder are reserved, as for one that moves here. |
| `standby → open` | The home answers here for the first time, once `standby takeover` started it | Only the takeover starts it. If it ends before it answers, it is still `standby`. |
| `standby → removed` | The standby is cleared, by either operator | What was made of it here is deleted; object storage keeps what it has, and this node what the home's programs keep here. |
| `closed → removed`, `barred → removed` | `home remove` | Handled per §3.5. A home that is barred may have lost its files, and goes as any other does. A home that is `removed` and not all gone is removed by asking again, but not while a transfer or a standby of it is not over: what is left is taken away by that. Until its row is gone the node counts it as its own (§4.9). |

A request arriving for a `draining` home waits for the drain to finish, then wakes the home again. **Default** quiet window: 10 minutes; **override:** per node.

A home kept in object storage has its next copy there among what is due, and reports it as `next_wake`: 7 days after the last was made, however often it opened and closed or `cyfr-hostd` was restarted since, and within a day after that for what was too young to delete. It is `busy` until such a copy is there, so the quiet window does not close it in the middle of one (§4.8).

### 4.2 Wake and spawn

Waking a closed home follows four steps:

1. `cyfr-hostd` creates the listening sockets so subsequent requests queue in the backlog.
2. It starts `cyfr-teller`, then spawns `cyfrd` under `uid_cyfrd` inside its cgroup with no new privileges, file descriptors 3 to 5, and an empty environment.
3. `cyfrd` queries Teller for its floor, acquires its lease, runs its boot transition, and writes `ready` to descriptor 5.
4. `cyfr-hostd` forwards the queued requests.

The wake latency budget is 150 ms at p95, measured from the first byte of a request for a closed home to the first byte forwarded. Homes kept in object storage are outside it, since each opening writes a claim there first. Locus availability stays outside this budget: a home opens without waiting for Locus, and any runs wait or are refused per [opus.md](opus.md).

`cyfr-hostd` tracks only each home's next due wake timestamp, never what work is due. A closed home consists solely of its on-disk directories and one database row—zero processes and zero RAM.

### 4.3 Proxying

- `cyfr-hostd` selects the target home by hostname and forwards the raw byte stream to `http.sock`. WebSocket upgrades pass through unchanged and count as open connections.
- It strips every inbound `Forwarded` and `X-Forwarded-*` header (and request trailers), then sets the forwarded host, scheme (`https`), and client address (`X-Forwarded-For`, using the last valid IP from the local reverse proxy on loopback, falling back to the peer address) itself. A home trusts those headers from `http.sock` alone (using `X-Forwarded-For` exclusively for rate limiting, per [SECURITY.md](../SECURITY.md) §8.1 and [emissary.md](emissary.md) §4.1); nothing else is rewritten.
- **Bounds.** A client is the one that `X-Forwarded-For` above names, or in `terminate` mode whoever connected. Who counts as one client is the home's to say, which counts the same requests again: [emissary.md](emissary.md) §4.11.
  - One opening of a home is given 496 connections at once. At most 310 of them are WebSockets, and at most 124 are what one client asks and has no whole answer to yet. So whoever has all of both leaves 62 to what others ask.
  - A connection is a WebSocket once the home has answered `101`, and is no request of its client's from then on. How many of a home's are one client's is not bounded here: the home counts by itself, for each client, the sockets of whoever it does not know yet.
  - The listener has 8,192 connections at once, and the rest wait to be accepted. At most 5,120 of them are WebSockets, of all homes together, so that 3,072 are left for requests; and at most 1,280 of those are one client's, so that nobody keeps others from a home that is not theirs. Of those that are no WebSockets one client has at most 512, whichever homes they are for. In `terminate` mode those are the client's from the moment it connects, and one more is closed before the TLS handshake. From a proxy a connection is the client's whose request it has, until the request is over with all that was left of it.
  - What is past a bound is answered `503` with `Retry-After`, and of one client's 513th request nothing more is read.
  - What is left of a request's body once the home has answered or is gone, or the request was refused, has 10 s to come, or its connection is closed. A home's answer does not wait for it. Before that a body takes as long as it does.
  - An operator's proxy that names no client has all of them counted as one.
- Requests for an unknown hostname and requests for a removed home's hostname both return `421`.
- Request and response bodies stream directly; body size limits are enforced by the home.
- Access logs record only the home ID, HTTP status class, byte counts, and duration—never a path, query string, header, or body. A query can carry a credential: a provider returns a grant's `state` and `code` on `/auth/oauth/callback` ([prism.md](prism.md) §4.8).

### 4.4 Faults

- A fault inside one home terminates only that home's processes.
- `cyfr-hostd` restarts a faulted home only on demand, applying exponential backoff that doubles from 1 s to 60 s.
- `cyfr-hostd` never acquires, extends, or breaks a home's lease. A new activation claims a lapsed lease like any normal opening; if an existing lease is still held, `cyfrd` exits `75`.

**When `cyfr-hostd` itself stops.** Because inherited pipes cannot be reattached by a new process, `cyfr-hostd` adopts no running children across restarts. **Default:** supervised restart:

1. Every `cyfrd` and `cyfr-teller` started by `cyfr-hostd` runs as its child inside that home's cgroup.
2. When `cyfr-hostd` exits, each open home detects EOF on its status pipe reader, stops admitting work, drains within its 30 s bound, releases its lease, and exits `0`. Its `cyfr-teller` exits on its idle timer.
3. The host's service manager restarts `cyfr-hostd`. On startup, it reads `hostd.db`, inspects every home's cgroup, waits out the drain bound, and kills any stragglers (whose leases then lapse on their own). It resets only transient running states (`waking`, `open`, `draining`) to `closed`. Any home in `barred`, `moving`, `standby`, or `removed` keeps that state verbatim. Any unfinished `transfers` row resumes from its recorded step (§4.8).
4. `cyfr-hostd` resumes listening and wakes homes on demand as after any normal close.

From a user's perspective, open sockets drop, in-flight requests wait out the drain and wake cycle, and Prism reconnects and resumes. Two processes never serve the same home concurrently. This relies on [cyfr-host.md](cyfr-host.md) requiring a home to drain and exit when its status pipe reader closes. **Override:** a reconnectable per-home control socket that lets a restarted `cyfr-hostd` adopt running homes.

### 4.5 TLS

Each node runs in one of two TLS modes:

| Mode | `cyfr-hostd` listener | Certificates |
|---|---|---|
| `terminate` | Listens on port 443, terminates TLS, and forwards plaintext bytes. | ACME per hostname, or an operator-supplied wildcard certificate. |
| `behind-proxy` | Listens on `127.0.0.1:4001` over plain HTTP. | Managed by the operator's reverse proxy, which forwards requests with `Host` intact. |

In `terminate` mode, decrypted request bytes transit `cyfr-hostd`'s memory: keeping `cyfr-hostd` content-free is therefore an invariant enforced by its code, and a typed secret is sealed to Teller by Prism's trusted host before it leaves the device ([prism.md](prism.md) §4.7). TLS SNI splicing belongs to the Locus egress guard, not `cyfr-hostd`.

### 4.6 The node's Locus

A node has one Locus: a keeper and its egress guard, which every home of the node runs its reagents, builds, and programs in. It is no part of `cyfr-hostd`. The operator runs it, from a CYFR's own `docker-compose.yml` with `locus.compose.yml` laid over it (`/usr/local/share/cyfr/locus` in the image), so what confines it is written down once. `cyfr-hostd serve --locus HOST` names where the homes dial it, and `--locus-dir FOLDER` (`<root>/locus` by default) the one folder in which the two sides find each other:

```
<locus-dir>/                   root, 0711
    homes/<home_id>.json       0700/0400: what the Locus knows an open home by. cyfr-hostd alone writes it
    public/locus.json          0755/0444: who the Locus is. The Locus alone writes it
    identity/                  0700: the Locus's own seed
    private/                   0700: root alone enters it
        kept/<home_id>/        01773: what the home's programs keep: their people's disks, records, and packs
```

- **One credential an opening.** `cyfr-hostd` draws a home's secret as the home opens, writes it whole or not at all, and tells the home in its description. It takes the file away once the home has closed, before the next opening. The Locus then ends whatever it has of that home within 5 seconds, a sleeping VM among it, and nothing of any other home's ([ARCHITECTURE.md](../ARCHITECTURE.md) §5.7). A `cyfr-hostd` that starts takes away what an earlier one left.
- **Everything is by `(home, person)`.** Runs, builds, program sessions, disks, UIDs, packs, and VMs belong to one person of one home. A home names an athanor as it knows it, and the credential says whose it is, so no home can name another's.
- **One writer for each file.** The Locus says who it is in `public/locus.json` and names itself alone. Nothing else writes that file. Each home's `cyfrd` and its Teller read it, each for itself.
- **A Teller is told by root whose word to take, also of another node.** A home that may be placed elsewhere (§4.9) has its recipients' keys signed by that node's Locus, which is in no file of this machine, and its `cyfrd` cannot be believed about it. So with `--place`, `cyfr-hostd` keeps `loci.json` in the folder of each home that is open: the node's own Locus, as `public/locus.json` has it, and the pinned Locus of every other node at which something of the home is.
  - It is in the home's own folder, which is root's, and not in `run/`: there either of the home's users could make the file first while there is none, and Teller would believe it. Neither of them writes in the folder.
  - It is replaced whole, by a synced file of a name drawn for it and one rename, and is on the disk before the home is answered `placed`. If it cannot be written, the home is not placed there.
  - A node's Locus is out of it before that node is told that the home has left, as soon as nothing of the home is there, and as soon as the node is not trusted any more. The file goes as the home closes. Each opening begins with the node's own Locus alone, and does not begin if an earlier file is there still.
  - If it names nobody there is no file, and Teller discloses nothing. The same is so where a change to it fails, until the change is written.
  - Two Loci of one name and two keys are never both named. A node whose Locus has the name of another gets no home, and a name that the node's own comes to share is nobody's.
  - The node's own Locus is looked at every second, since it says who it is as it starts.
- **A home's processes find `public/` and nothing else.** They are users of the machine itself. The users programs run as make their own disks in `kept/`, so its mode lets anybody write there, and `private/` around it lets root alone reach it.
- **The Locus leads root nowhere.** It is root on the machine by its number, as `cyfr-hostd` is. It is given each part of the folder by itself, `homes/` to read alone, and never the folder. `cyfr-hostd` opens each part as a folder of root's own, works by that handle, follows no link, and refuses what is a link or another user's.
- **No number is two users.** What a Locus runs has the users 10001 to 49999 of the machine. `--first-user` and `--last-user` (50000 to 59999 by default) are refused where they meet those.
- **What is kept is sure only after the end.** A snapshot, a transfer's look at what is kept, and a removal each wait until the Locus can have nothing of the home any more: 5 seconds after the credential went, by a clock that nobody sets where the same `cyfr-hostd` took it away.
- **The home dials.** The machine listens for no Locus, and the guard keeps every run from the address the homes dial from.
- A home whose Locus is not there, or does not know it, opens normally and refuses runs, builds, and programs.
- A home's own share of the Locus's memory and processors is *(Not built yet)*: every home draws on the one pool, whose admission bounds each piece of work. Room that is promised to a home on another node has a bound for each (§4.9). Until then one home can hold every build slot, and two or three together can have the others wait, each time for a bounded while, for room for a request or an answer ([locus.md](locus.md) §1).

#### Workload placement

- **Routing and placement:** On a node started with `--place`, a home asks at `run/place.sock` for a place on another node of the group (§4.9), and is told in the answer where that node's Locus is and who it is ([opus.md](opus.md) §2). On any other node a home's description names one Locus, and all it runs is there. A Locus that a person brings for their own athanor, over a pinned or Tailscale transport, is *(Not built yet)*.
- **VM density and scaling:** Per-person workloads run on Firecracker microVMs placed across the KVM pool, combining VM hibernation, the keeper's `virtio-balloon` memory reclamation, and placement by free memory, so idle workloads consume minimal host RAM. Adding and removing machines is the operator's: `node list` says how much room there is, and `node drained` when a machine may go.
- **Egress protection:** Outbound TLS SNI splicing stays in `locus-guard`, keeping traffic inspection and egress enforcement inside the Locus boundary rather than `cyfr-hostd`.

### 4.7 Backup, restore, and update

Backup, restore, and update remain host-level `cyfr` commands. Each stops the stack cleanly: `cyfr-hostd` drains every home, waits for every process to exit, and stops.

- A snapshot captures each home's complete `home/` and `teller/` directories along with its retained program directories, `private/kept/<home_id>/` in the Locus folder. An import into a `teller/` that is not over has `import.bundle` beside it, which `node parts` prints too: without that the import does not go on (below). The snapshot is as sensitive as the homes it contains. It has no Locus credential: a home is given another at every opening.
- **A restore of the machine is found out, and not announced** (§3.1). Whatever `hostd.db` was put back, whoever opens it first holds every home in it: each is `barred` until its own restore is declared by `node unbar`, which has the home's `cyfrd admin restore-declare` do it. A machine that has nothing has nothing to hold.
- **Whose a home is by now is asked before it is declared,** whatever `hostd.db` says of it. It may have been put in object storage since, and be open on another node. So `node unbar` asks for the claim of each home, one that its row has in no object storage too, and the row is that of a home with a claim from then on. Where the storage does not answer the home stays held, and `node unbar` says so. A home that is another node's by its claim, or that is removed by it, is not declared: it opens here for nobody, stays `barred`, and no restore waits for it. A `cyfr-hostd` that is started with no object storage asks nobody, and `node unbar` says that. `home remove` of a home that is held asks first in the same way.
- **No other node's word counts either.** One that was trusted as the backup was made may be trusted no more since, or have lost what it keeps here to another (`node rebind`). So each is `held`: nothing that it says or signed is heeded, no home is placed at it, and the Locus knows no home by its word any more. `node list` shows them, and `node untrust` takes one out, whatever was under way with it as the backup was made. No home is handed to it then, and it stands by for none any more: the claim is written without it. What is here of a home that it was handed since opens for nobody, and stays until this node's operator says otherwise: nothing that it says of the home is heard. `node unbar` with no home named has the others be trusted again, once every home is declared or removed, and names them; `node trust` does so for one. A machine that has no home, and runs virtual machines for others, waits for that alone.
- **A home that was to go to another node is held too,** where it had not been handed over: it may be this node's again, with the files that were put back. It is `moving`, also where nothing had moved yet, and is declared as it is. A home that was handed over, that was to come here, or that this node stood by for is not held: it opens here only by its claim, with what object storage has.
- **Until all of that is over** no home is made and none is taken in from another node. A `cyfr-hostd` that starts meanwhile places no home elsewhere, runs none for other nodes, and goes on with no transfer and no standby: what is written down of those is from before. It does so once it is started again, which `node unbar` says. A home whose files are lost cannot be declared, and `home remove` takes it away, with nothing waiting for it from then on; but one that is this node's by its claim, and that its Teller can open, is declared nothing and opens by what object storage has of it. That is no restore: what a restore ends is what a home's own file from before the backup would bring back, and there is no such file here. The one in object storage has every revocation since but for what it had not acknowledged as the machine was lost, 15 seconds at most as in a takeover (§4.8), the keyring that is from the backup revokes and grants nothing, and `policy.json` is as the backup has it after a declared restore too. If the bucket was put back as well, nobody can tell: `node bar` and `node unbar` declare a restore of the home then, once it has opened.
- **No transfer and no standby is gone on with by what `hostd.db` says of it then.** Each that was not over is known to be from before (`transfers.restored`, `standbys.restored`), until that is settled. What the home is by now takes its place, as the table below has it. A home that is lost is got rid of in the same way while the restore is under way: `transfer abandon` and `standby clear` do that one step then, and nothing else goes on.
- If `hostd.db` was put back and a home that is removed is another node's by its claim, what it keeps in the node's Locus stays: it may be there by that node's word since.
- **What is here before a restore is deleted by what is on the disk,** and not by `hostd.db` alone, which may be damaged or gone: a folder in `homes/` is a home, and so is each that `hostd.db` has as this node's own, whatever became of its folder. So nothing that a home's programs made since the backup outlives the restore.
- **Whose programs something in the Locus is of, `hostd.db` alone says,** and no file that is left of a home here. It says so where it is the one that was left here (`hostd.run`). A home is this node's own by its row, unless that is `moving`, `removed` or `barred`, or another node stands by for the home: then it may be another's by now. It is another node's where this one stands by for it or awaits it, where its programs are here by that node's word (`credentials`), or where it went from here by a transfer or a takeover that is over, and has not come back. Of every other nothing says whose it is, and of none does where `hostd.db` is damaged, gone, or was put back: one that somebody has made anew since knows no home either.
- **Where nothing says whose it is, a restore does not go on.** `node parts --on-disk` prints no list then. It names each such folder, and its operator says by `--ours` and `--theirs` what the homes are, which the other nodes' `home list` shows. What is another node's stays as it is: it is in no list of what is deleted, and nothing of the backup is put over it, which may have the home from when it was here. `--stays` prints those places for that, whether or not a folder is there, and asks of the homes of the backup too. The steps in the README leave them out.
- `node parts --on-disk` lists it, with whatever else is beside a home's folders, as `run/`, and `node stop` answers there too. A home may have other users by the backup than now, as one that left the node and came back since, and does not open over a folder that is of any others. Where a `cyfr-hostd` was killed its homes may run on for as long as they have to drain, and would write among what is put back. So both first end whatever is left of them, and hold `hostd.db` meanwhile, so that none begins; the second has the Locus know none of this node's homes any more, and waits until it has ended what it had. A snapshot does not have what a home keeps here that this node only stands by for.
- **One home alone** is restored with `node bar`, its folders, and `node unbar`, while the others go on. `hostd.db` is not put back then. If its files are put back without that, its witness has it refused (§4.8).
- A home that is kept in object storage is restored on the node that had it: its claim names that node, by the key in `node.key`, which no snapshot has. On a machine with another key it is another node's, and exits `76`.

**What a home is by now** (`internal/restored/`). It is asked of three things, and of nothing else: whom the home's claim names, whom this node itself signed the home over to beside that (§4.9), and which of the two nodes of the row this one was, if there is a row of a transfer or a standby from before the restore. A home that came by that row and was open here since was here, and is not to come, where another node has it by its claim. What this node signed before the last opening that it knows of is of an earlier stay, and counts as nothing. Nor does it where the home is on its way back (8): the claim offers it to this node by a later opening than the one that it was signed over after. X is any other node, whichever one the row names. A home that was here alone is one with which nothing was under way.

| | The claim names | This node signed it over to | The home | So it is |
|---|---|---|---|---|
| 1 | this node | nobody | was here | this node's |
| 2 | X, or a node after it | X | was here, was to come, was stood by for | X's |
| 3 | this node, and offers it to X | X | was here, was to come, was stood by for | offered to X |
| 4 | X | nobody | was here | another's by the claim alone |
| 5 | this node, and offers it to X | nobody, another | was here, was to come, was stood by for | not to be told |
| 6 | nobody | nobody, X | was here | not to be told |
| 7 | this node, by an opening from before | nobody, X | was here, was to come, was stood by for | not to be told |
| 8 | the other node, and offers it to this one; this node | nobody, X, another | was to come | coming here |
| 9 | the other node, X, nobody | nobody | was to come | another's by the claim alone |
| 10 | the other node, for which this one stands by | nobody | was stood by for | stood by for |
| 11 | this node | nobody | was stood by for | not to be told |
| 12 | the other node, X, nobody | nobody | was stood by for | another's by the claim alone |
| 13 | X, by an opening from before | nobody | was here, was stood by for | not to be told |
| 14 | this node; there is none | nobody, X | was here alone | this node's |
| 15 | this node, and offers it to X | nobody, X, another | was here alone | not to be told |
| 16 | X, or a node after it; it is removed | nobody, X, another | was here alone | another's by the claim alone |

What is done by it. The row is by that from then on, and a restart goes on from there.

- **1.** The claim is written anew, so that no offer from before can be done any more. The transfer is `abandoned`, and the other node is told. The home is `barred`, or `closed` where its restore is declared. A standby goes on if the claim names its node, and is over if not.
- **2.** The home is X's, and **nothing is signed for it**: that is done. What is here of it opens no more, and is let go of by the rule below: the node that the claim names is asked. What this node sent to X stays until then too, whether anything of the home is here or not: X may have nothing else that opens it. A transfer to another node than X is over, and one to the node that has the home is in its place. What the home keeps in this node's Locus stays, and is there by X's word from then on. A home that a node stood by for is as in 12.
- **3.** The one step that is left is done: X is told `handed_off`. The key's name, and how far the home had come, are read from what this node sent to X, by its own signature, whichever transfer that was. X is asked whether it has the home, as in 2. If X says that it does not take it, the home stays. `transfer abandon` has it stay too, whether X is trusted or not: it is this node's by its claim still. **A node with nothing here that opens the home does not take it back so,** as one that was put back to before it had that: X opens the home by what was sent, and it goes on to X. `transfer list` says that, and not that the home may stay. It is kept from X only by the word that `transfer abandon` asks for (below), for where X is gone for good, and is `barred` here then. Where nothing of the home is here it is gone on with until X has it, or gives it back by its claim, and `transfer abandon` ends the row here and takes nothing back.
- **4, 9, 12.** Nothing is given to anybody, or deleted, by the claim alone. Of a home that was here (4) the node that the claim names is asked, by the rule below: if it has the home, what is here is `barred`, and `home remove` takes it away. Of a home that was to come (9) it is asked too, and what this node made for the home goes once it says that it has it, or by `transfer abandon`. What a node has of a home that it stood by for (12) stays, since it may be the last that opens the home: `standby list` says so, and `standby clear` takes it away once the node that has the home says that it does, and has it be `barred` here else.
- **5, 6, 7, 11, 13.** It stays as it is, and opens for nobody. `transfer list` and `standby list` say what the claim says and which command ends it. `transfer abandon` has the home be this node's if the claim names this one, whomever it is offered to: it is written so, on the condition that nobody has claimed it meanwhile. The home is `barred` then. `standby clear` does the same for a home that this node stood by for. If this node took that one over, `standby takeover` has it open here, in the same way as in 8. From then on the takeover is gone on with as any other is (§4.8), also after a restart, and `standby list` says why the home does not open yet. **It is refused in two cases,** and `standby list` names then what is to be done in its place. If the claim names a node that stands by for the home by now, that one may alone have what the home's Teller kept last, and an opening here would have it stand by no more: the home is taken over there. Where that one refuses, as one that has not heard of the last opening does, or that machine is gone for good, `standby clear` is typed here, and then `node unbar`. If the Teller's files had not come here as the backup was made, a Teller that is started here would make keys of its own, which open nothing: `standby clear` takes away what is here, and the node that had the home before has it back by `node unbar` there. If those files are here and do not read, whether they open the home is not known: `standby takeover` is refused, and `standby clear` has the home be `barred` and takes nothing of it away.
- **8.** The transfer goes on, and the home opens by what object storage has of it. If the claim names this node, and another one that stands by for the home, it has been open here since, and nothing goes on by itself: it is taken over there, or `transfer abandon` ends the transfer here, as in 11. No restore of it is declared, and it is not held: nobody was let into it here yet. It is opened first with what lies here. If this node had claimed it by then, that is a `home.db` which may be an old one: `cyfrd` fetches nothing where a file of the home is, and refuses one that has less than its witness and its teller know of (`rolled_back`), or than the storage was told of (`behind`), with nothing written ([arca.md](arca.md) §4.10). A takeover that came to nothing leaves such a file too. For these two alone, and only of a home that has yet to answer here, `cyfr-hostd` sets the file aside (`home.db.aside`) and opens the home once more. The file is deleted once the home is open, and is in its place again if the home is this node's without that. Any other file is what the home opens with, as one that has more than the storage where `hostd.db` alone was put back, and a fetch that was cut short goes on. That takes what its teller keeps, which came before the backup, or is had by what the other node sent, or by an import that is done again (below). If `hostd.db` does not know the key that the Teller had made by then, the Teller is asked for it. If something was sent and the node that sent it is not heard here, the home waits for that, and `transfer list` says so. If the key to that was made after the backup it is lost, and this node gives the home back by itself: the node that sent it has what opens it still. If the home is this node's by then, and what opened it is not here, it is `barred`, a later backup may have that, and the node that it came from is told (`missing`).
- **10.** The standby goes on.
- **10 to 13, where the row is `leaving`:** the word that the standby is over is from before too. If the home is `standby` here nothing of it had gone, and the row is as one that is `standing`. If it is not, some of it had. `standby clear` ends the standby then, and leaves alone what the object storage has. It takes away the rest where nothing of that opens the home. If what does is here still, the home is `barred` here, as in 11.
- **14.** Its restore is declared, and the home opens by the files that were put back. One without a claim that those have as kept in object storage is refused by its own `cyfrd`: what was there is gone.
- **15.** Its restore is declared. What this node signed as it began to hand the home over has there be a transfer of it again (below), and the home opens by none of this before that is over.
- **16.** Its restore is not declared, and it is `barred`. The node that the claim names is asked whether it has it, as in 4.

**Nothing deletes what opens a home on a node but where another node has just answered that it has the home and what opens it, or where an operator typed `home remove` with the home's name. Nor is an operator told to delete it before that.** One function deletes it and asks that itself (`mayGo`, `internal/homes/move.go`), whoever has it go: `standby clear`, a clear that goes on by itself, a transfer that comes to nothing or is over, and a restore. Without that answer all stays, and the home is `barred` once its operator had it go. The other node has to have had the home open by no earlier opening than what is here is of: that of the keyring, or the one that the signed `bundle` names. It is not asked only where the Teller says that nothing here opens the home, and it is known that nothing was sent to a key that is here: a row without the name of a key is no word of that.

- **The home's own node may answer before it is asked:** in its signed `dismiss`, and in a sender's `abandon`, it says by which opening it has the home, if what opens it is there as it says so. That counts only where the claim names that node still, or nobody, since a claim goes by `home remove` alone, and not where the claim names this node as the one that stands by: `standby set` takes an earlier `dismiss` back. Nor does it count where it was there as `hostd.db` was put back here. If the primary's Teller cannot be asked as the standby is cleared, that is no word that it has nothing: the `dismiss` waits until it can. So the keys leave a machine that is taken out of trust right after, and hears nobody any more. It has a price that the operator is told: where the home's own node is lost or put back after `standby clear` was typed on it, and before the standby has deleted its copy, the last copy goes.
- **Only the Teller's own word is that nothing here opens a home** (`never_served`), or that it has no folder here, and that only where no `import.bundle` lies beside the folder. It says so of a home that is on its way too, for as long as its keyring is not there. If what it was sent was cut off after that, it says `import_pending`: the keyring is here, may be the last there is, and no Teller serves by it. One that did not start, or whose files do not read, has said nothing: `transfer list` says that it is not known, it is asked again, and this node tells no other that it does not have the home. An operator who cannot wait for it has the home be `barred` here, by the same word as above, and nothing of it is taken away.
- **An import that was cut off is done again.** What it is of lies beside `teller/` as `import.bundle` from before the Teller is handed it until that has said `CYFR_IMPORTED`, so a backup of any moment between has both. It is sealed to the key in `teller/import.json`, and gives nobody more than that folder does. The two open the home, whether the keyring is in its place yet or not: a Teller that has none says `never_served`, and knows nothing of what lies beside its folder. Whoever asks what opens the home has the import done to its end first (`Node.opens`): a transfer that goes on, `node unbar`, and a node that is asked for the home. Only where that file is not here, or the Teller does not take it, is the home told as cut off (`homes.CutOff`), in the same words everywhere: that its keyring is here and may be the last, what is missing, and which command tries it again. It goes by another node's answer alone, and by `home remove` only with a second word.
- **A home that was being taken away as the backup was made may have come back since.** If the claim names this node, and what opens the home is here, whole or cut off, it is `barred`, and opens by a restore (`Transfers.cameBack`, `Standbys.stood`). Nor does `home create` take away what is left of a home at that name, or a home that comes to this node at it, but by the same rule. A home that is this node's by its claim goes for no name at all, also where nothing here opens it: what object storage has of it would go too. It is refused, and names the node that stands by, if one does, the node that had the home before, and `home remove`, which also goes on with a removal that is not over.
- **A home that was removed where it was** is answered for by the node that had it: its operator typed `home remove`.

What an operator meets of a home whose keys were on their way here:

| What is so | What they read | What they type |
|---|---|---|
| The backup has the import key alone, and the home came since and is this node's by its claim | `transfer list` and `node unbar`: the home is `barred`, nothing here opens it, and a node that had it before, or a later backup, may have what does | `node unbar <home>` on that node, or a later backup is put back |
| The import key alone was made here, and the node that was to send the home is off or not trusted | `transfer list`: it waits for that node | `transfer abandon`: nothing was sent, so what was made here goes. If something was sent, all stays, and the home is `barred` |
| The import was cut off as the backup was made, and `import.bundle` is here | Nothing, if the home was on its way: it opens by itself. If it was being taken away, `transfer list`: it is `barred` until `node unbar` | `node unbar <home>` |
| The import is done again and is cut off each time, as where the disk is full | `transfer list`: the keyring is here and may be the last, and its import has not come to its end yet, with what the Teller said | Nothing here: what the Teller said is mended, and it is done again by itself, or by `node unbar <home>` where the home is `barred` |
| The import was cut off, and `import.bundle` is not here | `transfer list` and `node unbar`: the keyring is here and may be the last, no Teller serves by it, and that file is missing; `home remove` would delete the keyring | The file is put back from a whole backup, then `node unbar <home>`. Or `node unbar <home>` on the node that had it before |

**The same rule in full for every home of which something is here, and that another node has by its claim** (`internal/transfer/has.go`). It holds on a node that was never put back too, since the other may have been, or be lost. Neither the claim nor what was said or signed before says that anybody has the home still.

- **What is here is deleted only on an answer.** The node that the claim names now is asked whether it has the home, by a later opening than the one after which this node signed it away (`confirm`). Of a home that this node only stood by for it is asked by the last opening that is known here: that node need not have opened it since. The question is of this process, and has an id of its own that nobody can know before. So a `routed` or `refused` from before counts for nothing, whoever kept it. An answer counts for two minutes from when it was asked for, and not from when it is read: one that lay in the object storage for longer, while this node was cut off or asleep, may be of a node that is lost by now, and it is asked anew. Within them the last copy goes if the node that answered is lost, or put back, right after: `standby clear` says that before it is done, on either of the two nodes. Nobody else is asked: not the node that the backup names, nor one that had the home in between. If the node that has it is not trusted here it is not heard, and what is here stays. A node that was put back asks where nothing of the home is here as well, as after a backup from before the home was made, and deletes what it sent by that answer alone.
- **Only what this node signed away goes by that.** A signature from before the last opening here is of an earlier stay, and counts as none. What was signed to nobody is `barred`.
- **Nor does it go by its operator's word without that answer.** `home remove` asks the same question, once the home's claim names another node by a later opening than the one after which this node signed it away, and waits for what that node says: 15 seconds, which is three times as long as a node takes to look. If it has the home, what is here goes, and nothing else, and the answer of the command names that node. If it says that it does not, or says nothing, nothing is deleted: that node may have been put back a moment ago, and hear nobody yet. One that trusts this node no more says nothing before `node trust` is typed there. A home that was handed over and not opened there, or that this node signed over to nobody, is not removed on its way.
- **The home is opened here again by its operator's word alone, `transfer abandon`:** at once where the claim is this node's own, and else where it has stood still for as long as a takeover waits, 20 seconds. It is taken by that very version of the claim. **If the node that the claim names has said nothing by then, the operator is told what they take, and says that it is meant,** by the home's hostname at a terminal or by `--yes`: that node may be well, with the home closed, and trust this one no more. A home that is open writes its claim every 5 seconds, so no home is taken that somebody is at work on, whatever its node said before. If the claim does not stand still the question is over: what is here is `barred`, and `home remove` and `node untrust` work again.

**Whoever is asked answers for itself, signed, by what is so now:** `routed` if the home was open there by that opening or a later one and its teller has what opens it, and `refused` if not. It says `routed` too of a home that came to it and was removed there. A home that is still on its way there, or that the node stands by for, may be open there yet, and is not answered for before that. The answer is another once the node has the home again. One that comes once the question is there no more is taken away by the node that asked.

**A node that is gone for good says nothing.** Its operator's word is not to be had, so this node's is enough, as in a takeover. `transfer list` says for which node a transfer waits, since when nothing is deleted, that this one may not be trusted there, and what `transfer abandon` does where that machine is gone: the home opens here again, with what object storage has of it, and **the other machine must not come back with this home**. If it does, its home finds that the claim is another's, and stays shut there. What it had not sent yet is lost, as in a takeover. Where nothing is here that opens the home it is not taken.

**A node that was put back looks for what is on the wrong one of two nodes** (`run.misses`), as it first has to do with others again. Of each home that is here alone and is another's by its claim (16) it asks that node. And of each home that is its own by its claim, and of which nothing is here that opens it, it tells whoever had the home before that it is `missing`: the node that it came from, and those that signed it over, as the home's page has them (§4.9). Whichever of them has something of the home still has a transfer of it from then on, and asks. That holds after a finished transfer and after a takeover, whether or not that node was put back. Each home is looked at by itself, and one whose claim does not read is looked at again. An operator has it done anew for one home by `node unbar` with its name, also of one that is closed here, and of one that a node took which is gone since and never opened it.

**The way back is one: `transfer abandon`,** on the node that has what opens the home. The home opens by what object storage has of it, which is later than any backup. If its restore was declared here, the files that were put back are taken away first: `cyfrd` puts nothing in the place of those.

So of two nodes that were each put back to before, during or after a transfer or a takeover, or to before the home was made, in either order, or of which one is gone for good, and of three that had the home in turn, the home is never open on two. And while a node that is there has what opens it, it opens by itself, or by what one of the operators can type. `TestWhicheverOfTheTwoIsPutBackTheHomeIsOpenOnOne` and `TestWhicheverOfThreeIsPutBackTheHomeIsOpenOnOne` go through all of them, in `internal/transfer/` and in `internal/standby/`.

A transfer that this node began after the backup was made has no row at all. It is known by what this node signed as it began, and has a row again by that. The home is what the table says.

### 4.8 Replication, transfer, standby hubs, and rollback witness

**The fence is a claim, not the lease.** Two copies of a home's database file share no SQLite lease row, so the database lease alone cannot prevent two nodes from opening the same home. The single arbiter both nodes can reach is one record in the group's object storage, `homes/<home_id>/claim`. The home writes it, and Arca owns every rule about it, the log, and the copies ([arca.md](arca.md) §4.10).

**What `cyfr-hostd` does for a home that is kept there** (`internal/replica/`):

- **It holds the key; the home does not.** `serve --replica-bucket NAME --replica-region REGION --replica-credentials FILE` names the bucket and a file (`0600`, root's) with the key to it. `--replica-endpoint` names an S3 storage other than AWS, and `--replica-prefix` what every key begins with. The key is in no description, log, or setting that is kept.
- **It relays.** Beside each such home it serves `run/replica.sock`: mode `0600`, given to `uid_cyfrd`, and each connection's user is asked of the kernel (`SO_PEERCRED`). A home can `get`, `put` (optionally only where nothing is, or only in the place of a version), `delete`, and `list` its claim, log, copies, and blobs. The relay puts `homes/<home_id>/` before every key, so a home has no way to name another's. Bodies stream through and are neither kept nor read, and S3 holds each to the digest it was signed with. `replica_wire.json` pins the wire; `internal/homesock/` is the socket and its framing, and serves any other home socket the same way.
- **It says only what it knows.** An answer that a write was not done because of what is there means that and nothing else; one that met another write at the same moment (`409`), or that did not come in time, is unknown and is asked again. It answers a home once nothing reads the body any more, however early the storage answered. A deletion that is unknown may be done at any time after, and no home counts on the contrary.
- **It holds writes of the claim to the readers' limit** ([arca.md](arca.md) §4.10). A claim put with a body over that limit is refused at the relay.
- **It proves the storage first.** Everything rests on the storage refusing a write whose condition is not met. At start `cyfr-hostd` tries both conditions, met and unmet, on a key of its own. A storage that accepts what it must refuse ends the start before any home is served. One that does not answer, or whose answer breaks off, keeps back only the homes in it, and is tried again when one is asked for. It is tried once for all that wait for it, and each of them waits no longer than it has itself: a home closes at once meanwhile.
- **It forgets.** `home remove` first writes in the claim that the home is removed, then deletes all of its prefix, the claim last. A home whose claim names another node keeps everything there.

**What an operator has to know.**

- Whoever can read the bucket reads each home's database and blobs. Vault secrets stay sealed, since only the home's Teller has their keys. Use a private bucket with its own key, and the storage's encryption at rest.
- A home that cannot reach the storage for 15 seconds stops with `75` and opens again once it can. Whoever takes a home over has all but what was not acknowledged: about a second normally, and at most 15 seconds.
- Erased content is gone from the bucket within a new copy plus 24 hours; copies are at most 7 days apart.

**Transfer** (`internal/transfer/`). A home goes from one node to another in five steps. The two nodes do not connect to each other for it: they speak through the bucket, and the home's claim alone says who may open it.

**Who a node is.** An operator types `node identity` on one node and `node trust` on the other. The key pinned there is the only one the other's messages are read by, and nothing that a node reports changes it. Each node trusts the other before a home goes.

**What the nodes say** is at `transfers/<transfer_id>/<kind>` in the bucket, beside `homes/` and never in it: the relay puts `homes/<home_id>/` before every key a home names, so no home reads, forges, or deletes any of it. Each message is signed whole by the node it is from (§3.1). It is heeded only if the key pinned for the other node of *this* transfer signed it, for this node, for this transfer and kind, and its body names this home and hostname. Anything else is as if it were not there, and is logged once. A finished transfer's row stays in `hostd.db`, also of one that the target refused or that was abandoned before it was asked, so a message that is said again or comes late begins nothing. A transfer begins only while the other node is trusted, which the transaction that writes its row checks, and `node untrust` is refused until it is over.

| Message | From | Carries |
|---|---|---|
| `prepare` | Source | How many bytes the home has on disk |
| `import_key`, or `refused` | Target | The public half of its Teller's import key, or why it does not take the home |
| `bundle` | Source | The Teller's files, sealed to that key, and how far the home had come: the predecessor generation, and the `authority_rev` that the source has as its rollback witness |
| `handed_off` | Source | The same key's name and the same two numbers again |
| `claimed`, `routed` | Target | The generation it claimed |
| `abandon` | Source | That nothing comes of it, and by which opening it has the home, if it does (§4.7) |
| `confirm` | Source | Before anything of the home is deleted there: whether the node that the claim names has it, by that opening or a later one. That one says `routed` or `refused`, to the question's own id (§4.7). The target asks it too, of a home that is offered to it and that its operator has not come, with the name of the key that it was sent to: whether the source has the home still |
| `missing` | The node that the claim names | After a restore: that nothing of the home is there. It names the home alone, and is of no transfer yet (§4.7) |

Teller's seal does not say who sealed it ([teller.md](teller.md) §4.8). The signatures on `import_key` and `bundle` do, each by the node it came from.

1. *Prepare.* The source refuses a home that is not kept in object storage, is held or reported, or is another node's by its claim. The target takes the home only if the claim names the source as its owner, no home there has its id or its hostname, there are users and disk for it, and nothing is kept there under its id but by the source's word, or by that of one that signed the home over to it (§4.9). It writes the home down as `moving`, with its transfer, in one transaction, makes the directories, and has `cyfr-teller import-key` make the key.
2. *Drain.* The source closes the home and looks at the claim: it says `open: false` only if everything was acknowledged, and it has to name a whole copy. If either is missing, or a restore of the home is declared, the home is opened once more, sends what is missing, and is closed again. Then the home becomes `moving` and the transfer `draining` in one transaction. Until then the source serves the home.
3. *Ship.* `cyfr-teller export` seals `keyring.json`, `floor`, and `policy.json` to the target's import key, and the source relays the sealed bytes. The predecessor generation is the greater of the home's and the exported floor's; a floor below the home's is refused here, while the transfer can still be abandoned.
4. *Hand off, then claim.* The source's last act is one conditional write of the claim that sets `offered_to`. The very claim it replaces may not be of an earlier opening than the predecessor's: the target's Teller would refuse such a home for good. A bucket that was put back is found out here, while the transfer can still be abandoned. So is a target that was put back and made another import key: the source asks for the key once more between reading the claim and writing it, and the target, once it has told the other key, writes the claim anew, by which an offer that was on its way is not done. One that was done by then it gives back. A claim or an offer that names the target from an earlier stay of the home there is not taken for this one: it is of no later opening than the predecessor's, and neither node goes on by it. Then the source signs the home over beside the claim, with where it keeps something (§4.9), and only then says `handed_off`. The target reads that, finds the claim says so too, and runs `cyfr-teller import`, whose generation may not be below the predecessor's. Before that it raises its own witness for the home to the two numbers that both messages name: `hostd.db` has them wherever `teller/` has the keyring. Messages that differ in them are not acted on. In the same way it writes down where the home keeps something. Then it starts the home, whose `cyfrd` claims it before it opens its file, and at a generation past the predecessor's.
5. *Route.* The home is `moving` on the target until it answers there. The target says `routed` and is done, whether or not the source is there to read it. The source then asks once more whether the target has the home, since that may have been put back after it said so (§4.7). On its answer it deletes what the home's programs kept there, its directories, and last its row, and then the messages. It leaves the home's objects alone, and deletes nothing while the claim still names it.

Each Teller command runs as the home's Teller does: under `uid_teller` in its cgroup, with no new privileges and an empty environment. Neither `cyfr-hostd` opens `teller/`, and the sealed bytes are in no log and not in `hostd.db`: on the target they are in a file of root's alone until the import is over (§4.7).

**Pointing the hostname** at the target is the operator's to do, in DNS or the proxy. The source answers `503` with `Retry-After` while the home is moving and `421` once it is gone.

**What a home's programs keep stays behind.** Retained program directories are in the source's Locus and in no object storage. A home that has any is refused without `--without-programs`, and so is one whose folder there cannot be looked at. It is looked at again once the home has closed and the Locus has nothing of it any more, since a program may write until then: if something was kept since, the transfer is given up and the home stays. What they keep on other nodes stays there and is the home's still: the target has it by what the source signed (§4.9). The target may be one of those, and so may a node that stands by. What is kept there is no part of what the node makes for the home, or takes away again: the home has it there once it is open.

- **Interrupted transfers.** Each node resumes every unfinished transfer from its row when it starts, and may repeat any step. At most one node can open the home in any state:

| `transfers.state` | May open | Why |
|---|---|---|
| `preparing` | Source only | Nothing has moved; abandoning deletes the target's directories. |
| `draining`, `shipped` | Neither | The source's row is persisted as `moving` so a restarted `cyfr-hostd` will not wake it, and the target holds no claim. Retrying repeats the step. |
| `handed_off` | Target alone, once it claims | Object storage names the target as the eligible successor; any source claim is refused regardless of generation number. |
| `claimed` | Target alone | The target holds the newest claim; a returning source is neither the eligible successor nor holding the expected predecessor, and exits `76`. |
| `routed`, `done` | Target only | The source deletes its copy before it is `done`. |
| `abandoned` | Source only | The source proved by a conditional write that it had not handed the home over, or has it back in the place of the target's claim (§4.7). |

- **Whoever gives a transfer up does it in the claim:** by a conditional write that moves the claim's version and leaves its owner. Whatever the source wrote before in the place of an earlier version is not done after that, however late it arrives. Only once that write is known to have gone in is anything deleted that opens the home. Where the storage does not answer, nothing is decided.
- **On the source** `transfer abandon` has the home stay until it is handed off. From then on the target alone may open it, and the source has it back only by the rule of §4.7: if the target has not taken it, or is gone for good, or has nothing of it. It waits for that while the transfer goes on, and is over if the target says that the home is there. In `draining` and `shipped` the source writes the claim anew first. In `shipped` that fails if the home was offered before a crash, and the transfer then moves on to `handed_off` instead. In `draining` nothing was offered yet, so a claim that names the target is an earlier stay's: the transfer stays `draining`, undecided until the storage is repaired. A home without a claim, or with one that says that it was removed, is nobody's: it is `barred`, and opens here by its operator's word alone.
- **On the target** it is typed as well, whether or not the source is trusted there, until this node has claimed the home. The target says `refused`, moves the claim, and only then deletes the import key, which is the only one to what the source sent. The claim of a home that is open is left alone: no offer can be under way then. A home that was offered already is given back by the same write, **once the source has said that it has it still.** What was sent, and the key to it here, may be the last that opens the home: the source may have been put back to before the home was made, or be lost. If it says that it has nothing of the home, `transfer abandon` is refused, whoever means it, and what is here stays. If it says nothing within 15 seconds, or is not heard here, the operator is told what is given up, and it is done by the home's hostname at a terminal or by `--yes` alone. The key and what was sent stay then, and the home is `barred` here. **If the source was put back and has nothing of the home,** its operator may have it be done with the transfer before it said `handed_off`. The claim offers the home here all the same, so it comes by what was sent, as if that had been said, where the claim shows that it was this: it offers the home by the very opening that the bundle is of, or is the target's, whose own page beside it says that the home came from the source after that opening (§4.9), as after a restore of the target. If the home is the target's by another move it is `barred` there. Else it waits, and `transfer list` says why.
- **The source heeds a refusal at every step.** It reads the claim, then asks whether the target refuses and names the same key still, and offers the home in the place of the very claim that it read. So a target that refuses and then moves the claim is heard, or the offer is not done. A refusal after the handover has the home stay too: the source writes the claim without the offer. If the target had claimed the home, and was put back to before that, the source goes no further and deletes nothing: it has all that opens the home. `transfer list` says so, and `transfer abandon` has the home open on the source again (§4.7).
- **A node that is asked about a transfer that it has ended answers with its end,** also after a restart, and however long ago that was: `abandon` or `refused`, or `routed` where the home came. A target that refuses writes that down before it says so, and no message has it take that home by that transfer afterwards.
- **A target that does not get the home open** keeps it `moving` and tries again, at most a minute apart: once handed off there is no other node to open it. `transfer list` says why.
- **A target that was told to prepare waits for the source,** or for its own operator to give the transfer up. If the source is lost, its `moving` home on the target stays until then.
- During a machine restore no transfer goes on. A row that names this node at neither end, as a copy of another node's `hostd.db` has, is left as it is: nothing is said, deleted, or abandoned by it.

**Standby hubs** (`internal/standby/`). One node of the group stands by for a home of another, the primary, and can take it over where the primary is lost. An operator appoints it with `standby set`, and an operator has it take the home over with `standby takeover`. No home is taken over by itself *(automatic promotion: Not built yet)*.

**What the nodes say** is at `standby/<id>/<kind>` in the bucket, one `id` for each time a node was appointed. It is written, signed, and read as a transfer's messages are, by the same code (`internal/letters/`): each is heeded only from the other of these two nodes, for this one, for this standby, home, hostname, and kind. What a message is about, a transfer or a standby, is signed too, so none counts in the other's place.

| Message | From | Carries |
|---|---|---|
| `appoint` | Primary | How many bytes the home has on disk |
| `import_key`, or `refused` | Standby | The public half of its Teller's next import key, which files it has by now, and the last `seq` it heard of those and of `witness`; or why it does not stand by, or after a `dismiss` why its copy is there still |
| `current` | Primary | Which files the primary's Teller keeps, the last opening of the claim that this was so after, and its `seq` |
| `bundle` | Primary | Those files, sealed to that key |
| `witness` | Primary | How far the home has come, as the primary has it on its disk as the rollback witness: `(generation, authority_rev)`, and a `seq` of its own |
| `dismiss` | Primary | That the node stands by no more, and by which opening the primary has the home, if it does (§4.7) |

**The primary.**

- `standby set` is refused for this node itself, a node that is not trusted, and a home that is not kept in object storage, is held or reported, is in a transfer, has a standby, or is another node's by its claim. The transaction that writes the row checks all of this but the claim. The home is then closed. Where it keeps something on other nodes comes to stand beside its claim, and is kept up there for as long as a node stands by (§4.9). Its claim is written anew with `standby` set, and every opening from then on writes the same, because the home's description says so. `standby clear` takes it out in the same way, and only then tells the standby.
- **Custody is followed.** While the home is open the primary runs `cyfr-teller follow` beside its Teller, and hears of each change of the keyring, the generation in the floor, or the policy at once ([teller.md](teller.md) §4.8). Once the home has closed it asks `cyfr-teller custody` one time. It says `current` first, then exports to the standby's key and sends `bundle`, unless the standby already has that revision. If the files changed before they were sealed, nothing is sent: what follows the Teller says so first, and they are sealed again. Following ends as soon as the standby is over. While a restore of the home is under way or has yet to run, its Teller is asked for nothing.
- **What is old is known by its `seq`.** It rises with each change and is on the primary's disk before it is said. The standby takes only a higher one, of no earlier opening. A primary whose `hostd.db` was put back counts on from the `seq` the standby says it heard.
- **How far the home has come is said at once.** Each time the primary's witness acknowledges an opening or a reduction, the primary says `witness` anew, usually within a second, whether or not the object storage has that commit yet. Its `seq` is counted as that of `current` is.
- A setup link raises the claim's generation and tells the Teller nothing, so the floor alone cannot say whether a standby has everything. `current` therefore names the claim's generation that was read before the Teller was asked.

**The standby.**

- It takes the home only if the claim names the sender as owner and this node as `standby`, no home here has its id or hostname, there are users and disk for it, and nothing is kept here under its id but by the sender's word, or by that of one that signed the home over to it (§4.9). It begins only once every transfer and every other standby of the home is over here, and is asked again until then: what is left of one is taken away by the home's id. It makes the home's directories and never starts its Teller or its `cyfrd`. Where it runs virtual machines of the home for the primary (§4.9), those go on.
- **Each bundle arrives in `incoming/`,** an empty folder with a fresh import key, because Teller imports into no folder that has a keyring. `cyfr-teller import` fills it, and only if it then holds exactly the revision the message named does it take the place of `teller/`, in one rename that exchanges the two. The standby has the last whole set at every moment. The one before is deleted as the next key is made. A bundle is imported only while it is what `current` named last. The empty folder has no floor of its own, so a bundle of an earlier opening than what `teller/` holds is refused before it is imported, and again before the exchange.
- **It raises its own witness.** Each `witness` it hears is on its disk, in the home's row, before its `seq` is. A message with an earlier `seq`, or with less in either number than this node knows, changes nothing: `standby list` says that it is behind, and the home is not taken over by it. A primary that was put back is believed again once the home has come past what was known. If it was restored to before that for good, `standby clear` and `standby set` begin anew.
- **It watches the claim.** It reads the claim every 5 s and keeps, in memory, since when the exact version has stood, by its own monotonic clock. The time a read took is not counted. A `cyfr-hostd` that starts has seen nothing stand yet.

**Taking over.** `standby takeover` reads the claim and `current` once more, and does nothing unless all of this holds. Each refusal says which does not:

| Has to be so | Why |
|---|---|
| The claim names the primary as owner and this node as `standby`, is not `retired`, and has no `offered_to` | It is the claim that decides who may open the home. |
| It names a whole copy | Otherwise no other node can have the files, even of a home that is new (`fresh`). A copy that is being made does not hold this up: the one before stays whole. |
| Its version has stood unchanged for 20 s | A primary stops 15 s after it last wrote its claim ([arca.md](arca.md) §4.10); 5 s are for how unlike two clocks run. |
| `current` can be read now, is no older than what the standby knows, and names the revision that the standby has | With an older keyring, what was sealed since could not be opened. |
| `current` is of exactly the claim's generation | A later claim may have come with other keys; an earlier one was put back. |
| `teller/` on this node still holds that revision | Its own Teller is asked, not `hostd.db`. |
| No restore of the home is declared on this node | `cyfrd` refuses it (`78`), and what was restored is not written over. |
| `witness` can be read now, is the primary's own, is no older and no less than what this node knows, and is of no later opening than the claim and of no earlier one than `teller/` here has served | The primary's Teller served that opening, so a `witness` of an earlier one is not its last word, and what was taken away since is not known. (A setup link raises the claim's generation alone, and holds nothing up.) It is loaded into this node's own witness (`Config.Witness`) before the row is `taking`, so the home's files are held to it before anything is written. |

The row then becomes `taking`, with that version pinned, and is on the disk before `cyfrd` is started with it as `replica.takeover`. `cyfrd` claims the home by a conditional write in its place: whatever the primary wrote meanwhile, one of the two writes fails. The home is `standby` until it answers. Then this node takes from beside the claim where the home keeps something, before anything of it is placed anywhere (§4.9), and the messages are deleted.

- **Only a takeover that was asked for opens the home.** While the row is `taking` and the claim names this node by a later opening, the standby opens the home by itself, also after a restart. A claim that names it while the row is `standing` is not its doing: whoever has the bucket's key can write that. Nothing is opened, taken over, or deleted by it, and `standby list` says so.
- **A takeover that failed is not over.** Its write may still land for as long as the claim is of the pinned version. Until then the standby is not cleared, by its operator or by `dismiss`, and `standby takeover` goes on with it. Once the claim is of another version and not this node's, the write can no longer land, and the row is `standing` again.

- **A copy that has less than the witness knew is not opened.** If the primary was lost after its witness acknowledged a reduction and before the object storage had that commit (about a second), the copy would give somebody back what was taken from them. `cyfrd` finds that out before it writes a file or the claim, and exits `78`. `standby takeover` prints why. `standby list` shows the row as `taking` with that reason, until the claim changes or `cyfr-hostd` is started again. To recover, start the primary again: its own file has the reduction and the claim still names it, so it opens the home and sends what was missing. The standby is then `standing` again by itself, and can take the home over as before. No command lowers what a witness knows, so while the primary's disk cannot be had the home stays shut.
- **A returning primary** is the owner of nothing. A home of it that was cut off while open ends by its own deadline (`75`) or by its next write of the claim (`76`). Each opening after that exits `76`, the home stays closed. It signs the home over to the standby, whoever has the home by then (§4.9), and only then its standby row becomes `taken`. `home remove` there deletes what it has and leaves the bucket alone. What it has may be the last that opens the home, if the standby is put back to before it stood by, or is lost, so its operator looks there first. A standby that was put back so says it, and the primary has a transfer of the home by that. For one that is lost `node unbar` with the home's name has there be one. Its `transfer abandon` has the home back (§4.7).
- **A home that is closed writes no claim,** so its claim stands unchanged on a healthy primary too. Taking it over is safe, and is the operator's to decide: the primary finds out as it next opens the home.
- **What a takeover can lack.** What was committed and not acknowledged, 15 seconds at most. A reduction whose `witness` message had not left when the primary was lost: neither node can know of that. Nor can a node know what whoever has the bucket's key keeps from it: they can hold back each `witness` of the last opening from its first on, for as long as they like, and put the home's files back to before a reduction of that opening. In the same way they can put back an older list of where the home keeps something (§4.9): a node that is not in it is not asked as the home is removed. The key is the operator's, and is to be kept as one that can do that. A key that Teller made in the moment before the primary was lost, if `current` had not left yet: neither node can know of that. If the home was opened in that moment, the claim shows it and the takeover is refused until the primary is back. What the home's programs keep on the primary is in no object storage and is lost with it; what they keep on the standby, the home has there.
- Pointing the hostname at the standby is the operator's to do, as after a transfer.

**The rollback witness** (`internal/witness/`). `cyfr-hostd` keeps, outside of everything a home has, how far that home has come: `(generation, authority_rev)`, in the home's row of `hostd.db` ([arca.md](arca.md) §4.8–§4.9 has what a home does with it). `witness_wire.json` pins the wire.

- **One socket for each home.** Beside each home, and beside each `cyfrd admin` command, it serves `run/witness.sock`: mode `0600`, given to `uid_cyfrd`, made before the process starts and gone with it. The kernel is asked for each connection's user (`SO_PEERCRED`), and only the home's own is answered, never root. A question that names another home is answered `refused`. So no home reads or raises another's numbers.
- **No home opens without it.** If the socket cannot be made, the home is not started. A home connects anew for each question, so a `cyfr-hostd` that was started again answers the next.
- **Both numbers only rise.** A report raises each to the greater of what it says and what is kept. It is acknowledged once SQLite has it on the disk. If that takes over 5 seconds or fails, the answer is `unknown` and the home asks again.
- **It is paced.** A home that comes further more than ten times at once has its reports written once a second from then on, since every home's row is in one file. What was written already is answered at once.
- **It holds no content.** Two counters say neither what was taken away nor whose it was. No log line has them.
- **They go where the home goes:** in a transfer's `bundle` and `handed_off`, and in a standby's `witness`. The target and the standby each keep the greater of what they are told and what they have, on their disk, before they start the home.
- **A restore of the whole machine puts them back too,** with the rest of `hostd.db`. Every home is barred then, and its declared restore comes past both numbers.

### 4.9 Placement on the group's KVM nodes

`internal/place/` has a home's virtual machines run on whichever node of the group has room. Two kinds of node take part, and one machine may be both:

| Started with | Does |
|---|---|
| `serve --place` | Serves each of its homes `run/place.sock`, and asks the KVM nodes it trusts what room they have. |
| `serve --kvm-listen <address:port> --kvm-host <host>` | Runs virtual machines for the homes of the nodes it trusts, in its own Locus. `--kvm-memory` bounds how much memory is for them, and `--kvm-asleep` names the folder where the Locus keeps those that sleep. |

**What an operator does.** Each of the two nodes trusts the other (`node trust`), and the one that places is told where the other is asked (`--at`). The homes dial the KVM node's Locus themselves at `--kvm-host`, at its three ports (4200, 4100, 4101), so the operator lets the group's nodes, and nobody else, reach those and `--kvm-listen`. All that passes there is over TLS 1.3, by the key that the place was answered with ([SECURITY.md](../SECURITY.md) §11).

**What a home asks** (`place_wire.json`). The socket is served as the witness's is: mode `0600`, given to `uid_cyfrd`, each connection's user asked of the kernel, and never root. A home asks for a place by a handle of its own making, with how much memory and how many processors. The handle says nothing to `cyfr-hostd`, which returns it, and neither keeps nor logs it. The answer is where that node's Locus is dialled, who it is, and the credential the home is known there by.

- **No disk is left behind.** A home that names a node has a person's disk there. It is placed on that node or on none: a node that is not trusted, not heard, of no KVM, full, or that does not acknowledge the credential is an answer of `unavailable` or `full`, however much room others have. Another node would begin an empty disk.
- **Otherwise the node with most free memory is asked first,** of those that are `ready`, have KVM, and have room by what they said last. That node measures again and has the last word, and the next is asked where it refuses. Room is held for a placement for a minute, by which time it is there and is measured. One that is asked for again counts beside the first until that lapses. One home holds at most half of a node's memory so, in 32 parts, and asks at most twice a second once it has asked 32 times: whatever a home does, there is room for another's.
- A home is placed on its own node too, where that is a KVM node, by the credential of its opening.

**What the nodes say to each other** (`peer.go`). They connect directly, by TLS 1.3 alone. Each end shows a self-signed certificate of its node key, and is taken for a node only if that very key is pinned in `nodes`. No authority, name, or expiry counts, and no connection resumes another. Each question and each answer is signed as well, in the form of §3.1, for the one node it is to; an answer names the digest of its question. A node that is not trusted is told nothing and is logged once.

**A home's credential at another node.** One is drawn for each opening of the home at each node, and everything of the home there shares it.

1. The placing node raises the `epoch` in `credentials` and then says it with the secret. The KVM node heeds only what is of the term it is in and of an epoch above the last it has for that home, and has that on its disk first. Then it writes `homes/<home_id>.json` (`0400`, by `locusdir`, following no link), syncs it, and answers. Only then is the home answered. More of a home that is there already only has room held for it, by the epoch it is known by, and nothing is written.
2. **A home is known there by one node's word, and never by another's.** The first node that has it known is the only one that says anything of it from then on: also once the home has closed, and after a restart. What a home keeps is found by its id, so whoever could have it known could reach its people's disks, and that two nodes trust the same KVM node does not have them trust each other. If something is kept for a home that is known by nobody's word, nobody is given it, before the node's operator says whose it is (`node rebind`). Whose word it is changes in two ways alone, below. Where that node is trusted no more, and nothing of the home is there, the next one is the first again.
3. **What is heard is ordered by whose word it is first, and by its number second.** The KVM node counts the terms, and no other node has a say in that: the next one begins each time that the home comes to be known by another's word than before, or by the operator's. Within a term the node whose word it is counts `epoch` from the start. A message of another term changes nothing, and one that is said again or comes late in its own is behind, also after a restart and after the credential has ended. The answer says which term and which epoch the KVM node is at, and the placing one goes on from there with a new message: as the home has just come to it, or after a restore of either. So the next node is heard whatever number the one before had come to, also the greatest there is, and does not count on from there. And what a node said before is not heeded again once the home is its own again. Whatever is said is of an epoch from 1 to below 2^52, or nothing is written down or done of it. A node that says the last there is can say no more of its home there before the next term, which the KVM node's operator can begin (`node rebind`). Nothing is done for a question whose asker has stopped waiting.
4. A home that leaves a node for another is known at the new one before it is let go of at the old one. If no other takes it, it stays.
5. Once the home has closed, or says that nothing of it is at a node, the credential is withdrawn there, and the Locus ends what it had within 5 seconds. A withdrawal is tried until it is acknowledged, also by the next `cyfr-hostd`, and one that fails holds up no other home's.
6. A home that a node has itself is known to its Locus by that node alone. It counts as the node's own for as long as it has any row there, also `removed`: no other node has it placed there, and nothing that is signed makes it another's there. The row goes after the last thing that is deleted, so a removal that is taken up again days later finds what was to go, and no disk that was made since.
7. **A home that a node stands by for, or that is yet to be handed to it, is another's still.** It is placed there and let go of by the word of the node that has it, as on any other node, and by no other's, whatever that one shows. A restart changes nothing in that, nor does the end of a standby or of a transfer that is given up. The home is the node's own from `taking`, or from `handed_off`. What its Locus knew the home by from the other node goes in that very step, before it is written down, and where it does not go the step is not done: the home does not open there. So what the other node withdraws from then on has ended, also where the home then does not open. A takeover that is given up leaves the home to be placed there anew. An arrival does the same with what an earlier node's word had the home be known by.
8. `node untrust` withdraws at once what that node's homes were known by here, also while a restore is under way. A home that comes to this node meanwhile keeps the credential of its own opening. What cannot be withdrawn is named, home by home, once the node is trusted no more: the same command, typed again, goes on with that. It says each time which homes keep something here by that node's word. It is refused while a transfer or a standby with the node is unfinished, but for a node that is held for a restore (§4.7): that one goes whatever is under way with it, and what is left of its homes goes as the command is typed again all the same.

**Where a home keeps something, and whose it is, stands beside its claim.** A home that is kept in object storage has one page at `places/<home_id>` in the bucket (`internal/places/`), beside `homes/`, so no home reads or writes it. `cyfr-hostd` writes it on the condition that nobody has written since it was read, and reads the claim in between. It has two parts, and whoever has the bucket's key can forge neither:

- **The list:** the nodes at which the home may keep something, signed by the node that has the home. A node is added before the home's first place there, so nothing is anywhere that is not in it. Where that cannot be written the home gets no place there. The node that has the home next takes the list as it comes to have it, writes it down in `hostd.db`, and signs it itself. What the one before was still to add is refused from then on. The one before leaves the list alone from then on, also where it is started again before the claim names the next: it adds its handover, and nothing else. By a transfer the list says which opening was the last, and an older one that was put back is not taken. With its own signature the next node writes from which node the home came to it, and after which opening. So where it is asked again, as after it ended in between, it knows its own word for this move, and takes none of its own from an earlier stay of the home. By a takeover nobody says which list was the last: an older one of the primary's own is not told from it.
- **The handovers:** each node that had the home and has it no more has signed that it is the next one's, and after which opening. It is there before a transfer is `handed_off`. A primary that lost the home by a takeover signs as soon as it is back, however late, whoever wrote the page last, and whoever has the home by then. One whose `hostd.db` was put back meanwhile signs nothing: that the other node stood by for the home is from before (§4.7). A KVM node that knows the home by its word then has `node rebind` typed. What a node signed for the one that has the home stands, however often it is asked. What it signed for one that did not take the home goes as the home stays: nobody is to be heeded who never had it. Where the home is offered to another after the same opening, and that is not gone yet, the one that the claim offers it to, or names, is signed in its place.

A home that is not in object storage never goes to another node, and its list is in `hostd.db` alone.

**Whose word a home is known by changes** when the home goes to another node:

- **By what the node that had it signed.** The next node asks for the home as any does. Where the KVM node knows it by another's word it says so, and is shown the handovers. It follows them from the node whose word it is to the one that asks: `by_node` is that one's from then on, on the disk before anything comes of it, and what the home was known by before ends. Each node that signed has to be trusted there. A handover is for one home, one node and one opening. One of another home, one to another node, or one from before an opening that was heard of since counts for nothing. As the home comes to be known by the next one's word, the opening that is held to is the one which that node says is its own, and no other that was said or signed before. So a node that had the home once has no use of what it was given then. The next node asks at once as the home is open there, at each node in the list, and again until each has answered. Until then a KVM node goes by the last that it heard or is shown.
- **By the operator of the KVM node,** by `node rebind`: where the node that had the home is lost and signed nothing, or is trusted there no more. If the home may be known there by the old word still, that is withdrawn first, and the Locus has its 5 seconds to end what it had. No other node has a say in it, and it needs none to answer: the next term begins, at both ends. **The node that is named may have had the home before, and have signed it over then.** So until it has said itself which opening it has the home by, no handover that it signed counts, by whatever number: that it is yet to say so is written down (`silent`), is looked at before any handover is, and stays so over a restart. A node that says nothing of an opening has not said one: that is so of any node that has not had the home open since it came, or that it has left. That one only has it known that nothing is to be known by its word any more. What it knows of how far the home has come, as one that stands by for it, or that it is on its way to, is the other's opening, and is not said as its own. It shows no handover either, so its word comes to count nowhere by that. The same holds where a home comes here from a node by whose word it was not known yet.

A home has one handover of each node that had it, the last, and 32 at the most. Where there would be more the one from longest ago goes, and the log of the node that signs says so. A KVM node that knew the home by that one's word, and was not asked for the home since, refuses it then, until `node rebind`.

**Who may delete a disk.** What a home keeps on a node is found by its id, and is not the home's by that. It is deleted by nobody but:

1. the node whose word it is there by, once that removes the home, or one to which that has signed the home over;
2. the node it is on, where the home is that node's own: as the home is removed there, or once it is another's by its claim after a transfer.

A home comes to a node, or is stood by for, only where nothing is kept there under its id by anybody else's word. So whatever is there under the id of a home that the node has a row of is the home's, also what its programs begin to keep there while the node stands by. If it is there by another node's word, or by nobody's that is written down, it stays, the home does not come, and the reason names that node and `node rebind`.

**What was allowed before a home comes does nothing to it after.** Between a node's word and what is done by it, the home may come to this very node, and open. So a credential is written or taken away, and what is kept is renamed, within one transaction of `hostd.db`, and only if what was heeded, by whose word and of which epoch, is what counts there still. A home comes by such a transaction too. As it leaves again the next term begins, so a word from before its stay is of another.

What a transfer or a standby that came to nothing leaves is as it was before: a home that never kept anything there is as new there to whoever has it since.

**What a KVM node cannot know while it is away.** A home that went from one node to another and came back is the first one's again. A KVM node that was not reached since has heard nothing of that. If the node between shows it what the first one signed back then, it takes that one's word, for a place and for a deletion, as it did while that one had the home. This ends as the node that has the home reaches it, which that one tries until it is answered.

- **The KVM node comes back, and the node between is not to be relied on any more:** type `node untrust` with that one's id on the KVM node before its `cyfr-hostd` is started. Nothing is taken from that one there after that, whatever it shows.
- **The KVM node is lost for good:** nobody can say what became of the disks on it. A program whose disk was there is placed nowhere else, and `home remove` names the node and leaves the home `removed`. Take the machine's disks for readable by whoever has it.

**What a home keeps goes with the home.** `home remove` asks each KVM node in the home's list to delete it, with a signed `forget`, before anything that is here of the home is deleted. What stands beside the claim and is not in `hostd.db`, as after that was put back, is asked too. This node has the home by its claim then, whatever became of it before. The KVM node heeds it only from the node by whose word the home is known there, or that is shown to have it by now, and by an epoch above the last:

1. It writes down that the home is known no more, and takes its credential away.
2. It answers `ending` until 5 seconds have passed since then, by its own monotonic clock, in which its Locus ends what it had. A `cyfr-hostd` that was started meanwhile counts anew.
3. It takes `private/kept/<home_id>/` from the home's name in one rename, to `private/kept/.gone-<home_id>/`, deletes that, by the handle of the folder it is in and following no link, and answers. What a node was ended over goes as its `cyfr-hostd` starts, or as it is asked again.

Each step may be done again, wherever either node was ended. The row stays there with its epoch: no home is given the id of another, and nothing that was said before the removal has the home be known again. A node that is not reached, that is not trusted, or that refuses fails the command, which names it. A home that is another node's by its claim keeps what it has.

If a KVM node is not trusted any more, a home that was placed there cannot be removed, unless the last that the node said, signed, is that it drains and nothing is left on it. So a node is drained, and asked for that word here by `node drained`, before `node untrust` is typed. That takes the node out of the list of each home of this node's. What is left on a machine that was lost for good is not known, and nothing here says that it is gone.

**What a KVM node says of itself** is totals: memory, processors, virtual machines that run and sleep, disks that are kept, room that is promised, free disk, and its state. `cyfr-hostd` measures all of it on the machine; its Locus says none of it. Therefore it has to see the machine's processes, and `--kvm-listen` is refused in a container that does not (`--pid host`). It needs no right over any of them, and looks into none: the kernel says to whoever sees a process in which group it is, and how much memory it has. **A virtual machine is counted by its group.** The Locus's keeper has each run in a group of its own, in a branch that nothing else is ever put in (`contracts/vectors/locus_groups.json`), and only root makes such a group or goes into one. So `cyfr-hostd` counts the groups there that have a process, and what those have. What a process calls itself counts for nothing, a build of a home's in the Locus too, and takes no room from others. **That none runs is known only where the keeper is seen,** in its own group and as root. A Locus of an earlier release has its virtual machines in other groups, where none is counted: a machine's Locus is updated and started before its `cyfr-hostd` is. While no Locus runs, the number of virtual machines is not known: no home is placed on the node, it is not drained, and `node status` says so. A number that cannot be had is no answer, and never zero. Where the Locus has a volume on which virtual machines sleep, `--kvm-asleep` has to name it: without that none is counted as asleep.

- Each node that places asks each KVM node every 5 seconds. What it hears counts for 15 seconds from before it asked, by its own monotonic clock. No node's time of day has any part in that, and after a restart nothing counts until it was asked again.
- `report_epoch` rises with each start of a node, and a report that is older than the last is passed over.

**Taking a machine away.** A node is drained by its own operator, on its own machine. No other node has a say in it, however trusted: it could have every node take nobody, or have a home go to a machine that is about to be taken away.

1. `node drain` has nothing new come to the node, and is on its disk. Only a home that keeps a disk there, and names the node, is still placed on it.
2. `node drained`, typed there, has the node be drained only if no virtual machine runs or sleeps, no disk is kept, no room is promised, each of these could be measured, and no home of its own is open with its Locus. Only then are the credentials of other nodes' homes withdrawn, which had nothing there. After 5 seconds more, everything is measured once again.
3. From that moment its Locus knows no home, of its own or of another node, until `node undrain`: also after a restart, whatever the node is started as, and whatever fails when it is asked again. So nothing can begin there after it was said to be empty. The node counts as `draining` to the others.
4. `node drained`, typed on another node, asks it for its own signed word and checks that against the pinned key. The node measures again for it, and says so only if it is drained and still empty: its Locus is stopped after that, and not before. Being asked changes nothing.

## 5. Security rules

The following isolation and fail-closed invariants hold across every hosting node:

| Rule | Enforced by |
|---|---|
| Fail closed on routing | Unknown hostnames, `barred` homes, and capacity-exceeded nodes are refused; nothing falls through to a default home. |
| No client keeps others out | What a client asks is counted for it at a home and at the listener, below what each takes in all, and WebSockets leave room for it (§4.3). |
| No ambient authority to a home | The home description and listeners arrive strictly as file descriptors; the child environment is empty. |
| The keyring belongs to Teller | `teller/` and `incoming/` are owned by `uid_teller`; neither `cyfrd` nor `cyfr-hostd` ever opens a file in them, including during transfers and on a standby (Teller seals its own export). |
| The bucket's key is the operator's | In a file of root's alone, read by `cyfr-hostd`, and in no description, log, or kept setting. A home reaches only its own prefix, by a socket only its own user is answered at. |
| No bucket that would let two nodes have one home | The start fails unless the storage refuses writes whose condition is not met. |
| Only a trusted node's word moves a home, or has one stood by for | Each message between nodes is signed for one node, one sort of thing, one transfer or standby, and one kind, and read by the key an operator pinned. Whoever has the bucket's key can delay either or make it fail, and can neither send a home nor receive its keyring. |
| No takeover while the primary may be at work | The claim has to stand unchanged for longer than a primary goes on without writing it, by the standby's own monotonic clock, and is replaced only in the place of that very version. |
| No takeover with a stale keyring | The standby's Teller has to hold the revision that the primary named last, for the claim's own generation, as read at that moment. Old messages are known by a signed count, and no import lowers a floor. |
| No home is opened with less than it was known to have | `cyfr-hostd` is each home's rollback witness, at a socket that only the home's own user is answered at, and no home starts without it. What it knows goes ahead of the home to another node, signed, and is on that node's disk before the home starts there. |
| No takeover by the bucket's word | A home on standby opens only once this node's operator asked for it, which is in `hostd.db` first. |
| No restore gives back what was taken away | A `hostd.db` that was put back does not have the number that a file beside it has, which is in no backup. No home of it opens before its own restore is declared, whoever put it back and however often, and no other node is trusted by it before this node's operator says so. |
| No home reaches what nodes say | Messages are outside `homes/`, the only prefix a relay has. |
| Per-home Locus credentials | Drawn for one opening of one home at one node and taken away as it closes; never logged, never stored in `hostd.db`, and never placed in another home's description or in a container's configuration. |
| Only a trusted node has homes run elsewhere, or runs them | Both ends of a connection show the key an operator pinned, by TLS 1.3 with no authority and no resumption, and each message is signed for one node. |
| No old credential comes back | Each is of an epoch that only rises and is on the KVM node's disk before the credential is. It is given and ended by the word of one node alone, whichever others are trusted there, until that one has signed the home over or the KVM node's own operator says otherwise. |
| No home says whose word its Teller takes | On a node that places homes, root alone writes `loci.json`, in a folder that neither of the home's users writes in, before a place is answered; it names no node that the home is not at. |
| No person's disk is deleted while the home may still need it | What programs keep on a node is deleted by the home's removal, once every other node has said that it is done and the claim is retired, and on the node a home left, once its claim names another; no other step of a transfer or a standby touches it. Until the home's row is gone there, no other node has it be placed there, but for one that stands by for the home or that it is yet to be handed to: that is placed by the word of the node that has it alone. |
| No home gets another's disks by its id | A home comes to a node, is placed there, or has something deleted there only by the word of the node whose word the disks are there by, or by a handover that one signed for that home, that node and that opening. The bucket's key makes none. What nobody is known to have is given to nobody. |
| No home is gone while another node keeps its people's disks | Each node is in a signed list before the home's first place there, and the list goes with the home's claim, also by a takeover. `home remove` fails, and names the node, until each of them has said, signed, that they are deleted. |
| No node decides for another | A node drains, is drained, and is used again by its own operator alone; another reads its signed word. A home's place there, and the room held for it, are the word of the node that has the home. |
| No home takes all the room | On each node one home has at most half of the memory held for it, in a bounded number of parts, and it is paced. |
| A person's disk is never begun anew elsewhere | A home that names a node is placed there or nowhere. |
| No machine is taken away with something on it | `node drained` succeeds on the node's own signed word alone, given once nothing is there and nothing can come. |
| Homes share nothing here | Each home has dedicated processes, memory, UIDs, directories, and sockets, shared with no other home. In the node's Locus each of its people has a UID, a disk, and a VM that no other home's has. |

Visibility boundary exposed by `cyfr-hostd` to a node operator:

| Operator sees | Operator does not see |
|---|---|
| Hostnames, home IDs, states, and disk usage | Paths, queries, headers, or bodies |
| Memory and CPU per home, plus wake and exit times | People, athanors, threads, files, or vault entries |
| Next scheduled wake timestamp | What work is due at that timestamp |
| Byte counts and HTTP status classes | Sessions, keys, or setup links after their one-time display |
| Which nodes a home is known at, and each node's totals of virtual machines and disks | Whose they are, how many a home has, or what runs in them |
| Which nodes a home's claim names, how long its log is and how long the claim has stood, and where a home moves | What the log and the copies hold, or what Teller sealed |

The node operator holds root on the host: the table above defines what `cyfr-hostd` itself exposes, not what a root operator could inspect directly on the machine.

## 6. Testing and speed budget

Verification for `enterprise/` splits into fast pure-rule checks, full race-checked module tests, a 20-home benchmark, license boundary enforcement, and a release-boot parity proof.

| Level | Scope | Command | Budget |
|---|---|---|---|
| Rules | State machine as a pure function, hostname routing, header stripping, backoff, and exit codes | `go test ./internal/homes/... ./internal/route/...` in `enterprise/` | Under 1 s |
| Module | Full daemon behavior against a fake home and a fake Teller, and an S3 stand-in that checks signatures, digests, and conditions, or ignores one of them; a home's transfer between two nodes, its takeover by one that stands by, each node ended at every step; every case of `witness_wire.json` and `place_wire.json` at a home's own socket; and placement, the handing on of a home and the deletion of what it keeps between nodes that each have a key, a database, a Locus folder, and a TLS listener of their own | `go test ./... -race` in `enterprise/` | Under 60 s |
| Benchmark | 20-home private RSS and wake latency benchmarks | `enterprise/bench/` | Reported, then enforced as a ceiling |
| License boundary | Confirms no Apache-licensed component depends on `enterprise/` | `tests/license_boundary_test.py` | — |
| Real programs | A home of the real `cyfrd` and `cyfr-teller`: opened, killed, moved, taken over, and refused with files that were put back | `enterprise/test/boot.sh PROGRAMS`, CI job `real-programs` | Under 2 min |
| Parity proof | Create home, open setup link, sign in, close, wake on request, and remove | `tests/release-boot/enterprise.sh`, on the hosting machine's image; CI job `hosting` | — |

CI lane: `kernel-fortress.yml` ([VERIFICATION.md](../VERIFICATION.md)).

## 7. Test doubles and integration contracts

Sibling modules build and test against frozen wire fixtures and fakes without blocking on `cyfr-hostd`:

| Sibling | Builds against | Without waiting for |
|---|---|---|
| `cyfrd` | `host_control.json` and a fake host | `cyfr-hostd` |
| `cyfr-hostd` | Fake home and fake Teller | `cyfrd`, `cyfr-teller` |
| Teller | Its CLI flags and exit codes | `cyfr-hostd` |
| Opus | The description's `locus` field (identical hosted and self-hosted) | `cyfr-hostd`'s Locus folder |
| The `cyfr` CLI (`apps/codex`) | Operator command names, flags, and printed CLI golden output | A running node |

**Frozen contracts:** `host_control.json` pins the description fields, descriptor numbers, status lines, and exit codes; `replica_wire.json` pins the relay's frames, keys, answers, and claims; `witness_wire.json` pins what a home and its witness say; `place_wire.json` pins what a home that asks for a place is answered; CLI golden fixtures pin the operator commands.

**Cross-module contract requirements:**

- [cyfr-host.md](cyfr-host.md): a home drains and exits when its status pipe reader closes, plus a dedicated exit code for a lost generation claim.
- [arca.md](arca.md): the conditional generation claim and ship deadline semantics.
- [teller.md](teller.md): Teller's sealed export and import of its `teller/` directory.
