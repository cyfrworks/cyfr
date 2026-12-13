# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

Code.require_file("support/caller_host_helper.exs", __DIR__)

defmodule Cyfr.CredentialHolderTest do
  @moduledoc """
  A run that has read a credential runs no reagent, itself included, and
  calls no tool (`Prima.Authority.credential_holder?/1`): one its attempt
  handed a secret (`secret_get`) or dispensed a token (`oauth_token`), for
  the rest of its life.

  A reagent of the person's own declares a disclose-only key and an OAuth
  need CYFR attaches; its runs are admitted on that manifest, and each
  credential reaches a run through the entry the person's standing always
  for its line names. Each run posts, as its runner's worker service posts them,
  a call of itself, a child and a catalog tool call. A run handed its
  secret is refused all three, and so is a run dispensed its token. A run
  whose entry is attach-only is dispensed nothing and keeps its work: its
  entry's token, a canary, never crosses to its runner, while a disclosed
  entry's dispensed token does, in the same recording. A run whose entry
  is inactive is dispensed nothing and keeps its work until a token is
  dispensed to it, and from then on is refused, whatever becomes of the
  entry.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import Prima.Test.Wait

  alias Cyfr.Test.{CallerHost, HostCaller, TwoServices}
  alias Prima.Authority

  @moduletag :capture_log

  @self_node "r:local.cr-holder"
  @self_ref @self_node <> ":0.1.0"
  @other_node "r:local.cr-target"
  @other_ref @other_node <> ":0.1.0"
  @secret "sk-holder-secret-6f2a91c0"
  @disclosed_token "tok-disclosed-0c4e7a19"
  @attached_token "tok-attached-canary-9b52d3e8"
  @token_line "credential gh google"

  # The holder's manifest: a disclose-only key `api` and an OAuth need
  # `gh` CYFR attaches and the reagent reads itself, which only a
  # disclosed entry meets, the egress each names, the catalog's
  # `tools.list`, and the target as its one dependency.
  @manifest %{
    "name" => "cr-holder",
    "version" => "0.1.0",
    "publisher" => "local",
    "description" => "Credential holder test reagent",
    "needs" => %{
      "api" => %{
        "type" => "api_key:upstream.test",
        "reason" => "to sign the upstream's requests",
        "fields" => ["KEY"],
        "hosts" => ["upstream.test"],
        "disclose" => true
      },
      "gh" => %{
        "type" => "oauth:google",
        "reason" => "to read your calendar",
        "scopes" => ["fixture.scope"],
        "hosts" => ["www.googleapis.com"],
        "attach" => %{"in" => "header", "name" => "Authorization", "template" => "Bearer {value}"},
        "disclose" => true
      }
    },
    "caps" => %{
      "egress" => %{
        "domains" => ["upstream.test", "www.googleapis.com"],
        "methods" => ["GET"],
        "schemes" => ["https"]
      },
      "tools" => ["tools.list"]
    },
    "dependencies" => %{"static" => [%{"ref" => "r:local.cr-target"}]}
  }

  setup tags do
    test_path =
      Path.join(System.tmp_dir!(), "credential_holder_#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(test_path) end)
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})

    Cyfr.Test.Sandbox.setup!(tags)
    Arca.Cache.init()
    TwoServices.watch!()

    # The person signed in on their page: each run's answers are theirs,
    # and a line no answer covers waits on their card.
    {ctx, _user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:prism))

    # Two reagents of different bytes: a target of the holder's own bytes
    # shares its release digest and is called as the holder itself. The
    # target goes first, as the holder's dependency.
    for {metadata, guest} <- [
          {%{name: "cr-target", version: "0.1.0", description: "Credential holder target"},
           :echo},
          {%{name: "cr-holder", version: "0.1.0", manifest: Jason.encode!(@manifest)}, :reagent}
        ] do
      {:ok, _entry} =
        Compendium.Registry.publish_bytes(
          ctx,
          Cyfr.Test.Guests.wasm(guest),
          metadata,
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

  # The holder's attempt, under the authority its manifest grants
  # (`Opus.Admission.root/3`), at its release, naming the entry
  # `:connection` names, or none.
  defp host!(ctx, opts \\ []) do
    {:ok, _ref, reagent} = Opus.Admission.inspect_entry(ctx, @self_ref)
    {:ok, %{authority: authority}} = Opus.Admission.root(ctx, @self_ref)

    CallerHost.attached!(
      ctx: ctx,
      authority: authority,
      entry_ref: @self_ref,
      release_digest: reagent["release_digest"],
      connection: Keyword.get(opts, :connection)
    )
  end

  # The person's own disclosed entry fitting the key `api`.
  defp key_entry!(ctx) do
    {:ok, entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "upstream key",
        kind: "api_key",
        provider_hint: "upstream.test",
        fields: %{"KEY" => @secret},
        disclose: true,
        destination: %{"hosts" => ["upstream.test"], "scheme" => "https"}
      })

    entry
  end

  # The person's own OAuth entry `name` fitting the need `gh`, holding
  # `token`, disclosed or attach-only.
  defp token_entry!(ctx, name, token, disclose) do
    {:ok, entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: name,
        kind: "oauth",
        provider_hint: "google",
        oauth: %{"access_token" => token},
        oauth_scopes: ["fixture.scope"],
        disclose: disclose,
        destination: %{"hosts" => ["www.googleapis.com"], "scheme" => "https"}
      })

    entry
  end

  # The person's standing always for the holder's `line` and `host`'s
  # caller, naming `entry`.
  defp always!(host, line, entry) do
    {:ok, caller} = Opus.Record.caller(host.record)

    assert {:ok, _standing} =
             Sanctum.Questions.set(
               host.ctx,
               "local",
               "cr-holder",
               line,
               Sanctum.Questions.line_digest(line),
               %Prima.Question.Standing{effect: :allow, caller: caller},
               %{vault_entry_id: entry.id}
             )
  end

  defp set_status!(ctx, entry, status) do
    assert {:ok, _} = Arca.VaultStorage.set_status(Sanctum.Context.actor(ctx), entry.id, status)
  end

  defp refused,
    do: %{"type" => "credential_holder", "message" => Prima.Refusal.message(:credential_holder)}

  # A call of itself, a child and a tool call: each refused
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

  defp secret(host, ask_no),
    do: CallerHost.call(host, :secret_get, %{"ask_no" => ask_no, "field" => "KEY"})

  defp token(host, ask_no),
    do: CallerHost.call(host, :oauth_token, %{"ask_no" => ask_no, "provider" => "google"})

  # Everything that crossed to the hosts' runners in this test's one
  # recording: every answer on the wire, and every assignment, each
  # host's own and each child's, read open. Their attach answered an empty
  # object (`Cyfr.Test.AttemptFixtures.attached!/1`).
  defp crossed(hosts) do
    answers = Enum.map(TwoServices.calls(), & &1.answer)

    tokens =
      Enum.map(hosts, & &1.assignment) ++ for(%{"ok" => %{"assignment" => t}} <- answers, do: t)

    assignments =
      Enum.map(tokens, fn token ->
        {:ok, assignment} = Prima.Assignment.read(token)
        assignment
      end)

    inspect([answers, assignments],
      limit: :infinity,
      printable_limit: :infinity
    )
  end

  defp children(parent_id),
    do:
      Arca.Repo.all(from(e in Arca.Schemas.Execution, where: e.parent_execution_id == ^parent_id))

  test "a run handed its secret is refused a call of itself, a child and a tool call, " <>
         "and holds nothing for them",
       %{ctx: ctx} do
    host = host!(ctx)
    always!(host, "secret api", key_entry!(ctx))

    assert {:ok, @secret} = secret(host, 1)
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
    # same run by its one public path, arguments that are not an object,
    # through the run's door as the HostAPI stamps a reagent's call: the two
    # decision rows and the two request-log rows agree in all but the ids,
    # the time and the refusal's class and sentence.
    {:ok, chain} =
      Opus.Attempt.call(
        ctx.instance,
        host.execution_id,
        Cyfr.Test.AttemptFixtures.caller(host),
        :chain
      )

    assert {:error, %Prima.Refusal{class: :invalid_argument} = gate_refusal} =
             Sanctum.Gate.call_in_chain(
               "tools",
               %{chain.ctx | via: :run},
               "not an object",
               chain.authority,
               lineage: %{call_id: chain.call_id}
             )

    ours = decision!(ctx, message)
    gates = decision!(ctx, gate_refusal.message)

    assert comparable(ours, [:call_id, :request_id, :inserted_at, :refusal_class, :reason]) ==
             comparable(gates, [:call_id, :request_id, :inserted_at, :refusal_class, :reason])

    assert comparable(log!(ours), [:id, :request_id, :timestamp, :refusal_class, :error]) ==
             comparable(log!(gates), [:id, :request_id, :timestamp, :refusal_class, :error])

    for row <- [ours, gates], do: assert("req_" <> _ = row.request_id)

    # The refusal came in by the run's door, whatever door its root did.
    assert log!(ours).via == "run"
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

  test "a run whose entry is attach-only keeps its authorised work, and its entry's token " <>
         "never reaches its runner, while a disclosed one's dispensed token does",
       %{ctx: ctx} do
    disclosed_entry = token_entry!(ctx, "calendar disclosed", @disclosed_token, true)
    attached_entry = token_entry!(ctx, "calendar attach-only", @attached_token, false)

    host = host!(ctx, connection: attached_entry.name)

    # A call of itself keeps its cursor; the declared dependency is
    # admitted on its edge, bound to its node.
    assert {:ok, admitted} = CallerHost.admit_child(host, @self_ref)
    self_child = release!(host, admitted)
    {:ok, assignment} = Prima.Assignment.read(admitted["assignment"])
    assert {:ok, %{cursor: {:bound, @self_node}}} = Authority.from_wire(assignment.authority)

    assert {:ok, admitted} = CallerHost.admit_child(host, @other_ref)
    other_child = release!(host, admitted)
    {:ok, assignment} = Prima.Assignment.read(admitted["assignment"])
    assert {:ok, %{cursor: {:bound, @other_node}}} = Authority.from_wire(assignment.authority)

    assert [self_child.execution_id, other_child.execution_id] |> Enum.sort() ==
             host.execution_id |> children() |> Enum.map(& &1.id) |> Enum.sort()

    assert {:ok, _listed} = CallerHost.tool_call(host, "tools", "list")

    # The token's need is one the reagent reads, which an attach-only
    # entry never meets: no answer can allow it, and the run naming it is
    # asked for the disclosed entry alone.
    assert {:error, %Prima.Refusal{reason: :entry_not_offered}} =
             Sanctum.Questions.set(
               ctx,
               "local",
               "cr-holder",
               @token_line,
               Sanctum.Questions.line_digest(@token_line),
               %Prima.Question.Standing{effect: :allow, caller: :person},
               %{vault_entry_id: attached_entry.id}
             )

    assert {:error, "asked", _number} = token(host, 1)
    assert {:ok, [%{entries: [%{vault_entry_id: offered}]}]} = Sanctum.Questions.pending(ctx)
    assert offered == disclosed_entry.id

    # It still holds nothing: its work goes on.
    assert {:ok, _listed} = CallerHost.tool_call(host, "tools", "list")

    # The positive control, in the same recording: a run naming the
    # disclosed entry, which the person's answer allows, is dispensed its
    # token.
    disclosed = host!(ctx, connection: disclosed_entry.name)
    always!(disclosed, @token_line, disclosed_entry)
    assert {:ok, @disclosed_token} = token(disclosed, 1)

    # One scan, once every kind of answer has crossed: the attach, the
    # self-call's and the child's answers and their assignments, the tool's
    # replies and both dispenses. It reads the disclosed token, and never
    # the attach-only one.
    crossed = crossed([disclosed, host])
    assert crossed =~ @disclosed_token
    refute crossed =~ @attached_token
  end

  test "a run whose entry is inactive keeps its work until a token is dispensed to it, " <>
         "and is refused from then on, whatever its entry becomes",
       %{ctx: ctx} do
    entry = token_entry!(ctx, "calendar", @disclosed_token, true)
    host = host!(ctx)
    always!(host, @token_line, entry)
    set_status!(ctx, entry, "needs_reauth")

    # An inactive entry counts for no answer: the line asks the person,
    # and nothing reaches the run, which keeps its work.
    assert {:error, "asked", _number} = token(host, 1)
    assert {:ok, admitted} = CallerHost.admit_child(host, @other_ref)
    release!(host, admitted)
    assert {:ok, _listed} = CallerHost.tool_call(host, "tools", "list")

    # The entry is authorized again, and the run is handed its token: from
    # that answer on, it holds a readable credential.
    set_status!(ctx, entry, "active")
    assert {:ok, @disclosed_token} = token(host, 2)
    assert_holder!(host)

    # It stays one when the entry it read is revoked.
    set_status!(ctx, entry, "revoked")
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
             Runner.send_message(
               %{ctx | origin: :interactive},
               thread.id,
               "@aqua hello",
               :no_chat,
               []
             )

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
