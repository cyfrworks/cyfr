# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AquaLive.NotesComponent do
  @moduledoc """
  The page the soul reads first — `about-you`, pinned through the `notes`
  tool — and the notes
  kept here out of the threads. Both are written through the tool Aqua
  calls in a thread, so one gate answers for both; a write here
  changes nothing another section shows, so the section reloads itself.

  Aqua keeps the page current itself, so the section says so when Aqua
  wrote it, and marks a page Aqua learned in a thread since deleted, with
  Remove. A save and a Remove each name
  the revision the section read, so neither writes over a page Aqua or
  another device wrote since: that one is refused and the section reads
  the page again.

  A read refused is said, never drawn as empty: a pinned page that could
  not be read offers no editor, and a list that could not be read says
  so in place of "Nothing kept yet". The list is read a page at a time
  as `notes.list` answers it, and Show more reads the next.
  """

  use PrismWeb, :live_component

  import PrismWeb.AquaLive.Section

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:loaded, false)
     |> assign(:pinned_name, nil)
     |> assign(:pin_max_bytes, Aqua.pin_max_bytes())
     |> assign(:about, "")
     |> assign(:about_note, nil)
     |> assign(:about_base, nil)
     |> assign(:about_draft, "")
     |> assign(:about_editing?, false)
     |> assign(:about_unread, nil)
     |> assign(:notes, [])
     |> assign(:notes_next, nil)
     |> assign(:notes_unread, nil)
     |> assign(:note_open, nil)}
  end

  @impl true
  # The ask card's yes (`PrismWeb.SystemLayer.ask/3`): the act it named.
  def update(%{asked: {event, params}}, socket) do
    {:noreply, socket} = handle_event(event, params, socket)
    {:ok, socket}
  end

  def update(%{load: true} = assigns, socket) do
    socket = assign(socket, Map.delete(assigns, :load))
    {:noreply, socket} = CyfrWeb.ContextGuard.guard(socket, &{:noreply, load(&1)})
    {:ok, socket}
  end

  def update(assigns, socket), do: {:ok, assign(socket, assigns)}

  @impl true
  def handle_event("dismiss_flash", _params, socket), do: {:noreply, clear_flash(socket)}

  # The pinned page, written through the `notes` tool: the person at the
  # keyboard and Aqua in a thread go through one gate. The cap is bytes,
  # since the page is read into every turn; the counter here reads the
  # same number the tool refuses over.
  # The draft is saved against the page it opened with (`about_base`): a
  # refresh while it is open never moves it, so a save over a page written
  # since is refused as changed. A page whose read was refused opens no
  # editor, however the event arrives.
  def handle_event("about_edit", _params, %{assigns: %{about_unread: unread}} = socket)
      when is_binary(unread),
      do: {:noreply, socket}

  def handle_event("about_edit", _params, socket) do
    {:noreply,
     socket
     |> assign(:about_editing?, true)
     |> assign(:about_base, socket.assigns.about_note)
     |> assign(:about_draft, socket.assigns.about)}
  end

  def handle_event("about_cancel", _params, socket),
    do: {:noreply, assign(socket, :about_editing?, false)}

  def handle_event("about_change", %{"content" => content}, socket),
    do: {:noreply, assign(socket, :about_draft, content)}

  def handle_event("about_save", %{"content" => content}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case pin(socket, socket.assigns.about_base, content) do
        {:ok, result} ->
          {:noreply,
           socket
           |> assign(:about_editing?, false)
           |> load()
           |> put_flash(:info, Aqua.describe_note_result(result) || "Pinned.")}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Could not pin that: #{error_message(reason)}")}
      end
    end)
  end

  # Remove the page Aqua learned in a deleted thread: the page as it was
  # read, and no newer one.
  def handle_event("ask_about_remove", _params, socket) do
    {:noreply,
     PrismWeb.SystemLayer.ask(socket, %{
       title: "Remove the about-you page?",
       sentence: "Aqua no longer reads it on any turn.",
       label: "Remove page",
       event: "about_remove"
     })}
  end

  # Asked in the owner's words (`notes.forget`'s).
  def handle_event("ask_note_forget", %{"name" => name}, socket) do
    {:noreply,
     PrismWeb.SystemLayer.ask(
       socket,
       PrismWeb.Ops.asked("notes.forget", name)
       |> Map.merge(%{label: "Forget note", event: "note_forget", params: %{"name" => name}})
     )}
  end

  # The next page is asked from where the list ends; a press when no page
  # lies beyond, a second one after the last page among them, reads nothing.
  def handle_event("notes_more", _params, %{assigns: %{notes_next: nil}} = socket),
    do: {:noreply, socket}

  def handle_event("notes_more", _params, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      shown = socket.assigns.notes
      {:noreply, read_notes(socket, shown, List.last(shown).name)}
    end)
  end

  def handle_event("about_remove", _params, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case pin(socket, socket.assigns.about_note, "") do
        {:ok, _result} ->
          {:noreply, socket |> load() |> put_flash(:info, "Removed.")}

        {:error, reason} ->
          {:noreply,
           socket |> load() |> put_flash(:error, "Could not remove it: #{error_message(reason)}")}
      end
    end)
  end

  def handle_event("note_open", %{"name" => name}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case call_tool(socket.assigns.context, "notes.read", %{"name" => name}) do
        {:ok, note} ->
          {:noreply, assign(socket, :note_open, note)}

        {:error, reason} ->
          {:noreply,
           put_flash(socket, :error, "Could not read that note: #{error_message(reason)}")}
      end
    end)
  end

  def handle_event("note_close", _params, socket), do: {:noreply, assign(socket, :note_open, nil)}

  def handle_event("note_forget", %{"name" => name}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case call_tool(socket.assigns.context, "notes.forget", %{"name" => name}) do
        {:ok, result} ->
          open = socket.assigns.note_open
          socket = if open && open.name == name, do: assign(socket, :note_open, nil), else: socket

          {:noreply,
           socket |> load() |> put_flash(:info, Aqua.describe_note_result(result) || "Forgotten.")}

        {:error, reason} ->
          {:noreply,
           put_flash(socket, :error, "Could not forget that note: #{error_message(reason)}")}
      end
    end)
  end

  # The page written over the revision of `read`, the page this section
  # read, or over none when it read no page.
  defp pin(socket, read, content) do
    revision =
      case read do
        %{revision: revision} -> revision
        nil -> 0
      end

    call_tool(socket.assigns.context, "notes.pin", %{
      "name" => socket.assigns.pinned_name,
      "content" => content,
      "revision" => revision
    })
  end

  # ============================================================================
  # Reads
  # ============================================================================

  defp load(socket), do: socket |> load_about() |> load_notes() |> assign(:loaded, true)

  # The pinned page: what the soul reads first, every turn here. Which
  # page is the athanor's kind (`Aqua.pinned_note_page/1`); its body is
  # read the way any note is, and one never written reads empty
  # (`Aqua.Notes.read/3`), so opening the page logs no failed read. A read
  # refused is said, and offers no editor to write over what was not read.
  defp load_about(socket) do
    ctx = socket.assigns.context

    case Aqua.pinned_note_page(ctx) do
      {:ok, name} ->
        {note, unread} =
          case call_tool(ctx, "notes.read", %{"name" => name}) do
            {:ok, %{content: _} = note} -> {note, nil}
            {:error, reason} -> {nil, error_message(reason)}
          end

        socket
        |> assign(:pinned_name, name)
        |> assign(:about_note, note)
        |> assign(:about_unread, unread)
        |> assign(:about_editing?, socket.assigns.about_editing? and is_nil(unread))
        |> assign(:about, (note && note.content) || "")

      {:error, _} ->
        socket
    end
  end

  # The athanor's filed notes, the first page of them; the owner leaves
  # the pinned page out (`Aqua.Notes.list/2`).
  defp load_notes(socket), do: read_notes(socket, [], nil)

  # One page of notes after `after`, added to `shown`; a page refused
  # keeps what was shown and says so.
  defp read_notes(socket, shown, after_) do
    args = if after_, do: %{"after" => after_}, else: %{}

    case call_tool(socket.assigns.context, "notes.list", args) do
      {:ok, %{notes: notes} = page} ->
        assign(socket,
          notes: shown ++ notes,
          notes_next: if(page[:more], do: page[:next]),
          notes_unread: nil
        )

      {:error, reason} ->
        assign(socket, notes: shown, notes_unread: error_message(reason))
    end
  end

  defp about_title("about-you"), do: "About you"
  defp about_title(_page), do: "About us"

  defp by_aqua?(%{kept_by: by}), do: by == Prima.Author.agent()
  defp by_aqua?(_note), do: false

  defp provenance_line(%{kept_by: by, kept_at: at, thread: thread}, instance) do
    [
      "kept by " <> if(is_binary(by), do: principal_label(instance, by), else: "someone"),
      is_binary(at) && "on " <> at,
      is_binary(thread) && "from a thread"
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" · ")
  end

  # ============================================================================
  # Render
  # ============================================================================

  @impl true
  def render(assigns) do
    ~H"""
    <div id="aqua-notes-section" phx-target={@myself} class="space-y-6">
      <.section_flash flash={@flash} target={@myself} />

      <%!-- The pinned page: what the soul reads first, every turn here.
            Yours to write; the soul never edits it. This and the notes
            wait for the read: an empty list before it is not "nothing
            here", and must not say so. --%>
      <section
        :if={@loaded}
        id="aqua-about"
        class="rounded-lg border border-border-default bg-surface-raised p-4 space-y-2"
      >
        <div class="flex items-center justify-between gap-2">
          <div>
            <h4 class="text-note font-medium text-text-primary">{about_title(@pinned_name)}</h4>
            <p class="text-label text-text-muted">
              Read first on every turn here — up to {@pin_max_bytes} bytes. Aqua keeps it current; what you write here is yours.
            </p>
          </div>
          <button
            :if={not @about_editing? and @pinned_name != nil and is_nil(@about_unread)}
            type="button"
            phx-click="about_edit"
            phx-target={@myself}
            class="rounded-full px-2 py-1 text-label text-text-secondary hover:bg-surface-overlay"
          >
            Edit
          </button>
        </div>
        <form
          :if={@about_editing?}
          id="aqua-about-form"
          phx-change="about_change"
          phx-target={@myself}
          phx-submit="about_save"
          phx-target={@myself}
          class="space-y-2"
        >
          <textarea
            name="content"
            rows="6"
            phx-debounce="150"
            class="w-full rounded-md bg-surface-base border border-border-control px-3 py-2 text-note text-text-primary focus:border-border-focus"
          >{@about_draft}</textarea>
          <div class="flex items-center justify-between gap-2">
            <span
              id="aqua-about-bytes"
              class={[
                "text-label",
                if(byte_size(@about_draft) > @pin_max_bytes,
                  do: "text-status-error",
                  else: "text-text-muted"
                )
              ]}
            >
              {byte_size(@about_draft)} / {@pin_max_bytes} bytes
            </span>
            <div class="flex items-center gap-2">
              <button
                type="button"
                phx-click="about_cancel"
                phx-target={@myself}
                class="rounded-full px-3 py-1 text-label text-text-secondary hover:bg-surface-overlay"
              >
                Cancel
              </button>
              <button
                type="submit"
                class="rounded-full bg-accent-primary hover:bg-accent-hover px-3 py-1 text-label font-medium text-on-accent"
              >
                Pin
              </button>
            </div>
          </div>
        </form>
        <p
          :if={not @about_editing? and @about != "" and by_aqua?(@about_note)}
          id="aqua-about-by"
          class="text-label text-text-muted"
        >
          Written by Aqua. Edit it to make it yours.
        </p>
        <div
          :if={(not @about_editing? and @about_note) && @about_note[:from_deleted_thread]}
          id="aqua-about-deleted"
          class="flex items-center justify-between gap-2 rounded-md border border-status-warning bg-warning-surface px-2 py-1"
        >
          <span class="text-label text-status-warning">
            Aqua learned this in a thread that has since been deleted.
          </span>
          <button
            type="button"
            phx-click="ask_about_remove"
            phx-target={@myself}
            class="rounded-full px-2 py-1 text-label text-status-warning hover:bg-warning-surface"
          >
            Remove
          </button>
        </div>
        <pre
          :if={not @about_editing? and @about != ""}
          class="whitespace-pre-wrap text-label text-text-secondary font-sans"
        >{@about}</pre>
        <p :if={@about_unread} id="aqua-about-unread" class="text-label text-status-error">
          The page could not be read: {@about_unread}
        </p>
        <p
          :if={not @about_editing? and @about == "" and is_nil(@about_unread)}
          class="text-label text-text-muted"
        >
          Nothing pinned yet.
        </p>
      </section>

      <%!-- What was kept here, out of the threads. --%>
      <details
        :if={@loaded}
        id="aqua-notes"
        class="rounded-lg border border-border-default bg-surface-raised"
        open={@notes != [] or @notes_unread != nil}
      >
        <summary class="cursor-pointer px-4 py-2 text-note font-medium text-text-primary">
          Notes
          <span class="text-label text-text-muted">
            ({length(@notes)}{if @notes_next, do: "+"})
          </span>
        </summary>
        <div class="border-t border-border-default px-4 py-2 space-y-2">
          <p :if={@notes_unread} id="aqua-notes-unread" class="text-label text-status-error">
            The notes could not be read: {@notes_unread}
          </p>
          <p :if={@notes == [] and is_nil(@notes_unread)} class="text-label text-text-muted">
            Nothing kept yet. Aqua proposes a note when something is worth keeping; you decide.
          </p>
          <ul :if={@notes != []} class="divide-y divide-border-default">
            <li :for={note <- @notes} class="flex items-center gap-2 py-1">
              <button
                type="button"
                phx-click="note_open"
                phx-target={@myself}
                phx-value-name={note.name}
                class="min-w-0 flex-1 truncate text-left text-label text-text-secondary hover:text-text-primary font-mono"
              >
                {note.name}
              </button>
              <button
                type="button"
                phx-click="ask_note_forget"
                phx-target={@myself}
                phx-value-name={note.name}
                class="text-label text-text-muted hover:text-status-error"
              >
                Forget
              </button>
            </li>
          </ul>
          <button
            :if={@notes_next}
            id="aqua-notes-more"
            type="button"
            phx-click="notes_more"
            phx-target={@myself}
            class="rounded-full px-2 py-1 text-label text-text-primary underline hover:bg-surface-overlay hover:text-text-secondary"
          >
            Show more
          </button>
          <div
            :if={@note_open}
            id="aqua-note-open"
            class="rounded-md border border-border-default bg-surface-base p-3 space-y-1"
          >
            <div class="flex items-center justify-between gap-2">
              <span class="text-label font-mono text-text-primary">{@note_open.name}</span>
              <button
                type="button"
                phx-click="note_close"
                phx-target={@myself}
                class="text-text-muted hover:text-text-secondary"
                aria-label="Close"
              >
                ×
              </button>
            </div>
            <p class="text-label text-text-muted">{provenance_line(@note_open, @context.instance)}</p>
            <pre class="whitespace-pre-wrap text-label text-text-secondary font-sans">{@note_open.content}</pre>
          </div>
        </div>
      </details>
    </div>
    """
  end
end
