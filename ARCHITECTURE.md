# CYFR architecture

This document outlines CYFR's architecture in the present tense, and why. A **Not built yet** line names what the code lacks. A sentence belongs here only if it says who owns a thing, who may reach or trust whom, which channel joins two parts, or a guarantee two parts must keep; the rest lives once, in its owner's documentation. Names, directories, binaries and prefixes are in [`README.md`'s glossary](README.md#glossary).

## 1. Purpose and principles

### 1.1 What CYFR is for

CYFR is a home for a person's work with AI and a place to talk with other people: an assistant, the reagents it builds and runs, files, schedules and credentials, on infrastructure the person controls. **A model proposes, and CYFR decides.** Only a declared operation admitted by one gate carries an action out, and a run's guarded call only within what its manifest declares and, where a line asks, its person's answer. No model sees a credential.

### 1.2 Principles

- **One owner per fact.** Each schema, policy, operation, topic, protocol shape and setting has one authoritative module, and everything else is derived from and checked against it.
- **One contract per operation.** An operation, `tool.action`, means the same through every caller, and its owner decides what a call takes and declares what it answers: a missing argument never widens a change; the owner describes a change's effect before it and returns what it took; a refusal or a failed read never shows as empty; and every caller reads an answer by its declaration, held by one catalog-driven check (§12).
- **Downward calls are direct; upward needs are ports; reactions are events** (§4).
- **Three guards, each with one owner.** Sanctum's gate admits operations, Arca scopes rows by the actor, and security rows have one reader (§6.2).
- **Fail closed.** Identity, standing, ownership and catalog completeness are settled before work is admitted, and a guarded call before its effect; a control that cannot answer refuses.
- **Admission, not sampling.** The gate admits discrete intents; continuous data flows only under an admission already made.
- **Few names.** A namespace exists only for state or a trust boundary nothing else owns; there are eleven (§3).

### 1.3 What CYFR trusts

- **Trusted:** the home's own code, with the system layer and the command line that runs its machine; the machine's operator; the platform administrator; the home's store; a person's passkey or guarded device key (§9.3); and the directory, for consistently ordered logs alone, with its account pages, trusted browser code.
- **Not trusted:** models and their output, reagents and tinctures, untrusted processes, another person's session, another home's word, and anything a guest hands back.
- **Stated limits.** Fresh confirmation protects against a stolen session, not a compromised administrator. A recovery code, a backup or a session is authority to whoever holds it, and malware on an unlocked device can use its key until it is removed from the account. A private server that cannot reach the directory admits its people on the keys it last read, so a removed key works until it reconnects. The gate decides CYFR's operations: a program harness's own tools run inside its box, bounded by its isolation (§5.7).
- **The trusted computing base** is the control plane, which holds the decrypted credentials; Locus is the process boundary for untrusted code.
- **Clock trust.** Expiry, leases and freshness are read on the deciding home's clock, and a server's lease on its database's.

## 2. Layers

```
    Hosting         Enterprise (many CYFRs); no layer names it

L4  Trust island    Locus (the WASM runtime, builds, programs), under its keeper cyfr-locus
                    its Go and Rust depend on Prima's vector files alone;
                    reaches L1/L2 over signed, versioned protocols

L3  Surfaces        Emissary (external protocols)   Prism (the screen)   Codex (CLI, the CYFR app)
                    adapters over Sanctum's gate and Sanctum.Caller; a surface never names another surface

L2  Domains         Compendium   Aqua   Opus
                    an acyclic graph (Aqua→Opus, Aqua→Compendium, Opus→Compendium) through exported modules

L1  Foundations     Cyfr (Host)  >  Sanctum  >  Arca
                    strict order; a lower foundation never names a higher one

L0  Prima           types, wire shapes, behaviours, pure primitives, the actor
```

The order describes dependencies, not a request's path. Codex shares no code with the control plane. Only Host's composition modules (`Cyfr.Application`, `CyfrWeb.Endpoint`, `CyfrWeb.Router`) name the layers above them, beside the boundary catalog (`Cyfr.Boundaries`), which names every module it judges. A new concern goes in the lowest layer whose neighbours do not need it.

## 3. Modules

### Prima: shared contracts

- The actor and its CYFR (`Prima.Instance`), authority data, operation declarations, refusals and the provider, host and worker behaviours.
- The wire shapes and signing domains more than one part implements; the keeper's protocol is the keeper's own.
- The pure network policy and the Locus role table (`Prima.LocusRoles`).
- No persistence, no product policy and no process of its own.

### Arca: persistence

- Each open CYFR's file, every call bound to its CYFR or refused (`Arca.Instance`), every schema, query and transaction; nothing above Arca names the adapter.
- Blobs behind one storage abstraction (`Arca.Storage`), and storage revisions.
- Each file's lease row, job claims, the cache, retention and the durable outbox (§4.3).
- The security rows (§6.2), and the records and files providers.

### Sanctum: decisions and the gate

- Accounts as a home relies on them: sign-in, sessions, admission, devices and fresh confirmation.
- Tenancy, shared threads and their people, caps and the caller context (`Sanctum.Caller`).
- Lines and their answers, the vault and its shares, credential attachment, a reagent's question to its person, and frame credentials.
- The gate: the operation table (`Sanctum.Catalog`), its entries (`Sanctum.Gate`, `Sanctum.Streams`) and the decision record (`Sanctum.Decisions`).
- No Ecto and no broadcast.

### Cyfr (Host): the machine

- Supervision, boot, the composition root, and each open CYFR's owner (`Cyfr.Instances`).
- The bus (`Cyfr.Bus`), the telemetry bridge, configuration, the addresses and platform settings (§6.8).
- The endpoint: the listener that accepted a request is its ingress and address, never a header (`CyfrWeb.Ingress`); the proxy's forwarded host picks the CYFR. `Sanctum.Link` admits tunnel peers.
- The admission roster of every path an intent enters by (`Cyfr.Admission`) and the boundary catalog (`Cyfr.Boundaries`). *Not built yet:* the local socket and the compositor, which the roster declares and defers.

### Compendium: entries

- Entries: reagents and tinctures, their manifests, the registry, activation, provenance and builds over Locus.
- The tincture rules (`Compendium.Tincture.Rules`): what a tincture may serve and declare, the frame and playground policies, and what a frame may ask.

### Aqua: the assistant

- A person's daily, workspace and crew threads, each driven by one runner, and notes (`Aqua.Notes`).
- The crew: the soul and a person's members, each on a model reagent or a program Opus holds, and their files (`Aqua.Files`).
- A turn is Aqua's: admitted under its athanor's standing, slotted apart from reagents (`Aqua.Slots`), offered what the soul's tool list names and run by its person's rights; each reagent it runs is its own run.
- Opus never calls Aqua: schedules, page calls and canvas sends reach it as events, and a program session takes Aqua's packs through a port.

### Opus: execution

- Admission of executions, attempts and accounting, schedules, which pass each answer to whoever set them, not how, and feeds.
- The HostAPI server and the WorkerAPI client, its side of the wires to Locus.
- Guest storage, guest egress (§5.6), the attached request (§5.5), the lines a guest's calls raise, a guest's ask and output masking.
- Programs, what runs in a person's space, each with how CYFR talks to it (its terminal, MCP, the brain wire or the browser driver), their sessions and kept folders (`Opus.Programs`).
- Outside tool servers (`Opus.ToolServers`): connections reached at a URL and programs that talk MCP, through one MCP client (`Opus.Programs.Mcp`).

### Emissary: external application protocols

- MCP inbound: CYFR's operations served; the HTTP API, webhooks and the OAuth callback, carrying declared operations through the gate, or deciding at an entry of its own (§5.3).
- Tinctures' files, data and playground routes (§7) and the device channel (§9.3).

### Prism: the screen

- The system layer, the frame manager, the shell, the canvas and its pages (§7), and browser sign-in.
- Beside the gate it calls a domain or Sanctum only through modules a roster names, each with its reason (`Cyfr.Boundaries`). Its sign-in pages decide through Sanctum (§5.3).

### Codex: the command line and the CYFR app

- The `cyfr` binary, speaking MCP to Emissary with an API key alone, its operation catalog, arguments and answers, generated from the gate's table. It signs no one in and confirms nothing.
- The machine: its access engine alone owns the deployment file's access settings and the stack's access services (§6.8, §6.9).
- The device's shell, which alone opens a device's key (§9.3).
- The CYFR app: one home shown beside its account's list, each view kept to its home; on Linux a root service installs only a newer release it verified.

### Locus: where untrusted things run

- One container whose keeper runs each keyed role under its own uid, run folder and bounds: the runtime, whose runners have no network, and builds and backends.
- The keeper, `cyfr-locus`, which starts every child under a pooled uid or its person's disk's, and the egress guard (§5.7).
- Each person's Aqua packs, read only, in their sessions.
- A program's driver, between the program's own protocol and Opus's wire.
- Opus, Compendium and Emissary decide what runs; Locus only runs it, for one caller, the BEAM.
- *Not built yet:* a computer per athanor, and perception bodies with their display and pointer-input contracts.

### Apps and releases

Two releases: `cyfr` (`prima`, `arca`, `sanctum`, `cyfr`) and `cyfr_enterprise`, adding Fair Source `enterprise`. Sanctum is an app apart; `cyfr` hosts Host, the domains and the surfaces under Boundary declarations.

## 4. How modules talk

### 4.1 Channels

| Between | Channel |
|---|---|
| A module and one below it | A direct call into an exported module, context or actor first |
| A lower module needing something above it | A port (§4.2) |
| Two domains | Calls into exported modules, in one direction only |
| Two owners, one commit | One Arca transaction with the higher owner's closure (§4.4) |
| After a commit | An event on the bus, which never grants authority |
| A surface acting | A declared operation through the gate, or a call that decides for itself (§5.3) |
| A surface reading | Domain facades under the caller's context, never a security row |
| Link service and endpoint | `cyfr-link-control/v1` |
| The trust island and the control plane | A signed, versioned protocol whose shapes live in Prima, which checks it whole, each worker reading what it applies; to a program's driver, Opus's own brain wire or browser framing |

Telemetry becomes a bus message only through Host's bridge.

### 4.2 The six ports

| Upward need | Declared by | Implemented by |
|---|---|---|
| The storage and counted cap decision (`Prima.Caps`) | Prima | Sanctum |
| Entry facts for the gate's stream admission and a new shared thread's canvas, and filling an athanor (`Sanctum.Consent.Entries`) | Sanctum | Compendium |
| Proxied tool resolution (`Sanctum.Proxy`) | Sanctum | Opus's outside tool servers |
| Where a storage unit's bytes live (`Arca.Storage.UnitLocator`) | Arca | Compendium's entry grammar and Aqua's path grammar |
| The packs a program session mounts (`Opus.Packs`) | Opus | Aqua |
| Which CYFR a route reaches, and whether the machine is ready (`Cyfr.Instances.Resolver`) | Host | `Cyfr.Instances.Configured` or `Enterprise.Hosting.Resolver` |

Host installs each at boot; the declaring module fails closed without one.

### 4.3 Events

Topics are declared once in `Cyfr.Bus`, a grantable topic carries discrete facts, and a subscriber that reconnects is admitted afresh. A reaction that must survive a crash starts from an Arca outbox record committed with its source; the bus, or the caller that committed it, only wakes its consumer, which receipts each record once. A schedule's occurrence is one; its setter's module hands it over. *Not built yet:* a stream's declared replay.

### 4.4 Transactions across owners

A write two owners must commit together is one Arca transaction. The higher owner's part enters it as a named closure (`verify:` or `also:`), declared by the Arca function that takes it, which touches only its owner's rows, calls no network and publishes nothing. Arca never names the owner. Broadcast follows the commit, by the caller, and a fenced write keeps its fence inside the same transaction.

### 4.5 Errors and words

Classified conditions are typed tuples and programmer errors raise. The gate's refusal is a `%Prima.Refusal{}`, whose class and one sentence are Prima's, and a guest sees only its `Prima.GuestError` projection.

### 4.6 Adding a capability

A new effect is a declared operation in its owner's provider, and a new record an actor-scoped Arca row.

## 5. Tenancy, authority and isolation

The person decides; Sanctum validates, records and checks; and the place that releases the data or performs the effect enforces what was admitted.

### 5.1 Tenancy

- The athanor, one person's own, is the one tenancy unit; every person admitted to a CYFR has one there.
- Tenant identity, its CYFR included, comes from the authenticated actor and the admitted route, never a guest's argument, and travels with rows, blobs, events, cache keys and ids sent to Locus; a session cookie counts only where issued.
- Two widenings cross athanors: a share (`Sanctum.Shares`) of a vault entry, whose audience uses it only where their own answer names it and never sees its material, or of a tincture, whose audience opens and runs it as its owner, in the owner's athanor, on the owner's answers, never with a share's key, sharing the owner's state; and the record of memory use (`Opus.Memory`): the platform administrator reads use by person, kind, program name and day, never a thread or content, and a person reads others' use as one sum.
- A platform administrator holds a capability over one CYFR, no wider scope: of another athanor they read only that record, and remove an archived person's disk unread.
- A shared thread, in the store every thread uses, has no athanor, assistant, execution or turn; every read and write checks its caller's seat in the same snapshot, but for reads its module documents as made before a seat, and no athanor's read matches it (`Sanctum.SharedThreads`); a frame bound to it reads that thread alone, is revoked by whatever ends its right to it, and its acts land only while it is live; nothing leaves an athanor for it but a line its person says aloud, their acts in its canvas, and what their Aqua writes or places there in its own step of a turn still standing (`Aqua.Aloud`, `card`, `threads`); a question asked beside a chat, and all work done for it, reaches only that chat.
- Outsiders learn nothing of an athanor's private resources: anyone but its person gets a missing athanor's answer. What a person published is public.
- Nothing lands in an athanor its person did not accept.
- A hosting operator never reads a CYFR's content; a setup link is a credential.

### 5.2 Identity and standing

Identity and standing are established at the authentication boundary (`Sanctum.Caller`), and a long-lived context revalidates them before protected work. A session, a device certificate and a pending confirmation are bound to the key that signed for them, and the first two to their address, so removing the key ends each at every home that reads the removal (§9.1). A standing channel, an API key or a schedule, acts under its creator's standing. After a declared restore, an app installation's suspended row lets its key alone join the link, and only that row's own person, signing in afresh as the door admits them, makes it stand again (`Sanctum.Link`).

### 5.3 One gate

The screen, the command line, the wire and the assistant share one operation declaration and name, one gate and one contract, on two planes: external callers and calls inside a running chain, a reagent run's open attempt or an Aqua turn at its fence, each carrying its effect only under the athanor's standing it was admitted at; a call inside a turn sees only that turn's runs. Host rosters the requests decided before or instead of the gate (`Cyfr.Boundaries.admission_entries/0`). Sanctum decides a sign-in's answer (`Sanctum.SignIn`), outside that roster.

### 5.4 Lines

A run reaches only what its manifest declares; a call outside it is refused unasked. At each guarded host call (an address, a credential and its address, a storage path and act, a secret), each its own numbered call, the host asks the person the run is answered by, on a card, unless they answered always for that exact caller; this time only passes that one call and stores nothing; a credential is the entry the answer names, checked again at each use. A run nobody watches stops at a line no answer covers; its card outlasts the run until answered. Who may answer follows how the caller authenticated, never what it holds. An answer lets a declared call through and grants nothing more; a turn's tool list and a harness's access setting grant nothing; a card put away decides nothing: the host decides every guarded call under the manifest and the answers standing when it is made. A fresh confirmation is a held key's: the person's passkey at the account pages or their unlocked protected device, signing the home's request naming the stored record.

### 5.5 Credentials

A reagent's credential lives in one vault entry bound to its destination, attached to its request, sent once to the pinned address. Only a run whose person answered its secret line holds it, recorded by the run's attempt before the value reaches it; a share's material and an attach-only entry's never reach a run; a run disclosed one or dispensed one since calls no reagent, itself included, and no tool, and its output is masked of it (`Prima.Authority.credential_holder?/1`). A registry push token lives outside the vault (`Sanctum.RegistryCredentials`), as does a program's sign-in, in its kept folder, its terminal unlogged: the control plane opens that folder only to snapshot and restore, and only the program's driver works in it: by the program's documented ways and folders, and on CYFR's own files. A typed secret reaches its page as a one-use token (`CyfrWeb.TypedSecrets`).

### 5.6 Egress

Guest egress is a HostAPI operation: Opus decides it under the attempt's authority, its manifest's, and its person's answer for the address, never resolving a host either refuses, and pins the address and every redirect. The control plane's and link service's (`apps/codex/internal/link`) outbound calls are inventories, and an owner's call to an outside service goes through Sanctum's pinned transport.

### 5.7 Isolation of untrusted processes

Untrusted processes run apart from the control plane, their resources bounded. Every role process, runner, build and program session runs in its own space: user, network, IPC, pid, mount and cgroup namespaces, ids mapped to themselves, no capability and a filter refusing every namespace and mount; a runner adds one allowing only its own calls. It sees only its own processes, ending with its command, its home and system files, and the image read-only. A runner's space has no route or resolver, only its relay. Any other has a loopback and one route, made by the egress guard before the start, held to the island's rules and, for a start naming hosts, to addresses resolved then; the guard answers its names. None has IPv6 egress or reaches another, save a person's sessions with brains naming no hosts, which share one network, route and `/tmp` until the last ends. A person's kept programs share one uid, no other person's, and `/work`, trusting one another; each session sees its kept folder alone, uncleaned between sessions. The assistant's browser runs without its engine's sandbox: a page breaking its renderer gets its profile's sign-ins, route and the driver's protocol. Where KVM and memory allow, each person's sessions and disk run in their own VM, allowed their live sessions' reach alone. Its memory follows their use under a ceiling, admitted beside others' work.

### 5.8 Separate meanings

Resource limits, platform ceilings, capacity ceilings, depth caps and invocation budgets are separate, each with its own contract for zero and absence; a security bound is never made a capacity setting.

## 6. Ownership, state and reliability

### 6.1 The lease

A file has one lease row, held by one activation of one CYFR; another claimant is refused meanwhile. Losing it ends that activation's authority whatever the BEAM's health; the next opening, a new activation, takes the lapsed row. Host calls bind to the activation that issued them. **A stale owner admits no work, dispenses no credential, emits no result and overwrites no successor's state**, verified live in the writing transaction: a take-over, release or renewal waits for each write that verified its slot to commit.

### 6.2 Boot and standing transitions

Only Sanctum reads security rows, and only Sanctum and Arca name their stores, but for the declared restore (§6.9), which Host runs through `Arca.SecurityTransitions`. A standing transition retires everything it ends in the same transaction.

### 6.3 Publication

A row or document the host owns publishes fenced: staged immutable, committed only while the writer's live ownership and the revision it read still hold, verified in its writing transaction. Resource revision, lease generation and the lease row's **fence**, its write token and never a publication's identity, stay apart.

### 6.4 Decision audit

The gate records a decision for every admission but the reads its catalog lists as unrecorded, for every refusal, and a completion after. A frame's tell, never stored, reaches only its binding's other open frames hearing tells; once its right ends, its refusal alone is recorded. Audit traffic never consumes the capacity renewing ownership needs.

### 6.5 Attempts and outcomes

Each admitted guest's effects are fenced against its durable attempt generation. A crash past a step no contract proves replay-safe is uncertain, never replayed, a run's end settles its descendants and a turn's end the runs it started, and every exit releases its attempt's holds and stops its dependents in order. An answered program, without authority, stays two minutes, first to give way, or, while work it left runs, up to four silent hours; what it then begins is that person's, under its turns' least origin.

### 6.6 Revocation bounds

A standing or credential change reaches a new admission at once, an open stream or page at its next revalidation.

### 6.7 Schema

One baseline migration is the schema, and a file opens only under the release and CYFR whose fingerprint and id it records. *Not built yet:* a schema upgrade path.

### 6.8 Configuration and settings

Configuration is parsed explicitly, an invalid security-relevant value refused. A CYFR opens from its description (`Cyfr.Instances.Description`): file, storage, own keyring, addresses and link, written only by the machine's `cyfr`, contradictions refused; listeners, exposure and proxy trust follow it. The machine's policies are its operator's, set in its environment; a CYFR's, its administrator's settings, whose unreadable store refuses an opening.

### 6.9 Backup, runtime and budgets

- Update, backup and restore are the machine's `cyfr` commands; each stops this host's stack, carrying every CYFR, and refuses while a lease outside it stands, whatever its release. A shipped canvas or Aqua file nobody changed follows the release; a changed one is kept and offered.
- A restore is declared: an opening consumes its marker under its lease before its gate opens, and its one transition retires or suspends every authority the backup carried, so restored authority never re-enables itself, but for a program's own sign-in, live again with its kept folder. *Not built yet:* an outside rollback floor against an undeclared restore.
- A storage reserve keeps headroom to take authority away (`Cyfr.StorageReserve`): below it the gate admits only reads and what takes authority away, and renewal and shutdown never refuse.
- Startup and shutdown run in dependency order.

## 7. The screen and tinctures

Prism is one screen: tinctures in frames, over them CYFR's own system layer.

- **The system layer** alone presents what CYFR asks of the person, drawing every line, confirmation, frame's request, reagent's question, schedule's answer and page's yes or no (`PrismWeb.SystemLayer`). A program's own question is its person's alone to answer, in its thread, and authorises nothing of CYFR's.
- **A frame performs nothing itself.** Prism opens every frame in the sandbox Compendium's tincture rules derive, reaching data only under a per-open credential Sanctum mints and revokes (`Sanctum.TinctureAuth`). An app's ask runs as the person once they approve its exact preview. A canvas asks for nothing; its thread is its credential row's, never the frame's, and its card acts run unasked as the person, under their session's origin, held to its declared acts and published cards, reaching Aqua in the server's voice; a shared thread's canvas is that thread's copy, reading its cards, state and tells alone. A frame's state is kept by key for what the frame is bound to, its thread or its tincture, and a write lands only at the revision its writer read; CYFR's fixed rules decide every write (`Arca.FrameState`). Aqua's playground page reaches no data or shell. A frame's page reaches CYFR alone; its tincture reaches the outside only through a reagent it names.
- **The layout** is the person's, stored by Arca, changed only through the gate's `layout` operation.

## 8. Homes, glasses and hubs

- A home is the one installation that decides for an athanor, and every athanor has one, served by one opening of its file (§6.1), and a closed one is data; a node is the home of every athanor its store holds.
- The glass is the client: display, input and one key of its person's account that it never exports.
- A hub is the always-on home of shared threads, and a door is a home's own rule for whom it admits (`Sanctum.Door`).
- Home, glass, hub, node and door are this document's words, a home is an instance in code, and nothing a person reads uses them (`scripts/ci/vocabulary.sh`).
- Every wire between homes names its version; the link uses Tailscale's relays.
- *Not built yet:* replicas and their journal, home transfer, the hub as a model provider and as a standby, push delivery to a glass, notices and their read state across homes, and the governance floor over an export of a shared thread.

## 9. People

### 9.1 Identity

A person has one account: an identifier and a log of public keys that only the account's own keys extend, ordered by one directory outside every home (`Prima.Identity`), cyfr.run's by default or an operator's, with its name registry and account pages. Every key lives only on the person's devices and in their recovery codes, never at a home. A home admits accounts by identifier, where a name is optional, and holds its own membership, never written at the directory. *Not built yet:* delegated work between homes, and the mail transport an emailed invitation needs.

### 9.2 Joining a home that is not your own

The account page returns only to the address that asked and tells its server nothing.

### 9.3 Devices and fresh confirmation

Who a person is, which devices they connected and whether a change needs a fresh confirmation are separate facts; no client holds a rank. Which changes need a fresh confirmation is one table of Sanctum's (`Sanctum.Pairing`), and the deciding home decides each (§5.4). One device key, bound to one account at one directory, is admitted at each home separately and, once removed there, stays out until readmitted; its shell refuses a home whose account directory is another. The CYFR app opens every home under one account's key, which a PIN or the computer's login guards, until a lock or sign-out.

### 9.4 Communication

People talk in a hub's shared threads (§8), each from their own athanor there; there is no messaging protocol beside it and no directory of strangers: each sees, by name, only their own CYFR's people, and may pair with any.

## 10. Answers

Work runs unattended on what its manifest declares and what its person answered always; a person is asked about any other guarded call, and what a reagent asks. An answer says what a caller may reach through a reagent, never who may start it: a run keeps its principal, and its card goes to the person it is answered by, whatever started it. A standing answer adds no reach beyond the manifest and never stands in for a fresh confirmation.

## 11. Memory

*Not built yet:* Memory, the assistant's account of what happened, is known and is worth repeating, captured from the outbox (§4.3), published fenced (§6.3) and stored by Arca. Its seams: capture is durable before it is fast, and an answer needs access to every athanor it draws on.

## 12. How the architecture is held

Edges between applications are Mix dependencies. Edges inside `arca`, `sanctum` and `cyfr` are Boundary declarations, which the compiler checks in every build but the test's. The rest is a roster of `Cyfr.Boundaries`, each row with its reason, held by scans of the source and the compiled modules. Seam tests hold actor-first arguments, the markers and the security-read seam. Drift tests hold every derived view to its owner. One set of examples generated from the operation catalog runs through every caller to its owner, comparing what arrived, where it was refused and what it returned, and each owner's tests hold its real answers to their declarations. One vector file per protocol two languages implement is tested on every side, and containment suites run the shipped image in each role.

A change to a principle, a layer edge, a port, a channel or an invariant two or more parts keep changes this document with it.
