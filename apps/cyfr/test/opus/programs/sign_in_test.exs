# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Programs.SignInTest do
  @moduledoc """
  `programs.sign_in`, `sign_in_code` and `test` of a brain's row
  through the external gate, against the scripted backends service, the
  test playing the driver whose stand-in login named a page: the page and
  the code the person pastes pass through to the person and to the login,
  and nothing CYFR logs or stores keeps either, whether the sign-in
  succeeds or is refused.

  The scan (`ChatFixture.leaks/2`) reads every SQLite table, the files
  under the storage root, the cache, the logs captured at debug and the
  request records. It does not read PostgreSQL, telemetry, or the
  driver's and the backends service's side in Go: what a login's own words
  reach there is held by brainwire's `signin_test.go`.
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
      Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "claude-code",
        talk: "brain",
        home: "kept",
        command: "cyfr-claude-code claude",
        env: %{}
      })

    {:ok, fake: fake, ctx: ctx, row: row}
  end

  defp act(ctx, action, row, args \\ %{}) do
    Sanctum.Gate.call_external(
      "programs",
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

  test "a sign-in's page and the code the person pastes pass through to them and to the " <>
         "login, and no log, request record, stored row, file or cache entry keeps either",
       %{fake: fake, ctx: ctx, row: row} do
    page = "https://claude.ai/oauth/authorize?state=page-canary-5d1e9b"
    pasted = "code-canary-7c2f41#state-canary-a90b3e"

    # Every level is logged and captured while the sign-in runs.
    Prima.Test.Env.configure_logger(level: :debug)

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

    held("sign_in", "sign_in", signed)
    held("sign_in_code", "signed_in", finished)
    assert signed == {:ok, %{name: "claude-code", way: "link_code", auth_link: page, code: nil}}
    assert finished == {:ok, %{name: "claude-code", account: :signed_in, plan: "Max"}}

    # The call log holds both acts, each a success.
    {:ok, records} = Sanctum.CallLog.list(ctx, tool: "programs")

    assert %{"sign_in" => "success", "sign_in_code" => "success"} =
             Map.new(records, &{&1.action, &1.status})

    kept_nowhere!([page, pasted], log, records)

    # The scan finds what is there: the page reached the person, the code
    # the login's driver.
    assert ChatFixture.leaks(page, answer: signed) == [{:term, :answer}]
    assert ChatFixture.leaks(pasted, driver: line) == [{:term, :driver}]
  end

  test "a refused code and a login whose account answer names none are refused in CYFR's " <>
         "own sentences, and no answer, log, request record, stored row, file or cache entry " <>
         "keeps the page or the code",
       %{fake: fake, ctx: ctx, row: row} do
    page = "https://claude.ai/oauth/authorize?state=page-canary-31c8e0"
    pasted = "code-canary-e4b6d2#state-canary-0f9a17"
    refused = "Claude Code did not take that code; sign in again for a new one."
    Prima.Test.Env.configure_logger(level: :debug)

    sign_in = fn ->
      task = Task.async(fn -> act(ctx, "sign_in", row) end)
      %{"t" => "sign_in", "id" => id} = driver!(fake, row)
      say(fake, row, %{"t" => "signing_in", "id" => id, "way" => "link_code", "link" => page})
      assert {:ok, %{auth_link: ^page}} = Task.await(task, 10_000)
      Task.async(fn -> act(ctx, "sign_in_code", row, %{"code" => pasted}) end)
    end

    {answers, log} =
      with_log([level: :debug], fn ->
        task = sign_in.()
        %{"t" => "code", "id" => code_id} = sent()
        say(fake, row, %{"t" => "refused", "id" => code_id, "reason" => refused})
        code_refused = Task.await(task, 10_000)

        task = sign_in.()
        %{"t" => "code", "id" => code_id} = sent()
        say(fake, row, %{"t" => "accepted", "id" => code_id})
        %{"t" => "models", "id" => listing} = driver!(fake, row)
        say(fake, row, %{"t" => "models", "id" => listing, "models" => [], "access" => []})
        [code_refused, Task.await(task, 10_000)]
      end)

    assert answers == [
             {:error, {:conflict, refused}},
             {:error,
              {:conflict,
               "claude-code's own account answer does not say it signed in; sign in again."}}
           ]

    {:ok, records} = Sanctum.CallLog.list(ctx, tool: "programs")
    assert ["error", "error"] = for(%{action: "sign_in_code"} = r <- records, do: r.status)
    kept_nowhere!([page, pasted], log, records)
    assert ChatFixture.leaks(page, answers: answers) == []
    assert ChatFixture.leaks(pasted, answers: answers) == []
  end

  # Neither canary is in the captured log, the cache, the request records,
  # any table or any stored file.
  defp kept_nowhere!(canaries, log, records) do
    for canary <- canaries do
      assert ChatFixture.leaks(canary, log: log, cache: Arca.Cache.match(:_), records: records) ==
               [],
             canary
    end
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

  test "a test of a brain's row sends its program the check and answers ready or refused",
       %{fake: fake, ctx: ctx, row: row} do
    test = fn ->
      Sanctum.Gate.call_external("programs", ctx, %{"action" => "test", "name" => row.name})
    end

    task = Task.async(test)
    assert %{"t" => "check", "id" => id} = driver!(fake, row)
    say(fake, row, %{"t" => "ready", "id" => id})
    checked = Task.await(task, 10_000)
    held("test", "checked", checked)
    assert checked == {:ok, %{name: "claude-code", status: "ready"}}

    # A refused check is a refusal in the program's own words: one signal
    # says the probe failed, and its answer and its record hold them.
    task = Task.async(test)
    assert %{"t" => "check", "id" => id} = driver!(fake, row)
    words = "Claude Code did not answer CYFR's check: Error: 401 Unauthorized"
    say(fake, row, %{"t" => "refused", "id" => id, "reason" => words})
    refused = Task.await(task, 10_000)
    assert refused == {:error, {:conflict, words}}

    {:ok, records} = Sanctum.CallLog.list(ctx, tool: "programs")

    refused_records =
      for %{action: "test", error: error} <- records, is_binary(error), error =~ words, do: error

    assert [_one] = refused_records

    # A row has one check at a time: another while one runs is refused,
    # and opens nothing.
    task = Task.async(test)
    assert %{"t" => "check", "id" => id} = driver!(fake, row)

    assert test.() ==
             {:error, {:conflict, "A check of claude-code is under way; wait for its answer."}}

    refute_received {:session, "open", _open, _fields}
    say(fake, row, %{"t" => "ready", "id" => id})
    assert Task.await(task, 10_000) == {:ok, %{name: "claude-code", status: "ready"}}
  end

  # The command line calls with a key, and a brain's program is checked
  # only for a person at a screen: its list says what the last check
  # answered, as the Aqua page's Check says it, and its test says where the
  # check is made instead of calling the program unavailable.
  test "a key's list says a brain's last check as the Aqua page reads it, and a key's test " <>
         "of it is told where the check is made, starting nothing",
       %{fake: fake, ctx: ctx, row: row} do
    # The person's key, made as the API Keys page makes one, presented as
    # the command line presents it.
    {:ok, %{api_key: raw}} =
      Sanctum.TestContext.create_key(Sanctum.TestContext.issuer!(ctx), %{
        name: "cli",
        scope: ["admin"]
      })

    key = fn ->
      {:ok, key} =
        Sanctum.Caller.establish(ctx.instance, {:api_key, raw}, client_ip: "127.0.0.1", via: :mcp)

      key
    end

    status = fn ->
      {:ok, %{programs: programs} = answer} =
        Sanctum.Gate.call_external("programs", key.(), %{"action" => "list"})

      held("list", "programs", {:ok, answer})
      Enum.find_value(programs, &(&1.name == row.name && &1.status))
    end

    assert status.() == "not checked"

    # The sentence names no control: a row turned off, or a brain the Aqua
    # page does not list, has no Check there, and one never checked has no
    # answer to read.
    {:ok, custom} =
      Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "personal",
        talk: "brain",
        home: "kept",
        command: "cyfr-opencode ~/.opencode/bin/opencode",
        env: %{}
      })

    {:ok, off} =
      Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "opencode",
        talk: "brain",
        home: "kept",
        command: "cyfr-opencode ~/.opencode/bin/opencode",
        enabled: false,
        env: %{}
      })

    for name <- [row.name, custom.name, off.name] do
      assert Sanctum.Gate.call_external("programs", key.(), %{"action" => "test", "name" => name}) ==
               {:error,
                {:conflict,
                 "CYFR checks #{name} only when a person signed in at a screen asks, and this " <>
                   "call is not from one."}}
    end

    refute_received {:session, "open", _open, _fields}

    # The person's check, as the page's Check again sends it.
    check = fn reply ->
      task =
        Task.async(fn ->
          Sanctum.Gate.call_external("programs", ctx, %{"action" => "test", "name" => row.name})
        end)

      assert %{"t" => "check", "id" => id} = driver!(fake, row)
      say(fake, row, Map.put(reply, "id", id))
      Task.await(task, 10_000)
    end

    assert check.(%{"t" => "ready"}) == {:ok, %{name: "claude-code", status: "ready"}}
    assert status.() == "ready"

    assert {:error, {:conflict, _words}} =
             check.(%{"t" => "refused", "reason" => "Claude Code did not answer CYFR's check"})

    assert status.() == "check failed"
  end

  # The driver ships in the image of the part that runs programs, and
  # `cyfr update` brings that part and CYFR to one release: a hello of
  # another wire version says which side is behind and what brings it on.
  test "a test of a brain's row whose driver speaks an older or a newer brain wire says " <>
         "which is behind and that cyfr update brings it current",
       %{fake: fake, ctx: ctx, row: row} do
    test = fn ->
      Sanctum.Gate.call_external("programs", ctx, %{"action" => "test", "name" => row.name})
    end

    for {v, said} <- [
          {Wire.version() - 1,
           "The program's driver speaks an older brain wire than this CYFR. Run `cyfr update` " <>
             "on the machine CYFR runs on, which brings the part that runs programs to this " <>
             "CYFR's release."},
          {Wire.version() + 1,
           "The program's driver speaks a newer brain wire than this CYFR, so this CYFR is the " <>
             "older. Run `cyfr update` on the machine CYFR runs on, which brings CYFR and the " <>
             "part that runs programs to the newest release."}
        ] do
      task = Task.async(test)
      assert_receive {:session, "open", %{"mode" => "run"}, _fields}, 5_000
      assert_receive {:session, "recv", %{"after" => 0}, _fields}, 5_000
      say(fake, row, %{"t" => "hello", "v" => v, "driver" => "cyfr-claude-code", "boot" => "b"})
      assert {:error, reason} = Task.await(task, 10_000)
      assert Sanctum.Refusals.render(reason) == said
      refute_received {:session, "send", _wire, _fields}
    end
  end

  test "a refused check whose program's words carry a header's, a cookie's or a link's " <>
         "credential answers and records them masked",
       %{fake: fake, ctx: ctx, row: row} do
    task =
      Task.async(fn ->
        Sanctum.Gate.call_external("programs", ctx, %{"action" => "test", "name" => row.name})
      end)

    assert %{"t" => "check", "id" => id} = driver!(fake, row)

    words =
      "Claude Code did not answer CYFR's check: Authorization: Bearer SAMPLE-ONLY\n" <>
        "Cookie: test=SAMPLE-ONLY\nhttps://example.invalid/?token=SAMPLE-ONLY"

    said =
      "Claude Code did not answer CYFR's check: Authorization: [REDACTED]\n" <>
        "Cookie: [REDACTED]\nhttps://example.invalid/?token=[REDACTED]"

    say(fake, row, %{"t" => "refused", "id" => id, "reason" => words})

    assert Task.await(task, 10_000) == {:error, {:conflict, said}}

    {:ok, [%{action: "test", error: error}]} = Sanctum.CallLog.list(ctx, tool: "programs")
    assert error =~ said
    refute error =~ "SAMPLE-ONLY"
  end

  # Each carrier `Opus.Brain.detail/1` masks, by its plain rule: a named
  # header's value to the end of its unit, folds included, whatever the
  # case and spacing of its name; the word after a Bearer or Basic word,
  # whatever it is, across a fold too; a URL's userinfo and query values,
  # the URL running past an apostrophe.
  test "a refused check masks every carrier of a credential in the program's words, in its " <>
         "answer and its record",
       %{fake: fake, ctx: ctx, row: row} do
    lead = "Stand-in did not answer CYFR's check: "
    r = Prima.Sanitizer.placeholder()

    samples = [
      {"aUtHorIZaTion \t:  Token SAMPLE-ONLY-123", "aUtHorIZaTion \t: #{r}"},
      {"pRoXy-AuThOrIzAtIoN :\tSAMPLE-ONLY-123", "pRoXy-AuThOrIzAtIoN : #{r}"},
      {"BeArEr SAMPLE-ONLY-123, Bearer SAMPLE-ONLY-456 " <>
         "https://u:SAMPLE-ONLY@host/?a=SAMPLE-ONLY&b=SAMPLE-ONLY",
       "BeArEr #{r} Bearer #{r} https://#{r}@host/?a=#{r}&b=#{r}"},
      {"cOoKiE: t=SAMPLE-ONLY-123; mode=light", "cOoKiE: #{r}"},
      {"SET-cookiE: t=SAMPLE-ONLY-123; Path=/", "SET-cookiE: #{r}"},
      {"https://someone:SAMPLE-ONLY-123@host/", "https://#{r}@host/"},
      {"https://host/?key=SAMPLE-ONLY-123&token=SAMPLE-ONLY-456#place",
       "https://host/?key=#{r}&token=#{r}#place"},
      {"https://host/team's/file?key=SAMPLE-ONLY-123", "https://host/team's/file?key=#{r}"},
      {"Cookie: mode=blue;\n\tsid=SAMPLE-ONLY-123\nthen 403", "Cookie: #{r}\nthen 403"},
      {"Authorization: Token\n SAMPLE-ONLY-123", "Authorization: #{r}"},
      {"Proxy-Authorization:\n\tToken SAMPLE-ONLY-123", "Proxy-Authorization: #{r}"},
      {"Set-Cookie:\n   t=SAMPLE-ONLY-123", "Set-Cookie: #{r}"},
      {"Bearer\n SAMPLE-ONLY-123", "Bearer\n #{r}"},
      {"got Bearer sampleonly from provider", "got Bearer #{r} from provider"},
      {"got Bearer S4MPL3 from provider", "got Bearer #{r} from provider"}
    ]

    # Every sample is answered before any is judged, so a miss shows them all.
    answers =
      for {words, _said} <- samples do
        task =
          Task.async(fn ->
            Sanctum.Gate.call_external("programs", ctx, %{"action" => "test", "name" => row.name})
          end)

        assert %{"t" => "check", "id" => id} = driver!(fake, row)
        say(fake, row, %{"t" => "refused", "id" => id, "reason" => lead <> words})
        {:error, {:conflict, said}} = Task.await(task, 10_000)
        String.replace_prefix(said, lead, "")
      end

    assert answers == Enum.map(samples, &elem(&1, 1))

    {:ok, records} = Sanctum.CallLog.list(ctx, tool: "programs")

    recorded =
      Enum.map(records, &String.replace_prefix(&1.error, lead, ""))

    assert Enum.sort(recorded) == Enum.sort(answers)

    assert Opus.Brain.detail("plain SAMPLE-ONLY-123") == "plain SAMPLE-ONLY-123"
  end
end
