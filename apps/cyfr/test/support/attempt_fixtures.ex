# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.AttemptFixtures do
  @moduledoc """
  A real execution attempt reached through host calls: an admitted row, its
  `Opus.Attempt` open with the calling process as its waiter, a
  signed assignment, and a runner attached through
  `Opus.Host.call/2`.

  The attached map carries what a runner's client needs (the attempt's
  `athanor_id`, `execution_id`, `attempt`, `fence`, `generation` and
  `service`, the `boot` and `runner` presenting its calls, the `member`
  its assignment was issued by and every call is addressed to, the
  attempt's `keys` as `Opus.Keys.attempt_keys/2` answers them and
  its `call_key`)
  together with the row's `record`, its `close` state, the attempt `pid`,
  the `ctx`, `authority` and `entry_ref` it runs under, its `input`,
  the signed `assignment`, the `secrets` attach answered and the `grant`
  the row was admitted under (`Sanctum.ExecutionStanding.capture/1` of
  `ctx`, as a root's admission reads it).

  Its athanor, execution and attempt are the CYFR's own ids, as its file
  holds them, and `instance` the CYFR's opening; `header/3`, `delta/2`,
  `outcome/3` and `wire/2` put them as the worker is sent them
  (`Prima.Instance.Wire`), each naming its CYFR.
  """

  import ExUnit.Assertions

  alias Prima.Authority
  alias Prima.Authority.Blob.Edge
  alias Opus.{Assignments, Attempt, Close, Keys, Record}
  alias Prima.Instance.Wire

  @doc """
  Admit, open, sign and attach. Options:

  - `:ctx` — the admission context, required: the root records its origin
    (`Sanctum.TestContext.via/2` names the admission path a case models),
    and there is no default origin;
  - `:authority` — default `Prima.Authority.zero/0`;
  - `:vault` — attributes of a vault entry to create
    (`Sanctum.Vault.create/2`); the authority's edge is bound to it and
    pinned to an active profile, so attach unseals its fields. The entry
    is disclosed, since the attach reads it, and goes to the fixture's
    destination unless the attributes name `:destination` and
    `:disclose` of their own;
  - `:entry_ref` — default a reference of its own, so no two fixtures
    share a rate bucket;
  - `:limits` — the node's limits (default the authority's);
  - `:stream_id` — the stream its events go on (default the execution's);
  - `:runner` — the attaching runner's id (default a fresh one);
  - `:service_id` — the worker service the attempt is dispatched to: the
    row's, the assignment's and the one its keys are bound to (default
    `"wrk_fixture"`);
  - `:boot_id` — the boot of that worker service: the row's and the
    assignment's, which every host call presents (default this boot's id);
  - `:timeout_ms` — the run's timeout, from which its subtree deadline is
    set (default 60 s);
  - `:worker` — the worker service's endpoint (`t:Prima.WorkerAPI.endpoint/0`)
    the attempt kills its runner through (default `unreachable_worker/1`
    of `:service_id`);
  - `:digest` — the digest of the reagent's artifact, in the assignment
    and the attempt (default the digest of the reference's own bytes);
  - `:input` — the call document the row is admitted with (`Prima.Call`,
    default `%{"function" => "api#run", "args" => %{}}`), whose
    `function` the row records;
  - `:declared_needs` and `:activation_digest` — the resolver's transition
    inputs its guest's children are stepped with (default `[]` and none);
  - `:release_digest` — the release admission selected the artifact from,
    which the run's questions are bound to (default none);
  - `:reservation` — `true` to admit the row with the invocation
    reservation its authority's budget names, as a root is admitted;
  - `:attach` — `false` to stop before attaching.
  """
  @spec attached!(keyword()) :: map()
  def attached!(opts \\ []) do
    ctx =
      Keyword.get(opts, :ctx) ||
        raise ArgumentError,
              "attached!/1 needs :ctx, a context naming the admission path its root " <>
                "was started through (Sanctum.TestContext.via/2)"

    {authority, entry} = authority(ctx, opts)

    entry_ref =
      Keyword.get_lazy(opts, :entry_ref, fn ->
        "r:local.attempt-fixture-#{System.unique_integer([:positive])}:0.1.0"
      end)

    limits = Keyword.get_lazy(opts, :limits, fn -> Authority.limits(authority) end)
    digest = Keyword.get_lazy(opts, :digest, fn -> Prima.Digest.sha256(entry_ref) end)
    input = Keyword.get(opts, :input, %{"function" => "api#run", "args" => %{}})
    {:ok, grant} = Sanctum.ExecutionStanding.capture(ctx)

    record = Record.new(ctx, entry_ref, input, function: input["function"])

    service_id = Keyword.get(opts, :service_id, "wrk_fixture")
    boot_id = Keyword.get_lazy(opts, :boot_id, &Arca.Test.SuiteBoot.activation/0)
    timeout_ms = Keyword.get(opts, :timeout_ms, 60_000)
    deadline = System.system_time(:millisecond) + timeout_ms
    admission = [grant: grant, retention_class: Record.default_retention_class(ctx)]

    :ok =
      Record.write_started(ctx, record,
        grant: grant,
        reservation: reservation(authority, opts),
        service_id: service_id,
        boot_id: boot_id
      )

    close = %Close{ctx: ctx, record: record, admission: admission, limits: limits, started: true}

    {:ok, pid} =
      Attempt.open(
        execution_id: record.id,
        attempt: record.attempt,
        ctx: ctx,
        authority: authority,
        entry_ref: entry_ref,
        limits: limits,
        close: close,
        stream_id: Keyword.get(opts, :stream_id, record.id),
        declared_needs: Keyword.get(opts, :declared_needs, []),
        connection: Keyword.get(opts, :connection),
        activation_digest: Keyword.get(opts, :activation_digest),
        service_id: service_id,
        boot_id: boot_id,
        activation: Keyword.get(opts, :activation, Arca.Test.SuiteBoot.activation()),
        deadline: deadline,
        worker: Keyword.get_lazy(opts, :worker, fn -> unreachable_worker(service_id) end),
        digest: digest,
        release_digest: Keyword.get(opts, :release_digest),
        grant: grant
      )

    {:ok, issued} =
      Assignments.issue(%{
        ctx: ctx,
        record: record,
        authority: authority,
        reagent: %{
          ref: entry_ref,
          digest: digest,
          declared_needs: Keyword.get(opts, :declared_needs, []),
          activation_digest: Keyword.get(opts, :activation_digest)
        },
        input: input,
        timeout_ms: timeout_ms,
        deadline: deadline,
        step: nil,
        service: service_id,
        boot: boot_id
      })

    fixture =
      Map.merge(issued.attempt_keys.attempt, %{
        athanor_id: record.athanor_id,
        execution_id: record.id,
        attempt: record.attempt,
        instance: ctx.instance,
        boot: boot_id,
        member: Keys.member(ctx.instance),
        deadline: deadline,
        runner: Keyword.get_lazy(opts, :runner, fn -> Prima.UUID7.generate_id("runner") end),
        keys: issued.attempt_keys,
        call_key: issued.attempt_keys.call,
        assignment: issued.assignment,
        record: record,
        close: close,
        pid: pid,
        ctx: ctx,
        authority: authority,
        entry_ref: entry_ref,
        entry: entry,
        input: input,
        grant: grant,
        secrets: nil
      })

    if Keyword.get(opts, :attach, true) do
      assert %{"ok" => secrets} = call(fixture, "attach", %{"assignment" => fixture.assignment})
      %{fixture | secrets: secrets}
    else
      fixture
    end
  end

  @doc """
  The endpoint (`t:Prima.WorkerAPI.endpoint/0`) of the worker service
  `service_id` at an address nothing answers at: a kill sent there is
  refused unavailable, so an attempt whose waiter exits counts no unreaped
  kill and lapses its row (`Opus.Attempt`).
  """
  @spec unreachable_worker(String.t()) :: Prima.WorkerAPI.endpoint()
  def unreachable_worker(service_id) when is_binary(service_id),
    do: %{id: service_id, url: "http://127.0.0.1:9", reagents: nil}

  @doc """
  The grant options (`Arca.ExecutionStanding`) a test admits a root in
  `athanor_id` under: the athanor's standing read now
  (`Sanctum.ExecutionStanding.capture/1`), checked as admission checks it.
  """
  @spec standing(String.t()) :: keyword()
  def standing(athanor_id) when is_binary(athanor_id),
    do: [
      grant: grant(athanor_id),
      verify: &Sanctum.ExecutionStanding.verify(Arca.Test.SuiteBoot.instance(), &1)
    ]

  @doc "The grant of `athanor_id` as a root's admission reads it now."
  @spec grant(String.t()) :: Prima.ExecutionGrant.t()
  def grant(athanor_id) when is_binary(athanor_id) do
    {:ok, grant} =
      Sanctum.ExecutionStanding.capture(
        Sanctum.Context.internal(Arca.Test.SuiteBoot.instance(),
          athanor_id: athanor_id,
          scope: :athanor
        )
      )

    grant
  end

  @doc """
  The grant options a test writes an admitted execution under: the stamp
  its attempt stores, which must still stand.
  """
  @spec stored() :: keyword()
  def stored,
    do: [
      grant: :stored,
      verify: &Sanctum.ExecutionStanding.verify(Arca.Test.SuiteBoot.instance(), &1)
    ]

  @doc """
  The host-stamped lineage of an in-chain call from a real execution: a
  root admitted in `ctx`'s athanor under its standing grant and with its
  origin, answered as `Sanctum.Gate.call_in_chain/5`'s `:lineage` — the
  execution as parent and root, and the attempt that owns it — with
  `extra` merged in. An in-chain call is admitted only under such an
  attempt. `extra[:authority]`, which is not merged, is the authority the
  chain calls under: the root holds its budget's reservation, as every
  root does, so each call it makes is charged to it; a reservation an
  earlier root of the test holds for that budget stays the one charged.
  """
  @spec lineage!(Sanctum.Context.t(), map()) :: map()
  def lineage!(ctx, extra \\ %{}) do
    {authority, extra} = Map.pop(extra, :authority)

    record =
      Record.new(ctx, "r:local.lineage-fixture:0.1.0", %{"function" => "api#run", "args" => %{}},
        function: "api#run"
      )

    reservation =
      case authority do
        %Authority{budget: %Authority.Budget{id: id, cap: cap}} ->
          if Arca.BudgetReservations.lookup(Sanctum.Context.actor(ctx), id) == nil,
            do: %{budget_id: id, cap: cap}

        nil ->
          nil
      end

    :ok = Record.write_started(ctx, record, reservation: reservation)

    Map.merge(
      %{parent_execution_id: record.id, root_execution_id: record.id, attempt: record.attempt},
      extra
    )
  end

  @doc """
  Sign and send one host call for `fixture`'s attempt, answering the decoded
  JSON, or `:unanswered` for a call `Opus.Host` gives no answer. Options
  override the header's fields (`:runner`, `:boot`, `:nonce`, `:ts`,
  `:generation`, `:member`, `:fence`, `:service`) or the `:call_key` it is
  signed with (default the fixture's); `:body` sends that exact body.
  """
  @spec call(map(), String.t(), map(), keyword()) :: map() | :unanswered
  def call(fixture, op, args, opts \\ []) do
    body = Keyword.get_lazy(opts, :body, fn -> body(op, args) end)

    case fixture |> header(body, opts) |> Opus.Host.call(body) do
      :unanswered -> :unanswered
      json -> Jason.decode!(json)
    end
  end

  @doc "The JSON body of a host call of `op` with `args`."
  @spec body(String.t(), map()) :: String.t()
  def body(op, args), do: Jason.encode!(%{"v" => 4, "op" => op, "args" => args})

  @doc "A signed header for `body` on `fixture`'s attempt; options as `call/4`'s."
  @spec header(map(), String.t(), keyword()) :: String.t()
  def header(fixture, body, opts \\ []) do
    key = Keyword.get(opts, :call_key, fixture.call_key)
    {:ok, header} = Prima.WorkerAuth.host_call_header(key, sent(fixture, opts), body)
    header
  end

  @doc """
  The fields a host call's header carries for `fixture`'s attempt, as its
  runner sends them, each id naming its CYFR; options as `call/4`'s.
  """
  @spec sent(map(), keyword()) :: Prima.WorkerAuth.host_call()
  def sent(fixture, opts \\ []) do
    %{
      athanor_id: wire(fixture, fixture.athanor_id),
      execution_id: wire(fixture, fixture.execution_id),
      attempt: wire(fixture, fixture.attempt),
      fence: Keyword.get(opts, :fence, fixture.fence),
      generation: Keyword.get(opts, :generation, fixture.generation),
      service: Keyword.get(opts, :service, fixture.service),
      boot: Keyword.get(opts, :boot, fixture.boot),
      runner: Keyword.get(opts, :runner, fixture.runner),
      member: Keyword.get(opts, :member, fixture.member),
      ts: Keyword.get_lazy(opts, :ts, fn -> System.system_time(:millisecond) end),
      nonce: Keyword.get_lazy(opts, :nonce, &nonce/0)
    }
  end

  @doc "The verified header fields a host call of `fixture`'s runner carries."
  @spec caller(map()) :: Prima.WorkerAuth.host_call()
  def caller(fixture) do
    fixture
    |> Map.take([
      :athanor_id,
      :execution_id,
      :attempt,
      :fence,
      :generation,
      :service,
      :boot,
      :runner,
      :member
    ])
    |> Map.merge(%{
      ts: System.system_time(:millisecond),
      nonce: nonce(),
      # The CYFR the host listener admits a call into, as it puts it on the
      # caller it hands a handler (`Opus.Host`): the fixture's.
      instance: fixture.instance
    })
  end

  @doc "`id`, an athanor, execution or attempt id of `fixture`'s CYFR, as the worker is sent it."
  @spec wire(map(), String.t()) :: String.t()
  def wire(fixture, id), do: Wire.encode(fixture.instance, id)

  @doc """
  The keys of `fixture`'s attempt with `changes` to its fence, generation,
  service or ids (local ids, as the fixture's), as `Opus.Keys` derives
  them for its opening.
  """
  @spec attempt_keys(map(), map()) :: Prima.WorkerAuth.attempt_keys()
  def attempt_keys(fixture, changes \\ %{}) do
    {:ok, keys} =
      Keys.attempt_keys(
        fixture.instance,
        fixture
        |> Map.take([:athanor_id, :execution_id, :attempt, :fence, :generation, :service])
        |> Map.merge(changes)
      )

    keys
  end

  @doc """
  The host-call fields of the attempt that currently owns `execution_id`,
  as its claimant presents them: usable with `call/4` from a process that
  holds no client, such as a telemetry handler inside a run. An attempt the
  control plane holds itself was dispatched to no worker service; its
  fields name the placeholder service `wrk_none`, which no row matches, so
  every call made with them is lost.
  """
  @spec current!(String.t(), String.t()) :: map()
  def current!(athanor_id, execution_id) do
    %{attempt: _} =
      row =
      Arca.ExecutionAttempts.current(
        Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), athanor_id),
        execution_id
      )

    instance = Arca.Test.SuiteBoot.instance()
    {:ok, generation} = Keys.generation(instance)

    {:ok, keys} =
      Keys.attempt_keys(instance, %{
        athanor_id: athanor_id,
        execution_id: execution_id,
        attempt: row.attempt,
        fence: row.fence,
        generation: generation,
        service: row.service_id || "wrk_none"
      })

    Map.merge(keys.attempt, %{
      athanor_id: athanor_id,
      execution_id: execution_id,
      attempt: row.attempt,
      instance: instance,
      boot: row.boot_id,
      member: Keys.member(instance),
      runner: row.claimed_by,
      keys: keys,
      call_key: keys.call
    })
  end

  @doc "A delta of `event` (JSON text) naming `fixture`'s attempt, as its wire map."
  @spec delta(map(), String.t()) :: map()
  def delta(fixture, event) do
    %{
      "execution_id" => wire(fixture, fixture.execution_id),
      "attempt" => wire(fixture, fixture.attempt),
      "fence" => fixture.fence,
      "event" => event
    }
  end

  @doc """
  An outcome wire map naming `fixture`'s attempt, its `uncertain` posts
  none unless `fields` names them, as a runner always sends the member.
  """
  @spec outcome(map(), String.t(), map()) :: map()
  def outcome(fixture, status, fields) do
    %{"uncertain" => []}
    |> Map.merge(fields)
    |> Map.merge(%{
      "execution_id" => wire(fixture, fixture.execution_id),
      "attempt" => wire(fixture, fixture.attempt),
      "fence" => fixture.fence,
      "status" => status
    })
  end

  defp nonce, do: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

  defp reservation(%Authority{budget: %Authority.Budget{id: id, cap: cap}}, opts) do
    if Keyword.get(opts, :reservation, false), do: %{budget_id: id, cap: cap}
  end

  defp authority(ctx, opts) do
    authority = Keyword.get(opts, :authority, Authority.zero())

    case Keyword.get(opts, :vault) do
      nil -> {authority, nil}
      %{} = attrs -> vault_authority!(ctx, attrs, authority)
    end
  end

  @doc """
  `authority` with its edge bound to a new vault entry made from `attrs` in
  `ctx`'s athanor, and pinned to an active profile at its head consent, so
  an attach unseals the entry. The entry is created disclosed, to the
  consent fixture's destination (`Sanctum.Test.ConsentFixtures`), unless
  `attrs` name `:disclose` and `:destination`; the bound resource carries
  the entry's scope, destination and the binding's key, as a consent's
  does. The head is a revision written through
  `Arca.ConsentStorage.insert_revision/4` with the binding's
  `consent_vault_refs` row at its key, `standing` unless `attrs` name a
  `:lifetime` (`:once`, or `{:until, %DateTime{}}`), so a use is held to
  that row as a committed consent's is. Answers the authority and the
  entry.
  """
  @spec vault_authority!(Sanctum.Context.t(), map(), Authority.t()) ::
          {Authority.t(), Arca.Schemas.VaultEntry.t()}
  def vault_authority!(ctx, attrs, authority \\ Authority.zero()) do
    # The edge names what a consent would: the entry's fields, each read as
    # itself, and for an OAuth entry its scopes (a fixture scope when the attrs name none).
    # `:projection` in `attrs` replaces it whole. An OAuth entry names the
    # provider it dispenses for: `google`, as the fixtures' dispenses ask,
    # whose preset holds its endpoints, when the attrs name none.
    {explicit, attrs} = Map.pop(attrs, :projection, :derived)
    {lifetime, attrs} = Map.pop(attrs, :lifetime, :standing)

    attrs =
      if Map.get(attrs, :kind) == "oauth",
        do:
          attrs
          |> Map.put_new(:oauth_scopes, ["fixture.scope"])
          |> Map.put_new(:provider_hint, "google"),
        else: attrs

    projection =
      case explicit do
        :derived ->
          %{
            fields: attrs |> Map.get(:fields, %{}) |> Map.new(fn {name, _} -> {name, name} end),
            scopes: attrs |> Map.get(:oauth_scopes, []) |> Enum.sort()
          }

        given ->
          given
      end

    params =
      attrs
      |> Map.put_new(:name, "attempt-fixture-#{System.unique_integer([:positive])}")
      |> Map.put_new(:destination, Sanctum.Test.ConsentFixtures.fixture_destination())
      |> Map.put_new(:disclose, true)

    # Entering the credential is a sensitive change, confirmed as its
    # person confirms it (`Sanctum.TestContext.confirmed/3`).
    entering =
      Sanctum.TestContext.confirmed(ctx, :credential_entry, %{
        operation: "vault.create",
        arguments: params,
        resource: params.name
      })

    {:ok, view} = Sanctum.Vault.create(entering, params)

    {:ok, entry} = Arca.VaultStorage.get(Sanctum.Context.actor(ctx), view.id)
    {:ok, digest} = Sanctum.VaultReader.binding_digest(entry)
    source = "r:local.attempt-fixture"

    binding_key =
      Prima.Authority.Blob.binding_key(source, Prima.Authority.Blob.ingress_key(), nil)

    {:ok, profile} =
      Arca.Test.Writers.put_profile(%{
        athanor_id: ctx.athanor_id,
        source_ref: source,
        kind: "owner",
        label: "fixture-#{System.unique_integer([:positive])}",
        status: "active"
      })

    consent_id =
      head!(ctx, profile.id, source, %{
        binding_key: binding_key,
        vault_entry_id: entry.id,
        binding_digest: digest,
        lifetime: lifetime
      })

    {:ok, destination} = entry.destination |> Jason.decode!() |> Prima.Destination.from_map()

    vault = %{
      entry_id: entry.id,
      binding_digest: digest,
      scope: "athanor",
      binding_key: binding_key,
      destination: destination,
      attach: nil,
      projection: projection
    }

    {%{
       authority
       | profile_id: profile.id,
         consent_id: consent_id,
         resources: %Edge{vault: vault}
     }, entry}
  end

  # The profile's first revision, holding the one binding `ref` names with
  # its lifetime, written as a commit writes one; answers its id.
  defp head!(ctx, profile_id, source, ref) do
    policy = "{}"
    {lifetime, ref} = Map.pop(ref, :lifetime)

    ref =
      case lifetime do
        :standing -> Map.put(ref, :lifetime_kind, "standing")
        :once -> Map.put(ref, :lifetime_kind, "once")
        {:until, %DateTime{} = at} -> Map.merge(ref, %{lifetime_kind: "until", expires_at: at})
      end

    {:ok, consent} =
      Arca.ConsentStorage.insert_revision(
        ctx.instance,
        %{
          athanor_id: ctx.athanor_id,
          profile_id: profile_id,
          revision: 1,
          scope: "versionless",
          pinned_version: "",
          invoke_mode: "open_inert",
          shape_digest: "sha256:shape-#{profile_id}",
          commit_digest: "sha256:commit-#{profile_id}",
          blob_digest: Prima.Digest.sha256(policy),
          resolved_policy: policy,
          activation: Jason.encode!(%{source => "sha256:act"}),
          granted_by: "system:fixture",
          granted_via: "bootstrap"
        },
        [ref],
        nil
      )

    consent.id
  end
end
