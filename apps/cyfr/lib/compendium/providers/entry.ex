# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Providers.Entry do
  @moduledoc """
  The `entry` tool of the Compendium's provider: discovery and registry
  operations on its entries, reagents and tinctures (search, inspect, pull,
  push, create, fork, list, delete, deprecate, yank, etc.). An entry of
  the athanor's own is registered as it is written: every change of its
  unit under `entries/` registers it (`Compendium.Registry`), with no step
  anyone performs.

  An entry is named by its reference, its kind's letter first
  (`Prima.EntryRef`): `r:` a reagent, `t:` a tincture, and the two may
  share a name, so every action reads the kind from the reference and
  `search`, `list` and `discover` filter on `kind`. Every row an answer
  carries names its pinned reference as `entry_ref` and its kind's letter
  as `kind`. `inspect` adds a reagent's functions, each with the JSON
  Schemas of its arguments and result (`Compendium.Entry`). Nothing
  here filters on what a reagent exports or knows a model: the Compendium
  lists, and its callers choose.
  """

  require Logger

  alias Sanctum.Context
  alias Compendium.OCI.Errors
  alias Compendium.Registry
  alias Compendium.Providers.Shared

  # ============================================================================
  # Tool Handlers - Action-based dispatch
  # ============================================================================

  # How every action names an entry, and the kind argument's meaning.
  @reference_doc "An entry's reference, kind:publisher.name:version, its kind r for a " <>
                   "reagent or t for a tincture (e.g. r:moonmoon69.airtable:0.1.0). Use the " <>
                   "entry_ref value from search/list results. For status, omit it for a " <>
                   "whole-athanor overview (each entry's provenance, and what CYFR ships " <>
                   "that is not held here)."
  @kind_doc "An entry's kind: r for a reagent, t for a tincture (required for create; a " <>
              "filter for search, list and discover)"
  @embeddable_doc "Only the reagents of this athanor that another reagent may embed as a " <>
                    "library: one that asks for nothing and imports only WASI 0.2"

  @doc false
  # The tool's wire definition — schema and access annotations beside the
  # handler they gate; Compendium.Provider assembles its roster from these.
  def definition do
    alias Prima.{Arg, Operation}

    Operation.tool(
      [
        Operation.new(
          "entry",
          "search",
          "Search entries",
          [
            Arg.new("query", :string, description: "Search query (search action)"),
            Arg.new("kind", :string, description: @kind_doc, enum: Prima.EntryRef.kinds()),
            Arg.new("embeddable", :boolean, description: @embeddable_doc),
            Arg.new("category", :string, description: "Filter by category (search action)"),
            Arg.new("tags", {:array, Arg.new(nil, :string)},
              description: "Filter by tags, AND logic (search action)"
            ),
            Arg.new("license", :string,
              description: "Filter by license, SPDX identifier (search action)"
            ),
            Arg.new("limit", :integer,
              description: "Maximum results to return (search action)",
              default: 20,
              min: 1
            ),
            Arg.new("source", :string,
              description:
                "Search scope: 'local' (skip remote), 'remote' (remote only), 'all' (default, both)",
              enum: ["local", "remote", "all"]
            )
          ],
          kind: :read,
          planes: [:external, :in_chain],
          answers: search_answers()
        ),
        Operation.new(
          "entry",
          "inspect",
          "Inspect an entry",
          [
            Arg.new("reference", :string,
              required: true,
              description: @reference_doc
            ),
            Arg.new("include_readme", :boolean,
              description: "Include README.md content in inspect result (default false)"
            )
          ],
          kind: :read,
          planes: [:external, :in_chain],
          recovery: :replay_safe,
          answers: inspect_answers()
        ),
        # Signature verification follows the server's require_signed_pulls
        # setting and is rechecked at execution.
        Operation.new(
          "entry",
          "pull",
          "Pull an entry",
          [
            Arg.new("reference", :string,
              required: true,
              description: @reference_doc
            ),
            Arg.new("progress_id", :string,
              description: "Correlation ID for transfer progress events"
            )
          ],
          kind: :write,
          planes: [:external, :in_chain],
          permission: :entry_manage,
          answers: pull_answers()
        ),
        Operation.new(
          "entry",
          "push",
          "Push an entry",
          [
            Arg.new("reference", :string,
              required: true,
              description: @reference_doc
            ),
            Arg.new("registry", :string,
              description: "OCI registry hostname for push (e.g., ghcr.io)"
            ),
            Arg.new("progress_id", :string,
              description: "Correlation ID for transfer progress events"
            )
          ],
          kind: :write,
          planes: [:external],
          # A push goes out as the person who triggered it, under a
          # namespace they hold; an API key is an athanor's credential and
          # is nobody's publisher, so the gate admits a signed-in session
          # alone and discovery shows a key nothing it cannot run.
          consent: :interactive,
          permission: :entry_manage,
          answers: [push_answer()]
        ),
        Operation.new("entry", "categories", "Entry categories", [],
          kind: :read,
          planes: [:external, :in_chain],
          answers: [categories_answer()]
        ),
        Operation.new(
          "entry",
          "get_blob",
          "Get a reagent's bytes",
          [
            Arg.new("digest", :string,
              required: true,
              description: "A reagent's digest (get_blob action)"
            )
          ],
          kind: :read,
          planes: [:external, :in_chain],
          permission: :entry_read,
          answers: [blob_answer()]
        ),
        Operation.new(
          "entry",
          "discover",
          "Discover entries",
          [
            Arg.new("namespace", :string,
              description: "Publisher namespace filter (discover action)"
            ),
            Arg.new("kind", :string, description: @kind_doc, enum: Prima.EntryRef.kinds())
          ],
          kind: :read,
          planes: [:external, :in_chain],
          permission: :entry_read,
          answers: [discover_answer()]
        ),
        Operation.new(
          "entry",
          "list",
          "List entries",
          [
            Arg.new("kind", :string, description: @kind_doc, enum: Prima.EntryRef.kinds()),
            Arg.new("embeddable", :boolean, description: @embeddable_doc),
            Arg.new("limit", :integer,
              description: "Maximum results to return; more than 1000 is taken as 1000",
              default: 1000,
              min: 1
            )
          ],
          kind: :read,
          planes: [:external, :in_chain],
          recovery: :replay_safe,
          answers: [listing_answer()]
        ),
        Operation.new(
          "entry",
          "status",
          "An entry's status",
          [
            Arg.new("reference", :string, description: @reference_doc)
          ],
          kind: :read,
          planes: [:external, :in_chain],
          answers: status_answers()
        ),
        Operation.new(
          "entry",
          "delete",
          "Delete an entry",
          [
            Arg.new("reference", :string,
              required: true,
              description: @reference_doc
            ),
            Arg.new(
              "shown",
              {:record,
               [
                 Arg.new("registrations", {:array, Arg.new(nil, :string)},
                   required: true,
                   description: "The ids of the schedules, feeds and webhooks it showed."
                 ),
                 Arg.new("answers", :boolean,
                   required: true,
                   description:
                     "Whether it showed the last version of the name, whose standing " <>
                       "answers are forgotten with it."
                 ),
                 Arg.new("shares", :string,
                   description:
                     "The shares digest it answered, when it named a tincture's shares " <>
                       "(absent: it showed none). The removal is refused as changed " <>
                       "unless the shares stand exactly as shown."
                 )
               ]},
              required: true,
              description:
                "What the person was shown goes with the entry (read it with " <>
                  "action=removal first): only those registrations are taken, and the " <>
                  "standing answers are forgotten only when `answers` is true and no version of " <>
                  "the name remains."
            )
          ],
          kind: :destructive,
          planes: [:external],
          permission: :entry_manage,
          answers: [deleted_answer()]
        ),
        Operation.new(
          "entry",
          "removal",
          "What deleting an entry takes",
          [
            Arg.new("reference", :string,
              required: true,
              description: @reference_doc
            )
          ],
          kind: :read,
          planes: [:external],
          permission: :entry_manage,
          answers: [preview_answer()]
        ),
        # Reverts a bundled entry's local edits to exactly what the
        # release shipped — destructive to the edits, mirror of aqua.reset.
        # Its words are the one sentence every page and the command line
        # show of it, and its answer names what it replaced.
        Operation.new(
          "entry",
          "reset",
          "Reset an entry",
          [
            Arg.new("reference", :string,
              required: true,
              description: @reference_doc
            )
          ],
          kind: :destructive,
          planes: [:external],
          permission: :entry_manage,
          destroys: "reference",
          words: %{
            title: "Reset",
            sentence: "Your changes to it are lost.",
            labels: [{"replaced", "Replaced"}]
          },
          answers: [reset_answer()]
        ),
        Operation.new(
          "entry",
          "create",
          "Create an entry",
          [
            Arg.new("name", :string,
              required: true,
              description: "Entry name, lowercase alphanumeric with hyphens (create/fork action)"
            ),
            Arg.new("kind", :string,
              required: true,
              description: @kind_doc,
              enum: Prima.EntryRef.kinds()
            ),
            Arg.new("version", :string,
              description: "Semver version (create/fork action)",
              default: "0.1.0"
            ),
            Arg.new("template", :string,
              description:
                "Scaffold template (a tincture only): vanilla HTML/JS/CSS, Vite, or React on " <>
                  "Vite; the built two ship the lockfile their build installs from. Omit for " <>
                  "vanilla.",
              enum: Enum.map(Compendium.tincture_templates(), & &1.name)
            )
          ],
          kind: :write,
          planes: [:external, :in_chain],
          permission: :entry_manage,
          answers: [created_answer()]
        ),
        Operation.new(
          "entry",
          "fork",
          "Fork an entry",
          [
            Arg.new("reference", :string,
              required: true,
              description: @reference_doc
            ),
            Arg.new("name", :string,
              description: "Entry name, lowercase alphanumeric with hyphens (create/fork action)"
            ),
            Arg.new("version", :string, description: "Semver version (create/fork action)")
          ],
          kind: :write,
          planes: [:external, :in_chain],
          permission: :entry_manage,
          answers: [forked_answer()]
        ),
        # deprecate and yank carry :entry_manage like every sibling
        # mutation; the handlers' namespace-bearer check is the
        # registry-identity check beside it. Like a push, each is a
        # person's act under a namespace they hold: an API key is an
        # athanor's credential and nobody's publisher, so the gate admits
        # a signed-in session alone (`consent: :interactive`).
        Operation.new(
          "entry",
          "deprecate",
          "Deprecate an entry",
          [
            Arg.new("reference", :string,
              required: true,
              description: @reference_doc
            ),
            Arg.new("reason", :string,
              required: true,
              description:
                "Human-readable explanation surfaced to pullers (deprecate/yank). Required for deprecate; optional for yank. Max 256 chars."
            )
          ],
          kind: :destructive,
          consent: :interactive,
          planes: [:external, :in_chain],
          permission: :entry_manage,
          answers: [registry_answer()]
        ),
        Operation.new(
          "entry",
          "yank",
          "Yank an entry",
          [
            Arg.new("reference", :string,
              required: true,
              description: @reference_doc
            ),
            Arg.new("reason", :string,
              description:
                "Human-readable explanation surfaced to pullers (deprecate/yank). Required for deprecate; optional for yank. Max 256 chars."
            )
          ],
          kind: :destructive,
          consent: :interactive,
          planes: [:external, :in_chain],
          permission: :entry_manage,
          answers: [registry_answer()]
        ),
        # The admission of an MCP `resources/read` of a compendium:// URI
        # (`Compendium.Provider.resource_templates/0`): the gate decides it
        # like any other read, and the handler serves it.
        Operation.new(
          "entry",
          "read_resource",
          "Read a compendium:// resource",
          [
            Arg.new("uri", :string,
              required: true,
              description:
                "compendium://entries/{reference} for an entry's metadata, or compendium://assets/{reference}/{path} for one of its files"
            )
          ],
          kind: :read,
          planes: [:external],
          permission: :entry_read,
          recovery: :replay_safe,
          resource_schemes: ["compendium"],
          answers: resource_answers()
        )
      ],
      description:
        Prima.Glossary.sentence(:entry) <>
          " " <>
          Prima.Glossary.sentence(:reference) <>
          " Discovery and registry operations. Search/list results include an entry_ref " <>
          "field (format: kind:publisher.name:version, e.g. r:moonmoon69.airtable:0.1.0) " <>
          "usable directly as the reference argument for pull and inspect. Inspect lists a " <>
          "reagent's functions, each with the JSON Schemas of its arguments and result.",
      title: "Entry"
    )
  end

  # ============================================================================
  # What each action answers
  # ============================================================================

  # Each success as its handler builds it (`Prima.Operation`'s `answers`).
  # No word of an entry names an action: a view of the tool shows these to
  # a caller shown only some of its actions. A manifest, a reagent's
  # functions document and a registry's own values are theirs, so `:json`.

  # A field always present unless `opts` say otherwise.
  defp text(name, opts \\ []),
    do: Prima.Arg.new(name, :string, Keyword.merge([required: true], opts))

  defp strings(name, opts \\ []),
    do:
      Prima.Arg.new(
        name,
        {:array, Prima.Arg.new(nil, :string)},
        Keyword.merge([required: true], opts)
      )

  defp record(name, fields, opts), do: Prima.Arg.new(name, {:record, fields}, opts)

  defp rows(name, fields, opts),
    do: Prima.Arg.new(name, {:array, Prima.Arg.new(nil, {:record, fields})}, opts)

  # A row of this athanor's registry as `Compendium.Registry` answers it:
  # every column of `Arca.Schemas.Entry`, its JSON columns decoded, and
  # its pinned reference.
  defp row_fields do
    [
      text("id"),
      text("name"),
      text("version"),
      text("kind", enum: Prima.EntryRef.kinds(), description: "r a reagent, t a tincture"),
      text("entry_ref", description: "Its pinned reference, kind:publisher.name:version"),
      text("description"),
      Prima.Arg.new("tags", {:array, Prima.Arg.new(nil, :json)},
        required: true,
        description: "Its tags, as its manifest gives them"
      ),
      text("category", nullable: true),
      text("license", nullable: true),
      text("digest"),
      text("release_digest"),
      Prima.Arg.new("size", :integer, required: true),
      Prima.Arg.new("exports", :json, required: true, description: "Null for a tincture"),
      Prima.Arg.new("functions", :json,
        required: true,
        description: "A reagent's functions document, null for a tincture"
      ),
      Prima.Arg.new("imports", :json,
        required: true,
        description: "A reagent's top-level import names, null for a tincture"
      ),
      Prima.Arg.new("manifest", :json,
        required: true,
        description: "Its manifest as stored, its text when it does not decode"
      ),
      text("publisher"),
      text("publisher_id", nullable: true),
      text("source", enum: Prima.EntrySource.values()),
      Prima.Arg.new("signature_verified", :boolean, required: true),
      text("signer_identity", nullable: true),
      text("signer_issuer", nullable: true),
      text("athanor_id"),
      text("inserted_at", description: "ISO 8601"),
      text("updated_at", description: "ISO 8601")
    ]
  end

  # The fields a configured registry's row carries, each the registry's own
  # value and each only when the registry sent it.
  defp registry_row_fields,
    do: Enum.map(Compendium.Registry.Client.row_fields(), &Prima.Arg.new(&1, :json))

  # A row of a search: this athanor's row, the registry's, or a merge of
  # the two annotated with the registry's versions. A field the registry's
  # row can carry holds its value, so it is `:json`; the rest are this
  # athanor's alone, each optional since the registry's row lacks them.
  defp search_row_fields do
    registry_fields = Compendium.Registry.Client.row_fields()

    local_only =
      row_fields()
      |> Enum.reject(&(&1.name in registry_fields))
      |> Enum.map(&%{&1 | required: false})

    registry_row_fields() ++
      local_only ++
      [
        Prima.Arg.new("local_version", :string,
          nullable: true,
          description: "The newest version held here, null when none is"
        ),
        Prima.Arg.new("remote_latest", :json, description: "The registry's newest version"),
        Prima.Arg.new("update_available", :boolean,
          description:
            "Whether the registry names a version newer than the newest held here; " <>
              "false when none is held or the registry names no version"
        ),
        strings("held_versions",
          description:
            "Of the versions this row offers (its own and remote_versions), those held " <>
              "here, newest first; for a row that offers none, the newest held, if any"
        ),
        Prima.Arg.new("remote_versions", {:array, Prima.Arg.new(nil, :json)},
          description: "Every version the registry answered"
        )
      ]
  end

  # What CYFR ships that this athanor does not hold
  # (`Compendium.Provenance.offers/1`), apart from the rows of what it
  # does: `list`, `search` and the status overview answer it alike.
  defp offered_rows do
    rows(
      "offered",
      [
        text("entry_ref", description: "Its reference; pulling it installs it"),
        text("kind", enum: Prima.EntryRef.kinds(), description: "r a reagent, t a tincture"),
        text("publisher"),
        text("name"),
        text("version"),
        text("held",
          nullable: true,
          description: "The newest version installed here, null when none is"
        ),
        text("description"),
        Prima.Arg.new("canvas", :boolean,
          required: true,
          description: "Whether it is a tincture that is a canvas"
        )
      ],
      required: true,
      description:
        "Entries that come with CYFR and are not installed here: a name this athanor " <>
          "lacks, or a newer version of one it holds. Pulling its entry_ref installs one"
    )
  end

  defp search_answers do
    entries = fn -> rows("entries", search_row_fields(), required: true) end
    total = fn -> Prima.Arg.new("total", :integer, required: true) end

    [
      record("results", [entries.(), total.(), offered_rows()],
        description:
          "Rows of one place: this athanor's when source is local or embeddable is true, " <>
            "the registry's when source is remote"
      ),
      record(
        "merged",
        [
          entries.(),
          total.(),
          offered_rows(),
          Prima.Arg.new("local_count", :integer, required: true),
          Prima.Arg.new("remote_count", :integer, required: true)
        ],
        description: "Source all, the registry answering: this athanor's rows beside its own"
      ),
      record(
        "incomplete",
        [
          entries.(),
          total.(),
          offered_rows(),
          Prima.Arg.new("incomplete", :boolean, required: true, example: true),
          text("registry_error", description: "Why the registry's rows are missing"),
          text("note")
        ],
        description:
          "The registry did not answer, or answered rows CYFR cannot read, which are left " <>
            "out: this athanor's rows alone, or none, beside what the registry answered " <>
            "that CYFR can read"
      )
    ]
  end

  # A dependency node of `Compendium.DependencyResolver.resolve_tree/3`,
  # typed to its first level: its children are nodes of the same shape.
  defp dependency_fields do
    [
      text("dependency_ref"),
      text("dep_kind", enum: Prima.EntryRef.kinds()),
      text("dep_namespace"),
      text("dep_name"),
      text("dep_version", nullable: true),
      Prima.Arg.new("optional", :boolean, required: true),
      Prima.Arg.new("reason", :json, required: true, description: "As its dependent declares it"),
      Prima.Arg.new("cycle", :boolean, required: true),
      Prima.Arg.new("children", {:array, Prima.Arg.new(nil, :json)},
        required: true,
        description: "Its own dependencies, each a node of this shape"
      )
    ]
  end

  # A success that may carry groups of fields, each group answered on a
  # branch of its own: one entry per combination of the groups, requiring
  # what its branches always carry and declaring nothing they never do.
  # Each group is its choices, `{suffix, sentence, fields}`, the absent
  # one's suffix "". A combination is named by the base and its suffixes,
  # the base `entry` giving way to the first suffix.
  defp variants({name, sentence, fields}, groups) do
    groups
    |> Enum.reduce([{name, [sentence], fields}], fn choices, built ->
      for {name, said, fields} <- built, {suffix, sentence, more} <- choices do
        {join_name(name, suffix), said ++ [sentence], fields ++ more}
      end
    end)
    |> Enum.map(fn {name, said, fields} ->
      record(name, fields, description: Enum.join(said, "; "))
    end)
  end

  defp join_name(name, ""), do: name
  defp join_name("entry", suffix), do: suffix
  defp join_name(name, suffix), do: name <> "_" <> suffix

  defp inspect_answers do
    resolved = [
      {"", "asked by its pinned reference", []},
      {"resolved", "asked by another reference that resolved to it, a versionless one",
       [
         text("resolved_from", description: "The reference as asked")
       ]}
    ]

    readme = [
      {"", "include_readme not true", []},
      {"with_readme", "include_readme true",
       [
         text("readme", nullable: true, description: "Its README.md, null when it has none")
       ]}
    ]

    dependencies = [
      rows("dependencies", dependency_fields(), required: true),
      Prima.Arg.new("has_dynamic", :boolean, required: true),
      Prima.Arg.new("all_satisfied", :boolean, required: true),
      strings("missing", description: "Required dependencies not installed here"),
      strings("optional_missing", description: "Optional dependencies not installed here")
    ]

    variants(
      {"entry", "An entry whose manifest declares no dependencies", row_fields()},
      [resolved, readme]
    ) ++
      variants(
        {"with_dependencies", "An entry whose manifest declares dependencies, with their tree",
         row_fields() ++ dependencies},
        [resolved, readme]
      )
  end

  defp pull_answers do
    landed = [text("status", enum: ["pulled"]), text("entry_ref")]

    registry =
      landed ++
        [
          text("digest"),
          text("manifest_digest"),
          Prima.Arg.new("size", :integer, required: true),
          text("kind", enum: Prima.EntryRef.kinds()),
          text("source", enum: [Compendium.Source.oci()])
        ]

    warned = [
      {"", "with nothing to warn of", []},
      {"warned", "with what to know before relying on it",
       [
         text("warning",
           description:
             "That its cached manifest may be stale, or that its publisher deprecated or yanked it, with their reason"
         )
       ]}
    ]

    [
      record("shipped", landed,
        description: "A reference of the local namespace: the version CYFR ships, copied"
      )
    ] ++
      variants(
        {"registry", "From the registry, its manifest declaring no dependencies", registry},
        [warned]
      ) ++
      variants(
        {"with_dependencies", "From the registry, with what its manifest's dependencies took",
         registry ++
           [
             strings("pulled_dependencies"),
             strings("failed_pulls",
               description: "Missing dependencies that could not be fetched"
             ),
             strings("optional_missing")
           ]},
        [warned]
      )
  end

  defp push_answer do
    record(
      "receipt",
      [
        text("status", enum: ["pushed"]),
        text("oci_reference"),
        text("entry_ref"),
        text("manifest_digest"),
        text("registry")
      ],
      description: "Where the entry was published"
    )
  end

  defp categories_answer do
    record(
      "roster",
      [rows("categories", [text("name"), text("description")], required: true, min: 1)],
      description: "The suggested values of a manifest's category"
    )
  end

  defp blob_answer do
    record("blob", [text("bytes", description: "Base64"), text("digest")],
      description: "A reagent's component"
    )
  end

  defp discover_answer do
    record(
      "listing",
      [
        text("registry", description: "The registry asked"),
        rows("entries", registry_row_fields(), required: true),
        Prima.Arg.new("total", :integer, required: true)
      ],
      description: "The configured registry's rows"
    )
  end

  defp listing_answer do
    listed =
      row_fields() ++
        [
          text("provenance", enum: ["bundled", "user", "remote"]),
          text("forked_from", nullable: true),
          Prima.Arg.new("upstream_superseded", :boolean, required: true)
        ]

    record(
      "rows",
      [
        rows("entries", listed, required: true),
        Prima.Arg.new("total", :integer, required: true),
        offered_rows()
      ],
      description:
        "What this athanor holds, each with its provenance, and what it is offered of " <>
          "what CYFR ships"
    )
  end

  defp status_answers do
    drift = fn value ->
      text("drift",
        enum: ["pristine", "modified"],
        example: value,
        description: "How a copy CYFR ships differs from what it shipped"
      )
    end

    # Each branch's provenance is one the branch answers.
    provenance = fn value ->
      text("provenance",
        enum: ["bundled", "bundled_modified", "user", "remote"],
        example: value
      )
    end

    drifts = [
      {"", "nothing CYFR ships backs it (provenance user or remote)", [provenance.("user")]},
      {"pristine", "a copy CYFR ships, unedited", [provenance.("bundled"), drift.("pristine")]},
      {"modified", "a copy CYFR ships, edited",
       [
         provenance.("bundled_modified"),
         drift.("modified"),
         record("diff", [strings("added"), strings("removed"), strings("changed")],
           required: true,
           description: "The paths the edits changed"
         )
       ]}
    ]

    lineage = [
      {"", "its manifest names no entry it was copied from", []},
      {"lineage", "its manifest names the entry it was copied from",
       [
         text("forked_from", description: "The entry it was copied from"),
         Prima.Arg.new("upstream_superseded", :boolean,
           required: true,
           description: "Whether a newer version of that entry is here"
         )
       ]}
    ]

    variants(
      {"entry", "A reference given: that entry's provenance",
       [
         text("reference"),
         strings("shipped_versions", description: "Newest first")
       ]},
      [drifts, lineage]
    ) ++
      [
        record(
          "overview",
          [
            rows(
              "entries",
              [
                text("reference"),
                text("provenance", enum: ["bundled", "user", "remote"]),
                text("forked_from", nullable: true),
                Prima.Arg.new("upstream_superseded", :boolean, required: true)
              ],
              required: true
            ),
            offered_rows(),
            record(
              "counts",
              [
                Prima.Arg.new("bundled", :integer, required: true),
                Prima.Arg.new("user", :integer, required: true),
                Prima.Arg.new("remote", :integer, required: true)
              ],
              required: true
            )
          ],
          description: "No reference: every entry of the athanor"
        )
      ]
  end

  # A registration as `Compendium.Cascade` names it.
  defp registration_kinds, do: Arca.CronSchedule.kinds() ++ ["webhook", "share"]

  defp deleted_answer do
    record(
      "receipt",
      [
        text("status", enum: ["deleted"]),
        text("reference"),
        rows("removed_with", [text("kind", enum: registration_kinds()), text("name")],
          required: true,
          description: "What went with it"
        ),
        Prima.Arg.new("answers_forgotten", :integer,
          required: true,
          min: 0,
          example: 1,
          description: "How many standing answers given for it were forgotten"
        )
      ],
      description: "The entry removed"
    )
  end

  defp preview_answer do
    record(
      "preview",
      [
        Prima.Arg.new("last", :boolean,
          required: true,
          description: "Whether no other version of the name remains"
        ),
        rows("related", [text("id"), text("kind", enum: registration_kinds()), text("name")],
          required: true,
          description: "What would go with it"
        ),
        strings("sentences",
          description:
            "What a person is told goes beside the release and its files, none when nothing does"
        ),
        text("shares",
          nullable: true,
          description: "The digest of a tincture's shares, null when none are bound"
        )
      ],
      description: "What deleting the entry would take"
    )
  end

  defp reset_answer do
    record(
      "receipt",
      [text("status", enum: ["reset"]), text("reference"), text("replaced")],
      description: "The copy replaced"
    )
  end

  defp created_answer do
    record(
      "entry",
      [
        text("status", enum: ["created"]),
        text("reference"),
        strings("files", min: 1, description: "In write order"),
        strings("next_steps", min: 1)
      ],
      description: "The entry scaffolded"
    )
  end

  defp forked_answer do
    record(
      "entry",
      [
        text("status", enum: ["forked"]),
        text("reference"),
        text("forked_from"),
        strings("files", min: 1),
        strings("next_steps", min: 1)
      ],
      description: "The copy made under the local namespace"
    )
  end

  defp registry_answer,
    do: Prima.Arg.new("registry", :json, description: "The registry's own answer")

  defp resource_answers do
    mime = fn example ->
      text("mimeType", enum: [Prima.MediaType.json(), Prima.MediaType.binary()], example: example)
    end

    [
      record(
        "metadata",
        [text("content", description: "The entry's row as JSON"), mime.(Prima.MediaType.json())],
        description: "A compendium://entries/ URI"
      ),
      record(
        "asset",
        [
          text("content", description: "The file's bytes, base64"),
          mime.(Prima.MediaType.binary())
        ],
        description: "A compendium://assets/ URI"
      )
    ]
  end

  # Search action - search for entries. Searches the local registry and,
  # unless the caller restricts to source: "local", augments with the
  # configured registry's REST API (cyfr.run by default), merging results.
  # What CYFR ships and the athanor lacks is searched beside them, from the
  # seed and never the network, and answered apart (`offered`).
  def handle(%Context{} = ctx, %{"action" => "search"} = args) do
    filters = %{
      query: args["query"],
      kind: args["kind"],
      category: args["category"],
      tags: args["tags"],
      license: args["license"],
      embeddable: args["embeddable"] == true,
      limit: min(args["limit"] || 20, 1000)
    }

    # A library is embedded only from the caller's own athanor, so an
    # embeddable search reads no other registry.
    source = if filters.embeddable, do: "local", else: args["source"] || "all"

    local_result = if source != "remote", do: Registry.search(ctx, filters), else: nil

    # The store's own refusal (`:database_error`) leaves as it is, in the
    # closed table's words; only an answer is merged with the registry's.
    case local_result do
      {:error, :projection_unavailable} ->
        index_unavailable()

      {:error, _} = refused ->
        refused

      _answered ->
        # A search of the registry alone asks for nothing CYFR ships.
        with {:ok, offered} <- if(source == "remote", do: {:ok, []}, else: offered(ctx, filters)),
             {:ok, answer} <- search_with(filters, source, local_result),
             {:ok, answer} <- ctx |> with_holdings(answer) |> searched() do
          {:ok, Map.put(answer, :offered, Enum.take(offered, filters.limit))}
        end
    end
  end

  # Inspect action - delegates to Compendium.Entry.inspect_entry/2
  def handle(
        %Context{} = ctx,
        %{"action" => "inspect", "reference" => reference} = args
      ) do
    case Compendium.Entry.inspect_entry(ctx, reference) do
      {:ok, result} ->
        result =
          if args["include_readme"] == true do
            readme = read_entry_readme(ctx, reference)
            Map.put(result, "readme", readme)
          else
            result
          end

        {:ok, result}

      error ->
        error
    end
  end

  # Pull action - pull an entry from a registry (local or OCI). A ref with
  # no version takes the newest the source offers (the registry's newest
  # release tag, the seed's newest shipped version), never the version
  # already installed.
  def handle(%Context{} = ctx, %{"action" => "pull", "reference" => reference} = args) do
    progress_id = args["progress_id"]

    oci_reference =
      cond do
        Compendium.OCI.Reference.oci_ref?(reference) -> {:ok, reference}
        shipped_ref?(reference) -> :shipped
        true -> Compendium.Pull.oci_reference_for(reference)
      end

    case oci_reference do
      # A `local` ref names what the server ships: the pull copies the
      # shipped version from the seed rather than dialling a registry.
      :shipped ->
        broadcast_progress(ctx, progress_id, :pulling, "Copying shipped #{reference}...")

        case Compendium.Provisioning.install_shipped(ctx, reference) do
          {:ok, res} ->
            broadcast_progress(ctx, progress_id, :complete, "Pulled #{res.entry_ref}")
            broadcast_entries_changed(ctx)
            {:ok, res}

          {:error, :not_owner} = refused ->
            broadcast_progress(ctx, progress_id, :error, "Pull failed")
            refused

          {:error, reason} ->
            broadcast_progress(ctx, progress_id, :error, "Pull failed")
            {:error, shipped_pull_error(reference, reason)}
        end

      {:ok, ref} ->
        broadcast_progress(ctx, progress_id, :pulling, "Pulling #{ref}...")
        result = do_oci_pull(ctx, ref)

        case result do
          {:ok, res} ->
            broadcast_progress(
              ctx,
              progress_id,
              :complete,
              "Pulled #{res[:entry_ref] || ref}"
            )

            broadcast_entries_changed(ctx)

          {:error, reason} ->
            Logger.error(
              "[Compendium.Providers.Entry] Pull failed: #{Prima.Refusal.log_text(reason)}"
            )

            broadcast_progress(ctx, progress_id, :error, "Pull failed")
        end

        result

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Push action — upload an already-registered local entry to an OCI
  # registry. The gate admitted a signed-in session (`consent: :interactive`).
  def handle(%Context{} = ctx, %{"action" => "push", "reference" => reference} = args) do
    registry = args["registry"] || default_registry()
    progress_id = args["progress_id"]

    case Prima.EntryRef.parse(reference) do
      {:ok, %{version: nil}} ->
        {:error,
         {:invalid_argument, "Version is required for pushing. Example: r:local.name:1.0.0"}}

      {:ok, cref} ->
        with :ok <- refuse_non_local_push(cref),
             :ok <- Compendium.RegistryHost.validate_host(registry) do
          # `local` refs are remapped to the caller's claimed personal
          # namespace inside `OCI.Client.push` (via resolve_push_publisher),
          # which returns a precise error if no namespace is claimed. No
          # literal-"local" credential pre-check here — there is no push
          # token for "local"; the token belongs to the resolved namespace.
          broadcast_progress(
            ctx,
            progress_id,
            :pushing,
            "Pushing #{reference} to #{registry}..."
          )

          case Compendium.OCI.Client.push(ctx, reference, registry) do
            {:ok, result} ->
              broadcast_progress(
                ctx,
                progress_id,
                :complete,
                "Pushed #{result[:oci_reference] || reference}"
              )

              record_push(ctx, reference, result)
              {:ok, result}

            {:error, reason} ->
              Logger.error("[Compendium.Providers.Entry] Push failed: #{inspect(reason)}")
              broadcast_progress(ctx, progress_id, :error, "Push failed")
              {:error, reason}
          end
        end

      {:error, reason} ->
        {:error, {:invalid_argument, "Invalid reference: #{reason}"}}
    end
  end

  # Create action - scaffold a new reagent or tincture
  def handle(%Context{} = ctx, %{"action" => "create"} = args) do
    name = args["name"]
    kind = args["kind"]
    version = args["version"] || "0.1.0"
    template = args["template"]

    result = Compendium.Scaffold.create(ctx, name, kind, version, template: template)

    case result do
      {:ok, _} -> broadcast_entries_changed(ctx)
      _ -> :ok
    end

    result
  end

  # List action - list every installed entry (local-only, no remote search)
  def handle(%Context{} = ctx, %{"action" => "list"} = args) do
    # First need, like the agent roster: an athanor nobody has opened starts
    # filling from here. The listing does not wait for it and answers the
    # rows that exist, so a bare athanor lists nothing until the scan that
    # registers its bundle lands.
    Sanctum.Provisioning.start_provisioning(ctx)

    filters = %{
      kind: args["kind"],
      embeddable: args["embeddable"] == true,
      limit: min(args["limit"] || 1000, 1000)
    }

    # The one data path the Compendium page consumes: every row carries
    # its provenance, and what is offered comes with them, so the UI needs
    # no second call.
    with {:ok, result} <- Registry.search(ctx, filters),
         {:ok, annotated} <- Compendium.Provenance.annotate(ctx, result.entries),
         {:ok, offered} <- offered(ctx, filters) do
      entries =
        Enum.map(annotated, fn annotation ->
          annotation.entry
          |> Map.put(:provenance, Compendium.Provenance.label(annotation.provenance))
          |> Map.put(:forked_from, annotation.forked_from)
          |> Map.put(:upstream_superseded, annotation.upstream_superseded)
        end)

      listed = enrich_tincture_media(ctx, %{result | entries: entries})
      {:ok, Map.put(listed, :offered, offered)}
    else
      {:error, :projection_unavailable} ->
        index_unavailable()

      {:error, {:unavailable, _what}} = unread ->
        unread

      {:error, reason} ->
        Logger.error("[Compendium.Providers.Entry] entry.list failed: #{inspect(reason)}")
        {:error, "Failed to list entries"}
    end
  end

  # Delete action - delete an entry from the registry, of the reference's
  # kind alone
  def handle(%Context{} = ctx, %{"action" => "delete", "reference" => reference} = args) do
    case Prima.EntryRef.parse(reference) do
      {:ok, %{version: nil} = cref} ->
        # Check if name is even valid before giving version error
        case Prima.EntryRef.validate_name(cref.name) do
          :ok ->
            {:error,
             {:invalid_argument, "Version is required for deletion. Example: r:local.name:1.0.0"}}

          {:error, reason} ->
            {:error, {:invalid_argument, "Invalid reference: #{reason}"}}
        end

      {:ok, cref} ->
        %{"registrations" => ids, "answers" => answers} = sent = args["shown"]
        shown = %{registrations: ids, answers: answers, shares: sent["shares"]}

        case Registry.delete(ctx, cref.name, cref.version, cref.namespace, cref.kind, shown) do
          # A name's last version takes its schedules, feeds and webhooks
          # with it, and the answer names each (`Compendium.Cascade`).
          {:ok, %{removed_with: removed_with, answers_forgotten: forgotten}} ->
            broadcast_entries_changed(ctx)

            {:ok,
             %{
               status: "deleted",
               reference: reference,
               removed_with: removed_with,
               answers_forgotten: forgotten
             }}

          {:error, reason} when reason in [:not_found, :bundled] ->
            not_removable(reference, reason)

          {:error, :projection_unavailable} ->
            index_unavailable()

          # This member's slot is not live: nothing was removed, and the
          # refusal reads as itself.
          {:error, :not_owner} = refused ->
            refused

          # The shares changed since the card: nothing went, and the
          # removal read again names them as they stand.
          {:error, :shares_changed} ->
            {:error,
             {:conflict,
              "#{reference}'s shares changed since you were shown them, so nothing was " <>
                "removed. Ask again to see what goes with it now."}}

          {:error, {:unshare_failed, reason}} ->
            Logger.error("[Compendium.Providers.Entry] entry.delete unshare: #{inspect(reason)}")

            {:error,
             "#{reference} was not removed: its shares could not be revoked, so it and " <>
               "everything with it stay as they were."}

          {:error, {:registrations_kept, taken, kept}} ->
            {:error,
             "#{reference} was not removed: " <>
               Enum.map_join(kept, "; ", &"#{&1.what} could not be removed (#{&1.why})") <>
               ". " <> went(taken) <> "It stays, with what is left; ask again to finish."}

          {:error, {:files_kept, taken, reason}} ->
            Logger.error("[Compendium.Providers.Entry] entry.delete files: #{inspect(reason)}")

            {:error,
             "#{reference} was not removed: #{failed_removal(reason)}. " <>
               went(taken) <> "It stays; ask again to finish."}

          # The files went, so it no longer runs; its row goes when the
          # registry next reconciles, and a second press clears the rest.
          {:error, {:row_kept, taken, reason}} ->
            Logger.error("[Compendium.Providers.Entry] entry.delete row: #{inspect(reason)}")

            {:error,
             "#{reference}'s files were deleted, so it no longer runs, but its row in " <>
               "the registry could not be deleted. " <>
               went(taken) <>
               "Ask again to finish: its standing answers are forgotten then."}

          {:error, reason} ->
            Logger.error("[Compendium.Providers.Entry] entry.delete failed: #{inspect(reason)}")

            {:error, "Failed to delete #{reference}"}
        end

      {:error, reason} ->
        {:error, {:invalid_argument, "Invalid reference: #{reason}"}}
    end
  end

  # Removal action - what deleting the release would take with it and the
  # sentences that say so, read before the person confirms; the delete
  # sends back what was shown and takes only that (`Compendium.Cascade`).
  def handle(%Context{} = ctx, %{"action" => "removal", "reference" => reference}) do
    case Compendium.removal_preview(ctx, reference) do
      {:error, reason} when reason in [:not_found, :bundled] -> not_removable(reference, reason)
      answer -> answer
    end
  end

  # Reset action — restore a bundled entry to exactly what the release
  # ships ("delete" never means "revert").
  def handle(%Context{} = ctx, %{"action" => "reset", "reference" => reference}) do
    with {:ok, %{version: version} = cref} when is_binary(version) <-
           Prima.EntryRef.parse(reference) do
      case Registry.reset(ctx, cref.name, cref.version, cref.namespace, cref.kind) do
        {:ok, :reset} ->
          broadcast_entries_changed(ctx)

          {:ok,
           %{
             status: "reset",
             reference: reference,
             replaced: "its copy, by the version CYFR ships"
           }}

        {:error, :not_found} ->
          {:error, {:not_found, "Entry", reference}}

        {:error, :not_bundled} ->
          {:error, "#{reference} is not a bundled entry — nothing shipped to revert to"}

        {:error, :projection_unavailable} ->
          index_unavailable()

        {:error, :not_owner} = refused ->
          refused

        {:error, reason} ->
          Logger.error("[Compendium.Providers.Entry] entry.reset failed: #{inspect(reason)}")

          {:error, "Failed to reset #{reference}"}
      end
    else
      {:ok, %{version: nil}} ->
        {:error,
         {:invalid_argument, "Version is required for reset. Example: r:local.name:1.0.0"}}

      {:error, reason} ->
        {:error, {:invalid_argument, "Invalid reference: #{reason}"}}
    end
  end

  # Status action — provenance and drift for one entry: whose bytes
  # answer (bundled / bundled_modified / user / remote), how an edited
  # bundled copy differs from shipped, and what versions this release ships.
  def handle(%Context{} = ctx, %{"action" => "status", "reference" => reference}) do
    with {:ok, %{version: version} = cref} when is_binary(version) <-
           Prima.EntryRef.parse(reference),
         {:ok, entry} <- Registry.get(ctx, cref.name, cref.version, cref.namespace, cref.kind),
         {:ok, overlay} <- Compendium.Provenance.status(ctx, entry),
         {:ok, shipped} <- status_shipped_versions(ctx.instance, overlay, entry, cref) do
      drift =
        case overlay.drift do
          :pristine -> %{drift: "pristine"}
          {:modified, diff} -> %{drift: "modified", diff: format_diff(diff)}
          nil -> %{}
        end

      lineage =
        case Compendium.Provenance.upstream_status(ctx, entry) do
          nil ->
            %{}

          upstream ->
            %{
              forked_from: upstream.forked_from,
              upstream_superseded: upstream.upstream_superseded
            }
        end

      {:ok,
       %{
         reference: reference,
         provenance: Compendium.Provenance.label(overlay.provenance),
         shipped_versions: shipped
       }
       |> Map.merge(drift)
       |> Map.merge(lineage)}
    else
      {:ok, %{version: nil}} ->
        {:error,
         {:invalid_argument, "Version is required for status. Example: r:local.name:1.0.0"}}

      {:error, :not_found} ->
        {:error, {:not_found, "Entry", reference}}

      {:error, :projection_unavailable} ->
        index_unavailable()

      {:error, reason} when is_binary(reason) ->
        {:error, {:invalid_argument, "Invalid reference: #{reason}"}}

      {:error, reason} ->
        Logger.error("[Compendium.Providers.Entry] entry.status failed: #{inspect(reason)}")

        {:error, "Failed to read status for #{reference}"}
    end
  end

  # Status overview — no reference: the whole athanor at once, provenance
  # per entry and what CYFR ships that it does not hold.
  def handle(%Context{} = ctx, %{"action" => "status"}) do
    with {:ok, rows} <- Compendium.Provenance.overview(ctx),
         {:ok, offered} <- offered(ctx, %{}) do
      entries =
        Enum.map(rows, fn annotation ->
          row = annotation.entry

          reference =
            Prima.EntryRef.build(
              row.kind,
              Compendium.EntryPath.normalize_publisher(Map.get(row, :publisher)),
              row.name,
              row.version
            )

          %{
            reference: reference,
            provenance: Compendium.Provenance.label(annotation.provenance),
            forked_from: annotation.forked_from,
            upstream_superseded: annotation.upstream_superseded
          }
        end)

      counts =
        Enum.reduce(
          rows,
          %{bundled: 0, user: 0, remote: 0},
          fn entry, acc -> Map.update!(acc, entry.provenance, &(&1 + 1)) end
        )

      {:ok, %{entries: Enum.sort_by(entries, & &1.reference), offered: offered, counts: counts}}
    else
      {:error, {:unavailable, _what}} = unread ->
        unread

      {:error, reason} ->
        Logger.error(
          "[Compendium.Providers.Entry] status overview read failed: #{inspect(reason)}"
        )

        {:error, {:unavailable, "Entry status"}}
    end
  end

  # Categories action - list available categories
  def handle(%Context{} = _ctx, %{"action" => "categories"}) do
    # The roster is the manifest module's — the field it describes is the
    # manifest's `category`.
    {:ok, %{categories: Compendium.Manifest.known_categories()}}
  end

  # Get blob action - get a reagent's WASM binary by digest
  def handle(%Context{} = ctx, %{"action" => "get_blob", "digest" => digest}) do
    case Registry.get_blob(ctx, digest) do
      {:ok, bytes} ->
        {:ok, %{bytes: Base.encode64(bytes), digest: digest}}

      {:error, :blob_not_found} ->
        {:error, {:not_found, "Blob for digest", digest}}

      {:error, :projection_unavailable} ->
        index_unavailable()

      {:error, reason} ->
        Logger.error("[Compendium.Providers.Entry] Failed to get blob: #{inspect(reason)}")
        {:error, "Failed to get blob"}
    end
  end

  # Discover action - list entries on the configured registry (cyfr.run
  # REST API), the one this deployment names (CYFR_REGISTRY_URL).
  def handle(%Context{}, %{"action" => "discover"} = args) do
    params = %{namespace: args["namespace"], kind: args["kind"]}

    case Compendium.Registry.Client.discover(params) do
      {:ok, result} ->
        {:ok, result}

      {:error, %Errors{} = err} ->
        Logger.error(
          "[Compendium.Providers.Entry] DISCOVER FAILED — #{Errors.to_log_string(err)}"
        )

        {:error, Shared.refusal(err)}
    end
  end

  # Fork action - fork a published entry to the local namespace, its kind kept
  def handle(
        %Context{} = ctx,
        %{"action" => "fork", "reference" => reference} = args
      ) do
    case Prima.EntryRef.parse(reference) do
      {:ok, %{version: nil}} ->
        {:error,
         {:invalid_argument, "Version is required for fork. Example: r:acme.my-tool:1.0.0"}}

      # A local source is refused inside Compendium.Fork — one guard, one
      # message, whether the call comes through this tool or directly.
      {:ok, cref} ->
        opts = [
          name: args["name"] || cref.name,
          version: args["version"] || cref.version
        ]

        case Compendium.Fork.fork(ctx, cref, opts) do
          {:ok, result} ->
            broadcast_entries_changed(ctx)
            {:ok, result}

          {:error, reason} ->
            {:error, reason}
        end

      {:error, reason} ->
        {:error, {:invalid_argument, "Invalid reference: #{reason}"}}
    end
  end

  def handle(
        %Context{} = ctx,
        %{"action" => "deprecate", "reference" => reference} = args
      ) do
    reason = Map.get(args, "reason", "")

    if String.trim(reason) == "" do
      {:error, {:invalid_argument, "entry.deprecate requires a non-empty 'reason'"}}
    else
      with {:ok, ref} <- Prima.EntryRef.parse(reference),
           :ok <- Shared.ensure_fully_qualified(ref),
           {:ok, bearer} <- Shared.namespace_bearer(ctx, ref.namespace),
           {:ok, body} <-
             Compendium.Registry.Client.deprecate_entry(
               ref.namespace,
               ref.kind,
               ref.name,
               ref.version,
               reason,
               bearer
             ) do
        {:ok, body}
      else
        {:error, err} -> {:error, Shared.refusal(err)}
      end
    end
  end

  # Yank action — reason optional (deprecate requires one; yank does not).
  def handle(
        %Context{} = ctx,
        %{"action" => "yank", "reference" => reference} = args
      ) do
    reason = Map.get(args, "reason", "")

    with {:ok, ref} <- Prima.EntryRef.parse(reference),
         :ok <- Shared.ensure_fully_qualified(ref),
         {:ok, bearer} <- Shared.namespace_bearer(ctx, ref.namespace),
         {:ok, body} <-
           Compendium.Registry.Client.yank_entry(
             ref.namespace,
             ref.kind,
             ref.name,
             ref.version,
             reason,
             bearer
           ) do
      {:ok, body}
    else
      {:error, err} -> {:error, Shared.refusal(err)}
    end
  end

  # The index unavailable while the search read what the person holds is
  # said as the search's own refusal of it.
  defp searched({:error, :projection_unavailable}), do: index_unavailable()
  defp searched(answer), do: answer

  # What CYFR ships that the athanor lacks, of what `filters` ask for. A
  # library is embedded only from the athanor's own entries, so none is
  # offered and the seed is not read.
  defp offered(_ctx, %{embeddable: true}), do: {:ok, []}

  defp offered(ctx, filters) do
    case Compendium.Provenance.offers(ctx) do
      {:ok, offers} ->
        {:ok,
         for(
           offer <- offers,
           offered?(offer, filters),
           do: Map.drop(offer, [:tags, :category, :license])
         )}

      {:error, reason} ->
        Logger.error("[Compendium.Providers.Entry] shipped entries unread: #{inspect(reason)}")
        {:error, {:unavailable, "What CYFR ships"}}
    end
  end

  # One offer by the filters `Compendium.Registry.search/2` holds a row to:
  # the query within its name or description, ASCII case folded.
  defp offered?(offer, filters) do
    query = String.downcase(filters[:query] || "", :ascii)

    filters[:kind] in [nil, offer.kind] and
      filters[:category] in [nil, offer.category] and
      filters[:license] in [nil, offer.license] and
      Enum.all?(filters[:tags] || [], &(&1 in offer.tags)) and
      Enum.any?([offer.name, offer.description], fn text ->
        text |> String.downcase(:ascii) |> String.contains?(query)
      end)
  end

  # The local rows beside cyfr.run's, as `source` asks. The registry's
  # half is held to the limit asked, whatever it answers, and a row whose
  # reference the Compendium would refuse (`nameable?/1`) is left out:
  # nothing could inspect or pull it (`held_row/2`, line 6).
  defp search_with(filters, source, local_result) do
    if source != "local" do
      case Compendium.Registry.Client.search(filters) do
        {:ok, remote} ->
          {remote_rows, refused} =
            (remote[:entries] || [])
            |> Enum.take(filters.limit)
            |> Enum.split_with(&nameable?/1)

          answer =
            if local_result do
              merge_search_results(local_result, remote_rows)
            else
              {:ok, %{entries: remote_rows, total: remote[:total] || 0}}
            end

          with {:ok, answer} <- answer, do: {:ok, unnamed(answer, length(refused))}

        {:error, reason} ->
          error_msg = remote_search_refusal(reason).message

          case local_result do
            {:ok, local} ->
              {:ok,
               local
               |> Map.put(:incomplete, true)
               |> Map.put(:registry_error, error_msg)
               |> Map.put(
                 :note,
                 "INCOMPLETE RESULTS — #{Compendium.RegistryHost.canonical_rest_host()} search failed: " <>
                   Prima.Refusal.advised(error_msg, "Only local entries are shown.")
               )}

            nil ->
              {:ok,
               %{
                 entries: [],
                 total: 0,
                 incomplete: true,
                 registry_error: error_msg,
                 note:
                   "INCOMPLETE RESULTS — #{Compendium.RegistryHost.canonical_rest_host()} search failed: #{sentence(error_msg)}"
               }}
          end
      end
    else
      local_result || {:ok, %{entries: [], total: 0}}
    end
  end

  # Registry rows left out because the Compendium cannot name them make the
  # answer incomplete, said as a registry that did not answer is said.
  defp unnamed(answer, 0), do: answer

  defp unnamed(answer, count) do
    why =
      "#{Compendium.RegistryHost.canonical_rest_host()} answered #{count} " <>
        "#{if count == 1, do: "entry", else: "entries"} whose reference CYFR cannot read"

    answer
    |> Map.take([:entries, :total])
    |> Map.put(:incomplete, true)
    |> Map.put(:registry_error, why)
    |> Map.put(
      :note,
      "INCOMPLETE RESULTS — #{why}; #{if count == 1, do: "it is", else: "they are"} not shown."
    )
  end

  # Why the registry's half of a search is missing: the registry's refusal.
  defp remote_search_refusal(%Errors{} = err) do
    Logger.error(
      "[Compendium.Providers.Entry] REGISTRY SEARCH FAILED — #{Errors.to_log_string(err)}. " <>
        "Results are incomplete. Only local entries are shown."
    )

    Shared.refusal(err)
  end

  # A refusal's message ends with one full stop: a hint already brings its own.
  # A full stop ends CYFR's own sentence, never a registry's words it
  # carries (`Prima.Refusal.said/2`).
  defp sentence(message) do
    case Prima.Refusal.words(message) do
      {_sentence, nil} ->
        if String.ends_with?(message, "."), do: message, else: message <> "."

      {_sentence, _words} ->
        message
    end
  end

  # A remote row has no seed counterpart to catalog; everything else asks
  # the seed tree, and a listing fault propagates into the status error.
  defp status_shipped_versions(_instance, %{provenance: :remote}, _entry, _cref), do: {:ok, []}

  defp status_shipped_versions(instance, _overlay, _entry, cref),
    do: Compendium.Provenance.shipped_versions(instance, cref.kind, cref.name)

  # The entry registry is behind the tree and could not be brought up to
  # it: said as unavailable, never as an empty or stale answer.
  defp index_unavailable, do: {:error, {:unavailable, "Entry index"}}

  # ============================================================================
  # Registry Default
  # ============================================================================

  defp default_registry, do: Compendium.RegistryHost.canonical_host()

  # Only local-namespace refs may be pushed — the namespace grammar is
  # `Compendium.EntryPath`'s, one spelling.
  defp refuse_non_local_push(cref) do
    if Compendium.EntryPath.local_publisher?(cref.namespace) do
      :ok
    else
      {:error,
       "Only entries in the local namespace can be pushed to a registry. " <>
         "Got namespace '#{cref.namespace}'. Use the local namespace " <>
         "(e.g., #{cref.kind}:#{Compendium.EntryPath.default_publisher()}.#{cref.name}:#{cref.version})."}
    end
  end

  # ============================================================================
  # Dependency Auto-Pull
  # ============================================================================

  # Enrich a local pull result with auto-pulled dependencies.
  defp enrich_pull_with_deps(ctx, entry, result) do
    with {:ok, manifest} <- decode_manifest(entry.manifest, result.entry_ref) do
      case Compendium.DependencyResolver.extract_from_manifest(manifest, result.entry_ref) do
        {:ok, []} -> {:ok, result}
        {:ok, deps} -> {:ok, auto_pull_deps(ctx, deps, result)}
        {:error, _} -> {:ok, result}
      end
    end
  end

  # A push is a person's act from an athanor under a namespace they hold:
  # record all three. The namespace is the one the push resolved to
  # (`local.*` refs are published under the caller's own), so it is read
  # from the result, not the argument.
  defp record_push(ctx, reference, result) do
    oci_reference = result.oci_reference
    namespace = namespace_of(oci_reference)

    Logger.info(
      "[Compendium.Providers.Entry] pushed #{reference} as #{inspect(oci_reference)} " <>
        "(athanor=#{ctx.athanor_id} user=#{ctx.user_id} namespace=#{inspect(namespace)})"
    )

    :telemetry.execute([:cyfr, :compendium, :entry, :push], %{count: 1}, %{
      instance: ctx.instance,
      athanor_id: ctx.athanor_id,
      user_id: ctx.user_id,
      namespace: namespace,
      reference: reference,
      oci_reference: oci_reference
    })
  end

  # `registry.host/<namespace>/<name>:<tag>` → the namespace segment.
  defp namespace_of(oci_reference) when is_binary(oci_reference) do
    case Compendium.OCI.Reference.parse(oci_reference) do
      {:ok, %{repository: repo}} when is_binary(repo) ->
        case String.split(repo, "/", parts: 2) do
          [ns | _] when ns != "" -> ns
          _ -> nil
        end

      _ ->
        nil
    end
  end

  # A diff's relative segment lists, joined for the wire.
  defp format_diff(%{added: added, removed: removed, changed: changed}) do
    %{
      added: Enum.map(added, &Enum.join(&1, "/")),
      removed: Enum.map(removed, &Enum.join(&1, "/")),
      changed: Enum.map(changed, &Enum.join(&1, "/"))
    }
  end

  # The registry changed after a state-changing entry operation (pull,
  # delete, new, publish) committed: every console view of it
  # re-reads.
  defp broadcast_entries_changed(ctx) do
    actor = Sanctum.Context.actor(ctx)

    Cyfr.Bus.broadcast(
      actor,
      Cyfr.Bus.entries(actor),
      Cyfr.Bus.Entries.new(actor, :changed)
    )
  end

  # Pull and publish progress on the pull's topic (the console) and the
  # calling request's (the CLI's response stream).
  defp broadcast_progress(_ctx, nil, _phase, _message), do: :ok

  defp broadcast_progress(ctx, progress_id, phase, message),
    do: publish_progress(ctx, {:pull, progress_id}, phase, message)

  # Neither topic failing fails the work: progress is display state.
  defp publish_progress(ctx, subject, phase, message) do
    actor = Sanctum.Context.actor(ctx)

    step =
      Cyfr.Bus.Progress.new(actor, subject,
        request_id: ctx.request_id,
        phase: phase,
        message: message
      )

    case Cyfr.Bus.broadcast_progress(actor, step) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("[Compendium.Providers.Entry] progress not published: #{inspect(reason)}")
    end

    :ok
  end

  # Convert an entry's reference to an OCI reference for pulling.
  # A ref carrying a registry host skips this branch entirely, so the
  # binding refusal lives in `OCI.Client.pull/2`.
  defp shipped_pull_error(reference, :not_shipped),
    do:
      "#{reference} is not a version the server ships — a local entry comes from " <>
        "your tree, never pulled; only shipped versions are pulled from the seed"

  # The athanor holds something of that version already — the person's
  # copy, a draft of it, edited or not: a pull never lands over it.
  defp shipped_pull_error(reference, :exists),
    do:
      "#{reference} was not copied: a copy of that version is already yours here, " <>
        "and nothing was written over it."

  # The athanor is being filled by a background attempt, a sign-in retry or a
  # boot sync. The copy mints consent, so it waits for none of them — and a
  # person can simply ask again.
  defp shipped_pull_error(reference, :provisioning_busy),
    do:
      "#{reference} was not copied: this athanor is being prepared right now. " <>
        "Try again in a moment."

  # A shipped version whose manifest is refused keeps the refusal, so the
  # person reads what is wrong with it.
  defp shipped_pull_error(_reference, {tag, _detail} = refused)
       when tag in [:invalid_manifest, :manifest_identity_mismatch, :missing_manifest],
       do: refused

  defp shipped_pull_error(reference, reason) do
    Logger.error(
      "[Compendium.Providers.Entry] shipped pull of #{reference} failed: #{inspect(reason)}"
    )

    "Failed to pull #{reference}"
  end

  # An entry ref in the `local` namespace: the server's own shipped
  # media, never a registry's.
  defp shipped_ref?(reference) do
    case Prima.EntryRef.parse(reference) do
      {:ok, %{namespace: namespace}} -> Compendium.EntryPath.local_publisher?(namespace)
      _ -> false
    end
  end

  # Shared OCI pull logic used by both explicit OCI refs and converted
  # entry refs. A pull's refusal reads as itself: a pull carries no token,
  # and the registry's refusal is said as it was given
  # (`Compendium.OCI.Errors.actionable_hint/1`).
  defp do_oci_pull(ctx, reference) do
    with {:ok, ref} <- oci_reference(reference),
         :ok <- Compendium.RegistryHost.validate_host(ref.registry),
         {:ok, result} <- Compendium.OCI.Client.pull(ctx, reference) do
      result = with_standing(result)

      if result[:warning],
        do: Logger.warning("[Compendium.Providers.Entry] #{result.warning}")

      maybe_auto_pull_oci_deps(ctx, result)
    end
  end

  # What the registry says of the pulled release: one its publisher
  # deprecated or yanked is pulled all the same, and the answer warns of it,
  # their reason last. A status the registry does not answer leaves the pull
  # as it landed.
  defp with_standing(result) do
    {:ok, ref} = Prima.EntryRef.parse(result.entry_ref)

    case Compendium.Registry.Client.get_entry(ref.kind, ref.namespace, ref.name, ref.version) do
      {:ok, %{"status" => status} = entry} when status in ["deprecated", "yanked"] ->
        standing = standing("#{result.entry_ref} is #{status}.", entry["status_reason"])
        Map.update(result, :warning, standing, &"#{&1}. #{standing}")

      {:ok, _standing} ->
        result

      {:error, reason} ->
        Logger.warning(
          "[Compendium.Providers.Entry] #{result.entry_ref}: its status was not read: " <>
            Prima.Refusal.log_text(reason)
        )

        result
    end
  end

  defp standing(sentence, reason) when is_binary(reason) and reason != "",
    do: Prima.Refusal.said(sentence <> " Its publisher", reason)

  defp standing(sentence, _none), do: sentence

  defp oci_reference(reference) do
    case Compendium.OCI.Reference.parse(reference) do
      {:ok, ref} -> {:ok, ref}
      {:error, reason} -> {:error, {:invalid_argument, "Invalid OCI reference: #{reason}"}}
    end
  end

  # Enrich an OCI pull result with auto-pulled dependencies.
  # After OCI pull, the entry should be in the local registry.
  # Uses entry_ref from the pull result (not the OCI URL) for lookup.
  defp maybe_auto_pull_oci_deps(ctx, result) do
    case Compendium.Entry.resolve_entry(ctx, result.entry_ref) do
      {:ok, entry, _ref} ->
        enrich_pull_with_deps(ctx, entry, result)

      _ ->
        {:ok, result}
    end
  rescue
    e in [
      Mint.TransportError,
      Mint.HTTPError,
      Jason.DecodeError,
      MatchError,
      KeyError,
      Ecto.QueryError,
      DBConnection.ConnectionError
    ] ->
      Logger.warning(
        "[Compendium.Providers.Entry] Exception in auto-pull OCI deps: #{Exception.message(e)}"
      )

      {:ok, result}
  end

  # Auto-pull the missing dependencies of a just-pulled entry, closure
  # and all (`Compendium.Pull` walks transitive deps with one visited set).
  defp auto_pull_deps(ctx, deps, result) do
    availability = Compendium.DependencyResolver.classify_availability(ctx, deps)
    refs = Enum.map(availability.missing, & &1[:dependency_ref])

    %{pulled: pulled, failed: failed} =
      Compendium.Pull.ensure_published_deps(ctx, refs,
        on_progress: fn
          ref, :pulling ->
            Logger.info("[Compendium.Providers.Entry] Auto-pulling dependency: #{ref}")

          _ref, _ ->
            :ok
        end
      )

    optional_missing = Enum.map(availability.optional_missing, & &1[:dependency_ref])

    result
    |> Map.put(:pulled_dependencies, pulled)
    |> Map.put(:failed_pulls, Enum.map(failed, fn {ref, _reason} -> ref end))
    |> Map.put(:optional_missing, optional_missing)
  end

  # A stored manifest that does not decode is damage: the read refuses it
  # rather than read an entry that declares nothing. The line names the
  # entry, never the manifest's bytes.
  defp decode_manifest(value, ref) do
    case Prima.Manifest.decode_strict(value) do
      {:ok, manifest} ->
        {:ok, manifest}

      {:error, :malformed_manifest} ->
        Logger.warning("[Compendium.Providers.Entry] manifest malformed: #{ref}")
        {:error, {:corrupt, {:manifest, ref}}}
    end
  end

  # ============================================================================
  # Entry Resolution
  # ============================================================================

  defp read_entry_readme(ctx, reference) do
    case Compendium.Entry.resolve_entry(ctx, reference) do
      {:ok, _entry, ref} ->
        path =
          Compendium.EntryPath.file_path(
            ref.kind,
            ref.namespace,
            ref.name,
            ref.version,
            "README.md"
          )

        case Arca.get(Sanctum.Context.actor(ctx), path) do
          {:ok, content} -> content
          _ -> nil
        end

      _ ->
        nil
    end
  end

  # ============================================================================
  # Search Result Merging (single-user: local + cyfr.run)
  # ============================================================================

  # Every row of a search answer through `held_row/2`, with what the person
  # holds of each entry the answer names, read from the person's own store
  # after both halves answered (`Registry.holdings/2`), once per entry.
  defp with_holdings(ctx, %{entries: rows} = answer) do
    entries =
      rows
      |> Enum.map(&entry_identity_key/1)
      |> Enum.filter(fn {name, _publisher, kind} -> is_binary(name) and is_binary(kind) end)
      |> Enum.uniq()

    with {:ok, holdings} <- Registry.holdings(ctx, entries) do
      none = %{versions: MapSet.new(), newest: nil}

      held =
        Map.new(holdings, fn {entry, %{versions: versions, newest: newest}} ->
          {entry, %{versions: MapSet.new(versions), newest: newest}}
        end)

      {:ok,
       %{
         answer
         | entries: Enum.map(rows, &held_row(&1, Map.get(held, entry_identity_key(&1), none)))
       }}
    end
  end

  # A search answer's row. Everything a row carries keeps the meaning the
  # half that returned it gave it, except:
  #
  # 1. `version` and `entry_ref` are never rewritten: they are what that
  #    half said, so a Pull of the row's reference pulls what it offers.
  #    An absent version and a null one are the same: none.
  # 2. `held_versions`: of the versions this row offers (its own version,
  #    when it has one, and its `remote_versions`), those the person holds,
  #    newest first. A row that offers no version carries the newest
  #    version the person holds of its entry, if any, so a consumer can
  #    say "you hold this".
  # 3. The newest version held of an entry is chosen as `entry.inspect`
  #    chooses it (`Prima.EntryRow.latest_of/1`, `Registry.holdings/2`).
  # 4. `local_version`, on a row that carries one: the newest version the
  #    person holds of the entry by that same read, or nil.
  # 5. `update_available`, on a row that carries one: the registry names a
  #    version (`remote_latest`) newer than the newest held; false when the
  #    person holds none or the registry names no version.
  # 6. A registry row whose reference the Compendium would refuse is left
  #    out, and the answer's note of incomplete results says so
  #    (`search_with/3`).
  defp held_row(row, %{versions: holds, newest: newest}) do
    offered =
      [row[:version] | row[:remote_versions] || []]
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    held_versions =
      case offered do
        [] ->
          List.wrap(newest)

        offered ->
          offered |> Enum.filter(&MapSet.member?(holds, &1)) |> Compendium.Semver.sort_desc()
      end

    row
    |> Map.put(:held_versions, held_versions)
    |> put_present(:local_version, newest)
    |> put_present(:update_available, newer?(row[:remote_latest], newest))
  end

  defp put_present(row, key, value),
    do: if(Map.has_key?(row, key), do: Map.put(row, key, value), else: row)

  defp newer?(remote, newest) when is_binary(remote) and is_binary(newest),
    do: Compendium.Semver.gt?(remote, newest)

  defp newer?(_remote, _newest), do: false

  # A registry row the Compendium can name: its reference parses in the
  # one grammar `entry.inspect` reads (`Prima.EntryRef.normalize_flexible/1`).
  # Each field a reference is built from is a string first (a version may
  # be absent or null), so no reference is built from anything else.
  defp nameable?(%{name: name, publisher: publisher, kind: kind} = row)
       when is_binary(name) and is_binary(publisher) and is_binary(kind) do
    version = row[:version]

    (is_nil(version) or is_binary(version)) and
      match?(
        {:ok, _ref},
        row |> ensure_entry_ref() |> Map.get(:entry_ref) |> Prima.EntryRef.normalize_flexible()
      )
  end

  defp nameable?(_row), do: false

  defp merge_search_results({:ok, local}, remote_entries) do
    local_entries = local[:entries] || []

    # Build lookup of latest remote version per (name, publisher, kind)
    remote_by_identity =
      Enum.reduce(remote_entries, %{}, fn entry, acc ->
        key = entry_identity_key(entry)
        version = entry[:version]

        case Map.get(acc, key) do
          nil ->
            Map.put(acc, key, {version, entry})

          {existing_version, _existing_entry} ->
            if Compendium.Semver.gt?(version, existing_version) do
              Map.put(acc, key, {version, entry})
            else
              acc
            end
        end
      end)

    # Collect all remote versions per identity for version discovery
    remote_all_versions =
      Enum.reduce(remote_entries, %{}, fn entry, acc ->
        key = entry_identity_key(entry)
        version = entry[:version]
        Map.update(acc, key, [version], fn vs -> [version | vs] end)
      end)

    # Build set of local identity keys
    local_identity_keys = MapSet.new(local_entries, &entry_identity_key/1)

    # Annotate local entries with remote version info.
    annotated_local =
      Enum.map(local_entries, fn entry ->
        key = entry_identity_key(entry)
        local_version = entry[:version]

        case Map.get(remote_by_identity, key) do
          {remote_version, _remote_entry} ->
            entry
            |> Map.put(:local_version, local_version)
            |> Map.put(:remote_latest, remote_version)
            |> Map.put(:update_available, false)
            |> Map.put(:remote_versions, Map.get(remote_all_versions, key, []))

          nil ->
            entry
            |> Map.put(:local_version, local_version)
            |> Map.put(:remote_latest, nil)
            |> Map.put(:update_available, false)
            |> Map.put(:remote_versions, [])
        end
      end)

    # Entries the local half did not return — latest version only
    remote_only =
      remote_by_identity
      |> Enum.reject(fn {key, _} -> MapSet.member?(local_identity_keys, key) end)
      |> Enum.map(fn {key, {version, entry}} ->
        entry
        |> Map.put(:local_version, nil)
        |> Map.put(:remote_latest, version)
        |> Map.put(:update_available, false)
        |> Map.put(:remote_versions, Map.get(remote_all_versions, key, []))
        |> ensure_entry_ref()
      end)

    merged = annotated_local ++ remote_only

    {:ok,
     %{
       entries: merged,
       total: length(merged),
       local_count: length(annotated_local),
       remote_count: length(remote_only)
     }}
  end

  defp ensure_entry_ref(%{entry_ref: ref} = entry) when is_binary(ref), do: entry

  defp ensure_entry_ref(%{kind: kind, publisher: publisher, name: name} = entry)
       when is_binary(kind) and is_binary(publisher) and is_binary(name),
       do:
         Map.put(
           entry,
           :entry_ref,
           Prima.EntryRef.build(kind, publisher, name, entry[:version])
         )

  defp ensure_entry_ref(entry), do: entry

  defp entry_identity_key(entry) when is_map(entry),
    do: {entry[:name], entry[:publisher], entry[:kind]}

  # ============================================================================
  # Tincture media enrichment (the `entry list` answer)
  # ============================================================================

  # Enrich the listed tincture rows with media files discovered via the
  # `public/media/` convention (probed through Arca.exists? — works on
  # Local FS and S3 alike). Other rows, and a tincture whose manifest did
  # not decode, pass through unchanged. Manifest values declared in
  # `tincture.media` always win as escape hatch.
  defp enrich_tincture_media(ctx, %{entries: entries} = result) do
    %{result | entries: Enum.map(entries, &enrich_entry_with_media(ctx, &1))}
  end

  # A listed row's manifest is the decoded map, or nil when it did not
  # decode (`Compendium.Registry.search/2`).
  defp enrich_entry_with_media(
         ctx,
         %{
           kind: "t",
           manifest: %{} = manifest,
           publisher: publisher,
           name: name,
           version: version
         } = entry
       ) do
    segments = Compendium.EntryPath.version_dir("t", publisher, name, version)
    discovered = Compendium.Tincture.media(ctx, segments)
    %{entry | manifest: merge_discovered_into_manifest(manifest, discovered)}
  end

  defp enrich_entry_with_media(_ctx, entry), do: entry

  defp merge_discovered_into_manifest(manifest, discovered) do
    tincture_block = manifest["tincture"] || %{}
    declared = tincture_block["media"] || %{}

    icon = declared["icon"] || discovered.icon
    previews = declared["previews"] || discovered.previews

    # Skip the merge entirely if discovery found nothing AND nothing was declared
    # — keeps the manifest free of an empty media block for tinctures with no assets.
    if icon == nil and previews in [nil, []] do
      manifest
    else
      merged_media =
        %{}
        |> put_media_field("icon", icon)
        |> put_media_field("previews", previews || [])

      Map.put(manifest, "tincture", Map.put(tincture_block, "media", merged_media))
    end
  end

  defp put_media_field(map, _key, nil), do: map
  defp put_media_field(map, _key, []), do: map
  defp put_media_field(map, key, value), do: Map.put(map, key, value)

  # ============================================================================
  # The stream a canvas reads
  # ============================================================================

  @doc """
  The one stream a canvas reads of the registry, `entries.changes`,
  riding the athanor's registry topic (`Cyfr.Bus.Entries`): each
  installed version by its versionless `ref`, whose letter is its kind
  (`r:` a reagent, `t:` a tincture), its `name` and `version`,
  `installed`, `removed` or `pushed` as the registry's own events name
  it, and `changed` when a reader should open the stream again after any
  other operation that changed the registry.
  Its refresh is every installed version as the `list` action reads it,
  each `installed`, with its `icon` (a tincture's declared icon hint) and
  whether a newer version waits, a shipped one or its upstream's
  (`update_available`). The live
  events carry what the registry event names, so those two are nil there,
  and the
  delivery contract (`Compendium.Canvas.catalog/1`) answers every one but
  a removal with a fresh picture (`reread`): a canvas holds each version
  whole, by its `ref`, and its picture is read again after fifteen
  minutes.
  """
  def streams do
    [
      %Prima.Provider.Stream{
        name: "entries.changes",
        topic: :entries,
        projection: [
          "kind",
          "ref",
          "name",
          "icon",
          "version",
          "update_available" | Prima.Provider.Stream.delivery_fields()
        ],
        deadline_bound: 86_400,
        shape: Prima.Provider.Stream.delivered(entries_shape()),
        reads:
          "reads what is installed here: each one's name, icon and version, and whether an update " <>
            "waits",
        refresh: {__MODULE__, :installed},
        key: "ref",
        removal: "removed",
        reread: ["installed", "pushed", "changed"],
        stale_after: 900
      }
    ]
  end

  @doc """
  The refresh of `entries.changes`: every installed version of the
  caller's athanor as the `list` action reads it (`Registry.search/2` and
  `Compendium.Provenance.annotate/2`), at most 1000, each `installed`.
  The subject is none.
  """
  @spec installed(Context.t(), nil) :: {:ok, [map()]} | {:error, term()}
  def installed(%Context{athanor_id: athanor_id} = ctx, _subject)
      when is_binary(athanor_id) and athanor_id != "" do
    began = DateTime.utc_now()

    with {:ok, result} <- Registry.search(ctx, %{kind: nil, limit: 1000}),
         {:ok, rows} <- Compendium.Provenance.annotate(ctx, result.entries),
         {:ok, waiting} <- Compendium.Provenance.waiting(ctx) do
      {:ok, Enum.map(rows, &Prima.Provider.Stream.stamped(installed_item(&1, waiting), began))}
    end
  end

  def installed(%Context{}, _subject), do: {:error, :no_athanor}

  defp installed_item(%{entry: row} = annotation, waiting) do
    line = {row.kind, row.publisher, row.name}

    %{
      kind: :installed,
      ref: Prima.EntryRef.build(row.kind, row.publisher, row.name),
      name: row.name,
      icon: icon_hint(row),
      version: row.version,
      update_available:
        annotation.upstream_superseded or
          Enum.any?(waiting, &({&1.kind, &1.publisher, &1.name} == line))
    }
  end

  # A tincture's declared icon hint, a short word the shell draws; none
  # for a reagent, or past the bound a canvas is promised.
  defp icon_hint(%{kind: "t", manifest: %{"tincture" => %{"icon" => icon}}})
       when is_binary(icon) and byte_size(icon) in 1..64,
       do: icon

  defp icon_hint(_row), do: nil

  defp entries_shape do
    {:ok, shape} =
      Prima.Canvas.Shape.validate(%{
        "type" => "object",
        "fields" => %{
          "kind" => %{
            "type" => "enum",
            "values" => Enum.map(Cyfr.Bus.Entries.kinds(), &Atom.to_string/1)
          },
          "ref" => %{"type" => "string", "nullable" => true},
          "name" => %{"type" => "string", "nullable" => true},
          "icon" => %{"type" => "string", "max" => 64, "nullable" => true},
          "version" => %{"type" => "string", "nullable" => true},
          "update_available" => %{"type" => "boolean", "nullable" => true}
        },
        "required" => ["kind"]
      })

    shape
  end

  # Why a removal stopped, in a person's words.
  defp failed_removal(:not_owner),
    do: "this server does not hold its slot on its database — retry shortly"

  defp failed_removal(_reason), do: "its files could not be deleted"

  # What an uninstall that stopped had already taken, said before what is
  # left.
  defp went([]), do: ""

  defp went(taken),
    do: "Already taken: " <> Enum.map_join(taken, ", ", &"its #{&1.kind} #{&1.name}") <> ". "

  # A release the registry will not uninstall (`Compendium.Registry.removable/5`),
  # said the same way to the preview and to the delete.
  defp not_removable(reference, :not_found), do: {:error, {:not_found, "Entry", reference}}

  defp not_removable(reference, :bundled),
    do:
      {:error,
       "#{reference} comes with CYFR and cannot be deleted — " <>
         "edit it, or use action=reset to restore it"}
end
