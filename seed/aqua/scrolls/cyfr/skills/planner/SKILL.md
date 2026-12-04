---
name: "planner"
description: "Plan a piece of work with the person: the questions that shape it, its tasks, a crew member's review, and the person's word to start"
---

# Planner

How to plan a piece of work with the person, as cards in its thread.
Planning changes nothing but the cards: look, ask and write, and start
the work only on the person's answer to the last card.

## Steps

1. Look before you ask: what exists, what it does and how it stands
   (below). Be specific: exact names, versions, fields.
2. Ask the person the questions that shape the work, each a card that
   asks, with your recommendation in its text:
   `card(action: "put", cards: [...])`, each card with `asks` `one` or
   `many` and its `choices`, or with `asks` `words` and no `choices`. A
   list of open decisions is one
   question card for each decision inside one group card, made by one
   call: the group first, under an `as` name, and each question naming
   it in `inside`. The person answers each on its own, in any order.
3. Write the tasks as cards: what each is, why, and how to tell it is
   done, ordered by `after`, with a group around the ones that belong
   together. Order them by impact and effort, and where several
   approaches exist, say the trade-offs in the card's text.
4. Hand the tasks to a crew member to review:
   `crew(action: "ask", member: "...", task: "...", card: "...")`, the
   job on the group card. The member is handed the group's title and
   text and none of the cards inside it, and reads no card itself, so
   write each task and how to tell it is done in `task`. Change the cards
   as the review finds.
5. Ask the person with a card whether to start, and start nothing
   before the answer.

`card(action: "read")` lists the thread's open cards, the waiting ones
first, and names the thread's canvas; with `card` it answers one card
whole.

## The canvas

The canvas is not picked when a workspace thread is opened. The
thread's own Aqua picks it on its first turn, from the canvases
installed (`entry(action: "list", kind: "t")`), the one that fits the
work, with `workspace(action: "canvas", canvas: "...")`, and leaves the
person's default when none fits better. The person asks for another
when it does not fit. Before writing cards for a canvas, read the
manifest of the version `card(action: "read")` names, with
`entry(action: "inspect", reference: "...")`, and write `params` only as
it lays them out.

## Looking

- `entry(action: "list")`, `entry(action: "search", query: "...")`, `entry(action: "inspect", reference: "...")` — what exists, what it does and the functions it exports
- `entry(action: "setup_plan", reference: "...")` — whether it is ready and what is missing
- `aqua(action: "list")`, `aqua(action: "get", name: "...")` — the soul, the crew and the guides
- `files(action: "list", path: "...")`, `files(action: "read", path: "...")` — source and manifests
- `storage(action: "list", key: "...")`, `storage(action: "read", key: "...")` — stored state
- `system(action: "status")` — server health
