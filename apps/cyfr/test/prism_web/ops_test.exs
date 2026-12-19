# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.OpsTest.Outside do
  @moduledoc false
  # An outside server's tool that answers with exactly what it was
  # handed, so a case sees the arguments the screen's call reached it with.
  @behaviour Sanctum.Proxy

  @impl true
  def server_row(_ctx, _name), do: {:error, :not_found}

  @impl true
  def resolve("srv:" <> tool, _ctx, _plane, _opts), do: {:ok, {:srv, tool}}
  def resolve(_name, _ctx, _plane, _opts), do: {:error, :not_external}

  @impl true
  def dispatch({:srv, tool}, _ctx, args, _plane), do: {:ok, %{"tool" => tool, "args" => args}}

  @impl true
  def list_external_tools(_ctx),
    do: [%{name: "srv:echo", description: "echo", input_schema: %{}, annotations: %{}}]

  @impl true
  def list_external_tools(ctx, _server_names),
    do: [
      %{
        server_name: "srv",
        server_digest: nil,
        tool_patterns: ["*"],
        tools: list_external_tools(ctx)
      }
    ]
end

defmodule PrismWeb.OpsTest do
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Cyfr.Instances.Gate
  alias Sanctum.Catalog
  alias Sanctum.Gate.Probe
  alias PrismWeb.Ops

  setup do
    Cyfr.Test.Sandbox.setup!()
    {:ok, socket: %{assigns: %{context: Sanctum.TestContext.local()}}}
  end

  test "call_tool calls an operation by its one name and requires a context", %{socket: socket} do
    Catalog.with_providers([Probe.List], fn ->
      assert {:ok, %{items: [%{id: 1}]}} =
               Ops.call_tool(socket, "helper_list_probe.wrapped")

      assert {:error, :no_context} = Ops.call_tool(%{assigns: %{}}, "key.list")
    end)
  end

  # A page's form text first enters CYFR here, as raw text: a member
  # written twice is refused with its path, never resolved to one of its
  # values, and the rest of the call document's grammar holds.
  describe "read_call/2" do
    test "reads a function and its arguments into a call document" do
      assert Ops.read_call("api#forecast", ~s({"city": "Lisbon", "days": 2.5})) ==
               {:ok,
                %{"function" => "api#forecast", "args" => %{"city" => "Lisbon", "days" => 2.5}}}

      assert Ops.read_call("model:chat/chat@1.0.0#chat", "  ") ==
               {:ok, %{"function" => "model:chat/chat@1.0.0#chat", "args" => %{}}}
    end

    test "refuses a repeated member anywhere, naming its path" do
      assert {:error, top} = Ops.read_call("api#run", ~s({"trap": false, "trap": true}))
      assert top =~ "repeated member at /trap"

      assert {:error, deep} = Ops.read_call("api#run", ~s({"a": [{"b": 1, "b": 2}]}))
      assert deep =~ "repeated member at /a/0/b"
    end

    test "refuses text that is not JSON, anything but an object, and a name that is not a function" do
      assert Ops.read_call("api#run", "{oops") == {:error, "The arguments are not valid JSON."}

      assert {:error, "The arguments must be a JSON object" <> _} =
               Ops.read_call("api#run", "[1]")

      assert Ops.read_call("not a function", "{}") ==
               {:error, "Choose one of the reagent's functions to run."}
    end
  end

  test "fetch_list unwraps the list under its key", %{socket: socket} do
    Catalog.with_providers([Probe.List], fn ->
      assert {:ok, [%{id: 1}]} = Ops.fetch_list(socket, "helper_list_probe.wrapped", :items)
    end)
  end

  test "anything else becomes one failure vocabulary", %{socket: socket} do
    Catalog.with_providers([Probe.List], fn ->
      assert {:error, "The outcome could not be confirmed."} =
               Ops.fetch_list(socket, "helper_list_probe.shapeless", :items)

      assert {:error, "Not allowed."} =
               Ops.fetch_list(socket, "helper_list_probe.refused", :items)

      assert {:error, "Not signed in."} =
               Ops.fetch_list(%{assigns: %{}}, "helper_list_probe.wrapped", :items)
    end)
  end

  # The screen takes an operation's one name and its arguments to the
  # gate's form once, after the guard and before the gate
  # (`Prima.OperationName.call/2`): arguments that name an action, or a
  # name that is not an operation's, are refused with its sentence, one
  # refused decision under the person and their athanor, and nothing runs.
  describe "the name a console call names" do
    setup do
      Process.register(self(), :ingress_probe_observer)
      {:ok, ctx: %{Sanctum.TestContext.local() | request_id: Prima.UUID7.request_id()}}
    end

    test "an operation's name runs it with its arguments", %{ctx: ctx} do
      Catalog.with_providers([Probe.Ingress], fn ->
        assert {:ok, %{ok: true}} = Ops.call_tool(ctx, "ingress_probe.echo", %{"id" => "x"})
        assert_received {:reached_handler, %{"action" => "echo", "id" => "x"}}
      end)
    end

    test "arguments that name an action, the same, another or none, are refused and recorded",
         %{ctx: ctx} do
      Catalog.with_providers([Probe.Ingress], fn ->
        for action <- ["echo", "other", nil] do
          ctx = %{ctx | request_id: Prima.UUID7.request_id()}

          assert Ops.call_tool(ctx, "ingress_probe.echo", %{"id" => "x", "action" => action}) ==
                   {:error,
                    {:invalid_argument, "An operation's arguments name no action: its name does."}}

          refute_received {:reached_handler, _}

          assert {:ok, [refused]} =
                   Arca.DecisionLog.correlate(Sanctum.Context.actor(ctx), ctx.request_id)

          assert {refused.admission, refused.plane, refused.tool, refused.action} ==
                   {:refused, :external, "ingress_probe", "echo"}

          assert {refused.user_id, refused.athanor_id} == {ctx.user_id, ctx.athanor_id}
          assert refused.refusal_class == :invalid_argument
        end
      end)
    end

    test "a slash, a bare tool or any other spelling is not a name: refused and recorded",
         %{ctx: ctx} do
      Catalog.with_providers([Probe.Ingress], fn ->
        for {name, args} <- [
              {"ingress_probe/echo", %{"id" => "x"}},
              {"ingress_probe", %{"action" => "echo", "id" => "x"}},
              {"ingress_probe.echo.x", %{"id" => "x"}},
              {"Ingress_probe.echo", %{"id" => "x"}}
            ] do
          ctx = %{ctx | request_id: Prima.UUID7.request_id()}

          assert Ops.call_tool(ctx, name, args) ==
                   {:error,
                    {:invalid_argument, "What was sent is not an operation's name, tool.action."}},
                 name

          refute_received {:reached_handler, _}

          assert {:ok, [refused]} =
                   Arca.DecisionLog.correlate(Sanctum.Context.actor(ctx), ctx.request_id)

          assert {refused.admission, refused.tool, refused.action} == {:refused, nil, nil}
        end
      end)
    end

    test "the guest's pair is not a name at the screen: refused, and nothing runs", %{ctx: ctx} do
      Catalog.with_providers([Probe.Ingress], fn ->
        assert Ops.call_tool(ctx, {"ingress_probe", "echo"}, %{"id" => "x"}) ==
                 {:error,
                  {:invalid_argument, "What was sent is not an operation's name, tool.action."}}

        refute_received {:reached_handler, _}
      end)
    end

    # Arguments that are no object reach the gate under the named tool, and
    # its admission refuses them as it refuses them from any caller.
    test "arguments that are no object are the gate's admission refusal", %{ctx: ctx} do
      Catalog.with_providers([Probe.Typed], fn ->
        for args <- [[], nil, false, "invalid"] do
          assert {:error, %Prima.Refusal{stage: :admission} = gate} =
                   Sanctum.Gate.call_external("typed_probe", %{ctx | via: :screen}, args)

          assert Ops.call_tool(ctx, "typed_probe.echo", args) == {:error, gate}, inspect(args)
        end
      end)
    end

    test "fetch_list refuses a name that is not an operation's in the page's vocabulary",
         %{ctx: ctx} do
      Catalog.with_providers([Probe.List], fn ->
        assert {:error, "What was sent is not an operation's name, tool.action."} =
                 Ops.fetch_list(ctx, "helper_list_probe/wrapped", :items)
      end)
    end
  end

  # An outside server's tool, `server:tool`, is told by its colon, as the
  # catalog tells it: it reaches the gate as named, with exactly the
  # arguments sent, an `"action"` among them its own.
  describe "an outside server's tool" do
    setup do
      installed = Sanctum.Proxy.impl!()
      on_exit(fn -> Sanctum.Proxy.install!(installed) end)
      Sanctum.Proxy.install!(PrismWeb.OpsTest.Outside)
      :ok
    end

    test "reaches the gate as named, its arguments untouched", %{socket: socket} do
      args = %{"action" => "x", "q" => 1}

      assert {:ok, %{"tool" => "echo", "args" => ^args}} =
               Ops.call_tool(socket, "srv:echo", args)
    end

    # The old reader split a name at its slash and wrote the part after
    # it over the arguments' action: an outside key may hold a slash.
    test "keeps a key that holds a slash whole, and its own action", %{socket: socket} do
      args = %{"action" => "pass-through", "q" => 1}

      assert {:ok, %{"tool" => "echo/part", "args" => ^args}} =
               Ops.call_tool(socket, "srv:echo/part", args)
    end
  end

  test "error_message passes refusal sentences and hides raw terms" do
    assert Ops.error_message("Unauthorized: nope") == "Unauthorized: nope"
    assert Ops.error_message({:weird, :term}) == "The outcome could not be confirmed."
  end

  # A page's call that runs to its end is work of its CYFR's opening: it
  # holds a ticket of the opening's gate while it runs, and a closing or
  # ended opening runs none of it.
  describe "run_to_end/2" do
    test "of a closing CYFR runs nothing and answers the refusal; of an ended opening, the lost control plane" do
      instance = Arca.Test.SuiteBoot.instance()
      test = self()

      # The gate is the suite's opening's: it admits again after the test.
      on_exit(fn -> Gate.reopen(instance) end)
      assert {:ok, _out} = Gate.begin_close(instance)

      assert Ops.run_to_end(instance, fn -> send(test, :ran) end) == {:error, :closing}
      assert Ops.error_message(:closing) == "This CYFR is resting. Try again in a moment."

      :ok = Gate.reopen(instance)
      ended = %{instance | activation: String.duplicate("0", 16)}
      assert Ops.run_to_end(ended, fn -> send(test, :ran) end) == {:error, :control_plane_lost}

      refute_received :ran
    end

    # The openings' registry restarts with its tree while the web's pages
    # live on (`Cyfr.Application`): a call asked in between finds no
    # registry. A second VM with the same code and no registry started is
    # that moment, without ending the suite's own openings.
    test "with the openings' registry gone answers the lost control plane, and no task of a page raises" do
      paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
      # Linked: the second VM ends with the test.
      {:ok, vm, _node} = :peer.start_link(%{connection: :standard_io, args: paths})
      instance = %Prima.Instance{id: "sample", activation: String.duplicate("1", 16)}

      assert :peer.call(vm, Process, :whereis, [Cyfr.Instances.Registry]) == nil

      assert :peer.call(vm, Ops, :run_to_end, [instance, &:erlang.self/0]) ==
               {:error, :control_plane_lost}
    end

    test "of an open CYFR holds a ticket until it returns, counted by an idle close as busy" do
      instance = Arca.Test.SuiteBoot.instance()
      test = self()
      base = Gate.tickets(instance)

      task =
        Task.async(fn ->
          Ops.run_to_end(instance, fn ->
            send(test, :running)

            receive do
              :finish -> :finished
            end
          end)
        end)

      assert_receive :running, 5_000
      assert Gate.tickets(instance) == base + 1

      # The count an idle close reads: a close that finds it above zero
      # answers busy and opens the gate again.
      on_exit(fn -> Gate.reopen(instance) end)
      assert Gate.begin_close(instance) == {:ok, base + 1}
      :ok = Gate.reopen(instance)

      send(task.pid, :finish)
      assert Task.await(task, 5_000) == :finished
      wait_until(fn -> Gate.tickets(instance) == base end, 5_000, "the call's ticket")
    end
  end

  # A console call is recorded as one admission decision: by the gate when
  # the context stands, and here, before the gate, when it does not.
  describe "the decision a console call leaves" do
    setup do
      Process.register(self(), :ingress_probe_observer)
      {:ok, request_id: Prima.UUID7.request_id()}
    end

    test "a context the guard refuses is one refused decision under the person it presented " <>
           "and no tenant, and nothing runs",
         %{request_id: request_id} do
      # A console session no longer stored: the guard revalidates and refuses.
      stale = %{
        Sanctum.TestContext.local()
        | request_id: request_id,
          validated_at: nil,
          session_token_hash: :crypto.hash(:sha256, "a session no longer stored")
      }

      Catalog.with_providers([Probe.Ingress], fn ->
        assert {:error, reason} = Ops.call_tool(stale, "ingress_probe.echo", %{"id" => "x"})
        refute_received {:reached_handler, _}

        # The context's athanor is active, and still the record names none.
        assert Sanctum.Tenancy.Athanors.active?(Arca.Test.SuiteBoot.instance(), stale.athanor_id)
        assert {:ok, [refused]} = global_decisions(request_id)

        refusal = Sanctum.Refusals.classify(reason)

        assert {refused.admission, refused.plane, refused.tool, refused.action} ==
                 {:refused, :external, "ingress_probe", "echo"}

        assert {refused.user_id, refused.athanor_id} == {stale.user_id, nil}
        assert {refused.refusal_class, refused.reason} == {refusal.class, refusal.message}
        assert refused.completion == nil
      end)
    end

    test "a context that stands is one admission, the gate's", %{request_id: request_id} do
      ctx = %{Sanctum.TestContext.local() | request_id: request_id}

      Catalog.with_providers([Probe.Ingress], fn ->
        assert {:ok, %{ok: true}} = Ops.call_tool(ctx, "ingress_probe.echo", %{"id" => "x"})
        assert_received {:reached_handler, %{"id" => "x"}}

        assert {:ok, [admitted]} =
                 Arca.DecisionLog.correlate(Sanctum.Context.actor(ctx), request_id)

        assert {admitted.admission, admitted.tool, admitted.action} ==
                 {:admitted, "ingress_probe", "echo"}

        assert admitted.completion == :succeeded
      end)
    end

    test "a context handed in with another door is recorded under the console's",
         %{request_id: request_id} do
      borrowed = %{Sanctum.TestContext.local() | request_id: request_id, via: :mcp}

      Catalog.with_providers([Probe.Ingress], fn ->
        assert {:ok, %{ok: true}} = Ops.call_tool(borrowed, "ingress_probe.echo", %{"id" => "x"})

        assert {:ok, [%{call_id: call_id}]} =
                 Arca.DecisionLog.correlate(Sanctum.Context.actor(borrowed), request_id)

        assert %Arca.Schemas.CallLog{via: "screen"} =
                 Arca.Repo.get(Arca.Schemas.CallLog, call_id)
      end)
    end
  end

  # A refusal the guard makes is filed under no tenant, whatever state the
  # athanor its context names is in: no row of either log names it.
  describe "the athanor a refused console call is recorded under" do
    setup do
      Process.register(self(), :ingress_probe_observer)
      person = PrismWeb.ConnCase.test_user()

      home = Sanctum.Test.People.athanor!(person.user_id)

      ctx =
        Sanctum.Context.build(
          instance: Arca.Test.SuiteBoot.instance(),
          user_id: person.user_id,
          email: person.email,
          provider: "github",
          athanor_id: home.id,
          permissions: [:*],
          scope: :athanor,
          auth_method: :session,
          authenticated: true,
          via: :screen
        )

      {:ok, session} = Sanctum.TestContext.create_session(ctx)

      {:ok, established} =
        Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
          entry: :loopback,
          via: :screen
        )

      {:ok, person: person, home: home, established: established}
    end

    test "an archived athanor: one decision with no athanor, and no row names it",
         %{person: person, home: home, established: established} do
      Sanctum.TestContext.archive!(home.id)

      assert_no_tenant(established, home, person)
    end

    test "an active athanor not the person's: focus refuses it, and a context naming it is " <>
           "one decision with no athanor, the person kept",
         %{person: person, established: established} do
      other = other_athanor!()
      assert {:error, :not_found} = Sanctum.Context.focus(established, other.id)
      assert Sanctum.Tenancy.Athanors.active?(Arca.Test.SuiteBoot.instance(), other.id)

      assert_no_tenant(%{established | athanor_id: other.id}, other, person)
    end

    # An active athanor another person owns.
    defp other_athanor! do
      {:ok, athanor} =
        Sanctum.Tenancy.Athanors.create(Arca.Test.SuiteBoot.instance(), %{
          name: "Elsewhere",
          slug: "elsewhere-#{System.unique_integer([:positive])}",
          owner_user_id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
          created_by: "system"
        })

      athanor
    end

    # A call from `focused`, once the guard refuses it, leaves one refused
    # decision that keeps the person and names no athanor, in no row of
    # either log, the reason's text included.
    defp assert_no_tenant(focused, athanor, person) do
      request_id = Prima.UUID7.request_id()
      stale = %{focused | request_id: request_id, validated_at: nil}

      assert {:error, _refused} = refused_call(stale)
      assert {:ok, [refused]} = global_decisions(request_id)

      assert {refused.admission, refused.athanor_id, refused.user_id} ==
               {:refused, nil, person.user_id}

      refute refused.reason =~ athanor.id
      assert rows_naming(athanor.id) == {0, 0}
    end

    # A call the guard refuses: nothing it named runs.
    defp refused_call(stale) do
      Catalog.with_providers([Probe.Ingress], fn ->
        result = Ops.call_tool(stale, "ingress_probe.echo", %{"id" => "x"})
        refute_received {:reached_handler, _}
        result
      end)
    end

    # The host's own decisions under `request_id`, the rows naming no
    # athanor, which is what each refusal here must be: a refusal that kept
    # its tenant is not among them, so the match on one row fails.
    defp global_decisions(request_id),
      do:
        Arca.DecisionLog.list_global(
          %Prima.Actor{instance: Arca.Test.SuiteBoot.instance(), platform_admin: true},
          request_id: request_id
        )

    # How many rows of `decision_logs` and of `call_logs` name `athanor_id`.
    defp rows_naming(athanor_id) do
      count = fn table ->
        Arca.Repo.one(from(r in table, where: r.athanor_id == ^athanor_id, select: count()))
      end

      {count.("decision_logs"), count.("call_logs")}
    end
  end
end
