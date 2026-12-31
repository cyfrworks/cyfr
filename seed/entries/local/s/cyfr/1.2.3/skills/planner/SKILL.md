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
   recommendation. Each is a tile of its own, and all of a round go in one
   call. Ask the ones the work turns on, and decide the rest yourself, saying
   what you decided.
3. Put the tasks as tiles inside one group: in each `text` what it is, why,
   and how to tell it is done, and in `after` the tasks it waits for. Order
   them by impact and effort, and where several approaches exist, say the
   trade-offs in your reply.
4. Read the plan again as someone who has not seen this thread would: is
   anything it needs missing, and can each task be told to be done? Mend it.
5. Ask the person with a tile whether to start, and start nothing before
   the answer. As the work goes on, mark each task `done` once it is, and
   `dropped` when it is not to be.

## Tiles that ask

A question is a tile whose `asks` says how it is answered: `one` or `many`
of its `choices`, at most eight, or `words`. The person may add words to
what they pick. Say in the `text` which you recommend and why. A
tile's text is shown as it is written: plain sentences, no Markdown, and a
link as its bare address.

```
put_tiles {"tiles": [{"tile_kind": "question", "title": "Where should the archive live?", "text": "I recommend a new file each month: each stays small and is easy to look through. One file grows for good.", "asks": "one", "choices": ["A new file each month", "One file", "Ask me later"]}, {"tile_kind": "question", "title": "What should it be called?", "asks": "words"}]}
```

What they answer comes to you as one message, which names each tile by its
key. Put all of a round's questions before you end your turn: the person
answers them in any order. A question that is worded anew loses the answer
it had.

## The plan

A tile is inside another by its id, or by the `as` that the same call gives
the other. The group shows how many of the tasks in it are done.

```
put_tiles {"tiles": [{"as": "archive", "tile_kind": "group", "title": "Archive the reports"}, {"as": "gather", "tile_kind": "task", "title": "Gather last year's reports", "text": "All twelve are in data/reports/.", "inside": "archive"}, {"tile_kind": "task", "title": "Write one file a month", "inside": "archive", "after": ["gather"]}]}
```

To change a tile, name its `tile` and the `revision` you know of it as the
`base`; `tile.list` reads both, and which tiles are open:

```
tile.list {}
```

One it lists as `cut` is longer than you are shown: do not set its `text`
from what you read there.

```
put_tiles {"tiles": [{"tile": "til_01a09fee-045b-770b-b745-a62792bb8798", "base": 1, "mark": "done"}]}
```

## Looking

- `entry.search`, and `entry.inspect` with `functions`: what exists, what it does and the functions it exports
- `file.list`, `file.read`: the person's files
- `tile.list`: the tiles of this thread; with `closed`, those that are done or dropped
- `memory.recall`, `note.list`: what was decided before
- `run.list`, `schedule.list`: what ran, and what starts by itself
- `crew.list`: who else answers the person, when a task is better theirs
