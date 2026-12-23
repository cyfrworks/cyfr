# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.CompendiumLive do
  use PrismWeb, :live_view

  on_mount PrismWeb.SystemLayer.Hook
  require Logger

  alias Phoenix.LiveView.JS
  alias PrismWeb.CompendiumLive.Editor
  alias PrismWeb.SystemLayer

  # The one spelling of the local namespace. Exact equality on purpose: a
  # nil publisher is a display question, not `local_publisher?/1`'s
  # nil-collapses-to-local policy question.
  @local_publisher Prima.EntryPath.default_publisher()

  # What a pull does to what the person holds, said before Update is
  # pressed and after any pull: it lands beside, never over.
  @kept_words "Your copies and their edits stay in the versions you hold; " <>
                "runs that name no version use the newest installed copy."

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      actor = bus_actor(socket)
      Cyfr.Bus.subscribe(actor, Cyfr.Bus.entries(actor))
    end

    socket =
      socket
      |> assign(:page_title, "Compendium")
      |> assign(:active_nav, "compendium")
      # HEEx reads assigns, so expose the publisher as an assign.
      |> assign(:local_publisher, @local_publisher)
      |> assign(:grouped, %{})
      |> assign(:kind_filter, nil)
      |> assign(:loading, true)
      |> assign(:expanded_ref, nil)
      |> assign(:expanded_loading, false)
      |> assign(:expanded_detail, nil)
      |> assign(:expanded_detail_refusal, nil)
      |> assign(:pushing, false)
      |> assign(:entry_groups, [])
      |> assign(:offered, [])
      |> assign(:lacking, [])
      |> assign(:search_offered, MapSet.new())
      |> assign(:expanded_versions, [])
      |> assign(:search_query, "")
      |> assign(:search_results, nil)
      |> assign(:search_searching, false)
      |> assign(:search_refreshing, false)
      |> assign(:search_note, nil)
      |> assign(:search_registry_empty, false)
      |> assign(:search_expanded, nil)
      |> assign(:pulling, MapSet.new())
      |> assign(:pull_receipts, [])
      |> assign(:entries_refusal, nil)
      |> assign(:progress_log, [])
      |> assign(:progress_id, nil)
      |> assign(:task_timeouts, %{})
      |> assign(:reads_out, MapSet.new())
      |> assign(:reads_waiting, MapSet.new())
      |> assign(:reads_abandoned, MapSet.new())

    {:ok, socket}
  end

  # A search is a person waiting at the box, so it has the bound the
  # registry client gives a slow answer (`Compendium.Registry.Transport`'s
  # receive timeout), applied here to the whole search: a registry that
  # trickles bytes restarts the client's at each packet. Every other task
  # has the page's two minutes.
  @search_deadline_ms 30_000

  defp deadline_ms(:search), do: @search_deadline_ms
  defp deadline_ms(_kind), do: 120_000

  # Tag deadlines by operation generation so stale timers cannot clear a later run.
  defp arm_task_timeout(socket, kind) do
    token = make_ref()
    Process.send_after(self(), {:task_timeout, kind, token}, deadline_ms(kind))
    assign(socket, :task_timeouts, Map.put(socket.assigns.task_timeouts, kind, token))
  end

  defp clear_task_timeout(socket, kind),
    do: assign(socket, :task_timeouts, Map.delete(socket.assigns.task_timeouts, kind))

  # Pulls run several-at-a-time (one MapSet entry per ref, one shared
  # deadline kind); the deadline stands until the LAST pull lands.
  defp clear_pull_timeout_when_idle(socket) do
    if MapSet.size(socket.assigns.pulling) == 0,
      do: clear_task_timeout(socket, :pull),
      else: socket
  end

  defp handle_task_timeout(:pull, socket) do
    if socket.assigns.pulling != false and MapSet.size(socket.assigns.pulling) > 0 do
      Logger.warning("[CompendiumLive] Pull task timed out after 120s")
      {:noreply, socket |> assign(:pulling, MapSet.new()) |> put_flash(:error, "Pull timed out")}
    else
      {:noreply, socket}
    end
  end

  # A read with no answer within the page's deadline for its tasks is said
  # as one that could not be read, and the one waiting starts; the call is
  # not stopped, and its answer is dropped if it ever lands (`settle/3`).
  # A search's notice stays while the one waiting runs, until a search
  # answers.
  defp handle_task_timeout(read, socket) when read in [:entries, :search] do
    Logger.warning("[CompendiumLive] #{read} read had no answer after #{deadline_ms(read)} ms")

    socket =
      case read do
        :entries ->
          ended(
            socket,
            :entries,
            &entries_read(&1, {:error, "No answer came within two minutes."})
          )

        :search ->
          sentence = "No answer came within thirty seconds."
          socket = ended(socket, :search, &landed(&1, {:error, sentence}))

          if socket.assigns.search_query == "",
            do: socket,
            else: assign(socket, :search_note, "Could not search: " <> error_message(sentence))
      end

    if MapSet.member?(socket.assigns.reads_out, read),
      do: {:noreply, socket},
      else:
        {:noreply,
         assign(socket, :reads_abandoned, MapSet.put(socket.assigns.reads_abandoned, read))}
  end

  defp handle_task_timeout(:push, socket) do
    if socket.assigns.pushing do
      Logger.warning("[CompendiumLive] Push task timed out after 120s")

      {:noreply,
       socket
       |> assign(:pushing, false)
       |> assign(:progress_id, nil)
       |> assign(:progress_log, [])
       |> put_flash(:error, "Push timed out")}
    else
      {:noreply, socket}
    end
  end

  # --- Registry search events ---

  @impl true
  def handle_event("search", %{"query" => query}, socket) do
    query = String.trim(query)

    if query == "" do
      {:noreply, clear_search(socket)}
    else
      {:noreply,
       socket
       |> assign(:search_query, query)
       |> assign(:search_searching, true)
       |> assign(:search_note, nil)
       |> assign(:search_registry_empty, false)
       |> search()}
    end
  end

  def handle_event("clear_search", _params, socket),
    do: {:noreply, socket |> clear_search() |> assign(:search_expanded, nil)}

  def handle_event("dismiss_receipt", %{"id" => id}, socket),
    do:
      {:noreply,
       assign(socket, :pull_receipts, Enum.reject(socket.assigns.pull_receipts, &(&1.id == id)))}

  def handle_event("toggle_search_expand", %{"name" => name}, socket) do
    current = socket.assigns.search_expanded

    {:noreply, assign(socket, :search_expanded, if(current == name, do: nil, else: name))}
  end

  def handle_event("pull", %{"ref" => ref}, socket) do
    progress_id = Prima.Hex.short()

    socket =
      resubscribe(
        socket,
        :progress_topic,
        Cyfr.Bus.progress(bus_actor(socket), {:pull, progress_id})
      )

    socket =
      socket
      |> assign(:pulling, MapSet.put(socket.assigns.pulling, ref))
      |> assign(:progress_id, progress_id)
      |> assign(:progress_log, [])

    lv = self()
    ctx = socket.assigns.context
    tag = CyfrWeb.ContextGuard.capture(ctx)

    logger_metadata = Prima.LoggerContext.capture()

    # A pull, like a push, writes and can outlive this
    # page, so its task holds a ticket of the CYFR's opening, taken before
    # this socket's ends; a closing CYFR refuses it and nothing runs.
    case Cyfr.HeldTask.start_child(Prism.TaskSupervisor, ctx.instance, fn ->
           Prima.LoggerContext.restore(logger_metadata)

           result =
             try do
               call_tool(ctx, "entry.pull", %{
                 "reference" => ref,
                 "progress_id" => progress_id
               })
             rescue
               e -> {:error, Prima.LogFilter.exception_message(e)}
             end

           send(lv, {:deliver, tag, {:pull_complete, ref, result}})
         end) do
      {:ok, _pid} ->
        {:noreply, arm_task_timeout(socket, :pull)}

      {:error, reason} ->
        Logger.error("[CompendiumLive] Failed to start pull task: #{inspect(reason)}")

        # :pulling is a MapSet everywhere (the templates call
        # MapSet.member?); assigning `false` here crashed the next render.
        {:noreply,
         socket |> assign(:pulling, MapSet.new()) |> put_flash(:error, "Failed to start pull")}
    end
  end

  # --- Installed entry events ---

  def handle_event("filter_kind", %{"kind" => kind}, socket) do
    kind = if kind == "", do: nil, else: kind

    {:noreply,
     socket
     |> assign(:kind_filter, kind)
     |> fetch_entries()
     |> refresh_search()}
  end

  def handle_event("toggle_expand", %{"ref" => name_ref}, socket) do
    if socket.assigns.expanded_ref == name_ref do
      {:noreply, collapse(socket)}
    else
      group =
        Enum.find(socket.assigns.entry_groups, fn g -> g.name_ref == name_ref end)

      if group do
        # Expand the row immediately and run its tool calls outside the LiveView loop.
        send(self(), {:load_expand, group})

        {:noreply,
         socket
         |> assign(:expanded_ref, name_ref)
         |> assign(:expanded_loading, true)
         |> assign(:expanded_detail, nil)
         |> assign(:expanded_detail_refusal, nil)
         |> assign(:expanded_versions, group.versions)
         |> assign(:pushing, false)
         |> assign(:progress_log, [])
         |> assign(:progress_id, nil)}
      else
        {:noreply, socket}
      end
    end
  end

  def handle_event("ask_push", %{"ref" => ref}, socket) do
    {:noreply,
     SystemLayer.ask(socket, %{
       title: "Publish #{named(ref)} #{published_as(socket.assigns.context, ref)}?",
       sentence: "Anyone can install it and read its source, and you cannot delete it later.",
       label: "Publish",
       event: "push",
       params: %{"ref" => ref}
     })}
  end

  # The ask and what follows are the owner's words (`entry.reset`'s
  # declaration and answer): the page writes none of its own.
  def handle_event("ask_reset", %{"ref" => ref}, socket) do
    {:noreply,
     SystemLayer.ask(
       socket,
       Map.merge(PrismWeb.Ops.asked("entry.reset", named(ref)), %{
         label: "Reset",
         event: "reset",
         params: %{"ref" => ref}
       })
     )}
  end

  # The card says what else goes with the entry in the preview's own
  # sentences (`Compendium.removal_preview/2`), none when nothing does. It
  # carries what the preview named in its own params, and its confirm takes
  # only that.
  def handle_event("ask_remove", %{"ref" => ref}, socket),
    do: {:noreply, ask_removal(socket, ref)}

  def handle_event("push", %{"ref" => ref}, socket) do
    progress_id = Prima.Hex.short()

    socket =
      resubscribe(
        socket,
        :progress_topic,
        Cyfr.Bus.progress(bus_actor(socket), {:pull, progress_id})
      )

    socket =
      socket
      |> assign(:pushing, ref)
      |> assign(:progress_id, progress_id)
      |> assign(:progress_log, [])

    lv = self()
    ctx = socket.assigns.context
    tag = CyfrWeb.ContextGuard.capture(ctx)

    logger_metadata = Prima.LoggerContext.capture()

    case Cyfr.HeldTask.start_child(Prism.TaskSupervisor, ctx.instance, fn ->
           Prima.LoggerContext.restore(logger_metadata)

           result =
             try do
               call_tool(ctx, "entry.push", %{
                 "reference" => ref,
                 "progress_id" => progress_id
               })
             rescue
               e -> {:error, Prima.LogFilter.exception_message(e)}
             end

           send(lv, {:deliver, tag, {:push_complete, ref, result}})
         end) do
      {:ok, _pid} ->
        {:noreply, arm_task_timeout(socket, :push)}

      {:error, reason} ->
        Logger.error("[CompendiumLive] Failed to start push task: #{inspect(reason)}")

        {:noreply, socket |> assign(:pushing, false) |> put_flash(:error, "Failed to start push")}
    end
  end

  # The confirm sends what its card showed, and the delete takes only
  # that: whatever else is related by then stays under its own
  # governance. Its receipt says what the delete answered it took, as
  # `cyfr remove` does. A version already gone is said to be gone.
  def handle_event("remove", %{"ref" => ref, "shown" => shown}, socket) do
    args = %{"reference" => ref, "shown" => shown}

    case call_tool(socket, "entry.delete", args) do
      {:ok, result} ->
        {:noreply,
         socket
         |> fetch_entries(:written)
         |> refresh_search()
         |> put_flash(:info, removed(ref, result))}

      {:error, {:not_found, _what, ^ref}} ->
        {:noreply,
         socket
         |> fetch_entries(:written)
         |> refresh_search()
         |> put_flash(:info, "#{named(ref)} was already removed.")}

      # What goes with it changed since the card (a share made since):
      # nothing went, and the card asks again with the list as it stands.
      {:error, {:conflict, sentence}} when is_binary(sentence) ->
        {:noreply, socket |> put_flash(:error, sentence) |> ask_removal(ref)}

      {:error, reason} ->
        {:noreply, removal_failed(socket, reason)}
    end
  end

  def handle_event("reset", %{"ref" => ref}, socket) do
    case call_tool(socket, "entry.reset", %{"reference" => ref}) do
      {:ok, %{replaced: replaced}} ->
        {:noreply,
         socket
         |> fetch_entries(:written)
         |> refresh_search()
         |> put_flash(:info, "Reset #{named(ref)}: replaced #{replaced}.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to reset: " <> error_message(reason))}
    end
  end

  @impl true
  def handle_params(_params, _uri, socket) do
    # Paint first; :load starts the read.
    if connected?(socket), do: send(self(), :load)

    {:noreply, socket}
  end

  # --- Bus handlers ---

  # A task's answer, taken only under the focus it was started for.
  @impl true
  def handle_info({:deliver, tag, message}, socket),
    do: CyfrWeb.ContextGuard.deliver(socket, tag, &handle_info(message, &1))

  def handle_info(:load, socket) do
    {:noreply, fetch_entries(socket)}
  end

  # The expansion's data, fetched off the event path. Guarded by the ref
  # still being the expanded one — a row collapsed (or swapped) while the
  # fetch ran must not repaint.
  def handle_info({:load_expand, group}, socket) do
    latest_ref = entry_ref(group.latest)

    # A refused inspection (a dependency stored damaged among its reasons)
    # is shown in the detail's place.
    {detail, detail_refusal} =
      case call_tool(socket, "entry.inspect", %{"reference" => latest_ref}) do
        {:ok, result} ->
          {result, nil}

        {:error, reason} ->
          Logger.warning("[CompendiumLive] entry.inspect failed: #{inspect(reason)}")
          {nil, reason}
      end

    if socket.assigns.expanded_ref == group.name_ref do
      {:noreply,
       socket
       |> assign(:expanded_loading, false)
       |> assign(:expanded_detail, detail)
       |> assign(:expanded_detail_refusal, detail_refusal)}
    else
      {:noreply, socket}
    end
  end

  # With a search open, a change on the bus is taken as the person's own
  # write is: the list gives way to Loading… until it is read again, so
  # it never stands beside search rows read after the change.
  def handle_info(%Cyfr.Bus.Entries{}, socket) do
    cause = if socket.assigns.search_query == "", do: :shown, else: :written
    {:noreply, socket |> fetch_entries(cause) |> refresh_search()}
  end

  def handle_info(
        %Cyfr.Bus.Progress{subject: {:pull, _id}, phase: phase, message: message},
        socket
      ) do
    entry = %{phase: phase, message: message, at: DateTime.utc_now()}
    {:noreply, assign(socket, :progress_log, socket.assigns.progress_log ++ [entry])}
  end

  def handle_info({:pull_complete, ref, {:ok, result}}, socket) do
    unsubscribe_progress(socket)

    {:noreply,
     socket
     |> assign(:pulling, MapSet.delete(socket.assigns.pulling, ref))
     |> clear_pull_timeout_when_idle()
     |> keep_receipt(PrismWeb.PullReceipt.read(result))
     |> assign(:progress_id, nil)
     |> assign(:progress_log, [])
     |> fetch_entries(:written)
     |> refresh_search()}
  end

  def handle_info({:pull_complete, ref, {:error, reason}}, socket) do
    unsubscribe_progress(socket)

    {:noreply,
     socket
     |> assign(:pulling, MapSet.delete(socket.assigns.pulling, ref))
     |> clear_pull_timeout_when_idle()
     |> assign(:progress_id, nil)
     |> assign(:progress_log, [])
     |> put_flash(:error, "Failed to pull #{named(ref)}: #{error_message(reason)}")}
  end

  def handle_info({:push_complete, _ref, {:ok, result}}, socket) do
    socket = clear_task_timeout(socket, :push)
    unsubscribe_progress(socket)
    oci_ref = entry_field(result, :oci_reference) || result[:oci_reference]

    complete_entry = %{
      phase: :complete,
      message: "Pushed → #{oci_ref}",
      at: DateTime.utc_now()
    }

    {:noreply,
     socket
     |> assign(:pushing, false)
     |> assign(:progress_id, nil)
     |> assign(:progress_log, socket.assigns.progress_log ++ [complete_entry])
     |> put_flash(:info, "Pushed → #{oci_ref}")}
  end

  def handle_info({:push_complete, _ref, {:error, reason}}, socket) do
    socket = clear_task_timeout(socket, :push)
    unsubscribe_progress(socket)

    error_msg = Editor.format_push_error(reason)

    error_entry = %{
      phase: :error,
      message: error_msg,
      at: DateTime.utc_now()
    }

    {:noreply,
     socket
     |> assign(:pushing, false)
     |> assign(:progress_id, nil)
     |> assign(:progress_log, socket.assigns.progress_log ++ [error_entry])
     |> put_flash(:error, error_msg)}
  end

  def handle_info({:task_timeout, kind, token}, socket) do
    if socket.assigns.task_timeouts[kind] == token do
      handle_task_timeout(kind, clear_task_timeout(socket, kind))
    else
      {:noreply, socket}
    end
  end

  def handle_info(msg, socket) do
    Prima.LoggerContext.unexpected(__MODULE__, msg, :debug)
    {:noreply, socket}
  end

  # --- Private helpers ---

  defp unsubscribe_progress(socket) do
    if id = socket.assigns.progress_id do
      actor = bus_actor(socket)
      Cyfr.Bus.unsubscribe(actor, Cyfr.Bus.progress(actor, {:pull, id}))
    end
  end

  defp bus_actor(socket), do: Sanctum.Context.actor(socket.assigns[:context])

  defp collapse(socket) do
    socket
    |> assign(:expanded_ref, nil)
    |> assign(:expanded_loading, false)
    |> assign(:expanded_detail, nil)
    |> assign(:expanded_detail_refusal, nil)
    |> assign(:expanded_versions, [])
    |> assign(:pushing, false)
    |> assign(:progress_log, [])
    |> assign(:progress_id, nil)
  end

  # The page's two reads, its listing (`:entries`) and its search
  # (`:search`), each off the page's process: a thousand rows or the
  # registry can take their time, and meanwhile the page answers its
  # events and the views nested in it, whose mount waits on it. Of each
  # read one is out at a time and one waits: a request while one is out
  # waits, as the newest of the requests made meanwhile, and starts when
  # the one out ends, whose answer is then dropped, since the waiting one
  # is newer. No read is stopped mid-call, so the gate closes every call
  # it records. Each task is linked to the page and ends with it.
  defp ask(socket, read) do
    if MapSet.member?(socket.assigns.reads_out, read) do
      assign(socket, :reads_waiting, MapSet.put(socket.assigns.reads_waiting, read))
    else
      # A task started under this name replaces any answer still owed.
      socket
      |> assign(:reads_out, MapSet.put(socket.assigns.reads_out, read))
      |> assign(:reads_abandoned, MapSet.delete(socket.assigns.reads_abandoned, read))
      |> arm_task_timeout(read)
      |> start(read)
    end
  end

  # An answer landed: one the page gave up on is dropped (`handle_task_timeout/2`);
  # any other ends the read out.
  defp settle(socket, read, land) do
    if MapSet.member?(socket.assigns.reads_abandoned, read),
      do: assign(socket, :reads_abandoned, MapSet.delete(socket.assigns.reads_abandoned, read)),
      else: ended(socket, read, land)
  end

  # The read out ended: the one waiting starts, or `land` takes the answer.
  defp ended(socket, read, land) do
    socket =
      socket
      |> assign(:reads_out, MapSet.delete(socket.assigns.reads_out, read))
      |> clear_task_timeout(read)

    if MapSet.member?(socket.assigns.reads_waiting, read) do
      socket
      |> assign(:reads_waiting, MapSet.delete(socket.assigns.reads_waiting, read))
      |> ask(read)
    else
      land.(socket)
    end
  end

  defp start(socket, :entries) do
    ctx = socket.assigns.context
    tag = CyfrWeb.ContextGuard.capture(ctx)
    args = %{"limit" => 1000}

    args =
      case socket.assigns.kind_filter do
        nil -> args
        "canvas" -> Map.put(args, "kind", "t")
        kind -> Map.put(args, "kind", kind)
      end

    start_async(socket, :entries, fn -> {tag, call_tool(ctx, "entry.list", args)} end,
      supervisor: Prism.TaskSupervisor
    )
  end

  # The Compendium's search, one call (`entry.search`): its rows say which
  # versions the person holds and whether the registry has a newer one, as
  # the owner decides them.
  defp start(socket, :search) do
    ctx = socket.assigns.context
    tag = CyfrWeb.ContextGuard.capture(ctx)
    args = %{"query" => socket.assigns.search_query, "limit" => 30}

    start_async(socket, :search, fn -> {tag, call_tool(ctx, "entry.search", args)} end,
      supervisor: Prism.TaskSupervisor
    )
  end

  defp search(socket), do: ask(socket, :search)

  # What the person holds may have changed (their own write, a change
  # announced on the bus, a filter): a search on screen is asked again,
  # its rows kept but unknown, with no status and no Pull, until it lands.
  defp refresh_search(%{assigns: %{search_query: ""}} = socket), do: socket

  defp refresh_search(socket),
    do: socket |> assign(:search_refreshing, true) |> search()

  # A search still out when the box is cleared lands on nothing, and none
  # waits (`handle_async/3`).
  defp clear_search(socket) do
    socket
    |> assign(:reads_waiting, MapSet.delete(socket.assigns.reads_waiting, :search))
    |> assign(:search_query, "")
    |> assign(:search_results, nil)
    |> assign(:search_note, nil)
    |> assign(:search_registry_empty, false)
    |> assign(:search_searching, false)
    |> assign(:search_refreshing, false)
  end

  defp searched(socket, answer) do
    socket = socket |> assign(:search_searching, false) |> assign(:search_refreshing, false)

    case answer do
      {:ok, result} ->
        entries = result[:entries] || []
        offered = result[:offered] || []
        note = result[:note]

        # The registry's half failed when the answer carries a note; with
        # none and no drawn row of the registry's, it answered nothing.
        socket
        |> assign(:search_results, group_search_results(offered ++ entries))
        |> assign(:search_offered, MapSet.new(offered, & &1.entry_ref))
        |> assign(:search_note, note)
        |> assign(
          :search_registry_empty,
          note == nil and not Enum.any?(entries, &from_registry?/1)
        )

      {:error, reason} ->
        socket
        |> assign(:search_results, nil)
        |> assign(:search_note, "Could not search: " <> error_message(reason))
    end
  end

  # A search row is the registry's when this athanor holds no version of
  # it, it names the registry's latest, or the registry answered versions
  # of it (a list holding only null among them: a versionless row of its).
  defp from_registry?(entry),
    do:
      is_nil(entry[:local_version]) or entry[:remote_latest] != nil or
        (entry[:remote_versions] || []) != []

  defp group_search_results(entries),
    do: Compendium.group_search_results(entries)

  # Small inline badge next to the publisher cell for deprecated / yanked /
  # taken_down versions. Returns `nil` for active (no badge rendered). Colors
  # chosen to match existing "Installed" / "Update" badges.
  defp entry_status_badge_class("deprecated"),
    do: "bg-warning-surface text-status-warning"

  defp entry_status_badge_class("yanked"),
    do: "bg-error-surface text-status-error"

  defp entry_status_badge_class("taken_down"),
    do: "bg-error-surface text-status-error"

  defp entry_status_badge_class(_), do: nil

  defp entry_status_badge_label("deprecated"), do: "Deprecated"
  defp entry_status_badge_label("yanked"), do: "Yanked"
  defp entry_status_badge_label("taken_down"), do: "Taken Down"
  defp entry_status_badge_label(_), do: nil

  defp progress_phase_color(:pulling), do: "bg-status-warning"
  defp progress_phase_color(:pushing), do: "bg-accent-primary"
  defp progress_phase_color(:complete), do: "bg-status-success"
  defp progress_phase_color(:error), do: "bg-status-error"
  defp progress_phase_color(_), do: "bg-text-muted"

  # The page's read of what the athanor holds (`ask/2`). What a refresh
  # shows while it reads is decided here, by its cause. One that follows
  # the person's own write (`:written`: a remove, a reset, a pull) knows
  # the list shown is out of date, so the list gives way to Loading…
  # until the read lands; any other (the first read, a filter, a change
  # announced on the bus) keeps the list until then. Each closes the open
  # row, as every refresh always has; a row opened while the read is out
  # is kept or closed when it lands (`kept_open/2`).
  defp fetch_entries(socket, cause \\ :shown) do
    socket
    |> collapse()
    |> assign(:loading, socket.assigns.loading or cause == :written)
    |> ask(:entries)
  end

  # An answer the guard keeps from the page (its context could not be
  # checked, or it was refused) ends the read all the same, as a list
  # that could not be read: the page is never left waiting on it.
  @impl true
  def handle_async(:entries, {:ok, {tag, read}}, socket) do
    case CyfrWeb.ContextGuard.deliver(
           socket,
           tag,
           &{:read, settle(&1, :entries, fn socket -> entries_read(socket, read) end)}
         ) do
      {:read, socket} ->
        {:noreply, socket}

      {:noreply, socket} ->
        {:noreply, settle(socket, :entries, &entries_read(&1, {:error, :unavailable}))}
    end
  end

  # A read that fails is answered, as a refusal, above; only the page's
  # end stops one.
  def handle_async(:entries, {:exit, _reason}, socket), do: {:noreply, socket}

  # An answer the guard keeps from the page ends the search all the same,
  # as one that could not be run; one that lands after the box was
  # cleared is dropped.
  def handle_async(:search, {:ok, {tag, answer}}, socket) do
    case CyfrWeb.ContextGuard.deliver(
           socket,
           tag,
           &{:searched, settle(&1, :search, fn socket -> landed(socket, answer) end)}
         ) do
      {:searched, socket} ->
        {:noreply, socket}

      {:noreply, socket} ->
        {:noreply, settle(socket, :search, &landed(&1, {:error, :unavailable}))}
    end
  end

  # A search that fails is answered, as a refusal, above; only the page's
  # end stops one.
  def handle_async(:search, {:exit, _reason}, socket), do: {:noreply, socket}

  defp landed(%{assigns: %{search_query: ""}} = socket, _answer), do: socket
  defp landed(socket, answer), do: searched(socket, answer)

  defp entries_read(socket, read) do
    # A list that could not be read is said as that, never drawn as an
    # athanor holding nothing.
    {all_entries, offered, refusal} =
      case read do
        {:ok, %{entries: list, offered: offered}} -> {list, offered, nil}
        {:error, reason} -> {[], [], error_message(reason)}
      end

    # Group versions under name-level refs
    groups = group_by_entry(all_entries)
    shown_groups = socket.assigns.entry_groups

    socket
    |> assign(:loading, false)
    |> assign(:all_entries, all_entries)
    |> assign(:offered, offered)
    |> assign(:entries_refusal, refusal)
    |> assign(:entry_groups, groups)
    |> kept_open(shown_groups)
    |> apply_filter()
  end

  # A row the person opened while the read was out stays open when the
  # read leaves its line as it was shown; otherwise it closes.
  defp kept_open(%{assigns: %{expanded_ref: nil}} = socket, _shown_groups), do: socket

  defp kept_open(socket, shown_groups) do
    ref = socket.assigns.expanded_ref
    line = fn groups -> Enum.find(groups, &(&1.name_ref == ref)) end
    shown = line.(shown_groups)

    if shown != nil and shown == line.(socket.assigns.entry_groups),
      do: socket,
      else: collapse(socket)
  end

  defp apply_filter(socket) do
    grouped = Enum.group_by(socket.assigns[:entry_groups] || [], &section/1)

    grouped =
      case socket.assigns.kind_filter do
        nil -> grouped
        shown -> Map.take(grouped, [shown])
      end

    # Of what CYFR ships beyond what is held, a newer version is offered on
    # its entry's own row, and the entries held in no version by themselves.
    lacking =
      for %{held: nil} = offer <- socket.assigns.offered,
          kind = if(offer.canvas, do: "canvas", else: offer.kind),
          socket.assigns.kind_filter in [nil, kind],
          do: {kind, offer}

    socket |> assign(:grouped, grouped) |> assign(:lacking, lacking)
  end

  # The page's sections, in order: an entry's kind, with the tinctures
  # that are canvases, as the newest version's manifest declares it, apart
  # from those a person opens as apps.
  @sections ~w(r t canvas)

  defp sections, do: @sections

  defp section(%{kind: "t", latest: latest}),
    do: if(Prism.Frames.canvas?(latest), do: "canvas", else: "t")

  defp section(%{kind: kind}), do: kind

  defp group_by_entry(entries),
    do: Compendium.group_by_entry(entries)

  # --- Data helpers ---

  # One decision for a search row and each of its versions, from the
  # search's own answer (`held_versions`, by the row's contract in
  # `Compendium.Providers.Entry`): a version is held when the answer says
  # the person holds it, a row that offers no version when the answer
  # names a version held of its entry; not held otherwise, and unknown
  # while a search asked since a change is out. Only not held is offered
  # a Pull, of the row's own reference.
  defp search_install_status(_entry, _group, true = _refreshing), do: :unknown

  defp search_install_status(entry, group, false) do
    held =
      case entry_field(entry, :version) do
        nil -> group.held_versions != []
        version -> version in group.held_versions
      end

    if held, do: :installed, else: :not_installed
  end

  defp build_search_ref(entry) do
    ref = entry[:entry_ref]
    if ref, do: ref, else: build_ref_from_fields(entry)
  end

  defp build_ref_from_fields(entry) do
    kind = entry_field(entry, :kind)
    name = entry_field(entry, :name)
    publisher = entry_field(entry, :publisher) || entry_field(entry, :namespace_slug)
    version = entry_field(entry, :version)

    # The one ref constructor. The hand-built ref here once DROPPED the
    # `local` namespace ("r:files:0.5.2"), which the parser rightly
    # refuses — so every action on a merged remote-search row without a
    # stored ref failed.
    if is_binary(kind) and is_binary(name) do
      Prima.EntryRef.build(
        kind,
        Prima.EntryPath.normalize_publisher(publisher),
        name,
        version
      )
    end
  end

  # --- Display helpers ---

  # Each section's heading, its word and that word's sentence.
  defp kind_label("r"), do: "Reagents"
  defp kind_label("t"), do: "Tinctures"
  defp kind_label("canvas"), do: "Canvases"

  defp kind_sentence("r"), do: Prima.Glossary.sentence(:reagent)
  defp kind_sentence("t"), do: Prima.Glossary.sentence(:tincture)
  defp kind_sentence("canvas"), do: Prima.Glossary.sentence(:canvas)

  defp kind_word("r"), do: "reagent"
  defp kind_word("t"), do: "tincture"
  defp kind_word("canvas"), do: "canvas"

  defp kind_badge_color("r"), do: "bg-surface-overlay text-text-primary underline"
  defp kind_badge_color("t"), do: "bg-warning-surface text-status-warning"
  defp kind_badge_color("canvas"), do: "bg-work-surface text-status-success"

  defp entries_count(1), do: "1 entry"
  defp entries_count(count), do: "#{count} entries"

  # Every row of `entry.list` carries its versioned reference.
  defp entry_ref(c), do: c.entry_ref

  # Strip the kind from a ref: "r:local.openai" -> "local.openai".
  #
  # Through the grammar's own parser, not by hand: `Prima.EntryRef`
  # exists because the publisher/name split is the LAST dot, so a hand-rolled
  # split gets `stripe.com.api` wrong — and display is where a
  # multi-dot publisher is most likely to be seen.
  defp strip_kind(ref) when is_binary(ref) do
    case Prima.EntryRef.parse(ref) do
      {:ok, %{namespace: ns, name: name}} -> "#{ns}.#{name}"
      {:error, _} -> ref
    end
  end

  # Extract publisher from an entry or ref
  defp extract_publisher(entry) when is_map(entry) do
    Prima.EntryPath.normalize_publisher(
      entry_field(entry, :publisher) || entry_field(entry, :namespace_slug)
    )
  end

  # An entry as a sentence names it for a person: its name, with its
  # version when the reference names one, never its kind or publisher.
  # The reference stays the listing's and the controls' value.
  # The confirm forgets the standing answers only for a last version. A
  # version beside others is named by its number; a name's only one is not.
  # What a tincture saved stays (`Arca.FrameState`), so the title says
  # files and never data.
  defp ask_remove(socket, ref, preview) do
    shown =
      Map.reject(
        %{
          "registrations" => Enum.map(preview.related, & &1.id),
          "answers" => preview.last,
          "shares" => preview.shares
        },
        fn {_key, value} -> is_nil(value) end
      )

    name = if preview.last, do: extract_name(ref), else: named(ref)

    SystemLayer.ask(socket, %{
      title: "Remove #{name} and its files?",
      sentence: if(preview.sentences != [], do: Enum.join(preview.sentences, " ")),
      label: "Remove",
      event: "remove",
      params: %{"ref" => ref, "shown" => shown}
    })
  end

  # Each pull keeps its own receipt, the newest first, until the person
  # dismisses it: two pulls that run at once lose neither's warnings.
  defp keep_receipt(socket, receipt) do
    kept = %{id: Integer.to_string(System.unique_integer([:positive])), receipt: receipt}
    assign(socket, :pull_receipts, [kept | socket.assigns.pull_receipts])
  end

  defp ask_removal(socket, ref) do
    case call_tool(socket, "entry.removal", %{"reference" => ref}) do
      {:ok, preview} -> ask_remove(socket, ref, preview)
      {:error, reason} -> removal_failed(socket, reason)
    end
  end

  defp removal_failed(socket, reason),
    do: put_flash(socket, :error, "Failed to remove: " <> error_message(reason))

  # A removal's receipt: the entry, what the delete answered it took with
  # it (`removed_with`), each by its kind and its name, and how many
  # standing answers it forgot (`answers_forgotten`), as `cyfr remove`
  # says it.
  defp removed(ref, result) do
    went =
      case Enum.map(Map.get(result, :removed_with, []), &"#{&1.kind} #{&1.name}") do
        [] -> "Removed #{named(ref)}."
        [one] -> "Removed #{named(ref)} with its #{one}."
        many -> "Removed #{named(ref)} with its #{Enum.join(many, ", ")}."
      end

    case Map.get(result, :answers_forgotten, 0) do
      0 -> went
      1 -> went <> " 1 standing answer given for it was forgotten."
      n -> went <> " #{n} standing answers given for it were forgotten."
    end
  end

  # The public name the registry lists a pushed version under
  # (`Compendium.OCI.Client.push/3` puts a local entry under the person's
  # own name), or only where it goes while that name cannot be read.
  defp published_as(ctx, ref) do
    with {:ok, %{name: name}} <- Prima.EntryRef.parse(ref),
         {:ok, %{name: slug}} when is_binary(slug) <- call_tool(ctx, "registry.whoami", %{}) do
      "as #{slug}.#{name}"
    else
      _unnamed -> "to the registry"
    end
  end

  defp named(ref) when is_binary(ref) do
    case Prima.EntryRef.parse(ref) do
      {:ok, %{name: name, version: nil}} -> name
      {:ok, %{name: name, version: version}} -> "#{name} #{version}"
      {:error, _} -> ref
    end
  end

  # Extract just the name (no namespace) from a ref:
  # "r:moonmoon69.supabase" -> "supabase". Same reason as above: the
  # grammar owns where the publisher ends.
  defp extract_name(ref) when is_binary(ref) do
    case Prima.EntryRef.parse(ref) do
      {:ok, %{name: name}} -> name
      {:error, _} -> strip_kind(ref)
    end
  end

  defp extract_name(_), do: "-"

  # Built-in tool results are atom-keyed (`PrismWeb.Ops`), and the
  # registry client atomizes remote search entries at its decode boundary.
  # `entry.inspect` is the exception: it answers string keys
  # (`Compendium.Entry.inspect_entry/2`), so the expanded detail
  # is read by string.
  defp entry_field(c, key) when is_map(c), do: c[key]
  defp entry_field(_, _), do: nil

  # The ref of the newer version CYFR ships of a row's line, which Update
  # pulls, or nil: the line's update badge and the button both read it here,
  # so neither shows without the other.
  defp newer_shipped_ref(offered, ver) do
    line = &{&1[:kind], &1[:publisher], &1[:name]}
    offer = Enum.find(offered, &(&1.held != nil and line.(&1) == line.(ver)))
    offer && offer.entry_ref
  end

  defp kept_words, do: @kept_words

  defp shipped_version(ref) do
    case Prima.EntryRef.parse(ref) do
      {:ok, %Prima.EntryRef{version: version}} -> version
      _ -> ref
    end
  end

  # The version-row badge for a provenance label. "Yours" (user) is the
  # default state and carries no badge noise. A version that comes with
  # CYFR is the one that is reset and never removed.
  defp provenance_badge("bundled"),
    do: {"Comes with CYFR", "bg-surface-overlay text-text-secondary"}

  defp provenance_badge("remote"), do: {"remote", "bg-surface-overlay text-status-info"}
  defp provenance_badge(_user_or_nil), do: nil

  # --- Render ---

  @impl true
  def render(assigns) do
    sorted_groups =
      for kind <- @sections, groups = assigns.grouped[kind], do: {kind, groups}

    assigns = assign(assigns, :sorted_groups, sorted_groups)

    ~H"""
    <div class="space-y-6">
      <.page_header title="Compendium" />
      <div class="-mt-4 space-y-1 text-note text-text-secondary" data-test="compendium-words">
        <p data-glossary="compendium">{Prima.Glossary.sentence(:compendium)}</p>
        <p data-glossary="entry">{Prima.Glossary.sentence(:entry)}</p>
        <p data-glossary="reference">{Prima.Glossary.sentence(:reference)}</p>
      </div>

      <!-- Registry Search -->
      <div>
        <h3 class="mb-3 text-heading font-bold text-text-primary">Search Registry</h3>
        <form phx-submit="search" class="flex items-center gap-2">
          <.input
            name="query"
            value={@search_query}
            placeholder="Search for entries... (e.g. openai, http, json)"
            class="flex-1"
          />
          <.button type="submit" busy={@search_searching} busy_label="Searching…">
            Search
          </.button>
          <.button
            :if={@search_results != nil || @search_note != nil}
            type="button"
            variant="ghost"
            phx-click="clear_search"
          >
            Clear
          </.button>
        </form>
      </div>

      <!-- Search Results -->
      <.live_loading :if={@search_searching} message="Searching the registry…" />

      <div
        :if={@search_note}
        data-test="search-note"
        class="-mb-3 rounded-lg bg-warning-surface px-4 py-2 text-note text-status-warning"
      >
        {@search_note}
      </div>

      <div :if={@search_results != nil && !@search_searching}>
        <p
          :if={@search_registry_empty}
          data-test="registry-empty"
          class="mb-3 text-note text-text-secondary"
        >
          The registry lists nothing matching "{@search_query}".
        </p>

        <div :if={@search_results == []} class="py-6">
          <.empty_state message={"No results for \"#{@search_query}\""} />
        </div>

        <.card :if={@search_results != []}>
          <div class="px-4 py-3 border-b border-border-default">
            <span class="text-note text-text-secondary">{entries_count(length(@search_results))}</span>
          </div>
          <div>
            <table class="block w-full divide-y divide-border-default @3xl:table @3xl:table-fixed">
              <thead class="sr-only @3xl:not-sr-only @3xl:table-header-group">
                <tr>
                  <th class="w-1/5 px-4 py-3 text-left text-label font-medium text-text-muted">
                    Name
                  </th>
                  <th class="w-1/6 px-4 py-3 text-left text-label font-medium text-text-muted">
                    Publisher
                  </th>
                  <th class="px-4 py-3 text-left text-label font-medium text-text-muted">
                    Description
                  </th>
                  <th class="w-28 px-4 py-3 text-left text-label font-medium text-text-muted">
                    Status
                  </th>
                  <th class="w-28 px-4 py-3 text-right text-label font-medium text-text-muted"></th>
                </tr>
              </thead>
              <tbody class="block divide-y divide-border-default @3xl:table-row-group">
                <%= for group <- @search_results do %>
                  <% latest_ref = build_search_ref(group.latest) %>
                  <% comes_with = MapSet.member?(@search_offered, latest_ref) %>
                  <% status =
                    search_install_status(group.latest, group, @search_refreshing) %>
                  <tr
                    class={"flex flex-wrap items-baseline gap-x-4 gap-y-1 px-4 py-3 cursor-pointer hover:bg-surface-overlay @3xl:table-row #{if @search_expanded == group.name, do: "bg-surface-overlay"}"}
                    phx-click="toggle_search_expand"
                    phx-value-name={group.name}
                  >
                    <td class="min-w-0 text-note @3xl:table-cell @3xl:px-4 @3xl:py-3">
                      <span class="inline-flex max-w-full items-center gap-1.5">
                        <span class="min-w-0 break-words font-mono text-label text-text-primary">
                          <.row_open
                            phx-click="toggle_search_expand"
                            phx-value-name={group.name}
                            expanded={@search_expanded == group.name}
                          >
                            <.machine_name text={group.name} />
                          </.row_open>
                        </span>
                        <span
                          :if={group.version_count > 1}
                          class="text-label text-text-muted"
                        >
                          {group.version_count}v
                        </span>
                      </span>
                    </td>
                    <td class="min-w-0 break-words font-mono text-label text-text-secondary @3xl:table-cell @3xl:px-4 @3xl:py-3">
                      <.machine_name text={group.publisher || ""} />
                      <span
                        :if={entry_status_badge_class(group.status)}
                        class={"ml-2 inline-flex items-center px-1.5 py-0.5 rounded-md text-label font-medium " <> entry_status_badge_class(group.status)}
                        title={group.status_reason || "Status: #{group.status}"}
                      >
                        {entry_status_badge_label(group.status)}
                      </span>
                    </td>
                    <td class="min-w-0 basis-full break-words text-note text-text-secondary @3xl:table-cell @3xl:px-4 @3xl:py-3">
                      {group.description || "-"}
                    </td>
                    <td class="text-note empty:hidden @3xl:table-cell @3xl:px-4 @3xl:py-3">
                      <span
                        :if={status == :installed}
                        class="inline-flex items-center px-2 py-0.5 rounded-md text-label font-medium bg-work-surface text-status-success"
                      >
                        Installed
                      </span>
                      <span
                        :if={comes_with}
                        class="inline-flex items-center px-2 py-0.5 rounded-md text-label font-medium bg-surface-overlay text-text-secondary"
                      >
                        Comes with CYFR
                      </span>
                      <span
                        :if={status != :unknown && group.update_available}
                        data-test="search-update"
                        class="inline-flex items-center px-2 py-0.5 rounded-md text-label font-medium bg-warning-surface text-status-warning"
                      >
                        Update
                      </span>
                    </td>
                    <td class="ml-auto text-right @3xl:table-cell @3xl:px-4 @3xl:py-3">
                      <.button
                        :if={status == :not_installed || MapSet.member?(@pulling, latest_ref)}
                        busy={MapSet.member?(@pulling, latest_ref)}
                        busy_label={if comes_with, do: "Installing…", else: "Pulling…"}
                        class="text-label px-3 py-1"
                        phx-click="pull"
                        phx-value-ref={latest_ref}
                      >
                        {cond do
                          comes_with && group.latest.held -> "Update"
                          comes_with -> "Install"
                          true -> "Pull"
                        end}
                      </.button>
                      <span
                        :if={
                          status == :installed && is_binary(group.latest[:remote_latest]) &&
                            !group.update_available
                        }
                        class="text-label text-text-muted"
                      >
                        Up to date
                      </span>
                    </td>
                  </tr>
                  <!-- Expanded versions -->
                  <tr
                    :if={@search_expanded == group.name}
                    class="block bg-surface-raised @3xl:table-row"
                  >
                    <td colspan="5" class="block px-6 py-2 @3xl:table-cell">
                      <div class="space-y-1">
                        <%= for ver <- group.versions do %>
                          <% ver_ref = build_search_ref(ver) %>
                          <% ver_status =
                            search_install_status(ver, group, @search_refreshing) %>
                          <div class="flex items-center justify-between py-1.5">
                            <span class="font-mono text-label text-text-secondary">
                              {entry_field(ver, :version)}
                            </span>
                            <div class="flex items-center gap-2">
                              <span
                                :if={ver_status == :installed}
                                class="inline-flex items-center px-1.5 py-0.5 rounded-md text-label font-medium bg-work-surface text-status-success"
                              >
                                Installed
                              </span>
                              <.button
                                :if={
                                  ver_status == :not_installed ||
                                    MapSet.member?(@pulling, ver_ref)
                                }
                                variant="ghost"
                                busy={MapSet.member?(@pulling, ver_ref)}
                                busy_label="Pulling…"
                                class="text-label px-2 py-0.5"
                                phx-click="pull"
                                phx-value-ref={ver_ref}
                              >
                                Pull
                              </.button>
                            </div>
                          </div>
                        <% end %>
                      </div>
                    </td>
                  </tr>
                <% end %>
              </tbody>
            </table>
          </div>
        </.card>
      </div>

      <!-- Divider -->
      <div class="border-t border-border-default"></div>

      <!-- Installed entries -->
      <div class="flex items-center justify-between">
        <div class="flex items-center gap-3">
          <button
            phx-click="filter_kind"
            phx-value-kind=""
            class={"inline-flex items-center px-3 py-1.5 rounded-full text-note font-semibold transition-colors #{if is_nil(@kind_filter), do: "bg-accent-primary text-on-accent", else: "bg-surface-overlay text-text-secondary"}"}
          >
            All
          </button>
          <button
            :for={kind <- sections()}
            phx-click="filter_kind"
            phx-value-kind={kind}
            class={"inline-flex items-center px-3 py-1.5 rounded-full text-note font-semibold transition-colors #{if @kind_filter == kind, do: kind_badge_color(kind), else: "bg-surface-overlay text-text-secondary hover:text-text-secondary"}"}
          >
            {kind_label(kind)}
          </button>
        </div>
      </div>

      <section :if={!@loading && @lacking != []} data-test="offered">
        <h3 class="text-note font-semibold text-text-primary">Comes with CYFR, not installed</h3>
        <p class="mb-3 mt-1 text-note text-text-secondary">
          This CYFR ships these, and you do not have them yet.
        </p>
        <.card>
          <ul class="divide-y divide-border-default">
            <li
              :for={{kind, offer} <- @lacking}
              data-ref={offer.entry_ref}
              class="flex flex-wrap items-center justify-between gap-x-4 gap-y-2 px-4 py-3"
            >
              <div class="min-w-0 basis-64 grow">
                <p class="flex flex-wrap items-center gap-2">
                  <span class="min-w-0 break-words font-mono text-label text-text-primary">
                    <.machine_name text={offer.name} />
                  </span>
                  <span class="font-mono text-label text-text-muted">{offer.version}</span>
                  <span class="inline-flex items-center px-2 py-0.5 rounded-full text-label font-semibold bg-surface-overlay text-text-secondary">
                    {kind_word(kind)}
                  </span>
                </p>
                <p class="mt-1 text-note text-text-secondary">{offer.description}</p>
              </div>
              <.button
                busy={MapSet.member?(@pulling, offer.entry_ref)}
                busy_label="Installing…"
                class="text-label px-3 py-1"
                phx-click="pull"
                phx-value-ref={offer.entry_ref}
              >
                Install
              </.button>
            </li>
          </ul>
        </.card>
      </section>

      <.live_loading :if={@loading} />

      <p
        :if={!@loading && @entries_refusal}
        role="alert"
        data-test="entries-refusal"
        class="py-8 text-note text-status-error"
      >
        Your entries could not be read: {@entries_refusal}
      </p>

      <div
        :if={!@loading && !@entries_refusal && @sorted_groups == [] && @lacking == []}
        class="py-8"
      >
        <.empty_state message="No entries found" />
      </div>

      <!-- Grouped entry tables, one for each section -->
      <div :if={!@loading && @sorted_groups != []} class="space-y-6">
        <section :for={{kind, groups} <- @sorted_groups} data-kind={kind}>
          <div class="flex items-center gap-2 mb-1">
            <h3 class="text-note font-semibold text-text-primary">{kind_label(kind)}</h3>
            <span class={"inline-flex items-center px-2 py-0.5 rounded-full text-label font-semibold #{kind_badge_color(kind)}"}>
              {length(groups)}
            </span>
          </div>
          <p class="mb-3 text-note text-text-secondary" data-glossary={kind_word(kind)}>
            {kind_sentence(kind)}
            <.link
              :if={kind == "canvas"}
              navigate={PrismWeb.Nav.href("/settings/preferences#canvases", @athanor_route)}
              class="underline hover:text-text-primary"
            >Choose yours in Preferences.</.link>
          </p>
          <.card>
            <%!-- A table while the page (its main, a size container) holds its
                  columns; narrower, each entry stacks: its name and publisher,
                  then two lines of its description, whole once it is open. --%>
            <div>
              <table class="block w-full divide-y divide-border-default @3xl:table @3xl:table-fixed">
                <thead class="sr-only @3xl:not-sr-only @3xl:table-header-group">
                  <tr>
                    <th class="w-1/4 px-4 py-3 text-left text-label font-medium text-text-muted">
                      Name
                    </th>
                    <th class="w-1/5 px-4 py-3 text-left text-label font-medium text-text-muted">
                      Publisher
                    </th>
                    <th class="px-4 py-3 text-left text-label font-medium text-text-muted">
                      Description
                    </th>
                  </tr>
                </thead>
                <tbody class="block divide-y divide-border-default @3xl:table-row-group">
                  <%= for group <- groups do %>
                    <tr
                      phx-click="toggle_expand"
                      phx-value-ref={group.name_ref}
                      class={"flex flex-wrap items-baseline justify-between gap-x-4 gap-y-1 px-4 py-3 cursor-pointer transition-colors @3xl:table-row #{if @expanded_ref == group.name_ref, do: "bg-surface-overlay", else: "hover:bg-surface-overlay"}"}
                    >
                      <td class="min-w-0 text-note @3xl:table-cell @3xl:px-4 @3xl:py-3">
                        <span class="inline-flex max-w-full items-center gap-1.5">
                          <span class="min-w-0 break-words font-mono text-label text-text-primary">
                            <.row_open
                              phx-click="toggle_expand"
                              phx-value-ref={group.name_ref}
                              expanded={@expanded_ref == group.name_ref}
                            >
                              <.machine_name text={extract_name(group.name_ref)} />
                            </.row_open>
                          </span>
                          <span
                            :if={group.version_count > 1}
                            class="text-label text-text-muted"
                          >
                            {group.version_count}v
                          </span>
                          <span
                            :if={newer_shipped_ref(@offered, group.latest)}
                            class="inline-flex items-center px-1.5 py-0.5 rounded-md text-label font-medium bg-work-surface text-status-success"
                            title="a newer shipped version exists"
                          >
                            update
                          </span>
                        </span>
                      </td>
                      <td class="min-w-0 break-words font-mono text-label text-text-secondary @3xl:table-cell @3xl:px-4 @3xl:py-3">
                        <.machine_name text={extract_publisher(group.latest)} />
                      </td>
                      <td class="min-w-0 basis-full text-note text-text-secondary @3xl:table-cell @3xl:px-4 @3xl:py-3">
                        <span class="line-clamp-2">{group.description || "-"}</span>
                      </td>
                    </tr>
                    <!-- Expanded detail row -->
                    <tr
                      :if={@expanded_ref == group.name_ref}
                      class="block bg-surface-raised @3xl:table-row"
                      data-test="entry-detail"
                    >
                      <td colspan="3" class="block px-4 py-4 @3xl:table-cell">
                        <.live_loading :if={@expanded_loading} message="Loading…" />
                        <div :if={@expanded_detail} class="space-y-4">
                          <.link
                            :if={group.kind == "r"}
                            navigate={
                              PrismWeb.Focus.path(
                                @athanor_route,
                                "/compendium/" <> URI.encode(entry_ref(group.latest))
                              )
                            }
                            data-test="run-page"
                            class="inline-flex items-center gap-1 text-note text-text-primary underline hover:text-text-secondary"
                          >
                            Run {extract_name(group.name_ref)} &rarr;
                          </.link>
                          <!-- Description -->
                          <div :if={@expanded_detail["description"] not in [nil, ""]}>
                            <p class="text-note text-text-secondary">
                              {@expanded_detail["description"]}
                            </p>
                          </div>

                          <!-- Tags -->
                          <div :if={
                            is_list(@expanded_detail["tags"]) && @expanded_detail["tags"] != []
                          }>
                            <div class="flex flex-wrap gap-1">
                              <span
                                :for={tag <- @expanded_detail["tags"]}
                                class="inline-flex items-center px-2 py-0.5 rounded-md text-label font-medium bg-surface-overlay text-text-secondary"
                              >
                                {tag}
                              </span>
                            </div>
                          </div>

                          <!-- Versions table -->
                          <div>
                            <h4 class="text-label font-semibold text-text-secondary mb-2">
                              Installed Versions
                            </h4>
                            <div class="rounded-lg border border-border-default overflow-hidden">
                              <table class="block w-full divide-y divide-border-default @3xl:table">
                                <thead class="sr-only bg-surface-raised @3xl:not-sr-only @3xl:table-header-group">
                                  <tr>
                                    <th class="px-3 py-2 text-left text-label font-medium text-text-muted">
                                      Version
                                    </th>
                                    <th class="px-3 py-2 text-left text-label font-medium text-text-muted">
                                      Size
                                    </th>
                                    <th class="px-3 py-2 text-left text-label font-medium text-text-muted">
                                      Digest
                                    </th>
                                    <th class="px-3 py-2 text-right text-label font-medium text-text-muted">
                                    </th>
                                  </tr>
                                </thead>
                                <tbody class="block divide-y divide-border-default @3xl:table-row-group">
                                  <%= for {ver, idx} <- Enum.with_index(@expanded_versions) do %>
                                    <% ver_ref = entry_ref(ver) %>
                                    <tr class="flex flex-wrap items-center justify-between gap-x-4 gap-y-1 px-3 py-2 hover:bg-surface-overlay @3xl:table-row">
                                      <td class="min-w-0 text-note @3xl:table-cell @3xl:px-3 @3xl:py-2">
                                        <span class="font-mono text-text-primary">
                                          {entry_field(ver, :version)}
                                        </span>
                                        <span
                                          :if={idx == 0}
                                          class="ml-1.5 inline-flex items-center px-1.5 py-0.5 rounded-md text-label font-medium bg-surface-overlay text-text-primary"
                                        >
                                          latest
                                        </span>
                                        <% badge = provenance_badge(entry_field(ver, :provenance)) %>
                                        <span
                                          :if={badge}
                                          class={"ml-1.5 inline-flex items-center px-1.5 py-0.5 rounded-full text-label font-semibold #{elem(badge, 1)}"}
                                        >
                                          {elem(badge, 0)}
                                        </span>
                                        <span
                                          :if={entry_field(ver, :upstream_superseded)}
                                          class="ml-1.5 inline-flex items-center px-1.5 py-0.5 rounded-md text-label font-medium bg-work-surface text-status-success"
                                          title={"forked from #{entry_field(ver, :forked_from)} — a newer upstream version is available locally"}
                                        >
                                          upstream updated
                                        </span>
                                      </td>
                                      <td class="whitespace-nowrap text-note text-text-secondary @3xl:table-cell @3xl:px-3 @3xl:py-2">
                                        {format_bytes(entry_field(ver, :size))}
                                      </td>
                                      <%!-- A digest is no word: it is whole, over as many
                                            lines as it needs. --%>
                                      <td class="min-w-0 basis-full break-all font-mono text-label text-text-muted @3xl:table-cell @3xl:px-3 @3xl:py-2">
                                        {entry_field(ver, :digest)}
                                      </td>
                                      <td class="text-right @3xl:table-cell @3xl:px-3 @3xl:py-2">
                                        <div class="flex flex-wrap items-center justify-end gap-1 @3xl:flex-nowrap">
                                          <% newer_ref = newer_shipped_ref(@offered, ver) %>
                                          <.button
                                            :if={newer_ref}
                                            variant="ghost"
                                            busy={MapSet.member?(@pulling, newer_ref)}
                                            busy_label="Updating…"
                                            class="text-label px-2 py-0.5 text-status-success"
                                            phx-click="pull"
                                            phx-value-ref={newer_ref}
                                            title="copy the newer shipped version in beside this one"
                                          >
                                            Update to {shipped_version(newer_ref)}
                                          </.button>
                                          <.button
                                            :if={
                                              entry_field(ver, :publisher) == @local_publisher &&
                                                @pushing in [nil, ver_ref]
                                            }
                                            variant="ghost"
                                            busy={@pushing == ver_ref}
                                            busy_label="Pushing…"
                                            class="text-label px-2 py-0.5"
                                            phx-click="ask_push"
                                            phx-value-ref={ver_ref}
                                          >
                                            Push
                                          </.button>
                                          <.button
                                            :if={
                                              entry_field(ver, :provenance) == "bundled" && !@pushing
                                            }
                                            variant="ghost"
                                            class="text-label px-2 py-0.5 text-status-warning"
                                            phx-click="ask_reset"
                                            phx-value-ref={ver_ref}
                                            title="Put it back as it came with CYFR"
                                          >
                                            Reset
                                          </.button>
                                          <.button
                                            :if={
                                              entry_field(ver, :provenance) != "bundled" && !@pushing
                                            }
                                            variant="ghost"
                                            class="text-label px-2 py-0.5 text-status-error"
                                            phx-click="ask_remove"
                                            phx-value-ref={ver_ref}
                                          >
                                            Remove
                                          </.button>
                                        </div>
                                      </td>
                                    </tr>
                                  <% end %>
                                </tbody>
                              </table>
                            </div>
                            <p
                              :if={Enum.any?(@expanded_versions, &newer_shipped_ref(@offered, &1))}
                              data-test="update-note"
                              class="mt-2 text-label text-text-secondary"
                            >
                              Update copies the newer version in beside the one you hold. {kept_words()}
                            </p>
                            <!-- Progress log for push/pull -->
                            <div
                              :if={@progress_log != []}
                              id="version-progress-log"
                              phx-hook="ScrollBottom"
                              class="mt-2 bg-surface-base rounded-md p-3 max-h-32 overflow-y-auto space-y-0.5"
                            >
                              <div
                                :for={entry <- @progress_log}
                                class="flex items-start gap-2 text-label font-mono"
                              >
                                <span class={[
                                  "shrink-0 w-2 h-2 rounded-full mt-1",
                                  progress_phase_color(entry.phase)
                                ]} />
                                <span class="min-w-0 break-words text-text-secondary">
                                  {entry.message}
                                </span>
                              </div>
                            </div>
                          </div>
                        </div>
                        <div
                          :if={@expanded_detail_refusal}
                          data-test="detail-refused"
                          class="text-note text-status-error p-4"
                        >
                          <.said_line
                            id="detail-refused"
                            line={error_message(@expanded_detail_refusal)}
                          />
                        </div>
                        <.live_loading :if={!@expanded_detail && !@expanded_detail_refusal} />
                      </td>
                    </tr>
                  <% end %>
                </tbody>
              </table>
            </div>
          </.card>
        </section>
      </div>

      <%!-- The receipts stand last in the page and stick to the foot of
      its panel, where a person who pressed Pull on a row far down still
      is, and scroll inside their own place when there are many. The
      newest stands first, and each is brought into view as it arrives,
      wherever the place was scrolled (`phx:reveal`): its own id makes it
      the element drawn new, never the last one reused. --%>
      <div
        :if={@pull_receipts != []}
        id="pull-receipts"
        class="sticky bottom-4 z-10 mx-auto max-h-[50vh] max-w-xl space-y-2 overflow-y-auto"
      >
        <div
          :for={kept <- @pull_receipts}
          id={"receipt-" <> kept.id}
          data-receipt={kept.receipt.entry}
          phx-mounted={JS.dispatch("phx:reveal")}
          class="flex items-start justify-between gap-3 rounded-lg border border-border-default bg-surface-raised px-4 py-3 text-note text-text-secondary shadow-lg"
        >
          <PrismWeb.PullReceipt.receipt receipt={kept.receipt} words={kept_words()} />
          <button
            type="button"
            phx-click="dismiss_receipt"
            phx-value-id={kept.id}
            aria-label="Dismiss"
            class="text-text-muted hover:text-text-secondary"
          >
            &times;
          </button>
        </div>
      </div>

      <.live_component
        module={SystemLayer}
        id={SystemLayer.layer_id()}
        context={@context}
        athanor_route={@athanor_route}
        athanor_name={@athanor && @athanor.name}
      />
    </div>
    """
  end

  # Each pull and push subscribes to a fresh random progress topic.
  # Dropping the previous topic's subscription first keeps N operations
  # from leaking N live subscriptions for the socket's lifetime (the
  # unsub-then-sub idiom athanor topics use).
  defp resubscribe(socket, key, topic) do
    actor = bus_actor(socket)

    if old = socket.assigns[key] do
      Cyfr.Bus.unsubscribe(actor, old)
    end

    Cyfr.Bus.subscribe(actor, topic)
    assign(socket, key, topic)
  end
end
