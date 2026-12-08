# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.External.ProviderSignInTest do
  @moduledoc """
  `mcp_servers.sign_in`, `sign_in_code` and `test` of a brain's row
  through the external gate, against the scripted backends service, the
  test playing the driver whose stand-in login named a page: the page and
  the code the person pastes pass through to the person and to the login,
  and nothing CYFR logs or stores keeps either.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog, only: [with_log: 2]

  alias Cyfr.Test.ChatFixture
  alias Cyfr.Test.ScriptedBackends, as: Scripted
  alias Opus.Brain.Wire

  @root :crypto.strong_rand_bytes(32)

  setup tags do
    Cyfr.Test.Sandbox.setup!(Map.take(tags, [:ownership_timeout, :timeout]))
    Arca.Cache.init()
    fake = Scripted.start(self(), @root)
    _controller = Scripted.supervise_controller(url: fake.url, root: @root, tick_ms: 3_600_000)
    assert_receive {:control, "reconcile", _message, _fields}, 2_000

    {:ok, user} =
      Sanctum.Test.People.linked(%{id: "sign-in-person", provider: "local", verified: true})

    athanor = Sanctum.Test.People.athanor!(user)

    ctx = %{
      Sanctum.TestContext.local(:prism)
      | user_id: user.id,
        athanor_id: athanor.id,
        permissions: MapSet.new([:*])
    }

    {:ok, row} =
      Arca.McpServerStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "claude-code",
        transport: "program",
        mark: "driven",
        url: nil,
        home: "kept",
        config_json: Jason.encode!(%{"command" => "cyfr-claude-code claude", "env" => %{}})
      })

    {:ok, fake: fake, ctx: ctx, row: row}
  end

  defp act(ctx, action, row, args \\ %{}) do
    Sanctum.Gate.call_external(
      "mcp_servers",
      ctx,
      Map.merge(
        %{"action" => action, "name" => row.name, "id" => row.id, "epoch" => row.epoch},
        args
      )
    )
  end

  # The driver of one process the gate's act opened: its session opened in
  # `row`'s folder, its hello written, the one command it is sent read back.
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

    say(fake, row, hello)
    sent()
  end

  defp sent do
    assert_receive {:session, "send", %{"lines" => [line]}, _fields}, 5_000
    Jason.decode!(line)
  end

  defp say(fake, row, event), do: Scripted.write(fake, row.id, Jason.encode!(event))

  test "a sign-in's page and the code the person pastes pass through to them and to the " <>
         "login, and no log, request record, stored row, file or cache entry keeps either",
       %{fake: fake, ctx: ctx, row: row} do
    page = "https://claude.ai/oauth/authorize?state=page-canary-5d1e9b"
    pasted = "code-canary-7c2f41#state-canary-a90b3e"

    # Every level is logged and captured while the sign-in runs.
    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)
    Logger.configure(level: :debug)

    {{signed, finished, line}, log} =
      with_log([level: :debug], fn ->
        task = Task.async(fn -> act(ctx, "sign_in", row) end)
        %{"t" => "sign_in", "id" => id} = driver!(fake, row)
        say(fake, row, %{"t" => "signing_in", "id" => id, "way" => "link_code", "link" => page})
        signed = Task.await(task, 10_000)

        task = Task.async(fn -> act(ctx, "sign_in_code", row, %{"code" => pasted}) end)
        assert %{"t" => "code", "id" => code_id, "code" => ^pasted} = line = sent()
        say(fake, row, %{"t" => "accepted", "id" => code_id})

        %{"t" => "models", "id" => listing} = driver!(fake, row)

        say(fake, row, %{
          "t" => "models",
          "id" => listing,
          "models" => [],
          "access" => [],
          "account" => "signed_in",
          "plan" => "Max"
        })

        {signed, Task.await(task, 10_000), line}
      end)

    assert signed == {:ok, %{name: "claude-code", way: "link_code", auth_link: page, code: nil}}
    assert finished == {:ok, %{name: "claude-code", account: :signed_in, plan: "Max"}}

    # The request log holds both acts, each a success.
    {:ok, records} = Sanctum.RequestLog.list(ctx, tool: "mcp_servers")

    assert %{"sign_in" => "success", "sign_in_code" => "success"} =
             Map.new(records, &{&1.action, &1.status})

    for canary <- [page, pasted] do
      assert ChatFixture.leaks(canary, log: log, cache: Arca.Cache.match(:_), records: records) ==
               [],
             canary
    end

    # The scan finds what is there: the page reached the person, the code
    # the login's driver.
    assert ChatFixture.leaks(page, answer: signed) == [{:term, :answer}]
    assert ChatFixture.leaks(pasted, driver: line) == [{:term, :driver}]
  end

  test "a code with no sign-in under way is refused, and nothing runs", %{ctx: ctx, row: row} do
    assert act(ctx, "sign_in_code", row, %{"code" => "pasted"}) ==
             {:error, {:conflict, "No sign-in of claude-code is under way here; sign in again."}}

    refute_received {:session, "open", _open, _fields}
  end

  test "an API key starts no sign-in and hands no code", %{ctx: ctx, row: row} do
    key = %{ctx | auth_method: :api_key, permissions: MapSet.new([:admin])}

    for {action, args} <- [{"sign_in", %{}}, {"sign_in_code", %{"code" => "pasted"}}] do
      assert {:error,
              %Prima.Refusal{
                stage: :admission,
                reason: {:consent_class_required, {:surface_not_permitted, :api_key}}
              }} = act(key, action, row, args)
    end

    refute_received {:session, "open", _open, _fields}
  end

  test "a test of a brain's row sends its program the check and answers ready or refused, " <>
         "where it answered that a driven program has no tools",
       %{fake: fake, ctx: ctx, row: row} do
    test = fn ->
      Sanctum.Gate.call_external("mcp_servers", ctx, %{"action" => "test", "name" => row.name})
    end

    task = Task.async(test)
    assert %{"t" => "check", "id" => id} = driver!(fake, row)
    say(fake, row, %{"t" => "ready", "id" => id})
    assert Task.await(task, 10_000) == {:ok, %{name: "claude-code", status: "ready"}}

    task = Task.async(test)
    assert %{"t" => "check", "id" => id} = driver!(fake, row)
    words = "Claude Code did not answer CYFR's check: Invalid API key"
    say(fake, row, %{"t" => "refused", "id" => id, "reason" => words})

    assert Task.await(task, 10_000) ==
             {:ok, %{name: "claude-code", status: "refused", error: words}}
  end
end
