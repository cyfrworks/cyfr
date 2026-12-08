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
      and bound to the key its own grant runs it with, or, for a brain
      that is a program, the program row of its name standing
      (`t:status/0`);
    * `program_listing/2` — what an agent's program lists, by asking it;
      `known_program/2` — what is known of that program, never asking;
    * `providers/1` — every brain the athanor can connect, with what it
      needs and how it stands, which Aqua's setup offers;
    * `models/2` — one brain asked for its models, the answer connecting
      shows.

  Running a brain goes through the gate like any other call, under the
  caller's own plane.
  """

  alias Sanctum.Context

  @typedoc """
  An agent's brain as `model_status/2` reads it. The first five carry the
  release the agent's ref resolves to; `:missing` and `:model_unavailable`
  carry the ref the agent names, whether or not the listing resolved it:

    * `:ready` — its own grant holds what its own plan requires, which
      every crew member's model call on it runs under;
    * `:needs_key` — a key to connect;
    * `:needs_grant` — the person's grant of the brain is all it asks, as
      Aqua's setup reads it (`t:provider/0`): a brain that needs nothing
      else;
    * `:consent_stale` — Aqua only: the crew's grant does not cover the
      tools and hands Aqua names as they stand, changed since it was
      granted. Aqua runs once the person grants it again;
    * `:consent_absent` — Aqua only: the crew's grant was never given,
      or the last of it a removal took; Aqua runs once the person grants
      it;
    * `:consent_revoked` — Aqua only: no grant of the crew's stands and
      the last of it was revoked by its person, as the record of who
      revoked it says (`Opus.ungranted/2`); Aqua runs once the person
      grants it again;
    * `:consent_damaged`, `:consent_unavailable` — the brain's own grant,
      or for Aqua the crew's, is damaged, or the store could not answer
      it, or for Aqua why its grant is absent;
    * `:missing` — the brain is none of `brains/0`, or no release of it
      is installed, or its setup plan answers that the registry holds no
      such entry;
    * `:model_unavailable` — whether the brain is installed could not be
      read, or its setup plan was refused for any other reason, so whether
      it is installed is not known.

  A brain that is a program (the agent's `"program"`, the name of one of
  the athanor's program rows) reads on the row of that name alone, since
  each of its turns is admitted by that turn's own `program.start` step:
  `:ready` when the row stands as a brain's (the athanor's own, a driven
  program with a kept folder whose command starts with a brain's driver,
  enabled), which is signed in when the program says so;
  `:program_unfit` when it is not a program a brain runs in (Aqua's
  browser and a bare harness among them), `:program_disabled` when it is
  turned off, `:program_missing` when the athanor has no row of that
  name, the one state its install is offered in, and `:model_unavailable`
  when the store could not answer; each carries the name the agent names.
  """
  @type status ::
          {:ready
           | :needs_key
           | :needs_grant
           | :consent_stale
           | :consent_absent
           | :consent_revoked
           | :consent_damaged
           | :consent_unavailable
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
  # The crew's one grant, which every member's turn runs under and which
  # names no brain (`Compendium.AgentSource`).
  @grant Prima.AgentRef.soul_ref()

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
  brain's `describe` of that model declares them (`capabilities/5`), read
  as the caller through the catalog like `catalogue/1`'s listing, within
  30 seconds. An agent that names no brain reagent, a program brain's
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
         {:ok, caps} <-
           capabilities(ctx, resolved, model, nil,
             run: &run_as_caller(ctx, resolved, &1),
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
  [%{id, name}], default: default, account: account}}`, the models its
  `model` may name, with the efforts the `effort` option may take on each,
  the access choices its `access` option may take, each named in the
  driver's words, the model the program takes when a start names none
  (nil when its driver named none), and `:signed_in` when this answer said
  so (else nil). A name with no row, or a row that does not
  stand as a brain's, is `program/2`'s refusal, and one whose harness did
  not list them is the holder's (`{:signed_out, sentence}` only where the
  driver read it signed out, `{:refused, sentence}` among the others); a
  turn's context is refused, since only a person at a screen lists.
  """
  @spec program_listing(Context.t(), map()) :: {:ok, Opus.Brain.listed()} | {:error, term()}
  def program_listing(%Context{} = ctx, %{"program" => name}) when is_binary(name) do
    with {:ok, %{row: row_id}} <- program(ctx, name), do: Opus.Brain.models(ctx, row_id)
  end

  @doc """
  What is known of the program `agent` names, at its row's epoch
  (`Opus.Brain.known/3`): whether it is signed in or out, only as its own
  driver said it, what it last listed, the version its last start
  named and its last check. It never asks the program.
  Nothing is known of a name whose row does not stand (`program/2`), or of
  an agent that names no program.
  """
  @spec known_program(Context.t(), map()) :: Opus.Brain.known()
  def known_program(%Context{} = ctx, %{"program" => name}) when is_binary(name) do
    case program(ctx, name) do
      {:ok, %{row: row_id, epoch: epoch}} -> Opus.Brain.known(ctx, row_id, epoch)
      {:error, _not_standing} -> %{account: nil, listing: nil, version: nil, checked: nil}
    end
  end

  def known_program(%Context{}, _agent),
    do: %{account: nil, listing: nil, version: nil, checked: nil}

  # One call of a brain through the catalog as the caller: `{:ok, result}`
  # with the result's JSON form when its run completed, else CYFR's error.
  defp run_as_caller(ctx, resolved, %{"function" => function, "args" => args}) do
    case Aqua.Ops.call_tool("execution", ctx, %{
           "action" => "run",
           "reference" => resolved,
           "function" => function,
           "args" => args
         }) do
      {:ok, answer} -> {:ok, Map.get(answer, :result)}
      {:error, _reason} = error -> error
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
  (`installed/1`), at its newest release, asked for `models` through the
  catalog, so consent applies to what runs. A brain whose setup plan
  (`entry.setup_plan`, as `model_status/2` reads it) leaves a key, a
  program or its grant to connect is not run, and no run, failed or
  otherwise, is recorded for it. It is listed under `errors` with
  `:connection_not_granted`'s sentence, the one its run is refused with.
  Any other plan, or a plan that cannot be read, runs the listing, whose
  own refusal is the brain's row.

  Returns `{:ok, %{"models" => %{provider => [id]}, "refs" => %{provider
  => brain}, "errors" => %{provider => message}, "refused" => %{provider
  => message}}}`: `refused` holds a provider that declined (`models/2`),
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

  # A listing opened on every pane mount runs nothing for a brain
  # still waiting on its key, program or grant: such a run could only
  # fail, and a failed run stands as something waiting on the person
  # (`Cyfr.Providers.Attention`).
  defp list_models(ctx, ref) do
    case to_connect(ctx, ref) do
      nil -> ask_models(ctx, ref)
      sentence -> {:error, sentence}
    end
  end

  # What the brain's own consent leaves the person to connect, as the
  # sentence its row shows, or nil to run it: a damaged consent, one the
  # store could not answer, or a plan that could not be read is no setup
  # the person can make, and runs as it always has.
  defp to_connect(ctx, ref) do
    case Aqua.Ops.call_tool("entry", ctx, %{"action" => "setup_plan", "reference" => ref}) do
      {:ok, %{ready: false} = plan} ->
        case unready(plan, ref) do
          {:connect, _} -> refusal_text(:connection_not_granted)
          _no_setup -> nil
        end

      _ready_or_unread ->
        nil
    end
  end

  defp ask_models(ctx, ref) do
    case release(ctx, ref) do
      {:ok, resolved} -> listed(run_as_caller(ctx, resolved, Aqua.ModelChat.models()))
      {:error, reason} -> {:error, refusal_text(reason)}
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
  for a name, through the catalog as the caller, whatever its setup
  reads: `{:ok, ids}`; `{:refused, sentence}` with the provider's own
  words when it declined, as a key it does not take declines; or
  `{:error, sentence}` when it listed nothing and declined nothing: a
  brain not installed, a run that broke or was never made, or an answer
  that is no list. What connecting a brain shows.
  """
  @spec models(Context.t(), String.t()) ::
          {:ok, [String.t()]} | {:refused, String.t()} | {:error, String.t()}
  def models(%Context{} = ctx, ref) when is_binary(ref), do: ask_models(ctx, ref)

  @typedoc """
  A brain the athanor can connect (`providers/1`): its `provider` (as
  `catalogue/1` names it), its versionless `ref`, which the newest
  installed release answers, the `need`
  connecting it meets — the first required one, `%{name, kind, qualifier,
  reason}` with `kind` the credential kind (`qualifier` the provider its
  key is for), or nil for a brain that needs nothing — its `state` as its
  own consent reads it (`:needs_grant` for a brain never granted, or whose
  grant was revoked, that needs nothing else of the person: no required
  need), and `shared`, `%{owner, person_daily}`
  when what binds it is a key someone shared with the person.
  """
  @type provider :: %{
          provider: String.t(),
          ref: String.t(),
          need: map() | nil,
          state:
            :ready
            | :needs_grant
            | :needs_key
            | :consent_damaged
            | :consent_unavailable
            | :model_unavailable,
          shared: %{owner: String.t(), person_daily: non_neg_integer() | nil} | nil
        }

  @doc """
  Every brain the athanor can connect: each of `brains/0` installed
  (`installed/1`), read through its setup plan (`entry.setup_plan`) as
  `t:provider/0`. A brain bound to a key shared with the person comes
  first, then the rest by provider. A brain of the list installed later
  is listed on the next read; a reagent the list does not name never is.
  A setup plan that cannot be read is that brain's `:model_unavailable`;
  the shares offered to the person that cannot be read leave `shared` nil.
  A caller that may not read the athanor's entries is
  `{:error, :forbidden}`; a store that cannot answer is
  `{:error, :unavailable}`.
  """
  @spec providers(Context.t()) :: {:ok, [provider()]} | {:error, :forbidden | :unavailable}
  def providers(%Context{} = ctx) do
    with {:ok, brains} <- offered(ctx) do
      shares = offered_shares(ctx)

      {:ok,
       brains
       |> Enum.map(fn {provider, ref} -> provider(ctx, provider, ref, shares) end)
       |> Enum.sort_by(&{is_nil(&1.shared), &1.provider})}
    end
  end

  defp provider(ctx, provider, ref, shares) do
    case Aqua.Ops.call_tool("entry", ctx, %{"action" => "setup_plan", "reference" => ref}) do
      {:ok, plan} ->
        %{
          provider: provider,
          ref: ref,
          need: need_of(plan),
          state: plan_state(plan, ref),
          shared: shared(plan, shares)
        }

      {:error, _unread} ->
        %{provider: provider, ref: ref, need: nil, state: :model_unavailable, shared: nil}
    end
  end

  defp need_of(plan) do
    case for(need <- plan[:needs] || [], need[:required] != false, do: need) do
      [need | _] -> Map.take(need, [:name, :kind, :qualifier, :reason])
      [] -> nil
    end
  end

  defp plan_state(%{ready: true}, _ref), do: :ready

  defp plan_state(plan, ref) do
    case unready(plan, ref) do
      {:connect, _} -> connect_state(plan)
      {state, _} -> state
    end
  end

  # A brain with no grant to stand on, never made or revoked, and no
  # required need: the person's grant is all it asks, so no key is offered.
  # A required need already met before a revocation is not told apart
  # here, since an ungranted plan carries no binding to read it from.
  defp grant_only?(plan),
    do: head_state(plan) in ["missing", "revoked"] and is_nil(need_of(plan))

  # A bound need whose binding is a share offered to the person: the share
  # the setup plan names is the one the person's consent holds.
  defp shared(plan, shares) do
    Enum.find_value(get_in(plan, [:consent, :needs]) || [], fn
      %{entry_id: id, satisfied: true} when is_map_key(shares, id) ->
        Map.take(shares[id], [:owner, :person_daily])

      _other ->
        nil
    end)
  end

  defp offered_shares(ctx) do
    case Aqua.Ops.call_tool("share", ctx, %{"action" => "offered"}) do
      {:ok, %{shares: shares}} -> Map.new(shares, &{&1.id, &1})
      _unread -> %{}
    end
  end

  @doc """
  For each agent given (the roster's string-keyed projection: `"name"`,
  `"brain_ref"` and `"program"`), its brain: the installed release its
  brain reference resolves to (`release/2`) and whether it is connected —
  `%{name => t:status/0}`: `{:ready | :needs_key | :needs_grant |
  :consent_stale | :consent_damaged | :consent_unavailable,
  resolved_ref}`, or `{:missing | :model_unavailable,
  brain_ref}` — or, for a brain that is a program, how its row stands
  (`t:status/0`). An agent that names no brain has no entry; one that
  names a reagent none of `brains/0` is `:missing`, since nothing else is
  a brain. An agent
  whose map carries its model, as the roster's projection does, and
  names none on a brain whose key is connected reads `:needs_model`,
  never ready: a brain has no default model, so a turn on it would ask
  none. A map that carries no model asks how the brain alone stands. A crew
  member holds no consent of its own: it is ready when its brain is
  connected, since every turn's model call runs under the brain's own
  grant, its key, network and limits (`Aqua.Loop`), so making a member
  on a connected brain, or choosing it as Aqua's, asks nothing.

  A brain is connected on a bound need of either kind: a key the
  brain's requests carry, or a program row whose folder it runs its
  program in (`Sanctum.Mount`), as the setup plan reads it. The brain's
  own grant that is damaged, or that the store could not answer, is
  `:consent_damaged` or `:consent_unavailable`, never a key to connect
  over a consent that exists. The crew's grant names no brain: it is
  read once, for Aqua alone, as a turn loads it, and where it does not
  load Aqua reads why (`Aqua.ConsentStatus.classify_refusal/1`: a stale
  grant is `:consent_stale`, a grant to give again, one never given or
  taken by a removal `:consent_absent`, a grant to give, one its person
  revoked `:consent_revoked`, a grant to give again, as the loop reads
  it (`Opus.ungranted/2`), and damage or an outage as
  above), on a program brain as on a reagent, which is said once, on
  Aqua, and never on a member. A brain whose release could not be read
  is not one that is missing, and a setup plan refused for any reason
  but the entry's absence (`{:not_found, _}`) is not an absence: each is
  `:model_unavailable`, never a model to install.

  A soul with no key is the one thing that keeps a fresh athanor's Aqua
  silent, so both the Aqua page and the chat's own empty state ask here;
  the crew index (`Aqua.Crew.index/2`) names only the members that read
  ready.
  """
  @spec model_status(Context.t() | nil, [map()]) :: %{String.t() => status()}
  def model_status(nil, _agents), do: %{}

  def model_status(%Context{} = ctx, agents) when is_list(agents) do
    statuses =
      for %{"name" => name} = agent <- agents,
          is_binary(name),
          brain <- List.wrap(brain_of(agent)),
          into: %{} do
        case brain do
          {:program, id} ->
            {name, soul_brain(name, program_status(ctx, id))}

          {:reagent, ref} ->
            {name, soul_brain(name, modelled(agent, reagent_status(ctx, ref)))}
        end
      end

    # The crew's one grant, loaded once, and only after Aqua's brain has
    # read ready, as a turn reaches the grant after its brain.
    grant =
      if Enum.any?(statuses, &match?({_name, {:soul_ready, _}}, &1)),
        do: Opus.authority_for(ctx, :default, @grant)

    Map.new(statuses, fn
      {name, {:soul_ready, brain}} -> {name, granted(ctx, grant, brain)}
      settled -> settled
    end)
  end

  # A connected brain the agent names no model on is not ready.
  defp modelled(%{"model" => model}, {:ready, brain}) when model in [nil, ""],
    do: {:needs_model, brain}

  defp modelled(_agent, status), do: status

  # Aqua on a brain that reads ready: the crew's grant is Aqua's, whatever
  # brain its member runs on, so it is read too. A crew member's brain
  # reads on its own setup alone.
  defp soul_brain(name, {:ready, brain}) do
    if Prima.AgentRef.soul?(name), do: {:soul_ready, brain}, else: {:ready, brain}
  end

  defp soul_brain(_name, status), do: status

  # No brain is an edge of the grant: Aqua is ready when the grant loads,
  # and otherwise reads the grant's own state (`soul_grant/2`).
  defp granted(_ctx, {:ok, _authority}, brain), do: {:ready, brain}
  defp granted(ctx, {:error, reason}, brain), do: soul_grant(ctx, reason, brain)

  # Why the crew's grant did not load, as Aqua reads it whatever brain its
  # member runs on, through `Aqua.ConsentStatus.classify_refusal/1`: stale,
  # absent, damaged, or unread. An absent grant its person revoked reads
  # so, from the record of who revoked it, as a turn refused for it reads
  # it (`Opus.ungranted/2`, `Aqua.Loop`); one never given or taken by a
  # removal is absent, and one whose record could not be read is one the
  # store could not answer. A context that
  # names no athanor (`:forbidden`) cannot read the grant at all, so it
  # reads as one the store could not answer, never as one to give.
  defp soul_grant(ctx, reason, brain) do
    case Aqua.ConsentStatus.classify_refusal(reason) do
      {:ok, :stale} -> {:consent_stale, brain}
      {:ok, :absent} -> absent(ctx, brain)
      {:error, :corrupt} -> {:consent_damaged, brain}
      {:error, _unread_or_forbidden} -> {:consent_unavailable, brain}
    end
  end

  defp absent(ctx, brain) do
    case Opus.ungranted(ctx, @grant) do
      {:ok, :revoked} -> {:consent_revoked, brain}
      {:ok, :no_grant} -> {:consent_absent, brain}
      {:error, _unanswered} -> {:consent_unavailable, brain}
    end
  end

  # The brain an agent names: its program, by the row's name, or its
  # reagent. A file names one at most (`Compendium.AquaAgent.check_brain/1`),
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
  unique in the athanor, as it stands now (`suited/1`): what a turn
  resolves once before it pins the row's id, and what every reader of
  an agent's readiness reads. `{:error, :program_missing}` when the
  athanor has no row of that name, which is the one state that offers
  to install it; `{:error, :unavailable}` when the store cannot answer.
  """
  @spec program(Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def program(%Context{} = ctx, name) when is_binary(name),
    do: suited(Arca.McpServerStorage.get(Context.actor(ctx), name))

  @doc """
  The program row a turn pinned, by its id (`Arca.TurnStorage.pin_program/4`),
  as it stands now (`suited/1`): a pinned turn, recovery included, reads
  its row by this and never resolves its agent's program name again, so
  a row replaced under the same name is the next turn's.
  """
  @spec pinned_program(Context.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def pinned_program(%Context{} = ctx, row_id) when is_binary(row_id),
    do: suited(Arca.McpServerStorage.get_by_id(Context.actor(ctx), row_id))

  # A row a brain runs in: `{:ok, %{row, epoch, name, driver}}` for an
  # enabled driven program with a kept folder whose command starts with a
  # brain's driver (`Arca.McpServerStorage.driver/1`); else
  # `{:error, {:program_unfit, name}}` for any other row, Aqua's browser
  # and a bare harness among them, `{:error, {:program_disabled, name}}`
  # for a fit one that is disabled, `{:error, :program_missing}` or
  # `{:error, :unavailable}`. The holder checks the row again as it writes
  # (`Opus.Brain`).
  defp suited({:ok, %{transport: "program", mark: "driven", home: "kept"} = row}) do
    case {Arca.McpServerStorage.driver(row), row.enabled} do
      {nil, _enabled} ->
        {:error, {:program_unfit, row.name}}

      {driver, true} ->
        {:ok, %{row: row.id, epoch: row.epoch, name: row.name, driver: driver}}

      {_driver, _disabled} ->
        {:error, {:program_disabled, row.name}}
    end
  end

  defp suited({:ok, row}), do: {:error, {:program_unfit, row.name}}
  defp suited({:error, :not_found}), do: {:error, :program_missing}
  defp suited({:error, _unanswered}), do: {:error, :unavailable}

  # A brain is ready when its own profile binds what it needs: the grant
  # every member's model call on it runs under. A reagent none of the
  # list names is missing, as one with no release installed is.
  defp reagent_status(ctx, ref) do
    case release(ctx, ref) do
      {:ok, resolved} -> planned_status(ctx, ref, resolved)
      {:error, :brain_not_found} -> {:missing, ref}
      {:error, :unavailable} -> {:model_unavailable, ref}
    end
  end

  # The setup plan's refusal is classed on its typed reason: the
  # registry's answer that it holds no such entry is an absence, and
  # every other refusal (a store that could not answer, which the
  # Compendium answers as a sentence, a damaged row, a timeout, a
  # forbidden call, anything else) leaves whether it is installed unknown.
  # A brain whose own plan reads ready is ready: every turn's model call
  # runs under that grant.
  defp planned_status(ctx, ref, resolved) do
    case Aqua.Ops.call_tool("entry", ctx, %{
           "action" => "setup_plan",
           "reference" => resolved
         }) do
      {:ok, plan} ->
        case plan_state(plan, resolved) do
          :ready -> {:ready, resolved}
          state -> {state, resolved}
        end

      {:error, {:not_found, _entry}} ->
        {:missing, ref}

      {:error, _refused} ->
        {:model_unavailable, ref}
    end
  end

  # A plan that is not ready because the model's own consent is damaged,
  # or the store could not answer it, is nothing to connect: connecting
  # cannot repair a consent that exists. A head never granted, or no
  # profile, is `:connect`, which `connect_state/2` names.
  defp unready(plan, resolved) do
    case head_state(plan) do
      "damaged" -> {:consent_damaged, resolved}
      "unavailable" -> {:consent_unavailable, resolved}
      _missing_or_ungranted -> {:connect, resolved}
    end
  end

  # What connecting a brain asks of the person, the one rule Aqua's setup
  # and every agent's status read: its grant alone (`grant_only?/1`), else
  # a key.
  defp connect_state(plan), do: if(grant_only?(plan), do: :needs_grant, else: :needs_key)

  defp head_state(%{consent: %{head_state: state}}), do: state
  defp head_state(_plan), do: nil
end
