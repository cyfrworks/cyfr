# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.ProvisioningReadinessTest do
  @moduledoc """
  What an athanor answers while it is being filled.

  The agent tree reads through the seed overlay from the moment the row
  exists, so a roster is real straight away. An entry listing is
  database rows and answers what is registered, which on a bare athanor is
  nothing until its scan lands. What waits for provisioning is a turn,
  and it says so rather than failing later.
  """
  use ExUnit.Case, async: false

  alias Arca.ProvisioningClaims, as: Claims
  alias Cyfr.Test.Fill
  alias Sanctum.Provisioning
  alias Sanctum.Tenancy.Athanors

  defp instance, do: Arca.Test.SuiteBoot.instance()

  # Another attempt — another boot's — holding the athanor's claim.
  defp held_elsewhere!(athanor_id) do
    actor = %Prima.Actor{instance: instance(), athanor_id: athanor_id}
    {:ok, claim} = Claims.claim(actor, "boot_elsewhere/own_held", "first_need", 60_000, :none)
    claim
  end

  setup do
    Cyfr.Test.Sandbox.setup!()

    n = System.unique_integer([:positive])
    creator = "github|https://github.com|ready-#{n}"
    {:ok, slugs} = Athanors.person_slugs(nil, "Ready #{n}")

    {:ok, athanor} =
      Athanors.create_personal(
        instance(),
        %{name: "Ready #{n}", owner_user_id: creator, created_by: creator},
        slugs
      )

    ctx = %{Sanctum.TestContext.local() | user_id: creator, athanor_id: athanor.id}

    {:ok, athanor: athanor, ctx: ctx}
  end

  test "an unfilled athanor is not ready, and asking starts the fill", %{
    ctx: ctx,
    athanor: athanor
  } do
    refute Provisioning.provisioned?(ctx)

    # The fill runs in the background; once it has settled, its outcome —
    # success or a recorded failure — is on the row.
    assert {{:error, :not_provisioned}, _settled} =
             Fill.settled!(athanor.id, fn -> Provisioning.ready(ctx) end)

    {:ok, athanor} = Athanors.get(instance(), athanor.id)
    assert athanor.provisioned_at || Athanors.provisioning_failure(athanor)
  end

  test "a filled athanor is ready", %{ctx: ctx, athanor: athanor} do
    {:ok, _} = Sanctum.TestContext.mark_provisioned(athanor)
    assert Provisioning.provisioned?(ctx)
    assert :ok = Provisioning.ready(ctx)
  end

  test "an addressed send to an athanor whose Aqua cannot be seeded refuses before acceptance" do
    # A turn is a person's, sent in their own athanor, unfilled as their
    # admission's mint leaves it, whose Aqua is seeded at its first turn
    # (`Aqua.Files.Seed`): here another attempt holds the athanor's claim.
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|unready-#{n}",
        provider: "github"
      })

    own = Sanctum.Test.People.athanor!(user)

    ctx = %{
      Sanctum.TestContext.local()
      | user_id: user.id,
        athanor_id: own.id,
        origin: :interactive
    }

    {:ok, thread} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))
    _held = held_elsewhere!(own.id)

    assert {:error, :not_provisioned} =
             Aqua.Runner.send_message(ctx, thread.id, "@aqua hello", :no_chat, [])

    # Before acceptance: the thread holds no message, so nothing was taken
    # in and left to fail later.
    assert [] = Arca.ThreadStorage.messages(Sanctum.Context.actor(ctx), thread.id)

    # And the refusal has a sentence every surface renders the same way.
    assert Sanctum.Refusals.render(:not_provisioned) =~ "still being prepared"
  end

  test "a reader adds nothing while a fill is already running", %{ctx: ctx, athanor: athanor} do
    # A page load asks several readers, and each starts the fill. Only one
    # attempt runs: the rest read the claim held and return, rather than
    # queueing a worker that would repeat work the running attempt is
    # already doing — or has already failed at.
    held = held_elsewhere!(athanor.id)

    for _ <- 1..12, do: assert(:ok = Sanctum.Provisioning.start_provisioning(ctx))
    assert Provisioning.status(ctx) == :filling
    assert {:error, :not_provisioned} = Provisioning.ready(ctx)

    # None of them filled anything, and none of them touched the claim: a
    # reader reads it, and only a fill takes it.
    assert {:ok, %{provisioned_at: nil} = untouched} = Athanors.get(instance(), athanor.id)
    refute Athanors.provisioning_failure(untouched)

    assert {:ok, current} =
             Claims.current(%Prima.Actor{instance: instance(), athanor_id: athanor.id})

    assert {current.owner, current.fence, current.attempt} ==
             {held.owner, held.fence, held.attempt}
  end

  test "a sign-in's own fill asks for the claim like any other" do
    # Every filler asks for the claim, not only the readers. Pinned on the
    # athanor the sign-in actually fills: the one the admission minted; hold
    # ITS claim, then sign in. A sign-in that filled unclaimed would fill it
    # anyway.
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|claimed-#{n}",
        provider: "github",
        email: "claimed#{n}@example.com",
        verified: true
      })

    own = Sanctum.Test.People.athanor!(user)

    # Clear any record a fill left: what is under test is the claim, not the
    # backoff.
    {:ok, own} = Sanctum.TestContext.mark_provisioned(own)
    :ok = Arca.Athanors.set(Arca.Test.Actor.in_athanor(own.id), provisioned_at: nil)
    {:ok, own} = Arca.Athanors.get(Prima.Actor.system(instance()), own.id)

    refute own.provisioned_at

    held = held_elsewhere!(own.id)

    assert :ok = Sanctum.Provisioning.after_sign_in(instance(), user.id)
    assert {:ok, %{provisioned_at: nil}} = Athanors.get(instance(), own.id)
    assert Athanors.provisioning_failure(Athanors.get(instance(), own.id) |> elem(1)) == nil

    assert {:ok, %{fence: fence, outcome: nil}} =
             Claims.current(%Prima.Actor{instance: instance(), athanor_id: own.id})

    assert fence == held.fence
  end

  test "a sign-in's fill runs under a claim taken through sign_in, settled when it ends" do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|signin-claim-#{n}",
        provider: "github",
        email: "signinclaim#{n}@example.com",
        verified: true
      })

    own = Sanctum.Test.People.athanor!(user)
    assert :ok = Sanctum.Provisioning.after_sign_in(instance(), user.id)

    # This suite ships no bundle, so the fill failed — under the sign-in's
    # own claim, which says so and no longer stands.
    assert {:ok, claim} = Claims.current(%Prima.Actor{instance: instance(), athanor_id: own.id})
    assert claim.entry_kind == "sign_in"
    assert claim.outcome == "failed"
    assert claim.outcome_detail =~ "seed"
    assert String.starts_with?(claim.owner, activation() <> "/")
    refute Claims.live?(instance(), claim)
  end

  test "a claim is released when its attempt ends, not when its process does" do
    # One process fills several athanors in turn — a boot's seed sync walks
    # them all — so a key held for the life of the process would keep the
    # next caller out of an athanor nobody is filling.
    n = System.unique_integer([:positive])
    creator = "github|https://github.com|serial-#{n}"
    {:ok, slugs} = Athanors.person_slugs(nil, "Serial one #{n}")

    {:ok, first} =
      Athanors.create_personal(
        instance(),
        %{name: "Serial one #{n}", owner_user_id: creator, created_by: creator},
        slugs
      )

    {:ok, slugs} = Athanors.person_slugs(nil, "Serial two #{n}")

    {:ok, second} =
      Athanors.create_personal(
        instance(),
        %{
          name: "Serial two #{n}",
          owner_user_id: creator <> "-two",
          created_by: creator <> "-two"
        },
        slugs
      )

    ctx = fn id -> %{Sanctum.TestContext.local() | user_id: creator, athanor_id: id} end

    # Fill both from this process, through the explicit verb, which runs
    # the attempt where it is asked.
    for athanor <- [first, second],
        do:
          assert(
            {:error, _failed} =
              Sanctum.Provisioning.provision(instance(), athanor, ctx.(athanor.id))
          )

    # Neither claim outlives its own attempt: each is settled, and the next
    # caller takes the athanor at once.
    for id <- [first.id, second.id] do
      actor = %Prima.Actor{instance: instance(), athanor_id: id}
      assert {:ok, %{entry_kind: "provision", outcome: outcome} = claim} = Claims.current(actor)
      assert outcome in ["ready", "failed"]
      refute Claims.live?(instance(), claim)

      assert {:ok, %{fence: 2}} =
               Claims.claim(actor, "boot_elsewhere/next", "provision", 1_000, :none)
    end
  end

  test "a fill that failed is not started again by the notice it caused",
       %{ctx: ctx, athanor: athanor} do
    # Recording a failure writes the row, and writing the row announces it —
    # which is what a console page reloads on. Its reads must not start
    # another attempt, or one failure becomes an endless retry.
    assert {{:error, :not_provisioned}, :failed} =
             Fill.settled!(athanor.id, fn -> Sanctum.Provisioning.ready(ctx) end)

    {:ok, failed} = Athanors.get(instance(), athanor.id)
    refute failed.provisioned_at
    assert %{at: first_at} = Athanors.provisioning_failure(failed)

    # Everything the reload would do, several times over.
    for _ <- 1..5, do: assert({:error, :not_provisioned} = Sanctum.Provisioning.ready(ctx))

    {:ok, again} = Athanors.get(instance(), athanor.id)
    assert Athanors.provisioning_failure(again).at == first_at

    # The reader is told the fill failed, from the claim the failed attempt
    # settled — which no reader took again.
    assert Provisioning.status(ctx) == :failed
    actor = %Prima.Actor{instance: instance(), athanor_id: athanor.id}
    assert {:ok, %{fence: 1, outcome: "failed", entry_kind: "first_need"}} = Claims.current(actor)

    # A person who asks is never told to wait: the explicit verb fills now.
    assert {:error, {:provisioning_failed, _, _}} =
             Sanctum.Provisioning.provision(instance(), again, ctx)

    {:ok, retried} = Athanors.get(instance(), athanor.id)
    assert Athanors.provisioning_failure(retried).at != first_at
    assert {:ok, %{fence: 2, outcome: "failed", entry_kind: "provision"}} = Claims.current(actor)
  end

  test "the backoff is the claim's: a failure a minute old no longer holds a reader off",
       %{ctx: ctx, athanor: athanor} do
    assert {{:error, :not_provisioned}, :failed} =
             Fill.settled!(athanor.id, fn -> Provisioning.ready(ctx) end)

    assert Provisioning.status(ctx) == :failed

    # The same failure, a minute and a second ago, on the claim and the row.
    actor = %Prima.Actor{instance: instance(), athanor_id: athanor.id}
    {:ok, claim} = Claims.current(actor)
    long_ago = DateTime.add(DateTime.utc_now(), -61, :second)

    {:ok, _} =
      Arca.Schemas.ProvisioningClaim
      |> Arca.Repo.get!(claim.id)
      |> Ecto.Changeset.change(updated_at: long_ago)
      |> Arca.Repo.update()

    {:ok, _} =
      Arca.Schemas.Athanor
      |> Arca.Repo.get!(athanor.id)
      |> Ecto.Changeset.change(provisioning_failed_at: long_ago)
      |> Arca.Repo.update()

    assert Provisioning.status(ctx) == :unfilled

    # And the next reader starts a fill: a new attempt at the next fence.
    assert {{:error, :not_provisioned}, :failed} =
             Fill.settled!(athanor.id, fn -> Provisioning.ready(ctx) end)

    assert {:ok, %{fence: 2, entry_kind: "first_need"}} = Claims.current(actor)
  end

  test "the failure record is the server's: settings neither forge nor clear it",
       %{ctx: ctx, athanor: athanor} do
    assert {{:error, :not_provisioned}, :failed} =
             Fill.settled!(athanor.id, fn -> Sanctum.Provisioning.ready(ctx) end)

    {:ok, failed} = Athanors.get(instance(), athanor.id)
    assert %{at: failed_at} = Athanors.provisioning_failure(failed)

    # A member's settings patch naming the old document key reaches nothing
    # the backoff reads.
    future = DateTime.utc_now() |> DateTime.add(365, :day) |> DateTime.to_iso8601()

    for patch <- [%{"provisioning_error" => %{"at" => future}}, %{"provisioning_error" => nil}] do
      {:ok, patched} = Athanors.put_settings(instance(), failed, patch)
      assert Athanors.provisioning_failure(patched).at == failed_at
    end
  end

  test "a member that holds no slot starts no fill", %{ctx: ctx, athanor: athanor} do
    # The standing is read from `Arca.ControlPlane`, which answers from its
    # cached row and a monotonic countdown: no query, so a reader's path pays
    # nothing for asking on the way in.
    :ok = Cyfr.Test.Lease.keep!()

    Arca.ControlPlane.record(instance(), :lost)
    assert {:error, :not_provisioned} = Provisioning.ready(ctx)
    {:ok, untouched} = Athanors.get(instance(), athanor.id)
    refute untouched.provisioned_at || Athanors.provisioning_failure(untouched)

    Arca.ControlPlane.record(instance(), :unclaimed)

    assert {{:error, :not_provisioned}, _settled} =
             Fill.settled!(athanor.id, fn -> Provisioning.ready(ctx) end)

    {:ok, attempted} = Athanors.get(instance(), athanor.id)
    assert attempted.provisioned_at || Athanors.provisioning_failure(attempted)
  end

  test "a context with no athanor is never ready" do
    assert Provisioning.provisioned?(%Sanctum.Context{instance: instance(), via: :screen}) ==
             false

    assert :ok =
             Provisioning.start_provisioning(%Sanctum.Context{instance: instance(), via: :screen})
  end

  # The open activation: the lease's owner every claimant names.
  defp activation do
    {:ok, activation} = Arca.ControlPlane.owner(instance())
    activation
  end
end
