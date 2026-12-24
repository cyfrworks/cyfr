# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prism.Frames do
  @moduledoc """
  The shell's frames: every tincture frame one shell view creates,
  places, freezes, discards and attributes a message to, and which
  thread's canvas the glass shows. A plain value held in the view's
  assigns; it starts no process.

  ## Keys

  Each frame is held under one key, one frame per key:

    * `{:canvas, subject}` — the live frame of a thread's canvas, at the
      version the shell opened, `subject` being the thread's: `daily` for
      the daily thread, or a workspace thread's id (`open_thread/4`);
    * `{:validation, subject}` — the hidden, inert frame a candidate
      version of that thread's canvas is trialled in (`open_validation/5`);
    * `{:app, subject, ref}` — the tincture `ref` (versionless) opened over
      that thread's canvas where the thread's arrangement places it
      (`show_thread/6`);
    * `{:full, tincture_id}` — a tincture launched from the picker
      (`launch/3`), or a visit of a tincture shared with the person,
      under the share's id (`visit/4`).

  A tincture belongs to the canvas it was opened on. Only this module's own
  open path makes a frame under a canvas or a validation key.

  ## A thread's frame

  A thread's canvas frame is opened for the thread it is handed and runs
  the canvas it is handed: which canvas a thread runs is its caller's
  decision, and nothing here reads a layout. Its credential is minted with
  the subject (`Sanctum.TinctureAuth.mint_frame_credential/5`), so its row
  names the thread through every renewal and resume, and its handshake
  carries the thread's kind, id and title, the shell's and never anything
  a frame or a page sends. Its apps stand under its subject, placed from
  the thread's arrangement, so two threads' apps are apart. Every frame of
  a shell lives in the view's process and holds a credential row of the
  view's own CYFR, so a thread id two CYFRs share names two frames, each
  with its own row.

  A thread's canvas shows a file only of a card of the thread its row is
  bound to (`show_file/3`): the binding is read from the credential's row
  at the call, never from the frame or what it sent, and the file from
  the post under the person's context. A daily thread's canvas reaches
  the cards of every daily thread of the athanor, as its stream does
  (`Arca.Cards`).

  ## A visit

  A visit's frame is the visitor's, in the visitor's athanor, as every
  frame is: it opens the share's owner's active release as the share's
  read answered it (`Sanctum.TinctureAccess.get_shared/3` at `:active`),
  its release digest pinned on its credential's row, which names the
  share (`Sanctum.TinctureAuth.mint_frame_credential/5`, the share's id in
  the thread's argument), and its files are served under an asset
  credential naming the share, read in the owner's athanor. It renews,
  resumes, suspends and closes under the visitor's own context. An
  owner's new version reaches a visit only through a new frame.

  ## Opening

  An open reads the version's declaration through `Compendium`, and mints
  the frame's credential bound to the person, the tincture version and its
  release digest and a fresh frame id: a frame opens on its release
  alone. No URL carries the frame credential.

  A frame's sandbox isolates the tincture's code, not what it is handed:
  whatever a frame is given, its bearer included, is disclosed to the
  tincture, so what a frame may be given is bounded where it is handed
  out — by its declaration and its credential — never by the sandbox.

    * A canvas or validation frame opens only a version that declares the
      canvas block (`Prima.Manifest.Tincture.canvas?/1`), and an app or a
      launched frame never opens one. Anything else is refused
      `:undeclared`.
    * One builder makes every canvas frame, live or validation,
      so its address, its sandbox and its handshake have one definition.
      Its `src` is the canvas's page (`Prima.TinctureWire.page_path/2`)
      under an asset credential for the version, its `sandbox` the
      canvas's (`Compendium.tincture_canvas_sandbox_tokens/0`) and it has
      no `allow`. It holds its handshake's `canvas` block: the mode, its
      data path and the streams the served version's stored declaration
      names, of which a shared thread's canvas those it is admitted there
      (`Sanctum.Streams.shared_thread_reads?/1`), never anything a frame
      or a page sends; the version's canvas
      block (`desktop`), whose controls and preferences schema the shell
      reads; the chrome tokens of the version it serves (`chrome`, as the
      card holds them, `Prism.TinctureRegistry.chrome/3`); and the asset
      credential its page is served under (`asset`), which the shell names
      the chrome's files with.
    * Any other frame takes its `sandbox` and `allow` from the rules for
      the capabilities it declares (`frame_attributes/2`), and its page is
      served under an asset credential (`Prima.TinctureUrl`'s `/_s/`
      path).

  A step that refuses leaves a frame in state `:refused` that renders its
  refusal and holds no credential. A frame remembers the actions its
  version declares (`actions`), which is what the shell reads before it
  honours a verb that needs one.

  ## Placements

  An app stands over its thread's canvas as the thread's arrangement
  places it (`Prima.Layout`): a `{:window, geometry}`, a
  `{:tile, side, share}` or `:full`, at its `stack` (the arrangement's
  `order`: the stacking order of windows, the left-to-right order of
  tiles), and `minimised` or not. In the hand posture every app stands
  `:full`, whatever the arrangement stores for it, in stacking order. An
  arrangement that places a held app anew, moved, resized, raised,
  minimised or restored, keeps its frame: its id, its credential and its
  page stay. Only closing an app, or an arrangement that no longer places
  it, discards its frame.

  ## The canvases and visibility

  The visible canvas is the value's (`visible_canvas/1`): the subject of
  the thread shown (`show_thread/6`), none before the first. The active frame
  is a launch, or else the visible canvas's topmost app that is not
  minimised, when that app is `full` (`active/1`): it alone is visible.
  A window or a tile raised above a full app ends its cover: the full app
  keeps its placement and waits hidden beneath until it is raised again.
  With no frame active, the visible canvas's frame and its windows and
  tiles that are not minimised are visible.
  Every other canvas and its apps are hidden, a minimised app is hidden,
  and a validation frame is never visible.

  A hidden frame that does not declare `background` is frozen: its
  credential is suspended through Sanctum before the view signals it to
  stop, and a suspension that cannot be recorded discards the frame. A
  hidden canvas is frozen whatever its declaration says. A shown frame's
  credential is resumed before it is signalled live, and the resume
  rotates its bearer (`Sanctum.TinctureAuth.resume_frame/2`), a canvas's
  as an app's: a frame hidden past its deadline is resumed under a new
  bearer with a deadline of its own while the person's session or key
  stands. A resume that fails revokes the credential and leaves the frame
  showing its refusal. A validation frame is never frozen or thawed: its
  credential is never suspended.

  ## Renewal

  A frame remembers its credential's `deadline`. While it is live, a
  frame that is not a validation's, a shown canvas's included, is renewed
  before that deadline (`renew/4`, `Sanctum.TinctureAuth.renew_frame/2`):
  its bearer is rotated and its deadline moves. A new bearer from a
  renewal or a resume replaces the frame's own while its handshake has
  not happened, and is otherwise queued for the view to hand the frame
  over its port (`take_replacements/1`), never kept, as the handshake's
  credential message.

  ## Attribution and the handshake

  A message is attributed to the live frame whose id it names and that
  this value holds; a frozen or refused frame acts on nothing, and any
  other message is dropped and counted (`drop_message/1`). A frame's
  bearer is handed over once (`handshake/3`): a canvas or validation
  frame's beside its `canvas` block (`Prima.TinctureWire.canvas_handshake/5`),
  with the desktop's preferences, appearance and person the shell read
  for it; any other frame's beside the subject it was opened on, if any
  (`put_subject/3`, `Prima.TinctureWire.frame_handshake/2`). A bearer
  that replaces it later reaches the frame only as a replacement.

  ## Ending

  Every credential minted is remembered until it is revoked, and
  `revoke_all/2` revokes each one; the view calls it on every path that
  ends it.

  The pure transitions — placement, visibility, attribution, the
  handshake and the signals the view sends — take no context and touch
  no store. The functions that take a context first are the effects:
  each reaches a credential only through `Sanctum.TinctureAuth`.
  """

  require Logger

  alias Sanctum.Context
  alias Sanctum.TinctureAuth

  @typedoc "Where an app stands over its canvas."
  @type app_placement ::
          :full
          | {:window, Prima.Layout.geometry()}
          | {:tile, Prima.Layout.side(), pos_integer()}

  @typedoc """
  The apps placed over one thread's canvas: its subject (`id`) and its
  `apps` in one posture.
  """
  @type apps_over :: %{id: String.t(), apps: [Prima.Layout.app()]}

  @typedoc "Where a frame sits."
  @type placement :: :canvas | :validation | app_placement()

  @typedoc "A versionless tincture reference, as the layout names one."
  @type ref :: String.t()

  @typedoc "The key a frame is held under: one frame per key."
  @type key ::
          {:canvas, String.t()}
          | {:validation, String.t()}
          | {:app, String.t(), ref()}
          | {:full, String.t()}

  @typedoc "A frame's state."
  @type state :: :live | :frozen | :refused

  @typedoc "Why a frame renders a refusal instead of a page."
  @type refusal :: :unavailable | :undeclared | :unregistered | :refused

  @typedoc """
  A tincture as the shell lists it: its card id, which is its versionless
  reference (`ref_of/1`), publisher, name, version, manifest and entry.
  """
  @type card :: %{
          required(:id) => String.t(),
          required(:publisher) => String.t(),
          required(:name) => String.t(),
          required(:version) => String.t(),
          required(:manifest) => map() | nil,
          required(:entry) => String.t() | nil,
          optional(atom()) => term()
        }

  @typedoc """
  A canvas frame's handshake block as the frame holds it: its `mode`,
  `data_path` and `streams` (`Prima.TinctureWire.canvas_handshake/5`).
  """
  @type canvas :: %{String.t() => term()}

  @typedoc """
  The thread a canvas frame is opened for: its `kind`, `daily`,
  `workspace` or `shared`, its `id`, `daily`, the workspace thread's id or
  the shared thread's, which is the frame's subject, and its `title`, as
  the handshake carries them
  (`Prima.TinctureWire.canvas_handshake/5`).
  """
  @type thread :: %{kind: String.t(), id: String.t(), title: String.t()}

  @typedoc """
  What the shell does with a file a thread's canvas asks it to show: a
  picture opens in its large view, any other file downloads.
  """
  @type showing :: {:picture | :download, Arca.Cards.file()}

  @typedoc "One frame."
  @type frame :: %{
          key: key(),
          id: String.t(),
          tincture_id: String.t(),
          reference: %{publisher: String.t(), name: String.t(), version: String.t()},
          src: String.t() | nil,
          sandbox: String.t() | nil,
          allow: String.t() | nil,
          state: state(),
          refusal: refusal() | nil,
          credential_id: String.t() | nil,
          bearer: String.t() | nil,
          deadline: DateTime.t() | nil,
          placement: placement(),
          stack: non_neg_integer(),
          minimised: boolean(),
          visible: boolean(),
          background: boolean(),
          actions: [String.t()],
          canvas: canvas() | nil,
          desktop: Prima.Manifest.Tincture.Desktop.t() | nil,
          chrome: map() | nil,
          asset: String.t() | nil,
          subject: %{String.t() => String.t()} | nil,
          thread: %{String.t() => String.t()} | nil,
          share: String.t() | nil,
          owner: String.t() | nil,
          digest: String.t() | nil
        }

  @typedoc "What the view signals a frame: its id and `frozen` or `live`."
  @type signal :: %{frame: String.t(), state: String.t()}

  @typedoc """
  What a frame's bridge is handed at its handshake: its credential, and a
  canvas frame's `canvas` block beside it.
  """
  @type handshake :: %{required(:credential) => String.t()} | %{String.t() => term()}

  @typedoc "A bearer that replaces one frame's own, for the view to hand that frame."
  @type replacement :: %{frame: String.t(), credential: String.t()}

  @typedoc """
  What a renewal did: `:renewed`, the frame's bearer rotated; `:retry`, the
  store or the member could not answer; `:expired`, the credential ran out
  and is left to expire; `:refused`, the frame revoked and showing its
  refusal; `:stale`, nothing, for a frame not held live at that deadline.
  """
  @type renewal :: :renewed | :retry | :expired | :refused | :stale

  @typedoc """
  A mint of a frame credential: `Sanctum.TinctureAuth.mint_frame_credential/4`
  or `mint_validation_credential/4`, which take the same arguments.
  """
  @type mint :: (Context.t(), map(), String.t(), String.t() ->
                   {:ok, %{credential: String.t(), id: String.t(), deadline: DateTime.t()}}
                   | {:error, term()})

  @type t :: %__MODULE__{
          frames: %{key() => frame()},
          order: [key()],
          active: key() | nil,
          minted: [String.t()],
          dropped: non_neg_integer(),
          canvas: String.t() | nil,
          posture: Prima.Layout.posture_name(),
          replacements: [replacement()],
          ended: [key()]
        }

  # The picture types (`picture?/1`).
  @picture_types ~w(image/png image/jpeg image/gif image/webp)

  defstruct frames: %{},
            order: [],
            active: nil,
            minted: [],
            dropped: 0,
            canvas: nil,
            posture: "desk",
            replacements: [],
            ended: []

  # ============================================================================
  # Pure: reading
  # ============================================================================

  @doc "No frames, and no canvas shown."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Every frame held, in the order it was opened."
  @spec list(t()) :: [frame()]
  def list(%__MODULE__{frames: frames, order: order}),
    do: Enum.map(order, &Map.fetch!(frames, &1))

  @doc "The frame held under `key`, or nil."
  @spec get(t(), key()) :: frame() | nil
  def get(%__MODULE__{frames: frames}, key), do: Map.get(frames, key)

  @doc "The subject of the thread whose canvas the glass shows, or nil before the first."
  @spec visible_canvas(t()) :: String.t() | nil
  def visible_canvas(%__MODULE__{canvas: canvas}), do: canvas

  @doc """
  The active `full` frame, shown above everything: a launch, or else the
  visible canvas's topmost app that is not minimised, when it is `full`.
  An app of another canvas is never active.
  """
  @spec active(t()) :: frame() | nil
  def active(%__MODULE__{} = t) do
    case t.active && get(t, t.active) do
      %{} = launch ->
        launch

      _none ->
        case t
             |> list()
             |> Enum.filter(&shown_app?(t, &1))
             |> Enum.max_by(& &1.stack, fn -> nil end) do
          %{placement: :full} = full -> full
          _top -> nil
        end
    end
  end

  defp shown_app?(t, %{key: {:app, id, _}, minimised: false}), do: id == t.canvas
  defp shown_app?(_t, _frame), do: false

  @doc "The posture the value arranges for, `desk` or `hand`."
  @spec posture(t()) :: Prima.Layout.posture_name()
  def posture(%__MODULE__{posture: posture}), do: posture

  @doc "How many frame messages were dropped."
  @spec dropped(t()) :: non_neg_integer()
  def dropped(%__MODULE__{dropped: dropped}), do: dropped

  @doc """
  The bearers queued for frames already handed theirs, in the order they
  were rotated, and the value without them: the view hands each to its
  frame and keeps none.
  """
  @spec take_replacements(t()) :: {[replacement()], t()}
  def take_replacements(%__MODULE__{replacements: replacements} = t),
    do: {replacements, %{t | replacements: []}}

  @doc """
  The visits ended because their credential was found revoked
  (`end_visit/3`), and the value without them: the view tells the person
  once and keeps none.
  """
  @spec take_ended(t()) :: {[key()], t()}
  def take_ended(%__MODULE__{ended: ended} = t), do: {ended, %{t | ended: []}}

  @doc """
  Whether the frame is one the view renews: live, holding a deadline, and
  not a validation's, whose credential is never renewed. A shown canvas is
  renewed as any frame is; a hidden one is frozen, so it is not.
  """
  @spec renewable?(frame()) :: boolean()
  def renewable?(%{state: :live, key: {:validation, _id}}), do: false
  def renewable?(%{state: :live, deadline: %DateTime{}}), do: true
  def renewable?(_frame), do: false

  @doc "Whether `key` is a canvas frame's: a canvas's or a validation's."
  @spec canvas_key?(term()) :: boolean()
  def canvas_key?({:canvas, id}) when is_binary(id), do: true
  def canvas_key?({:validation, id}) when is_binary(id), do: true
  def canvas_key?(_key), do: false

  @doc "The subject of the thread a key belongs to, or nil for a launch."
  @spec canvas_of(key()) :: String.t() | nil
  def canvas_of({kind, id}) when kind in [:canvas, :validation], do: id
  def canvas_of({:app, id, _ref}), do: id
  def canvas_of({:full, _tincture_id}), do: nil

  @doc "Whether the live frame `frame` declares the action `operation` (`tool.action`)."
  @spec declares?(frame(), String.t()) :: boolean()
  def declares?(%{actions: actions}, operation) when is_binary(operation),
    do: operation in actions

  def declares?(_frame, _operation), do: false

  @doc """
  The versionless reference of a listed card, or a frame's `reference`:
  `t:<publisher>.<name>`.
  """
  @spec ref_of(%{
          required(:publisher) => String.t(),
          required(:name) => String.t(),
          optional(atom()) => term()
        }) :: ref()
  def ref_of(%{publisher: publisher, name: name}),
    do: Prima.EntryRef.build("t", publisher, name)

  @doc """
  The reference pinned to the version a card, or a frame's `reference`,
  names: what its frame opens.
  """
  @spec version_ref(%{
          required(:publisher) => String.t(),
          required(:name) => String.t(),
          required(:version) => String.t(),
          optional(atom()) => term()
        }) :: String.t()
  def version_ref(%{publisher: publisher, name: name, version: version}),
    do: Prima.EntryRef.build("t", publisher, name, version)

  # ============================================================================
  # Pure: the declaration and the layout
  # ============================================================================

  @doc """
  The frame's `sandbox` and `allow` attributes for the capabilities it
  asks for, derived by `Compendium`'s rules: `sandbox` always carries
  `allow-scripts` and `allow-forms` and never `allow-same-origin`, and
  each other token or permission is present only for a capability asked
  for. A capability the declaration does not list is refused as
  `{:undeclared_capability, names}`; one no frame has, with the rules' own
  refusal.
  """
  @spec frame_attributes(Prima.Manifest.Tincture.t(), [String.t()]) ::
          {:ok, %{sandbox: String.t(), allow: String.t(), capabilities: [String.t()]}}
          | {:error, {:undeclared_capability, [String.t()]} | {:invalid_tincture, String.t()}}
  def frame_attributes(%Prima.Manifest.Tincture{frame: frame}, requested)
      when is_list(requested) do
    with [] <- Enum.reject(requested, &(&1 in frame.capabilities)),
         {:ok, tokens} <- Compendium.tincture_sandbox_tokens(requested),
         {:ok, allow} <- Compendium.tincture_allow_attribute(requested) do
      {:ok, %{sandbox: Enum.join(tokens, " "), allow: allow, capabilities: Enum.sort(requested)}}
    else
      [_ | _] = undeclared -> {:error, {:undeclared_capability, Enum.uniq(undeclared)}}
      {:error, _refusal} = refused -> refused
    end
  end

  @doc """
  Whether the card is a canvas: its declaration carries the desktop
  block. A declaration that does not hold to the rules is no canvas.
  """
  @spec canvas?(card()) :: boolean()
  def canvas?(%{manifest: manifest}) do
    case Compendium.tincture_declaration(manifest) do
      {:ok, declaration} -> Prima.Manifest.Tincture.canvas?(declaration)
      {:error, _refused} -> false
    end
  end

  def canvas?(_card), do: false

  @doc """
  The listed card a versionless layout reference names, or nil when no
  tincture it names is installed.
  """
  @spec resolve(ref(), [card()]) :: card() | nil
  def resolve(ref, cards) when is_binary(ref) and is_list(cards) do
    case Prima.EntryRef.parse(ref) do
      {:ok, %Prima.EntryRef{kind: "t", namespace: publisher, name: name}} ->
        Enum.find(cards, &(&1.publisher == publisher and &1.name == name))

      _ ->
        nil
    end
  end

  def resolve(_ref, _cards), do: nil

  @doc """
  The frames placed over the canvas `arranged` in `posture` (a thread's
  subject with the apps of its arrangement), each with its key, its placement, its stack,
  whether it is minimised and the card it opens: every app whose tincture
  is installed, in the arrangement's order. In the hand every app is
  `:full`.
  """
  @spec placements(apps_over(), [card()], Prima.Layout.posture_name()) :: [
          {key(), app_placement(), non_neg_integer(), boolean(), card()}
        ]
  def placements(%{id: subject, apps: apps}, cards, posture) do
    for %{tincture: ref, order: order, minimised: minimised} = app <- apps,
        card = resolve(ref, cards),
        do: {{:app, subject, ref}, app_placement(app, posture), order, minimised, card}
  end

  @doc """
  The placement a layout app stands in for `posture`: in the hand, `:full`
  whatever the layout stores; on the desk, its window, its tile or full.
  """
  @spec app_placement(Prima.Layout.app(), Prima.Layout.posture_name()) :: app_placement()
  def app_placement(_app, "hand"), do: :full
  def app_placement(%{placement: :window, geometry: geometry}, _desk), do: {:window, geometry}

  def app_placement(%{placement: :tile, side: side, share: share}, _desk),
    do: {:tile, side, share}

  def app_placement(%{placement: :full}, _desk), do: :full

  # ============================================================================
  # Pure: attribution and the handshake
  # ============================================================================

  @doc """
  The live frame `frame_id` names, when this value holds it. A frozen or
  refused frame, and an id this value never held, attribute nothing.
  """
  @spec attribute(t(), term()) :: {:ok, frame()} | :error
  def attribute(%__MODULE__{} = t, frame_id) when is_binary(frame_id) do
    case find(t, frame_id) do
      %{state: :live} = frame -> {:ok, frame}
      _frozen_refused_or_unknown -> :error
    end
  end

  def attribute(%__MODULE__{}, _frame_id), do: :error

  @doc """
  The bearer of frame `frame_id`, handed over once: the answer holds the
  frame without it, so a second ask gets `:error`, as does an id this
  value never held.
  """
  @spec hand_over(t(), term()) :: {:ok, String.t(), t()} | :error
  def hand_over(%__MODULE__{} = t, frame_id) when is_binary(frame_id) do
    case find(t, frame_id) do
      %{bearer: bearer, key: key} = frame when is_binary(bearer) ->
        {:ok, bearer, put_frame(t, key, %{frame | bearer: nil})}

      _spent_or_unknown ->
        :error
    end
  end

  def hand_over(%__MODULE__{}, _frame_id), do: :error

  @doc """
  What frame `frame_id`'s bridge is handed, once (`hand_over/2`): a
  canvas or validation frame's bearer and its `canvas` block, the canvas
  handshake (`Prima.TinctureWire.canvas_handshake/5`) with `desktop`, the
  preferences, appearance and person the shell read for it, and the
  thread a thread's canvas was opened for; any other frame's bearer and
  the subject it was opened on, if any
  (`Prima.TinctureWire.frame_handshake/2`). Only a frame held under a
  canvas or validation key is answered a `canvas` block.
  """
  @spec handshake(t(), term(), map() | nil) :: {:ok, handshake(), frame(), t()} | :error
  def handshake(%__MODULE__{} = t, frame_id, desktop) do
    case hand_over(t, frame_id) do
      {:ok, bearer, t} ->
        %{key: key, id: id, canvas: canvas, thread: thread} = frame = find(t, frame_id)

        if canvas_key?(key) and is_map(canvas),
          do:
            {:ok,
             Prima.TinctureWire.canvas_handshake(
               id,
               bearer,
               canvas["mode"],
               canvas["streams"],
               with_thread(desktop, thread)
             ), frame, t},
          else: {:ok, Prima.TinctureWire.frame_handshake(bearer, frame.subject), frame, t}

      :error ->
        :error
    end
  end

  # The thread is the frame's own, set when it was opened: whatever the
  # block was handed under that name gives way to it.
  defp with_thread(desktop, nil), do: desktop
  defp with_thread(%{} = desktop, thread), do: Map.put(desktop, "thread", thread)

  @doc """
  The frame `frame_id` this value holds, live or not, or nil.
  """
  @spec find_frame(t(), term()) :: frame() | nil
  def find_frame(%__MODULE__{} = t, frame_id), do: find(t, frame_id)

  @doc """
  Give the app under `key` the subject it is opened on: one whose bearer
  is not handed over yet is handed it at its handshake (`handshake/3`);
  one that runs is the view's to tell (`subject_due?/1`). A canvas, a
  refused frame or none keeps what it holds.
  """
  @spec put_subject(t(), key(), map()) :: t()
  def put_subject(%__MODULE__{} = t, key, subject) do
    case get(t, key) do
      %{key: {kind, _, _}, state: state} = frame when kind == :app and state != :refused ->
        put_frame(t, key, %{frame | subject: subject})

      %{key: {:full, _}, state: state} = frame when state != :refused ->
        put_frame(t, key, %{frame | subject: subject})

      _canvas_refused_or_none ->
        t
    end
  end

  @doc """
  Whether `frame` runs past its handshake, so a subject given to it now
  reaches it only when the view tells its bridge: its bearer was handed
  over and it is not refused.
  """
  @spec subject_due?(frame() | nil) :: boolean()
  def subject_due?(%{bearer: nil, state: state, subject: subject})
      when state != :refused and is_map(subject),
      do: true

  def subject_due?(_frame), do: false

  @doc "Count one dropped frame message."
  @spec drop_message(t()) :: t()
  def drop_message(%__MODULE__{dropped: dropped} = t), do: %{t | dropped: dropped + 1}

  # ============================================================================
  # Pure: placement and visibility
  # ============================================================================

  @doc """
  Forget the frame under `key`. When it was the active launch, the latest
  launch still held becomes active.
  """
  @spec forget(t(), key()) :: t()
  def forget(%__MODULE__{} = t, key) do
    t = %{t | frames: Map.delete(t.frames, key), order: List.delete(t.order, key)}

    if t.active == key,
      do: %{t | active: t.order |> Enum.filter(&match?({:full, _}, &1)) |> List.last()},
      else: t
  end

  @doc """
  Make the launch under `key` the active frame. Any other key changes
  nothing: an app is active by its placement and stack (`active/1`).
  """
  @spec activate(t(), key()) :: t()
  def activate(%__MODULE__{} = t, {:full, _} = key) do
    if get(t, key), do: %{t | active: key}, else: t
  end

  def activate(%__MODULE__{} = t, _key), do: t

  @doc """
  Put the active launch under `key` out of sight with its frame kept, so
  the visible canvas and its apps show, every other launch staying out of
  sight too, and settle visibility, which freezes it. Launched again
  (`launch/3`, `visit/4`), it shows as it was. Any other key, or a launch
  that is not active, changes nothing.
  """
  @spec minimise_launch(Context.t(), t(), key()) :: t()
  def minimise_launch(%Context{} = ctx, %__MODULE__{active: key} = t, {:full, _} = key),
    do: settle(ctx, %{t | active: nil})

  def minimise_launch(%Context{}, %__MODULE__{} = t, _key), do: t

  @doc """
  Each frame's visibility: with a frame active (`active/1`), it alone is
  visible; with none, the visible canvas's frame and its windows and tiles
  that are not minimised are. A validation frame is never visible.
  """
  @spec visibility(t()) :: t()
  def visibility(%__MODULE__{} = t) do
    active = active(t)

    frames =
      Map.new(t.frames, fn {key, frame} ->
        {key, %{frame | visible: visible?(frame, active, t.canvas)}}
      end)

    %{t | frames: frames}
  end

  defp visible?(%{key: {:validation, _}}, _active, _canvas), do: false
  defp visible?(%{key: key}, %{key: active}, _canvas), do: key == active
  defp visible?(%{key: {:canvas, id}}, nil, canvas), do: id == canvas
  defp visible?(%{key: {:app, _, _}, minimised: true}, nil, _canvas), do: false
  defp visible?(%{key: {:app, id, _}, placement: {:window, _}}, nil, canvas), do: id == canvas

  defp visible?(%{key: {:app, id, _}, placement: {:tile, _, _}}, nil, canvas), do: id == canvas
  defp visible?(_full, nil, _canvas), do: false

  @doc """
  The credential transitions visibility asks for, in frame order: a
  hidden live frame that does not declare `background` is to freeze — a canvas
  whatever it declares — and a visible frozen frame to thaw. A validation
  frame is left as it is.
  """
  @spec plan(t()) :: [{:freeze | :thaw, key()}]
  def plan(%__MODULE__{} = t) do
    t
    |> list()
    |> Enum.flat_map(fn
      %{key: {:validation, _}} ->
        []

      %{state: :live, visible: false, key: key} = frame ->
        if runs_hidden?(frame), do: [], else: [{:freeze, key}]

      %{state: :frozen, visible: true, key: key} ->
        [{:thaw, key}]

      _steady ->
        []
    end)
  end

  # A canvas's background is read as false, whatever its declaration says.
  defp runs_hidden?(%{key: {:canvas, _}}), do: false
  defp runs_hidden?(%{background: background}), do: background == true

  @doc "The frame under `key`, frozen."
  @spec freeze(t(), key()) :: t()
  def freeze(t, key), do: transition(t, key, &%{&1 | state: :frozen})

  @doc "The frame under `key`, live."
  @spec thaw(t(), key()) :: t()
  def thaw(t, key), do: transition(t, key, &%{&1 | state: :live})

  @doc "The frame under `key`, refused as `refusal`: it holds no bearer and renders the refusal."
  @spec refuse(t(), key(), refusal()) :: t()
  def refuse(t, key, refusal),
    do: transition(t, key, &%{&1 | state: :refused, refusal: refusal, bearer: nil})

  @doc """
  What the view signals the frames both values hold whose state moved
  between live and frozen: `%{frame: id, state: "frozen" | "live"}`.
  """
  @spec signals(t(), t()) :: [signal()]
  def signals(%__MODULE__{} = before, %__MODULE__{} = later) do
    for %{key: key, id: id, state: state} <- list(later),
        state in [:live, :frozen],
        %{id: ^id, state: previous} <- [get(before, key)],
        previous != state,
        previous in [:live, :frozen],
        do: %{frame: id, state: Atom.to_string(state)}
  end

  @doc "The refusal class an open, a resume, a mint or a refused call is shown as."
  @spec refusal(term()) :: refusal()
  def refusal(reason) when reason in [:unavailable, :not_owner, :identity_stale],
    do: :unavailable

  def refusal({:unavailable, _what}), do: :unavailable
  def refusal({:undeclared_capability, _names}), do: :undeclared
  def refusal({:invalid_tincture, _sentence}), do: :undeclared
  def refusal({:canvas, _wanted}), do: :undeclared
  def refusal(:unregistered), do: :unregistered
  def refusal(_standing), do: :refused

  # ============================================================================
  # Effects: opening
  # ============================================================================

  @doc """
  Show `card` as the active `full` launch, opening it first when none is
  held, and settle visibility. One held at another release than the card's
  version now has is let go and opened anew, as a visit is (`visit/4`).
  """
  @spec launch(Context.t(), t(), card()) :: t()
  def launch(%Context{} = ctx, %__MODULE__{} = t, card) do
    key = {:full, card.id}
    t = if get(t, key), do: let_go_stale(ctx, t, key, version_digest(ctx, card)), else: t
    t = open(t, ctx, key, card, :full, 0, false)
    settle(ctx, activate(t, key))
  end

  # The launch held under `key` let go when it was opened at a release other
  # than `digest`; a release that could not be read leaves it as it is.
  defp let_go_stale(ctx, t, key, {:ok, digest}) do
    case get(t, key) do
      %{digest: held} when is_binary(held) and held != digest -> drop(ctx, vacate(t, key), key)
      _current_or_none -> t
    end
  end

  defp let_go_stale(_ctx, t, _key, {:error, _unread}), do: t

  @doc """
  Show the visit of the tincture share `share_id` as the active `full`
  launch, opening it first when none is held, and settle visibility.
  `visit` is what `Sanctum.TinctureAccess.get_shared(ctx, share_id,
  :active)` answered: the owner's active release, whose digest the
  frame's credential pins and whose files its asset credential reads
  through the share. A visit's frame is held under `{:full, share_id}`,
  so it is apart from the person's own launch of a tincture of the same
  name, and names the share (`share`). A visit refused at its opening,
  the share withdrawn since its read among the causes, holds no frame and
  changes nothing shown: `t` is answered as it was, and the caller tells
  the person the refusal. A visit held frozen is resumed before it is
  shown, so one refused at its resume is alike: its credential is
  revoked, its frame forgotten, and the window shown stays as it was. A
  visit held at another release than the owner's active one is let go and
  opened anew: its calls would be refused, and what was typed into it and
  never saved goes with it.
  """
  @spec visit(Context.t(), t(), String.t(), %{
          required(:tincture) => map(),
          optional(atom()) => term()
        }) ::
          t()
  def visit(%Context{} = ctx, %__MODULE__{} = t, share_id, %{tincture: tincture} = visit)
      when is_binary(share_id) do
    key = {:full, share_id}

    t = let_go_stale(ctx, t, key, {:ok, tincture.release_digest})

    case get(t, key) do
      %{state: :frozen} ->
        case resume(ctx, t, key) do
          {:ok, t} -> settle(ctx, activate(t, key))
          {:error, _refused} -> forget(t, key)
        end

      %{} ->
        settle(ctx, activate(t, key))

      nil ->
        case open_frame(ctx, key, visit_card(share_id, tincture), :full, 0, false, share_id) do
          %{state: :live} = frame ->
            t =
              t
              |> hold(%{frame | share: share_id, owner: owner_id(visit)})
              |> remember_mint(frame)

            settle(ctx, activate(t, key))

          _refused ->
            t
        end
    end
  end

  # The person whose tincture a visit opens, by their id, which the
  # shell names them by when visits alike end together.
  defp owner_id(%{owner: %Context{user_id: user_id}}) when is_binary(user_id), do: user_id
  defp owner_id(_visit), do: nil

  # The card a visit opens: the owner's release as the share's read
  # answered it, its digest the one its frame pins.
  defp visit_card(share_id, tincture) do
    %{
      id: share_id,
      publisher: tincture.publisher,
      name: tincture.name,
      version: tincture.version,
      manifest: tincture.manifest,
      entry:
        case Compendium.tincture_entry(tincture.manifest) do
          {:ok, entry} -> entry
          _no_entry -> nil
        end,
      version_digest: tincture.release_digest
    }
  end

  @doc """
  Open the live frame of `thread`'s canvas for `card`, the version the
  shell chose of the canvas it decided for that thread, under
  `{:canvas, subject}`, unless one is held under it, and settle
  visibility. Its credential is minted with the subject, and its
  handshake carries the thread.

  A shared thread (`kind` `shared`, its `sth_…` id) draws its page, the
  card `page_card/1` makes of it, for every member whatever they
  installed: its release digest is the page's, never read from the
  viewer's registry, and its asset credential names the thread, so its
  files are read from the thread's copy.
  """
  @spec open_thread(Context.t(), t(), thread(), card()) :: t()
  def open_thread(%Context{} = ctx, %__MODULE__{} = t, %{kind: kind, id: id, title: title}, card)
      when (kind == "daily" and id == "daily") or
             (kind == "workspace" and is_binary(id) and id not in ["", "daily"]) or
             (kind == "shared" and is_binary(id)) do
    key = {:canvas, id}

    if Map.has_key?(t.frames, key) do
      t
    else
      mint = &TinctureAuth.mint_frame_credential(&1, &2, &3, &4, id)
      shared = if kind == "shared", do: id

      frame = %{
        canvas_frame(ctx, key, card, "live", mint, shared)
        | thread: %{"kind" => kind, "id" => id, "title" => title}
      }

      settle(ctx, t |> hold(frame) |> remember_mint(frame))
    end
  end

  @doc """
  Open the hidden, inert validation frame of thread `subject`'s canvas
  for `card`, the candidate version, under the credential `mint` makes,
  unless one is held under its key. It is never visible, and visibility
  never freezes or thaws it.
  """
  @spec open_validation(Context.t(), t(), String.t(), card(), mint()) :: t()
  def open_validation(%Context{} = ctx, %__MODULE__{} = t, subject, card, mint)
      when is_function(mint, 4) do
    key = {:validation, subject}

    if Map.has_key?(t.frames, key) do
      t
    else
      frame = canvas_frame(ctx, key, card, "validation", mint)
      t |> hold(frame) |> remember_mint(frame) |> visibility()
    end
  end

  @doc """
  Hold thread `subject`'s canvas frame for `card` refused as `refusal`: it
  holds no credential and renders the refusal. A frame held under its key
  is left as it is.
  """
  @spec refuse_canvas(t(), String.t(), card(), refusal()) :: t()
  def refuse_canvas(%__MODULE__{} = t, subject, card, refusal) do
    key = {:canvas, subject}

    if Map.has_key?(t.frames, key) do
      t
    else
      frame = %{base_frame(key, new_frame_id(), card, :canvas) | refusal: refusal}
      t |> hold(frame) |> visibility()
    end
  end

  # ============================================================================
  # Effects: the screen
  # ============================================================================

  @doc """
  Discard the frame under `key`: its credential is revoked and the frame
  forgotten, then visibility is settled (the next `full` frame, if any,
  is shown).
  """
  @spec discard(Context.t(), t(), key()) :: t()
  def discard(%Context{} = ctx, %__MODULE__{} = t, key) do
    settle(ctx, drop(ctx, t, key))
  end

  @doc """
  Show the canvas of the thread `subject` (`daily` or a workspace
  thread's id) in `posture`: it becomes the visible canvas, the apps its
  `arrangement` (`Prima.Layout.thread_arrangement/0`) places in that
  posture are held under the subject, and every other thread's canvas
  and its apps are hidden — frozen, apps that declare `background`
  excepted. The canvas frame itself is opened by `open_thread/4`.

  Of the subject's apps (`placements/3`), one the arrangement no longer
  places, or places for another tincture, is discarded; one it places is
  stood at its placement, stack and minimised as the arrangement says,
  keeping its frame. One not minimised whose version is no longer listed at
  the release it was opened at is opened anew, since its address serves its
  files no more; a version added beside it leaves it as it is until it is
  launched or brought up again. One it places anew is opened, unless it is
  minimised, which opens only when it is restored. Visibility is
  settled. Showing a subject twice for one arrangement changes nothing
  the second time.
  """
  @spec show_thread(
          Context.t(),
          t(),
          String.t(),
          Prima.Layout.thread_arrangement(),
          [card()],
          Prima.Layout.posture_name()
        ) :: t()
  def show_thread(%Context{} = ctx, %__MODULE__{} = t, subject, arrangement, cards, posture)
      when is_binary(subject) and posture in ["desk", "hand"] do
    apps =
      case arrangement do
        %{postures: %{^posture => %{apps: apps}}} -> apps
        %{postures: %{}} -> []
      end

    t = %{t | canvas: subject, posture: posture}
    settle(ctx, arrange_canvas(ctx, t, %{id: subject, apps: apps}, cards))
  end

  @doc """
  Discard every frame of the thread `subject`: its canvas, a validation
  trial of it and its apps, each credential revoked, then settle
  visibility. Another thread's frames are left as they are.
  """
  @spec discard_thread(Context.t(), t(), String.t()) :: t()
  def discard_thread(%Context{} = ctx, %__MODULE__{} = t, subject) when is_binary(subject) do
    t
    |> list()
    |> Enum.filter(&(canvas_of(&1.key) == subject))
    |> Enum.reduce(t, &drop(ctx, &2, &1.key))
    |> then(&settle(ctx, &1))
  end

  defp arrange_canvas(ctx, t, canvas, cards) do
    placed = placements(canvas, cards, t.posture)
    wanted = Map.new(placed, fn {key, _placement, _stack, _minimised, card} -> {key, card.id} end)

    stale =
      for %{key: {:app, id, _} = key, tincture_id: tincture_id} <- list(t),
          id == canvas.id,
          Map.get(wanted, key) != tincture_id,
          do: key

    t = Enum.reduce(stale, t, &drop(ctx, &2, &1))

    Enum.reduce(placed, t, fn {key, placement, stack, minimised, card}, t ->
      t = if minimised, do: t, else: let_go_moved(ctx, t, key, card)

      cond do
        get(t, key) -> stand(t, key, placement, stack, minimised)
        minimised -> t
        true -> open(t, ctx, key, card, placement, stack, minimised)
      end
    end)
  end

  # The app held under `key` let go to be opened anew. One brought up again
  # goes when its card's release moved meanwhile, as a launch does
  # (`launch/3`). One that stood open goes only when its address serves its
  # files no more: its own version is gone, or made again as another release.
  defp let_go_moved(ctx, t, key, card) do
    case get(t, key) do
      nil ->
        t

      %{minimised: true} ->
        let_go_stale(ctx, t, key, version_digest(ctx, card))

      %{reference: opened} ->
        case version_digest(ctx, opened) do
          {:error, :unregistered} -> drop(ctx, vacate(t, key), key)
          standing -> let_go_stale(ctx, t, key, standing)
        end
    end
  end

  # The held app under `key` stood where its arrangement places it: its frame,
  # id and credential kept.
  defp stand(t, key, placement, stack, minimised),
    do: transition(t, key, &%{&1 | placement: placement, stack: stack, minimised: minimised})

  @doc """
  Discard every frame whose tincture `cards`, the person's own, no longer
  lists, and settle visibility. A visit's frame is the share's, never the
  person's registry's: what ends it is the share's end.
  """
  @spec prune(Context.t(), t(), [card()]) :: t()
  def prune(%Context{} = ctx, %__MODULE__{} = t, cards) do
    listed = MapSet.new(cards, & &1.id)

    t
    |> list()
    |> Enum.reject(&(&1.share != nil or MapSet.member?(listed, &1.tincture_id)))
    |> Enum.reduce(t, &drop(ctx, &2, &1.key))
    |> then(&settle(ctx, &1))
  end

  @doc """
  Bring every frame's credential in line with its visibility
  (`visibility/1`, `plan/1`): a frame to freeze is suspended, and
  discarded when the suspension cannot be recorded; a frame to thaw is
  resumed, and when that fails its credential is revoked and it shows
  its refusal. A visit whose credential either finds revoked ends
  (`end_visit/3`), and what it covered is settled in its place.
  """
  @spec settle(Context.t(), t()) :: t()
  def settle(%Context{} = ctx, %__MODULE__{} = t) do
    t = visibility(t)

    settled =
      Enum.reduce(plan(t), t, fn
        {:freeze, key}, t ->
          frame = get(t, key)

          case TinctureAuth.suspend_frame(ctx, frame.credential_id) do
            {:ok, _row} -> freeze(t, key)
            {:error, :revoked} when is_binary(frame.share) -> ended(t, key)
            {:error, _reason} -> drop(ctx, t, key)
          end

        {:thaw, key}, t ->
          {_resumed, t} = resume(ctx, t, key)
          t
      end)

    if length(settled.ended) > length(t.ended), do: settle(ctx, settled), else: settled
  end

  @doc """
  End the visit under `key`, whose credential was found revoked: the
  frame is forgotten, its credential left as the revocation left it, and
  the visit is kept for `take_ended/1`, by which the view tells the person
  once. Visibility then settles: the visit in front gives way to the
  canvas, never to another window held, which may be the person's own
  tincture of the same name. A frame no longer held, or one that is no
  visit, changes nothing.
  """
  @spec end_visit(Context.t(), t(), key()) :: t()
  def end_visit(%Context{} = ctx, %__MODULE__{} = t, key) do
    case get(t, key) do
      %{share: share} when is_binary(share) -> settle(ctx, ended(t, key))
      _none -> t
    end
  end

  defp ended(t, key), do: %{(t |> vacate(key) |> forget(key)) | ended: [key | t.ended]}

  # The launch under `key` no longer in front, and none in its place.
  defp vacate(%{active: key} = t, key), do: %{t | active: nil}
  defp vacate(t, _key), do: t

  # The frozen frame under `key` resumed: live with its bearer rotated, or,
  # refused, its credential revoked and the frame showing the refusal; a
  # visit whose credential was revoked ends (`end_visit/3`).
  defp resume(ctx, t, key) do
    frame = get(t, key)

    case TinctureAuth.resume_frame(ctx, frame.credential_id) do
      {:ok, minted} ->
        {:ok, t |> thaw(key) |> rotated(key, minted)}

      {:error, :revoked} when is_binary(frame.share) ->
        {:error, ended(t, key)}

      {:error, reason} ->
        revoke(ctx, frame.credential_id)
        {:error, refuse(t, key, refusal(reason))}
    end
  end

  @doc """
  Renew the live frame `frame_id` whose credential's deadline is
  `deadline` (`Sanctum.TinctureAuth.renew_frame/2`): its bearer is rotated
  and its deadline moves. A frame not held, not live, a validation's, or
  held at another deadline is `:stale` and nothing is done. Otherwise the refusal decides:

  | refusal | renewal |
  |---|---|
  | `:unavailable`, `:not_owner`, `:identity_stale` | `:retry` |
  | `:suspended` | `:stale` |
  | `:expired` | `:expired`, left to expire |
  | `:revoked`, for a visit | `:refused`: the visit ends (`end_visit/3`) |
  | any standing or identity refusal | `:refused`: revoked, showing it |
  """
  @spec renew(Context.t(), t(), String.t(), DateTime.t()) :: {renewal(), t()}
  def renew(%Context{} = ctx, %__MODULE__{} = t, frame_id, %DateTime{} = deadline)
      when is_binary(frame_id) do
    case find(t, frame_id) do
      %{key: key, deadline: held} = frame ->
        if renewable?(frame) and DateTime.compare(held, deadline) == :eq,
          do: renewed(ctx, t, key, frame),
          else: {:stale, t}

      nil ->
        {:stale, t}
    end
  end

  # The classes of a renewal's refusal: a member or a store that cannot
  # answer now may answer later, a suspended row is a timer the freeze
  # outran, an expired row is let go, and every standing or identity
  # refusal (`:not_standing`, `:not_member`, `:ip_not_allowed`,
  # `:expired_credential`, `:revoked`, `:not_found`, ...) ends the frame.
  defp renewed(ctx, t, key, frame) do
    case TinctureAuth.renew_frame(ctx, frame.credential_id) do
      {:ok, minted} ->
        {:renewed, rotated(t, key, minted)}

      {:error, reason} when reason in [:unavailable, :not_owner, :identity_stale] ->
        {:retry, t}

      {:error, :suspended} ->
        {:stale, t}

      {:error, :expired} ->
        {:expired, t}

      {:error, :revoked} when is_binary(frame.share) ->
        {:refused, end_visit(ctx, t, key)}

      {:error, reason} ->
        revoke(ctx, frame.credential_id)
        {:refused, refuse(t, key, refusal(reason))}
    end
  end

  # A rotated bearer replaces the frame's own until its handshake hands it
  # over, and is queued for the view after.
  defp rotated(t, key, %{credential: bearer, deadline: deadline}) do
    case get(t, key) do
      nil ->
        t

      %{bearer: held, id: id} = frame ->
        cond do
          is_nil(held) ->
            t
            |> put_frame(key, %{frame | deadline: deadline})
            |> Map.update!(:replacements, &(&1 ++ [%{frame: id, credential: bearer}]))

          true ->
            put_frame(t, key, %{frame | bearer: bearer, deadline: deadline})
        end
    end
  end

  @doc """
  Revoke the credential `id` this value minted, whether or not a frame
  still holds it; revoking is idempotent, so one revoked already answers
  as it is. The answer remembers it only when its revocation could not be
  recorded.
  """
  @spec revoke(Context.t(), t(), String.t() | nil) :: t()
  def revoke(%Context{} = ctx, %__MODULE__{} = t, id) do
    case revoke(ctx, id) do
      :ok -> %{t | minted: List.delete(t.minted, id)}
      :error -> t
    end
  end

  @doc """
  Revoke every credential this value minted, revoked ones included, since
  revoking is idempotent. The answer remembers only those whose
  revocation could not be recorded.
  """
  @spec revoke_all(Context.t(), t()) :: t()
  def revoke_all(%Context{} = ctx, %__MODULE__{minted: minted} = t) do
    %{t | minted: Enum.reject(minted, &(revoke(ctx, &1) == :ok))}
  end

  @doc """
  The shell's decision on a `show` from `frame`, a live frame this value
  attributed a message to, for `file_id`, a file item's id, `<post
  id>/<stored name>`: `{:picture, file}` for a picture of a type the chat
  shows in place, which opens in the shell's large view, `{:download,
  file}` for any other file. The frame's binding is read from its
  credential's row under the person's context
  (`Sanctum.TinctureAuth.frame_binding/2`), and the file must be one of a
  post naming a card that thread reaches: a workspace thread's own card,
  or for the daily thread a card of any daily thread of the athanor
  (`Arca.Cards`). Refused `:unbound` from a frame bound to no thread,
  `:not_found` for a file of no such post or of a card of another thread,
  and as the binding refuses a credential that no longer stands.
  """
  @spec show_file(Context.t(), frame(), String.t()) :: {:ok, showing()} | {:error, term()}
  def show_file(%Context{} = ctx, %{credential_id: credential_id}, file_id)
      when is_binary(credential_id) and is_binary(file_id) do
    actor = Context.actor(ctx)

    with {:ok, %{thread: thread}} <- TinctureAuth.frame_binding(ctx, credential_id),
         :ok <- if(is_nil(thread), do: {:error, :unbound}, else: :ok),
         [post_id, stored_name] <- String.split(file_id, "/", parts: 2),
         {:ok, %{card_id: card_id} = post} when is_binary(card_id) <-
           Arca.ThreadStorage.get_message(actor, post_id),
         {:ok, file} <- card_file(post, stored_name),
         {:ok, card} <- Arca.ThreadStorage.get_message(actor, card_id),
         {:ok, card_thread} <- Arca.ThreadStorage.get(actor, card.thread_id),
         true <- reaches?(thread, card_thread) do
      {:ok, {if(picture?(file.media_type), do: :picture, else: :download), file}}
    else
      {:error, reason} when reason != :not_found -> {:error, reason}
      _no_such_file -> {:error, :not_found}
    end
  end

  @doc """
  Whether `media_type` is a picture the chat shows in place and a
  thread's canvas opens in the shell's large view: a type the attachment
  address serves as itself (`PrismWeb.AttachmentController`). An SVG is
  never one, since it runs script.
  """
  @spec picture?(term()) :: boolean()
  def picture?(media_type), do: media_type in @picture_types

  # A file on a card, as `Arca.Cards` reads one: a post naming the card,
  # one of whose files is stored under `stored_name`.
  defp card_file(%{addressee: nil, card_rev: nil} = post, stored_name) do
    case Enum.find(Aqua.attachment_refs(post), &match?(%{"stored_name" => ^stored_name}, &1)) do
      nil ->
        {:error, :not_found}

      ref ->
        {:ok,
         %{
           post: post.id,
           stored_name: stored_name,
           name: ref["filename"],
           media_type: ref["media_type"],
           size: ref["size"],
           at: post.inserted_at
         }}
    end
  end

  defp card_file(_request_or_card_row, _stored_name), do: {:error, :not_found}

  defp reaches?("daily", %{kind: kind}), do: kind == "daily"
  defp reaches?(thread_id, %{kind: "workspace", id: id}), do: id == thread_id
  defp reaches?(_thread, _card_thread), do: false

  @doc """
  The release digest of the exact version a card, or a frame's `reference`,
  names: what the frame and asset credentials bind as the version's digest.
  """
  @spec version_digest(Context.t(), %{
          required(:publisher) => String.t(),
          required(:name) => String.t(),
          required(:version) => String.t(),
          optional(atom()) => term()
        }) :: {:ok, String.t()} | {:error, :unregistered | :unavailable}
  def version_digest(%Context{} = ctx, version) do
    case Compendium.inspect_entry(ctx, version_ref(version)) do
      {:ok, %{"release_digest" => "sha256:" <> _ = digest}} -> {:ok, digest}
      {:ok, _unreleased} -> {:error, :unregistered}
      {:error, {:not_found, _}} -> {:error, :unregistered}
      {:error, _unreadable} -> {:error, :unavailable}
    end
  end

  @doc """
  The card a shared thread's page is drawn from (`open_thread/4`): the
  page's version, its copy's manifest and entry, and its release digest
  (`Aqua.ThreadList.canvas/2` answers it for a shared thread). `:error`
  for a page whose declaration names no entry.
  """
  @spec page_card(%{
          required(:reference) => %{publisher: String.t(), name: String.t(), version: String.t()},
          required(:version_digest) => String.t(),
          required(:manifest) => map(),
          optional(atom()) => term()
        }) :: {:ok, card()} | :error
  def page_card(%{
        reference: %{publisher: publisher, name: name, version: version},
        version_digest: digest,
        manifest: manifest
      }) do
    case Compendium.tincture_entry(manifest) do
      {:ok, entry} ->
        {:ok,
         %{
           id: Prima.EntryRef.build("t", publisher, name),
           publisher: publisher,
           name: name,
           version: version,
           manifest: manifest,
           entry: entry,
           version_digest: digest
         }}

      _no_entry ->
        :error
    end
  end

  @doc """
  The path of `segments` inside a version, a card's or a frame's
  `reference`, under an asset credential.
  """
  @spec asset_path(
          String.t(),
          %{
            required(:publisher) => String.t(),
            required(:name) => String.t(),
            required(:version) => String.t(),
            optional(atom()) => term()
          },
          [String.t()]
        ) :: String.t()
  def asset_path(credential, card, segments) do
    Prima.TinctureUrl.asset_path(credential, [card.publisher, card.name, card.version | segments])
  end

  # ============================================================================
  # Internals
  # ============================================================================

  defp find(%__MODULE__{frames: frames}, frame_id) do
    Enum.find_value(frames, fn
      {_key, %{id: ^frame_id} = frame} -> frame
      _other -> nil
    end)
  end

  defp hold(t, %{key: key} = frame) do
    order = if Map.has_key?(t.frames, key), do: t.order, else: t.order ++ [key]
    %{t | frames: Map.put(t.frames, key, frame), order: order}
  end

  defp put_frame(t, key, frame), do: %{t | frames: Map.put(t.frames, key, frame)}

  defp transition(%__MODULE__{} = t, key, fun) do
    case get(t, key) do
      nil -> t
      frame -> put_frame(t, key, fun.(frame))
    end
  end

  # Open a frame of `card` under `key` at `placement`, unless one is held
  # under it. Visibility is not settled here.
  defp open(%__MODULE__{} = t, ctx, key, card, placement, stack, minimised) do
    if Map.has_key?(t.frames, key) do
      t
    else
      frame = open_frame(ctx, key, card, placement, stack, minimised, nil)
      t |> hold(frame) |> remember_mint(frame)
    end
  end

  # Revoke and forget, without settling: a caller that drops several
  # settles once.
  defp drop(ctx, t, key) do
    case get(t, key) do
      nil ->
        t

      frame ->
        revoke(ctx, frame.credential_id)
        forget(t, key)
    end
  end

  defp remember_mint(t, %{credential_id: id}) when is_binary(id),
    do: %{t | minted: [id | t.minted]}

  defp remember_mint(t, _refused), do: t

  defp revoke(_ctx, nil), do: :ok

  defp revoke(ctx, id) when is_binary(id) do
    case TinctureAuth.revoke_frame(ctx, id) do
      {:ok, _row} ->
        :ok

      {:error, reason} ->
        Logger.warning("[Prism.Frames] frame credential #{id} not revoked: #{inspect(reason)}")
        :error
    end
  end

  # A frame the shell opened, or could not open, is a row of the person's
  # Activities (`Sanctum.Decisions`), under the context it was opened
  # with: `tincture.open` for a tincture, `tincture.canvas` for a canvas,
  # admitted and ended, or refused with its refusal. Its call row names
  # the tincture and the frame, nothing of what it shows.
  defp recorded(%{} = frame, ctx, action), do: recorded({frame, nil}, ctx, action)

  defp recorded({frame, reason}, ctx, action) do
    call_id = Prima.UUID7.generate_id("call")
    fields = [call_id: call_id, plane: :external, tool: "tincture", action: action]
    %{publisher: publisher, name: name, version: version} = frame.reference

    input = %{
      "tincture" => Prima.EntryRef.build("t", publisher, name, version),
      "frame" => frame.id
    }

    case frame do
      %{state: :live} ->
        decision =
          Prima.Decision.new(
            call_id: call_id,
            request_id: ctx.request_id,
            user_id: ctx.user_id,
            athanor_id: ctx.athanor_id,
            plane: :external,
            tool: "tincture",
            action: action,
            admission: :admitted,
            inserted_at: DateTime.utc_now()
          )

        :ok = Sanctum.Decisions.open(ctx, decision, %{input: input})
        :ok = Sanctum.Decisions.close(ctx, call_id, %{result: {:ok, nil}, duration_ms: 0})

      %{} ->
        :ok =
          Sanctum.Decisions.open(ctx, Sanctum.Decisions.refused(ctx, reason, fields), %{
            input: input
          })
    end

    frame
  end

  defp base_frame(key, frame_id, card, placement, stack \\ 0, minimised \\ false) do
    %{
      key: key,
      id: frame_id,
      tincture_id: card.id,
      reference: %{publisher: card.publisher, name: card.name, version: card.version},
      src: nil,
      sandbox: nil,
      allow: nil,
      state: :refused,
      refusal: nil,
      credential_id: nil,
      bearer: nil,
      deadline: nil,
      placement: placement,
      stack: stack,
      minimised: minimised,
      visible: false,
      background: false,
      actions: [],
      canvas: nil,
      desktop: nil,
      chrome: nil,
      asset: nil,
      subject: nil,
      thread: nil,
      share: nil,
      owner: nil,
      digest: nil
    }
  end

  # One open of a frame that is not a canvas's: the declaration, the
  # attributes it derives, the page's address and the frame's credential.
  # A visit's (`share`, its share's id) takes the digest its card carries,
  # the owner's release, and names the share on both credentials.
  defp open_frame(ctx, key, card, placement, stack, minimised, share) do
    frame_id = new_frame_id()
    base = base_frame(key, frame_id, card, placement, stack, minimised)

    ctx
    |> build_frame(base, card, share)
    |> recorded(ctx, "open")
  end

  defp build_frame(ctx, %{id: frame_id, key: key} = base, card, share) do
    with {:ok, declaration} <- Compendium.tincture_declaration(card.manifest),
         :ok <- opened_as_declared(declaration, key),
         {:ok, attributes} <- frame_attributes(declaration, declaration.frame.capabilities),
         {:ok, digest} <- frame_digest(ctx, card, share),
         {:ok, src} <- frame_src(ctx, card, digest, share),
         {:ok, minted} <-
           mint_frame(ctx, base.reference, digest, frame_id, share) do
      %{
        base
        | src: src,
          sandbox: attributes.sandbox,
          allow: attributes.allow,
          background: declaration.frame.background,
          actions: declaration.actions,
          credential_id: minted.id,
          bearer: minted.credential,
          deadline: minted.deadline,
          digest: digest,
          state: :live,
          visible: true
      }
    else
      {:error, reason} -> {%{base | refusal: refusal(reason)}, reason}
    end
  end

  # The one builder of a canvas frame, live or validation: its
  # page under an asset credential for the version, the canvas's sandbox
  # and no `allow`, and its handshake block from the version's stored
  # declaration. Only `mint` differs between the two.
  defp canvas_frame(ctx, key, card, mode, mint, shared \\ nil)

  defp canvas_frame(ctx, key, card, "live", mint, shared),
    do: ctx |> build_canvas_frame(key, card, "live", mint, shared) |> recorded(ctx, "canvas")

  defp canvas_frame(ctx, key, card, mode, mint, shared) do
    case build_canvas_frame(ctx, key, card, mode, mint, shared) do
      {frame, _reason} -> frame
      frame -> frame
    end
  end

  defp build_canvas_frame(ctx, {kind, _id} = key, card, mode, mint, shared) do
    frame_id = new_frame_id()
    base = base_frame(key, frame_id, card, kind)

    with {:ok, declaration} <- Compendium.tincture_declaration(card.manifest),
         :ok <- opened_as_declared(declaration, key),
         {:ok, digest} <- frame_digest(ctx, card, shared),
         {:ok, %{credential: asset}} <- TinctureAuth.mint_asset_credential(ctx, digest, shared),
         {:ok, minted} <- mint.(ctx, base.reference, digest, frame_id) do
      %{
        base
        | src: Prima.TinctureWire.page_path(asset, frame_id),
          sandbox: Enum.join(Compendium.tincture_canvas_sandbox_tokens(), " "),
          credential_id: minted.id,
          bearer: minted.credential,
          deadline: minted.deadline,
          state: :live,
          visible: kind == :canvas,
          canvas: %{
            "mode" => mode,
            "data_path" => Prima.TinctureWire.data_path(frame_id),
            "streams" => handed_streams(declaration.streams, shared)
          },
          desktop: declaration.desktop,
          chrome: Map.get(card, :chrome),
          asset: asset
      }
    else
      {:error, reason} -> {%{base | refusal: refusal(reason)}, reason}
    end
  end

  # The declared streams a canvas is told it may open: a shared thread's
  # canvas, those it is admitted there, so its page opens none it is refused.
  defp handed_streams(declared, shared) do
    for %{name: name, subject: subject} <- declared,
        is_nil(shared) or Sanctum.Streams.shared_thread_reads?(name),
        do: %{"name" => name, "subject" => subject}
  end

  # A frame's credential: a visit's names its share.
  defp mint_frame(ctx, reference, digest, frame_id, nil),
    do: TinctureAuth.mint_frame_credential(ctx, reference, digest, frame_id)

  defp mint_frame(ctx, reference, digest, frame_id, share),
    do: TinctureAuth.mint_frame_credential(ctx, reference, digest, frame_id, share)

  # A shared thread's page and a visit's release carry their own digest;
  # every other version's is read from the viewer's registry.
  defp frame_digest(_ctx, %{version_digest: digest}, shared) when is_binary(shared),
    do: {:ok, digest}

  defp frame_digest(_ctx, _card, shared) when is_binary(shared), do: {:error, :unregistered}
  defp frame_digest(ctx, card, nil), do: version_digest(ctx, card)

  # A canvas frame opens only a canvas, and nothing else opens one.
  defp opened_as_declared(declaration, key) do
    canvas_frame? = match?({kind, _id} when kind in [:canvas, :validation], key)

    case {Prima.Manifest.Tincture.canvas?(declaration), canvas_frame?} do
      {same, same} -> :ok
      {_canvas?, wanted} -> {:error, {:canvas, wanted}}
    end
  end

  # A tincture's page, under an asset credential in its path, which opens
  # nothing but the version's files: a visit's names its share.
  defp frame_src(ctx, card, digest, share) do
    with {:ok, %{credential: credential}} <-
           TinctureAuth.mint_asset_credential(ctx, digest, share) do
      {:ok, asset_path(credential, card, String.split(card.entry, "/"))}
    end
  end

  defp new_frame_id,
    do: "frm_" <> Base.url_encode64(:crypto.strong_rand_bytes(15), padding: false)
end
