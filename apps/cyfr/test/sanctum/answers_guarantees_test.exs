# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.AnswersGuaranteesTest do
  @moduledoc """
  What the keys and sign-in tools' entries guarantee, from round one of
  slice 3's review: each entry declares what its own handler answers, its
  examples are answers it can give, its vocabularies come from their
  definitions, and the views a caller is shown carry those answers alone.
  """

  use ExUnit.Case, async: false
  alias Prima.Test.AuthorityFixtures
  alias Prima.Operation
  alias Sanctum.Provider

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    Arca.Cache.init()
    {:ok, ctx: Sanctum.TestContext.local(:prism)}
  end

  defp tool(name), do: Enum.find(Provider.tools(), &(&1.name == name))

  defp op(name) do
    [family, action] = String.split(name, ".")
    Enum.find(tool(family).operations, &(&1.action == action))
  end

  defp example(name, size),
    do: Operation.example_answer(op(name), hd(Operation.entries(op(name))).name, size)

  defp accepts(name, term),
    do: Operation.answer_error(op(name), hd(Operation.entries(op(name))).name, term) == nil

  test "the read-only key sees the matching schemas" do
    ctx = %{
      Sanctum.TestContext.local()
      | auth_method: :api_key,
        permissions: MapSet.new([:storage_read, :vault_read]),
        platform_admin: false
    }

    {:ok, %{"tools" => tools}} =
      Emissary.MCP.Router.dispatch(ctx, %Prima.MCP.Message{
        type: :request,
        id: 8,
        method: "tools/list",
        params: nil
      })

    for {family, acts} <- [
          {"oauth", ["list"]},
          {"vault", ["list", "status"]}
        ] do
      view = Enum.find(tools, &(&1["name"] == family))
      shown = view["inputSchema"]["properties"]["action"]["enum"]
      assert Enum.sort(shown) == Enum.sort(acts)

      assert view["outputSchema"] ==
               Operation.output_schema(Enum.map(shown, &op(family <> "." <> &1)))

      refute inspect(view["outputSchema"]) =~ ~s("secret")
    end

    # Keys and webhooks are read by the key that manages them.
    refute Enum.find(tools, &(&1["name"] in ["key", "webhook"]))
  end

  test "chain grant narrows webhook, external-only oauth is absent, wait and JSON omit schemas" do
    for granted <- ["webhook.get", "webhook.list", "aqua.wait", "program.wait"] do
      ctx = Sanctum.Context.enter_guest(%{Sanctum.TestContext.local() | origin: :programmatic})
      ingress = %{"tools" => ["tools.list", granted]}

      graph =
        put_in(
          AuthorityFixtures.graph_map(),
          ["nodes", AuthorityFixtures.caller_ref(), "edges", "@ingress"],
          ingress
        )

      {:ok, blob} = Prima.Authority.Blob.parse(graph)

      {:ok, auth} =
        Prima.Authority.root(AuthorityFixtures.spec(), blob, ceiling: AuthorityFixtures.ceiling())

      {:ok, %{tools: tools}} =
        Sanctum.Gate.call_in_chain("tools", ctx, %{"action" => "list"}, auth,
          lineage: Cyfr.Test.AttemptFixtures.lineage!(ctx, %{authority: auth})
        )

      [family, action] = String.split(granted, ".")
      refute Enum.any?(tools, &(&1["name"] in ["oauth", "key", "vault"]))
      view = Enum.find(tools, &(&1["name"] == family))

      assert view["inputSchema"]["properties"]["action"]["enum"] == [action],
             inspect({granted, tools}, limit: 15)

      if family == "webhook" do
        assert view["outputSchema"] == Operation.output_schema([op(granted)])
      else
        refute Map.has_key?(view, "outputSchema")
      end
    end
  end

  test "presets are the provider's vocabulary and size", %{ctx: ctx} do
    {:ok, answer} = Provider.handle("oauth", ctx, %{"action" => "list"})
    expected = Sanctum.Vault.OAuth.preset_providers()
    assert answer.presets == expected
    for size <- [:full, :least], do: assert(example("oauth.list", size).presets == expected)
    refute accepts("oauth.list", %{answer | presets: []})
  end

  test "create gives back the fresh entry it wrote", %{ctx: ctx} do
    {:ok, %{entry: entry}} =
      Sanctum.TestContext.confirming(
        ctx,
        &Sanctum.Providers.Vault.handle(&1, %{
          "action" => "create",
          "kind" => "api_key",
          "name" => "review",
          "fields" => %{"api_key" => "demo"},
          "destination" => %{"hosts" => ["db.example"]}
        })
      )

    assert %{used_by: [], last_used_at: nil, payload_rev: 0, status: "active", destination: %{}} =
             entry

    # Its examples carry what the creation answers; last_used_at is null on
    # a creation, which Prima declares no field as (a stated limit).
    for size <- [:full, :least],
        do:
          assert(
            match?(
              %{
                entry: %{
                  used_by: [],
                  payload_rev: 0,
                  status: "active",
                  destination: %{}
                }
              },
              example("vault.create", size)
            )
          )
  end

  for {field, value} <- [
        used_by: nil,
        used_by: [%{asker: "x", caller: "x"}],
        status: "revoked",
        destination: nil,
        payload_rev: 1
      ] do
    test "create excludes #{field}=#{inspect(value)}" do
      refute accepts(
               "vault.create",
               put_in(
                 example("vault.create", :full),
                 [:entry, unquote(field)],
                 unquote(Macro.escape(value))
               )
             )
    end
  end

  test "disk states come from the public storage words" do
    for {disk, words} <- Prima.DeviceCert.Storage.words() do
      states =
        for word <- words do
          {:ok, decoded} = Prima.DeviceCert.Storage.read([word])
          to_string(decoded[disk])
        end

      client = hd(example("pairing.list", :full).clients)
      assert Map.fetch!(client.storage, disk) in states
    end
  end

  for {name, path, want} <- [
        {"key.revoke", [:revoked], true},
        {"webhook.revoke", [:revoked], true},
        {"session.end", [:ended], true},
        {"session.lock", [:locked], true},
        {"webhook.get", [:enabled], true},
        {"webhook.update", [:enabled], true},
        {"key.reenable", [:reenabled, :suspended], false},
        {"webhook.reenable", [:reenabled, :suspended], false},
        {"webhook.reenable", [:reenabled, :enabled], true},
        {"athanor.provision", [:provisioned], true},
        {"session.read_resource", [:mimeType], Prima.MediaType.json()}
      ] do
    test "#{name} has a guaranteed #{inspect(path)}" do
      for size <- [:least, :full] do
        assert get_in(example(unquote(name), size), unquote(path)) == unquote(want)
      end
    end
  end

  for action <- ~w(revoke delete) do
    test "the #{action} handler and receipt hold affected both ways", %{ctx: ctx} do
      for unread <- [false, true] do
        {:ok, %{entry: entry}} =
          Sanctum.TestContext.confirming(
            ctx,
            &Sanctum.Providers.Vault.handle(&1, %{
              "action" => "create",
              "kind" => "api_key",
              "name" => "held-#{unread}",
              "fields" => %{"api_key" => "demo"},
              "destination" => %{"hosts" => ["db.example"]}
            })
          )

        args = %{"action" => unquote(action), "id" => entry.id}

        result =
          try do
            if unread,
              do:
                Arca.Repo.query!(
                  "ALTER TABLE question_answers RENAME TO question_answers_unavailable"
                )

            Sanctum.Providers.Vault.handle(ctx, args)
          after
            if unread,
              do:
                Arca.Repo.query!(
                  "ALTER TABLE question_answers_unavailable RENAME TO question_answers"
                )
          end

        held =
          Prima.Test.Answers.assert_answer(Provider, "vault", unquote(action), "receipt", result)

        expected = if unread, do: "could not be read", else: []
        assert held.affected == expected

        assert {:ok, %{details: %{"affected" => said}}} =
                 Sanctum.Catalog.receipt(ctx, "vault." <> unquote(action), args, held)

        assert said == if(unread, do: "could not be read", else: "none")
      end
    end
  end

  for {name, list} <- [
        {"key.list", :keys},
        {"oauth.list", :providers},
        {"webhook.list", :webhooks}
      ] do
    test "#{name} least count matches its list" do
      result = example(unquote(name), :least)
      assert length(result[unquote(list)]) == result.count
    end
  end

  for {name, path} <- [{"key.get", []}, {"key.list", [:keys, 0]}, {"key.reenable", [:reenabled]}] do
    test "#{name} never shows permissions on an unreadable scope" do
      key =
        Enum.reduce(unquote(path), example(unquote(name), :full), fn x, a ->
          if x == 0, do: hd(a), else: a[x]
        end)

      refute key.scope_unreadable and (key.scope != [] or key.tools != [])
    end
  end

  test "a rotation increments even a new vault entry's payload_rev" do
    op = op("vault.rotate")

    for rev <- [0, -1] do
      refute is_nil(
               Operation.answer_error(op, "rotated", %{
                 example("vault.rotate", :full)
                 | payload_rev: rev
               })
             )
    end
  end

  test "oauth.list answers exactly the preset providers" do
    expected = Sanctum.Vault.OAuth.preset_providers()
    refute accepts("oauth.list", %{example("oauth.list", :full) | presets: expected ++ expected})
  end

  for {name, possible} <- [
        {"pairing.approve", ["active"]},
        {"pairing.allow_again", ["revoked"]},
        {"pairing.remove", ["revoked", "removed"]}
      ] do
    test "#{name} answers only the standing its act leaves" do
      refute accepts(unquote(name), %{example(unquote(name), :full) | standing: "suspended"})

      for size <- [:least, :full],
          do: assert(example(unquote(name), size).standing in unquote(possible))
    end
  end

  for name <- ~w(vault.revoke vault.delete) do
    test "#{name}'s examples answer a list of affected answers" do
      for size <- [:least, :full], do: assert(is_list(example(unquote(name), size).affected))
    end
  end

  for name <- ~w(vault.create vault.list) do
    test "#{name}'s examples carry a destination its own grammar admits" do
      for size <- [:full, :least] do
        answer = example(unquote(name), size)

        for entry <- Map.get(answer, :entries, [answer[:entry]]) do
          destination = entry.destination |> Jason.encode!() |> Jason.decode!()
          assert {:ok, _} = Prima.Destination.from_map(destination)
        end
      end
    end
  end

  for {field, bad} <- [
        port: 0,
        port: 65_536,
        hosts: Enum.map(0..Prima.Destination.max_entries(), &"h#{&1}.example.org"),
        paths: Enum.map(0..Prima.Destination.max_entries(), &"/p#{&1}")
      ] do
    test "vault.create refuses a destination its grammar refuses (#{field} #{inspect(bad, limit: 1)})" do
      destination =
        Map.put(%{hosts: ["example.org"], scheme: "https"}, unquote(field), unquote(bad))

      assert {:error, _} =
               destination |> Jason.encode!() |> Jason.decode!() |> Prima.Destination.from_map()

      refute accepts(
               "vault.create",
               put_in(example("vault.create", :full), [:entry, :destination], destination)
             )
    end
  end
end
