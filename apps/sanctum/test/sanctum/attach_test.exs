# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.AttachTest do
  @moduledoc """
  `Sanctum.Attach` decides the value CYFR attaches to one request a run
  makes under a credential need, from the entry the person's answer chose
  and never from the request: an athanor's own entry, read in the run's
  own athanor, active and fitting the need, held to its destination; or a
  share offered to the run's recipient, held to its source's destination
  and counted as the recipient's use. A refusal touches nothing it comes
  before: no use counted and nothing unsealed.
  """

  use ExUnit.Case, async: false

  alias Sanctum.Attach
  alias Sanctum.Context
  alias Sanctum.TestContext

  @secret "sk-attach-material"
  @rule %{in: "header", name: "x-api-key", template: "{value}"}
  @destination %{"hosts" => ["api.example.com"], "methods" => ["GET", "POST"]}
  @share_destination %{
    "hosts" => ["api.example.com"],
    "methods" => ["GET"],
    "paths" => ["/v1/"]
  }
  @need %{provider: "example.com", fields: ["KEY"], scopes: [], attach: @rule}

  setup tags do
    Arca.Test.Sandbox.setup!(tags)

    {person, _user} = TestContext.person!(TestContext.local())
    {:ok, ctx: person}
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp request(url, method \\ "POST"), do: %{uri: URI.parse(url), method: method}

  # An athanor entry, attach-only unless `over` says otherwise, and its row.
  defp entry!(ctx, over \\ %{}) do
    {:ok, view} =
      TestContext.create_vault(
        ctx,
        Map.merge(
          %{
            name: "attach-#{System.unique_integer([:positive])}",
            kind: "api_key",
            provider_hint: "example.com",
            fields: %{"KEY" => @secret},
            destination: @destination
          },
          over
        )
      )

    {:ok, entry} = Arca.VaultStorage.get(Context.actor(ctx), view.id)
    entry
  end

  defp last_used(ctx, entry) do
    {:ok, row} = Arca.VaultStorage.get(Context.actor(ctx), entry.id)
    row.last_used_at
  end

  # A person signed in at this CYFR, in their own athanor, where a share
  # is made.
  defp own!(name) do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sanctum.Test.People.linked(%{id: "local|local|attach-#{n}", provider: "local", name: name})

    Context.build(
      instance: Arca.Test.SuiteBoot.instance(),
      user_id: user.id,
      provider: "local",
      namespace: "attach#{n}",
      athanor_id: Sanctum.Test.People.athanor!(user).id,
      permissions: Context.person_permissions(),
      scope: :athanor,
      auth_method: :session,
      authenticated: true,
      via: :screen
    )
  end

  # The owner's attach-only key shared with everyone, its row and the
  # share, under the proof the creation asks.
  defp shared!(owner) do
    entry = entry!(owner, %{destination: @share_destination})

    {:ok, share} =
      TestContext.confirming(
        owner,
        &Sanctum.Shares.create(&1, %{entry_id: entry.id, audience: "everyone"})
      )

    {entry, share}
  end

  defp share_usage(owner, share) do
    {:ok, usage} = Arca.ShareUsage.usage(Context.actor(owner), share.id, 2)
    usage
  end

  # ---------------------------------------------------------------------------
  # An athanor's own entry
  # ---------------------------------------------------------------------------

  describe "an athanor's own entry" do
    test "attaches its one field by the need's rule, attach-only as it is", %{ctx: ctx} do
      entry = entry!(ctx)
      refute Sanctum.Vault.disclosed?(ctx, entry.name)

      assert {:ok, %{value: @secret, attach: @rule, masking: [@secret]}} =
               Attach.attach(
                 ctx,
                 ctx.user_id,
                 {"api_key", @need},
                 {:entry, entry.id},
                 request("https://api.example.com/v1")
               )

      assert last_used(ctx, entry) != nil
    end

    test "check answers where it may go, and touches nothing", %{ctx: ctx} do
      entry = entry!(ctx)

      assert {:ok, %{destination: %Prima.Destination{hosts: ["api.example.com"]}, source: :own}} =
               Attach.check(ctx, ctx.user_id, @need, {:entry, entry.id})

      assert last_used(ctx, entry) == nil
    end

    test "a request outside its destination is refused, by scheme, port, host or method", %{
      ctx: ctx
    } do
      entry = entry!(ctx)

      for {url, method} <- [
            {"http://api.example.com/v1", "POST"},
            {"https://api.example.com:8443/v1", "POST"},
            {"https://other.example.com/v1", "POST"},
            {"https://api.example.com/v1", "DELETE"}
          ] do
        assert {:error, :destination_mismatch} =
                 Attach.attach(
                   ctx,
                   ctx.user_id,
                   {"api_key", @need},
                   {:entry, entry.id},
                   request(url, method)
                 ),
               "#{method} #{url}"
      end

      assert last_used(ctx, entry) == nil
    end

    test "the need's one field is read from the entry's one field when their names differ", %{
      ctx: ctx
    } do
      entry = entry!(ctx, %{fields: %{"API key" => @secret}})
      need = %{@need | fields: ["GROK_API_KEY"]}

      assert {:ok, %{value: @secret}} =
               Attach.attach(
                 ctx,
                 ctx.user_id,
                 {"api_key", need},
                 {:entry, entry.id},
                 request("https://api.example.com/v1")
               )
    end

    test "an entry labelled for another provider, or for none, serves an attached need: " <>
           "its label only ranks it",
         %{ctx: ctx} do
      for hint <- ["other.com", ""] do
        entry = entry!(ctx, %{provider_hint: hint})

        assert {:ok, %{source: :own}} =
                 Attach.check(ctx, ctx.user_id, @need, {:entry, entry.id})

        assert {:ok, %{value: @secret}} =
                 Attach.attach(
                   ctx,
                   ctx.user_id,
                   {"api_key", @need},
                   {:entry, entry.id},
                   request("https://api.example.com/v1")
                 )
      end
    end

    test "an entry that does not fit the need is refused before anything is unsealed", %{
      ctx: ctx
    } do
      url = request("https://api.example.com/v1")

      for {entry, need} <- [
            # Fields the need reads that the entry does not hold.
            {entry!(ctx, %{fields: %{"KEY" => @secret, "ORG" => "o"}}),
             %{@need | fields: ["SECRET"]}}
          ] do
        assert {:error, :entry_unfit} = Attach.check(ctx, ctx.user_id, need, {:entry, entry.id})

        assert {:error, :entry_unfit} =
                 Attach.attach(ctx, ctx.user_id, {"api_key", need}, {:entry, entry.id}, url)

        assert last_used(ctx, entry) == nil
      end
    end

    test "an entry deleted or revoked since the answer is refused, so the line asks again", %{
      ctx: ctx
    } do
      url = request("https://api.example.com/v1")
      gone = entry!(ctx)
      revoked = entry!(ctx)

      assert {:ok, _took} = Sanctum.Vault.delete(ctx, gone.id)
      assert {:ok, _affected} = Sanctum.Vault.revoke(ctx, revoked.id)

      assert {:error, {:entry_unavailable, "tombstoned"}} =
               Attach.attach(ctx, ctx.user_id, {"api_key", @need}, {:entry, gone.id}, url)

      assert {:error, :not_found} =
               Attach.attach(
                 ctx,
                 ctx.user_id,
                 {"api_key", @need},
                 {:entry, Prima.UUID7.generate_id("vlt")},
                 url
               )

      assert {:error, {:entry_unavailable, _status}} =
               Attach.attach(ctx, ctx.user_id, {"api_key", @need}, {:entry, revoked.id}, url)
    end

    test "another athanor's entry is not found in the run's athanor" do
      alice = own!("Alice")
      terry = own!("Terry")
      terrys = entry!(terry)
      url = request("https://api.example.com/v1")

      assert {:error, :not_found} = Attach.check(alice, alice.user_id, @need, {:entry, terrys.id})

      assert {:error, :not_found} =
               Attach.attach(alice, alice.user_id, {"api_key", @need}, {:entry, terrys.id}, url)

      assert last_used(terry, terrys) == nil
    end

    test "a need naming two fields is ambiguous, and a disclose-only need attaches nothing",
         %{ctx: ctx} do
      entry = entry!(ctx, %{fields: %{"KEY" => @secret, "ORG" => "org-1"}})
      url = request("https://api.example.com/v1")

      assert {:error, {:ambiguous, ["api_key"]}} =
               Attach.attach(
                 ctx,
                 ctx.user_id,
                 {"api_key", %{@need | fields: ["KEY", "ORG"]}},
                 {:entry, entry.id},
                 url
               )

      assert {:error, :connection_not_granted} =
               Attach.attach(
                 ctx,
                 ctx.user_id,
                 {"api_key", %{@need | attach: nil}},
                 {:entry, entry.id},
                 url
               )

      assert last_used(ctx, entry) == nil
    end

    test "an OAuth need attaches the token dispensed for its scopes", %{ctx: ctx} do
      entry =
        entry!(ctx, %{
          kind: "oauth",
          provider_hint: "google",
          fields: %{},
          oauth: %{"access_token" => "ya29.attach"},
          oauth_scopes: ["scope.a"]
        })

      need = %{provider: "google", fields: [], scopes: ["scope.a"], attach: @rule}

      assert {:ok, %{value: "ya29.attach", masking: ["ya29.attach"]}} =
               Attach.attach(
                 ctx,
                 ctx.user_id,
                 {"gmail", need},
                 {:entry, entry.id},
                 request("https://api.example.com/v1")
               )

      # Another scope set does not fit: a token is dispensed for exactly
      # the scopes the entry holds.
      assert {:error, :entry_unfit} =
               Attach.check(ctx, ctx.user_id, %{need | scopes: ["scope.b"]}, {:entry, entry.id})
    end
  end

  # ---------------------------------------------------------------------------
  # A share
  # ---------------------------------------------------------------------------

  describe "a share" do
    test "attaches the one field the need reads from the owner's entry, masked, and counts " <>
           "the recipient's use in the owner's athanor" do
      terry = own!("Terry")
      alice = own!("Alice")
      {_entry, share} = shared!(terry)
      need = %{@need | fields: ["MARKET_KEY"]}

      assert {:ok, %{destination: %Prima.Destination{}, source: :share}} =
               Attach.check(alice, alice.user_id, need, {:share, share.id})

      assert {:ok, %{value: @secret, attach: @rule, masking: [@secret]}} =
               Attach.attach(
                 alice,
                 alice.user_id,
                 {"api_key", need},
                 {:share, share.id},
                 request("https://api.example.com/v1/quotes", "GET")
               )

      assert %{people: [%{user_id: user_id, count: 1}], totals: [%{count: 1}]} =
               share_usage(terry, share)

      assert user_id == alice.user_id
    end

    test "is read as the recipient's offer: a webhook's run uses its creator's, and the " <>
           "owner's own is never offered" do
      terry = own!("Terry")
      alice = own!("Alice")
      {_entry, share} = shared!(terry)
      url = request("https://api.example.com/v1/quotes", "GET")

      webhook_run = %{alice | user_id: "webhook:hook-1", auth_method: :webhook}

      assert {:ok, %{value: @secret}} =
               Attach.attach(
                 webhook_run,
                 alice.user_id,
                 {"api_key", @need},
                 {:share, share.id},
                 url
               )

      assert {:error, :not_offered} =
               Attach.check(alice, terry.user_id, @need, {:share, share.id})

      assert {:error, :not_offered} =
               Attach.attach(alice, terry.user_id, {"api_key", @need}, {:share, share.id}, url)
    end

    test "a request off the source's destination is refused, with no use counted" do
      terry = own!("Terry")
      alice = own!("Alice")
      {entry, share} = shared!(terry)

      for {url, method} <- [
            {"https://other.example.com/v1/quotes", "GET"},
            {"https://api.example.com/v1/quotes", "POST"},
            {"https://api.example.com/v2/quotes", "GET"}
          ] do
        assert {:error, :destination_mismatch} =
                 Attach.attach(
                   alice,
                   alice.user_id,
                   {"api_key", @need},
                   {:share, share.id},
                   request(url, method)
                 ),
               "#{method} #{url}"
      end

      assert share_usage(terry, share) == %{people: [], totals: []}
      assert last_used(terry, entry) == nil
    end

    test "an OAuth need attaches nothing from a share, with no use counted" do
      terry = own!("Terry")
      alice = own!("Alice")
      {entry, share} = shared!(terry)
      url = request("https://api.example.com/v1/quotes", "GET")

      assert {:error, :no_oauth_material} =
               Attach.attach(
                 alice,
                 alice.user_id,
                 {"api_key", %{@need | scopes: ["scope.a"]}},
                 {:share, share.id},
                 url
               )

      assert share_usage(terry, share) == %{people: [], totals: []}
      assert last_used(terry, entry) == nil
    end
  end
end
