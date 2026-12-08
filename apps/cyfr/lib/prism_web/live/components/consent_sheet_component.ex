# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ConsentSheetComponent do
  @moduledoc """
  The consent walk a grant prompt shows: the body of the system layer's
  `:grant` prompt (`PrismWeb.SystemLayer`), drawn nowhere else, since only
  the system layer is never covered.

  It draws the typed rows of a `Prima.ConsentPreview` itself, grouped by
  kind in its own words: every row the preview answers, of every kind, a
  tincture's frame, streams and system actions and a canvas's acts on a
  card included, and never a sentence the preview carries. A stream's row
  carries the one line of what it reads that the stream's declaration
  holds (`Prima.Provider.Stream`), read from the catalogue by its name,
  the same whoever published the tincture. Above the rows, a canvas's
  grant says what every canvas can do, and what a canvas that declares a
  feed can do on a tap; on its controls' row and on its acts' row it says
  what those rows permit. Each sentence follows from the canvas's own
  declaration and is the same for every publisher. Nothing runs under a
  canvas's grant, so the sheet draws no limits row for a canvas's node;
  every other node keeps its limits, an app tincture's among them, since
  they bound the runs of the reagents it calls. The vault entries, and
  the word on what a reagent holds, are drawn when the plan offers a
  slot, the source's or a dependency's; a canvas is offered none
  (`Prima.Manifest.Needs.offered/1`). Before a preview is read it draws the plan's
  rows, the ask. A plan whose closure is unresolved is drawn as that,
  naming what is missing, or the dependency stored damaged, with no rows
  and nothing to commit. Beneath the rows, before the person confirms,
  it lists each binding of the
  profile's head the preview says the grant removes: the need it was
  bound for ("a binding of this tincture's calls", in the root's own word, where
  that cannot be told),
  its account or "default", and its entry's name, else its id or the
  label of the profile that lent it.

  ## Credentials

  Each credential need, the app's own and each dependency's, is a row of
  its own: what it is and the hosts it calls, and what can meet it — the
  entries the plan names as its candidates, each with where it may go
  and, for one matched through a `*.` host, how wide that host is, a
  profile of the dependency that lends its key, or the configuration the
  app's publisher provides, which takes no choice. A need with a
  suggested or chosen entry names it as the entry already held for its
  hosts.

  The chosen entry's field map is shown pair by pair where a field the
  reagent reads comes from an entry field of another name. Where the
  plan has no automatic map for the entry, the sheet asks once which of
  the entry's fields the reagent reads as each of its own, the entry
  field of the same name preselected, and holds the grant — no preview,
  so nothing to confirm — until each has one. The map the person chose,
  or the head's re-sent on a re-grant, goes in the decision
  (`Prism.ConsentChoices.mapped/2`), so the preview shows it and the
  commit digest covers it; a head's map naming a field the entry no
  longer holds is asked again.
  The entry the plan suggests is preselected for a required need
  (`Prism.ConsentChoices.initial_choices/2`, which the grant prompt
  opens with), shown as the pressed choice with a "Change" control when
  there is another; an
  optional need shows its suggestion as a choice one click away, unbound;
  the slot of a manifest declaring no needs is never bound unasked. A
  re-grant opens instead on what its head binds, the entry and its
  lifetime, never wider than the head. The candidates open unasked only
  where the plan says a choice is required.
  A need nothing can meet offers "Paste your <provider> API key" where
  it takes an API key: the layer's credential-entry prompt, prefilled from
  the need, in front of the grant, whose sheet comes back with the new
  entry bound. A need the reagent reads itself says when the entries
  for its hosts are attach-only (the plan's `attach_only_held`), and,
  with a newer version shipped, links to the Compendium to update it.

  Each previewed credential is one sentence: who uses it, the entry and
  whose it is, the account, where it may go and whether the reagent
  reads the value. Beside it, how long the binding lives — until revoked
  (preselected), five minutes, one hour, this session (until the
  earlier of the session's end and 24 hours on, named by the time it
  ends), or once — each `until` computed once, when the person chooses,
  and sent to the preview and the commit alike; and, where the head's
  `once` binding of that key was used, "Grant once again", which renews
  it. A binding that reopens with the head's `until` still ahead shows
  that time beside the five, pressed ("Until <time>, as granted"), and
  sends the head's own `until` until one of the five replaces it. One
  whose `until` has passed opens with no lifetime pressed and says why;
  it is no decision until the person chooses one.

  ## Named accounts

  An edge whose default is an entry, the app's own calls or a
  dependency's, may bind further accounts beside it, each under a name of
  its own: "Add another account" adds a row with a name to give (an
  account name, distinct from the edge's others, compared by Unicode's
  full lowercase mapping), the need's candidates with none pressed, and
  the five lifetimes, standing pressed. A dependency's default a profile
  lends is first switched to the entry that profile lends, pressed, and
  the row says it is now chosen here; where the dependency's need for that
  entry cannot be told, no account is added and the row says why. Each
  account the head binds reopens as its own row, its name fixed, its entry
  pressed and its lifetime as a re-grant's is: a `once` stays `once`, an
  `until` still ahead keeps its time, and one that has passed opens with
  nothing pressed. "Remove" drops a row. A row whose name is missing,
  invalid or taken, or with no entry or no lifetime pressed, is no
  decision, so the grant is narrower than the head, never wider. A row
  chosen whole while its edge's default has no lifetime chosen keeps its
  choice and waits for the default: nothing is previewed and Grant waits
  until the default's lifetime is chosen, as the home grants no account
  beside no default.

  A grant opened for an account (the walk's `account`, which
  `PrismWeb.SystemLayer.grant_prompt/4` places) opens with that account's
  row: as held when the head already binds the name, else a new row of
  that fixed name beside the default as the grant otherwise opens it. An
  account whose edge or need the plan does not have opens the grant
  without it, saying why.

  ## The decisions

  The person's choices are submitted exactly, never as a category
  (`decisions/5`):

    * `bindings` — the entry each need of the app is bound to, with its
      lifetime and `renew`, and each named account of the app's own calls
      under its `name`;
    * `selections` — the entry, or the lending profile's label, each
      dependency's edge takes, with its lifetime and `renew`, and each
      named account of the edge under its `name`;
    * narrowing, per node, for each kind its enforcement point can check:
      the egress domains, methods, schemes and private ranges and the
      storage actions as exact values, a host the person names under a
      wildcard host the ask carries (the preview says whether it lies
      inside the ask, as the commit does), the storage paths through a picker
      over `file.list` inside each asked folder, the tools per action (a
      wildcard ask whole or none), and the limits, each capped at the ask
      and sent only when lowered. Where a node's network ask names
      methods beside GET and HEAD, one control narrows it to the GET and
      HEAD it asks for, named by those methods.

  It never asks who may start the entry: a grant is what it may reach
  and use, and every run of the person's stands on it, whatever started
  it.

  What changed since the head (the plan's `shape_diff`) is worded against
  the head as the person narrowed it: what the entry asks for that
  the grant does not give, and what it no longer asks for. The person's
  own narrowing never reads as the entry widening. It is grouped by
  node, the app's own first: each dependency under its ref, one the head
  never held as "New dependency <ref>" with what it asks, and one the
  release dropped as "No longer used: <ref>" with what the head granted
  it.

  It starts from the walk the prompt arrived with (`walk`: the plan as
  `profile.plan` answers it, its preview and the decisions, and the
  session's end `session/whoami` answered), so opening it reads nothing;
  given none, it plans `ref` itself. A walk marked `replan` (a grant come
  back from a credential entry) plans its choices again, and presses the
  lifetimes the sheet held when it handed the walk on (`held`). A walk
  that opened with nothing bound because the home refused to preview the
  plan's suggestions (`suggestion_refused`) shows the home's sentence for
  that refusal beside the needs, until a choice of the person's previews.
  Each walk it makes goes to its layer (`layer`, the prompt `prompt_id`)
  as `walk:` — the plan, the preview of exactly the decisions it holds
  (`nil` while one is read or when none could be), those decisions, and
  the choices behind them (`held`). When the person confirms, the layer
  asks the sheet (`confirm: prompt_id`), and the sheet hands it the walk
  as it stands then, after every choice that came before the confirm, as
  `commit:`: that is the walk the layer commits. Told to plan again
  (`replan: true`), after a commit that consumed the plan's token or a
  credential entered from it, it plans again: over the same ask it
  previews the same choices again, and over an ask that moved it opens
  again on the grant as it stands and says so (`reopen_if_moved/3`).
  """

  use PrismWeb, :live_component

  alias PrismWeb.Ops

  import Prism.ConsentChoices,
    only: [
      account_default: 3,
      account_head: 3,
      account_problem: 2,
      accounts_on: 2,
      answer_map: 5,
      awaits_default?: 2,
      candidates_of: 1,
      choices_of: 2,
      decisions: 5,
      declared?: 1,
      dep_row: 3,
      field: 2,
      held_choices: 4,
      initial_choices: 2,
      label_of: 1,
      lifetime_of: 3,
      limit_label: 1,
      lowerable: 1,
      lowered: 3,
      map_pending?: 1,
      mib: 1,
      mapped: 2,
      new_choice: 3,
      row_needs: 1,
      session_end_of: 1,
      session_until: 2,
      subset_of: 1,
      suggested: 1,
      walk_account: 4
    ]

  @set_fields %{
    "egress" => ~w(domains methods schemes private_ips),
    "storage" => ~w(paths actions)
  }

  @read_methods ~w(GET HEAD)

  @mib 1_048_576

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       plan: nil,
       preview: nil,
       choices: %{},
       opened: MapSet.new(),
       subset: %{},
       label: nil,
       picker: nil,
       error: nil,
       previewed: nil,
       refusal: nil,
       account_refusal: nil,
       layer: nil,
       session_end: nil,
       started: false,
       moved: false
     )}
  end

  @impl true
  def update(%{replan: true}, socket) do
    {:noreply, socket} =
      CyfrWeb.ContextGuard.guard(socket, fn socket ->
        was = socket.assigns.plan

        {:noreply, socket |> assign(plan: nil, preview: nil) |> load_plan(was) |> tell_layer()}
      end)

    {:ok, socket}
  end

  # The person confirmed the grant prompt `prompt_id`: the layer is handed
  # the walk as it stands now, after every choice that came before the
  # confirm, and commits exactly that. Reads nothing.
  def update(%{confirm: prompt_id}, socket) do
    case socket.assigns do
      %{layer: layer, prompt_id: ^prompt_id} when is_binary(layer) ->
        send_update(PrismWeb.SystemLayer, id: layer, commit: walk_now(socket))

      _other ->
        :ok
    end

    {:ok, socket}
  end

  # The walk starts once, from the prompt's; after that the sheet's own
  # walk is the one its layer holds, and the prompt's is not read again.
  def update(assigns, socket) do
    socket = assign(socket, Map.drop(assigns, [:walk]))

    case {socket.assigns.started, Map.get(assigns, :walk)} do
      {false, %{plan: %{plan_token: _} = plan} = walk} ->
        socket = socket |> assign(:started, true) |> from_walk(plan, walk)

        if Map.get(walk, :replan) == true do
          {:noreply, socket} =
            CyfrWeb.ContextGuard.guard(socket, fn socket ->
              {:noreply, socket |> load_plan(plan) |> tell_layer()}
            end)

          {:ok, socket}
        else
          # A map still to be chosen holds the grant: the layer is told
          # the walk has no preview to confirm.
          if is_nil(socket.assigns.preview) and Map.get(walk, :preview) != nil,
            do: tell_layer(socket)

          {:ok, socket}
        end

      {false, _no_walk} ->
        {:noreply, socket} =
          CyfrWeb.ContextGuard.guard(socket, fn socket ->
            {:noreply, socket |> assign(:started, true) |> load_plan() |> tell_layer()}
          end)

        {:ok, socket}

      _walking ->
        {:ok, socket}
    end
  end

  # The walk the prompt arrived with: its plan and preview, the entry each
  # need and each dependency was bound to, the narrowing it was previewed
  # with, and the session's end.
  defp from_walk(socket, plan, walk) do
    decisions = Map.get(walk, :decisions) || %{}
    held = Map.get(walk, :held)
    now = DateTime.utc_now()
    choices = held_choices(choices_of(decisions, plan), held, plan, now)

    # The account a grant was opened for is placed once, on the walk the
    # grant opens with; a walk drawn again holds the sheet's own rows.
    {choices, account_refusal} =
      if is_map(held), do: {choices, nil}, else: walk_account(plan, choices, walk, now)

    choices = mapped(choices, plan)

    socket
    |> assign(
      plan: plan,
      preview: if(holds_grant?(choices), do: nil, else: Map.get(walk, :preview)),
      choices: choices,
      subset: subset_of(decisions["subset"]),
      label: label_of(decisions["label"]) || socket.assigns.label,
      session_end: session_end_of(Map.get(walk, :session_expires_at)),
      refusal: suggestion_refusal(Map.get(walk, :suggestion_refused)),
      account_refusal: account_refusal,
      error: nil
    )
    |> previewed()
  end

  # Why the grant opened with nothing bound: the home refused to preview
  # the plan's suggestions, in its own sentence, shown until a choice of
  # the person's previews.
  defp suggestion_refusal(sentence) when is_binary(sentence) and sentence != "",
    do: %{at: :suggestion, message: "The suggested entries were not bound: " <> sentence}

  defp suggestion_refusal(_none), do: nil

  # ---------------------------------------------------------------------------
  # The credential choices
  # ---------------------------------------------------------------------------

  # A slot as an event names it, and back: the only slots taken are the
  # shapes the sheet draws.
  defp slot_token({:need, need, name}), do: Jason.encode!(["need", need, name])
  defp slot_token({:dep, from, dep}), do: Jason.encode!(["dep", from, dep])

  defp slot_token({:account, {:need, need}, ref}),
    do: Jason.encode!(["account", "need", need, nil, ref])

  defp slot_token({:account, {:dep, from, dep}, ref}),
    do: Jason.encode!(["account", "dep", from, dep, ref])

  defp slot_of(token) when is_binary(token) do
    case Jason.decode(token) do
      {:ok, ["need", need, name]} when is_binary(need) and (is_binary(name) or is_nil(name)) ->
        {:ok, {:need, need, name}}

      {:ok, ["dep", from, dep]} when is_binary(from) and is_binary(dep) ->
        {:ok, {:dep, from, dep}}

      {:ok, ["account", "need", need, nil, ref]} when is_binary(need) and is_binary(ref) ->
        {:ok, {:account, {:need, need}, ref}}

      {:ok, ["account", "dep", from, dep, ref]}
      when is_binary(from) and is_binary(dep) and is_binary(ref) ->
        {:ok, {:account, {:dep, from, dep}, ref}}

      _other ->
        :error
    end
  end

  defp slot_of(_token), do: :error

  # ---------------------------------------------------------------------------
  # Events
  # ---------------------------------------------------------------------------

  @impl true
  def handle_event("pick_entry", %{"need" => need} = params, socket) when is_binary(need) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case picked(params) do
        {:ok, source, id} ->
          slot = {:need, need, nil}

          {:noreply,
           socket
           |> choose(slot, source, id, nil)
           |> walk_again({:need, need})}

        :error ->
          {:noreply, socket}
      end
    end)
  end

  def handle_event("pick_dep", %{"from" => from, "dep" => dep} = params, socket)
      when is_binary(from) and is_binary(dep) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case {picked(params), dep_row(socket.assigns.plan, from, dep)} do
        {{:ok, source, id}, %{} = row} ->
          need =
            if source != "label" and length(row_needs(row)) > 1, do: params["need"]

          {:noreply,
           socket
           |> choose({:dep, from, dep}, source, id, need)
           |> walk_again({:dep, from, dep})}

        _not_offered ->
          {:noreply, socket}
      end
    end)
  end

  def handle_event("clear_entry", %{"need" => need}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      {:noreply,
       socket
       |> assign(:choices, Map.delete(socket.assigns.choices, {:need, need, nil}))
       |> walk_again({:need, need})}
    end)
  end

  def handle_event("clear_dep", %{"from" => from, "dep" => dep}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      {:noreply,
       socket
       |> assign(:choices, Map.delete(socket.assigns.choices, {:dep, from, dep}))
       |> walk_again({:dep, from, dep})}
    end)
  end

  # The candidates of a slot, opened or closed again: a choice the person
  # asked to change. Reads nothing.
  def handle_event("change", %{"slot" => token}, socket) do
    case slot_of(token) do
      {:ok, slot} ->
        opened = socket.assigns.opened

        opened =
          if MapSet.member?(opened, slot),
            do: MapSet.delete(opened, slot),
            else: MapSet.put(opened, slot)

        {:noreply, assign(socket, :opened, opened)}

      :error ->
        {:noreply, socket}
    end
  end

  # How long a bound credential lives: one of the five, an until computed
  # now, once, and sent to the preview and the commit alike.
  def handle_event("set_lifetime", %{"slot" => token, "lifetime" => lifetime}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      with {:ok, slot} <- slot_of(token),
           %{} = held <- Map.get(socket.assigns.choices, slot),
           {:ok, wire} <- lifetime_of(lifetime, socket.assigns.session_end, DateTime.utc_now()) do
        choice = %{held | lifetime: wire, choice: lifetime, renew: false}

        {:noreply,
         socket
         |> assign(:choices, Map.put(socket.assigns.choices, slot, choice))
         |> walk_again({:lifetime, slot})}
      else
        _not_offered -> {:noreply, socket}
      end
    end)
  end

  # A head binding used once, granted once again: `once`, renewed.
  def handle_event("renew", %{"slot" => token}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      with {:ok, slot} <- slot_of(token),
           %{} = held <- Map.get(socket.assigns.choices, slot) do
        choice = %{held | lifetime: %{"kind" => "once"}, choice: "once", renew: true}

        {:noreply,
         socket
         |> assign(:choices, Map.put(socket.assigns.choices, slot, choice))
         |> walk_again({:lifetime, slot})}
      else
        _not_held -> {:noreply, socket}
      end
    end)
  end

  # "Add another account" beside an edge's default: a row of its own, with
  # a name to give, no entry pressed and standing pressed, which is no
  # decision until it is whole. A default a profile lends is first
  # switched to the entry that profile lends; where that cannot be done
  # the row says why and nothing is added.
  def handle_event("add_account", %{"slot" => token}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      with {:ok, slot} <- slot_of(token),
           {:ok, edge} <- default_edge(slot) do
        case account_default(socket.assigns.plan, socket.assigns.choices, edge) do
          {:ok, choices, need} ->
            ref = "row:" <> Integer.to_string(System.unique_integer([:positive, :monotonic]))
            seq = System.unique_integer([:positive, :monotonic])
            account = Map.merge(new_choice(nil, nil, need), %{name: "", fixed: false, seq: seq})

            {:noreply,
             socket
             |> assign(:choices, Map.put(choices, {:account, edge, ref}, account))
             |> walk_again({:add_account, edge})}

          {:error, sentence} ->
            {:noreply, refuse(socket, {:add_account, edge}, sentence)}
        end
      else
        _not_an_edge -> {:noreply, socket}
      end
    end)
  end

  # The name an added account rides under, as the person types it; the
  # name of an account the walk already held is fixed.
  def handle_event("name_account", %{"slot" => token, "name" => name}, socket)
      when is_binary(name) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      with {:ok, {:account, _edge, _ref} = slot} <- slot_of(token),
           %{fixed: false} = held <- Map.get(socket.assigns.choices, slot) do
        {:noreply,
         socket
         |> assign(:choices, Map.put(socket.assigns.choices, slot, %{held | name: name}))
         |> walk_again({:lifetime, slot})}
      else
        _not_named_here -> {:noreply, socket}
      end
    end)
  end

  # The entry an account binds: one of its need's candidates.
  def handle_event("pick_account", %{"slot" => token} = params, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      with {:ok, {:account, _edge, _ref} = slot} <- slot_of(token),
           %{} = held <- Map.get(socket.assigns.choices, slot),
           {:ok, source, id} when source in ["own", "share"] <- picked(params),
           true <- {source, id} in candidate_picks(account_need(socket.assigns.plan, slot, held)) do
        choice = held |> rebound(source, id) |> Map.merge(%{source: source, id: id, renew: false})

        {:noreply,
         socket
         |> assign(:choices, Map.put(socket.assigns.choices, slot, choice))
         |> walk_again({:lifetime, slot})}
      else
        _not_offered -> {:noreply, socket}
      end
    end)
  end

  # The person's answer to the map question: which of the chosen entry's
  # fields the reagent reads as one of its own.
  def handle_event(
        "map_field",
        %{"slot" => token, "need_field" => need_field, "entry_field" => entry_field},
        socket
      )
      when is_binary(need_field) and is_binary(entry_field) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      with {:ok, slot} <- slot_of(token),
           {:ok, choices} <-
             answer_map(
               socket.assigns.choices,
               socket.assigns.plan,
               slot,
               need_field,
               entry_field
             ) do
        {:noreply, socket |> assign(:choices, choices) |> walk_again(map_refusal(slot))}
      else
        _not_asked -> {:noreply, socket}
      end
    end)
  end

  def handle_event("remove_account", %{"slot" => token}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      case slot_of(token) do
        {:ok, {:account, edge, _ref} = slot} ->
          {:noreply,
           socket
           |> assign(:choices, Map.delete(socket.assigns.choices, slot))
           |> walk_again({:add_account, edge})}

        _other ->
          {:noreply, socket}
      end
    end)
  end

  # "Paste your <provider> API key": the layer's credential-entry prompt
  # for an API key the need takes, prefilled from it, in front of this
  # grant, which comes back with the entry bound.
  def handle_event("connect", %{"slot" => token, "need" => need_name}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      with %{layer: layer, prompt_id: prompt_id} when is_binary(layer) and is_binary(prompt_id) <-
             socket.assigns,
           {:ok, slot} <- slot_of(token),
           %{} = need <- slot_need(socket.assigns.plan, slot, need_name),
           true <- connectable?(need) do
        send_update(PrismWeb.SystemLayer,
          id: layer,
          connect: connect_request(prompt_id, slot, need)
        )
      end

      {:noreply, socket}
    end)
  end

  def handle_event(
        "toggle_value",
        %{"node" => node, "kind" => kind, "field" => field, "choice" => value},
        socket
      ) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      asked = asked_values(socket.assigns.plan, node, kind, field)
      granted = granted_values(socket, node, kind, field)

      if field in Map.get(@set_fields, kind, []) and (value in asked or value in granted) do
        chosen =
          if value in granted,
            do: List.delete(granted, value),
            else: Enum.filter(asked, &(&1 in [value | granted])) ++ (granted -- asked)

        subset = put_set(socket.assigns.subset, node, kind, field, chosen, asked)
        {:noreply, socket |> assign(:subset, subset) |> walk_again({kind, node})}
      else
        {:noreply, socket}
      end
    end)
  end

  # A host the person names under a wildcard host the ask carries, added
  # to the hosts it may talk to. Whether it lies inside the ask is the
  # home's to say: the preview answers it, or refuses it beside the row.
  # A node whose ask names no wildcard host offers no such box, and the
  # event is refused there as the box is absent, the walk left as it was.
  def handle_event("add_host", %{"node" => node, "host" => host}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      host = String.trim(host)
      granted = granted_values(socket, node, "egress", "domains")
      offered? = wildcard_host?(ask_row(socket.assigns.plan, "egress", node))

      if not offered? or host == "" or host in granted do
        {:noreply, socket}
      else
        asked = asked_values(socket.assigns.plan, node, "egress", "domains")

        subset =
          put_set(socket.assigns.subset, node, "egress", "domains", granted ++ [host], asked)

        {:noreply, socket |> assign(:subset, subset) |> walk_again({"egress", node})}
      end
    end)
  end

  # A node's network methods narrowed to the GET and HEAD it asks for,
  # or back to its whole ask: offered only where it asks for others too.
  def handle_event("get_head_only", %{"node" => node}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      asked = asked_values(socket.assigns.plan, node, "egress", "methods")

      case get_and_head(asked) do
        [_ | _] = kept ->
          granted = granted_values(socket, node, "egress", "methods")
          chosen = if Enum.sort(granted) == Enum.sort(kept), do: asked, else: kept
          subset = put_set(socket.assigns.subset, node, "egress", "methods", chosen, asked)
          {:noreply, socket |> assign(:subset, subset) |> walk_again({"egress", node})}

        [] ->
          {:noreply, socket}
      end
    end)
  end

  def handle_event("toggle_tool", %{"node" => node, "choice" => value}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      asked = asked_tools(socket.assigns.plan, node)

      if value in asked and asked != wildcard() do
        granted = granted_tools(socket, node)

        chosen =
          if value in granted,
            do: List.delete(granted, value),
            else: Enum.filter(asked, &(&1 in [value | granted]))

        subset = put_tools(socket.assigns.subset, node, chosen, asked)
        {:noreply, socket |> assign(:subset, subset) |> walk_again({"tools", node})}
      else
        {:noreply, socket}
      end
    end)
  end

  # A wildcard ask is granted whole or not at all: no tool, or every one.
  def handle_event("toggle_every_tool", %{"node" => node}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      if asked_tools(socket.assigns.plan, node) == wildcard() do
        chosen = if granted_tools(socket, node) == [], do: wildcard(), else: []
        subset = put_tools(socket.assigns.subset, node, chosen, wildcard())
        {:noreply, socket |> assign(:subset, subset) |> walk_again({"tools", node})}
      else
        {:noreply, socket}
      end
    end)
  end

  def handle_event("set_limits", %{"node" => node, "limits" => limits}, socket)
      when is_map(limits) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      current = get_in(socket.assigns.subset, [node, "limits"]) || %{}

      with %{} = asked <- asked_limits(socket.assigns.plan, node),
           {:ok, record} <- lowered(limits, asked, current) do
        subset = put_record(socket.assigns.subset, node, "limits", record)
        {:noreply, socket |> assign(:subset, subset) |> walk_again({"limits", node})}
      else
        {:error, sentence} -> {:noreply, refuse(socket, {"limits", node}, sentence)}
        nil -> {:noreply, socket}
      end
    end)
  end

  # The trusted picker: a folder inside one the ask names, listed through
  # `file.list` under the person's own context.
  def handle_event("open_picker", %{"node" => node, "path" => path}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      asked = asked_values(socket.assigns.plan, node, "storage", "paths")
      folder = Prima.EntryPath.door_path(path)

      if folder != nil and inside?(folder, asked) do
        case Ops.call_tool(socket, "file/list", %{"path" => String.trim_trailing(folder, "/")}) do
          {:ok, %{entries: entries}} ->
            {:noreply,
             assign(socket, picker: %{node: node, path: folder, entries: entries}, error: nil)}

          {:ok, _other} ->
            {:noreply, assign(socket, picker: %{node: node, path: folder, entries: []})}

          {:error, reason} ->
            {:noreply,
             socket
             |> assign(:picker, nil)
             |> refuse({"storage", node}, Ops.error_message(reason))}
        end
      else
        {:noreply, socket}
      end
    end)
  end

  def handle_event("close_picker", _params, socket), do: {:noreply, assign(socket, :picker, nil)}

  # A path the person picked: inside the ask, in the storage door's
  # spelling (`Prima.EntryPath.door_path/1`), so the call it is meant
  # to cover matches it. It takes the place of what it narrows, the asked
  # folder it sits in.
  def handle_event("pick_path", %{"node" => node, "path" => path}, socket) do
    CyfrWeb.ContextGuard.guard(socket, fn socket ->
      asked = asked_values(socket.assigns.plan, node, "storage", "paths")
      picked = Prima.EntryPath.door_path(path)

      if picked != nil and inside?(picked, asked) do
        granted = granted_values(socket, node, "storage", "paths")
        kept = Enum.reject(granted, &(&1 != picked and inside?(picked, [&1])))
        chosen = Enum.uniq(kept ++ [picked])
        subset = put_set(socket.assigns.subset, node, "storage", "paths", chosen, asked)

        {:noreply, socket |> assign(picker: nil, subset: subset) |> walk_again({"storage", node})}
      else
        {:noreply, socket}
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # Named accounts
  # ---------------------------------------------------------------------------

  # The edge a default's slot sits on.
  defp default_edge({:need, need, nil}), do: {:ok, {:need, need}}
  defp default_edge({:dep, from, dep}), do: {:ok, {:dep, from, dep}}
  defp default_edge(_slot), do: :error

  # The need an account's entry meets: the app's need its edge names, or
  # the dependency's, the one it names where there are several.
  defp account_need(plan, {:account, {:need, need}, _ref}, _held),
    do: slot_need(plan, {:need, need, nil}, need)

  defp account_need(plan, {:account, {:dep, from, dep}, _ref}, held) do
    with %{} = row <- dep_row(plan, from, dep) do
      case row_needs(row) do
        [one] -> one
        needs -> Enum.find(needs, &(field(&1, :need) == held.need))
      end
    end
  end

  defp candidate_picks(nil), do: []

  defp candidate_picks(need),
    do: need |> candidates_of() |> Enum.map(&candidate_pick/1) |> Enum.reject(&is_nil/1)

  # The accounts a need's row draws, each with what its row shows: its
  # control's token, the entry pressed, why it is no decision yet, and
  # whether the head's `once` of it was used.
  defp account_rows(plan, choices, edge, keep) do
    for {slot, choice} <- accounts_on(choices, edge), keep.(choice) do
      %{
        slot: slot,
        token: slot_token(slot),
        choice: choice,
        pick: if(is_binary(choice.id), do: {choice.source, choice.id}),
        why: account_problem(slot, choices),
        renewable?: plan |> account_head(edge, choice.name) |> once_used?()
      }
    end
  end

  # The id of an account's name form, one per rendered sheet and account,
  # so the page can recover the form after a reconnect: the sheet's id
  # and the account's slot token, encoded to characters an id carries
  # anywhere.
  defp account_form_id(sheet, token),
    do: "consent-sheet-#{sheet}-account-#{Base.url_encode64(token, padding: false)}"

  # The accounts a dependency's need draws: all of the edge's when the
  # dependency declares one need; else those for this need, and the first
  # need draws any that names none.
  defp dep_accounts(plan, choices, row, need, index) do
    several? = length(row_needs(row)) > 1

    account_rows(plan, choices, {:dep, row.from, row.dep}, fn choice ->
      not several? or choice.need == field(need, :need) or (is_nil(choice.need) and index == 0)
    end)
  end

  # What a pick names: an entry of the athanor, a key shared with the
  # person, or a lending profile's label.
  defp picked(%{"entry_id" => id}) when is_binary(id) and id != "", do: {:ok, "own", id}

  defp picked(%{"share_id" => id}) when is_binary(id) and id != "", do: {:ok, "share", id}

  defp picked(%{"label" => label}) when is_binary(label) and label != "",
    do: {:ok, "label", label}

  defp picked(_params), do: :error

  # A slot bound to what the person picked, keeping the lifetime they gave
  # it, and its field map only while the entry is the same; the
  # candidates close once chosen.
  defp choose(socket, slot, source, id, need) do
    choice =
      case Map.get(socket.assigns.choices, slot) do
        %{} = held ->
          held
          |> rebound(source, id)
          |> Map.merge(%{source: source, id: id, need: need, renew: false})

        nil ->
          new_choice(source, id, need)
      end

    assign(socket,
      choices: Map.put(socket.assigns.choices, slot, choice),
      opened: MapSet.delete(socket.assigns.opened, slot)
    )
  end

  # A map was chosen for one entry: another entry is asked again.
  defp rebound(%{source: source, id: id} = held, source, id), do: held
  defp rebound(held, _source, _id), do: Map.drop(held, [:fields, :unmapped])

  # Every choice previews the walk again, each entry chosen held to its
  # field map, and hands it to the layer. Called inside the event's own
  # guard, naming the control that made the choice (`at`), beside which a
  # refusal is shown.
  defp walk_again(socket, at) do
    socket
    |> assign(:choices, mapped(socket.assigns.choices, socket.assigns.plan))
    |> preview(at)
    |> tell_layer()
  end

  # Where a refusal of a map answer is shown: on the need, or on the
  # account's row.
  defp map_refusal({:account, _edge, _ref} = slot), do: {:lifetime, slot}
  defp map_refusal(slot), do: slot_refusal(slot)

  # What holds the grant with nothing previewed: a field map still to be
  # chosen, or an account chosen whole while its edge's default is
  # undecided.
  defp holds_grant?(choices),
    do:
      Enum.any?(choices, fn {slot, choice} ->
        map_pending?(choice) or awaits_default?(slot, choices)
      end)

  # What the home last previewed: the choices and the preview of exactly
  # those, put back whole when it refuses a later choice.
  defp previewed(%{assigns: %{preview: %{} = preview}} = socket) do
    assign(socket, :previewed, %{
      choices: socket.assigns.choices,
      subset: socket.assigns.subset,
      preview: preview
    })
  end

  defp previewed(socket), do: socket

  # A refusal beside the control that caused it, the walk left as it was.
  defp refuse(socket, at, message), do: assign(socket, :refusal, %{at: at, message: message})

  # ---------------------------------------------------------------------------
  # Lifetimes
  # ---------------------------------------------------------------------------

  # The five choices, each named by what it does; "this session" by the
  # time it ends, never by signing out, since an until is fixed once
  # committed.
  #
  # A binding that reopens with the time its head was granted until, still
  # ahead, shows that time too, pressed: the until it keeps unless the
  # person chooses again. A time is the person's own, by the clock alone
  # on their today and with its date on another day
  # (`PrismWeb.CoreComponents.timed/1`), so the browser's zone decides
  # the day, never UTC's.
  defp lifetime_options(choice, session_end, now) do
    session =
      case session_until(session_end, now) do
        %DateTime{} = at -> [{"session", {"This session, until ", at, ""}}]
        nil -> []
      end

    kept =
      with %{choice: nil, lifetime: %{"kind" => "until", "until" => until}} <- choice,
           {:ok, at, _offset} <- DateTime.from_iso8601(until) do
        [{"kept", {"Until ", at, ", as granted"}}]
      else
        _none -> []
      end

    kept ++
      [{"standing", "Until revoked"}, {"5m", "5 minutes"}, {"1h", "1 hour"}] ++
      session ++ [{"once", "Once (one run)"}]
  end

  defp chosen_lifetime(%{choice: choice}) when is_binary(choice), do: choice
  defp chosen_lifetime(%{lifetime: %{"kind" => kind}}) when kind in ["standing", "once"], do: kind
  defp chosen_lifetime(%{lifetime: %{"kind" => "until"}}), do: "kept"
  defp chosen_lifetime(_choice), do: nil

  attr :choice, :map, required: true
  attr :token, :string, required: true
  attr :session_end, :any, default: nil
  attr :now, :any, required: true
  attr :myself, :any, required: true

  # The lifetime choices of one binding, the one it lives by pressed.
  defp lifetime_buttons(assigns) do
    ~H"""
    <button
      :for={{value, text} <- lifetime_options(@choice, @session_end, @now)}
      type="button"
      phx-click="set_lifetime"
      phx-target={@myself}
      phx-value-slot={@token}
      phx-value-lifetime={value}
      aria-pressed={to_string(chosen_lifetime(@choice) == value)}
      data-lifetime={value}
      class={choice_class(chosen_lifetime(@choice) == value)}
    >
      <.timed :if={is_tuple(text)} words={text} />{if is_binary(text), do: text}
    </button>
    """
  end

  # ---------------------------------------------------------------------------
  # Narrowing
  # ---------------------------------------------------------------------------

  defp wildcard, do: Prima.ConsentPreview.Row.wildcard()

  defp ask_row(plan, kind, node),
    do: Enum.find(plan_rows(plan), &(&1["kind"] == kind and &1["node"] == node))

  defp plan_rows(%{rows: rows}) when is_list(rows), do: rows
  defp plan_rows(_plan), do: []

  defp asked_values(plan, node, kind, field) do
    case ask_row(plan, kind, node) do
      %{"values" => %{^field => values}} when is_list(values) -> values
      _none -> []
    end
  end

  defp asked_tools(plan, node), do: asked_values(plan, node, "tools", "tools")

  defp asked_limits(plan, node) do
    case ask_row(plan, "limits", node) do
      %{"values" => %{} = limits} -> limits
      _none -> nil
    end
  end

  defp granted_values(socket, node, kind, field) do
    case get_in(socket.assigns.subset, [node, kind, field]) do
      values when is_list(values) -> values
      nil -> asked_values(socket.assigns.plan, node, kind, field)
    end
  end

  defp granted_tools(socket, node) do
    case get_in(socket.assigns.subset, [node, "tools"]) do
      tools when is_list(tools) -> tools
      nil -> asked_tools(socket.assigns.plan, node)
    end
  end

  # The GET and HEAD a node's method ask names, when it names others too:
  # what "GET and HEAD only" keeps.
  defp get_and_head(asked) do
    kept = Enum.filter(@read_methods, &(&1 in asked))
    if kept != [] and length(kept) < length(asked), do: kept, else: []
  end

  # A narrowing named by the methods it keeps, never as "read only": a GET
  # can still disclose.
  defp methods_only_label(methods), do: Enum.join(methods, " and ") <> " only"

  # A field narrowed back to its whole ask names nothing and is dropped,
  # so the decision is the same input as one that never narrowed it.
  defp put_set(subset, node, kind, field, chosen, asked) do
    record = get_in(subset, [node, kind]) || %{}

    record =
      if Enum.sort(chosen) == Enum.sort(asked),
        do: Map.delete(record, field),
        else: Map.put(record, field, chosen)

    put_record(subset, node, kind, record)
  end

  defp put_tools(subset, node, chosen, asked) do
    node_record = Map.get(subset, node, %{})

    node_record =
      if Enum.sort(chosen) == Enum.sort(asked),
        do: Map.delete(node_record, "tools"),
        else: Map.put(node_record, "tools", chosen)

    put_node(subset, node, node_record)
  end

  defp put_record(subset, node, kind, record) when record == %{},
    do: put_node(subset, node, Map.delete(Map.get(subset, node, %{}), kind))

  defp put_record(subset, node, kind, record),
    do: put_node(subset, node, Map.put(Map.get(subset, node, %{}), kind, record))

  defp put_node(subset, node, record) when record == %{}, do: Map.delete(subset, node)
  defp put_node(subset, node, record), do: Map.put(subset, node, record)

  defp inside?(path, asked), do: Prima.EntryPath.path_granted?(path, asked)

  # ---------------------------------------------------------------------------
  # The walk
  # ---------------------------------------------------------------------------

  defp load_plan(socket, was \\ nil) do
    args =
      %{"ref" => socket.assigns.ref}
      |> Prima.MapUtil.put_present("label", socket.assigns.label)

    case Ops.call_tool(socket, "profile/plan", args) do
      {:ok, plan} ->
        socket = reopen_if_moved(socket, was, plan)

        socket
        |> assign(plan: plan, error: nil, choices: mapped(socket.assigns.choices, plan))
        |> preview()

      {:error, reason} ->
        assign(socket, plan: nil, preview: nil, error: Ops.error_message(reason))
    end
  end

  # A plan made again while the sheet is open answers for the grant and the
  # ask as they stand now. When either moved since the plan the sheet held
  # (`was`) — a release landed (another shape), or another client committed
  # (another head revision, which a refused commit's `stale_plan` names) —
  # nothing the sheet holds was chosen against them: not its narrowing, its
  # accounts nor its lifetimes. So it opens again exactly as a prompt
  # opening now would (`head_narrowing`, the plan's own choices), never carrying the old head's grant over the new one, and
  # says so. Only a plan made again over the same ask and the same head
  # keeps what the person chose.
  #
  # Both ways a sheet plans again pass the plan it held (`was`): a refused
  # commit (`update/2`'s `replan`) and a walk returned with a credential
  # entered (`replan` on the walk). The notice is true only of the reopen
  # it names, so a plan made again over what the sheet holds clears it, and
  # the walk last previewed goes with a reopen, never to be put back.
  defp reopen_if_moved(socket, was, plan) when is_map(was) do
    if shape_of(was) != shape_of(plan) or head_of(was) != head_of(plan) do
      assign(socket,
        subset: subset_of(plan[:head_narrowing]),
        choices: initial_choices(plan, DateTime.utc_now()),
        moved: true,
        previewed: nil,
        refusal: nil,
        account_refusal: nil
      )
    else
      assign(socket, :moved, false)
    end
  end

  defp reopen_if_moved(socket, _first_plan, _plan), do: socket

  defp head_of(plan), do: plan[:expected_consent_revision]

  defp shape_of(plan), do: plan[:shape_digest]

  # A plan whose closure is unresolved has nothing to preview: the preview
  # and the commit refuse it, and the sheet names what is missing instead.
  #
  # A choice the home refuses puts back the last walk that previewed, its
  # choices and its preview, and says why beside the control that made it
  # (`at`): the person keeps every control and chooses again, and the layer
  # is never left holding a preview of other choices than its own. Beyond
  # offering only what the ask names, the sheet checks nothing: what a
  # narrowing may be is the home's to decide.
  #
  # A field map still to be chosen holds the grant: nothing is previewed,
  # so there is nothing to confirm, until each field has an entry field.
  # So does an account chosen whole while its edge's default is undecided,
  # until the default is: the home refuses an account beside no default,
  # and the choice is kept, with no refusal, while the person chooses the
  # default.
  # A refusal of a choice with no walk previewed before it is shown beside
  # that choice too, with nothing to confirm.
  defp preview(socket, at \\ nil)
  defp preview(%{assigns: %{plan: nil}} = socket, _at), do: socket
  defp preview(%{assigns: %{plan: %{unresolved: %{}}}} = socket, _at), do: socket

  defp preview(socket, at) do
    if holds_grant?(socket.assigns.choices) do
      assign(socket, preview: nil, error: nil, refusal: nil)
    else
      read_preview(socket, at)
    end
  end

  defp read_preview(socket, at) do
    case Ops.call_tool(socket, "profile/preview", %{"decisions" => decisions_payload(socket)}) do
      {:ok, preview} ->
        socket |> assign(preview: preview, error: nil, refusal: nil) |> previewed()

      {:error, reason} ->
        case {at, socket.assigns.previewed} do
          {nil, _previewed} ->
            assign(socket, preview: nil, error: Ops.error_message(reason))

          # A choice's refusal is the sheet's one: it takes the place of a
          # failed re-plan's sentence, which spoke of another walk.
          {at, %{} = last} ->
            socket
            |> assign(
              choices: last.choices,
              subset: last.subset,
              preview: last.preview,
              error: nil
            )
            |> refuse(at, Ops.error_message(reason))

          {at, nil} ->
            socket
            |> assign(preview: nil, error: nil)
            |> refuse(unpreviewed_at(at), Ops.error_message(reason))
        end
    end
  end

  # A need's or a dependency's lifetime refusal is drawn on its preview
  # row, or on the need while its lifetime is still to be chosen. With no
  # preview and a lifetime chosen there is neither, so it is drawn beside
  # the choice; an account's row draws its own.
  defp unpreviewed_at({:lifetime, {:account, _edge, _ref}} = at), do: at
  defp unpreviewed_at({:lifetime, slot}), do: slot_refusal(slot)
  defp unpreviewed_at(at), do: at

  # The layer holds what its confirmation commits: told each walk, the
  # preview of exactly these decisions or none.
  defp tell_layer(%{assigns: %{layer: layer}} = socket) when is_binary(layer) do
    send_update(PrismWeb.SystemLayer, id: layer, walk: walk_now(socket))
    socket
  end

  defp tell_layer(socket), do: socket

  defp walk_now(socket) do
    %{
      prompt: socket.assigns[:prompt_id],
      plan: socket.assigns.plan,
      preview: socket.assigns.preview,
      decisions: decisions_payload(socket),
      held: socket.assigns.choices
    }
  end

  defp decisions_payload(socket) do
    decisions(
      socket.assigns.ref,
      socket.assigns.label,
      socket.assigns.subset,
      socket.assigns.choices,
      head_decisions(socket.assigns.plan)
    )
  end

  # What a re-grant's head decided that the sheet offers no choice of
  # (`profile.plan`'s `head_decisions`), sent so the grant renews it.
  defp head_decisions(%{head_decisions: %{} = held}), do: held
  defp head_decisions(_first_grant), do: %{}

  # ---------------------------------------------------------------------------
  # The plan's needs
  # ---------------------------------------------------------------------------

  # The need a slot's event names: one of the app's, or one of the
  # dependency's on that edge.
  defp slot_need(plan, {:need, _need, _name}, name),
    do: plan |> field(:needs) |> List.wrap() |> Enum.find(&(field(&1, :need) == name))

  defp slot_need(plan, {:dep, from, dep}, name) do
    case dep_row(plan, from, dep) do
      nil -> nil
      row -> Enum.find(row_needs(row), &(field(&1, :need) == name))
    end
  end

  defp candidate_pick(candidate) do
    case candidate do
      %{entry_id: id} when is_binary(id) -> {"own", id}
      %{share_id: id} when is_binary(id) -> {"share", id}
      _other -> nil
    end
  end

  # The reagent reads the value itself: a disclose-only need, a need
  # declaring disclosure, or the slot of a manifest declaring no needs.
  defp reads_itself?(need),
    do:
      not declared?(need) or field(need, :disclose_only) == true or
        field(need, :disclose) == true

  # Only an API key is entered through the layer's credential prompt.
  defp connectable?(need),
    do: field(need, :kind) == "api_key" and field(need, :source) != "provided"

  defp connect_request(prompt_id, slot, need) do
    return =
      case slot do
        {:need, _need, _name} -> %{prompt: prompt_id, need: field(need, :need)}
        {:dep, from, dep} -> %{prompt: prompt_id, from: from, dep: dep, need: field(need, :need)}
      end

    %{
      provider: field(need, :provider),
      field: one_field(field(need, :fields)),
      hosts: field(need, :hosts) || [],
      paths: field(need, :paths) || [],
      disclose_needed: reads_itself?(need),
      return: return
    }
  end

  defp one_field([name]) when is_binary(name), do: name
  defp one_field(_none_or_several), do: PrismWeb.SystemLayer.Prompt.default_field()

  # Whether the plan offers a slot to bind, the source's or a dependency's.
  defp offers_slots?(plan),
    do: List.wrap(field(plan, :needs)) != [] or List.wrap(field(plan, :dependency_needs)) != []

  # Whether no credential need is declared by the app or any dependency.
  defp asks_no_credentials?(plan) do
    not Enum.any?(List.wrap(field(plan, :needs)), &declared?/1) and
      List.wrap(field(plan, :dependency_needs)) == []
  end

  # ---------------------------------------------------------------------------
  # Render
  # ---------------------------------------------------------------------------

  @impl true
  def render(assigns) do
    shown = shown_rows(assigns.plan, assigns.preview)

    assigns =
      assigns
      |> assign(:shown, shown)
      |> assign(:offers_slots?, offers_slots?(assigns.plan))
      |> assign(:approving?, approving?(assigns.preview))
      |> assign(:now, DateTime.utc_now())
      |> assign(:word, word(assigns.plan[:source_ref] || assigns.ref))

    ~H"""
    <div class="consent-sheet space-y-3 text-sm" id={"consent-sheet-#{@id}"} phx-hook="LocalTimes">
      <header class="consent-sheet__header">
        <h3 class="font-medium">{title(@plan, @word)}</h3>
        <!-- Which furnace the grant lands in: a vault entry is the athanor's,
             and binding one in the wrong chat is the easy mistake. -->
        <p :if={@plan} class="consent-sheet__subtitle text-gray-400">
          {@ref}{if assigns[:athanor_name], do: " · in #{@athanor_name}"}
        </p>
        <p :if={@word == "reagent"} class="text-gray-400" data-glossary="reagent">
          {Prima.Glossary.sentence(:reagent)}
        </p>
        <p :if={@word == "tincture"} class="text-gray-400" data-glossary="tincture">
          {Prima.Glossary.sentence(:tincture)}
        </p>
      </header>

      <p :if={@error} class="consent-sheet__error" role="alert">{@error}</p>

      <section
        :if={unresolved(@plan)}
        class="consent-sheet__unresolved"
        role="alert"
        data-test="grant-unresolved"
      >
        <p class="font-medium">This {@word} cannot be granted yet.</p>
        <p>{unresolved_sentence(unresolved(@plan))}</p>
      </section>

      <div :if={@plan && !unresolved(@plan)} class="space-y-3">
        <section :if={warnings(@plan) != []} class="consent-sheet__warnings">
          <p :for={warning <- warnings(@plan)}>{warning}</p>
          <p :if={assigns[:athanor_route] && vault_first?(@plan)} data-test="grant-vault-first">
            <.link
              navigate={PrismWeb.Focus.path(@athanor_route, "/vault")}
              class="consent-sheet__link underline"
            >
              Add a vault entry
            </.link>
            first, then come back here.
          </p>
        </section>

        <p :if={@moved} role="alert" class="text-sm text-amber-400" data-test="grant-moved">
          This {@word} or its grant changed while this was open, so it opens again on the grant
          as it stands now — review it before you confirm.
        </p>

        <section
          :if={(@plan[:shape_diff] || []) != []}
          class="consent-sheet__delta"
          data-test="grant-delta"
        >
          <h4 class="font-medium">What changed since your grant</h4>
          <div
            :for={group <- delta_groups(@plan, @plan[:source_ref] || @ref)}
            data-test="grant-delta-node"
            data-node={group.node}
          >
            <h5 :if={group.heading} class="font-medium" data-test="grant-delta-heading">
              {group.heading}
            </h5>
            <ul>
              <li :for={entry <- group.entries}>
                <strong>{capability_label(entry.capability)}</strong>
                <span :if={entry.added != []}>
                  asks for {delta_values(entry.capability, entry.added)}, which your grant does not give
                </span>
                <span :if={entry.removed != []}>
                  no longer asks for {delta_values(entry.capability, entry.removed)}
                </span>
              </li>
            </ul>
          </div>
        </section>

        <section
          :if={@offers_slots?}
          class="consent-sheet__needs space-y-2"
          data-test="grant-needs"
        >
          <h4 class="font-medium">Vault entries</h4>
          <.refusal refusal={@refusal} at={:suggestion} />
          <.refusal refusal={@account_refusal} at={:account} />
          <p :if={asks_no_credentials?(@plan)} class="consent-sheet__empty">
            This {@word} asks for no credentials.
          </p>

          <.need
            :for={need <- List.wrap(@plan[:needs])}
            sheet={@id}
            slot_key={{:need, need.need, nil}}
            need={need}
            entry={@plan[:source_ref] || @ref}
            from={@plan[:source_ref] || @ref}
            choice={Map.get(@choices, {:need, need.need, nil})}
            opened={MapSet.member?(@opened, {:need, need.need, nil})}
            several={false}
            lenders={[]}
            edge={{:need, need.need}}
            edge_label="@ingress"
            accounts={account_rows(@plan, @choices, {:need, need.need}, fn _ -> true end)}
            myself={@myself}
            athanor_route={assigns[:athanor_route]}
            refusal={@refusal}
            session_end={@session_end}
            now={@now}
          />

          <div
            :for={row <- List.wrap(@plan[:dependency_needs])}
            class="consent-sheet__dep space-y-1"
            data-dep={row.dep}
            data-from={row.from}
          >
            <p class="text-xs text-gray-400">{row.dep}, called by {row.from}</p>
            <.need
              :for={{need, index} <- Enum.with_index(row.needs)}
              sheet={@id}
              slot_key={{:dep, row.from, row.dep}}
              need={need}
              entry={row.dep}
              from={row.from}
              choice={Map.get(@choices, {:dep, row.from, row.dep})}
              opened={MapSet.member?(@opened, {:dep, row.from, row.dep})}
              several={length(row.needs) > 1}
              lenders={if index == 0, do: List.wrap(row[:candidates]), else: []}
              edge={{:dep, row.from, row.dep}}
              edge_label={row.dep}
              accounts={dep_accounts(@plan, @choices, row, need, index)}
              myself={@myself}
              athanor_route={assigns[:athanor_route]}
              refusal={@refusal}
              session_end={@session_end}
              now={@now}
            />
          </div>
        </section>

        <section class="consent-sheet__rows space-y-2" data-test="grant-rows">
          <h4 class="font-medium">
            {if @approving?, do: "You are approving", else: "This #{@word} asks for"}
          </h4>
          <p :if={@shown == []} class="consent-sheet__empty">Nothing beyond its own limits.</p>
          <div
            :for={canvas <- canvases(@shown)}
            class="consent-sheet__canvas space-y-1"
            role="note"
            data-test="canvas-sentences"
            data-node={canvas.node}
          >
            <p>
              It is on screen whenever a thread it draws is shown, and what it
              reads it can send out of the browser. Like every canvas it is told
              which apps are installed and which are open, how the screen looks
              (the mode, the accent, the language and the time zone) and your
              display name.
            </p>
            <p data-test="canvas-opens-file">
              It can open a file of this thread when you tap, in CYFR's own view
              or as a download.
            </p>
            <p :if={canvas.feeds?} data-test="canvas-feed">
              A tap on it can run an action of a feed it reads, with no button of
              its own listed here.
            </p>
          </div>
          <p :if={entry_writes?(@shown)} class="consent-sheet__warning" role="note">
            Can rewrite this athanor's own (local) entries — a rewritten entry
            re-registers on the next scan and runs at the same version.
          </p>

          <div
            :for={{kind, rows} <- drawn_kinds(@shown)}
            class="consent-sheet__kind"
            data-kind={kind}
          >
            <h5 class="text-xs font-semibold uppercase tracking-wider text-gray-400">
              {kind_heading(kind)}
            </h5>
            <.row
              :for={row <- rows}
              row={row}
              ask={ask_row(@plan, kind, row["node"])}
              not_held={not_held(@plan, kind, row["node"])}
              myself={@myself}
              approving?={@approving?}
              refusal={@refusal}
              slot_key={row_slot(row, @choices)}
              choices={@choices}
              head={head_binding(@plan, row)}
              session_end={@session_end}
              now={@now}
            />
          </div>

          <p
            :if={left_out(@plan, @shown) != []}
            role="note"
            class="text-xs text-amber-300"
            data-test="grant-leaves-out"
          >
            {left_out_line(left_out(@plan, @shown))}
          </p>

          <div
            :if={@approving? and (removed(@preview) != [] or gone_servers(@plan) != [])}
            class="consent-sheet__removed"
            data-test="grant-removed"
          >
            <h5 class="text-xs font-semibold uppercase tracking-wider text-gray-400">
              What this grant removes
            </h5>
            <p
              :for={item <- removed(@preview)}
              class="consent-sheet__removal"
              data-binding={item["binding_key"]}
            >
              {removal_line(item, @word)}
            </p>
            <p :for={name <- gone_servers(@plan)} class="consent-sheet__removal" data-server={name}>
              Removes tool server {name}: this athanor can no longer grant it
            </p>
          </div>

          <p :if={@offers_slots?} class="consent-sheet__note text-gray-400">
            Vault entries are sealed at rest. A reagent never holds a vault entry's value
            unless its row says the value is disclosed to it.
          </p>
        </section>

        <section
          :if={asks(@plan) != []}
          class="consent-sheet__asks space-y-2"
          data-test="grant-asks"
        >
          <h4 class="font-medium">What it says it asks you first</h4>
          <p class="consent-sheet__note text-gray-400">
            Its developer says it asks you before it does any of these. Nothing checks that it
            does: what it can reach is only what you grant here.
          </p>
          <div
            :for={group <- ask_groups(@plan, @plan[:source_ref] || @ref, @word)}
            data-test="grant-asks-node"
            data-node={group.node}
          >
            <h5 :if={group.heading} class="text-xs text-gray-400">{group.heading}</h5>
            <ul>
              <li :for={ask <- group.asks} data-ask={ask.name}>{ask.title}</li>
            </ul>
          </div>
        </section>

        <section :if={@picker} class="consent-sheet__picker" data-test="grant-picker">
          <h4 class="font-medium">Choose inside {@picker.path}</h4>
          <ul>
            <li :for={entry <- @picker.entries} class="flex items-center gap-2">
              <span class="font-mono">{entry.name}{if entry.kind == :dir, do: "/"}</span>
              <button
                :if={entry.kind == :dir}
                type="button"
                phx-click="open_picker"
                phx-target={@myself}
                phx-value-node={@picker.node}
                phx-value-path={@picker.path <> entry.name <> "/"}
                class="consent-sheet__choice"
              >
                Open
              </button>
              <button
                type="button"
                phx-click="pick_path"
                phx-target={@myself}
                phx-value-node={@picker.node}
                phx-value-path={@picker.path <> entry.name <> if(entry.kind == :dir, do: "/", else: "")}
                class="consent-sheet__choice"
              >
                Choose
              </button>
            </li>
          </ul>
          <p :if={@picker.entries == []} class="consent-sheet__empty">This folder is empty.</p>
          <button
            type="button"
            phx-click="close_picker"
            phx-target={@myself}
            class="consent-sheet__choice"
          >
            Done
          </button>
        </section>
      </div>
    </div>
    """
  end

  attr :sheet, :string, required: true
  attr :slot_key, :any, required: true
  attr :need, :map, required: true
  attr :entry, :string, required: true
  attr :from, :string, required: true
  attr :choice, :map, default: nil
  attr :opened, :boolean, default: false
  attr :several, :boolean, default: false
  attr :lenders, :list, default: []
  attr :edge, :any, required: true
  attr :edge_label, :string, required: true
  attr :accounts, :list, default: []
  attr :myself, :any, required: true
  attr :athanor_route, :any, default: nil
  attr :refusal, :map, default: nil
  attr :session_end, :any, default: nil
  attr :now, :any, required: true

  # One credential need and what can meet it. The chosen entry is the
  # pressed choice; the others open on "Change", or unasked where the plan
  # says a choice is required. A need the publisher's configuration fills
  # takes no choice at all. Beneath it, each named account of its edge, and
  # "Add another account" where its default is an entry, or a key a
  # profile lends, which adding one switches to that entry.
  defp need(assigns) do
    need = assigns.need
    candidates = candidates_of(need)
    chosen = chosen_pick(assigns.choice, need, assigns.several)
    suggestion = suggested_pick(need)
    lender = chosen_lender(assigns.choice)
    open? = assigns.opened or (field(need, :choice_required) == true and is_nil(assigns.choice))
    provided? = field(need, :source) == "provided"

    shown =
      cond do
        open? -> candidates
        chosen != nil -> Enum.filter(candidates, &(candidate_pick(&1) == chosen))
        lender != nil -> []
        suggestion != nil -> Enum.filter(candidates, &(candidate_pick(&1) == suggestion))
        true -> candidates
      end

    # A lending profile is shown when the person asks, when it is the
    # choice, or when no entry can meet the need.
    lenders_shown =
      if open? or lender != nil or candidates == [], do: assigns.lenders, else: []

    options = length(candidates) + length(assigns.lenders)
    chosen_candidate = chosen && Enum.find(candidates, &(candidate_pick(&1) == chosen))

    # The entry the need already has: the one chosen, else the one the plan
    # suggests while no profile's key is chosen instead.
    held_entry =
      chosen_candidate ||
        (is_nil(lender) && suggestion &&
           Enum.find(candidates, &(candidate_pick(&1) == suggestion)))

    assigns =
      assign(assigns,
        provided?: provided?,
        held_entry: held_entry,
        chosen_candidate: chosen_candidate,
        candidates: candidates,
        shown: shown,
        lenders_shown: lenders_shown,
        chosen: chosen,
        lender: lender,
        changeable?: not open? and options > length(shown) + length(lenders_shown),
        nothing?: candidates == [] and assigns.lenders == [],
        token: slot_token(assigns.slot_key),
        events: slot_events(assigns.slot_key),
        addable?:
          not provided? and declared?(need) and
            (chosen != nil or (lender != nil and assigns.lenders != [])),
        lent_by: if(chosen != nil, do: lent_by(assigns.choice))
      )

    ~H"""
    <div
      class="consent-sheet__need"
      data-need={field(@need, :need)}
      data-test="grant-need"
    >
      <div class="consent-sheet__need-reason">{field(@need, :reason)}</div>
      <div class="consent-sheet__need-what text-xs text-gray-400">{need_words(@need)}</div>

      <p
        :if={(not @provided? and @held_entry) && need_for(@need) != ""}
        class="consent-sheet__held"
        data-test="grant-held"
      >
        You already have an entry for {need_for(@need)}: {@held_entry.name}
      </p>

      <p :if={@provided?} class="consent-sheet__provided" data-test="grant-provided">
        Provided by {publisher(@from)} as public configuration, sent only to <span class="font-mono">{destination_label(field(@need, :destination))}</span>.
      </p>

      <div :if={not @provided?} class="consent-sheet__choices flex flex-wrap gap-2">
        <button
          :for={candidate <- @shown}
          type="button"
          phx-click={@events.pick}
          phx-target={@myself}
          {@events.values}
          phx-value-need={field(@need, :need)}
          {pick_values(candidate)}
          aria-pressed={to_string(candidate_pick(candidate) == @chosen)}
          data-test="grant-pick"
          class={choice_class(candidate_pick(candidate) == @chosen)}
        >
          {candidate.name}
          <span class="consent-sheet__fields">
            {candidate_words(candidate)}
          </span>
        </button>

        <button
          :for={lender <- @lenders_shown}
          type="button"
          phx-click={@events.pick}
          phx-target={@myself}
          {@events.values}
          phx-value-label={lender.label}
          aria-pressed={to_string(@lender == lender.label)}
          data-test="grant-pick"
          class={choice_class(@lender == lender.label)}
        >
          {lender.entry_name}
          <span class="consent-sheet__fields">
            {lender_words(@entry, lender)}
          </span>
        </button>

        <button
          :if={@changeable?}
          type="button"
          phx-click="change"
          phx-target={@myself}
          phx-value-slot={@token}
          data-test="grant-change"
          class="consent-sheet__choice"
        >
          Change
        </button>

        <button
          :if={@candidates != [] or @lenders != []}
          type="button"
          phx-click={@events.clear}
          phx-target={@myself}
          {@events.values}
          phx-value-need={field(@need, :need)}
          aria-pressed={to_string(is_nil(@choice))}
          class="consent-sheet__choice"
        >
          No entry
        </button>
      </div>

      <.field_map
        :if={(not @provided? and @chosen_candidate) && declared?(@need)}
        form={map_form_id(@sheet, @token)}
        token={@token}
        candidate={@chosen_candidate}
        need={@need}
        entry={@entry}
        choice={@choice}
        myself={@myself}
      />

      <p
        :if={not @provided? and field(@need, :attach_only_held) == true}
        class="consent-sheet__why"
        data-test="grant-why"
      >
        {@entry} reads the value itself, so only an entry you let it read can meet this
        need: your entries for {need_for(@need)} are attach-only, and it never holds their
        value.
      </p>

      <button
        :if={not @provided? and @nothing? and connectable?(@need)}
        type="button"
        phx-click="connect"
        phx-target={@myself}
        phx-value-slot={@token}
        phx-value-need={field(@need, :need)}
        data-test="grant-connect"
        class="consent-sheet__choice"
      >
        Paste your {field(@need, :provider)} API key
      </button>

      <p
        :if={not @provided? and @nothing? and declared?(@need) and not connectable?(@need)}
        class="consent-sheet__empty"
      >
        <.link
          :if={@athanor_route}
          navigate={PrismWeb.Focus.path(@athanor_route, elem(empty_offer(@need), 0))}
          class="consent-sheet__link underline"
        >
          {elem(empty_offer(@need), 1)}
        </.link>
        <span :if={!@athanor_route}>{elem(empty_offer(@need), 1)}</span>
        {elem(empty_offer(@need), 2)}
      </p>

      <p :if={is_binary(field(@need, :newer_shipped))} class="consent-sheet__update">
        <.link
          :if={@athanor_route}
          navigate={compendium_path(@athanor_route, @entry)}
          data-test="grant-update"
          class="consent-sheet__link underline"
        >
          Update {@entry} to {field(@need, :newer_shipped)}
        </.link>
        <span :if={!@athanor_route} data-test="grant-update">
          Update {@entry} to {field(@need, :newer_shipped)} in the Compendium, in the dev view
          (Settings, Preferences, Mode)
        </span>
      </p>

      <div
        :if={
          is_map(@choice) and is_nil(@choice.lifetime) and
            (@chosen != nil or (@lender != nil and @lenders != []))
        }
        class="consent-sheet__lifetime flex flex-wrap items-center gap-2"
        data-test="grant-lifetime-pending"
      >
        <span class="text-xs text-gray-400">
          The time this was granted until has passed. Choose how long it lives:
        </span>
        <.lifetime_buttons
          choice={@choice}
          token={@token}
          session_end={@session_end}
          now={@now}
          myself={@myself}
        />
        <.refusal refusal={@refusal} at={{:lifetime, @slot_key}} />
      </div>

      <.refusal refusal={@refusal} at={slot_refusal(@slot_key)} />

      <p :if={@lent_by} class="consent-sheet__note" data-test="grant-lent-switched">
        The default is now chosen here, not lent by {@lent_by}.
      </p>

      <div
        :for={account <- @accounts}
        class="consent-sheet__account space-y-1"
        data-test="grant-account"
        data-edge={@edge_label}
        data-account={account.choice.name}
      >
        <span :if={account.choice.fixed} class="font-medium" data-test="grant-account-name">
          {account.choice.name}
        </span>
        <form
          :if={!account.choice.fixed}
          id={account_form_id(@sheet, account.token)}
          phx-change="name_account"
          phx-submit="name_account"
          phx-target={@myself}
          class="consent-sheet__account-name"
        >
          <input type="hidden" name="slot" value={account.token} />
          <label class="text-xs">
            Account name
            <input
              type="text"
              name="name"
              value={account.choice.name}
              phx-debounce="300"
              data-test="grant-account-name"
              class="bg-transparent"
            />
          </label>
        </form>
        <p :if={account.why} class="consent-sheet__why" data-test="grant-account-why">
          {account.why}
        </p>

        <div class="consent-sheet__choices flex flex-wrap gap-2">
          <button
            :for={candidate <- @candidates}
            type="button"
            phx-click="pick_account"
            phx-target={@myself}
            phx-value-slot={account.token}
            {pick_values(candidate)}
            aria-pressed={to_string(candidate_pick(candidate) == account.pick)}
            data-test="grant-account-pick"
            class={choice_class(candidate_pick(candidate) == account.pick)}
          >
            {candidate.name}
            <span class="consent-sheet__fields">{candidate_words(candidate)}</span>
          </button>
        </div>

        <.field_map
          :if={account.pick != nil}
          form={map_form_id(@sheet, account.token)}
          token={account.token}
          candidate={Enum.find(@candidates, &(candidate_pick(&1) == account.pick))}
          need={@need}
          entry={@entry}
          choice={account.choice}
          myself={@myself}
        />

        <div
          class="consent-sheet__lifetime flex flex-wrap items-center gap-2"
          data-test="grant-account-lifetime"
        >
          <span :if={is_nil(account.choice.lifetime)} class="text-xs text-gray-400">
            The time this was granted until has passed. Choose how long it lives:
          </span>
          <span :if={is_map(account.choice.lifetime)} class="text-xs text-gray-400">
            How long it lives:
          </span>
          <.lifetime_buttons
            choice={account.choice}
            token={account.token}
            session_end={@session_end}
            now={@now}
            myself={@myself}
          />
          <button
            :if={account.renewable?}
            type="button"
            phx-click="renew"
            phx-target={@myself}
            phx-value-slot={account.token}
            aria-pressed={to_string(account.choice.renew)}
            data-test="grant-renew"
            class={choice_class(account.choice.renew)}
          >
            Grant once again
          </button>
        </div>

        <button
          type="button"
          phx-click="remove_account"
          phx-target={@myself}
          phx-value-slot={account.token}
          data-test="grant-account-remove"
          class="consent-sheet__choice"
        >
          Remove
        </button>
        <.refusal refusal={@refusal} at={{:lifetime, account.slot}} />
      </div>

      <button
        :if={@addable?}
        type="button"
        phx-click="add_account"
        phx-target={@myself}
        phx-value-slot={@token}
        data-test="grant-add-account"
        data-edge={@edge_label}
        class="consent-sheet__choice"
      >
        Add another account
      </button>
      <.refusal refusal={@refusal} at={{:add_account, @edge}} />
    </div>
    """
  end

  defp lent_by(%{lent_by: label}) when is_binary(label), do: label
  defp lent_by(_choice), do: nil

  attr :form, :string, required: true
  attr :token, :string, required: true
  attr :candidate, :map, default: nil
  attr :need, :map, required: true
  attr :entry, :string, required: true
  attr :choice, :map, default: nil
  attr :myself, :any, required: true

  # The chosen entry's field map: each pair of the map it is bound under
  # whose names differ, and, where the plan has no automatic map or the
  # choice waits on an answer (a held map naming a field the entry no
  # longer holds), the question, asked once: one select per field the need
  # reads over the entry's fields, its answer selected.
  defp field_map(assigns) do
    candidate = assigns.candidate
    fields = (is_map(assigns.choice) && Map.get(assigns.choice, :fields)) || nil
    automatic = candidate && field(candidate, :fields)

    assigns =
      assign(assigns,
        asked:
          if(
            candidate &&
              (is_nil(automatic) or (is_map(assigns.choice) and map_pending?(assigns.choice))),
            do: List.wrap(field(assigns.need, :fields)),
            else: []
          ),
        answers: fields || %{},
        names: List.wrap(candidate && field(candidate, :field_names)),
        pairs:
          for(
            {need_field, entry_field} <- Enum.sort(fields || automatic || %{}),
            need_field != entry_field,
            do: {need_field, entry_field}
          ),
        due?: is_map(assigns.choice) and map_pending?(assigns.choice)
      )

    ~H"""
    <div :if={@candidate} class="consent-sheet__map text-xs" data-test="grant-map">
      <p :for={{need_field, entry_field} <- @pairs} data-test="grant-map-pair">
        {need_field} comes from {entry_field}
      </p>
      <form
        :for={{need_field, index} <- Enum.with_index(@asked)}
        id={"#{@form}-#{index}"}
        phx-change="map_field"
        phx-submit="map_field"
        phx-target={@myself}
        data-test="grant-map-question"
        data-field={need_field}
      >
        <input type="hidden" name="slot" value={@token} />
        <input type="hidden" name="need_field" value={need_field} />
        <label>
          Which of {@candidate.name}'s fields does {@entry} read as {need_field}?
          <select name="entry_field" class="bg-transparent">
            <option :if={!Map.has_key?(@answers, need_field)} value="" selected disabled></option>
            <option
              :for={name <- @names}
              value={name}
              selected={Map.get(@answers, need_field) == name}
            >
              {name}
            </option>
          </select>
        </label>
      </form>
      <p :if={@due?} class="text-amber-400" data-test="grant-map-due">
        Choose a field for each name before granting.
      </p>
    </div>
    """
  end

  # The id of a map question's forms, one per rendered sheet and slot, as
  # an account's name form is (`account_form_id/2`).
  defp map_form_id(sheet, token),
    do: "consent-sheet-#{sheet}-map-#{Base.url_encode64(token, padding: false)}"

  defp slot_events({:need, _need, _name}),
    do: %{pick: "pick_entry", clear: "clear_entry", values: %{}}

  defp slot_events({:dep, from, dep}),
    do: %{
      pick: "pick_dep",
      clear: "clear_dep",
      values: %{"phx-value-from" => from, "phx-value-dep" => dep}
    }

  defp slot_refusal({:need, need, _name}), do: {:need, need}
  defp slot_refusal({:dep, _from, _dep} = slot), do: slot

  defp pick_values(candidate) do
    case candidate_pick(candidate) do
      {"own", id} -> %{"phx-value-entry_id" => id}
      {"share", id} -> %{"phx-value-share_id" => id}
      nil -> %{}
    end
  end

  # The entry a slot holds for this need, as a candidate's pick.
  defp chosen_pick(%{source: source, id: id} = choice, need, several)
       when source in ["own", "share"] do
    if not several or Map.get(choice, :need) in [nil, field(need, :need)],
      do: {source, id}
  end

  defp chosen_pick(_choice, _need, _several), do: nil

  defp chosen_lender(%{source: "label", id: label}), do: label
  defp chosen_lender(_choice), do: nil

  defp suggested_pick(need) do
    case suggested(need) do
      %{entry_id: id} -> {"own", id}
      %{share_id: id} -> {"share", id}
      nil -> nil
    end
  end

  defp compendium_path(route, entry) do
    PrismWeb.Focus.path(
      route,
      "/compendium?" <> URI.encode_query(%{"ref" => entry, "setup" => "true"})
    )
  end

  attr :row, :map, required: true
  attr :ask, :map, default: nil
  attr :not_held, :map, default: %{}
  attr :myself, :any, required: true
  attr :approving?, :boolean, required: true
  attr :refusal, :map, default: nil
  attr :slot_key, :any, default: nil
  attr :choices, :map, default: %{}
  attr :head, :map, default: nil
  attr :session_end, :any, default: nil
  attr :now, :any, required: true

  # One row, in the sheet's own words, every value it carries shown, with
  # the node it is for, and the home's refusal of a choice made on it.
  # A credential row is one binding in one sentence — who uses it, whose
  # entry, the account, where its value may go and whether the reagent
  # reads it — then how long it lives, which the person chooses here.
  defp row(%{row: %{"kind" => "credential"}} = assigns) do
    choice = assigns.slot_key && Map.get(assigns.choices, assigns.slot_key)

    assigns =
      assign(assigns,
        choice: choice,
        controls?: assigns.approving? and is_map(choice),
        token: assigns.slot_key && slot_token(assigns.slot_key),
        renewable?: once_used?(assigns.head)
      )

    ~H"""
    <div class="consent-sheet__row" data-row="credential" data-node={@row["node"]}>
      <p class="consent-sheet__sentence">{credential_sentence(@row["node"], @row["values"])}</p>
      <div>Lifetime: <.lifetime_label lifetime={@row["values"]["lifetime"]} /></div>
      <div :if={@row["values"]["suggested"] == true}>Suggested</div>
      <div :if={@row["values"]["choice_required"] == true}>Choose which entry to use</div>
      <div>Fields: {field_map_label(@row["values"]["fields"], "none")}</div>
      <div>Scopes: {list_label(@row["values"]["scopes"], "none")}</div>
      <div class="font-mono text-xs">Binding: {@row["values"]["binding_key"]}</div>

      <div
        :if={@controls?}
        class="consent-sheet__lifetime flex flex-wrap items-center gap-2"
        data-test="grant-lifetime"
      >
        <span class="text-xs text-gray-400">How long it lives:</span>
        <.lifetime_buttons
          choice={@choice}
          token={@token}
          session_end={@session_end}
          now={@now}
          myself={@myself}
        />
        <button
          :if={@renewable?}
          type="button"
          phx-click="renew"
          phx-target={@myself}
          phx-value-slot={@token}
          aria-pressed={to_string(@choice.renew)}
          data-test="grant-renew"
          class={choice_class(@choice.renew)}
        >
          Grant once again
        </button>
      </div>
      <.refusal :if={@slot_key} refusal={@refusal} at={{:lifetime, @slot_key}} />
    </div>
    """
  end

  defp row(%{row: %{"kind" => kind}} = assigns) when kind in ["egress", "storage"] do
    controls? = assigns.approving? and is_map(assigns.ask)

    narrowing =
      if controls? and kind == "egress",
        do: get_and_head(asked_methods(assigns.ask)),
        else: []

    assigns =
      assign(assigns,
        fields: Map.fetch!(@set_fields, kind),
        controls?: controls?,
        narrowing: narrowing
      )

    ~H"""
    <div class="consent-sheet__row" data-row={@row["kind"]} data-node={@row["node"]}>
      <.node_line row={@row} />
      <div :for={field <- @fields} class="consent-sheet__field" data-field={field}>
        <span class={if field == "private_ips", do: "font-semibold text-amber-300"}>
          {field_label(@row["kind"], field)}:
        </span>
        <span :if={choices(@row, @ask, field) == []}>none</span>
        <label :for={{value, on?} <- choices(@row, @ask, field)} class="consent-sheet__value">
          <input
            :if={@controls?}
            type="checkbox"
            phx-click="toggle_value"
            phx-target={@myself}
            phx-value-node={@row["node"]}
            phx-value-kind={@row["kind"]}
            phx-value-field={field}
            phx-value-choice={value}
            checked={on?}
          />
          <span class="font-mono">{value}</span>
          <.not_held :if={value in Map.get(@not_held, field, [])} />
        </label>
        <form
          :if={@controls? and field == "domains" and wildcard_host?(@ask)}
          phx-submit="add_host"
          phx-target={@myself}
          class="consent-sheet__add-host flex flex-wrap items-center gap-2"
          data-test="grant-add-host"
        >
          <input type="hidden" name="node" value={@row["node"]} />
          <input
            type="text"
            name="host"
            placeholder="a host under the wildcard"
            aria-label="A host it may talk to, under the wildcard"
            autocomplete="off"
            class="font-mono text-xs"
          />
          <button type="submit" class="consent-sheet__choice">Add host</button>
        </form>
        <span :if={@controls? and field == "paths"}>
          <button
            :for={folder <- folders(@ask)}
            type="button"
            phx-click="open_picker"
            phx-target={@myself}
            phx-value-node={@row["node"]}
            phx-value-path={folder}
            class="consent-sheet__choice"
          >
            Choose inside {folder}
          </button>
        </span>
      </div>
      <button
        :if={@narrowing != []}
        type="button"
        phx-click="get_head_only"
        phx-target={@myself}
        phx-value-node={@row["node"]}
        aria-pressed={to_string(Enum.sort(@row["values"]["methods"] || []) == Enum.sort(@narrowing))}
        data-test="grant-get-head-only"
        class={choice_class(Enum.sort(@row["values"]["methods"] || []) == Enum.sort(@narrowing))}
      >
        {methods_only_label(@narrowing)}
      </button>
      <.refusal refusal={@refusal} at={{@row["kind"], @row["node"]}} />
    </div>
    """
  end

  defp row(%{row: %{"kind" => "tools"}} = assigns) do
    assigns =
      assign(assigns,
        controls?: assigns.approving? and is_map(assigns.ask),
        every?: wildcard_row?(assigns.ask) or wildcard_row?(assigns.row)
      )

    ~H"""
    <div class="consent-sheet__row" data-row="tools" data-node={@row["node"]}>
      <.node_line row={@row} />
      <div :if={@every?}>
        <label class="consent-sheet__value">
          <input
            :if={@controls?}
            type="checkbox"
            phx-click="toggle_every_tool"
            phx-target={@myself}
            phx-value-node={@row["node"]}
            checked={wildcard_row?(@row)}
          />
          <span>{if wildcard_row?(@row), do: "Every tool of the catalog (*)", else: "No tools"}</span>
          <.not_held :if={Map.get(@not_held, "tools", []) == wildcard()} />
        </label>
      </div>
      <div :if={not @every?}>
        <span :if={choices(@row, @ask, "tools") == []}>No tools</span>
        <label :for={{tool, on?} <- choices(@row, @ask, "tools")} class="consent-sheet__value">
          <input
            :if={@controls?}
            type="checkbox"
            phx-click="toggle_tool"
            phx-target={@myself}
            phx-value-node={@row["node"]}
            phx-value-choice={tool}
            checked={on?}
          />
          <span class="font-mono">{if tool == "native_search", do: "Web search", else: tool}</span>
          <.not_held :if={tool in Map.get(@not_held, "tools", [])} />
        </label>
      </div>
      <.refusal refusal={@refusal} at={{"tools", @row["node"]}} />
    </div>
    """
  end

  defp row(%{row: %{"kind" => "tool_servers"}} = assigns) do
    assigns =
      assign(assigns,
        changes: server_changes(assigns.head, assigns.row["values"]),
        grants: server_grants(assigns.row["values"]["tool_patterns"] || [])
      )

    ~H"""
    <div class="consent-sheet__row" data-row="tool_servers" data-node={@row["node"]}>
      <.node_line row={@row} />
      <span class="font-medium">{@row["values"]["name"]}</span>
      <span class="font-mono text-xs text-gray-400">{@row["values"]["digest"]}</span>
      <div :for={line <- @grants} data-test="server-grants">{line}</div>
      <div :for={line <- record_lines(@row["values"]["record"])} data-test="server-record">
        {line}
      </div>
      <ul :if={@changes != []} class="consent-sheet__changes" data-test="server-changes">
        <li :for={sentence <- @changes}>{sentence}</li>
      </ul>
    </div>
    """
  end

  defp row(%{row: %{"kind" => "limits"}} = assigns) do
    assigns = assign(assigns, controls?: assigns.approving? and is_map(assigns.ask))

    ~H"""
    <div class="consent-sheet__row" data-row="limits" data-node={@row["node"]}>
      <.node_line row={@row} />
      <ul>
        <li :for={{field, value} <- limit_lines(@row["values"])} data-limit={field}>
          {limit_label(field)}: <span class="font-mono">{value}</span>
        </li>
      </ul>
      <form
        :if={@controls?}
        phx-submit="set_limits"
        phx-target={@myself}
        class="consent-sheet__limits"
      >
        <input type="hidden" name="node" value={@row["node"]} />
        <label :for={field <- lowerable(@ask)} class="block text-xs">
          {limit_label(field)} (at most {limit_value(field, @ask["values"])})
          <input
            type="text"
            name={"limits[#{field}]"}
            value={limit_value(field, @row["values"])}
            class="w-28 bg-transparent font-mono"
          />
        </label>
        <button type="submit" class="consent-sheet__choice">Lower the limits</button>
      </form>
      <.refusal refusal={@refusal} at={{"limits", @row["node"]}} />
    </div>
    """
  end

  defp row(%{row: %{"kind" => "frame"}} = assigns) do
    ~H"""
    <div class="consent-sheet__row" data-row="frame" data-node={@row["node"]}>
      <.node_line row={@row} />
      <div>May use: {list_label(@row["values"]["capabilities"], "no extra capability")}</div>
      <div :if={@row["values"]["connect"]} data-field="connect">
        Its page talks to: <span class="font-mono">{Enum.join(@row["values"]["connect"], ", ")}</span>
      </div>
      <div>{placement_label(@row["values"]["placement"])}</div>
      <div>
        {if @row["values"]["background"],
          do: "Keeps running in the background when hidden",
          else: "Stops when hidden"}
      </div>
    </div>
    """
  end

  defp row(%{row: %{"kind" => "streams"}} = assigns) do
    assigns = assign(assigns, :reads, stream_reads(assigns.row["values"]["name"]))

    ~H"""
    <div class="consent-sheet__row" data-row="streams" data-node={@row["node"]}>
      <.node_line row={@row} />
      <span class="font-mono">{@row["values"]["name"]}</span>
      {subject_label(@row["values"]["subject"])}
      <div :if={@reads} data-test="stream-reads">{@reads}</div>
    </div>
    """
  end

  defp row(%{row: %{"kind" => "system_actions"}} = assigns) do
    ~H"""
    <div class="consent-sheet__row" data-row="system_actions" data-node={@row["node"]}>
      <.node_line row={@row} />
      <span class="font-mono">{Enum.join(@row["values"]["actions"], ", ")}</span>
    </div>
    """
  end

  # A desktop's controls, each its label, the operation the shell runs on
  # the person's tap, where its one choice is picked from, and, for one
  # that declares arguments of its own, that they are not shown.
  defp row(%{row: %{"kind" => "controls"}} = assigns) do
    ~H"""
    <div class="consent-sheet__row" data-row="controls" data-node={@row["node"]}>
      <.node_line row={@row} />
      <div :for={control <- @row["values"]["controls"]} data-control={control["label"]}>
        “{control["label"]}” runs <span class="font-mono">{control["operation"]}</span>
        <span :if={control["pick"]}>
          choosing from <span class="font-mono">{control["pick"]["stream"]}</span>
          <span :if={control["pick"]["subject"]}>for {control["pick"]["subject"]}</span>
          at <span class="font-mono">{control["pick"]["field"]}</span>
        </span>
        <span :if={control["fixed_args"]} data-test="control-fixed-args">
          That control runs with arguments this sheet does not show.
        </span>
      </div>
      <p class="consent-sheet__warning" role="note" data-test="controls-words">
        The words on its buttons are the canvas's own. A tap on one runs one of
        the operations listed, some of them only once you approve.
      </p>
    </div>
    """
  end

  # The acts on a card a canvas sends, one sentence an act, in the
  # sheet's own words and the same for every canvas.
  defp row(%{row: %{"kind" => "card_acts"}} = assigns) do
    ~H"""
    <div class="consent-sheet__row" data-row="card_acts" data-node={@row["node"]}>
      <.node_line row={@row} />
      <div :for={act <- @row["values"]["acts"]} data-act={act}>{act_sentence(act)}</div>
      <p class="consent-sheet__warning" role="note" data-test="card-acts-unseen">
        While it is on screen it can do so without a tap of yours. What it sends
        is the canvas's own and is not shown to you first, and Aqua is sent a
        message from the canvas and answers it as it answers you.
      </p>
    </div>
    """
  end

  attr :refusal, :map, default: nil
  attr :at, :any, required: true

  # The home's refusal of a choice, beside the control that made it.
  defp refusal(assigns) do
    ~H"""
    <p
      :if={match?(%{at: at} when at == @at, @refusal)}
      class="consent-sheet__refusal text-red-300"
      role="alert"
      data-test="grant-refusal"
    >
      {@refusal.message}
    </p>
    """
  end

  # The mark on a value the ask names and the grant this one replaces does
  # not hold: opened unticked, so granting without ticking it leaves it out.
  defp not_held(assigns) do
    ~H"""
    <span class="text-[11px] text-amber-300" data-test="grant-not-held">not in your grant</span>
    """
  end

  attr :row, :map, required: true

  defp node_line(assigns) do
    ~H"""
    <span class="text-xs text-gray-400">
      {@row["node"]}{if @row["narrowed"], do: " · narrowed by you"}
    </span>
    """
  end

  # The slot a previewed credential row binds: the default of the app's own
  # calls, or of the dependency's edge it rides. A named account's row is
  # chosen on its own row among the needs, so its preview row offers no
  # second control.
  defp row_slot(%{"kind" => "credential", "values" => %{"connection" => name}}, _choices)
       when is_binary(name),
       do: nil

  defp row_slot(%{"kind" => "credential", "node" => node, "values" => values}, choices) do
    case values["edge"] do
      "@ingress" ->
        Enum.find_value(choices, fn
          {{:need, _need, nil} = slot, _choice} -> slot
          _other -> nil
        end)

      edge when is_binary(edge) ->
        [dep | _need] = String.split(edge, "|", parts: 2)
        slot = {:dep, node, dep}
        if Map.has_key?(choices, slot), do: slot

      _none ->
        nil
    end
  end

  defp row_slot(_row, _choices), do: nil

  # What the profile's head holds at a previewed row's binding key.
  defp head_binding(plan, %{"kind" => "credential", "values" => %{"binding_key" => key}}) do
    plan
    |> field(:head_bindings)
    |> List.wrap()
    |> Enum.find(&(field(&1, :binding_key) == key))
  end

  # A tool server the head grants, by its name: what a re-grant's row
  # compares the server asked for with (`server_changes/2`).
  defp head_binding(plan, %{"kind" => "tool_servers", "values" => %{"name" => name}}) do
    plan
    |> field(:head_tool_servers)
    |> List.wrap()
    |> Enum.find(&(field(&1, :name) == name))
  end

  defp head_binding(_plan, _row), do: nil

  # What a grant records of a tool server, a line each: its address, each
  # header or environment variable with the vault entry it names, a
  # literal by its name alone, and a program's settings. The record holds
  # no literal's value.
  defp record_lines(%{"address" => address} = record) do
    ["Address: #{address}"] ++
      for(
        {word, value} <- record_values(record),
        do: "#{word} #{value["name"]}: #{entry_words(value)}"
      ) ++
      setting_lines(record)
  end

  defp record_lines(_none), do: []

  defp entry_words(%{"literal" => true}), do: "a literal, its value not shown"

  defp entry_words(%{"entry" => entry, "scheme" => scheme}),
    do: "vault entry #{entry} (#{scheme})"

  defp entry_words(%{"entry" => entry}), do: "vault entry #{entry}"

  # A program's settings, each as the person reads it; an http server has
  # none.
  defp setting_lines(%{"folder" => _folder} = record) do
    ["Folder: #{folder_words(record["folder"])}", "Hosts: #{hosts_words(record["hosts"])}"] ++
      ["Folder bound: #{bound_words(record["home_max_bytes"])}"]
  end

  defp setting_lines(_http), do: []

  defp record_values(record) do
    for {key, word} <- [{"headers", "Header"}, {"env", "Variable"}],
        value <- List.wrap(record[key]),
        do: {word, value}
  end

  # What moved in a tool server the head grants, as the person reads it:
  # the record the head holds against the one asked for. The record holds
  # everything the digest covers but a literal's value, the row's id and
  # whether it is enabled, so when the records differ each difference is
  # named for what it is; when they are the same under a moved digest,
  # only that a value the card does not show changed, which is all that
  # can be told without the values. Nothing for a first grant or an
  # unmoved digest.
  defp server_changes(%{} = head, %{"digest" => digest, "record" => %{} = asked}) do
    held = field(head, :record)

    cond do
      field(head, :digest) == digest or not is_map(held) ->
        []

      held == asked ->
        ["A value it does not show changed."]

      true ->
        kind_change(held, asked) ++
          address_change(held["address"], asked["address"]) ++
          value_changes(held, asked) ++ setting_changes(held, asked)
    end
  end

  defp server_changes(_head, _values), do: []

  defp kind_change(%{"env" => _}, %{"headers" => _}),
    do: ["It is now a server reached at its address, where it was a program."]

  defp kind_change(%{"headers" => _}, %{"env" => _}),
    do: ["It is now a program, where it was a server reached at its address."]

  defp kind_change(_held, _asked), do: []

  defp address_change(same, same), do: []
  defp address_change(held, asked), do: ["Its address changed from #{held} to #{asked}."]

  # A program's settings, compared only between two programs: a server
  # that became a program, or the other way, says so (`kind_change/2`).
  defp setting_changes(%{"folder" => _} = held, %{"folder" => _} = asked) do
    for {key, what, words} <- [
          {"folder", "folder", &folder_words/1},
          {"hosts", "hosts", &hosts_words/1},
          {"home_max_bytes", "folder bound", &bound_words/1}
        ],
        held[key] != asked[key],
        do: "Its #{what} changed from #{words.(held[key])} to #{words.(asked[key])}."
  end

  defp setting_changes(_held, _asked), do: []

  defp folder_words("kept"), do: "a folder kept between runs"
  defp folder_words("scratch"), do: "a scratch folder"

  defp hosts_words(nil), do: "every public host"
  defp hosts_words([]), do: "no host"
  defp hosts_words(hosts), do: Enum.join(hosts, ", ")

  # A bound in whole MiB, or its exact bytes, so two bounds never read
  # alike; absent, the service's own.
  defp bound_words(nil), do: "the default"
  defp bound_words(bytes) when rem(bytes, @mib) == 0, do: "#{div(bytes, @mib)} MiB"
  defp bound_words(bytes), do: "#{bytes} bytes"

  defp value_changes(held, asked) do
    was = Map.new(record_values(held), fn {word, value} -> {{word, value["name"]}, value} end)
    now = Map.new(record_values(asked), fn {word, value} -> {{word, value["name"]}, value} end)

    for key <- Enum.sort(Enum.uniq(Map.keys(was) ++ Map.keys(now))),
        sentence <- value_change(key, Map.get(was, key), Map.get(now, key)),
        do: sentence
  end

  defp value_change(_key, same, same), do: []

  defp value_change({word, name}, nil, now),
    do: ["New #{String.downcase(word)} #{name}, #{naming(now)}."]

  defp value_change({word, name}, _was, nil), do: ["#{word} #{name} is removed."]

  defp value_change({word, name}, %{"entry" => entry}, %{"entry" => entry}),
    do: ["#{word} #{name} names vault entry #{entry} another way."]

  defp value_change({word, name}, was, now),
    do: ["#{word} #{name} now #{naming_now(now)}, instead of #{naming(was)}."]

  defp naming(%{"literal" => true}), do: "a literal"
  defp naming(%{"entry" => entry}), do: "naming vault entry #{entry}"

  defp naming_now(%{"literal" => true}), do: "is a literal"
  defp naming_now(%{"entry" => entry}), do: "names vault entry #{entry}"

  # A head binding that lived once and was used: what "Grant once again"
  # renews.
  defp once_used?(%{} = head) do
    field(head, :consumed) == true and field(field(head, :lifetime), :kind) == "once"
  end

  defp once_used?(_head), do: false

  # The rows to draw, by kind in the preview's order: the preview's when
  # one is read, else the plan's ask; none for a plan that is unresolved.
  defp shown_rows(%{unresolved: %{}}, _preview), do: []

  defp shown_rows(plan, preview) do
    rows =
      case preview do
        %{rows: rows} when is_list(rows) -> rows
        _none -> plan_rows(plan)
      end

    kinds = Enum.map(Prima.ConsentPreview.kinds(), &Atom.to_string/1)

    rows
    |> Enum.group_by(& &1["kind"])
    |> Enum.sort_by(fn {kind, _rows} ->
      Enum.find_index(kinds, &(&1 == kind)) || length(kinds)
    end)
  end

  defp approving?(%{rows: rows}) when is_list(rows), do: true
  defp approving?(_preview), do: false

  # The bindings of the profile's head the previewed grant removes.
  defp removed(preview), do: List.wrap(field(preview, :removed))

  # The head's tool servers the athanor can no longer grant, which a
  # re-grant renews without (`profile.plan`'s `head_tool_servers_gone`).
  defp gone_servers(plan), do: List.wrap(field(plan, :head_tool_servers_gone))

  # One removed binding in one line: the need it was bound for (on a
  # dependency's edge, of which dependency and from which node), its
  # account or the default, and its entry by name, else by its id or the
  # label of the profile that lent it.
  defp removal_line(item, word) do
    "Removes #{removed_need(item, word)} #{removed_slot(item)}: #{removed_entry(item)}"
  end

  defp removed_need(%{"edge" => "@ingress", "need" => need}, word),
    do: need || "a binding of this #{word}'s calls"

  defp removed_need(%{"edge" => edge, "node" => node, "need" => need}, _word) do
    [dep | _need] = String.split(edge, "|", parts: 2)
    "#{need || "a binding"} of #{dep} from #{node}"
  end

  defp removed_slot(%{"connection" => name}) when is_binary(name), do: "account '#{name}'"
  defp removed_slot(_item), do: "default"

  defp removed_entry(%{"name" => name}) when is_binary(name), do: name
  defp removed_entry(%{"entry_id" => id}), do: id
  defp removed_entry(%{"share_id" => id}), do: id
  defp removed_entry(%{"via" => label}), do: "the key its '#{label}' profile lent"

  # Per field of a node's row, what the ask names and the grant a re-grant
  # opens over does not hold: the plan's `head_narrowing` names, field by
  # field, what that grant holds within the ask, so the rest of the ask is
  # what it does not hold, the boxes the sheet opens unticked. A field it
  # does not name the grant holds whole, and a first grant names none. A
  # wildcard tools ask is one box, every tool or none: marked when the
  # grant holds less than every tool.
  defp not_held(plan, "tools", node) do
    if asked_tools(plan, node) == wildcard(),
      do: every_tool_held_out(plan, node),
      else: held_out(plan, "tools", node)
  end

  defp not_held(plan, kind, node) when kind in ["egress", "storage"],
    do: held_out(plan, kind, node)

  defp not_held(_plan, _kind, _node), do: %{}

  defp every_tool_held_out(plan, node) do
    case held_within_ask(field(plan, :head_narrowing), node, "tools", "tools") do
      held when is_list(held) -> %{"tools" => wildcard()}
      nil -> %{}
    end
  end

  defp held_out(plan, kind, node) do
    narrowing = field(plan, :head_narrowing)

    for name <- row_fields(kind),
        held = held_within_ask(narrowing, node, kind, name),
        is_list(held),
        into: %{},
        do: {name, asked_values(plan, node, kind, name) -- held}
  end

  defp row_fields("tools"), do: ["tools"]
  defp row_fields(kind), do: Map.fetch!(@set_fields, kind)

  defp held_within_ask(%{} = narrowing, node, "tools", "tools"),
    do: narrowing |> Map.get(node, %{}) |> Map.get("tools")

  defp held_within_ask(%{} = narrowing, node, kind, field),
    do: narrowing |> Map.get(node, %{}) |> Map.get(kind, %{}) |> Map.get(field)

  defp held_within_ask(_none, _node, _kind, _field), do: nil

  # What the sheet would grant as it stands leaves out of the ask and the
  # grant it replaces does not hold: each value marked not in the grant
  # whose box is still unticked (a wildcard box ticked grants every tool).
  defp left_out(plan, shown) do
    for {kind, rows} <- shown,
        row <- rows,
        {field, values} <- not_held(plan, kind, row["node"]),
        value <- values,
        value not in (row["values"][field] || []),
        do: value
  end

  defp left_out_line([_one]),
    do: "One box marked not in your grant is still unticked: Grant as it stands leaves it out."

  defp left_out_line(values),
    do:
      "#{length(values)} boxes marked not in your grant are still unticked: Grant as it " <>
        "stands leaves them out."

  # Each value the ask names, and each the grant holds, with whether the
  # grant holds it.
  defp choices(row, ask, field) do
    granted = row["values"][field] || []
    asked = (ask && ask["values"][field]) || []
    Enum.map(Enum.uniq(asked ++ granted), &{&1, &1 in granted})
  end

  defp asked_methods(%{"values" => %{"methods" => methods}}) when is_list(methods), do: methods
  defp asked_methods(_ask), do: []

  # Whether the ask names a wildcard host, under which the person may name
  # hosts of their own.
  defp wildcard_host?(ask),
    do: Enum.any?((ask && ask["values"]["domains"]) || [], &String.contains?(&1, "*"))

  defp folders(ask), do: Enum.filter(ask["values"]["paths"] || [], &String.ends_with?(&1, "/"))

  defp wildcard_row?(%{"values" => %{"tools" => tools}}), do: tools == wildcard()
  defp wildcard_row?(_row), do: false

  defp unresolved(%{unresolved: %{} = unresolved}), do: unresolved
  defp unresolved(_plan), do: nil

  defp unresolved_sentence(%{reason: "unresolvable_dependency", missing: ref})
       when is_binary(ref),
       do:
         "#{ref} is missing: it is not installed, or its dependencies cannot be read. " <>
           "Install it, then try again."

  defp unresolved_sentence(%{reason: "missing_release_digest", missing: ref}) when is_binary(ref),
    do: "#{ref} has no release digest. Publish it again, then try again."

  # A dependency whose stored manifest does not decode: damage, never an
  # entry to install, and nothing can be granted over it.
  defp unresolved_sentence(%{reason: "corrupt_manifest", missing: ref}) when is_binary(ref),
    do: "The dependency #{ref} is stored damaged and cannot be granted."

  defp unresolved_sentence(%{reason: reason}),
    do: "Its dependencies cannot be resolved (#{reason}). Try again once they are installed."

  defp kind_heading("credential"), do: "Vault entries it receives"
  defp kind_heading("egress"), do: "Network"
  defp kind_heading("storage"), do: "Files"
  defp kind_heading("tools"), do: "Tools"
  defp kind_heading("tool_servers"), do: "Tool servers"
  defp kind_heading("limits"), do: "Limits"
  defp kind_heading("frame"), do: "Its frame"
  defp kind_heading("streams"), do: "Streams it listens to"
  defp kind_heading("system_actions"), do: "System actions it may call"
  defp kind_heading("controls"), do: "Controls you can tap"
  defp kind_heading("card_acts"), do: "What it can do to a card"
  defp kind_heading(kind), do: kind

  # One binding in one sentence: the app or the dependency that uses it,
  # the entry and whose it is, the account, where its value may go and
  # whether the reagent reads it.
  defp credential_sentence(node, values) do
    name = values["name"]
    source = source_words(values["source"], node)

    used =
      case values["edge"] do
        "@ingress" ->
          "#{node} uses #{name}, #{source}, for its own calls"

        edge when is_binary(edge) ->
          {dep, need} =
            case String.split(edge, "|", parts: 2) do
              [dep, need] -> {dep, need}
              [dep] -> {dep, nil}
            end

          head =
            case values["label"] do
              label when is_binary(label) ->
                "#{dep} will use #{name}, #{source}, through its '#{label}' profile"

              _none ->
                "#{dep} uses #{name}, #{source}"
            end

          head <> ", from #{node}" <> if(need, do: " for its #{need} need", else: "")

        _none ->
          "#{node} uses #{name}, #{source}"
      end

    used =
      case values["connection"] do
        connection when is_binary(connection) -> used <> ", as the account '#{connection}'"
        _none -> used
      end

    account =
      case values["provider"] do
        provider when is_binary(provider) -> "an account at #{provider}, "
        _none -> ""
      end

    "#{used}: #{account}#{where_words(values["destination"])}. " <> disclosure_label(values)
  end

  # Whose credential a binding is: the athanor's own entry, a key another
  # person shares (its name already says whose, "Shared by" its owner), or
  # the public configuration its publisher ships.
  defp source_words("own", _node), do: "an entry of this athanor"
  defp source_words("share", _node), do: "a key shared with you"

  defp source_words("provided", node),
    do: "provided by #{publisher(node)} as public configuration"

  defp source_words(source, _node), do: to_string(source)

  # The namespace that publishes an entry.
  defp publisher(node) do
    case Prima.EntryRef.parse(node || "") do
      {:ok, %{namespace: namespace}} when is_binary(namespace) -> namespace
      _unreadable -> "its publisher"
    end
  end

  defp need_words(need) do
    if declared?(need) do
      "#{field(need, :kind)} for #{need_for(need)}" <>
        if(field(need, :required) == true, do: ", required", else: ", optional") <>
        if(reads_itself?(need), do: "; the reagent reads the value itself", else: "")
    else
      "Any entry it reads itself, optional"
    end
  end

  # Where a need nothing meets yet is met from, and what to do there: its
  # entry is added to the vault.
  defp empty_offer(need), do: {"/vault", "Add a vault entry", "for #{need_for(need)} first."}

  # What a need is for: the hosts it calls, as it declares them.
  defp need_for(need), do: need |> field(:hosts) |> List.wrap() |> Enum.join(", ")

  # Whose an entry is and where it may go; one that meets the need only
  # through a `*.` host says how wide each such host is.
  defp candidate_words(candidate) do
    whose = source_words(field(candidate, :source), nil)

    case field(candidate, :destination) do
      %{} = destination ->
        "#{whose}, #{where_words(destination)}" <>
          breadth_words(field(candidate, :fit), destination)

      _none ->
        whose
    end
  end

  defp breadth_words("wildcard", destination) do
    for "*." <> base <- List.wrap(destination["hosts"]), into: "" do
      " (any name under #{base})"
    end
  end

  defp breadth_words(_fit, _destination), do: ""

  defp lender_words(dep, lender) do
    scopes = List.wrap(field(lender, :scopes))
    fields = field(lender, :fields)

    lends =
      cond do
        scopes != [] -> "scopes #{Enum.join(scopes, ", ")}"
        is_map(fields) and fields != %{} -> field_map_label(fields, "")
        true -> "its key"
      end

    "#{dep} uses it through its '#{field(lender, :label)}' profile, which lends #{lends}"
  end

  # Where a credential goes: only to its destination.
  defp where_words(destination), do: "sent only to #{destination_label(destination)}"

  # Where a credential may go: its scheme and hosts, its port, and the
  # methods and path prefixes it is limited to, when it is.
  defp destination_label(%{} = destination) do
    [
      "#{destination["scheme"]}://#{list_label(destination["hosts"], "no host")}",
      if(destination["port"], do: " port #{destination["port"]}"),
      if(destination["methods"], do: ", methods #{list_label(destination["methods"], "")}"),
      if(destination["paths"], do: ", paths #{list_label(destination["paths"], "")}")
    ]
    |> Enum.join()
  end

  defp destination_label(_destination), do: ""

  # A value not disclosed to the reagent is one CYFR attaches to the
  # requests bound for the entry's destination, and the reagent never
  # holds it. Only a reagent's run reads a vault entry's value.
  defp disclosure_label(%{"disclosed" => true}), do: "The reagent reads the value itself."

  defp disclosure_label(_not_disclosed),
    do: "CYFR attaches the value and the reagent never holds it."

  defp lifetime_label(%{lifetime: %{"kind" => "until", "until" => until}} = assigns) do
    assigns = assign(assigns, :until, until)
    ~H"until <.local_time at={@until} />"
  end

  defp lifetime_label(%{lifetime: %{"kind" => "standing"}} = assigns), do: ~H"until revoked"
  defp lifetime_label(%{lifetime: %{"kind" => "once"}} = assigns), do: ~H"one run"
  defp lifetime_label(assigns), do: ~H""

  # What a stream reads, as its declaration says it; nothing for a stream
  # the catalogue does not hold or that says nothing, which no canvas reads.
  defp stream_reads(name) when is_binary(name) do
    case Sanctum.Catalog.lookup_stream(name) do
      {:ok, {_provider, %Prima.Provider.Stream{reads: reads}}} -> reads
      :miss -> nil
    end
  end

  defp act_sentence("answer.words"),
    do: "Answers a card's question with its choices and with words it sends as your answer"

  defp act_sentence("dismiss"),
    do: "Dismisses a card: it leaves the canvas with the cards inside it"

  defp act_sentence("change.words"), do: "Changes a card's title, its text or both"
  defp act_sentence("change.params"), do: "Changes what a card holds for this canvas"

  defp subject_label("*"), do: "— any subject"
  defp subject_label(subject) when is_binary(subject), do: "— for #{subject}"
  defp subject_label(_none), do: "— its own"

  # No limits row is drawn for a canvas's node: nothing runs under a
  # canvas's grant, so its limits bound nothing. Another node's stand.
  defp drawn_kinds(shown) do
    canvas_nodes = MapSet.new(canvases(shown), & &1.node)

    shown
    |> Enum.map(fn
      {"limits", rows} -> {"limits", Enum.reject(rows, &MapSet.member?(canvas_nodes, &1["node"]))}
      group -> group
    end)
    |> Enum.reject(fn {_kind, rows} -> rows == [] end)
  end

  # Each canvas among the rows, by the node its frame row names, and
  # whether it reads a feed's results, which a tap on it can act on.
  defp canvases(shown) do
    rows = Enum.flat_map(shown, fn {_kind, rows} -> rows end)
    feeds = Prima.Manifest.Tincture.feed_results()

    for %{"kind" => "frame", "node" => node, "values" => %{"placement" => "canvas"}} <- rows do
      %{
        node: node,
        feeds?:
          Enum.any?(
            rows,
            &match?(%{"kind" => "streams", "node" => ^node, "values" => %{"name" => ^feeds}}, &1)
          )
      }
    end
  end

  # A canvas is read by what it reads: its streams are the rows below.
  defp placement_label("canvas"), do: "Can be a canvas, which reads the streams listed here"
  defp placement_label(placement) when is_binary(placement), do: "Placed: #{placement}"
  defp placement_label(_none), do: "Placed: where the shell places it"

  defp field_label("egress", "domains"), do: "Talks to"
  defp field_label("egress", "methods"), do: "Methods"
  defp field_label("egress", "schemes"), do: "Schemes"
  defp field_label("egress", "private_ips"), do: "Private networks"
  defp field_label("storage", "paths"), do: "Paths"
  defp field_label("storage", "actions"), do: "Actions"

  defp limit_lines(values) do
    for field <- Enum.map(Prima.Limits.fields(), &Atom.to_string/1),
        Map.has_key?(values, field),
        do: {field, limit_value(field, values)}
  end

  defp limit_value("rate_limit", %{"rate_limit" => %{"requests" => r, "window" => w}}),
    do: "#{r} per #{w}"

  defp limit_value("rate_requests", values), do: get_in(values, ["rate_limit", "requests"])

  defp limit_value("max_memory_bytes", %{"max_memory_bytes" => bytes}) when is_integer(bytes),
    do: mib(bytes)

  defp limit_value(field, values), do: values[field] || "none"

  # What changed since the head, by node: the app's own first, unheaded,
  # then each dependency under its ref, a new one as a new dependency and
  # one the release dropped as no longer used.
  defp delta_groups(plan, app) do
    {own, others} =
      (plan[:shape_diff] || [])
      |> Enum.group_by(&(&1[:node] || app))
      |> Map.split([app])

    own_group =
      for {node, entries} <- own, do: %{node: node, heading: nil, entries: entries}

    other_groups =
      for {node, entries} <- Enum.sort(others),
          do: %{node: node, heading: delta_heading(node, entries), entries: entries}

    own_group ++ other_groups
  end

  defp delta_heading(node, entries) do
    cond do
      Enum.any?(entries, & &1[:new]) -> "New dependency #{node}"
      Enum.any?(entries, & &1[:dropped]) -> "No longer used: #{node}"
      true -> node
    end
  end

  defp capability_label("tools"), do: "Tools:"
  defp capability_label("egress." <> field), do: "Network #{field}:"
  defp capability_label("storage." <> field), do: "Files #{field}:"
  defp capability_label("native_search"), do: "Web search:"
  defp capability_label("tincture.connect"), do: "Its page talks to:"
  defp capability_label(capability), do: "#{capability}:"

  # A change's values as the person reads them: an agent's provider search
  # is the one value of its row, named by what it is.
  defp delta_values("native_search", _values), do: "its provider's own web search"
  defp delta_values(_capability, values), do: Enum.join(values, ", ")

  # Each field the reagent reads and the entry field that answers it.
  defp field_map_label(fields, _none) when is_map(fields) and map_size(fields) > 0 do
    fields
    |> Enum.sort()
    |> Enum.map_join(", ", fn {need_field, entry_field} -> "#{need_field} from #{entry_field}" end)
  end

  defp field_map_label(_fields, none), do: none

  # What a server's grant gives, a line each: its tools by pattern, then
  # its resources and its prompts, which only naming them grants
  # (`Prima.ToolPattern.reserved?/1`), so a `*` covers neither.
  defp server_grants(patterns) do
    tools = Enum.reject(patterns, &Prima.ToolPattern.reserved?/1)
    star = if "*" in tools, do: " (neither its resources nor its prompts)", else: ""

    ["Its tools matching: " <> list_label(tools, "none") <> star] ++
      for {name, line} <- [{"@resources", "Its resources"}, {"@prompts", "Its prompts"}],
          name in patterns,
          do: line
  end

  defp list_label([], none), do: none
  defp list_label(values, _none) when is_list(values), do: Enum.join(values, ", ")
  defp list_label(_values, none), do: none

  defp title(nil, _word), do: "Loading…"
  defp title(%{expected_consent_revision: 0}, word), do: "Grant this #{word}"
  defp title(%{expected_consent_revision: _granted}, word), do: "Review this #{word}'s grant"
  defp title(_plan, word), do: "Grant this #{word}"

  @doc """
  What a person calls the grant's root, `ref`: its kind's own word,
  `reagent` for `r:`, `tincture` for `t:` and `agent` for a grant source
  `agent:`, or `entry` for a reference that does not read.
  """
  @spec word(String.t() | nil) :: String.t()
  def word(ref) do
    case Prima.EntryRef.parse(ref || "") do
      {:ok, %{kind: "r"}} -> "reagent"
      {:ok, %{kind: "t"}} -> "tincture"
      {:ok, %{kind: "agent"}} -> "agent"
      _unreadable -> "entry"
    end
  end

  defp choice_class(true), do: "consent-sheet__choice consent-sheet__choice--selected"
  defp choice_class(_unselected), do: "consent-sheet__choice"

  # An entries/ write grant is code-mutation power on the local
  # namespace (pulled publishers are refused at the storage boundary) —
  # said in the sheet, so the operator grants it knowingly.
  defp entry_writes?(shown) do
    for {"storage", rows} <- shown, row <- rows, reduce: false do
      acc ->
        paths = row["values"]["paths"] || []
        actions = row["values"]["actions"] || []

        acc or
          (Enum.any?(actions, &(&1 in ["write", "append", "delete"])) and
             Enum.any?(paths, &(&1 == "*" or String.starts_with?(&1, "entries"))))
    end
  end

  defp warnings(plan), do: plan[:warnings] || []

  # Whether the warnings send the person to the vault first: not when
  # every required need the sheet shows that nothing meets, the app's own
  # and each dependency's, takes a key pasted on this sheet
  # (`connectable?/1`), whose button is the way to meet it.
  defp vault_first?(plan) do
    shown =
      List.wrap(plan[:needs]) ++
        Enum.flat_map(List.wrap(plan[:dependency_needs]), &List.wrap(field(&1, :needs)))

    unmet =
      for need <- shown,
          field(need, :required) == true,
          field(need, :source) != "provided",
          candidates_of(need) == [],
          do: need

    unmet == [] or not Enum.all?(unmet, &connectable?/1)
  end

  # The actions the plan's reagents declare they ask about, in the plan's
  # order: the app's own first, then each dependency's under its name.
  defp asks(nil), do: []
  defp asks(plan), do: plan[:asks] || []

  defp ask_groups(plan, app, word) do
    plan
    |> asks()
    |> Enum.chunk_by(& &1.node)
    |> Enum.map(fn [%{node: node} | _] = asks ->
      %{node: node, heading: if(node != app, do: "#{node}, which this #{word} uses"), asks: asks}
    end)
  end
end
