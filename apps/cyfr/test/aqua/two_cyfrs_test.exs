# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.TwoCyfrsTest do
  @moduledoc """
  What Aqua reaches of a second CYFR open in the same BEAM. B is seeded
  with A's local ids (`Cyfr.Test.Instances`), and each case makes what it
  needs under identical ids in both files (the person, the thread), so a
  case that finds one CYFR's runner, status, mark or cached description
  from the other's side has crossed a CYFR, not an id.
  """

  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Aqua.{Reader, Runner}
  alias Cyfr.Bus
  alias Cyfr.Bus.{SystemStatus, ThreadEvent, VaultEntry}
  alias Cyfr.Test.Instances
  alias Sanctum.Context

  # The athanor the suite's seed writes into every CYFR's file, and its person.
  @athanor "ath_test"
  @thread "thr_two_cyfrs"

  setup_all do
    Instances.open_b!()
    :ok
  end

  setup tags do
    Instances.checkout!(tags)
    Arca.Cache.init()
    :ok
  end

  describe "the status watch" do
    test "watching A's and B's identical athanors settles each only on its own CYFR's message" do
      watch = start_supervised!(Aqua.Status)
      a = person!(Instances.a())
      b = person!(Instances.b())

      for ctx <- [a, b] do
        actor = Context.actor(ctx)
        :ok = Bus.subscribe(actor, Bus.system(actor))
        # A status no read answers, so the first read of each differs from it.
        :ok = Aqua.Status.watch(ctx, told(ctx))
      end

      :sys.get_state(watch)

      actor = Context.actor(a)

      :ok =
        Bus.broadcast(
          actor,
          Bus.vault_entries(actor),
          VaultEntry.new(actor, :changed, name: "k", type: "api_key", status: "fine")
        )

      a_id = Instances.a().id
      assert_receive %SystemStatus{instance: %{id: ^a_id}, athanor_id: @athanor}, 5_000

      wait_until(
        fn ->
          state = :sys.get_state(watch)
          state.settling == MapSet.new() and state.reading == %{}
        end,
        5_000,
        "A's burst to settle and its read to end"
      )

      b_id = Instances.b().id
      refute_received %SystemStatus{instance: %{id: ^b_id}}
    end
  end

  describe "the status watch's drop" do
    test "of B's athanor leaves A's identical athanor's subscription standing, held once" do
      watch = start_supervised!(Aqua.Status)
      a = person!(Instances.a())
      # B's person is not in B's file: B's next read finds its context
      # fallen, and the watch drops B's athanor.
      b = signed_in(Instances.b())

      for ctx <- [a, b], do: :ok = Aqua.Status.watch(ctx, told(ctx))
      :sys.get_state(watch)

      actor = Context.actor(b)

      :ok =
        Bus.broadcast(
          actor,
          Bus.vault_entries(actor),
          VaultEntry.new(actor, :changed, name: "k", type: "api_key", status: "fine")
        )

      wait_until(
        fn -> Map.keys(:sys.get_state(watch).watched) == [{Instances.a().id, @athanor}] end,
        5_000,
        "B's athanor to be dropped"
      )

      topic = Bus.vault_entries(Context.actor(a))
      assert Enum.count(subscribed(watch), &(&1 == topic)) == 1
    end

    test "at B's close drops B's identical athanor, so a tick reads A's alone and tells it" do
      watch = start_supervised!(Aqua.Status)
      a = person!(Instances.a())
      b = person!(Instances.b())

      for ctx <- [a, b] do
        actor = Context.actor(ctx)
        :ok = Bus.subscribe(actor, Bus.system(actor))
        # A status no read answers, so the first read of each differs from it.
        :ok = Aqua.Status.watch(ctx, told(ctx))
      end

      :sys.get_state(watch)

      # B's close as its owner announces it on the host topic, sent to this
      # watch alone: the suite's other holders of B are left as they are.
      send(watch, Bus.InstanceEvent.new(:closed, Instances.b()))
      a_key = {Instances.a().id, @athanor}
      assert Map.keys(:sys.get_state(watch).watched) == [a_key]
      refute Bus.vault_entries(Context.actor(b)) in subscribed(watch)
      assert Bus.vault_entries(Context.actor(a)) in subscribed(watch)

      # The tick starts its reads as it is handled, before any answers.
      send(watch, :tick)
      assert Map.keys(:sys.get_state(watch).reading) == [a_key]

      a_id = Instances.a().id
      assert_receive %SystemStatus{instance: %{id: ^a_id}, athanor_id: @athanor}, 5_000

      wait_until(fn -> :sys.get_state(watch).reading == %{} end, 5_000, "A's read to end")
      b_id = Instances.b().id
      refute_received %SystemStatus{instance: %{id: ^b_id}}
    end
  end

  describe "a thread's runner" do
    setup do
      for instance <- [Instances.a(), Instances.b()], do: thread!(instance)

      on_exit(fn ->
        for instance <- [Instances.a(), Instances.b()], do: :ok = Runner.quiesce(instance)
      end)

      :ok
    end

    test "of A's thread and of B's identically numbered thread are two, each its CYFR's" do
      {:ok, a} = Runner.ensure(Instances.a(), @thread, @athanor)
      {:ok, b} = Runner.ensure(Instances.b(), @thread, @athanor)

      refute a == b
      assert Runner.whereis(Instances.a(), @thread) == a
      assert Runner.whereis(Instances.b(), @thread) == b
      assert :sys.get_state(a).instance == Instances.a()
      assert :sys.get_state(b).instance == Instances.b()
    end

    test "hears only its own CYFR's news of the thread" do
      {:ok, _a} = Runner.ensure(Instances.a(), @thread, @athanor)
      {:ok, _b} = Runner.ensure(Instances.b(), @thread, @athanor)
      before = Runner.state(Instances.a(), @thread, @athanor).usage

      ctx = Context.internal(Instances.b(), user_id: "_threads", athanor_id: @athanor)
      :ok = Runner.subscribe(Instances.b(), @thread, @athanor)
      usage = %{"input_tokens" => 7, "output_tokens" => 11}
      :ok = Aqua.Tape.announce(ctx, @thread, :usage, usage)
      assert_receive %ThreadEvent{kind: :usage}, 5_000

      wait_until(
        fn -> Runner.state(Instances.b(), @thread, @athanor).usage == usage end,
        5_000,
        "B's runner to hear B's usage"
      )

      assert Runner.state(Instances.a(), @thread, @athanor).usage == before
    end

    test "of A's live opening are left by the quiesce of an ended opening of A" do
      {:ok, live} = Runner.ensure(Instances.a(), @thread, @athanor)
      ended = %{Instances.a() | activation: Prima.Instance.new_activation()}

      assert :ok = Runner.quiesce(ended)

      assert Process.alive?(live)
      assert Runner.whereis(Instances.a(), @thread) == live
    end

    test "of A are stopped at A's close, B's left running, and nothing of A's thread is written" do
      {:ok, a} = Runner.ensure(Instances.a(), @thread, @athanor)
      {:ok, b} = Runner.ensure(Instances.b(), @thread, @athanor)
      ref = Process.monitor(a)
      before = thread_row(Instances.a())

      assert :ok = Runner.quiesce(Instances.a())

      assert_received {:DOWN, ^ref, :process, ^a, :normal}
      # The registry lets a name go on the process's exit signal, after it.
      wait_until(fn -> Runner.whereis(Instances.a(), @thread) == nil end, 5_000, "A's name")
      assert Runner.whereis(Instances.b(), @thread) == b
      assert Process.alive?(b)
      assert thread_row(Instances.a()) == before
    end
  end

  describe "a page's calls" do
    # Each CYFR lets one call through in the window; the person's browser
    # in each is a stand-in that holds the call and hears its answer
    # (`Opus.Browser.held/5`, `answer/6`). The athanor is no active one,
    # so a call let through is refused by its runner (`:archived`), and
    # nothing starts.
    test "in A spend A's rate alone: B's first call to its thread of the same id is let through" do
      for instance <- [Instances.a(), Instances.b()], do: one_call_a_window!(instance)
      calls = start_supervised!({Aqua.PageCalls, name: :two_cyfrs_page_rate}, id: :page_rate)
      thread = "thr_page_rate_#{System.unique_integer([:positive])}"
      browser!(Instances.a(), :person)
      browser!(Instances.b(), :apart)

      send(calls, page_call(Instances.a(), thread, "a1"))
      assert_receive {:answered, "a1", first}, 5_000
      refute first == 429

      send(calls, page_call(Instances.a(), thread, "a2"))
      assert_receive {:answered, "a2", 429}, 5_000

      send(calls, page_call(Instances.b(), thread, "b1"))
      assert_receive {:answered, "b1", status}, 5_000
      assert status == first
    end
  end

  describe "a thread's mark and the frames' stand-in" do
    test "of A's thread and of B's identically numbered thread differ" do
      refute Reader.mark(Instances.a(), @thread) == Reader.mark(Instances.b(), @thread)
      assert Reader.mark(Instances.a(), @thread) == Reader.mark(Instances.a(), @thread)
      refute Reader.token(Instances.a()) == Reader.token(Instances.b())
      assert Reader.token(Instances.a()) == Reader.token(Instances.a())
    end

    test "delivered in B make A's stand-in no mark of B's" do
      mark = Reader.mark(Instances.b(), @thread)
      text = "⟦#{Reader.token(Instances.a())} scroll⟧"

      assert Reader.deliver(Instances.b(), text, mark) == text
    end
  end

  describe "a model's description" do
    test "read in A's athanor is not B's identical athanor's: each CYFR describes its own" do
      counter = :counters.new(1, [])
      model = "two-cyfrs-#{System.unique_integer([:positive])}"

      run = fn %{"args" => %{"model" => ^model}} ->
        :counters.add(counter, 1, 1)
        {:ok, described(model)}
      end

      for instance <- [Instances.a(), Instances.b()] do
        ctx = Context.internal(instance, user_id: "_models", athanor_id: @athanor)

        assert {:ok, %{context_window: 1_000}} =
                 Aqua.Models.capabilities(ctx, "r:local.openai:2.0.0", model, nil, run: run)
      end

      assert :counters.get(counter, 1) == 2
    end
  end

  describe "the model catalogue the pickers show" do
    test "remembered in A's athanor is not B's identical athanor's, and A's forget leaves B's kept" do
      a = signed_in(Instances.a())
      b = signed_in(Instances.b())
      a_listed = %{"models" => %{"m" => ["A's"]}}
      b_listed = %{"models" => %{"m" => ["B's"]}}
      :ok = PrismWeb.ModelCatalog.remember(Instances.a(), @athanor, a_listed)
      :ok = PrismWeb.ModelCatalog.remember(Instances.b(), @athanor, b_listed)

      on_exit(fn ->
        for i <- [Instances.a(), Instances.b()], do: PrismWeb.ModelCatalog.forget(i, @athanor)
      end)

      assert :ok = PrismWeb.ModelCatalog.load(a, :a)
      assert_received {:list_models_result, _tag, :a, {:ok, ^a_listed}}
      assert :ok = PrismWeb.ModelCatalog.load(b, :b)
      assert_received {:list_models_result, _tag, :b, {:ok, ^b_listed}}

      :ok = PrismWeb.ModelCatalog.forget(Instances.a(), @athanor)

      assert :ok = PrismWeb.ModelCatalog.load(b, :b_after)
      assert_received {:list_models_result, _tag, :b_after, {:ok, ^b_listed}}
    end
  end

  describe "what a session left unsent" do
    test "in A is neither read nor discarded by B's session of identical ids" do
      a = %{signed_in(Instances.a()) | session_token_hash: "two-cyfrs-session"}
      b = %{signed_in(Instances.b()) | session_token_hash: "two-cyfrs-session"}
      message = "msg_two_cyfrs_unsent"
      file = %{"filename" => "a.txt", "media_type" => "text/plain", "bytes" => "A's"}

      assert {:ok, [ref]} = Aqua.Attachments.store(a, @thread, message, [file])
      {:ok, path} = Aqua.Attachments.blob_path(@thread, message, ref)

      assert Aqua.Attachments.discard_unsent(b, @thread, message) == {:ok, []}
      assert Arca.exists?(Context.actor(a), path)

      assert Aqua.Attachments.discard_unsent(a, @thread, message) ==
               {:ok, [ref["stored_name"]]}

      refute Arca.exists?(Context.actor(a), path)
    end
  end

  describe "the Aqua consumers of an instance's global topics" do
    # The suite starts none but the page calls' (their `_enabled` flags):
    # each here is the test's own, under a name of its own, started with A
    # and B open.
    @consumers [
      {Aqua.ScheduleNotes, :two_cyfrs_notes, :schedule_notes_enabled,
       &Bus.schedule_completions/0},
      {Aqua.ScheduleTurns, :two_cyfrs_turns, :schedule_turns_enabled, &Bus.schedule_turns/0},
      {Aqua.Crew, :two_cyfrs_crew, :crew_delivery_enabled, &Bus.crew_deliveries/0},
      {Aqua.PageCalls, :two_cyfrs_page_calls, nil, &Bus.page_calls/0}
    ]

    for {consumer, name, flag, topic} <- @consumers do
      @consumer consumer
      @name name
      @flag flag
      @topic topic

      test "#{inspect(consumer)} hears A's topic and B's, and B's close drops B's alone until B opens again" do
        if @flag, do: Prima.Test.Env.put_app_env(:cyfr, @flag, true)
        pid = start_supervised!({@consumer, name: @name}, id: @name)
        topic = @topic.()
        :sys.get_state(pid)

        assert of(Instances.a(), topic) in subscribed(pid)
        assert of(Instances.b(), topic) in subscribed(pid)

        send(pid, Bus.InstanceEvent.new(:closed, Instances.b()))
        :sys.get_state(pid)
        assert of(Instances.a(), topic) in subscribed(pid)
        refute of(Instances.b(), topic) in subscribed(pid)

        send(pid, Bus.InstanceEvent.new(:opened, Instances.b()))
        :sys.get_state(pid)
        assert of(Instances.b(), topic) in subscribed(pid)
      end
    end
  end

  @page_athanor "ath_two_cyfrs_pages"
  @page_user "usr_two_cyfrs_pages"

  # The rate of a frame's calls in `instance`, one a window, for this test.
  defp one_call_a_window!(instance) do
    {:ok, %{revision: revision}} = Arca.PlatformSettings.all(instance)
    {:ok, _} = Arca.PlatformSettings.put(instance, "frame_invocation_max", 1, revision, "test")
    on_exit(fn -> Arca.PlatformSettings.invalidate(instance, :all) end)
    Arca.PlatformSettings.invalidate(instance, "frame_invocation_max")
  end

  # The person's browser in `instance`, as the registry of browsers holds
  # it (one browser of each kind, so A's and B's are the same person's):
  # it holds every call and tells the test each answer's status.
  defp browser!(instance, chrome) do
    test = self()

    spawn_link(fn ->
      {:ok, _} =
        Registry.register(
          Opus.Browser.Registry,
          Opus.Attempt.registry_key(instance, {@page_athanor, @page_user, chrome}),
          instance
        )

      send(test, {:browser, chrome})
      holding(test)
    end)

    assert_receive {:browser, ^chrome}
  end

  defp holding(test) do
    receive do
      {:"$gen_call", from, {:held, _request, _pid}} ->
        GenServer.reply(from, {:ok, self()})

      {:"$gen_call", from, {:answer, request, status, _output}} ->
        send(test, {:answered, request, status})
        GenServer.reply(from, :ok)
    end

    holding(test)
  end

  defp page_call(instance, thread, request),
    do: %Cyfr.Bus.PageCall{
      instance: instance,
      kind: :call,
      athanor_id: @page_athanor,
      user_id: @page_user,
      thread_id: thread,
      request: request,
      op: "action",
      put: %{turn_id: "turn_two_cyfrs_pages", tincture: nil},
      body:
        Jason.encode!(Prima.TinctureWire.request(:action, %{operation: "entry.list", args: %{}}))
    }

  defp subscribed(pid), do: Registry.keys(Cyfr.PubSub, pid)

  # An instance's global topic as the bus spells it (`Cyfr.Bus`, the `:global` scope).
  defp of(instance, topic), do: "i:" <> instance.id <> ":" <> topic

  # The suite's seeded athanor's person, written into `instance`'s file
  # under the one id A's and B's share, and signed in there.
  defp person!(instance) do
    id = Arca.Test.Actor.owner_id()
    now = DateTime.utc_now()

    {:ok, _person} =
      Arca.Instance.bind(instance, fn ->
        Arca.Test.People.mint(Prima.Actor.system(instance), %{
          id: id,
          prefs: "{}",
          first_seen_at: now,
          last_seen_at: now,
          created_at: now,
          updated_at: now
        })
      end)

    signed_in(instance)
  end

  # The seeded athanor's person as a session would carry them in `instance`.
  defp signed_in(instance),
    do:
      Context.build(
        instance: instance,
        user_id: Arca.Test.Actor.owner_id(),
        provider: "passkey",
        athanor_id: @athanor,
        permissions: [:*],
        auth_method: :session,
        authenticated: true
      )

  defp told(ctx),
    do:
      SystemStatus.new(Context.actor(ctx), :changed, %{
        health: "told before",
        at: DateTime.utc_now()
      })

  # A thread of the seeded athanor under the one id A's and B's share.
  defp thread!(instance) do
    actor = Prima.Actor.in_athanor(instance, @athanor)

    {:ok, _thread} =
      Arca.Instance.bind(instance, fn ->
        Arca.Repo.locking_transaction(fn ->
          Arca.ThreadStorage.insert_thread!(actor, %{
            id: @thread,
            kind: "daily",
            day: Arca.Test.Days.next(),
            title: "Two CYFRs"
          })
        end)
      end)

    :ok
  end

  defp thread_row(instance) do
    {:ok, thread} = Aqua.Tape.thread(Context.internal(instance, athanor_id: @athanor), @thread)
    thread
  end

  defp described(model),
    do: %{
      "ok" => %{
        "provider" => "p",
        "tools" => true,
        "provider-tools" => [],
        "media-types" => [],
        "streaming" => true,
        "default-max-tokens" => nil,
        "options" => nil,
        "model" => %{
          "id" => model,
          "context-window" => 1_000,
          "max-output-tokens" => nil,
          "max-input-tokens" => nil
        }
      }
    }
end
