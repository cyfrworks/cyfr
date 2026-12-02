# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Consent.ProofDBTest do
  use ExUnit.Case, async: false

  alias Arca.Test.SuiteBoot
  alias Sanctum.Consent.Proof.DB

  @digest "sha256:" <> String.duplicate("ab", 32)

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    :ok
  end

  defp bindings(over \\ %{}) do
    Map.merge(
      %{
        kind: :consent_commit,
        commit_digest: @digest,
        actor: "user_1",
        athanor_id: "ath_test",
        profile_id: "prof_1",
        expected_revision: 3
      },
      over
    )
  end

  defp mint!(b \\ bindings(), opts \\ []) do
    {:ok, token} = DB.mint(SuiteBoot.instance(), b, Keyword.get(opts, :ttl_ms, 120_000))
    token
  end

  describe "mint + consume" do
    test "a proof consumes exactly once for its exact bindings" do
      token = mint!()

      assert :ok = DB.consume(SuiteBoot.instance(), token, bindings())
      assert {:error, :not_found} = DB.consume(SuiteBoot.instance(), token, bindings())
    end

    test "the token itself is never stored — only its hash" do
      token = mint!()

      hashes = Arca.Repo.all(Arca.Schemas.ConsentProof) |> Enum.map(& &1.token_hash)
      expected_hash = :crypto.hash(:sha256, token) |> Base.encode16(case: :lower)
      refute token in hashes
      assert expected_hash in hashes
    end

    test "a wrong digest is rejected AND burns the token" do
      token = mint!()
      wrong = bindings(%{commit_digest: "sha256:" <> String.duplicate("cd", 32)})

      assert {:error, {:binding_mismatch, :commit_digest}} =
               DB.consume(SuiteBoot.instance(), token, wrong)

      # Burned: even the correct bindings cannot use it now.
      assert {:error, :not_found} = DB.consume(SuiteBoot.instance(), token, bindings())
    end

    test "each divergent optional binding is named" do
      for {field, value} <- [
            actor: "someone_else",
            profile_id: "prof_2",
            expected_revision: 9
          ] do
        token = mint!()

        assert {:error, {:binding_mismatch, ^field}} =
                 DB.consume(SuiteBoot.instance(), token, bindings(%{field => value}))
      end
    end

    test "kinds are part of the binding — a plan token is not a commit proof" do
      token = mint!(bindings(%{kind: :plan}))

      assert {:error, {:binding_mismatch, :kind}} =
               DB.consume(SuiteBoot.instance(), token, bindings(%{kind: :consent_commit}))
    end

    test "an expired proof is rejected and burned" do
      token = mint!(bindings(), ttl_ms: 1)
      # sleep-ok: the proof's 1 ms lifespan runs out before the consume
      Process.sleep(10)

      assert {:error, :expired} = DB.consume(SuiteBoot.instance(), token, bindings())
      assert {:error, :not_found} = DB.consume(SuiteBoot.instance(), token, bindings())
    end

    test "minting purges expired rows opportunistically" do
      _stale = mint!(bindings(), ttl_ms: 1)
      # sleep-ok: the stale proof's 1 ms lifespan runs out before the next mint purges it
      Process.sleep(10)
      _fresh = mint!()

      assert Arca.Repo.aggregate(Arca.Schemas.ConsentProof, :count) == 1
    end
  end

  describe "concurrency" do
    test "two concurrent consumes produce exactly one :ok" do
      token = mint!()
      parent = self()
      # The tasks are not entered: each is allowed on the opening's pool.
      {:ok, pool} = Arca.Instance.pool(SuiteBoot.instance())

      tasks =
        for _ <- 1..2 do
          Task.async(fn ->
            Ecto.Adapters.SQL.Sandbox.allow(pool, parent, self())
            DB.consume(SuiteBoot.instance(), token, bindings())
          end)
        end

      results = Task.await_many(tasks, 5_000)

      assert Enum.count(results, &(&1 == :ok)) == 1
      assert Enum.count(results, &(&1 == {:error, :not_found})) == 1
    end
  end
end
