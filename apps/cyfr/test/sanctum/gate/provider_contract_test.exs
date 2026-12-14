# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Gate.ProviderContractTest do
  # Not async: the projection cases plant probe providers in the member's
  # operation table and the boot case swaps the provider roster.
  use ExUnit.Case, async: false

  alias Sanctum.Catalog
  alias Sanctum.Gate.Probe
  alias Prima.{Arg, Operation, Provider, Refusal}
  alias Prima.Test.AuthorityFixtures

  # A handler that answers what it was given, so a test can see exactly
  # the input the gate handed it.
  defmodule ActorProbe do
    @moduledoc false
    def context_kind, do: :actor
    def handle(_name, input, _args), do: {:ok, %{input: input}}
  end

  defmodule ContextProbe do
    @moduledoc false
    def handle(_name, input, _args), do: {:ok, %{input: input}}
  end

  defmodule BadKind do
    @moduledoc false
    @behaviour Prima.Provider

    @impl true
    def service, do: "bad_kind"

    @impl true
    def context_kind, do: :session

    @impl true
    def tools do
      [
        Operation.tool([
          Operation.new("bad_kind_probe", "peek", "Peek", [],
            kind: :read,
            planes: [:external],
            answers: [Arg.new("empty", {:record, []})]
          )
        ])
      ]
    end

    @impl true
    def handle(_name, _input, _args), do: {:ok, %{}}
  end

  defmodule CrashingKind do
    @moduledoc false
    def context_kind, do: raise("no")
  end

  defmodule MockToolProvider do
    @behaviour Prima.Provider

    @impl true
    def service, do: "mock"

    @impl true
    def tools do
      [
        Operation.tool(
          [
            Operation.new("mock", "echo", "Echo an input", [Arg.new("input", :string)],
              kind: :read,
              planes: [:external],
              answers: [
                Arg.new(
                  "echoed",
                  {:record, [Arg.new("echoed", :string, required: true, nullable: true)]}
                )
              ]
            )
          ],
          description: "A mock tool for testing"
        )
      ]
    end

    @impl true
    def handle("mock", _ctx, %{"action" => "echo"} = args),
      do: {:ok, %{echoed: args["input"]}}

    def handle(_tool, _ctx, _args), do: {:error, "Unknown tool"}
  end

  test "the shared behaviour defines provider callbacks" do
    callbacks = Provider.behaviour_info(:callbacks)
    assert {:service, 0} in callbacks
    assert {:tools, 0} in callbacks
    assert {:handle, 3} in callbacks
  end

  test "providers expose canonical operations and derived discovery and policy" do
    [tool] = MockToolProvider.tools()
    assert tool.name == "mock"
    assert [%Operation{action: "echo"}] = tool.operations
    assert tool.input_schema == Operation.schema(tool.operations)
    assert Provider.action_enum(tool) == ["echo"]

    assert tool.annotations.actions["echo"] == %{
             kind: :read,
             planes: [:external],
             auth: :required
           }

    assert {:ok, %{"action" => "echo", "input" => "hello"}} =
             Operation.cast(tool, %{"action" => "echo", "input" => "hello"})
  end

  test "a provider handles its declared operation with an opaque context" do
    assert {:ok, %{echoed: "hello"}} =
             MockToolProvider.handle("mock", make_ref(), %{"action" => "echo", "input" => "hello"})

    assert {:error, _} = MockToolProvider.handle("unknown", make_ref(), %{})
  end

  test "every loadable configured provider implements the Prima.Provider behaviour" do
    for module <- Sanctum.Catalog.available_providers() do
      assert function_exported?(module, :service, 0)
      assert function_exported?(module, :tools, 0)
      assert function_exported?(module, :handle, 3)

      for tool <- module.tools() do
        assert is_list(tool.operations) and tool.operations != []
        Enum.each(tool.operations, &Operation.validate!/1)
        assert tool.input_schema == Operation.schema(tool.operations)
      end
    end
  end

  @repo_root Path.expand("../../../../..", __DIR__)

  # The modules the applications this suite loads compile from their `lib/`:
  # a probe provider test support compiles into an application is no
  # product provider.
  defp product_modules do
    for app <- [:prima, :arca, :sanctum, :cyfr],
        {:ok, modules} = :application.get_key(app, :modules),
        module <- modules,
        Code.ensure_loaded?(module),
        source = to_string(module.module_info(:compile)[:source]),
        Path.relative_to(source, @repo_root) =~ ~r{\Aapps/[a-z_]+/lib/},
        do: module
  end

  defp implements_provider?(module) do
    Prima.Provider in (module.module_info(:attributes)[:behaviour] || [])
  end

  test "the configured roster is exactly the umbrella's Prima.Provider implementers" do
    implementers = product_modules() |> Enum.filter(&implements_provider?/1) |> Enum.sort()
    roster = Enum.sort(Catalog.configured_providers())

    # Guards against the scan quietly matching nothing.
    assert Sanctum.Providers.System in implementers and Arca.Providers.Files in implementers

    assert implementers -- roster == [],
           "these modules implement Prima.Provider and the configured tool_providers " <>
             "roster does not name them, so the gate never serves them: " <>
             inspect(implementers -- roster)

    assert roster -- implementers == [],
           "the configured tool_providers roster names these, and they do not declare " <>
             "Prima.Provider: " <> inspect(roster -- implementers)

    # The virtual tools are the gate's table beside the roster, never a
    # provider of their own.
    refute implements_provider?(Sanctum.VirtualTools)
  end

  # Each `Prima.Provider` callback a provider implements carries `@impl`
  # on its first clause, so the compiler holds every clause under it to the
  # behaviour: a callback renamed in the behaviour, or one a provider
  # misspells, is a warning rather than a function nothing calls.
  test "every product provider's callbacks carry @impl" do
    callbacks = Provider.behaviour_info(:callbacks)
    implementers = product_modules() |> Enum.filter(&implements_provider?/1)

    for module <- [Compendium.Provider, Opus.Provider, Opus.Schedules.Provider, Sanctum.Provider],
        do: assert(module in implementers)

    unannotated =
      for module <- implementers,
          callback <- unannotated_callbacks(module_source(module), module, callbacks),
          do: "#{inspect(module)}.#{callback}"

    assert unannotated == [],
           "these Prima.Provider callbacks have no @impl on their first clause: " <>
             Enum.join(unannotated, ", ")
  end

  test "a provider callback stripped of its @impl is caught, and only that one" do
    callbacks = Provider.behaviour_info(:callbacks)
    source = module_source(Opus.Schedules.Provider)

    assert unannotated_callbacks(source, Opus.Schedules.Provider, callbacks) == []

    assert [_] = Regex.scan(~r/^  @impl true\n  def tools do$/m, source)
    stripped = String.replace(source, "  @impl true\n  def tools do", "  def tools do")

    assert unannotated_callbacks(stripped, Opus.Schedules.Provider, callbacks) == ["tools/0"]
  end

  defp module_source(module) do
    module.module_info(:compile)[:source] |> to_string() |> Prima.Test.SourceTree.read()
  end

  # The callbacks `module`'s source defines whose first clause no `@impl`
  # (other than `@impl false`) precedes, as `name/arity`.
  defp unannotated_callbacks(source, module, callbacks) do
    forms = module_forms(Code.string_to_quoted!(source), [], module)
    assert forms != nil, "no defmodule #{inspect(module)} in its source"

    {first_clauses, _pending} =
      Enum.reduce(forms, {%{}, false}, fn
        {:@, _, [{:impl, _, [value]}]}, {seen, _pending} ->
          {seen, value != false}

        {kind, _, [head | _]}, {seen, pending}
        when kind in [:def, :defp, :defmacro, :defmacrop, :defdelegate] ->
          key = {kind, def_name_arity(head)}
          {Map.put_new(seen, key, pending), false}

        _form, acc ->
          acc
      end)

    for {name, arity} <- callbacks,
        Map.get(first_clauses, {:def, {name, arity}}) == false,
        do: "#{name}/#{arity}"
  end

  defp def_name_arity({:when, _, [call | _]}), do: def_name_arity(call)
  defp def_name_arity({name, _, args}) when is_atom(name), do: {name, length(args || [])}

  # The top-level forms of the `defmodule` that defines `module`, nested
  # definitions included. Names are compared as text, so reading a source
  # makes no atom.
  defp module_forms({:defmodule, _, [{:__aliases__, _, parts}, [do: body]]}, prefix, module) do
    name = Enum.map_join(prefix ++ parts, ".", &Atom.to_string/1)
    forms = block_forms(body)

    if name == inspect(module),
      do: forms,
      else: Enum.find_value(forms, &module_forms(&1, prefix ++ parts, module))
  end

  defp module_forms({:__block__, _, forms}, prefix, module),
    do: Enum.find_value(forms, &module_forms(&1, prefix, module))

  defp module_forms(_form, _prefix, _module), do: nil

  defp block_forms({:__block__, _, forms}), do: forms
  defp block_forms(form), do: [form]

  test "optional tool metadata accompanies derived annotations and a derived output schema" do
    [definition] = MockToolProvider.tools()

    tool =
      Operation.tool(definition.operations,
        title: "Human Readable Name",
        icons: [%{src: "icon.png", mimeType: "image/png"}]
      )

    assert tool.title == "Human Readable Name"
    assert tool.icons == [%{src: "icon.png", mimeType: "image/png"}]
    assert tool.annotations == definition.annotations

    # An output schema is never handed in: it derives from what each
    # operation declares it answers.
    assert_raise ArgumentError, "unknown tool metadata", fn ->
      Operation.tool(definition.operations, output_schema: %{"type" => "object"})
    end

    answering =
      for op <- definition.operations do
        %{op | answers: [Prima.Arg.new("done", {:record, [Prima.Arg.new("ok", :boolean)]})]}
      end

    assert Operation.tool(answering).output_schema == Operation.output_schema(answering)
    assert Operation.tool(answering).output_schema["properties"]["ok"]
  end

  describe "context_kind" do
    test "is :context when not declared, and closed to :context | :actor" do
      assert Provider.context_kind(ContextProbe) == :context
      assert Provider.context_kind(MockToolProvider) == :context
      assert Provider.context_kind(ActorProbe) == :actor

      assert_raise ArgumentError, ~r/:context or :actor/, fn ->
        Provider.context_kind(BadKind)
      end
    end

    test "the configured :actor providers are the storage and audit doors, and only they" do
      actors =
        for module <- Catalog.configured_providers(),
            Provider.context_kind(module) == :actor,
            do: module

      assert Enum.sort(actors) == [
               Arca.Providers.Files,
               Arca.Providers.Records,
               Sanctum.Providers.CallLog,
               Sanctum.Providers.Decision,
               Sanctum.Providers.PolicyLog
             ]

      assert :ok = Catalog.audit_context_kinds()
    end

    test "the audit reports a value outside the set, or one that cannot be read" do
      assert {:error, [%{provider: BadKind, reason: :invalid_context_kind}]} =
               Catalog.audit_context_kinds([BadKind, ContextProbe, ActorProbe])

      assert {:error, [%{provider: CrashingKind, reason: :invalid_context_kind}]} =
               Catalog.audit_context_kinds([CrashingKind])
    end

    test "a provider declaring a handler input the gate cannot honour refuses the catalog's boot" do
      previous = Application.fetch_env!(:sanctum, :tool_providers)

      Catalog.with_providers([], fn ->
        Application.put_env(:sanctum, :tool_providers, previous ++ [BadKind])

        try do
          assert_raise RuntimeError, ~r/handler inputs failed the catalog audit.*BadKind/s, fn ->
            Catalog.load!()
          end
        after
          Application.put_env(:sanctum, :tool_providers, previous)
        end
      end)
    end
  end

  defp chain(name, ctx, authority) do
    lineage =
      ctx
      |> Cyfr.Test.AttemptFixtures.lineage!(%{authority: authority})
      |> Map.take([:parent_execution_id, :attempt])

    Sanctum.Gate.call_in_chain(
      name,
      Sanctum.Context.enter_guest(ctx),
      %{"action" => "peek"},
      authority,
      lineage: lineage
    )
  end

  # What a handler may learn from an actor: who and where, never how the
  # caller proved it or what it may do.
  @actor_fields MapSet.new(Map.keys(Map.from_struct(Prima.Actor.__struct__())))

  defp actor_only!(input, ctx, plane) do
    assert %Prima.Actor{} = input
    refute is_struct(input, Sanctum.Context)
    assert MapSet.new(Map.keys(Map.from_struct(input))) == @actor_fields
    assert input == %{Sanctum.Context.actor(ctx) | plane: plane, request_id: input.request_id}
  end

  describe "the projection" do
    setup do
      Cyfr.Test.Sandbox.setup!()

      source = AuthorityFixtures.caller_ref()

      graph =
        put_in(AuthorityFixtures.graph_map(), ["nodes", source, "edges", "@ingress", "tools"], [
          "actor_probe.peek",
          "context_probe.peek"
        ])

      {:ok, blob} = Prima.Authority.Blob.parse(graph)

      # The probes send their handler's input here.
      Process.register(self(), :probe_input_observer)

      {:ok, authority} =
        Prima.Authority.root(AuthorityFixtures.spec(), blob, ceiling: AuthorityFixtures.ceiling())

      {:ok, ctx: Sanctum.TestContext.local(:api), authority: authority}
    end

    test "an :actor handler is given the actor alone, on the external plane", %{ctx: ctx} do
      Catalog.with_providers([Probe.Input.Actor, Probe.Input.Context], fn ->
        ctx = %{ctx | session_token_hash: "hash-that-must-not-leak"}

        for runner <- [:inline, :supervised] do
          assert {:ok, %{peeked: true}} =
                   Sanctum.Gate.call_external("actor_probe", ctx, %{"action" => "peek"},
                     runner: runner
                   )

          assert_receive {:input, input}
          actor_only!(input, ctx, :external)
          refute inspect(input) =~ "hash-that-must-not-leak"
        end

        # A :context provider is still given the context the gate decided with.
        assert {:ok, %{peeked: true}} =
                 Sanctum.Gate.call_external("context_probe", ctx, %{"action" => "peek"})

        assert_receive {:input, %Sanctum.Context{session_token_hash: "hash-that-must-not-leak"}}
      end)
    end

    # A test-only declaration says what its handler gives: each probe's
    # reply is one of the entries it declares.
    test "each probe's reply is an answer its declaration holds", %{ctx: ctx} do
      Catalog.with_providers([Probe.Input.Actor, Probe.Input.Context], fn ->
        for name <- ["actor_probe", "context_probe"] do
          assert {:ok, answer} = Sanctum.Gate.call_external(name, ctx, %{"action" => "peek"})
          {:ok, {_provider, %{operations: [op]}}} = Catalog.lookup(name)

          errors =
            for entry <- Prima.Operation.entries(op),
                do: Prima.Operation.answer_error(op, entry.name, answer)

          assert nil in errors, "#{name}: #{inspect(errors)}"
        end
      end)
    end

    test "an :actor handler is given the actor alone, in a chain", %{
      ctx: ctx,
      authority: authority
    } do
      Catalog.with_providers([Probe.Input.Actor, Probe.Input.Context], fn ->
        assert {:ok, %{peeked: true}} = chain("actor_probe", ctx, authority)
        assert_receive {:input, input}
        actor_only!(input, ctx, :guest)

        assert {:ok, %{peeked: true}} = chain("context_probe", ctx, authority)
        assert_receive {:input, %Sanctum.Context{plane: :guest}}
      end)
    end

    test "the projection follows the gate: a refused call reaches no handler", %{ctx: ctx} do
      Catalog.with_providers([Probe.Input.Actor, Probe.Input.Context], fn ->
        anonymous = %{ctx | authenticated: false}

        assert {:error, %Refusal{stage: :admission, reason: {:tool_auth_required, "actor_probe"}}} =
                 Sanctum.Gate.call_external("actor_probe", anonymous, %{"action" => "peek"})

        assert {:error, %Refusal{stage: :admission, reason: {:guest_plane_call, "actor_probe"}}} =
                 Sanctum.Gate.call_external(
                   "actor_probe",
                   Sanctum.Context.enter_guest(ctx),
                   %{"action" => "peek"}
                 )
      end)
    end
  end
end
