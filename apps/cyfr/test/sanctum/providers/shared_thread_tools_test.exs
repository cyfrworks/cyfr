# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Providers.SharedThreadToolsTest do
  @moduledoc """
  The `shared_thread` tool through the gate: every action is a signed-in
  person's and an API key is refused for each; each action answers its
  shape; a refusal reaches the caller as its sentence; `pair` is
  interactive on its annotation.
  """
  use ExUnit.Case, async: false

  alias Sanctum.Context
  alias Sanctum.Refusals

  @actions ~w(create pair get list rename archive unarchive leave people people_here tell_aqua add remove withdraw post messages attach)

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    n = System.unique_integer([:positive])

    [alice, bob, carol] =
      for name <- ~w(alice bob carol) do
        {:ok, user} =
          Sanctum.Test.People.linked(%{
            id: "github|https://github.com|stt-#{name}-#{n}",
            provider: "github",
            email: "stt-#{name}#{n}@example.com",
            verified: true,
            name: "stt-#{name}"
          })

        Sanctum.Test.People.admit!(user)
        user.id
      end

    {:ok, alice: alice, bob: bob, carol: carol}
  end

  defp ctx(user_id, opts \\ []) do
    Context.build(
      instance: Arca.Test.SuiteBoot.instance(),
      user_id: user_id,
      athanor_id: Sanctum.TestContext.athanor_id(),
      provider: "github",
      permissions: [:*],
      scope: :athanor,
      auth_method: Keyword.get(opts, :auth_method, :session),
      authenticated: true,
      via: :screen
    )
  end

  defp call(ctx, args), do: Sanctum.Gate.call_external("shared_thread", ctx, args)

  defp identifier, do: "per_" <> Prima.Digest.sha256_hex("stt-#{System.unique_integer()}")

  defp thread!(by, title \\ "Plans") do
    {:ok, thread} = call(by, %{"action" => "create", "title" => title})
    thread
  end

  test "tell_aqua is the person's own act: refused from a frame's context and from an in-chain caller, writing nothing",
       %{alice: alice} do
    a = ctx(alice)
    thread = thread!(a)
    args = %{"action" => "tell_aqua", "thread" => thread.id, "on" => true}

    framed =
      Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: alice,
        athanor_id: Sanctum.TestContext.athanor_id(),
        provider: "github",
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        frame_credential: "frc_page",
        via: :screen
      )

    assert {:error, reason} = call(framed, args)
    assert Refusals.render(reason) =~ "person's own act"

    assert {:error, _refused} =
             Sanctum.Gate.call_in_chain("shared_thread", a, args, %Prima.Authority{}, [])

    switch = fn ->
      {:ok, %{people: people}} = call(a, %{"action" => "people", "thread" => thread.id})
      for %{user_id: ^alice} = me <- people, do: me.tell_aqua
    end

    assert switch.() == [false]
    assert {:ok, %{tell_aqua: true}} = call(a, args)
    assert switch.() == [true]
    assert {:ok, %{tell_aqua: false}} = call(a, %{args | "on" => false})
    assert switch.() == [false]

    assert {:error, %Prima.Refusal{class: :invalid_argument}} =
             call(a, %{"action" => "tell_aqua", "thread" => thread.id})
  end

  # Who sees whom on a CYFR: the people the door admits are read by a
  # signed-in person in their session alone, by name and nothing else (no
  # id, address or handle leaves), never by a paired device, a key, a
  # schedule, a webhook, a page's frame, the server, a guest, a turn or a
  # signed-out caller.
  test "people_here names the people on this CYFR to a person in a session, names alone, and " <>
         "is refused to every other kind of context",
       %{alice: alice, bob: bob} do
    a = ctx(alice)
    args = %{"action" => "people_here"}

    assert {:ok, %{people: people, more: 0} = answer} = call(a, args)
    assert Map.keys(answer) |> Enum.sort() == [:more, :people]
    assert Enum.all?(people, &is_binary/1)
    assert Sanctum.Tenancy.Users.public_name(Arca.Test.SuiteBoot.instance(), bob) in people
    refute inspect(answer) =~ bob
    refute inspect(answer) =~ "usr_"
    refute inspect(answer) =~ "@example.com"

    # A name typed narrows the names to those holding it.
    assert {:ok, %{people: ["stt-bob"], more: 0}} =
             call(a, Map.put(args, "name", "STT-B"))

    base = [
      instance: Arca.Test.SuiteBoot.instance(),
      user_id: alice,
      athanor_id: Sanctum.TestContext.athanor_id(),
      provider: "github",
      permissions: [:*],
      scope: :athanor,
      authenticated: true
    ]

    others = [
      device: [auth_method: :device, client_id: "paired-fixture", via: :device],
      api_key: [auth_method: :api_key, via: :mcp],
      scheduled: [auth_method: :scheduled, via: :schedule],
      webhook: [auth_method: :webhook, via: :webhook],
      tincture: [auth_method: :tincture, frame_credential: "frc_page", via: :frame],
      framed_session: [auth_method: :session, frame_credential: "frc_page", via: :frame],
      # The server's own context reaches a tool only by a tenant's door
      # (the call log refuses `system` before any handler runs).
      system: [auth_method: :system, via: :schedule],
      signed_out: [
        auth_method: nil,
        user_id: nil,
        authenticated: false,
        permissions: [],
        via: :screen
      ]
    ]

    for {kind, opts} <- others do
      context = Context.build(Keyword.merge(base, opts))

      assert {:error, _refused} = call(context, args),
             "#{kind} must not read the people on this CYFR"
    end

    assert {:error, _refused} =
             Sanctum.Gate.call_in_chain("shared_thread", a, args, %Prima.Authority{}, [])
  end

  test "an API key is refused for every action", %{alice: alice, bob: bob} do
    a = ctx(alice)
    thread = thread!(a)
    key = ctx(alice, auth_method: :api_key)

    t = %{"thread" => thread.id}
    file = %{"filename" => "a.txt", "media_type" => "text/plain", "data" => "YQ=="}

    args = %{
      "create" => %{"title" => "Key"},
      "pair" => %{"user" => bob},
      "get" => t,
      "list" => %{},
      "rename" => Map.put(t, "title", "Key"),
      "archive" => t,
      "unarchive" => t,
      "leave" => Map.put(t, "last", false),
      "people" => t,
      "people_here" => %{},
      "tell_aqua" => Map.put(t, "on", true),
      "add" => Map.put(t, "user_id", bob),
      "remove" => Map.put(t, "user_id", alice),
      "withdraw" => Map.put(t, "identifier", identifier()),
      "post" => Map.put(t, "content", "hi"),
      "messages" => t,
      "attach" => Map.put(t, "files", [file])
    }

    assert Enum.sort(Map.keys(args)) == Enum.sort(@actions)

    for action <- @actions do
      assert {:error, reason} = call(key, Map.put(args[action], "action", action)), action

      if action == "pair" do
        # `consent: :interactive`: the registry refuses a key before the handler runs.
        assert %Prima.Refusal{
                 stage: :admission,
                 reason: {:consent_class_required, {:surface_not_permitted, :api_key}}
               } = reason
      else
        assert Refusals.render(reason) =~ "person's act", action
      end
    end

    # Nothing the key asked was done.
    assert {:ok, %{people: [%{user_id: ^alice}], count: 1}} =
             call(a, %{"action" => "people", "thread" => thread.id})

    assert {:ok, %{count: 1}} = call(a, %{"action" => "list"})
  end

  test "create, get, list, rename, archive, unarchive, people, add, remove, withdraw and leave round-trip; an archive is its archiver's alone",
       %{alice: alice, bob: bob, carol: carol} do
    a = ctx(alice)
    b = ctx(bob)

    assert {:ok, %{id: id, kind: "shared", title: "Plans", status: "active", created_by: ^alice}} =
             call(a, %{"action" => "create", "title" => "Plans"})

    assert {:ok, %{id: ^id, title: "Plans"}} = call(a, %{"action" => "get", "thread" => id})

    assert {:ok, %{thread: ^id, person: %{user_id: ^bob}, state: "added"}} =
             call(a, %{"action" => "add", "thread" => id, "user_id" => bob})

    assert {:ok, %{thread: ^id, state: "added"}} =
             call(a, %{"action" => "add", "thread" => id, "user_id" => carol})

    invited = identifier()

    assert {:ok, %{thread: ^id, person: %{identifier: ^invited}, state: "added"}} =
             call(b, %{"action" => "add", "thread" => id, "identifier" => invited})

    assert {:ok, %{thread: ^id, people: people, count: 4}} =
             call(b, %{"action" => "people", "thread" => id})

    assert [
             %{user_id: ^alice, status: "active"},
             %{user_id: ^bob, status: "active"},
             %{user_id: ^carol, status: "active"},
             %{identifier: ^invited, status: "invited"}
           ] = people

    assert {:ok, %{threads: [%{id: ^id}], count: 1}} = call(b, %{"action" => "list"})

    assert {:ok, %{id: ^id, title: "Trip"}} =
             call(b, %{"action" => "rename", "thread" => id, "title" => "Trip"})

    assert {:ok, %{thread: ^id, identifier: ^invited, state: "withdrawn"}} =
             call(a, %{"action" => "withdraw", "thread" => id, "identifier" => invited})

    # A removal answers whom it removed by their one name, and a person
    # does not remove themselves: they leave.
    assert {:error, {:invalid_argument, _}} =
             call(a, %{"action" => "remove", "thread" => id, "user_id" => alice})

    carol_name = Sanctum.Tenancy.Users.public_name(a.instance, carol)

    assert {:ok, %{thread: ^id, user_id: ^carol, person: ^carol_name, state: "removed"}} =
             call(a, %{"action" => "remove", "thread" => id, "user_id" => carol})

    assert {:ok, %{id: ^id, status: "active", archived_by_you: true}} =
             call(a, %{"action" => "archive", "thread" => id})

    assert {:ok, %{id: ^id, status: "active", archived_by_you: false}} =
             call(b, %{"action" => "get", "thread" => id})

    assert {:ok, %{threads: [%{id: ^id, archived_by_you: true}]}} =
             call(a, %{"action" => "list"})

    assert {:ok, %{id: ^id, status: "active", archived_by_you: false}} =
             call(a, %{"action" => "unarchive", "thread" => id})

    assert {:ok, %{thread: ^id, state: "left", ended: false}} =
             call(a, %{"action" => "leave", "thread" => id, "last" => false})

    assert {:ok, %{thread: ^id, state: "left", ended: true}} =
             call(b, %{"action" => "leave", "thread" => id, "last" => true})

    assert {:ok, %{threads: [], count: 0}} = call(b, %{"action" => "list"})
  end

  test "pair is made for two who share a thread, found again, and names the other person",
       %{alice: alice, bob: bob} do
    a = ctx(alice)
    b = ctx(bob)
    thread = thread!(a)
    {:ok, _} = call(a, %{"action" => "add", "thread" => thread.id, "user_id" => bob})

    assert {:ok, %{kind: "pair", title: nil, with: %{user_id: ^bob}} = pair} =
             call(a, %{"action" => "pair", "user" => bob})

    assert {:ok, %{id: same, with: %{user_id: ^alice}}} =
             call(b, %{"action" => "pair", "user" => alice})

    assert same == pair.id
  end

  test "post, messages and attach round-trip, and attach refuses data that is not base64",
       %{alice: alice, bob: bob} do
    a = ctx(alice)
    b = ctx(bob)
    thread = thread!(a)
    id = thread.id
    {:ok, _} = call(a, %{"action" => "add", "thread" => id, "user_id" => bob})

    assert {:ok, %{seq: 1, author: ^alice, content: "hello", attachments: []}} =
             call(a, %{"action" => "post", "thread" => id, "content" => "hello"})

    assert {:ok, %{seq: 2, author: ^bob, content: "the list", attachments: [ref]} = message} =
             call(b, %{
               "action" => "attach",
               "thread" => id,
               "content" => "the list",
               "files" => [
                 %{
                   "filename" => "list.txt",
                   "media_type" => "text/plain",
                   "data" => Base.encode64("milk, eggs")
                 }
               ]
             })

    assert %{"filename" => "list.txt", "media_type" => "text/plain", "size" => 10} = ref

    assert {:ok, %{bytes: "milk, eggs"}} =
             Sanctum.SharedThreads.attachment(
               Arca.Test.SuiteBoot.instance(),
               alice,
               id,
               message.id,
               ref["stored_name"]
             )

    assert {:ok, %{thread: ^id, messages: [%{seq: 1}, %{seq: 2}], count: 2}} =
             call(a, %{"action" => "messages", "thread" => id})

    assert {:ok, %{messages: [%{seq: 2}], count: 1}} =
             call(a, %{"action" => "messages", "thread" => id, "after_seq" => 1})

    assert {:ok, %{messages: [%{seq: 1}], count: 1}} =
             call(a, %{"action" => "messages", "thread" => id, "limit" => 1})

    assert {:error, {:invalid_argument, "attach: 'bad.txt' is not base64"}} =
             call(a, %{
               "action" => "attach",
               "thread" => id,
               "files" => [
                 %{"filename" => "bad.txt", "media_type" => "text/plain", "data" => "not base64!"}
               ]
             })

    assert {:ok, %{count: 2}} = call(a, %{"action" => "messages", "thread" => id})
  end

  test "a refusal reaches the caller as its sentence", %{alice: alice, bob: bob, carol: carol} do
    a = ctx(alice)
    c = ctx(carol)
    thread = thread!(a)
    id = thread.id
    {:ok, _} = call(a, %{"action" => "add", "thread" => id, "user_id" => bob})

    # Not seated: the thread is missing.
    assert {:error, {:not_found, "Thread", ^id} = reason} =
             call(c, %{"action" => "get", "thread" => id})

    assert Refusals.render(reason) =~ "not found"

    # An id no one admitted holds is not paired with, and no one pairs
    # with themselves.
    assert {:error, {:shared_thread, :not_admitted} = reason} =
             call(c, %{
               "action" => "pair",
               "user" => Prima.UUID7.generate_id(Prima.PersonId.prefix())
             })

    assert Refusals.render(reason) == "You can only pair with someone on this CYFR"

    assert {:error, {:shared_thread, :self} = reason} =
             call(a, %{"action" => "pair", "user" => alice})

    assert Refusals.render(reason) == "A pair is two people — pick someone else"

    # A pair takes no one more.
    {:ok, pair} = call(a, %{"action" => "pair", "user" => bob})

    assert {:error, {:shared_thread, :pair} = reason} =
             call(a, %{"action" => "add", "thread" => pair.id, "user_id" => carol})

    assert Refusals.render(reason) =~ "A pair's two people were set when it opened"

    # A person's own archive still takes their message; a closed thread
    # takes none.
    {:ok, _} = call(a, %{"action" => "archive", "thread" => id})
    assert {:ok, _} = call(a, %{"action" => "post", "thread" => id, "content" => "still"})
    Arca.Test.SharedThreads.close!(id)

    assert {:error, {:shared_thread, :archived} = reason} =
             call(a, %{"action" => "post", "thread" => id, "content" => "late"})

    assert Refusals.render(reason) ==
             "This thread has been archived — no one can talk or add people in it"
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all.
  describe "what each action answers" do
    test "every action of shared_thread declares what it answers" do
      assert Enum.all?(tool().operations, &match?([_ | _], &1.answers))
    end

    # A caller shown one action learns of no other from the words of its
    # answers (an argument's words are main's, written for every action
    # that shares the argument).
    test "a view of one action names no other action in an answer's description" do
      tool = tool()
      actions = Enum.map(tool.operations, & &1.action)

      for action <- actions do
        view = Prima.Operation.restrict(tool, [action])

        words =
          view
          |> Map.get(:output_schema)
          |> descriptions()
          |> Enum.join(" ")
          |> String.downcase()
          |> String.split(~r/[^a-z_]+/)

        assert Enum.filter(actions -- [action], &(&1 in words)) == [], action
      end
    end

    test "each success is its declared entry", %{alice: alice, bob: bob, carol: carol} do
      a = ctx(alice)
      b = ctx(bob)

      held = fn by, action, entry, args ->
        Prima.Test.Answers.assert_answer(
          Sanctum.Provider,
          "shared_thread",
          action,
          entry,
          call(by, Map.put(args, "action", action))
        )
      end

      %{id: id} = held.(a, "create", "thread", %{"title" => "Answers"})
      thread = %{"thread" => id}
      held.(a, "get", "named", thread)
      held.(a, "add", "added", Map.put(thread, "user_id", bob))
      invited = identifier()
      held.(a, "add", "added", Map.put(thread, "identifier", invited))
      held.(a, "list", "threads", %{})
      held.(a, "rename", "thread", Map.put(thread, "title", "Answered"))
      held.(a, "tell_aqua", "switch", Map.put(thread, "on", true))

      # A seat, the reader's own with its switch, and an invitation.
      assert %{people: [_, _, _]} = held.(a, "people", "seats", thread)
      held.(a, "people_here", "names", %{})

      held.(a, "post", "message", Map.put(thread, "content", "hello"))

      files = [
        %{"filename" => "a.txt", "media_type" => "text/plain", "data" => Base.encode64("a")}
      ]

      assert %{attachments: [_]} = held.(b, "attach", "message", Map.put(thread, "files", files))
      held.(a, "messages", "lines", thread)
      held.(a, "withdraw", "withdrawn", Map.put(thread, "identifier", invited))
      {:ok, _} = call(a, %{"action" => "add", "thread" => id, "user_id" => carol})
      held.(a, "remove", "removed", Map.put(thread, "user_id", carol))
      held.(a, "archive", "thread", thread)
      held.(a, "unarchive", "thread", thread)
      assert %{with: %{user_id: ^bob}} = held.(a, "pair", "thread", %{"user" => bob})
      held.(a, "leave", "left", Map.put(thread, "last", false))
    end
  end

  defp tool, do: Enum.find(Sanctum.Provider.tools(), &(&1.name == "shared_thread"))

  defp descriptions(%{} = schema),
    do:
      Enum.flat_map(schema, fn
        {"description", text} when is_binary(text) -> [text]
        {_key, value} -> descriptions(value)
      end)

  defp descriptions(list) when is_list(list), do: Enum.flat_map(list, &descriptions/1)
  defp descriptions(_value), do: []

  # Each write declares what its own handler guarantees, not the record
  # its neighbours share.
  describe "what each write guarantees" do
    test "a pair names its other person, whether made or found", %{alice: alice, bob: bob} do
      operation = operation("pair")

      for _ <- 1..2 do
        {:ok, %{kind: "pair", with: %{user_id: ^bob}} = pair} =
          call(ctx(alice), %{"action" => "pair", "user" => bob})

        assert Prima.Operation.answer_error(operation, "thread", pair) == nil
        assert Prima.Operation.answer_error(operation, "thread", Map.delete(pair, :with))
        assert Prima.Operation.answer_error(operation, "thread", %{pair | kind: "shared"})
      end
    end

    test "a thread made or renamed is a titled shared one with no other person",
         %{alice: alice} do
      a = ctx(alice)
      {:ok, made} = call(a, %{"action" => "create", "title" => "Morning"})
      {:ok, renamed} = call(a, %{"action" => "rename", "thread" => made.id, "title" => "Noon"})

      for {action, answer} <- [{"create", made}, {"rename", renamed}] do
        operation = operation(action)
        assert Prima.Operation.answer_error(operation, "thread", answer) == nil
        assert Prima.Operation.answer_error(operation, "thread", %{answer | title: nil}), action
        assert Prima.Operation.answer_error(operation, "thread", %{answer | kind: "pair"}), action

        with_other = Map.put(answer, :with, %{user_id: "x", name: "x"})
        assert Prima.Operation.answer_error(operation, "thread", with_other), action
      end
    end

    test "a person added is named by exactly one of user id, identifier or handle",
         %{alice: alice, bob: bob} do
      a = ctx(alice)
      thread = thread!(a)
      {:ok, added} = call(a, %{"action" => "add", "thread" => thread.id, "user_id" => bob})
      operation = operation("add")
      assert Prima.Operation.answer_error(operation, "added", added) == nil

      for person <- [%{}, Map.put(added.person, :handle, "other")] do
        assert Prima.Operation.answer_error(operation, "added", %{added | person: person})
      end

      for size <- [:full, :least] do
        assert map_size(Prima.Operation.example_answer(operation, "added", size).person) == 1
      end
    end
  end

  defp operation(action), do: Enum.find(tool().operations, &(&1.action == action))
end
