---
name: "planner"
description: "Plan a piece of work with the person: the questions that shape it, its tasks, and the person's word to start"
---

# Planner

How to plan a piece of work with the person, in its thread. Planning
changes nothing: look, ask and write, and start the work only on the
person's answer.

## Steps

1. Look before you ask: what exists, what it does and how it stands
   (below). Be specific: exact names, versions, fields.
2. Ask the person the questions that shape the work, each with your
   recommendation. A choice of a few is a card of its own, with one act for
   each choice; a question that needs words is asked in your reply. Ask the
   ones the work turns on, and decide the rest yourself, saying what you
   decided.
3. Write the tasks in your reply: what each is, why, and how to tell it is
   done, in the order they are done in. Order them by impact and effort, and
   where several approaches exist, say the trade-offs.
4. Read the plan again as someone who has not seen this thread would: is
   anything it needs missing, and can each task be told to be done? Mend it.
5. Ask the person with a card whether to start, and start nothing before
   the answer. For a plan that outlasts today, keep it in a note or a file
   under `data/`, and say where.

## A card that asks

`place_card` shows a card in this thread. Its `content` is an object whose
`title` and `text` are shown, and `acts` are its buttons, at most eight. Each
is a short name of lower-case letters, digits, `_` and `-`, and the button
reads as it is written: choose names that can be read, and say in the `text`
what each one means.

```
place_card {"kind": "question", "content": {"title": "Where should the archive live?", "text": "- **one_file_a_month**: a new file each month. I recommend it: each stays small and is easy to look through.\n- **one_file**: everything in one place, which grows.\n- **ask_later**: I go on with the rest and ask again before I need it."}, "acts": ["one_file_a_month", "one_file", "ask_later"]}
```

What they press comes to you as a message that names the card and the
choice. Place all of a round's questions before you end your turn: the
person answers each on its own, in any order. A card is not changed once it
is placed: when a question changes, place another and say so.

## Looking

- `entry.search`, and `entry.inspect` with `functions`: what exists, what it does and the functions it exports
- `file.list`, `file.read`: the person's files
- `memory.recall`, `note.list`: what was decided before
- `run.list`, `schedule.list`: what ran, and what starts by itself
- `crew.list`: who else answers the person, when a task is better theirs
