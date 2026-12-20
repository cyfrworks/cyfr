# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Canvas do
  @moduledoc """
  A person's canvases as entries: writing a canvas version, activating
  a validated one, restoring the kept one, and the two reads, a canvas's
  versions document and the catalog of what a canvas may read. The
  `canvas` tool (`Compendium.Providers.Canvas`) is their one door.

  A canvas is a tincture of any publisher that declares the
  `tincture.canvas` block (`Prima.Manifest.Tincture.canvas?/1`), named by
  its canonical versionless reference (`t:alice.garden`); `write/2`
  writes only the person's own, `t:local.<name>`. Which of its versions a
  frame opens is its versions document (`Arca.CanvasVersions`), one
  fenced document per canvas in its athanor under the canvas's key, so
  two publishers' canvases of one name keep two documents: every change
  here publishes it at the revision it read, and a document published
  since answers `conflict` with nothing merged. A version is one the
  registry publishes, in its grammar, and which is newer is
  `Compendium.Semver`'s order.

    * `write/2` holds the canvas's files and declaration to their rules
      and, for a React canvas, builds it, before anything is written; then
      it allocates: it publishes the next version as `allocated`, one patch
      above every version the document allocated, the athanor installed or
      the seed ships, and only then creates that version's directory whole
      in one commit, refusing one that exists, and registers it. Two
      writers that read one document get distinct versions or one
      `conflict`, and no version's files are ever replaced; a failure after
      the allocation leaves a version number unused.
    * `activate/2` spends the validation credential of the frame a
      candidate version was trialled in, minted for that canvas's
      publisher, name and version, whatever the trial's outcome.
      `ready` activates the version, keeping the version it replaces.
      `ready` changes nothing for a version of the working one's
      precedence, and for an older version it publishes nothing and
      answers `conflict`. Any other outcome records the failure and
      nothing else.
    * `restore/2` makes the kept version the working one again, while it
      is still installed, and keeps the one it replaces.
    * A shipped canvas newer than what the athanor holds is one decision
      read twice: `offers/2`, what the person is offered (each one, marked
      where they changed it: `changed?/1`), and `follows/2`, the ones
      they never changed, which follow the release by themselves. A
      version edited by hand in place, or scaffolded or forked under the
      shipped name below the release's, reads unchanged and follows, kept
      one restore away. Apps that are no canvases do not follow: they have
      no trial before they show.

  A canvas never writes its own source, so nothing it reads reaches a
  version: it declares no system action and its credential reaches no
  route but its own open's streams, so it cannot call `write/2`, and the
  catalog a writer reads answers shapes, never values.

  The refusals are `Prima.Refusal`'s classes: a `forbidden` one carries
  its code at the end of its sentence (`not_validated`, `not_primary`);
  `not_owner` is the table's fixed answer. A frame is named by its frame
  id alone, and no answer, refusal or log line here repeats it.
  """

  require Logger

  alias Arca.CanvasVersions
  alias Compendium.EntryPath
  alias Sanctum.Context

  @kind "t"
  @first_version "0.1.0"
  @outcomes ~w(ready not_ready died)

  # The canvas block's parts `write/2` takes, each as an argument.
  @desktop_keys Prima.Manifest.Tincture.desktop_keys()

  # What one write may carry: the tool's own bounds, apart from the
  # athanor's storage cap, which the commit is held to as well.
  @max_files 64
  @max_bytes 524_288

  # The page every canvas's files hold, at their root.
  @page "index.html"

  # Where a React canvas's files live beside its page, and what they may
  # be there beyond a served type: the sources its build reads. Never
  # served, so they widen nothing a canvas serves.
  @source_dirs ~w(src public)
  @build_source_extensions ~w(.ts .tsx .jsx .json .css)

  @typedoc "A canvas-readable stream as the catalog lists it."
  @type catalog_stream :: %{
          name: String.t(),
          subject: String.t() | nil,
          shape: Prima.Canvas.Shape.t(),
          filter: String.t() | nil,
          refresh: boolean(),
          key: String.t() | nil,
          removal: String.t() | nil,
          reread: [String.t()],
          stale_after: pos_integer()
        }

  @typedoc "The catalog: every canvas-readable stream, by name."
  @type catalog :: %{streams: [catalog_stream()]}

  @typedoc "A canvas's versions document and the revision it was read at."
  @type versions :: %{
          canvas: String.t(),
          document: CanvasVersions.document(),
          revision: non_neg_integer()
        }

  @doc "The most files one write may carry."
  @spec max_files() :: pos_integer()
  def max_files, do: @max_files

  @doc "The most bytes of UTF-8 one write's files may take together."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc """
  The extensions a React canvas's files under `src/` and `public/` may
  end in beyond the served types (`Compendium.tincture_served_types/0`):
  the build's sources. A file at the root, and every file of a vanilla
  canvas, ends in a served type.
  """
  @spec build_source_extensions() :: [String.t()]
  def build_source_extensions, do: @build_source_extensions

  @doc "The templates a canvas is written on, by name (`Compendium.tincture_canvas_templates/0`)."
  @spec templates() :: [String.t()]
  def templates, do: Enum.map(Compendium.tincture_canvas_templates(), & &1.name)

  @doc """
  The outcomes a validation reports to `activate/2`: the page was ready,
  it was not ready by the deadline, or it died.
  """
  @spec outcomes() :: [String.t()]
  def outcomes, do: @outcomes

  @doc """
  Write a new version of the canvas `name` from `args`: `"name"`,
  `"template"` (one of `templates/0`), `"files"` (an object from each
  file's relative path to its UTF-8 text) and the canvas block's parts,
  each optional: `"data"` (the canvas-readable streams it reads),
  `"feeds"` (the feeds it reads, by name), `"prefs"` and
  `"chrome"` (the path of its chrome declaration among `files`), as
  `Prima.Manifest.Tincture.Desktop` reads them.

  The files are at most #{@max_files}, of at most #{@max_bytes} bytes
  together; each path is a safe relative one and none is the manifest,
  which the write makes. They hold the page, `#{@page}`. A vanilla
  canvas's files each end in a served type. A React canvas's files are
  its page and files under `src/` and `public/`, which may also be the
  build's sources (`build_source_extensions/0`). Neither is one of the
  template's own files, which are its scaffold's, the card pieces among
  them (`Compendium.Scaffold.template_files/2`), nor a path beneath one.

  The manifest (the canvas block of the parts given, the template's
  entry and build) is held to the manifest's grammar, the tincture rules
  and the streams a canvas may read, a
  name some installed version of which is not a canvas is a `conflict`,
  and a React canvas is built (`Compendium.Builds.build_staged/3`), its
  build's refusal answered as it stands; then the whole version, its
  chrome among it, is held to the publish check. All of
  that comes before anything is allocated, so a refused write allocates
  nothing. Then the next version is allocated and its directory created
  whole in one commit, exactly the files, the template's files, for React
  the build's `dist/`, and the manifest, counted against the
  athanor's storage like any tenant content, and registered.

  Answers `%{canvas, version, reference}`, the reference pinned to the
  version. It writes no layout, opens no stream and activates nothing: a
  browser validates the version before it is used.
  """
  @spec write(Context.t(), map()) ::
          {:ok, %{canvas: String.t(), version: String.t(), reference: String.t()}}
          | {:error, term()}
  def write(%Context{} = ctx, args) when is_map(args) do
    with {:ok, name} <- name(Map.get(args, "name")),
         {:ok, template} <- template(Map.get(args, "template")),
         {:ok, files} <- files(Map.get(args, "files"), template, template_files(name, template)),
         desktop = desktop(args),
         :ok <- declaration(manifest(name, @first_version, template, desktop)),
         {:ok, _installed} <- canvas_name(ctx, name),
         {:ok, version_files} <- version_files(ctx, name, template, files),
         :ok <- publishable(manifest(name, @first_version, template, desktop), version_files),
         {:ok, version} <- allocate(ctx, name),
         :ok <-
           commit(ctx, name, version, manifest(name, version, template, desktop), version_files),
         :ok <- register(ctx, name, version) do
      {:ok, %{canvas: name, version: version, reference: reference(name, version)}}
    end
  end

  def write(%Context{}, _args),
    do:
      {:error,
       {:invalid_argument,
        "write takes name, template, files and the canvas block's " <>
          Enum.join(@desktop_keys, ", ")}}

  @doc """
  Activate, or record the failure of, the canvas version a frame
  trialled: `args` names the `"canvas"` by its canonical versionless
  reference, its `"version"` in the registry's grammar, the `"frame"` id
  it was trialled in and the trial's `"outcome"`
  (#{Enum.join(@outcomes, ", ")}).

  The version must be an installed canvas version of that canvas
  (`not_found` otherwise). The frame's validation credential for that
  canvas's publisher, name and version, at its release digest, is spent
  first, for every outcome, and nothing is activated without it: a
  credential minted for another canvas's trial is not spent and
  activates nothing. `forbidden` (`not_validated`) for a frame holding none,
  `not_owner` on a member that lost its slot, `forbidden`
  (`not_primary`) from a frame's own context. Then the document is
  published at the revision read, `working` the version and `kept` the
  one it replaces, the failure
  cleared; or, for any other outcome, `failed` the version, the outcome
  and now, and nothing else. `ready` for a version of the working one's
  precedence, the working version itself or another build of it,
  publishes nothing and answers the document as it stands, so the
  working build stays and the kept version stays the way back. `ready`
  for a version older than the working one, in version order, publishes
  nothing and answers `conflict`: a newer version of the canvas is
  working, and `working` and `kept` stay as they were.

  Answers `%{canvas, version, activated, revision, document}`, where
  `activated` is true only for `ready` with the version named the
  document's working one.
  """
  @spec activate(Context.t(), map()) :: {:ok, map()} | {:error, term()}
  def activate(%Context{} = ctx, args) when is_map(args) do
    with {:ok, canvas} <- canvas(Map.get(args, "canvas")),
         {:ok, version} <- version(Map.get(args, "version")),
         {:ok, frame} <- frame(Map.get(args, "frame")),
         {:ok, outcome} <- outcome(Map.get(args, "outcome")),
         {:ok, digest} <- release_digest(ctx, canvas, version),
         :ok <- consume(ctx, frame, canvas, version, digest),
         {:ok, stored, revision} <- document(ctx, canvas),
         {:ok, document, published} <- trial(ctx, canvas, stored, revision, version, outcome) do
      {:ok,
       %{
         canvas: canvas.reference,
         version: version,
         activated: outcome == "ready" and document.working == version,
         revision: published,
         document: document
       }}
    end
  end

  def activate(%Context{}, _args),
    do: {:error, {:invalid_argument, "activate takes canvas, version, frame and outcome"}}

  @doc """
  Make the kept version of the canvas `reference` names, by its canonical
  versionless reference, its working one again, and keep the version it
  replaces. A canvas with no kept version, or whose kept
  version is no longer an installed canvas version, is `not_found`.
  The document is published at the revision read, so a restore racing
  an activation is one `conflict`.

  Answers `%{canvas, revision, document}`.
  """
  @spec restore(Context.t(), term()) :: {:ok, map()} | {:error, term()}
  def restore(%Context{} = ctx, reference) do
    with {:ok, canvas} <- canvas(reference),
         {:ok, stored, revision} <- document(ctx, canvas),
         {:ok, kept} <- kept(stored, canvas),
         {:ok, installed} <- installed(ctx, canvas),
         :ok <- still_installed(installed, canvas, kept),
         restored = %{stored | working: kept, kept: stored.working},
         {:ok, published} <- publish(ctx, canvas, restored, revision) do
      {:ok, %{canvas: canvas.reference, revision: published, document: restored}}
    end
  end

  @doc """
  The versions document of the canvas `reference` names, by its
  canonical versionless reference, and the revision it was read at. A
  canvas installed with no document yet answers the empty document at
  revision 0; a reference with no installed canvas version is
  `not_found`; a bare name, or a reference that names a version, is
  `invalid_argument`.
  """
  @spec versions(Context.t(), term()) :: {:ok, versions()} | {:error, term()}
  def versions(%Context{} = ctx, reference) do
    with {:ok, canvas} <- canvas(reference),
         {:ok, installed} <- installed(ctx, canvas),
         :ok <- some_canvas(canvas, installed),
         {:ok, stored, revision} <- document(ctx, canvas) do
      {:ok, %{canvas: canvas.reference, document: stored, revision: revision}}
    end
  end

  @typedoc """
  A shipped canvas newer than what the athanor holds: its `name`, the
  shipped `version` a pull brings, `ref` naming that version, `held`,
  the newest version the athanor holds of it, nil when it holds none,
  and `changed`, true only when its versions say the person changed it
  (`changed?/1`), so it is kept back until they update it.
  """
  @type offer :: %{
          ref: String.t(),
          name: String.t(),
          version: String.t(),
          held: String.t() | nil,
          changed: boolean()
        }

  @typedoc "A version the athanor holds, as its listing or its rows name it."
  @type held :: %{
          required(:publisher) => String.t() | nil,
          required(:name) => String.t(),
          required(:version) => String.t(),
          optional(atom()) => term()
        }

  @doc """
  What the person is offered of the canvases CYFR ships: each one the
  athanor holds no version of, to install, and each it holds only older
  than the shipped version, to update, `changed` where they changed it
  (`changed?/1`). One never changed is offered too, though it follows the
  release by itself at the next start (`follows/2`), so a copy refused
  there still leaves the person a way; once it is held it is no offer. A
  canvas whose versions cannot be read is offered, not `changed`. `held`
  is the athanor's listing, whose newest version on the shipped line
  decides "newer", the athanor's own among them, so a newer own version
  is never offered an older one. A seed that cannot be read offers
  nothing. Preferences reads every offer; the dock tells only of a
  `changed` one.
  """
  @spec offers(Context.t(), [held()]) :: [offer()]
  def offers(%Context{} = ctx, held) when is_list(held) do
    case newer(ctx, held) do
      {:ok, newer} -> for {offer, state} <- newer, do: %{offer | changed: state == :changed}
      {:error, _unread} -> []
    end
  end

  @doc """
  The shipped canvases that follow the release in this athanor: each one
  it holds only older versions of and never changed (`changed?/1`), with
  the revision of its versions the decision read. The boot's seed sync
  pulls each as Update pulls it (`Compendium.Provisioning.sync_seeds/1`),
  asking `unchanged/3` as the copy commits, and the shell's trial moves
  the person onto it at the next showing. A canvas whose versions cannot
  be read does not follow and is answered apart, with why. A seed that
  cannot be read is `{:error, term}`.

  A version of a shipped canvas edited by hand through Files or the
  `source` tool, in place and not as a new version, is not told apart by
  the rows: it follows all the same, and the edited version stays the
  kept one, one restore away. So does a version the person scaffolded or
  forked under the shipped name, numbered below the release's: it has no
  `allocated` and no restore. Only canvases follow: an app that is no
  canvas has no trial before it shows.
  """
  @spec follows(Context.t(), [held()]) ::
          {:ok, %{follow: [{offer(), non_neg_integer()}], unread: [{offer(), term()}]}}
          | {:error, term()}
  def follows(%Context{} = ctx, held) when is_list(held) do
    with {:ok, newer} <- newer(ctx, held) do
      {:ok,
       %{
         follow: for({offer, {:follows, revision}} <- newer, do: {offer, revision}),
         unread: for({offer, {:unread, reason}} <- newer, do: {offer, reason})
       }}
    end
  end

  @doc """
  Whether the versions of the shipped canvas `name` are still at
  `revision`, the one its follow was decided on, read from their row
  alone: `:ok`, or `{:error, :changed}` once anything was published
  since (a version written, a restore, a trial's outcome). It is the
  check its pull asks as it commits (`Arca.Overlay.commit_unit/4`'s
  `verify:`), under the commit's write lock, so a person who writes a
  version or restores one meanwhile is not overridden.
  """
  @spec unchanged(Context.t(), String.t(), non_neg_integer()) ::
          :ok | {:error, :changed | term()}
  def unchanged(%Context{} = ctx, name, revision)
      when is_binary(name) and is_integer(revision) do
    key = Prima.EntryRef.canvas_key(EntryPath.default_publisher(), name)

    case CanvasVersions.revision(Context.actor(ctx), key) do
      {:ok, ^revision} -> :ok
      {:ok, _moved} -> {:error, :changed}
      {:error, _} = error -> error
    end
  end

  @doc """
  Whether a canvas's versions say the person changed it, so a newer
  shipped version is offered and never taken by itself: a write allocated
  a version of it (`allocated`, Aqua's or the person's), or a restore
  stands (its kept version is newer than its working one).
  """
  @spec changed?(Arca.CanvasVersions.document()) :: boolean()
  def changed?(%{allocated: allocated, working: working, kept: kept}) do
    is_binary(allocated) or
      (is_binary(kept) and is_binary(working) and Compendium.Semver.compare(kept, working) == :gt)
  end

  # Each shipped canvas newer than the athanor's newest version of it, with
  # its state: to install (none held), changed (held and changed),
  # following (held and unchanged), or unread.
  defp newer(ctx, held) do
    local = EntryPath.default_publisher()

    with {:ok, shipped} <- Compendium.Provenance.shipped_canvases(ctx.instance) do
      {:ok,
       Enum.flat_map(shipped, fn %{name: name, version: version} ->
         newest = newest_held(held, local, name)

         if is_nil(newest) or Compendium.Semver.strictly_newer?(version, newest) do
           offer = %{
             ref: Prima.EntryRef.build(@kind, local, name, version),
             name: name,
             version: version,
             held: newest,
             changed: false
           }

           [{offer, state(ctx, offer)}]
         else
           []
         end
       end)}
    end
  end

  defp state(_ctx, %{held: nil}), do: :install

  defp state(ctx, %{name: name}) do
    case document(ctx, canvas(EntryPath.default_publisher(), name)) do
      {:ok, document, revision} ->
        if changed?(document), do: :changed, else: {:follows, revision}

      {:error, reason} ->
        {:unread, reason}
    end
  end

  defp newest_held(held, local, name) do
    held
    |> Enum.filter(&(&1.name == name and EntryPath.normalize_publisher(&1.publisher) == local))
    |> Enum.map(& &1.version)
    |> Enum.reduce(nil, fn version, newest ->
      if is_nil(newest) or Compendium.Semver.strictly_newer?(version, newest),
        do: version,
        else: newest
    end)
  end

  @doc """
  What a canvas may read, derived from the operation table and never
  written by hand: every stream whose declaration carries a shape
  (`Sanctum.Catalog.streams/0`), sorted by name, each with its subject
  grammar (the source of its anchored expression, or nil for none), its
  shape, its filter, whether it refreshes, and its delivery: `key`,
  `removal`, `reread` and `stale_after`. Shapes and names, never a value.

  ## The delivery contract

  Every stream the catalog lists is a picture of items, delivered to a
  canvas over its stream connection (`Emissary.Web.FrameSocket`, whose
  messages `Prima.TinctureWire` spells) the same way:

    * **Snapshot first, then changes.** An open stream is handed its
      current items, each an event whose `data` is marked
      `"refresh": true`, then `snapshot` with `at`, when the read began:
      the picture is whole as of then. Each event after it is one change.
    * **Items.** An item is named by the field `key` names, stable for its
      life; a stream whose `key` is nil is one item. A change carries its
      item whole; one whose key is null names no item, a notice to show
      and never to hold.
    * **Revision and freshness.** Every payload carries `revision`, a
      whole number, and `at`, a time. On one subscription, a change of an
      item delivered after another carries a higher revision, whatever
      the clock of the member that told it, so a page keeps, per item,
      the change of the highest revision it heard; an equal revision is
      one change heard twice. A revision promises that order of delivery
      on its subscription and nothing more: it is no count of changes,
      it does not say which of two members' changes committed first, and
      it is not compared across subscriptions, so a page opening a
      stream again keeps the picture it is handed. Owners stamp a change
      after its commit (a feed's result by its sequence, every other
      change by the time it is told, in microseconds), and no item of a
      snapshot is stamped later than its read began, `at` in whatever
      form it takes, so on one clock a change the read did not see
      outranks its item. `at` is when the owner told the change.
    * **Removal.** An item that leaves is a change whose `kind` is the
      stream's `removal`, naming the item by its key; a stream whose
      `removal` is nil keeps its items.
    * **Reread.** A change whose `kind` is one of the stream's `reread`
      says only that the picture moved, and is answered with a fresh
      picture in its place.
    * **Resync.** When a page cannot be told every change, it is handed
      a fresh picture rather than a hole: `resync`, the items, then
      `snapshot`. The picture is read again at half its `stale_after`, on
      a reread, and when the connection fell too far behind; the SDK
      opens a stream again after its connection broke. The page replaces
      its picture: an item the new one does not name is gone. A picture
      is read beside the connection, never by it, within a deadline, and
      the changes that come meanwhile follow the picture.
    * **States.** Besides live, a stream is in one of three states the
      page is told as events, never as a hang: `unavailable`, its picture
      cannot be read now, with when it is tried again; `stale`, the
      picture is `stale_after` old and no fresh one came, whatever its
      read does, and it stays so until a fresh picture comes; `denied`, the frame's
      credential no longer covers the stream, which ends and opens again
      only under a new credential. A stream of a hidden canvas is `suspended`, told
      nothing: the endpoint ends it with its frame's suspended credential,
      saying so (`Prima.TinctureWire.ended_reasons/0`), and the SDK opens
      it again once the canvas is shown, its fresh picture a resync; it is
      denied only if its credential no longer covers it then.

  The delivery fields carry no content: `key` names a field the stream
  projects already, `revision` is a number and `at` a time.
  """
  @spec catalog(Context.t()) :: {:ok, catalog()}
  def catalog(%Context{}) do
    streams =
      for %Prima.Provider.Stream{shape: shape} = stream <- Sanctum.Catalog.streams(),
          not is_nil(shape) do
        %{
          name: stream.name,
          subject: stream.subject,
          shape: shape,
          filter: stream.filter,
          refresh: not is_nil(stream.refresh),
          key: stream.key,
          removal: stream.removal,
          reread: stream.reread,
          stale_after: stream.stale_after
        }
      end

    {:ok, %{streams: Enum.sort_by(streams, & &1.name)}}
  end

  # ---------------------------------------------------------------------------
  # Arguments
  # ---------------------------------------------------------------------------

  defp name(name) when is_binary(name) do
    case Prima.EntryRef.validate_name(name) do
      :ok -> {:ok, name}
      {:error, reason} -> {:error, {:invalid_argument, "a canvas's name: #{reason}"}}
    end
  end

  defp name(_name), do: {:error, {:invalid_argument, "a canvas's name is an entry's name"}}

  # A canvas is named by its tincture's versionless reference in its
  # canonical spelling, of any publisher: its publisher, name and key.
  defp canvas(reference) when is_binary(reference) do
    with {:ok, %Prima.EntryRef{kind: @kind, version: nil} = parsed} <-
           Prima.EntryRef.parse(reference),
         true <- Prima.EntryRef.to_string(parsed) == reference,
         :ok <- Prima.EntryRef.validate_namespace(parsed.namespace),
         :ok <- Prima.EntryRef.validate_name(parsed.name) do
      {:ok, canvas(parsed.namespace, parsed.name)}
    else
      _ -> not_a_reference()
    end
  end

  defp canvas(_reference), do: not_a_reference()

  defp canvas(publisher, name),
    do: %{
      reference: Prima.EntryRef.build(@kind, publisher, name),
      publisher: publisher,
      name: name,
      key: Prima.EntryRef.canvas_key(publisher, name)
    }

  defp not_a_reference,
    do:
      {:error,
       {:invalid_argument,
        "a canvas is named by its tincture's reference with no version, " <>
          "spelt as t:<publisher>.<name>"}}

  defp template(template) do
    case Enum.find(Compendium.tincture_canvas_templates(), &(&1.name == template)) do
      %{} = found -> {:ok, found}
      nil -> invalid("template is one of #{Enum.join(templates(), ", ")}")
    end
  end

  # The files, each refused by its path or the bound it passes, before
  # anything else is read: the count, then each path and its text in path
  # order, then the bytes together, then the page.
  defp files(files, template, template_files) when is_map(files) and not is_struct(files) do
    if map_size(files) > @max_files do
      invalid(
        "files holds #{map_size(files)} files; a canvas version is written with at most " <>
          "#{@max_files}"
      )
    else
      with :ok <- each_file(files, template, template_files),
           :ok <- total_bytes(files),
           :ok <- page(files) do
        {:ok, files}
      end
    end
  end

  defp files(_files, _template, _template_files),
    do: invalid("files is an object from each file's relative path to its text")

  defp each_file(files, template, template_files) do
    files
    |> Enum.sort()
    |> Enum.reduce_while(:ok, fn {path, text}, :ok ->
      case file(path, text, template, template_files) do
        :ok -> {:cont, :ok}
        {:error, _} = refused -> {:halt, refused}
      end
    end)
  end

  defp file(path, text, template, template_files) when is_binary(path) do
    segments = String.split(path, "/")
    own = own_file(segments, template_files)

    cond do
      Prima.PathSafety.validate_segments(segments) != :ok ->
        invalid("files: #{inspect(path, printable_limit: 120)} is not a safe relative path")

      List.last(segments) == EntryPath.manifest_name() ->
        invalid("files: #{path} is the manifest, which the write makes itself")

      own == path ->
        invalid(
          "files: #{path} is the #{template.name} template's own, so files does not name it"
        )

      own != nil ->
        invalid(
          "files: #{path} is beneath #{own}, the #{template.name} template's own, so files " <>
            "does not name it"
        )

      not is_binary(text) or not String.valid?(text) ->
        invalid("files: #{path} is not UTF-8 text")

      true ->
        placed(path, segments, not is_nil(template.build))
    end
  end

  defp file(path, _text, _template, _template_files),
    do: invalid("files: #{inspect(path, printable_limit: 120)} is not a relative path")

  # The template's own file that `segments` names or lies beneath, or nil:
  # a version cannot hold a file and a folder of one name.
  defp own_file(segments, template_files),
    do: Enum.find(Map.keys(template_files), &List.starts_with?(segments, String.split(&1, "/")))

  # Where a file may be and what it may end in: a vanilla canvas serves
  # every file, and a React one serves only its build, so beside its page
  # its files are the build's input under `src/` and `public/`.
  defp placed(path, segments, built?) do
    extension = path |> Path.extname() |> String.downcase()
    served? = Map.has_key?(Compendium.tincture_served_types(), extension)

    cond do
      not built? or path == @page ->
        if served?,
          do: :ok,
          else: invalid("files: #{path} does not end in a type a canvas serves")

      hd(segments) not in @source_dirs or length(segments) < 2 ->
        invalid(
          "files: #{path} is not #{@page} or under src/ or public/, as a react canvas's files are"
        )

      served? or extension in @build_source_extensions ->
        :ok

      true ->
        invalid("files: #{path} is neither a type a canvas serves nor a source its build reads")
    end
  end

  defp total_bytes(files) do
    total = files |> Map.values() |> Enum.map(&byte_size/1) |> Enum.sum()

    if total > @max_bytes,
      do:
        invalid(
          "files are #{total} bytes together; a canvas version is written with at most " <>
            "#{@max_bytes}"
        ),
      else: :ok
  end

  defp page(files) do
    if Map.has_key?(files, @page),
      do: :ok,
      else: invalid("files holds no #{@page}, the canvas's page")
  end

  # The canvas block of the parts `args` names; the manifest's grammar
  # holds each to its shape.
  defp desktop(args),
    do:
      for(
        {key, value} <- Map.take(args, @desktop_keys),
        not is_nil(value),
        into: %{},
        do: {key, value}
      )

  defp version(version) do
    if CanvasVersions.version?(version),
      do: {:ok, version},
      else:
        {:error, {:invalid_argument, "a canvas version is a version as the registry spells one"}}
  end

  # The frame id is named, never echoed: a caller that put a bearer here
  # must not find it in the refusal.
  defp frame(frame) do
    if Prima.TinctureWire.frame_id?(frame),
      do: {:ok, frame},
      else:
        {:error, {:invalid_argument, "frame is the id of the frame the version was trialled in"}}
  end

  defp outcome(outcome) when outcome in @outcomes, do: {:ok, outcome}

  defp outcome(_outcome),
    do: {:error, {:invalid_argument, "the outcome is one of #{Enum.join(@outcomes, ", ")}"}}

  # ---------------------------------------------------------------------------
  # The declaration
  # ---------------------------------------------------------------------------

  defp manifest(name, version, template, desktop) do
    tincture = %{"canvas" => desktop, "entry" => template.entry}

    %{
      "name" => name,
      "version" => version,
      "tincture" =>
        if(template.build,
          do: Map.put(tincture, "build", %{"tool" => template.build}),
          else: tincture
        )
    }
  end

  # The whole version as publish holds it, at the first version, since the
  # version is the one thing publish does not read: the manifest, the
  # files, and for React the template's files and the build.
  defp publishable(manifest, version_files) do
    pairs = [
      {[EntryPath.manifest_name()], Jason.encode!(manifest)}
      | Enum.map(version_files, fn {path, bytes} -> {String.split(path, "/"), bytes} end)
    ]

    case Compendium.TinctureValidator.validate_from_pairs(pairs) do
      {:ok, _validated} -> :ok
      {:error, sentence} when is_binary(sentence) -> invalid(sentence)
    end
  end

  # What publish holds a canvas version to, before anything is allocated:
  # the manifest's grammar, the rules and the streams a canvas reads. The
  # version is the one thing it does not read.
  defp declaration(manifest) do
    table = Sanctum.Catalog.streams()

    with :ok <- grammar(manifest),
         {:ok, declaration} <- Compendium.tincture_declaration(manifest),
         :ok <- Compendium.tincture_check_streams(declaration, table) do
      :ok
    else
      {:error, {:invalid_tincture, sentence}} -> {:error, {:invalid_argument, sentence}}
      {:error, _} = refusal -> refusal
    end
  end

  defp grammar(manifest) do
    case Prima.Manifest.validate(manifest, &Arca.Storage.valid_guest_path?/1) do
      :ok ->
        :ok

      {:error, {:invalid_manifest, [failure | _]}} ->
        {:error, {:invalid_argument, Prima.Manifest.words(failure)}}
    end
  end

  # ---------------------------------------------------------------------------
  # Installed and shipped versions
  # ---------------------------------------------------------------------------

  # Every installed version of the canvas's tincture, once the entry
  # projection reflects the tree, and whether it is a canvas.
  defp installed(ctx, canvas) do
    with :ok <- Compendium.ProjectionReconciler.await(ctx, "entries"),
         {:ok, rows} <-
           Arca.EntryStorage.list_entries(Context.actor(ctx),
             name: canvas.name,
             publisher: canvas.publisher,
             kind: @kind,
             limit: :none
           ) do
      {:ok, Enum.map(rows, &%{version: &1.version, canvas?: canvas_manifest?(&1.manifest)})}
    else
      {:error, reason} -> unavailable("The Compendium", reason)
    end
  end

  # A stored manifest that does not decode is damage: it declares no
  # canvas block, so the version is refused as a canvas.
  defp canvas_manifest?(manifest) do
    case Prima.Manifest.decode_strict(manifest) do
      {:ok, %{"tincture" => %{"canvas" => %{}}}} -> true
      {:ok, _no_desktop} -> false
      {:error, :malformed_manifest} -> false
    end
  end

  # A name some installed version of which is no canvas is refused before
  # a build is asked for, and again at the allocation, which reads the
  # versions afresh.
  defp canvas_name(ctx, name) do
    canvas = own(name)

    with {:ok, installed} <- installed(ctx, canvas),
         :ok <- canvas_only(canvas, installed),
         do: {:ok, installed}
  end

  # The next version, published as allocated at the revision read.
  defp allocate(ctx, name) do
    canvas = own(name)

    with {:ok, installed} <- canvas_name(ctx, name),
         {:ok, shipped} <- shipped(ctx.instance, name),
         {:ok, stored, revision} <- document(ctx, canvas),
         version = next_version([stored.allocated | Enum.map(installed, & &1.version) ++ shipped]),
         {:ok, _published} <- publish(ctx, canvas, %{stored | allocated: version}, revision) do
      {:ok, version}
    end
  end

  # The person's own canvas `name`, the one `write/2` writes.
  defp own(name), do: canvas(EntryPath.default_publisher(), name)

  defp canvas_only(canvas, installed) do
    if Enum.all?(installed, & &1.canvas?),
      do: :ok,
      else:
        {:error,
         {:conflict,
          "#{canvas.reference} is installed as a tincture that is not a canvas; " <>
            "a canvas takes a name of its own"}}
  end

  defp some_canvas(canvas, installed) do
    if Enum.any?(installed, & &1.canvas?),
      do: :ok,
      else: {:error, {:not_found, "Canvas", canvas.reference}}
  end

  # A kept version is restored only while it is an installed canvas
  # version.
  defp still_installed(installed, canvas, kept) do
    if Enum.any?(installed, &(&1.version == kept and &1.canvas?)),
      do: :ok,
      else: not_a_canvas_version(canvas, kept)
  end

  defp shipped(instance, name) do
    case Compendium.Provenance.shipped_versions(instance, @kind, name) do
      {:ok, versions} -> {:ok, versions}
      {:error, reason} -> unavailable("The shipped entries", reason)
    end
  end

  # One patch above the highest version any source names, so the version
  # a write allocates was never allocated, installed or shipped.
  defp next_version(versions) do
    versions
    |> Enum.flat_map(fn version ->
      case is_binary(version) && Compendium.Semver.parse(version) do
        {:ok, parsed} -> [parsed]
        _ -> []
      end
    end)
    |> Enum.max(Version, fn -> nil end)
    |> case do
      nil -> @first_version
      %Version{major: major, minor: minor, patch: patch} -> "#{major}.#{minor}.#{patch + 1}"
    end
  end

  # The installed canvas version's release digest: what its validation
  # credential was minted for.
  defp release_digest(ctx, canvas, version) do
    case Compendium.Entry.inspect_entry(ctx, pinned(canvas, version)) do
      {:ok, %{"release_digest" => "sha256:" <> _ = digest} = entry} ->
        if canvas_manifest?(entry["manifest"]),
          do: {:ok, digest},
          else: not_a_canvas_version(canvas, version)

      {:ok, _unreleased} ->
        not_a_canvas_version(canvas, version)

      {:error, {:not_found, _}} ->
        not_a_canvas_version(canvas, version)

      {:error, reason} ->
        unavailable("The Compendium", reason)
    end
  end

  defp not_a_canvas_version(canvas, version),
    do: {:error, {:not_found, "Canvas version", pinned(canvas, version)}}

  # ---------------------------------------------------------------------------
  # Activation
  # ---------------------------------------------------------------------------

  # The credential is spent only when it was minted for this canvas's
  # trial: its publisher, name and version, at the release digest.
  defp consume(ctx, frame, canvas, version, digest) do
    trialled = %{
      reference: %{publisher: canvas.publisher, name: canvas.name, version: version},
      version_digest: digest
    }

    case Sanctum.TinctureAuth.consume_validation(ctx, frame, trialled) do
      :ok ->
        :ok

      {:error, :not_validated} ->
        forbidden(
          :not_validated,
          "That frame holds no validation credential for this canvas version, " <>
            "so nothing is activated (not_validated)"
        )

      {:error, :not_owner} ->
        {:error, :not_owner}

      {:error, :not_primary} ->
        forbidden(
          :not_primary,
          "Only a person's session or key reports a validation, never a frame (not_primary)"
        )

      {:error, :no_athanor} ->
        {:error, :no_athanor}

      {:error, :unavailable} ->
        {:error, {:unavailable, "Validation credential"}}
    end
  end

  # `ready` for a version of the working one's precedence changes nothing:
  # publishing the working version would make it its own kept one and lose
  # the way back, and another build of it is no newer, so the working build
  # stays. `ready` for a version older than the working one, in version
  # order, is a late report, and never moves the canvas back past what is
  # working.
  defp trial(ctx, canvas, %{working: working} = stored, revision, version, "ready")
       when is_binary(working) do
    case Compendium.Semver.compare(version, working) do
      :eq ->
        {:ok, stored, revision}

      :lt ->
        {:error,
         {:conflict,
          "a newer version of canvas #{canvas.reference} is working (#{working}), " <>
            "so #{version} is not activated"}}

      :gt ->
        published_trial(ctx, canvas, stored, revision, version, "ready")
    end
  end

  defp trial(ctx, canvas, stored, revision, version, outcome),
    do: published_trial(ctx, canvas, stored, revision, version, outcome)

  defp published_trial(ctx, canvas, stored, revision, version, outcome) do
    document = after_trial(stored, version, outcome)

    with {:ok, published} <- publish(ctx, canvas, document, revision) do
      {:ok, document, published}
    end
  end

  defp after_trial(stored, version, "ready"),
    do: %{stored | working: version, kept: stored.working, failed: nil}

  defp after_trial(stored, version, outcome) do
    at = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    %{stored | failed: %{version: version, outcome: outcome, at: at}}
  end

  defp kept(%{kept: nil}, canvas),
    do: {:error, {:not_found, "Kept version of canvas", canvas.reference}}

  defp kept(%{kept: kept}, _canvas), do: {:ok, kept}

  # ---------------------------------------------------------------------------
  # The versions document
  # ---------------------------------------------------------------------------

  defp document(ctx, canvas) do
    case CanvasVersions.get(Context.actor(ctx), canvas.key) do
      {:ok, %{document: document, revision: revision}} -> {:ok, document, revision}
      {:error, :not_found} -> {:ok, CanvasVersions.empty(), 0}
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  defp publish(ctx, canvas, document, revision) do
    case CanvasVersions.publish(Context.actor(ctx), canvas.key, document, revision) do
      {:ok, published} -> {:ok, published}
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  # A document published since the revision was read is the one refusal
  # the caller can act on, by reading again; a member that lost its slot
  # is the table's own; the storage cap keeps a sentence of its own; every
  # other failure wrote nothing and is answered as a retry.
  defp refusal(:stale),
    do: {:conflict, "the canvas's versions changed since they were read — read them again"}

  defp refusal(:not_owner), do: :not_owner
  defp refusal(:corrupt), do: {:corrupt, {:digest, "The canvas's versions"}}

  defp refusal({:storage, {:limit_reached, :athanor_storage_bytes, cap}}),
    do: {:invalid_argument, "the athanor's storage cap of #{cap} bytes is reached"}

  defp refusal(reason) do
    Logger.warning(
      "[Compendium.Canvas] a canvas's versions were not read or published: #{inspect(reason)}"
    )

    {:unavailable, "Canvas versions"}
  end

  # ---------------------------------------------------------------------------
  # The version's files
  # ---------------------------------------------------------------------------

  # A vanilla canvas's version holds its files and the template's. A React
  # canvas's holds its sources, the template's files and its build under
  # `dist/`, built from those before anything is allocated.
  defp template_files(name, template), do: Compendium.Scaffold.template_files(name, template.name)

  defp version_files(_ctx, name, %{build: nil} = template, files),
    do: {:ok, Map.merge(files, template_files(name, template))}

  defp version_files(ctx, name, template, files) do
    sources = Map.merge(files, template_files(name, template))

    with {:ok, %{files: built}} <-
           Compendium.Builds.build_staged(ctx, sources, reference: reference(name)) do
      {:ok, Map.merge(sources, Map.new(built, fn {path, bytes} -> {"dist/" <> path, bytes} end))}
    end
  end

  # The version's directory, created whole in one commit and never over
  # one that exists: its files and its manifest, and nothing else.
  defp commit(ctx, name, version, manifest, version_files) do
    manifest_bytes = Jason.encode!(manifest)
    unit = EntryPath.version_dir(@kind, EntryPath.default_publisher(), name, version)

    files =
      Enum.map(version_files, fn {path, bytes} -> {String.split(path, "/"), bytes} end) ++
        [{[EntryPath.manifest_name()], manifest_bytes}]

    bytes = Enum.reduce(files, 0, fn {_path, content}, sum -> sum + byte_size(content) end)

    case Arca.Overlay.commit_unit(Context.actor(ctx), unit, {:files, files},
           cap: {:checked, bytes},
           if_absent: true
         ) do
      {:ok, _written} ->
        :ok

      {:error, :exists} ->
        {:error,
         {:conflict,
          "#{reference(name, version)} already exists, and a canvas version is never replaced"}}

      {:error, reason} ->
        if Prima.Refusal.reason?(reason),
          do: {:error, reason},
          else: unavailable("Storage", reason)
    end
  end

  defp register(ctx, name, version) do
    unit = EntryPath.version_dir(@kind, EntryPath.default_publisher(), name, version)

    case Compendium.Registry.register_from_arca(ctx, unit) do
      {:ok, _entry} ->
        :ok

      {:error, sentence} when is_binary(sentence) ->
        {:error,
         {:invalid_argument, "#{reference(name, version)} was not registered: #{sentence}"}}

      {:error, reason} ->
        if Prima.Refusal.reason?(reason),
          do: {:error, reason},
          else: unavailable("The entry registry", reason)
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp reference(name),
    do: Prima.EntryRef.build(@kind, EntryPath.default_publisher(), name)

  defp reference(name, version),
    do: Prima.EntryRef.build(@kind, EntryPath.default_publisher(), name, version)

  defp pinned(canvas, version),
    do: Prima.EntryRef.build(@kind, canvas.publisher, canvas.name, version)

  defp invalid(sentence), do: {:error, {:invalid_argument, sentence}}

  defp forbidden(code, sentence),
    do: {:error, %Prima.Refusal{class: :forbidden, reason: code, message: sentence}}

  defp unavailable(what, reason) do
    Logger.warning("[Compendium.Canvas] #{what} could not answer: #{inspect(reason)}")
    {:error, {:unavailable, what}}
  end
end
