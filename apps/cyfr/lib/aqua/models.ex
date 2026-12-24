# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Models do
  @moduledoc """
  The assistant's model work. Aqua's brains are a fixed list, `brains/0`:
  the two seeded model reagents, `r:local.openai` and
  `r:local.openrouter`, each read at its newest installed release
  through the Compendium's lookup by name (`Compendium.resolve/2`).
  Nothing else is offered as a brain, whatever it exports. A brain is
  called through the model reagents' own interface,
  `model:chat/chat@1.0.0` (`Aqua.ModelChat`), as any JSON caller calls
  a reagent, and its `declined` result is the model's refusal, never
  CYFR's error.

    * `capabilities/5` — what one model can do and the options it lets a
      caller set, read from its brain's `describe` and cached under the
      key the reading ran with; `brain_options/2` is the options of an
      agent's brain, read as a person on the Aqua page;
    * `catalogue/1` — the listing the console's pickers show, each
      installed brain that has what it needs connected asked for its
      models;
    * `model_status/2` — whether each agent's brain is ready: installed,
      with an own or shared entry that fits the need its manifest
      declares, or, for a brain that is a program, the program row of its
      name standing (`t:status/0`);
    * `program_listing/2` — what an agent's program lists, by asking it;
      `known_program/2` — what is known of that program, never asking;
      `watch_program/2` — the status and the update of it that are out;
    * `providers/1` — every brain the athanor can connect, with what it
      needs and how it stands, which Aqua's setup offers;
    * `models/2` — one brain asked for its models, the answer connecting
      shows.

  Running a brain goes through the gate like any other call, under the
  caller's own plane.
  """

  alias Sanctum.Context

  @typedoc """
  An agent's brain as `model_status/2` reads it. The first three carry
  the release the agent's ref resolves to; `:missing` and
  `:model_unavailable` carry the ref the agent names, whether or not the
  listing resolved it:

    * `:ready` — the need its manifest declares (`need_of/1`) has an own
      or shared entry that fits it, or it declares none;
    * `:needs_key` — no own or shared entry fits its need: a key to
      enter on the Vault page;
    * `:needs_model` — its key is there, and the agent names no model;
    * `:missing` — the brain is none of `brains/0`, or no release of it
      is installed;
    * `:model_unavailable` — whether the brain is installed, or whether an
      entry fits its need, could not be read.

  A brain that is a program (the agent's `"program"`, the name of one of
  the athanor's program rows) reads on the row of that name alone, since
  each of its turns is admitted by that turn's own `program.start` step:
  `:ready` when the row stands as a brain's (the athanor's own, a program
  whose talk is brain, with a kept folder and a command that starts with
  a brain's driver, enabled), which is signed in when the program says so;
  `:program_unfit` when it is not a program a brain runs in (Aqua's
  browser and a bare harness among them), `:program_disabled` when it is
  turned off, `:program_missing` when the athanor has no row of that
  name, the one state its install is offered in, and `:model_unavailable`
  when the store could not answer; each carries the name the agent names.
  """
  @type status ::
          {:ready
           | :needs_key
           | :missing
           | :needs_model
           | :model_unavailable
           | :program_missing
           | :program_disabled
           | :program_unfit, String.t()}

  # Aqua's brains, by name: the seeded model reagents, each read at its
  # newest installed release. Choosing another reagent as a brain is a
  # later change; nothing reads an entry's exports to find one.
  @brains ~w(r:local.openai r:local.openrouter)
  # A listing runs every installed brain; each is one root execution and
  # one provider round trip.
  @listing_concurrency 5
  @listing_timeout_ms 30_000
  @capabilities_ttl_ms :timer.hours(24)
  # The kind a brain declines a call with when its provider refused the key.
  @refused_key "authentication"
  # A key's last refusal is kept until another is in its place or a call with it is
  # taken (`heard/5`); this only bounds one nobody asks about again.
  @refusal_ttl_ms :timer.hours(24 * 30)

  @doc """
  The capabilities of `model` on `resolved_ref`: the brain's
  `describe` of that model, run through `run` — a function the caller
  supplies that runs one call document (`Prima.Call`) on the brain under
  the caller's own authority, answering `{:ok, result}` with the result's
  JSON form or `{:error, reason}` with CYFR's error, so a guest-planed
  loop reads through its pinned authority. Cached for a day under the resolved reference,
  the model and `binding_digest` (the key the reading ran with).

  Options: `:run` (required) and `:timeout`, the milliseconds the
  `describe` may take before it is stopped (unbounded when absent).

  Errors: `{:unknown_model, model}` when the brain declines the model as
  one it does not know; `{:model_refused, declined}` for any other
  `declined` (`Aqua.ModelChat`, e.g. `secret-denied` when describing the
  model takes a key that is not bound); `{:no_context_window, model}`
  when the answer names no window; `{:invalid_options, model, member}`
  when the options it declares break the grammar
  (`Prima.Model.options/1`; an answer without options declares none);
  `{:describe_failed, reason}` when the run broke, `reason` CYFR's error
  (a call the brain's function does not fit is refused at its boundary
  with the fault's path), `:timeout` when it outran `:timeout`, and
  `:misfit` when the answer is neither case of `describe`'s result. No
  error is cached.
  """
  @spec capabilities(Context.t(), String.t(), String.t(), String.t() | nil, keyword()) ::
          {:ok, Prima.Model.capabilities()} | {:error, term()}
  def capabilities(%Context{} = ctx, resolved_ref, model, binding_digest, opts)
      when is_binary(model) do
    run = opts |> Keyword.fetch!(:run) |> bounded(Keyword.get(opts, :timeout))
    # Kept under its CYFR: another CYFR's athanor of the same id and
    # brain reads a description of its own.
    key =
      {ctx.instance.id, {:model_caps, Context.athanor!(ctx), resolved_ref, model, binding_digest}}

    case Arca.Cache.get(key) do
      {:ok, caps} ->
        {:ok, caps}

      :miss ->
        with {:ok, caps} <- describe_model(model, run) do
          Arca.Cache.put(key, caps, @capabilities_ttl_ms)
          {:ok, caps}
        end
    end
  end

  # With a deadline the run happens in a supervised task that is killed
  # when the deadline passes, so a brain that never answers stops, and
  # whatever the run started stops with the task that owned it.
  defp bounded(run, timeout) when timeout in [nil, :infinity], do: run

  defp bounded(run, timeout) when is_integer(timeout) and timeout > 0 do
    fn input ->
      task = Task.Supervisor.async_nolink(Aqua.TaskSupervisor, fn -> run.(input) end)

      case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
        {:ok, answer} -> answer
        {:exit, reason} -> {:error, {:exit, reason}}
        nil -> {:error, :timeout}
      end
    end
  end

  @doc """
  The capabilities of a turn that asks no model (`Aqua.Loop.Turn.build/3`
  for a turn a page's call opened): none, and no description asked for.
  """
  @spec none() :: map()
  def none do
    %{
      context_window: nil,
      max_output_tokens: nil,
      max_input_tokens: nil,
      provider_tools: [],
      media_types: [],
      streaming: false,
      default_max_tokens: nil,
      options: []
    }
  end

  defp describe_model(model, run) do
    with {:ok, result} <- ran(run.(Aqua.ModelChat.describe(model))),
         {:ok, described} <- described(Aqua.ModelChat.description(result), model),
         {:ok, window} <- window(described, model),
         {:ok, options} <- options(described, model) do
      {:ok,
       %{
         context_window: window,
         max_output_tokens: positive(described["max_output_tokens"]),
         max_input_tokens: positive(described["max_input_tokens"]),
         provider_tools: list_of_strings(described["provider_tools"]),
         media_types: list_of_strings(described["media_types"]),
         streaming: described["streaming"] == true,
         default_max_tokens: positive(get_in(described, ["defaults", "max_tokens"])),
         options: options
       }}
    end
  end

  defp options(described, model) do
    case Prima.Model.options(described) do
      {:ok, options} -> {:ok, options}
      {:error, {:invalid, member}} -> {:error, {:invalid_options, model, member}}
    end
  end

  defp ran({:ok, result}), do: {:ok, result}
  defp ran({:error, reason}), do: {:error, {:describe_failed, reason}}

  defp described({:ok, data}, _model), do: {:ok, data}

  defp described({:declined, %{"kind" => "unknown-model"}}, model),
    do: {:error, {:unknown_model, model}}

  defp described({:declined, declined}, _model), do: {:error, {:model_refused, declined}}
  defp described({:error, :misfit}, _model), do: {:error, {:describe_failed, :misfit}}

  # The window is the one limit a planner cannot do without: an answer
  # that bounds the input but names no window is refused, not sized from
  # the ceiling, because the ceiling says nothing about the output's share.
  defp window(described, model) do
    case positive(described["context_window"]) do
      nil -> {:error, {:no_context_window, model}}
      window -> {:ok, window}
    end
  end

  defp positive(n) when is_integer(n) and n > 0, do: n
  defp positive(_), do: nil

  defp list_of_strings(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp list_of_strings(_), do: []

  @doc """
  The options `agent`'s brain lets a caller set — the roster's
  string-keyed projection, its `"brain_ref"` and `"model"` — as the
  brain's `describe` of that model declares them (`capabilities/5`), run
  as Aqua like `catalogue/1`'s listing and only when the person's
  standing answers already cover its line (`{:error, :unasked}`
  otherwise), within 30 seconds. An agent that names no brain reagent, a program brain's
  included, declares none (a program's are its listing's,
  `program_listing/2`); a brain that is none of `brains/0`, or that has
  no installed release, is `{:error, :brain_not_found}`, one whose
  release could not be read `{:error, :unavailable}`, and a `describe`
  that fails is `capabilities/5`'s refusal.
  """
  @spec brain_options(Context.t(), map()) :: {:ok, [map()]} | {:error, term()}
  def brain_options(%Context{} = ctx, %{"brain_ref" => ref, "model" => model})
      when is_binary(ref) and ref != "" and is_binary(model) and model != "" do
    with {:ok, resolved} <- release(ctx, ref),
         :ok <- answered(ctx, resolved),
         {:ok, caps} <-
           capabilities(ctx, resolved, model, nil,
             run: &run_as_aqua(ctx, resolved, &1),
             timeout: @listing_timeout_ms
           ) do
      {:ok, caps.options}
    end
  end

  def brain_options(%Context{}, _agent), do: {:ok, []}

  @doc """
  What the program a program brain names lists, read as the person at the
  Aqua page from the harness of the row of that name (`program/2`,
  `Opus.Brain.models/2`): `{:ok, %{models: [%{id, name, efforts}], access:
  [%{id, name}], default: default}}`, the models its `model` may name, with
  the efforts the `effort` option may take on each, the access choices its
  `access` option may take, each named in the driver's words, and the model
  the program takes when a start names none (nil when its driver named
  none). It says nothing of the account. A name with no row, or a row that
  does not stand as a brain's, is `program/2`'s refusal, and one whose
  harness did not list them is the holder's (`{:signed_out, sentence}` only
  where the program itself said it needs a sign-in, `{:refused, sentence}`
  among the others); a turn's context is refused, since only a person at a
  screen lists.
  """
  @spec program_listing(Context.t(), map()) :: {:ok, Opus.Brain.listing()} | {:error, term()}
  def program_listing(%Context{} = ctx, %{"program" => name}) when is_binary(name) do
    with {:ok, %{row: row_id}} <- program(ctx, name), do: Opus.Brain.models(ctx, row_id)
  end

  @typedoc "What is known of a program row (`t:Opus.Brain.known/0`), and `shipped` (`known_program/2`)."
  @type known :: map()

  @doc """
  What is known of the program `agent` names, at its row's epoch
  (`Opus.Brain.known/3`): how it stands, its version and its account, as its
  last status answered them, and what it last listed. It never asks the
  program. Nothing is known of a name whose row does not stand as a brain's,
  or of an agent that names no program. With it, `shipped`, what CYFR ships of the
  driver that row runs (`Prima.Drivers`), nil where nothing is known: what a
  page says of a program is that driver's, whatever the row is called.
  """
  @spec known_program(Context.t(), map()) :: known()
  def known_program(%Context{} = ctx, %{"program" => name}) when is_binary(name) do
    case standing(Arca.ProgramStorage.get(Context.actor(ctx), name)) do
      {:ok, %{row: row_id, epoch: epoch, driver: driver}} ->
        ctx |> Opus.Brain.known(row_id, epoch) |> Map.put(:shipped, Prima.Drivers.named(driver))

      {:error, _not_standing} ->
        nothing_known()
    end
  end

  def known_program(%Context{}, _agent), do: nothing_known()

  @doc """
  Whether a program, by what is known of it (`known_program/2`, nil where
  nothing is), said it is signed out, the one thing that keeps an agent off
  it: never one not yet asked, and never one that could not say.
  """
  @spec signed_out?(known() | nil) :: boolean()
  def signed_out?(known), do: match?(%{account: :signed_out}, known)

  @doc "What `known_program/2` answers where nothing is known."
  @spec nothing_known() :: known()
  def nothing_known, do: Map.put(Opus.Brain.nothing_known(), :shipped, nil)

  @doc """
  Whether Aqua or a crew member that is on runs on the program row named
  `program` with a model of its choosing, which a page calls by the name the
  program's own list gives it.
  """
  @spec model_named?(Context.t(), String.t()) :: boolean()
  def model_named?(%Context{} = ctx, program) when is_binary(program) do
    with {:ok, agents, _refused} <- Aqua.Files.Agent.list(ctx) do
      Enum.any?(
        agents,
        &(&1.program == program and not &1.disabled and &1.model not in [nil, ""])
      )
    else
      _unread -> false
    end
  end

  @doc """
  Watch the status and the install or update of the program `agent` names
  that are out, whoever asked (`Opus.Brain.watch/3`): one a page left, say,
  or another screen began, which this page waits for and never sends again.
  """
  @spec watch_program(Context.t(), map()) :: %{
          optional(:status | :update) => {pid(), reference()}
        }
  def watch_program(%Context{} = ctx, %{"program" => name}) when is_binary(name) do
    case standing(Arca.ProgramStorage.get(Context.actor(ctx), name)) do
      {:ok, %{row: row_id, epoch: epoch}} -> Opus.Brain.watch(ctx, row_id, epoch)
      {:error, _not_standing} -> %{}
    end
  end

  # One call of a brain the console shows, run as Aqua (`Opus.run_root/4`
  # with `:aqua`), the caller a turn's model call has, so one standing
  # answer covers both: `{:ok, output}` when its run completed, else
  # CYFR's error.
  defp run_as_aqua(ctx, resolved, call) do
    case Opus.run_root(ctx, resolved, call, aqua: true) do
      {:ok, %{output: output}} -> {:ok, output}
      {:error, _reason} = error -> error
    end
  end

  # A brain's read the console shows runs only when the person's standing
  # answers already allow every line its run raises, for Aqua as the
  # caller (`console_lines/2`), as the host will decide each of them
  # (`Sanctum.Questions.allows/4`): so it opens no card and waits on
  # nobody, and a brain no answer covers yet is not asked until the
  # person asks it: their first turn on it, or its List its models
  # (`models/2`).
  defp answered(ctx, resolved) do
    caller = Prima.Question.Caller.encode({:agent, Prima.AgentRef.soul_name()})

    with {:ok, lines} <- console_lines(ctx, resolved) do
      Enum.reduce_while(lines, :ok, fn line, :ok ->
        case Sanctum.Questions.allows(ctx, resolved, caller, line) do
          {:ok, true} -> {:cont, :ok}
          {:error, :unavailable} -> {:halt, {:error, :unavailable}}
          _asks_or_refused -> {:halt, {:error, :unasked}}
        end
      end)
    else
      {:error, :unavailable} -> {:error, :unavailable}
      _unread -> {:error, :unasked}
    end
  end

  # The lines a brain's console read raises: the credential line of its
  # declared need at each host the need calls, since its requests carry
  # the key attached, or the secret line of a need it reads itself; a
  # brain that declares no need fetches unattached, an `http` line for
  # each host its egress declares.
  defp console_lines(ctx, resolved) do
    case declared_need(ctx, resolved) do
      {:ok, nil} -> egress_lines(ctx, resolved)
      {:ok, need} -> {:ok, need_lines(need)}
      {:error, _} = error -> error
    end
  end

  defp need_lines(need) do
    if Prima.Manifest.Needs.disclose_only?(need) or need.disclose,
      do: [{:secret, need.name}],
      else: for(host <- need.hosts, do: {:credential, {need.name, host}})
  end

  defp egress_lines(ctx, resolved) do
    with {:ok, entry} <- Compendium.inspect_entry(ctx, resolved),
         {:ok, manifest} <- Prima.Manifest.decode_strict(entry["manifest"]) do
      domains = get_in(manifest, ["caps", "egress", "domains"]) || []
      {:ok, for(host <- domains, is_binary(host), do: {:http, host})}
    else
      _unread -> {:error, :unavailable}
    end
  end

  @doc """
  Aqua's brains, by name: the seeded model reagents, `r:local.openai`
  and `r:local.openrouter`. No other reagent is a brain, whatever it
  exports.
  """
  @spec brains() :: [String.t()]
  def brains, do: @brains

  @doc """
  Each of `brains/0` that has a release installed in the caller's
  athanor, by name, with the newest release (`Compendium.resolve/2`):
  `{:ok, %{brain => release}}`, a brain with none left out. A lookup
  the store could not answer is `{:error, :unavailable}`, never a brain
  missing. An athanor nobody has opened starts filling here, as every
  first read of its tree does. A guest-plane context, a chain's, reads
  none: a member's readiness is read as the person behind the turn, on
  their own plane.
  """
  @spec installed(Context.t()) :: {:ok, %{String.t() => String.t()}} | {:error, :unavailable}
  def installed(%Context{plane: :guest}), do: {:error, :unavailable}

  def installed(%Context{} = ctx) do
    Sanctum.Provisioning.start_provisioning(ctx)

    Enum.reduce_while(@brains, {:ok, %{}}, fn brain, {:ok, found} ->
      case newest(ctx, brain) do
        {:ok, release} -> {:cont, {:ok, Map.put(found, brain, release)}}
        {:error, :brain_not_found} -> {:cont, {:ok, found}}
        {:error, :unavailable} = unread -> {:halt, unread}
      end
    end)
  end

  @doc """
  The release a brain reference runs on: for one of `brains/0` by name,
  its newest installed release; for a release (`r:local.openai:2.0.0`)
  of one of them, that release while it is installed.
  `{:error, :brain_not_found}` for any other reference, or a brain with
  no such release installed; `{:error, :unavailable}` when the store
  could not answer.
  """
  @spec release(Context.t(), String.t()) ::
          {:ok, String.t()} | {:error, :brain_not_found | :unavailable}
  def release(%Context{} = ctx, ref) when is_binary(ref) do
    case Prima.EntryRef.normalize_flexible(ref) do
      {:ok, %{version: nil}} -> if brain?(ref), do: newest(ctx, ref), else: not_a_brain()
      {:ok, _pinned} -> if brain?(ref), do: held(ctx, ref), else: not_a_brain()
      {:error, _not_a_reference} -> not_a_brain()
    end
  end

  @doc "Whether `ref`, by name or at a release, is one of `brains/0`."
  @spec brain?(term()) :: boolean()
  def brain?(ref) when is_binary(ref) do
    case Prima.EntryRef.to_name_ref(ref) do
      {:ok, name_ref} -> name_ref in @brains
      {:error, _not_a_reference} -> false
    end
  end

  def brain?(_ref), do: false

  defp not_a_brain, do: {:error, :brain_not_found}

  # A chain's guest-plane context reads no brain (`installed/1`).
  defp newest(%Context{plane: :guest}, _brain), do: {:error, :unavailable}

  defp newest(ctx, brain) do
    case Compendium.resolve(ctx, brain) do
      {:ok, release, _resolution} -> {:ok, release}
      {:error, {:not_found, _entry}} -> {:error, :brain_not_found}
      {:error, _unread} -> {:error, :unavailable}
    end
  end

  defp held(%Context{plane: :guest}, _release), do: {:error, :unavailable}

  defp held(ctx, release) do
    case Compendium.inspect_entry(ctx, release) do
      {:ok, _entry} -> {:ok, release}
      {:error, {:not_found, _entry}} -> {:error, :brain_not_found}
      {:error, _unread} -> {:error, :unavailable}
    end
  end

  # The listings of Aqua's setup are the person's: a caller that may not
  # read the athanor's entries reads none of its brains.
  defp reader(%Context{authenticated: true, scope: :athanor, athanor_id: athanor_id} = ctx)
       when is_binary(athanor_id) and athanor_id != "" do
    case Context.require_permission(ctx, :entry_read) do
      :ok -> :ok
      {:error, _} -> {:error, :forbidden}
    end
  end

  defp reader(%Context{}), do: {:error, :forbidden}

  # Each installed brain, as `{provider, brain}`, by provider: a brain's
  # provider is its name (`openai`).
  defp offered(ctx) do
    with :ok <- reader(ctx),
         {:ok, found} <- installed(ctx) do
      {:ok,
       found
       |> Map.keys()
       |> Enum.map(fn brain -> {provider_key(brain), brain} end)
       |> Enum.sort()}
    end
  end

  defp provider_key(brain) do
    {:ok, %{name: name}} = Prima.EntryRef.normalize_flexible(brain)
    name
  end

  @doc """
  The model listing the console shows: every installed brain
  (`installed/1`), at its newest release, asked for `models` as Aqua, the
  caller a turn's model call has, and only when the person's standing
  answers already cover the line that run raises: it opens no card and
  waits on nobody. A brain no answer covers yet is not run, and no run is
  recorded for it: it is listed in `refs` alone, with no models, until
  the person asks it and answers: their first turn on it, or its List
  its models (`models/2`). Nor is one whose key its provider refused
  (`heard/5`), whose row `providers/1` says. A brain
  whose release or need could not be read is listed under `errors` with
  its sentence; a run's own refusal is the brain's row.

  Returns `{:ok, %{"models" => %{provider => [id]}, "refs" => %{provider
  => brain}, "errors" => %{provider => message}, "refused" => %{provider
  => message}}}`: `refused` holds a provider that declined for another
  reason than its key (`models/2`),
  `errors` every other one that listed nothing, one whose listing did
  not answer among them. A provider is the brain's name (`openai`), and
  its ref the brain by name (`r:local.openai`). A caller that may not
  read the athanor's entries is `{:error, :forbidden}`; a store that
  cannot answer is `{:error, :unavailable}`.
  """
  @spec catalogue(Context.t()) :: {:ok, map()} | {:error, :forbidden | :unavailable}
  def catalogue(%Context{} = ctx) do
    with {:ok, brains} <- offered(ctx) do
      results =
        Aqua.TaskSupervisor
        |> Task.Supervisor.async_stream_nolink(
          brains,
          fn {provider, ref} -> {provider, ref, list_models(ctx, ref)} end,
          max_concurrency: @listing_concurrency,
          timeout: @listing_timeout_ms,
          on_timeout: :kill_task
        )
        |> Enum.zip(brains)
        |> Enum.map(fn
          {{:ok, answered}, _} -> answered
          {{:exit, _}, {provider, ref}} -> {provider, ref, {:error, "the listing did not answer"}}
        end)

      {:ok,
       Enum.reduce(
         results,
         %{"models" => %{}, "refs" => %{}, "errors" => %{}, "refused" => %{}},
         fn
           {provider, ref, {:ok, ids}}, acc ->
             acc
             |> put_in(["models", provider], ids)
             |> put_in(["refs", provider], ref)

           {provider, ref, :unasked}, acc ->
             put_in(acc, ["refs", provider], ref)

           {provider, ref, {:refused, message}}, acc ->
             acc
             |> put_in(["refs", provider], ref)
             |> put_in(["refused", provider], message)

           {provider, ref, {:error, message}}, acc ->
             acc
             |> put_in(["refs", provider], ref)
             |> put_in(["errors", provider], message)
         end
       )}
    end
  end

  # A listing opened on every pane mount runs nothing a standing answer
  # does not cover (`answered/2`): such a run could only open a card the
  # person did not ask for, and wait on it.
  defp list_models(ctx, ref) do
    with {:ok, resolved} <- release(ctx, ref),
         :ok <- answered(ctx, resolved),
         %{refused: nil} <- provider(ctx, provider_key(ref), ref),
         answer = ask_models(ctx, resolved),
         false <- key_refused?(answer) do
      listed(answer)
    else
      %{refused: _sentence} -> :unasked
      true -> :unasked
      {:error, :unasked} -> :unasked
      {:error, reason} -> {:error, refusal_text(reason)}
    end
  end

  defp key_refused?({:ok, result}),
    do: match?({:declined, %{"kind" => @refused_key}}, Aqua.ModelChat.listing(result))

  defp key_refused?({:error, _reason}), do: false

  defp ask_models(ctx, resolved) do
    asked = asked_with(ctx, resolved)
    answer = run_as_aqua(ctx, resolved, Aqua.ModelChat.models())

    with {:ok, result} <- answer,
         do: heard(ctx, resolved, :models, asked, Aqua.ModelChat.listing(result))

    answer
  end

  @typedoc "When a call of a brain began, and the keys that fit it then (nil when unread)."
  @type asked :: %{at: DateTime.t(), keys: [{String.t(), integer() | nil}] | nil}

  @doc "What a call of the brain `ref` that begins now is asked with, for `heard/5`."
  @spec asked_with(Context.t(), String.t()) :: asked()
  def asked_with(%Context{} = ctx, ref) do
    with {:ok, resolved} <- release(ctx, ref),
         {:ok, need} <- declared_need(ctx, resolved),
         {:ok, fitting} <- fitting(ctx, need),
         {:ok, keys} <- keys(ctx, fitting) do
      %{at: DateTime.utc_now(), keys: keys}
    else
      _unread -> %{at: DateTime.utc_now(), keys: nil}
    end
  end

  @doc """
  What a call of the brain `ref`, asked with `asked` (`asked_with/2`), answered
  (`Aqua.ModelChat`), heard for its key: a provider that refused the key
  has its words kept, which `providers/1` then says of the key, until
  another is put in its place or a call with it is taken. A `:chat` that was
  answered took the key; `:models` that were listed took it only where the
  listing is what had refused it, since a provider may list its models to
  any key, and a listing refused while a chat's refusal of the same key
  stands leaves it the chat's. A call that began before the refused one takes
  nothing back, and a refusal of a key replaced since it was asked says
  nothing of the one in its place.
  Kept in memory, for this run of CYFR. A change is told as the crew's
  (`Cyfr.Bus.AgentsChanged`), since who can answer moved with it.
  """
  @spec heard(Context.t(), String.t(), :chat | :models, asked(), term()) :: :ok
  def heard(%Context{} = ctx, ref, call, %{at: began, keys: keys}, answer) do
    at = refusal_at(ctx, ref)

    case {answer, Arca.Cache.get(at)} do
      {{:declined, %{"kind" => @refused_key}}, {:ok, %{call: :chat, keys: ^keys}}}
      when call == :models ->
        :ok

      {{:declined, %{"kind" => @refused_key, "message" => said}}, held} when is_list(keys) ->
        if asked_with(ctx, ref).keys == keys do
          refusal = %{said: said, call: call, keys: keys, at: began}
          Arca.Cache.put(at, refusal, @refusal_ttl_ms)
          if match?({:ok, %{said: ^said, keys: ^keys}}, held), do: :ok, else: tell(ctx)
        else
          :ok
        end

      {{:ok, _taken}, {:ok, held}} when call == :chat or held.call == call ->
        if DateTime.after?(began, held.at) do
          Arca.Cache.invalidate(at)
          tell(ctx)
        else
          :ok
        end

      _nothing_of_the_key ->
        :ok
    end
  end

  defp tell(ctx) do
    actor = Context.actor(ctx)
    _ = Cyfr.Bus.broadcast(actor, Cyfr.Bus.agents(actor), Cyfr.Bus.AgentsChanged.new(actor))
    :ok
  end

  defp refusal_at(ctx, ref) do
    {:ok, brain} = Prima.EntryRef.to_name_ref(ref)
    {ctx.instance.id, {:model_key_refused, Context.athanor!(ctx), brain}}
  end

  # What the provider of `ref` last said of the key, nil where it refused
  # none or the keys that fit are no longer the ones it refused.
  defp refused_key(ctx, ref, fitting) do
    with {:ok, %{said: said, keys: keys}} <- Arca.Cache.get(refusal_at(ctx, ref)),
         {:ok, ^keys} <- keys(ctx, fitting) do
      said
    else
      _none -> nil
    end
  end

  # The keys that fit, each own entry with the number of the value it holds.
  defp keys(_ctx, :no_need), do: {:ok, []}

  defp keys(ctx, fitting) do
    with {:ok, own} <- Sanctum.Vault.list(ctx) do
      held = Map.new(own, &{&1.id, &1.payload_rev})

      {:ok,
       fitting
       |> Enum.map(fn
         %{source: "share", share_id: id} -> {id, nil}
         %{entry_id: id} -> {id, held[id]}
       end)
       |> Enum.sort()}
    end
  end

  @doc false
  # What a `models` run answered, as `models/2` gives it: the brain's
  # `declined` is the provider's refusal in its own words; a run that
  # broke is CYFR's error, said as its sentence (a call the brain's
  # function does not fit names the fault's path), and an answer that is
  # no list said nothing of the key.
  @spec listed({:ok, term()} | {:error, term()}) ::
          {:ok, [String.t()]} | {:refused, String.t()} | {:error, String.t()}
  def listed({:ok, result}) do
    case Aqua.ModelChat.listing(result) do
      {:ok, ids} -> {:ok, ids}
      {:declined, %{"message" => message}} -> {:refused, message}
      {:error, :misfit} -> {:error, "the brain answered no model list"}
    end
  end

  def listed({:error, sentence}) when is_binary(sentence), do: {:error, sentence}
  def listed({:error, reason}), do: {:error, refusal_text(reason)}

  defp refusal_text(reason), do: Sanctum.Refusals.render(reason)

  @doc """
  The brain `ref` (one of `brains/0`, by name or at an installed
  release) asked for its models once, at its newest installed release
  for a name, as `catalogue/1` asks it but on the person's demand: run as
  Aqua whether or not a standing answer covers its line, so a line no
  answer covers asks the person, and in a person's own context (origin
  `interactive`) its card waits on their screen until the run's deadline.
  `{:ok, ids}`; `{:refused, sentence}` with the provider's own words
  when it declined, as a key it does not take declines and as the shipped
  brains answer the person's no to its line; or `{:error, sentence}` when it
  listed nothing and declined nothing: a caller that may not read the
  athanor's entries, a brain not installed, a run that broke or was never
  made, or an answer that is no list. The Aqua page's List its models.
  """
  @spec models(Context.t(), String.t()) ::
          {:ok, [String.t()]} | {:refused, String.t()} | {:error, String.t()}
  def models(%Context{} = ctx, ref) when is_binary(ref) do
    with :ok <- reader(ctx),
         {:ok, resolved} <- release(ctx, ref) do
      listed(ask_models(ctx, resolved))
    else
      {:error, reason} -> {:error, refusal_text(reason)}
    end
  end

  @typedoc """
  A brain the athanor can connect (`providers/1`): its `provider` (as
  `catalogue/1` names it), its versionless `ref`, which the newest
  installed release answers, the `need` its manifest declares
  (`need_of/1`) — `%{name, kind, qualifier, reason}` with `kind` the
  credential kind (`qualifier` the provider its key is for), or nil for a
  brain that needs nothing — its `state`, `:ready` when an own or shared
  entry fits that need (or it has none) and `:needs_key` when none does,
  `refused`, what its provider said when it last refused that key
  (`heard/5`), nil while it has not, and `shared`, `%{owner, person_daily}` when the first entry that fits is
  a key someone shared with the person.
  """
  @type provider :: %{
          provider: String.t(),
          ref: String.t(),
          need: map() | nil,
          state: :ready | :needs_key | :model_unavailable,
          refused: String.t() | nil,
          shared: %{owner: String.t(), person_daily: non_neg_integer() | nil} | nil
        }

  @doc """
  Every brain the athanor can connect: each of `brains/0` installed
  (`installed/1`), read through the need its manifest declares as
  `t:provider/0`. A brain a key shared with the person fits comes first,
  then the rest by provider. A brain of the list installed later is
  listed on the next read; a reagent the list does not name never is. A
  brain whose need, or the entries that could fit it, cannot be read is
  that brain's `:model_unavailable`. A caller that may not read the
  athanor's entries is `{:error, :forbidden}`; a store that cannot
  answer is `{:error, :unavailable}`.
  """
  @spec providers(Context.t()) :: {:ok, [provider()]} | {:error, :forbidden | :unavailable}
  def providers(%Context{} = ctx) do
    with {:ok, brains} <- offered(ctx) do
      {:ok,
       brains
       |> Enum.map(fn {provider, ref} -> provider(ctx, provider, ref) end)
       |> Enum.sort_by(&{is_nil(&1.shared), &1.provider})}
    end
  end

  @typedoc """
  A key CYFR ships the definition of (`shipped_key/2`): the entry's
  `name`, the one `field` its value is stored under, the `hosts` it may be
  sent to and the provider it is for (`provider_hint`), each as CYFR's
  shipped manifest of that brain declares it.
  """
  @type shipped_key :: %{
          name: String.t(),
          field: String.t(),
          hosts: [String.t(), ...],
          provider_hint: String.t()
        }

  @doc """
  The key of the brain `provider` names (as `providers/1` names it), as
  CYFR's own shipped definition declares it, for a key stored without the
  person typing where it goes: `{:ok, t:shipped_key/0}` only for one of
  `brains/0` whose newest installed release is byte for byte what CYFR
  ships (`Compendium.shipped_manifest/2`), read from the seed and never
  from the athanor's copy, and only where that manifest's required
  credential is an API key CYFR attaches itself, of one field, with
  hosts. Anything else is `:not_shipped`: a brain not of the list, a
  release a person or a program wrote or changed by one byte, one whose
  need is of another shape, or a read that did not answer. The caller
  then leaves the destination to the person, in the Vault's form. Asked
  again at each press: what a page drew is no authority.
  """
  @spec shipped_key(Context.t(), String.t()) :: {:ok, shipped_key()} | :not_shipped
  def shipped_key(%Context{} = ctx, provider) when is_binary(provider) do
    with brain when is_binary(brain) <- Enum.find(@brains, &(provider_key(&1) == provider)),
         :ok <- reader(ctx),
         {:ok, resolved} <- release(ctx, brain),
         {:ok, manifest} <- Compendium.shipped_manifest(ctx, resolved),
         %{kind: "api_key", fields: [field], hosts: [_ | _] = hosts, qualifier: hint} = need
         when is_binary(hint) <-
           manifest
           |> Prima.Manifest.Needs.from_manifest()
           |> Prima.Manifest.Needs.required_credential(),
         false <- Prima.Manifest.Needs.disclose_only?(need) or need.disclose == true,
         %{"name" => name} when is_binary(name) <- manifest do
      {:ok, %{name: name, field: field, hosts: hosts, provider_hint: hint}}
    else
      _not_shipped -> :not_shipped
    end
  end

  def shipped_key(%Context{}, _provider), do: :not_shipped

  defp provider(ctx, provider, ref) do
    unread = %{
      provider: provider,
      ref: ref,
      need: nil,
      state: :model_unavailable,
      refused: nil,
      shared: nil
    }

    with {:ok, resolved} <- release(ctx, ref),
         {:ok, need} <- declared_need(ctx, resolved),
         {:ok, fitting} <- fitting(ctx, need) do
      %{
        unread
        | need: need && Map.take(need, [:name, :kind, :qualifier, :reason]),
          state: fit_state(fitting),
          refused: refused_key(ctx, ref, fitting),
          shared: shared(fitting)
      }
    else
      _unread -> unread
    end
  end

  # The first entry that fits is a share: what the person's brain is
  # likely to run on, said with whose it is.
  defp shared([%{source: "share"} = share | _rest]),
    do: Map.take(share, [:owner, :person_daily])

  defp shared(_own_or_none), do: nil

  # A brain is ready when an own or shared entry fits its need, or it
  # declares none; a key to enter otherwise.
  defp fit_state(:no_need), do: :ready
  defp fit_state([]), do: :needs_key
  defp fit_state([_ | _]), do: :ready

  # The need a brain's run asks a key for
  # (`Prima.Manifest.Needs.required_credential/1`), or nil. Read from the
  # release's stored manifest.
  defp declared_need(ctx, resolved) do
    with {:ok, entry} <- Compendium.inspect_entry(ctx, resolved),
         {:ok, manifest} <- Prima.Manifest.decode_strict(entry["manifest"]) do
      {:ok,
       manifest
       |> Prima.Manifest.Needs.from_manifest()
       |> Prima.Manifest.Needs.required_credential()}
    else
      {:error, {:not_found, _entry}} -> {:error, :not_found}
      _unread -> {:error, :unavailable}
    end
  end

  # The own entries and shares a card of the need's line would offer the
  # person (`Sanctum.Questions.offered_entries/3`): a need the brain reads
  # itself is a `secret` line, one CYFR attaches a `credential` line.
  defp fitting(_ctx, nil), do: {:ok, :no_need}

  defp fitting(ctx, need) do
    kind =
      if Prima.Manifest.Needs.disclose_only?(need) or need.disclose,
        do: :secret,
        else: :credential

    Sanctum.Questions.offered_entries(ctx, need, kind)
  end

  @doc """
  For each agent given (the roster's string-keyed projection: `"name"`,
  `"brain_ref"` and `"program"`), its brain: the installed release its
  brain reference resolves to (`release/2`) and whether it is connected —
  `%{name => t:status/0}`: `{:ready | :needs_key | :needs_model,
  resolved_ref}`, or
  `{:missing | :model_unavailable, brain_ref}` — or, for a brain that is
  a program, how its row stands
  (`t:status/0`). An agent that names no brain has no entry; one that
  names a reagent none of `brains/0` is `:missing`, since nothing else is
  a brain. An agent
  whose map carries its model, as the roster's projection does, and
  names none on a brain whose key is connected reads `:needs_model`,
  never ready: a brain has no default model, so a turn on it would ask
  none. A map that carries no model asks how the brain alone stands. An
  agent, Aqua or a crew member, is ready when its brain is connected,
  since every turn's model call runs on the brain's own manifest, its
  key, network and limits (`Aqua.Loop`), so making a member on a
  connected brain, or choosing it as Aqua's, asks nothing.

  A brain is connected when an own or shared entry fits the need its
  manifest declares, the entries a card of its line would offer
  (`Sanctum.Questions.offered_entries/3`); which one a call uses is the
  person's answer to that card. A brain whose release, need or entries
  could not be read is not one that is missing: it is
  `:model_unavailable`, never a model to install.

  A soul with no key is the one thing that keeps a fresh athanor's Aqua
  silent, so both the Aqua page and the chat's own empty state ask here;
  the crew index (`Aqua.Crew.index/2`) names only the members that read
  ready.
  """
  @spec model_status(Context.t() | nil, [map()]) :: %{String.t() => status()}
  def model_status(nil, _agents), do: %{}

  def model_status(%Context{} = ctx, agents) when is_list(agents) do
    for %{"name" => name} = agent <- agents,
        is_binary(name),
        brain <- List.wrap(brain_of(agent)),
        into: %{} do
      case brain do
        {:program, id} -> {name, program_status(ctx, id)}
        {:reagent, ref} -> {name, modelled(agent, reagent_status(ctx, ref))}
      end
    end
  end

  # A connected brain the agent names no model on is not ready.
  defp modelled(%{"model" => model}, {:ready, brain}) when model in [nil, ""],
    do: {:needs_model, brain}

  defp modelled(_agent, status), do: status

  # The brain an agent names: its program, by the row's name, or its
  # reagent. A file names one at most (`Aqua.Files.Agent.check_brain/1`),
  # and a map that carries no program names its reagent.
  defp brain_of(%{"program" => name}) when is_binary(name) and name != "",
    do: {:program, name}

  defp brain_of(%{"brain_ref" => ref}) when is_binary(ref) and ref != "", do: {:reagent, ref}
  defp brain_of(_agent), do: nil

  # Every status names the program as the agent does: a row of that name
  # that stands unfit, disabled or unread is never one that is missing.
  defp program_status(ctx, name) do
    case program(ctx, name) do
      {:ok, _row} -> {:ready, name}
      {:error, {state, _name}} -> {state, name}
      {:error, :program_missing} -> {:program_missing, name}
      {:error, :unavailable} -> {:model_unavailable, name}
    end
  end

  @doc """
  The program row a program brain's configuration names, by its name,
  unique in the athanor, as it stands now (`standing/1`): what a turn
  resolves once before it pins the row's id, and what every reader of
  an agent's readiness reads. `{:error, :program_missing}` when the
  athanor has no row of that name, which is the one state that offers
  to install it; `{:error, :unavailable}` when the store cannot answer.
  """
  @spec program(Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def program(%Context{} = ctx, name) when is_binary(name),
    do: standing(Arca.ProgramStorage.get(Context.actor(ctx), name))

  @doc """
  The program row a turn pinned, by its id (`Arca.TurnStorage.pin_program/4`),
  as it stands now (`standing/1`): a pinned turn, recovery included, reads
  its row by this and never resolves its agent's program name again, so
  a row replaced under the same name is the next turn's.
  """
  @spec pinned_program(Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def pinned_program(%Context{} = ctx, row_id) when is_binary(row_id),
    do: standing(Arca.ProgramStorage.get_by_id(Context.actor(ctx), row_id))

  # A row a brain runs in: `{:ok, %{row, epoch, name, driver}}` for an
  # enabled program whose talk is brain, with a kept folder and a command
  # that starts with a brain's driver (`Arca.ProgramStorage.driver/1`); else
  # `{:error, {:program_unfit, name}}` for any other row, Aqua's browser
  # and a bare harness among them, `{:error, {:program_disabled, name}}`
  # for a fit one that is disabled, `{:error, :program_missing}` or
  # `{:error, :unavailable}`. The holder checks the row again as it writes
  # (`Opus.Brain`).
  defp standing({:ok, %{talk: "brain", home: "kept"} = row}) do
    case {Arca.ProgramStorage.driver(row), row.enabled} do
      {nil, _enabled} ->
        {:error, {:program_unfit, row.name}}

      {driver, true} ->
        {:ok, %{row: row.id, epoch: row.epoch, name: row.name, driver: driver}}

      {_driver, _disabled} ->
        {:error, {:program_disabled, row.name}}
    end
  end

  defp standing({:ok, row}), do: {:error, {:program_unfit, row.name}}
  defp standing({:error, :not_found}), do: {:error, :program_missing}
  defp standing({:error, _unanswered}), do: {:error, :unavailable}

  # A brain is ready when an own or shared entry fits its need. A
  # reagent none of the list names is missing, as one with no release
  # installed is.
  defp reagent_status(ctx, ref) do
    with {:ok, resolved} <- release(ctx, ref),
         {:ok, need} <- declared_need(ctx, resolved),
         {:ok, fitting} <- fitting(ctx, need) do
      {fit_state(fitting), resolved}
    else
      {:error, :brain_not_found} -> {:missing, ref}
      {:error, :not_found} -> {:missing, ref}
      {:error, _unread} -> {:model_unavailable, ref}
    end
  end
end
