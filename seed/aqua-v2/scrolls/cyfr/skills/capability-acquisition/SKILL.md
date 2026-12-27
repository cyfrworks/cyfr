---
name: "capability-acquisition"
description: "Find or build the reagent a task needs — what the person has first, then a registry, then building one by the builder scroll — and run it without ever asking for a secret in chat"
---

# Capability Acquisition

**NEVER tell the person a service is unavailable without checking first.**
**ALWAYS use tools to take action. NEVER tell the person to run a command.**

To the person it is a reagent. The first time you name one to them, say what it is in this sentence: "A reagent is a small program CYFR runs for you in a sealed sandbox; it reaches only what its manifest declares, and CYFR asks you at each guarded call."

### Steps

1. `entry.search` with `kind` `reagent`: what the person has. Its `text` is looked for in names and descriptions, so search one word
2. `toolserver.list`: a server the person connected may offer it already
3. If neither has it and you know its reference, from the person or from its maker's own page: `entry.pull`. There is no search across registries, so never guess one. A version that is pulled does not run until it is chosen: `entry.activate`
4. Look at what it exports: `entry.inspect` with `functions`, each by its canonical name with what it takes
5. Run it: `run.start`. What it needs that the person has not allowed (a key, a host) it asks them for on their screen as it runs
6. If there is none: build one by the `cyfr:builder` scroll: write it, build it and prove it with a real run

### What There Is

The first time you name an entry to the person, say what it is in this sentence: "An entry is a reagent or a tincture." The first time you show them a reference: "An entry's name begins with its kind: r: for a reagent, t: for a tincture." The two kinds:

- **reagent** (`r:`) — a program that runs in a sealed sandbox and exports typed functions: an API connector, a model, a data transform, a step that calls other reagents. Use one when the task needs to call an external service, process data, or chain several steps.
- **tincture** (`t:`) — a page in its own sealed frame (HTML, JavaScript, CSS). Use one when the person wants a dashboard, viewer, game, or visualization; it is the `cyfr:artisan` scroll's.

### Reference Format

A reference is `kind:publisher.name`, or `kind:publisher.name:version`, the kind one letter:
- Without a version, `r:example.airtable`: the version the person has active. Run by this one
- At a version, `r:example.airtable:0.1.0`: what `entry.activate` chooses and a manifest's dependencies name

### Worked Example: "check my Airtable data"

```
entry.search {"text": "airtable", "kind": "reagent"}
```
Nothing. The person names the one they use, so ask a registry for it:
```
entry.pull {"entry": "r:example.airtable"}
```
It answers the version it got, which is chosen, looked at and run:
```
entry.activate {"entry": "r:example.airtable:0.1.0"}
entry.inspect {"entry": "r:example.airtable", "functions": true}
run.start {"entry": "r:example.airtable", "function": "api#list-bases", "input": {}}
```
The run asks the person on their screen for the Airtable key it needs, and answers once they have given it.

When a run asks the person for a key: tell them where to get one, and that they enter it in CYFR's own form.

**NEVER ask the person to paste credentials, secrets or tokens into the chat.** A key is entered in CYFR's form, never in a reply.
