# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Host.EgressTest.UncertainStore do
  @moduledoc false
  # The Local adapter, with a store of the bytes `"restricted bytes"`
  # landing and then answering that it cannot say whether it did: an
  # uncertain write whose bytes are in the store.
  use Arca.Storage.TestDouble

  def put(actor, path, "restricted bytes" = content) do
    with :ok <- super(actor, path, content), do: {:error, :unknown}
  end

  def put(actor, path, content), do: super(actor, path, content)
end

defmodule Opus.Host.EgressTest do
  @moduledoc """
  A guest's outbound target is pinned by CYFR under the calling attempt's
  admitted authority (`Opus.Host.Egress`), in this order: the host
  matched against the stored authority edge's `egress.domains`, denied
  without an edge; a redirect refused unless it names a pin the attempt
  holds and keeps that pin's scheme, host and port; only then the host
  resolved once, IPv4 first and IPv6 only when no IPv4 address resolves,
  so a refused host is never looked up; a metadata address refused
  whatever the policy grants; and a private address refused unless the
  edge grants it. Every `egress_pin_cases` and
  `egress_policy_cases` vector of `tests/fixtures/host_api.json` is
  answered as it names, and every refusal is recorded as a denial of the
  attempt's reagent, by its reference. A request's number is bound to the
  URL the keeper sends it as, so each of its `pinned_urls` is rechecked
  under that URL.

  Names resolve through scripted resolvers and never through the network.
  """

  use ExUnit.Case, async: false

  alias Opus.Host.Egress
  alias Cyfr.Test.AttemptFixtures
  alias Prima.Authority
  alias Prima.Authority.Blob.Edge
  alias Prima.{PinnedTarget, WorkerAuth, WorkerWire}

  @vectors_path Path.expand("../../../../tests/fixtures/host_api.json", __DIR__)
  @external_resource @vectors_path
  @vectors @vectors_path |> File.read!() |> Jason.decode!()

  @window WorkerAuth.window_ms()

  # The resolver the vectors' names are scripted in: each name answers the
  # addresses the test queued for it, in order, and an address literal is
  # answered as `:inet` answers it. Every lookup is noted, so a test can
  # show a name was never resolved. It runs in the calling process, as the
  # pin resolves in the process that asks for it.
  defmodule Resolver do
    @moduledoc false

    def script(name, family, addresses),
      do: Process.put({__MODULE__, name, family}, addresses)

    def looked_up, do: Process.get({__MODULE__, :looked_up}, []) |> Enum.reverse()

    def getaddr(name, family) do
      name = name |> to_string() |> String.downcase()

      Process.put({__MODULE__, :looked_up}, [
        {name, family} | Process.get({__MODULE__, :looked_up}, [])
      ])

      case :inet.parse_strict_address(String.to_charlist(name)) do
        {:ok, ip} when tuple_size(ip) == 4 and family == :inet -> {:ok, ip}
        {:ok, ip} when tuple_size(ip) == 8 and family == :inet6 -> {:ok, ip}
        {:ok, _other_family} -> {:error, :nxdomain}
        {:error, _name} -> scripted(name, family)
      end
    end

    defp scripted(name, family) do
      case Process.get({__MODULE__, name, family}, []) do
        [ip | rest] ->
          Process.put({__MODULE__, name, family}, if(rest == [], do: [ip], else: rest))
          {:ok, ip}

        [] ->
          {:error, :nxdomain}
      end
    end
  end

  # A resolver during whose lookup the run reads a thread.
  defmodule GrowingResolver do
    @moduledoc false

    def getaddr(_name, :inet) do
      {actor, id} = Process.get({__MODULE__, :execution})
      :ok = Arca.Execution.join_threads(actor, id, ["thr_growing"])
      {:ok, {203, 0, 113, 10}}
    end

    def getaddr(_name, _family), do: {:error, :nxdomain}
  end

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    Cyfr.Test.QuestionFixtures.isolate!()

    # Names resolve through the scripted resolver the application names
    # (`Opus.Host.Egress`), restored to what the suite had once the test
    # ends.
    previous = Application.fetch_env(:cyfr, :egress_resolver)

    on_exit(fn ->
      case previous do
        {:ok, resolver} -> Application.put_env(:cyfr, :egress_resolver, resolver)
        :error -> Application.delete_env(:cyfr, :egress_resolver)
      end
    end)

    Application.put_env(:cyfr, :egress_resolver, Resolver)
    :ok
  end

  # `fun` with names resolving through `resolver`, then through the
  # scripted `Resolver` again.
  defp resolving_through(resolver, fun) do
    Application.put_env(:cyfr, :egress_resolver, resolver)

    try do
      fun.()
    after
      Application.put_env(:cyfr, :egress_resolver, Resolver)
    end
  end

  # Each pin is its own call, with a number of its own unless `opts` names
  # one. A covered run's line for the URL's host stands answered first.
  defp pin(fixture, url, purpose, opts \\ []) do
    if Map.get(fixture, :covered), do: always!(fixture, host_line(url))

    {:ok, request} =
      url
      |> PinnedTarget.request_args(purpose, Keyword.get_lazy(opts, :ask_no, &number/0),
        from: Keyword.get(opts, :from),
        recheck: Keyword.get(opts, :recheck, false)
      )
      |> then(fn {:ok, args} -> PinnedTarget.read_request(args) end)

    caller = Keyword.get_lazy(opts, :caller, fn -> AttemptFixtures.caller(fixture) end)

    resolving_through(Keyword.get(opts, :resolver, Resolver), fn ->
      Egress.pin(caller, request)
    end)
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()

  defp denials(fixture) do
    {:ok, rows} =
      Arca.PolicyLog.list(Prima.Actor.in_athanor(instance(), fixture.athanor_id), limit: 100)

    Enum.filter(rows, &(&1.entry_ref == fixture.entry_ref))
  end

  # An authority whose edge's egress allows `domains` and grants the
  # private addresses `private_ips`.
  defp egress(domains, private_ips) do
    %{
      Authority.zero()
      | resources: %Edge{
          egress: %{domains: domains, methods: [], schemes: [], private_ips: private_ips}
        }
    }
  end

  # An edge for the read-threads cases: egress to `domains` and storage
  # reads of `data/`.
  defp reading!(domains) do
    covered!(
      ["storage read data/"],
      %{
        Authority.zero()
        | resources: %Edge{
            egress: %{domains: domains, methods: [], schemes: [], private_ips: []},
            storage: %{paths: ["data/"], actions: ["read", "list", "exists"]}
          }
      }
    )
  end

  defp read_threads(fixture) do
    {:ok, threads} =
      Arca.Execution.read_threads(
        Prima.Actor.in_athanor(instance(), fixture.athanor_id),
        fixture.execution_id
      )

    threads
  end

  # A storage root of the test's own, restored before it is changed.
  defp storage_root! do
    dir =
      Path.join(System.tmp_dir!(), "host_egress_threads_#{System.unique_integer([:positive])}")

    previous = Application.get_env(:arca, :test_storage)

    on_exit(fn ->
      File.rm_rf!(dir)

      if previous,
        do: Application.put_env(:arca, :test_storage, previous),
        else: Application.delete_env(:arca, :test_storage)
    end)

    File.mkdir_p!(dir)
    Application.put_env(:arca, :test_storage, {:local, dir})
  end

  # An edge for a run that writes `data/`: egress to `domains` and every
  # storage action.
  defp writing!(domains) do
    covered!(
      ["storage write data/", "storage append data/", "storage read data/"],
      %{
        Authority.zero()
        | resources: %Edge{
            egress: %{domains: domains, methods: [], schemes: [], private_ips: []},
            storage: %{
              paths: ["data/"],
              actions: ["read", "write", "append", "list", "delete", "exists"]
            }
          }
      }
    )
  end

  defp store!(fixture, action, path, bytes) do
    AttemptFixtures.call(fixture, "storage", %{
      "ask_no" => number(),
      "action" => action,
      "path" => path,
      "content" => Base.encode64(bytes)
    })
  end

  # The run's execution row gone, as retention's purge takes it: its
  # payloads released first, its attempts and write intents with it.
  defp purge!(fixture) do
    actor = Prima.Actor.in_athanor(instance(), fixture.athanor_id)
    {:ok, []} = Arca.ExecutionPayloads.release(actor, [fixture.execution_id])

    {:ok, 1} =
      Arca.Execution.delete_ids(instance(), [fixture.execution_id],
        athanor_id: fixture.athanor_id
      )

    assert {:error, :not_found} = Arca.Execution.read_threads(actor, fixture.execution_id)
  end

  defp read!(fixture, path) do
    assert %{"ok" => %{"content" => _bytes}} =
             AttemptFixtures.call(fixture, "storage", %{
               "ask_no" => number(),
               "action" => "read",
               "path" => path
             })
  end

  defp attached!(domains, private_ips \\ []), do: covered!([], egress(domains, private_ips))

  # An unwatched run of a reagent of its own, shipped into the signed-in
  # person's athanor, under `authority`, each of `lines` and each pin's
  # host line standing answered always for its caller: the declared calls
  # these cases make run unasked.
  defp covered!(lines, authority) do
    ctx = person(:api)

    reagent =
      Cyfr.Test.QuestionFixtures.reagent!(ctx, "egress-#{System.unique_integer([:positive])}")

    fixture =
      AttemptFixtures.attached!(
        ctx: ctx,
        authority: authority,
        entry_ref: Prima.EntryRef.build("r", "local", reagent.name, reagent.version),
        release_digest: reagent.release_digest
      )
      |> Map.merge(%{reagent: reagent, covered: true})

    Enum.each(lines, &always!(fixture, &1))
    fixture
  end

  # The person's standing always for the run's reagent, line and caller.
  defp always!(fixture, line) do
    {:ok, caller} = Opus.Record.caller(fixture.record)

    assert {:ok, _standing} =
             Sanctum.Questions.set(
               fixture.ctx,
               "local",
               fixture.reagent.name,
               line,
               Sanctum.Questions.line_digest(line),
               %Prima.Question.Standing{effect: :allow, caller: caller}
             )
  end

  # The line a pin of `url` raises: its host, lowercased, an IPv6 literal
  # in brackets.
  defp host_line(url) do
    host = String.downcase(URI.parse(url).host)

    case :inet.parse_ipv6strict_address(String.to_charlist(host)) do
      {:ok, _address} -> "http [" <> host <> "]"
      {:error, _not_v6} -> "http " <> host
    end
  end

  defp number, do: System.unique_integer([:positive])

  defp now, do: System.system_time(:millisecond)

  describe "the line" do
    test "a watched run's pin to a declared host asks, and this time only covers its number until the recheck spends it" do
      {fixture, ctx} = watched!(["wttr.in"])
      Resolver.script("wttr.in", :inet, [{203, 0, 113, 30}])
      paris = "https://wttr.in/Paris?format=j1"

      assert {:error, :asked} = pin(fixture, paris, :fetch, ask_no: 3)
      assert {:error, :asked} = pin(fixture, paris, :fetch, ask_no: 3)
      assert [%{preview: %{line: "http wttr.in"}}] = waiting(ctx)
      refute {"wttr.in", :inet} in Resolver.looked_up()

      answer!(ctx, "http wttr.in", %{"effect" => "allow", "lasts" => "once"})

      assert {:ok, %PinnedTarget{ask_no: 3, host: "wttr.in"}} =
               pin(fixture, paris, :fetch, ask_no: 3)

      assert {:ok, %PinnedTarget{ask_no: 3}} = pin(fixture, paris, :fetch, ask_no: 3)

      assert {:error, :call_mismatch} =
               pin(fixture, "https://wttr.in/Berlin?format=j1", :fetch, ask_no: 3)

      assert {:ok, %PinnedTarget{ask_no: 3}} =
               pin(fixture, paris, :fetch, ask_no: 3, recheck: true)

      assert {:error, :spent} = pin(fixture, paris, :fetch, ask_no: 3, recheck: true)
      assert {:error, :spent} = pin(fixture, paris, :fetch, ask_no: 3)

      assert {:error, :asked} = pin(fixture, paris, :fetch, ask_no: 4)
    end

    test "the question names the origin, the call's number and its run, never the path" do
      {fixture, ctx} = watched!(["wttr.in"])
      Resolver.script("wttr.in", :inet, [{203, 0, 113, 30}])

      assert {:error, :asked} = pin(fixture, "https://wttr.in/Paris?format=j1", :fetch, ask_no: 3)
      assert [%{preview: preview}] = waiting(ctx)
      assert preview.operation == "https://wttr.in:443\ncall 3 of run #{fixture.execution_id}"
    end

    test "a person's no answers the number line_denied" do
      {fixture, ctx} = watched!(["wttr.in"])
      Resolver.script("wttr.in", :inet, [{203, 0, 113, 30}])

      assert {:error, :asked} = pin(fixture, "https://wttr.in/", :fetch, ask_no: 3)
      answer!(ctx, "http wttr.in", %{"effect" => "deny", "lasts" => "once"})
      assert {:error, :line_denied} = pin(fixture, "https://wttr.in/", :fetch, ask_no: 3)
      refute {"wttr.in", :inet} in Resolver.looked_up()
    end

    test "always covers the next run of the same caller unasked, and another caller's run asks" do
      {fixture, ctx} = watched!(["wttr.in"])
      Resolver.script("wttr.in", :inet, [{203, 0, 113, 30}])

      assert {:error, :asked} = pin(fixture, "https://wttr.in/", :fetch, ask_no: 1)
      answer!(ctx, "http wttr.in", %{"effect" => "allow", "lasts" => "always"})
      assert {:ok, %PinnedTarget{}} = pin(fixture, "https://wttr.in/", :fetch, ask_no: 1)

      {again, _ctx} = watched!(["wttr.in"], ctx: ctx, reagent: fixture.reagent)
      assert {:ok, %PinnedTarget{ask_no: 1}} = pin(again, "https://wttr.in/", :fetch, ask_no: 1)

      {keyed, _ctx} =
        watched!(["wttr.in"], ctx: %{ctx | api_key_id: "key_other"}, reagent: fixture.reagent)

      assert {:error, :asked} = pin(keyed, "https://wttr.in/", :fetch, ask_no: 1)
    end

    test "a host the edge does not declare is refused with no question" do
      {fixture, ctx} = watched!(["wttr.in"])

      assert {:error, :domain} = pin(fixture, "https://elsewhere.example/", :fetch, ask_no: 1)
      assert waiting(ctx) == []
    end

    test "an unwatched run's uncovered line answers asked and ends the run failed" do
      {fixture, ctx} = watched!(["wttr.in"], ctx: person(:api))
      Resolver.script("wttr.in", :inet, [{203, 0, 113, 30}])

      assert {:error, :asked} = pin(fixture, "https://wttr.in/", :fetch, ask_no: 1)
      assert [%{state: "left"}] = waiting(%{ctx | origin: :interactive})
      refute Process.alive?(fixture.pid)
    end

    test "a run whose time ends at its first request's question closes as not answered" do
      {fixture, _ctx} = watched!(["wttr.in"], timeout_ms: 1_500)
      assert {:error, :asked} = pin(fixture, "https://wttr.in/", :fetch, ask_no: 1)

      assert {:error, %Prima.Refusal{class: :confirmation_required, message: sentence}} =
               AttemptFixtures.time_ends!(fixture)

      assert sentence == Opus.Close.unanswered_sentence(false)
      assert Resolver.looked_up() == []
    end

    # The line is answered and the attempt has said so: what the guest does
    # with a request then refused at its address is its own, and no wait.
    for standing <- [false, true] do
      test "a run that went on from an allowed request its address refused is counted, " <>
             "#{if standing, do: "a standing always", else: "its person"} having allowed it" do
        {fixture, ctx} = watched!(["wttr.in"], timeout_ms: 1_500)
        url = "https://wttr.in/"

        if unquote(standing) do
          always!(fixture, host_line(url))
        else
          assert {:error, :asked} = pin(fixture, url, :fetch, ask_no: 1)
          answer!(ctx, "http wttr.in", %{"effect" => "allow", "lasts" => "once"})
        end

        assert {:error, :resolution} = pin(fixture, url, :fetch, ask_no: 1)
        assert waiting(ctx) == []

        assert {:error, {:uncertain, "Execution timeout after 1500ms"}} =
                 AttemptFixtures.time_ends!(fixture)

        assert AttemptFixtures.unreaped(fixture) == 1
      end
    end

    # A request can fail once it was sent, and CYFR is not told how it
    # ended: a run that made one closes uncertain, though its next one
    # only waited at its question.
    test "a run let through to a request before its time ended at a question closes uncertain" do
      {fixture, ctx} = watched!(["wttr.in"], timeout_ms: 1_500)

      Resolver.script("wttr.in", :inet, [{203, 0, 113, 30}])
      url = "https://wttr.in/"

      assert {:error, :asked} = pin(fixture, url, :fetch, ask_no: 1)
      answer!(ctx, "http wttr.in", %{"effect" => "allow", "lasts" => "once"})
      assert {:ok, %PinnedTarget{}} = pin(fixture, url, :fetch, ask_no: 1)
      assert {:ok, %PinnedTarget{}} = pin(fixture, url, :fetch, ask_no: 1, recheck: true)
      assert {:error, :asked} = pin(fixture, url, :fetch, ask_no: 2)

      assert {:error, {:uncertain, "Execution timeout after 1500ms"}} =
               AttemptFixtures.time_ends!(fixture)

      # It only waited at its time, so its kill is not counted.
      assert AttemptFixtures.unreaped(fixture) == 0
    end
  end

  # A run of a reagent shipped into the person's athanor, whose edge
  # allows `domains`, admitted through the person's own session unless
  # `opts` names another context: its lines are asked of the person. Its
  # time is `opts`' `:timeout_ms`, or the fixture's own.
  defp watched!(domains, opts \\ []) do
    ctx = Keyword.get_lazy(opts, :ctx, fn -> person(:prism) end)

    reagent =
      Keyword.get_lazy(opts, :reagent, fn -> Cyfr.Test.QuestionFixtures.reagent!(ctx) end)

    fixture =
      AttemptFixtures.attached!(
        ctx: ctx,
        authority: egress(domains, []),
        entry_ref: Prima.EntryRef.build("r", "local", reagent.name, reagent.version),
        release_digest: reagent.release_digest,
        timeout_ms: Keyword.get(opts, :timeout_ms, 60_000)
      )

    {Map.put(fixture, :reagent, reagent), ctx}
  end

  # A signed-in person's context, admitted through `path`: the recipient
  # a run's question goes to.
  defp person(path),
    do: path |> Sanctum.TestContext.local() |> Sanctum.TestContext.person!() |> elem(0)

  defp waiting(ctx) do
    {:ok, waiting} = Sanctum.Questions.pending(ctx)
    waiting
  end

  defp answer!(ctx, line, json) do
    [%{ref: ref}] = Enum.filter(waiting(ctx), &(&1.preview.line == line))
    {:ok, answer} = Prima.Question.Answer.decode(json)
    assert {:ok, _answered} = Sanctum.Questions.answer(ctx, ref, answer)
  end

  describe "the egress_pin cases of tests/fixtures/host_api.json" do
    test "each is pinned or refused as it names under an edge allowing every host" do
      assert Enum.map(@vectors["egress_pin_cases"], & &1["name"]) ==
               ~w(fetch stream redirect denied metadata resolution redirect_credentials)

      # The addresses the vectors answer: the fetch's, then the redirect's
      # hop to the same host.
      Resolver.script("api.example.test", :inet, [{203, 0, 113, 10}, {203, 0, 113, 11}])
      Resolver.script("login.other.test", :inet, [{203, 0, 113, 50}])

      fixture = attached!(["*"])
      run_cases(fixture, @vectors["egress_pin_cases"])

      # The hop to another origin was refused before its name was resolved.
      refute Enum.any?(Resolver.looked_up(), fn {host, _family} -> host == "login.other.test" end)

      assert fixture |> denials() |> Enum.map(& &1.decision) == List.duplicate("denied", 4)
    end
  end

  describe "the pinned_urls of tests/fixtures/host_api.json" do
    test "each guest's URL is pinned as it names, and only the keeper's recheck with the URL it sends spends its number" do
      Resolver.script("api.example.test", :inet, [{203, 0, 113, 10}])
      fixture = attached!(["*"])
      cases = @vectors["pinned_urls"]
      forms = cases |> Enum.map(& &1["form"]) |> Enum.uniq()
      assert length(cases) >= 15 and length(forms) >= 10

      for c <- cases do
        number = number()

        assert {:ok, %PinnedTarget{scheme: scheme, host: host, port: port, ask_no: ^number}} =
                 pin(fixture, c["url"], :fetch, ask_no: number),
               c["why"]

        assert %{"scheme" => scheme, "host" => host, "port" => port} == c["pin"], c["why"]

        # A request the keeper would send apart is another request.
        for other <- forms, other != c["form"] do
          assert {:error, :call_mismatch} =
                   pin(fixture, other, :fetch, ask_no: number, recheck: true),
                 "#{c["why"]}: #{other}"
        end

        assert {:ok, %PinnedTarget{ask_no: ^number}} =
                 pin(fixture, c["form"], :fetch, ask_no: number, recheck: true),
               c["why"]

        assert {:error, :spent} = pin(fixture, c["form"], :fetch, ask_no: number, recheck: true),
               c["why"]
      end
    end
  end

  describe "the read threads" do
    test "a run that read data/ and a thread is pinned a host its grant allows, and nothing of what it read is checked" do
      storage_root!()
      Resolver.script("api.example.test", :inet, [{203, 0, 113, 10}])
      fixture = reading!(["api.example.test"])

      :ok =
        Arca.put(Sanctum.Context.actor(fixture.ctx), ["data", "notes.txt"], "restricted",
          threads: ["thr_notes"]
        )

      read!(fixture, "data/notes.txt")

      :ok =
        Arca.Execution.join_threads(
          Prima.Actor.in_athanor(instance(), fixture.athanor_id),
          fixture.execution_id,
          ["thr_read"]
        )

      assert read_threads(fixture) == ["thr_notes", "thr_read"]

      assert {:ok, %PinnedTarget{host: "api.example.test"}} =
               pin(fixture, "https://api.example.test/send", :fetch)

      assert denials(fixture) == []
    end

    test "a pin joins nothing to the run, and another host under the same pattern is pinned too" do
      Resolver.script("api.x.test", :inet, [{203, 0, 113, 10}])
      Resolver.script("other.x.test", :inet, [{203, 0, 113, 11}])
      fixture = reading!(["*.x.test"])

      assert {:ok, %PinnedTarget{}} = pin(fixture, "https://api.x.test/a", :fetch)
      assert {:ok, %PinnedTarget{}} = pin(fixture, "https://API.x.test/b", :fetch)
      assert {:ok, %PinnedTarget{}} = pin(fixture, "https://other.x.test/", :fetch)
      assert read_threads(fixture) == []
    end

    test "a thread the run joins while the name resolves stays among its read threads, and the host is pinned" do
      fixture = reading!(["api.example.test"])

      Process.put(
        {GrowingResolver, :execution},
        {Prima.Actor.in_athanor(instance(), fixture.athanor_id), fixture.execution_id}
      )

      assert {:ok, %PinnedTarget{}} =
               pin(fixture, "https://api.example.test/send", :fetch, resolver: GrowingResolver)

      assert read_threads(fixture) == ["thr_growing"]
      assert denials(fixture) == []
    end

    @tag :capture_log
    test "a run that reads what an earlier run wrote holds that run's read threads, also once the writer is purged" do
      storage_root!()
      Resolver.script("api.example.test", :inet, [{203, 0, 113, 10}, {203, 0, 113, 10}])

      # Run 1 has read a thread, and writes what it made of it.
      writer = writing!(["api.example.test"])

      :ok =
        Arca.Execution.join_threads(
          Prima.Actor.in_athanor(instance(), writer.athanor_id),
          writer.execution_id,
          ["thr_note"]
        )

      assert %{"ok" => %{"written" => true}} =
               store!(writer, "write", "data/x.txt", "from a thread's post")

      # Run 2 reads the object, and holds what run 1 read.
      reader = reading!(["api.example.test"])
      read!(reader, "data/x.txt")
      assert read_threads(reader) == ["thr_note"]

      # The writer's execution is purged; the object keeps its read threads.
      purge!(writer)
      late = reading!(["api.example.test"])
      read!(late, "data/x.txt")
      assert read_threads(late) == ["thr_note"]
    end

    @tag :capture_log
    test "an uncertain overwrite by a run that read a thread is never read: a clean append and a later read carry the clean object and its suffix" do
      storage_root!()
      previous = Application.get_env(:arca, :test_storage_adapter)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:arca, :test_storage_adapter, previous),
          else: Application.delete_env(:arca, :test_storage_adapter)
      end)

      Application.put_env(:arca, :test_storage_adapter, Opus.Host.EgressTest.UncertainStore)
      Resolver.script("api.example.test", :inet, [{203, 0, 113, 10}])
      actor = Sanctum.Context.actor(Sanctum.TestContext.local(:api))

      # A clean object, settled.
      clean = writing!(["api.example.test"])
      assert %{"ok" => %{"written" => true}} = store!(clean, "write", "data/y.txt", "clean;")

      # The overwrite of a writer that read a thread lands and is uncertain.
      restricted = writing!(["api.example.test"])
      :ok = Arca.Execution.join_threads(actor, restricted.execution_id, ["thr_restricted"])

      assert :unanswered == store!(restricted, "write", "data/y.txt", "restricted bytes")

      # A clean run appends, and the uncertain writer is purged.
      assert %{"ok" => %{"appended" => true}} = store!(clean, "append", "data/y.txt", "suffix")
      purge!(restricted)

      # A later run reads the clean object and its suffix, and sends it.
      sender = reading!(["api.example.test"])

      assert %{"ok" => %{"content" => content}} =
               AttemptFixtures.call(sender, "storage", %{
                 "ask_no" => number(),
                 "action" => "read",
                 "path" => "data/y.txt"
               })

      assert Base.decode64!(content) == "clean;suffix"
      assert read_threads(sender) == []
      assert {:ok, %PinnedTarget{}} = pin(sender, "https://api.example.test/send", :fetch)

      # The restricted bytes are nowhere a reader can name them.
      assert {:ok, [["data", "y.txt"]]} = Arca.list_recursive(actor, ["data"])
      assert {:error, :forbidden} = Arca.list_recursive(actor, ["objects"])
    end
  end

  describe "the egress_policy_cases of tests/fixtures/host_api.json" do
    test "each is pinned or refused as it names, in order, under the edge's domains" do
      cases = @vectors["egress_policy_cases"]

      assert Enum.map(cases, & &1["name"]) ==
               ~w(fetch outside_domains redirect_other_port redirect_default_port
                  redirect_other_host fetch_ipv6 redirect_ipv6_spelling)

      [domains] = cases |> Enum.map(& &1["domains"]) |> Enum.uniq()

      # The fetch's address, then the one every later hop to the same host
      # is answered. The hosts the cases refuse resolve to nothing, and are
      # never asked for.
      Resolver.script("api.example.test", :inet, [{203, 0, 113, 10}, {203, 0, 113, 11}])

      fixture = attached!(domains)
      pins = run_cases(fixture, cases)

      # A first fetch outside the domains, and a hop to another origin,
      # were refused before their hosts were resolved.
      looked_up = Enum.map(Resolver.looked_up(), fn {host, _family} -> host end)
      refute "outside.example.org" in looked_up
      refute "static.cdn.example.test" in looked_up

      # `expect` is what the decision was made of: the host against the
      # domains, and a redirect's URL against the URL of the pin it names.
      urls = Map.new(cases, fn vector -> {vector["name"], args(vector)["url"]} end)
      pin_urls = Map.new(pins, fn {vector_id, {name, _minted}} -> {vector_id, urls[name]} end)

      for vector <- cases do
        %{"url" => url} = args = args(vector)
        expect = vector["expect"]

        assert expect["domain_allowed"] ==
                 Prima.Network.domain_allowed?(URI.parse(url).host, domains),
               vector["name"]

        if from = args["from"] do
          assert expect["same_origin"] == Prima.Network.same_origin?(url, pin_urls[from]),
                 vector["name"]
        end
      end

      # Each refusal is recorded once: the host outside the domains as the
      # domain refusal it is, the two hops to another origin as denials.
      rows = denials(fixture)
      assert Enum.map(rows, & &1.decision) == List.duplicate("denied", 3)

      assert rows |> Enum.map(& &1.event_type) |> Enum.sort() ==
               ~w(denied denied domain_blocked)
    end
  end

  # Drive a section's cases in order, each redirect's `from` bound to the
  # pin this attempt was answered for the vector's pin of that id, and
  # each answer compared with the vector's, the pin's minted id and its
  # expiry aside. Answers the vector's pin ids, each with the name of the
  # case it answered and the id minted for it.
  defp run_cases(fixture, cases) do
    Enum.reduce(cases, %{}, fn vector, pins ->
      args = args(vector)

      args =
        case args do
          %{"from" => from} -> %{args | "from" => pins |> Map.fetch!(from) |> elem(1)}
          args -> args
        end

      assert {:ok, request} = PinnedTarget.read_request(args)
      always!(fixture, host_line(args["url"]))

      before = now()
      answer = Egress.pin(AttemptFixtures.caller(fixture), request)
      at = now()
      expected = Jason.decode!(vector["answer"])

      case WorkerWire.read_answer(expected) do
        {:ok, wire} ->
          assert {:ok, %PinnedTarget{} = pin} = answer, vector["name"]
          pinned = PinnedTarget.to_wire(pin)
          assert Map.drop(pinned, ["id", "expires_at"]) == Map.drop(wire, ["id", "expires_at"])
          assert pin.expires_at in (before + @window)..(at + @window)
          assert wire["expires_at"] == vector["fields"]["ts"] + @window
          assert PinnedTarget.valid_id?(pin.id)
          Map.put(pins, wire["id"], {vector["name"], pin.id})

        {:error, name, %{}} ->
          assert {:error, String.to_existing_atom(name)} == answer, vector["name"]
          pins
      end
    end)
  end

  defp args(vector) do
    %{"v" => 4, "op" => "egress_pin", "args" => args} = Jason.decode!(vector["body"])
    args
  end

  describe "the address" do
    test "is resolved IPv4 first, and IPv6 only when no IPv4 address resolves" do
      fixture = attached!(["*"])

      assert {:ok, %PinnedTarget{ip: "203.0.113.20", family: 4, host: "dual.test"}} =
               pin(fixture, "https://dual.test/", :fetch, resolver: Sanctum.Test.Resolver)

      assert {:ok, %PinnedTarget{ip: "2001:db8::30", family: 6, host: "v6only.test", port: 8443}} =
               pin(fixture, "https://v6only.test:8443/x?q=1", :stream,
                 resolver: Sanctum.Test.Resolver
               )

      # An IPv6 literal is carried in brackets, as the Host header and the
      # certificate name it.
      assert {:ok, %PinnedTarget{ip: "2001:db8::20", family: 6, host: "[2001:db8::20]"}} =
               pin(fixture, "http://[2001:db8::20]:8080/events", :stream)

      assert {:error, :resolution} =
               pin(fixture, "https://nonexistent.test/", :fetch, resolver: Sanctum.Test.Resolver)
    end

    test "is private only where the stored authority's edge grants it" do
      granted = attached!(["*"], ["10.0.0.0/8"])

      assert {:ok, %PinnedTarget{ip: "10.0.0.5", family: 4}} =
               pin(granted, "http://private.test/admin", :fetch, resolver: Sanctum.Test.Resolver)

      assert {:error, :denied} = pin(granted, "http://192.168.1.10/", :fetch)

      # An edge allowing every host grants no private address it does not name.
      public_only = attached!(["*"])
      assert {:error, :denied} = pin(public_only, "http://10.0.0.5/", :fetch)
      assert {:ok, %PinnedTarget{}} = pin(public_only, "https://203.0.113.10/", :fetch)
    end

    test "is never granted by the operator's private-egress targets" do
      previous = Application.fetch_env(:sanctum, :private_egress_targets)
      Application.put_env(:sanctum, :private_egress_targets, ["10.0.0.0/8", "private.test"])

      on_exit(fn ->
        case previous do
          {:ok, targets} -> Application.put_env(:sanctum, :private_egress_targets, targets)
          :error -> Application.delete_env(:sanctum, :private_egress_targets)
        end
      end)

      fixture = attached!(["*"])

      assert {:error, :denied} =
               pin(fixture, "http://private.test/", :fetch, resolver: Sanctum.Test.Resolver)

      assert {:error, :denied} = pin(fixture, "http://10.0.0.5/", :fetch)
    end

    test "at a metadata address is refused before any policy, whatever the edge grants" do
      fixture = attached!(["*"], ["169.254.0.0/16", "fe80::/10"])

      assert {:error, :metadata} = pin(fixture, "http://169.254.169.254/latest/", :fetch)

      assert {:error, :metadata} =
               pin(fixture, "http://metadata.test/", :fetch, resolver: Sanctum.Test.Resolver)

      assert [_, _] = denials(fixture)
    end
  end

  describe "the host" do
    test "is pinned only where the edge's egress domains allow it" do
      fixture = attached!(["public.test", "*.example.test"])
      resolver = [resolver: Sanctum.Test.Resolver]

      assert {:ok, %PinnedTarget{host: "public.test"}} =
               pin(fixture, "https://public.test/", :fetch, resolver)

      Resolver.script("api.example.test", :inet, [{203, 0, 113, 10}])
      Resolver.script("example.test", :inet, [{203, 0, 113, 10}])
      Resolver.script("api.example.test.evil.test", :inet, [{203, 0, 113, 10}])
      Resolver.script("dual.test", :inet, [{203, 0, 113, 20}])

      # Matched case-folded.
      for url <- ["https://api.example.test/", "https://API.Example.TEST/"] do
        assert {:ok, %PinnedTarget{host: "api.example.test"}} = pin(fixture, url, :fetch), url
      end

      # The wildcard names every name below its base, and neither the base
      # itself nor a name that only contains it.
      for url <- ["https://example.test/", "https://api.example.test.evil.test/"] do
        assert {:error, :domain} = pin(fixture, url, :fetch), url
      end

      # A name outside the domains, and an IPv6 literal the domains do not
      # spell.
      assert {:error, :domain} = pin(fixture, "https://dual.test/", :fetch)
      assert {:error, :domain} = pin(fixture, "http://[2001:db8::20]:8080/", :stream)

      # No name the domains refuse was looked up.
      looked_up = Enum.map(Resolver.looked_up(), fn {host, _family} -> host end)

      for host <- ~w(example.test api.example.test.evil.test dual.test 2001:db8::20),
          do: refute(host in looked_up, host)

      rows = denials(fixture)
      assert length(rows) == 4
      assert Enum.all?(rows, &(&1.event_type == "domain_blocked"))
      assert Enum.any?(rows, &(&1.decision_reason =~ "[2001:db8::20]"))
    end

    test "is refused for its domain under an authority with no egress edge, and allowed by \"*\"" do
      for authority <- [
            Authority.zero(),
            %{Authority.zero() | resources: :none},
            %{Authority.zero() | resources: %Edge{}}
          ] do
        fixture =
          AttemptFixtures.attached!(ctx: Sanctum.TestContext.local(:api), authority: authority)

        assert {:error, :domain} = pin(fixture, "https://203.0.113.10/", :fetch)
        assert {:error, :domain} = pin(fixture, "http://[2001:db8::20]:8080/", :stream)
        assert [_, _] = denials(fixture)
      end

      assert Resolver.looked_up() == []

      fixture = attached!(["*"])
      assert {:ok, %PinnedTarget{}} = pin(fixture, "https://203.0.113.10/", :fetch)
      assert {:ok, %PinnedTarget{}} = pin(fixture, "http://[2001:db8::20]:8080/", :stream)
    end
  end

  describe "a redirect" do
    test "keeps the pin's credentials only on its own scheme, host and port" do
      fixture = attached!(["*"])
      Resolver.script("api.example.test", :inet, [{203, 0, 113, 10}])
      Resolver.script("other.example.test", :inet, [{203, 0, 113, 12}])

      assert {:ok, %PinnedTarget{id: from, expires_at: expires_at}} =
               pin(fixture, "https://api.example.test/a", :fetch)

      for url <- ["https://API.example.test/b", "https://api.example.test:443/b"] do
        assert {:ok, %PinnedTarget{host: "api.example.test", port: 443}} =
                 pin(fixture, url, :redirect, from: from),
               url
      end

      for url <- [
            "http://api.example.test/b",
            "https://api.example.test:8443/b",
            "https://other.example.test/b"
          ] do
        assert {:error, :redirect_credentials} = pin(fixture, url, :redirect, from: from), url
      end

      # A pin this attempt was never answered, or another attempt's.
      other = attached!(["*"])
      assert {:ok, %PinnedTarget{id: others}} = pin(other, "https://api.example.test/a", :fetch)

      for id <- ["pin_unknown", others] do
        assert {:error, :redirect_credentials} =
                 pin(fixture, "https://api.example.test/b", :redirect, from: id)
      end

      # Kept a window past its own expiry, while its request may still be
      # answered; a row past its keep is refused, and the sweep drops it.
      key = {AttemptFixtures.caller(fixture).attempt, from}
      assert [{^key, _origin, keep_until}] = :ets.lookup(Egress, key)
      assert keep_until == expires_at + @window

      true = :ets.update_element(Egress, key, {3, now() - 1})

      assert {:error, :redirect_credentials} =
               pin(fixture, "https://api.example.test/c", :redirect, from: from)

      send(Egress.Pins, :sweep)
      :sys.get_state(Egress.Pins)
      assert :ets.lookup(Egress, key) == []
    end

    test "that its names refuse is never resolved" do
      fixture = attached!(["*.example.test"])
      Resolver.script("api.example.test", :inet, [{203, 0, 113, 10}])
      Resolver.script("other.example.test", :inet, [{203, 0, 113, 12}])
      Resolver.script("outside.example.org", :inet, [{203, 0, 113, 60}])

      assert {:ok, %PinnedTarget{id: from}} = pin(fixture, "https://api.example.test/a", :fetch)

      # Outside the domains, to another origin within them, to another
      # port of the pin's host, and from a pin the attempt does not hold.
      assert {:error, :domain} =
               pin(fixture, "https://outside.example.org/b", :redirect, from: from)

      for {url, from} <- [
            {"https://other.example.test/b", from},
            {"https://api.example.test:8443/b", from},
            {"https://api.example.test/b", "pin_unknown"}
          ] do
        assert {:error, :redirect_credentials} = pin(fixture, url, :redirect, from: from), url
      end

      # The fetch's lookup is the only one.
      assert Resolver.looked_up() == [{"api.example.test", :inet}]
    end

    test "on its pin's origin is still decided on the address it resolves to" do
      fixture = attached!(["api.example.test"])

      Resolver.script("api.example.test", :inet, [
        {203, 0, 113, 10},
        {10, 0, 0, 7},
        {169, 254, 169, 254}
      ])

      assert {:ok, %PinnedTarget{id: from}} = pin(fixture, "https://api.example.test/a", :fetch)

      # A private address the edge does not grant, then a metadata address.
      assert {:error, :denied} = pin(fixture, "https://api.example.test/b", :redirect, from: from)

      assert {:error, :metadata} =
               pin(fixture, "https://api.example.test/c", :redirect, from: from)
    end

    test "across IPv6 spellings of one address is on one origin" do
      fixture = attached!(["2001:db8::20", "2001:0db8:0:0:0:0:0:20"])

      assert {:ok, %PinnedTarget{id: from}} =
               pin(fixture, "http://[2001:db8::20]:8080/events", :stream)

      assert {:ok, %PinnedTarget{host: "[2001:0db8:0:0:0:0:0:20]", port: 8080}} =
               pin(fixture, "http://[2001:0db8:0:0:0:0:0:20]:8080/next", :redirect, from: from)

      assert {:error, :redirect_credentials} =
               pin(fixture, "http://[2001:db8::20]:8081/next", :redirect, from: from)
    end
  end

  describe "a refusal" do
    test "is recorded as a denial of the attempt's reagent, naming its host and never its URL" do
      fixture = attached!(["*.example.test", "10.0.0.5", "169.254.169.254", "*.invalid"])
      Resolver.script("api.example.test", :inet, [{203, 0, 113, 10}])
      Resolver.script("login.other.test", :inet, [{203, 0, 113, 50}])
      assert {:ok, %PinnedTarget{id: from}} = pin(fixture, "https://api.example.test/", :fetch)

      assert {:error, :denied} = pin(fixture, "http://10.0.0.5/a?token=sk-denied", :fetch)
      assert {:error, :metadata} = pin(fixture, "http://169.254.169.254/b?token=sk-meta", :fetch)

      assert {:error, :resolution} =
               pin(fixture, "https://nothing.example.invalid/c?token=sk-dns", :fetch)

      assert {:error, :domain} = pin(fixture, "https://login.other.test/d?token=sk-out", :fetch)

      assert {:error, :redirect_credentials} =
               pin(fixture, "https://api.example.test:8443/e?token=sk-hop", :redirect, from: from)

      rows = denials(fixture)
      assert length(rows) == 5

      # The host outside the domains is the one row recorded as the domain
      # refusal it is.
      assert rows |> Enum.map(& &1.event_type) |> Enum.frequencies() ==
               %{"denied" => 4, "domain_blocked" => 1}

      for row <- rows do
        assert row.decision == "denied"
        assert row.athanor_id == fixture.athanor_id
        refute row.decision_reason =~ "sk-"
        refute row.decision_reason =~ "?"
      end

      reasons = Enum.map_join(rows, "\n", & &1.decision_reason)

      for host <-
            ~w(10.0.0.5 169.254.169.254 nothing.example.invalid login.other.test api.example.test),
          do: assert(reasons =~ host)
    end

    test "is led by the purpose it was asked for, an attached request's recorded as its own" do
      fixture = attached!(["api.example.test"])
      Resolver.script("api.example.test", :inet, [{203, 0, 113, 10}])

      attached = fn url ->
        Egress.pin(AttemptFixtures.caller(fixture), %{
          url: url,
          purpose: :attached,
          from: nil,
          ask_no: number()
        })
      end

      # The control plane's own pin is decided as a guest's fetch is.
      assert {:ok, %PinnedTarget{ip: "203.0.113.10"}} = attached.("https://api.example.test/")
      assert {:error, :domain} = attached.("https://other.test/a?token=sk-attached")
      assert {:error, :domain} = pin(fixture, "https://other.test/b?token=sk-fetched", :fetch)

      assert fixture |> denials() |> Enum.map(& &1.decision_reason) |> Enum.sort() == [
               "attached: host other.test is not in the egress domains",
               "fetch: host other.test is not in the egress domains"
             ]

      # A runner never asks for it.
      assert %{"v" => 4, "error" => "malformed"} =
               AttemptFixtures.call(fixture, "egress_pin", %{
                 "url" => "https://api.example.test/",
                 "purpose" => "attached"
               })

      assert length(denials(fixture)) == 2
    end

    test "is lost for an attempt its caller does not hold, with nothing resolved or recorded" do
      fixture = attached!(["*"])
      caller = %{AttemptFixtures.caller(fixture) | runner: "runner_other"}

      assert {:error, :lost} = pin(fixture, "http://10.0.0.5/", :fetch, caller: caller)
      assert Resolver.looked_up() == []
      assert denials(fixture) == []
      assert Process.alive?(fixture.pid)
    end

    test "of args that do not read is malformed through the host, and records nothing" do
      fixture = attached!(["*"])

      for args <- [
            %{"url" => "ftp://api.example.test/", "purpose" => "fetch"},
            %{"url" => "https://api.example.test/", "purpose" => "redirect"},
            %{"url" => "https://api.example.test/", "purpose" => "fetch", "from" => "pin_x"},
            %{"url" => "https://api.example.test/", "purpose" => "post"}
          ] do
        assert %{"v" => 4, "error" => "malformed"} =
                 AttemptFixtures.call(fixture, "egress_pin", args),
               inspect(args)
      end

      assert denials(fixture) == []
    end
  end
end
