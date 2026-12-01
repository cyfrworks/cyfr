# CYFR architecture

This document outlines CYFR's architecture in the present tense of its end state, and why. A **Not built yet** line names what the code lacks, so a sentence without one describes the code as built. A sentence belongs here only if it says who owns a thing, who may reach or trust whom, which channel joins two parts, or a guarantee two parts must both keep; the rest lives once, in its owner's documentation. Names, directories, binaries and prefixes are in [`README.md`'s glossary](README.md#glossary).

## 1. Purpose and principles

### 1.1 What CYFR is for

CYFR is a home for a person's work with AI and a place to talk with other people: an assistant, the reagents it builds and runs, files, schedules and credentials, on infrastructure the person controls. It rests on one idea: **a model proposes, and CYFR decides.** Only a declared operation, admitted by one gate under a consent for exactly that action and those resources, carries an action out. The person gives that consent; the one no person gives is provisioning's, for the shipped seed (§5.4). No model sees a credential.

### 1.2 Principles

- **One owner per fact.** Each schema, policy, operation, topic, protocol shape and setting has one authoritative module, and everything else is derived from it and checked against it.
- **Downward calls are direct; upward needs are ports; reactions are events** (§4).
- **Three guards, each with one owner.** Sanctum's gate admits operations, Arca scopes rows by the actor, and security rows have one reader (§6.2).
- **Fail closed.** Identity, standing, consent, ownership and catalog completeness are settled before work is admitted, and a control that cannot answer refuses.
- **Admission, not sampling.** The gate admits discrete intents; continuous data flows only under a grant already admitted.
- **Few names.** A namespace exists only for state or a trust boundary nothing else owns; there are eleven (§3).

### 1.3 What CYFR trusts

- **Trusted:** the home's own code, with the system layer and the command line that runs its machine; the platform administrator; the home's store; a person's passkey or a protected device's local unlock (§9.3); and the directory, for consistently ordered logs alone, with its account pages, trusted browser code like any site a passkey lives on.
- **Not trusted:** models and their output, reagents and tinctures, untrusted processes, another person's session, another home's word, and anything a guest hands back.
- **Stated limits.** Fresh confirmation protects against a stolen session, not a compromised administrator. A recovery code, a backup or a session is authority to whoever holds it, and malware on an unlocked device can use its key until the key is removed from the account. A private server that cannot reach the directory keeps admitting the people it holds on the keys it last read, so a removed key keeps working there until it reconnects. The gate decides CYFR's operations: a program harness's own tools run inside its box, bounded by its isolation (§5.7), not by the gate.
- **The trusted computing base** is the control plane, which holds the decrypted credentials; Locus is the process boundary for untrusted code.
- **Clock trust.** Expiry, leases and freshness are read on the deciding home's clock, and a cell's leases on its database's.

## 2. Layers

```
L4  Trust island    Locus (the WASM runtime, builds, programs), under its keeper cyfr-locus
                    its Elixir depends on Prima only, its Go and Rust on Prima's vector files;
                    reaches L1/L2 over signed, versioned protocols

L3  Surfaces        Emissary (external protocols)   Prism (the screen)   Codex (CLI, the CYFR app)
                    adapters over Sanctum's gate and Sanctum.Caller; a surface never names another surface

L2  Domains         Compendium   Aqua   Opus
                    an acyclic graph (Aqua→Opus, Aqua→Compendium, Opus→Compendium) through exported modules

L1  Foundations     Cyfr (Host)  >  Sanctum  >  Arca
                    strict order; a lower foundation never names a higher one

L0  Prima           types, wire shapes, behaviours, pure primitives, the actor
```

The order describes dependencies, not a request's path. Codex shares no code with the control plane. Only Host's composition modules (`Cyfr.Application`, `CyfrWeb.Endpoint`, `CyfrWeb.Router`) name the layers above them, to wire them, beside the boundary catalog (`Cyfr.Boundaries`), which names every module it judges; Emissary is the one surface that also implements a port (§4.2). A new concern goes in the lowest layer whose neighbours do not need it.

**Why.** Each layer can be understood knowing only what is below it, and builds and scans, not review, keep it so.

## 3. Modules

### Prima: shared contracts

- The actor, authority data, operation declarations, refusals and the provider, host and worker behaviours.
- The wire shapes and signing domains more than one part implements, such as the HostAPI, the WorkerAPI and the keeper's protocol.
- The pure network policy and the Locus role table (`Prima.LocusRoles`).
- No persistence, no product policy and no process: its two process modules run under the applications that start them.

### Arca: persistence

- The repo and every schema, query and transaction, on SQLite and PostgreSQL alike; nothing above Arca names the adapter.
- Blobs behind one storage abstraction (`Arca.Storage`), and storage revisions.
- Leases, the cell lease row, job claims, the cache, retention and the durable outbox (§4.3).
- The security rows (§6.2), and the records and files providers.

### Sanctum: decisions and the gate

- Accounts as a home relies on them: sign-in, sessions, admission, devices and fresh confirmation.
- Tenancy, shared threads and their people, caps and the caller context (`Sanctum.Caller`).
- Consent, the vault and its shares, credential attachment, a reagent's question to its person, and frame credentials.
- The gate: the operation table (`Sanctum.Catalog`), its entries (`Sanctum.Gate`, `Sanctum.Streams`) and the decision record (`Sanctum.Decisions`).
- No Ecto and no broadcast.

### Cyfr (Host): the machine

- Supervision, boot, the cell claim and the composition root.
- The bus (`Cyfr.Bus`), the telemetry bridge, configuration, the addresses and platform settings (§6.8).
- The endpoint: the listener that accepted a request is its ingress and address, never a header (`CyfrWeb.Ingress`). `Sanctum.Link` admits tunnel peers.
- The admission roster of every path an intent enters by (`Cyfr.Admission`) and the boundary catalog (`Cyfr.Boundaries`). *Not built yet:* the local socket and the compositor, which the roster declares and defers.

### Compendium: entries

- Entries: reagents and tinctures, their manifests, the registry, activation, provenance and builds over Locus.
- The tincture rules (`Compendium.Tincture.Rules`): what a tincture may serve and declare, the frame policy derived from it, and what a canvas may ask.
- The assistant's files, and the source of its one grant (`Compendium.AgentSource`).

### Aqua: the assistant

- A person's daily, workspace and crew threads with the assistant, each driven by one runner, and notes (`Aqua.Notes`).
- The crew: the soul and the members a person makes, each on a brain: a model reagent or a program Opus holds.
- Every crew turn runs under one grant, Aqua's, so toward CYFR the crew is one caller. A model reagent's call runs under that brain's own grant; a program brain's turn starts its program by its row.
- Nothing leaves an athanor for a shared thread but what its person says aloud (`Aqua.Aloud`).
- Opus never calls Aqua: a schedule's fire and a page's call reach it as events.

### Opus: execution

- Admission of executions, attempts and accounting, schedules and feeds.
- The HostAPI server and the WorkerAPI client, its side of the wires to Locus.
- Guest storage, guest egress (§5.6), the attached request (§5.5), a guest's ask and output masking.
- Programs, their sessions and kept folders (`Opus.Programs`). CYFR's side of a program is always a holder (`Opus.Brain`, `Opus.Browser`), with a driver, on Opus's own wire, only where CYFR must act on what it says.
- A session belongs to the person, turn or thread it was opened for.

### Emissary: external application protocols

- MCP in both directions, the HTTP API, webhooks and the OAuth callback, carrying declared operations through the gate, or deciding at an entry of its own (§5.3).
- Tinctures' files and data routes (§7) and the device channel (§9.3).

### Prism: the screen

- The system layer, the frame manager, the shell, the desktop and its pages (§7), and browser sign-in.
- Beside the gate it calls a domain or Sanctum only through the modules a roster names, each with its reason (`Cyfr.Boundaries`). Its sign-in pages decide through Sanctum (§5.3).
- Its setup page admits an installation's first person and changes nothing on the machine.

### Codex: the command line and the CYFR app

- The `cyfr` binary, speaking MCP to Emissary with an API key alone, its operation catalog generated from the gate's table. It signs no one in and confirms nothing.
- The machine: its access engine alone owns the deployment file's access settings and the stack's access services (§6.8, §6.9).
- The device's shell, on the box's screen and in the app: the one place a protected device's key is unlocked (§9.3).
- The CYFR app: one home shown beside this computer's list, each sign-in in its store, each view kept to its home; on Linux a root service installs only a newer release it verified.

### Locus: where untrusted things run

- One container whose keeper runs each keyed role under its own uid, run folder and bounds: the runtime, whose runners have no network, and builds and backends.
- The keeper, `cyfr-locus`, which starts every child under a pooled uid or its person's disk's, and the egress guard (§5.7).
- Each person's Arca packs, read only, in their sessions.
- A program's driver, between the program's own protocol and Opus's wire.
- Opus, Compendium and Emissary decide what runs; Locus only runs it.
- *Not built yet:* a computer per athanor, and perception bodies with their display and pointer-input contracts.

### Apps and releases

Two releases: `cyfr` (`prima`, `arca`, `sanctum`, `cyfr`) and `locus` (`prima`, `locus`). Sanctum is an app apart because its licence boundary is an application directory; `cyfr` hosts Host, the domains and the surfaces under Boundary declarations. The keeper, whose binary also runs the runtime role, its drivers and `codex` are Go modules, the CYFR app wrapping `codex`'s binary; the runner, `cyfr-runner`, is a Rust crate.

## 4. How modules talk

### 4.1 Channels

| Between | Channel |
|---|---|
| A module and one below it | A direct call into an exported module, context or actor first |
| A lower module needing something above it | One of the four ports (§4.2) |
| Two domains | Calls into exported modules, in one direction only |
| Two owners, one commit | One Arca transaction with the higher owner's closure (§4.4) |
| After a commit | An event on the bus, which never grants authority |
| A surface acting | A declared operation through the gate, or a call that decides for itself, as sign-in does (§5.3) |
| A surface reading | Domain facades under the caller's context, never a security row |
| Link service and endpoint | `cyfr-link-control/v1` |
| The trust island and the control plane | A signed, versioned protocol whose shapes live in Prima; to a program's driver, Opus's own brain wire or browser framing |

Telemetry becomes a bus message only through Host's bridge.

### 4.2 The four ports

| Upward need | Declared by | Implemented by |
|---|---|---|
| The storage and counted cap decision (`Prima.Caps`) | Prima | Sanctum |
| Entry facts for consent and the gate's stream admission, and filling an athanor with its entries (`Sanctum.Consent.Entries`) | Sanctum | Compendium |
| Proxied tool resolution (`Sanctum.Proxy`) | Sanctum | Emissary's external half |
| Where a storage unit's bytes live (`Arca.Storage.UnitLocator`) | Arca | Compendium's entry and Aqua path grammars |

Host installs each implementation at boot, and the declaring module fails closed when none is installed. **Why:** each port is a need a lower layer cannot meet without naming a higher one.

### 4.3 Events

Topics are declared once in `Cyfr.Bus`, a grantable topic carries discrete facts, and a subscriber that reconnects is admitted afresh. A reaction that must survive a crash starts from an Arca outbox record committed with its source; the bus, or the caller that committed it, only wakes its consumer, which receipts each record once. What waits on a person reaches their screens as a reference on one stream, never as the record (`Cyfr.Providers.Prompts`). *Not built yet:* a stream's declared replay.

### 4.4 Transactions across owners

A write two owners must commit together is one Arca transaction. The higher owner's part enters it as a named closure (`verify:` or `also:`), declared by the Arca function that takes it, which touches only its owner's rows, calls no network and publishes nothing. Arca owns the transaction and never names the owner. Broadcast follows the commit, by the caller, and a fenced write keeps its fence inside the same transaction.

### 4.5 Errors and words

Classified conditions are typed tuples and programmer errors raise. The gate's refusal is a `%Prima.Refusal{}`, whose class and one sentence are Prima's, and a guest sees only its `Prima.GuestError` projection.

### 4.6 Adding a capability

A new effect is a declared operation in its owner's provider, and a new record an actor-scoped Arca row.

## 5. Tenancy, authority and isolation

The person decides; Sanctum validates, records and checks; and the place that releases the data or performs the effect enforces what was admitted.

### 5.1 Tenancy

- The athanor is the one tenancy unit, one person's own, and every person admitted to a CYFR has one there.
- Tenant identity comes from the authenticated actor, never from a guest's argument, and ownership travels with rows, blobs, events and cache keys.
- Two widenings cross athanors: a share of a vault entry, which its audience uses only through their own consent and never sees the material of (`Sanctum.Shares`); and the record of memory use (`Opus.Memory`), where the platform administrator reads use by person, kind, program name and day, never a thread or content, and a person reads others' use as one sum.
- A platform administrator holds a capability over the instance, not a wider scope: of another athanor they read only that record, and remove an archived person's disk unread.
- A shared thread belongs to no athanor and holds no assistant or execution; every read and write checks the caller's seat (`Sanctum.SharedThreads`).
- Outsiders learn nothing of an athanor's private resources: for those, anyone but its person gets the answer a missing athanor gets. What a person published is public.
- Nothing lands in an athanor its person did not accept.
- A library a reagent embeds is resolved under its builder, in the builder's own athanor; a pin on any other athanor's library is refused as one that does not exist, and the builder service reaches no registry. A reagent that arrives already composed carries what its bytes prove at registration (each pinned library found nested by its digest and importing only WASI 0.2), not the library's manifest or where it came from (`Prima.Manifest.Embeds`).

### 5.2 Identity and standing

Identity and standing are established at the authentication boundary (`Sanctum.Caller`), and a long-lived context revalidates them before protected work. A session, a device certificate and a pending confirmation are bound to the key that signed for them, and the first two to their address, so removing the key ends each at every home that reads the removal (§9.1). A standing channel, an API key or a schedule, acts under its creator's standing.

### 5.3 One gate

The screen, the command line, the wire and the assistant share one operation declaration and one gate, on two planes: external callers and calls inside a running chain. Some requests are decided before, or instead of, the gate. Host rosters those entries (`Cyfr.Boundaries.admission_entries/0`). Sanctum itself decides a sign-in's answer (`Sanctum.SignIn`), outside that roster.

### 5.4 Consent

A consent binds to the exact action and resources its preview showed. Who may consent follows how the caller authenticated, never what it holds. Human approval unblocks an action already authorized and grants nothing more, and neither does what a turn is offered or a harness's access setting: the gate admits every call under the authority as it stands when the call is made. The one consent no person gives is provisioning's, for the shipped seed entries, revoked like any other (`Sanctum.Consent.Bootstrap`). A fresh confirmation is a held key's: the person's passkey at the account pages or their protected device after its unlock, signing at either address the home's request that names the stored record.

### 5.5 Credentials

A reagent's credential lives in one vault entry bound to its destination; CYFR attaches it to its request, sent once to the pinned address. Only a reagent whose consent discloses it holds it; a run that could read one at attach or was dispensed one since calls no reagent, itself included, and no tool (`Prima.Authority.credential_holder?/2`). A registry push token lives outside the vault (`Sanctum.RegistryCredentials`), as does a program's sign-in, in its kept folder, which no CYFR process reads but a snapshot's read and a restore's write.

### 5.6 Egress

Guest egress is a HostAPI operation: Opus decides it under the attempt's authority, never resolving a host that authority refuses, and pins the address and every redirect. The control plane's and link service's (`apps/codex/internal/link`) outbound calls are inventories, and an owner's call to an outside service goes through Sanctum's pinned transport.

### 5.7 Isolation of untrusted processes

Untrusted processes run apart from the control plane, with restricted privileges and bounded resources. A pooled uid is cleaned whole before reuse. A run holds at most one memory more than the libraries composed into its reagent, a count registration proves from the bytes and admission signs into its assignment, and one total bound across them, its node's; the runner refuses a reagent holding more memories than that, and never reads the count as an exact figure, since a reagent may hold fewer. Every role process, runner, build and program session runs in its own space: user, network, IPC, pid, mount and cgroup namespaces, ids mapped to themselves, no capability and a filter refusing every namespace and mount; a runner adds one allowing only its own calls. It sees its own processes alone, ending with its command, its own home and system files, and the image read-only. A runner's space has no route or resolver: its relay is its one way out. Any other has its own loopback and one route, made by the egress guard before the start, held to the island's rules and, for a start naming hosts, to addresses resolved then; the guard answers its names. No space reaches another; each session keeps its start's route. A space has no IPv6 egress. Only the guard's word withdraws a route and its connections; one it cannot withdraw in its bound ends the guard. The guard withdraws a lost keeper connection's routes; if it dies the keeper kills every routed space and ends. A host unable to give a space refuses the keeper's boot. The container's system paths are unmasked; AppArmor denies them again; without it only the keeper may write `/proc/sys`. A person's kept programs share one uid, no other person's, and `/work`, trusting one another; each session sees its kept folder alone, uncleaned between sessions. The assistant's browser runs without its engine's sandbox: a page breaking its renderer gets that process: its profile's sign-ins, route and the driver's protocol. A machine's Locus work shares one memory bound, the services outside it; there the kernel may end any work, even one under its own. Work's processor bounds may together exceed the machine's, so full work slows the control plane. Where KVM and memory allow, each person's sessions and disk run in their own VM, on its own kernel; the guard allows it their live sessions' reach alone. Only the keeper's finding at its start says whether a machine gives that VM; CYFR shows it; a machine silent on it is taken to give spaces. An archive keeps a person's disk; a platform administrator's confirmed act may remove it.

### 5.8 Separate meanings

Resource limits, platform ceilings, capacity ceilings, depth caps and invocation budgets are separate meanings, each with its own contract for zero and absence; a security bound is never made a capacity setting.

**Why.** Authority is checked where it can be: at the resource's owner, under the actor, at the point that releases the data.

## 6. Ownership, state and reliability

### 6.1 Members and the cell lease

Each control-plane member owns its slot through a database lease with a generation of its own; a peer joining invalidates no healthy member's slot, and host calls bind to the member that issued them. **A stale owner admits no work, dispenses no credential, emits no result and overwrites no successor's state**, which is verified live in the transaction that writes: a take-over or a release waits for a write that has verified its slot to commit, and the member's own renewal does not.

### 6.2 Boot and standing transitions

Only Sanctum reads security rows, and only Sanctum and Arca name the stores that hold them. The exception is the declared restore (§6.9), which Host's release task and composition root run through `Arca.SecurityTransitions`. A standing transition retires everything it ends in the same transaction.

### 6.3 Publication

A row or document the host owns publishes fenced: staged immutable, and committed only while the writer's live ownership and the revision it read both still hold, each writer verifying its live slot in its writing transaction. The resource revision, the member generation and the lease row's **fence**, a write token for the lease row alone and never a publication's identity, are three numbers kept apart.

### 6.4 Decision audit

The gate records a decision for every admission but the reads its catalog lists as unrecorded, for every refusal, and a completion after. The audit never decides: a lost audit write is counted and the result stands, and a missing completion is unknown, never success. Audit traffic never consumes the capacity that renewing ownership needs.

### 6.5 Attempts and outcomes

Each admitted guest's effects are fenced against its durable attempt generation. A crash past a step that is not replay-safe is uncertain, a possibly completed effect replays only under a contract proving it safe, a run's end settles its descendants, and every exit releases its attempt's holds and stops its dependents in order. A reagent's result completes its run; only CYFR's own errors fail one.

### 6.6 Revocation bounds

A standing or credential change reaches a new admission at once on the member that committed it and within the caller-cache lifetime elsewhere, and an open stream or page ends at its next revalidation.

### 6.7 Schema

One baseline migration is the schema, on both adapters alike, and a database runs only under the release whose schema fingerprint it records. *Not built yet:* a schema upgrade path.

### 6.8 Configuration and settings

Configuration is parsed explicitly, and an invalid security-relevant value is refused. An unreadable settings store refuses the boot. Beside the private address, the browser address and the link are deployment settings the listeners, exposure and proxy trust follow (`Cyfr.RuntimeConfig`): only the machine's own `cyfr` writes them, and the boot refuses a setting that contradicts it.

### 6.9 Backup, runtime and budgets

- Update, backup and restore are the machine's `cyfr` commands, and each stops this host's stack. An update is refused before anything stops when its schema fingerprint is not the running cell's, and goes on beside a peer already on its release. A backup, like a restore, refuses while another server holds a live slot.
- A restore is declared: the boot consumes its marker under the live lease before any admission path opens, and its one transition retires or suspends every authority the backup carried, so restored authority never re-enables itself, but for a program's own sign-in, which comes back live with its kept folder. *Not built yet:* an outside rollback floor against an undeclared restore.
- A storage reserve keeps headroom to take authority away (`Cyfr.StorageReserve`): below it the gate admits only reads, the operations declared `reduces_authority` and the confirmations they need, and the cell's renewal and shutdown never refuse.
- Startup and shutdown run in dependency order, and a latency budget is stated by the proof that measures it.

**Why.** Correctness rests on the lease verified where the write happens, never on a member's belief that it still owns.

## 7. The screen and tinctures

Prism is one screen in two layers: the canvas and the other tinctures, in frames, and CYFR's own code drawn over them, the system layer.

- **The system layer** is the one place the screen presents a consent, on Sanctum's preview, and draws every grant, confirmation, frame's request and reagent's question above every frame (`PrismWeb.SystemLayer`).
- **A frame performs nothing itself.** Prism creates every frame under the sandbox Compendium's tincture rules derive, and a frame reaches data only under a per-open credential Sanctum mints and revokes (`Sanctum.TinctureAuth`). What it asks for the person runs as the person, on the preview of exactly that call, once they approve.
- **A public tincture** runs under its own profile, never a viewer's session.
- **The layout** is the person's, stored by Arca, and changes only through the gate's `layout` operation, whoever arranges the screen.

**Why.** The screen is where consent is given, so what confirms, consents and asks for secrets is CYFR's own code, and the rest of the screen can fail without taking it along.

## 8. Homes, glasses and hubs

- A home is the one installation that decides for an athanor, and every athanor has exactly one. A cell is several members acting as that one home on one database (§6.1), and a node is the home of every athanor its store holds.
- The glass is the client: display, input and one key of its person's account that it never exports.
- A hub is the always-on home of shared threads, and a door is a home's own rule for whom it admits (`Sanctum.Door`).
- Home, glass, hub, cell, node and door are this document's words, and nothing a person reads uses them (`scripts/ci/vocabulary.sh`).
- Every wire between homes names its version; the link uses Tailscale's relays.
- *Not built yet:* replicas and their journal, home transfer, the hub as a model provider and as a standby, push delivery to a glass, notices and their read state across homes, and the governance floor over an export of a shared thread.

**Why.** A decision about an athanor is made in one place, so no node acts for a home because a lease looks expired or a clock says it is lost.

## 9. People

### 9.1 Identity

A person has one account: an identifier and a log of public keys that only the account's own keys extend, ordered by one directory outside every home (`Prima.Identity`), cyfr.run's by default or one an operator runs, with its name registry and account pages. Every key lives only on the person's devices and in their recovery codes, and no home holds a key of anyone's. A home admits accounts by identifier, where a name is optional, and holds its own membership, never written at the directory. It reads and verifies an account's log itself, fresh within a bound (`Sanctum.IdentityFreshness`). *Not built yet:* delegated work between homes, and the mail transport an emailed invitation needs.

### 9.2 Joining a home that is not your own

At sign-in the home mints a request bound to the browser that asked; a key of the account signs it, a passkey at the directory's account pages or a device over its channel; and the home verifies the answer against the account's log and asks its own rules (`Sanctum.SignIn`). The account page returns only to the address that asked and tells its server nothing, so the directory never learns where a person signs in.

### 9.3 Devices and fresh confirmation

Who a person is, which devices they connected and whether a change needs a fresh confirmation are separate facts; no client holds a rank. Everyday work, a grant and an approval need only the session. Which changes need a fresh confirmation is one table of Sanctum's (`Sanctum.Pairing`), and the deciding home decides each (§5.4). A home admits a device by its first hello over the device channel, verified against the account's log, and issues it a certificate no other home reads. One device key, bound to one account at one directory, is admitted at each home separately and, once removed there, stays out until readmitted; its shell refuses a home whose account directory is another.

### 9.4 Communication

People talk in a hub's shared threads (§8), each from their own athanor there; there is no messaging protocol beside it and no directory of strangers.

**Why.** The person outlives every device, key and home, so identity is a log their own keys extend, checked at each home that relies on it.

## 10. Grants

Consented work runs unattended under its grant; a person is asked only about what no grant covers, or what a reagent itself asks about inside its grant.

- A grant says what an entry may reach and use, never who may start it: a run stands on the grant of the person it acts as, whatever started it.
- A reagent's question, once answered, may stand as a permission, which is no grant: it adds no reach and satisfies no fresh confirmation.
- A standing grant never stands in for a fresh confirmation.

## 11. Memory

*Not built yet:* Memory, the assistant's account of what happened, what is known and what is worth repeating, captured from the outbox (§4.3), published fenced (§6.3) and stored by Arca. Its seams: capture is durable before it is fast, and an answer needs access to every athanor it draws on.

## 12. How the architecture is held

Edges between applications are Mix dependencies. Edges inside `arca`, `sanctum` and `cyfr` are Boundary declarations, which the compiler checks in the dev and prod builds; a test build compiles without it. What no compiler can express is a roster of `Cyfr.Boundaries`, each row with its reason, held by scans of the source and the compiled modules. Seam tests hold actor-first arguments, the markers and the security-read seam. Drift tests hold every derived view to its owner. One vector file per protocol two languages implement is read by a test on every side, and containment suites run the shipped image in each role.

A change to a principle, a layer edge, a port, a channel or an invariant two or more parts keep changes this document in the same change. A change to one part's behaviour changes that part's documentation and leaves this document alone.
