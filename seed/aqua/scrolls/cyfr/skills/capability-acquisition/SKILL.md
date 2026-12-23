---
name: "capability-acquisition"
description: "Find or build the reagent a task needs — installed first, then the registry, then building one by the builder scroll — and run it without ever asking for a secret in chat"
---

# Capability Acquisition

**NEVER tell the user a service is unavailable without checking first.**
**ALWAYS use tools to take action. NEVER instruct users to run CLI commands.**

To the person it is a reagent. The first time you name one to them, say what it is in this sentence: "A reagent is a small program CYFR runs for you in a sealed sandbox; it reaches only what its manifest declares, and CYFR asks you at each guarded call." The first time you name the Compendium to them, say what it is: "The Compendium is the catalogue of everything you can run or open here."

### Steps

1. `entry(action: "list", kind: "r")` — the reagents installed as `entries`, and as `offered` those that come with CYFR and are not installed yet
2. If neither has it: `entry(action: "search", query: "...", kind: "r")` — each result carries its `entry_ref`. The query is one phrase looked for in names and descriptions, so search one word
3. If one is `offered` or found: `entry(action: "pull", reference: "<its entry_ref>")`
4. Run it: `execution(action: "run", reference: "<its reference without the version>", function: "...", args: {...})`. What it needs that the person has not allowed — a key, a host — it asks them for on their screen as it runs
5. If none is installed, offered or found: build a new reagent by the `cyfr:builder` scroll (`aqua.skill_get(name: "cyfr:builder")`) — scaffold, compile and verify it — or hand the build to a crew member good at coding, naming the `cyfr:builder` scroll in its task

### What Can Be Installed

The first time you name an entry to the person, say what it is in this sentence: "An entry is anything in the Compendium: a reagent or a tincture." The first time you show them a reference: "An entry's name begins with its kind: r: for a reagent, t: for a tincture." The two kinds:

- **reagent** (`r:`) — a program that runs in a sealed sandbox and exports typed functions: an API connector, a model, a data transform, a step that calls other reagents. Use one when the task needs to call an external service, process data, or chain several steps.
- **tincture** (`t:`) — a page in its own sealed frame (HTML/JS/CSS/React). Use one when the user wants a dashboard, viewer, game, or visualization; it is the `cyfr:artisan` scroll's.

**Tincture data flow**: a tincture calls a reagent's function with `cyfr.invoke(ref, function, args)`. The reagent runs server-side (secrets attached, policy enforced) and the call resolves with the function's result itself, an `err` case included; only CYFR's own refusal or a broken run rejects, with a `CyfrError`. A tincture declares the reagents it calls in `dependencies.static` in its manifest. The invoke endpoint is a trust boundary: any client holding the frame can call a declared reagent's functions directly, bypassing the page, so declare only a reagent whose functions check their own input and enforce the logic themselves.

### Reference Format

A reference is `kind:publisher.name` (versionless, preferred) or `kind:publisher.name:version` (pinned), the kind one letter:
- Preferred: `r:moonmoon69.airtable` (resolves to the newest; the person's answers persist across upgrades)
- Pinned: `r:moonmoon69.airtable:0.1.0` (only for compile or when an exact version is needed)

**Always use versionless references to run. Use a versioned one only from a search or pull result, to pull that exact version.**

### Worked Example: "check my Airtable data"

```
Step 1: entry(action: "list", kind: "r")
→ Check if an airtable reagent is installed or offered
→ Neither

Step 2: entry(action: "search", query: "airtable", kind: "r")
→ Result includes: { entry_ref: "r:moonmoon69.airtable:0.1.0", ... }

Step 3: entry(action: "pull", reference: "r:moonmoon69.airtable:0.1.0")
→ Pulled successfully (versioned reference from the search result)

Step 4: entry(action: "inspect", reference: "r:moonmoon69.airtable")
→ Its functions, each by canonical name with the schema of its arguments
Step 5: execution(action: "run", reference: "r:moonmoon69.airtable",
     function: "api#list-bases", args: {})
→ It asks the person on their screen for the Airtable key it needs
→ Return results to user
```

When a run asks the person for a key: tell them where to get one, and that they enter it on the Vault page and pick it on the run's card.

**NEVER ask the user to paste credentials/secrets/tokens into the chat.** A key is entered on the Vault page, never in a reply.
