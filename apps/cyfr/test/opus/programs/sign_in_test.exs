# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Programs.SignInTest do
  @moduledoc """
  `programs.sign_in` and `test` of a brain's row through the external
  gate, against the scripted backends service. A sign-in is a terminal
  session of the row the caller was shown, started with the one word its
  driver runs its program's login for; what the login prints and what the
  person types pass through to each, and nothing CYFR logs or stores keeps
  either.

  The scan (`ChatFixture.leaks/2`) reads every SQLite table, the files
  under the storage root, the cache, the logs captured at debug and the
  request records. It does not read PostgreSQL or telemetry. That the word
  runs the program's own login, with its words and environment, is held by
  brainwire's `signin_test.go` and each driver's `program_test.go`.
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

  test "each program's sign-in opens a terminal of the shown row with the one word, a session " <>
         "of its own whatever runs",
       %{ctx: ctx} do
    for %{name: name, command: command} <- Opus.Programs.Definition.brains(),
        name != "claude-code" do
      {:ok, _row} = insert(ctx, name, "brain", command)
    end

    for %{name: name} <- Opus.Programs.Definition.brains() do
      {:ok, row} = Arca.ProgramStorage.get(Sanctum.Context.actor(ctx), name)
      {:ok, own} = Opus.Programs.start(ctx, row.id, %{rows: 24, cols: 80, args: []})
      assert_receive {:session, "open", %{"mode" => "terminal", "argv" => []}, _fields}, 5_000
      opened = act(ctx, "sign_in", row)
      held("sign_in", "session", opened)
      assert {:ok, %{session: session, program: ^name, attached: false}} = opened
      assert session != own
      home = Prima.Instance.Wire.encode_home(ctx.instance, row.id)

      assert_receive {:session, "open",
                      %{"mode" => "terminal", "argv" => ["cyfr-sign-in"], "home_id" => ^home},
                      _fields},
                     5_000

      # The general terminal's reuse is never the sign-in.
      open = %{"action" => "open", "name" => name, "reuse" => true}

      assert {:ok, %{session: ^own, attached: true}} =
               Sanctum.Gate.call_external("programs", ctx, open)

      {:ok, running} = Opus.Programs.running(ctx)
      assert for(%{session: id, sign_in: true} <- running, do: id) == [session], name
      for id <- [own, session], do: {:ok, :closed} = Opus.Programs.close(ctx, id)
    end
  end

  test "a sign-in of a row changed or replaced since it was shown, turned off, or no brain's " <>
         "opens nothing",
       %{ctx: ctx, row: row} do
    changed =
      {:error,
       {:conflict, "This program changed since this page showed it, so open the page again."}}

    assert act(ctx, "sign_in", %{row | epoch: row.epoch + 1}) == changed
    assert act(ctx, "sign_in", %{row | id: "prg_another"}) == changed

    {:ok, plain} = insert(ctx, "mine", "terminal", "cyfr-claude-code claude")

    assert act(ctx, "sign_in", plain) ==
             {:error,
              {:invalid_argument,
               "'mine' is not a program a brain drives, so CYFR does not sign it in."}}

    # A word of the caller's is no argument of it.
    assert {:error, _refused} = act(ctx, "sign_in", row, %{"terminal_args" => ["--help"]})

    actor = Sanctum.Context.actor(ctx)
    {:ok, off} = insert(ctx, "cursor", "brain", "cyfr-cursor cursor-agent", false)
    assert {:error, {:invalid_argument, _turned_off}} = act(ctx, "sign_in", off)
    assert {:ok, %{enabled: false}} = Arca.ProgramStorage.get(actor, "cursor")
    refute_received {:session, "open", _open, _fields}
  end

  # The row is read once to compare it with the one shown, and again as its
  # terminal starts: one changed between the two is refused the same.
  for action <- ["sign_in", "open"] do
    test "a #{action} of a row changed as it starts opens nothing", %{ctx: ctx, row: row} do
      changed_as_it_starts(ctx, row, unquote(action))
    end
  end

  defp changed_as_it_starts(ctx, row, action) do
    reads = reads_by_name!(fn _read -> :ok end)
    assert {:ok, %{session: session}} = act(ctx, action, row)
    last = Agent.get(reads, & &1)
    assert last > 0
    {:ok, :closed} = Opus.Programs.close(ctx, session)
    assert_receive {:session, "open", %{"mode" => "terminal"}, _fields}, 5_000

    actor = Sanctum.Context.actor(ctx)
    hosts = %{hosts: ~s(["api.anthropic.com"])}

    reads_by_name!(fn read ->
      if read == last, do: {:ok, _row} = Arca.ProgramStorage.update(actor, row.name, hosts)
    end)

    assert act(ctx, action, row) ==
             {:error,
              {:conflict,
               "This program changed since this page showed it, so open the page again."}}

    assert {:ok, %{epoch: epoch}} = Arca.ProgramStorage.get(actor, row.name)
    assert epoch > row.epoch
    refute_received {:session, "open", _open, _fields}
    assert Opus.Programs.running(ctx) == {:ok, []}
  end

  # Only a sign-in is ended by another page's; the person's own terminal is
  # closed from the list, and says that.
  test "a terminal closed as it opens says so, and not that a sign-in was opened again",
       %{fake: fake, ctx: ctx, row: row} do
    Scripted.hold(fake, "open")
    opening = Task.async(fn -> act(ctx, "open", row) end)
    assert_receive {:held, "open", service}, 5_000
    {:ok, [%{session: session}]} = Opus.Programs.running(ctx)
    _ = Opus.Programs.close(ctx, session)

    assert Task.await(opening, 10_000) ==
             {:error, {:conflict, "Claude Code's terminal was closed as it opened."}}

    send(service, :go)
  end

  # Calls `each` with the number of every read of a program by its name this
  # process makes, once it has answered, and counts them.
  defp reads_by_name!(each) do
    counted = start_supervised!({Agent, fn -> 0 end}, id: make_ref())
    handler = {__MODULE__, make_ref()}
    caller = self()

    :ok =
      :telemetry.attach(
        handler,
        [:arca, :repo, :query],
        fn _event, _measured, %{query: query, source: source}, _config ->
          if self() == caller and source == "programs" and query =~ ~r/^SELECT.*"name" = /s,
            do: each.(Agent.get_and_update(counted, &{&1 + 1, &1 + 1}))
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    counted
  end

  test "one person's sign-in is neither seen nor ended by another's", %{ctx: ctx, row: row} do
    {:ok, %{session: session}} = act(ctx, "sign_in", row)
    {:ok, user} = Sanctum.Test.People.linked(%{id: "another", provider: "local", verified: true})
    athanor = Sanctum.Test.People.athanor!(user)
    other = %{ctx | user_id: user.id, athanor_id: athanor.id}

    assert act(other, "sign_in", row) == {:error, {:not_found, "Program", "claude-code"}}
    assert Opus.Programs.running(other) == {:ok, []}
    assert Opus.Programs.attach(other, session) == {:error, :not_found}
    :ok = Opus.Programs.end_sign_in(other, row.name)
    {:ok, theirs} = insert(other, "claude-code", "brain", row.command)
    {:ok, %{session: another}} = act(other, "sign_in", theirs)
    assert {:ok, [%{session: ^session}]} = Opus.Programs.running(ctx)
    assert {:ok, [%{session: ^another}]} = Opus.Programs.running(other)
  end

  test "what a login prints and what the person types to it reach each other, and no log, " <>
         "request record, stored row, file or cache entry keeps either",
       %{fake: fake, ctx: ctx, row: row} do
    page = "https://claude.ai/oauth/authorize?state=page-canary-5d1e9b"
    pasted = "code-canary-7c2f41#state-canary-a90b3e"

    # Every level is logged and captured while the sign-in runs.
    Prima.Test.Env.configure_logger(level: :debug)

    {{shown, typed}, log} =
      with_log([level: :debug], fn ->
        {:ok, %{session: session}} = act(ctx, "sign_in", row)
        {:ok, _attached} = Opus.Programs.attach(ctx, session)
        Scripted.write(fake, row.id, "If the browser didn't open, visit: " <> page)
        assert_receive {Opus.Programs, ^session, {:bytes, _delivery, %{bytes: shown}}}, 5_000
        :ok = Opus.Programs.input(ctx, session, pasted <> "\r")
        assert_receive {:session, "input", %{"bytes" => typed}, _fields}, 5_000
        :ok = Opus.Programs.end_sign_in(ctx, row.name)
        assert_receive {Opus.Programs, ^session, {:ended, :closed}}, 5_000
        {shown, Base.decode64!(typed)}
      end)

    {:ok, records} = Sanctum.CallLog.list(ctx, tool: "programs")
    assert [%{action: "sign_in", status: "success"}] = records

    for canary <- [page, pasted] do
      assert ChatFixture.leaks(canary, log: log, cache: Arca.Cache.match(:_), records: records) ==
               [],
             canary
    end

    # The scan finds what is there: each reached the one it was for.
    assert ChatFixture.leaks(page, shown: shown) == [{:term, :shown}]
    assert ChatFixture.leaks(pasted, typed: typed) == [{:term, :typed}]
  end

  test "an API key starts no sign-in", %{ctx: ctx, row: row} do
    key = %{ctx | auth_method: :api_key, permissions: MapSet.new([:admin])}

    assert {:error,
            %Prima.Refusal{
              stage: :admission,
              reason: {:consent_class_required, {:surface_not_permitted, :api_key}}
            }} = act(key, "sign_in", row)

    refute_received {:session, "open", _open, _fields}
  end

  defp insert(ctx, name, talk, command, enabled \\ true) do
    Arca.ProgramStorage.insert(Sanctum.Context.actor(ctx), %{
      cap: 0,
      name: name,
      talk: talk,
      home: "kept",
      command: command,
      enabled: enabled,
      env: %{}
    })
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

    # A row has one check at a time: another while one runs opens nothing
    # and is given that one's answer.
    task = Task.async(test)
    assert %{"t" => "check", "id" => id} = driver!(fake, row)
    second = Task.async(test)
    refute_receive {:session, "open", _open, _fields}, 300
    say(fake, row, %{"t" => "ready", "id" => id})

    for asked <- [task, second],
        do: assert(Task.await(asked, 10_000) == {:ok, %{name: "claude-code", status: "ready"}})
  end

  # The command line calls with a key, and a brain's program is checked
  # only for a person at a screen: its list says what the last check
  # answered, as the Aqua page's Check says it, and its test says who may
  # check it instead of calling the program unavailable.
  test "a key's list says a brain's last check as the Aqua page reads it, and a key's test " <>
         "of it is told who may check it, starting nothing",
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

    # The person's check, as the page's Check sends it.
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
