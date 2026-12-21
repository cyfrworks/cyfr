# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Programs.UpgradeTest do
  @moduledoc """
  `programs.upgrade` through the external gate, against the scripted
  backends service, the test playing the driver: a person's interactive,
  admin act on a brain's row of their own athanor, the row the press
  showed by its id and epoch. An API key, a person without admin, a row
  that is no brain's, another athanor's row, another row of the name and
  a row changed since run nothing; the driver's refusal is answered in
  its words.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Cyfr.Test.ScriptedBackends, as: Scripted
  alias Opus.Brain.Wire

  @root :crypto.strong_rand_bytes(32)

  setup tags do
    Cyfr.Test.Sandbox.setup!(Map.take(tags, [:ownership_timeout, :timeout]))
    Arca.Cache.init()
    fake = Scripted.start(self(), @root)
    _controller = Scripted.supervise_controller(url: fake.url, root: @root, tick_ms: 3_600_000)
    assert_receive {:control, "reconcile", _message, _fields}, 2_000
    {ctx, _user} = person!("upgrade-person")
    {:ok, fake: fake, ctx: ctx}
  end

  defp person!(key) do
    {:ok, user} = Sanctum.Test.People.linked(%{id: key, provider: "local", verified: true})
    athanor = Sanctum.Test.People.athanor!(user)

    ctx = %{
      Sanctum.TestContext.local(:prism)
      | user_id: user.id,
        athanor_id: athanor.id,
        permissions: MapSet.new([:*])
    }

    {ctx, user}
  end

  defp row!(ctx, name, talk \\ "brain") do
    {:ok, row} =
      Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: name,
        talk: talk,
        home: "kept",
        command: "cyfr-claude-code claude",
        env: %{}
      })

    row
  end

  defp upgrade(ctx, name, id, epoch), do: press(ctx, "upgrade", name, id, epoch)

  defp press(ctx, action, name, id, epoch) do
    Sanctum.Gate.call_external("programs", ctx, %{
      "action" => action,
      "name" => name,
      "id" => id,
      "epoch" => epoch
    })
  end

  defp upgrade_list(ctx),
    do: Sanctum.Gate.call_external("programs", ctx, %{"action" => "list"})

  # The driver of the press's own process: its session opened in `row`'s
  # folder, its hello written, the one command it is sent read back.
  defp driver!(fake, row) do
    assert_receive {:session, "open", %{"mode" => "run", "home_id" => home}, _fields}, 5_000
    assert home == Prima.Instance.Wire.encode_home(Arca.Test.SuiteBoot.instance(), row.id)
    assert_receive {:session, "recv", %{"after" => 0}, _fields}, 5_000

    hello = %{
      "t" => "hello",
      "v" => Wire.version(),
      "driver" => "cyfr-claude-code",
      "boot" => "b"
    }

    Scripted.write(fake, row.id, Jason.encode!(hello))
    assert_receive {:session, "send", %{"lines" => [line]}, _fields}, 5_000
    Jason.decode!(line)
  end

  defp say(fake, row, event), do: Scripted.write(fake, row.id, Jason.encode!(event))

  # A success held to the entry its action declares (`Prima.Operation`'s
  # `answers`), required fields and all.
  defp held(action, entry, result),
    do:
      Prima.Test.Answers.assert_answer(
        Opus.Programs.Operations,
        "programs",
        action,
        entry,
        result
      )

  defp refute_ran, do: refute_received({:session, "open", _open, _fields})

  # A press that must run nothing: no driver opens while it is answered,
  # and then its answer.
  defp runs_nothing(press) do
    task = Task.async(press)
    refute_receive {:session, "open", _open, _fields}, 1_000
    Task.await(task, 10_000)
  end

  test "an API key and a person without admin are refused, and nothing runs", %{ctx: ctx} do
    row = row!(ctx, "claude-code")
    key = %{ctx | auth_method: :api_key, permissions: MapSet.new([:admin])}

    assert {:error,
            %Prima.Refusal{
              stage: :admission,
              reason: {:consent_class_required, {:surface_not_permitted, :api_key}}
            }} = upgrade(key, row.name, row.id, row.epoch)

    member = %{ctx | permissions: MapSet.new([:read])}

    assert {:error, %Prima.Refusal{stage: :admission}} =
             upgrade(member, row.name, row.id, row.epoch)

    refute_ran()
  end

  test "the list names each row's id and epoch, which a press carries, whether a brain runs " <>
         "in it, and what is known of a brain's program",
       %{fake: fake, ctx: ctx} do
    brain = row!(ctx, "claude-code")
    relay = row!(ctx, "relay", "mcp")
    assert {:ok, %{programs: listed}} = upgrade_list(ctx)

    assert Map.new(listed, &{&1.name, Map.take(&1, [:id, :epoch, :brain, :version, :account])}) ==
             %{
               "claude-code" => %{
                 id: brain.id,
                 epoch: brain.epoch,
                 brain: true,
                 version: nil,
                 account: nil
               },
               "relay" => %{id: relay.id, epoch: relay.epoch, brain: false}
             }

    task = Task.async(fn -> upgrade(ctx, brain.name, brain.id, brain.epoch) end)
    %{"id" => id} = driver!(fake, brain)
    say(fake, brain, changed(id))
    assert {:ok, _updated} = Task.await(task, 10_000)

    assert {:ok, %{programs: listed}} = upgrade_list(ctx)
    assert %{version: "2.1.337"} = Enum.find(listed, &(&1.name == "claude-code"))
  end

  defp changed(id),
    do: %{
      "t" => "updated",
      "id" => id,
      "change" => "changed",
      "before" => "2.1.323",
      "after" => "2.1.337"
    }

  test "a row of the caller's own that is no brain's is refused before any driver runs",
       %{ctx: ctx} do
    row = row!(ctx, "relay", "mcp")

    assert upgrade(ctx, row.name, row.id, row.epoch) ==
             {:error,
              {:invalid_argument,
               "'relay' is not a program a brain drives, so CYFR does not update it."}}

    refute_ran()
  end

  test "the driver's refusal is answered in its words", %{fake: fake, ctx: ctx} do
    row = row!(ctx, "claude-code")
    task = Task.async(fn -> upgrade(ctx, row.name, row.id, row.epoch) end)
    assert %{"t" => "update", "id" => id} = driver!(fake, row)

    words =
      "This row's command does not run Claude Code as its installer leaves it, so CYFR does " <>
        "not update it. Edit it to `cyfr-claude-code claude`."

    say(fake, row, %{"t" => "refused", "id" => id, "reason" => words})
    assert Task.await(task, 10_000) == {:error, {:conflict, words}}
  end

  test "a program missing from the row's folder is installed: the answer names no version " <>
         "before",
       %{fake: fake, ctx: ctx} do
    row = row!(ctx, "claude-code")
    task = Task.async(fn -> upgrade(ctx, row.name, row.id, row.epoch) end)
    assert %{"t" => "update", "id" => id} = driver!(fake, row)
    installed = %{"t" => "updated", "id" => id, "change" => "installed", "after" => "2.1.339"}
    say(fake, row, installed)
    installed = Task.await(task, 10_000)
    held("upgrade", "versions", installed)

    assert installed ==
             {:ok, %{name: "claude-code", change: :installed, before: nil, after: "2.1.339"}}
  end

  test "of a same-named pair, the press runs in the caller's own row alone, and one naming " <>
         "the other row's id runs nothing",
       %{fake: fake, ctx: ctx} do
    mine = row!(ctx, "claude-code")
    {other, _user} = person!("upgrade-other")
    theirs = row!(other, "claude-code")

    task = Task.async(fn -> upgrade(ctx, "claude-code", mine.id, mine.epoch) end)
    assert %{"t" => "update", "id" => id} = driver!(fake, mine)
    say(fake, mine, changed(id))
    updated = Task.await(task, 10_000)
    held("upgrade", "versions", updated)

    assert updated ==
             {:ok, %{name: "claude-code", change: :changed, before: "2.1.323", after: "2.1.337"}}

    assert runs_nothing(fn -> upgrade(ctx, "claude-code", theirs.id, theirs.epoch) end) ==
             {:error,
              {:conflict,
               "This program changed since this page showed it, so open the page again."}}
  end

  test "another athanor's row alone is not found, and nothing runs", %{ctx: ctx} do
    {other, _user} = person!("upgrade-stranger")
    theirs = row!(other, "codex")

    assert upgrade(ctx, "codex", theirs.id, theirs.epoch) ==
             {:error, {:not_found, "Program", "codex"}}

    refute_ran()
  end

  test "a check while another model's is out says so by the program's title, whatever the row's " <>
         "name",
       %{fake: fake, ctx: ctx} do
    row = row!(ctx, "cursor")

    check = fn model ->
      Sanctum.Gate.call_external("programs", ctx, %{
        "action" => "test",
        "name" => row.name,
        "model" => model
      })
    end

    task = Task.async(fn -> check.("opus") end)
    assert %{"t" => "check", "id" => id, "model" => "opus"} = driver!(fake, row)

    assert check.("haiku") ==
             {:error,
              {:conflict,
               "Claude Code is being checked on another model. Try again once that is over."}}

    say(fake, row, %{"t" => "ready", "id" => id})
    assert {:ok, %{name: "cursor", status: "ready"}} = Task.await(task, 10_000)
  end

  test "a check that names the row it was shown sends nothing to one changed or made since",
       %{ctx: ctx} do
    row = row!(ctx, "claude-code")
    args = %{"action" => "test", "name" => row.name}
    changed = "This program changed since this page showed it, so open the page again."

    for shown <- [
          %{"id" => row.id, "epoch" => row.epoch + 1},
          %{"id" => "prg_another", "epoch" => row.epoch},
          %{"id" => "prg_another"},
          %{"epoch" => row.epoch + 1}
        ] do
      press = fn -> Sanctum.Gate.call_external("programs", ctx, Map.merge(args, shown)) end
      assert runs_nothing(press) == {:error, {:conflict, changed}}
    end
  end

  test "a row changed since the page showed it is refused in the binding's words, and nothing " <>
         "runs",
       %{ctx: ctx} do
    row = row!(ctx, "claude-code")
    shown = row.epoch

    {1, _} =
      Arca.Repo.update_all(
        from(r in Arca.Schemas.Program, where: r.id == ^row.id),
        set: [epoch: shown + 1]
      )

    assert runs_nothing(fn -> upgrade(ctx, row.name, row.id, shown) end) ==
             {:error,
              {:conflict,
               "This program changed since this page showed it, so open the page again."}}
  end

  # A status is the caller's own row's at the epoch they saw, answered as its
  # driver named it.
  test "a status answers how the caller's own program stands, one member for each thing said",
       %{fake: fake, ctx: ctx} do
    mine = row!(ctx, "claude-code")
    {other, _user} = person!("status-other")
    theirs = row!(other, "claude-code")
    status = fn id, epoch -> press(ctx, "status", mine.name, id, epoch) end

    for {says, stands} <- [
          {%{"program" => "missing", "version" => nil, "account" => nil},
           %{program: :missing, version: nil, account: nil, offers: [:install]}},
          {%{"plan" => "max"}, %{plan: "max"}},
          {%{"account" => "key", "connections" => ["OpenAI"], "offers" => []},
           %{account: :key, connections: ["OpenAI"], offers: []}},
          # It did not say its account.
          {%{"account" => nil}, %{account: nil}}
        ] do
      task = Task.async(fn -> status.(mine.id, mine.epoch) end)
      assert %{"t" => "status", "id" => id} = driver!(fake, mine)
      say(fake, mine, Scripted.status(id, says))
      answer = Task.await(task, 10_000)
      held("status", "standing", answer)

      assert answer ==
               {:ok,
                Map.merge(
                  %{
                    name: "claude-code",
                    program: :available,
                    version: "1.0.0",
                    account: :signed_in,
                    plan: nil,
                    connections: [],
                    offers: [:update, :check]
                  },
                  stands
                )}
    end

    assert {:ok, %{programs: [%{version: "1.0.0", account: nil}]}} = upgrade_list(ctx)

    for {id, epoch} <- [{theirs.id, theirs.epoch}, {mine.id, mine.epoch + 1}] do
      assert runs_nothing(fn -> status.(id, epoch) end) ==
               {:error,
                {:conflict,
                 "This program changed since this page showed it, so open the page again."}}
    end

    key = %{ctx | auth_method: :api_key, permissions: MapSet.new([:admin])}

    assert {:error, %Prima.Refusal{stage: :admission}} =
             press(key, "status", mine.name, mine.id, mine.epoch)

    refute_ran()
  end
end
