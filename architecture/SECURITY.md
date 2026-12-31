# CYFR Security

This document defines CYFR's trust model, authority rules, witness types, credential lifecycle, network and browser boundaries, and threat proofs in the present tense of its target state. A *(Not built yet)* note marks hardening capabilities not yet built.

Every security statement here specifies three things: **the rule**, **what enforces it**, and **what it does not cover**. A rule without explicit limits is incomplete.

> **Related:** [ARCHITECTURE.md](ARCHITECTURE.md) (system shape and ownership) · [VERIFICATION.md](VERIFICATION.md) (proofs and test layers) · [README.md](README.md) (overview and glossary)

## 1. Trust

### 1.1 Trusted

- The home's own control-plane binaries (`cyfrd`, `cyfr-teller`).
- Prism's two trusted hosts, each trusting its home alone: the native host program (`apps/prism/`, whose platform code is *(Not built yet)*; no release ships it), and the kernel document a home serves to a browser (`web/prism/kernel/`).
- The host machine's operator and the local `cyfr` CLI.
- Home administrators—strictly for home settings, membership, and door policy, never for reading personal athanors or unseated shared threads.
- The home's data directory (SQLite database, blobs, and Teller keyring).
- Each user's passkey and device key, and the device that holds them: its operating system, its WebView engine's process sandbox, its key store, and its own browser, where the account pages run.
- The account directory (for ordering public-key logs and reporting closed accounts—an unsigned HTTP `410` with JSON `{"error":"gone"}` from the configured directory can end access, never grant it) and its served account pages. The registry at the same address is believed about the one name an account holds, which nobody signs: a home shows that name to the people it admits, and to the platform of a chat that one of them has paired, on a card they are asked there about what others read, and decides nothing by it. Every call names a person by their id. By asking, a home tells that registry the account identifier of each admitted person with a live athanor whose account log it already follows at the directory (those paused, or with a live session, a non-removed device, an active standing, a live share, an open invitation, or—as an administrator—a live OAuth client; [sanctum.md](modules/sanctum.md) §4.7) and of nobody else, from the home's own address and at the time it asks, about once a day for each and when one of them signs in; requests made one after another can be told to come from one home. It sends no home identifier, no person id, and nothing of what anyone does there. A name the home has read stays shown while the registry cannot be asked.

### 1.2 Not trusted

- AI models and all model output; reagents, programs, external tool servers, and web pages visited by the browser.
- Everything a thread carries: its canvas document, its assets, and whatever a model, a reagent, or another member put there. It reaches every part of CYFR as data, and nothing in it runs.
- Prism's application (`web/prism/app/`), on either host: it renders product UI and the canvas and holds no authority and no credential.
- A return link the operating system delivers to a native client (`run.cyfr.app:`) *(OS delivery: Not built yet)*: any program may imitate or intercept it, so it is transport and never evidence.
- Another user's session, another home's claims, or any chat platform's claims about user identity.
- Any payload returned by Locus.
- A registry, CYFR's own among them. Its certificate says who answers, and nothing of what it answers: without a signer chosen for a namespace (`registry.set`), an entry of it is whatever its registry says it is, and so is which version is the latest. What bounds it then: nothing called `local`, and so nothing that ships with CYFR, is ever got from one; every part is held to the digest its manifest names; a version that is stored never changes; what was got is not used until its person chooses it; and once it is, its manifest and what its person allowed hold it as they hold any other.
- `cyfr-hostd` and `cyfr-link` for anything beyond network connection origin.

### 1.3 Stated limits

These limits are real and must be communicated honestly to users—never papered over:

1. **Compromised operator or administrator.** An attacker who can replace the home's binaries bypasses fresh confirmation; fresh confirmation defends against stolen sessions, not host compromise.
2. **Compromised home during secret entry.** If `cyfrd` is already compromised when a user types a secret, it can serve a browser a modified kernel document that steals it. Client-side sealing protects already-stored secrets, secrets traversing proxies/`cyfr-hostd`, and secrets passing through a healthy `cyfrd`'s memory, logs, and crash dumps—not against a compromised home.
3. **Credential spend under `cyfrd` compromise.** A compromised `cyfrd` can instruct Teller to attach a stored credential to its sealed destination, in its sealed place of a request, but cannot read attach-only plaintext, redirect it elsewhere, or have it put where the service would show it. It carries a disclosed secret without a key that opens it, and can name no key of its own for one (§5). It still decides which run or program is shown a disclosable secret, so it can start one that gives the secret away.
4. **Disclosed secrets in runs.** By design, a secret explicitly disclosed to a run is plaintext inside that run. Teller seals it to a key the runner drew and the home's Locus signed for, so nothing between the two reads it.
5. **Program sign-ins.** Credentials stored inside a program's kept folder are readable by that program and anything else the user runs alongside it; a provider's key attached through Teller stays out of the sandbox, and a program given one needs no sign-in there. Whatever runs beside that program can still spend the key while its session lasts, on requests to a model at the address its person signed for; it can read the key at no time.
6. **Bearer artifacts.** Home snapshots, recovery codes, and live sessions grant authority to whoever holds them.
7. **Compromised unlocked device** *(key store, lock watch, and user presence of every platform but macOS: Not built yet but on Linux; no release ships the native client)*. A native client's device key is one Ed25519 key, and signing is software: the host opens the seed into its own memory for one signature and overwrites it. How the seed is kept at rest depends on the platform *(where it is Not built yet `apps/prism/platform` answers that it has none, and nothing is signed)*:
   - **macOS:** encrypted to a non-exportable Secure Enclave key (`chip`), in a file its person alone may read. A Mac without an Enclave is not enrolled.
   - **iOS:** encrypted to a non-exportable Secure Enclave key (`chip`).
   - **Android 12 (API 31) or later:** encrypted under a non-exportable Keystore key that the system reports as StrongBox or a trusted execution environment (`chip`). A device whose key is software-level is not enrolled.
   - **Windows:** encrypted to a non-exportable TPM 2.0 key (`chip`); without a TPM, under the user's own data-protection key (DPAPI), reported as `software`.
   - **Linux:** in the desktop's own keyring (Secret Service), reported as `software`. Its strength at rest is that of the password the keyring opens with: a keyring without one protects nothing at rest. On a computer that signs its person in by itself, a keyring with one stays locked, and so does the key, until they open it. While it is open, every program of theirs can ask it for the seed.

   `holder_kind` is what the device reports of itself. **The lock is the host's, not the key store's.** No platform's key store is trusted to refuse while the screen is locked: a Mac's Secure Enclave and a Windows data-protection key each open for their user whether the session is locked or not. The host watches the device's lock and suspend state itself, opens the seed and signs only while that state is unlocked, and counts an unknown state as locked. What sealing itself protects is therefore a copied disk and a device that is off, to the strength of the hardware or the sign-in holding the seed; on a running, locked device the protection is the host's own refusal, and a software-protected seed is as safe as the user's sign-in. Malware running as the person on an unlocked device, or a compromised native host process, can use the key or copy it and use the copy elsewhere, and holds the home's session meanwhile. The user-presence check before a fresh confirmation is the host's own, so it does not bind such malware. Whoever has a device's key leaves none at the account that outlives it (§2.1). Removing the key at the account erases no copy. It makes the key and every copy useless at a home once that home reads the removal from the directory, at its next poll (§14); until then a copy still signs there.
8. **Directory outages and closures.** When a home cannot reach the account directory, it relies on cached keys across its 5-minute default poll cycle until the 24-hour default freshness window expires (both configurable shorten-only in `home.json`, never longer than defaults, with `freshness >= 3 × poll`), then pauses externally reached standings and what the person shares (and all non-reducing work when any public session or device exists) until the directory is read again. When the configured directory answers HTTP `410` with JSON `{"error":"gone"}`, the home atomically ends all sessions, devices, active work, shares, unused invitations, every unused yes, and unfinished provider sign-ins of that account and refuses cached-key fallback everywhere (including on localhost); access resumes only if the directory later serves a valid signed log for that account.
9. **Inside a program's sandbox.** The Gate governs CYFR operations; actions a coding program performs with its own internal tools inside its sandbox are bounded by the sandbox, not the Gate.
10. **Namespace sandbox vs. VM.** Per-person VMs isolate kept program sessions only when the Locus keeper grants the VM wall (requiring KVM, `/dev/net/tun`, guest files, guard support, and enough work-pool memory for a VM); reagent runs always execute in the runner's own namespace. Where the keeper instead runs programs in Linux namespaces on the shared kernel (whether KVM is absent or memory is insufficient for a VM), a namespace sandbox cannot defend against Linux kernel exploits; the Locus keeper records its decision in `/run/locus/wall` (`cyfr-locus wall`), and `cyfr up` asks the running keeper after startup confirms and warns when programs run in namespaces or when the keeper cannot be asked.
11. **Hostile package in Prism's application.** A compromised npm package in the application bundle, on either host, reads what the session may read in the home its realm serves and calls any operation that is not `kernel_only`, unprompted, including sending messages as the user and starting turns; runs and turns keep their read-scope card. It publishes nothing: making a version public is signed for (§6.2). It cannot read a secret, the session, a certificate, or the device key, open a socket, reach the system surface, settle a card, or sign. It can have the home ask a registry that its person or the home chose, CYFR's own unless somebody changed that, for entries by any name and any words, and so tell whoever runs that registry about 200 bytes in a name, or 200 characters of searched words, which are up to 800 bytes, a request; it cannot have another address asked. It can also list for its person, without a signature, a registry that the home's administrator signed for, and that one stays in the person's list after the administrator takes it away. A package that shipped in the bundle runs in every home's realm in turn, and can send out what it reads where an engine leaves peer connections open (item 13). In the native app, which asks nobody before a copy, it can also put a text of its own on the clipboard while its person works in its window and nothing of the host's is open: what is pasted then is worth a look. In a browser its person sees the text first.
12. **Membership after restore.** A restored home trusts its snapshot's membership list. Anyone removed after the snapshot was taken can sign in again until an administrator removes them again. Restore does revoke all sessions, keys, devices, shares, and channels and displays the active member list to administrators—nothing outside the snapshot records post-snapshot removals.
13. **Engine egress from the application.** The application's content policy leaves it no network path, yet Firefox and the WebKit engines (`WKWebView`, WebKitGTK) do not hold peer-connection packets to that policy, and what Chromium, WebView2, and Android WebView do is recorded per engine. Where an engine leaves them open, a compromised application package can send out what its session reads. The build refuses a bundle that names a network API, and the native host removes the peer-connection constructors at document start; both are defense in depth, not a boundary. A malicious canvas payload gains nothing here, because it never executes (§9).
14. **Rollback witness bounds.** Teller's generation floor rejects databases older than the previous opening. The rollback witness covers every acknowledged opening and authority reduction, leaving only unacknowledged revocations right before a crash. It is `cyfr-hostd` for a home it hosts, over a `witness.sock` that only the home's own user is answered at, and it goes ahead of the home, signed, to a node that receives it or takes it over ([enterprise.md](modules/enterprise.md) §4.8). For any other home it is Teller: self-hosted homes have no off-host witness to detect database and `teller/` being rolled back together ([arca.md](modules/arca.md) §4.8–§4.9).
15. **One home's realm, and what it does not contain.** One application realm serves one home. In the browser host each page serves its own origin; on desktop `apps/prism/shell` creates a non-persistent `main` WebView and waits for window destruction (`WindowEvent::Destroyed`) before creating the next generation *(independent verification of web-content process termination in `tests/prism-app-proof` and live network transport are Not built yet)*. On Android *(Not built yet — mobile builds are refused at compile time)* the process itself ends, and what its one persistent WebView profile held on disk is deleted at the next start, before anything loads, not at once. A hostile home, such as a hub whose operator skips its own inspector and serves a crafted asset that takes over the engine's renderer, therefore takes over the realm of that home alone: it holds no other home's session, bytes, draft, or storage, cannot post there as the person, and cannot start a turn there. Three things remain outside this containment: a compromised shipped bundle, which runs in every home's realm in turn (item 11); peer-connection egress where an engine leaves it open (item 13); and an exploit that escapes the engine's sandbox into the native host process, which is item 7's case.
16. **Canvas presence is unrecorded.** `canvas.tell` shows the other people seated in a thread where someone is looking, and no decision record says that it did. It is the one operation that shows anything to others unrecorded: a `read` in the catalog because it changes no state. It is allowed because it is a person's own live act, among people seated with them, of positions alone, and gone when their screen is. It stays off the `turn` and `run` planes, and closing the canvas is the way out of it ([canvas.md](modules/canvas.md) §5.1).
17. **What a canvas can show.** A board or a scene can picture a card pixel for pixel; no rule on content prevents that, it authorizes nothing, and real cards appear only on the system surface. An `aloud` card shows every word, number, and coordinate of a batch but names a brought picture or model by path, hash, size, and the names inside it: what its pixels or shape say, the person sees by opening their own file first. A form can ask for a password in plain words; no field masks it, and every answer is attributed and visible to all who can read the thread. A person who loses their seat gets no further piece or change, but what their device already holds stays theirs. The home's inspector proves an asset's structure and size, not that an engine's picture or texture decoder is free of flaws ([canvas.md](modules/canvas.md) §5.2).
18. **Copies a host does not own.** `prism-host` zeroizes the owned form and secret buffers it handles (what is typed on the host's own pages, and OAuth codes) on drop. A typed secret is sealed in the system surface's document and never reaches it. A seed is overwritten after each signature, and a session is `prism-net`'s *(Not built yet)*. No memory page is locked. Even where built, the host cannot promise erasure for a secret's characters inside the system WebView and the keyboard that typed them, the WebView's own message buffers, the platform key store's working memory, or swap. On Linux a seed passes over the person's bus only under a key that the keyring and the app agree on for one visit, and the app's process is not dumpable: no core file has its memory, and no other program of the person's reads it.
19. **Homes that share a Locus share its room.** What one home on a hosting node runs, keeps, or is told is no other home's, but how soon it is served is not its own alone. One home can hold every build slot, and two or three that take their whole shares of the builds or programs role's room together can have every other wait for room for a request or an answer: for up to 15 seconds each time, and long enough, repeated, for a program session's lease to lapse. What stands still in the runtime role, a runner that does not read or a home that does not send, holds one piece of 64 KiB, and nobody waits for it. One home's own full runners may make that home wait: its stream carries 512 questions at once, 384 of them its guests', and what it and its runs ask has a quarter of the room there is. A limit for a home as a whole is *(Not built yet)*.

## 2. Authority

### 2.1 Who acts

Every actor inside CYFR authenticates through a specific mechanism and resolves to a single person:

| Actor | Authenticated by | Acts as |
|---|---|---|
| Person in Prism's browser host | Session cookie minted via signed sign-in | Themselves |
| Person in Prism's native host *(no release ships it; platform key stores: Not built yet)* | Per-connection proof of the device's key on the device channel, and the session it unlocks there, kept in host memory | Themselves |
| Schedule, webhook, or feed | Persisted standing row | Owning person, within the standing's ceiling |
| Paired or external chat channel | Platform signature plus pairing row, or external channel token (`channel.create`) | Owning person, strictly within the Aqua-only channel ceiling (§10) |
| Reagent run | Attempt keys and attempt fence | Owning person, within the manifest and what they allowed |
| Aqua turn | Turn fence | Owning person, limited to tools offered by the soul and declarative `turn_card` (`none \| scoped \| once_only`) |

**Every actor resolves to one person.** There are no group principals, shared assistants, or service accounts ([ARCHITECTURE.md](ARCHITECTURE.md) §5.9).

Effective rights are always the **intersection** of the person's home standing, any channel ceiling, the manifest, what the person allowed, and (for shared threads) a live seat. Nothing widens another bound.

A paired or external channel's ceiling is §10 (Aqua-only: messaging, stopping turns, and card settlement within channel limits). Schedules, webhooks, and feeds call no operation by name. No standing reaches `scope: home`, whoever its person is.

**Who changes an account.** An account is a public log of its keys, and every reader checks each entry itself. A passkey of the account or its recovery code adds and removes keys, a passkey never itself; the recovery code alone adds another code, or recovers the account, which replaces every key and code. A device's key changes nothing: it signs its person in and confirms, and no more. The account service takes no entry that one signed, and the registry no request. Where a log has such an entry all the same, from before or from a service that took it, the account is spoiled: nobody follows it, it signs nobody in, and it takes nothing but a recovery, after which it is good again with the keys that recovery lists, so none that the device added is left. An entry that does not follow for any other reason breaks a log for good.

### 2.2 What each may do

Homes have only two membership tiers—members and administrators—and zero role hierarchies inside athanors or shared threads:

| Role and context | Allowed | Forbidden |
|---|---|---|
| Person in their own athanor | Full control | Transferring ownership or letting another person act as them |
| Anyone else toward that athanor | Using explicitly shared items, and reading of each whose it is, what its owner calls it, its kind and its hosts, as they are then (`share.list`). The card its owner signs says so | Reading anything else of a shared item, such as its paths, its methods or its id. Discovering whether any unshared item exists |
| Anyone admitted, toward everyone else admitted | Reading each one's id and the name their account holds (`shared_thread.everyone`), to write to them or seat them | Learning from the home anyone's account identifier, whether they administer the home, how far they have read a thread, or anything they keep. A name leads to its account at the registry, which answers anyone who asks by name |
| Seated member in a shared thread | Read, write, add/remove members, rename, draw on the canvas (all seats equal) | Closing the thread for remaining members |
| Anyone unseated (including administrators) | Nothing—receives `not_found`, identical to a missing thread | Reading, writing, or listing membership |
| Home administrator | Door policy, invitations, caps, home settings, denying members, viewing content-free usage totals (by person, kind, and day), reading the account of everyone the home knows and the name last read of them, those who were removed too (`door.list`) | Opening any athanor, reading unseated shared threads, settling another user's cards |

An administrator may archive a denied person's athanor, view its byte size, and erase it unread. No operation exposes athanor contents to administrators, and none may be added without amending this section.

### 2.3 When a person leaves

Removing or denying a person commits one atomic transaction that ends all of their sessions, device admissions, shared-thread seats, open cards, and shares, and suspends all of their standings. What others shared with them by name ends with it, for good: let in again, they have what they are given from then on. What is shared with a thread or with everyone stays, for those who are there. Any two-person pair thread they belonged to closes, as does any group thread left empty. Their athanor is archived and remains sealed. Messages, artifacts, and whatever they drew on a shared canvas stay in those threads; any shared credentials or schedules others depended on stop immediately, and another member must set up replacements.

## 3. Witness types

Core authority and isolation invariants are encoded as unforgeable Rust witness types so violations fail compilation:

| Witness | Constructed exclusively by | Proves | Does not prove |
|---|---|---|---|
| `Admitted<Op>` | `sanctum::Gate` | Operation call passed Gate admission, under a recorded decision unless the catalog marks the operation an unrecorded read | That standing still holds at commit (`enter` re-checks inside the transaction), or that a turn was asked to act in the thread it names (`acts_in`, read under its live fence in the transaction) |
| `Repeat<Op>` | `sanctum::Gate` | A keyed call is being made again under its key; it only reads | That the caller may still have the kept answer (`acts_in` and `read` re-check the fence, the turn's place, and the live seat in the snapshot that reads it) |
| `WriteTx<'lease>` | Arca's writer thread | Home lease was valid when the transaction started | That external side effects were fenced |
| `AthanorGrant<'x>` | `sanctum`, inside transaction `'x` | Valid strictly within transaction `'x` (never usable in a sibling transaction) | That Sanctum picked the right athanor |
| `SeatCheck<'x>` | `sanctum`, inside transaction or snapshot `'x` | Same single-transaction `'x` binding for a live thread seat | That Sanctum actually queried the seat row (verified by Sanctum's own tests) |
| `EndingCap<'x, D>` | `sanctum::Reactions::left` and `sanctum::SharedThreads::due`, inside transaction `'x` | One thing that one person had begun in one thread is open there, and is due or older than their leaving; it may be ended once | A seat, or read or write access of any other kind |
| `PurgeCap<'x>` | `sanctum::Reactions::purge`, inside transaction `'x` | Scope is being erased and remaining rows may be deleted | Read or write access of any other kind |
| `AthanorTx`, `SharedTx` (and read twins) | Transaction given `AthanorGrant` or `SeatCheck` | Every statement accesses rows of exactly one owner | That the chosen owner matches business intent |
| `SecurityCap` | `Store::open` (once per open) | Holder may access security tables and mint grants/seat checks | Caller authorization |
| `Allowed` | `sanctum::cards` | Guarded call was allowed for this specific entry, target, or address, or attaches a person's own registry credential for their own session/device call or for a turn call whose person allowed it for that credential (never a run or standing) | A yes to any second call |
| `Cleared<'x>` | `sanctum::Flow`, inside transaction `'x` | All currently seated thread members can read all sources of this write, or the acting person allowed it for this exact seat set | Clearance for any subsequent write |
| `Confirmed` | `sanctum::cards` | Account key signed this stored confirmation record and consumed it here | That the user read the preview carefully |
| `Secret<T>` | Public constructor | Bytes cannot print, serialize, clone, or outlive drop | That code calling `expose_secret` did not copy them |

Universal rules for witness types:

- Private fields; no `Clone`, `Default`, `Serialize`, or `Deserialize`. Only `Secret<T>` has a public constructor.
- Each witness has `trybuild` compile-fail tests in its owning crate ([VERIFICATION.md](VERIFICATION.md) §4.2).
- Test-only constructors live behind a `testkit` Cargo feature rejected in release builds.
- `#![forbid(unsafe_code)]` is required on `prima`, `arca`, `sanctum`, `compendium`, `opus`, `canvas`, `aqua-core`, `aqua`, `aqua-memory`, `emissary`, `cyfrd`, and `teller`—otherwise witness types would degrade to conventions. Of the native client's crates `prism-host`, `prism-net`, and the shell forbid it too; `prism-platform` alone may have some, for the operating system's key-store, lock, and presence bindings, and denies any that does not say why it is sound.

```rust
// The pattern every handler follows. In a person's own athanor:
async fn share(&self, call: Admitted<ShareCreate>) -> Result<Shared, Refusal> {
    self.store.write(Lane::Normal, move |tx| {
        let athanor = tx.athanor(&call.enter(tx)?);     // standing read again, here
        call.consume_confirmation(tx)?;                 // the signature is spent in this commit
        athanor.run(&ADD_SHARE, params! { id: …, subject: call.args().subject, … })?;
        Ok(Shared { … })
    }).await
}

// In a shared thread:
        let seat = call.seat(tx, thread)?;              // the seat, read in this transaction
        tx.shared(&seat).run(&ADD_MESSAGE, params! { … })?;
```

## 4. The gate

Every operation passes through one entry point, `Gate::admit`, in strict order; the first failure aborts immediately:

1. **Known.** Operation exists in the catalog and is enabled on the caller's plane.
2. **Shaped.** Arguments match the operation schema; unknown fields are rejected, and omitted optional fields never widen scope.
3. **Who.** Caller matches the operation's allowed actor class (anonymous, person, standing, run, or turn).
4. **Whose.** Caller resolves to one active member whose athanor is live.
5. **Where.** Target scope is accessible to the caller (their athanor, the home for administrators, or a shared thread they sit in); otherwise return `not_found`, identical to a missing resource.
6. **May.** Key/channel ceiling and execution plane permit the operation's effect.
7. **Room.** Storage reserve and rate limits allow the operation.
8. **Fresh.** If the operation requires fresh confirmation and no signed confirmation card is attached, raise a `FreshConfirmation` card and return `confirmation_required`. It is asked of whoever can sign: a person, in their session or on their device. A turn cannot sign, so its call of such an operation is not asked here. It passes only because its person is asked instead: the catalog refuses an operation that is signed for and open to a turn unless a turn's person allows it each time (`turn_card: once_only`), on a card that only the system surface answers (§6.1). A run cannot sign either and has nobody asked in its place, so the catalog refuses an operation that is signed for and open to a run.
9. **Once.** Replayed idempotency keys return the original result; reusing a key with different arguments returns `conflict`.
10. **Recorded.** Persist a decision audit row (unless the catalog marks a pure read unrecorded; `canvas.tell` is the one such read that shows other people anything, §1.3 item 16).

Every authenticated refusal is recorded in SQLite, of an unrecorded read too (30-day fixed retention), within a budget of rows. An unrecorded read leaves no row only when it is admitted. `canvas.tell` is one: its admission is unrecorded, and the `canvas.presence` items that carry what it told to other screens are ephemeral stream delivery, never decisions. Decision records store actor, operation, scope, outcome, sizes, digests, and `read_scopes`—never argument text, messages, file bytes, or secrets.

**What takes authority away is always recorded, and nothing holds it up.** Such a call has its decision in the very transaction that takes something, in the control lane: under its own name, with its key and how it ended. If that transaction cannot be written, nothing was taken and the call says so. Nothing is written before it, so neither a flood of other calls nor a depleted reserve stands in its way. The same holds for an answer to a card that allows nothing: a refusal, a cancellation, and a signature for an operation that only takes authority away. There can be no more of these decisions than there was to take, except that an administrator's `door.deny` of an account the home has never met makes a rule each time it names another.

**A budget of rows for the rest.** Rate limits bound what most calls write down. Three things have none: a refusal, a call that would take authority away and finds nothing to take, and a subscription. Each caller has 100 rows an hour of the first two together, and 100 of subscriptions. What is past that is counted in memory by the name of the operation and how it ended, which is the class of its refusal or what it came to, with one name for all the catalog does not have, and is one row for each. Such a row has the sentence of a refusal only where all it stands for were told the same. A caller who hides behind a hundred refusals is still named for what they tried next. While the storage reserve is depleted, all of this is only counted. Whether there is room is asked where a row is written, not where it waits to be. What was counted is written once an hour, when there is room, and as the home closes even without.

**Whoever the home does not know takes none of its storage.** Their refusals, and their tries at signing in, at a code, at a token, and at a delivery, are counted in memory alone, whether or not the home has room. A wrong pairing code also adds to the five that end that pairing, in the row the pairing has. Of each kind of try the home counts at most 4,096 strangers at once. Past that, whoever tried least is forgotten: nobody is kept out by how many others there are, and more than that many together are held to no limit each.

**What a restart forgets.** The rates of the present minute, for people and strangers alike, and the hour's budgets are in memory, so a home that opens again counts from nothing. A home that closes writes down what it only counted, with what was still on its way, and has five seconds for it. One that could not says so in its log. It loses that count since the last hour, as one that is killed does, and never a decision about what was taken away.

**Re-verification at commit.** Admission and execution happen at distinct times. `Admitted::enter` re-reads the caller's standing revision inside the write transaction and fails if it changed. The administrator's role is no part of that revision: for a call declared `scope: home`, `enter` reads there that the caller administers the home, and fails if they do not. For external effects (outbound HTTP, starting a run), the module commits an intent row under the same check before executing the side effect.

**A turn's place.** A live seat says that a person may be in a thread. It does not say that this turn was asked to act there. `sanctum::ExecutionFences::place` answers a turn's own thread and the one shared thread it was asked beside, from the row that holds its live fence, and a handler asks it inside its transaction through `Admitted::acts_in`, or `Repeat::acts_in` for a keyed call made again. It is asked before anything else is answered. A turn that names any other thread is answered `not_found`, whatever seats its person has. All it may do there is read what is said, where its person has their Aqua listen: where they sit and do not, `tile.list` and `file.offers` say that (`aqua_not_listening`), while `memory.recall` checks `aqua_listens` itself and leaves that thread out without a word. `schedule.set` is the one exception: a turn may have a note put into another own thread of its person's later, and its person is asked first, on a card that names the thread.

**One key, one answer.** A key and the answer an owner keeps under it last 30 days by one Sanctum constant. The Gate writes that a call ended after the handler's commit; a call whose process ended between the two is answered `uncertain` when repeated, never answered by guess. A call that only takes authority away ends in that commit itself.

## 5. Credentials

### 5.1 The life of a stored credential

Stored secrets are HPKE-sealed by Prism's trusted host directly to Teller's intake key, persisted by `cyfrd` as opaque envelopes, and opened solely inside `cyfr-teller`. Both hosts seal—WebCrypto in the browser kernel, `prism-host` natively—and build the same message byte for byte, held to it by `teller_intake.json`:

```text
 trusted host                        cyfrd                                  cyfr-teller
      │◄─── vault.intake: intake key ─────┤◄──────────── public intake key ────────┤
      │                                   │                                        │
      │ the person fills in the host's page: name, where it may go and in what     │
      │ place of a request, whether code may ever see it, and the secret           │
      │ seal the secret to the intake key, with that binding as associated data    │
      ├── vault.put(…, sealed) ──────────►│ raises a confirmation card             │
      │ the person signs it               │                                        │
      ├── vault.put(…, sealed, card) ────►│  seal(sealed, binding from the call) ─►│ opens it only if
      │                                   │                                        │ both bindings agree
      │                                   │◄────────────── envelope ───────────────┤
      │                                   │ stores bytes it cannot open            │
      │                                   │                                        │
      │              a run's request with this connection, its line answered        │
      │                                   ├── send(envelope, request, address) ───►│ checks destination,
      │                                   │                                        │ address and generation,
      │                                   │                                        │ attaches where it is
      │                                   │◄── response, credential masked ────────┤ bound to go, sends
```

Every envelope cryptographically binds its **binding** as associated data: home, athanor, entry, revision, kind, allowed destination, its place in a request, and disclosability flag, and for an `oauth_client` also its client ID and token endpoint. The host asks `vault.intake` for the key before every seal and seals the kind's own document: `{value}` for `api_key`, `chat`, `signing`, and `registry`; one member for each field of a `bundle`; `{client_secret}` for an `oauth_client`. An `oauth` entry, an account its person signed in to, is never sealed by a host: Teller seals what it redeemed. Teller opens a message sealed to its current intake key, or to the one before it for a day after a rotation. A secret that comes after that is stored nowhere, and its person is told to enter it again ([teller.md](modules/teller.md) §4.3). Two kinds are bound to no destination and to no place in a request: a `bundle`, which is for code to be shown, and a `signing` secret, which is only compared. The destination and the place bind what Teller sends: code that was shown a disclosable secret can send it anywhere it may reach, and the card its person signs says so. Because the binding is locked at intake where the user typed the secret:

- **Narrowing** (fewer hosts, methods, or paths; turning off disclosability) is performed via an in-place Teller rewrap.
- **Widening** requires re-entering the secret or re-authorizing OAuth. Teller rejects any wider rewrap, and no operation requests one.
- **The place in a request** is one header, one member of the query, or what the path begins with, each written with `{}` for the secret: `authorization: Bearer {}`, `?key={}`, `/bot{}`. A bot's token that opens a socket says before its header which member of the first message it is as well: `socket /d/token + authorization: Bot {}`. A bundle goes in no request, since a place says nothing of which field it is for: it is for code to see. The person reads it on the secret page and on the card they sign, the card of a run shows it, and Teller fills in that place and no other. A manifest, a tool server, a program's provider, a registry, and a chat platform each say where they read a credential, and one that is bound to go anywhere else is not theirs to use: that is asked at each use, so a credential stored in the place of another is held to it too. Another place is entering the secret again, like any widening.

### 5.2 What each compromise yields

| Compromised component | Stored credentials | Secrets disclosed to active runs | Decisions |
|---|---|---|---|
| Reagent or program | Can spend only the connections it was allowed, at their sealed destinations, in their sealed place of a request | Only values explicitly disclosed to it | None |
| Canvas document or asset | None | None | None: it is data, and pressing anything on it makes only a `canvas.act` |
| Prism's application (either host) | None | None | Non-card session actions in the home its realm serves (reading, posting, starting turns); cannot settle cards or sign confirmations |
| Prism's native host process | Cannot read stored plaintext; reads a secret typed while it is compromised | Only what its person's session can read | Its person's whole authority while the device is unlocked, fresh confirmations included (§1.3 item 7) |
| `cyfr-hostd`, reverse proxy, or tunnel | None | None | Can replay live sessions in transit; cannot forge confirmations |
| `cyfrd` | **Cannot read plaintext of non-disclosable credentials or OAuth refresh tokens.** Can spend at sealed destinations, in the sealed place of a request, while valid | Carries disclosed values sealed to a key that nothing it holds or derives opens. **Stated limits:** it chooses which run or program a `disclosable: true` secret goes to, and one it starts for that can send the secret out; and `Job::Mask` tells it whether text it supplies holds a disclosable secret or ends in the beginning of one, by which it reads such a secret a byte at a time. Non-disclosable secrets remain sealed inside Teller | Full control over this home's decisions |
| `cyfr-teller` | All credentials of this home | All | None |
| Copied home directory | All (keyring is inside) | Not stored | Restored authority is suspended on declared restore |

### 5.3 Rules

1. `cyfrd` contains no envelope-decryption code and holds no decryption key.
2. Teller verifies TLS certificates against the destination's hostname even when dialing an IP pinned by `cyfrd`; a mismatched IP fails the TLS handshake.
3. Plain `http` is refused unless the envelope's binding explicitly permits `http`.
4. Teller never follows HTTP redirects automatically. Each hop requires a new ticket, and credentials re-attach only if the new destination matches the binding.
5. Teller masks credentials from response headers and bodies before returning them to `cyfrd` across raw, standard/URL-safe base64 (padded and unpadded), lower/upper hex, JSON-escaped, and percent-encoded forms. Secrets shorter than 4 characters are masked in raw form only. A response body is passed on a set length behind where it has come to, at least 512 bytes and no less than the credential's longest form, and a line of it as it ends where the credential holds no line feed. So how much of an answer has come through says nothing of what the credential begins with. It passes on only an answer that comes whole and in its own form: a request that asks for a part is refused, and so is an answer that is one, or is compressed.
6. Secret disclosure commits its audit row **before** Teller seals the value for the run. Once disclosed, the run cannot invoke other reagents or tools, and all run outputs pass through Teller masking before storage or display. A file it writes is not masked but refused: Teller looks through what the run brings, with the end of what the file has where the run adds to it, and nothing of a write that would leave the secret in the file is stored. What is held so is the whole value, in each form Teller looks for, across every place where what was written meets in one file: a first piece that stays, halves in two files, and a value the run spells some other way are outside it.
7. Shared credentials are strictly attach-only; no manifest and no yes ever discloses another person's secret to code.
8. OAuth token exchange and refresh execute inside Teller; `cyfrd` receives only the opaque envelope, expiry timestamp, and granted scopes. Teller makes the PKCE verifier of every provider grant and never releases it, so a code brought by anyone else, for any other request, fails the exchange; the provider's redirect is always the home's own `/auth/oauth/callback`, for a browser and a native client alike. An `oauth_client` registered for the home may pair with a member's `oauth` account in another athanor of the same home: Teller enforces the client's destination covering the token endpoint and sends refresh tokens only to the account's own bound endpoint over TLS, while Sanctum enforces who may use the home's OAuth client.
9. Response masking is a safety net against accidental leaks, not a defense against malicious exfiltration—the real boundary is the run's manifest and the egress it was allowed.
10. A secret is disclosed only to a key that the home's Locus signed for ([teller.md](modules/teller.md) §4.6). The runner, or the backends service, draws the key pair in its own process, and the Locus signs the public half, as that one attempt's or that one start's, with the Ed25519 key `public/locus.json` names. Teller reads that file itself for every disclosure and takes no word of `cyfrd`'s for it. A home that is placed on another node of its hosting group has that node's Locus sign. Its Teller reads who that is in a file that root alone writes, in a folder that neither of the home's users writes in, and that names a node's Locus only while something of the home is there ([enterprise.md](modules/enterprise.md) §4.6). A key nobody signed for, a signature that is for another recipient, a recipient of another opening of the home than the present one, and a file that is missing or does not read are each refused as `recipient_refused` before any envelope is opened.

## 6. Cards

Every authoritative user prompt is a **card** owned exclusively by `sanctum::cards` ([sanctum.md](modules/sanctum.md) §4.10). There are four card kinds: `Line`, `Ask`, `FreshConfirmation`, and `RestoreChecklist`. A surface shows a card of no other kind.

1. **Surfaces render and relay; Sanctum decides.** Prism's two hosts, chat bridges, and the `cyfr` CLI all read the same row and call `system.settle`. Any surface submitting an unauthorized verdict is rejected.
2. **Server-authored display.** Card text comes directly from the persisted server record; untrusted fields are explicitly labeled, control-character-stripped, and rendered inert.
3. **Single settler.** Only the user owning the run, turn, or change can settle its card.
4. **Single-use exact execution.** The first settlement wins, and what was allowed executes once, byte for byte.
5. **Closed surface-verdict matrix.** `contracts/authority.json` enumerates every legal `(card, surface, verdict)` triple ([sanctum.md](modules/sanctum.md) §4.10). Anything unlisted is refused, and the conformance suite exercises the entire matrix.
6. **Only the system surface shows a card.** A trusted host presents every card in a container the application cannot draw in, script, or send input to, under the host's own line naming the home, its origin, and the account. The application learns that its host is asking and never what. Nothing drawn on a canvas is a card: pressing anything there makes a `canvas.act`, and `system.settle` takes a card's ID, which no node holds.
7. **A verdict is a fresh, guarded act.** A presentation is armed 400 ms after it is shown, by the host's clock. A verdict counts only as a press and release on one control while armed, echoing the presentation's one-use token; a focus change, a move, a resize, or being covered restarts the guard. An activation that assistive technology makes whole, with no press, counts once armed. `system.settle` and every other `kernel_only` operation are called only by a host's own code, from a generated list ([prism.md](modules/prism.md) §4.6–§4.7).
8. **Input forms are not cards.** Entering a secret or selecting share recipients uses a host's own page on the system surface, submitted as standard operations through the Gate.

### 6.1 Lines

Guarded calls not covered by a standing answer raise one of seven line types:

| Line | Triggered by | Scope of a standing answer, beside the caller |
|---|---|---|
| `http` | Unattached outbound HTTP request | Host, and the schemes and methods the manifest names |
| `credential` | Request attaching a vault connection | Entry or share, and destination: the hosts and methods the manifest names for it |
| `storage` | Filesystem/storage path access | Path prefix and action |
| `secret` | Disclosing a disclosable vault field | Entry, field, and addresses its person set |
| `ask` | Reagent invoking `ask` on an `Ask` card (returns `allowed`, `denied`, or `none` per `wit/host.wit`) | Action; the caller may be any |
| `tool` | Aqua turn or reagent run invoking an external tool-server tool | Tool and declaration digest |
| `aloud` | Writing into a shared thread whose members could not read all `read_scopes` | Source, shared thread, and exact member set (a new member triggers a fresh prompt) |

Rules of a standing answer:

- Re-checked on every use; revoking, narrowing, or replacing an entry—or reconnecting OAuth via `vault.authorize`—invalidates what was allowed before, a yes for one use that was not used yet among it (routine OAuth token refreshes that change nothing the account may do preserve them). A tool server or program that has a replaced entry is given the new one by the signature that replaces it, on a card that names each.
- **A yes is of the tool, not of a version.** Its caller is the entry as one maker makes it, and it covers exactly the line that was asked. It holds for every version of that entry that was chosen, so choosing another version of it asks nothing again, and what that one asks for beyond the lines that were answered is asked anew. **It is kept only for as long as its tool has a version that is chosen,** and ends in the transaction that leaves the tool with none: as its person goes back past the last of them to another maker's, and as the entry is switched off or removed.
- **Whose tool a version is goes by where the version is from,** and Compendium alone says it ([compendium.md](modules/compendium.md) §4.6). The makers are the release, this athanor (what was built or forked there), and a registry, together with the key its namespace was held to, or with none. What comes under the same name from another maker is another tool: nothing the one before was allowed is allowed to it, and asks for everything itself. A registry's versions that were let in by no key, and those let in by one, are of two makers, whichever came first. Going from no key to a key would be the safer way round, and asks again all the same: one rule for both, which only ever asks more.
- **A version that nobody chose is allowed nothing for good, and leaves nothing allowed.** Building a version and getting one store it, and their cards say that it does not run until it is chosen. Whoever names it exactly can run it all the same, a turn among them, and `run.start` asks nobody. So whatever it asks is asked each time, on the card `line_once` (`contracts/authority.json`, `unchosen`), and its card says that it can always be allowed once the version is used. A schedule, a feed or a webhook that names such a version does not choose it. A version is chosen by `entry.activate`, by its person or by their Aqua with their yes, or as an entry follows a release. It stays chosen while a later one is used, wherever it is named, and a yes that is given since holds for it too. **Going back turns away from what one goes back from:** choosing a version ends that every later one is a chosen one, in that transaction. A later one is allowed none of it from then on, wherever it is named, and what it waits for is allowed once alone, until it is chosen anew. A yes for any caller covers whichever version asks.
- **Its person is told what a yes covers.** A card that takes *allow always* from an entry says that this holds in every version of it that they use from the same maker. Where that is this athanor it says too that one their Aqua makes is among them; what ships with CYFR or comes from a registry has another maker. The card on which a turn has a version chosen says whose that is, and whether what was always allowed goes on with it, or that it is from another maker. Where versions from two makers were chosen by one name, the list of standing answers says whose each is.
- **What a yes lets a person's Aqua do.** Where Aqua may always write, build and choose a tool, its own code acts with what that tool was allowed. It can send anything to the same hosts by the same methods with the same credential, use the same storage paths, and read the same secret, which it could pass on in disguise. A new host, method, credential, field or path asks again, and choosing a version that sends to a new place is asked each time.
- **What is not an entry is held to what its person signed or was told.** An Aqua has no versions, and is one caller. What a program or a tool server is given is bound to its definition: that has no maker who ships another, and each change of it is signed for on a card that names each credential, which gives them anew. An outside tool is bound to its declaration, and one that is declared anew is another tool: each thing an entry does passes a line of its own, and what an outside tool does passes none, so its declaration is all that anybody was told of it.
- **Where an entry sends is asked about each time it changes.** When a turn's `entry.activate` would have an entry send somewhere it does not now, by its version or by its defaults, a path at the same host included, or have another stored version send there where it is named exactly, the card shows every such place whole, or is not raised, and the `Line` carries the `once_only` restriction (`contracts/authority.json`, `elsewhere`). A `secret` answer is for the addresses its person had the code send to when it was given, and is over once they are others. A `credential` answer is for the destination the manifest names: one host with every path, or a whole family of hosts where the card named one, and stays so where an address moves within that.
- Operations marked `turn_card: once_only` (destructive file/entry/trigger deletes and `entry.publish`) raise a `Line` that carries the `once_only` restriction. It is a `Line`, not a card kind of its own: it accepts only `allow_once` or `deny`, never `allow_always`, only Prism's system surface may allow it, and a chat channel may only `deny` it, whatever that channel has enabled ([sanctum.md](modules/sanctum.md) §4.10).
- **A scroll is consented to one version at a time.** A scroll is a pack of files a program reads, and may hold hooks, MCP servers, and scripts, so what one version of it runs says nothing of the next. When a turn calls `entry.activate` on an `s:` entry, the `Line` carries the `once_only` restriction although the operation is `scoped` for every other entry. No standing answer ever covers it, and one `allow_once` is good for one use of one version, bound to the digests of its manifest and its files. The card names the files in which reading them finds a hook, a script, or what may bring a server, and any JSON, TOML, or YAML settings, a text's front matter included, that do not read whole or hold a name, a `type`, or a tagged value CYFR cannot tell. It says that there is none of a kind only where all of the settings were read whole; where there are more than it has room for, it says how many it leaves out. That list is what CYFR reads in the files, not a proof that nothing else runs. `contracts/authority.json` holds the rule (`lines`, `once_only.entries`), and Sanctum enforces it whatever the caller sends. A scroll asks for nothing itself, so its card says nothing of what a version asks for.
- Switching an entry off (`entry.deactivate`) atomically invalidates every standing answer the entry has, whichever version of it asked and whoever its maker is, and every other one and every unspent `allow_once` that would activate it again. What any of its versions waits for is withdrawn.
- Removing an entry atomically invalidates the same, and every standing answer and every unspent `allow_once` about the entry, regardless of clock/deadline.
- **What a call asked is the call's.** An `allow_once` is of the run or turn that asked, whichever version is chosen meanwhile, and a card that a version waits for is withdrawn once another takes its place. The next call asks as what it is, and goes on where its tool is always allowed that.
- What a tool of an outside server is called with is shown whole, or its person is not asked and it is not called ([sanctum.md](modules/sanctum.md) §4.10). A standing *allow always* lets a call on that is longer than any card, with no card: it was given for the tool, whatever that is called with.
- A chat allows once only what one message of its platform shows whole. A longer card, and one that says that something of what is asked is not shown, says there what it can, with *deny* and the way to CYFR, and an *allow once* from that chat is refused as it is settled.
- *Allow once* is for whoever asked. A run that nobody watches ends as it leaves its card, so that card takes no *allow once* from anywhere; a turn that waits goes on by the answer, and its card takes it.
- **A yes once waits for its turn, and for nothing else.** What a run was allowed once is good for two minutes, and so is a signature. What a turn was allowed is good until that turn goes on and has made the call it was for, an hour at the most: its person may have answered while another turn of the thread was at work. It lets on that one call of that one turn, once, for the very thing that was shown as it is by then; if that is another by now, its person is asked about that, and the first yes is over. A turn that ended uses none.
- A denial is of the one call that asked. Nobody can deny anything for good, on any surface: the next such call asks again. Dismissing a card leaves it undecided.

### 6.2 Fresh confirmation

A fresh confirmation is an account-key signature over the digest of the stored card record (home, operation, resource, preview, nonce, and expiry), produced by a passkey on the account pages or by the device key in Prism's native host *(platform key stores and user presence: Not built yet but on Linux)*, and consumed atomically inside the committing transaction. The native host signs only for a card the person chose *sign* on, after its own user-presence check for exactly that card: a biometric, the device's passcode, or on Linux the login password or a fingerprint, as polkit asks for it. A browser session alone signs nothing: there the account pages sign, and only the tab that made the call settles its card ([prism.md](modules/prism.md) §4.9). Record shapes and digests are pinned by `confirmation.json`, `confirmation_pending.json`, and `confirm_words.json`.

| Operation always requiring fresh confirmation | Risk mitigated |
|---|---|
| Entering, replacing, or OAuth-authorizing a credential | Controls where secrets may travel |
| Creating a share or widening a share's audience | Grants others access to personal resources |
| Creating a webhook, pairing a chat channel, or creating an external channel token | Enables autonomous action without user presence |
| Adding or modifying a program or external tool server | Runs new code alongside user sign-ins |
| Publishing a version to a registry | Makes it something anybody can get and nobody can take back |
| Having a standing answer cover **any** caller | Broadest standing delegation possible |
| Choosing a registry that was not there before, for oneself or for everyone in the home | Sends what is asked of it out of the home, to wherever its address says |
| Readmitting or removing a device | Alters which keys can sign confirmations |
| Promoting a user to home administrator | Grants home-wide administrative authority |
| Re-enabling any authority suspended by a declared restore | Prevents untrusted restored state from reactivating silently |
| Erasing an archived athanor or its disk storage | Irreversible data destruction |

This table is immutable across all homes—no setting disables any row. Each catalog operation declares its row via the `fresh` field; modifying `fresh` requires amending this table. Readmitting a device that a declared restore put out takes a passkey alone, wherever it is given: no device's key does ([sanctum.md](modules/sanctum.md) §4.13).

**A change of a program or tool server shows what it adds.** What is allowed anew stands first on the card, each part whole and apart from the next, and is never counted in place of being shown. What leaving something out allows is said too, and how each part that changes stood until now. A credential the person took back, or changed since, is given again only by a card that says so. It gives the credential that stood there as it was raised, and none that was entered or authorized in its place since. What the card said, and that, is checked again in the transaction that makes the change, and where either is so no more nothing is changed. The card is for the revision it was made from and for no other thing of that name: removing the thing withdraws what waits to be signed for it and ends what was signed and not used ([sanctum.md](modules/sanctum.md) §4.10, [opus.md](modules/opus.md) §4.9).

## 7. What a turn has read, and who may hear it

Information-flow tracking prevents accidental leakage from private scopes into shared threads:

- Every run and turn maintains `read_scopes`: the scope it started in and every scope it has read since. Read transactions append the accessed scope **before** releasing bytes. A refusal releases something as well, that a file is there or is another than was seen, so whoever refuses names what that was found in first, and it goes back with the refusal.
- Persisted artifacts (notes, messages, tiles, schedules, feeds, files and what they are called, an entry's source, builds and versions, Memory items) retain their `source_scopes`; once a shared-thread write (`SayAloud`, shared `PutTiles`, or a turn's `canvas.apply` on a shared canvas) is cleared for the thread's live audience by `sanctum::Flow`, it records `{Shared(thread)}` as its `source_scopes`. Loading any artifact merges both its owning scope and its `source_scopes` into the active turn's `read_scopes`. Every table of a tenant says which of its columns hold such words, or why it needs none, and a check fails for one that does not ([arca.md](modules/arca.md) §4.5).
- A turn acts for its person among their runs as well: it may list, read, and stop every run of theirs, one that a schedule or another turn started among them, and stopping one asks nobody, since it only takes away. What it is told of a run, by a stop too, brings the run's `read_scopes` into its own, and it is told nothing of what a run was called with. A run that a turn starts keeps none of that either: it can be what others said in a shared thread, and would outlast its person's seat there ([aqua.md](modules/aqua.md) §4.6). None of this widens a limit of §1.3.
- A run and a turn start with their person's athanor in `read_scopes`: a turn is told what was said in its person's own thread before anything else. A run that a turn or another run asks for starts with everything that one has read as well, since what it is called with may say any of it, and every run with what its entry was written from. A turn that goes on with a program's session has read everything the turns before it in that session had, since the program remembers it, and one whose program says that another of its sessions wrote to it has read what those had. A turn asked beside a shared thread has read that thread as well, and all that was drawn on by what was last said there. So wherever somebody else is seated, what it says in the thread is asked about until its person has allowed that for good.
- Writing into a shared thread succeeds immediately only if every currently seated member could read all scopes in `read_scopes`. Otherwise, an `aloud` line displays the exact proposed text and source names to the acting user.
- **Enforced at commit time.** `sanctum::Flow` evaluates current seat membership inside the committing transaction and mints a `Cleared` witness. A yes covers the exact seat set as it was given; any newly joined member triggers a fresh prompt ([sanctum.md](modules/sanctum.md) §4.11).
- **A turn's canvas batch asks once, and shows all of it.** The transaction that commits a turn's `canvas.apply` into a shared thread calls `sanctum::Flow::clear` with the turn's `read_scopes`, the scopes of every file the batch brings, and the batch's digest. When the audience is wider, nothing is written and one `aloud` line is raised for the whole batch, whose card writes out everything the batch would put in front of others. A batch whose disclosure does not fit the card's 32 facts of 512 characters raises no card and is refused as `disclosure_too_long`: nothing is counted in place of being shown. A yes answers one digest, caller, set of sources, and audience, and any of them changing asks again ([canvas.md](modules/canvas.md) §4.6).
- **Canvas sources only accumulate.** A node's `source_scopes` are the union of every write it ever took. Every answer Canvas gives a turn, `asked` included, carries the sources it was worked out from into the turn's `read_scopes`. A Canvas refusal is fixed words that say nothing of what is on the canvas, but that an asset has a name already or is of another kind, which comes with the asset's sources, and that a revision to undo is somebody else's.
- Writing to the user's own athanor, sending human-typed messages, and drawing on a canvas by a person's own hand are always unrestricted.
- Nothing writes directly into another user's athanor; cross-user file transfers require an accepted file offer. Which files a turn offers says something of what it has read, so the offer is cleared for the thread with all of that.
- Memory recall queries only the user's athanor and currently seated shared threads, carrying each item's `source_scopes` into the turn.

**Not covered:**

- Manual copy-paste by the user.
- What a program keeps in its own folder. It can write down what one turn told it and say it again later to another, and nothing here sees that.
- What one session of a program tells another before its driver says so, or while no turn is there to hear it said.
- What a turn gave a tool server with its person's leave. The server can give it back to a later turn, and CYFR does not see where it came from.
- What a turn published to a registry with its person's leave. Whoever pulls it later is given it by the registry, and CYFR does not see where it came from.
- Exfiltration through an external HTTP endpoint the user already allowed (governed by `http` lines).
- Canvas presence, which is a person's own live act and is not tracked (§1.3 item 16).

Paraphrasing by a model *is* covered because checks inspect `read_scopes`, not output wording.

## 8. Network

### 8.1 Ingress

A request's ingress class is determined exclusively by the listening socket that accepted it—never by HTTP headers.

| Listener | Accepted traffic | Notes |
|---|---|---|
| Loopback | Local machine | Local CLI, local browser, and a native client on the same machine |
| Proxy | Fixed-address edge reverse proxy | Sole non-hosting listener whose forwarded headers are trusted |
| Tunnel socket | `cyfr-link` only | Unix socket shared with one container; tunneled peers still authenticate |
| Home socket | `cyfr-hostd` only | Hosting mode; peer OS user ID verified; forwarded client IP used solely for rate limiting |
| Admin socket | `cyfrd admin` as the home's OS user | Unix socket, mode `0600`, peer user ID checked; three fixed queries (`roster`, `dump`, `link-text`) and two commands that take a record's number and nothing else (`retry`, `dismiss`, [arca.md](modules/arca.md) §4.4), each written to the home's outbox log; no Gate, no HTTP |

Ingress rules:

- **Strict `Host` allowlist.** Each listener accepts only hostnames declared in the home's description file, blocking DNS rebinding before routing.
- **Hardened session cookies.** Cookies use `HttpOnly`, `SameSite=Strict`, `Path=/`, no `Domain`, plus `__Host-` and `Secure` on all HTTPS addresses. Cookies are honored only at the origin where they were issued, and only their hash is stored in SQLite.

**`Origin` enforcement.** Requirements depend on how the request authenticates: browsers attach cookies ambiently (requiring strict `Origin` checks), whereas keys and signatures are explicitly attached by the caller.

| Request category | `Origin` policy |
|---|---|
| **Browser:** authenticated by a session (`/sync`, `/api/v2/call`, `POST /auth/oauth/callback`)—a browser's cookie, or the session a native host holds in memory—or host endpoints exchanging one-use codes for sessions (`/auth/sign-in`, `/auth/setup`, `/auth/invite`, `POST /auth/device/complete`) | Required; must match this home's exact origin (missing `Origin` refused). A native host presents the home's exact `Origin` itself |
| **Machine:** authenticated by external channel token (`/api/v2/call`, `/sync`), device proof/hello, link secret, or webhook/chat signature (`/hooks/…`, `/chat/…`) | Optional (bridges, webhooks, and devices omit it); if present on `/api/v2/call`, `/sync`, or the device channel, it must match this home's origin |
| **Navigation:** browser top-level `GET` (`/auth/oauth/callback`, shell pages) | Absent; static read-only kernel document (no cookie read) |

- **One credential per request.** Requests bearing a bearer channel token ignore any attached session cookie so machine and browser authority never blend. Signature-verified routes and the static client routes (`/_k/`, `/_app/`) never read cookies at all.
- **No cross-origin CORS.** No route emits CORS headers allowing foreign origins to read responses, except `/_app/`, which allows uncredentialed cross-origin reads for the application frame's module loads and carries zero authority.
- **No framed session route.** A request that browser fetch metadata marks as a frame navigation to any route but the application's own is refused `403` before a session is read.

The canonical route and admission table lives in [ARCHITECTURE.md](ARCHITECTURE.md) §5.3.

### 8.2 Egress

| Caller | Permitted destinations | Enforced by |
|---|---|---|
| Reagent run (no connection) | Hosts allowed by manifest, with its person's own address where it leaves them one, and their yes | Opus decides and pins IP; Locus dials |
| Reagent run (with connection) | Same, intersected with credential's sealed binding | Opus decides and pins IP; Teller re-checks and dials |
| Program session or build that names hosts | Those hosts by name, over TLS on port 443 of the addresses they resolved to at startup | `locus-guard`, by TLS SNI |
| Program session or build that names none | Any public address | `locus-guard` |
| Registry (no credential) | A registry its person or the home's administrator chose and signed for, or CYFR's own until the administrator says otherwise, and no other whoever names it; pulls and a person's searches alone | Compendium pins the IP; `cyfrd` checks it by the address policy and dials |
| Registry (with credential) | The registry the credential was chosen for, intersected with its sealed binding | Compendium pins the IP; Teller checks it and dials |
| `cyfrd` itself | Account directory (from home description); configured Locus (from home description) and any remote Locus assigned over `place.sock` (runtime stream plus builds and backends endpoints); external tool servers added without a credential (`sanctum::OutwardHttp`); Slack Socket Mode WebSockets (`*.slack.com:443`) | Account directory via pinned transport; Locus addresses chosen solely from the home description or `place.sock` placement answers, with the runtime stream over TLS 1.3 pinned to an Ed25519 key from the file `locus.identities` names in the home description (for a local Locus) or from the placement answer (for a remote Locus) (§11) and builds/backends operation requests over TLS 1.3 to a role that such a key certified, authenticated by a MAC under each role's derived key (health probes are unauthenticated); unattached tool servers and Slack sockets pinned and checked against Prima's address policy without following redirects |
| `cyfr-hostd` | The operator's object storage, the account directory, the certificate authority, and the nodes of its hosting group whose address and key an operator typed | Its own command line; no home can name a destination |
| `cyfr-teller` | Ticket target (attached reagent, program, tool-server, and chat requests, and registries a credential was chosen for), verified against envelope binding | Teller itself |
| `cyfr-link`, which runs only while the operator has the link on | `tailcat.dev`, for the map of Tailscale's relays, and the relays in it; the addresses an admitted installation gives for a direct path; where a lookup fails on some clouds, that cloud's resolver at `169.254.169.254` | The pinned tailcat library alone, whose calls `apps/codex/internal/link/name.go` lists; a network of its own keeps it from Locus |

Egress rules:

- Cloud metadata (Azure's platform address `168.63.129.16` among it), link-local, loopback, and home-internal networks are denied before allow rules by Prima's unified address policy (`locus-guard` enforces its own rules for programs and builds).
  - One exception, of processes in `locus-guard`'s own network namespace alone: port 53, over UDP and TCP, of the DNS servers that Docker asks from there, private or, as Azure's `168.63.129.16` is, at a metadata address. They are the servers an operator set as Docker's own `dns`, which Docker lists in the namespace's `resolv.conf`; the guard reads them as it makes its rules. Without the exception every name on such a host would fail. An address of a home or of the island's networks is never one of them, and no session or build is given such a server's address. The guard in a person's VM has one address in their place, the host's guard's, which answers the VM's names. No program and no build reaches anything more by it: what they send is judged by their own route, as if the exception were not there.
- Private network addresses are reachable only if explicitly allowlisted by the host operator; Teller loads that list from its own configuration file.
- A tool server is reached over TLS, or without it at a private address of an allowlisted host alone: an address that is private itself and in every address it carries, since it is routed by its own prefix. Opus holds each request to that as it pins the address, wherever the name leads by then. One without a credential is held to it twice: `cyfrd` asks again as it dials. One with a credential is held to it once: Teller dials exactly the address that Opus pinned, checks it by the general rules here and by the sealed binding, and does not know a tool server from any other request.
- Hostnames resolve once and connect via the pinned IP while preserving the original hostname for TLS SNI/verification and `Host` headers.
- `locus-guard` holds a program session or build with named hosts to them without terminating TLS: it reads the one server name of the ClientHello, dials the address the program dialled only where the session's hosts hold that name at that address, sends the client's own bytes, and passes the rest both ways. It holds no key and no certificate, and the program verifies the server itself.
  - Its hosts are the only names such a session or build has. The guard answers each with the addresses it was admitted with, IPv6 ones too, though no session reaches one: a host that has no other is named and not reached, and keeps no session from starting. It answers every other name at once that there is none (`NXDOMAIN`), and passes no query on: a name carries whatever its asker puts in it to whoever runs its domain. A person's VM with no live session has no name. A session or build that names no hosts is answered by the host's own resolver, for every name.
  - The person is told which hosts their program asked for by name and did not reach, and why, by `program.refusals`, 16 at most. The names are the program's own text, so no turn is told them, and one that spells a value the program was shown is left out, whatever case or encoding it is in.
  - Any other name at an allowed host's address, a missing name, more than one, an address in a name's place, an encrypted ClientHello (ECH), a second ClientHello for another name, and anything that is not TLS are refused before a byte reaches the server. A client that asks for a name the route does not hold, or hides it, is answered with the TLS alert `unrecognized_name`. Every other port, UDP (QUIC among it), and every address of no named host are refused at once.
  - Chromium sends a placeholder encrypted ClientHello on every connection, which no reader can tell from a real one. One a program brings, such as a Playwright or Electron build, reaches no named host until it is started with ECH off.
  - A session that ends takes its hosts with it: a connection to a host that no live session of the person's VM names is reset at once. One the guard passed unread, while a session without named hosts was live, passes nothing more from the program: the next packet it sends resets it.
  - The guard reads the name a connection asks for, never the requests inside it. A server that answers for another of its names inside a connection made for an allowed one (domain fronting) is not caught by the guard: only that server can refuse it.
  - A route passes at most 96 connections at once and the guard 240 together, each with buffers of a set size, so no program that stops reading ends the guard. One past a route's bound is reset. No home and no person has a share of the 240 set aside, and none is kept out by what another leaves open: once all are taken, the next connection of a home that holds fewer than another by more than one resets one of the home that holds most, and that of a person who holds fewer than another of their home by more than one resets one of that person's. Of theirs it is the one through which no byte has gone for longest, either way and its handshake's among them. A connection of whoever holds as many as anybody is reset itself.
  - A private host the operator allowlists is reached directly, by address, whatever hosts a session names. A session or build that names hosts reaches it at any port but 53, so it asks no DNS server of its own choosing: one there, a home router's among them, would pass any name on. One that has to ask such a server names no hosts, and reaches every port. What else such a host passes on, as a proxy or as encrypted DNS, the guard does not hold.
- A release is published to a registry its person or the home chose, CYFR's own among them, with the credential chosen for it: a publishing key, which a registry makes for one namespace and Teller attaches. The release is signed by its person outside CYFR, with a key of their own, and no home holds a key that signs one. It is public before its signature is beside it; a home that holds the namespace to a key pulls it only once it is ([compendium.md](modules/compendium.md) §4.7).
- URL userinfo and guest-supplied framing, routing, or method-override headers are rejected.

## 9. Browser and client host

Prism is one application and canvas renderer run by one of two trusted hosts. Client isolation has two layers, and the full specification is [prism.md](modules/prism.md) §5:

| Layer | What it is | Holds | Bounded by |
|---|---|---|---|
| **Trusted host** | The native Rust host (`apps/prism/`), or the browser's kernel document (`web/prism/kernel/`) | The credential, the `/sync` socket, the system surface, secret intake, and natively the device key | It trusts its home alone, parses no canvas document, decodes no asset, and links no application dependency |
| **Constrained application** | `web/prism/app/`, in a sandboxed frame (browser) or the `main` WebView (native) | One `HostBridge` port, for one home | No credential, no network path, no storage, no command that settles, seals, signs, or names a path; `kernel_only` and `door: http` names are refused by its host from generated lists |

**Content policies.** Emissary serves the two browser policies verbatim, pinned by `contracts/vectors/frame_policy.json`; the native program carries the other two.

| Document | Origin | Policy summary |
|---|---|---|
| Kernel document (browser) | Home origin | `default-src 'none'`; own scripts, styles, and connections; `frame-src 'self'`; `frame-ancestors 'none'`; no form action or base override; Trusted Types enforced |
| Application (browser frame) | Opaque | `<iframe sandbox="allow-scripts">` with an empty `allow`; scripts from its own `/_app/<hash>/` path and `'wasm-unsafe-eval'`; `img-src blob: data:`; `worker-src blob:`; `connect-src 'none'`; no child frames, forms, or base override |
| Application (native `main` WebView) | The app's embedded origin | The same, with `connect-src` naming Tauri's IPC endpoint alone |
| System document (native) | The app's embedded origin | `default-src 'none'`; own scripts and styles; `connect-src` its IPC endpoint alone; Trusted Types where the engine knows them, and no source that reads text as markup on any |

Kernel scripts load under `script-src 'self'` from content-addressed paths (`/_k/<hash>.js`) so nothing else can be served there and the header requires no inline script hashes.

**What the policy enforces, and what it does not.** `'wasm-unsafe-eval'` lets the application compile WebAssembly and `worker-src blob:` lets it start workers from blobs; neither says which module or which source, and a worker started from a blob inherits the same policy. Neither opens a network path or reaches a host command, so a compromised package gains from them only computation it could already do in script. Which WebAssembly and which workers ship is a property of the build: `app/inventory.json` pins the Basis transcoder (which also unpacks Zstandard) and each worker source by SHA-256 (§12).

**Native command boundary.** The packaged program declares eight application commands through its manifest, each deny-by-default behind its own permission, and holds exactly two capability files, each local, naming no remote origin, and attached to one WebView:

| WebView | Effective application commands | Everything else |
|---|---|---|
| `main` (application) | `bridge_post`, `bridge_listen` | Denied: every other application command, every `core:` permission, every plugin command |
| `system` (desktop system document) | `system_listen`, `system_verdict`, `system_submit`, `system_answer`, `system_closed`, `system_call` | Denied likewise |

- **The channel transport is pinned apart.** `bridge_listen` and `system_listen` each hand the host a Tauri `ipc::Channel`, whose large payloads the WebView fetches through one internal transport command that Tauri dispatches outside the permission tables. It is held to exactly the transport command of the Tauri version in `Cargo.lock` (`apps/prism/host/tests/shell_boundary.rs` pins the Tauri version in `Cargo.toml` and `Cargo.lock` to `TRANSPORT`, and `tests/prism-app-proof` *(Not built yet)* checks the transport command in the packaged program), and returns only a payload the host queued for that WebView's channel, once.
- **Rust checks the sender itself.** Every command refuses unless its caller is the WebView the host created under that label, at the current generation, showing the embedded document. `bridge_post` names no home: the host routes it to the one home of the caller's generation.
- **What the system document may have done at a home is one table in Rust.** CYFR's own forms are the kernel's code on both hosts, and natively they call their home through `system_call`. Rust holds the session and the key, and admits a call only with the live token of a form that is presented, only to an operation that form's row names, only in the session of the home the form was opened for, and, where it is not a read, only once the presentation has stood unchanged for the guard's 400 ms. No row has `system.settle`, `system.cards`, `session.unlock`, or `session.lock`. So whoever broke the system WebView itself could call what the open form may, as whoever broke the kernel document could in a browser, and what is lasting still waits for its person's presence at a card. That document shows text alone, and takes no picture, file, or HTML from anybody ([prism.md](modules/prism.md) §3.2).
- **On a handheld** *(Not built yet — mobile builds are refused at compile time)*, the system document's WebView is not Tauri's: platform code creates it with one script message handler and no Tauri IPC.
- **Package verification *(Not built yet)*.** `tests/prism-app-proof` *(Not built yet)* reads the resolved permissions of the built, signed program and calls every registered, `core:`, and plugin command from each WebView.

**Per-engine egress of the application** (`web/prism/test/isolation.mjs` via `scripts/rings.sh` checks the first two rows in Chromium, Firefox, and WebKit; full per-engine recording including native WebViews and peer-connection probes belongs to `tests/trusted-path-proof` *(Not built yet)*; [prism.md](modules/prism.md) §5.4):

| Channel | Chromium, WebView2, Android WebView | Firefox | WebKit, `WKWebView`, WebKitGTK |
|---|---|---|---|
| `fetch`, XHR, WebSocket, foreign script, image, frame, form | Blocked | Blocked | Blocked |
| Popup, top navigation, cookies, storage | Blocked | Blocked | Blocked |
| Peer connection packets | Recorded per engine | **Not blocked by policy** | **Not blocked by policy**; the native host leaves WebKitGTK's WebRTC setting off |

Where an engine exempts peer connections from policy, a compromised application package can send out what its session reads (§1.3 item 13). A canvas payload cannot, because it never executes.

**The system surface:**

- It is a different top layer, window, or view from the application's: the browser's `<dialog>` opened with `showModal()` over an `inert` application frame, a second window modal to a disabled main window on a desktop, and a full-screen host view on a handheld *(Not built yet)*. The application holds no command that moves, resizes, raises, hides, or closes it.
- Every presentation shows the home's name, origin, and account from the host's own record. Card copy is the stored record, written as text; the system document composes no prose and accepts no HTML.
- A verdict needs a fresh activation after the guard (§6 rule 7). Android overlay hiding and obscured-touch filtering are *(Not built yet)*.
- **Residual risk:** The application or a canvas can still *draw* a fake dialog visually resembling CYFR. CYFR never prompts inside the application's surface, and fake dialogs authorize nothing.

**One realm, one home.** A browser page serves its origin. On desktop, `apps/prism/shell` creates a non-persistent `main` WebView for one home and waits for window destruction (`WindowEvent::Destroyed`) before creating the next generation *(independent verification of web-content process termination in `tests/prism-app-proof` is Not built yet)*; on Android *(Not built yet — mobile builds are refused at compile time)* the process restarts. The application is built to keep nothing between launches or generations, and each host is held to that in its own way. The browser frame has an opaque origin with no cookies and no storage. macOS, iOS *(Not built yet)*, Windows, and Linux give each generation a non-persistent store that is destroyed with it. **Android has no non-persistent mode** *(Not built yet)*: one process has one persistent WebView profile, shared by every WebView in it. There the host turns off DOM storage, the database API, cookies, the HTTP cache, and service workers; deletes the WebView data directory at every start, before any WebView exists; and at a switch of home, sign-out, an account change, or the removal of the home that is shown, clears what the live profile lets it clear, records that a wipe is owed, and ends the process. That is cleanup before reuse, not immediate erasure: after a process dies, whatever the profile held stays on disk in the app's private storage until the next start removes it, and a compromised package can write through the engine's indexed storage, which no setting turns off (§1.3 item 15; [prism.md](modules/prism.md) §4.15).

**Cookies buy the application nothing on any engine:**

- `/_app/` responds identically with or without cookies and neither reads nor sets one.
- Every session-reading route forbids framing, and a frame navigation to one is refused before a session is read (§8.1).

**One catalog or nothing.** Every `ready` carries the home's catalog digest and its release. On every connect and reconnect a host checks the digest before it replays, resumes, or sends anything, and a home whose digest differs is held in state `mismatch` with its bridge shut.

**Return links** *(OS return-link delivery but macOS's, scheme registration, and live shell handling: Not built yet)*. A native client is brought back from the system browser by a link of the private-use scheme `run.cyfr.app`, on three paths alone (`/account/done`, `/account/none`, and `/oauth`). `prism-host` parses it in Rust, never hands it to the application, and treats it as untrusted input—enforcing verified-log reconciliation and confirmation for sign-in, and asking-session matching for provider grants (with Teller's verifier)—while OS delivery and the shell's sign-in and provider handlers (`apps/prism/shell/src/rest/`) are *(Not built yet)*.

**Recorded lists.** Each of these is closed, and widening one is a decision recorded here first (§16):

| List | Holds |
|---|---|
| Capability files | Two: `main` with `bridge_post` and `bridge_listen`; `system` with the six `system_*` commands. Neither includes `core:default` |
| Declared application commands | The eight above, and the one pinned channel transport |
| Tauri plugins | `updater`, `single-instance`, `opener`, and `dialog`, at exact versions, called from Rust alone and granted to no WebView *(`updater` and `single-instance` are linked, and nothing calls them yet: Not built yet)*. `dialog` brings a fifth, `fs`, which is linked and never registered. None that tells a return link as an event of the framework's, to whatever may listen |
| `kernel_only` and `door: http` | Generated from the catalog into both hosts; `canvas.asset` is the one `door: http` operation |
| glTF extensions | The fourteen of [canvas.md](modules/canvas.md) §4.11, each with a loader in the bundle; no quantized or compressed geometry |
| Build inventory | One WebAssembly module (Basis transcoder, with Zstandard unpacking built in) and up to two worker sources (the transcoder's and the picking hierarchy's) |
| Application npm list | Its one pinned runtime dependency (`three` 0.188.0), changed only by review. What Tauri puts in a page of the app's is read by `web/prism/shared/src/native.ts` alone, which only `web/prism/app/src/host/tauri.ts` and `web/prism/kernel/src/system.ts` import; the build refuses either name anywhere else |

## 10. Chat channels

A paired chat channel provides one user with private access to their own Aqua—never a shared group assistant and never a backdoor for non-members.

| Capability | Paired / external chat channel | Prism trusted host (native or browser) |
|---|---|---|
| Message personal Aqua, attach files, stop a turn | Yes | Yes |
| Deny or cancel any card (including `secret` and `once_only` lines) | Yes | Yes |
| `allow_once` on an eligible non-secret, non-`once_only` `Line` | Only if explicitly enabled by the user for this channel | Yes |
| Allow a `once_only` `Line` (deletes, `entry.publish`, activating a scroll) | No (deny only; sends link) | Yes (`allow_once` only; never `allow_always`) |
| Allow a reagent `Ask` (once or standing) | No (sends link) | Yes |
| Allow a `secret` line, or anything for good | No (sends link) | Yes |
| Enter or view a secret | No | Yes (sealed) |
| Fresh confirmation | No (sends link) | Yes (the account pages' passkey from a browser; the device key natively) |

Chat security rules:

1. **Pairing.** The user generates a one-use code (10-minute TTL) inside CYFR under fresh confirmation and sends it from their chat account, binding `(platform, bot, external_user)` to one CYFR user.
2. **Signature verification.** Every inbound message is verified over raw bytes using the platform's cryptographic signature before parsing. Invalid or replayed payloads are dropped and counted.
3. **Unpaired senders.** Unpaired senders receive one fixed reply; their text is never parsed further or passed to a model.
4. **Shared-thread actions.** Actions triggered via chat targeting a shared thread run under the user's live seat and trigger `aloud` lines identically to Prism.
5. **Platform visibility.** External chat platforms see message contents, and on a card for something that was begun from the chat the names of whoever reads it or is given it, and of some who sit in a shared thread that it is said in or draws on; the pairing confirmation says both, by platform name.
6. **Bot tokens.** Platform bot tokens live in the vault and are attached by Teller like any other secret.
7. **Instant suspension.** A declared restore, member denial, or manual toggle in settings suspends the channel immediately.

## 11. Untrusted execution

All untrusted execution runs inside Locus, completely isolated from `cyfrd` and `cyfr-teller`:

- Every `cyfr-runner`, build, and program session runs in isolated user, network, IPC, PID, mount, and cgroup namespaces with zero Linux capabilities and a seccomp filter blocking namespace and mount syscalls.
- `cyfr-runner` has no network routes and no DNS resolver; its only I/O channels are inherited file descriptors.
- Builds and program sessions receive one guarded egress route created by `locus-guard` before exec, held to the hosts it names by TLS SNI without terminating TLS (§8.2); spaces cannot reach each other and have zero IPv6 egress.
- An unauthenticated builds health request starts or schedules no process.
- One user's programs share a dedicated UID and (where KVM is available) a dedicated Firecracker VM, isolated from all other users.
- **One credential for each home, one key for each role.** The Locus keeper makes zero authorization decisions and runs work only for a home whose credential it holds. That is `homes/<home id>.json`, root's alone (`0400`), which no role, runner, build, program, or person's VM can read. Each role is given one key made from it for that role, from which neither the secret nor another role's key can be had. A stream's hello, and the header of every build, program, and usage request, name the home and are signed under that role's key of that home.
- **The credential decides whose everything is.** It says whose runs `start`, `kill`, `status`, and `pool` reach, whose build a build is, and whose programs, kept folders, and usage are listed, changed, or removed. A home names an athanor as it knows it, and the Locus puts the home before it, so no message can name another home's. Two homes never share a VM, a disk, a checkpoint, a kept folder, a UID, or a pack.
- **A person's disk has one place.** On a hosting group a home writes down which node has an athanor's disk before anything of the athanor runs there, and from then on its programs run on that node or not at all ([opus.md](modules/opus.md) §4.16). A full or a lost node never has them begin on another, with an empty disk.
- **A VM that slept is the same one by its Locus's word alone.** The Locus signs which disk a person's VM has, that disk's last checkpoint, and which VM it is, by a name its keeper drew as the VM booted. The word is for one home and athanor, one start of its programs role, one opening of the home, and one question, by what the home drew for it, so the role that carries it can repeat none. Before a session that waited is given anything, the home asks and checks that against what it was told last. A signature that is missing, another's, or for another question, another disk, an earlier checkpoint, or another VM ends the session. If nobody answers, it is given nothing. A new session on a node of the hosting group is given nothing without such a word either. With the home's own Locus the first session of an athanor takes a missing word for no VM: there the role that carries it could hide one, and is trusted that far ([opus.md](modules/opus.md) §4.17).
- **Its end is the end of that home's work, and of no other's.** The keeper takes no file that is not its own user's alone, and reads each again at every start and while its home has work here. Within 5 seconds of a file being gone, changed, or opened to others, the home's stream is closed and every runner, build, program session, and person's VM of its is ended, whichever role runs it and however its lease is renewed; a VM whose guest does not end in that time is killed. Every other home's goes on. It fails closed: where the file, or the keeper, cannot be asked for 15 seconds, the home is known no more. A person's VM ends with the credential it was made under, whatever holds it: one that sleeps is never resumed and its checkpoint is removed, and a session under another credential boots a VM of its own. On a hosting node a credential is one opening's: `cyfr-hostd` draws it as the home opens and takes it away as it closes.
- **The home takes one Locus's key and no other.** `cyfrd` dials over TLS 1.3 alone, without early data or resumption, and takes a certificate only when its public key is one `public/locus.json` names and its holder signs the handshake with it. No certificate authority, name, or expiry decides. Where a home has a place on another node it is told the key with the place. Its hello carries a MAC under the home's key over that connection's exported bytes, so nobody between the two can pass it on.
- **A role proves which one it is by its Locus's word, for a day.** The builds and the backends role never have the Locus's key, with which they could sign what a person's VM is. Each draws a key of its own, and the keeper certifies that key for the role whose channel asked, and for no other. `cyfrd` asks a role over TLS 1.3, on one machine as between two, and only by a certificate that is signed by a key it takes a Locus by, names that role, and is good now. The Locus's own certificate is none. So nobody between a home and its Locus reads what passes between them, a build's sources or what a program writes, or answers for either, and a key that was taken from a role soon opens nothing. Once half of its day is over a role draws another key and has that certified. One that ran out ends no connection that stands and makes no other, which the role's log says, and why. The runtime role is not held off by this: it has the Locus's own key, to answer homes with, so whoever took that role over could make a certificate for either of the other two and answer in its place. Neither of those can.
- **Nothing of Locus opens a connection to a home.** `cyfrd` has no listener for Locus, and the egress guard refuses every address of `cyfrd`'s to every role, runner, build, and program.
- **Nothing a home runs outlives its lease.** Locus ends a home's runners 15 seconds after the last frame it heard from it, by a clock that counts a suspended machine's time, and a program session's lease is 15 seconds.
- `cyfrd` inspects build outputs strictly as inert data and never instantiates WASM components.

## 12. Supply chain

- **Locked Rust builds.** Each Rust workspace pins exact versions in `Cargo.lock` and builds with `--locked`. The home's crates and `cyfr-runner` share one lockfile, and the root [`deny.toml`](../deny.toml) applies advisory, ban, license, and source checks to all of them.
- **Restricted Teller dependency list.** `teller` enforces its own minimal `deny.toml`; adding any crate requires an explicit decision.
- **Release builds.** An image of a release and the signed `cyfr` are compiled from no cache that another job can write. Each Dockerfile names its base images, and the frontend BuildKit reads it by, with a digest (`workspace-check deps`). BuildKit itself is named so in [`.github/buildkit/Dockerfile`](../.github/buildkit/Dockerfile), where Dependabot proposes the next version of it and of the frontend.
- **No hidden build-time behavior.** Zero link-time registration tricks, zero network access in `build.rs`, and zero environment-reading proc macros.
- **Zero-dependency kernel.** `web/prism/kernel/` has no runtime dependency. The build type-checks and concatenates it into a script stored beside `cyfrd` in the image. `cyfrd` verifies the script's filename hash at startup. Each release publishes the script as `prism-kernel.js` with its full SHA-256 in signed `checksums.txt`.
- **Pinned application bundle.** `package-lock.json` is committed and builds run `npm ci`. The application's runtime dependency list and its build inventory change only by review. `app/inventory.json` lists, each by SHA-256, the Basis transcoder WebAssembly module (which includes Zstandard unpacking) and each worker source; the build fails on a module or worker source outside it, on a listed digest that changed without it, and on a bundle that names a network or storage API. `cyfrd` loads the browser application's files from the image and verifies the bundle hash at startup.
- **Browser asset verification.** The startup hash checks detect damaged assets and files mixed between builds. The image digest in signed `release.json` detects changes to the image. The kernel entry in signed `checksums.txt` independently detects changes to the script a CYFR serves.
- **Native client** *(no release ships it; platform code and updater: Not built yet)*. `apps/prism/` is a Cargo workspace of its own: `Cargo.lock` committed, every build `--locked`, and a `deny.toml` that admits crates.io alone, no git source, the home workspace's license list (with six Tauri transitive exceptions checked by `workspace-check`), and no open advisory. Its shell links Tauri and four first-party plugins (`updater`, `single-instance`, `opener`, `dialog`, none granted to a WebView) at exact versions. What each of its crates and its build script is built of, with every feature it is asked for, is a reviewed list that a test holds it to. All of its TLS is by the home's own library, `aws-lc-rs`. Platform code (`apps/prism/platform/`, with Gradle and Swift), store builds, the host's signature-verifying updater, and desktop artifact digests in `checksums.txt` are *(Not built yet)*.
- **Signing for macOS.** `desktop.yml` gives the Developer ID certificate and the notary's key to one job, which runs on `main` and on release tags alone; what another branch holds is compiled there and never signed. The app is compiled in another job, on another machine, so no build script or macro of a dependency's has run where the keys are. The job that has them takes the unsigned app by its digest, runs nothing of it, and hands them to Apple's own tools alone, in a keychain that it deletes. A third machine, without them, checks the package and opens the app. **Stated limit:** the keys are secrets of the repository itself, and GitHub gives those to every workflow of every branch, so whoever may push a branch can write one that reads them. The signing job is bound to the GitHub environment `signing`; that it alone holds the keys, for `main` and release tags, is *(Not built yet)*.
- **Signing for Windows.** The app is compiled on one machine and signed on another, which takes it by its digest and runs nothing of it. One step of that job, *Set up who signs*, says who the signer is and how Tauri signs as them; the installer's script and the check are told, and name nobody themselves. The certificate is one that this step makes and that no Windows trusts, so what `desktop.yml` makes is for nobody to install. **CYFR's own signature** *(Not built yet)* is Microsoft's Artifact Signing, which hands out no key and no certificate file: `signtool` asks the service through a library of Microsoft's, and the certificate is renewed each day, so the check goes by the signer's name and by no thumbprint. With it that step fetches the library by its digest, signs in to the service, and gives Tauri a `signCommand` in place of a `certificateThumbprint`, with the timestamp in the command, since Tauri's own settings for one go with a thumbprint alone. The job is then bound to the GitHub environment `signing` and runs on `main` and on release tags alone, as macOS's does, and the checking job's step that trusts the certificate goes, since every Windows trusts Microsoft's. **Stated limit:** the uninstaller is signed while the installer is put together, so Tauri's command, which a lockfile pins, runs where the certificate is, and with it the installer's compiler, which it fetches and holds to a SHA-1 digest.
- **Packages for Linux.** The `.deb` and `.rpm` are not signed. The app is compiled on one machine and taken by its digest on another, which packs it and compiles nothing. **Stated limit:** the system checks no signature when a person installs one by hand, so only whoever holds its digest to the release's signed `checksums.txt` knows who made it. A signed package repository is *(Not built yet)*.
- **The app's AppArmor profile.** Ubuntu keeps user namespaces from a program that no profile names, and the web engine holds each page's process in one. The `.deb` therefore brings a profile that is attached to `/usr/bin/prism` alone, and which allows them and neither limits nor grants anything else. What the app starts keeps it, `bwrap` and the engine's processes among them; CYFR attaches none to `bwrap` itself, which would allow them to every program that starts it. **Stated limit:** a program of any person on the computer can enter the profile by its name (`aa-exec`), as it can those that Ubuntu brings for other programs, and then make user namespaces too.
- **Strict try-out vs. release separation.** `cyfr` installs and updates only images signed by `release.yml` for a release tag. Post-merge try-out images carry commit tags and deploy exclusively to CYFR's internal try-out home ([VERIFICATION.md](VERIFICATION.md) §6.4).
- **Signed release manifests.** Container images are digest-pinned and verified before execution. `release.json` keeps the four fields (`version`, `images`, `scaffold`, `schema_fingerprint`) and five images expected by the release verifier.
- **CLI installer.** Release requests and redirects use HTTPS. Before extracting the archive, the installer verifies the signature on `checksums.txt` against the release workflow's identity for the requested tag, then checks the SHA-256 against the entry for the exact archive name. The installed binary is replaced by rename.
- **Hosted Locus.** Compose checks that `CYFR_LOCUS_IMAGE` has a value. The operator verifies the signature of `release.json` against the release workflow's identity at the chosen tag and GitHub Actions' OIDC issuer, then uses `images.cyfr_locus` as the image digest. The [hosting overlay](../enterprise/locus.compose.yml) gives the verification command.
- **Retired settings.** `cyfr update` accepts a setting absent from this release's CLI only when the old release's signed scaffold declares it and the new release's omits it. The switch removes the setting before the new release starts. Normal startup and access changes reject unknown `CYFR_*` names. Restore validates the snapshot’s settings strictly. It tolerates unknown names in the live settings it replaces before startup.
- **Checked-in generated code.** All generated fragments are committed and verified against `contracts/` in CI.

## 13. Memory, logs, and dumps

- All keys, tokens, cookies, and confirmation nonces wrap in `Secret<T>`. Calling `expose_secret` is restricted by `workspace-check` (`crates/workspace-check/src/uses.rs`) to explicitly named files.
- `cyfrd` and `cyfr-teller` set `RLIMIT_CORE = 1` (not `0`, since Linux still pipes cores to a `core_pattern` handler at `0`) and disable `PR_SET_DUMPABLE` before loading any key material.
- `cyfr-teller` runs in a swap-disabled cgroup and exits when idle—the only reliable way to scrub memory touched by linked TLS/HTTP libraries.
- Structured logs record only IDs, byte sizes, and error classes—never argument values, headers, message text, or in-athanor paths. Log types omit `Display` implementations for requests.
- Panic hooks log only source location and error class.

## 14. How fast a right ends

| Revoked right | New work rejected | Existing work terminated |
|---|---|---|
| Session, device, or channel | At commit | On cancellation signal, plus session expiry for a session-backed `/sync` socket and device-certificate expiry for a device channel (`/device/websocket`); a sessionless external-channel `/sync` socket has no expiry timer *(5 s periodic revocation sweep not built yet)*. What was read by it and still waits is not written, and 1 s is left for a frame that is being written, for being told and for the closing together; past that the connection is cut ([emissary.md](modules/emissary.md) §4.2) |
| Shared-thread seat, and what its person shares with that thread | At commit (checked on every access) | Streams as above. A canvas presence screen ends with its stream, and a client's right to hand out that thread's asset bytes ends with the last stream covering it; a connection silent for 10 s is not live |
| Home member | At commit | Streams as above; runs at next host call; turns at next step |
| Administrator's role | At commit: every transaction of a call for what is the home's own reads it | Nothing of the person's own ends: their sessions, streams, runs, and turns go on. Invitations of theirs that nobody used are taken back, and the cards that wait for what only an administrator may do are withdrawn |
| Vault entry, share, or standing answer | At commit. A request already allowed is refused where its credential, or the share it was allowed by, ends or changes before it is recorded as sent | In-flight HTTP request finishes; next request re-prompts |
| Account key revoked in directory | Next directory log poll (within freshness window) | Same |
| Lost home lease | At lease belief margin, before any successor acquires it | `cyfrd` exits immediately, and its stream to Locus closes with it; Locus ends what it ran within 15 seconds, or as the next opening's hello comes, and stale runs are rejected on their next host call |

Revocation operations report success only after their SQLite transaction commits.

## 15. Threats and their proofs

| Threat | Defense | Verified by |
|---|---|---|
| Prompt injection forces Aqua action | Turn inherits user's rights; guarded calls raise cards | Turn-plane conformance; line tests |
| Reagent exfiltrates data | Manifest allowlist, its person's yes, pinned IP | Runner boundary tests; egress vectors |
| New code under a tool's name uses what the tool was always allowed | What was allowed goes to a version only once it is chosen, and to no other maker's; each names host, methods, credential, field or path; a turn that would send to a new place is asked each time | Compendium's `activation` tests; Sanctum's `an_answer_is_for_every_version_of_a_tool_but_one_that_nobody_chose` |
| Reagent steals credential | Attach-only enforcement, response masking, single-holder disclosure rule | Teller contract tests; canary in every output path |
| Whoever builds a request has a credential put where the service publishes it | The credential's place in a request is part of its sealed binding, the job that sends names none, and a request that fills that place itself is refused | Teller's `what_is_refused_is_never_sent`; the `send`, `rewrap`, and `socket` rules of `teller_wire.json`; `crates/teller/tests/custody-proof` |
| Stolen session makes persistent change | Fresh confirmation signed by account passkey (native device-key confirmation is *(Not built yet)*) | `approval-proof`, `identity-proof` |
| Canvas or application draws a fake card | Drawing carries no authority and a press is a `canvas.act`; real cards show only on the system surface, which the application cannot position, cover, or script *(the handheld surface is Not built yet)* | Canvas rule tests; `web/prism/test/isolation.mjs` and `web/prism/test/proof.mjs` (browser host); `trusted-path-proof` *(Not built yet)* |
| Clickjacking or tap-jacking a card | Application inert while the surface is open; guard and fresh activation; `frame-ancestors 'none'`; Android overlay hiding *(Not built yet)* | `web/prism/test/proof.mjs` and `web/prism/test/isolation.mjs` (browser host); `trusted-path-proof` *(Not built yet)* |
| Compromised npm package in Prism's application | The application holds no session and cannot settle, seal, or sign; `kernel_only` is enforced by its host (card-free actions and peer-connection egress remain per §1.3 items 11 and 13) | `scripts/rings.sh` (browsers); `trusted-path-proof` on every engine *(Not built yet)*; `prism-app-proof` *(Not built yet)* |
| Hostile home takes over the renderer with a crafted asset | One realm serves one home and is destroyed before another is shown (§1.3 item 15; browser origin isolation active; Android restart is *(Not built yet)*) | `prism-app-proof` with two homes *(Not built yet)* |
| Crafted model or picture exhausts a device or the home | The home's inspector bounds every count and sum before commit; the host verifies each asset against its hash; the renderer preflights before decoding; `cyfrd` holds no decoder | Canvas inspector property tests; `engine-proof` *(Not built yet)* |
| A turn acts in another thread its person sits in | The turn's place, read under its fence in the transaction, for a first call and a repeat alike | Canvas destination cases |
| Hostile or intercepted return link | `prism-host` parses return links and requires its own open attempt or asking session, verified-log reconciliation, and confirmation (or Teller's verifier for OAuth); OS return-link delivery is *(Not built yet)* | `prism-host` tests against `native_sign_in.json` and `oauth_return.json`; `web/account/` tests against `native_sign_in.json`; `prism-app-proof` *(Not built yet)* |
| Client and home on different catalogs | Nothing is sent before the digests agree | `catalog_digest.json`; host rule tests |
| Tampered client update or bundle | The authenticated image digest covers the browser assets, and signed `checksums.txt` lets an operator verify the served kernel. Startup hash checks detect damaged or mixed files. The native host's signature-verifying updater and signed package are *(Not built yet)*. | `prism-app-proof` *(Not built yet)*; release verification |
| Split-brain second writer on same home | Lease generation checked on every `WriteTx` | Arca crash and property suites |
| Stale run from previous opening calls back | Its stream closed with that opening, and a later opening's hello ends it; CYFR verifies member and attempt generation inside every effect transaction | Runtime role takeover tests; Opus host-call tests |
| A compromised `cyfrd` asks for a disclosable secret under a key of its own, or one it was given for another attempt, start, opening, athanor, or home | Teller seals only to a key that a Locus in the file it is shown signed for as that one recipient's, at the home's present opening, and binds the value to the one call or environment. That file is the Locus's own or root's, and no process of the home writes, makes, or replaces it | Teller's `disclosing` and `loci` tests; `locusdir` and `place` tests of `loci.json`; `crates/teller/tests/custody-proof`; `tests/locus-backends-image/homes.py` on the real image |
| Another machine answers as a home's Locus | The certificate's key is pinned to `public/locus.json` and its signature over the handshake is verified | `cyfrd` handshake tests with a forged certificate |
| Another machine, or another role, answers as the builds or the programs role, or a key that was taken from one is used after its day | A certificate signed by the Locus's key for that role alone and for a day, each of another key | `locus_homes.json`'s `certificates_refused` at both ends; `cyfrd` handshake tests; `internal/certified` tests with a key of the day before |
| A program is given its next work, or a secret that goes with it, in a VM that was put back to an earlier state, booted anew, or is another's | The session goes on only by a signed statement of its Locus, for this very question, that names the same VM, the same disk, and no earlier a checkpoint. Which VM and disk a session has is held for the opening, which no session outlives. The disk's last checkpoint is on the home's disk: also in a later opening no session begins with the same disk at an earlier one. Another disk is taken as it is by whatever begins anew | `opus` tests of resumed programs, with each part of the statement changed; `internal/serve` and `internal/backends` tests of the keeper; `tests/locus-backends-image/vm.py` on a real VM |
| A home that is placed on other nodes begins a person's programs beside their disk, or a node answers for what runs on another | The node is written down first and named from then on; a Locus speaks only for runs of athanors that are placed with it | `opus` tests of placed programs, runs, and builds |
| One home reaches another's runs, builds, programs, or kept folders on Locus | Everything is scoped by the credential it was asked for with, and an order by the opening that gave it | Cross-home tests of each role and of the keeper, with one athanor id in two homes, and `tests/locus-backends-image` on the real image |
| On a hosting node, a home's process reaches or plants something in what programs keep, or a Locus leads `cyfr-hostd` elsewhere | `kept/` is behind a folder root alone enters; the Locus is given each part of the folder by itself, the homes' files to read alone; root follows no link there; no home has a user that a Locus gives | `locusdir` tests, as a home's user and by links; `enterprise/test/boot.sh --locus` |
| Masking a program's output stalls another home's programs | The programs role masks outside the shared buffer lock and snapshots status before releasing the home's table for masking | Two-home output and status tests in `internal/backends` and masking tests in `internal/wire/locusbackends` |
| A home, or a Locus, floods the other over their stream | Unread bytes, exchanges served, starts under way, questions to the keeper, and frames waiting to be written each have a bound; an end that sends half a frame or reads nothing is hung up on | Stream tests at both ends |
| A guest, a program, or a tool server sends the home JSON that takes many times its bytes in memory | A document is read to a depth and to a number of values, and what is held of it is counted by what it takes | Prima's reader tests; `opus` tests of what a brain says; runner tests of what it sends |
| Cross-athanor read | `AthanorTx`, no athanor parameter on operations, SQLite authorizer | `testkit::check`; authority-plane matrix |
| Removed member accesses shared thread | Same-transaction `SeatCheck` on every read, write, act, presence message, and asset piece; a kept asset is handed out only under a live stream or a fresh admission | Sanctum and Canvas seat race tests; authority-plane matrix |
| Aqua leaks private context into shared thread | `read_scopes` tracking plus commit-time `aloud` line; a canvas batch shown whole on its card or refused; no turn path to presence | Aqua rule tests; Canvas compile-fail and disclosure tests; `shared-thread-proof`; multi-user canvas proof *(Not built yet)* |
| Surface submits disallowed card verdict | Single settlement matrix enforced at `system.settle` | Exhaustive `cards × verdicts × surfaces` conformance matrix |
| Restored backup revives old sessions/keys/shares/channels | Single atomic restore transaction revokes/suspends all or blocks boot | Sanctum restore suite; `compose-proof` restore case |
| Restored backup re-admits subsequently removed user | **Not prevented** (§1.3 item 12); administrators receive explicit member checklist | Restore checklist tests |
| Undeclared database rollback | Teller generation floor (older than last opening); rollback witness for acknowledged reductions | Arca rollback tests; `crates/cyfrd/tests/unit/rollback.rs` for every row of [arca.md](modules/arca.md) §4.8; with `cyfr-hostd` as the witness, on one node and across two, `enterprise/cmd/cyfr-hostd/witness_test.go` |
| Cross-site request forgery against home | Exact `Origin` whenever cookies apply, `SameSite=Strict`, no CORS | Emissary route tests |
| SSRF to internal or metadata address | Prima address policy enforced by Opus and re-checked by Teller | Prima rule tests; `host_api.json` pinning cases |
| Compromised external chat account | Channel ceiling; no standing answer and no secret access | Authority-plane channel tests; `chat-proof` |
| Whoever has the hosting bucket's key, or a node nobody trusts, moves a home or takes its keyring | Messages between nodes signed for one node, transfer or standby, and kind, and read by keys an operator pinned; the keyring sealed by Teller to a key that a trusted node named; the claim decides who opens, and a node that stands by opens a home only once its own operator asked for it, whatever the claim says. Not covered: they can delay a move or make it fail ([enterprise.md](modules/enterprise.md) §4.8) | `enterprise/internal/transfer` and `enterprise/internal/standby` forgery, replay, and trust tests |
| On a hosting group, a node nobody trusts gets a home to run on it, one that is trusted takes over another's home or decides for another node, or an old credential or a machine that is still in use is taken for good | TLS 1.3 at which both ends show a pinned key, and no other proof; each message signed for one node, and each credential of an epoch that only rises and is on the disk first; a home whose person has a disk on a node is placed there or nowhere, and is known there by one node's word alone, so no other node that is trusted there reaches it; a node is drained by its own operator alone, and its machine is given up only on its own signed word that nothing is there ([enterprise.md](modules/enterprise.md) §4.9). Not covered: a node that is trusted reads what runs on it, as its operator can | `enterprise/internal/place` tests of wrong keys, replay, refusals, order, and draining between nodes |
| Curious hosting operator inspects home data | Host-to-Teller sealing; none of a home's keys and no content reads in `cyfr-hostd`. Not covered: whoever can read the bucket a home is kept in reads its database and blobs, all but vault secrets ([enterprise.md](modules/enterprise.md) §4.8) | `cyfr-hostd` content-free check ([enterprise.md](modules/enterprise.md)) |

## 16. Changing security

1. Any change to a security rule must update this document in the same pull request and state whether any limit in §1.3 moved.
2. Allowlists, boundaries, and exception lists may be widened only as an explicit documented decision—never to make a failing check pass.
3. Changes touching identity, tenancy, authority, credentials, or isolation require two review rounds, including one independent review conducted without seeing the author's rationale.
4. Every security fix ships with a regression test at the lowest layer capable of failing without the fix.
5. Widening a native capability file, the declared command list, the `kernel_only` or `door: http` lists, the glTF extension list, the application's build inventory, or its npm list is a stated decision recorded in §9 first.
