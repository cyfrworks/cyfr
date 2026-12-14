# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Providers.InvitationTest do
  @moduledoc """
  The `invitation` tool through the gate: `create` answers the code once,
  with the link that opens it, under keys the call log redacts, and
  keeps the name it offers its newcomer for the invitation page; `list`
  and `revoke` answer the invitation without it; no answer carries a
  null; and each is a person's act, which an API key is refused.
  """

  use ExUnit.Case, async: false

  alias Sanctum.Context

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    n = System.unique_integer([:positive])

    [alice, ops] =
      for name <- ["alice", "ops"] do
        {:ok, user} =
          Sanctum.Test.People.linked(%{
            id: "github|https://github.com|invitation-#{name}-#{n}",
            provider: "github"
          })

        user.id
      end

    {:ok, _} = Sanctum.TestContext.ensure_platform(ops)
    {:ok, thread} = Sanctum.SharedThreads.create(instance(), alice, "Invitation tool #{n}")
    {:ok, alice: alice, ops: ops, thread: thread}
  end

  defp call(ctx, args), do: Sanctum.Gate.call_external("invitation", ctx, args)

  defp instance, do: Arca.Test.SuiteBoot.instance()

  defp ctx(user_id, opts \\ []) do
    Context.build(
      instance: instance(),
      user_id: user_id,
      athanor_id: Keyword.get(opts, :athanor_id, Sanctum.TestContext.athanor_id()),
      provider: "github",
      permissions: [:*],
      scope: :athanor,
      auth_method: Keyword.get(opts, :auth_method, :session),
      authenticated: true,
      platform_admin: Keyword.get(opts, :platform_admin, false),
      via: :screen
    )
  end

  # Every value in the answer, at any depth, is present: an absent value
  # is an absent key.
  defp nulls(value) when is_map(value), do: Enum.flat_map(value, fn {_k, v} -> nulls(v) end)
  defp nulls(value) when is_list(value), do: Enum.flat_map(value, &nulls/1)
  defp nulls(nil), do: [nil]
  defp nulls(_value), do: []

  test "create answers the code once with its link, and list and revoke answer the invitation without it",
       %{alice: alice, thread: thread} do
    assert {:ok, %{invitation: invitation, code: code, invitation_url: link} = created} =
             call(ctx(alice), %{"action" => "create", "thread_id" => thread.id})

    assert link == Sanctum.shared_address(instance()) <> "/invite#" <> code
    assert %{state: "pending", thread_id: thread_id, thread_title: title} = invitation
    assert {thread_id, title} == {thread.id, thread.title}
    assert nulls(created) == []

    refute inspect(Prima.Sanitizer.sanitize(created)) =~ code
    refute Enum.any?(Arca.Repo.all(Arca.Schemas.CallLog), &(inspect(&1) =~ code))

    assert {:ok, %{invitations: [listed], count: 1} = answer} =
             call(ctx(alice), %{"action" => "list"})

    assert listed == invitation
    refute inspect(answer) =~ code

    assert {:ok, %{invitation: %{state: "revoked"} = revoked, message: said}} =
             call(ctx(alice), %{"action" => "revoke", "invitation_id" => invitation.id})

    refute Map.has_key?(revoked, :code)
    # The owner says what went; the command line asks for the id typed first.
    assert said == "The invitation is revoked: its link admits no one."

    assert %Prima.Operation{destroys: "invitation_id", words: %{title: _}} =
             Enum.find(
               Sanctum.Providers.Invitation.definition().operations,
               &(&1.action == "revoke")
             )
  end

  test "create keeps the name it offers, which the invitation page reads, and refuses one that is no name",
       %{alice: alice, thread: thread} do
    assert {:ok, %{invitation: invitation, code: code}} =
             call(ctx(alice), %{"action" => "create", "thread_id" => thread.id, "name" => "mira"})

    assert Arca.Repo.get!(Arca.Schemas.Invitation, invitation.id).name == "mira"
    assert {:ok, %{name: "mira"}} = Sanctum.Invitations.lookup(instance(), code)

    assert {:error, reason} =
             call(ctx(alice), %{
               "action" => "create",
               "thread_id" => thread.id,
               "name" => "Not A Name"
             })

    assert %Prima.Refusal{class: :invalid_argument} = Sanctum.Refusals.classify(reason)
    assert Arca.Repo.aggregate(Arca.Schemas.Invitation, :count) == 1
  end

  test "create says when the link opens only on this computer, and says nothing where it opens elsewhere",
       %{ops: ops} do
    admin = ctx(ops, platform_admin: true)
    private = Sanctum.private_address(admin.instance)

    # With no browser address the link is at the private address, which
    # names this computer alone.
    Cyfr.Test.SanctumValues.browser!(nil)

    assert {:ok, %{local_only: true, invitation_url: ^private <> "/invite#" <> _}} =
             call(admin, %{"action" => "create"})

    # A browser invitation is at the browser address, as before.
    Cyfr.Test.SanctumValues.browser!({:domain, "https://cyfr.example.com"})

    assert {:ok, %{invitation_url: "https://cyfr.example.com/invite#" <> _} = created} =
             call(admin, %{"action" => "create"})

    refute Map.has_key?(created, :local_only)
  end

  test "list answers the name an invitation offers, and none where it offers none", %{ops: ops} do
    admin = ctx(ops, platform_admin: true)
    {:ok, %{invitation: named}} = call(admin, %{"action" => "create", "name" => "uj-wren"})
    {:ok, %{invitation: unnamed}} = call(admin, %{"action" => "create"})

    assert %{name: "uj-wren"} = named
    refute Map.has_key?(unnamed, :name)

    {:ok, %{invitations: listed}} = call(admin, %{"action" => "list"})
    assert Enum.find(listed, &(&1.id == named.id)) == named
    assert Enum.find(listed, &(&1.id == unnamed.id)) == unnamed
  end

  test "an invitation naming no thread carries no thread keys and no null", %{ops: ops} do
    assert {:ok, %{invitation: invitation} = created} =
             call(ctx(ops, platform_admin: true), %{"action" => "create"})

    refute Map.has_key?(invitation, :thread_id)
    refute Map.has_key?(invitation, :thread_title)
    assert nulls(created) == []
  end

  test "an API key is refused every action, and nothing is written", %{
    alice: alice,
    thread: thread
  } do
    key = ctx(alice, auth_method: :api_key)

    for args <- [
          %{"action" => "create", "thread_id" => thread.id},
          %{"action" => "list"},
          %{"action" => "revoke", "invitation_id" => "inv_any"}
        ] do
      assert {:error, reason} = call(key, args)
      assert Sanctum.Refusals.render(reason) =~ "person's act"
    end

    assert Arca.Repo.aggregate(Arca.Schemas.Invitation, :count) == 0
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all.
  describe "what each action of invitation answers" do
    test "every action of invitation declares what it answers" do
      assert Enum.all?(declared_tool().operations, &match?([_ | _], &1.answers))
    end

    # A caller shown one action learns of no other from the words of its
    # answers (an argument's words are main's, written for every action
    # that shares the argument).
    test "a view of one action names no other action in an answer's description" do
      tool = declared_tool()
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

    test "each success is its declared entry", %{alice: alice, ops: ops, thread: thread} do
      held = fn by, action, entry, args ->
        Prima.Test.Answers.assert_answer(
          Sanctum.Provider,
          "invitation",
          action,
          entry,
          call(by, Map.put(args, "action", action))
        )
      end

      a = ctx(alice)
      %{invitation: %{id: id}} = held.(a, "create", "issued", %{"thread_id" => thread.id})
      held.(ctx(ops, platform_admin: true), "create", "issued", %{"name" => "uj-wren"})
      assert %{invitations: [_ | _]} = held.(a, "list", "invitations", %{})
      held.(a, "revoke", "revoked", %{"invitation_id" => id})
    end
  end

  defp declared_tool, do: Enum.find(Sanctum.Provider.tools(), &(&1.name == "invitation"))

  defp descriptions(%{} = schema),
    do:
      Enum.flat_map(schema, fn
        {"description", text} when is_binary(text) -> [text]
        {_key, value} -> descriptions(value)
      end)

  defp descriptions(list) when is_list(list), do: Enum.flat_map(list, &descriptions/1)
  defp descriptions(_value), do: []

  test "an invitation revoked answers revoked, never pending", %{ops: ops} do
    admin = ctx(ops, platform_admin: true)
    {:ok, %{invitation: %{id: id}}} = call(admin, %{"action" => "create"})
    {:ok, revoked} = call(admin, %{"action" => "revoke", "invitation_id" => id})
    operation = Enum.find(declared_tool().operations, &(&1.action == "revoke"))
    assert Prima.Operation.answer_error(operation, "revoked", revoked) == nil
    pending = put_in(revoked, [:invitation, :state], "pending")
    assert Prima.Operation.answer_error(operation, "revoked", pending)
    least = Prima.Operation.example_answer(operation, "revoked", :least)
    assert least.invitation.state == "revoked"
  end
end
