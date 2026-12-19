# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Streams do
  @moduledoc """
  The gate's one entry for streams: an open is a declared stream intent,
  admitted once, recorded once, and answered with a bounded grant
  (`Prima.StreamGrant`).

  The stream is looked up in the table the providers declared
  (`Sanctum.Catalog.lookup_stream/1`); an undeclared name is refused as
  an undeclared operation is, `not_found`. The caller is judged as an
  action with the default declaration is (`Sanctum.Catalog.authorize_stream/2`):
  not a guest plane, a member that holds its control plane, a signed-in
  caller, an athanor to scope the grant to, a subject the stream's
  anchored grammar admits, and a credential that has not ended. A
  holder-bound stream (`bind: :holder`) takes the holder's own user id as
  its subject: supplied when the open names none, and any other refused as
  a subject the stream does not take. A thread-bound stream (`bind:
  :thread`) takes the thread of the caller's frame opening as its subject
  (`Sanctum.Context`'s `frame_thread`), supplied and held alike; a caller
  whose frame is bound to no thread, or that came from no frame, is
  refused it. A frame-bound stream (`bind: :frame`) takes the scope of the
  caller's frame (`scope/1`): supplied, and any subject the open names
  refused. A filtering stream (`filter`), whose
  subject narrows one topic's payloads in the delivery a frame's data
  route runs, opens for a frame's context alone: any other caller is
  refused `forbidden` (`canvas_stream`).

  A stream that declares a shape is what a canvas reads. A frame opens one
  only when its release reads as a canvas: once every check above has
  admitted the caller, the gate asks what the release the frame runs is
  under today's frame rules, through the entry-facts port
  (`Sanctum.Consent.Entries.frame_kind/1`), since the gate names no
  domain; the Compendium reads that release from the frame's binding, a
  shared thread's copy or the registry, and the gate never knows which.
  A desktop admits, and an app admits a frame-bound stream (`frame.state`
  and `frame.told`) alone; any other stream for an app, a declaration
  today's rules refuse, a release that moved and a read that fails each
  refuse `forbidden` (`canvas_stream`). A context without a frame is no
  frame's read: a session, an MCP key and a paired device open such a
  stream on the checks above alone.

  Every open is one decision (`Sanctum.Decisions`) named
  `stream:<name>`, whose call row names the door the opener came in by
  (`Prima.Via`), appended under the log's own budget like an operation's. An admitted
  open's work is the grant it answers, so the decision closes as
  succeeded once the grant exists. What the stream then carries is
  delivery under that grant, not an operation: the events it delivers
  record no decision.

  A frame bound to a shared thread (a group or a pair, owned by no
  athanor) is admitted that thread's cards, state and tells alone
  (`cards.changes`, `frame.state`, `frame.told`), each on the instance row
  of its thread rather than the row the stream declares, which is a
  tenant's: the grant's row is picked from the frame's credential row,
  never from anything the frame sends.

  A frame bound to no thread, an app's or a full window's, keeps its
  state and tells at its tincture's scope (`scope/1`), whose `frame.state`
  and `frame.told` ride the tincture's instance rows, so the owner's
  window and every visitor of a share of it hear one row; its other
  streams ride the rows they declare. A visit's frame, whose credential
  row names a share, is admitted those two alone: anything else it
  opened would be the visitor's own.

  The grant names the stream's `Cyfr.Bus` roster key and its subject,
  never a concrete topic: the gate never names the bus. The delivery owner
  above it resolves the topic (`Cyfr.Bus.granted_topic/2`), subscribes,
  and keeps enforcing the grant: it closes the stream at the grant's
  deadline, on overflow, and when a revalidation on a standing change
  refuses the caller, as one does for a frame's stream once its frame is
  suspended. Nothing here subscribes to anything, and a reconnect is a new
  open.
  """

  alias Sanctum.{Catalog, Decisions, Refusals}
  alias Sanctum.Consent.Entries
  alias Sanctum.Context

  # A shared thread's canvas reads its thread alone: each stream it is
  # admitted, by the row the stream declares, and the instance row of the
  # thread it rides instead (`Cyfr.Bus`'s `granted: true` rows, keyed by
  # the thread). The gate names no bus, so these are the roster's keys.
  @shared_rows %{
    cards: :shared_thread_cards,
    frame_state: :shared_thread_state,
    frame_told: :shared_thread_told
  }

  # A frame of no thread reads its tincture's state and tells on the
  # tincture's instance rows, keyed by the scope, rather than a tenant's,
  # since a visitor of another athanor hears the same scope.
  @tincture_rows %{
    frame_state: :tincture_state,
    frame_told: :tincture_told
  }

  @daily "daily"

  @typedoc """
  A frame's scope, the one place its state and tells are kept and heard:
  the scope, the athanor whose rows hold it (none for a shared thread's)
  and the writer a put names.
  """
  @type scope :: %{
          scope: String.t(),
          athanor_id: String.t() | nil,
          writer: {:frame, String.t()}
        }

  @doc """
  Admit the open of stream `name` with `subject` (nil for a stream that
  takes none) for `ctx`: `{:ok, grant}` whose deadline is the lesser of
  the stream's declared bound from now and the caller's credential
  deadline, or `{:error, %Prima.Refusal{stage: :admission}}`. Either way
  exactly one decision is recorded.
  """
  @spec open(Context.t(), String.t(), String.t() | nil) ::
          {:ok, Prima.StreamGrant.t()} | {:error, Prima.Refusal.t()}
  def open(%Context{} = ctx, name, subject) when is_binary(name) do
    # The open's identity, minted before its first check: one decision
    # per open, so two opens under one request never share a call id.
    ctx = %{
      ctx
      | request_id: ctx.request_id || Prima.UUID7.request_id(),
        call_id: Decisions.call_id!(nil)
    }

    tool = "stream:" <> name
    now = DateTime.utc_now()
    projection = %{input: %{"stream" => name, "subject" => logged_subject(name, subject)}}

    case admit(ctx, name, tool, subject, now) do
      {:ok, grant} ->
        record(ctx, tool, now, :admitted, nil, projection)

        Decisions.close(ctx, ctx.call_id, %{
          result: {:ok, %{"grant_id" => grant.grant_id}},
          duration_ms: 0
        })

        {:ok, grant}

      {:error, reason} ->
        refusal = Refusals.admission(reason)
        record(ctx, tool, now, :refused, refusal, projection)
        {:error, refusal}
    end
  end

  # The subject as the row holds it: as sent when the stream takes it, and
  # its length alone when nothing declares it (`Prima.Arg.undeclared/1`),
  # that of an unknown stream or one the stream's grammar does not admit.
  defp logged_subject(_name, nil), do: nil

  defp logged_subject(name, subject) do
    with {:ok, {_provider, stream}} <- Catalog.lookup_stream(name),
         :ok <- subject(stream, subject) do
      subject
    else
      _undeclared -> Prima.Arg.undeclared(subject)
    end
  end

  # The checks, in order: the plane and the member's slot before anything
  # is read, the declaration, a filtering stream's frame, the caller, the
  # tenant the grant is scoped to, the holder or the frame's thread a bound
  # stream binds its subject to, the subject, the credential's remaining life, and last
  # a shaped stream's canvas: its registry read is made only for a caller
  # every other check admitted.
  defp admit(ctx, name, tool, subject, now) do
    with :ok <- external_plane(ctx, tool),
         :ok <- control_plane(ctx.instance),
         {:ok, {_provider, stream}} <- declared(name),
         :ok <- filtered_for_frame(stream, ctx),
         :ok <- Catalog.authorize_stream(tool, ctx),
         :ok <- tenant(ctx),
         :ok <- bound_reads(stream, ctx),
         {:ok, subject} <- admitted_subject(stream, ctx, subject),
         bound = DateTime.add(now, stream.deadline_bound, :second),
         {:ok, deadline} <- deadline(bound, ctx, now),
         :ok <- shaped_for_canvas(stream, ctx) do
      {:ok,
       %Prima.StreamGrant{
         topic: granted_row(stream, ctx),
         projection: stream.projection,
         subject: subject,
         deadline: deadline,
         bound: bound,
         grant_id: Prima.UUID7.generate_id("sgr")
       }}
    end
  end

  # A guest-planed context reaches nothing outside its chain, and a stream
  # is no in-chain operation.
  defp external_plane(%Context{plane: :guest}, tool), do: {:error, {:guest_plane_call, tool}}
  defp external_plane(%Context{}, _tool), do: :ok

  # A member that lost its slot admits no work, and a grant is work's door.
  defp control_plane(instance) do
    if Arca.ControlPlane.held?(instance), do: :ok, else: {:error, :control_plane_lost}
  end

  defp declared(name) do
    case Catalog.lookup_stream(name) do
      {:ok, entry} -> {:ok, entry}
      :miss -> {:error, {:not_found, "Stream", name}}
    end
  end

  # A filtering stream rides one topic for every subject and is narrowed
  # to its subject only by the delivery a frame's data route runs, so it
  # opens for a frame's context and for no other caller.
  defp filtered_for_frame(%Prima.Provider.Stream{filter: nil}, _ctx), do: :ok
  defp filtered_for_frame(%Prima.Provider.Stream{}, %Context{frame: %{}}), do: :ok

  defp filtered_for_frame(%Prima.Provider.Stream{name: name}, %Context{}) do
    canvas_stream_refusal(
      "The stream #{name} is narrowed to its subject only in a frame's delivery, " <>
        "so it opens for a frame alone (canvas_stream)"
    )
  end

  # A stream that declares a shape is a canvas's read. For a frame, the
  # release it runs is asked what it is under today's frame rules; only a
  # desktop admits. A verdict that cannot be read is never taken for a
  # canvas's: a refused declaration, a release that moved, an outage and
  # any other answer refuse, so a version installed before a rules change
  # opens nothing a canvas's frame alone may. One read per open, made
  # after every other check admitted the caller.
  defp shaped_for_canvas(%Prima.Provider.Stream{shape: nil}, _ctx), do: :ok
  defp shaped_for_canvas(%Prima.Provider.Stream{}, %Context{frame: nil}), do: :ok

  defp shaped_for_canvas(
         %Prima.Provider.Stream{name: name, bind: bind},
         %Context{frame: %{}} = ctx
       ) do
    case Entries.frame_kind(ctx) do
      {:ok, :desktop} ->
        :ok

      {:ok, :app} when bind == :frame ->
        :ok

      _not_a_canvas ->
        canvas_stream_refusal(
          "The stream #{name} declares a shape, and a frame opens it only when " <>
            "the frame's version reads as a canvas (canvas_stream)"
        )
    end
  end

  @doc """
  Whether a canvas bound to a shared thread is admitted the declared stream
  `name`: the thread's cards, state and tells, and no other. The shell names
  such a canvas these streams alone, so it asks for none it is refused.
  """
  @spec shared_thread_reads?(String.t()) :: boolean()
  def shared_thread_reads?(name) when is_binary(name) do
    case Catalog.lookup_stream(name) do
      {:ok, {_provider, stream}} -> Map.has_key?(@shared_rows, stream.topic)
      :miss -> false
    end
  end

  # A frame bound to a shared thread reads that thread's cards, state and
  # tells, and a visit's frame its share's state and tells, and nothing
  # of the athanor of the person viewing it.
  defp bound_reads(%Prima.Provider.Stream{topic: topic, name: name}, ctx) do
    cond do
      shared_frame?(ctx) and not Map.has_key?(@shared_rows, topic) ->
        canvas_stream_refusal(
          "A shared thread's canvas reads its thread's cards, state and tells alone, " <>
            "not #{name} (canvas_stream)"
        )

      visit_frame?(ctx) and not Map.has_key?(@tincture_rows, topic) ->
        canvas_stream_refusal(
          "A visit reads its tincture's state and tells alone, not #{name} (canvas_stream)"
        )

      true ->
        :ok
    end
  end

  # The row a grant rides, picked from the frame's credential row: a
  # shared thread's instance row for a frame bound to one, a tincture's
  # for the state and tells of a frame bound to no thread, the row the
  # stream declares for any other caller. Its subject is the thread, or
  # the scope.
  defp granted_row(%Prima.Provider.Stream{topic: topic}, ctx) do
    cond do
      shared_frame?(ctx) -> Map.fetch!(@shared_rows, topic)
      unbound_frame?(ctx) and Map.has_key?(@tincture_rows, topic) -> @tincture_rows[topic]
      true -> topic
    end
  end

  defp shared_frame?(%Context{frame: %{}, frame_thread: thread}), do: shared_thread?(thread)
  defp shared_frame?(%Context{}), do: false

  defp unbound_frame?(%Context{frame: %{}, frame_thread: :unbound}), do: true
  defp unbound_frame?(%Context{}), do: false

  # A visit's frame: bound to no thread, its credential row naming a share.
  defp visit_frame?(%Context{frame: %{} = frame} = ctx),
    do: unbound_frame?(ctx) and is_binary(Map.get(frame, :share_id))

  defp visit_frame?(%Context{}), do: false

  defp shared_thread?(thread), do: Prima.UUID7.id?(thread, "sth")

  @doc """
  The scope of `ctx`'s frame (`t:scope/0`), read from its credential row
  as the context carries it (`frame_thread`, `frame_credential`, the
  frame's `reference` and `share_id`), never from anything the frame
  sends: an own workspace thread's id, the person's Daily shelf
  (`daily:<athanor>`, one across every day), a shared or pair thread's
  id, which no athanor holds, or, for a frame bound to no thread, its
  tincture's (`Arca.FrameState.tincture_scope/3`): the frame's own
  tincture in the person's athanor, or for a visit the share's tincture
  in its owner's athanor, the share read again at the frame's pin
  (`Sanctum.TinctureAccess.get_shared/3`). A grant of `frame.state` or
  `frame.told`, its refresh and the put of a key each read it.
  `{:error, :not_found}` for a caller of no frame, a validation trial's
  frame, and a visit whose share no longer admits the person or whose
  release is no longer the one the frame opened.
  """
  @spec scope(Context.t()) :: {:ok, scope()} | {:error, :not_found}
  def scope(
        %Context{
          frame: %{mode: :live, reference: reference} = frame,
          frame_credential: credential,
          frame_thread: :unbound,
          athanor_id: athanor_id
        } = ctx
      )
      when is_binary(credential) and is_binary(athanor_id) do
    writer = {:frame, credential}

    case Map.get(frame, :share_id) do
      nil ->
        {:ok,
         %{
           scope:
             Arca.FrameState.tincture_scope(
               Context.actor(ctx),
               reference.publisher,
               reference.name
             ),
           athanor_id: athanor_id,
           writer: writer
         }}

      share_id ->
        pin = %{version: reference.version, version_digest: frame.version_digest}

        case Sanctum.TinctureAccess.get_shared(ctx, share_id, pin) do
          {:ok, %{owner: %Context{} = owner, share: %{publisher: publisher, name: name}}} ->
            {:ok,
             %{
               scope: Arca.FrameState.tincture_scope(Context.actor(owner), publisher, name),
               athanor_id: owner.athanor_id,
               writer: writer
             }}

          _refused ->
            {:error, :not_found}
        end
    end
  end

  def scope(
        %Context{
          frame: %{mode: :live},
          frame_credential: credential,
          frame_thread: thread,
          athanor_id: athanor_id
        } = ctx
      )
      when is_binary(credential) and is_binary(thread) and is_binary(athanor_id) do
    writer = {:frame, credential}

    cond do
      shared_frame?(ctx) ->
        {:ok, %{scope: thread, athanor_id: nil, writer: writer}}

      thread == @daily ->
        {:ok, %{scope: @daily <> ":" <> athanor_id, athanor_id: athanor_id, writer: writer}}

      true ->
        {:ok, %{scope: thread, athanor_id: athanor_id, writer: writer}}
    end
  end

  def scope(%Context{}), do: {:error, :not_found}

  defp canvas_stream_refusal(message),
    do: {:error, %Prima.Refusal{class: :forbidden, reason: :canvas_stream, message: message}}

  # Every grantable topic is the athanor's own; a caller in none has no
  # topic to be granted.
  defp tenant(%Context{athanor_id: athanor_id}) when is_binary(athanor_id) and athanor_id != "",
    do: :ok

  defp tenant(%Context{}), do: {:error, :no_athanor}

  # A holder-bound stream's subject is the holder's own user id: supplied
  # when the open names none, and refused when it names anyone else's, so
  # one person's topic is never granted to another.
  @doc """
  The subject `ctx` is admitted to `stream` for: a bound stream's
  subject resolved from the caller (its holder, or its frame's thread),
  any other as named, each held to the stream's grammar. The one rule
  `open/3` admits a subject by, for a reader of a stream's state outside
  an opening, such as a canvas's acts on cards, which read no subject an
  opening would refuse.
  """
  @spec admitted_subject(Prima.Provider.Stream.t(), Context.t(), String.t() | nil) ::
          {:ok, String.t() | nil} | {:error, {:invalid_argument, String.t()}}
  def admitted_subject(%Prima.Provider.Stream{} = stream, %Context{} = ctx, subject) do
    with {:ok, subject} <- bound_subject(stream, ctx, subject),
         :ok <- subject(stream, subject),
         do: {:ok, subject}
  end

  defp bound_subject(%Prima.Provider.Stream{bind: :holder} = stream, ctx, subject) do
    case {ctx.user_id, subject} do
      {holder, _subject} when not is_binary(holder) or holder == "" ->
        {:error,
         {:invalid_argument,
          "The stream #{stream.name} is delivered to its holder, and this caller names no person"}}

      {holder, nil} ->
        {:ok, holder}

      {holder, holder} ->
        {:ok, holder}

      {_holder, _another} ->
        {:error, subject_refusal(stream)}
    end
  end

  # A thread-bound stream's subject is the thread the caller's frame
  # opening is bound to, read from its credential's row: supplied when the
  # open names none and refused when it names another, so a frame reads
  # its own thread's stream and no other thread's.
  defp bound_subject(%Prima.Provider.Stream{bind: :thread} = stream, ctx, subject) do
    case {ctx.frame_thread, subject} do
      {thread, _subject} when not is_binary(thread) ->
        {:error,
         {:invalid_argument,
          "The stream #{stream.name} is delivered to a frame bound to a thread, " <>
            "and this caller's is bound to none"}}

      {thread, nil} ->
        {:ok, thread}

      {thread, thread} ->
        {:ok, thread}

      {_thread, _another} ->
        {:error, subject_refusal(stream)}
    end
  end

  # A frame-bound stream's subject is its frame's scope, read from the
  # credential's row: supplied, and any the open names refused, the
  # frame's own among them, so no argument ever names a scope.
  defp bound_subject(%Prima.Provider.Stream{bind: :frame} = stream, ctx, nil) do
    case scope(ctx) do
      {:ok, %{scope: scope}} ->
        {:ok, scope}

      {:error, :not_found} ->
        {:error,
         {:invalid_argument,
          "The stream #{stream.name} is delivered to a frame bound to a thread, " <>
            "and this caller's is bound to none"}}
    end
  end

  defp bound_subject(%Prima.Provider.Stream{bind: :frame} = stream, _ctx, _subject),
    do: {:error, subject_refusal(stream)}

  defp bound_subject(%Prima.Provider.Stream{}, _ctx, subject), do: {:ok, subject}

  defp subject(stream, subject) do
    if Prima.Provider.Stream.admits?(stream, subject),
      do: :ok,
      else: {:error, subject_refusal(stream)}
  end

  defp subject_refusal(stream),
    do: {:invalid_argument, "The stream #{stream.name} does not take that subject"}

  # Never later than the stream's bound, nor the credential the open was
  # made under; a credential already ended opens nothing.
  defp deadline(bound, %Context{credential_deadline: credential}, now) do
    case credential do
      nil ->
        {:ok, bound}

      %DateTime{} = credential ->
        cond do
          DateTime.compare(credential, now) != :gt -> {:error, :expired_credential}
          DateTime.compare(credential, bound) == :lt -> {:ok, credential}
          true -> {:ok, bound}
        end
    end
  end

  defp record(ctx, tool, now, admission, refusal, projection) do
    decision = %Prima.Decision{
      call_id: ctx.call_id,
      request_id: ctx.request_id,
      user_id: ctx.user_id,
      athanor_id: ctx.athanor_id,
      plane: :external,
      tool: Decisions.bounded(tool),
      inserted_at: now,
      admission: admission,
      refusal_class: refusal && refusal.class,
      reason: refusal && refusal.message
    }

    Decisions.open(ctx, decision, projection)
  end
end
