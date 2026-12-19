# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AquaLive.ScrollsComponent do
  @moduledoc """
  The packs of scrolls, shown as the Scrolls group of what Aqua may use
  (`PrismWeb.AquaLive.ToolsComponent.group/1`), whose switch and entries,
  the `aqua.skill_*` keys, are that section's to write.

  It is a view of the athanor's `aqua/scrolls/` (`Aqua.Files.Packs`): one
  card for each pack, `cyfr`, the packs brought in and the person's own.
  Its buttons make the writes Files makes there and nothing of their own:
  a new pack is the write of its first scroll, a scroll is written with
  the `aqua` tool's `skill_create` and `skill_update` as Aqua writes it,
  and a scroll or a pack is removed with the `file` tool's
  `delete`. What Files cannot say is the facade's, under the person's
  actor: the sheet a pack is brought in after, the switch, copying a
  scroll into a pack of the person's own, and Download. It reads itself
  when it is first rendered and when the page tells it to.

  An Aqua's offer of a pack opens the page at `?pack_offer=<row>`, and the
  page hands the row here (`pack_offer`): the group opens on that offer's
  sheet, its archive fetched from GitHub off the page's process
  (`Aqua.offered_pack_sheet/2`) and held for Bring in as an upload's is,
  with the folder of GitHub's archive the sheet is read from inside.
  """

  use PrismWeb, :live_component

  import PrismWeb.AquaLive.Section

  # The sentence the sheet says, word for word (the act of trust).
  @trust "Its scripts and hooks run in your programs' sessions with each program's own " <>
           "access: its sign-in, any value from your Vault you gave that program, its " <>
           "folder's files, and its network, this CYFR's approved private hosts among it. " <>
           "Switching the pack off takes it out of your programs at their next start, and " <>
           "undoes nothing it already did. Bring in only packs you trust."

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:loaded, false)
     |> assign(:fresh, false)
     |> assign(:packs, [])
     |> assign(:pack_open, nil)
     |> assign(:scroll_open, nil)
     |> assign(:editor, nil)
     |> assign(:edited, nil)
     |> assign(:bring, nil)
     |> assign(:offer_waiting, false)
     |> allow_upload(:pack,
       accept: :any,
       max_entries: 1,
       max_file_size: Aqua.pack_archive_bound()
     )}
  end

  @impl true
  # The ask card's yes (`PrismWeb.SystemLayer.ask/3`): the act it named.
  def update(%{asked: {event, params}}, socket) do
    {:noreply, socket} = handle_event(event, params, socket)
    {:ok, socket}
  end

  # The page's `?pack_offer=`: the offer's sheet, its archive fetched off
  # the page's process.
  def update(%{pack_offer: id} = assigns, socket) when is_binary(id) do
    {:ok, socket} = update(Map.delete(assigns, :pack_offer), socket)

    {:noreply, socket} =
      CyfrWeb.ContextGuard.guard(socket, fn socket ->
        ctx = socket.assigns.context
        tag = CyfrWeb.ContextGuard.capture(socket)

        {:noreply,
         socket
         |> assign(:bring, nil)
         |> assign(:offer_waiting, true)
         |> start_async(:offered_sheet, fn -> {tag, Aqua.offered_pack_sheet(ctx, id)} end)}
      end)

    {:ok, socket}
  end

  # A pack changed (`Cyfr.Bus.PacksChanged`): the packs, the open scroll
  # and the scroll an open Edit saves to read again, one read of a scroll
  # that is both, unless this section's own press made the change and
  # read it already, which the one notice it then hears finds marked
  # fresh. An open Edit keeps what is in it (`edit_note/2` says what
  # changed).
  def update(%{heard: true}, %{assigns: %{fresh: true}} = socket),
    do: {:ok, assign(socket, :fresh, false)}

  def update(%{heard: true}, %{assigns: %{loaded: true}} = socket) do
    {:noreply, socket} =
      CyfrWeb.ContextGuard.guard(
        socket,
        &{:noreply, &1 |> load_packs() |> read_edited() |> reread_open()}
      )

    {:ok, socket}
  end

  def update(%{heard: true}, socket), do: {:ok, socket}

  def update(%{load: true} = assigns, socket) do
    socket = assign(socket, Map.delete(assigns, :load))

    {:noreply, socket} =
      CyfrWeb.ContextGuard.guard(
        socket,
        &{:noreply, &1 |> load_packs() |> assign(:loaded, true)}
      )

    {:ok, socket}
  end

  def update(assigns, %{assigns: %{loaded: false}} = socket),
    do: update(Map.put(assigns, :load, true), socket)

  def update(assigns, socket), do: {:ok, assign(socket, assigns)}

  # ============================================================================
  # Events
  # ============================================================================

  @impl true
  def handle_event("dismiss_flash", _params, socket), do: {:noreply, clear_flash(socket)}

  def handle_event("pack_open", %{"pack" => pack}, socket) do
    open = if socket.assigns.pack_open == pack, do: nil, else: pack
    {:noreply, socket |> assign(:pack_open, open) |> assign(:scroll_open, nil)}
  end

  def handle_event("scroll_open", %{"pack" => pack, "folder" => folder}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case Aqua.scroll_view(socket.assigns.context, pack, folder) do
        {:ok, scroll} ->
          {:noreply, socket |> assign(:scroll_open, scroll) |> assign(:editor, nil)}

        {:error, reason} ->
          {:noreply,
           put_flash(socket, :error, "Could not open that scroll: #{error_message(reason)}")}
      end
    end)
  end

  def handle_event("scroll_close", _params, socket),
    do: {:noreply, assign(socket, :scroll_open, nil)}

  def handle_event("pack_switch", %{"pack" => pack, "on" => on}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      on? = on == "true"

      case Aqua.switch_pack(socket.assigns.context, pack, on?) do
        :ok ->
          {:noreply, read_own(socket)}

        {:error, reason} ->
          {:noreply,
           put_flash(socket, :error, "Could not switch #{pack}: #{error_message(reason)}")}
      end
    end)
  end

  def handle_event("pack_new", _params, socket),
    do:
      {:noreply,
       socket
       |> assign(:editor, %{pack: nil, scroll: nil, description: "", content: ""})
       |> assign(:scroll_open, nil)}

  def handle_event("scroll_new", %{"pack" => pack}, socket),
    do:
      {:noreply,
       socket
       |> assign(:editor, %{pack: pack, scroll: nil, description: "", content: ""})
       |> assign(:scroll_open, nil)}

  # A scroll an earlier one shadows is named to its owner by the earlier
  # one's name: it is never edited through it.
  def handle_event(
        "scroll_edit",
        _params,
        %{assigns: %{scroll_open: %{shadowed: true}}} = socket
      ),
      do: {:noreply, socket}

  def handle_event("scroll_edit", _params, %{assigns: %{scroll_open: scroll}} = socket)
      when is_map(scroll),
      do: {:noreply, socket |> assign(:editor, editing(scroll)) |> assign(:edited, nil)}

  def handle_event("editor_cancel", _params, socket), do: {:noreply, assign(socket, :editor, nil)}

  def handle_event("editor_save", params, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      save(socket, socket.assigns.editor, params)
    end)
  end

  # A scroll goes through its owner, `aqua.skill_delete`, by its name,
  # asked in the owner's words: its pack refuses it when the pack is not
  # the person's own.
  def handle_event("ask_scroll_delete", %{"name" => name}, socket) do
    {:noreply,
     PrismWeb.SystemLayer.ask(
       socket,
       PrismWeb.Ops.asked("aqua.skill_delete", name)
       |> Map.merge(%{label: "Delete scroll", event: "scroll_delete", params: %{"name" => name}})
     )}
  end

  def handle_event("ask_pack_remove", %{"pack" => pack}, socket) do
    {:noreply,
     PrismWeb.SystemLayer.ask(socket, %{
       title: "Remove the pack #{pack}?",
       sentence: "Every scroll in it is removed with it.",
       label: "Remove pack",
       event: "pack_remove",
       params: %{"pack" => pack}
     })}
  end

  def handle_event("scroll_delete", %{"name" => name}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case call_aqua(socket.assigns.context, "skill_delete", %{"name" => name}) do
        {:ok, %{deleted: deleted}} ->
          send(self(), {:refresh, :skills})

          {:noreply,
           socket
           |> assign(:scroll_open, nil)
           |> load_packs()
           |> put_flash(:info, "Deleted the scroll #{deleted}.")}

        {:error, reason} ->
          {:noreply,
           put_flash(socket, :error, "Could not delete that scroll: #{error_message(reason)}")}
      end
    end)
  end

  # A pack goes as Files deletes its folder; `cyfr` ships and refuses.
  def handle_event("pack_remove", %{"pack" => pack}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      path = Enum.join(Aqua.pack_dir(pack), "/")

      case call_tool(socket.assigns.context, "file.delete", %{"path" => path}) do
        {:ok, _} ->
          send(self(), {:refresh, :skills})

          {:noreply,
           socket
           |> assign(:pack_open, nil)
           |> assign(:scroll_open, nil)
           |> load_packs()
           |> put_flash(:info, "Removed the pack #{pack}.")}

        {:error, reason} ->
          {:noreply,
           put_flash(socket, :error, "Could not remove #{pack}: #{error_message(reason)}")}
      end
    end)
  end

  def handle_event("scroll_copy", %{"name" => name}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      mine = Aqua.first_pack()

      case Aqua.copy_scroll(socket.assigns.context, name, mine) do
        :ok ->
          {:noreply, socket |> read_own() |> put_flash(:info, "Copied #{name} into #{mine}.")}

        {:error, reason} ->
          {:noreply,
           put_flash(socket, :error, "Could not copy #{name}: #{error_message(reason)}")}
      end
    end)
  end

  # ---- bringing a pack in --------------------------------------------------

  def handle_event("bring_validate", _params, socket), do: {:noreply, socket}

  def handle_event("bring_cancel", _params, socket) do
    socket =
      Enum.reduce(socket.assigns.uploads.pack.entries, socket, &cancel_upload(&2, :pack, &1.ref))

    {:noreply, assign(socket, :bring, nil)}
  end

  # The archive is read once into the sheet; its bytes are held for the
  # press, which reads them again and lands them only when they still make
  # the files the person agreed to.
  def handle_event("bring_read", _params, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      uploaded =
        consume_uploaded_entries(socket, :pack, fn %{path: tmp}, entry ->
          # arca:bypass-ok=D — Plug-managed upload tmp file.
          {:ok, {entry.client_name, File.read!(tmp)}}
        end)

      case uploaded do
        [{filename, bytes}] -> {:noreply, sheet(socket, filename, bytes, nil, %{})}
        [] -> {:noreply, put_flash(socket, :error, "Choose a .zip or .tar.gz archive first.")}
      end
    end)
  end

  def handle_event("bring_choose", params, %{assigns: %{bring: %{} = bring}} = socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      opts = Map.take(params, ["folder", "name"])
      {:noreply, sheet(socket, bring.filename, bring.bytes, bring.root, opts)}
    end)
  end

  def handle_event(
        "bring_confirm",
        _params,
        %{assigns: %{bring: %{sheet: sheet} = bring}} = socket
      ) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      params = %{
        "root" => bring.root,
        "folder" => sheet.folder,
        "name" => sheet.name,
        "agreed" => sheet.agreed,
        "against" => sheet.against
      }

      case Aqua.bring_in_pack(socket.assigns.context, bring.bytes, bring.filename, params) do
        {:ok, name} ->
          {:noreply,
           socket
           |> assign(:bring, nil)
           |> assign(:pack_open, name)
           |> read_own()
           |> put_flash(
             :info,
             if(sheet.update, do: "Updated #{name}.", else: "Brought in #{name}.")
           )}

        {:error, {:changed, sheet}} ->
          said = "The pack changed since the sheet was shown: read it again."
          {:noreply, assign(socket, :bring, Map.merge(bring, %{sheet: sheet, said: said}))}

        {:error, reason} ->
          said = "Could not bring it in: #{error_message(reason)}"
          {:noreply, assign(socket, :bring, Map.put(bring, :said, said))}
      end
    end)
  end

  @impl true
  def handle_async(:offered_sheet, {:ok, {tag, answer}}, socket) do
    CyfrWeb.ContextGuard.deliver(socket, tag, fn socket ->
      socket = assign(socket, :offer_waiting, false)

      case answer do
        {:ok, %{filename: filename, bytes: bytes, root: root, sheet: sheet}} ->
          {:noreply,
           assign(socket, :bring, %{filename: filename, bytes: bytes, root: root, sheet: sheet})}

        {:error, reason} ->
          {:noreply,
           put_flash(socket, :error, "Could not read the offered pack: #{error_message(reason)}")}
      end
    end)
  end

  def handle_async(:offered_sheet, {:exit, _reason}, socket), do: {:noreply, socket}

  # ============================================================================
  # Reads and writes
  # ============================================================================

  # The packs read again after this section's own write through
  # `Aqua.Files.Packs`, which announces it: the notice it then hears reads
  # nothing more.
  defp read_own(socket), do: socket |> load_packs() |> assign(:fresh, true)

  defp load_packs(socket) do
    packs =
      case Aqua.packs(socket.assigns.context) do
        {:ok, packs} -> packs
        {:error, _} -> []
      end

    assign(socket, :packs, packs)
  end

  # An offer's archive is read from inside its `root`, GitHub's top
  # folder; an upload's has none.
  defp sheet(socket, filename, bytes, root, opts) do
    case Aqua.pack_sheet(socket.assigns.context, bytes, filename, Map.put(opts, "root", root)) do
      {:ok, sheet} ->
        assign(socket, :bring, %{filename: filename, bytes: bytes, root: root, sheet: sheet})

      {:error, reason} ->
        socket
        |> assign(:bring, nil)
        |> put_flash(:error, "Could not read that archive: #{error_message(reason)}")
    end
  end

  # New pack is one act: its name and its first scroll's, written as the
  # write of that scroll's manifest under the new folder, refused under
  # `cyfr`, a pack already here or a name outside the grammar.
  defp save(socket, %{pack: nil} = editor, params) do
    pack = String.trim(params["pack"] || "")

    cond do
      not Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_-]*\z/, pack) ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "A pack's name is letters, digits, '_' and '-', starting with a letter or digit."
         )}

      Enum.any?(socket.assigns.packs, &(&1.name == pack)) ->
        {:noreply,
         put_flash(socket, :error, "A pack named #{pack} is already here: choose another name.")}

      true ->
        save(socket, %{editor | pack: pack}, params, :new_pack)
    end
  end

  defp save(socket, editor, params), do: save(socket, editor, params, :scroll)

  defp save(socket, editor, params, kind) do
    scroll = editor.scroll || String.trim(params["scroll"] || "")
    name = editor.pack <> ":" <> scroll
    action = if editor.scroll, do: "skill_update", else: "skill_create"

    args =
      Map.merge(%{"name" => name}, written(editor, params))

    args = if kind == :new_pack, do: Map.put(args, "new_pack", true), else: args
    args = if editor.scroll, do: Map.put(args, "expected_digest", editor.revision), else: args

    case call_aqua(socket.assigns.context, action, args) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:editor, nil)
         |> assign(:pack_open, editor.pack)
         |> reread_open()
         |> read_own()
         |> put_flash(:info, saved_words(kind, editor.pack, name))}

      {:error, {:conflict, _changed}} when editor.scroll != nil ->
        {:noreply, reopen(socket, editor)}

      {:error, reason} ->
        {:noreply,
         put_flash(socket, :error, "Could not keep that scroll: #{error_message(reason)}")}
    end
  end

  # The editor of a scroll as it was read: what it shows, and the version
  # it saves against (`content_digest`), which only opening the editor
  # again moves, never a reload of the section under it.
  defp editing(scroll),
    do: %{
      pack: scroll.pack,
      scroll: scroll.scroll,
      folder: scroll.folder,
      description: scroll.description,
      content: scroll.body,
      revision: scroll.content_digest
    }

  # What an Edit's fields are keyed by: the scroll and the version it
  # saves against, so the fields are new ones whenever the Edit shows
  # something read again.
  defp field_key(editor),
    do: :erlang.phash2({editor.pack, editor.scroll, editor[:revision]})

  # The scroll changed after the editor opened: the editor shows the
  # scroll its save names, as that name now resolves (an earlier scroll of
  # the name may have been added since), and says so; one that can no
  # longer be read is said.
  defp reopen(socket, editor) do
    ctx = socket.assigns.context

    with {:ok, named} <- Aqua.skill(ctx, editor.pack <> ":" <> editor.scroll),
         {:ok, now} <- Aqua.scroll_view(ctx, named.pack, named.folder) do
      socket
      |> assign(:scroll_open, now)
      |> assign(:editor, editing(now))
      |> assign(:edited, nil)
      |> put_flash(
        :error,
        "This scroll changed since you opened it. The form now shows it as it is; " <>
          "make your change again."
      )
    else
      {:error, reason} ->
        socket
        |> assign(:editor, nil)
        |> put_flash(:error, "Could not keep that scroll: #{error_message(reason)}")
    end
  end

  # The scroll an open Edit saves to, read again on a notice: its
  # revision now, or `:gone` once it can no longer be read.
  defp read_edited(%{assigns: %{editor: %{pack: pack, folder: folder}}} = socket) do
    case Aqua.scroll_view(socket.assigns.context, pack, folder) do
      {:ok, scroll} -> assign(socket, :edited, {:ok, scroll})
      {:error, _} -> assign(socket, :edited, :gone)
    end
  end

  defp read_edited(socket), do: socket

  # The open scroll read again after a save, so its Edit opens on what
  # was saved; one that can no longer be read closes. The scroll an Edit
  # saves to, read on this notice already, is not read twice.
  defp reread_open(
         %{
           assigns: %{
             scroll_open: %{pack: pack, folder: folder},
             editor: %{pack: pack, folder: folder},
             edited: edited
           }
         } = socket
       )
       when edited != nil do
    case edited do
      {:ok, scroll} -> assign(socket, :scroll_open, scroll)
      :gone -> assign(socket, :scroll_open, nil)
    end
  end

  defp reread_open(%{assigns: %{scroll_open: %{pack: pack, folder: folder}}} = socket) do
    case Aqua.scroll_view(socket.assigns.context, pack, folder) do
      {:ok, scroll} -> assign(socket, :scroll_open, scroll)
      {:error, _} -> assign(socket, :scroll_open, nil)
    end
  end

  defp reread_open(socket), do: socket

  # What an open Edit says of its scroll as a notice last read it: nothing
  # while it holds the revision the Edit saves against.
  defp edit_note(%{revision: revision}, {:ok, %{content_digest: now}}) when now != revision,
    do:
      "This scroll changed since you opened it. A save from this form is refused " <>
        "and shows the scroll as it is now."

  defp edit_note(%{scroll: scroll}, :gone) when is_binary(scroll),
    do:
      "This scroll was removed since you opened it, so a save from this form is refused. " <>
        "Your words stay here to copy."

  defp edit_note(_editor, _edited), do: nil

  # What a save writes: a new scroll its description and body; an edit
  # only the fields the person changed since the editor opened, over the
  # version it opened (a scroll changed since refuses it), so a field left
  # as it was is not written back as the browser gives it: a text area
  # answers its lines ended with LF whatever they were drawn with.
  defp written(%{scroll: nil}, params),
    do: %{"description" => params["description"], "content" => params["content"]}

  defp written(editor, params) do
    for {field, key} <- [{"description", :description}, {"content", :content}],
        is_binary(params[field]),
        as_sent(params[field]) != as_sent(Map.fetch!(editor, key)),
        into: %{},
        do: {field, params[field]}
  end

  defp as_sent(text), do: text |> String.replace("\r\n", "\n") |> String.replace("\r", "\n")

  defp saved_words(:new_pack, pack, name), do: "Made the pack #{pack} with the scroll #{name}."
  defp saved_words(:scroll, _pack, name), do: "Kept the scroll #{name}."

  # ============================================================================
  # What a card says
  # ============================================================================

  defp origin_words(%{origin: "cyfr"}), do: "CYFR"
  defp origin_words(%{origin: "own"}), do: "yours"

  defp origin_words(%{origin: "brought", source: source}) when is_binary(source),
    do: "an upload: #{source}"

  defp origin_words(%{origin: "brought"}), do: "an upload"
  defp origin_words(_pack), do: "unreadable"

  defp count(n, one, many), do: "#{n} #{if n == 1, do: one, else: many}"

  # What each program carries of a pack (the plan's table), said per card.
  defp carried_by(pack) do
    parts =
      pack.parts || %{agents: [], commands: [], hooks: [], servers: [], skills: [], unread: []}

    claude =
      ["scrolls"] ++
        if(parts.agents != [], do: ["agents"], else: []) ++
        if(parts.commands != [], do: ["commands"], else: []) ++
        if(parts.hooks != [], do: ["hooks"], else: []) ++
        if(parts.servers != [], do: ["MCP servers"], else: [])

    [
      {"Claude Code", Enum.join(claude, ", ")},
      {"Codex", "scrolls alone"},
      {"Other programs and API keys", "scrolls, read through Aqua"}
    ]
  end

  defp kept_any?(pack), do: Enum.any?(pack.scrolls, & &1.kept)

  defp download_href(athanor, pack),
    do:
      PrismWeb.Focus.path(
        athanor,
        "/scrolls/download/" <> URI.encode(pack, &URI.char_unreserved?/1)
      )

  defp change_words(:added), do: "added"
  defp change_words(:removed), do: "removed"
  defp change_words(:changed), do: "changed"

  # ============================================================================
  # Render
  # ============================================================================

  attr :pack, :map, required: true
  attr :myself, :any, required: true
  attr :athanor, :any, required: true
  attr :upload, :string, required: true

  defp actions(assigns) do
    ~H"""
    <details class="relative" id={"aqua-pack-menu-" <> @pack.name}>
      <summary class="cursor-pointer list-none rounded-md px-2 py-1 text-label text-text-secondary hover:bg-surface-overlay hover:text-text-primary">
        Actions ▾
      </summary>
      <div class="absolute right-0 z-10 mt-1 w-44 rounded-md border border-border-default bg-surface-base p-1 shadow-lg">
        <button
          :if={@pack.origin == "own"}
          type="button"
          phx-click="scroll_new"
          phx-target={@myself}
          phx-value-pack={@pack.name}
          class="block w-full rounded-full px-2 py-1 text-left text-label text-text-primary underline hover:bg-surface-overlay"
        >
          New scroll
        </button>
        <label
          :if={@pack.origin == "brought"}
          for={@upload}
          class="block w-full cursor-pointer rounded-md px-2 py-1 text-left text-label text-text-primary hover:bg-surface-overlay"
        >
          Add a newer file
        </label>
        <a
          href={download_href(@athanor, @pack.name)}
          download
          class="block w-full rounded-md px-2 py-1 text-left text-label text-text-primary underline hover:bg-surface-overlay"
        >
          Download
        </a>
        <button
          :if={@pack.origin in ["own", "brought"]}
          type="button"
          phx-click="ask_pack_remove"
          phx-target={@myself}
          phx-value-pack={@pack.name}
          class="block w-full rounded-full px-2 py-1 text-left text-label text-text-secondary hover:bg-error-surface hover:text-status-error"
        >
          Remove
        </button>
      </div>
    </details>
    """
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :trust, @trust)

    ~H"""
    <div id="aqua-scrolls-section" phx-target={@myself}>
      <.section_flash flash={@flash} target={@myself} />

      <PrismWeb.AquaLive.ToolsComponent.group
        group={@group}
        tools={@tools}
        target={@target}
        details_id="aqua-scrolls"
        sentence={Prima.Glossary.sentence(:scroll)}
        open={@editor != nil or @bring != nil or @offer_waiting}
      >
        <div class="space-y-2 px-3">
          <div class="flex flex-wrap items-center justify-between gap-2">
            <p class="text-label text-text-muted">
              {count(length(@packs), "pack", "packs")} of scrolls: each scroll is a way of working Aqua and your programs read when the task calls for it.
            </p>
            <div class="flex flex-wrap items-center gap-1">
              <form
                id="aqua-bring-form"
                phx-change="bring_validate"
                phx-submit="bring_read"
                phx-target={@myself}
                class="flex items-center gap-1"
              >
                <label
                  for={@uploads.pack.ref}
                  class="cursor-pointer rounded-md px-2 py-1 text-label text-text-primary hover:bg-surface-overlay hover:text-text-secondary"
                >
                  Bring in a pack
                </label>
                <.live_file_input upload={@uploads.pack} class="sr-only" />
                <button
                  :if={@uploads.pack.entries != []}
                  type="submit"
                  class="rounded-full bg-surface-overlay px-2 py-1 text-label text-text-primary hover:bg-surface-overlay"
                >
                  Read {hd(@uploads.pack.entries).client_name}
                </button>
              </form>
              <button
                :if={@editor == nil}
                type="button"
                phx-click="pack_new"
                phx-target={@myself}
                class="rounded-full px-2 py-1 text-label text-text-primary underline hover:bg-surface-overlay hover:text-text-secondary"
              >
                + New pack
              </button>
            </div>
          </div>

          <p :if={@offer_waiting} id="aqua-offer-waiting" class="text-label text-text-secondary">
            Fetching the offered pack from GitHub…
          </p>

          <%!-- The sheet: once for each pack, at bringing it in and at each update.
               Drawn, it opens its group, whose open or closed the browser
               otherwise keeps as the person left it, and takes focus, which
               brings it into view: an offer's Read its sheet lands on it. --%>
          <div
            :if={@bring}
            id="aqua-pack-sheet"
            tabindex="-1"
            phx-mounted={
              Phoenix.LiveView.JS.set_attribute({"open", "true"}, to: "#aqua-scrolls")
              |> Phoenix.LiveView.JS.focus()
            }
            class="space-y-2 rounded-md border border-status-warning bg-surface-base p-3"
          >
            <% sheet = @bring.sheet %>
            <form
              id="aqua-sheet-choose"
              phx-change="bring_choose"
              phx-target={@myself}
              class="space-y-2"
            >
              <div :if={length(sheet.candidates) > 1}>
                <label class="block text-label text-text-secondary">This archive holds more than one pack. Which one?</label>
                <select
                  name="folder"
                  class="w-full rounded-md border border-border-control bg-surface-raised px-2 py-1 text-label text-text-primary"
                >
                  <option
                    :for={c <- sheet.candidates}
                    value={c.folder}
                    selected={c.folder == sheet.folder}
                  >
                    {if c.folder == "", do: "(the archive's top)", else: c.folder}
                  </option>
                </select>
              </div>
              <div>
                <label class="block text-label text-text-secondary">Its name on CYFR</label>
                <input
                  type="text"
                  name="name"
                  value={sheet.name}
                  readonly={sheet.named_by_manifest}
                  class="w-full rounded-md border border-border-control bg-surface-raised px-2 py-1 font-mono text-label text-text-primary"
                />
                <p :if={sheet.named_by_manifest} class="text-label text-text-muted">
                  Its manifest names it, as Claude Code lists it.
                </p>
              </div>
            </form>
            <p class="text-label text-text-secondary">
              <span class="font-mono">{sheet.name}</span>
              <span :if={sheet.version}> · version {sheet.version}</span> · from {sheet.filename}
            </p>
            <ul class="space-y-0.5 text-label text-text-secondary">
              <li>
                {count(length(sheet.scrolls), "scroll", "scrolls")}: {Enum.map_join(
                  sheet.scrolls,
                  ", ",
                  & &1.scroll
                )}
              </li>
              <li>{count(sheet.scripts, "script", "scripts")}</li>
              <li :if={sheet.parts.hooks != []}>Hooks: {Enum.join(sheet.parts.hooks, ", ")}</li>
              <li :if={sheet.parts.agents != []}>Agents: {Enum.join(sheet.parts.agents, ", ")}</li>
              <li :if={sheet.parts.commands != []}>
                Commands: {Enum.join(sheet.parts.commands, ", ")}
              </li>
              <li id="aqua-sheet-servers">
                MCP servers it starts: {if sheet.parts.servers == [],
                  do: "none",
                  else: Enum.join(sheet.parts.servers, ", ")}
              </li>
              <li :if={sheet.parts.skills != []}>
                Skills beside its scrolls: {Enum.join(sheet.parts.skills, ", ")}
              </li>
              <li :for={key <- sheet.parts.unread} class="text-status-warning">
                This pack declares {key} CYFR could not read.
              </li>
            </ul>
            <div :if={sheet.update} id="aqua-sheet-update" class="text-label text-text-secondary">
              <p class="text-text-secondary">What this update changes, scripts and hooks first:</p>
              <p :if={sheet.update == []}>Nothing: the files are the ones you hold.</p>
              <ul>
                <li :for={c <- sheet.update} class="font-mono">{change_words(c.change)} {c.path}</li>
              </ul>
            </div>
            <p id="aqua-sheet-trust" class="text-label text-status-warning">{@trust}</p>
            <p :if={sheet.refusal} id="aqua-sheet-refusal" class="text-label text-status-error">
              {sheet.refusal}
            </p>
            <%!-- A press's refusal, said where the press was. --%>
            <p
              :if={@bring[:said]}
              role="alert"
              data-test="bring-said"
              class="text-label text-status-error wrap-anywhere"
            >
              {@bring.said}
            </p>
            <div class="flex items-center justify-end gap-2">
              <button
                type="button"
                phx-click="bring_cancel"
                phx-target={@myself}
                class="rounded-full px-3 py-1 text-label text-text-secondary hover:bg-surface-overlay"
              >
                Cancel
              </button>
              <button
                type="button"
                id="aqua-sheet-confirm"
                phx-click="bring_confirm"
                phx-target={@myself}
                disabled={sheet.refusal != nil}
                class="rounded-full bg-accent-primary px-3 py-1 text-label font-medium text-on-accent hover:bg-accent-hover disabled:opacity-40"
              >
                {if sheet.update, do: "Update", else: "Bring in"}
              </button>
            </div>
          </div>

          <form
            :if={@editor}
            id="aqua-scroll-editor"
            phx-submit="editor_save"
            phx-target={@myself}
            class="w-full space-y-2 rounded-md border border-border-default bg-surface-base p-3"
          >
            <input
              :if={@editor.pack == nil}
              type="text"
              name="pack"
              placeholder="pack-name"
              pattern="[A-Za-z0-9][A-Za-z0-9_-]*"
              required
              class="w-full rounded-md border border-border-control bg-surface-raised px-2 py-1 font-mono text-label text-text-primary placeholder-text-muted focus:border-border-focus"
            />
            <input
              :if={@editor.scroll == nil}
              type="text"
              name="scroll"
              placeholder={if @editor.pack == nil, do: "its-first-scroll", else: "scroll-name"}
              pattern="[A-Za-z0-9][A-Za-z0-9_-]*"
              required
              class="w-full rounded-md border border-border-control bg-surface-raised px-2 py-1 font-mono text-label text-text-primary placeholder-text-muted focus:border-border-focus"
            />
            <span :if={@editor.scroll} class="block font-mono text-label text-text-primary">
              {@editor.pack}:{@editor.scroll}
            </span>
            <span :if={@editor.pack && @editor.scroll == nil} class="block text-label text-text-muted">
              A new scroll in {@editor.pack}
            </span>
            <%!-- What the person types is the fields' own: a patch of this
                  section while the Edit is open leaves both as they are
                  (`phx-update="ignore"`), the one the cursor is not in too.
                  Their ids change with the scroll and the version the Edit
                  saves against, so an Edit opened again, on another scroll
                  or on a scroll read again after a refused save, shows what
                  was read. --%>
            <input
              id={"aqua-scroll-editor-description-#{field_key(@editor)}"}
              phx-update="ignore"
              type="text"
              name="description"
              value={@editor.description}
              placeholder="One line: when Aqua should read this"
              required
              class="w-full rounded-md border border-border-control bg-surface-raised px-2 py-1 text-label text-text-primary placeholder-text-muted focus:border-border-focus"
            />
            <textarea
              id={"aqua-scroll-editor-content-#{field_key(@editor)}"}
              phx-update="ignore"
              name="content"
              rows="10"
              required
              placeholder="The way of working, as instructions"
              class="w-full rounded-md border border-border-control bg-surface-raised px-3 py-2 font-mono text-label text-text-primary placeholder-text-muted focus:border-border-focus"
            >{@editor.content}</textarea>
            <p
              :for={note <- List.wrap(edit_note(@editor, @edited))}
              id="aqua-scroll-editor-note"
              role="status"
              class="text-label text-status-warning"
            >
              {note}
            </p>
            <div class="flex items-center justify-end gap-2">
              <button
                type="button"
                phx-click="editor_cancel"
                phx-target={@myself}
                class="rounded-full px-3 py-1 text-label text-text-secondary hover:bg-surface-overlay"
              >
                Cancel
              </button>
              <button
                type="submit"
                class="rounded-full bg-accent-primary px-3 py-1 text-label font-medium text-on-accent hover:bg-accent-hover"
              >
                {cond do
                  @editor.pack == nil -> "Make the pack"
                  @editor.scroll -> "Save"
                  true -> "Create"
                end}
              </button>
            </div>
          </form>

          <%!-- The packs as cards, as many columns as the section holds at
                15rem each, read from the section's width and not the
                window's: beside the open panel the section is narrow at
                any window. --%>
          <div class="grid grid-cols-[repeat(auto-fill,minmax(15rem,1fr))] gap-2">
            <div
              :for={pack <- @packs}
              id={"aqua-pack-" <> pack.name}
              class="space-y-1 rounded-md border border-border-default bg-surface-base p-2"
            >
              <div class="flex items-start justify-between gap-2">
                <button
                  type="button"
                  phx-click="pack_open"
                  phx-target={@myself}
                  phx-value-pack={pack.name}
                  class="min-w-0 flex-1 text-left"
                >
                  <span
                    data-test="pack-name"
                    class="font-mono text-label text-text-primary wrap-anywhere"
                  >
                    {pack.name}
                  </span>
                  <span class="block text-label text-text-muted">
                    {origin_words(pack)}<span :if={pack.version}> · version {pack.version}</span>
                    · {count(length(pack.scrolls), "scroll", "scrolls")}
                  </span>
                </button>
                <div class="flex shrink-0 items-center gap-1">
                  <button
                    type="button"
                    role="switch"
                    aria-checked={to_string(pack.on)}
                    aria-label={"Switch " <> pack.name <> if(pack.on, do: " off", else: " on")}
                    phx-click="pack_switch"
                    phx-target={@myself}
                    phx-value-pack={pack.name}
                    phx-value-on={to_string(not pack.on)}
                    class={[
                      "rounded-md px-2 py-0.5 text-label font-medium",
                      if(pack.on,
                        do: "bg-work-surface text-status-success",
                        else: "bg-surface-overlay text-text-secondary"
                      )
                    ]}
                  >
                    {if pack.on, do: "On", else: "Off"}
                  </button>
                  <.actions
                    pack={pack}
                    myself={@myself}
                    athanor={@athanor}
                    upload={@uploads.pack.ref}
                  />
                </div>
              </div>
              <p :if={pack.past} class="text-label text-status-warning">
                No program uses this pack: {pack.past}.
              </p>
              <dl
                :if={@pack_open == pack.name}
                class="grid grid-cols-1 gap-x-2 text-label sm:grid-cols-[auto_1fr]"
              >
                <%= for {who, what} <- carried_by(pack) do %>
                  <dt class="text-text-muted">{who}</dt>
                  <dd class="text-text-secondary">{what}</dd>
                <% end %>
              </dl>
              <p :if={@pack_open == pack.name and kept_any?(pack)} class="text-label text-text-muted">
                Some scrolls here are used when named: Claude Code keeps it from the model; Codex shows the model every skill of a pack.
              </p>
              <p
                :if={@pack_open == pack.name and pack.origin != "own"}
                class="text-label text-text-muted"
              >
                In the sessions CYFR starts, Claude Code loads this pack in place of a plugin of yours named {pack.name}.
              </p>
              <p
                :if={(@pack_open == pack.name and pack.parts) && pack.parts.servers != []}
                class="text-label text-text-muted"
              >
                MCP servers it starts: {Enum.join(pack.parts.servers, ", ")}
              </p>
              <p
                :for={key <- (@pack_open == pack.name && pack.parts && pack.parts.unread) || []}
                class="text-label text-status-warning"
              >
                This pack declares {key} CYFR could not read.
              </p>
              <ul :if={@pack_open == pack.name} class="divide-y divide-border-default">
                <li :for={scroll <- pack.scrolls} class="py-1">
                  <button
                    type="button"
                    phx-click="scroll_open"
                    phx-target={@myself}
                    phx-value-pack={pack.name}
                    phx-value-folder={scroll.folder}
                    class="text-left text-label text-text-secondary hover:text-text-primary"
                  >
                    <span class="font-mono">{scroll.name}</span>
                    <span :if={scroll.description != ""} class="ml-2 text-text-muted">{scroll.description}</span>
                  </button>
                  <p
                    :if={scroll.kept}
                    id={"aqua-scroll-kept-" <> pack.name <> "-" <> scroll.folder}
                    class="text-label text-text-muted"
                  >
                    used when named
                  </p>
                  <p :if={scroll.shadowed} class="text-label text-status-warning">
                    Not used: an earlier scroll of this pack has the name {scroll.scroll}.
                  </p>
                  <p
                    :if={not scroll.carried and not scroll.shadowed and is_nil(pack.past)}
                    id={"aqua-scroll-too-large-" <> pack.name <> "-" <> scroll.folder}
                    class="text-label text-status-warning"
                  >
                    Aqua does not use this scroll: a scroll, its files' names with it, holds at most {Aqua.skill_bound().bytes} bytes and its description at most {Aqua.skill_bound().description} characters.
                  </p>
                </li>
              </ul>
            </div>
          </div>

          <div
            :if={@scroll_open}
            id="aqua-scroll-open"
            class="w-full space-y-1 rounded-md border border-border-default bg-surface-base p-3"
          >
            <div class="flex flex-wrap items-center justify-between gap-2">
              <span class="font-mono text-label text-text-primary">{@scroll_open.name}</span>
              <div class="flex shrink-0 items-center gap-1">
                <%!-- A scroll an earlier one shadows shares its name, which
                      names the earlier one to the owner: it offers no Edit
                      and no Delete. --%>
                <button
                  :if={@scroll_open.origin == "own" and not @scroll_open.shadowed}
                  type="button"
                  phx-click="scroll_edit"
                  phx-target={@myself}
                  class="rounded-full px-2 py-1 text-label text-text-primary underline hover:bg-surface-overlay hover:text-text-secondary"
                >
                  Edit
                </button>
                <button
                  :if={@scroll_open.origin == "own" and not @scroll_open.shadowed}
                  type="button"
                  phx-click="ask_scroll_delete"
                  phx-target={@myself}
                  phx-value-name={@scroll_open.name}
                  class="rounded-full px-2 py-1 text-label text-text-muted hover:bg-error-surface hover:text-status-error"
                >
                  Delete
                </button>
                <button
                  :if={@scroll_open.origin != "own"}
                  type="button"
                  phx-click="scroll_copy"
                  phx-target={@myself}
                  phx-value-name={@scroll_open.name}
                  class="rounded-full px-2 py-1 text-label text-text-primary underline hover:bg-surface-overlay hover:text-text-secondary"
                >
                  Copy to my pack
                </button>
                <button
                  type="button"
                  phx-click="scroll_close"
                  phx-target={@myself}
                  class="px-1 text-text-muted hover:text-text-secondary"
                  aria-label="Close"
                >
                  ×
                </button>
              </div>
            </div>
            <p :if={@scroll_open.kept} class="text-label text-text-muted">used when named</p>
            <p
              :if={@scroll_open.origin == "own" and @scroll_open.shadowed}
              class="text-label text-status-warning"
            >
              Another scroll of that name comes first; Files can still remove it.
            </p>
            <pre class="whitespace-pre-wrap font-mono text-label text-text-secondary">{@scroll_open.body}</pre>
            <ul :if={@scroll_open.files != []} class="text-label text-text-muted">
              <li :for={file <- @scroll_open.files} class="font-mono">
                {file.path}<span :if={file.runs} class="ml-1 text-status-success">· runs</span>
              </li>
            </ul>
          </div>
        </div>
      </PrismWeb.AquaLive.ToolsComponent.group>
    </div>
    """
  end
end
