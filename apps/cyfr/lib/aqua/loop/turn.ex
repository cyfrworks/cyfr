# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Loop.Turn do
  @moduledoc """
  What a loop runs, rebuilt from rows: the turn and its thread, the
  agent as the turn pinned it — the revision bytes, resolved as the agent
  runs (a crew member offered the soul's tools, the soul seated on the
  crew member its options pin of its thread, else the one its bytes name,
  `Aqua.Files.Agent.resolve/4`), whose
  capability digest must equal the
  one the turn started under — the roster, the member's options and the
  set it is offered (`Aqua.Offered`), the same on every job, the resolved
  brain reagent with its capabilities
  and the request size its manifest caps it at (`request_cap`), the brain
  options — the agent file's own, over which a crew request's
  (`options["brain_options"]`) set theirs — the system prompt (the
  soul's prompt or a crew member's opening, then CYFR's part, the
  briefing its pinned harness says its work needs, `Aqua.Prompt.briefing/6`;
  the soul's brain is its member's), the tool
  surface (with the accounts its launches may name,
  read once here for every request the spec makes,
  `Aqua.Hands.launch_accounts/1`), the revision of each outside server
  it read, which its calls of that server stand on (`servers`), and the
  shared thread its question was asked beside, as one sentence
  apart from any message (`beside`, `Aqua.Tape.asked_beside/1`).
  A turn has no time limit of its own: each answer of its brain is held
  to the timeout its manifest asks for, each call to its own.

  Every model round of a spec runs on the model it resolved, compaction
  included: nothing chooses another model for a step.
  """

  require Logger

  alias Aqua.Loop.Request
  alias Aqua.Tape
  alias Sanctum.Context

  # A person's rooms, which hold a crew's waiting requests.
  @rooms Tape.room_kinds()
  @probe_timeout_ms 60_000
  @soul_name Prima.AgentRef.soul_name()
  # A brain's `declined` kinds that say its key is not there to use.
  @key_refusals ~w(secret-denied)

  @type t :: %__MODULE__{}

  defstruct [
    :ctx,
    :guest,
    :turn,
    :thread,
    :agent,
    :roster,
    # What the turn may call (`Aqua.Offered`), decided call by call
    # (`Aqua.Loop.Policy`).
    :offered,
    # The digest of each outside server's revision the turn read, by name
    # (`read_servers/2`): a call of that server stands on it, and the
    # server's owner refuses it once the server moved
    # (`Sanctum.Gate.call_in_turn/4`). A server that did not answer, or
    # answered with no revision, is absent and reaches nothing.
    :servers,
    # The release a reagent brain runs on (`Aqua.Models.release/2`), or
    # nil for a program brain. Only a turn whose row pins it asks it
    # (`asks_model?/1`).
    :brain_ref,
    # The program row a program brain runs on, `%{row, epoch, name,
    # driver}`, the driver its command names
    # (`Arca.ProgramStorage.driver/1`), or nil for a reagent brain.
    :program,
    :model,
    :capabilities,
    :request_cap,
    :system,
    # What of the prompt moves by itself (`Aqua.Prompt`): a program is
    # handed it with its first post, and its instructions alone as
    # `system`; an API request's `system` holds both.
    :facts,
    # The person's zone as those facts name it, or nil where they name none.
    :zone,
    :tools,
    :options,
    :brain_options,
    # "This question was asked beside …", or nil for a question asked
    # outside any chat: a fact of the turn's send, handed beside its
    # opening post (`Aqua.Loop.Request.beside_block/1`).
    :beside,
    :attachments,
    # The row that opened the turn (`opening/2`).
    :opening,
    soul?: true
  ]

  @doc """
  Build the spec for `turn` as `ctx` (the actor's external-plane context).
  `opts`: `:reading` (the list's servers as the turn's start read them,
  `read_servers/2`).

  What the turn hands and the server revisions its calls stand on
  (`servers`) are of the soul's list as the pinned agent holds it, every
  member's turn under the soul's, and one reading of the list's servers. A turn's start reads them before it
  pins the agent, so an edit made while they are read is refused here
  (`:agent_moved`); a turn taken over or recovered is built without
  `:reading` and reads them again here.

  A reagent brain is the release the turn's row pinned with its start
  (`brain_pin/4`), and nothing else: a turn whose row pins none asks no
  model (a page's call, a server's line that no longer stands), so its
  brain is not checked or described and its capabilities are none
  (`Aqua.Models.none/0`). A brain the turn asks runs on its own
  manifest, as every run does (`Opus.run_root/4`), and must read ready
  (`Aqua.Models.model_status/2`): a fitting own or shared entry stands
  for its need. A program brain's row is pinned here
  (`Tape.pin_program/3`), before anything runs on it, and the spec
  carries the turn's row as pinned.

  Refuses Aqua whose crew member does not stand (`{:aqua_runs_on,
  state, member}`, `Aqua.Files.Agent.seated/2`), a program brain
  whose row does not (`{:crew_unready, title, state}`; both are
  `{:thread_runs_on, member, state}` where the thread names that
  member, `unready/2`), an agent that
  names no model (`:no_model`), a brain that is none of Aqua's brains
  (`{:not_a_brain, ref}`, `Aqua.Models.brains/0`) or has no such release
  installed (`{:brain_not_installed, ref}`), a model its brain cannot
  describe (`Aqua.Models.capabilities/5`; its `declined` is
  `{:model_refused, release, declined}`, and one that declines for want
  of its key `{:crew_unready, title, :no_key}`), and a brain that does
  not read ready (`{:crew_unready, title, state}`).
  """
  @spec build(Context.t(), Tape.turn(), keyword()) :: {:ok, t()} | {:error, term()}
  def build(%Context{} = ctx, turn, opts \\ []) do
    with {:ok, thread} <- Tape.thread(ctx, turn.thread_id),
         {:ok, roster} <- Aqua.AgentConfig.roster(ctx),
         {:ok, agent} <- agent(ctx, turn),
         :ok <- held(agent),
         reading = Keyword.get_lazy(opts, :reading, fn -> read_servers(ctx, agent["tools"]) end),
         soul? = Prima.AgentRef.soul?(agent["name"]),
         options = decode(turn.options),
         brain_options = Map.merge(agent["options"] || %{}, options["brain_options"] || %{}),
         offered = Aqua.Offered.resolve(agent["tools"], Aqua.BrowserSetting.allowed?(ctx)),
         {:ok, brain, model} <- model(ctx, turn, agent),
         {brain_ref, program} = brain,
         {:ok, turn} <- brain(ctx, turn, agent, brain),
         {:ok, opening} <- Keyword.get_lazy(opts, :opening, fn -> opening(ctx, turn) end),
         asks? = asks_model?(turn),
         {:ok, capabilities} <-
           brain_said(agent, brain_ref, asked(asks?, ctx, brain_ref, model, turn)),
         :ok <- if(asks?, do: brain_options(agent, brain_options, capabilities), else: :ok) do
      spec = %__MODULE__{
        ctx: ctx,
        guest: Context.enter_guest(ctx),
        turn: turn,
        thread: thread,
        agent: agent,
        roster: roster,
        offered: offered,
        servers: revisions(reading),
        brain_ref: brain_ref,
        program: program,
        model: model,
        capabilities: capabilities,
        request_cap: if(asks?, do: request_cap(ctx, brain_ref)),
        tools:
          ctx
          |> tools(offered, limits(program), reading, Aqua.Reader.mark(ctx.instance, thread.id))
          |> elem(0),
        options: options,
        brain_options: brain_options,
        beside: beside(turn),
        attachments: attachments(ctx, turn, capabilities.media_types),
        opening: opening,
        soul?: soul?
      }

      # The briefing is the one the pinned harness says its work needs
      # (`Aqua.Harness.facts/1`); its words are the prompt's.
      harness = Aqua.Harness.facts(spec)

      prompt =
        Aqua.Prompt.compose(ctx,
          agent: agent,
          own_tools?: harness.own_tools?,
          loader?: harness.loader?,
          search?: Request.offers_search?(offered, capabilities),
          crew: crew(ctx, roster, offered, soul?),
          requests: requests(ctx, thread),
          cards: cards(ctx, thread, offered, soul?),
          where: Aqua.Prompt.where(ctx, thread),
          turn_id: turn.id
        )

      {:ok, %{spec | system: prompt.instructions, facts: prompt.facts, zone: prompt.zone}}
    end
  end

  @doc "The row that opened `turn`, or nil where it is gone: read once for a turn's start."
  @spec opening(Context.t(), Tape.turn()) :: {:ok, map() | nil} | {:error, term()}
  def opening(ctx, turn) do
    with {:error, :not_found} <- Tape.message(ctx, turn.message_id), do: {:ok, nil}
  end

  # The digest of each server's revision `reading` read, by name: only a
  # server that answered with one.
  defp revisions(reading) do
    for %{server_name: server, server_digest: digest} <- reading,
        is_binary(digest),
        into: %{},
        do: {server, digest}
  end

  # The list's outside entries by server, each with the tools named of it.
  defp outside_entries(tools) do
    for(key <- tools, [server, tool] <- [String.split(key, ":", parts: 2)], do: {server, tool})
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort()
  end

  @doc """
  The servers `tools`, the soul's list, names, as Sanctum's port reads
  them now (`list_external_tools/2`), asking only those its outside
  entries name: each that answers, with what it exposes and offers. A
  server that does not answer, or that the athanor no longer holds, is
  absent and exposes nothing. A list with no outside entry reads none.
  """
  @spec read_servers(Context.t(), [String.t()]) :: [Sanctum.Proxy.server_listing()]
  def read_servers(%Context{} = ctx, tools) do
    case Enum.map(outside_entries(tools), &elem(&1, 0)) do
      [] -> []
      servers -> Sanctum.Proxy.impl!().list_external_tools(ctx, servers)
    end
  end

  @doc "The turn row replaced, everything else kept."
  @spec with_turn(t(), Tape.turn()) :: t()
  def with_turn(%__MODULE__{} = spec, turn), do: %{spec | turn: turn}

  # The options the agent's file and a crew request set must be ones the
  # brain declares, each of its kind; a turn that sets another is refused
  # before it sends anything.
  defp brain_options(_agent, options, _capabilities) when options == %{}, do: :ok

  defp brain_options(agent, options, capabilities) do
    case Prima.Model.check_chat_request(
           %{"options" => options},
           Map.get(capabilities, :options) || []
         ) do
      :ok ->
        :ok

      {:error, {:invalid, "options." <> option}} ->
        {:error, "#{title(agent)}'s model does not take the option #{option} as it is set"}

      {:error, {:invalid, member}} ->
        {:error, "#{title(agent)}'s model does not take #{member} as it is set"}
    end
  end

  # The crew index, listed in the soul's prompt when it is offered
  # `crew.ask`; only the soul hands a job on (`Aqua.Runner.Admission`). An
  # index that cannot be read lists no crew this turn, and says so in the
  # log.
  defp crew(ctx, roster, offered, true = _soul?) do
    with true <- Aqua.Offered.offered?(offered, "crew.ask"),
         {:ok, index} <- Aqua.Crew.index(ctx, roster) do
      index
    else
      false ->
        []

      {:error, reason} ->
        Logger.warning("[Aqua.Loop.Turn] the crew index could not be read: #{inspect(reason)}")
        []
    end
  end

  defp crew(_ctx, _roster, _offered, false = _soul?), do: []

  # The room's requests still waiting on a reply, which the prompt lists
  # with their age: a daily or a workspace thread's; a child thread holds
  # none.
  defp requests(ctx, %{kind: kind, id: thread_id}) when kind in @rooms do
    case Tape.pending_requests(ctx, thread_id) do
      rows when is_list(rows) -> asking(ctx, thread_id, rows)
      {:error, _} -> []
    end
  end

  defp requests(_ctx, _thread), do: []

  # A request whose member waits on its person's answer, to its program's
  # question or to a permission card, says so: Aqua is told whom it waits for, never the question.
  defp asking(_ctx, _thread_id, []), do: []

  defp asking(ctx, thread_id, rows) do
    case Tape.members_asking(ctx, thread_id) do
      {:ok, asking} -> Enum.map(rows, &Map.put(&1, :asks_person?, &1.addressee in asking))
      {:error, _unread} -> rows
    end
  end

  # How many of the room's cards are open and wait, for the soul's turn
  # when it is offered `card.put`; counts that cannot be read are said in
  # the log, and the turn's facts carry no line of them.
  defp cards(ctx, %{kind: kind, id: thread_id}, offered, true = _soul?) when kind in @rooms do
    with true <- Aqua.Offered.offered?(offered, "card.put"),
         %{} = counts <- Aqua.Providers.Card.counts(ctx, thread_id) do
      counts
    else
      false ->
        nil

      nil ->
        Logger.warning("[Aqua.Loop.Turn] the thread's cards could not be counted")
        nil
    end
  end

  defp cards(_ctx, _thread, _offered, _soul?), do: nil

  # ---------------------------------------------------------------------------
  # The agent
  # ---------------------------------------------------------------------------

  # A turn runs the agent it pinned from the revision bytes, parsed, with
  # their capability digest checked against the pin. Every start pins
  # both, so a turn that pins neither, or only one, is refused; a revision
  # the tree no longer holds is refused too, never replaced.
  # A crew member's bytes resolve under the soul's tools and mode as they
  # stand, so a soul whose tools or mode moved since the turn started
  # moves the digest and refuses the turn, as an edit of the member's own
  # file does (`:agent_moved`, the turn moved on). The soul's own turn
  # keeps the tools and mode its pinned bytes hold.
  defp agent(ctx, %{agent_revision_digest: revision, agent_capability_digest: capability} = turn)
       when is_binary(revision) and is_binary(capability) do
    case Tape.agent_revision(ctx, turn) do
      {:ok, bytes} -> pinned_agent(ctx, turn, bytes)
      {:error, reason} -> {:error, {:agent_unavailable, reason}}
    end
  end

  defp agent(_ctx, _turn), do: {:error, :no_pin}

  defp pinned_agent(ctx, turn, bytes) do
    member = decode(turn.options)["member"]

    with {:ok, parsed} <- Aqua.Files.Agent.resolve(ctx, turn.agent, bytes, member),
         {:ok, digest} <- Aqua.Files.Agent.capability_digest(parsed) do
      if digest == turn.agent_capability_digest,
        do: {:ok, agent_map(parsed)},
        else: {:error, :agent_moved}
    end
  end

  # Aqua runs on the crew member its options or its pinned bytes name, which
  # must supply its brain; a crew member holds no one.
  defp held(%{"holder" => %{state: :held}}), do: :ok

  defp held(%{"holder" => %{state: state}, "of_thread" => true} = agent),
    do: {:error, unready(agent, state)}

  defp held(%{"holder" => %{state: state, name: member}}),
    do: {:error, {:aqua_runs_on, state, member}}

  defp held(_crew), do: :ok

  defp agent_map(%{name: name} = parsed) do
    %{
      "name" => name,
      "holder" => parsed.holder,
      "of_thread" => parsed.of_thread,
      "title" => parsed.title,
      "description" => parsed.description,
      "avoid" => parsed.avoid,
      "prompt" => parsed.prompt,
      "tools" => parsed.tools,
      "tools_mode" => parsed.tools_mode,
      "brain_ref" => parsed.brain_ref,
      "program" => Map.get(parsed, :program),
      "model" => parsed.model,
      "options" => parsed.options
    }
  end

  # ---------------------------------------------------------------------------
  # The model
  # ---------------------------------------------------------------------------

  # The brain a turn runs on. A program brain: once the turn's row pins a
  # program row, exactly that row, read by its id, in recovery too; before,
  # the row of the name the agent names, resolved once here and pinned
  # after (`Aqua.Loop`), so a row replaced under that name is the next
  # turn's and never a pinned one's. A reagent brain: once its row pins
  # one, exactly that release while it is installed; before, the agent's
  # brain at its newest installed release. It must be one of Aqua's
  # brains (`Aqua.Models.brains/0`). A switch of the agent's brain reaches
  # the next turn; what a turn already sent to its provider stays that
  # provider's.
  defp model(ctx, %{program: row_id} = turn, agent) when is_binary(row_id),
    do: program_model(turn, agent, Aqua.Models.pinned_program(ctx, row_id))

  defp model(ctx, turn, %{"program" => name} = agent) when is_binary(name),
    do: program_model(turn, agent, Aqua.Models.program(ctx, name))

  defp model(ctx, turn, agent), do: reagent_model(ctx, turn, agent)

  # The program row a program brain runs on, as it stands now: its epoch
  # is the one the turn's `program.start` names, which `Opus.Brain` holds
  # every write to. A program brain names its harness's model, if any, as
  # the agent's `model`; the harness's default stands for none.
  defp program_model(turn, agent, {:ok, program}),
    do: {:ok, {nil, program}, turn.model || agent["model"]}

  # A program row that does not stand is said as the member's card says
  # it, naming whose brain it is: Aqua's is its member's, whose card
  # installs or opens it.
  defp program_model(_turn, agent, {:error, {state, _name}}),
    do: {:error, unready(agent, state)}

  defp program_model(_turn, _agent, {:error, :unavailable}), do: {:error, :unavailable}

  defp program_model(_turn, agent, {:error, state}),
    do: {:error, unready(agent, state)}

  defp reagent_model(ctx, turn, agent) do
    with {:ok, release, model} <- release(ctx, turn, agent) do
      cond do
        is_binary(model) -> {:ok, {release, nil}, model}
        agent["of_thread"] -> {:error, unready(agent, :no_model)}
        true -> {:error, :no_model}
      end
    end
  end

  # The release a reagent brain runs on: the one the turn's row pins,
  # else the agent's brain's newest (`Aqua.Models.release/2`). A reference
  # none of Aqua's brains names is not a brain, whatever it exports; one
  # of them with no such release installed, or whose release could not be
  # read, is not installed here.
  defp release(ctx, %{brain_ref: pinned} = turn, agent) when is_binary(pinned),
    do: released(Aqua.Models.release(ctx, pinned), pinned, turn.model || agent["model"])

  defp release(ctx, turn, %{"brain_ref" => ref} = agent) when is_binary(ref),
    do: released(Aqua.Models.release(ctx, ref), ref, turn.model || agent["model"])

  defp release(_ctx, _turn, agent), do: {:error, {:not_a_brain, agent["brain_ref"]}}

  defp released({:ok, release}, _ref, model), do: {:ok, release, model}

  defp released({:error, _absent_or_unread}, ref, _model) do
    if Aqua.Models.brain?(ref),
      do: {:error, {:brain_not_installed, ref}},
      else: {:error, {:not_a_brain, ref}}
  end

  @doc "A brain's `declined` kinds that say its key is not there to use."
  @spec key_refusals() :: [String.t()]
  def key_refusals, do: @key_refusals

  @doc "Whose brain the agent's is, as a person reads it: Aqua's is its member's."
  @spec brain_title(map()) :: String.t()
  def brain_title(%{"holder" => %{title: title}}) when is_binary(title), do: title
  def brain_title(agent), do: title(agent)

  defp title(agent), do: agent["title"] || agent["name"]

  @doc """
  Why the agent's brain cannot run its turn, as the refusal a person reads:
  the crew member's own (`{:crew_unready, title, state}`), or, where the
  thread names that member, one that says so and where to change it
  (`{:thread_runs_on, member, state}`), since choosing another for Aqua
  changes nothing there.
  """
  @spec unready(map(), atom()) :: {:crew_unready | :thread_runs_on, String.t(), atom()}
  def unready(%{"of_thread" => true, "holder" => %{name: name, title: title}}, state),
    do: {:thread_runs_on, title || name, state}

  def unready(agent, state), do: {:crew_unready, brain_title(agent), state}

  # What a provider refuses the account or the key for, not the request.
  @account_met ~w(rate_limited rate-limited usage_limited authentication)

  @doc """
  `reason`, a harness's end, as it is said where the thread names the crew
  member: one that member's account or key meets, its limit, its key or its
  sign-in, says whose it is and where to choose another
  (`{:thread_runs_on, member, reason}`). Any other is said as it came.
  """
  @spec refused(map(), term()) :: term()
  def refused(%{"of_thread" => true, "holder" => %{name: name, title: title}}, reason) do
    case reason do
      {:harness, _aqua, {:provider, type, _text}} when type in @account_met ->
        {:thread_runs_on, title || name, reason}

      {:model_key_refused, _text} ->
        {:thread_runs_on, title || name, reason}

      {:crew_unready, _aqua, state} ->
        {:thread_runs_on, title || name, state}

      _other ->
        reason
    end
  end

  def refused(_agent, reason), do: reason

  @doc """
  The brain `turn`, about to start, pins with its start
  (`Tape.start_turn/3`): for a turn that asks its model (`asks?`) on a
  reagent brain, the release the agent's brain (`parsed`, the agent as
  its snapshot resolved it, with the model the turn's post names over the
  agent's, as `build/3` reads them) resolves to, as `%{brain_ref}`, once
  it reads ready; nothing (`%{}`) for a turn that asks no model or a
  program brain. This is the one decision of the brain a turn that asks
  its model runs on: `build/3` reads it from the row and resolves no
  other. Every call of it roots on its own manifest (`Opus.run_root/4`),
  as every run does. Aqua whose crew member does not stand is refused as
  `build/3` refuses it (`{:aqua_runs_on, state, member}`). A brain that
  is none of Aqua's brains, has no release installed, or does not read
  ready (no own or shared entry fits its need, `Aqua.Models.model_status/2`)
  is refused as the brain (`{:crew_unready, title, state}`); an agent
  that names no model is refused as `build/3` refuses it.
  """
  @spec brain_pin(
          Context.t(),
          Tape.turn(),
          map(),
          boolean()
        ) :: {:ok, map()} | {:error, term()}
  def brain_pin(ctx, turn, parsed, asks?)

  # A turn whose row already pins a program row runs on that row, as
  # `build/3` reads it.
  def brain_pin(%Context{}, %{program: row}, _parsed, _asks?) when is_binary(row),
    do: {:ok, %{}}

  def brain_pin(%Context{} = ctx, turn, parsed, true = _asks?) do
    agent = agent_map(parsed)

    with :ok <- held(agent),
         %{"program" => nil} <- agent,
         {:ok, {release, nil}, _model} <-
           reagent_model(ctx, %{brain_ref: nil, model: turn.model}, agent),
         :ok <- ready(ctx, agent, release) do
      {:ok, %{brain_ref: release}}
    else
      %{"program" => program} when is_binary(program) ->
        {:ok, %{}}

      {:error, {unresolved, _ref}} when unresolved in [:brain_not_installed, :not_a_brain] ->
        {:error, unready(agent, unresolved(ctx, agent))}

      {:error, _refused} = refused ->
        refused
    end
  end

  def brain_pin(%Context{}, _turn, _parsed, false = _asks?), do: {:ok, %{}}

  # A brain that did not resolve, as its card reads it; one its card
  # reads ready is one that cannot be read now, to retry.
  defp unresolved(ctx, %{"brain_ref" => ref}) when is_binary(ref) do
    with {:ok, _name_ref} <- Prima.EntryRef.to_name_ref(ref),
         state when state != :ready <- brain_state(ctx, ref) do
      state
    else
      _ready_or_unnamed -> :unavailable
    end
  end

  defp unresolved(_ctx, _agent), do: :no_brain

  # Whether a turn asks its brain's model: its row pins a reagent brain's
  # release. A page's call, and a server's line that no longer stands as
  # its turn starts, pin none and ask none.
  defp asks_model?(%{brain_ref: ref}), do: is_binary(ref)
  defp asks_model?(_turn), do: false

  # The brain the turn runs on, from its row: a program brain's row,
  # pinned once; a reagent brain's release, exactly the one the row
  # pinned, which must still read ready, in recovery too. A turn whose row
  # pins no brain asks no model and checks none.
  defp brain(_ctx, %{program: row} = turn, _agent, {nil, %{row: row}}), do: {:ok, turn}

  defp brain(ctx, turn, _agent, {nil, %{row: row}}), do: Tape.pin_program(ctx, turn, row)

  defp brain(ctx, %{brain_ref: pinned} = turn, agent, {release, nil}) when is_binary(pinned) do
    with :ok <- ready(ctx, agent, release), do: {:ok, turn}
  end

  defp brain(_ctx, turn, _agent, _unpinned), do: {:ok, turn}

  # A brain not ready to run, its key not entered nor shared with the
  # person, is the brain's own state, said as its card and its row on the
  # Aqua page say it (`Aqua.Crew.unready/1` over
  # `Aqua.Models.model_status/2`) and named by whose brain it is: the
  # refusal the turn's line says, before anything runs, since a run with
  # no key would only meet its provider's refusal.
  defp ready(ctx, agent, release) do
    case brain_state(ctx, release) do
      :ready -> :ok
      state -> {:error, unready(agent, state)}
    end
  end

  # A brain that declines for want of its key is a key to enter.
  defp brain_said(agent, release, {:error, {:model_refused, release, %{"kind" => kind}}})
       when kind in @key_refusals,
       do: {:error, unready(agent, :no_key)}

  defp brain_said(_agent, _release, answered), do: answered

  defp brain_state(ctx, release) do
    {:ok, name_ref} = Prima.EntryRef.to_name_ref(release)
    brain = [%{"name" => "brain", "brain_ref" => name_ref}]
    Aqua.Crew.unready(Aqua.Models.model_status(ctx, brain)["brain"])
  end

  # The request size the brain's manifest caps it at, under the platform's
  # ceiling (`Opus.authority_for/3`, the root a run of it stands on), or
  # nil. Read by name, without the version: the spec carries a versioned
  # ref because that is what resolved, but the graph keys every node by
  # name (`Opus.Admission` steps by name), so a versioned key finds nothing
  # and a cap of nil is a check that never fires.
  defp request_cap(ctx, release) do
    with {:ok, name_ref} <- Prima.EntryRef.to_name_ref(release),
         {:ok, authority} <- Opus.authority_for(ctx, release),
         {:ok, %Prima.Limits{max_request_size: cap}} <-
           Prima.Authority.node_limits(authority, name_ref) do
      cap
    else
      _ -> nil
    end
  end

  defp asked(false, _ctx, _release, _model, _turn), do: {:ok, Aqua.Models.none()}

  defp asked(true, ctx, release, model, turn) do
    began = DateTime.utc_now()

    case Aqua.Models.capabilities(ctx, release, model, nil,
           run: capability_probe(ctx, release, turn)
         ) do
      {:ok, capabilities} ->
        {:ok, capabilities}

      {:error, {:model_refused, declined}} ->
        :ok = Aqua.Models.heard(ctx, release, :chat, began, {:declined, declined})
        {:error, {:model_refused, release, declined}}

      # The athanor still being filled refuses the brain's run, as it
      # refused the turn before Aqua seeded itself: said as being prepared.
      {:error, {:describe_failed, :not_provisioned}} ->
        {:error, :not_provisioned}

      {:error, _} = error ->
        error
    end
  end

  # The brain's own answers about itself, started by the host in a
  # worker as a root of its own on its manifest, naming the turn, seeded
  # with what the turn read. A completed run answers its result's JSON
  # form; a run that broke answers CYFR's error.
  defp capability_probe(ctx, release, turn) do
    fn call ->
      task =
        Aqua.Loop.Worker.async(fn ->
          Opus.run_root(ctx, release, call,
            turn_id: turn.id,
            read_threads: Tape.turn_threads(ctx, turn.id),
            retention_class: "chat_step"
          )
        end)

      case Aqua.Loop.Worker.yield(task, @probe_timeout_ms) || Aqua.Loop.Worker.shutdown(task) do
        {:ok, {:ok, %{output: output}}} -> {:ok, output}
        {:ok, {:error, _} = error} -> error
        _ -> {:error, :probe_failed}
      end
    end
  end

  # The apps a launch may name an account of, read once for the spec and
  # kept for every request it makes: only when the agent may launch at
  # all. A crew member is offered the soul's tools, so it may as the soul may.
  defp launch_accounts(ctx, offered) do
    if Aqua.Offered.offered?(offered, "execution.run"),
      do: Aqua.Hands.launch_accounts(ctx),
      else: nil
  end

  @doc """
  The tools a turn of `offered` is handed, and each of its outside entries
  (`server:tool`) not handed with why (`t:Aqua.Loop.Request.unhanded/0`).
  An outside entry is handed as the person's own servers list it now,
  read under `ctx`, the turn's own context, asking only the servers its
  entries name (`Sanctum.Proxy`'s `list_external_tools/2`), when its
  server answered with the revision it was read at, which the call then
  stands on, and what the turn runs on carries it (`Aqua.Loop.Request.tools/2`;
  `limits` is what its program takes of a turn's tools, nil for a model),
  under a name that holds neither `mark`, the turn's thread's, nor the
  frames' stand-in. A turn offered none reads no server. `reading` is
  that listing as the turn's start already read it, which it is handed
  from in place of a second read.
  """
  @spec tools(
          Context.t(),
          Aqua.Offered.t(),
          Prima.Drivers.tools() | nil,
          [Sanctum.Proxy.server_listing()] | nil,
          String.t() | nil
        ) :: {[Request.tool()], %{String.t() => Request.unhanded()}}
  def tools(%Context{} = ctx, offered, limits \\ nil, reading \\ nil, mark \\ nil),
    do: hand(ctx, offered, limits, reading, mark)

  # What the turn's program takes of its tools, by the driver its row runs.
  defp limits(%{driver: driver}),
    do: with(%{tools: tools} <- Prima.Drivers.named(driver), do: tools)

  defp limits(nil), do: nil

  # What a turn hands and why each outside entry is not: one reckoning for
  # a turn (`tools/5`) and for the Aqua page (`offerings/3`), from the same
  # inputs, the launches' accounts among them.
  defp hand(ctx, offered, limits, reading, mark) do
    {external, unhanded} = external_tools(ctx, offered, reading)

    {tools, refused} =
      Request.tools(offered,
        external: external,
        accounts: launch_accounts(ctx, offered),
        mark: mark,
        token: Aqua.Reader.token(ctx.instance),
        limits: limits
      )

    {tools, Map.merge(unhanded, refused)}
  end

  @doc """
  What starts `turn`'s agent again where a refusal of it is read
  (`Prima.Refusal`), by what opened it: asking the crew member for its
  job again (`:ask`, any turn of a crew member's, whoever opened it, since
  its thread takes no message and a job reaches it only from Aqua), a
  message in its thread (`:message`, a turn of Aqua's a person's line
  opened), or nothing that reader can do (`:none`): a schedule's or
  another source's turn, a page's call, which the row has no action for,
  or a crew member's reply to Aqua.
  """
  @spec again(map()) :: :message | :ask | :none
  def again(%{agent: agent}) when is_binary(agent) and agent != @soul_name, do: :ask
  def again(%{origin: "interactive", sent_by: "person"}), do: :message
  def again(_turn), do: :none

  @typedoc """
  What the Aqua page shows of the person's MCP servers: the listing of
  each server asked that answered (`t:Sanctum.Proxy.server_listing/0`),
  and each outside entry of the soul's list not handed with why.
  """
  @type offerings :: %{
          listings: [Sanctum.Proxy.server_listing()],
          unhanded: %{String.t() => Request.unhanded() | :per_thread}
        }

  @doc """
  What the Aqua page shows of the person's MCP servers (`Aqua.offerings/3`):
  the listings of `ctx`'s athanor's servers named `servers` that answer,
  read once now as a turn's start reads the list's (`Sanctum.Proxy`'s
  `list_external_tools/2`: only a server whose row is enabled is asked,
  one not running is started, and one silent past the listing's bound is
  absent), and each outside entry of `tools`, the soul's list, not handed
  with the reason the next turn would give, reckoned as `tools/5`
  reckons it for what Aqua runs on now, the launches' accounts among its
  inputs. A handed name that holds what
  reads as a thread's mark (`Aqua.Reader.mark/2`) is the turn's to decide,
  by the thread it runs in (`:per_thread`). It writes nothing.
  """
  @spec offerings(Context.t(), [String.t()], [String.t()]) :: offerings()
  def offerings(%Context{} = ctx, tools, servers) when is_list(tools) and is_list(servers) do
    reading =
      if servers == [], do: [], else: Sanctum.Proxy.impl!().list_external_tools(ctx, servers)

    offered = Aqua.Offered.resolve(tools, Aqua.BrowserSetting.allowed?(ctx))

    {handed, unhanded} = hand(ctx, offered, limits(runs_on(ctx)), reading, nil)

    %{listings: reading, unhanded: Map.merge(unhanded, per_thread(handed))}
  end

  # The program Aqua's own next turn runs on, or nil for a model or for one
  # that does not stand, which hands nothing whatever its limits.
  defp runs_on(ctx) do
    with {:ok, agents, _refused} <- Aqua.Files.Agent.list(ctx),
         %{program: name} when is_binary(name) <- Enum.find(agents, &(&1.name == @soul_name)),
         {:ok, program} <- Aqua.Models.program(ctx, name) do
      program
    else
      _none -> nil
    end
  end

  # The handed outside entries whose name holds what reads as a thread's
  # mark, which a turn hands or not by the thread it runs in.
  defp per_thread(handed) do
    for %{"name" => name} <- handed,
        {:ok, key} <- [Aqua.Loop.Binding.host_name(name)],
        String.contains?(key, ":"),
        Regex.match?(~r/cyfr-[A-Z2-7]{16}/, name),
        into: %{},
        do: {key, :per_thread}
  end

  # The outside entries the turn may hand, as the person's servers list
  # them now, and why each other is not.
  defp external_tools(ctx, offered, reading) do
    case for({key, "offered"} <- offered, String.contains?(key, ":"), do: key) do
      [] -> {[], %{}}
      keys -> listed(keys, reading || read(ctx, keys))
    end
  end

  # Only the servers the list names are asked.
  defp read(ctx, keys) do
    servers = keys |> Enum.map(&hd(String.split(&1, ":", parts: 2))) |> Enum.uniq()
    Sanctum.Proxy.impl!().list_external_tools(ctx, servers)
  end

  # Each definition is handed only with the revision it was read from: a
  # server that answered with none gives its call nothing to stand on.
  defp listed(keys, reading) do
    listing =
      for %{server_digest: digest, tools: tools} <- reading,
          tool <- tools,
          into: %{},
          do: {tool.name, {digest, tool}}

    Enum.reduce(keys, {[], %{}}, fn key, {handed, unhanded} ->
      case listing do
        %{^key => {digest, tool}} ->
          if is_binary(digest),
            do: {[external(key, tool) | handed], unhanded},
            else: {handed, Map.put(unhanded, key, :ungranted)}

        _ ->
          {handed, Map.put(unhanded, key, :unlisted)}
      end
    end)
  end

  defp external(key, tool),
    do: %{name: key, description: tool.description, input_schema: tool.input_schema}

  # ---------------------------------------------------------------------------
  # What the sender attached
  # ---------------------------------------------------------------------------

  @doc """
  The member's offered set as the person's browser setting stands now.

  `build/3`'s set is a snapshot. A person turning the browser setting off
  mid-turn writes the store; nothing rebuilds the snapshot a running loop
  decides from, so a call that has not dispatched yet is decided again
  here. The authored half is the pinned agent definition and is never
  re-read here; a member changed mid-turn reaches its next turn.
  """
  @spec current_offered(t()) :: Aqua.Offered.t()
  def current_offered(%__MODULE__{ctx: ctx, agent: agent}),
    do: Aqua.Offered.resolve(agent["tools"], Aqua.BrowserSetting.allowed?(ctx))

  defp decode(nil), do: %{}

  defp decode(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{} = map} -> map
      _ -> %{}
    end
  end

  # The chat the question was asked beside, named once by CYFR, by its id
  # alone: its title is its members' words, which reach the turn only
  # inside the frame `threads` reads it in (`Aqua.Reader`). It is what the
  # turn's tool calls address alone (`Aqua.Providers.Thread.seated/3`).
  defp beside(turn) do
    case Tape.asked_beside(turn) do
      %{"shared_thread_id" => id} ->
        "CYFR: this question was asked beside the shared thread #{id}; " <>
          "threads reads only that thread for it."

      nil ->
        nil
    end
  end

  # The initiating message's attachments as blocks the brain takes, each
  # stored under that message's own row: a delivered request's were copied
  # there from the request (`Aqua.Crew`).
  defp attachments(ctx, %{message_id: message_id}, media_types) when is_binary(message_id) do
    case Tape.message(ctx, message_id) do
      {:ok, row} -> file_blocks(ctx, row, media_types)
      _ -> []
    end
  end

  defp attachments(_ctx, _turn, _media_types), do: []

  @doc """
  A post's files as blocks a brain declaring `media_types` takes, read
  from the post's own row: the turn's initiating post's, and each later
  post written into the turn (`Aqua.Loop`). A file whose bytes are gone
  is left out.
  """
  @spec file_blocks(Context.t(), Tape.row(), [String.t()]) :: [map()]
  def file_blocks(%Context{} = ctx, row, media_types) do
    ctx
    |> Aqua.Attachments.load(row.thread_id, Aqua.Attachments.attachments_of([row]))
    |> Enum.map(&file_block(&1, media_types))
  end

  @doc """
  One loaded file (`Aqua.Attachments.load/3`) as the block a brain
  declaring `media_types` takes. It goes inline, as the image or document
  block its media type makes, only when the brain declares that type (its
  capabilities' `media_types`, or the media types a program's wire
  carries); a text file it does not take goes as a text block under its
  name; any other file is named as attached and not readable by this
  brain. No request carries a block the brain refuses.
  """
  @spec file_block(map(), [String.t()]) :: map()
  def file_block(%{"media_type" => media, "data" => data, "filename" => name}, types) do
    cond do
      media in types ->
        %{
          "type" => if(String.starts_with?(media, "image/"), do: "image", else: "document"),
          "media_type" => media,
          "data" => data,
          "filename" => name
        }

      text = text(media, data) ->
        %{"type" => "text", "text" => "The attached file #{name}:\n\n" <> text}

      true ->
        %{
          "type" => "text",
          "text" => "The file #{name} (#{media}) is attached, and this model cannot read it."
        }
    end
  end

  # The file's text, when its media type is not opaque bytes and its bytes
  # are UTF-8; nil otherwise.
  defp text(media, data) do
    with false <- Prima.MediaType.binary_mime?(media || Prima.MediaType.binary()),
         {:ok, bytes} <- Base.decode64(data),
         true <- String.valid?(bytes) do
      bytes
    else
      _opaque -> nil
    end
  end
end
