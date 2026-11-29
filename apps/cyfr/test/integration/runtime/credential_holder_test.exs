# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

Code.require_file("support/formula_host_helper.exs", __DIR__)

defmodule Cyfr.CredentialHolderTest do
  @moduledoc """
  A run that can read its credential runs no other component and calls no
  tool (`Prima.Authority.credential_holder?/2`), on Sanctum's word at
  attach of whether the entry its edge binds is disclosed.

  Two formula attempts are bound alike, each to an OAuth entry through a
  projection naming only its scopes, so their attach reads no field and
  hands nothing over: one entry disclosed, the other attach-only. Each
  posts, as its runner's worker service posts them, a call of itself, a
  child no edge names and a catalog tool call. The disclosed one is
  refused all three; the attach-only one is admitted all three, and its
  entry's token, a canary, never crosses to its runner.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Cyfr.Test.{FormulaHost, HostCaller, TwoServices}
  alias Prima.Authority
  alias Prima.Authority.Blob

  @moduletag :capture_log

  @self_node "formula:local.cr-holder"
  @self_ref @self_node <> ":0.1.0"
  @other_ref "reagent:local.cr-target:0.1.0"
  @disclosed_token "tok-disclosed-0c4e7a19"
  @attached_token "tok-attached-canary-9b52d3e8"

  setup tags do
    test_path =
      Path.join(System.tmp_dir!(), "credential_holder_#{System.unique_integer([:positive])}")

    original_base_path = Application.get_env(:arca, :base_path)
    Application.put_env(:arca, :base_path, test_path)

    Cyfr.Test.Sandbox.setup!(tags)
    TwoServices.watch!()

    ctx = Sanctum.TestContext.local(:api)

    for {name, type} <- [{"cr-holder", "formula"}, {"cr-target", "reagent"}] do
      {:ok, _component} =
        Compendium.Registry.publish_bytes(ctx, Cyfr.Test.Guests.wasm(type), %{
          name: name,
          version: "0.1.0",
          type: type,
          description: "Credential holder test #{type}"
        })
    end

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(Opus.Slots, ctx.athanor_id)
      File.rm_rf!(test_path)

      if original_base_path,
        do: Application.put_env(:arca, :base_path, original_base_path),
        else: Application.delete_env(:arca, :base_path)
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()
    Sanctum.TestContext.ready!(ctx.athanor_id)
    {:ok, ctx: ctx}
  end

  # The formula's attempt, bound at its own node with the catalog's
  # `tools.list` granted on its ingress, its edge's vault an OAuth entry
  # holding `token` whose projection names its scopes alone, disclosed or
  # attach-only.
  defp host!(ctx, disclose, token) do
    {:ok, _ref, _type, component} = Opus.Admission.inspect_component(ctx, @self_ref)
    activation = component["release_digest"]

    {:ok, blob} =
      Blob.parse(%{
        "canonical" => "jcs-1",
        "nodes" => %{
          @self_node => %{
            "limits" => limits(),
            "edges" => %{"@ingress" => %{"tools" => ["tools.list"]}}
          }
        }
      })

    {:ok, root} =
      Authority.root(
        %{
          profile_id: "prof-cr",
          consent_id: "consent-cr",
          source_ref: @self_node,
          kind: :owner,
          invoke_mode: :open_inert,
          activation: %{@self_node => activation}
        },
        blob,
        ceiling: Sanctum.Policy.Ceiling.platform_ceiling()
      )

    {authority, _entry} =
      Cyfr.Test.AttemptFixtures.vault_authority!(
        ctx,
        %{kind: "oauth", oauth: %{"access_token" => token}, disclose: disclose},
        root
      )

    # The fixture binds the vault alone; the ingress's tool grant stands.
    authority = %{authority | resources: %{authority.resources | tools: ["tools.list"]}}
    assert authority.resources.vault.projection == %{fields: %{}, scopes: ["fixture.scope"]}

    FormulaHost.attached!(ctx: ctx, authority: authority, component_ref: @self_ref)
  end

  defp limits do
    %{
      "timeout" => "1m",
      "max_memory_bytes" => 67_108_864,
      "max_request_size" => 1_048_576,
      "max_response_size" => 5_242_880,
      "rate_limit" => %{"requests" => 100, "window" => "1m"},
      "max_concurrent_tasks" => 10,
      "batch_timeout" => "5m"
    }
  end

  # A child CYFR admitted is handed to the runner the attempt presents,
  # which is no process: it gives the child back, which closes it failed
  # and releases what it held.
  defp release!(host, admitted) do
    child = HostCaller.child(host, admitted)

    assert {:ok, true} =
             FormulaHost.call(host, :release_child, %{"execution_id" => child.execution_id})

    child
  end

  # Everything that crossed to the formula's runner: its attach, every
  # answer on the wire, and every assignment, the formula's own and each
  # child's, read open.
  defp crossed(host) do
    answers = Enum.map(TwoServices.calls(), & &1.answer)
    tokens = [host.assignment | for(%{"ok" => %{"assignment" => t}} <- answers, do: t)]

    assignments =
      Enum.map(tokens, fn token ->
        {:ok, assignment} = Prima.Assignment.read(token)
        assignment
      end)

    inspect([host.secrets, answers, assignments], limit: :infinity, printable_limit: :infinity)
  end

  defp children(parent_id),
    do:
      Arca.Repo.all(from(e in Arca.Schemas.Execution, where: e.parent_execution_id == ^parent_id))

  test "a run bound to a disclosed entry is refused a call of itself, an edge-less child " <>
         "and a tool call, and holds nothing for them",
       %{ctx: ctx} do
    host = host!(ctx, true, @disclosed_token)
    assert host.secrets == %{}

    refused = %{
      "type" => "credential_holder",
      "message" => Prima.Refusal.message(:credential_holder)
    }

    for guest_fn <- ["call", "spawn"], reference <- [@self_ref, @other_ref] do
      assert {:error, "guest_error", ^refused} =
               FormulaHost.admit_child(host, reference, guest_fn),
             "#{guest_fn} of #{reference}"
    end

    assert {:error, "guest_error", ^refused} = FormulaHost.tool_call(host, "tools", "list")

    assert children(host.execution_id) == []
    assert Sanctum.TestContext.invoke_budget(host.authority).in_flight == 0

    # Its token is dispensed, and the scan of what crossed finds it.
    assert {:ok, @disclosed_token} =
             FormulaHost.call(host, :oauth_token, %{"provider" => "google"})

    assert crossed(host) =~ @disclosed_token

    # The refused tool call is recorded as the gate records its refusals.
    wait_until(fn ->
      Arca.Repo.exists?(
        from(d in Arca.Schemas.DecisionLog,
          where:
            d.athanor_id == ^ctx.athanor_id and d.plane == "in_chain" and d.tool == "tools" and
              d.action == "list" and d.admission == "refused" and d.refusal_class == "forbidden" and
              d.reason == ^refused["message"]
        )
      )
    end)
  end

  test "a run bound alike to an attach-only entry keeps its authorised work, and the entry's " <>
         "token never reaches its runner",
       %{ctx: ctx} do
    host = host!(ctx, false, @attached_token)
    assert host.secrets == %{}

    # A call of itself keeps its cursor and binding; an edge-less child is
    # admitted inert.
    assert {:ok, admitted} = FormulaHost.admit_child(host, @self_ref, "call")
    self_child = release!(host, admitted)
    {:ok, assignment} = Prima.Assignment.read(admitted["assignment"])
    {:ok, self_authority} = Authority.from_wire(assignment.authority)
    assert self_authority.cursor == {:bound, @self_node}
    assert self_authority.resources.vault.entry_id == host.authority.resources.vault.entry_id

    assert {:ok, admitted} = FormulaHost.admit_child(host, @other_ref, "call")
    other_child = release!(host, admitted)
    {:ok, assignment} = Prima.Assignment.read(admitted["assignment"])
    assert {:ok, %{cursor: :unbound}} = Authority.from_wire(assignment.authority)

    assert [self_child.execution_id, other_child.execution_id] |> Enum.sort() ==
             host.execution_id |> children() |> Enum.map(& &1.id) |> Enum.sort()

    assert {:ok, _listed} = FormulaHost.tool_call(host, "tools", "list")

    # Its token is never handed over: a dispense is refused before it is
    # unsealed, and nothing that crossed to its runner, its assignment, its
    # attach or any answer on the wire, carries it.
    assert {:error, "guest_error", %{"type" => "oauth_error"}} =
             FormulaHost.call(host, :oauth_token, %{"provider" => "google"})

    crossed = crossed(host)
    assert crossed =~ host.authority.resources.vault.entry_id
    refute crossed =~ @attached_token
  end
end

defmodule Cyfr.CredentialHolderAquaTest do
  @moduledoc """
  The assistant's brain may read its key: Aqua starts its model step
  itself, under the brain's pinned authority, so the credential rule,
  which decides only a run's own calls, leaves it be. A person's line on
  an athanor whose brain, the chat fixture (`Cyfr.Test.ChatFixture`),
  reads a disclosed key is answered.
  """

  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Aqua.{Runner, Tape}
  alias Cyfr.Bus.ThreadEvent
  alias Cyfr.Test.ChatFixture, as: Fixture

  @moduletag :capture_log
  @moduletag timeout: 180_000

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    run_dir =
      Path.join(System.tmp_dir!(), "credential_holder_aqua_#{System.unique_integer([:positive])}")

    keys = [arca: :base_path, arca: :seed_path, cyfr: :registry_url]
    previous = Map.new(keys, fn {app, key} -> {{app, key}, Application.get_env(app, key)} end)

    seed = Fixture.lay_seed!(Path.join(run_dir, "seed"), mode: :disclosed)
    Application.put_env(:arca, :base_path, Path.join(run_dir, "data"))
    Application.put_env(:arca, :seed_path, seed)
    # The seed names no published component, and nothing may be dialled.
    Application.put_env(:cyfr, :registry_url, "127.0.0.1:19")

    on_exit(fn ->
      for {{app, key}, value} <- previous do
        if value,
          do: Application.put_env(app, key, value),
          else: Application.delete_env(app, key)
      end

      File.rm_rf!(run_dir)
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()

    ctx = Fixture.athanor!()
    on_exit(fn -> Prima.Test.Slots.clear_unreaped(Opus.Slots, ctx.athanor_id) end)
    :ok = Fixture.bind_key!(ctx, "sk-brain-disclosed-4d81")
    {:ok, ctx: ctx}
  end

  test "a brain bound to a disclosed key answers the person's line", %{ctx: ctx} do
    actor = Sanctum.Context.actor(ctx)
    {:ok, thread} = Arca.Test.Days.thread(actor)
    :ok = Runner.subscribe(thread.id, ctx.athanor_id)

    assert {:ok, %{accepted: true, admitted: :turn, turn_id: turn_id}} =
             Runner.send_message(%{ctx | origin: :interactive}, thread.id, "@aqua hello")

    assert_receive %ThreadEvent{kind: :turn_finished}, 90_000

    wait_until(fn -> match?({:ok, %{status: "completed"}}, Tape.turn(ctx, turn_id)) end)
    {:ok, turn} = Tape.turn(ctx, turn_id)
    {:ok, steps} = Tape.steps(ctx, turn)

    assert [%{dispatch_state: "closed", outcome: "ok"}] =
             Enum.filter(steps, &(&1.kind == "model"))

    agent = Arca.Schemas.Message.agent_author()

    assert [%{content: "The fixture answers."}] =
             for(
               %{author: ^agent, kind: "text"} = row <-
                 Arca.ThreadStorage.messages(actor, thread.id),
               do: row
             )
  end
end
