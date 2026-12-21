# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.AquaLive.AgentsComponent do
  @moduledoc """
  The soul and its crew, drawn as the row of what Aqua runs on and the
  crew's rows. The soul has a prompt, whose
  editor this section holds and the page's Advanced opens
  (`editor_edit_prompt`, sent here from the page), and the
  tools every crew member is offered too, kept under Tool Permissions
  (`PrismWeb.AquaLive.ToolsComponent`), and runs on the crew member its row names, chosen
  with that row's Change or by the page's second step (`run_aqua_on`), whose brain, model and options it
  takes; while that member does not stand, the row says why in the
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
  driver's words. Access stands in the form and the editor for every
  program from the first drawing, closed until the list came and while
  the driver lists fewer than two choices, showing the one it lists: a
  closed control sends none, so the driver runs its first. A member's
  stored access is kept.

  A write is decided on the member as it is stored then, read at the
  write, and on a list asked in this opening of its editor. The model and
  the options that list allows are checked together and written
  together. An earlier opening's list names what is shown and authorizes
  nothing, and neither does an ask pending or failed: the edit is refused
  with Try again, and what is stored stands.

  A row reads Ready only for a key whose models answered or a program the
  page's ask found signed in (`known/4`). It offers Sign in while that ask
  found its program signed out, and Set up while the athanor has no row
  of its program's name, each opening the page's Set up window
  (`PrismWeb.SetUpComponent`). What a press caused is said beside its
  button (`say/4`). Every write goes
  through the `aqua` tool, the gate every writer of an agent file goes
  through; a write that changes a file's provenance asks the page to
  re-read it (`{:refresh, :agents}`), since the chips and the removal
  verbs come off that read.
  """

  use PrismWeb, :live_component

  import PrismWeb.AquaLive.Section

  alias Phoenix.LiveView.JS
  alias PrismWeb.AquaLive.AvatarComponent
  alias PrismWeb.AquaLive.Catalog

  # `field` names exactly what the forms edit — never an arbitrary map key.
  # An unconstrained key could name an action of its own or write any
  # field, the system prompt included, from an event the templates never
  # send.
  @editable_fields ~w(title description avoid)

  # The sizes in pixels a crew member's face is shown at, on its row and
  # beside what Aqua runs on.
  @row 48
  @seat 36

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
     |> assign(:faces, %{row: %{}, seat: %{}})
     |> assign(:refused, [])
     |> assign(:model_status, %{})
     |> assign(:brain_options, %{})
     # What the form that makes a crew member holds, as its last change
     # sent it, once a press opened it: the options of a model picked on a
     # key are read with the open editors'.
     |> assign(:making, false)
     # The member the last Make wrote, marked on its row until the next
     # press here.
     |> assign(:made, nil)
     |> assign(:draft, %{})
     # The editors a press opened, by member: each with the program or key
     # chosen in it to move the member to (`to`, or nil) and the programs
     # this opening asked, whose lists alone authorize its writes.
     |> assign(:editing, %{})
     |> assign(:standing, [])
     |> assign(:program_listings, %{})
     |> assign(:heard, %{})
     |> assign(:checking, [])
     # The programs being installed or updated, as the page waits on them.
     |> assign(:installs, [])
     # What each member's line said of its program since the page opened,
     # and the next step's buttons it stood with, by member
     # (`remember_lines/1`): their room is kept while the page stands.
     |> assign(:line_room, %{})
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
        &{:noreply, &1 |> load_agents() |> assign(:loaded, true) |> remember_lines()}
      )

    {:ok, socket}
  end

  # A pack changed (`Cyfr.Bus.PacksChanged`), which a face may wear a part
  # of: the faces, and what each open editor's picker offers, read again.
  def update(%{packs_changed: true}, %{assigns: %{loaded: true, crew: crew}} = socket) do
    {:noreply, socket} =
      CyfrWeb.ContextGuard.guard(
        socket,
        &{:noreply, assign(&1, :faces, faces(&1.assigns.context, crew))}
      )

    for %{"name" => name} <- crew,
        is_map_key(socket.assigns.editing, name),
        do: send_update(AvatarComponent, id: "aqua-avatar-" <> name, packs_changed: true)

    {:ok, socket}
  end

  def update(%{packs_changed: true}, socket), do: {:ok, socket}

  # The ask card's yes (`PrismWeb.SystemLayer.ask/3`): the act it named.
  def update(%{asked: {event, params}}, socket) do
    {:noreply, socket} = handle_event(event, params, socket)
    {:ok, socket}
  end

  def update(assigns, socket) do
    {:noreply, socket} =
      CyfrWeb.ContextGuard.guard(assign(socket, assigns), &{:noreply, remember_lines(&1)})

    {:ok, socket}
  end

  # What each member's line shows of its program now (`line/4`), Aqua's card
  # under Aqua's own name, remembered for as long as the page stands, so a
  # check's start or end makes no line shorter; and the button it offered
  # last before a check, or none (`offered`), which stands through it, and
  # the time beside its Check again (`checked_at`).
  defp remember_lines(%{assigns: %{loaded: true, context: %{}} = assigns} = socket) do
    known = known(assigns.context, assigns.standing, assigns.program_accounts, assigns.checking)
    soul = assigns[:soul]

    room =
      for member <- List.wrap(soul) ++ assigns.crew, into: assigns.line_room do
        brain = if member == soul, do: soul_brain(soul, assigns.crew), else: member
        status = Map.get(assigns.model_status, member["name"])
        standing = standing(status, brain, known, assigns[:providers])
        program = program_of(member)
        told? = member != soul and soul != nil and soul["member"] == member["name"]
        {why, next} = line(standing, known[program], assigns.heard[program], told?)
        room = assigns.line_room[member["name"]] || no_room()

        {member["name"],
         %{
           said: Enum.uniq(room.said ++ List.wrap(why)),
           stood: Enum.uniq(room.stood ++ List.wrap(next)),
           offered: if(standing == :checking, do: room.offered, else: next),
           checked_at: if(next == :check, do: known[program].checked.at, else: room.checked_at)
         }}
      end

    if room == assigns.line_room, do: socket, else: assign(socket, :line_room, room)
  end

  defp remember_lines(socket), do: socket

  defp no_room, do: %{said: [], stood: [], offered: nil, checked_at: nil}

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

  # Try again on a member's line asks its program for its list, but while
  # the button cannot be pressed.
  def handle_event("ask_again", %{"program" => program}, socket) when is_binary(program) do
    CyfrWeb.ContextGuard.guard(socket, fn %{assigns: assigns} = socket ->
      known = known(assigns.context, assigns.standing, assigns.program_accounts, assigns.checking)
      if not checking?(known, program), do: send(self(), {:ask_programs, [program]})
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

  # The editor opens on the soul's prompt as it is now, with the digest
  # `get` names for it, so a save over a prompt changed elsewhere since is
  # refused as a conflict. Only the soul has a prompt.
  def handle_event("editor_edit_prompt", %{"name" => name}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case call_aqua(socket.assigns.context, "get", %{"name" => name}) do
        {:ok, agent} ->
          # "Prompt saved." speaks of the save before: an editor opened
          # again is a new one.
          # What a press of Edit prompt caused is said beside it, where the
          # page draws the button (`PrismWeb.AquaLive`, Advanced).
          send(self(), {:prompt_said, nil})

          {:noreply,
           socket
           |> assign(:editor_editing_prompt, name)
           |> assign(:editor_prompt_content, agent.content)
           |> assign(:editor_prompt_digest, agent[:content_digest])}

        {:error, reason} ->
          send(
            self(),
            {:prompt_said, {:error, "Could not open the prompt: #{error_message(reason)}"}}
          )

          {:noreply, socket}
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

          send(self(), {:prompt_said, {:ok, "Prompt saved."}})
          {:noreply, assign(socket, :editor_editing_prompt, nil)}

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
          {:noreply, update(socket, :said, &Map.delete(&1, {:member, :choice}))}

        {:error, reason} ->
          {:noreply,
           say(socket, {:member, :choice}, :error, "Not changed: #{error_message(reason)}")}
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

  # Step 2 of the page's set-up, in one press: Aqua is put on a crew
  # member of the program or key chosen, the one that already runs on
  # that model if the crew holds one, else one made now and named for the
  # program or the provider. A key's model is one its provider listed; a
  # program's is one its list of this view names, or its own default
  # when none is picked. Nothing is asked: making a member and choosing
  # Aqua's ask nothing.
  def handle_event("run_aqua_on", %{"brain" => brain} = params, socket) when is_binary(brain) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      model = if params["model"] in [nil, ""], do: nil, else: params["model"]
      ctx = socket.assigns.context

      with {:ok, named} <- named(brain, socket),
           :ok <- runnable_model(socket, brain, model),
           {:ok, member} <- member_on(socket, named, brain, model),
           {:ok, _updated} <-
             call_aqua(ctx, "update", %{
               "name" => Prima.AgentRef.soul_name(),
               "member" => member
             }) do
        send(self(), {:refresh, :agents})
        send(self(), {:refresh, :setup})
        send(self(), {:run_on_said, nil})
        {:noreply, assign(socket, :made, nil)}
      else
        :error ->
          send(self(), {:refresh, :setup})
          run_on_refused(socket, @not_connected)

        :unlisted ->
          run_on_refused(socket, @unlisted)

        :not_offered ->
          run_on_refused(socket, @not_offered)

        {:error, reason} ->
          send(self(), {:refresh, :agents})
          run_on_refused(socket, "Aqua was not put on it: #{error_message(reason)}")
      end
    end)
  end

  defp run_on_refused(socket, sentence) do
    send(self(), {:run_on_said, sentence})
    {:noreply, socket}
  end

  defp runnable_model(socket, "reagent:" <> provider, model) do
    if is_binary(model) and model in List.wrap(socket.assigns.models_by_provider[provider]),
      do: :ok,
      else: :not_offered
  end

  defp runnable_model(_socket, "program:" <> _program, nil), do: :ok

  defp runnable_model(socket, "program:" <> program, model) do
    case listed(socket.assigns.program_listings, program) do
      nil -> :unlisted
      listing -> if Enum.any?(listing.models, &(&1.id == model)), do: :ok, else: :not_offered
    end
  end

  # The crew member Aqua is put on: one that stands on this program or
  # key and model already, else one made on it.
  defp member_on(socket, named, brain, model) do
    on = Map.put(named, "model", model)

    case Enum.find(socket.assigns.crew, &(&1["disabled"] != true and brain_of(&1) == on)) do
      %{"name" => name} ->
        {:ok, name}

      nil ->
        {name, title} = new_name(socket.assigns.agents, brain)

        created =
          call_aqua(
            socket.assigns.context,
            "create",
            named
            |> Map.reject(fn {_brain, value} -> is_nil(value) end)
            |> Map.merge(%{"name" => name, "title" => title, "options" => %{}})
            |> Prima.MapUtil.put_present("model", model)
          )

        with {:ok, _created} <- created, do: {:ok, name}
    end
  end

  # A made member's name and title: its program's or provider's, numbered
  # from 2 while an agent holds that name. A name is letters, digits, `_`
  # and `-`, so what else a title holds reads `-` in it.
  defp new_name(agents, brain) do
    title = brain_name(brain)
    base = title |> String.replace(~r/[^A-Za-z0-9_-]+/, "-") |> String.trim("-")
    base = if base == "", do: "Aqua-member", else: base
    taken = MapSet.new(agents, & &1["name"])

    1
    |> Stream.iterate(&(&1 + 1))
    |> Enum.find_value(fn
      1 -> not MapSet.member?(taken, base) && {base, title}
      n -> not MapSet.member?(taken, "#{base}-#{n}") && {"#{base}-#{n}", "#{title} #{n}"}
    end)
  end

  defp brain_name("program:" <> program), do: program_title(program)
  defp brain_name("reagent:" <> provider), do: provider

  @doc """
  How Aqua stands, read from the roster's last read (`read`, as the page
  holds it) and what the page knows now: `:none` while it names no crew
  member that stands in the crew, else the state its member's row reads
  (`:ready`, `:key_saved`, `:signed_out`, `:not_ready` and the rest), but
  `:down` for one whose key's provider refused or gave no answer.
  """
  @spec aqua_state(map() | nil, map(), term(), map()) :: atom()
  def aqua_state(%{aqua: %{} = soul, holder: %{} = holder} = read, known, providers, down) do
    down = down[holder["name"]]
    standing = standing(read.holder_status, holder, known, providers)

    if down != nil and member_state(soul, standing, nil) != :not_ready,
      do: :down,
      else: member_state(soul, standing, down)
  end

  def aqua_state(_no_member, _known, _providers, _down), do: :none

  @impl true
  def handle_async(:brain_options, {:ok, {tag, options}}, socket),
    do:
      CyfrWeb.ContextGuard.deliver(
        socket,
        tag,
        &{:noreply, assign(&1, :brain_options, options)}
      )

  def handle_async(:brain_options, {:exit, _reason}, socket), do: {:noreply, socket}

  # What a press caused, kept by the place beside the button that caused
  # it: a crew member's row, the form that makes one, or Aqua's prompt.
  # A later one said there replaces it.
  defp paths_or_nothing([]), do: "nothing"
  defp paths_or_nothing(paths), do: Enum.join(paths, ", ")

  # A notice's sentence where it is a refusal, for the field it stands under.
  defp said_refusal({:error, sentence}), do: sentence
  defp said_refusal(_none), do: nil

  defp say(socket, place, kind, text),
    do: update(socket, :said, &Map.put(&1, place, {kind, text}))

  # ============================================================================
  # The roster
  # ============================================================================

  @doc """
  The crew as the page reads it to say how Aqua stands (`aqua_state/4`),
  for a surface beside the page, or nil when it cannot be read.
  """
  @spec read(Sanctum.Context.t()) :: map() | nil
  def read(ctx) do
    case roster(ctx, %{}) do
      {agents, _refused, nil} ->
        {soul, crew} = soul_and_crew(agents)
        brains_read(soul, crew, Aqua.model_status(ctx, agents))

      _unread ->
        nil
    end
  end

  # Aqua and its crew as they are listed, each in the roster's string-keyed
  # projection, the members the list refused, and why it could not be read.
  defp roster(ctx, provenance) do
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
          "avatar" => g[:avatar],
          "tools" => g[:tools] || [],
          "tools_mode" => g[:tools_mode],
          "disabled" => g[:disabled] == true,
          "member" => g[:member],
          "member_refusal" => g[:member_refusal],
          "provenance" => Map.get(provenance, Enum.join(Aqua.agent_file_path(g.name), "/"))
        }
      end

    {agents, refused, unread}
  end

  defp soul_and_crew(agents) do
    soul_type = Aqua.agent_soul_type()
    {soul, crew} = Enum.split_with(agents, &(&1["type"] == soul_type))
    {List.first(soul), Enum.sort_by(crew, & &1["name"])}
  end

  defp load_agents(socket) do
    ctx = socket.assigns.context
    {agents, refused, unread} = roster(ctx, socket.assigns.provenance)
    {soul, crew} = soul_and_crew(agents)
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
    |> assign(:faces, faces(ctx, crew))
    |> assign(:refused, refused)
    |> assign(:model_status, status)
    |> load_brain_options(agents, status)
  end

  # The crew's faces at the sizes they are shown: a row's, and the one beside
  # what Aqua runs on.
  defp faces(ctx, crew) do
    drawn = Aqua.faces(ctx, [@row, @seat], Enum.map(crew, & &1["name"]))
    %{row: drawn[@row], seat: drawn[@seat]}
  end

  defp brains_read(soul, crew, status) do
    ready? = &match?({:ready, _}, status[&1])

    %{
      soul: soul && soul["name"],
      soul_ready: soul != nil and ready?.(soul["name"]),
      soul_state: soul && state_of(status[soul["name"]]),
      soul_program: soul && program_of(soul),
      member: soul && soul["member"],
      # Aqua as its file stands, the member it names, and how that
      # member's brain reads (`aqua_state/4`).
      aqua: soul,
      holder: soul && Enum.find(crew, &(&1["name"] == soul["member"])),
      holder_status: soul && status[soul["name"]],
      crew: length(crew),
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

  # What a form offers beside a program's model, for `model`, while
  # `listing` is the list it offers (nil until one came) and `last` the one
  # the program gave before: its effort and its access, each standing from
  # the first and closed until the list came, so the list fills them in
  # place. Access shows the choices the list names, or the last list's
  # while it is asked, and stays closed while they are fewer than two.
  defp program_controls(listing, last, model) do
    access = (listing || last || %{})[:access] || []

    %{
      options: effort_option(listing || %{models: []}, model),
      access: access,
      access_closed: is_nil(listing) or length(access) < 2
    }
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
  else `:checking`, or `:not_checked` where the page marks it `:unasked`,
  nothing being out or waiting for it. Beside it, what
  `Aqua.known_program/2` keeps: the `listing` it last gave, which names a
  stored choice and grants nothing, the `version` it last named, how it
  last answered, `checked`, whether it is being installed now,
  `installing`, and why its last install failed, `install`; `checking`,
  whether it is one of the programs the page names as being checked now;
  and `was`, the account it stood on before the page heard from it, which
  a press's ask leaves standing while it runs.
  """
  @spec known(term(), [String.t()], map(), [String.t()]) :: map()
  def known(ctx, programs, accounts, checking) do
    Map.new(programs, fn program ->
      known = Aqua.known_program(ctx, %{"program" => program})

      {program,
       %{
         account: account(Map.fetch(accounts, program), known),
         listing: known.listing,
         version: known.version,
         checked: known.checked,
         installing: known.installing,
         install: known.install,
         checking: program in checking or known.checking,
         was: account(:error, known)
       }}
    end)
  end

  # A program stands as the page's own last ask answered, which a check's
  # end takes back (`PrismWeb.AquaLive`), so the owner's word stands after
  # it. One the page has not heard from yet stands as it was last known:
  # signed in or out as its driver said, neither where it listed without
  # saying, not checked where it last gave no answer, and where nothing is
  # known of it checking while it is asked.
  defp account({:ok, answered}, _known) when answered != :unasked, do: answered
  defp account(_unheard, %{account: account}) when account != nil, do: account
  defp account(_unheard, %{listing: listing}) when listing != nil, do: nil
  defp account(_unheard, %{checked: %{ready: false}}), do: :not_checked
  defp account({:ok, :unasked}, _nothing_known), do: :not_checked
  defp account(:error, _nothing_known), do: :checking

  @doc "Whether the program named `program` is being checked, by the page or its owner (`known/4`)."
  @spec checking?(map(), String.t() | nil) :: boolean()
  def checking?(known, program), do: match?(%{checking: true}, known[program])

  @doc """
  Whether Check again of the program named `program` cannot be pressed, for
  its button and for its event: it is being checked, being installed or
  updated (`installs`, as the page waits on them), or its last install
  failed.
  """
  @spec check_off?(map(), [String.t()], String.t() | nil) :: boolean()
  def check_off?(known, installs, program) do
    checking?(known, program) or program in installs or
      match?(%{installing: true}, known[program]) or match?(%{install: %{}}, known[program])
  end

  @doc """
  The programs of `programs` a member can be put on: each but those known
  signed out.
  """
  @spec runnable([String.t()], map()) :: [String.t()]
  def runnable(programs, known), do: Enum.reject(programs, &signed_out?(known, &1))

  @doc """
  Whether the page's ask found the program named `program` signed out
  (`known/4`), the one thing that greys: never one not yet answered, and
  never an error's reading.
  """
  @spec signed_out?(map(), String.t() | nil) :: boolean()
  def signed_out?(_known, nil), do: false
  def signed_out?(known, program), do: get_in(known, [program, :account]) == :signed_out

  # How a brain stands on its card: a program being installed or checked,
  # as that; one found signed out, whatever else it waits on, since what is known is a
  # standing row's alone; a ready reagent as the page's read of its key
  # row says (`key_standing/2`); a ready program as the
  # page's ask was answered (`known/4`), its last answer having failed or
  # not come said before that, as the program's own row says it
  # (`PrismWeb.SetUpComponent.unanswered/1`), unless that was the default
  # model's failure and the member names another, and when it said neither,
  # needing no sign-in for a program that answers unsigned, else
  # installed.
  defp standing(status, agent, known, providers) do
    program = program_of(agent)
    ready? = match?({:ready, _name}, status)

    cond do
      ready? and match?(%{installing: true}, known[program]) -> :installing
      ready? and match?(%{checking: true}, known[program]) -> :checking
      ready? and match?(%{install: %{kind: :missing}}, known[program]) -> :not_installed
      ready? and match?(%{install: %{}}, known[program]) -> :install_failed
      signed_out?(known, program) -> :signed_out
      not ready? -> nil
      is_nil(program) -> key_standing(agent, providers)
      true -> answered_standing(known[program], program, agent["model"])
    end
  end

  defp answered_standing(known, program, model) do
    failed = if speaks_for?(known, model), do: PrismWeb.SetUpComponent.unanswered(known)
    failed || known[:account] || unsigned(program)
  end

  # Whether how the program last answered speaks for a member on `model`: a
  # check asks the program's default model, so once the program listed its
  # models a failed one says nothing of a member that names another.
  defp speaks_for?(%{checked: %{ready: false} = checked, listing: %{} = listing}, model)
       when model not in [nil, ""],
       do: checked[:asked] == :models or model == listing[:default]

  defp speaks_for?(_known, _model), do: true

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
       |> assign(:made, name)
       |> update(:said, &Map.delete(&1, "new_member"))}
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
          known(assigns.context, assigns.standing, assigns.program_accounts, assigns.checking)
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
    known = known(assigns.context, assigns.standing, assigns.program_accounts, assigns.checking)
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
      |> assign(:named, assigns.soul != nil and assigns.soul["member"] not in [nil, ""])
      # The members Aqua can be put on in the holder's place: each enabled
      # one whose program is not known signed out and whose key reads up.
      |> assign(
        :choices,
        for(
          member <- assigns.crew,
          assigns.soul != nil and member["name"] != assigns.soul["member"],
          member["disabled"] != true,
          not signed_out?(known, program_of(member)),
          assigns.down[member["name"]] == nil,
          do: member
        )
      )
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
    <div id="aqua-agents" phx-hook="LocalTimes" class="space-y-6">
      <%!-- What Aqua runs on, in every state: the member, its program or
            key and model, each said once; that it runs on none yet; the
            way to another member where there is one; and why the one
            named does not stand. --%>
      <section
        :if={@soul}
        id="aqua-runs-on"
        aria-label="What Aqua runs on"
        class="rounded-lg border border-border-default bg-surface-raised p-5"
      >
        <div class="flex flex-wrap items-center justify-between gap-x-4 gap-y-2">
          <%!-- Names a member the crew holds, never one it lacks. --%>
          <p :if={@holder} data-test="aqua-runs-on" class="min-w-0 text-read text-text-secondary">
            <.face
              src={@faces.seat[@holder["name"]]}
              class="-my-2 mr-1 inline-block h-9 w-9 align-middle"
            /> Aqua runs on
            <b class="font-semibold text-text-primary">{member_title(@crew, @holder["name"])}</b>
            · {runs_on_once(@holder, @known, member_title(@crew, @holder["name"]))}
          </p>
          <p :if={not @named} data-test="aqua-runs-on-none" class="text-read text-text-secondary">
            Aqua runs on no crew member yet.
          </p>
          <.button
            :if={@named and @choices != []}
            variant="ghost"
            size="sm"
            id="aqua-runs-on-change"
            phx-click={JS.toggle(to: "#aqua-runs-on-form") |> JS.focus(to: "#aqua-runs-on-member")}
            aria-controls="aqua-runs-on-form"
          >
            Change
          </.button>
        </div>
        <form
          :if={@choices != []}
          id="aqua-runs-on-form"
          phx-change="editor_set_member"
          phx-target={@myself}
          class={["mt-4 max-w-sm", @named && "hidden"]}
        >
          <.form_field
            label="Crew member"
            for="aqua-runs-on-member"
            refusal={said_refusal(@said[{:member, :choice}])}
          >
            <select
              id="aqua-runs-on-member"
              name="member"
              aria-describedby="aqua-runs-on-member-refusal"
              class={["w-full", field_class()]}
            >
              <option :if={not @named} value="" selected>Choose a crew member</option>
              <option
                :for={member <- [@holder | @choices]}
                :if={member}
                value={member["name"]}
                selected={member["name"] == @soul["member"]}
              >
                {member["title"] || member["name"]}
              </option>
            </select>
          </.form_field>
        </form>
        <div id="aqua-card-aqua" class="mt-2 space-y-1 empty:mt-0">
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
            known={@known}
            heard={@heard}
            room={@line_room[@soul["name"]] || no_room()}
            installs={@installs}
          />
        </div>
      </section>

      <section
        id="aqua-crew"
        aria-labelledby="aqua-crew-title"
        class="@container rounded-lg border border-border-default bg-surface-raised"
      >
        <div class="flex flex-wrap items-baseline gap-x-4 gap-y-1 border-b border-border-default px-4 py-3">
          <h3 id="aqua-crew-title" class="text-note font-medium text-text-primary">Crew</h3>
          <p class="text-label text-text-secondary">
            Each crew member is a model on one of your programs or keys.
          </p>
        </div>

        <%!-- Why the roster could not be read: a fault's words, or the
              sentence that says what to change in a soul still holding
              `tool_policy`. --%>
        <p
          :if={@loaded and @agents_unread != nil}
          data-test="agents-unavailable"
          class="px-4 py-6 text-center text-label text-status-warning"
        >
          {@agents_unread}
        </p>
        <p
          :if={@loaded and @soul == nil and is_nil(@agents_unread)}
          class="px-4 py-6 text-center text-label text-text-muted"
        >
          Aqua's own file is missing. It comes with CYFR — restore the shipped files below to bring it back.
        </p>

        <div class="divide-y divide-border-default">
          <.crew_row
            :for={member <- @crew}
            myself={@myself}
            context={@context}
            agent={member}
            face={@faces.row[member["name"]]}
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
            made={@made == member["name"]}
            heard={@heard}
            room={@line_room[member["name"]] || no_room()}
            installs={@installs}
          />
          <div
            :for={member <- @refused}
            id={"aqua-refused-#{member.name}"}
            data-test="crew-refused"
            class="px-4 py-3 text-label text-status-warning"
          >
            {member.reason}
          </div>
        </div>

        <%!-- Offered once the roster is read: the one form that makes a
              crew member, and what its last Make or removal said. --%>
        <div
          :if={@loaded and is_nil(@agents_unread)}
          class="space-y-1 border-t border-border-default px-4 py-3 text-label text-text-secondary"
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
          <p
            :if={@brains == [] and not @making}
            data-test="new-member-waits"
            class="text-text-secondary"
          >
            Connect a program or add a key to make a crew member.
          </p>
          <.notice said={@said["new_member"]} />
          <.notice said={@said["crew"]} />
        </div>
      </section>

      <!-- Prompt editor modal — the soul's prompt -->
      <.modal
        id="prompt-editor"
        show={not is_nil(@editor_editing_prompt)}
        size="wide"
        on_cancel={JS.push("editor_cancel_prompt", target: @myself)}
      >
        <div class="flex items-center justify-between border-b border-border-default px-4 py-3">
          <h3 class="text-note font-medium text-text-primary">
            Edit prompt —
            <code class="font-mono text-text-primary underline">{@editor_editing_prompt}</code>
          </h3>
          <button
            type="button"
            phx-click="editor_cancel_prompt"
            phx-target={@myself}
            class="icon-button"
            aria-label="Close"
          ><.icon name="close" /></button>
        </div>
        <form
          phx-submit="editor_save_prompt"
          phx-target={@myself}
          class="flex-1 flex flex-col p-4 gap-3"
        >
          <textarea
            name="content"
            class={["flex-1 font-mono resize-none", field_class()]}
            rows="20"
          >{@editor_prompt_content}</textarea>
          <div class="flex items-center justify-end gap-2">
            <.notice said={@said[:prompt_save]} />
            <button
              type="button"
              phx-click="editor_cancel_prompt"
              phx-target={@myself}
              class={button_class("ghost", "sm")}
            >
              Cancel
            </button>
            <button
              type="submit"
              class={button_class("primary", "sm")}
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
      :no_answer -> "No answer"
      :installed -> "Installed"
      :checking -> "Checking…"
      :installing -> "Installing…"
      :install_failed -> "Install failed"
      :not_installed -> "Not installed"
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

  # What Aqua's row says after its member's name: the program or key and
  # the model, the program or key left out where the member bears its
  # name, so each thing is said once.
  defp runs_on_once(agent, known, title) do
    case String.split(runs_on(agent, known), " · ", parts: 2) do
      [^title, model] -> model
      _differs -> runs_on(agent, known)
    end
  end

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
  attr :made, :boolean, default: false
  attr :heard, :map, default: %{}
  attr :room, :map, required: true
  attr :installs, :list, default: []
  attr :context, :any, required: true
  attr :face, :string, default: nil

  # One crew member's row: its face and name, what it runs on, how it stands, and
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
      data-made={@made}
      class={["px-4 py-3 space-y-2", made_class(@made)]}
    >
      <div class="grid grid-cols-[minmax(0,1fr)_auto] items-center gap-x-3 gap-y-1 @md:grid-cols-[11rem_minmax(0,1fr)_minmax(0,8rem)_auto]">
        <span class="flex min-w-0 items-center gap-2.5">
          <.face src={@face} class={["h-12 w-12", @disabled? && "grayscale"]} />
          <span class={[
            "truncate text-note font-medium",
            if(@disabled?, do: "text-text-muted", else: "text-text-primary")
          ]}>
            {@agent["title"] || @agent["name"]}
          </span>
        </span>
        <span class="hidden truncate text-label text-text-secondary @md:block" data-test="runs-on">
          {runs_on(@agent, @known)}
        </span>
        <span
          class={[
            "order-last col-span-2 text-label @md:order-none @md:col-span-1",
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
            class="rounded-md bg-surface-overlay px-2 py-1 text-label font-medium text-text-secondary"
          >
            Aqua runs on {@agent["title"] || @agent["name"]}
          </span>
          <button
            id={"aqua-card-#{@agent["name"]}-edit"}
            type="button"
            phx-click={if @editing, do: "close_editor", else: "open_editor"}
            phx-value-name={@agent["name"]}
            phx-target={@myself}
            aria-expanded={to_string(@editing)}
            class="rounded-full px-2 py-1 text-label text-text-primary underline hover:bg-surface-overlay hover:text-text-secondary"
          >
            Edit
          </button>
        </span>
      </div>

      <span class="block truncate text-label text-text-secondary @md:hidden">{runs_on(@agent, @known)}</span>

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
        known={@known}
        heard={@heard}
        room={@room}
        installs={@installs}
        told={@aqua?}
      />
      <.notice said={@said[{:member, @agent["name"]}]} />

      <div
        :if={@editing}
        class="space-y-3 rounded-md border border-border-default bg-surface-base p-3"
      >
        <div class="flex flex-wrap items-center gap-2">
          <code class="text-label text-text-muted font-mono">{@agent["name"]}</code>
          <.provenance_chip state={@agent["provenance"]} />
          <span class="ml-auto flex items-center gap-1">
            <button
              type="button"
              phx-click="editor_set_disabled"
              phx-target={@myself}
              phx-value-name={@agent["name"]}
              phx-value-disabled={if @disabled?, do: "false", else: "true"}
              class={button_class("ghost", "sm")}
            >
              {if @disabled?, do: "Enable", else: "Disable"}
            </button>
            <button
              :if={@removal}
              type="button"
              phx-click="ask_removal"
              phx-target={@myself}
              phx-value-name={@agent["name"]}
              class={button_class("danger", "sm")}
            >
              {elem(@removal, 0)}
            </button>
          </span>
        </div>

        <.live_component
          module={AvatarComponent}
          id={"aqua-avatar-" <> @agent["name"]}
          context={@context}
          agent={@agent}
          face={@face}
        />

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
          <label class="block text-label text-text-muted">{label}</label>
          <input
            type="text"
            name="value"
            value={@agent[field]}
            phx-debounce="blur"
            placeholder={placeholder}
            class={["w-full", field_class()]}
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
          <p class="block text-label text-text-muted mb-1">Program or key</p>
          <select
            name="harness"
            aria-label="Program or key"
            class={["w-full md:w-1/2", field_class()]}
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
          <p class="block text-label text-text-muted mb-1">Model</p>
          <select
            name="value"
            aria-label="Model"
            class={["w-full md:w-1/2", field_class()]}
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
          <p class="block text-label text-text-muted mb-1">Model</p>
          <select
            name="value"
            aria-label="Model"
            class={["w-full md:w-1/2", field_class()]}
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
          <p class="block text-label text-text-muted mb-1">
            Options
            <span class="normal-case text-text-muted">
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
              <label class="text-label font-mono text-text-secondary w-32 shrink-0">{option["name"]}</label>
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
          :if={@access_stands}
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
            disabled={@access_closed}
          />
        </form>

        <.form_foot program={@asked} listing={@asked_listing} member={@agent["name"]} myself={@myself}>
          <button
            id={"aqua-card-#{@agent["name"]}-done"}
            type="button"
            phx-click="close_editor"
            phx-value-name={@agent["name"]}
            phx-target={@myself}
            class={button_class("ghost", "sm")}
          >
            Done
          </button>
          <:note>
            <p class="text-label text-text-muted">Offered Aqua's tools on every job.</p>
          </:note>
        </.form_foot>
      </div>
    </div>
    """
  end

  defp state_class(:ready), do: "text-status-success"

  defp state_class(state)
       when state in [
              :not_ready,
              :signed_out,
              :check_failed,
              :no_answer,
              :install_failed,
              :not_installed
            ],
       do: "text-status-warning"

  defp state_class(_waiting), do: "text-text-secondary"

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
  attr :known, :map, default: %{}
  # What the page heard of each program beyond what is known of it.
  attr :heard, :map, default: %{}
  # Whether Aqua's own line above already says this member's program's words.
  attr :told, :boolean, default: false
  # What this line showed of its program since the page opened.
  attr :room, :map, required: true
  attr :installs, :list, default: []

  # Why a crew member, or Aqua through the member it runs on, does not
  # stand, in the sentence a turn on it is refused with, and the one
  # button that is its next step. Says nothing of one that stands.
  defp member_line(assigns) do
    assigns =
      assigns
      |> assign(:program, program_of(assigns.agent))
      |> assign(:whose, brain_title(assigns.agent, assigns.crew, assigns.is_soul))
      |> then(&assign(&1, shown_line(&1)))

    ~H"""
    <div class="flex flex-wrap items-center gap-2 text-label">
      <%!-- Aqua runs on a crew member, whose brain, model and options it
            takes: while the member named does not stand, the sentence
            Aqua's turn is refused with says why. With none named the
            page's steps say what is left, and this says nothing. --%>
      <span
        :if={(@is_soul and @agent["member_refusal"]) && @agent["member"] not in [nil, ""]}
        data-test="aqua-runs-on-refused"
        class="text-status-warning"
      >
        {@agent["member_refusal"]}
      </span>
      <span :if={@down} data-test="member-down" class="text-status-warning">{@down}</span>
      <%!-- A real sign-out alone, as its driver read it: Sign in opens
            the program's Set up at its sign-in step. --%>
      <span :if={@standing == :signed_out} class="text-status-warning" data-test="program-signed-out">
        {@whose}'s program is signed out. Sign it in, or choose another.
      </span>
      <button
        :if={@standing == :signed_out}
        type="button"
        phx-click="set_up"
        phx-value-program={@program}
        phx-value-start="sign_in"
        class="text-text-primary underline hover:text-text-secondary"
        data-test="sign-in"
      >
        Sign in
      </button>
      <%!-- How long a check of Aqua's program can take: true at rest
            as while one is out, so it stands, and a check's start or end
            adds or takes no line. --%>
      <span :if={@is_soul and @program} data-test="check-takes" class="text-text-secondary">
        A check of {program_title(@program)} takes up to {div(Opus.check_bound_ms(), 1_000)} seconds.
      </span>
      <%!-- What the program said when it last did not answer, and when.
            What the line said since the page opened and says no more keeps
            its room, unseen and unread, in one cell; so do its buttons,
            and while a check is out the one that stood stands, disabled. --%>
      <span :if={@why || @held != []} class="grid min-w-0">
        <span
          :if={@why}
          data-test="program-why"
          class="[grid-area:1/1] min-w-0 text-status-warning wrap-anywhere"
        >
          {@why}
        </span>
        <span
          :for={sentence <- @held}
          aria-hidden="true"
          data-test="line-held"
          class="invisible [grid-area:1/1] min-w-0 wrap-anywhere"
        >
          {sentence}
        </span>
      </span>
      <span
        :if={:check in @buttons}
        aria-hidden={@next != :check && "true"}
        class={["text-text-secondary", @next != :check && "invisible"]}
      >
        Checked <.local_time at={@checked_at} />
      </span>
      <span :if={@buttons != []} class="grid items-center justify-items-start">
        <button
          :if={:check in @buttons}
          type="button"
          phx-click={@next == :check && "check_all"}
          phx-value-program={@program}
          disabled={@next != :check or check_off?(@known, @installs, @program)}
          aria-hidden={@seen != :check && "true"}
          data-test={if @next == :check, do: "check-failed-again", else: "check-failed-again-held"}
          class={[
            "[grid-area:1/1]",
            button_class("secondary", "sm"),
            @seen != :check && "invisible"
          ]}
        >
          Check again
        </button>
        <button
          :if={:ask in @buttons}
          type="button"
          phx-click={@next == :ask && "ask_again"}
          phx-value-program={@program}
          phx-target={@myself}
          disabled={@next != :ask or checking?(@known, @program)}
          aria-hidden={@seen != :ask && "true"}
          data-test={if @next == :ask, do: "check-again", else: "check-again-held"}
          class={[
            "[grid-area:1/1] text-text-primary underline hover:text-text-secondary",
            "disabled:text-text-muted disabled:no-underline",
            @seen != :ask && "invisible"
          ]}
        >
          Try again
        </button>
      </span>
      <span :if={match?({:needs_key, _}, @status)} class="text-status-warning">
        Not connected — the model has no key yet
      </span>
      <.link
        :if={match?({:needs_key, _}, @status)}
        href="#aqua-keys"
        data-test="connect"
        class="text-text-primary underline hover:text-text-secondary"
      >
        Connect
      </.link>
      <%!-- A key with no model chosen on it runs nothing: said as a job
            handed to the member is refused. --%>
      <span
        :if={match?({:needs_model, _}, @status)}
        data-test="needs-model"
        class="text-status-warning"
      >
        {Prima.Refusal.message({:crew_unready, @whose, :no_model})}
      </span>
      <span :if={match?({:missing, _}, @status)} class="text-status-warning">
        The model's reagent is not installed here yet
      </span>
      <button
        :if={match?({:missing, _}, @status)}
        type="button"
        phx-click="install_brain"
        phx-value-ref={elem(@status, 1)}
        phx-target={@myself}
        disabled={@installing != nil}
        class={button_class("secondary", "sm")}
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
        class="text-status-warning"
      >
        {Prima.Refusal.message({:crew_unready, @whose, elem(@status, 0)})}
      </span>
      <button
        :if={match?({:program_missing, _}, @status) and @program != nil}
        type="button"
        phx-click="set_up"
        phx-value-program={@program}
        data-test="set-up"
        class="text-text-primary underline hover:text-text-secondary"
      >
        Set up {program_title(@program)}
      </button>
      <.link
        :if={match?({state, _} when state in [:program_disabled, :program_unfit], @status)}
        navigate={
          PrismWeb.Focus.path(@athanor, "/programs?" <> URI.encode_query(%{"name" => @program}))
        }
        data-test="open-program"
        class="text-text-primary underline hover:text-text-secondary"
      >
        open {@program}
      </.link>
      <%!-- A model whose reagents or setup could not be read may well be
            installed: nothing is offered but to try again. --%>
      <span :if={match?({:model_unavailable, _}, @status)} class="text-status-warning">
        This model cannot be read right now — try again.
      </span>
    </div>
    """
  end

  # Why a program last did not answer, or was not asked.
  # What a member's line says of its program, and the button that is its
  # next step: `:check` again, `:ask` it for its list again, or none. Where
  # Aqua's card says the program's words (`told?`) the line leaves them.
  defp line(standing, known, heard, told?) do
    why = if not told?, do: why(standing, known, heard)

    next =
      cond do
        why != nil and standing in [:check_failed, :no_answer] -> :check
        standing == :not_checked -> :ask
        true -> nil
      end

    {why, next}
  end

  # The line as it is drawn: its words and its button now, what it said
  # and stood with before (`room`), and the button seen, while a check is
  # out the one that stood as it began.
  defp shown_line(%{program: program, room: room} = assigns) do
    {why, next} =
      line(assigns.standing, assigns.known[program], assigns.heard[program], assigns.told)

    room = if assigns.told, do: %{room | said: [], stood: room.stood -- [:check]}, else: room

    [
      why: why,
      next: next,
      checked_at:
        if(next == :check, do: assigns.known[program].checked.at, else: room.checked_at),
      held: PrismWeb.SetUpComponent.room_of(room.said, why),
      buttons: Enum.uniq(room.stood ++ List.wrap(next)),
      seen: if(assigns.standing == :checking, do: room.offered, else: next)
    ]
  end

  defp why(standing, known, heard) when standing in [:check_failed, :no_answer],
    do: PrismWeb.SetUpComponent.why_unanswered(known, heard)

  defp why(:not_checked, _known, heard), do: heard
  defp why(_standing, _known, _heard), do: nil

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

    offer =
      if mine? and here?,
        do: program_controls(listing, get_in(assigns.known, [program, :listing]), agent["model"])

    options =
      cond do
        not here? -> []
        is_nil(program) -> assigns.brain_options
        offer -> offer.options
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
      access: if(offer, do: offer.access, else: []),
      access_stands: offer != nil,
      access_closed: offer != nil and offer.access_closed
    ]
  end

  attr :program, :string, default: nil
  attr :listing, :any, default: nil
  attr :member, :string, default: nil
  attr :myself, :any, default: "#aqua-agents"
  slot :inner_block, required: true
  slot :line
  slot :said
  slot :note

  @doc """
  The foot of every form that offers a program's models, New crew member,
  a member's Edit and the Aqua page's second step, under every control,
  where everything the form says of an ask stands: its button first, at
  the top of the foot's row, then what it says. Asking… and Checking…
  (`line`, or the program's `listing_line/1` while it is asked) are one
  line beside the button, cut, never wrapped; a refusal (`said`, or the
  program's refusal) is said whole, beside the button where it has room
  and under it where it has not, growing the foot downward. Then its
  note, on a row of its own. Nothing above the foot moves for what it
  says.
  """
  def form_foot(assigns) do
    asking? = assigns.program != nil and assigns.listing == :asking
    refused? = assigns.program != nil and not match?({:ok, _}, assigns.listing) and not asking?

    assigns = assign(assigns, asking?: asking?, refused?: refused?)

    ~H"""
    <div data-test="form-foot" class="space-y-1 pt-1">
      <div data-test="form-foot-row" class="flex flex-wrap items-start gap-x-3 gap-y-1">
        {render_slot(@inner_block)}
        <div :if={@asking? or @line != []} class="flex min-h-10 min-w-0 basis-0 grow items-center">
          <.listing_line :if={@asking?} program={@program} listing={@listing} />
          {render_slot(@line)}
        </div>
        <div :if={@refused? or @said != []} class="flex min-h-10 min-w-0 basis-48 grow items-center">
          <.listing_line
            :if={@refused?}
            program={@program}
            listing={@listing}
            member={@member}
            myself={@myself}
          />
          {render_slot(@said)}
        </div>
      </div>
      {render_slot(@note)}
    </div>
    """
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
    <p data-test="asking" class="min-w-0 truncate text-label text-text-secondary">
      Asking {program_title(@program)}…
    </p>
    """
  end

  defp listing_line(assigns) do
    ~H"""
    <p class="flex min-w-0 flex-wrap items-center gap-x-2 text-label">
      <span
        :if={match?({kind, _} when kind in [:error, :signed_out], @listing)}
        data-test="listing-failed"
        class="text-status-warning"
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
        class="text-text-primary underline hover:text-text-secondary"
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
        class="text-text-primary underline hover:text-text-secondary"
      >
        Try again
      </button>
    </p>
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
      class={["flex-1 disabled:cursor-not-allowed", field_class()]}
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
      class={["flex-1", field_class()]}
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
      class={button_class("secondary", "sm")}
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

    offer =
      program &&
        program_controls(listing, get_in(assigns.known, [program, :listing]), params["model"])

    options =
      cond do
        is_nil(program) -> assigns.draft.options
        is_nil(brain) -> []
        true -> offer.options
      end

    assigns =
      assigns
      |> assign(:params, params)
      |> assign(:program, program)
      |> assign(:asking?, asking?)
      |> assign(:models, models)
      |> assign(:options, options)
      |> assign(:access, if(brain && offer, do: offer.access, else: []))
      |> assign(:access_stands, brain != nil and offer != nil)
      |> assign(:access_closed, offer != nil and offer.access_closed)
      # Make waits for a model it can take: while the list is asked, and
      # where none came, since a member names a model.
      |> assign(:no_model?, program != nil and is_nil(models))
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
      <p class="font-medium text-text-primary">New crew member</p>
      <%!-- Each control keeps its place, and its width, whatever the list
            brings: the model's stands before it came, what a list may add
            comes last, and what is said of the list stands under them all. --%>
      <div class="grid grid-cols-1 items-center gap-2 @lg:grid-cols-2 @3xl:grid-cols-3">
        <input
          type="text"
          name="name"
          value={@params["name"]}
          aria-label="Name"
          placeholder="Name, such as Opus"
          pattern="[A-Za-z0-9][A-Za-z0-9_-]*"
          title="Letters, digits, - and _"
          required
          class={["w-full min-w-0", field_class()]}
        />
        <select
          name="brain"
          aria-label="Program or key"
          class={["w-full min-w-0", field_class()]}
        >
          <%!-- Each select marks the option it shows: LiveView blurs a
                focused select whose page copy differs from the render,
                which closes its open list, and the page marks the one
                shown. --%>
          <option value="" selected={@params["brain"] in [nil, ""]}>Choose a program or key</option>
          <.withdrawn :if={@program} brains={@brains} value={@params["brain"]} />
          <.brain_choices brains={@brains} chosen={@params["brain"]} />
        </select>
        <select
          name="model"
          aria-label="Model"
          disabled={is_nil(@models)}
          class={["w-full min-w-0 disabled:cursor-not-allowed", field_class()]}
        >
          <option
            value=""
            selected={@params["model"] not in Enum.map(@models || [], &elem(&1, 0))}
          >
            Choose a model
          </option>
          <option :for={{id, name} <- @models || []} value={id} selected={id == @params["model"]}>
            {name}
          </option>
        </select>
        <input
          type="text"
          name="description"
          value={@params["description"]}
          aria-label="Good at"
          placeholder="Good at (optional)"
          class={["w-full min-w-0", field_class()]}
        />
        <input
          type="text"
          name="avoid"
          value={@params["avoid"]}
          aria-label="Avoid"
          placeholder="Avoid (optional)"
          class={["w-full min-w-0", field_class()]}
        />
        <label
          :for={option <- @options}
          class="flex min-w-0 items-center gap-2 text-label text-text-secondary"
        >
          <span class="text-label text-text-muted">{option["name"]}</span>
          <.option_input
            option={option}
            name={"options[" <> option["name"] <> "]"}
            value={@chosen[option["name"]]}
          />
        </label>
        <.access_select
          :if={@access_stands}
          access={@access}
          value={@chosen["access"]}
          name="options[access]"
          label="Access"
          disabled={@access_closed}
        />
      </div>
      <.form_foot program={@program} listing={@listings[@program]}>
        <button
          type="submit"
          disabled={@asking? or @no_model?}
          class={button_class("secondary", "sm")}
        >
          Make crew member
        </button>
      </.form_foot>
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
  attr :disabled, :boolean, default: false

  def access_select(assigns) do
    ~H"""
    <label class="flex items-center gap-2 text-label text-text-secondary">
      <span class="text-label text-text-muted">Access</span>
      <select
        name={@name}
        aria-label={@label}
        data-test="access"
        disabled={@disabled}
        class={["disabled:cursor-not-allowed", field_class()]}
      >
        <option :if={@access == []} value="" selected>default</option>
        <option
          :for={{choice, i} <- Enum.with_index(@access)}
          value={choice.id}
          selected={choice.id == @value or (i == 0 and @value not in Enum.map(@access, & &1.id))}
        >
          {choice.name}
        </option>
      </select>
    </label>
    """
  end
end
