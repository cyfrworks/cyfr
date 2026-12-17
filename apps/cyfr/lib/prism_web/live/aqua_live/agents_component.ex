# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AquaLive.AgentsComponent do
  @moduledoc """
  The soul and its crew, drawn as the page's header, the crew's rows and
  the panel of what Aqua may use; its root lays them into the page's
  grid. The soul has a prompt and the tools every crew member is offered
  too, and runs on the crew member whose row bears "Aqua runs on", chosen
  with another row's "Run Aqua on", whose brain, model and options it
  takes; while that member does not stand, the header says why in the
  sentence Aqua's turn is refused with. Choosing Aqua's member, making a
  member or picking its brain or model asks nothing, and a member is
  ready once its brain is connected. A crew member has a brain, what it
  is good at and what to avoid, and no prompt: CYFR briefs it and the job says what to
  do. A crew member whose file still holds a prompt is
  refused, and the sentence that says what to change stands in place of
  its card.
  An editor is what a press opens: New crew member, or Edit on a row for
  what the member runs on, its model, effort and access. A row shows the
  program or key and the model the file holds, the model by the name last
  known for it and by its id while none is known, and asks nothing to
  show them.
  A crew member is made in the one form (`member_form/1`), at the foot of
  the crew, closed again once Make wrote the member: the name the
  person gives it, the program or key it runs on (`brains/4`), a model
  that one lists, each option it declares for that model, a program's
  access, and what it is good at and should avoid. CYFR names no member.
  A card's editor offers the same. Another program or key chosen there is
  asked for its list and writes nothing until a model of it is picked,
  which moves the member in one write that takes off each option that
  model does not list.
  Each key's models come from the model catalogue and its options from
  the brain's own `describe` (`Aqua.brain_options/2`), read for an open
  editor and for the model picked in the form; a program's editor offers
  what its program lists when asked (`Aqua.program_listing/2`): its
  models, the efforts of the one chosen, and its access choices in the
  driver's words. Access, in the form, the editor and on a closed card,
  shows only while the driver lists two or more choices: one tells a
  person nothing, and a form that shows none sends none, so the driver
  runs its first. A member's stored access is kept.

  A write is decided on the member as it is stored then, read at the
  write, and on a list asked in this opening of its editor. The model and
  the options that list allows are checked together and written
  together. An earlier opening's list names what is shown and authorizes
  nothing, and neither does an ask pending or failed: the edit is refused
  with Try again, and what is stored stands.

  A row reads Ready only for a key whose models answered or a program the
  page's ask found signed in (`known/3`). It offers Sign in while that ask
  found its program signed out, and Set up while the athanor has no row
  of its program's name, each opening the page's Set up window
  (`PrismWeb.SetUpComponent`). What a press caused is said beside its
  button (`say/4`). Every write goes
  through the `aqua` tool, the gate every writer of an agent file goes
  through; a write that changes a file's provenance asks the page to
  re-read it (`{:refresh, :agents}`), since the chips and the removal
  verbs come off that read.

  What Aqua and every crew member may use is one panel in groups
  (`PrismWeb.AquaLive.Catalog.groups/5`): each of CYFR's tool families,
  Search, Scrolls (`ScrollsComponent`, rendered inside its
  group) and each MCP server of the athanor. A switch, an entry's or a
  group's, carries the state the person chose and writes only keys this
  page lists for the athanor and the list can hold, a group's in one
  `update`. The page renders the block from what CYFR holds and asks
  nobody for it: the servers' names come from their rows
  (`connections.list`, and the `mcp` rows of `programs.list`); after the render each server that is on is asked
  once what it offers (`Aqua.offerings/3`), and its group fills in when
  its own answer comes. Why a turn would not hand each entry is judged
  from the answers held, again after every write of the list. The
  Browser group's switch is the person's browser setting, read and written through the `browser` tool
  as the person: the browser's own actions follow it, so the group leaves
  them out. While either of Aqua's browsers, the person's or the second
  for work kept apart, is not added, the group offers to add it on the
  Programs page, where its definition is confirmed as any program's is.

  After them stand the person's two canvas settings, the layout's
  `daily`, the canvas of the daily thread, and `workspace`, the canvas of
  each workspace thread whose own row names none. Each lists every canvas
  installed in the athanor, of any publisher, and says of a named one
  that is not installed that it is not. A pick reads the layout through
  the `layout` tool as the person and edits it with that one key
  replaced; an edit over a layout published since is read and made once
  more. Below them, each canvas CYFR ships that the athanor lacks has
  Install, and one it holds only older has Update, each the Compendium
  page's pull (`entry.pull`) of the version the row names; the settings
  then offer it, and picking it is the person's own act.
  `?canvases=1` opens the page with the two settings open.
  """

  use PrismWeb, :live_component

  import PrismWeb.AquaLive.Section

  alias Phoenix.LiveView.JS
  alias PrismWeb.AquaLive.Catalog

  # `field` names exactly what the forms edit — never an arbitrary map key.
  # An unconstrained key could name an action of its own or write any
  # field, the system prompt included, from an event the templates never
  # send.
  @editable_fields ~w(title description avoid)

  @not_connected "That program or key is not connected here."
  @not_offered "That program or key does not offer what was chosen — choose again."
  @unlisted "Its list of choices did not come, so nothing was changed. Try again."

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:loaded, false)
     |> assign(:agents, [])
     |> assign(:soul, nil)
     |> assign(:agents_unread, nil)
     |> assign(:crew, [])
     |> assign(:refused, [])
     |> assign(:tool_actions, nil)
     |> assign(:servers, [])
     # Each MCP server's own answer as it came (its listing, or :silent),
     # the servers asked and not yet answered, and why a turn would not
     # hand each entry of the list, judged from the answers held.
     |> assign(:answers, %{})
     |> assign(:asking, MapSet.new())
     # The person's answers that stand for Aqua's own tools, or :unread.
     |> assign(:kept_answers, [])
     |> assign(:judgement, nil)
     |> assign(:browser, nil)
     |> assign(:canvases, nil)
     |> assign(:canvases_asked, false)
     # The ref of the canvas pull running, Install's or Update's.
     |> assign(:pulling, nil)
     |> assign(:model_status, %{})
     |> assign(:brain_options, %{})
     # What the form that makes a crew member holds, as its last change
     # sent it, once a press opened it: the options of a model picked on a
     # key are read with the open editors'.
     |> assign(:making, false)
     |> assign(:draft, %{})
     # The editors a press opened, by member: each with the program or key
     # chosen in it to move the member to (`to`, or nil) and the programs
     # this opening asked, whose lists alone authorize its writes.
     |> assign(:editing, %{})
     |> assign(:standing, [])
     |> assign(:program_listings, %{})
     |> assign(:program_accounts, %{})
     |> assign(:installing, nil)
     # What each press said, by the place beside the button that caused
     # it (`say/4`), and why each crew member on a key cannot work, as the
     # page's key rows read it.
     |> assign(:said, %{})
     |> assign(:down, %{})
     |> assign(:editor_editing_prompt, nil)
     |> assign(:editor_prompt_content, "")
     |> assign(:editor_prompt_digest, nil)}
  end

  @impl true
  # The install this section is showing ended — the parent says so when the
  # fetch answers, landed or refused. Named by its ref, because an ordinary
  # section reload (an edit, a member created) must not re-enable a button
  # whose download is still running and invite a second one.
  def update(%{installed: ref, said: said}, socket) do
    socket = update(socket, :said, &Map.put(&1, {:install, ref}, said))

    {:ok,
     if(socket.assigns.installing == ref,
       do: assign(socket, :installing, nil),
       else: socket
     )}
  end

  def update(%{load: true} = assigns, socket) do
    socket = assign(socket, Map.delete(assigns, :load))

    {:noreply, socket} =
      CyfrWeb.ContextGuard.guard(
        socket,
        &{:noreply, &1 |> load_agents() |> assign(:loaded, true)}
      )

    {:ok, socket}
  end

  # One MCP server's own answer, as it lands (`ask_servers/1`), in the
  # focus it was asked in.
  def update(%{offered: {tag, name, listing}}, socket) do
    {:noreply, socket} =
      CyfrWeb.ContextGuard.deliver(socket, tag, fn socket ->
        CyfrWeb.ContextGuard.guard(socket, &{:noreply, &1 |> answered(name, listing) |> judge()})
      end)

    {:ok, socket}
  end

  # The athanor's servers moved (`Cyfr.Bus.Connections`,
  # `Cyfr.Bus.ProgramRows`): their rows are read again and a server added
  # since is asked; before the first load there is nothing to read again.
  def update(%{servers_moved: true}, %{assigns: %{loaded: true}} = socket) do
    {:noreply, socket} =
      CyfrWeb.ContextGuard.guard(socket, fn socket ->
        {:noreply,
         socket
         |> assign(:servers, mcp_servers(socket.assigns.context))
         |> settle_answers()
         |> ask_servers()
         |> judge()}
      end)

    {:ok, socket}
  end

  def update(%{servers_moved: true}, socket), do: {:ok, socket}

  # The ask card's yes (`PrismWeb.SystemLayer.ask/3`): the act it named.
  def update(%{asked: {event, params}}, socket) do
    {:noreply, socket} = handle_event(event, params, socket)
    {:ok, socket}
  end

  def update(assigns, socket), do: {:ok, assign(socket, assigns)}

  @impl true
  # Installing a model reagent is an OCI fetch that can take seconds, so it
  # runs as a supervised task and answers into the page's mailbox — never
  # inline in the click, which would hold the LiveView. It runs to its end
  # (`PrismWeb.Ops.run_to_end/2`).
  def handle_event("install_brain", %{"ref" => ref}, socket) when is_binary(ref) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      ctx = socket.assigns.context
      tag = CyfrWeb.ContextGuard.capture(ctx)
      lv = self()
      logger_metadata = Prima.LoggerContext.capture()

      Task.Supervisor.start_child(Prism.TaskSupervisor, fn ->
        Prima.LoggerContext.restore(logger_metadata)

        result =
          PrismWeb.Ops.run_to_end(ctx.instance, fn ->
            PrismWeb.Ops.call_tool(ctx, "entry.pull", %{"reference" => ref})
          end)

        send(lv, {:brain_installed, tag, ref, result})
      end)

      {:noreply, assign(socket, :installing, ref)}
    end)
  end

  # New crew member: the form is open, and a program it already names is
  # asked for its list.
  def handle_event("new_member", _params, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      ask_chosen(socket.assigns.draft["brain"])
      {:noreply, assign(socket, :making, true)}
    end)
  end

  # Edit, and Change on a card greyed for a sign-out.
  def handle_event("open_editor", %{"name" => name}, socket) when is_binary(name) do
    CyfrWeb.ContextGuard.guard(socket, &{:noreply, open_editor(&1, name)})
  end

  def handle_event("close_editor", %{"name" => name}, socket),
    do: {:noreply, update(socket, :editing, &Map.delete(&1, name))}

  # Try again, the opening's own ask in the editor it was pressed in.
  def handle_event("list_again", %{"program" => program} = params, socket)
      when is_binary(program) and program != "" do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      send(self(), {:ask_programs, [program]})
      name = params["member"]

      socket =
        case socket.assigns.editing[name] do
          %{asked: asked} = editor ->
            update(socket, :editing, &Map.put(&1, name, %{editor | asked: [program | asked]}))

          nil ->
            socket
        end

      {:noreply, socket}
    end)
  end

  # The form that makes a crew member changed: what it holds is kept, so a
  # render shows it again. Another program or key lists other models and
  # options, so the model and the options chosen are dropped with the one
  # they were chosen on, and a program chosen is asked for its list; a
  # program's other model drops an option it does not list; a model picked
  # on a key has its options read from the key's own `describe`.
  def handle_event("draft_member", params, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      was = socket.assigns.draft
      draft = Map.take(params, ~w(name brain model options description avoid))

      draft =
        cond do
          draft["brain"] != was["brain"] ->
            ask_chosen(draft["brain"])
            Map.merge(draft, %{"model" => "", "options" => %{}})

          draft["model"] != was["model"] ->
            kept_options(draft, socket.assigns.program_listings)

          true ->
            draft
        end

      socket = assign(socket, :draft, draft)

      if picked(draft) == picked(was),
        do: {:noreply, socket},
        else:
          {:noreply,
           load_brain_options(socket, socket.assigns.agents, socket.assigns.model_status)}
    end)
  end

  # Make: the member written once, under the name the person gave it (a
  # name a member holds already is refused as a member that exists), on
  # the program or key chosen, with a model that one lists and each option
  # picked from that one's own listing and what the person wrote it is
  # good at and should avoid. Making one asks nothing. Each option must
  # be one the brain declares for that model, cast to its kind and checked
  # as a turn checks the options a member sets
  # (`Prima.Model.check_chat_request/2`): an effort another model offered,
  # an access its program does not list, or one asked before the brain's
  # own choices answered, writes nothing, and the form then shows the
  # brain's own choices.
  def handle_event("make_member", params, socket) do
    name = String.trim(params["name"] || "")
    brain = params["brain"] || ""
    model = params["model"] || ""

    cond do
      name == "" ->
        {:noreply, say(socket, "new_member", :error, "Give the crew member a name first.")}

      brain == "" ->
        {:noreply, say(socket, "new_member", :error, "Choose a program or key first.")}

      model == "" ->
        {:noreply, say(socket, "new_member", :error, "Choose a model first.")}

      true ->
        CyfrWeb.ContextGuard.guard(socket, &make(&1, name, brain, model, params))
    end
  end

  # Another program or key chosen in an editor: a program is asked for its
  # list, and nothing is written until a model of it is picked. One that
  # is not connected here is not chosen.
  def handle_event("editor_set_harness", %{"name" => name, "harness" => harness}, socket)
      when is_binary(harness) and harness != "" do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      stored? = harness == harness_of(member(socket, name))

      # Back to what the member is on moves nothing, so needs no connection.
      if stored? or match?({:ok, _named}, named(harness, socket)) do
        ask_chosen(harness)
        editor = Map.get(socket.assigns.editing, name, %{to: nil, asked: []})

        asked =
          case harness do
            "program:" <> program -> [program | editor.asked]
            _key -> editor.asked
          end

        editor = %{to: if(stored?, do: nil, else: harness), asked: asked}
        {:noreply, update(socket, :editing, &Map.put(&1, name, editor))}
      else
        send(self(), {:refresh, :setup})
        {:noreply, say(socket, {:member, name}, :error, @not_connected)}
      end
    end)
  end

  def handle_event("editor_set_harness", _params, socket), do: {:noreply, socket}

  def handle_event(
        "editor_update_field",
        %{"name" => name, "field" => field, "value" => value},
        socket
      )
      when field in @editable_fields do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      args = Map.merge(%{field => value}, %{"name" => name})

      case call_aqua(socket.assigns.context, "update", args) do
        {:ok, _} ->
          send(self(), {:refresh, :agents})
          {:noreply, socket}

        {:error, reason} ->
          {:noreply,
           say(socket, {:member, name}, :error, "Update failed: #{error_message(reason)}")}
      end
    end)
  end

  def handle_event("editor_update_field", _params, socket), do: {:noreply, socket}

  # The tool owns the disposition: a member this athanor made is deleted, an
  # edited copy of a shipped one is restored. The card offers the verb
  # only where one of those applies (`removal/1`), asked first on the
  # system layer's card.
  def handle_event("ask_removal", %{"name" => name}, socket) do
    case removal(member(socket, name)) do
      {_button, :reset, event} ->
        {:noreply,
         PrismWeb.AquaLive.RestoreComponent.ask_reset(socket, %{"name" => name},
           title: name,
           label: "Revert to shipped",
           event: event,
           params: %{"name" => name},
           failed: &say(&1, {:member, name}, :error, &2)
         )}

      {_button, ask, event} ->
        {:noreply,
         PrismWeb.SystemLayer.ask(
           socket,
           Map.merge(ask.(name), %{event: event, params: %{"name" => name}})
         )}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("editor_delete", %{"name" => name}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case call_aqua(socket.assigns.context, "delete", %{"name" => name}) do
        {:ok, %{deleted: deleted}} ->
          send(self(), {:refresh, :agents})
          {:noreply, say(socket, "crew", :info, "Deleted the crew member '#{deleted}'.")}

        {:error, reason} ->
          {:noreply,
           say(socket, {:member, name}, :error, "Delete failed: #{error_message(reason)}")}
      end
    end)
  end

  def handle_event("editor_revert", %{"name" => name} = params, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      args = %{"name" => name, "shown" => params["shown"]}

      case call_aqua(socket.assigns.context, "reset", args) do
        {:ok, %{reverted: reverted, kept: kept}} ->
          send(self(), {:refresh, :agents})

          {:noreply,
           say(
             socket,
             {:member, name},
             :info,
             "Restored to what ships: #{paths_or_nothing(reverted)}. Kept: #{paths_or_nothing(kept)}."
           )}

        {:error, reason} ->
          {:noreply,
           say(socket, {:member, name}, :error, "Revert failed: #{error_message(reason)}")}
      end
    end)
  end

  # Taking a crew member out of the crew — and putting it back — without
  # touching its file's content. This is how a shipped member is set
  # aside, since the athanor does not own it and cannot delete it.
  def handle_event("editor_set_disabled", %{"name" => name, "disabled" => flag}, socket)
      when flag in ["true", "false"] do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      disabled? = flag == "true"

      case call_aqua(socket.assigns.context, "update", %{
             "name" => name,
             "disabled" => disabled?
           }) do
        {:ok, _} ->
          send(self(), {:refresh, :agents})
          verb = if disabled?, do: "Disabled", else: "Enabled"
          {:noreply, say(socket, {:member, name}, :info, "#{verb} the crew member '#{name}'.")}

        {:error, reason} ->
          {:noreply,
           say(socket, {:member, name}, :error, "Update failed: #{error_message(reason)}")}
      end
    end)
  end

  # One entry's switch, set to what the person chose: on adds its key to
  # the list as it stands when the write lands, off takes it off, so a
  # switch pressed in two tabs means the same in both. Only a key this
  # page lists for the athanor is written; any other changes nothing.
  def handle_event(
        "editor_toggle_capability",
        %{"name" => name, "key" => key, "on" => on},
        socket
      )
      when is_binary(key) and on in ["true", "false"] do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      if key in shown_keys(socket.assigns),
        do: write_tools(socket, name, on, [key]),
        else: {:noreply, socket}
    end)
  end

  # A group's switch, set to what the person chose: on adds every key the
  # group can set, off takes them all off, in one `update`.
  def handle_event("group_toggle", %{"group" => id, "on" => on}, socket)
      when is_binary(id) and on in ["true", "false"] do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case shown_group(socket, id) do
        %{keys: [_ | _] = keys} -> write_tools(socket, "aqua", on, keys)
        _nothing_to_set -> {:noreply, socket}
      end
    end)
  end

  # The soul's tools mode, set to what the person chose: automatic, or
  # manual, which asks the person before each tool call.
  def handle_event("tools_mode_set", %{"mode" => mode}, socket)
      when mode in ["automatic", "manual"] do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case socket.assigns.soul do
        %{"name" => name} ->
          update_agent(socket, name, %{"tools_mode" => mode}, fn socket ->
            update(socket, :soul, &Map.put(&1, "tools_mode", mode))
          end)

        nil ->
          {:noreply, socket}
      end
    end)
  end

  # An answer that stands for one of Aqua's tools, taken back: the next
  # call of it asks, as a first one does.
  def handle_event("answer_forget", %{"id" => id}, socket) when is_binary(id) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case PrismWeb.Ops.call_tool(socket.assigns.context, "question.forget", %{"id" => id}) do
        {:ok, _gone} ->
          {:noreply, read_answers(socket)}

        {:error, reason} ->
          {:noreply,
           socket
           |> read_answers()
           |> say(:may_use, :error, PrismWeb.Ops.error_message(reason))}
      end
    end)
  end

  # Read the servers' rows again and ask each MCP server that is on and
  # has not answered, the ones that were silent among them; one already
  # being asked is not asked twice.
  def handle_event("offerings_again", _params, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      {:noreply,
       socket
       |> assign(:servers, mcp_servers(socket.assigns.context))
       |> update(:answers, &Map.reject(&1, fn {_name, answer} -> answer == :silent end))
       |> settle_answers()
       |> ask_servers()
       |> judge()}
    end)
  end

  # The person's browser setting, set through the gate as the person:
  # turning it on or off on this page is their own act, which asks
  # nothing more.
  # The Browser group's switch is the setting and the group's keys
  # together, so a group switched off has none of its entries on.
  def handle_event("browser_set", %{"on" => on}, socket) when on in ["true", "false"] do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      ctx = socket.assigns.context
      action = if on == "true", do: "browser.turn_on", else: "browser.turn_off"

      case PrismWeb.Ops.call_tool(ctx, action, %{}) do
        {:ok, _set} ->
          socket = assign(socket, :browser, browser_status(ctx))

          case shown_group(socket, "family-browser") do
            %{keys: [_ | _] = keys} -> write_tools(socket, "aqua", on, keys)
            _no_keys -> {:noreply, socket}
          end

        {:error, reason} ->
          {:noreply, say(socket, :may_use, :error, Sanctum.Refusals.render(reason))}
      end
    end)
  end

  # One of the two canvas settings, the daily thread's canvas or the
  # default for workspace threads, picked among the installed canvases
  # and written into the person's layout through the gate as the person:
  # the layout is read at the pick and the one key replaced, so the other
  # key and the daily thread's apps are written as they stand.
  def handle_event("canvas_set", %{"key" => key, "ref" => ref}, socket)
      when key in ["daily", "workspace"] and is_binary(ref) and ref != "" do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      ctx = socket.assigns.context

      socket =
        case write_canvas(ctx, key, ref, 2) do
          :ok -> socket
          {:error, reason} -> say(socket, :may_use, :error, Sanctum.Refusals.render(reason))
        end

      {:noreply, assign(socket, :canvases, read_canvases(ctx))}
    end)
  end

  # Install or Update on a canvas CYFR ships: the pull the Compendium
  # page's button runs (`entry.pull`), as the person, off the event and
  # run to its end. Only a ref the settings offer when the press arrives
  # is pulled, read again here and not taken from the button: a pushed
  # ref of no shipped canvas, of another publisher or of a version already
  # held pulls nothing. One pull at a time; a press while one runs does
  # nothing. The page hears no entry change, so a press on a row whose
  # canvas landed another way (Aqua, another tab, the Compendium page)
  # reads the settings again: the row goes and the canvas is a choice.
  # The setting offers the canvas once it lands, and choosing it is the
  # person's own pick.
  def handle_event("canvas_pull", %{"ref" => ref}, socket) when is_binary(ref) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      ctx = socket.assigns.context

      offered? =
        Enum.any?(
          canvas_offers(ctx, Prism.TinctureRegistry.list_tinctures(ctx)),
          &(&1.ref == ref)
        )

      cond do
        not offered? ->
          {:noreply, assign(socket, :canvases, read_canvases(ctx))}

        socket.assigns.pulling ->
          {:noreply, socket}

        true ->
          tag = CyfrWeb.ContextGuard.capture(ctx)

          {:noreply,
           socket
           |> assign(:pulling, ref)
           |> update(:said, &(&1 |> Map.delete({:canvas, ref}) |> Map.delete(:canvas_pulled)))
           |> start_async(
             :canvas_pull,
             fn ->
               {tag, ref,
                PrismWeb.Ops.run_to_end(ctx.instance, fn ->
                  PrismWeb.Ops.call_tool(ctx, "entry.pull", %{"reference" => ref})
                end)}
             end,
             supervisor: Prism.TaskSupervisor
           )}
      end
    end)
  end

  # The editor opens on the soul's prompt as it is now, with the digest
  # `get` names for it, so a save over a prompt changed elsewhere since is
  # refused as a conflict. Only the soul has a prompt.
  def handle_event("editor_edit_prompt", %{"name" => name}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case call_aqua(socket.assigns.context, "get", %{"name" => name}) do
        {:ok, agent} ->
          # "Prompt saved." speaks of the save before: an editor opened
          # again is a new one.
          {:noreply,
           socket
           |> update(:said, &Map.delete(&1, :prompt_saved))
           |> assign(:editor_editing_prompt, name)
           |> assign(:editor_prompt_content, agent.content)
           |> assign(:editor_prompt_digest, agent[:content_digest])}

        {:error, reason} ->
          {:noreply,
           say(socket, :prompt, :error, "Could not open the prompt: #{error_message(reason)}")}
      end
    end)
  end

  def handle_event("editor_cancel_prompt", _params, socket) do
    {:noreply, assign(socket, :editor_editing_prompt, nil)}
  end

  def handle_event("editor_save_prompt", %{"content" => content}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      name = socket.assigns.editor_editing_prompt

      # The digest names the version this editor opened: a save over a
      # prompt changed elsewhere since is refused as a conflict, and
      # the editor stays open with the draft.
      case call_aqua(socket.assigns.context, "update", %{
             "name" => name,
             "content" => content,
             "expected_digest" => socket.assigns.editor_prompt_digest
           }) do
        {:ok, _} ->
          send(self(), {:refresh, :agents})

          {:noreply,
           socket
           |> assign(:editor_editing_prompt, nil)
           |> say(:prompt_saved, :ok, "Prompt saved.")}

        {:error, reason} ->
          {:noreply, say(socket, :prompt_save, :error, "Save failed: #{error_message(reason)}")}
      end
    end)
  end

  # The crew member Aqua runs on, or none: choosing asks nothing.
  def handle_event("editor_set_member", %{"member" => value}, socket) when is_binary(value) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      member = if value == "", do: nil, else: value

      result =
        call_aqua(socket.assigns.context, "update", %{
          "name" => Prima.AgentRef.soul_name(),
          "member" => member
        })

      send(self(), {:refresh, :agents})

      case result do
        {:ok, _} ->
          {:noreply, socket}

        {:error, reason} ->
          {:noreply,
           say(socket, {:member, value}, :error, "Update failed: #{error_message(reason)}")}
      end
    end)
  end

  # A model picked is one the program or key lists. A program's pick
  # names its whole brain, the program its form showed (the form's own
  # field, not the page's copy of the member, which may have moved since),
  # beside the model, so the member is left on the brain and model the
  # person saw and chose, and an option that model does not list is taken
  # off in the same write (`moved/4`).
  def handle_event(
        "editor_set_model",
        %{"name" => name, "brain" => "program", "program" => program, "value" => value},
        socket
      )
      when is_binary(program) and program != "" and value != "-" do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      model = if value == "", do: nil, else: value
      {:noreply, set_model(socket, name, "program:" <> program, model)}
    end)
  end

  # A program's pick that names no program, or no model yet, is no pick:
  # it never reaches the picker below, where its value would read as
  # another brain's.
  def handle_event("editor_set_model", %{"brain" => "program"}, socket), do: {:noreply, socket}

  # A key's model chosen in a member's editor.
  def handle_event("editor_set_model", %{"name" => name, "value" => value}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case Catalog.decode_model_choice(value) do
        {:model, provider, model} ->
          {:noreply, set_model(socket, name, "reagent:" <> provider, model)}

        :noop ->
          {:noreply, socket}
      end
    end)
  end

  # One brain option set, or taken off (an empty value: the brain's own
  # default). The member is read as it is stored, the value checked
  # against what the opening's list, or the brain's `describe`, declares
  # for that model and cast to its kind, never the wire's word, and the
  # two written together: the brain and model read with a one-option patch
  # the `aqua` door applies under its lock, so an edit of another option
  # made elsewhere at the same moment is kept.
  def handle_event(
        "editor_set_option",
        %{"name" => name, "option" => option, "value" => value},
        socket
      ) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      ctx = socket.assigns.context

      result =
        with {:ok, stored} <- stored_member(ctx, name),
             {:ok, cast} <- cast_option(declared_option(socket, name, stored, option), value) do
          call_aqua(ctx, "update", %{
            "name" => name,
            "program" => stored["program"],
            "brain_ref" => stored["brain_ref"],
            "model" => stored["model"],
            "options_patch" => %{option => cast}
          })
        end

      send(self(), {:refresh, :agents})

      case result do
        {:ok, _written} ->
          {:noreply, socket}

        {:refused, sentence} ->
          {:noreply, say(socket, {:member, name}, :error, sentence)}

        {:error, reason} ->
          {:noreply,
           say(socket, {:member, name}, :error, "Update failed: #{error_message(reason)}")}
      end
    end)
  end

  @impl true
  def handle_async(:brain_options, {:ok, {tag, options}}, socket),
    do:
      CyfrWeb.ContextGuard.deliver(
        socket,
        tag,
        &{:noreply, assign(&1, :brain_options, options)}
      )

  def handle_async(:brain_options, {:exit, _reason}, socket), do: {:noreply, socket}

  # The servers' asks end with the batch; each answer came on its own.
  def handle_async(:offerings, _ended, socket), do: {:noreply, socket}

  # Why a turn would not hand each entry, judged from the answers held, in
  # the focus it was asked in.
  def handle_async(:judgement, {:ok, {tag, judgement}}, socket),
    do:
      CyfrWeb.ContextGuard.deliver(
        socket,
        tag,
        &{:noreply, assign(&1, :judgement, judgement)}
      )

  def handle_async(:judgement, {:exit, _reason}, socket), do: {:noreply, socket}

  # A canvas pull ended, in the focus it was pressed in: the settings are
  # read again, so a canvas it brought is a choice, its receipt is said
  # below the offers, and a refusal is said beside the row it was pressed
  # on, the choice left as it was.
  def handle_async(:canvas_pull, {:ok, {tag, ref, result}}, socket) do
    CyfrWeb.ContextGuard.deliver(assign(socket, :pulling, nil), tag, fn socket ->
      socket =
        case result do
          {:ok, pulled} -> say(socket, :canvas_pulled, :pulled, PrismWeb.PullReceipt.read(pulled))
          {:error, reason} -> say(socket, {:canvas, ref}, :error, error_message(reason))
        end

      {:noreply, assign(socket, :canvases, read_canvases(socket.assigns.context))}
    end)
  end

  # Only the node's shutdown stops the pull (`PrismWeb.Ops.run_to_end/2`).
  def handle_async(:canvas_pull, {:exit, _reason}, socket), do: {:noreply, socket}

  # What a press caused, kept by the place beside the button that caused
  # it: a crew member's row, the form that makes one, Aqua's prompt, what
  # Aqua may use, or a shipped canvas's row. A later one said there
  # replaces it.
  defp paths_or_nothing([]), do: "nothing"
  defp paths_or_nothing(paths), do: Enum.join(paths, ", ")

  defp say(socket, place, kind, text),
    do: update(socket, :said, &Map.put(&1, place, {kind, text}))

  # ============================================================================
  # The roster
  # ============================================================================

  defp load_agents(socket) do
    ctx = socket.assigns.context
    provenance = socket.assigns.provenance
    types = [Aqua.agent_soul_type(), Aqua.agent_crew_type()]

    # One call: list with detail carries every field the cards show, and
    # the members set aside — `list` leaves them out of the crew; a member
    # disabled from this page must stay on it to be put back.
    # A list that cannot be read is not a room with no agents: the page
    # says so in place of the agent cards, the new-member form and the
    # missing soul's note, and no model can be installed or connected. A
    # soul whose file still holds the retired `tool_policy` is refused as
    # a conflict whose sentence says what to change, which stands there
    # instead of a fault's words; so does each crew member's the list
    # refused for holding a prompt, in place of its card.
    {listed, refused, unread} =
      case call_aqua(ctx, "list", %{"detail" => true, "include_disabled" => true}) do
        {:ok, %{guides: guides, refused: refused}} when is_list(guides) ->
          {Enum.filter(guides, &(&1.type in types)), refused, nil}

        {:error, {:conflict, sentence}} when is_binary(sentence) ->
          {[], [], sentence}

        _unread ->
          {[], [], "Aqua and its crew members cannot be read right now — try again."}
      end

    # Each card reads its agent in the roster's string-keyed projection,
    # which `Aqua.model_status/2` reads too.
    agents =
      for g <- listed do
        %{
          "name" => g.name,
          "title" => g.title || g.name,
          "type" => g.type,
          "description" => g.description || "",
          "avoid" => g[:avoid] || "",
          "model" => g[:model],
          "brain_ref" => g[:brain_ref],
          "program" => g[:program],
          "options" => g[:options] || %{},
          "tools" => g[:tools] || [],
          "tools_mode" => g[:tools_mode],
          "disabled" => g[:disabled] == true,
          "member" => g[:member],
          "member_refusal" => g[:member_refusal],
          "provenance" => Map.get(provenance, Enum.join(Aqua.agent_file_path(g.name), "/"))
        }
      end

    soul_type = Aqua.agent_soul_type()
    soul = Enum.find(agents, &(&1["type"] == soul_type))
    crew = agents |> Enum.reject(&(&1["type"] == soul_type)) |> Enum.sort_by(& &1["name"])
    status = Aqua.model_status(ctx, agents)

    # The page asks the programs Aqua and its crew stand on and says which
    # member is down by this read; a roster that could not be read tells
    # it nothing.
    if is_nil(unread) do
      send(self(), {:agents_read, brains_read(soul, crew, status)})
    end

    # Options read of a brain or model a member is no longer on are none
    # of the one it is on now.
    stood = Map.new(socket.assigns.agents, &{&1["name"], brain_of(&1)})
    moved = for a <- agents, stood[a["name"]] != brain_of(a), do: a["name"]

    socket
    |> update(:brain_options, &Map.drop(&1, moved))
    |> assign(:agents, agents)
    |> assign(:agents_unread, unread)
    |> assign(:soul, soul)
    |> assign(:crew, crew)
    |> assign(:refused, refused)
    |> assign(:model_status, status)
    |> load_brain_options(agents, status)
    |> ensure_tool_actions_loaded()
    |> assign(:browser, browser_status(ctx))
    |> assign(:canvases, read_canvases(ctx))
    |> assign(:servers, mcp_servers(ctx))
    |> read_answers()
    |> settle_answers()
    |> ask_servers()
    |> judge()
  end

  # The person's answers that stand for Aqua's own tools.
  defp read_answers(socket) do
    case PrismWeb.Ops.call_tool(socket.assigns.context, "question.answers", %{}) do
      {:ok, %{answers: answers}} -> assign(socket, :kept_answers, answers)
      {:error, _unread} -> assign(socket, :kept_answers, :unread)
    end
  end

  # The athanor's MCP servers as their rows stand, asking none of them:
  # its connections and the programs whose talk is mcp; a program of any
  # other talk offers no tools. nil when either list cannot be read, which
  # is not an athanor with none.
  defp mcp_servers(ctx) do
    with {:ok, %{connections: connections}} <-
           PrismWeb.Ops.call_tool(ctx, "connections.list", %{}),
         {:ok, %{programs: programs}} <- PrismWeb.Ops.call_tool(ctx, "programs.list", %{}) do
      for %{name: name} = row <- connections ++ Enum.filter(programs, &(&1[:talk] == "mcp")),
          do: %{name: name, enabled: row.enabled == true}
    else
      _unread -> nil
    end
  end

  # Ask each MCP server that is on, has not answered and is not being
  # asked already what it offers, each in its own read, after the render:
  # each answer comes back on its own as it lands (`update/2`'s
  # `offered`), so a silent server holds no other's group.
  defp ask_servers(%{assigns: %{soul: %{"tools" => tools}}} = socket) do
    %{context: ctx, servers: servers, answers: answers, asking: asking, myself: myself} =
      socket.assigns

    names =
      for %{name: name, enabled: true} <- servers || [],
          not Map.has_key?(answers, name),
          not MapSet.member?(asking, name),
          do: name

    if names == [] do
      socket
    else
      tag = CyfrWeb.ContextGuard.capture(socket)
      view = self()

      socket
      |> assign(:asking, MapSet.union(asking, MapSet.new(names)))
      |> start_async(:offerings, fn ->
        names
        |> Task.async_stream(&{&1, Aqua.offerings(ctx, tools, [&1])},
          ordered: false,
          timeout: :infinity,
          max_concurrency: 10
        )
        |> Enum.each(fn {:ok, {name, %{listings: listings}}} ->
          Phoenix.LiveView.send_update(view, myself, offered: {tag, name, List.first(listings)})
        end)
      end)
    end
  end

  defp ask_servers(socket), do: socket

  defp answered(socket, name, listing) do
    socket
    |> update(:asking, &MapSet.delete(&1, name))
    |> update(:answers, &Map.put(&1, name, listing || :silent))
  end

  # Only the answers of servers that are on stay: one turned off or gone
  # since offers nothing to switch on.
  defp settle_answers(%{assigns: %{servers: servers}} = socket) do
    on = for %{name: name, enabled: true} <- servers || [], do: name
    update(socket, :answers, &Map.take(&1, on))
  end

  # Why a turn would not hand each entry of the list, from the answers
  # held: the answered servers read again, which answer from what they
  # hold. A judgement asked while another reads replaces it: the other
  # runs to its end, since it only reads and a kill landing in a read
  # takes its connection with it, and LiveView drops a replaced task's
  # result, so the page shows the newest.
  defp judge(%{assigns: %{soul: %{"tools" => tools}}} = socket) do
    %{context: ctx, answers: answers} = socket.assigns
    answered = for {name, %{}} <- answers, do: name
    tag = CyfrWeb.ContextGuard.capture(socket)

    socket
    |> start_async(:judgement, fn -> {tag, Aqua.offerings(ctx, tools, answered)} end)
  end

  defp judge(socket), do: socket

  # The soul's list with `keys` added or taken off, as the person chose.
  # The list as written is read back into the reply to the press, so the
  # switch shows the write before it takes another press; the section is
  # read again after.
  defp write_tools(socket, name, on, keys) do
    edit = if on == "true", do: "tools_add", else: "tools_remove"
    update_agent(socket, name, %{edit => keys}, &written(&1, socket.assigns.context))
  end

  # One `aqua` `update` of the agent `name` from what Aqua may use:
  # written, `shown` draws it in the reply to the press and the section is
  # read again after; refused, the group says why.
  defp update_agent(socket, name, change, shown) do
    case call_aqua(socket.assigns.context, "update", Map.put(change, "name", name)) do
      {:ok, _} ->
        send(self(), {:refresh, :agents})
        {:noreply, shown.(socket)}

      {:error, reason} ->
        {:noreply, say(socket, :may_use, :error, "Update failed: #{error_message(reason)}")}
    end
  end

  defp written(%{assigns: %{soul: %{"name" => soul} = stored}} = socket, ctx) do
    case call_aqua(ctx, "get", %{"name" => soul}) do
      {:ok, %{tools: tools}} when is_list(tools) ->
        assign(socket, :soul, Map.put(stored, "tools", tools))

      _unread ->
        socket
    end
  end

  defp written(socket, _ctx), do: socket

  # Every key the page lists for this athanor and can set.
  defp shown_keys(assigns) do
    {own, servers} = shown_groups(assigns)
    Enum.flat_map(own ++ servers, & &1.keys)
  end

  # The groups the block shows now: CYFR's own, then the servers'.
  defp shown_groups(assigns) do
    tools = (assigns.soul && assigns.soul["tools"]) || []

    Catalog.groups(
      assigns.tool_actions || [],
      assigns.servers,
      assigns.answers,
      (assigns.judgement && assigns.judgement.unhanded) || %{},
      tools
    )
  end

  defp shown_group(socket, id) do
    {own, servers} = shown_groups(socket.assigns)
    Enum.find(own ++ servers, &(&1.id == id))
  end

  # The browser setting, whether each of Aqua's browsers is added and
  # whether either runs, as `browser.status` answers them; nil when it
  # cannot be read.
  defp browser_status(ctx) do
    case PrismWeb.Ops.call_tool(ctx, "browser.status", %{}) do
      {:ok, status} -> status
      {:error, _unread} -> nil
    end
  end

  # The two canvas settings as the person's layout names them, every
  # canvas installed in the athanor, of any publisher, each by its
  # versionless reference, and what CYFR ships that a pull would add
  # (`canvas_offers/2`); nil when the layout cannot be read.
  defp read_canvases(ctx) do
    case PrismWeb.Ops.call_tool(ctx, "layout.get", %{}) do
      {:ok, %{document: document}} ->
        tinctures = Prism.TinctureRegistry.list_tinctures(ctx)

        choices =
          for t <- tinctures,
              Prism.Frames.canvas?(t),
              do: %{ref: Prism.Frames.ref_of(t), name: t.name, publisher: t.publisher}

        %{
          choices: Enum.sort_by(choices, &{&1.name, &1.publisher}),
          daily: document["daily"],
          workspace: document["workspace"],
          offers: canvas_offers(ctx, tinctures)
        }

      {:error, _unread} ->
        nil
    end
  end

  # Each canvas CYFR ships (`Compendium.shipped_canvases/1`) that the
  # athanor holds no tincture of its name for, offered to install, or
  # holds only older than the shipped version, offered to update: the
  # newest installed version decides, the athanor's own on the shipped
  # line among them, so a newer own version is never offered an older
  # one. Each offer's ref names the version its pull brings.
  defp canvas_offers(ctx, tinctures) do
    local = Prima.EntryPath.default_publisher()

    case Compendium.shipped_canvases(ctx.instance) do
      {:ok, shipped} ->
        Enum.flat_map(shipped, fn %{name: name, version: version} ->
          held = Enum.find(tinctures, &(&1.publisher == local and &1.name == name))

          if is_nil(held) or Prima.Semver.strictly_newer?(version, held.version),
            do: [
              %{
                ref: Prima.EntryRef.build("t", local, name, version),
                name: name,
                version: version,
                held: held && held.version
              }
            ],
            else: []
        end)

      {:error, _unread} ->
        []
    end
  end

  # The layout read again and written with `key` naming `ref`; a layout
  # published between the read and the write is read again and the pick
  # made once more on it.
  defp write_canvas(ctx, key, ref, tries) do
    with {:ok, %{document: document, revision: revision}} <-
           PrismWeb.Ops.call_tool(ctx, "layout.get", %{}),
         {:ok, _published} <-
           PrismWeb.Ops.call_tool(ctx, "layout.edit", %{
             "document" => Map.put(document, key, ref),
             "revision" => revision
           }) do
      :ok
    else
      {:error, reason} ->
        if tries > 1 and conflict?(reason),
          do: write_canvas(ctx, key, ref, tries - 1),
          else: {:error, reason}
    end
  end

  defp conflict?({:conflict, _sentence}), do: true
  defp conflict?(%Prima.Refusal{class: :conflict}), do: true
  defp conflict?(_reason), do: false

  defp brains_read(soul, crew, status) do
    ready? = &match?({:ready, _}, status[&1])

    %{
      soul: soul && soul["name"],
      soul_ready: soul != nil and ready?.(soul["name"]),
      soul_state: soul && state_of(status[soul["name"]]),
      soul_program: soul && program_of(soul),
      member: soul && soul["member"],
      members:
        for(
          m <- crew,
          not m["disabled"],
          do: %{
            name: m["name"],
            title: m["title"],
            agent: m,
            ready: ready?.(m["name"])
          }
        ),
      unconnected: for(m <- crew, not m["disabled"], not ready?.(m["name"]), do: m["name"]),
      listable:
        for(
          m <- crew,
          program = program_of(m),
          ready?.(m["name"]),
          uniq: true,
          do: program
        )
    }
  end

  defp brain_of(agent), do: Map.take(agent, ~w(program brain_ref model))

  defp state_of({state, _brain}), do: state
  defp state_of(nil), do: nil

  # Each ready model reagent brain's options whose editor is open, from its own
  # `describe` — a reagent run each, so read off the page's process and
  # delivered for the focus they were read under — and, under `{:picked,
  # provider, model}`, those of the model picked on a key in the form that
  # makes a member. A program's are its own listing, which a press asked
  # for (`program_listings`). A brain that is not ready, or whose
  # `describe` or listing does not answer, offers none.
  defp load_brain_options(socket, agents, status) do
    soul_type = Aqua.agent_soul_type()
    refs = socket.assigns[:brain_refs] || %{}
    editing = socket.assigns.editing

    ready =
      Enum.filter(
        agents,
        &(&1["type"] != soul_type and is_nil(program_of(&1)) and
            Map.has_key?(editing, &1["name"]) and match?({:ready, _}, status[&1["name"]]))
      )

    picked =
      for {provider, model} <- List.wrap(picked(socket.assigns.draft)),
          ref = refs[provider],
          is_binary(ref),
          do: %{
            "name" => {:picked, provider, model},
            "brain_ref" => versionless(ref),
            "model" => model
          }

    case ready ++ picked do
      [] -> assign(socket, :brain_options, %{})
      described -> describe_brains(socket, described)
    end
  end

  # The key and the model picked on it in the form that makes a member,
  # nil while the form names a program, no key or no model.
  defp picked(%{"brain" => "reagent:" <> provider, "model" => model})
       when is_binary(model) and model != "",
       do: {provider, model}

  defp picked(_draft), do: nil

  # What the form holds, with the options a key declares for the model
  # picked on it (none while unread). A program's are its listing's, which
  # the form reads as it renders (`member_form/1`).
  defp draft_view(assigns) do
    options =
      case picked(assigns.draft) do
        {provider, model} -> assigns.brain_options[{:picked, provider, model}] || []
        nil -> []
      end

    %{params: assigns.draft, options: options, open: assigns.making}
  end

  defp describe_brains(socket, ready) do
    ctx = socket.assigns.context
    tag = CyfrWeb.ContextGuard.capture(socket)

    start_async(socket, :brain_options, fn ->
      {tag, Map.new(ready, &{&1["name"], offered_options(described(ctx, &1))})}
    end)
  end

  defp described(ctx, agent) do
    case Aqua.brain_options(ctx, agent) do
      {:ok, options} -> options
      {:error, _unread} -> :unlisted
    end
  end

  # A program's Effort is the chosen model's own, shown closed for a model
  # that takes none.
  defp effort_option(listing, model) do
    efforts =
      Enum.find_value(listing.models, [], fn listed ->
        if listed.id == model, do: listed.efforts
      end)

    [%{"name" => "effort", "kind" => "enum", "values" => efforts}]
  end

  defp program_options(listing, model),
    do: effort_option(listing, model) ++ access_option(listing.access)

  defp offered_options(:unlisted), do: []
  defp offered_options(options), do: options

  # A program's access as the option its member's file sets, its values
  # the ids of the choices its driver listed.
  defp access_option([]), do: []

  defp access_option(access),
    do: [%{"name" => "access", "kind" => "enum", "values" => Enum.map(access, & &1.id)}]

  @doc """
  What the page knows of each program in `programs`, the ones whose row
  stands: its `account` as the page's own last ask answered (`accounts`,
  `PrismWeb.AquaLive`), `:checking` while a press's ask runs; before the
  load's ask answered, what `Aqua.known_program/2` keeps of it, so a
  visit shows at once what was known and the ask checks behind it: the
  account its driver last said, else neither where it listed before,
  else `:checking`. Beside it, what
  `Aqua.known_program/2` keeps: the `listing` it last gave, which names a
  stored choice and grants nothing, the `version` it last named and its
  last check, `checked`.
  """
  @spec known(term(), [String.t()], map()) :: map()
  def known(ctx, programs, accounts) do
    Map.new(programs, fn program ->
      known = Aqua.known_program(ctx, %{"program" => program})

      {program,
       %{
         account: account(Map.fetch(accounts, program), known),
         listing: known.listing,
         version: known.version,
         checked: known.checked
       }}
    end)
  end

  # A program the page has not heard from yet stands as it was last known:
  # signed in or out as its driver said, neither where it listed without
  # saying, and checking only where nothing is known of it.
  defp account({:ok, answered}, _known), do: answered
  defp account(:error, %{account: account}) when account != nil, do: account
  defp account(:error, %{listing: listing}) when listing != nil, do: nil
  defp account(:error, _nothing_known), do: :checking

  @doc """
  The programs of `programs` a member can be put on: each but those known
  signed out.
  """
  @spec runnable([String.t()], map()) :: [String.t()]
  def runnable(programs, known), do: Enum.reject(programs, &signed_out?(known, &1))

  @doc """
  Whether the page's ask found the program named `program` signed out
  (`known/3`), the one thing that greys: never one not yet answered, and
  never an error's reading.
  """
  @spec signed_out?(map(), String.t() | nil) :: boolean()
  def signed_out?(_known, nil), do: false
  def signed_out?(known, program), do: get_in(known, [program, :account]) == :signed_out

  # How a brain stands on its card: a program found signed out, whatever
  # else it waits on, since what is known is a
  # standing row's alone; a ready reagent as the page's read of its key
  # row says (`key_standing/2`); a ready program as the
  # page's ask was answered (`known/3`), its last check having failed
  # said before that, as the program's own row says it
  # (`PrismWeb.SetUpComponent.state_words/2`), and when it said neither,
  # needing no sign-in for a program that answers unsigned, else
  # installed.
  defp standing(status, agent, known, providers) do
    program = program_of(agent)
    ready? = match?({:ready, _name}, status)

    cond do
      signed_out?(known, program) -> :signed_out
      not ready? -> nil
      is_nil(program) -> key_standing(agent, providers)
      true -> checked_standing(get_in(known, [program, :account]), known[program], program)
    end
  end

  defp checked_standing(account, %{checked: %{ready: false}}, _program)
       when account in [nil, :signed_in],
       do: :check_failed

  defp checked_standing(account, _known, program), do: account || unsigned(program)

  # A reagent member's key as the page last read its brain's row
  # (`Aqua.providers/1`): a brain that declares no need needs no key, one
  # an entry fits has its key saved, and anything else, the row unread
  # among it, claims nothing.
  defp key_standing(%{"brain_ref" => ref}, {:ok, providers}) when is_binary(ref) do
    case Enum.find(providers, &(name_ref(&1.ref) == name_ref(ref))) do
      %{need: nil} -> :no_key_needed
      %{state: :ready} -> :key_saved
      _none -> nil
    end
  end

  defp key_standing(_agent, _unread), do: nil

  defp name_ref(ref) do
    case Prima.EntryRef.to_name_ref(ref) do
      {:ok, name_ref} -> name_ref
      {:error, _} -> ref
    end
  end

  # A program whose own free models answer with nothing signed in
  # (`Opus.Programs.Definition.brains/0`'s `sign_in`) needs no sign-in;
  # any other is installed.
  defp unsigned(program) do
    case Opus.Programs.Definition.brain(program) do
      %{sign_in: :optional} -> :no_sign_in
      _required_or_none -> :installed
    end
  end

  # The list a program gave when a press asked it, or nil.
  defp listed(listings, program) do
    case listings[program] do
      {:ok, listing} -> listing
      _unlisted -> nil
    end
  end

  # A program's access choices as a person is offered them: its driver's,
  # while it lists two or more, else none.
  defp access_choices(%{access: [_, _ | _] = access}), do: access
  defp access_choices(_listing), do: []

  defp named_choice(choices, id),
    do: Enum.find_value(choices, id, fn choice -> if choice.id == id, do: choice.name end)

  # Whether a row says its program's state in the sentence a turn on it
  # is refused with: a row that is missing, or stands but cannot run.
  defp program_said?({state, _}),
    do: state in [:program_missing, :program_disabled, :program_unfit]

  defp program_said?(_status), do: false

  # Whose brain a card's states are: Aqua's are the member's it runs on.
  defp brain_title(%{"member" => member}, crew, true) when is_binary(member),
    do: Enum.find_value(crew, member, &(&1["name"] == member && &1["title"]))

  defp brain_title(agent, _crew, _soul?), do: agent["title"] || agent["name"]

  # An editor's opening asks for its program's list, while the row
  # stands, and reads a key's options afresh: what an earlier opening read
  # authorizes nothing in this one.
  defp open_editor(socket, name) do
    %{agents: agents, model_status: status} = socket.assigns
    program = program_of(member(socket, name))
    asked = if program && match?({:ready, _}, status[name]), do: [program], else: []

    socket =
      socket
      |> update(:editing, &Map.put(&1, name, %{to: nil, asked: asked}))
      |> update(:brain_options, &Map.delete(&1, name))

    if asked != [], do: send(self(), {:ask_programs, asked})
    if program, do: socket, else: load_brain_options(socket, agents, status)
  end

  # A program chosen in an editor is asked for its list.
  defp ask_chosen("program:" <> program), do: send(self(), {:ask_programs, [program]})
  defp ask_chosen(_key_or_none), do: :ok

  # A program's draft keeps the options its newly chosen model lists.
  defp kept_options(%{"brain" => "program:" <> program} = draft, listings) do
    case listed(listings, program) do
      nil ->
        draft

      listing ->
        declared = program_options(listing, draft["model"])
        options = Map.reject(draft["options"] || %{}, &match?({_option, ""}, &1))
        gone = Map.keys(dropped_options(options, declared))
        Map.put(draft, "options", Map.drop(options, gone))
    end
  end

  defp kept_options(draft, _listings), do: draft

  # Enumerate `(tool, [actions...])` from the live MCP registry — populated
  # once per page open, so the matrix UI can render real (tool, action)
  # pairs the user can toggle. native_search is included as a bare key
  # (no actions enum); its own checkbox stands for it.
  defp ensure_tool_actions_loaded(socket) do
    if socket.assigns[:tool_actions] do
      socket
    else
      assign(socket, :tool_actions, without_setting(Catalog.enumerate_tool_actions()))
    end
  end

  # The actions that follow the person's browser setting have no checkbox:
  # the browser section stands for them.
  defp without_setting(tool_actions) do
    for {tool, actions} <- tool_actions do
      kept =
        if is_list(actions),
          do:
            Enum.reject(actions, fn {action, _kind} ->
              Sanctum.Catalog.follows_setting?(tool, action)
            end),
          else: actions

      {tool, kept}
    end
  end

  # ============================================================================
  # Helpers
  # ============================================================================

  # The option as it is declared for `stored`, the member as the write
  # found it: a program's by the list this opening asked for that program,
  # for the stored model, its access among them; a key's by the `describe`
  # read for the brain and model the member still holds. `:unlisted` while
  # neither stands.
  defp declared_option(socket, name, stored, option) do
    declared =
      case program_of(stored) do
        nil ->
          if brain_of(stored) == brain_of(member(socket, name)),
            do: Map.get(socket.assigns.brain_options, name, []),
            else: :unlisted

        program ->
          case opening_list(
                 socket.assigns.editing[name],
                 socket.assigns.program_listings,
                 program
               ) do
            nil -> :unlisted
            listing -> program_options(listing, stored["model"])
          end
      end

    if declared == :unlisted, do: :unlisted, else: Enum.find(declared, &(&1["name"] == option))
  end

  # The list this opening of an editor asked for and got: never an earlier
  # opening's, a pending ask's or a failed one's.
  defp opening_list(%{asked: asked}, listings, program) do
    if program in asked, do: listed(listings, program)
  end

  defp opening_list(_closed, _listings, _program), do: nil

  # An empty value takes the option off; any other is cast to its kind.
  defp cast_option(:unlisted, _value), do: {:refused, @unlisted}
  defp cast_option(nil, _value), do: {:refused, "That model does not take that option"}
  defp cast_option(_declared, ""), do: {:ok, nil}

  defp cast_option(%{"kind" => "boolean"}, value) when value in ["true", "false"],
    do: {:ok, value == "true"}

  defp cast_option(%{"kind" => "integer"}, value) do
    case Integer.parse(value) do
      {n, ""} -> {:ok, n}
      _ -> {:refused, "That option takes a whole number"}
    end
  end

  defp cast_option(%{"kind" => "enum", "values" => values}, value) do
    if value in values, do: {:ok, value}, else: {:refused, "Pick one of the values listed"}
  end

  defp cast_option(%{"kind" => "string"}, value), do: {:ok, value}
  defp cast_option(_declared, _value), do: {:refused, "That value does not fit the option"}

  # Whether `options` are ones `declared` offers, checked as a turn checks
  # the options a member sets.
  defp offered(options, declared) do
    case Prima.Model.check_chat_request(%{"options" => options}, declared) do
      :ok -> :ok
      {:error, {:invalid, _member}} -> :not_offered
    end
  end

  # Of `options`, those a brain and model the member moves to do not
  # list, each held to what they declare as Make holds a new member's (an
  # effort another model offered, an access its old program listed), as a
  # patch that takes each off and leaves every other option as it is.
  defp dropped_options(options, declared) do
    for {option, value} <- options,
        offered(%{option => value}, declared) != :ok,
        into: %{},
        do: {option, nil}
  end

  # A pick's one write, decided on the member as it is stored when the
  # pick lands (`stored_member/2`): its new brain and model beside each
  # option that model declares, at the value held or none, and every other
  # option it does not declare taken off, so what was checked together is
  # written together. A read that fails writes nothing, and so does a
  # declaration that did not come while the member holds an option it
  # would decide.
  defp patched(options, :unlisted) when map_size(options) > 0, do: :unlisted
  defp patched(_none, :unlisted), do: {:ok, %{}}

  defp patched(options, declared) do
    held = Map.new(declared, fn %{"name" => option} -> {option, options[option]} end)
    {:ok, Map.merge(held, dropped_options(options, declared))}
  end

  defp member(socket, name),
    do: Enum.find(socket.assigns.agents, %{"name" => name}, &(&1["name"] == name))

  # The member as it is stored now, in the roster's projection.
  defp stored_member(ctx, name) do
    with {:ok, %{} = file} <- call_aqua(ctx, "get", %{"name" => name}) do
      {:ok,
       %{
         "program" => file[:program],
         "brain_ref" => file[:brain_ref],
         "model" => file[:model],
         "options" => file[:options] || %{}
       }}
    end
  end

  defp set_model(socket, name, harness, model) do
    ctx = socket.assigns.context

    result =
      with {:ok, stored} <- stored_member(ctx, name),
           {:ok, named} <- target(socket, stored, harness),
           {:ok, declared} <- editable(socket, name, harness, named, model),
           {:ok, patch} <- patched(stored["options"], declared) do
        call_aqua(
          ctx,
          "update",
          Map.merge(named, %{
            "name" => name,
            "model" => model,
            "options_patch" => patch
          })
        )
      end

    send(self(), {:refresh, :agents})

    case result do
      {:ok, _written} ->
        update(socket, :editing, fn editing ->
          case editing[name] do
            nil -> editing
            editor -> Map.put(editing, name, %{editor | to: nil})
          end
        end)

      :error ->
        send(self(), {:refresh, :setup})
        say(socket, {:member, name}, :error, @not_connected)

      :unlisted ->
        say(socket, {:member, name}, :error, @unlisted)

      :not_offered ->
        say(socket, {:member, name}, :error, @not_offered)

      # A discarded refusal made the select box appear to work — the
      # refresh then quietly snapped it back.
      {:error, reason} ->
        say(socket, {:member, name}, :error, "Model update failed: #{error_message(reason)}")
    end
  end

  # The brain an edit leaves the member on: the one it is stored on as it
  # is, any other only while that one is connected here (`named/2`).
  defp target(socket, stored, harness) do
    if harness == harness_of(stored),
      do: as_named(harness, socket.assigns[:brain_refs] || %{}),
      else: named(harness, socket)
  end

  # What an edit may write for `model` on that brain: a program's, by the
  # list this opening asked for, its own default taking no effort; a
  # key's, by a model its provider listed and that model's `describe`.
  defp editable(socket, name, "program:" <> program, _named, model) do
    opening_list(socket.assigns.editing[name], socket.assigns.program_listings, program)
    |> listed_options(model)
  end

  defp editable(socket, _name, "reagent:" <> provider, named, model) do
    if model in List.wrap(socket.assigns.models_by_provider[provider]),
      do: {:ok, described(socket.assigns.context, Map.put(named, "model", model))},
      else: :not_offered
  end

  defp listed_options(nil, _model), do: :unlisted

  defp listed_options(listing, model) do
    if is_nil(model) or Enum.any?(listing.models, &(&1.id == model)),
      do: {:ok, program_options(listing, model)},
      else: :not_offered
  end

  # What Make may write: a listed model, and the options the form showed
  # for it.
  defp makeable(socket, "program:" <> program = brain, _named, model) do
    listings = socket.assigns.program_listings

    # The form's own ask, made as that program was chosen in it.
    cond do
      socket.assigns.draft["brain"] != brain -> :unlisted
      listings[program] == :asking -> :asking
      true -> listed_options(listed(listings, program), model)
    end
  end

  defp makeable(socket, "reagent:" <> provider, _named, model) do
    if model in List.wrap(socket.assigns.models_by_provider[provider]),
      do: {:ok, Map.get(socket.assigns.brain_options, {:picked, provider, model}, [])},
      else: :not_offered
  end

  # Make's one write, and what the form holds after it: nothing once the
  # member is made, and what was sent, less its options, when one of them
  # is not the brain's to offer, so the form shows the brain's own choices.
  defp make(socket, name, brain, model, params) do
    with {:ok, named} <- named(brain, socket),
         {:ok, declared} <- makeable(socket, brain, named, model),
         {:ok, options} <- chosen(params["options"], declared),
         :ok <- offered(options, declared),
         {:ok, _created} <-
           call_aqua(
             socket.assigns.context,
             "create",
             # A create names the one brain it is made on; an update
             # clears the other.
             Map.merge(Map.reject(named, fn {_brain, value} -> is_nil(value) end), %{
               "name" => name,
               "title" => name,
               "description" => String.trim(params["description"] || ""),
               "avoid" => String.trim(params["avoid"] || ""),
               "model" => model,
               "options" => options
             })
           ) do
      send(self(), {:refresh, :agents})
      send(self(), {:refresh, :setup})

      {:noreply,
       socket
       |> assign(:draft, %{})
       |> assign(:making, false)
       |> say("new_member", :info, "Made #{name}.")}
    else
      :error ->
        send(self(), {:refresh, :setup})
        {:noreply, say(socket, "new_member", :error, @not_connected)}

      # Sent as the program began to be asked again, before the form said
      # so: what it holds stays, and Make is offered once the list is here.
      :asking ->
        {:noreply, socket}

      :unlisted ->
        {:noreply, say(socket, "new_member", :error, @unlisted)}

      :not_offered ->
        draft =
          params
          |> Map.take(~w(name brain model description avoid))
          |> Map.put("options", %{})

        socket = assign(socket, :draft, draft)

        {:noreply,
         socket
         |> load_brain_options(socket.assigns.agents, socket.assigns.model_status)
         |> say("new_member", :error, @not_offered)}

      {:error, reason} ->
        {:noreply, say(socket, "new_member", :error, "Make failed: #{error_message(reason)}")}
    end
  end

  # The options a Make sent, each cast to the kind the brain declares for
  # it; one left empty is the brain's own default and is not written, and
  # one the brain does not declare, or whose value does not fit, is not
  # the brain's to offer.
  defp chosen(%{} = options, declared) do
    Enum.reduce_while(options, {:ok, %{}}, fn
      {_option, ""}, kept ->
        {:cont, kept}

      {option, value}, {:ok, kept} when is_binary(value) ->
        case cast_option(Enum.find(declared, &(&1["name"] == option)), value) do
          {:ok, cast} -> {:cont, {:ok, Map.put(kept, option, cast)}}
          {:refused, _sentence} -> {:halt, :not_offered}
        end

      _other, _kept ->
        {:halt, :not_offered}
    end)
  end

  defp chosen(_none, _declared), do: {:ok, %{}}

  # A connected program or key as a crew file names it, by the value the
  # forms name it with (`brains/4`). One not connected here is `:error`:
  # one the forms do not offer, or one that no longer reads ready where a
  # member on it would (`Aqua.model_status/2`), read now and not from what
  # the page holds.
  defp named(value, socket) do
    assigns = socket.assigns
    refs = assigns[:brain_refs] || %{}

    offered? =
      (assigns[:models_by_provider] || %{})
      |> brains(
        refs,
        runnable(
          assigns.standing,
          known(assigns.context, assigns.standing, assigns.program_accounts)
        ),
        assigns[:providers]
      )
      |> Enum.any?(&(&1.value == value))

    with true <- offered?,
         {:ok, named} <- as_named(value, refs),
         %{^value => {:ready, _brain}} <-
           Aqua.model_status(assigns.context, [Map.put(named, "name", value)]) do
      {:ok, named}
    else
      _not_connected -> :error
    end
  end

  # A forms' value as a crew file names that brain, the other one cleared:
  # a program by its row's name, a key by its model reagent's reference
  # without a version.
  defp as_named("program:" <> name, _refs), do: {:ok, %{"program" => name, "brain_ref" => nil}}

  defp as_named("reagent:" <> provider, refs) do
    case refs[provider] do
      ref when is_binary(ref) -> {:ok, %{"program" => nil, "brain_ref" => versionless(ref)}}
      _unread -> :error
    end
  end

  defp as_named(_neither, _refs), do: :error

  @doc """
  The programs and keys a crew member can be put on here: each program in
  `programs` (a row that stands and is not known signed out, whatever an
  ask answered), by its title, then each key the setup's read
  (`Aqua.providers/1`) says is ready and whose provider listed models, by
  its provider. The model catalogue is kept a while, so a key it still
  lists is no proof the key is connected. Each is `%{value, title, kind,
  models}`: the value the forms name it with, `:program` or `:key`, and a
  key's models as `{id, name}`, none for a program, whose list only a
  press asks for.
  """
  @spec brains(map(), map(), [String.t()], term()) :: [map()]
  def brains(models_by_provider, brain_refs, programs, providers) do
    ready =
      case providers do
        {:ok, read} -> for %{state: :ready, provider: provider} <- read, do: provider
        _unread -> []
      end

    runs =
      for name <- Enum.sort(programs),
          do: %{value: "program:" <> name, title: program_title(name), kind: :program, models: []}

    keys =
      for {provider, [_ | _] = models} <- Enum.sort(models_by_provider),
          is_binary(brain_refs[provider]),
          provider in ready,
          do: %{
            value: "reagent:" <> provider,
            title: provider,
            kind: :key,
            models: Enum.map(models, &{&1, &1})
          }

    runs ++ keys
  end

  @doc "A program's title as a person reads it: a program brain's CYFR ships, else its row's name."
  @spec program_title(String.t()) :: String.t()
  def program_title(name) do
    case Opus.Programs.Definition.brain(name) do
      %{title: title} -> title
      nil -> name
    end
  end

  # The program or key a member's file names, by the value the forms name
  # it with and the name a person reads; nil for a member with neither.
  defp harness_of(agent), do: elem(harness(agent), 0)

  defp harness(agent) do
    case {program_of(agent), agent_provider_for_select(agent)} do
      {program, _provider} when is_binary(program) ->
        {"program:" <> program, program_title(program)}

      {nil, provider} when is_binary(provider) ->
        {"reagent:" <> provider, provider}

      {nil, nil} ->
        {nil, nil}
    end
  end

  # A brain's reference as a crew file names it: without its version.
  defp versionless(ref), do: Regex.replace(~r/:\d+\.\d+\.\d+$/, ref, "")

  # The program a member's brain is, by its row's name, or nil.
  defp program_of(%{"program" => program}) when is_binary(program) and program != "",
    do: program

  defp program_of(_agent), do: nil

  # The agent whose brain Aqua runs on: the crew member it names, else its
  # own.
  defp soul_brain(soul, crew),
    do: Enum.find(crew, soul, &(&1["name"] == soul["member"]))

  # The models a key's card offers: the ones its provider listed, and the
  # member's own when that list does not name it, as a program's.
  defp key_choices(listed, model) do
    listed = listed || []
    if is_binary(model) and model not in listed, do: listed ++ [model], else: listed
  end

  # The models a program brain's card offers: the ones its program listed
  # for this opening, and the member's own model when that list does not
  # name it (or has not come), by the name last known, so the choice shows
  # what the file holds.
  defp program_choices(listed, model, known) do
    listed = listed || []
    named = (known && known.listing) || %{models: []}

    if is_binary(model) and not Enum.any?(listed, &(&1.id == model)),
      do: listed ++ [%{id: model, name: named_choice(named.models, model)}],
      else: listed
  end

  defp agent_provider_for_select(agent) do
    detect_provider_from_ref(agent["brain_ref"])
  end

  defp detect_provider_from_ref(nil), do: nil
  defp detect_provider_from_ref(""), do: nil

  defp detect_provider_from_ref(ref) when is_binary(ref) do
    # The grammar's own parser. `~r/r:[^.]+\\.([^:]+)/` reads up to the
    # FIRST dot, so a publisher with one in it — `stripe.com` — gave
    # "com.api" as the provider. `Prima.EntryRef` exists because the
    # split is the last dot, not the first.
    case Prima.EntryRef.parse(ref) do
      {:ok, %{kind: "r", name: name}} -> name
      _ -> nil
    end
  end

  # The one removal verb a card may offer — its button's label, what it
  # asks of a member by its name, event — read from its provenance: the athanor's
  # own member is deleted, an edited copy of a shipped one is restored, an
  # unedited shipped member and the soul offer nothing. A provenance the
  # page could not read offers nothing either. Each asks in its owner's
  # words (`aqua.delete`'s, `aqua.reset`'s), never the page's own.
  defp removal(agent) do
    cond do
      agent["type"] == Aqua.agent_soul_type() ->
        nil

      agent["provenance"] == "user" ->
        {"Delete", &Map.put(PrismWeb.Ops.asked("aqua.delete", &1), :label, "Delete crew member"),
         "editor_delete"}

      agent["provenance"] == "bundled_modified" ->
        {"Revert to shipped", :reset, "editor_revert"}

      true ->
        nil
    end
  end

  # ============================================================================
  # Render
  # ============================================================================

  @impl true
  def render(assigns) do
    # Read here, for a render the roster makes of its own too.
    known = known(assigns.context, assigns.standing, assigns.program_accounts)
    soul_status = assigns.soul && Map.get(assigns.model_status, assigns.soul["name"])

    assigns =
      assigns
      |> assign(:known, known)
      |> assign(
        :brains,
        brains(
          assigns[:models_by_provider] || %{},
          assigns[:brain_refs] || %{},
          runnable(assigns.standing, known),
          assigns[:providers]
        )
      )
      |> assign(:soul_status, soul_status)
      # The crew member Aqua runs on, nil while the crew holds none of that name.
      |> assign(
        :holder,
        assigns.soul && Enum.find(assigns.crew, &(&1["name"] == assigns.soul["member"]))
      )
      |> assign(:providers, assigns[:providers])
      |> assign(
        :soul_standing,
        assigns.soul &&
          standing(
            soul_status,
            soul_brain(assigns.soul, assigns.crew),
            known,
            assigns[:providers]
          )
      )

    ~H"""
    <div id="aqua-agents" class="contents">
      <header
        id="aqua-header"
        class="order-first flex flex-wrap items-center gap-x-3 gap-y-1 @2xl:col-span-2 @2xl:row-start-1"
      >
        <h2 class="text-lg font-medium text-gray-100">Aqua</h2>
        <span
          :if={@soul}
          data-test="aqua-state"
          class={[
            "rounded px-2 py-0.5 text-[11px] font-medium",
            tag_class(@soul, @soul_standing, @down[@soul["member"]])
          ]}
        >
          {member_words(@soul, @soul_standing, @down[@soul["member"]])}
        </span>
        <p
          :if={@holder}
          data-test="aqua-runs-on"
          class="ml-auto min-w-0 text-xs text-gray-400"
        >
          Runs on <b class="font-medium text-gray-100">{member_title(@crew, @holder["name"])}</b>
          · {runs_on(@holder, @known)}
        </p>
        <button
          :if={@soul}
          type="button"
          phx-click="editor_edit_prompt"
          phx-target={@myself}
          phx-value-name={@soul["name"]}
          class={[
            "rounded px-2 py-1 text-[11px] text-blue-400 hover:bg-gray-800 hover:text-blue-300",
            is_nil(@holder) && "ml-auto"
          ]}
        >
          Edit prompt
        </button>
        <.notice said={@said[:prompt_saved]} />
        <div :if={@soul} id="aqua-card-aqua" class="basis-full space-y-1">
          <.member_line
            myself={@myself}
            agent={@soul}
            is_soul={true}
            status={@soul_status}
            standing={@soul_standing}
            down={@down[@soul["member"]]}
            installing={@installing}
            athanor={@athanor}
            crew={@crew}
            said={@said}
          />
          <.notice said={@said[:prompt]} />
        </div>
      </header>

      <section
        id="aqua-crew"
        aria-labelledby="aqua-crew-title"
        class="@container rounded-lg border border-gray-800 bg-gray-900/60 @2xl:col-start-1 @2xl:row-start-3"
      >
        <div class="flex flex-wrap items-baseline gap-x-4 gap-y-1 border-b border-gray-800 px-4 py-3">
          <h3 id="aqua-crew-title" class="text-sm font-medium text-gray-100">Crew</h3>
          <p class="text-xs text-gray-400">
            Each crew member is a model on one of the programs or keys above.
          </p>
        </div>

        <%!-- Why the roster could not be read: a fault's words, or the
              sentence that says what to change in a soul still holding
              `tool_policy`. --%>
        <p
          :if={@loaded and @agents_unread != nil}
          data-test="agents-unavailable"
          class="px-4 py-6 text-center text-xs text-amber-300"
        >
          {@agents_unread}
        </p>
        <p
          :if={@loaded and @soul == nil and is_nil(@agents_unread)}
          class="px-4 py-6 text-center text-xs text-gray-500"
        >
          Aqua's own file is missing. It ships with the server — restore the shipped files below to bring it back.
        </p>

        <div class="divide-y divide-gray-800/70">
          <.crew_row
            :for={member <- @crew}
            myself={@myself}
            agent={member}
            soul={@soul}
            models_by_provider={@models_by_provider}
            status={Map.get(@model_status, member["name"])}
            standing={standing(Map.get(@model_status, member["name"]), member, @known, @providers)}
            down={@down[member["name"]]}
            brain_options={Map.get(@brain_options, member["name"], [])}
            installing={@installing}
            athanor={@athanor}
            editor={@editing[member["name"]]}
            listings={@program_listings}
            known={@known}
            brains={@brains}
            crew={@crew}
            said={@said}
          />
          <div
            :for={member <- @refused}
            id={"aqua-refused-#{member.name}"}
            data-test="crew-refused"
            class="px-4 py-3 text-xs text-amber-300"
          >
            {member.reason}
          </div>
        </div>

        <%!-- Offered once the roster is read: the one form that makes a
              crew member, and what its last Make or removal said. --%>
        <div
          :if={@loaded and is_nil(@agents_unread)}
          class="space-y-1 border-t border-gray-800 px-4 py-3 text-xs text-gray-300"
        >
          <.member_form
            id="aqua-new-member"
            brains={@brains}
            listings={@program_listings}
            known={@known}
            draft={draft_view(assigns)}
          />
          <%!-- Said only while no form is open: an open one says what its
                program needs, its Sign in among it. --%>
          <p :if={@brains == [] and not @making} data-test="new-member-waits" class="text-gray-400">
            Set up a program or add a key above to make a crew member.
          </p>
          <.notice said={@said["new_member"]} />
          <.notice said={@said["crew"]} />
        </div>
      </section>

      <section
        :if={@soul}
        id="aqua-may-use-panel"
        class="rounded-lg border border-gray-800 bg-gray-900/60 px-4 py-3 @2xl:col-start-2 @2xl:row-span-2 @2xl:row-start-2"
      >
        <.may_use
          myself={@myself}
          agent={@soul}
          groups={shown_groups(assigns)}
          tools={@soul["tools"] || []}
          browser={@browser}
          canvases={@canvases}
          canvases_asked={@canvases_asked}
          pulling={@pulling}
          canvas_said={@said}
          athanor={@athanor}
          context={@context}
          provenance={@provenance}
          servers_read={@servers != nil}
          answers={@kept_answers}
          said={@said[:may_use]}
        />
      </section>

      <!-- Prompt editor modal — the soul's prompt -->
      <.modal
        id="prompt-editor"
        show={not is_nil(@editor_editing_prompt)}
        size="wide"
        on_cancel={JS.push("editor_cancel_prompt", target: @myself)}
      >
        <div class="flex items-center justify-between border-b border-gray-800 px-4 py-3">
          <h3 class="text-sm font-medium text-gray-200">
            Edit prompt — <code class="font-mono text-blue-400">{@editor_editing_prompt}</code>
          </h3>
          <button
            type="button"
            phx-click="editor_cancel_prompt"
            phx-target={@myself}
            class="text-gray-500 hover:text-gray-300"
            aria-label="Close"
          >
            ×
          </button>
        </div>
        <form
          phx-submit="editor_save_prompt"
          phx-target={@myself}
          class="flex-1 flex flex-col p-4 gap-3"
        >
          <textarea
            name="content"
            class="flex-1 rounded bg-gray-950 border border-gray-700 px-3 py-2 text-sm text-gray-200 font-mono resize-none focus:border-blue-500 focus:outline-none"
            rows="20"
          >{@editor_prompt_content}</textarea>
          <div class="flex items-center justify-end gap-2">
            <.notice said={@said[:prompt_save]} />
            <button
              type="button"
              phx-click="editor_cancel_prompt"
              phx-target={@myself}
              class="rounded px-3 py-1.5 text-xs text-gray-300 hover:bg-gray-800"
            >
              Cancel
            </button>
            <button
              type="submit"
              class="rounded bg-blue-600 hover:bg-blue-500 px-3 py-1.5 text-xs font-medium text-white"
            >
              Save
            </button>
          </div>
        </form>
      </.modal>
    </div>
    """
  end

  # A crew member's title by its name, or the name while the crew holds
  # none of it.
  defp member_title(crew, name),
    do: Enum.find_value(crew, name, &(&1["name"] == name && (&1["title"] || &1["name"])))

  # How a crew member, or Aqua through the member it runs on, stands, in
  # the words its row or the page's header shows: Ready only for a program
  # whose own ask said signed in; a member on a key says only that its key
  # is saved, since a provider may list its models to any key.
  defp member_words(agent, standing, down) do
    case member_state(agent, standing, down) do
      :ready -> "Ready"
      :key_saved -> "Key saved"
      :no_key_needed -> "No key needed"
      :signed_out -> "Needs sign-in"
      :no_sign_in -> "No sign-in needed"
      :check_failed -> "Check failed"
      :installed -> "Installed"
      :checking -> "Checking…"
      :not_checked -> "Not checked"
      :disabled -> "Disabled"
      :not_ready -> "Not ready"
    end
  end

  defp member_state(agent, standing, down) do
    cond do
      agent["disabled"] == true -> :disabled
      agent["member_refusal"] != nil -> :not_ready
      down != nil -> :not_ready
      true -> standing_state(standing)
    end
  end

  defp standing_state(:signed_in), do: :ready
  defp standing_state(nil), do: :not_ready
  defp standing_state(standing), do: standing

  defp tag_class(agent, standing, down) do
    case member_state(agent, standing, down) do
      :ready ->
        "bg-emerald-900/40 text-emerald-300"

      state when state in [:not_ready, :signed_out, :check_failed] ->
        "bg-amber-900/40 text-amber-300"

      _waiting ->
        "bg-gray-800 text-gray-300"
    end
  end

  # A crew member's program or key and model, as its row shows them: the
  # model by the name last known for it and by its id while none is.
  defp runs_on(agent, known) do
    case harness(agent) do
      {nil, nil} ->
        "no program or key yet"

      {"reagent:" <> _key, on} ->
        "#{on} · #{agent["model"] || "no model chosen yet"}"

      {"program:" <> program, on} ->
        listing = get_in(known, [program, :listing]) || %{models: []}

        model =
          if agent["model"],
            do: named_choice(listing.models, agent["model"]),
            else: "its default model"

        "#{on} · #{model}"
    end
  end

  attr :said, :any, default: nil

  # What a press beside it caused, said beside that button: a pull's
  # receipt as its owner answered it (`PrismWeb.PullReceipt`), or a line.
  defp notice(%{said: {:pulled, receipt}} = assigns) do
    assigns = assign(assigns, :receipt, receipt)

    ~H"""
    <PrismWeb.PullReceipt.receipt receipt={@receipt} class="text-[11px] text-gray-300" />
    """
  end

  defp notice(%{said: {kind, _text}} = assigns) do
    assigns = assign(assigns, :kind, kind)

    ~H"""
    <p
      role={if @kind == :error, do: "alert", else: "status"}
      data-test="notice"
      class={["text-[11px]", if(@kind == :error, do: "text-red-400", else: "text-emerald-400")]}
    >
      {elem(@said, 1)}
    </p>
    """
  end

  defp notice(assigns), do: ~H""

  attr :myself, :any, required: true
  attr :agent, :map, required: true
  attr :soul, :map, default: nil
  attr :models_by_provider, :map, required: true
  attr :status, :any, default: nil
  attr :standing, :atom, default: nil
  attr :down, :string, default: nil
  attr :brain_options, :list, default: []
  attr :installing, :any, default: nil
  attr :athanor, :any, default: nil
  attr :editor, :map, default: nil
  attr :listings, :map, default: %{}
  attr :known, :map, default: %{}
  attr :brains, :list, default: []
  attr :crew, :list, default: []
  attr :said, :map, default: %{}

  # One crew member's row: its name, what it runs on, how it stands, and
  # Aqua's mark or the button that puts Aqua on it. Edit opens the member
  # under its row: what it is good at and should avoid, and the editor
  # for its program or key, model, options and access.
  defp crew_row(assigns) do
    {harness, harness_title} = harness(assigns.agent)
    moving_to = assigns.editor && assigns.editor.to
    shown = moving_to || harness
    name = assigns.agent["name"]

    assigns =
      assigns
      |> assign(:harness, harness)
      |> assign(:harness_title, harness_title)
      |> assign(:moving_to, moving_to)
      |> assign(:shown, shown)
      |> assign(:editing, assigns.editor != nil)
      |> assign(chosen(shown))
      |> assign(:removal, removal(assigns.agent))
      |> assign(:disabled?, assigns.agent["disabled"] == true)
      |> assign(:aqua?, assigns.soul != nil and assigns.soul["member"] == name)
      |> assign(:program, program_of(assigns.agent))

    assigns = assign(assigns, offered_here(assigns))

    ~H"""
    <div
      id={"aqua-card-#{@agent["name"]}"}
      data-test="crew-row"
      class={["px-4 py-3 space-y-2", @disabled? && "opacity-60"]}
    >
      <div class="grid grid-cols-[minmax(0,1fr)_auto] items-center gap-x-3 gap-y-1 @md:grid-cols-[7rem_minmax(0,1fr)_minmax(0,8rem)_auto]">
        <span class="truncate text-sm font-medium text-gray-100">
          {@agent["title"] || @agent["name"]}
        </span>
        <span class="hidden truncate text-xs text-gray-400 @md:block" data-test="runs-on">
          {runs_on(@agent, @known)}
        </span>
        <span
          class={[
            "order-last col-span-2 text-xs @md:order-none @md:col-span-1",
            state_class(member_state(@agent, @standing, @down))
          ]}
          data-test="member-state"
        >
          {member_words(@agent, @standing, @down)}
        </span>
        <span class="flex items-center justify-self-end gap-1">
          <span
            :if={@aqua?}
            data-test="aqua-runs-here"
            class="rounded bg-purple-900/40 px-2 py-1 text-[11px] font-medium text-purple-300"
          >
            Aqua runs on {@agent["title"] || @agent["name"]}
          </span>
          <button
            :if={@soul != nil and not @aqua? and not @disabled?}
            type="button"
            phx-click="editor_set_member"
            phx-value-member={@agent["name"]}
            phx-target={@myself}
            disabled={signed_out?(@known, @program) or @down != nil}
            data-test="run-aqua-on"
            class="rounded border border-gray-700 px-2 py-1 text-[11px] text-gray-100 hover:bg-gray-800 disabled:opacity-50"
          >
            Run Aqua on {@agent["title"] || @agent["name"]}
          </button>
          <button
            id={"aqua-card-#{@agent["name"]}-edit"}
            type="button"
            phx-click={if @editing, do: "close_editor", else: "open_editor"}
            phx-value-name={@agent["name"]}
            phx-target={@myself}
            aria-expanded={to_string(@editing)}
            class="rounded px-2 py-1 text-[11px] text-blue-400 hover:bg-gray-800 hover:text-blue-300"
          >
            Edit
          </button>
        </span>
      </div>

      <span class="block truncate text-xs text-gray-400 @md:hidden">{runs_on(@agent, @known)}</span>

      <.member_line
        myself={@myself}
        agent={@agent}
        is_soul={false}
        status={@status}
        standing={@standing}
        down={@down}
        installing={@installing}
        athanor={@athanor}
        crew={@crew}
        said={@said}
      />
      <.notice said={@said[{:member, @agent["name"]}]} />

      <div :if={@editing} class="space-y-3 rounded border border-gray-800 bg-gray-950/40 p-3">
        <div class="flex flex-wrap items-center gap-2">
          <code class="text-[11px] text-gray-500 font-mono">{@agent["name"]}</code>
          <.provenance_chip state={@agent["provenance"]} />
          <span class="ml-auto flex items-center gap-1">
            <button
              type="button"
              phx-click="editor_set_disabled"
              phx-target={@myself}
              phx-value-name={@agent["name"]}
              phx-value-disabled={if @disabled?, do: "false", else: "true"}
              class="rounded px-2 py-1 text-[11px] text-gray-400 hover:bg-gray-800 hover:text-gray-200"
            >
              {if @disabled?, do: "Enable", else: "Disable"}
            </button>
            <button
              :if={@removal}
              type="button"
              phx-click="ask_removal"
              phx-target={@myself}
              phx-value-name={@agent["name"]}
              class="rounded px-2 py-1 text-[11px] text-gray-500 hover:bg-red-900/40 hover:text-red-300"
            >
              {elem(@removal, 0)}
            </button>
          </span>
        </div>

        <form
          :for={
            {field, label, placeholder} <- [
              {"title", "Name shown", "How the crew member is shown…"},
              {"description", "Good at", "What Aqua hands this member…"},
              {"avoid", "Avoid", "What Aqua should never hand it…"}
            ]
          }
          id={"aqua-card-#{@agent["name"]}-#{field}"}
          phx-change="editor_update_field"
          phx-submit="editor_update_field"
          phx-target={@myself}
          class="space-y-1"
        >
          <input type="hidden" name="name" value={@agent["name"]} />
          <input type="hidden" name="field" value={field} />
          <label class="block text-[10px] uppercase tracking-wider text-gray-500">{label}</label>
          <input
            type="text"
            name="value"
            value={@agent[field]}
            phx-debounce="blur"
            placeholder={placeholder}
            class="w-full rounded bg-gray-950 border border-gray-700 px-2 py-1 text-xs text-gray-200 placeholder-gray-600 focus:border-blue-500 focus:outline-none"
          />
        </form>

        <%!-- What a crew member runs on, among the programs and keys
              offered and the one its file names: another chosen is
              offered with that one's models, and the member moves once
              one of them is picked. --%>
        <form
          id={"aqua-card-#{@agent["name"]}-harness"}
          phx-change="editor_set_harness"
          phx-auto-recover="ignore"
          phx-target={@myself}
        >
          <input type="hidden" name="name" value={@agent["name"]} />
          <p class="block text-[10px] uppercase tracking-wider text-gray-500 mb-1">Program or key</p>
          <select
            name="harness"
            aria-label="Program or key"
            class="w-full md:w-1/2 rounded bg-gray-950 border border-gray-700 px-2 py-1 text-xs text-gray-200 focus:border-blue-500 focus:outline-none"
          >
            <option :if={is_nil(@shown)} value="" selected>Choose a program or key</option>
            <option
              :if={@harness && not Enum.any?(@brains, &(&1.value == @harness))}
              value={@harness}
              selected={@harness == @shown}
            >
              {@harness_title}
            </option>
            <.withdrawn :if={@moving_to && @chosen_program} brains={@brains} value={@moving_to} />
            <.brain_choices brains={@brains} chosen={@shown} />
          </select>
        </form>

        <.listing_line
          :if={@asked}
          program={@asked}
          listing={@asked_listing}
          member={@agent["name"]}
          myself={@myself}
        />

        <%!-- Each change writes the agent's model, so a reconnect replays
              no change: the choice the page held may be older than the
              model another session wrote meanwhile. A program brain's
              models are the ones its program listed when asked, and none
              other; while they did not come, the member's model stands
              alone. --%>
        <form
          :if={@chosen_program}
          id={"aqua-card-#{@agent["name"]}-model"}
          phx-change="editor_set_model"
          phx-auto-recover="ignore"
          phx-target={@myself}
        >
          <input type="hidden" name="name" value={@agent["name"]} />
          <input type="hidden" name="brain" value="program" />
          <input type="hidden" name="program" value={@chosen_program} />
          <p class="block text-[10px] uppercase tracking-wider text-gray-500 mb-1">Model</p>
          <select
            name="value"
            aria-label="Model"
            class="w-full md:w-1/2 rounded bg-gray-950 border border-gray-700 px-2 py-1 text-xs text-gray-200 focus:border-blue-500 focus:outline-none"
          >
            <option :if={@moving_to} value="-" selected>Choose a model</option>
            <option value="" selected={is_nil(@moving_to) and is_nil(@agent["model"])}>
              The program's default
            </option>
            <option
              :for={m <- program_choices(@program_models, @chosen_model, @known[@chosen_program])}
              value={m.id}
              selected={@chosen_model == m.id}
            >
              {m.name}{if m.id == @program_default, do: " (the program's default)"}
            </option>
          </select>
        </form>

        <%!-- A key's models are the ones its provider listed, and the
              member's own when that list does not name it. --%>
        <form
          :if={@chosen_key}
          id={"aqua-card-#{@agent["name"]}-model"}
          phx-change="editor_set_model"
          phx-auto-recover="ignore"
          phx-target={@myself}
        >
          <input type="hidden" name="name" value={@agent["name"]} />
          <p class="block text-[10px] uppercase tracking-wider text-gray-500 mb-1">Model</p>
          <select
            name="value"
            aria-label="Model"
            class="w-full md:w-1/2 rounded bg-gray-950 border border-gray-700 px-2 py-1 text-xs text-gray-200 focus:border-blue-500 focus:outline-none"
          >
            <option :if={is_nil(@chosen_model)} value="-" selected>Choose a model</option>
            <option
              :for={m <- key_choices(@models_by_provider[@chosen_key], @chosen_model)}
              value={Catalog.model_choice(@chosen_key, m)}
              selected={@chosen_model == m}
            >
              {m}
            </option>
          </select>
        </form>

        <div :if={@options_here != []} id={"aqua-card-#{@agent["name"]}-options"}>
          <p class="block text-[10px] uppercase tracking-wider text-gray-500 mb-1">
            Options
            <span class="normal-case text-gray-600">
              — what every request may set; empty keeps the default.
            </span>
          </p>
          <div class="grid grid-cols-1 md:grid-cols-2 gap-2">
            <form
              :for={option <- @options_here}
              id={"aqua-card-#{@agent["name"]}-option-#{option["name"]}"}
              phx-change="editor_set_option"
              phx-auto-recover="ignore"
              phx-target={@myself}
              class="flex items-center gap-2"
            >
              <input type="hidden" name="name" value={@agent["name"]} />
              <input type="hidden" name="option" value={option["name"]} />
              <label class="text-[11px] font-mono text-gray-400 w-32 shrink-0">{option["name"]}</label>
              <.option_input
                option={option}
                name="value"
                value={Map.get(@agent["options"] || %{}, option["name"])}
              />
            </form>
          </div>
        </div>

        <%!-- A program brain's access: its driver's choices, in its words. --%>
        <form
          :if={@access != []}
          id={"aqua-card-#{@agent["name"]}-access"}
          phx-change="editor_set_option"
          phx-auto-recover="ignore"
          phx-target={@myself}
        >
          <input type="hidden" name="name" value={@agent["name"]} />
          <input type="hidden" name="option" value="access" />
          <.access_select
            access={@access}
            value={Map.get(@agent["options"] || %{}, "access")}
            name="value"
            label={"Access for " <> (@agent["title"] || @agent["name"])}
          />
        </form>

        <div class="flex items-center gap-3">
          <button
            id={"aqua-card-#{@agent["name"]}-done"}
            type="button"
            phx-click="close_editor"
            phx-value-name={@agent["name"]}
            phx-target={@myself}
            class="rounded px-2 py-1 text-[11px] text-gray-300 hover:bg-gray-800"
          >
            Done
          </button>
          <p class="text-[11px] text-gray-500">Offered Aqua's tools on every job.</p>
        </div>
      </div>
    </div>
    """
  end

  defp state_class(:ready), do: "text-emerald-400"

  defp state_class(state) when state in [:not_ready, :signed_out, :check_failed],
    do: "text-amber-300"

  defp state_class(_waiting), do: "text-gray-400"

  attr :myself, :any, required: true
  attr :agent, :map, required: true
  attr :is_soul, :boolean, required: true
  attr :status, :any, default: nil
  attr :standing, :atom, default: nil
  attr :down, :string, default: nil
  attr :installing, :any, default: nil
  attr :athanor, :any, default: nil
  attr :crew, :list, default: []
  attr :said, :map, default: %{}

  # Why a crew member, or Aqua through the member it runs on, does not
  # stand, in the sentence a turn on it is refused with, and the one
  # button that is its next step. Says nothing of one that stands.
  defp member_line(assigns) do
    assigns =
      assigns
      |> assign(:program, program_of(assigns.agent))
      |> assign(:whose, brain_title(assigns.agent, assigns.crew, assigns.is_soul))

    ~H"""
    <div class="flex flex-wrap items-center gap-2 text-[11px]">
      <%!-- Aqua runs on a crew member, whose brain, model and options it
            takes: while the member does not stand, the sentence Aqua's
            turn is refused with says why; with no member named, said here
            as the steps on this page, which that sentence sends to. --%>
      <span
        :if={@is_soul and @agent["member_refusal"]}
        data-test="aqua-runs-on-refused"
        class="text-amber-300"
      >
        {if @agent["member"] in [nil, ""],
          do:
            "Aqua isn't set up yet — set up a program or add a key, make a crew member and " <>
              "choose the one Aqua runs on",
          else: @agent["member_refusal"]}
      </span>
      <span :if={@down} data-test="member-down" class="text-amber-300">{@down}</span>
      <%!-- A real sign-out alone, as its driver read it: Sign in opens
            the program's Set up at its sign-in step. --%>
      <span :if={@standing == :signed_out} class="text-amber-300" data-test="program-signed-out">
        {@whose}'s program is signed out. Sign it in, or choose another.
      </span>
      <button
        :if={@standing == :signed_out}
        type="button"
        phx-click="set_up"
        phx-value-program={@program}
        phx-value-start="sign_in"
        class="text-blue-400 hover:underline"
        data-test="sign-in"
      >
        Sign in
      </button>
      <button
        :if={@standing == :not_checked}
        type="button"
        phx-click="list_again"
        phx-value-program={@program}
        phx-target={@myself}
        data-test="check-again"
        class="text-blue-400 hover:underline"
      >
        Try again
      </button>
      <span :if={match?({:needs_key, _}, @status)} class="text-amber-300">
        Not connected — the model has no key yet
      </span>
      <.link
        :if={match?({:needs_key, _}, @status)}
        href="#aqua-keys"
        data-test="connect"
        class="text-blue-400 hover:underline"
      >
        Connect
      </.link>
      <%!-- A key with no model chosen on it runs nothing: said as a job
            handed to the member is refused. --%>
      <span :if={match?({:needs_model, _}, @status)} data-test="needs-model" class="text-amber-300">
        {Prima.Refusal.message({:crew_unready, @whose, :no_model})}
      </span>
      <span :if={match?({:missing, _}, @status)} class="text-amber-300">
        The model's reagent is not installed here yet
      </span>
      <button
        :if={match?({:missing, _}, @status)}
        type="button"
        phx-click="install_brain"
        phx-value-ref={elem(@status, 1)}
        phx-target={@myself}
        disabled={@installing != nil}
        class="rounded bg-blue-600 hover:bg-blue-500 disabled:opacity-50 px-2 py-1 text-[11px] font-medium text-white"
      >
        {if @installing, do: "Installing…", else: "Install"}
      </button>
      <%!-- What an install pressed here ended in stays said once it lands,
            when the brain no longer reads missing. --%>
      <.notice :if={@agent["brain_ref"]} said={@said[{:install, @agent["brain_ref"]}]} />
      <%!-- A program's state is said as a turn on it is refused, naming
            whose brain it is. A program not installed is set up from its
            row above; one that stands but cannot run opens on the
            Programs page. --%>
      <span
        :if={program_said?(@status)}
        data-test="program-refused"
        class="text-amber-300"
      >
        {Prima.Refusal.message({:crew_unready, @whose, elem(@status, 0)})}
      </span>
      <button
        :if={match?({:program_missing, _}, @status) and @program != nil}
        type="button"
        phx-click="set_up"
        phx-value-program={@program}
        data-test="set-up"
        class="text-blue-400 hover:underline"
      >
        Set up {program_title(@program)}
      </button>
      <.link
        :if={match?({state, _} when state in [:program_disabled, :program_unfit], @status)}
        navigate={
          PrismWeb.Focus.path(@athanor, "/programs?" <> URI.encode_query(%{"name" => @program}))
        }
        data-test="open-program"
        class="text-blue-400 hover:underline"
      >
        open {@program}
      </.link>
      <%!-- A model whose reagents or setup could not be read may well be
            installed: nothing is offered but to try again. --%>
      <span :if={match?({:model_unavailable, _}, @status)} class="text-amber-300">
        This model cannot be read right now — try again.
      </span>
    </div>
    """
  end

  attr :myself, :any, required: true
  attr :agent, :map, required: true
  attr :groups, :any, required: true
  attr :tools, :list, required: true
  attr :browser, :map, default: nil
  attr :canvases, :map, default: nil
  attr :canvases_asked, :boolean, default: false
  attr :pulling, :string, default: nil
  attr :canvas_said, :map, default: %{}
  attr :athanor, :any, default: nil
  attr :context, :any, required: true
  attr :provenance, :map, default: %{}
  attr :servers_read, :boolean, default: true
  attr :answers, :any, default: []
  attr :said, :any, default: nil

  # What Aqua and every crew member may use: CYFR's own groups, then the
  # MCP servers', then the canvas settings, which are no tools.
  defp may_use(assigns) do
    {own, servers} = assigns.groups

    assigns =
      assign(assigns,
        own: own,
        servers: servers,
        unread?: not assigns.servers_read
      )

    ~H"""
    <section
      id="aqua-may-use"
      aria-labelledby="aqua-may-use-title"
      class="space-y-3"
    >
      <div>
        <h3 id="aqua-may-use-title" class="text-sm font-medium text-gray-100">
          What Aqua may use
        </h3>
        <p class="mt-0.5 text-xs text-gray-400">
          Offered to Aqua and every crew member. These switches bind CYFR's tools and your MCP servers, not a program's own tools or setup.
        </p>
        <p class="mt-0.5 text-xs text-gray-400">
          A program can still reach a host you said no to on a card. To limit that, set its Hosts in Programs, under Settings.
        </p>
        <.notice said={@said} />
      </div>

      <.tools_mode mode={@agent["tools_mode"]} answers={@answers} target={@myself} />

      <div class="space-y-1.5">
        <h5 class="text-xs font-medium text-gray-300">Your MCP servers</h5>
        <p
          :if={@unread?}
          data-test="aqua-servers-unread"
          class="flex flex-wrap items-center gap-2 text-[11px] text-amber-300"
        >
          Your MCP servers cannot be read right now.
          <button
            type="button"
            phx-click="offerings_again"
            phx-target={@myself}
            class="rounded px-2 py-1 text-blue-400 hover:bg-gray-800 hover:text-blue-300"
          >
            Ask again
          </button>
        </p>
        <p
          :if={@servers == [] and not @unread?}
          data-test="aqua-no-servers"
          class="rounded border border-dashed border-gray-800 px-3 py-2 text-[11px] text-gray-500"
        >
          No MCP server here yet. One you add on
          <.link
            :if={@athanor}
            navigate={PrismWeb.Focus.path(@athanor, "/mcp-servers")}
            class="text-blue-400 hover:underline"
          >
            MCP servers
          </.link>
          shows here with its tools, resources and prompts, off until you switch them on.
        </p>
        <div :if={@servers != []} class="rounded border border-gray-800 divide-y divide-gray-800/60">
          <.group
            :for={group <- @servers}
            group={group}
            tools={@tools}
            target={@myself}
            agent={@agent["name"]}
            athanor={@athanor}
          />
        </div>
      </div>
      <div class="space-y-1.5">
        <h5 class="text-xs font-medium text-gray-300">CYFR's own</h5>
        <div class="rounded border border-gray-800 divide-y divide-gray-800/60">
          <%= for group <- @own do %>
            <%= cond do %>
              <% group.id == "scrolls" -> %>
                <.live_component
                  module={PrismWeb.AquaLive.ScrollsComponent}
                  id="aqua-scrolls-section"
                  context={@context}
                  athanor={@athanor}
                  provenance={@provenance}
                  group={group}
                  tools={@tools}
                  target={@myself}
                />
              <% group.id == "family-browser" and @browser != nil -> %>
                <.group
                  group={group}
                  tools={@tools}
                  target={@myself}
                  agent={@agent["name"]}
                  switch={
                    %{
                      setting: @browser[:on] == true,
                      event: "browser_set",
                      missing: browser_missing(@browser),
                      none_added: none_added?(@browser),
                      link: browser_link(@athanor, @browser)
                    }
                  }
                >
                  <.browser_setting athanor={@athanor} browser={@browser} />
                </.group>
              <% true -> %>
                <.group
                  group={group}
                  tools={@tools}
                  target={@myself}
                  agent={@agent["name"]}
                />
            <% end %>
          <% end %>
        </div>
      </div>
    </section>
    <div class="rounded border border-gray-800">
      <.canvas_settings
        canvases={@canvases}
        asked={@canvases_asked}
        pulling={@pulling}
        said={@canvas_said}
        target={@myself}
      />
    </div>
    """
  end

  attr :mode, :string, default: nil
  attr :answers, :any, required: true
  attr :target, :any, required: true

  # The soul's tools mode, at the head of what Aqua may use: automatic,
  # the mode when none is set, uses what is switched on below without
  # asking; manual asks the person before each tool call. Under it, in
  # either mode, the person's answers that stand for those tools, each
  # with its Remove; `:unread` when they could not be read.
  defp tools_mode(assigns) do
    assigns = assign(assigns, :manual, assigns.mode == "manual")

    ~H"""
    <div
      id="aqua-tools-mode"
      data-mode={if @manual, do: "manual", else: "automatic"}
      class="space-y-2 rounded border border-gray-800 px-3 py-2"
    >
      <div class="flex items-center justify-between gap-3">
        <div>
          <p class="text-xs font-medium text-gray-200">Ask before each tool call</p>
          <p class="text-[11px] text-gray-400">
            {if @manual,
              do:
                "Manual: Aqua asks you before each tool call, unless your answer for that tool stands or the call only shows you something.",
              else: "Automatic: Aqua uses what is switched on below without asking."}
          </p>
        </div>
        <button
          id="aqua-tools-mode-switch"
          type="button"
          role="switch"
          aria-checked={to_string(@manual)}
          aria-label="Ask before each tool call"
          phx-click="tools_mode_set"
          phx-disable-with="Saving…"
          phx-value-mode={if @manual, do: "automatic", else: "manual"}
          phx-target={@target}
          class={[
            "min-w-12 shrink-0 rounded px-3 py-1 text-xs font-medium [&.phx-click-loading]:animate-pulse",
            if(@manual,
              do: "bg-emerald-700 text-white hover:bg-emerald-600",
              else: "bg-gray-800 text-gray-300 hover:bg-gray-700"
            )
          ]}
        >
          {if @manual, do: "Manual", else: "Automatic"}
        </button>
      </div>
      <p :if={@answers == :unread} class="text-[11px] text-amber-300" data-test="aqua-answers-unread">
        Your answers for these tools cannot be read right now.
      </p>
      <div :if={is_list(@answers) and @answers != []} data-test="aqua-answers">
        <p class="text-[11px] text-gray-400">
          You answered these on a card, for every later turn of Aqua and its crew:
        </p>
        <ul class="divide-y divide-gray-800/40">
          <li
            :for={answer <- @answers}
            class="flex items-center justify-between gap-3 py-1 text-[11px]"
            data-test="aqua-answer"
            data-line={answer.line}
          >
            <span class="min-w-0 break-words text-gray-300">
              <span class="font-mono">{tool_of(answer.line)}</span>: {standing_words(answer)}
            </span>
            <button
              type="button"
              phx-click="answer_forget"
              phx-value-id={answer.id}
              phx-target={@target}
              aria-label={"Remove your answer for " <> tool_of(answer.line)}
              class="shrink-0 rounded px-2 py-1 text-blue-400 hover:bg-gray-800 hover:text-blue-300"
            >
              Remove
            </button>
          </li>
        </ul>
      </div>
    </div>
    """
  end

  defp tool_of(line) do
    {:ok, {:tool, key}} = Prima.Question.Line.decode(line)
    key
  end

  defp standing_words(%{effect: effect, until: until}) do
    said = if effect == "allow", do: "allowed", else: "not allowed"
    if until, do: "#{String.capitalize(said)} for a while", else: "Always #{said}"
  end

  @doc """
  One group of what Aqua may use (`t:PrismWeb.AquaLive.Catalog.group/0`): a
  disclosure whose summary names the group and how much of it is on, the
  group's switch beside it, which adds or takes off its keys in one
  update (or, given `switch`, sends that switch's own event), and its
  entries, each with its own switch, its kind and why a turn would not
  hand it. A server's group says its state once: asked, silent with Ask
  again, turned off, or no longer here. The person's open or closed
  stays theirs across the page's updates.
  """
  attr :group, :map, required: true
  attr :tools, :list, required: true
  attr :target, :any, required: true
  attr :agent, :string, default: "aqua"
  attr :details_id, :string, default: nil
  attr :open, :boolean, default: false
  attr :switch, :map, default: nil
  attr :athanor, :any, default: nil
  # The plain sentence of the word the group's title is, shown beside it.
  attr :sentence, :string, default: nil
  slot :inner_block

  def group(assigns) do
    assigns =
      assigns
      |> assign(:on, switch_state(assigns.group, assigns.tools, assigns.switch))
      |> assign(:summary, summary_words(assigns.group, assigns.tools, assigns.switch))
      |> assign(
        :not_handed,
        Enum.count(
          assigns.group.entries,
          &(&1.why not in [nil, :unlistable, :per_thread] and &1.key in assigns.tools)
        )
      )
      |> assign(:server, server_of(assigns.group))

    ~H"""
    <div
      id={"aqua-group-" <> @group.id}
      data-test="aqua-group"
      data-state={@group.state}
      class="relative"
    >
      <details
        id={@details_id || "aqua-group-#{@group.id}-entries"}
        open={@open}
        phx-mounted={JS.ignore_attributes(["open"])}
        class="group/entries"
      >
        <summary class={[
          "flex min-h-11 cursor-pointer list-none items-center gap-2 py-2 pl-3 hover:bg-gray-800/40 [&::-webkit-details-marker]:hidden",
          if(wide_header?(@group, @switch), do: "pr-44", else: "pr-24")
        ]}>
          <span
            aria-hidden="true"
            class="text-gray-500 transition-transform group-open/entries:rotate-90"
          >
            ›
          </span>
          <span class="min-w-0 flex-1">
            <span class="text-xs font-medium text-gray-200">{@group.title}</span>
            <span
              :if={@sentence}
              data-glossary-summary
              class="block text-[11px] text-gray-500"
            >
              {@sentence}
            </span>
            <span class={[
              "ml-1 text-[11px] tabular-nums",
              if(@group.state in [:silent, :gone, :unread] or @switch[:missing],
                do: "text-amber-300",
                else: "text-gray-500"
              )
            ]}>
              {@summary}
            </span>
            <span :if={@not_handed > 0} class="ml-1 text-[11px] text-amber-300 tabular-nums">
              {@not_handed} not handed
            </span>
          </span>
        </summary>
        <div class="space-y-1 pb-2">
          <p
            :if={state_words(@group)}
            data-test="aqua-group-state"
            class="px-3 text-[11px] text-gray-500"
          >
            {state_words(@group)}
            <.link
              :if={@group.state == :off and @athanor}
              navigate={
                PrismWeb.Focus.path(
                  @athanor,
                  "/mcp-servers?name=" <> URI.encode_www_form(server_of(@group))
                )
              }
              class="text-blue-400 hover:underline"
            >
              MCP servers
            </.link>
          </p>
          {render_slot(@inner_block)}
          <ul :if={@group.entries != []} class="divide-y divide-gray-800/40">
            <li :for={entry <- @group.entries} data-key={entry.key} class="px-3">
              <label class={[
                "flex min-h-11 cursor-pointer gap-2 py-1.5 sm:min-h-0",
                if(entry.description || entry.why, do: "items-start", else: "items-center")
              ]}>
                <input
                  type="checkbox"
                  checked={entry.key in @tools}
                  disabled={entry.why == :unlistable}
                  phx-click="editor_toggle_capability"
                  phx-target={@target}
                  phx-value-name={@agent}
                  phx-value-key={entry.key}
                  phx-value-on={to_string(entry.key not in @tools)}
                  phx-disable-with=""
                  class={[
                    "rounded bg-gray-900 border-gray-600",
                    (entry.description || entry.why) && "mt-0.5"
                  ]}
                />
                <span class="min-w-0 flex-1">
                  <span class="flex flex-wrap items-center gap-x-2 gap-y-0.5">
                    <span
                      data-test="aqua-entry-name"
                      class={[
                        "text-[11px] text-gray-300 break-all",
                        entry.kind == :tool && "font-mono"
                      ]}
                    >
                      {entry.name}
                    </span>
                    <.kind_tag kind={entry.kind} />
                  </span>
                  <span
                    :if={entry.description}
                    class="block break-words text-[11px] text-gray-500"
                  >
                    {entry.description}
                  </span>
                  <%!-- Why a turn would not hand it, said of an entry that is on,
                        or of one the list can never hold. --%>
                  <span
                    :if={entry.why == :unlistable or (entry.why && entry.key in @tools)}
                    data-test="aqua-not-handed"
                    data-reason={entry.why}
                    class="block text-[11px] text-amber-300"
                  >
                    {Catalog.not_handed(entry.why, @server)}
                  </span>
                </span>
              </label>
            </li>
          </ul>
        </div>
      </details>
      <div class="absolute right-2 top-0 flex h-11 items-center gap-1">
        <.link
          :if={@switch[:link]}
          navigate={@switch.link.to}
          class="rounded px-2 py-1 text-[11px] text-blue-400 hover:bg-gray-800 hover:text-blue-300"
        >
          {@switch.link.label}
        </.link>
        <button
          :if={@group.state == :silent}
          type="button"
          phx-click="offerings_again"
          phx-target={@target}
          class="rounded px-2 py-1 text-[11px] text-blue-400 hover:bg-gray-800 hover:text-blue-300"
        >
          Ask again
        </button>
        <%!-- While neither browser the setting governs is added, the
              header's one control is the link that adds one: a switch
              beside it would say On for a browser no turn can use. --%>
        <button
          :if={not (@switch[:none_added] == true)}
          id={"aqua-group-" <> @group.id <> "-switch"}
          type="button"
          role="switch"
          aria-checked={aria_checked(@on)}
          aria-label={@group.title <> ": all of it"}
          data-test={@switch && @switch.event == "browser_set" && "aqua-browser-switch"}
          disabled={is_nil(@switch) and (@group.keys == [] or @group.state == :asking)}
          phx-click={if @switch, do: @switch.event, else: "group_toggle"}
          phx-disable-with="Saving…"
          phx-value-group={@group.id}
          phx-value-on={to_string(@on != :on)}
          phx-target={@target}
          class={[
            "min-w-12 shrink-0 rounded px-3 py-1 text-xs font-medium disabled:cursor-not-allowed disabled:opacity-50 [&.phx-click-loading]:animate-pulse",
            cond do
              @on == :on -> "bg-emerald-700 text-white hover:bg-emerald-600"
              @on == :some -> "bg-emerald-900/60 text-emerald-100 hover:bg-emerald-800"
              true -> "bg-gray-800 text-gray-300 hover:bg-gray-700"
            end
          ]}
        >
          {switch_words(@on)}
        </button>
      </div>
    </div>
    """
  end

  # The browser's switch reads what a turn would have: on only while the
  # setting is on and every one of its keys is, off only while neither is.
  defp switch_state(group, tools, %{setting: setting}) do
    keys = Catalog.switch(group.keys, tools)

    cond do
      group.keys == [] -> if setting, do: :on, else: :off
      setting and keys == :on -> :on
      not setting and keys == :off -> :off
      true -> :some
    end
  end

  defp switch_state(group, tools, nil), do: Catalog.switch(group.keys, tools)

  # What of Aqua's browser is missing for a turn to use it, said on the
  # Browser group's header, and where to put it right.
  defp browser_missing(%{browser: "not added"}), do: "not added yet"
  defp browser_missing(%{browser: "turned off in Programs"}), do: "turned off in Programs"

  defp browser_missing(%{browser: "named for another program"}),
    do: "its name is another program's"

  defp browser_missing(_ready), do: nil

  # Whether neither of Aqua's browsers, the person's or the second, is
  # added: the setting then governs none.
  defp none_added?(browser), do: browser[:browser] != "added" and browser[:apart] != "added"

  defp browser_link(nil, _browser), do: nil

  defp browser_link(athanor, %{browser: "not added"}),
    do: %{label: "Add it", to: PrismWeb.Focus.path(athanor, "/programs?add=browser&from=aqua")}

  defp browser_link(athanor, %{browser: state})
       when state in ["turned off in Programs", "named for another program"],
       do: %{label: "Programs", to: PrismWeb.Focus.path(athanor, "/programs")}

  defp browser_link(_athanor, _ready), do: nil

  defp aria_checked(:on), do: "true"
  defp aria_checked(:off), do: "false"
  defp aria_checked(:some), do: "mixed"

  defp switch_words(:on), do: "On"
  defp switch_words(:off), do: "Off"
  defp switch_words(:some), do: "Some"

  # Whether the header leaves room for a wider control beside the switch:
  # Ask again or a link.
  defp wide_header?(group, switch),
    do: group.state == :silent or (switch || %{})[:link] != nil

  defp server_of(%{id: "server-" <> name}), do: name
  defp server_of(_own), do: nil

  # How much of a group is on, or what it is when it switches no entries
  # of its own.
  defp summary_words(%{id: "search"}, _tools, _switch), do: "the provider's own web search"
  defp summary_words(_group, _tools, %{missing: missing}) when is_binary(missing), do: missing
  defp summary_words(_group, _tools, %{event: "browser_set"}), do: "Aqua's own Chrome"

  defp summary_words(%{state: state, entries: entries}, tools, _switch)
       when state in [:asking, :silent, :off, :gone, :unread] do
    case Enum.count(entries, &(&1.key in tools)) do
      0 -> server_state(state)
      on -> server_state(state) <> kept(state, on)
    end
  end

  defp summary_words(%{entries: []}, _tools, _switch), do: nil

  defp summary_words(%{entries: entries}, tools, _switch),
    do: "#{Enum.count(entries, &(&1.key in tools))} of #{length(entries)} on"

  defp server_state(:asking), do: "asking what it offers…"
  defp server_state(:silent), do: "did not answer"
  defp server_state(:off), do: "turned off"
  defp server_state(:gone), do: "no longer here"
  defp server_state(:unread), do: "cannot be read now"

  # What of a server that is not answering stays on, in the same reading.
  defp kept(:off, on), do: ", #{entries_word(on)} kept on for when it is back"
  defp kept(:gone, on), do: ", #{entries_word(on)} still on, to switch off"
  defp kept(_state, on), do: ", #{entries_word(on)} on for when it answers"

  defp entries_word(1), do: "1 entry"
  defp entries_word(n), do: "#{n} entries"

  # What a server's state means, inside its group; the state itself is
  # said on the group's summary.
  defp state_words(%{state: :silent}),
    do:
      "What it offers is not shown until it answers. What is on stays on until you switch it off."

  defp state_words(%{state: :off}),
    do: "It is not asked, and nothing of it is handed. Turn it on in"

  defp state_words(%{state: :gone, title: name}),
    do: "There is no MCP server named #{name} here now. Switch off what the list still names."

  defp state_words(%{id: "search"}),
    do:
      "Search that the model's provider runs itself, inside its own service, where the " <>
        "provider offers it."

  defp state_words(_group), do: nil

  attr :kind, :atom, required: true

  # An entry's kind: a CYFR action's as a turn's policy reads it, a
  # server's offering by what it is.
  defp kind_tag(%{kind: kind} = assigns) when kind in [:tool, :resources, :prompts] do
    ~H"""
    <span class="inline-flex items-center rounded bg-gray-800 px-1.5 py-0.5 text-[10px] font-medium text-gray-300">
      {kind_label(@kind)}
    </span>
    """
  end

  defp kind_tag(%{kind: kind} = assigns) when kind in [:read, :write, :execute, :destructive] do
    ~H"""
    <span class={[
      "inline-flex items-center rounded px-1.5 py-0.5 text-[10px] font-medium",
      case @kind do
        :read -> "bg-emerald-900/60 text-emerald-200"
        :write -> "bg-slate-700/70 text-slate-200"
        :execute -> "bg-amber-900/60 text-amber-200"
        :destructive -> "bg-red-900/60 text-red-200"
      end
    ]}>
      {kind_label(@kind)}
    </span>
    """
  end

  defp kind_tag(assigns), do: ~H""

  defp kind_label(:read), do: "Read"
  defp kind_label(:write), do: "Write"
  defp kind_label(:execute), do: "Execute"
  defp kind_label(:destructive), do: "Destructive"
  defp kind_label(:tool), do: "Tool"
  defp kind_label(:resources), do: "Resources"
  defp kind_label(:prompts), do: "Prompts"

  # The program or key an editor shows: the one chosen in it to move the
  # member to, else the member's.
  defp chosen("program:" <> program), do: [chosen_program: program, chosen_key: nil]
  defp chosen("reagent:" <> provider), do: [chosen_program: nil, chosen_key: provider]
  defp chosen(nil), do: [chosen_program: nil, chosen_key: nil]

  # What an editor offers for what it shows. While it shows another
  # program or key to move to, the member holds no model of it yet, so no
  # option is offered until one is picked.
  defp offered_here(assigns) do
    %{agent: agent, moving_to: moving_to, chosen_program: program, editor: editor} = assigns
    # Only what this opening asked: another's list offers nothing here.
    mine? = program != nil and editor != nil and program in editor.asked
    listing = if mine?, do: listed(assigns.listings, program)
    here? = is_nil(moving_to)
    ready? = match?({:ready, _}, assigns.status)

    options =
      cond do
        not here? -> []
        is_nil(program) -> assigns.brain_options
        listing -> effort_option(listing, agent["model"])
        true -> []
      end

    [
      chosen_model: if(here?, do: agent["model"]),
      # An installed program is the one an editor asks.
      asked: if(not here? or ready?, do: program),
      asked_listing: if(mine?, do: assigns.listings[program]),
      program_models: listing && listing.models,
      # The model the program takes when a member names none, marked among
      # its models; the empty value stays the member's way to follow it.
      program_default: listing && Map.get(listing, :default),
      options_here: options,
      access: if(here?, do: access_choices(listing), else: [])
    ]
  end

  attr :program, :string, required: true
  attr :listing, :any, default: nil
  attr :member, :string, default: nil
  attr :myself, :any, default: "#aqua-agents"

  # Where an ask stands in an editor: being asked, or why no list came,
  # with Try again. In the form that makes a crew member, one its driver
  # read signed out offers its Sign in too; a member's card offers its own
  # once it greys. A list that came says nothing.
  defp listing_line(%{listing: {:ok, _listed}} = assigns), do: ~H""

  defp listing_line(%{listing: :asking} = assigns) do
    ~H"""
    <p class="text-[11px] text-gray-400">Asking {program_title(@program)}…</p>
    """
  end

  defp listing_line(assigns) do
    ~H"""
    <p class="flex flex-wrap items-center gap-2 text-[11px]">
      <span
        :if={match?({kind, _} when kind in [:error, :signed_out], @listing)}
        data-test="listing-failed"
        class="text-amber-300"
      >
        {elem(@listing, 1)}
      </span>
      <button
        :if={is_nil(@member) and match?({:signed_out, _}, @listing)}
        type="button"
        phx-click="set_up"
        phx-value-program={@program}
        phx-value-start="sign_in"
        data-test="listing-sign-in"
        class="text-blue-400 hover:underline"
      >
        Sign in
      </button>
      <button
        type="button"
        phx-click="list_again"
        phx-value-program={@program}
        phx-value-member={@member}
        phx-target={@myself}
        data-test="list-again"
        class="text-blue-400 hover:underline"
      >
        Try again
      </button>
    </p>
    """
  end

  attr :canvases, :map, default: nil
  attr :asked, :boolean, default: false
  attr :pulling, :string, default: nil
  attr :said, :map, default: %{}
  attr :target, :any, required: true

  # The two canvas settings, the layout's `daily` and `workspace`, open and
  # focused when the page was asked for them (`?canvases=1`), and below
  # them each canvas CYFR ships that a pull would add, by its name and the
  # version the pull brings.
  defp canvas_settings(assigns) do
    ~H"""
    <div id="aqua-group-canvases" data-test="aqua-canvases" class="relative">
      <details
        id="aqua-canvases"
        open={@asked}
        phx-mounted={
          if @asked,
            do: JS.ignore_attributes(["open"]) |> JS.focus(to: "#aqua-canvas-daily-ref"),
            else: JS.ignore_attributes(["open"])
        }
        class="group/entries"
      >
        <summary class="flex min-h-11 cursor-pointer list-none items-center gap-2 py-2 pl-3 pr-3 hover:bg-gray-800/40 [&::-webkit-details-marker]:hidden">
          <span
            aria-hidden="true"
            class="text-gray-500 transition-transform group-open/entries:rotate-90"
          >
            ›
          </span>
          <span class="min-w-0 flex-1">
            <span class="text-xs font-medium text-gray-200">Canvases</span>
            <span class="block text-[11px] text-gray-500">
              The canvas each thread opens on. Aqua changes either when you ask it.
            </span>
          </span>
        </summary>
        <div class="space-y-3 px-3 pb-3">
          <p :if={is_nil(@canvases)} class="text-[11px] text-amber-300">
            Your layout cannot be read right now.
          </p>
          <.canvas_choice
            :if={@canvases}
            key="daily"
            label="The daily thread"
            named={@canvases.daily}
            choices={@canvases.choices}
            target={@target}
          />
          <.canvas_choice
            :if={@canvases}
            key="workspace"
            label="Workspace threads, unless Aqua names one"
            named={@canvases.workspace}
            choices={@canvases.choices}
            target={@target}
          />
          <div
            :if={@canvases && @canvases.offers != []}
            data-test="aqua-canvas-offers"
            class="divide-y divide-gray-800/70 border-t border-gray-800/70"
          >
            <div
              :for={offer <- @canvases.offers}
              id={"aqua-canvas-offer-" <> offer.name}
              data-test="aqua-canvas-offer"
              class="py-2"
            >
              <div class="grid grid-cols-[minmax(0,1fr)_auto] items-center gap-x-3">
                <span class="min-w-0 truncate text-xs">
                  <span class="font-medium text-gray-100">{offer.name}</span>
                  <span class="text-gray-400" data-test="aqua-canvas-offer-version">
                    {if offer.held, do: "#{offer.held} → #{offer.version}", else: offer.version}
                  </span>
                </span>
                <button
                  type="button"
                  phx-click="canvas_pull"
                  phx-value-ref={offer.ref}
                  phx-target={@target}
                  disabled={@pulling != nil}
                  data-test={if offer.held, do: "update", else: "install"}
                  class="rounded border border-gray-700 px-3 py-1 text-xs font-medium text-gray-100 hover:bg-gray-800 disabled:opacity-50"
                >
                  {pull_words(offer, @pulling == offer.ref)}
                </button>
              </div>
              <.notice said={@said[{:canvas, offer.ref}]} />
            </div>
          </div>
          <%!-- What the last canvas pull pulled, below the offers: the offer
            it answered leaves the list once its canvas is held. --%>
          <.notice said={@said[:canvas_pulled]} />
        </div>
      </details>
    </div>
    """
  end

  defp pull_words(%{held: nil}, false), do: "Install"
  defp pull_words(%{held: nil}, true), do: "Installing…"
  defp pull_words(_update, false), do: "Update"
  defp pull_words(_update, true), do: "Updating…"

  attr :key, :string, required: true
  attr :label, :string, required: true
  attr :named, :string, default: nil
  attr :choices, :list, required: true
  attr :target, :any, required: true

  # One setting: every installed canvas, the one named marked; a named
  # canvas that is not installed is shown as it is, with that said.
  defp canvas_choice(assigns) do
    assigns =
      assign(
        assigns,
        :missing,
        if(assigns.named && not Enum.any?(assigns.choices, &(&1.ref == assigns.named)),
          do: missing_words(assigns.named)
        )
      )

    ~H"""
    <form
      id={"aqua-canvas-" <> @key}
      data-test="aqua-canvas-setting"
      phx-change="canvas_set"
      phx-target={@target}
      phx-auto-recover="ignore"
      class="space-y-1"
    >
      <input type="hidden" name="key" value={@key} />
      <label for={"aqua-canvas-" <> @key <> "-ref"} class="block text-[11px] text-gray-300">
        {@label}
      </label>
      <p :if={@choices == [] and is_nil(@missing)} class="text-[11px] text-gray-500">
        No canvas is installed.
      </p>
      <select
        :if={@choices != [] or @missing}
        id={"aqua-canvas-" <> @key <> "-ref"}
        name="ref"
        class="w-full md:w-1/2 rounded bg-gray-950 border border-gray-700 px-2 py-1 text-xs text-gray-200 focus:border-blue-500 focus:outline-none"
      >
        <option :if={@missing} value={@named} selected>{@missing}, not installed</option>
        <option :for={choice <- @choices} value={choice.ref} selected={choice.ref == @named}>
          {choice_words(choice)}
        </option>
      </select>
      <p :if={@missing} data-test="aqua-canvas-missing" class="text-[11px] text-amber-300">
        {@missing} is not installed, so no canvas shows there until you pick one or install it.
      </p>
    </form>
    """
  end

  # A canvas by its name, and one of another publisher with its publisher.
  defp choice_words(%{name: name, publisher: publisher}) do
    if publisher == Prima.EntryPath.default_publisher(),
      do: name,
      else: "#{name} by #{publisher}"
  end

  defp missing_words(ref) do
    case Prima.EntryRef.parse(ref) do
      {:ok, %Prima.EntryRef{namespace: publisher, name: name}} ->
        choice_words(%{name: name, publisher: publisher})

      _unread ->
        ref
    end
  end

  attr :athanor, :any, default: nil
  attr :browser, :map, required: true

  # What the person's browser setting, the Browser group's switch, means,
  # and adding Aqua's browser while it is not added.
  defp browser_setting(assigns) do
    ~H"""
    <div id="aqua-browser" data-test="aqua-browser" class="space-y-2 px-3">
      <p class="text-[11px] text-gray-400">
        Aqua has a Chrome of its own that is yours alone, with a window for each thread. While this is on, Aqua opens, reads and acts on sites in it. Off, Aqua cannot use it and its windows close; your sign-ins in it stay.
      </p>
      <p class="text-[11px] text-gray-500">
        Aqua is told never to send, submit, buy or publish on a site without your word; that is its instruction, not a lock. A site you sign in to in this Chrome is open to Aqua too.
      </p>
      <p
        :if={@browser[:browser] == "not added"}
        class="text-[11px] text-gray-400"
        data-test="aqua-browser-add"
      >
        Aqua's browser is not added yet.
        <.link
          :if={@athanor}
          navigate={PrismWeb.Focus.path(@athanor, "/programs?add=browser&from=aqua")}
          class="text-blue-400 hover:underline"
        >
          Add Aqua's browser
        </.link>
      </p>
      <p :if={@browser[:browser] == "turned off in Programs"} class="text-[11px] text-amber-300">
        Aqua's browser is disabled on the Programs page; enable it there.
      </p>
      <p :if={@browser[:browser] == "named for another program"} class="text-[11px] text-amber-300">
        A program named aqua-browser is not Aqua's browser; rename or remove it on the Programs page.
      </p>
      <p
        :if={@browser[:apart] == "not added"}
        class="text-[11px] text-gray-400"
        data-test="aqua-browser-add-apart"
      >
        Work you ask Aqua to keep apart uses a second Chrome, with none of your sign-ins in it. It is not added yet.
        <.link
          :if={@athanor}
          navigate={PrismWeb.Focus.path(@athanor, "/programs?add=browser-apart&from=aqua")}
          class="text-blue-400 hover:underline"
        >
          Add the second browser
        </.link>
      </p>
      <p :if={@browser[:apart] == "turned off in Programs"} class="text-[11px] text-amber-300">
        Aqua's second browser is disabled on the Programs page; enable it there.
      </p>
      <p :if={@browser[:apart] == "named for another program"} class="text-[11px] text-amber-300">
        A program named aqua-browser-apart is not Aqua's second browser; rename or remove it on the Programs page.
      </p>
    </div>
    """
  end

  attr :option, :map, required: true
  attr :name, :string, required: true
  attr :value, :any, default: nil

  # One option's input, by the kind the brain declares: a choice for an
  # enum or a boolean, a field for a string or an integer. Empty is the
  # brain's own default.
  defp option_input(%{option: %{"kind" => kind}} = assigns) when kind in ["enum", "boolean"] do
    assigns =
      assign(
        assigns,
        :choices,
        if(kind == "enum", do: assigns.option["values"], else: ["true", "false"])
      )

    ~H"""
    <select
      name={@name}
      aria-label={@option["name"]}
      disabled={@choices == []}
      class="flex-1 rounded bg-gray-950 border border-gray-700 px-2 py-1 text-xs text-gray-200 focus:border-blue-500 focus:outline-none disabled:cursor-not-allowed disabled:opacity-70"
    >
      <option value="" selected={is_nil(@value)}>default{default_label(@option)}</option>
      <option :for={choice <- @choices} value={choice} selected={to_string(@value) == choice}>
        {choice}
      </option>
      <option :if={@value not in [nil, ""] and to_string(@value) not in @choices} selected>
        {@value}
      </option>
    </select>
    """
  end

  defp option_input(assigns) do
    ~H"""
    <input
      type={if @option["kind"] == "integer", do: "number", else: "text"}
      name={@name}
      value={@value}
      phx-debounce="blur"
      aria-label={@option["name"]}
      placeholder={"default" <> default_label(@option)}
      class="flex-1 rounded bg-gray-950 border border-gray-700 px-2 py-1 text-xs text-gray-200 placeholder-gray-600 focus:border-blue-500 focus:outline-none"
    />
    """
  end

  defp default_label(%{"default" => default}), do: " (#{default})"
  defp default_label(_option), do: ""

  attr :brains, :list, required: true
  attr :value, :string, required: true

  # A program a select holds that is offered no more, found signed out
  # when it was asked: it stands alone, so the select names what was
  # chosen and no other.
  defp withdrawn(%{value: "program:" <> name} = assigns) do
    assigns =
      assigns
      |> assign(:title, program_title(name))
      |> assign(:withdrawn?, not Enum.any?(assigns.brains, &(&1.value == assigns.value)))

    ~H"""
    <option :if={@withdrawn?} value={@value} selected>{@title}</option>
    """
  end

  attr :brains, :list, required: true
  attr :chosen, :string, default: nil

  # The programs, then the connected keys, each group named.
  defp brain_choices(assigns) do
    ~H"""
    <%= for {kind, label} <- [program: "Programs", key: "Keys"],
            listed = Enum.filter(@brains, &(&1.kind == kind)),
            listed != [] do %>
      <optgroup label={label}>
        <option :for={brain <- listed} value={brain.value} selected={brain.value == @chosen}>
          {brain.title}
        </option>
      </optgroup>
    <% end %>
    """
  end

  @doc """
  The form that makes a crew member, the one way to make one, open once
  New crew member is pressed: the name the person gives it, the program
  or key it runs on (`brains/4`), a model that one lists, each option it
  declares for that model, a program's Access selection
  (`access_select/1`), and what it is good at and should avoid.
  `listings` is what each program asked answered, and `draft` what the
  form holds, as the roster keeps it. While a program chosen is asked,
  the models it listed last (`known`, `Aqua.known_program/2`) are shown:
  they name a choice and authorize no Make, which takes only this ask's
  list (`makeable/4`), so Make is not offered until it came and the form
  says so. Its events are the roster's. Nothing is shown
  while no program or key can be chosen and none was.
  """
  attr :id, :string, required: true
  attr :brains, :list, required: true
  attr :listings, :map, required: true
  attr :known, :map, default: %{}
  attr :draft, :map, required: true

  def member_form(%{brains: [], draft: %{open: false}} = assigns), do: ~H""

  def member_form(%{draft: %{open: false}} = assigns) do
    ~H"""
    <button
      id={@id <> "-open"}
      type="button"
      phx-click="new_member"
      phx-target="#aqua-agents"
      class="rounded bg-blue-600 hover:bg-blue-500 px-2 py-0.5 text-[11px] font-medium text-white"
    >
      New crew member
    </button>
    """
  end

  def member_form(assigns) do
    params = assigns.draft.params
    brain = Enum.find(assigns.brains, &(&1.value == params["brain"]))

    program =
      case params["brain"] do
        "program:" <> name -> name
        _key_or_none -> nil
      end

    listing =
      program && (listed(assigns.listings, program) || last_listed(assigns, program))

    asking? = program != nil and assigns.listings[program] == :asking

    models =
      cond do
        is_nil(brain) -> nil
        is_nil(program) -> brain.models
        listing -> Enum.map(listing.models, &{&1.id, &1.name})
        true -> nil
      end

    options =
      cond do
        is_nil(program) -> assigns.draft.options
        brain && listing -> effort_option(listing, params["model"])
        true -> []
      end

    assigns =
      assigns
      |> assign(:params, params)
      |> assign(:program, program)
      |> assign(:asking?, asking?)
      |> assign(:models, models)
      |> assign(:options, options)
      |> assign(:access, if(brain, do: access_choices(listing), else: []))
      |> assign(:chosen, params["options"] || %{})

    ~H"""
    <form
      id={@id}
      phx-change="draft_member"
      phx-submit="make_member"
      phx-auto-recover="ignore"
      phx-target="#aqua-agents"
      class="space-y-1"
    >
      <p class="font-medium text-gray-100">New crew member</p>
      <div class="flex flex-wrap items-center gap-2">
        <input
          type="text"
          name="name"
          value={@params["name"]}
          aria-label="Name"
          placeholder="Name, such as Opus"
          pattern="[A-Za-z0-9][A-Za-z0-9_-]*"
          title="Letters, digits, - and _"
          required
          class="rounded bg-gray-950 border border-gray-700 px-2 py-1 text-xs text-gray-200 placeholder-gray-600 focus:border-blue-500 focus:outline-none"
        />
        <select
          name="brain"
          aria-label="Program or key"
          class="rounded bg-gray-950 border border-gray-700 px-2 py-1 text-xs text-gray-200 focus:border-blue-500 focus:outline-none"
        >
          <option value="">Choose a program or key</option>
          <.withdrawn :if={@program} brains={@brains} value={@params["brain"]} />
          <.brain_choices brains={@brains} chosen={@params["brain"]} />
        </select>
        <.listing_line :if={@program} program={@program} listing={@listings[@program]} />
        <select
          :if={@models}
          name="model"
          aria-label="Model"
          class="rounded bg-gray-950 border border-gray-700 px-2 py-1 text-xs text-gray-200 focus:border-blue-500 focus:outline-none"
        >
          <option value="">Choose a model</option>
          <option :for={{id, name} <- @models} value={id} selected={id == @params["model"]}>
            {name}
          </option>
        </select>
        <label
          :for={option <- @options}
          class="flex items-center gap-2 text-[11px] text-gray-400"
        >
          <span class="text-[10px] uppercase tracking-wider text-gray-500">{option["name"]}</span>
          <.option_input
            option={option}
            name={"options[" <> option["name"] <> "]"}
            value={@chosen[option["name"]]}
          />
        </label>
        <.access_select
          :if={@access != []}
          access={@access}
          value={@chosen["access"]}
          name="options[access]"
          label="Access"
        />
        <input
          type="text"
          name="description"
          value={@params["description"]}
          aria-label="Good at"
          placeholder="Good at (optional)"
          class="rounded bg-gray-950 border border-gray-700 px-2 py-1 text-xs text-gray-200 placeholder-gray-600 focus:border-blue-500 focus:outline-none"
        />
        <input
          type="text"
          name="avoid"
          value={@params["avoid"]}
          aria-label="Avoid"
          placeholder="Avoid (optional)"
          class="rounded bg-gray-950 border border-gray-700 px-2 py-1 text-xs text-gray-200 placeholder-gray-600 focus:border-blue-500 focus:outline-none"
        />
        <button
          type="submit"
          disabled={@asking?}
          class="rounded bg-blue-600 hover:bg-blue-500 px-2 py-0.5 text-[11px] font-medium text-white disabled:opacity-50"
        >
          Make crew member
        </button>
        <p :if={@asking?} data-test="make-waits" class="text-[11px] text-gray-400">
          Its list is being read again. You can make the crew member once it is here.
        </p>
      </div>
    </form>
    """
  end

  # While the program is asked, the list it gave last, when it named any
  # model.
  defp last_listed(%{listings: listings, known: known}, program) do
    case {listings[program], get_in(known, [program, :listing])} do
      {:asking, %{models: [_ | _]} = listing} -> listing
      _none -> nil
    end
  end

  @doc """
  A program brain's Access selection: the choices its driver listed
  (`Aqua.program_listing/2`), two or more, each in the driver's own words,
  the member's stored one chosen, else the first, the driver's own
  default.
  """
  attr :access, :list, required: true
  attr :value, :string, default: nil
  attr :name, :string, required: true
  attr :label, :string, required: true

  def access_select(assigns) do
    ~H"""
    <label class="flex items-center gap-2 text-[11px] text-gray-400">
      <span class="text-[10px] uppercase tracking-wider text-gray-500">Access</span>
      <select
        name={@name}
        aria-label={@label}
        data-test="access"
        class="rounded bg-gray-950 border border-gray-700 px-2 py-1 text-xs text-gray-200 focus:border-blue-500 focus:outline-none"
      >
        <option :for={choice <- @access} value={choice.id} selected={choice.id == @value}>
          {choice.name}
        </option>
      </select>
    </label>
    """
  end
end
