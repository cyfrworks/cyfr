# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.BusTest do
  @moduledoc """
  The bus owns every topic: the tenant prefix and its refusals, the exact
  global roster and the checks every publish and subscribe passes. `Cyfr.BusSourceScanTest` reads the tree for what no other `lib`
  tree may do.
  """
  use ExUnit.Case, async: false

  alias Cyfr.Bus

  alias Cyfr.Bus.{
    Cards,
    Execution,
    FrameState,
    Notify,
    Progress,
    Session,
    VaultEntry
  }

  test "the three notices reach only the actor's own athanor and CYFR" do
    a = %{actor("ath_A") | user_id: "usr_a"}
    other = %{actor("ath_B") | user_id: "usr_b"}

    twin = %{
      other
      | athanor_id: a.athanor_id,
        instance: %Prima.Instance{
          id: Prima.Instance.new_id(),
          activation: Prima.Instance.new_activation()
        }
    }

    for {topic, data} <- [
          {&Bus.agents/1, Bus.AgentsChanged.new(a)},
          {&Bus.connections/1, Bus.Connections.new(a, :changed)},
          {&Bus.program_rows/1, Bus.ProgramRows.new(a, :changed)}
        ] do
      parent = self()

      bystanders =
        for who <- [other, twin] do
          pid =
            spawn_link(fn ->
              :ok = Bus.subscribe(who, topic.(who))
              {:error, :cross_tenant} = Bus.subscribe(who, topic.(a))
              send(parent, {:ready, self()})

              receive do
                :check -> send(parent, {:heard, self(), Process.info(self(), :messages)})
              after
                4_000 -> raise "check missing"
              end
            end)

          assert_receive {:ready, ^pid}, 2_000
          pid
        end

      :ok = Bus.subscribe(a, topic.(a))
      :ok = Bus.broadcast(a, topic.(a), data)
      expected = %{data | instance: a.instance}
      assert_receive ^expected, 1_000
      refute_received ^expected

      assert Map.from_struct(expected) == %{
               instance: a.instance,
               athanor_id: a.athanor_id,
               kind: :changed
             }

      for pid <- bystanders do
        send(pid, :check)
        assert_receive {:heard, ^pid, {:messages, []}}, 1_000
      end
    end
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()
  defp actor(athanor_id), do: Prima.Actor.in_athanor(instance(), athanor_id)

  @tenant_1 [
    :executions,
    :requests,
    :entries,
    :builds,
    :schedule_runs,
    :tinctures,
    :enforcement,
    :webhooks,
    :api_keys,
    :program_rows,
    :connections,
    :schedules,
    :feeds,
    :vault_changed,
    :notify
  ]

  @tenant_2 [
    execution_events: "exec_1",
    thread: "thr_1",
    progress: {:build, "b1"},
    prompts: "usr_1",
    layouts: "usr_1"
  ]

  describe "the tenant prefix" do
    test "is i:<instance_id>:tenant:<athanor_id>:, taken from the actor" do
      assert Bus.prefix(actor("ath_1")) == "i:" <> instance().id <> ":tenant:ath_1:"
    end

    test "an actor with a nil or empty athanor raises rather than routing somewhere" do
      for athanor <- [nil, ""] do
        assert_raise ArgumentError, fn ->
          Bus.prefix(%Prima.Actor{instance: instance(), athanor_id: athanor})
        end

        for fun <- @tenant_1 do
          assert_raise ArgumentError, fn ->
            apply(Bus, fun, [%Prima.Actor{instance: instance(), athanor_id: athanor}])
          end
        end
      end
    end

    test "anything but an actor of a CYFR raises" do
      for other <- [nil, "ath_1", %{athanor_id: "ath_1"}, %{actor("ath_1") | instance: nil}] do
        assert_raise ArgumentError, fn -> Bus.prefix(other) end
      end
    end

    test "every tenant topic carries it, and two athanors never share one" do
      for fun <- @tenant_1 do
        topic = apply(Bus, fun, [actor("ath_1")])

        assert String.starts_with?(topic, Bus.prefix(actor("ath_1"))),
               "#{fun}/1 is not tenant-prefixed"

        refute topic == apply(Bus, fun, [actor("ath_2")])
      end

      for {fun, subject} <- @tenant_2 do
        topic = apply(Bus, fun, [actor("ath_1"), subject])

        assert String.starts_with?(topic, Bus.prefix(actor("ath_1"))),
               "#{fun}/2 is not tenant-prefixed"
      end
    end

    test "every name is distinct" do
      names = Enum.map(@tenant_1, &apply(Bus, &1, [actor("ath_1")]))
      assert length(Enum.uniq(names)) == length(names)
    end

    test "a request's progress and a subject's are different topics" do
      a = actor("ath_1")
      refute Bus.progress(a, {:build, "x"}) == Bus.progress(a, {:request, "x"})
      refute Bus.progress(a, {:build, "x"}) == Bus.progress(a, {:pull, "x"})
      assert_raise FunctionClauseError, fn -> apply(Bus, :progress, [a, {:other, "x"}]) end
    end
  end

  describe "the global topics" do
    test "carry no tenant prefix" do
      for topic <- [
            Bus.vault_changed_global(),
            Bus.athanor_archived_global(),
            Bus.caller_invalidated_global(),
            Bus.sessions(),
            Bus.platform_notify(),
            Bus.health_check(7),
            Bus.schedule_completions(),
            Bus.schedule_turns(),
            Bus.page_calls(),
            Bus.crew_deliveries(),
            Bus.shares(),
            Bus.file_offers("user_1"),
            Bus.shared_thread_cards("sth_1"),
            Bus.shared_thread_state("sth_1"),
            Bus.shared_thread_told("sth_1"),
            Bus.tincture_state("t:ath_1:local.board"),
            Bus.tincture_told("t:ath_1:local.board")
          ] do
        # Neither a CYFR's head nor a tenant's: the bus puts the CYFR on
        # as the topic reaches PubSub (`subscribe_global/2`).
        refute String.starts_with?(topic, "i:"), "#{topic} should be global"
        refute String.contains?(topic, "tenant:"), "#{topic} should be global"
      end
    end

    test "the global rows are exactly the unscoped topics, each with its reason" do
      global = for %{scope: :global} = row <- Bus.topics(), do: {row.template, row.reason}

      assert Enum.map(global, &elem(&1, 0)) == [
               "sanctum:vault_changed",
               "sanctum:athanor_archived",
               "sanctum:caller_invalidated",
               "sanctum:sessions",
               "sanctum:frame_credentials:<user_id>",
               "sanctum:shared_threads:<user_id>",
               "aqua:reading:<user_id>",
               "shared_thread:<thread>",
               "shared_thread_state:<thread>",
               "shared_thread_told:<thread>",
               "tincture_state:<scope>",
               "tincture_told:<scope>",
               "platform:notify",
               "cyfr:schedule_completions",
               "aqua:schedule_turns",
               "aqua:page_calls",
               "aqua:crew_deliveries",
               "cyfr:settings_changed",
               "sanctum:shares",
               "arca:file_offers:<user_id>"
             ]

      for {_topic, reason} <- global, do: assert(is_binary(reason) and reason != "")

      # What is about this server and no CYFR is the host's.
      host = for %{scope: :host} = row <- Bus.topics(), do: {row.template, row.reason}
      assert Enum.map(host, &elem(&1, 0)) == ["instances", "health_check:<nonce>"]
      for {_topic, reason} <- host, do: assert(is_binary(reason) and reason != "")
    end

    test "only a global topic passes the global doors" do
      instance = instance()
      assert :ok = Bus.subscribe_global(instance, Bus.sessions())
      assert :ok = Bus.unsubscribe_global(instance, Bus.sessions())

      assert_raise ArgumentError, fn ->
        Bus.subscribe_global(instance, Bus.executions(actor("ath_1")))
      end

      assert_raise ArgumentError, fn -> Bus.subscribe_global(instance, "sanctum:other") end

      assert_raise ArgumentError, fn ->
        Bus.broadcast_global(
          instance,
          Bus.executions(actor("ath_1")),
          Session.new(:created, "usr_1")
        )
      end

      # A global topic carries its own struct and no other.
      assert_raise ArgumentError, fn ->
        Bus.broadcast_global(instance, Bus.sessions(), Notify.platform(:allowlist_changed))
      end
    end

    test "the standing announcements are one subscription, and one undo" do
      instance = instance()
      told = Session.new(:created, "usr_1")
      :ok = Bus.subscribe_standing(instance)
      assert length(Registry.keys(Cyfr.PubSub, self())) == 3

      :ok = Bus.broadcast_global(instance, Bus.sessions(), told)
      assert_receive %Session{kind: :created, instance: ^instance}

      :ok = Bus.unsubscribe_standing(instance)
      assert Registry.keys(Cyfr.PubSub, self()) == []

      # A publish sends to this node's subscribers before it returns.
      :ok = Bus.broadcast_global(instance, Bus.sessions(), told)
      refute_received %Session{}
    end

    # One CYFR's global topic is its own: a fact told for B reaches no
    # subscriber of A's, and B's unsubscription leaves A's in place.
    test "a global topic is one CYFR's" do
      a = instance()

      b = %Prima.Instance{
        id: Prima.Instance.new_id(),
        activation: Prima.Instance.new_activation()
      }

      :ok = Bus.subscribe_global(a, Bus.sessions())

      :ok = Bus.broadcast_global(b, Bus.sessions(), Session.new(:created, "usr_1"))
      refute_receive %Session{}, 100

      :ok = Bus.subscribe_global(b, Bus.sessions())
      :ok = Bus.unsubscribe_global(b, Bus.sessions())
      :ok = Bus.broadcast_global(a, Bus.sessions(), Session.new(:created, "usr_1"))
      assert_receive %Session{instance: ^a}

      :ok = Bus.unsubscribe_global(a, Bus.sessions())
    end
  end

  describe "a tenant publish" do
    setup do
      test = self()
      handler = "bus-refused-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:cyfr, :bus, :publish_refused],
        fn _event, measurements, metadata, _config ->
          send(test, {:refused, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
      :ok
    end

    test "reaches the tenant's subscribers when topic, actor and payload agree" do
      a = actor("ath_pub")
      :ok = Bus.subscribe(a, Bus.executions(a))
      assert :ok = Bus.broadcast(a, Bus.executions(a), Execution.new(a, :started))
      assert_receive %Execution{athanor_id: "ath_pub", kind: :started}
    end

    test "is refused and counted when the topic is another tenant's" do
      a = actor("ath_a")
      b = actor("ath_b")
      :ok = Bus.subscribe(b, Bus.executions(b))

      assert {:error, :cross_tenant} =
               Bus.broadcast(a, Bus.executions(b), Execution.new(a, :started))

      assert_receive {:refused, %{count: 1},
                      %{athanor_id: "ath_a", payload: Execution, topic_key: :executions}}

      refute_receive %Execution{}, 100
    end

    test "is refused when the payload names another tenant" do
      a = actor("ath_a")
      b = actor("ath_b")
      :ok = Bus.subscribe(a, Bus.executions(a))

      assert {:error, :cross_tenant} =
               Bus.broadcast(a, Bus.executions(a), Execution.new(b, :started))

      assert_receive {:refused, %{count: 1}, %{payload: Execution}}
      refute_receive %Execution{}, 100
    end

    test "is refused when the payload is not the topic's struct" do
      a = actor("ath_a")

      assert {:error, :cross_tenant} =
               Bus.broadcast(a, Bus.executions(a), Notify.new(a, :athanor_changed))

      assert_receive {:refused, _, %{payload: Notify, topic_key: :executions}}
    end

    test "is refused for an actor that names no athanor" do
      assert {:error, :cross_tenant} =
               Bus.broadcast(
                 %Prima.Actor{instance: instance(), athanor_id: nil},
                 Bus.executions(actor("ath_a")),
                 Execution.new(actor("ath_a"), :started)
               )
    end

    test "of a feed's result reaches its own athanor's feeds topic, and no other athanor's" do
      a = actor("ath_feeds_a")
      b = actor("ath_feeds_b")
      :ok = Bus.subscribe(a, Bus.feeds(a))

      # Another athanor's subscriber, which reports what its mailbox holds
      # once told to look. The local broadcast is sent from this process,
      # so anything it delivered is queued before the look.
      test = self()

      subscriber =
        spawn_link(fn ->
          :ok = Bus.subscribe(b, Bus.feeds(b))
          send(test, :subscribed)

          receive do
            :look -> send(test, {:held, Process.info(self(), :messages)})
          end
        end)

      assert_receive :subscribed

      published = Cyfr.Bus.FeedPublished.new(a, feed_envelope())
      assert :ok = Bus.broadcast(a, Bus.feeds(a), published)
      assert_receive %Cyfr.Bus.FeedPublished{athanor_id: "ath_feeds_a", feed: "btc"}

      # Another athanor's subscriber hears nothing, and a publish onto its
      # topic is refused.
      send(subscriber, :look)
      assert_receive {:held, {:messages, []}}
      assert {:error, :cross_tenant} = Bus.broadcast(a, Bus.feeds(b), published)
      assert {:error, :cross_tenant} = Bus.subscribe(a, Bus.feeds(b))
    end

    test "of progress reaches the subject's topic and its request's" do
      a = actor("ath_progress_pub")
      :ok = Bus.subscribe(a, Bus.progress(a, {:pull, "p1"}))
      :ok = Bus.subscribe(a, Bus.progress(a, {:request, "req_1"}))

      step = Progress.new(a, {:pull, "p1"}, request_id: "req_1", phase: :pulling)
      assert :ok = Bus.broadcast_progress(a, step)

      assert_receive %Progress{subject: {:pull, "p1"}}
      assert_receive %Progress{subject: {:pull, "p1"}}
    end
  end

  describe "a publish inside a transaction" do
    # Broadcast follows the commit (`ARCHITECTURE.md` §4.4): each door
    # raises while the calling process holds a transaction open, and
    # publishes once that transaction has committed.
    setup tags do
      Cyfr.Test.Sandbox.setup!(tags)
      :ok
    end

    defp held(publish, payload) do
      assert {:ok, error} =
               Arca.Repo.transaction(fn ->
                 assert Arca.in_transaction?()
                 assert_raise ArgumentError, publish
               end)

      assert error.message =~ "inside a transaction"
      refute_received ^payload

      # Deliveries from this process arrive in the order it sent them, so
      # one sent inside the transaction would be the first matched here and
      # leave the one sent after the commit behind.
      refute Arca.in_transaction?()
      assert :ok = publish.()
      assert_receive ^payload
      refute_received ^payload
    end

    test "of a tenant payload raises, and publishes once after the commit" do
      a = actor("ath_held")
      :ok = Bus.subscribe(a, Bus.executions(a))
      # As delivered: the bus names the CYFR of the actor it publishes for.
      payload = %{Execution.new(a, :started) | instance: a.instance}

      held(fn -> Bus.broadcast(a, Bus.executions(a), payload) end, payload)
    end

    test "of progress raises, and publishes once after the commit" do
      a = actor("ath_held_progress")
      :ok = Bus.subscribe(a, Bus.progress(a, {:pull, "held"}))
      step = %{Progress.new(a, {:pull, "held"}, phase: :pulling) | instance: a.instance}

      held(fn -> Bus.broadcast_progress(a, step) end, step)
    end

    test "of a global payload raises, and publishes once after the commit" do
      instance = instance()
      topic = Bus.sessions()
      :ok = Bus.subscribe_global(instance, topic)
      created = %{Session.new(:created, "usr_1") | instance: instance}

      held(fn -> Bus.broadcast_global(instance, topic, created) end, created)
    end
  end

  # A and B hold the same athanor id: each tenant topic is one CYFR's, so
  # one process subscribed to both hears each message once, on its CYFR's
  # topic and naming that CYFR, and B's unsubscription leaves A's.
  describe "a tenant topic" do
    test "is one CYFR's: a subscriber of A's and B's hears each message once" do
      a = actor("ath_twin")

      b =
        Prima.Actor.in_athanor(
          %Prima.Instance{
            id: Prima.Instance.new_id(),
            activation: Prima.Instance.new_activation()
          },
          "ath_twin"
        )

      a_instance = a.instance
      b_instance = b.instance

      refute Bus.vault_entries(a) == Bus.vault_entries(b)
      assert {:error, :cross_tenant} = Bus.subscribe(b, Bus.vault_entries(a))

      :ok = Bus.subscribe(a, Bus.vault_entries(a))
      :ok = Bus.subscribe(b, Bus.vault_entries(b))

      :ok = Bus.broadcast(a, Bus.vault_entries(a), VaultEntry.new(a, :removed, name: "a"))
      assert_receive %VaultEntry{instance: ^a_instance, name: "a"}
      refute_received %VaultEntry{}

      :ok = Bus.broadcast(b, Bus.vault_entries(b), VaultEntry.new(b, :removed, name: "b"))
      assert_receive %VaultEntry{instance: ^b_instance, name: "b"}
      refute_received %VaultEntry{}

      :ok = Bus.unsubscribe(b, Bus.vault_entries(b))
      :ok = Bus.broadcast(b, Bus.vault_entries(b), VaultEntry.new(b, :removed, name: "b"))
      refute_received %VaultEntry{}

      :ok = Bus.broadcast(a, Bus.vault_entries(a), VaultEntry.new(a, :removed, name: "a"))
      assert_receive %VaultEntry{instance: ^a_instance}
      refute_received %VaultEntry{}

      :ok = Bus.unsubscribe(a, Bus.vault_entries(a))
    end

    test "is refused for an actor of no CYFR" do
      a = actor("ath_twin")
      nowhere = %Prima.Actor{a | instance: nil}

      assert {:error, :cross_tenant} = Bus.subscribe(nowhere, Bus.vault_entries(a))
      assert Registry.keys(Cyfr.PubSub, self()) == []
    end
  end

  # A and B hold the same schedule id: the section its publishers read and
  # broadcast under is one CYFR's, so A holding it makes B's wait for
  # nothing, while A's own next holder still waits.
  describe "a schedule's publication lock" do
    test "held at A leaves B's same schedule id free" do
      a = instance()

      b = %Prima.Instance{
        id: Prima.Instance.new_id(),
        activation: Prima.Instance.new_activation()
      }

      parent = self()

      holder =
        Task.async(fn ->
          Cyfr.Bus.Schedules.serialized(a, "sch_twin", fn ->
            send(parent, :held)

            receive do
              :release -> :held_ran
            end
          end)
        end)

      assert_receive :held

      at_b = Task.async(fn -> Cyfr.Bus.Schedules.serialized(b, "sch_twin", fn -> :b_ran end) end)
      assert {:ok, :b_ran} = Task.yield(at_b, 2_000)

      at_a = Task.async(fn -> Cyfr.Bus.Schedules.serialized(a, "sch_twin", fn -> :a_ran end) end)
      assert Task.yield(at_a, 200) == nil

      send(holder.pid, :release)
      assert Task.await(holder) == :held_ran
      assert Task.await(at_a) == :a_ran
    end
  end

  describe "a tenant subscribe" do
    test "to another tenant's topic is refused" do
      assert {:error, :cross_tenant} =
               Bus.subscribe(actor("ath_a"), Bus.executions(actor("ath_b")))

      assert {:error, :cross_tenant} = Bus.subscribe(actor("ath_a"), Bus.sessions())

      assert {:error, :cross_tenant} =
               Bus.subscribe(actor("ath_a"), Bus.prefix(actor("ath_a")) <> "not_a_topic")

      assert Registry.keys(Cyfr.PubSub, self()) == []
    end
  end

  describe "a payload's refusal" do
    test "is a class and a sentence cut to 200 bytes on a character boundary, never the term" do
      assert Cyfr.Bus.Payload.refusal(nil) == nil

      assert Cyfr.Bus.Payload.refusal(:timeout) ==
               %{class: :timeout, message: Prima.Refusal.message(:timeout)}

      assert %{class: :internal, message: "short"} = Cyfr.Bus.Payload.refusal("short")

      %{message: cut} = Cyfr.Bus.Payload.refusal(String.duplicate("é", 150))
      assert byte_size(cut) <= 200 and String.valid?(cut)

      ExUnit.CaptureLog.capture_log(fn ->
        for other <- [{:error, %{token: "sk"}}, %{a: 1}, [1], 42, self()] do
          assert Cyfr.Bus.Payload.refusal(other) ==
                   %{class: :internal, message: "The outcome could not be confirmed."}
        end
      end)
    end
  end

  # ---------------------------------------------------------------------------
  # Streams: the roster keys a grant names, and the boot check
  # ---------------------------------------------------------------------------

  defp grant(topic, subject) do
    %Prima.StreamGrant{
      topic: topic,
      projection: ["kind"],
      subject: subject,
      deadline: DateTime.utc_now(),
      grant_id: "sgr_1"
    }
  end

  # An accepted result's envelope, as `Prima.Feed.envelope/5` builds it.
  defp feed_envelope do
    %{
      "binding" => "feed_01926f4e-8c1a-7b3d-9e2f-1a2b3c4d5e6f",
      "feed" => "btc",
      "revision" => 1,
      "at" => "2026-10-09T00:00:00Z",
      "result" => %{"price" => 1},
      "label" => "Bitcoin",
      "actions" => []
    }
  end

  defp stream(name, topic, subject \\ nil) do
    %Prima.Provider.Stream{
      name: name,
      topic: topic,
      projection: ["kind"],
      subject: subject,
      deadline_bound: 60
    }
  end

  describe "topic?/1" do
    test "knows every roster key and nothing else" do
      for %{key: key} <- Bus.topics(), do: assert(Bus.topic?(key))

      refute Bus.topic?(:no_such_topic)
      refute Bus.topic?(nil)
    end
  end

  describe "a stream grant's topic" do
    test "is the key under the holder's tenant prefix" do
      assert Bus.granted_topic(actor("ath_1"), grant(:connections, nil)) ==
               Bus.connections(actor("ath_1"))

      assert Bus.granted_topic(actor("ath_1"), grant(:program_rows, nil)) ==
               Bus.program_rows(actor("ath_1"))

      assert Bus.granted_topic(actor("ath_1"), grant(:execution_events, "exec_1")) ==
               Bus.execution_events(actor("ath_1"), "exec_1")
    end

    test "for a person's prompts is that person's own topic, and no other person's" do
      mine = Bus.granted_topic(actor("ath_1"), grant(:prompts, "usr_a"))
      assert mine == Bus.prompts(actor("ath_1"), "usr_a")
      refute mine == Bus.prompts(actor("ath_1"), "usr_b")
      assert Bus.grantable?(:prompts, true)
      refute Bus.grantable?(:prompts, false)
    end

    test "is the holder's own, so the bus's tenant check admits it and no other's" do
      topic = Bus.granted_topic(actor("ath_1"), grant(:connections, nil))
      assert :ok = Bus.subscribe(actor("ath_1"), topic)
      assert {:error, :cross_tenant} = Bus.subscribe(actor("ath_2"), topic)
    end

    test "refuses a key that is not a tenant row, or a subject its row does not take" do
      for {key, subject} <- [
            {:sessions, nil},
            {:no_such_topic, nil},
            {:connections, "x"},
            {:program_rows, "x"},
            {:execution_events, nil},
            {:execution_events, ""}
          ] do
        assert_raise ArgumentError, fn ->
          Bus.granted_topic(actor("ath_1"), grant(key, subject))
        end
      end
    end

    test "for the feeds is the athanor's one topic, and a subject on it still raises" do
      assert Bus.granted_topic(actor("ath_1"), grant(:feeds, nil)) == Bus.feeds(actor("ath_1"))
      assert Bus.grantable?(:feeds, false)
      refute Bus.grantable?(:feeds, true)

      # A filtering stream's delivery sets its subject aside; a grant that
      # still carries one names no topic.
      assert_raise ArgumentError, fn ->
        Bus.granted_topic(actor("ath_1"), grant(:feeds, "btc"))
      end
    end

    test "grantable?/2 answers the same shapes" do
      assert Bus.grantable?(:connections, false)
      refute Bus.grantable?(:connections, true)
      assert Bus.grantable?(:program_rows, false)
      refute Bus.grantable?(:program_rows, true)
      assert Bus.grantable?(:execution_events, true)
      refute Bus.grantable?(:execution_events, false)
      refute Bus.grantable?(:sessions, false)
      refute Bus.grantable?(:no_such_topic, false)
    end
  end

  describe "an instance row" do
    @instance_rows [
      shared_thread_cards: :shared_thread_cards,
      shared_thread_state: :shared_thread_state,
      shared_thread_told: :shared_thread_told,
      tincture_state: :tincture_state,
      tincture_told: :tincture_told
    ]

    test "is exactly the rows a grant names from a frame's credential row" do
      granted = for %{granted: true} = row <- Bus.topics(), do: row.key
      assert Enum.sort(granted) == Enum.sort(Keyword.keys(@instance_rows))

      for %{granted: true} = row <- Bus.topics(), do: assert(row.scope == :global)
    end

    test "is granted with its subject, on the holder's CYFR, and never without one" do
      %Prima.Instance{id: id} = instance()

      for {key, function} <- @instance_rows do
        assert Bus.granted_topic(actor("ath_1"), grant(key, "sth_1")) ==
                 "i:" <> id <> ":" <> apply(Bus, function, ["sth_1"])

        # Two people's frames of one shared thread hear one topic, whatever
        # their athanors.
        assert Bus.granted_topic(actor("ath_2"), grant(key, "sth_1")) ==
                 Bus.granted_topic(actor("ath_1"), grant(key, "sth_1"))

        for subject <- [nil, ""] do
          assert_raise ArgumentError, fn ->
            Bus.granted_topic(actor("ath_1"), grant(key, subject))
          end
        end
      end
    end

    test "is no declaration's: grantable? refuses it, and the boot check refuses a stream naming one" do
      for {key, _function} <- @instance_rows do
        refute Bus.grantable?(key, true)
        refute Bus.grantable?(key, false)

        assert [finding] =
                 Cyfr.Application.stream_topic_findings([
                   {Some.Provider, stream("some.state", key, ~S"\A[a-z_0-9]+\z")}
                 ])

        assert finding =~ "Some.Provider declares some.state on #{inspect(key)}"
      end

      # A thread's own rows are a declaration's, with the thread as subject.
      for key <- [:cards, :frame_state, :frame_told] do
        assert Bus.grantable?(key, true)
        refute Bus.grantable?(key, false)
      end
    end

    test "a declared stream's grant names its tenant row, never an instance row" do
      for {key, tenant} <- [
            cards: &Bus.cards/2,
            frame_state: &Bus.frame_state/2,
            frame_told: &Bus.frame_told/2
          ] do
        topic = Bus.granted_topic(actor("ath_1"), grant(key, "sth_1"))
        assert topic == tenant.(actor("ath_1"), "sth_1")
        assert String.starts_with?(topic, Bus.prefix(actor("ath_1")))
      end
    end

    test "is subscribed to on the holder's own CYFR alone, and hears what is published there" do
      topic = Bus.granted_topic(actor("ath_1"), grant(:shared_thread_state, "sth_sub"))
      assert :ok = Bus.subscribe(actor("ath_1"), topic)

      told =
        FrameState.global(:set,
          scope: "sth_sub",
          key: "board",
          value: 1,
          revision: 2,
          by: "usr_1",
          by_kind: "person"
        )

      :ok = Bus.broadcast_global(instance(), Bus.shared_thread_state("sth_sub"), told)
      assert_receive %FrameState{scope: "sth_sub", athanor_id: nil, revision: 2}

      assert :ok = Bus.unsubscribe(actor("ath_1"), topic)

      other = %Prima.Instance{
        id: Prima.Instance.new_id(),
        activation: Prima.Instance.new_activation()
      }

      # Another CYFR's same row, and a global row no grant names, are not
      # the subscribe door's.
      assert {:error, :cross_tenant} =
               Bus.subscribe(
                 Prima.Actor.in_athanor(other, "ath_1"),
                 topic
               )

      assert {:error, :cross_tenant} =
               Bus.subscribe(
                 actor("ath_1"),
                 "i:" <> instance().id <> ":" <> Bus.frame_credentials("usr_1")
               )

      assert {:error, :cross_tenant} =
               Bus.subscribe(actor("ath_1"), "i:" <> instance().id <> ":shared_thread")

      assert Registry.keys(Cyfr.PubSub, self()) == []
    end

    test "carries a payload that names no athanor" do
      assert %Cards{athanor_id: nil, id: "sth_1", kind: :reset} =
               Cards.global(:reset, id: "sth_1")

      assert_raise ArgumentError, fn -> Cards.global(:card, id: "sth_1") end

      assert_raise ArgumentError, fn ->
        FrameState.global(:set, scope: "s", key: "k", token: 1)
      end
    end
  end

  describe "the boot check on declared streams" do
    test "passes the table this boot loaded" do
      assert Cyfr.Application.check_stream_topics!() == :ok
      assert Cyfr.Application.stream_topic_findings(Sanctum.Catalog.stream_entries()) == []
    end

    test "refuses a stream naming no rostered topic, naming the provider, stream and topic" do
      entries = [
        {Opus.ToolServers.Provider, stream("connections.changes", :connections)},
        {Some.Provider, stream("some.stream", :no_such_topic)}
      ]

      error =
        assert_raise RuntimeError, fn -> Cyfr.Application.check_stream_topics!(entries) end

      assert error.message =~ "refusing to boot"
      assert error.message =~ "Some.Provider declares some.stream on :no_such_topic"
      refute error.message =~ "connections.changes"
    end

    test "refuses a stream on a topic no grant can scope" do
      assert [finding] =
               Cyfr.Application.stream_topic_findings([
                 {Some.Provider, stream("some.sessions", :sessions)}
               ])

      assert finding =~ "Some.Provider declares some.sessions on :sessions"

      assert [_subject_shape] =
               Cyfr.Application.stream_topic_findings([
                 {Some.Provider, stream("some.servers", :connections, ~S"\A[a-z]+\z")}
               ])
    end

    test "reads a filtering stream as one that takes no subject" do
      filtering = %{
        stream("some.feeds", :feeds, ~S"\A[a-z]+\z")
        | projection: ["feed"],
          filter: "feed"
      }

      assert Cyfr.Application.stream_topic_findings([{Some.Provider, filtering}]) == []

      # Without its filter, the same subject names a topic the row has not.
      assert [finding] =
               Cyfr.Application.stream_topic_findings([
                 {Some.Provider, %{filtering | filter: nil}}
               ])

      assert finding =~ "Some.Provider declares some.feeds on :feeds"
      assert finding =~ "subject shape"
    end

    test "refuses a stream whose refresh is not an exported function of arity 2" do
      exported = %{stream("some.servers", :connections) | refresh: {Opus.Feeds, :latest}}
      assert Cyfr.Application.stream_topic_findings([{Some.Provider, exported}]) == []

      for refresh <- [
            {Some.Missing, :latest},
            {Opus.Feeds, :no_such},
            {Opus.Feeds, :list}
          ] do
        missing = %{stream("some.servers", :connections) | refresh: refresh}
        assert [finding] = Cyfr.Application.stream_topic_findings([{Some.Provider, missing}])
        assert finding =~ "Some.Provider declares some.servers on :connections"
        assert finding =~ "refresh is not a function of arity 2"
      end

      error =
        assert_raise RuntimeError, fn ->
          Cyfr.Application.check_stream_topics!([
            {Some.Provider, %{stream("some.servers", :connections) | refresh: {Some.Missing, :x}}}
          ])
        end

      assert error.message =~ "refusing to boot"
      assert error.message =~ "refresh is not a function of arity 2"
    end
  end
end
