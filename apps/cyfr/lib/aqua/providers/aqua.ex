# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Providers.Aqua do
  @moduledoc """
  The `aqua` tool's provider — the soul and its crew, the scrolls, and the
  documentation guides. A read of a projection the tree has moved past
  answers unavailable, "Agent index" (`Aqua.Files.Index`'s barrier).

  The soul and its crew are the athanor's own: one frontmatter-markdown
  file each — `aqua/aqua.md` and `aqua/crew/<name>.md`, the soul's
  carrying its prompt and a crew member's its frontmatter alone
  (`Aqua.Files.Agent` is the format, `Aqua.Files.Path` the
  layout) — served through the seed overlay: shipped files read through
  until edited, edited ones shadow only themselves, and deleting an
  edited copy reverts it to shipped. Scrolls are Agent Skills kept in
  packs under `aqua/scrolls/<pack>/` (`Aqua.Files.Packs`), each named
  `<pack>:<scroll>`.
  """

  @behaviour Prima.Provider

  require Logger

  alias Aqua.Files.Agent, as: AquaAgent
  alias Aqua.Files.Path, as: AquaPath
  alias Sanctum.Context

  # What a share offer's answer tells the turn: the offer waits for its
  # person.
  @share_offered "This waits in the thread: the person's Open the sheet shows the share, " <>
                   "and their confirm makes it."

  # An offered pack's repository: its owner's and its name's characters,
  # and a ref's, which adds `/`, at most `@ref_bytes` bytes.
  @repo_part ~r/\A[A-Za-z0-9._-]+\z/
  @ref_format ~r/\A[A-Za-z0-9._\/-]+\z/
  @ref_bytes 255

  # One argument of two actions, so one description: the version its
  # writer read, which the owner compares with what it holds.
  @expected_digest "The content_digest the read answered for what is being changed: get's for " <>
                     "the soul's prompt (update, required with content), skill_get's for the " <>
                     "scroll (skill_update, required). The change is refused as a conflict when " <>
                     "it has changed since, so one edit never writes over another."

  # Agent and skill names become path segments — refused at this boundary
  # with a typed error, where the adapter would raise. The grammar itself
  # is the path's: `Aqua.Files.Path.valid_name?/1`.

  @impl true
  def service, do: "aqua"

  @impl true
  def tools, do: [definition()]

  @impl true
  def handle("aqua", ctx, args), do: ctx |> handle(args) |> unavailable()

  # A projection the tree has moved past, answered by a read the tool
  # reached without saying so itself: unavailable, in the surface's words.
  defp unavailable({:error, :projection_unavailable}), do: {:error, {:unavailable, "Agent index"}}
  defp unavailable(answer), do: answer

  @doc false
  # The tool's wire definition — schema and access annotations beside the
  # handler they gate.
  def definition do
    alias Prima.{Arg, Operation}
    # The soul and the crew are the athanor's own. Reading them is
    # open to any authenticated caller, a running chain included —
    # a turn resolves its agent through `get`, so the reads
    # carry no consent class and stay reachable from every surface
    # that can start one. Editing them — the crew, the prompts,
    # the `tools` a chain may call and each member's options, its access
    # among them — is a member's act from outside, never something a
    # chain can do to itself.
    # Every write is `consent: :interactive`: a person's own session
    # changes the soul, the crew and the scrolls, never a standing
    # credential — an API key, a `*` key included, is refused at the
    # registry's dispatch gate and does not see these actions in
    # `tools/list`.
    #
    # A scroll is a procedure the athanor learns. A chain's create, update
    # and file beside a scroll write as the Scrolls page writes, at once.
    # In-chain the interactive class keeps its surface half, so the write
    # needs a `:session`-rooted chain: a schedule- or key-started turn
    # writes nothing. Deleting stays a member's act alone.
    # Reset restores shipped units — one agent by name, else every
    # edited copy. With all=true it also deletes the crew members the
    # athanor made. It never touches a pack of scrolls.
    Operation.tool(
      [
        Operation.new(
          "aqua",
          "list",
          "List Aqua, its crew and its guides",
          [
            Arg.new("detail", :boolean,
              description:
                "For list: include each agent's full fields (model, brain_ref, program, options, avoid, tools, disabled, and the soul's prompt as content) — one call instead of a get per agent"
            ),
            Arg.new("include_disabled", :boolean,
              description:
                "For list: include crew members set aside with disabled: true, which the roster otherwise leaves out"
            )
          ],
          kind: :read,
          planes: [:external, :in_chain],
          answers: [
            answer(
              "roster",
              [
                field("guides", {:array, Arg.new(nil, {:record, listed_fields()})},
                  min: 3,
                  description: "The soul first, then the crew, then the documentation guides"
                ),
                field("count", :integer, min: 3),
                field(
                  "refused",
                  {:array,
                   Arg.new(nil, {:record, [field("name", :string), field("reason", :string)]})},
                  description:
                    "Each crew member left out for instructions below its frontmatter, with the sentence that says what to change"
                )
              ],
              "The soul, the crew and the guides"
            )
          ]
        ),
        Operation.new(
          "aqua",
          "get",
          "Read Aqua, a crew member or a guide",
          [
            Arg.new("name", :string,
              required: true,
              description:
                "Soul ('aqua'), crew member or guide (for get/update/delete/reset), a scroll by its pack and its name, like 'mine:research' (for the other skill_* actions), or a pack's own name, like 'review' (for skill_pack)"
            )
          ],
          kind: :read,
          planes: [:external, :in_chain],
          answers: [
            answer(
              "guide",
              [
                field("name", :string),
                format_field(["markdown"]),
                field("content", :string, description: "The guide in markdown"),
                type_field("doc")
              ],
              "A documentation guide, named by its name"
            ),
            answer(
              AquaAgent.crew_type(),
              crew_fields(AquaAgent.crew_type()),
              "A crew member, which has no prompt"
            ),
            answer(
              AquaAgent.soul_type(),
              crew_fields(AquaAgent.soul_type()) ++
                [
                  field("content", :string, description: "The soul's prompt in markdown"),
                  digest_field("The version of the prompt read, which a change names back"),
                  field("tools_mode", :string, description: "automatic or manual"),
                  field("member", :string,
                    nullable: true,
                    description: "The crew member Aqua runs on, null when it names none"
                  ),
                  Arg.new("member_refusal", :string,
                    description:
                      "While that member does not supply Aqua's brain, the sentence a turn is refused with"
                  )
                ],
              "The soul, named 'aqua', with its prompt"
            )
          ]
        ),
        Operation.new(
          "aqua",
          "create",
          "Add a crew member",
          [
            Arg.new("name", :string,
              required: true,
              description:
                "Soul ('aqua'), crew member or guide (for get/update/delete/reset), a scroll by its pack and its name, like 'mine:research' (for the other skill_* actions), or a pack's own name, like 'review' (for skill_pack)"
            ),
            Arg.new("title", :string,
              description: "Human-readable title (for create/update actions)"
            ),
            Arg.new("description", :string,
              description:
                "What a crew member is good at, which the soul reads when it hands a job (create/update), or the one line a scroll's index shows (skill_create/skill_update)"
            ),
            Arg.new("brain_ref", :string,
              description:
                "The reagent this agent's brain runs on, at its name, like r:local.openrouter (for create/update actions)"
            ),
            Arg.new("program", :string,
              description:
                "The name of the program on the Programs page this agent's brain runs in, a program whose talk is brain, in place of brain_ref; a name the athanor has no program of yet is kept, and the agent's card offers to install it (for create/update actions)"
            ),
            Arg.new("model", :string,
              description: "Model identifier (for create/update actions)"
            ),
            Arg.new("avoid", :string,
              description:
                "What the soul should never hand a crew member (create/update; crew members only)"
            ),
            Arg.new("options", {:map, Arg.new(nil, :json)},
              description:
                "The options this agent's brain is asked with on every request — names and values its describe declares (create/update)"
            )
          ],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          permission: :entry_manage,
          answers: [
            answer(
              "created",
              [
                field("created", :string, description: "The crew member's name"),
                field("type", :string, enum: [AquaAgent.crew_type()])
              ],
              "The crew member made"
            )
          ]
        ),
        Operation.new(
          "aqua",
          "update",
          "Change Aqua or a crew member",
          [
            Arg.new("name", :string,
              required: true,
              description:
                "Soul ('aqua'), crew member or guide (for get/update/delete/reset), a scroll by its pack and its name, like 'mine:research' (for the other skill_* actions), or a pack's own name, like 'review' (for skill_pack)"
            ),
            Arg.new("title", :string,
              nullable: true,
              description: "Human-readable title (for create/update actions)"
            ),
            Arg.new("description", :string,
              nullable: true,
              description:
                "What a crew member is good at, which the soul reads when it hands a job (create/update), or the one line a scroll's index shows (skill_create/skill_update)"
            ),
            Arg.new("brain_ref", :string,
              nullable: true,
              description:
                "The reagent this agent's brain runs on, at its name, like r:local.openrouter (for create/update actions)"
            ),
            Arg.new("program", :string,
              nullable: true,
              description:
                "The name of the program on the Programs page this agent's brain runs in, a program whose talk is brain, in place of brain_ref; a name the athanor has no program of yet is kept, and the agent's card offers to install it (for create/update actions)"
            ),
            Arg.new("model", :string,
              nullable: true,
              description: "Model identifier (for create/update actions)"
            ),
            Arg.new("avatar", {:map, Arg.new(nil, :string)},
              nullable: true,
              description:
                "update only, a crew member: what it wears where it is shown. A slot and its part, like 'hat' and 'mine:crown'; 'hat.main' and 'hat.accent' for that part's colours as '#rrggbb'; 'palette' for the character's own colours; 'arcane' for the one light of everything lit on it, as '#rrggbb'; 'set' for another set. null wears what its name picks"
            ),
            Arg.new("avoid", :string,
              nullable: true,
              description:
                "What the soul should never hand a crew member (create/update; crew members only)"
            ),
            Arg.new("options", {:map, Arg.new(nil, :json)},
              nullable: true,
              description:
                "The options this agent's brain is asked with on every request — names and values its describe declares; for a program brain, 'effort' and 'access', each one of the values its program lists (create/update)"
            ),
            Arg.new("options_patch", {:map, Arg.new(nil, :json, nullable: true)},
              description:
                "update only: the brain options to change, applied to the options as they are when the write lands — a value sets an option, null takes it off; options not named are kept, so two edits of different options at once keep both. Not with options."
            ),
            Arg.new("tools", {:array, Arg.new(nil, :string)},
              nullable: true,
              description:
                "The soul's tools, which every crew member is offered too (a crew member has none of its own): each one action, 'tool.action', 'native_search' (the provider's own search) or an outside server's 'server:tool', with no wildcard: every action of a tool is listed by name. A tool missing from the list is not callable at all; null offers nothing."
            ),
            Arg.new("tools_add", {:array, Arg.new(nil, :string)},
              description:
                "update only: tools to add to the soul's list as it is when the write lands, so two edits of different tools at once keep both. Not with tools."
            ),
            Arg.new("tools_remove", {:array, Arg.new(nil, :string)},
              description:
                "update only: tools to take off the soul's list as it is when the write lands. Not with tools."
            ),
            Arg.new("tools_mode", :string,
              nullable: true,
              enum: ~w(automatic manual),
              description: "update only, the soul: 'manual' asks before each tool call"
            ),
            Arg.new("content", :string,
              bulk: true,
              description:
                "The soul's prompt in markdown (update; a crew member has none: how it does a kind of job is a scroll), the scroll's body (skill_create/skill_update), or the file's text (skill_file)"
            ),
            Arg.new("disabled", :boolean,
              nullable: true,
              description:
                "Take a crew member out of the crew without deleting its file (for update; shipped members cannot be deleted — disable them instead)"
            ),
            Arg.new("member", :string,
              nullable: true,
              description:
                "update only, the soul ('aqua'): the crew member Aqua runs on, whose brain, model and options it takes; null names none. The soul has no brain of its own."
            ),
            Arg.new("expected_digest", :string, description: @expected_digest)
          ],
          kind: :write,
          planes: [:external],
          consent: :interactive,
          permission: :entry_manage,
          answers: [
            answer(
              "updated",
              [field("updated", :string, description: "The name of the agent changed")],
              "The agent changed"
            )
          ]
        ),
        Operation.new(
          "aqua",
          "delete",
          "Remove a crew member",
          [
            Arg.new("name", :string,
              required: true,
              description:
                "Soul ('aqua'), crew member or guide (for get/update/delete/reset), a scroll by its pack and its name, like 'mine:research' (for the other skill_* actions), or a pack's own name, like 'review' (for skill_pack)"
            )
          ],
          kind: :destructive,
          planes: [:external],
          consent: :interactive,
          permission: :entry_manage,
          destroys: "name",
          words: %{
            title: "Delete the crew member",
            sentence: "It cannot be brought back.",
            labels: [{"deleted", "Deleted"}]
          },
          answers: [
            answer(
              "deleted",
              [field("deleted", :string, description: "The crew member's name")],
              "The crew member removed"
            )
          ]
        ),
        Operation.new(
          "aqua",
          "reset",
          "Restore Aqua's shipped files",
          [
            Arg.new("name", :string,
              description:
                "Soul ('aqua'), crew member or guide (for get/update/delete/reset), a scroll by its pack and its name, like 'mine:research' (for the other skill_* actions), or a pack's own name, like 'review' (for skill_pack)"
            ),
            Arg.new("all", :boolean,
              description:
                "false restores every edited copy of a shipped file and keeps the crew members the athanor made; true also DELETES them, so the soul, the rules file and the crew become exactly the shipped set. Exactly one of name or all. Reset never touches a pack of scrolls"
            ),
            Arg.new("shown", :string,
              required: true,
              description:
                "What the person was shown, the fingerprint the reset's describe answers: anything edited, added or removed since refuses the reset with nothing taken"
            )
          ],
          kind: :destructive,
          planes: [:external],
          consent: :interactive,
          permission: :entry_manage,
          describe: {__MODULE__, :described_reset},
          words: %{
            title: "Restore what ships",
            sentence: "Your changes are lost.",
            labels: [
              {"consequences", "What goes"},
              {"keeps", "Kept"},
              {"reverted", "Restored or deleted"},
              {"kept", "Kept"}
            ]
          },
          answers: [
            answer("restored", reset_fields(), "One agent's file restored, given name"),
            answer(
              "reset",
              reset_fields() ++
                [
                  field("files", {:array, Arg.new(nil, :string)},
                    min: 1,
                    description: "Every file that ships, by its path"
                  )
                ],
              "Every edited copy restored, given all"
            )
          ]
        ),
        Operation.new("aqua", "status", "Where each of Aqua's files came from", [],
          kind: :read,
          planes: [:external, :in_chain],
          answers: [
            answer(
              "status",
              [
                field(
                  "files",
                  {:array,
                   Arg.new(
                     nil,
                     {:record,
                      [
                        field("path", :string),
                        field("state", :string,
                          description:
                            "bundled as shipped, bundled_modified a shipped file the athanor changed, user one the athanor made"
                        )
                      ]}
                   )}
                ),
                field("count", :integer)
              ],
              "Each file of Aqua's tree and where it comes from"
            )
          ]
        ),
        Operation.new("aqua", "skill_list", "List scrolls", [],
          kind: :read,
          planes: [:external, :in_chain],
          recovery: :replay_safe,
          answers: [
            answer(
              "index",
              [
                field(
                  "skills",
                  {:array,
                   Arg.new(
                     nil,
                     {:record,
                      [
                        field("name", :string, description: "Its pack and its name"),
                        field("title", :string),
                        field("description", :string),
                        field("carried", :boolean),
                        kept_field()
                      ]}
                   )},
                  description: "The scrolls of the packs switched on"
                ),
                field("count", :integer),
                field(
                  "packs",
                  {:array,
                   Arg.new(
                     nil,
                     {:record,
                      [
                        field("name", :string),
                        field("origin", :string, nullable: true),
                        field("source", :string, nullable: true),
                        field("folder", :string, nullable: true),
                        field("version", :string, nullable: true),
                        field("on", :boolean)
                      ]}
                   )},
                  description: "Every pack the athanor holds"
                ),
                Arg.new("hint", :string, description: "Present when no scroll is listed")
              ],
              "The scrolls and the packs"
            )
          ]
        ),
        Operation.new(
          "aqua",
          "skill_get",
          "Read a scroll",
          [
            Arg.new("name", :string,
              required: true,
              description:
                "Soul ('aqua'), crew member or guide (for get/update/delete/reset), a scroll by its pack and its name, like 'mine:research' (for the other skill_* actions), or a pack's own name, like 'review' (for skill_pack)"
            ),
            Arg.new("path", :string,
              description:
                "One file of the scroll's pack by its path inside the pack, like 'skills/research/scripts/fetch.sh': skill_get reads it as outside material; skill_file writes it, under the scroll's folder"
            )
          ],
          kind: :read,
          planes: [:external, :in_chain],
          recovery: :replay_safe,
          answers: [
            answer(
              "scroll",
              [
                field("name", :string, description: "Its pack and its name"),
                field("title", :string),
                field("description", :string),
                scroll_format_field("markdown"),
                field("content", :string, description: "The scroll's body"),
                field("resources", {:array, Arg.new(nil, :string)},
                  description:
                    "The files beside its SKILL.md, by their paths inside the scroll's folder (notes.md); a file is read by its path in the pack, skills/<folder>/<file>"
                ),
                kept_field(),
                digest_field("The version of the scroll read, which a change names back")
              ],
              "The scroll, given no path"
            ),
            answer(
              "text",
              file_fields("text") ++
                [
                  field("content", :string, description: "The file's text"),
                  Arg.new("note", :string,
                    description: "Present when the text is cut at a scroll's bound"
                  )
                ],
              "One text file of the pack, given path"
            ),
            answer(
              "binary",
              file_fields("binary") ++
                [
                  field("type", :string, description: "Its media type"),
                  field("note", :string)
                ],
              "One binary file of the pack, given path: its type and size, not its bytes"
            )
          ]
        ),
        Operation.new(
          "aqua",
          "skill_create",
          "Write a new scroll",
          [
            Arg.new("name", :string,
              required: true,
              description:
                "Soul ('aqua'), crew member or guide (for get/update/delete/reset), a scroll by its pack and its name, like 'mine:research' (for the other skill_* actions), or a pack's own name, like 'review' (for skill_pack)"
            ),
            Arg.new("description", :string,
              required: true,
              description:
                "What a crew member is good at, which the soul reads when it hands a job (create/update), or the one line a scroll's index shows (skill_create/skill_update)"
            ),
            Arg.new("content", :string,
              required: true,
              bulk: true,
              description:
                "The soul's prompt in markdown (update; a crew member has none: how it does a kind of job is a scroll), the scroll's body (skill_create/skill_update), or the file's text (skill_file)"
            ),
            Arg.new("new_pack", :boolean,
              description:
                "skill_create from a person's New pack: the scroll is its pack's first, and the write is refused when a pack of that name is already here (default false writes into the pack, making it when there is none)"
            )
          ],
          kind: :write,
          planes: [:external, :in_chain],
          consent: :interactive,
          permission: :entry_manage,
          answers: [
            answer(
              "created",
              [
                field("created", :string, description: "The scroll's name"),
                field("path", :string, description: "Its SKILL.md's path")
              ],
              "The scroll written"
            )
          ]
        ),
        Operation.new(
          "aqua",
          "skill_update",
          "Change a scroll",
          [
            Arg.new("name", :string,
              required: true,
              description:
                "Soul ('aqua'), crew member or guide (for get/update/delete/reset), a scroll by its pack and its name, like 'mine:research' (for the other skill_* actions), or a pack's own name, like 'review' (for skill_pack)"
            ),
            Arg.new("description", :string,
              description:
                "What a crew member is good at, which the soul reads when it hands a job (create/update), or the one line a scroll's index shows (skill_create/skill_update)"
            ),
            Arg.new("content", :string,
              bulk: true,
              description:
                "The soul's prompt in markdown (update; a crew member has none: how it does a kind of job is a scroll), the scroll's body (skill_create/skill_update), or the file's text (skill_file)"
            ),
            Arg.new("expected_digest", :string,
              required: true,
              description: @expected_digest
            )
          ],
          kind: :write,
          planes: [:external, :in_chain],
          consent: :interactive,
          permission: :entry_manage,
          answers: [
            answer(
              "updated",
              [field("updated", :string, description: "The scroll's name")],
              "The scroll changed"
            )
          ]
        ),
        Operation.new(
          "aqua",
          "skill_file",
          "Write a file beside a scroll",
          [
            Arg.new("name", :string,
              required: true,
              description:
                "Soul ('aqua'), crew member or guide (for get/update/delete/reset), a scroll by its pack and its name, like 'mine:research' (for the other skill_* actions), or a pack's own name, like 'review' (for skill_pack)"
            ),
            Arg.new("path", :string,
              required: true,
              description:
                "One file of the scroll's pack by its path inside the pack, like 'skills/research/scripts/fetch.sh': skill_get reads it as outside material; skill_file writes it, under the scroll's folder"
            ),
            Arg.new("content", :string,
              required: true,
              bulk: true,
              description:
                "The soul's prompt in markdown (update; a crew member has none: how it does a kind of job is a scroll), the scroll's body (skill_create/skill_update), or the file's text (skill_file)"
            )
          ],
          kind: :write,
          planes: [:external, :in_chain],
          consent: :interactive,
          permission: :entry_manage,
          answers: [
            answer(
              "written",
              [
                field("written", :string, description: "The scroll's name"),
                field("path", :string, description: "The file's path in the pack")
              ],
              "The file written"
            )
          ]
        ),
        Operation.new(
          "aqua",
          "skill_delete",
          "Remove a scroll",
          [
            Arg.new("name", :string,
              required: true,
              description:
                "Soul ('aqua'), crew member or guide (for get/update/delete/reset), a scroll by its pack and its name, like 'mine:research' (for the other skill_* actions), or a pack's own name, like 'review' (for skill_pack)"
            )
          ],
          kind: :destructive,
          planes: [:external],
          consent: :interactive,
          permission: :entry_manage,
          destroys: "name",
          words: %{
            title: "Delete the scroll",
            sentence: "It cannot be brought back.",
            labels: [{"deleted", "Deleted"}]
          },
          answers: [
            answer(
              "deleted",
              [field("deleted", :string, description: "The scroll's name")],
              "The scroll removed"
            )
          ]
        ),
        # A turn's offer of a pack from a GitHub repository: a chain's
        # alone, and it fetches and writes nothing. The person's Read its
        # sheet fetches the archive, and their Bring in lands the pack.
        Operation.new(
          "aqua",
          "skill_pack",
          "Offer a pack from a GitHub repository",
          [
            Arg.new("owner", :string,
              required: true,
              description:
                "skill_pack: the repository's owner on GitHub, letters, digits, '.', '_' and '-'"
            ),
            Arg.new("repo", :string,
              required: true,
              description:
                "skill_pack: the repository's name on GitHub, letters, digits, '.', '_' and '-'"
            ),
            Arg.new("ref", :string,
              required: true,
              description:
                "skill_pack: the branch, tag or commit read, like 'main' or 'v1.2.0'; those characters and '/'"
            ),
            Arg.new("folder", :string,
              required: true,
              description:
                "skill_pack: the pack's folder inside the repository, like 'plugins/review'; '' for its top"
            ),
            Arg.new("name", :string,
              required: true,
              description:
                "Soul ('aqua'), crew member or guide (for get/update/delete/reset), a scroll by its pack and its name, like 'mine:research' (for the other skill_* actions), or a pack's own name, like 'review' (for skill_pack)"
            )
          ],
          kind: :write,
          planes: [:in_chain],
          consent: :interactive,
          permission: :entry_manage,
          answers: [
            answer(
              "offered",
              [
                field("offered", :string, description: "The pack's name"),
                field("note", :string)
              ],
              "The offer, waiting in the thread for the person"
            )
          ]
        ),
        # A turn's offer to share one of the person's tinctures with a
        # shared thread they sit in, or with everyone on this CYFR when it
        # names none: a chain's alone, and it shares, confirms and writes
        # nothing. The person's own sheet makes the share, on their confirm.
        Operation.new(
          "aqua",
          "share_offer",
          "Offer to share a tincture",
          [
            Arg.new("tincture", :string,
              required: true,
              description:
                "share_offer: one of the person's tinctures by its reference, like 't:local.kanban'"
            ),
            Arg.new("thread", :string,
              description:
                "share_offer: the id of a shared thread the person sits in; left out, the offer is a share with everyone on this CYFR"
            )
          ],
          kind: :write,
          planes: [:in_chain],
          consent: :interactive,
          permission: :entry_manage,
          answers: [
            answer(
              "thread",
              [
                share_offered_field(),
                field("thread", :string, description: "The shared thread's id"),
                field("note", :string)
              ],
              "A share with a shared thread, given thread"
            ),
            answer(
              "everyone",
              [share_offered_field(), field("note", :string)],
              "A share with everyone on this CYFR, given no thread"
            )
          ]
        ),
        # A turn's wait for a time, held as long as it takes
        # (`Prima.Operation`'s `waits`): no effect, so a post answers it
        # early and a restart waits out what is left.
        Operation.new(
          "aqua",
          "wait",
          "Wait until a time",
          [
            Arg.new("until", :string,
              required: true,
              description:
                "wait: the time to wait until, ISO 8601 with its offset, e.g. '2026-11-26T09:00:00+01:00'; a time already past answers at once"
            )
          ],
          kind: :read,
          planes: [:in_chain],
          consent: :interactive,
          recovery: :replay_safe,
          waits: true,
          answers: [
            answer(
              "waited",
              [
                field("until", :string, description: "The time waited until, ISO 8601"),
                field("now", :string, description: "The time it ended, ISO 8601")
              ],
              "The time came"
            )
          ]
        )
      ],
      description:
        "The athanor's Aqua: one soul (the assistant, reserved name 'aqua', which runs on the brain of the crew member its member names), the crew it hands jobs to through crew.ask (each a brain with what it is good at and what to avoid, offered the soul's tools), the scrolls it has learned, and the documentation guides. Use 'list' to see the soul, crew and guides, 'get' to read one (the soul by name 'aqua'), 'create'/'update'/'delete' to manage crew members ('aqua' cannot be created or deleted — edit it, or reset), 'status' for per-file provenance, 'skill_list'/'skill_get' to read scrolls (Agent Skills kept in packs under aqua/scrolls/<pack>/, each named '<pack>:<scroll>'), 'skill_create'/'skill_update' to write one in a pack of the person's own (skill_create writes aqua/scrolls/<pack>/skills/<scroll>/SKILL.md and answers that path), 'skill_file' to write a file beside one there (a script or a reference), 'skill_delete' to remove one there, 'wait' to wait in a turn until a time (a message from the person ends the wait early), or 'reset' to restore edited copies of shipped files (exactly one of name, one agent, or all: false restores every edited copy and keeps the crew members the athanor made, true deletes them too; packs are not reset). 'skill_pack' offers a pack of scrolls from a GitHub repository the person names, which waits in the thread for the person to read on its sheet and bring in: read the scroll cyfr:packs first, which says how to choose the pack's folder and name it. When cyfr:packs cannot be read, since the person switched the cyfr pack off, say so and offer nothing. 'share_offer' offers to share one of the person's tinctures with a shared thread they sit in, or with everyone on this CYFR when no thread is named, which waits in the thread for the person to open its sheet and share it; it shares nothing itself.",
      title: "Aqua Agent System"
    )
  end

  # What each action answers (`Prima.Operation`'s `answers`): one entry
  # per shape a success takes, its fields as the handlers below build them.
  defp answer(name, fields, description),
    do: Prima.Arg.new(name, {:record, fields}, description: description)

  defp field(name, type, opts \\ []), do: Prima.Arg.new(name, type, [required: true] ++ opts)

  # What list and get name an agent or a guide as.
  # One field keeps one enum across an operation's entries, so each
  # entry's example names its own kind.
  defp type_field(example),
    do:
      field("type", :string,
        enum: [AquaAgent.soul_type(), AquaAgent.crew_type(), "doc"],
        example: example
      )

  defp format_field(values), do: field("format", :string, enum: values)

  # A scroll and each file of its pack answer the union of their formats,
  # each entry's example its own.
  defp scroll_format_field(example),
    do: field("format", :string, enum: ~w(markdown text binary), example: example)

  # The SHA-256 of what was read, in lowercase hex (`content_digest/1`),
  # which a change names back as its `expected_digest`.
  defp digest_field(description),
    do:
      field("content_digest", :string,
        # `$` alone would also admit a trailing newline, which the exact
        # comparison a change makes then refuses.
        pattern: "^[0-9a-f]{64}(?!\\n)$",
        example: Prima.Digest.sha256_hex(""),
        description: description
      )

  defp kept_field,
    do: field("kept", :boolean, description: "Whether its author kept it from the model")

  defp share_offered_field,
    do: field("offered", :string, description: "The tincture by its publisher and its name")

  # An agent as get answers it: a crew member's file, which the soul's
  # extends with its prompt and the member it runs on.
  defp crew_fields(type) do
    [
      field("name", :string),
      format_field(["markdown"]),
      type_field(type),
      field("title", :string),
      field("description", :string),
      field("avoid", :string),
      field("tools", {:array, Prima.Arg.new(nil, :string)}),
      field("brain_ref", :string, nullable: true),
      field("program", :string, nullable: true),
      field("model", :string, nullable: true),
      field("options", {:map, Prima.Arg.new(nil, :json)}),
      field("avatar", {:map, Prima.Arg.new(nil, :string)}, nullable: true),
      field("disabled", :boolean)
    ]
  end

  # One of list's guides: the soul, a crew member or a documentation
  # guide, and with detail an agent's full fields.
  defp listed_fields do
    optional = &Prima.Arg.new/3

    [
      field("name", :string),
      field("title", :string),
      type_field(AquaAgent.soul_type()),
      field("description", :string),
      optional.("model", :string, nullable: true),
      optional.("brain_ref", :string, nullable: true),
      optional.("program", :string, nullable: true),
      optional.("options", {:map, Prima.Arg.new(nil, :json)}, []),
      optional.("avatar", {:map, Prima.Arg.new(nil, :string)}, nullable: true),
      optional.("avoid", :string, []),
      optional.("tools", {:array, Prima.Arg.new(nil, :string)}, []),
      optional.("disabled", :boolean, []),
      optional.("tools_mode", :string, description: "automatic or manual"),
      optional.("member", :string, nullable: true),
      optional.("member_refusal", :string, []),
      optional.("content", :string, description: "The soul's prompt")
    ]
  end

  defp reset_fields do
    paths = {:array, Prima.Arg.new(nil, :string)}

    [
      field("reset", :boolean),
      field("reverted", paths, description: "Each file restored to what ships or deleted"),
      field("kept", paths, description: "Each file left as the athanor made it")
    ]
  end

  # One file of a scroll's pack, read by its path.
  defp file_fields(format) do
    [
      field("name", :string, description: "The scroll's name"),
      field("path", :string, description: "The file's path in the pack"),
      field("size", :integer, min: 0, description: "Its bytes"),
      scroll_format_field(format)
    ]
  end

  # --- list ---

  def handle(%Context{} = ctx, %{"action" => "list"} = args) do
    ensure_bundle(ctx)

    doc_guides = [
      %{
        name: "reagent-guide",
        title: "Reagent Guide",
        type: "doc",
        description: "Building reagents, the WebAssembly programs CYFR runs, for CYFR"
      },
      %{
        name: "tincture-guide",
        title: "Tincture Guide",
        type: "doc",
        description:
          "Building tinctures (HTML/JS/CSS frontends) — SDK, sandbox constraints, manifest, examples"
      },
      %{
        name: "integration-guide",
        title: "Integration Guide",
        type: "doc",
        description: "How to use CYFR as your application backend"
      }
    ]

    # A list the store could not give, or a soul it could not read, is
    # refused, a typed refusal as it came and any other answer as the
    # file's other reads refuse it (`passthrough_or_unavailable/2`):
    # answering the guides without the agents the store holds would read
    # as an athanor with no assistant. A crew member that could not be read
    # stays out of the crew; one refused for instructions below its
    # frontmatter is named under `refused` with the sentence that says what
    # to change, so the person can act on it.
    with {:ok, agents, errors} <- AquaAgent.list(ctx),
         :ok <- soul_read(errors) do
      # The detail flag widens the projection of the already-loaded agents.
      detail? = args["detail"] == true
      # Disabled crew members are out of the crew: the model's roster never
      # holds them. A page that puts them back asks for them by flag,
      # in the same read, rather than by a `get` per file.
      include_disabled? = args["include_disabled"] == true

      agent_guides =
        agents
        |> Enum.reject(&(&1.disabled and not include_disabled?))
        |> Enum.map(fn agent ->
          base = %{
            name: agent.name,
            title: agent.title,
            type: AquaAgent.type_of(agent),
            description: agent.description
          }

          if detail? do
            base
            |> Map.merge(%{
              model: agent.model,
              brain_ref: agent.brain_ref,
              program: agent.program,
              options: agent.options,
              avatar: agent.avatar,
              avoid: agent.avoid,
              tools: agent.tools,
              disabled: agent.disabled
            })
            |> Map.merge(seat_fields(agent))
            |> Map.merge(soul_fields(agent))
            |> then(
              &if(is_binary(agent.prompt), do: Map.put(&1, :content, agent.prompt), else: &1)
            )
          else
            base
          end
        end)

      # The soul first, then the crew, then the guides.
      all = agent_guides ++ doc_guides

      refused =
        for {name, :crew_has_no_prompt} <- errors,
            do: %{name: name, reason: AquaAgent.prompt_refused(name)}

      {:ok, %{guides: all, count: length(all), refused: refused}}
    else
      {:error, reason} -> passthrough_or_unavailable(reason, "aqua.list")
    end
  end

  # --- get ---

  # The guides are the Compendium's (`Compendium.Guides`), read through
  # its root.
  def handle(_ctx, %{"action" => "get", "name" => name})
      when name in ["reagent-guide", "tincture-guide", "integration-guide"],
      do: {:ok, %{name: name, format: "markdown", content: Compendium.guide(name), type: "doc"}}

  def handle(%Context{} = ctx, %{"action" => "get", "name" => name}) do
    ensure_bundle(ctx)

    with :ok <- validate_name(name),
         {:ok, agent} <- AquaAgent.get(ctx, name) do
      # The soul's prompt and its digest, which an editor names to save
      # over it; a crew member has no prompt to show or edit.
      prompt =
        case agent.prompt do
          nil -> %{}
          prompt -> %{content: prompt, content_digest: content_digest(prompt)}
        end

      {:ok,
       Map.merge(prompt, %{
         name: agent.name,
         format: "markdown",
         type: AquaAgent.type_of(agent),
         title: agent.title,
         description: agent.description,
         avoid: agent.avoid,
         tools: agent.tools,
         brain_ref: agent.brain_ref,
         program: agent.program,
         model: agent.model,
         options: agent.options,
         avatar: agent.avatar,
         disabled: agent.disabled
       })
       |> Map.merge(seat_fields(agent))
       |> Map.merge(soul_fields(agent))}
    else
      {:error, :not_found} ->
        {:error, {:not_found, "Soul, crew member or guide", name}}

      {:error, :crew_has_no_prompt} ->
        {:error, {:conflict, AquaAgent.prompt_refused(name)}}

      {:error, reason} when is_binary(reason) ->
        {:error, reason}

      {:error, reason} ->
        passthrough_or_unavailable(reason, "aqua.get #{name}")
    end
  end

  # --- create ---
  # A crew member. The soul is never created: its name is reserved, it
  # ships with the server, and `update` is how it changes.

  def handle(%Context{} = ctx, %{"action" => "create", "name" => name} = args) do
    with :ok <- validate_name(name),
         :ok <- AquaPath.free_name(name),
         :ok <- no_crew_tools(name, args),
         :ok <- no_crew_prompt(name, args),
         :ok <- validate_options(args["options"]),
         :ok <- one_brain(%{brain_ref: args["brain_ref"], program: args["program"]}) do
      create_member(ctx, name, args)
    end
  end

  # --- update ---

  # One serialized read-modify-write, like a scroll's: two members
  # editing the same agent at once each see the other's bytes, never
  # overwrite them, because the write is made only while the file still
  # holds the bytes the edit was given. Two edits meet in two ways. A
  # tools edit arrives as `tools_add` and `tools_remove`, applied to the
  # soul's list as it is at the moment of the write, so two members
  # toggling different tools at once keep both; `tools` still replaces
  # the list for a caller that means to. A
  # prompt edit may carry `expected_digest` (the `content_digest` `get`
  # answered) and is refused as a conflict when the prompt has changed
  # since, rather than writing over the other member's words.
  def handle(%Context{} = ctx, %{"action" => "update", "name" => name} = args) do
    rewrite = fn bytes ->
      with {:ok, agent} <- AquaAgent.parse(name, bytes),
           :ok <- check_expected_digest(agent, args["expected_digest"]),
           {:ok, agent} <- checked_avatar(apply_updates(agent, args)),
           :ok <- one_brain(agent) do
        tools = patched_tools(agent.tools, args["tools_add"], args["tools_remove"])
        options = patched_options(agent.options, args["options_patch"])

        # The face alone is changed in place: nothing else of the file moves.
        if Map.keys(args) -- ~w(action name avatar) == [] and not AquaPath.soul?(name),
          do: {:ok, AquaAgent.with_avatar(agent, bytes, agent.avatar)},
          else: {:ok, AquaAgent.serialize(%{agent | tools: tools, options: options})}
      end
    end

    with :ok <- validate_name(name),
         :ok <- no_crew_tools(name, args),
         :ok <- no_crew_prompt(name, args),
         :ok <- prompt_read(args),
         :ok <- no_seat_brain(name, args),
         :ok <- validate_member(ctx, name, args),
         :ok <- one_tools_argument(args),
         :ok <- validate_tools(args["tools"]),
         :ok <- validate_tools(args["tools_add"]),
         :ok <- validate_tools(args["tools_remove"]),
         :ok <- one_options_argument(args),
         :ok <- validate_options(args["options"]),
         :ok <- validate_options_patch(args["options_patch"]),
         :ok <-
           Arca.Overlay.update(Sanctum.Context.actor(ctx), AquaPath.agent_file(name), rewrite) do
      resync_index(ctx)
      {:ok, %{updated: name}}
    else
      {:error, :not_found} ->
        {:error, {:not_found, "Aqua or crew member", name}}

      {:error, :crew_has_no_prompt} ->
        {:error, {:conflict, AquaAgent.prompt_refused(name)}}

      {:error, :seat_has_brain} ->
        {:error, {:conflict, Prima.AgentRef.seat_has_brain()}}

      {:error, reason} when is_binary(reason) ->
        {:error, reason}

      {:error, reason} ->
        passthrough_or_unavailable(reason, "aqua.update #{name}")
    end
  end

  # --- delete ---
  # A shipped crew member, edited or not, cannot be deleted (a reset
  # restores it) — disabling is how it leaves the crew. An athanor-made
  # member deletes outright. The soul takes the same verb and refuses with its
  # own sentence.

  def handle(%Context{} = ctx, %{"action" => "delete", "name" => name}) do
    # The overlay's drop verb owns the whole disposition — the bundled
    # refusal, the not-found, the delete — so this adapter only puts
    # words on its answers.
    with :ok <- validate_name(name) do
      case Arca.Overlay.drop_unit(Sanctum.Context.actor(ctx), AquaPath.agent_file(name)) do
        {:ok, :deleted} ->
          resync_index(ctx)
          {:ok, %{deleted: name}}

        {:error, :bundled} ->
          {:error, {:invalid_argument, bundled_delete_message(name)}}

        {:error, :not_found} ->
          {:error, {:not_found, "Aqua or crew member", name}}

        # This member's slot is not live: nothing was removed, and the
        # refusal reads as itself.
        {:error, :not_owner} = refused ->
          refused

        {:error, reason} ->
          Logger.error("[Aqua.Providers.Aqua] aqua.delete #{name} failed: #{inspect(reason)}")

          {:error, {:unavailable, "Storage"}}
      end
    end
  end

  # --- reset ---
  # Exactly one selector names what a reset takes: `name`, one soul or
  # crew member's edited copy restored, or `all`, every edited copy, with
  # the crew the athanor made kept (false) or deleted (true). None, or
  # both, is refused: no omission restores the whole set. Every answer
  # names what it restored and what it kept, as the reset took them.

  def handle(%Context{} = ctx, %{"action" => "reset"} = args) do
    with {:ok, scope} <- reset_scope(args),
         {:ok, shown} <- reset_shown(args) do
      case scope do
        {:name, name} ->
          restore_unit(ctx, AquaPath.agent_file(name), "Aqua or crew member", name, shown)

        {:all, all?} ->
          reset_all(ctx, all?, shown)
      end
    end
  end

  # --- status ---

  def handle(%Context{} = ctx, %{"action" => "status"}) do
    case Aqua.Files.Template.status(ctx) do
      {:ok, entries} ->
        files =
          for %{path: path, state: state} <- entries do
            %{path: path, state: Atom.to_string(state)}
          end

        {:ok, %{files: files, count: length(files)}}

      {:error, reason} ->
        Logger.error("[Aqua.Providers.Aqua] aqua.status failed: #{inspect(reason)}")
        {:error, {:unavailable, "Storage"}}
    end
  end

  # --- skills ---

  # The index is `Aqua.Files.Packs`' — the same read the turn's prompt
  # makes in-process, so the tool and the prompt cannot list two
  # different sets of scrolls. It lists the scrolls of the packs
  # switched on, by their full names, and beside them every pack the
  # athanor holds (`Aqua.Files.Packs.list/1`): where it came from, and for
  # one brought from GitHub the repository, ref and folder an update
  # offers again.
  def handle(%Context{} = ctx, %{"action" => "skill_list"}) do
    with {:ok, skills} <- Aqua.Files.Packs.index(ctx),
         {:ok, packs} <- Aqua.Files.Packs.list(ctx) do
      packs = Enum.map(packs, &listed_pack/1)

      case skills do
        [] ->
          {:ok,
           %{
             skills: [],
             count: 0,
             packs: packs,
             hint:
               "No scrolls in the packs switched on. A scroll is named by its pack and its " <>
                 "name, like mine:research; the person keeps packs under Scrolls, in Tool Permissions on Aqua's page."
           }}

        skills ->
          skills = listed(ctx, skills)

          {:ok, %{skills: Enum.map(skills, &listed_entry/1), count: length(skills), packs: packs}}
      end
    else
      {:error, reason} ->
        Logger.error("[Aqua.Providers.Aqua] aqua.skill_list failed: #{inspect(reason)}")
        {:error, {:unavailable, "Storage"}}
    end
  end

  # One file of a scroll's pack by its path, outside material: a text file
  # whole or cut at the bound with a note, a binary by its type and size.
  def handle(%Context{} = ctx, %{"action" => "skill_get", "name" => name, "path" => path})
      when is_binary(path) do
    case Aqua.Files.Packs.file(ctx, name, path) do
      {:ok, %{format: "text"} = file} ->
        {:ok,
         %{
           name: file.name,
           path: file.path,
           size: file.size,
           format: "text",
           content: file.content
         }
         |> then(&if(file.cut, do: Map.put(&1, :note, cut_note(file)), else: &1))}

      {:ok, %{format: "binary"} = file} ->
        {:ok,
         %{
           name: file.name,
           path: file.path,
           size: file.size,
           format: "binary",
           type: file.type,
           note: "A binary file of #{file.size} bytes (#{file.type}): not shown."
         }}

      {:error, :not_found} ->
        {:error, {:not_found, "File", "#{name} #{path}"}}

      {:error, reason} ->
        passthrough_or_unavailable(reason, "aqua.skill_get #{name} #{path}")
    end
  end

  # The one read of a scroll by name (`Aqua.Files.Packs.skill/2`). A chain is
  # never handed a scroll past the bound (`Aqua.Files.Packs`); the
  # Scrolls editor reads it from outside, to show it and say why.
  def handle(%Context{} = ctx, %{"action" => "skill_get", "name" => name}) do
    with {:ok, scroll} <- Aqua.Files.Packs.skill(ctx, name),
         :ok <- carried(ctx, scroll) do
      {:ok,
       %{
         name: scroll.name,
         title: scroll.title,
         description: scroll.description,
         format: "markdown",
         content: scroll.body,
         resources: scroll.files,
         kept: scroll.kept,
         content_digest: scroll.content_digest
       }}
    else
      {:error, :not_found} ->
        {:error, {:not_found, "Scroll", to_string(name)}}

      {:error, {:invalid_argument, _} = refusal} ->
        {:error, refusal}

      {:error, reason} when is_binary(reason) ->
        {:error, reason}

      {:error, reason} ->
        passthrough_or_unavailable(reason, "aqua.skill_get #{inspect(name)}")
    end
  end

  # A scroll is a folder of its pack, `skills/<scroll>/SKILL.md`. Creating
  # one is a write into the pack as every write into it is
  # (`Aqua.Files.Packs.put_scroll/4`, under `Aqua.Files.Packs.admit_edit/4`):
  # into a pack of the person's own, which the write makes when there is
  # none of that name, and never into a brought pack or `cyfr`. The write
  # asks whether the name is taken while it holds the pack's draft, so two
  # creators of one name cannot both land. A chain's create writes as the
  # Scrolls page's does.
  def handle(%Context{} = ctx, %{"action" => "skill_create", "name" => name} = args) do
    with {:ok, pack, scroll} <- scroll_name(ctx, name),
         {:ok, manifest} <- skill_manifest_bytes(scroll, args["description"], args["content"]) do
      mode = if args["new_pack"] == true, do: :new_pack, else: :create

      case Aqua.Files.Packs.put_scroll(ctx, name, manifest, mode) do
        :ok ->
          {:ok,
           %{created: name, path: Enum.join(Aqua.Files.Path.scroll_manifest(pack, scroll), "/")}}

        {:error, {:invalid_argument, _} = refusal} ->
          {:error, refusal}

        {:error, {:limit_reached, _, _} = reason} ->
          {:error, reason}

        {:error, reason} ->
          passthrough_or_unavailable(reason, "aqua.skill_create #{name}")
      end
    end
  end

  # Updating rewrites the manifest alone, under the pack's draft, over the
  # version its writer read: `expected_digest`, the `content_digest`
  # `skill_get` answered, is compared with the manifest as it is at the
  # moment of the write, so a scroll changed since is refused, never
  # written over, and a call that names none is refused, never read as
  # whatever stands. The fields the call leaves out are kept as read, and
  # every other field of the manifest (disable-model-invocation among
  # them) too. The scroll's other files stay.
  def handle(%Context{} = ctx, %{"action" => "skill_update", "name" => name} = args) do
    with {:ok, _pack, scroll} <- scroll_name(ctx, name),
         {:ok, read} <- scroll_read(args) do
      rewrite = fn current, revision ->
        with :ok <- scroll_unchanged(revision, read),
             {:ok, meta, body} <- AquaAgent.parse_frontmatter(current) do
          skill_manifest_bytes(
            scroll,
            Map.get(args, "description", meta["description"]),
            Map.get(args, "content", body),
            Map.drop(meta, ["name", "description"])
          )
        end
      end

      case Aqua.Files.Packs.put_scroll(ctx, name, nil, {:update, rewrite}) do
        :ok ->
          {:ok, %{updated: name}}

        {:error, :not_found} ->
          {:error, {:not_found, "Scroll", name}}

        {:error, {:invalid_argument, _} = refusal} ->
          {:error, refusal}

        {:error, {:conflict, _} = refusal} ->
          {:error, refusal}

        {:error, {:limit_reached, _, _} = reason} ->
          {:error, reason}

        {:error, reason} when is_binary(reason) ->
          {:error, reason}

        {:error, reason} ->
          passthrough_or_unavailable(reason, "aqua.skill_update #{name}")
      end
    end
  end

  # One text file beside a scroll, written as one revision of its pack
  # under the rules a file beside a scroll meets
  # (`Aqua.Files.Packs.put_file/4`).
  def handle(
        %Context{} = ctx,
        %{"action" => "skill_file", "name" => name, "path" => path, "content" => bytes}
      )
      when is_binary(name) and is_binary(path) and is_binary(bytes) do
    case Aqua.Files.Packs.put_file(ctx, name, path, bytes) do
      :ok -> {:ok, %{written: name, path: path}}
      {:error, reason} -> passthrough_or_unavailable(reason, "aqua.skill_file #{inspect(name)}")
    end
  end

  def handle(%Context{}, %{"action" => "skill_file"}),
    do:
      {:error,
       {:invalid_argument,
        "aqua.skill_file writes a file beside a scroll: name the scroll, the file's path " <>
          "inside its pack and the file's text"}}

  # A scroll's folder goes whole, as a delete through Files takes it: a
  # write into its pack, which a brought pack and `cyfr` refuse.
  def handle(%Context{} = ctx, %{"action" => "skill_delete", "name" => name}) do
    with {:ok, pack, _scroll} <- scroll_name(ctx, name),
         {:ok, %{folder: folder}} <- Aqua.Files.Packs.manifest(ctx, name) do
      case Arca.delete_tree(Sanctum.Context.actor(ctx), AquaPath.scroll_dir(pack, folder)) do
        :ok ->
          {:ok, %{deleted: name}}

        {:error, {:invalid_argument, _} = refusal} ->
          {:error, refusal}

        {:error, :not_found} ->
          {:error, {:not_found, "Scroll", name}}

        {:error, :not_owner} = refused ->
          refused

        {:error, reason} ->
          Logger.error(
            "[Aqua.Providers.Aqua] aqua.skill_delete #{name} failed: #{inspect(reason)}"
          )

          {:error, {:unavailable, "Storage"}}
      end
    else
      {:error, :not_found} -> {:error, {:not_found, "Scroll", name}}
      {:error, _} = refused -> refused
    end
  end

  # --- a pack offered ---

  # A turn's offer of a pack from a GitHub repository fetches and writes
  # nothing: the loop keeps the call's own arguments on its result row
  # (`Aqua.Loop`), the person's Read its sheet fetches the one archive
  # address composed from them, and their Bring in lands the pack. Only a
  # turn's own call offers (`proposing_turn/2`), and only values of the
  # offer's grammar (`pack_offer/1`), so a row holds nothing that adds a
  # path, a query or a host to that address.
  def handle(%Context{plane: :guest} = ctx, %{"action" => "skill_pack"} = args) do
    with {:ok, _turn} <- proposing_turn(ctx, args),
         {:ok, name} <- pack_offer(args) do
      {:ok,
       %{
         offered: name,
         note:
           "This waits in the thread: the person's Read its sheet fetches the archive, " <>
             "and their Bring in lands the pack."
       }}
    end
  end

  def handle(%Context{}, %{"action" => "skill_pack"}), do: {:error, :propose_not_a_turn}

  # --- a tincture's share offered ---

  # A turn's offer to share one of the person's tinctures with a shared
  # thread, or with everyone on this CYFR when it names no thread, makes,
  # confirms and writes nothing: the loop keeps the answer's tincture and
  # thread, if any, on its result row (`Aqua.Loop`), and the person's own
  # sheet makes the share on their confirm. Only a turn's own call offers
  # (`proposing_turn/2`), of a tincture installed in the person's athanor
  # (`own_tincture/2`), to a thread the turn's person sits in
  # (`Aqua.Providers.Thread.seated/3`) when it names one; any other is not
  # found.
  def handle(
        %Context{plane: :guest} = ctx,
        %{"action" => "share_offer", "tincture" => reference, "thread" => thread} = args
      )
      when is_binary(reference) and is_binary(thread) do
    with {:ok, turn} <- proposing_turn(ctx, args),
         {:ok, tincture} <- own_tincture(ctx, reference),
         :ok <- Aqua.Providers.Thread.seated(ctx, turn, thread) do
      {:ok, %{offered: tincture, thread: thread, note: @share_offered}}
    end
  end

  def handle(
        %Context{plane: :guest} = ctx,
        %{"action" => "share_offer", "tincture" => reference} = args
      )
      when is_binary(reference) and not is_map_key(args, "thread") do
    with {:ok, _turn} <- proposing_turn(ctx, args),
         {:ok, tincture} <- own_tincture(ctx, reference) do
      {:ok, %{offered: tincture, note: @share_offered}}
    end
  end

  def handle(%Context{plane: :guest}, %{"action" => "share_offer"}),
    do:
      {:error,
       {:invalid_argument,
        "aqua.share_offer offers a tincture by its reference, and a shared thread by its id " <>
          "or none for everyone on this CYFR"}}

  def handle(%Context{}, %{"action" => "share_offer"}), do: {:error, :propose_not_a_turn}

  # --- wait ---

  # A turn's own call, as `program.wait` is: the person's running turn,
  # by the store's one rule (`Arca.TurnStorage.own_turn/3`), never a
  # reagent's or a page's. Held in the gate's handler process until the
  # time, which the gate bounds by nothing but the call's end
  # (`waits: true`): the turn's end, a Stop, a lost lease or a post
  # (`Aqua.Loop`) stop it.
  def handle(%Context{} = ctx, %{"action" => "wait", "until" => until} = args)
      when is_binary(until) do
    with :ok <- waiting_turn(ctx, args),
         {:ok, due, left_ms} <- due(until) do
      # Every check has passed: from here a post answers the wait early
      # (`Sanctum.RunningTasks.wake/1`).
      :ok = Sanctum.RunningTasks.waiting()

      receive do
      after
        left_ms -> :ok
      end

      {:ok, %{until: DateTime.to_iso8601(due), now: DateTime.to_iso8601(DateTime.utc_now())}}
    end
  end

  # --- helpers ---

  # An offer is a running turn's own call, by the store's one rule
  # (`Arca.TurnStorage.own_turn/3`), as a wait is: an open turn of the
  # person's whose root made the call, running, never a reagent's call
  # or a page's through the turn, a call naming no turn, nor one of a turn
  # paused or not yet started.
  defp proposing_turn(%Context{user_id: user_id} = ctx, args) when is_binary(user_id) do
    case Arca.TurnStorage.own_turn(Sanctum.Context.actor(ctx), user_id, args) do
      {:ok, %{status: "running"} = turn} ->
        {:ok, turn}

      {:ok, _not_running} ->
        {:error, :propose_not_a_turn}

      {:error, reason} when reason in [:by_page, :by_reagent, :not_open] ->
        {:error, :propose_not_a_turn}

      {:error, _unread} ->
        {:error, {:unavailable, "Storage"}}
    end
  end

  defp proposing_turn(_ctx, _args), do: {:error, :propose_not_a_turn}

  # A tincture of the person's own athanor, by its reference, named as a
  # share names one: its publisher and name, any version dropped. It is
  # read from the person's own registry, as `threads.page` reads a canvas
  # version (`Compendium.inspect_entry/2`): a chain's guest context holds
  # no external permission, so `Sanctum.TinctureAccess.get_private/3`
  # refuses it. One the athanor has not installed, a reference of another
  # kind and a malformed one are alike not found.
  defp own_tincture(ctx, reference) do
    with {:ok, %Prima.EntryRef{kind: "t"} = ref} <- Prima.EntryRef.parse(reference),
         name_ref = Prima.EntryRef.to_name_ref(ref),
         {:ok, _tincture} <- Compendium.inspect_entry(ctx, name_ref) do
      {:ok, name_ref}
    else
      {:error, :projection_unavailable} -> {:error, {:unavailable, "Tinctures"}}
      _not_own -> {:error, {:not_found, "Tincture", reference}}
    end
  end

  # The offer's grammar: an owner and a repository of letters, digits,
  # `.`, `_` and `-`, neither `.` nor `..`; a ref of those and `/`, with no
  # `..` and no empty segment; the pack's folder, `""` for the repository's
  # top or a path a pack may hold (`Aqua.Files.Packs.pack_path/1`); and a
  # pack's name, of the name grammar, at most a segment's bytes, and never
  # CYFR's own. A value of it adds no path, query or host to the one
  # archive address composed from the row.
  defp pack_offer(%{
         "owner" => owner,
         "repo" => repo,
         "ref" => ref,
         "folder" => folder,
         "name" => name
       })
       when is_binary(owner) and is_binary(repo) and is_binary(ref) and is_binary(folder) and
              is_binary(name) do
    with :ok <- repo_part("owner", owner),
         :ok <- repo_part("repo", repo),
         :ok <- offered_ref(ref),
         :ok <- offered_folder(folder),
         :ok <- offered_name(name) do
      {:ok, name}
    end
  end

  defp pack_offer(_args),
    do:
      {:error,
       {:invalid_argument,
        "aqua.skill_pack offers a pack by its repository's owner, repo and ref, its folder " <>
          "and its name"}}

  defp repo_part(field, value) do
    if Regex.match?(@repo_part, value) and value not in [".", ".."],
      do: :ok,
      else:
        {:error,
         {:invalid_argument,
          "aqua.skill_pack: #{field} #{inspect(value)} is not a GitHub #{field}: letters, " <>
            "digits, '.', '_' and '-'"}}
  end

  defp offered_ref(ref) do
    if byte_size(ref) <= @ref_bytes and Regex.match?(@ref_format, ref) and
         not String.contains?(ref, "..") and "" not in String.split(ref, "/"),
       do: :ok,
       else:
         {:error,
          {:invalid_argument,
           "aqua.skill_pack: ref #{inspect(ref)} is not a branch, tag or commit: letters, " <>
             "digits, '.', '_', '-' and '/', with no '..' and no empty segment, at most " <>
             "#{@ref_bytes} bytes"}}
  end

  defp offered_folder(""), do: :ok

  defp offered_folder(folder) do
    case Aqua.Files.Packs.pack_path(folder) do
      :ok ->
        :ok

      {:error, {:invalid_argument, why}} ->
        {:error, {:invalid_argument, "aqua.skill_pack: " <> why}}
    end
  end

  defp offered_name(name) do
    cond do
      name == Aqua.Files.Packs.cyfr() ->
        {:error, {:invalid_argument, "aqua.skill_pack: cyfr is CYFR's own pack"}}

      AquaPath.valid_name?(name) and
          byte_size(name) <= Aqua.Files.Packs.bounds().name_bytes ->
        :ok

      true ->
        {:error,
         {:invalid_argument,
          "aqua.skill_pack: #{inspect(name)} is not a pack's name: a letter or a digit, then " <>
            "letters, digits, '_' and '-', at most #{Aqua.Files.Packs.bounds().name_bytes} bytes"}}
    end
  end

  defp waiting_turn(%Context{plane: :guest, user_id: user_id} = ctx, args)
       when is_binary(user_id) do
    case Arca.TurnStorage.own_turn(Sanctum.Context.actor(ctx), user_id, args) do
      {:ok, %{status: "running"}} ->
        :ok

      {:ok, _not_running} ->
        {:error, :wait_not_a_turn}

      {:error, reason} when reason in [:by_page, :by_reagent, :not_open] ->
        {:error, :wait_not_a_turn}

      {:error, _unread} ->
        {:error, {:unavailable, "Storage"}}
    end
  end

  defp waiting_turn(_ctx, _args), do: {:error, :wait_not_a_turn}

  # The time a wait is for and how far off it is, in whole milliseconds
  # (none for a time past): one a timer holds, or a refusal of the
  # argument (`Prima.Operation.longest_wait_ms/0`).
  defp due(until) do
    case DateTime.from_iso8601(until) do
      {:ok, due, _offset} ->
        left_ms = max(div(DateTime.diff(due, DateTime.utc_now(), :microsecond) + 999, 1000), 0)

        if left_ms <= Prima.Operation.longest_wait_ms(),
          do: {:ok, due, left_ms},
          else: {:error, {:invalid_argument, Prima.Operation.wait_too_long("aqua.wait: until")}}

      {:error, _unparsed} ->
        {:error,
         {:invalid_argument,
          "aqua.wait: until must be an ISO 8601 time with its offset, like 2026-11-26T09:00:00+01:00"}}
    end
  end

  # A refusal the `with` head already typed is the caller's answer; anything
  # else reaching an else arm is a storage term — logged, never reflected.
  defp passthrough_or_unavailable(reason, where) do
    if Prima.Refusal.reason?(reason) do
      {:error, reason}
    else
      Logger.error("[Aqua.Providers.Aqua] #{where} failed: #{inspect(reason)}")
      {:error, {:unavailable, "Storage"}}
    end
  end

  defp bundled_delete_message(name) do
    if AquaPath.soul?(name),
      do: "Aqua's instructions come with CYFR and cannot be deleted — edit them, or reset",
      else:
        "Crew member '#{name}' comes with CYFR and cannot be deleted — " <>
          "disable it instead (update name=#{name} disabled=true)"
  end

  @reset_changed "What this reset takes changed since you were shown it, so nothing was " <>
                   "restored or deleted. Look again to see what it takes now."

  # One unit back to what ships; the athanor's own work refuses in words.
  defp restore_unit(ctx, unit, noun, name, shown) do
    case Aqua.Files.Template.restore(ctx, unit, shown) do
      :ok ->
        resync_index(ctx)
        {:ok, %{reset: true, reverted: [Enum.join(unit, "/")], kept: []}}

      {:error, reason} ->
        restore_refusal(reason, noun, name)
    end
  end

  defp restore_refusal(:not_a_copy, noun, name),
    do:
      {:error,
       {:invalid_argument,
        "#{noun} '#{name}' is this athanor's own and has no shipped version to restore"}}

  defp restore_refusal(:not_found, noun, name), do: {:error, {:not_found, noun, name}}
  defp restore_refusal(:changed, _noun, _name), do: {:error, {:conflict, @reset_changed}}
  defp restore_refusal(:not_owner, _noun, _name), do: {:error, :not_owner}

  defp restore_refusal(reason, _noun, name) do
    Logger.error("[Aqua.Providers.Aqua] aqua restore #{name} failed: #{inspect(reason)}")
    {:error, {:unavailable, "Storage"}}
  end

  defp reset_all(ctx, all?, shown) do
    case Aqua.Files.Template.reset(ctx, all?, shown) do
      {:ok, %{reverted: reverted, kept: kept}} ->
        resync_index(ctx)
        files = Enum.map(Aqua.Files.Template.files(ctx.instance), &Enum.join(&1, "/"))
        {:ok, %{reset: true, reverted: reverted, kept: kept, files: files}}

      # A removal or a restore refused for this member's slot: the reset
      # stopped there, and the refusal reads as itself.
      {:error, :not_owner} = refused ->
        refused

      {:error, :changed} ->
        {:error, {:conflict, @reset_changed}}

      {:error, reason} ->
        Logger.error("[Aqua.Providers.Aqua] aqua.reset failed: #{inspect(reason)}")
        {:error, {:unavailable, "Storage"}}
    end
  end

  @reset_scope "aqua.reset names exactly one of name, the soul or one crew member, or all: " <>
                 "false restores every edited copy and keeps the crew this athanor made, " <>
                 "true deletes that crew too"

  # What the person was shown: a reset without it would take whatever
  # stands, so none is refused.
  defp reset_shown(args) do
    case Map.get(args, "shown") do
      shown when is_binary(shown) ->
        {:ok, shown}

      _absent_or_other ->
        {:error, {:invalid_argument, "shown is the fingerprint the reset's describe answered"}}
    end
  end

  # What a reset takes, read from its one selector.
  defp reset_scope(args) do
    case {Map.get(args, "name"), Map.get(args, "all")} do
      {name, nil} when is_binary(name) ->
        with :ok <- validate_name(name), do: {:ok, {:name, name}}

      {nil, all?} when is_boolean(all?) ->
        {:ok, {:all, all?}}

      _none_or_both ->
        {:error, {:invalid_argument, @reset_scope}}
    end
  end

  @doc """
  What `aqua.reset` with `args` takes, read before it as the reset reads
  it (`Aqua.Files.Template.plan/2`, `restorable/2`): under What goes each
  file restored to what ships and each crew member deleted, and under
  Kept what stays as the athanor made it; the fingerprint of that set
  is what it takes (`shown`), which the press carries back. The selector
  refused is the reset's own refusal.
  """
  @spec described_reset(Context.t(), map()) :: {:ok, map()} | {:error, term()}
  def described_reset(%Context{} = ctx, args) when is_map(args) do
    with {:ok, scope} <- reset_scope(args) do
      case scope do
        {:name, name} ->
          unit = AquaPath.agent_file(name)

          case Aqua.Files.Template.restore_plan(ctx, unit) do
            {:ok, %{shown: shown}} ->
              {:ok,
               %{
                 details: %{"consequences" => [restores(unit)]},
                 takes: %{"shown" => shown},
                 sentence: "Your changes to it are lost."
               }}

            {:error, reason} ->
              restore_refusal(reason, "Aqua or crew member", name)
          end

        {:all, all?} ->
          case Aqua.Files.Template.plan(ctx, all?) do
            {:ok, plan} ->
              {:ok,
               %{
                 details: reset_details(plan),
                 takes: %{"shown" => plan.shown},
                 sentence: reset_sentence(plan)
               }}

            {:error, reason} ->
              Logger.error("[Aqua.Providers.Aqua] aqua.reset plan failed: #{inspect(reason)}")
              {:error, {:unavailable, "Storage"}}
          end
      end
    end
  end

  @doc """
  What a reset took, read from its answer: under Restored or deleted each
  file it put back or deleted, and under Kept each it left.
  """
  @spec described_reset(Context.t(), map(), map()) :: {:ok, map()}
  def described_reset(_ctx, _args, %{reverted: reverted, kept: kept}) do
    {:ok,
     %{
       details: %{"reverted" => nothing_or(reverted), "kept" => nothing_or(kept)},
       kept: %{reverted: reverted, kept: kept}
     }}
  end

  # What a reset loses, by its count: a file it only puts back loses
  # nothing. The crew it deletes takes with it what Aqua runs on when Aqua
  # runs on one of them.
  defp reset_sentence(%{edited: 0, deletes: []}), do: nil

  defp reset_sentence(%{edited: edited, deletes: []}),
    do: "Your changes to #{counted(edited, "file")} are lost."

  defp reset_sentence(%{edited: edited, deletes: deletes, unseats: unseats}) do
    crew = counted(length(deletes), "crew member")

    gone =
      cond do
        edited > 0 -> "#{crew} and your changes to #{counted(edited, "file")} are lost for good."
        length(deletes) == 1 -> "#{crew} is lost for good."
        true -> "#{crew} are lost for good."
      end

    if unseats,
      do: gone <> " Aqua also stops until you choose another default crew member.",
      else: gone
  end

  defp counted(1, what), do: "1 #{what}"
  defp counted(n, what), do: "#{n} #{what}s"

  defp reset_details(%{restores: restores, deletes: deletes, keeps: keeps} = plan) do
    goes =
      Enum.map(restores, &restores(String.split(&1, "/"))) ++
        Enum.map(deletes, &"#{&1} is deleted") ++
        if(plan.unseats, do: ["#{plan.unseats} is no longer your assistant, Aqua"], else: [])

    details = %{"consequences" => nothing_or(goes)}
    if keeps == [], do: details, else: Map.put(details, "keeps", keeps)
  end

  defp restores(unit), do: "#{Enum.join(unit, "/")} goes back to what ships"

  defp nothing_or([]), do: ["Nothing"]
  defp nothing_or(lines), do: lines

  # The tree changed; the derived index follows it now, and the athanor's
  # consent caches with it. Never the write's failure: the write stamped
  # its unit, so an index that could not follow here is brought up to the
  # tree by its next read (`Aqua.Files.Index.list/1`).
  defp resync_index(ctx) do
    case Aqua.Files.Index.sync(ctx) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("[Aqua.Providers.Aqua] agent index not synced: #{inspect(reason)}")
    end
  end

  # An agent with its avatar as it is kept, each colour checked before
  # anything is written. Aqua is drawn as herself and wears none.
  defp checked_avatar(%{name: name, avatar: avatar} = agent) do
    case {AquaPath.soul?(name) and avatar != nil, Aqua.Avatar.check(avatar)} do
      {true, _any} ->
        {:error, {:invalid_argument, "An avatar is a crew member's: Aqua is drawn as herself"}}

      {false, {:ok, avatar}} ->
        {:ok, %{agent | avatar: avatar}}

      {false, {:error, :avatar_invalid}} ->
        {:error,
         {:invalid_argument,
          "An avatar names each part as 'pack:name' and each colour as '#rrggbb'"}}
    end
  end

  defp create_member(ctx, name, args) do
    member = %{
      name: name,
      title: Map.get(args, "title", name),
      description: Map.get(args, "description", ""),
      avoid: Map.get(args, "avoid", ""),
      disabled: false,
      brain_ref: args["brain_ref"],
      program: args["program"],
      model: args["model"],
      options: args["options"] || %{},
      avatar: nil,
      tools: [],
      tools_mode: :automatic,
      prompt: nil,
      member: nil,
      of_thread: false,
      holder: nil
    }

    # A crew member is a file unit: the one atomic put IS the unit commit
    # — no sentinel, no rollback needed, the overlay's file CoW applies. It
    # goes through the commit for `if_absent:` alone: the union answers
    # for shipped and athanor-made members alike, and asking it while the
    # commit holds the unit's draft is what keeps two creators of one
    # name from both passing a probe.
    bytes = AquaAgent.serialize(member)

    case Arca.Overlay.commit_unit(
           Sanctum.Context.actor(ctx),
           AquaPath.crew_file(name),
           {:files, [{[], bytes}]},
           cap: {:checked, byte_size(bytes)},
           if_absent: true
         ) do
      {:ok, _written} ->
        resync_index(ctx)
        {:ok, %{created: name, type: AquaAgent.crew_type()}}

      {:error, :exists} ->
        {:error, {:invalid_argument, "Crew member '#{name}' already exists"}}

      {:error, {:limit_reached, _, _} = reason} ->
        {:error, reason}

      # The store could not say whether the commit landed. The resync
      # reads the tree, so it is right either way.
      {:error, :outcome_unknown} = unknown ->
        resync_index(ctx)
        unknown

      {:error, reason} ->
        passthrough_or_unavailable(reason, "aqua.create #{name}")
    end
  end

  # The digest of a prompt as `get` answers it in `content_digest`, and as
  # `update` compares an `expected_digest` against — so an editor can say
  # which version it edited.
  defp content_digest(content) when is_binary(content), do: Prima.Digest.sha256_hex(content)

  defp scroll_read(%{"expected_digest" => read}) when is_binary(read), do: {:ok, read}

  defp scroll_read(_args),
    do:
      {:error,
       {:invalid_argument,
        "aqua.skill_update names expected_digest, the content_digest aqua.skill_get " <>
          "answered for the scroll being changed"}}

  defp scroll_unchanged(revision, read) do
    if revision == read,
      do: :ok,
      else:
        {:error,
         {:conflict,
          "The scroll changed since you read it: read it again with skill_get and make " <>
            "the change on what it holds now"}}
  end

  defp check_expected_digest(_agent, nil), do: :ok

  defp check_expected_digest(agent, digest) when is_binary(digest) do
    if content_digest(agent.prompt) == digest do
      :ok
    else
      {:error,
       {:conflict, "The prompt changed since you opened it — reload to see the current one"}}
    end
  end

  defp check_expected_digest(_agent, _digest),
    do: {:error, {:invalid_argument, "expected_digest must be a string"}}

  defp one_tools_argument(%{"tools" => tools} = args) when not is_nil(tools) do
    if is_nil(args["tools_add"]) and is_nil(args["tools_remove"]),
      do: :ok,
      else: {:error, {:invalid_argument, "Give tools, or tools_add and tools_remove, not both"}}
  end

  defp one_tools_argument(_args), do: :ok

  # The soul's list with the edit applied to it as it is when the write
  # lands; `Aqua.Files.Agent.serialize/1` writes it in its one form.
  defp patched_tools(tools, add, remove),
    do: ((tools || []) ++ (add || [])) -- (remove || [])

  # `nil` for an updatable field removes it; an absent key leaves it
  # alone. `content` swaps the soul's prompt (`no_crew_prompt/2` refuses
  # it for a crew member).
  defp apply_updates(agent, args) do
    agent
    |> maybe_update(args, "title", :title, agent.name)
    |> maybe_update(args, "description", :description, "")
    |> maybe_update(args, "avoid", :avoid, "")
    |> maybe_update(args, "tools", :tools, [])
    |> maybe_update(args, "brain_ref", :brain_ref, nil)
    |> maybe_update(args, "program", :program, nil)
    |> maybe_update(args, "model", :model, nil)
    |> maybe_update(args, "options", :options, %{})
    |> maybe_update(args, "avatar", :avatar, nil)
    |> maybe_update(args, "disabled", :disabled, false)
    |> maybe_update(args, "member", :member, nil)
    |> then(fn a ->
      case Map.fetch(args, "tools_mode") do
        {:ok, "manual"} -> %{a | tools_mode: :manual}
        {:ok, _automatic_or_nil} -> %{a | tools_mode: :automatic}
        :error -> a
      end
    end)
    |> then(fn a ->
      case args["content"] do
        content when is_binary(content) -> %{a | prompt: content}
        _ -> a
      end
    end)
  end

  defp maybe_update(agent, args, arg_key, field, empty) do
    if Map.has_key?(args, arg_key) do
      case Map.get(args, arg_key) do
        nil -> Map.put(agent, field, empty)
        value -> Map.put(agent, field, value)
      end
    else
      agent
    end
  end

  # The Agent Skills manifest: frontmatter `name` (the scroll's, its folder's) and a
  # one-line `description` (what the index shows), then the body. Both
  # are required — a scroll nobody can find by its line is not a scroll —
  # and the whole is within the bound every harness carries
  # (`Aqua.Files.Packs`). Values are JSON-encoded, the one YAML
  # scalar spelling that survives any description.
  defp skill_manifest_bytes(name, description, content, kept \\ %{}) do
    description = if is_binary(description), do: String.trim(description), else: ""
    content = if is_binary(content), do: String.trim(content), else: ""

    cond do
      description == "" ->
        {:error, {:invalid_argument, "A scroll needs a one-line description"}}

      String.contains?(description, "\n") ->
        {:error, {:invalid_argument, "A scroll's description is one line"}}

      content == "" ->
        {:error, {:invalid_argument, "A scroll needs content"}}

      true ->
        manifest =
          IO.iodata_to_binary([
            "---\n",
            "name: ",
            Jason.encode!(name),
            "\n",
            "description: ",
            Jason.encode!(description),
            "\n",
            kept_fields(kept),
            "---\n\n",
            content,
            "\n"
          ])

        if Aqua.Files.Packs.fits?(byte_size(manifest), description),
          do: {:ok, manifest},
          else: {:error, {:invalid_argument, too_large(name)}}
    end
  end

  # The manifest's other fields as read, in key order, each value
  # JSON-encoded as name and description are.
  defp kept_fields(kept) do
    kept
    |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
    |> Enum.map(fn {key, value} ->
      [field_key(to_string(key)), ": ", Jason.encode!(value), "\n"]
    end)
  end

  defp field_key(key) do
    if Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_-]*\z/, key), do: key, else: Jason.encode!(key)
  end

  defp too_large(name),
    do:
      "The scroll '#{name}' is too large for Aqua to use: a scroll, its files' names " <>
        "with it, holds at most #{Aqua.Files.Packs.max_bytes()} bytes and its " <>
        "description at most #{Aqua.Files.Packs.max_description()} characters"

  # A chain is never handed a scroll past the bound; the person's own
  # session reads it, to see it and change it.
  defp carried(%Context{plane: :guest}, %{carried: false, name: name}),
    do: {:error, {:invalid_argument, too_large(name)}}

  defp carried(_ctx, _scroll), do: :ok

  # A chain's listing leaves out what no harness carries, as its index does.
  defp listed(%Context{plane: :guest}, skills), do: Enum.filter(skills, & &1.carried)
  defp listed(_ctx, skills), do: skills

  # A scroll's name at this door: its pack and its name. A bare name is
  # refused with the sentence naming the full names it matches
  # (`Aqua.Files.Packs.bare_refusal/2`).
  defp scroll_name(ctx, name) do
    case Aqua.Files.Packs.split_name(name) do
      {:ok, pack, scroll} ->
        {:ok, pack, scroll}

      {:bare, bare} ->
        Aqua.Files.Packs.bare_refusal(Sanctum.Context.actor(ctx), bare)

      :error ->
        {:error,
         {:invalid_argument,
          "Invalid scroll name #{inspect(name)} — a scroll is named by its pack and its name, " <>
            "like mine:research, each of letters, digits, '_' and '-'"}}
    end
  end

  defp listed_entry(entry),
    do: Map.take(entry, [:name, :title, :description, :carried, :kept])

  # A pack as `aqua.skill_list` names it: its record's origin, source,
  # folder, version and switch.
  defp listed_pack(%{name: name, record: record} = pack),
    do: %{
      name: name,
      origin: pack.origin,
      source: pack.source,
      folder: record && record.folder,
      version: pack.version,
      on: pack.on
    }

  defp cut_note(file),
    do:
      "The file holds #{file.size} bytes; the first #{byte_size(file.content)} are shown, " <>
        "cut at a scroll's bound."

  # What the soul says of the crew member it runs on: its name, and while
  # that member does not supply its brain, the sentence its turn is
  # refused with (`Prima.Refusal`). A crew member says nothing of it.
  defp seat_fields(%{holder: %{state: :held}, member: member}), do: %{member: member}

  defp seat_fields(%{holder: %{state: state, name: holder}, member: member}),
    do: %{member: member, member_refusal: Prima.Refusal.message({:aqua_runs_on, state, holder})}

  defp seat_fields(_crew), do: %{}

  # The soul's tools mode, which its file holds and a crew member runs
  # under (`Aqua.Files.Agent`): answered on the soul alone.
  defp soul_fields(agent) do
    if AquaPath.soul?(agent.name),
      do: %{tools_mode: Atom.to_string(agent.tools_mode)},
      else: %{}
  end

  # The soul's own read, out of the list's per-agent errors: a soul whose
  # file the store could not give, or which does not parse, is refused
  # with that error.
  defp soul_read(errors) do
    case List.keyfind(errors, AquaPath.soul_name(), 0) do
      # A soul still holding the retired key, or a `tools` entry that
      # names no one action, is refused in the sentence that says what to
      # change, not as a store's fault.
      {_soul, :tool_policy_retired} ->
        {:error, {:conflict, Prima.AgentRef.tool_policy_retired()}}

      {_soul, {:tools_invalid_entry, entry}} ->
        {:error, {:conflict, Prima.AgentRef.tools_entry_invalid(entry)}}

      {_soul, :seat_has_brain} ->
        {:error, {:conflict, Prima.AgentRef.seat_has_brain()}}

      {_soul, reason} ->
        {:error, reason}

      nil ->
        :ok
    end
  end

  # First need: an athanor's Aqua is seeded the first time something reads
  # its agents (`Aqua.Files.Seed.ensure/1`), and only then is a fill asked
  # for, so the two never race for the athanor's claim.
  #
  # This tool is where every agent read from outside lands — the roster
  # and one agent's detail, for the console and any MCP client. The turn
  # reads the same tree in-process (`Aqua.AgentConfig.roster/1`) and hooks
  # itself the same way, so whichever reader comes first finds Aqua there.
  defp ensure_bundle(%Context{} = ctx) do
    _seeded = Aqua.Files.Seed.ensure(ctx)
    Sanctum.Provisioning.start_provisioning(ctx)
  end

  defp validate_name(name) do
    if AquaPath.valid_name?(name),
      do: :ok,
      else:
        {:error,
         {:invalid_argument, "Invalid name #{inspect(name)} — use letters, digits, '_' and '-'"}}
  end

  # One rule at this door, `Aqua.Files.Agent.check_tools/1`: the
  # grammar the file parser applies, so nothing this door admits can fail
  # to parse back. An absent argument leaves the list alone
  # (`apply_updates/2`).
  defp validate_tools(nil), do: :ok

  defp validate_tools(tools) do
    case AquaAgent.check_tools(tools) do
      :ok ->
        :ok

      {:error, {:tools_invalid_entry, entry}} ->
        {:error,
         {:invalid_argument,
          "Invalid tool #{inspect(entry)} — use \"tool.action\", \"native_search\" or " <>
            "\"server:tool\", one action an entry: list each action of a tool by name"}}

      {:error, :tools_not_a_list} ->
        {:error, {:invalid_argument, "tools must be a list"}}
    end
  end

  # A crew member is offered the soul's tools and holds none of its own:
  # a write that names some for it is refused, never dropped.
  defp no_crew_tools(name, args) do
    if not AquaPath.soul?(name) and
         Enum.any?(
           ["tools", "tools_add", "tools_remove", "tools_mode"],
           &(not is_nil(args[&1]))
         ),
       do:
         {:error,
          {:invalid_argument,
           "A crew member is offered the soul's tools and has none of its own — edit the soul's"}},
       else: :ok
  end

  # The soul's prompt is written over the version its writer read: a
  # `content` names the `expected_digest` `get` answered for it, an empty
  # prompt's included, and one without is refused, never written blind.
  # A patch of the soul's other fields names none.
  defp prompt_read(%{"content" => content} = args) when not is_nil(content) do
    if is_binary(args["expected_digest"]),
      do: :ok,
      else:
        {:error,
         {:invalid_argument,
          "aqua.update with content names expected_digest, the content_digest aqua.get " <>
            "answered for the prompt being edited"}}
  end

  defp prompt_read(_args), do: :ok

  # A crew member has no prompt (`Aqua.Files.Agent`): a write that
  # gives one is refused, never dropped, with where its words belong.
  defp no_crew_prompt(name, args) do
    if not AquaPath.soul?(name) and
         Enum.any?(["content", "expected_digest"], &(not is_nil(args[&1]))),
       do:
         {:error,
          {:invalid_argument,
           "A crew member has no prompt: the job it is handed says what to do, and how a " <>
             "kind of job is done is a scroll — write one with skill_create"}},
       else: :ok
  end

  # The soul runs on the crew member it names and has no brain of its
  # own (`Aqua.Files.Agent`): a write that gives it one is refused,
  # never dropped, with where the brain is set instead. A crew member
  # names no member.
  @seat_brain_args ~w(brain_ref program model options options_patch)

  defp no_seat_brain(name, args) do
    cond do
      AquaPath.soul?(name) and Enum.any?(@seat_brain_args, &(not is_nil(args[&1]))) ->
        {:error,
         {:invalid_argument,
          "Aqua has no brain of its own: it runs on the crew member `member` names — set " <>
            "member, and the brain, model and options on that member"}}

      not AquaPath.soul?(name) and not is_nil(args["member"]) ->
        {:error,
         {:invalid_argument, "Only Aqua has a default crew member: member is set on 'aqua' alone"}}

      true ->
        :ok
    end
  end

  # The member the soul runs on is one of the crew, as the tree holds it
  # now, and not disabled: a page drawn before may name one that is gone
  # or turned off since. One whose brain is not ready is taken.
  defp validate_member(ctx, name, %{"member" => member}) when is_binary(member) do
    if AquaPath.soul?(name) and AquaAgent.member_name?(member) do
      case AquaAgent.member_read(ctx, member) do
        {:ok, :missing} ->
          {:error, {:not_found, "crew member", member}}

        {:ok, {:ok, %{disabled: true, title: title}}} ->
          {:error, {:conflict, "#{title} is disabled: enable it before making it the default"}}

        {:ok, _held} ->
          :ok

        {:error, _} = unread ->
          unread
      end
    else
      {:error, {:invalid_argument, "member names a crew member, by its file's name"}}
    end
  end

  defp validate_member(_ctx, _name, _args), do: :ok

  # An agent names its brain once (`Aqua.Files.Agent.check_brain/1`):
  # a write that would name both a reagent and a program is refused here,
  # never landed as a file that would not parse back. On update it is the
  # agent the write makes that is judged, the fields the call leaves out
  # read from the file as it is.
  defp one_brain(agent) do
    case AquaAgent.check_brain(agent) do
      :ok ->
        :ok

      {:error, :reagent_and_program} ->
        {:error,
         {:invalid_argument,
          "An agent's brain is a reagent or a program, never both — " <>
            "give brain_ref or program, and clear the other"}}
    end
  end

  # A brain's options: named strings, integers and booleans, the kinds a
  # brain declares (`Prima.Model`). Which names and values the brain
  # takes is the brain's to say when a turn opens on it.
  defp validate_options(nil), do: :ok

  defp validate_options(options) when is_map(options) do
    if Enum.all?(options, fn {name, value} ->
         is_binary(name) and name != "" and
           (is_binary(value) or is_integer(value) or is_boolean(value))
       end),
       do: :ok,
       else: {:error, {:invalid_argument, "options are named strings, integers or booleans"}}
  end

  defp validate_options(_options), do: {:error, {:invalid_argument, "options must be an object"}}

  defp one_options_argument(%{"options" => options, "options_patch" => patch})
       when not is_nil(options) and not is_nil(patch),
       do: {:error, {:invalid_argument, "Give options or options_patch, not both"}}

  defp one_options_argument(_args), do: :ok

  # A patch's values are an option's kinds, or null to take one off.
  defp validate_options_patch(nil), do: :ok

  defp validate_options_patch(patch) when is_map(patch) do
    {cleared, set} = Enum.split_with(patch, fn {_name, value} -> is_nil(value) end)

    with :ok <- validate_options(Map.new(set)) do
      if Enum.all?(cleared, fn {name, _} -> is_binary(name) and name != "" end),
        do: :ok,
        else: {:error, {:invalid_argument, "options_patch names options by name"}}
    end
  end

  defp validate_options_patch(_patch),
    do: {:error, {:invalid_argument, "options_patch must be an object"}}

  # Applied to the options the file holds as the write lands, under the
  # rewrite's lock: only the options the patch names change.
  defp patched_options(options, nil), do: options

  defp patched_options(options, patch) do
    Enum.reduce(patch, options || %{}, fn
      {name, nil}, acc -> Map.delete(acc, name)
      {name, value}, acc -> Map.put(acc, name, value)
    end)
  end
end
