# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

Code.require_file("support/caller_host_helper.exs", __DIR__)

defmodule Cyfr.CredentialHolderTest do
  @moduledoc """
  A run that can read its credential runs no reagent, itself included,
  and calls no tool (`Prima.Authority.credential_holder?/2`): one whose
  entry Sanctum said at attach was disclosed, or one dispensed a token
  since, for the rest of its life.

  Two attempts are bound alike, each to an OAuth entry through a
  projection naming only its scopes, so their attach reads no field and
  hands nothing over: one entry disclosed, another attach-only. Each
  posts, as its runner's worker service posts them, a call of itself, a
  child no edge names and a catalog tool call. The disclosed one is
  refused all three; the attach-only one is admitted all three, and its
  entry's token, a canary, never crosses to its runner while the disclosed
  one's dispensed token does, in the same recording. A run that attached
  while its disclosed entry was inactive holds nothing and keeps its work
  until a token is dispensed to it, and from then on is refused, whatever
  becomes of the entry.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Cyfr.Test.{CallerHost, HostCaller, TwoServices}
  alias Prima.Authority
  alias Prima.Authority.Blob

  @moduletag :capture_log

  @self_node "r:local.cr-holder"
  @self_ref @self_node <> ":0.1.0"
  @other_ref "r:local.cr-target:0.1.0"
  @disclosed_token "tok-disclosed-0c4e7a19"
  @attached_token "tok-attached-canary-9b52d3e8"

  setup tags do
    test_path =
      Path.join(System.tmp_dir!(), "credential_holder_#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(test_path) end)
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})

    Cyfr.Test.Sandbox.setup!(tags)
    TwoServices.watch!()

    ctx = Sanctum.TestContext.local(:api)

    # Two reagents of different bytes: a target of the holder's own bytes
    # shares its release digest and is called as the holder itself.
    for {name, guest} <- [{"cr-holder", :reagent}, {"cr-target", :echo}] do
      {:ok, _entry} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(guest),
          %{name: name, version: "0.1.0", description: "Credential holder test reagent"},
          unit_files: Cyfr.Test.Guests.unit_files(guest)
        )
    end

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()
    Sanctum.TestContext.ready!(ctx.athanor_id)
    {:ok, ctx: ctx}
  end

  # The reagent's attempt, bound at its own node with the catalog's
  # `tools.list` granted on its ingress, its edge's vault an OAuth entry
  # holding `token` whose projection names its scopes alone, disclosed or
  # attach-only. With `status:`, the entry is in that status when the
  # runner attaches.
  defp host!(ctx, disclose, token, opts \\ []) do
    {:ok, _ref, reagent} = Opus.Admission.inspect_entry(ctx, @self_ref)
    activation = reagent["release_digest"]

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

    {authority, entry} =
      Cyfr.Test.AttemptFixtures.vault_authority!(
        ctx,
        %{kind: "oauth", oauth: %{"access_token" => token}, disclose: disclose},
        root
      )

    # The fixture binds the vault alone; the ingress's tool grant stands.
    authority = %{authority | resources: %{authority.resources | tools: ["tools.list"]}}
    assert authority.resources.vault.projection == %{fields: %{}, scopes: ["fixture.scope"]}

    if status = Keyword.get(opts, :status), do: set_status!(ctx, entry, status)

    host = CallerHost.attached!(ctx: ctx, authority: authority, entry_ref: @self_ref)
    Map.put(host, :entry, entry)
  end

  defp set_status!(ctx, entry, status) do
    assert {:ok, _} = Arca.VaultStorage.set_status(Sanctum.Context.actor(ctx), entry.id, status)
  end

  defp limits do
    %{
      "timeout" => "1m",
      "max_memory_bytes" => 67_108_864,
      "max_request_size" => 1_048_576,
      "max_response_size" => 5_242_880,
      "rate_limit" => %{"requests" => 100, "window" => "1m"},
      "max_concurrent_tasks" => 10
    }
  end

  defp refused,
    do: %{"type" => "credential_holder", "message" => Prima.Refusal.message(:credential_holder)}

  # A call of itself, an edge-less child and a tool call: each refused
  # `credential_holder`.
  defp assert_holder!(host) do
    refused = refused()

    for reference <- [@self_ref, @other_ref] do
      assert {:error, "guest_error", ^refused} = CallerHost.admit_child(host, reference),
             "a child of #{reference}"
    end

    assert {:error, "guest_error", ^refused} = CallerHost.tool_call(host, "tools", "list")
  end

  # A child CYFR admitted is handed to the runner the attempt presents,
  # which is no process: it gives the child back by the key it was admitted
  # under, which closes it failed and releases what it held.
  defp release!(host, admitted) do
    child = HostCaller.child(host, admitted)

    assert {:ok, true} =
             CallerHost.call(host, :release_child, %{
               "child_key" => Arca.Repo.get!(Arca.Schemas.Execution, child.execution_id).child_key
             })

    child
  end

  defp token(host), do: CallerHost.call(host, :oauth_token, %{"provider" => "google"})

  # Everything that crossed to the hosts' runners in this test's one
  # recording: their attach, every answer on the wire, and every
  # assignment, each host's own and each child's, read open.
  defp crossed(hosts) do
    answers = Enum.map(TwoServices.calls(), & &1.answer)

    tokens =
      Enum.map(hosts, & &1.assignment) ++ for(%{"ok" => %{"assignment" => t}} <- answers, do: t)

    assignments =
      Enum.map(tokens, fn token ->
        {:ok, assignment} = Prima.Assignment.read(token)
        assignment
      end)

    inspect([Enum.map(hosts, & &1.secrets), answers, assignments],
      limit: :infinity,
      printable_limit: :infinity
    )
  end

  defp children(parent_id),
    do:
      Arca.Repo.all(from(e in Arca.Schemas.Execution, where: e.parent_execution_id == ^parent_id))

  test "a run bound to a disclosed entry is refused a call of itself, an edge-less child " <>
         "and a tool call, and holds nothing for them",
       %{ctx: ctx} do
    host = host!(ctx, true, @disclosed_token)
    assert host.secrets == %{}

    assert_holder!(host)
    assert children(host.execution_id) == []
    assert Sanctum.TestContext.invoke_budget(host.authority).in_flight == 0

    # The refused tool call is recorded as the gate records a refusal at its
    # entry's head: no action, and a request-log row.
    message = refused()["message"]

    wait_until(fn ->
      Arca.Repo.exists?(
        from(d in Arca.Schemas.DecisionLog,
          where:
            d.athanor_id == ^ctx.athanor_id and d.plane == "in_chain" and d.tool == "tools" and
              is_nil(d.action) and d.admission == "refused" and d.refusal_class == "forbidden" and
              d.reason == ^message
        )
      )
    end)

    # And field for field as the gate's own head refusal is, made under the
    # same run by its one public path, arguments that are not an object:
    # the two decision rows and the two request-log rows agree in all but
    # the ids, the time and the refusal's class and sentence.
    {:ok, chain} =
      Opus.Attempt.call(
        ctx.instance,
        host.execution_id,
        Cyfr.Test.AttemptFixtures.caller(host),
        :chain
      )

    assert {:error, %Prima.Refusal{class: :invalid_argument} = gate_refusal} =
             Sanctum.Gate.call_in_chain("tools", chain.ctx, "not an object", chain.authority,
               lineage: %{call_id: chain.call_id}
             )

    ours = decision!(ctx, message)
    gates = decision!(ctx, gate_refusal.message)

    assert comparable(ours, [:call_id, :request_id, :inserted_at, :refusal_class, :reason]) ==
             comparable(gates, [:call_id, :request_id, :inserted_at, :refusal_class, :reason])

    assert comparable(log!(ours), [:id, :request_id, :timestamp, :refusal_class, :error]) ==
             comparable(log!(gates), [:id, :request_id, :timestamp, :refusal_class, :error])

    for row <- [ours, gates], do: assert("req_" <> _ = row.request_id)
  end

  defp decision!(ctx, reason) do
    Arca.Repo.one!(
      from(d in Arca.Schemas.DecisionLog,
        where: d.athanor_id == ^ctx.athanor_id and d.reason == ^reason
      )
    )
  end

  # A decision's request-log row, which shares its id.
  defp log!(decision), do: Arca.Repo.get!(Arca.Schemas.McpLog, decision.call_id)

  defp comparable(row, aside), do: row |> Map.from_struct() |> Map.drop([:__meta__ | aside])

  test "a run bound alike to an attach-only entry keeps its authorised work, and its " <>
         "entry's token never reaches its runner, while a disclosed one's dispensed token does",
       %{ctx: ctx} do
    # The positive control, in the same recording: a disclosed run is
    # dispensed its token.
    disclosed = host!(ctx, true, @disclosed_token)
    assert {:ok, @disclosed_token} = token(disclosed)

    host = host!(ctx, false, @attached_token)
    assert host.secrets == %{}

    # A call of itself keeps its cursor and binding; an edge-less child is
    # admitted inert.
    assert {:ok, admitted} = CallerHost.admit_child(host, @self_ref)
    self_child = release!(host, admitted)
    {:ok, assignment} = Prima.Assignment.read(admitted["assignment"])
    {:ok, self_authority} = Authority.from_wire(assignment.authority)
    assert self_authority.cursor == {:bound, @self_node}
    assert self_authority.resources.vault.entry_id == host.authority.resources.vault.entry_id

    assert {:ok, admitted} = CallerHost.admit_child(host, @other_ref)
    other_child = release!(host, admitted)
    {:ok, assignment} = Prima.Assignment.read(admitted["assignment"])
    assert {:ok, %{cursor: :unbound}} = Authority.from_wire(assignment.authority)

    assert [self_child.execution_id, other_child.execution_id] |> Enum.sort() ==
             host.execution_id |> children() |> Enum.map(& &1.id) |> Enum.sort()

    assert {:ok, _listed} = CallerHost.tool_call(host, "tools", "list")

    # A dispense of the attach-only entry is refused before it is unsealed.
    assert {:error, "guest_error", %{"type" => "oauth_error"}} = token(host)

    # One scan, once every kind of answer has crossed: the attach, the
    # self-call's and the child's answers and their assignments, the tool's
    # reply and both dispenses. It reads the run's binding and the
    # disclosed token, and never the attach-only one.
    crossed = crossed([disclosed, host])
    assert crossed =~ host.authority.resources.vault.entry_id
    assert crossed =~ @disclosed_token
    refute crossed =~ @attached_token
  end

  test "a run that attached while its disclosed entry was inactive keeps its work until a " <>
         "token is dispensed to it, and is refused from then on, whatever its entry becomes",
       %{ctx: ctx} do
    host = host!(ctx, true, @disclosed_token, status: "needs_reauth")
    assert host.secrets == %{}

    # Nothing reached it: it holds nothing and keeps its work.
    assert {:ok, admitted} = CallerHost.admit_child(host, @other_ref)
    release!(host, admitted)
    assert {:ok, _listed} = CallerHost.tool_call(host, "tools", "list")

    # The entry is authorized again under the same binding, and the run is
    # handed its token: from that answer on, it holds a readable credential.
    set_status!(ctx, host.entry, "active")
    assert {:ok, @disclosed_token} = token(host)
    assert_holder!(host)

    # It stays one when the entry it read is revoked.
    set_status!(ctx, host.entry, "revoked")
    assert_holder!(host)
    assert length(children(host.execution_id)) == 1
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

    on_exit(fn -> File.rm_rf!(run_dir) end)
    seed = Fixture.lay_seed!(Path.join(run_dir, "seed"), mode: :disclosed)
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, Path.join(run_dir, "data")})
    Prima.Test.Env.put_app_env(:arca, :seed_path, seed)
    # The seed names no published entry, and nothing may be dialled.
    Prima.Test.Env.put_app_env(:cyfr, :registry_url, "127.0.0.1:19")

    # The turn's work stops before the paths it runs under are restored.
    Cyfr.Test.Sandbox.stop_work_on_exit()

    ctx = Fixture.athanor!()

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )
    end)

    :ok = Fixture.bind_key!(ctx, "sk-brain-disclosed-4d81")
    {:ok, ctx: ctx}
  end

  test "a brain bound to a disclosed key answers the person's line", %{ctx: ctx} do
    actor = Sanctum.Context.actor(ctx)
    {:ok, thread} = Arca.Test.Days.thread(actor)
    :ok = Runner.subscribe(ctx.instance, thread.id, ctx.athanor_id)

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
