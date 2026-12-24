# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.TelemetryBridgeTest do
  @moduledoc """
  The one place a telemetry event becomes a bus message.

  The bridge attaches exactly the catalog's `:bridge` roster, turns each
  event into its one payload from the metadata fields the payload names,
  drops and counts a tenant event that names no athanor, forwards no
  arbitrary error term — a reason is its class and public sentence — and
  is never detached by a publish that fails.
  """
  use ExUnit.Case, async: false

  alias Cyfr.Bus

  alias Cyfr.Bus.{
    ApiKeys,
    AthanorArchived,
    Attention,
    Build,
    CallerInvalidated,
    Entries,
    Execution,
    FeedRun,
    FileListed,
    FileOffer,
    FrameCredential,
    Notify,
    PolicyDecision,
    Prompt,
    Request,
    ScheduleRun,
    Session,
    ShareChanged,
    SharedThreadChanged,
    Tinctures,
    VaultEntryChanged,
    Webhooks
  }

  alias Cyfr.Telemetry.Catalog

  @athanor "ath_bridge"
  # Read against a person's own athanor (their own tests below), so no case.
  @thread_archived [:cyfr, :arca, :thread, :archived]
  @thread_named [:cyfr, :arca, :thread, :named]
  @thread_moved [:cyfr, :arca, :thread, :moved]
  @card_changed [:cyfr, :arca, :card, :changed]
  @state_changed [:cyfr, :arca, :frame_state, :changed]
  @user "user_bridge"
  # A confirmation as the stream names it, and the secret its asker alone holds.
  @ref "cnr_RwUmgDNh5ufeCSEze6Mgzs_TKyc4u-HLi4RFA8i9XZ4"
  @secret "cnf_AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"

  # The suite's CYFR, which every event the bridge forwards names, and the
  # actor of the athanor the cases are about.
  defp instance, do: Arca.Test.SuiteBoot.instance()

  # A frame's grant of the instance row `key` for `thread`, as the gate
  # picks it from a shared thread's frame.
  defp grant(key, thread),
    do: %Prima.StreamGrant{
      topic: key,
      projection: [],
      subject: thread,
      deadline: DateTime.utc_now(),
      bound: DateTime.utc_now(),
      grant_id: "sgr_bridge"
    }

  defp actor, do: Prima.Actor.in_athanor(instance(), @athanor)

  # Every bridged event: the metadata it is emitted with, the topic its
  # message lands on and the message it must be.
  defp cases do
    tenant = %{athanor_id: @athanor}

    cases =
      [
        {[:cyfr, :opus, :execute, :start], Map.put(tenant, :execution_id, "e1"),
         Bus.executions(actor()), {Execution, %{kind: :started, execution_id: "e1"}}},
        {[:cyfr, :opus, :execute, :stop],
         Map.merge(tenant, %{execution_id: "e1", duration_ms: 3}), Bus.executions(actor()),
         {Execution, %{kind: :completed, duration_ms: 3}}},
        {[:cyfr, :opus, :execute, :exception], Map.merge(tenant, %{error: "boom"}),
         Bus.executions(actor()),
         {Execution, %{kind: :failed, error: %{class: :internal, cause: :failed}}}},
        {[:cyfr, :emissary, :request], Map.put(tenant, :method, "tools/call"),
         Bus.requests(actor()), {Request, %{kind: :logged, method: "tools/call"}}},
        {[:cyfr, :sanctum, :policy, :decision], Map.put(tenant, :decision, "denied"),
         Bus.enforcement(actor()), {PolicyDecision, %{kind: :changed, decision: "denied"}}},
        {[:cyfr, :locus, :build, :start], Map.put(tenant, :build_id, "b1"), Bus.builds(actor()),
         {Build, %{kind: :started, build_id: "b1"}}},
        {[:cyfr, :locus, :build, :progress], Map.put(tenant, :phase, :compiling),
         Bus.builds(actor()), {Build, %{kind: :progress, phase: :compiling}}},
        {[:cyfr, :locus, :build, :stop], Map.put(tenant, :status, :ok), Bus.builds(actor()),
         {Build, %{kind: :stopped, status: :ok}}},
        {[:cyfr, :schedules, :fired], Map.merge(tenant, %{schedule_id: "s1", kind: "schedule"}),
         Bus.schedule_runs(actor()), {ScheduleRun, %{kind: :fired, schedule_id: "s1"}}},
        {[:cyfr, :schedules, :failed], Map.merge(tenant, %{schedule_id: "s1", kind: "schedule"}),
         Bus.schedule_runs(actor()), {ScheduleRun, %{kind: :failed, schedule_id: "s1"}}},
        # A schedule's completed run settles its failing on its person's own
        # attention topic (`Cyfr.Providers.AttentionTest` holds every kind).
        {[:cyfr, :schedules, :completed],
         Map.merge(tenant, %{schedule_id: "s1", kind: "schedule", user_id: @user}),
         Bus.attention(actor(), @user),
         {Attention, %{kind: :removed, id: "s1", label: nil, outcome: :resolved}}},
        {[:cyfr, :schedules, :waits],
         Map.merge(tenant, %{
           schedule_id: "s1",
           kind: "schedule",
           user_id: @user,
           fact: :withdrawn
         }), Bus.attention(actor(), @user),
         {Attention, %{kind: :removed, id: "s1", label: nil, outcome: :withdrawn}}},
        {[:cyfr, :compendium, :entry, :install], Map.put(tenant, :name, "c"),
         Bus.entries(actor()), {Entries, %{kind: :installed, name: "c"}}},
        {[:cyfr, :compendium, :entry, :remove], Map.put(tenant, :name, "c"), Bus.entries(actor()),
         {Entries, %{kind: :removed, name: "c"}}},
        {[:cyfr, :compendium, :entry, :push], tenant, Bus.entries(actor()),
         {Entries, %{kind: :pushed}}},
        {[:cyfr, :opus, :tincture, :invoke, :start], Map.put(tenant, :request_id, "r1"),
         Bus.tinctures(actor()), {Tinctures, %{kind: :invoke_started, request_id: "r1"}}},
        {[:cyfr, :opus, :tincture, :invoke, :stop], Map.put(tenant, :status, :error),
         Bus.tinctures(actor()), {Tinctures, %{kind: :invoke_stopped, status: :error}}},
        {[:cyfr, :sanctum, :notify], Map.merge(tenant, %{kind: :athanor_changed, payload: %{}}),
         Bus.notify(actor()), {Notify, %{athanor_id: @athanor, kind: :athanor_changed}}},
        {[:cyfr, :sanctum, :caller, :invalidated], %{hash: "key_1"},
         Bus.caller_invalidated_global(), {CallerInvalidated, %{session_key: "key_1"}}},
        {[:cyfr, :sanctum, :session, :created], %{user_id: @user}, Bus.sessions(),
         {Session, %{kind: :created, user_id: @user}}},
        {[:cyfr, :sanctum, :sessions, :revoked],
         %{user_id: @user, reason: :denied, session_keys: ["key_1"]}, Bus.sessions(),
         {Session, %{kind: :revoked, user_id: @user, reason: :denied, session_keys: ["key_1"]}}},
        {[:cyfr, :sanctum, :frame_credential, :changed],
         %{user_id: @user, credential_id: "fcr_1", change: :suspended},
         Bus.frame_credentials(@user),
         {FrameCredential, %{kind: :suspended, user_id: @user, id: "fcr_1"}}},
        {[:cyfr, :sanctum, :shared_thread, :changed], %{thread_id: "sth_1", user_ids: [@user]},
         Bus.shared_threads(@user),
         {SharedThreadChanged, %{kind: :changed, user_id: @user, thread_id: "sth_1"}}},
        {[:cyfr, :sanctum, :shared_thread, :posted], %{thread_id: "sth_1", user_ids: [@user]},
         Bus.shared_threads(@user),
         {SharedThreadChanged, %{kind: :posted, user_id: @user, thread_id: "sth_1"}}},
        {[:cyfr, :sanctum, :shared_thread, :read], %{thread_id: "sth_1", user_ids: [@user]},
         Bus.shared_threads(@user),
         {SharedThreadChanged, %{kind: :read, user_id: @user, thread_id: "sth_1"}}},
        {[:cyfr, :sanctum, :vault, :entry_changed],
         Map.merge(tenant, %{entry_id: "v1", verb: :rotate, meta: %{name: "k"}}),
         Bus.vault_changed(actor()),
         {VaultEntryChanged, %{kind: :rotate, entry_id: "v1", name: "k"}}},
        {[:cyfr, :sanctum, :athanor, :archived], tenant, Bus.athanor_archived_global(),
         {AthanorArchived, %{athanor_id: @athanor}}},
        {[:cyfr, :sanctum, :api_keys, :changed], tenant, Bus.api_keys(actor()),
         {ApiKeys, %{kind: :changed}}},
        {[:cyfr, :sanctum, :webhooks, :changed], tenant, Bus.webhooks(actor()),
         {Webhooks, %{kind: :changed}}},
        # A path under data/ is read as it stands when its message is
        # delivered (`Cyfr.Providers.FilesTest` holds a file and an offer).
        {[:cyfr, :arca, :file, :changed], Map.put(tenant, :path, "data/gone.txt"),
         Bus.files(actor()), {FileListed, %{kind: :removed, id: "data/gone.txt", name: nil}}}
      ] ++
        confirmation_cases(tenant) ++
        question_cases(tenant) ++
        share_cases() ++ file_offer_cases()

    for {event, metadata, topic, expected} <- cases,
        do: {event, Map.put(metadata, :instance, instance()), topic, expected}
  end

  # A share's durable changes, each on the one global topic as its share
  # id and kind, whatever else the emitter attached.
  defp share_cases do
    for kind <- Prima.ShareKinds.all() do
      {[:cyfr, :sanctum, :share, kind], %{share_id: "shr_1", kind: kind, user_id: @user},
       Bus.shares(), {ShareChanged, %{kind: kind, share_id: "shr_1"}}}
    end
  end

  # Sending a copy: each transition, a receipt that landed and one the
  # sweep failed, heard on the recipient's own topic as the offer, its
  # kind, its sender and the filename.
  defp file_offer_cases do
    for kind <- ~w(offered accepted declined withdrawn expired failed landed)a do
      {[:cyfr, :arca, :file_offer, kind],
       %{
         offer_id: "ofr_1",
         kind: kind,
         sender_user_id: "usr_sender",
         recipient_user_id: @user,
         filename: "q3.csv"
       }, Bus.file_offers(@user),
       {FileOffer,
        %{kind: kind, offer_id: "ofr_1", from_user_id: "usr_sender", filename: "q3.csv"}}}
    end
  end

  # A pending confirmation's life, each on its person's own topic, carrying
  # the ref, operation and expiry and nothing else the emitter attached:
  # never a secret id.
  defp confirmation_cases(tenant) do
    expires_at = ~U[2026-09-30 12:05:00Z]

    metadata =
      Map.merge(tenant, %{
        user_id: @user,
        ref: @ref,
        id: @secret,
        operation: "vault.create",
        opened_at: ~U[2026-09-30 12:00:00Z],
        expires_at: expires_at,
        arguments: %{"fields" => %{"API_KEY" => "sk-never-bridged"}}
      })

    for kind <- [:opened, :confirmed, :consumed, :cancelled, :voided, :expired] do
      {[:cyfr, :sanctum, :confirmation, kind], metadata, Bus.prompts(actor(), @user),
       {Prompt,
        %{
          kind: :confirmation,
          fact: kind,
          ref: @ref,
          expires_at: expires_at
        }}}
    end
  end

  # A reagent's question's life, each on its person's own topic,
  # carrying the ref and expiry and nothing else the emitter attached.
  defp question_cases(tenant) do
    expires_at = ~U[2026-09-30 12:05:00Z]

    metadata =
      Map.merge(tenant, %{
        user_id: @user,
        ref: "q_case",
        opened_at: ~U[2026-09-30 12:00:00Z],
        label: "tables wants to delete a table",
        expires_at: expires_at
      })

    for fact <- [:opened, :answered, :expired, :withdrawn] do
      {[:cyfr, :sanctum, :question, fact], metadata, Bus.prompts(actor(), @user),
       {Prompt, %{kind: :question, fact: fact, ref: "q_case", expires_at: expires_at}}}
    end
  end

  defp listen(topic) do
    case topic do
      "i:" <> _ -> :ok = Bus.subscribe(actor(), topic)
      _global -> :ok = Bus.subscribe_global(instance(), topic)
    end
  end

  # The struct a case names, carrying the fields it names.
  defp matches?(%module{} = heard, {module, fields}),
    do: Enum.all?(fields, fn {key, value} -> Map.get(heard, key) == value end)

  defp matches?(_heard, _expected), do: false

  # A listener of its own on the global `topic`, which hands the test what
  # it hears tagged with the topic, so a test hearing several knows which
  # one a message came by.
  defp relay(topic) do
    test = self()
    instance = instance()

    pid =
      spawn(fn ->
        :ok = Bus.subscribe_global(instance, topic)
        send(test, {:relaying, topic})
        relay_loop(test, topic)
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    assert_receive {:relaying, ^topic}
    {topic, pid}
  end

  # A relay hands on what it hears in order, and what this process
  # broadcast reached each relay before the probe this process sent after
  # it: once every relay has handed its probe back, whatever an event put
  # on its topic is already in this mailbox.
  defp relayed(relays) do
    for {topic, pid} <- relays do
      probe = make_ref()
      send(pid, probe)
      assert_receive {:heard, ^topic, ^probe}
    end

    :ok
  end

  defp relay_loop(test, topic) do
    receive do
      message ->
        send(test, {:heard, topic, message})
        relay_loop(test, topic)
    end
  end

  defp count_drops(test) do
    handler = "bridge-dropped-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:cyfr, :bus, :bridge_dropped],
      fn _event, measurements, metadata, _config ->
        send(test, {:dropped, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  describe "the attachment" do
    test "is exactly the catalog's :bridge roster, one handler each" do
      assert Cyfr.TelemetryBridge.events() == Catalog.consumed_by(:bridge)

      for event <- Catalog.consumed_by(:bridge) do
        ids = event |> :telemetry.list_handlers() |> Enum.map(& &1.id)

        assert Enum.count(ids, &(&1 == Cyfr.TelemetryBridge.handler_id(event))) == 1,
               "#{inspect(event)} is not attached once"
      end
    end

    test "every roster event has its message here, and nothing else does" do
      events = [
        @thread_archived,
        @thread_named,
        @thread_moved,
        @card_changed,
        @state_changed | Enum.map(cases(), &elem(&1, 0))
      ]

      assert Enum.sort(events) == Catalog.consumed_by(:bridge)
    end
  end

  describe "one struct per event" do
    # What waits for a person is read again when its message is delivered.
    setup tags do
      Cyfr.Test.Sandbox.setup!(tags)
      :ok
    end

    test "each event lands on its topic as its payload" do
      for {event, metadata, topic, expected} <- cases() do
        listen(topic)
        :telemetry.execute(event, %{count: 1}, metadata)

        assert_receive heard, 1_000
        assert matches?(heard, expected), "#{inspect(event)} bridged as #{inspect(heard)}"

        # Anything else the same event put on this topic.
        flush()
      end
    end

    # An opening that has ended, as the bridge meets it once its CYFR is
    # open again: the same id under another activation than the live one.
    # Each event is dropped before it is read or built, so the topics of
    # the CYFR's live opening, which carry its id alone, hear nothing.
    test "an event of an opening that has ended reaches none of its CYFR's topics" do
      %Prima.Instance{} = live = instance()
      assert Cyfr.Instances.live?(live)
      ended = %{live | activation: Prima.Instance.new_activation()}
      refute Cyfr.Instances.live?(ended)

      count_drops(self())
      for {_event, _metadata, topic, _expected} <- cases(), do: listen(topic)

      for {event, metadata, _topic, _expected} <- cases() do
        :telemetry.execute(event, %{count: 1}, %{metadata | instance: ended})
        assert_received {:dropped, %{count: 1}, %{event: ^event}}
      end

      refute_received %_{instance: %Prima.Instance{}}
    end

    # An archive names no person: the thread is read when its message is
    # delivered and told to its athanor's person, as their list shows it.
    test "a thread archived reaches its person's list as it reads then" do
      {:ok, user} =
        Sanctum.Test.People.linked(%{id: "bridge-archive", provider: "local", verified: true})

      athanor = Sanctum.Test.People.athanor!(user)
      actor = Prima.Actor.in_athanor(instance(), athanor.id)
      {:ok, daily} = Arca.ThreadStorage.daily(actor, ~D[2026-01-02])
      :ok = Bus.subscribe(actor, Bus.threads(actor, user.id))

      {:ok, _} = Arca.ThreadStorage.archive(actor, daily.id)
      id = daily.id
      assert_receive %Cyfr.Bus.ThreadListed{kind: :daily, id: ^id, archived: true}, 1_000

      # Read when delivered: a thread gone by then is told nothing.
      :telemetry.execute(@thread_archived, %{count: 1}, %{
        instance: instance(),
        athanor_id: athanor.id,
        thread_id: "thread_gone"
      })

      refute_received %Cyfr.Bus.ThreadListed{id: "thread_gone"}
    end

    # A workspace thread its Aqua named a canvas or a title for names no
    # person either: it is read when its message is delivered, title
    # included, and told to its athanor's person.
    test "a workspace thread named reaches its person's list as it reads then" do
      {:ok, user} =
        Sanctum.Test.People.linked(%{id: "bridge-named", provider: "local", verified: true})

      athanor = Sanctum.Test.People.athanor!(user)
      actor = Prima.Actor.in_athanor(instance(), athanor.id)
      {:ok, daily} = Arca.ThreadStorage.daily(actor, ~D[2026-01-02])

      {:ok, %{workspace: workspace}} =
        Arca.TurnStorage.open_workspace(actor, %{
          daily_id: daily.id,
          id: Prima.UUID7.generate_id("thread"),
          title: "Moon report",
          opening: %{
            id: Prima.UUID7.generate_id("msg"),
            author: user.id,
            sent_by: "person",
            content: "write the moon report",
            payload: %{"ask" => "write the moon report"}
          },
          files: fn _thread, _message -> {:ok, []} end,
          person_id: user.id,
          origin: :interactive
        })

      {:ok, %{turn: turn}} =
        Arca.TurnStorage.accept_message(actor, daily.id, %{
          message: %{author: user.id, sent_by: "person", content: "call it the moon board"},
          turn: %{agent: "aqua", requested_by: user.id, origin: :interactive}
        })

      :ok = Bus.subscribe(actor, Bus.threads(actor, user.id))

      {:ok, _} =
        Arca.ThreadStorage.name_workspace(actor, turn.id, workspace.id, %{
          fence: turn.fence,
          title: "Moon board"
        })

      id = workspace.id

      assert_receive %Cyfr.Bus.ThreadListed{kind: :workspace, id: ^id, title: "Moon board"},
                     1_000

      # Read when delivered: a thread gone by then is told nothing.
      :telemetry.execute(@thread_named, %{count: 1}, %{
        instance: instance(),
        athanor_id: athanor.id,
        thread_id: "thread_gone"
      })

      refute_received %Cyfr.Bus.ThreadListed{id: "thread_gone"}
    end

    # A shared thread's cards name no athanor: their reset rides the
    # thread's row of its CYFR alone, never a tenant's or the daily binding.
    test "a shared thread's cards moved reach the thread's instance row alone, as a reset" do
      actor = actor()
      thread = Prima.UUID7.generate_id("sth")
      :ok = Bus.subscribe(actor, Bus.granted_topic(actor, grant(:shared_thread_cards, thread)))
      :ok = Bus.subscribe(actor, Bus.cards(actor, thread))
      :ok = Bus.subscribe(actor, Bus.cards(actor, "daily"))

      :telemetry.execute(@card_changed, %{count: 1}, %{instance: instance(), thread_id: thread})

      assert_receive %Cyfr.Bus.Cards{kind: :reset, id: ^thread, athanor_id: nil}, 1_000
      refute_receive %Cyfr.Bus.Cards{}, 200
    end

    # A committed put's change: on the scope's tenant row for an own
    # thread or the shelf, the thread's instance row for a shared thread,
    # once for a frame's put and once for an Aqua's, its key and value as
    # the put wrote them.
    test "a frame's state moved reaches its scope's row, a shared thread's on the thread's row" do
      actor = actor()
      shelf = "daily:" <> @athanor
      thread = Prima.UUID7.generate_id("sth")
      :ok = Bus.subscribe(actor, Bus.frame_state(actor, shelf))
      :ok = Bus.subscribe(actor, Bus.granted_topic(actor, grant(:shared_thread_state, thread)))
      at = DateTime.utc_now()

      change = %{
        instance: instance(),
        kind: :set,
        key: "pinboard-7f3a",
        value: %{"trip" => "porto"},
        revision: 7,
        by: @user,
        at: at
      }

      for by_kind <- ["person", "agent"] do
        :telemetry.execute(
          @state_changed,
          %{count: 1},
          Map.merge(change, %{athanor_id: @athanor, scope: shelf, by_kind: by_kind})
        )

        assert_receive %Cyfr.Bus.FrameState{
                         kind: :set,
                         scope: ^shelf,
                         key: "pinboard-7f3a",
                         value: %{"trip" => "porto"},
                         revision: 7,
                         by: @user,
                         by_kind: ^by_kind,
                         athanor_id: @athanor
                       },
                       1_000
      end

      :telemetry.execute(
        @state_changed,
        %{count: 1},
        Map.merge(change, %{
          athanor_id: nil,
          scope: thread,
          kind: :removed,
          value: nil,
          by_kind: "person"
        })
      )

      assert_receive %Cyfr.Bus.FrameState{kind: :removed, scope: ^thread, athanor_id: nil}, 1_000
      refute_receive %Cyfr.Bus.FrameState{}, 200
    end

    # A tincture's state is its owner's and every visitor's: a committed put
    # rides the scope's row of its CYFR alone, never the owner's tenant row,
    # which no visitor hears; a put the store refused announces nothing.
    test "a committed put at a tincture's scope goes out once on tincture_state, never on the " <>
           "owner's tenant row, and a rolled-back one nowhere" do
      owner = Arca.Test.Shares.owner!()
      actor = owner.actor
      scope = Arca.FrameState.tincture_scope(owner.actor, "alice", "board")
      now = DateTime.utc_now()

      window =
        Arca.Repo.insert!(%Arca.Schemas.FrameCredential{
          id: Prima.UUID7.generate_id("frc"),
          athanor_id: owner.athanor.id,
          user_id: owner.user.id,
          publisher: "alice",
          name: "board",
          version: "1.0.0",
          version_digest: "sha256:" <> String.duplicate("a", 64),
          frame_id: "frm_bridge",
          source_kind: "session",
          source_id: "c2Vzc2lvbg",
          state: "active",
          purpose: "live",
          deadline: DateTime.add(now, 600, :second),
          inserted_at: now,
          updated_at: now
        })

      :ok = Bus.subscribe(actor, Bus.granted_topic(actor, grant(:tincture_state, scope)))
      :ok = Bus.subscribe(actor, Bus.frame_state(actor, scope))
      put = &Arca.FrameState.put(actor, {:frame, window.id}, scope, &1)

      assert {:ok, %{revision: 1}} = put.(%{key: "k", value: "v", base: 0})

      assert_receive %Cyfr.Bus.FrameState{
                       kind: :set,
                       scope: ^scope,
                       key: "k",
                       value: "v",
                       revision: 1,
                       athanor_id: nil
                     },
                     1_000

      assert {:error, {:stale, 1, "v"}} = put.(%{key: "k", value: "w", base: 0})
      refute_receive %Cyfr.Bus.FrameState{}, 200
    end

    # A thread's cards moved: a reset on its own binding and on the daily
    # binding, read from nothing, so a thread gone by then is told too.
    test "a thread's cards moved reach its binding and the daily binding as a reset" do
      actor = actor()
      :ok = Bus.subscribe(actor, Bus.cards(actor, "thread_moved"))
      :ok = Bus.subscribe(actor, Bus.cards(actor, "daily"))

      :telemetry.execute(@card_changed, %{count: 1}, %{
        instance: instance(),
        athanor_id: actor.athanor_id,
        thread_id: "thread_moved"
      })

      assert_receive %Cyfr.Bus.Cards{kind: :reset, id: "thread_moved", instance: instance}, 1_000
      assert Prima.Instance.same?(instance, instance())
      assert_receive %Cyfr.Bus.Cards{kind: :reset, id: "daily"}, 1_000
      refute_received %Cyfr.Bus.Cards{}

      # A naming, an archive and a move of its state reach the thread's
      # list alone: the writes of the thread's row note its cards where they
      # are written.
      for event <- [@thread_named, @thread_archived, @thread_moved] do
        :telemetry.execute(event, %{count: 1}, %{
          instance: instance(),
          athanor_id: actor.athanor_id,
          thread_id: "thread_moved"
        })
      end

      refute_received %Cyfr.Bus.Cards{}
    end

    test "a root's completion and failure reach the notify topic; a child's do not" do
      listen(Bus.notify(actor()))

      :telemetry.execute([:cyfr, :opus, :execute, :stop], %{}, %{
        instance: instance(),
        athanor_id: @athanor,
        execution_id: "root",
        reference: "r:local.x:1.0.0"
      })

      assert_receive %Notify{kind: :execution_finished, payload: %{execution_id: "root"}}

      :telemetry.execute([:cyfr, :opus, :execute, :exception], %{}, %{
        instance: instance(),
        athanor_id: @athanor,
        execution_id: "child",
        parent_execution_id: "root"
      })

      refute_received %Notify{}
    end

    test "a vault change reaches the athanor's topic and the global one" do
      listen(Bus.vault_changed(actor()))
      listen(Bus.vault_changed_global())

      :telemetry.execute([:cyfr, :sanctum, :vault, :entry_changed], %{}, %{
        instance: instance(),
        athanor_id: @athanor,
        entry_id: "v2",
        verb: :rename,
        meta: %{name: "new", old_name: "old"}
      })

      assert_receive %VaultEntryChanged{kind: :rename, old_name: "old"}
      assert_receive %VaultEntryChanged{kind: :rename, old_name: "old"}
    end

    test "a share's change carries its id and kind and nothing else" do
      listen(Bus.shares())

      :telemetry.execute([:cyfr, :sanctum, :share, :audience], %{count: 1}, %{
        instance: instance(),
        share_id: "shr_audience",
        kind: :audience,
        user_id: @user,
        audience: "thread",
        thread_id: "sth_traders",
        vault_entry_id: "vlt_market",
        fields: %{"API_KEY" => "sk-share-never-bridged"}
      })

      assert_receive %ShareChanged{} = heard

      assert Map.from_struct(heard) == %{
               instance: instance(),
               kind: :audience,
               share_id: "shr_audience"
             }

      refute inspect(heard) =~ "sk-share"
      refute inspect(heard) =~ @user
      refute inspect(heard) =~ "ath_traders"
      refute inspect(heard) =~ "vlt_market"

      # Published once, on the one global topic.
      refute_received %ShareChanged{}
    end

    test "a share event naming no share, or another kind, is dropped and counted" do
      count_drops(self())
      listen(Bus.shares())
      event = [:cyfr, :sanctum, :share, :revoked]

      for metadata <- [
            %{instance: instance(), kind: :revoked},
            %{instance: instance(), share_id: "", kind: :revoked},
            %{instance: instance(), share_id: "shr_1", kind: :caps}
          ] do
        :telemetry.execute(event, %{count: 1}, metadata)
        assert_receive {:dropped, %{count: 1}, %{event: ^event}}
      end

      refute_received %ShareChanged{}
    end

    test "an offer's transition reaches both its people, and a receipt that failed or landed " <>
           "its recipient alone" do
      people = ["usr_sender", "usr_recipient", "usr_other"]
      for person <- people, do: relay(Bus.file_offers(person))

      metadata = %{
        instance: instance(),
        offer_id: "ofr_both",
        sender_user_id: "usr_sender",
        recipient_user_id: "usr_recipient",
        filename: "q3.csv",
        digest: "sha256:never-bridged",
        content: "the bytes, never bridged"
      }

      expected = fn kind ->
        %{
          instance: instance(),
          offer_id: "ofr_both",
          kind: kind,
          from_user_id: "usr_sender",
          filename: "q3.csv"
        }
      end

      for kind <- [:offered, :accepted, :declined, :withdrawn, :expired] do
        :telemetry.execute(
          [:cyfr, :arca, :file_offer, kind],
          %{system_time: 1},
          Map.put(metadata, :kind, kind)
        )

        for person <- ["usr_sender", "usr_recipient"] do
          topic = Bus.file_offers(person)
          assert_receive {:heard, ^topic, heard}
          assert Map.from_struct(heard) == expected.(kind), "#{kind} on #{person}'s topic"
        end

        refute_receive {:heard, _topic, _message}, 50
      end

      # The sender's offer is already accepted; the receipt is the recipient's.
      recipient = Bus.file_offers("usr_recipient")

      for kind <- [:failed, :landed] do
        :telemetry.execute(
          [:cyfr, :arca, :file_offer, kind],
          %{system_time: 1},
          Map.put(metadata, :kind, kind)
        )

        assert_receive {:heard, ^recipient, heard}
        assert Map.from_struct(heard) == expected.(kind)
        refute_receive {:heard, _topic, _message}, 100
      end
    end

    test "a file offer event naming no person, or another kind, is dropped and counted" do
      count_drops(self())
      recipient = relay(Bus.file_offers("usr_recipient"))
      event = [:cyfr, :arca, :file_offer, :offered]

      complete = %{
        instance: instance(),
        offer_id: "ofr_drop",
        kind: :offered,
        sender_user_id: "usr_sender",
        recipient_user_id: "usr_recipient",
        filename: "a.txt"
      }

      for metadata <- [
            Map.delete(complete, :sender_user_id),
            %{complete | recipient_user_id: ""},
            %{complete | kind: :failed}
          ] do
        :telemetry.execute(event, %{system_time: 1}, metadata)
        assert_receive {:dropped, %{count: 1}, %{event: ^event}}
      end

      relayed([recipient])
      refute_received {:heard, _topic, _message}
    end

    test "a notify naming no athanor is the operators'" do
      listen(Bus.platform_notify())

      :telemetry.execute([:cyfr, :sanctum, :notify], %{}, %{
        instance: instance(),
        athanor_id: nil,
        kind: :people_changed,
        payload: %{}
      })

      assert_receive %Notify{athanor_id: :platform, kind: :people_changed}
    end

    test "a cancel reaches the executions topic as a cancel, and the notify topic not at all" do
      listen(Bus.executions(actor()))
      listen(Bus.notify(actor()))

      record = %Opus.Record{
        instance: instance(),
        id: "exec_cancelled",
        athanor_id: @athanor,
        user_id: @user,
        reference: "r:local.x:1.0.0",
        function: "api#run",
        status: :cancelled,
        started_at: ~U[2026-11-09 10:00:00.000001Z],
        completed_at: ~U[2026-11-09 10:00:00.007001Z],
        duration_ms: 7
      }

      :ok = Opus.Telemetry.execute_cancelled(record, "system")

      # A cancel reads as one, in the class and cause a reopen reads too
      # (`Opus.Providers.Feed.recent_runs/2`).
      assert_receive %Execution{
        kind: :cancelled,
        execution_id: "exec_cancelled",
        started_at: ~U[2026-11-09 10:00:00.000001Z],
        ended_at: ~U[2026-11-09 10:00:00.007001Z],
        error: %{class: :cancelled, cause: :cancelled}
      }

      refute_received %Notify{}
    end

    # A visit runs in its owner's athanor (`Opus.Tincture`): its start
    # names its visitor on the owner's executions topic, and the visitor's
    # own athanor, as any other, hears nothing of it.
    test "a visit's start names its visitor on its owner's executions topic alone" do
      listen(Bus.executions(actor()))
      visitors = Prima.Actor.in_athanor(instance(), "ath_visitor")
      :ok = Bus.subscribe(visitors, Bus.executions(visitors))

      record = %Opus.Record{
        instance: instance(),
        id: "exec_visit",
        athanor_id: @athanor,
        user_id: @user,
        reference: "r:local.x:1.0.0",
        function: "api#run",
        status: :running,
        started_at: ~U[2026-11-09 10:00:00.000001Z],
        visitor_id: "user_visitor"
      }

      :ok = Opus.Telemetry.execute_start(record)
      :ok = Opus.Telemetry.execute_start(%{record | id: "exec_own", visitor_id: nil})

      assert_receive %Execution{
        kind: :started,
        athanor_id: @athanor,
        execution_id: "exec_visit",
        visitor_id: "user_visitor"
      }

      assert_receive %Execution{kind: :started, execution_id: "exec_own", visitor_id: nil}
      refute_received %Execution{athanor_id: "ath_visitor"}
    end

    test "a failure carries the class its record keeps, its sentence never, and its times" do
      listen(Bus.executions(actor()))

      record =
        Opus.Record.fail(
          %Opus.Record{
            instance: instance(),
            id: "exec_timed_out",
            athanor_id: @athanor,
            user_id: @user,
            reference: "r:local.x:1.0.0",
            function: "api#run",
            status: :running,
            started_at: ~U[2026-11-09 10:00:00.000001Z]
          },
          "Execution failed: the run ran out of time (upstream said: secret-ish)",
          :timeout
        )

      :ok = Opus.Telemetry.execute_exception(record, record.error)

      assert_receive %Execution{kind: :failed, execution_id: "exec_timed_out"} = failed
      assert failed.error == %{class: :timeout, cause: :timed_out}
      assert failed.started_at == record.started_at
      assert failed.ended_at == record.completed_at
      refute inspect(failed) =~ "upstream said"
    end
  end

  describe "a run of a schedule or a feed" do
    test "a schedule's fire carries its occurrence and due time, and only the fields the payload names" do
      listen(Bus.schedule_runs(actor()))
      listen(Bus.feed_runs(actor()))
      due = ~U[2026-10-27 09:00:00.000000Z]

      :telemetry.execute([:cyfr, :schedules, :fired], %{}, %{
        instance: instance(),
        athanor_id: @athanor,
        schedule_id: "s_due",
        kind: "schedule",
        occurrence_id: "occ_1",
        scheduled_for: due,
        execution_id: "exec_1",
        reference: "r:local.private:1.0.0",
        request_id: "req_private",
        user_id: "user_private"
      })

      assert_receive %ScheduleRun{} = run

      # Its delivery stamp is the time the bridge told it.
      assert run.revision == DateTime.to_unix(run.at, :microsecond)

      assert Map.drop(Map.from_struct(run), [:revision, :at]) == %{
               instance: instance(),
               athanor_id: @athanor,
               kind: :fired,
               schedule_id: "s_due",
               occurrence_id: "occ_1",
               execution_id: "exec_1",
               scheduled_for: due,
               reason: nil
             }

      refute_received %FeedRun{}
    end

    test "a feed's fire and failure ride the feeds' runs, never the schedules', and its failure keeps its notify notice" do
      listen(Bus.schedule_runs(actor()))
      listen(Bus.feed_runs(actor()))
      listen(Bus.notify(actor()))

      :telemetry.execute([:cyfr, :schedules, :fired], %{}, %{
        instance: instance(),
        athanor_id: @athanor,
        schedule_id: "feed_btc",
        kind: "feed",
        occurrence_id: "occ_f",
        execution_id: "exec_f"
      })

      assert_receive %FeedRun{kind: :fired, binding: "feed_btc", occurrence_id: "occ_f"}

      :telemetry.execute([:cyfr, :schedules, :failed], %{}, %{
        instance: instance(),
        athanor_id: @athanor,
        schedule_id: "feed_btc",
        kind: "feed",
        reason: {:missing_permission, :execute}
      })

      assert_receive %FeedRun{kind: :failed, binding: "feed_btc", reason: %{class: :forbidden}}
      assert_receive %Notify{kind: :schedule_failed, payload: %{schedule_id: "feed_btc"}}
      refute_received %ScheduleRun{}
    end

    test "a run whose row kind is not named reaches neither topic, and is counted as dropped" do
      listen(Bus.schedule_runs(actor()))
      listen(Bus.feed_runs(actor()))
      count_drops(self())

      :telemetry.execute([:cyfr, :schedules, :fired], %{}, %{
        instance: instance(),
        athanor_id: @athanor,
        schedule_id: "s_unknown"
      })

      assert_receive {:dropped, %{count: 1}, %{event: [:cyfr, :schedules, :fired]}}
      refute_received %ScheduleRun{}
      refute_received %FeedRun{}
    end
  end

  describe "what the bridge does not forward" do
    test "a tenant event that names no athanor is dropped and counted" do
      count_drops(self())
      listen(Bus.executions(actor()))

      :telemetry.execute([:cyfr, :opus, :execute, :start], %{}, %{
        instance: instance(),
        execution_id: "nowhere"
      })

      assert_receive {:dropped, %{count: 1}, %{event: [:cyfr, :opus, :execute, :start]}}
      refute_received %Execution{}
    end

    test "an arbitrary error term reaches no payload, only its class and the fixed sentence" do
      listen(Bus.schedule_runs(actor()))
      listen(Bus.notify(actor()))
      listen(Bus.executions(actor()))
      secret = {:shutdown, %{token: "sk-live-bridge"}}

      :telemetry.execute([:cyfr, :schedules, :failed], %{}, %{
        instance: instance(),
        athanor_id: @athanor,
        schedule_id: "s_err",
        kind: "schedule",
        reason: secret
      })

      unconfirmed = %{class: :internal, message: "The outcome could not be confirmed."}
      # A canvas's run payloads carry the class and its cause, no sentence.
      assert_receive %ScheduleRun{kind: :failed, reason: %{class: :internal, cause: :failed}}
      assert_receive %Notify{kind: :schedule_failed, payload: %{reason: ^unconfirmed}}

      :telemetry.execute([:cyfr, :opus, :execute, :exception], %{}, %{
        instance: instance(),
        athanor_id: @athanor,
        execution_id: "e_err",
        parent_execution_id: "p",
        error: secret
      })

      assert_receive %Execution{kind: :failed, error: %{class: :internal, cause: :failed}}
    end

    test "an authorization reason is classed by its own vocabulary" do
      listen(Bus.schedule_runs(actor()))

      :telemetry.execute([:cyfr, :schedules, :failed], %{}, %{
        instance: instance(),
        athanor_id: @athanor,
        schedule_id: "s_denied",
        kind: "schedule",
        reason: {:missing_permission, :execute}
      })

      assert_receive %ScheduleRun{kind: :failed, reason: %{class: :forbidden, cause: :refused}}
    end

    test "metadata a payload does not name is not carried" do
      listen(Bus.requests(actor()))

      :telemetry.execute([:cyfr, :emissary, :request], %{}, %{
        instance: instance(),
        athanor_id: @athanor,
        method: "tools/call",
        authorization: "Bearer sk-live"
      })

      assert_receive %Request{} = heard
      refute inspect(heard) =~ "sk-live"
    end

    test "a confirmation reaches its own person alone, with no operation, argument or preview" do
      listen(Bus.prompts(actor(), @user))
      listen(Bus.prompts(actor(), "user_other"))

      :telemetry.execute([:cyfr, :sanctum, :confirmation, :opened], %{count: 1}, %{
        instance: instance(),
        athanor_id: @athanor,
        user_id: @user,
        ref: @ref,
        id: @secret,
        operation: "vault.create",
        expires_at: ~U[2026-09-30 12:05:00Z],
        arguments: %{"fields" => %{"API_KEY" => "sk-confirmed"}},
        preview: %{"resource" => "production-key"}
      })

      assert_receive %Prompt{kind: :confirmation, fact: :opened, ref: @ref} = heard
      refute inspect(heard) =~ "sk-confirmed"
      refute inspect(heard) =~ "production-key"
      refute inspect(heard) =~ "vault.create"
      refute inspect(heard) =~ @secret
      refute Map.has_key?(heard, :id)
      refute Map.has_key?(heard, :operation)

      # Published once, on the person's own topic: another person hears nothing.
      refute_receive %Prompt{}, 100
    end

    test "Sanctum's announcement of a confirmation is what the bridge carries, fact by fact" do
      listen(Bus.prompts(actor(), @user))
      expires_at = ~U[2026-09-30 12:05:00Z]

      fields = %{
        ref: @ref,
        operation: "vault.create",
        opened_at: ~U[2026-09-30 12:00:00Z],
        expires_at: expires_at
      }

      for fact <- Prompt.facts(:confirmation) do
        :ok = Sanctum.Telemetry.confirmation(instance(), fact, @athanor, @user, fields)

        assert_receive %Prompt{
          kind: :confirmation,
          fact: ^fact,
          athanor_id: @athanor,
          ref: @ref,
          expires_at: ^expires_at
        }
      end

      assert_raise FunctionClauseError, fn ->
        Sanctum.Telemetry.confirmation(instance(), :approved, @athanor, @user, fields)
      end
    end

    test "a reagent's question reaches its own person alone, with no summary or operation" do
      listen(Bus.prompts(actor(), @user))
      listen(Bus.prompts(actor(), "user_other"))

      :telemetry.execute([:cyfr, :sanctum, :question, :opened], %{count: 1}, %{
        instance: instance(),
        athanor_id: @athanor,
        user_id: @user,
        ref: "q_bridge",
        expires_at: ~U[2026-09-30 12:05:00Z],
        opened_at: ~U[2026-09-30 12:00:00Z],
        label: "tables wants to delete a table",
        summary: "Drop the table users",
        operation: "DROP TABLE users;"
      })

      assert_receive %Prompt{kind: :question, fact: :opened, ref: "q_bridge"} = heard
      refute inspect(heard) =~ "DROP TABLE"
      refute inspect(heard) =~ "Drop the table"
      refute inspect(heard) =~ "delete a table"
      refute_receive %Prompt{}, 100
    end

    test "Sanctum's announcement of a question is what the bridge carries, fact by fact" do
      listen(Bus.prompts(actor(), @user))
      expires_at = ~U[2026-09-30 12:05:00Z]

      for fact <- Prompt.facts(:question) do
        fields =
          if fact == :opened,
            do: %{
              ref: "q_facts",
              expires_at: expires_at,
              opened_at: ~U[2026-09-30 12:00:00Z],
              label: "tables wants to delete a table"
            },
            else: %{ref: "q_facts", expires_at: expires_at}

        :ok = Sanctum.Telemetry.question(instance(), fact, @athanor, @user, fields)

        assert_receive %Prompt{
          kind: :question,
          fact: ^fact,
          athanor_id: @athanor,
          ref: "q_facts",
          expires_at: ^expires_at
        }
      end
    end

    test "a confirmation naming no person is dropped and counted" do
      count_drops(self())

      :telemetry.execute([:cyfr, :sanctum, :confirmation, :opened], %{count: 1}, %{
        instance: instance(),
        athanor_id: @athanor,
        ref: @ref
      })

      assert_receive {:dropped, %{count: 1}, %{event: [:cyfr, :sanctum, :confirmation, :opened]}}
    end
  end

  describe "resilience" do
    test "a publish that raises never detaches the handler, and the next event still arrives" do
      listen(Bus.notify(actor()))

      # A kind the notify topic does not have: the payload refuses it mid-publish.
      :telemetry.execute([:cyfr, :sanctum, :notify], %{}, %{
        instance: instance(),
        athanor_id: @athanor,
        kind: :not_a_kind,
        payload: %{}
      })

      # A payload that is not a map: a function clause that does not match.
      :telemetry.execute([:cyfr, :sanctum, :notify], %{}, %{
        instance: instance(),
        athanor_id: @athanor,
        kind: :athanor_changed,
        payload: :not_a_map
      })

      handler = Cyfr.TelemetryBridge.handler_id([:cyfr, :sanctum, :notify])
      ids = [:cyfr, :sanctum, :notify] |> :telemetry.list_handlers() |> Enum.map(& &1.id)
      assert handler in ids

      :telemetry.execute([:cyfr, :sanctum, :notify], %{}, %{
        instance: instance(),
        athanor_id: @athanor,
        kind: :athanor_changed,
        payload: %{}
      })

      assert_receive %Notify{kind: :athanor_changed}
    end

    test "metadata with a malformed athanor is dropped, not raised" do
      assert :ok =
               Cyfr.TelemetryBridge.handle_event(
                 [:cyfr, :sanctum, :api_keys, :changed],
                 %{},
                 %{instance: instance(), athanor_id: 42},
                 nil
               )
    end

    test "an unexpected message is survived" do
      assert {:noreply, %{}} = Cyfr.TelemetryBridge.handle_info(:unexpected, %{})
    end
  end

  describe "a close whose row write did not land" do
    setup tags do
      Cyfr.Test.Sandbox.setup!(tags)
      :ok
    end

    test "announces nothing" do
      ctx = Sanctum.TestContext.local()
      actor = Sanctum.Context.actor(ctx)
      :ok = Bus.subscribe(actor, Bus.executions(actor))
      {:ok, grant} = Sanctum.ExecutionStanding.capture(ctx)

      # Admitted nowhere: the terminal write has no running row to close.
      record =
        Opus.Record.new(ctx, "r:local.never-admitted:0.1.0", %{}, function: "api#run")

      close = %Opus.Close{
        ctx: ctx,
        record: record,
        admission: [grant: grant, retention_class: "api"],
        limits: Prima.Authority.zero_limits(),
        started: true
      }

      Opus.Close.complete(close, [], %{"ok" => true})
      Opus.Close.fail(close, [], "it failed")

      # Each close announces from this process, before it returns.
      id = record.id
      refute_received %Execution{execution_id: ^id}
    end
  end

  # A share's recipients live in other athanors: each hears what its owner
  # did on the one global topic, as the share and the kind, and reads what
  # it is offered again under its own context.
  describe "a share its owner revokes" do
    setup tags do
      Cyfr.Test.Sandbox.setup!(tags)
      :ok
    end

    test "reaches a recipient subscribed to the shares topic as its id and kind alone" do
      terry = Arca.Test.Shares.owner!()
      entry = Arca.Test.Shares.entry!(terry.actor)
      share = Arca.Test.Shares.share!(terry.actor, entry.id)

      owner = %{
        Sanctum.TestContext.local(:prism)
        | user_id: terry.user.id,
          athanor_id: terry.athanor.id
      }

      # The recipient is a process of its own, as Alice's page is.
      alice = relay(Bus.shares())

      assert {:ok, _took} =
               Sanctum.Shares.revoke(owner, share.id, Map.take(share, [:audience, :thread_id]))

      topic = Bus.shares()
      share_id = share.id
      assert_receive {:heard, ^topic, %ShareChanged{share_id: ^share_id} = heard}, 1_000
      assert Map.from_struct(heard) == %{instance: instance(), kind: :revoked, share_id: share_id}
      relayed([alice])
      refute_received {:heard, ^topic, %ShareChanged{share_id: ^share_id}}
    end
  end

  # The bridge's handlers run in the emitting process, this one, and the
  # PubSub dispatch sends from it: once `:telemetry.execute/3` returns,
  # every message the event put on a topic this test hears is already in
  # its mailbox, and nothing is left in flight to wait for.
  defp flush do
    receive do
      _ -> flush()
    after
      0 -> :ok
    end
  end

  describe "a shared thread's change" do
    test "reaches the own topic of each person it names" do
      people = ["usr_thread_a", "usr_thread_b"]
      for person <- people ++ ["usr_thread_other"], do: relay(Bus.shared_threads(person))

      :telemetry.execute([:cyfr, :sanctum, :shared_thread, :changed], %{count: 1}, %{
        instance: instance(),
        thread_id: "sth_bridge",
        user_ids: people
      })

      for person <- people do
        topic = Bus.shared_threads(person)
        assert_receive {:heard, ^topic, heard}

        assert heard == %Cyfr.Bus.SharedThreadChanged{
                 instance: instance(),
                 kind: :changed,
                 user_id: person,
                 thread_id: "sth_bridge"
               }
      end

      refute_receive {:heard, _topic, _message}, 100
    end
  end

  describe "a shared thread's change made through its rules" do
    setup tags do
      Cyfr.Test.Sandbox.setup!(tags)
      :ok
    end

    test "is published, after its write commits, on the own topic of the person it seats" do
      alice = Cyfr.Test.ShareFixtures.person!("Alice").user.id
      bob = Cyfr.Test.ShareFixtures.person!("Bob").user.id
      {:ok, thread} = Sanctum.SharedThreads.create(instance(), alice, "Plans")
      thread_id = thread.id

      topic = Bus.shared_threads(bob)
      relay(topic)

      assert {:ok, :added} = Sanctum.SharedThreads.add(instance(), alice, thread_id, user_id: bob)

      assert_receive {:heard, ^topic,
                      %Cyfr.Bus.SharedThreadChanged{
                        kind: :changed,
                        user_id: ^bob,
                        thread_id: ^thread_id
                      }}
    end
  end
end
