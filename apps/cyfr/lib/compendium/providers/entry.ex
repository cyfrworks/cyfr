# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Providers.Entry do
  @moduledoc """
  The `entry` tool of the Compendium's MCP provider: discovery and registry
  operations on its entries, reagents and tinctures (search, inspect, pull,
  push, register, create, fork, list, delete, deprecate, yank, etc.).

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

  # Where a person without push tokens gets them.
  @sync "Sync your push tokens on the Registry page."

  # ============================================================================
  # Tool Handlers - Action-based dispatch
  # ============================================================================

  # How every action names an entry, and the kind argument's meaning.
  @reference_doc "An entry's reference, kind:publisher.name:version, its kind r for a " <>
                   "reagent or t for a tincture (e.g. r:moonmoon69.airtable:0.1.0). Use the " <>
                   "entry_ref value from search/list results. For status, omit it for a " <>
                   "whole-athanor overview (provenance, shipped versions and superseded " <>
                   "flags per entry)."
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
              default: 20
            ),
            Arg.new("source", :string,
              description:
                "Search scope: 'local' (skip remote), 'remote' (remote only), 'all' (default, both)",
              enum: ["local", "remote", "all"]
            )
          ],
          kind: :read,
          planes: [:external, :in_chain]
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
          recovery: :replay_safe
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
          permission: :entry_manage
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
          permission: :entry_manage
        ),
        # Registration indexes the athanor's entry tree without granting
        # consent. It requires a console or CLI caller: staging consent refuses
        # guests, and omitting :in_chain excludes a reagent's and Aqua's call.
        # Operation planes and Context.plane are separate checks.
        Operation.new(
          "entry",
          "register",
          "Register entries",
          [
            Arg.new("register_id", :string,
              description: "Correlation ID for registration progress events"
            )
          ],
          kind: :write,
          planes: [:external],
          consent: :staging,
          permission: :entry_manage
        ),
        Operation.new("entry", "categories", "Entry categories", [],
          kind: :read,
          planes: [:external, :in_chain]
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
          permission: :entry_read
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
          permission: :entry_read
        ),
        Operation.new(
          "entry",
          "setup_plan",
          "An entry's setup plan",
          [
            Arg.new("reference", :string,
              required: true,
              description: @reference_doc
            )
          ],
          kind: :read,
          planes: [:external, :in_chain]
        ),
        Operation.new(
          "entry",
          "list",
          "List entries",
          [
            Arg.new("kind", :string, description: @kind_doc, enum: Prima.EntryRef.kinds()),
            Arg.new("embeddable", :boolean, description: @embeddable_doc),
            Arg.new("limit", :integer,
              description: "Maximum results to return (search action)",
              default: 20
            )
          ],
          kind: :read,
          planes: [:external, :in_chain],
          recovery: :replay_safe
        ),
        Operation.new(
          "entry",
          "status",
          "An entry's status",
          [
            Arg.new("reference", :string, description: @reference_doc)
          ],
          kind: :read,
          planes: [:external, :in_chain]
        ),
        Operation.new(
          "entry",
          "delete",
          "Delete an entry",
          [
            Arg.new("reference", :string,
              required: true,
              description: @reference_doc
            )
          ],
          kind: :destructive,
          planes: [:external],
          permission: :entry_manage
        ),
        # Reverts a bundled entry's local edits to exactly what the
        # release shipped — destructive to the edits, mirror of aqua.reset.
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
          permission: :entry_manage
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
          permission: :entry_manage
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
          permission: :entry_manage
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
          permission: :entry_manage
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
          permission: :entry_manage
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
          resource_schemes: ["compendium"]
        )
      ],
      description:
        Prima.Glossary.sentence(:entry) <>
          " " <>
          Prima.Glossary.sentence(:reference) <>
          " Discovery and registry operations. Search/list results include an entry_ref " <>
          "field (format: kind:publisher.name:version, e.g. r:moonmoon69.airtable:0.1.0) " <>
          "usable directly as the reference argument for pull, inspect, setup_plan, and " <>
          "request_setup. Inspect lists a reagent's functions, each with the JSON Schemas of " <>
          "its arguments and result.",
      title: "Entry"
    )
  end

  # Search action - search for entries. Searches the local registry and,
  # unless the caller restricts to source: "local", augments with the
  # configured registry's REST API (cyfr.run by default), merging results.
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

    case local_result do
      {:error, :projection_unavailable} -> index_unavailable()
      _answered -> search_with(ctx, filters, source, local_result)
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
        true -> Compendium.Pull.oci_reference_for(ctx, reference)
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

  # Register action - scan and register every local entry
  def handle(%Context{} = ctx, %{"action" => "register"} = args) do
    register_id = args["register_id"]

    broadcast_register_progress(
      ctx,
      register_id,
      :scanning,
      "Scanning the entry tree..."
    )

    case Compendium.AutoIndexer.scan(ctx: ctx) do
      {:ok, result} ->
        finish_register(ctx, register_id, result)

      {:error, {:discovery_failed, reason}} ->
        broadcast_register_progress(ctx, register_id, :error, "Entry scan failed")
        Logger.error("[Compendium.Providers.Entry] entry scan failed: #{inspect(reason)}")
        {:error, {:unavailable, "Entry storage"}}

      {:error, :projection_unavailable} ->
        broadcast_register_progress(ctx, register_id, :error, "Entry index unavailable")
        index_unavailable()

      {:error, reason} ->
        broadcast_register_progress(ctx, register_id, :error, "Entry scan failed")
        Logger.error("[Compendium.Providers.Entry] entry scan failed: #{inspect(reason)}")
        {:error, {:unavailable, "Entry storage"}}
    end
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
    # its provenance and update facts, so the UI needs no second call.
    with {:ok, result} <- Registry.search(ctx, filters),
         {:ok, annotated} <- Compendium.Provenance.annotate(ctx, result.entries) do
      entries =
        Enum.map(annotated, fn annotation ->
          annotation.entry
          |> Map.put(:provenance, Compendium.Provenance.label(annotation.provenance))
          |> Map.put(:shipped_versions, annotation.shipped_versions)
          |> Map.put(:superseded, annotation.superseded)
          |> Map.put(:forked_from, annotation.forked_from)
          |> Map.put(:upstream_superseded, annotation.upstream_superseded)
        end)

      {:ok, enrich_tincture_media(ctx, %{result | entries: entries})}
    else
      {:error, :projection_unavailable} ->
        index_unavailable()

      {:error, reason} ->
        Logger.error("[Compendium.Providers.Entry] entry.list failed: #{inspect(reason)}")
        {:error, "Failed to list entries"}
    end
  end

  # Delete action - delete an entry from the registry, of the reference's
  # kind alone
  def handle(%Context{} = ctx, %{"action" => "delete", "reference" => reference}) do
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
        case Registry.delete(ctx, cref.name, cref.version, cref.namespace, cref.kind) do
          {:ok, :deleted} ->
            broadcast_entries_changed(ctx)
            {:ok, %{status: "deleted", reference: reference}}

          {:error, :not_found} ->
            {:error, {:not_found, "Entry", reference}}

          {:error, :bundled} ->
            {:error,
             "#{reference} ships with the server and cannot be deleted — " <>
               "edit it, or use action=reset to restore it"}

          {:error, :projection_unavailable} ->
            index_unavailable()

          # This member's slot is not live: nothing was removed, and the
          # refusal reads as itself.
          {:error, :not_owner} = refused ->
            refused

          {:error, reason} ->
            Logger.error("[Compendium.Providers.Entry] entry.delete failed: #{inspect(reason)}")

            {:error, "Failed to delete #{reference}"}
        end

      {:error, reason} ->
        {:error, {:invalid_argument, "Invalid reference: #{reason}"}}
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
          {:ok, %{status: "reset", reference: reference}}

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
  # per entry with the release catalog and superseded flags. The batch
  # surface an updates view consumes.
  def handle(%Context{} = ctx, %{"action" => "status"}) do
    case Compendium.Provenance.overview(ctx) do
      {:error, reason} ->
        Logger.error(
          "[Compendium.Providers.Entry] status overview read failed: #{inspect(reason)}"
        )

        {:error, {:unavailable, "Entry status"}}

      {:ok, overview} ->
        entries =
          Enum.map(overview, fn annotation ->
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
              shipped_versions: annotation.shipped_versions,
              superseded: annotation.superseded,
              forked_from: annotation.forked_from,
              upstream_superseded: annotation.upstream_superseded
            }
          end)

        counts =
          Enum.reduce(
            overview,
            %{bundled: 0, user: 0, remote: 0},
            fn entry, acc -> Map.update!(acc, entry.provenance, &(&1 + 1)) end
          )

        {:ok, %{entries: Enum.sort_by(entries, & &1.reference), counts: counts}}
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
  def handle(%Context{} = ctx, %{"action" => "discover"} = args) do
    params = %{namespace: args["namespace"], kind: args["kind"]}

    case Compendium.Registry.Client.discover(ctx, params) do
      {:ok, result} ->
        {:ok, result}

      {:error, %Errors{} = err} ->
        Logger.error(
          "[Compendium.Providers.Entry] DISCOVER FAILED — #{Errors.to_log_string(err)}"
        )

        {:error, Shared.refusal(err)}

      {:error, {:corrupt, :registry_credential}} = corrupt ->
        corrupt
    end
  end

  # ============================================================================
  # Setup Plan Action
  # ============================================================================

  def handle(%Context{} = ctx, %{"action" => "setup_plan", "reference" => reference}) do
    Compendium.Entry.setup_plan(ctx, reference)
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

  # The local rows beside cyfr.run's, as `source` asks.
  defp search_with(ctx, filters, source, local_result) do
    if source != "local" do
      case Compendium.Registry.Client.search(ctx, filters) do
        {:ok, remote} ->
          if local_result do
            merge_search_results(local_result, remote)
          else
            {:ok, %{entries: remote[:entries] || [], total: remote[:total] || 0}}
          end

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
                 "INCOMPLETE RESULTS — #{Compendium.RegistryHost.canonical_rest_host()} search failed: #{sentence(error_msg)} " <>
                   "Only local entries are shown."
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

  # Why the registry's half of a search is missing: the registry's refusal,
  # or a stored push token that does not open (no request was sent).
  defp remote_search_refusal(%Errors{} = err) do
    Logger.error(
      "[Compendium.Providers.Entry] REGISTRY SEARCH FAILED — #{Errors.to_log_string(err)}. " <>
        "Results are incomplete. Only local entries are shown."
    )

    Shared.refusal(err)
  end

  defp remote_search_refusal({:corrupt, :registry_credential} = corrupt),
    do: Prima.Refusal.classify(corrupt)

  # A refusal's message ends with one full stop: a hint already brings its own.
  defp sentence(message) do
    if String.ends_with?(message, "."), do: message, else: message <> "."
  end

  defp finish_register(ctx, register_id, result) do
    # Broadcast per-entry status
    Enum.each(result.entries, fn entry ->
      %{status: status, name: name, version: version} = entry

      case status do
        "registered" ->
          broadcast_register_progress(
            ctx,
            register_id,
            :registered,
            "Registered #{name}:#{version}"
          )

        "unchanged" ->
          broadcast_register_progress(
            ctx,
            register_id,
            :unchanged,
            "Unchanged #{name}:#{version}"
          )

        _ ->
          :ok
      end
    end)

    if result.pruned > 0 do
      broadcast_register_progress(
        ctx,
        register_id,
        :pruning,
        "Pruned #{result.pruned} stale #{if result.pruned == 1, do: "entry", else: "entries"}"
      )
    end

    broadcast_register_progress(
      ctx,
      register_id,
      :checking_deps,
      "Checking dependencies..."
    )

    dep_info = check_register_deps(ctx, result.entries, register_id)

    broadcast_register_progress(
      ctx,
      register_id,
      :complete,
      "Complete — #{result.registered} registered, #{result.unchanged} unchanged, #{result.total} total"
    )

    broadcast_entries_changed(ctx)

    # Registration does not mint consent. Registered entries require a
    # consent walk; provisioning bootstraps consent only for the seed bundle.
    dep_fields =
      case dep_info do
        {:error, {:dependency_check_failed, reason}} ->
          %{
            pulled_dependencies: [],
            failed_pulls: [],
            missing_local_deps: [],
            optional_missing: [],
            dependency_check_error: reason
          }

        %{} = info ->
          Map.take(info, [
            :pulled_dependencies,
            :failed_pulls,
            :missing_local_deps,
            :optional_missing
          ])
      end

    {:ok,
     Map.merge(
       %{
         status: "scanned",
         entries: result.entries,
         registered: result.registered,
         unchanged: result.unchanged,
         pruned: result.pruned,
         errors: result.errors,
         total: result.total,
         elapsed_ms: result.elapsed_ms,
         scanned_dirs: result.scanned_dirs
       },
       dep_fields
     )}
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

  # ============================================================================
  # Register Dependency Checking
  # ============================================================================

  # After registration, check what the registered entries' manifests
  # declare in `dependencies` for missing ones, whatever their kind.
  # Local deps (local/agent namespaces) produce warnings; published deps are auto-pulled.
  defp check_register_deps(ctx, entries, register_id) do
    empty = %{
      pulled_dependencies: [],
      failed_pulls: [],
      missing_local_deps: [],
      optional_missing: []
    }

    to_check =
      Enum.filter(entries, fn %{status: status} ->
        status in ["registered", "unchanged"]
      end)

    with false <- to_check == [],
         {:ok, all_deps} <- registered_deps(ctx, to_check) do
      if all_deps == [] do
        empty
      else
        availability = Compendium.DependencyResolver.classify_availability(ctx, all_deps)

        optional_refs = Enum.map(availability.optional_missing, & &1[:dependency_ref])

        {local_missing, published_missing} =
          Enum.split_with(availability.missing, fn dep ->
            # Local/on-disk namespaces are never pullable from OCI — the
            # grammar is EntryPath's, one spelling.
            Compendium.EntryPath.local_publisher?(dep.dep_namespace)
          end)

        local_refs = Enum.map(local_missing, & &1[:dependency_ref])

        {pulled_refs, failed_refs} =
          auto_pull_published_deps(ctx, published_missing, register_id)

        %{
          pulled_dependencies: pulled_refs,
          failed_pulls: failed_refs,
          missing_local_deps: local_refs,
          optional_missing: optional_refs
        }
      end
    else
      true ->
        empty

      # An entry whose stored manifest does not decode is damage, and the
      # register's answer says so instead of reading it as declaring nothing.
      {:error, reason} ->
        {:error, {:dependency_check_failed, Sanctum.Refusals.render(reason)}}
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
      Logger.error(
        "[Compendium.Providers.Entry] Exception in check_register_deps: #{Exception.message(e)}"
      )

      {:error, {:dependency_check_failed, Exception.message(e)}}
  end

  # The dependencies the registered entries declare, one item per
  # reference, or the damage that stops one from being read. A reference
  # any of them requires is required, whichever declared it first.
  defp registered_deps(ctx, entries) do
    entries
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
      case resolve_manifest_for_deps(ctx, entry) do
        {:ok, deps} -> {:cont, {:ok, acc ++ deps}}
        :skip -> {:cont, {:ok, acc}}
        {:error, _} = damaged -> {:halt, damaged}
      end
    end)
    |> case do
      {:ok, deps} -> {:ok, one_per_reference(deps)}
      damaged -> damaged
    end
  end

  defp one_per_reference(deps) do
    declared = Enum.group_by(deps, & &1.dependency_ref)

    deps
    |> Enum.map(& &1.dependency_ref)
    |> Enum.uniq()
    |> Enum.map(fn ref ->
      group = Map.fetch!(declared, ref)
      Enum.find(group, &(&1.optional != true)) || hd(group)
    end)
  end

  # Look up a freshly registered entry and extract its dependencies.
  # A registered entry is the local namespace's: only it registers from the
  # tree (`Compendium.AutoIndexer.discover/1`).
  defp resolve_manifest_for_deps(ctx, %{name: name, version: version, kind: kind}) do
    publisher = Compendium.EntryPath.default_publisher()

    case Registry.get(ctx, name, version, publisher, kind) do
      {:ok, entry} ->
        ref = Prima.EntryRef.build(kind, publisher, name, version)

        with {:ok, manifest} <- decode_manifest(entry.manifest, ref) do
          case Compendium.DependencyResolver.extract_from_manifest(manifest, ref) do
            {:ok, []} -> :skip
            {:ok, deps} -> {:ok, deps}
            {:error, _} -> :skip
          end
        end

      _ ->
        :skip
    end
  end

  # Auto-pull published (non-local) missing dependencies — the closure walk
  # is `Compendium.Pull`'s, the same one provisioning uses; this only relays
  # its progress to the console and the CLI.
  defp auto_pull_published_deps(ctx, published_missing, register_id) do
    refs = Enum.map(published_missing, & &1[:dependency_ref])

    on_progress = fn
      ref, :pulling ->
        Logger.info("[Compendium.Providers.Entry] Auto-pulling dependency after register: #{ref}")

        broadcast_register_progress(ctx, register_id, :pulling, "Pulling #{ref}...")

      ref, :pulled ->
        broadcast_register_progress(ctx, register_id, :pulled, "Pulled #{ref}")

      ref, {:failed, _reason} ->
        broadcast_register_progress(ctx, register_id, :pull_failed, "Failed to pull #{ref}")
    end

    %{pulled: pulled, failed: failed} =
      Compendium.Pull.ensure_published_deps(ctx, refs, on_progress: on_progress)

    {pulled, Enum.map(failed, fn {ref, _reason} -> ref end)}
  end

  # Register progress on the registration's topic (the console) and the
  # calling request's (the CLI's response stream).
  defp broadcast_register_progress(_ctx, nil, _phase, _message), do: :ok

  defp broadcast_register_progress(ctx, register_id, phase, message),
    do: publish_progress(ctx, {:register, register_id}, phase, message)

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
  # register, delete, new, publish) committed: every console view of it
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
      "#{reference} is not a version the server ships — a local entry is " <>
        "registered from your tree (`cyfr register`); only shipped versions are pulled from the seed"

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

  # Shared OCI pull logic used by both explicit OCI refs and converted entry refs.
  defp do_oci_pull(ctx, reference) do
    case Compendium.OCI.Reference.parse(reference) do
      {:ok, ref} ->
        case Compendium.RegistryHost.validate_host(ref.registry) do
          :ok ->
            namespace_slug =
              case String.split(ref.repository, "/", parts: 2) do
                [slug | _] when slug != "" -> slug
                _ -> ""
              end

            case Compendium.OCI.Auth.fetch_credential(
                   Compendium.RegistryHost.canonical_host(),
                   namespace_slug,
                   ctx
                 ) do
              # A token that cannot be read is not a missing sign-in: the
              # pull is refused rather than sent anonymously, where its 401
              # would read as one. An outage passes; a damaged row does not,
              # so it says what the person does about it instead.
              {:error, :unavailable} ->
                {:error, {:unavailable, "Your registry credential"}}

              {:error, {:corrupt, :registry_credential}} = corrupt ->
                corrupt

              credential ->
                oci_pull(ctx, reference, credential == :anonymous)
            end

          {:error, msg} ->
            {:error, msg}
        end

      {:error, reason} ->
        {:error, {:invalid_argument, "Invalid OCI reference: #{reason}"}}
    end
  end

  defp oci_pull(ctx, reference, anonymous?) do
    if anonymous? do
      Logger.warning(
        "[Compendium.Providers.Entry] No credentials for #{Compendium.RegistryHost.canonical_host()} — " <>
          "pull may fail for non-public entries. #{@sync}"
      )
    end

    case Compendium.OCI.Client.pull(ctx, reference) do
      {:ok, result} ->
        if result[:warning],
          do: Logger.warning("[Compendium.Providers.Entry] #{result.warning}")

        result =
          if anonymous? do
            Map.put(
              result,
              :auth_note,
              "You are pulling anonymously from #{Compendium.RegistryHost.canonical_host()}. " <>
                "Private entries will not be accessible. #{@sync}"
            )
          else
            result
          end

        maybe_auto_pull_oci_deps(ctx, result)

      # This server's slot is not live: nothing was stored, whatever the
      # pull's credentials, and the refusal reads as itself.
      {:error, :not_owner} = refused ->
        refused

      {:error, reason} ->
        if anonymous? do
          {:error,
           pull_failure_text(reason) <>
             " — No credentials configured for #{Compendium.RegistryHost.canonical_host()}. " <>
             @sync}
        else
          {:error, reason}
        end
    end
  end

  # A pull's refusal as the sentence the sign-in note follows. A typed
  # refusal of the shared table, which `Compendium.OCI.Client.pull/2`
  # answers as itself, reads as its sentence.
  defp pull_failure_text(reason) when is_binary(reason), do: reason
  defp pull_failure_text(reason), do: Sanctum.Refusals.render(reason)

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

  defp merge_search_results({:ok, local}, remote) do
    local_entries = local[:entries] || []
    remote_entries = remote[:entries] || []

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

    # Annotate local entries with remote version info
    annotated_local =
      Enum.map(local_entries, fn entry ->
        key = entry_identity_key(entry)
        local_version = entry[:version]

        case Map.get(remote_by_identity, key) do
          {remote_version, _remote_entry} ->
            update_available = Compendium.Semver.gt?(remote_version, local_version)

            entry
            |> Map.put(:local_version, local_version)
            |> Map.put(:remote_latest, remote_version)
            |> Map.put(:update_available, update_available)
            |> Map.put(:remote_versions, Map.get(remote_all_versions, key, []))

          nil ->
            entry
            |> Map.put(:local_version, local_version)
            |> Map.put(:remote_latest, nil)
            |> Map.put(:update_available, false)
            |> Map.put(:remote_versions, [])
        end
      end)

    # Remote-only entries (not installed locally) — latest version only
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
  it, and `changed` when a reader should open the stream again: naming
  the entry when its grant was committed or revoked, so whether its grant
  is current moved, and naming none after any other operation that
  changed the registry.
  Its refresh is every installed version as the `list` action reads it,
  each `installed`, with its `icon` (a tincture's declared icon hint),
  whether a newer shipped version exists (`update_available`) and whether
  a tincture's grant is current (`grant_current`; nil for a reagent, whose
  grant is a profile's rather than its own). The live events carry what
  the registry event names, so those three are nil there, and the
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
          "update_available",
          "grant_current" | Prima.Provider.Stream.delivery_fields()
        ],
        deadline_bound: 86_400,
        shape: Prima.Provider.Stream.delivered(entries_shape()),
        reads:
          "reads what is installed here: each one's name, icon and version, and whether an update " <>
            "or a new grant waits",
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
         {:ok, annotated} <- Compendium.Provenance.annotate(ctx, result.entries) do
      {:ok, Enum.map(annotated, &Prima.Provider.Stream.stamped(installed_item(ctx, &1), began))}
    end
  end

  def installed(%Context{}, _subject), do: {:error, :no_athanor}

  defp installed_item(ctx, %{entry: row} = annotation) do
    %{
      kind: :installed,
      ref: Prima.EntryRef.build(row.kind, row.publisher, row.name),
      name: row.name,
      icon: icon_hint(row),
      version: row.version,
      update_available: annotation.superseded == true or annotation.upstream_superseded == true,
      grant_current: grant_current(ctx, row)
    }
  end

  # A tincture's declared icon hint, a short word the shell draws; none
  # for a reagent, or past the bound a canvas is promised.
  defp icon_hint(%{kind: "t", manifest: %{"tincture" => %{"icon" => icon}}})
       when is_binary(icon) and byte_size(icon) in 1..64,
       do: icon

  defp icon_hint(_row), do: nil

  # A tincture holds a grant of its own, which its frames open under; a
  # reagent is granted through the profiles that run it.
  defp grant_current(ctx, %{kind: "t"} = row) do
    reference = Prima.EntryRef.build("t", row.publisher, row.name, row.version)
    match?({:ok, _revision}, Compendium.tincture_grant_revision(ctx, reference))
  end

  defp grant_current(_ctx, _row), do: nil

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
          "update_available" => %{"type" => "boolean", "nullable" => true},
          "grant_current" => %{"type" => "boolean", "nullable" => true}
        },
        "required" => ["kind"]
      })

    shape
  end
end
