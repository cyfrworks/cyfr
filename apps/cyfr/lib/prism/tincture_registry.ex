# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prism.TinctureRegistry do
  @moduledoc """
  Registry for tinctures.

  Scans every active athanor's `entries/` tree — each inside that
  athanor's own context — for the cyfr-manifest.json at each `t` version
  directory (`entries/{publisher}/t/{name}/{version}/`) whose blocks make
  it a tincture (`Prima.Manifest.kind/1`), and provides lookup APIs
  for the shell and public tincture controllers. Each row carries the
  athanor's route segment (`athanor_segment`) so callers can build public
  URLs without a lookup per render, the frame its manifest declares
  (`frame`: capabilities, background and size hint, or nil for a
  declaration the rules refuse), read through the frame's rules
  (`Compendium.tincture_declaration/1`), which the shell grants from, and
  a desktop's chrome (`chrome`): the tokens its chrome declaration reads
  as, from the version's own files through the check publish ran
  (`Compendium.tincture_check_chrome/2`), nil for a tincture that names
  none or whose chrome no longer holds, which then wears the default.

  Reads go straight to a protected ETS table owned by the GenServer, so
  lookups never queue behind a scan (which walks Arca and can be slow on
  an object-store backend). The table is named after the registered
  process name, so `server` must be that name (an atom), not a pid.

  A shell-plane UI cache, for signed-in people only: the public `/t/` route is
  served by `Sanctum.TinctureAccess`, not this table, so `list_tinctures/2`
  takes the signed-in person's `Sanctum.Context` like every other storage-derived
  reader. The table exists from `init/1` on (readers never crash) and
  populates LAZILY, one athanor at a time: the first `list_tinctures/2`
  for an athanor scans exactly that athanor (a `{:scanned, instance_id,
  athanor_id}` marker row remembers it), so boot never walks every
  athanor's tree and a server with a thousand furnaces pays only for the
  ones whose shell is actually opened.

  One table serves every open CYFR, and each row's key begins with its
  CYFR's id, so two CYFRs whose athanors share ids list, scan and reload
  only their own. A marker holds the opening it was scanned under: a
  later opening of the CYFR scans again on its first read, and closing an
  opening (`close/1`) drops the rows and the subscriptions it scanned.

  The marker holds the epoch the Compendium had acknowledged for the
  athanor's `entries/` root when the scan began
  (`Compendium.acknowledged_projection_epoch/3`). A read past
  the registry's barrier that finds the epoch moved rescans the athanor,
  so a tincture change reaches the table whether or not the domain's
  `%Cyfr.Bus.Tinctures{kind: :changed}` on the athanor's tinctures topic
  did.
  """

  use GenServer
  use Prima.InstanceParticipant

  require Logger

  alias Sanctum.Context

  # The entry tree's root and the Compendium's projection of it, pinned at
  # compile time from the one layout (`Prima.EntryPath`). The tree is
  # publisher first, so the whole root is walked and the tinctures are the
  # manifests the path grammar places at a `t` version directory.
  @entries_root hd(Prima.EntryPath.base_prefix())

  # -- Public API --

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  List the tinctures of the context's athanor. An unresolved athanor
  lists nothing.
  """
  @spec list_tinctures(atom(), Context.t()) :: [map()]
  def list_tinctures(server \\ __MODULE__, %Context{athanor_id: athanor_id} = ctx) do
    case athanor_id do
      id when is_binary(id) and id != "" ->
        ensure_scanned(server, ctx.instance, id, current_epoch(ctx))

        server
        |> :ets.match_object({{ctx.instance.id, id, :_, :_}, :_})
        |> Enum.map(fn {_key, tincture} -> tincture end)

      _unresolved ->
        []
    end
  end

  # First read for an athanor scans exactly that athanor, and so does a
  # read that finds the registry's acknowledged epoch moved since the scan.
  # A busy or restarting registry lists what the table already holds rather
  # than crashing the page, and so does an epoch that could not be read.
  defp ensure_scanned(server, instance, athanor_id, epoch) do
    unless current?(:ets.lookup(server, marker(instance, athanor_id)), instance, epoch) do
      GenServer.call(server, {:ensure_scanned, instance, athanor_id, epoch}, 30_000)
    end

    :ok
  catch
    :exit, _ -> :ok
    :error, :badarg -> :ok
  end

  # A marker is current for the opening that scanned it, at the epoch it
  # scanned.
  defp current?([{_marker, activation, _scanned_at}], %{activation: activation}, :unknown),
    do: true

  defp current?([{_marker, activation, epoch}], %{activation: activation}, epoch), do: true
  defp current?(_absent_moved_or_earlier, _instance, _epoch), do: false

  defp marker(%Prima.Instance{id: id}, athanor_id), do: {:scanned, id, athanor_id}

  # Past the registry's barrier: a change the reader's own write made is
  # acknowledged before the epoch is read.
  defp current_epoch(ctx) do
    case Compendium.acknowledged_projection_epoch(ctx, @entries_root) do
      {:ok, epoch} -> epoch
      {:error, _} -> :unknown
    end
  end

  # The epoch a scan starts from, read without reconciling: this process
  # derives nothing, and a change made while it scans moves the epoch past
  # what the marker records.
  defp scan_epoch(instance, athanor_id) do
    case Compendium.acknowledged_projection_epoch(
           scan_context(instance, athanor_id),
           @entries_root,
           await: false
         ) do
      {:ok, epoch} -> epoch
      {:error, _} -> :unknown
    end
  end

  @doc """
  Rescan one athanor's tinctures and replace exactly that athanor's rows.

  Reloads and prunes only the specified athanor's tinctures. Other
  athanors are refreshed by their own reload.
  """
  @spec reload_athanor(atom(), Prima.Instance.t(), String.t()) :: :ok
  def reload_athanor(server \\ __MODULE__, %Prima.Instance{} = instance, athanor_id)
      when is_binary(athanor_id) do
    GenServer.call(server, {:reload_athanor, instance, athanor_id}, 30_000)
  end

  # -- GenServer Callbacks --

  @doc """
  Forget what `instance`'s opening scanned: the rows and markers of each
  athanor scanned under that activation, and the subscriptions to their
  tinctures topics. A later opening's are left as they are.
  """
  @impl Prima.InstanceParticipant
  def close(%Prima.Instance{} = instance), do: close(__MODULE__, instance)

  @doc false
  @spec close(atom(), Prima.Instance.t()) :: :ok
  def close(server, %Prima.Instance{} = instance) do
    GenServer.call(server, {:close, instance}, 30_000)
  catch
    :exit, _not_running -> :ok
  end

  @impl true
  def init(opts) do
    table =
      opts
      |> Keyword.get(:name, __MODULE__)
      |> :ets.new([:named_table, :protected, :set, read_concurrency: true])

    {:ok, %{table: table, watching: MapSet.new()}}
  end

  @impl true
  def handle_call({:ensure_scanned, instance, athanor_id, epoch}, _from, state) do
    # Re-check under the serializing process: a second caller that queued
    # behind the first scan finds the marker and pays nothing.
    unless current?(:ets.lookup(state.table, marker(instance, athanor_id)), instance, epoch) do
      scan_athanor_into(state.table, instance, athanor_id, epoch)
    end

    {:reply, :ok, watch(state, instance, athanor_id)}
  end

  def handle_call(
        {:close, %Prima.Instance{id: id, activation: activation} = instance},
        _from,
        state
      ) do
    scanned =
      :ets.select(state.table, [
        {{{:scanned, id, :"$1"}, activation, :_}, [], [:"$1"]}
      ])

    state =
      Enum.reduce(scanned, state, fn athanor_id, state ->
        store_athanor_tinctures(state.table, instance, athanor_id, [])
        :ets.delete(state.table, marker(instance, athanor_id))
        unwatch(state, instance, athanor_id)
      end)

    {:reply, :ok, state}
  end

  @impl true
  def handle_call({:reload_athanor, instance, athanor_id}, _from, state) do
    count = scan_athanor_into(state.table, instance, athanor_id, scan_epoch(instance, athanor_id))
    Logger.info("[TinctureRegistry] reloaded #{count} tincture(s) for #{athanor_id}")
    {:reply, :ok, watch(state, instance, athanor_id)}
  end

  # Subscribed to each scanned athanor's tinctures topic, exactly once for
  # each CYFR — so a registry change lands here without the domain naming
  # this module.
  defp watch(state, %Prima.Instance{id: id} = instance, athanor_id) do
    if MapSet.member?(state.watching, {id, athanor_id}) do
      state
    else
      actor = Prima.Actor.in_athanor(instance, athanor_id)
      :ok = Cyfr.Bus.subscribe(actor, Cyfr.Bus.tinctures(actor))
      %{state | watching: MapSet.put(state.watching, {id, athanor_id})}
    end
  end

  defp unwatch(state, %Prima.Instance{id: id} = instance, athanor_id) do
    if MapSet.member?(state.watching, {id, athanor_id}) do
      actor = Prima.Actor.in_athanor(instance, athanor_id)
      :ok = Cyfr.Bus.unsubscribe(actor, Cyfr.Bus.tinctures(actor))
      %{state | watching: MapSet.delete(state.watching, {id, athanor_id})}
    else
      state
    end
  end

  # Only an opening that still acts writes: an ended one's reads cannot
  # reach the file, and the rows and marker under its CYFR's id are a
  # later opening's. A read that could not answer, its file closing under
  # it or its store failing, leaves the rows and writes no marker: with no
  # marker yet the next read scans again, and with an earlier one the last
  # good scan is listed until the epoch moves. Only an athanor archived or
  # gone loses its rows.
  defp scan_athanor_into(
         table,
         %Prima.Instance{activation: activation} = instance,
         athanor_id,
         epoch
       ) do
    with {:ok, ^activation} <- Arca.ControlPlane.owner(instance),
         {:ok, tinctures} <- athanor_tinctures(instance, athanor_id) do
      count = store_athanor_tinctures(table, instance, athanor_id, tinctures)
      :ets.insert(table, {marker(instance, athanor_id), activation, epoch})
      count
    else
      _ended_or_unreadable -> 0
    end
  end

  defp athanor_tinctures(instance, athanor_id) do
    case Sanctum.Tenancy.Athanors.get(instance, athanor_id) do
      {:ok, %{status: "active"} = athanor} -> scan_one(instance, athanor)
      {:ok, _archived} -> {:ok, []}
      {:error, :not_found} -> {:ok, []}
      {:error, _unreadable} -> :unreadable
    end
  end

  # The domain announced a change (`Compendium.ProjectionReconciler`
  # broadcasts on the athanor's tinctures topic after a replacement that
  # touched a tincture); this cache follows, under the opening the message
  # names, and only while that opening acts: a change of an opening that
  # has ended is dropped, so a late message never empties the rows from a
  # file it can no longer read. The topic's invocation kinds are the
  # console's activity feed, not this cache's business.
  @impl true
  def handle_info(
        %Cyfr.Bus.Tinctures{
          kind: :changed,
          athanor_id: athanor_id,
          instance: %Prima.Instance{} = instance
        },
        state
      ) do
    scan_athanor_into(state.table, instance, athanor_id, scan_epoch(instance, athanor_id))
    {:noreply, state}
  end

  def handle_info(%Cyfr.Bus.Tinctures{}, state), do: {:noreply, state}

  @impl true
  def handle_info(msg, state) do
    Prima.LoggerContext.unexpected(__MODULE__, msg)
    {:noreply, state}
  end

  # Insert the fresh rows first (a list insert is a single atomic ETS op),
  # then prune the athanor's keys that vanished — readers never observe an
  # empty table mid-reload, and a reload of one CYFR's athanor cannot
  # delete another athanor's rows, or another CYFR's. Returns the fresh
  # tincture count.
  defp store_athanor_tinctures(table, %Prima.Instance{id: id}, athanor_id, tinctures) do
    old_keys =
      :ets.select(table, [
        {{{id, athanor_id, :"$1", :"$2"}, :_}, [], [{{id, athanor_id, :"$1", :"$2"}}]}
      ])

    replace(table, id, old_keys, tinctures)
  end

  defp replace(table, id, old_keys, tinctures) do
    rows = Enum.map(tinctures, &{{id, &1.athanor_id, &1.publisher, &1.name}, &1})
    fresh_keys = MapSet.new(rows, fn {key, _} -> key end)

    :ets.insert(table, rows)

    for key <- old_keys, not MapSet.member?(fresh_keys, key), do: :ets.delete(table, key)

    length(rows)
  end

  # -- Scanning --

  # Scanning runs through Arca (`list_recursive` + `get`) so the registry
  # populates identically on the Local FS adapter and any configured
  # object-store adapter. Each athanor is opened with its own internal
  # context — paths are tenant-relative, so there is no reaching across
  # athanors from one context — and never through a whole-root filesystem
  # walk, so nothing outside a registered athanor is ever read. Its rows
  # are version-picked by `pick_latest_versions/1`.
  defp scan_one(instance, athanor) do
    with {:ok, tinctures} <- scan_athanor(instance, athanor),
         do: {:ok, pick_latest_versions(tinctures)}
  end

  # One athanor's tinctures, each carrying its route segment. An unreadable
  # tree logs and is `:unreadable`, which keeps what was listed before.
  defp scan_athanor(instance, athanor) do
    ctx = scan_context(instance, athanor.id)

    case Arca.list_recursive(
           Sanctum.Context.actor(ctx),
           Prima.EntryPath.base_prefix()
         ) do
      {:ok, leaves} ->
        segment = Sanctum.Tenancy.Athanors.route_slug(athanor)

        {:ok,
         leaves
         |> Compendium.manifest_leaves()
         |> Enum.flat_map(fn manifest_segs -> read_and_parse(ctx, manifest_segs, athanor.id) end)
         |> Enum.map(&put_segment(&1, segment))}

      {:error, reason} ->
        Logger.warning(
          "[TinctureRegistry] cannot list #{athanor.id}/#{@entries_root}: #{inspect(reason)}"
        )

        :unreadable
    end
  end

  defp scan_context(instance, athanor_id) do
    # Server-built roster scan (not cron), routed through the single
    # server-internal builder (auth_method: :system) and scoped to the one
    # athanor being scanned — its context is what names its tree.
    Sanctum.Context.internal(
      instance,
      user_id: "_system_scan",
      athanor_id: athanor_id,
      scope: :athanor,
      permissions: [:storage_read]
    )
  end

  defp put_segment(tincture, segment) do
    entry_url = Prima.TinctureUrl.path(segment, tincture.publisher, tincture.name)
    %{tincture | athanor_segment: segment, entry_url: entry_url}
  end

  defp read_and_parse(ctx, manifest_segs, athanor_id) do
    # Only a tincture's version directory counts: entries/ also holds the
    # reagents, which are not shown here. The seed bundle is not an athanor
    # and carries no route.
    if tincture_path?(manifest_segs) do
      case Arca.get(Sanctum.Context.actor(ctx), manifest_segs) do
        {:ok, raw} ->
          parse_manifest(ctx, manifest_segs, raw, athanor_id)

        {:error, reason} ->
          Logger.warning(
            "[TinctureRegistry] cannot read #{Enum.join(manifest_segs, "/")}: #{inspect(reason)}"
          )

          []
      end
    else
      []
    end
  end

  # A manifest exactly at a tincture's version directory — the one parser
  # (`Compendium.parse_entry_path/1`) decides, so a manifest nested
  # BELOW a version dir is refused instead of indexed with the wrong
  # version segments. Tenant-relative; the athanor is the scanning
  # context's.
  defp tincture_path?(segs),
    do: match?({:ok, %{kind: "t", rest: [_manifest]}}, Compendium.parse_entry_path(segs))

  defp parse_manifest(ctx, manifest_segs, raw, athanor_id) do
    with {:ok, %{} = manifest} <- Jason.decode(raw),
         {:ok, "t"} <- Prima.Manifest.kind(manifest),
         true <- is_binary(manifest["name"]) do
      version_segs = Enum.drop(manifest_segs, -1)
      tincture_block = manifest["tincture"] || %{}
      publisher = Prima.EntryPath.normalize_publisher(manifest["publisher"])
      name = manifest["name"]
      version = manifest["version"] || "0.1.0"

      entry_result = Compendium.tincture_entry(manifest)
      icon = tincture_block["icon"] || "palette"
      tagline = tincture_block["tagline"]

      # Convention auto-discovery via Arca.exists? (works for both Local and
      # S3). Manifest-declared media still wins for non-standard layouts.
      media_block = tincture_block["media"] || %{}
      discovered = Compendium.tincture_media(ctx, version_segs)

      media_icon = media_block["icon"] || discovered.icon

      media_previews =
        case media_block["previews"] do
          list when is_list(list) -> Enum.filter(list, &is_binary/1)
          _ -> discovered.previews
        end

      # The same reading publish and serve use. Indexing a tincture whose
      # entry the serve side will refuse lists something that 404s on the
      # first click — and says nothing about why.
      case {entry_result, blocked_image_refs(media_icon, media_previews)} do
        {{:error, refused}, _} ->
          Logger.warning(
            "[TinctureRegistry] skipping tincture at #{Enum.join(manifest_segs, "/")} — " <>
              "its entry is refused (#{refused})"
          )

          []

        {{:ok, entry}, []} ->
          [
            %{
              name: name,
              publisher: publisher,
              version: version,
              athanor_id: athanor_id,
              # Filled by the enumerating scan (scan_athanor/1).
              athanor_segment: nil,
              entry_url: nil,
              title: manifest["description"] || name,
              tagline: tagline,
              icon: icon,
              media_icon: media_icon,
              media_previews: media_previews,
              entry: entry,
              frame: declared_frame(manifest, manifest_segs),
              chrome: declared_chrome(ctx, manifest, version_segs, manifest_segs),
              segments: version_segs,
              manifest: manifest
            }
          ]

        {_entry, refs} ->
          Logger.warning(
            "[TinctureRegistry] skipping tincture at #{Enum.join(manifest_segs, "/")} — raster " <>
              "image assets are blocked until CSAM hash matching ships. Offending refs: " <>
              Enum.join(refs, ", ") <>
              ". Use SVG or remove the media entries to unblock."
          )

          []
      end
    else
      {:error, %Jason.DecodeError{} = err} ->
        Logger.warning(
          "[TinctureRegistry] invalid JSON in #{Enum.join(manifest_segs, "/")}: #{Exception.message(err)}"
        )

        []

      # A tincture whose manifest names no name.
      false ->
        Logger.warning(
          "[TinctureRegistry] tincture manifest missing 'name' field: #{Enum.join(manifest_segs, "/")}"
        )

        []

      # Blocks that make it another kind, or two kinds at once.
      _not_a_tincture ->
        []
    end
  end

  # The declared frame — its capabilities, whether it runs in the
  # background and its size hint — as the frame's rules read it
  # (`Compendium.tincture_declaration/1`), for the shell to grant from; nil
  # when the rules refuse the declaration. Such a tincture is still listed:
  # the publish check keeps it from being installed, and the shell opening
  # one reads the declaration again and renders its refusal, never a frame.
  defp declared_frame(manifest, manifest_segs) do
    case Compendium.tincture_declaration(manifest) do
      {:ok, declaration} ->
        declaration.frame

      {:error, {:invalid_tincture, refused}} ->
        Logger.warning(
          "[TinctureRegistry] tincture at #{Enum.join(manifest_segs, "/")} declares a frame " <>
            "the rules refuse (#{refused}); it opens no frame"
        )

        nil
    end
  end

  @doc """
  A desktop version's chrome tokens, read from its files under
  `version_segs` (the version's directory in the athanor's tree, as a
  listed card's `segments`) as the listing reads a listed version's:
  nil for a version that names no chrome, or whose declaration or chrome
  no longer holds. The shell reads it for a working version that is not
  the listed one.
  """
  @spec chrome(Context.t(), map(), [String.t()]) :: map() | nil
  def chrome(%Context{} = ctx, manifest, version_segs) when is_list(version_segs),
    do: declared_chrome(ctx, manifest, version_segs, version_segs ++ ["cyfr-manifest.json"])

  # A desktop's chrome tokens, read from the version's files as publish
  # read them; nil when it names no chrome, and nil, logged, when the
  # declaration or the chrome no longer holds to today's rules.
  defp declared_chrome(ctx, manifest, version_segs, manifest_segs) do
    actor = Sanctum.Context.actor(ctx)

    read = fn path ->
      case Arca.get(actor, version_segs ++ String.split(path, "/")) do
        {:ok, bytes} -> {:ok, bytes}
        {:error, _} -> :error
      end
    end

    # A declaration the rules refuse is `declared_frame/2`'s to log.
    with {:ok, declaration} <- Compendium.tincture_declaration(manifest) do
      case Compendium.tincture_check_chrome(declaration, read) do
        {:ok, tokens} ->
          tokens

        {:error, {:invalid_tincture, refused}} ->
          Logger.warning(
            "[TinctureRegistry] tincture at #{Enum.join(manifest_segs, "/")} wears the default " <>
              "chrome: #{refused}"
          )

          nil
      end
    else
      {:error, _refused} -> nil
    end
  end

  defp blocked_image_refs(media_icon, media_previews) do
    candidates = [media_icon | List.wrap(media_previews)]

    candidates
    |> Enum.filter(&is_binary/1)
    |> Enum.filter(&blocked_image?/1)
  end

  # Launch constraint: tinctures can't SURFACE raster image assets in the
  # discovery slots until CSAM hash matching (PhotoDNA) is live. Vector
  # (.svg) is allowed. The roster is the Compendium's rule map, read
  # where it is used, so the serve gate and the listing cannot drift.
  defp blocked_image?(path) when is_binary(path) do
    ext = path |> Path.extname() |> String.downcase()
    ext in Compendium.tincture_asset_rules().blocked_raster_extensions
  end

  defp blocked_image?(_), do: false

  # Select the latest tincture version using Prima.Semver.
  defp pick_latest_versions(tinctures) do
    tinctures
    |> Enum.group_by(fn t -> {t.athanor_id, t.publisher, t.name} end)
    |> Enum.map(fn {_key, versions} ->
      versions
      |> Prima.Semver.sort_desc_by(&(&1.version || "0.0.0"))
      |> hd()
    end)
  end
end
