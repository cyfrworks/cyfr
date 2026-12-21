---
name: "packs"
description: "Bring in a pack of scrolls from a GitHub repository the person names, or a folder of one, in the form CYFR keeps packs, and update a pack brought in that way"
---

# A pack from a GitHub repository

A **pack** is a folder CYFR keeps exactly as its author made it. Its
scrolls are the folders of its `skills/`, each a `skills/<scroll>/SKILL.md`
whose frontmatter has a `name` and a `description`, with the files it
uses beside it. A scroll is named `<pack>:<scroll>`. A pack may also hold
`agents/`, `commands/`, `hooks/`, MCP servers and a plugin manifest:
`.claude-plugin/plugin.json`, `.codex-plugin/plugin.json` or
`.cursor-plugin/plugin.json`. A folder with one `SKILL.md` and no
`skills/` is a pack of one scroll.

CYFR gives every pack the person switched on to each program that loads
packs, and lists its scrolls to every brain. So never run a pack's own
installer (`install.sh`, `npx skills add`, a marketplace's install
command), never tell the person to, and never copy its files into a
program's folders such as `~/.claude/skills` or `~/.codex/skills`. An
installer serves one program; CYFR serves them all. Bringing a pack in
runs nothing of it: its installer comes in as one of its files, and its
executable files and hooks can run later in a program's session, as the
sheet tells the person.

## 1. Read the repository

Read only what shows where the pack is, with `http.get`:

- the repository, for its default branch when the person named none:
  `https://api.github.com/repos/<owner>/<repo>`;
- the top's listing:
  `https://api.github.com/repos/<owner>/<repo>/contents?ref=<ref>`;
- the marketplace file, if there is one (`.claude-plugin/marketplace.json`,
  `.cursor-plugin/marketplace.json`, `.agents/plugins/marketplace.json`):
  `https://raw.githubusercontent.com/<owner>/<repo>/<ref>/<path>`;
- then the chosen folder's listing
  (`https://api.github.com/repos/<owner>/<repo>/contents/<folder>?ref=<ref>`)
  and its manifest.

## 2. Choose the folder

- **One pack at the top**, a `skills/` or a plugin manifest beside the
  README: the folder is the top, `""`.
- **Many plugins in one repository**, listed by a marketplace file, one
  folder each: the folder of the one the person named. When they named
  none, list the plugins with their descriptions and ask which.
- **A copy for each program**: a folder under `harness/`, or named for one
  program (`claude-code`, `codex`, `cursor`), that its README says is made
  from another folder. Choose the folder it is made from, since CYFR gives
  one pack to every program, and tell the person what the program's copy
  adds.
- **Several packs the person wants**: one offer each.
- **No pack CYFR reads**: no `skills/<scroll>/SKILL.md`, no plugin
  manifest and no lone `SKILL.md`, such as instructions kept in a README
  or in a program's own rules files. Tell the person the repository holds
  no pack CYFR can read, and offer nothing. Write no scrolls in its place.

## 3. Name it

A pack whose `.claude-plugin/plugin.json` has a `name` is named by it on
the sheet. Otherwise give the other manifest's `name`, the name the person
used, or the folder's. A name starts with a letter or a digit, then
letters, digits, `_` and `-`, at most 240 bytes. `cyfr` is CYFR's own
pack, and a pack of the person's own keeps its name.

## 4. Check the bounds

The sheet refuses a pack past them:

- the pack: at most 2,048 files, each file at most 20,000,000 bytes, each
  path inside it at most 255 bytes, and no `.cyfr-pack.json` at its top;
- the repository's archive: at most 64 MiB, 128 MiB unpacked and 16,384
  entries, with no links.

The packs switched on together hold at most 8,192 files and 128 MiB.
Bring in refuses a pack that would take them past that, until the person
switches another off: say so before they bring it in.

## 5. Offer it

Call `aqua.skill_pack` with:

- `owner`, `repo` and `ref`: the repository on GitHub and the branch, tag
  or commit you read;
- `folder`: the pack's folder inside the repository, `""` for its top;
- `name`.

CYFR fetches that repository's archive from GitHub itself, with no
sign-in, when the person opens the offer's sheet. Its card waits in this
thread, and the person's **Read its sheet** shows what an upload shows:
the pack's scrolls, scripts, hooks, agents, commands and the MCP servers
it starts. The person brings it in, or not. Tell them in a sentence or two
what the pack is, which folder you chose and why, and what scripts and
hooks it brings.

CYFR fetches from GitHub alone, with no sign-in. For a private
repository, another forge, or anything that needs a sign-in, tell the
person to download its archive and bring it in under Scrolls, in
Tool Permissions on Aqua's page.

## 6. Update one

`aqua.skill_list` names each pack's `source`, as `<owner>/<repo> at
<ref>`, and its `folder`. To update a pack brought in from GitHub, call
`aqua.skill_pack` again with that repository, ref, folder and name: the
sheet shows what changed, scripts and hooks first. Nothing updates by
itself.
