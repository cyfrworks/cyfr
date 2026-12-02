# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.RequestsTest do
  @moduledoc """
  The registry of requests waiting on a person: the one authority on
  whether a request still waits. The first decision ends it, or approves
  it until its call settles it, and acts; every later one, and any from a
  process that does not hold it, is told it was decided and changes
  nothing.
  """

  use ExUnit.Case, async: false

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    {ctx, other} = Sanctum.TestContext.two_contexts()
    {:ok, ctx: ctx, other: other}
  end

  test "the first decision ends a waiting request, and every later one acts on nothing",
       %{ctx: ctx} do
    id = Prima.UUID7.request_id()
    :ok = Cyfr.Requests.open(ctx, id, "schedule.update")

    assert [%{id: ^id, kind: :grant_request}] =
             Cyfr.Requests.waiting(ctx.instance, ctx.athanor_id, ctx.user_id)

    assert Cyfr.Requests.decide(ctx.instance, id, :expired) == :ok
    assert Cyfr.Requests.waiting(ctx.instance, ctx.athanor_id, ctx.user_id) == []

    for outcome <- [:resolved, :expired, :withdrawn],
        do: assert(Cyfr.Requests.decide(ctx.instance, id, outcome) == :decided)

    assert Cyfr.Requests.decide(ctx.instance, Prima.UUID7.request_id(), :resolved) == :decided
  end

  # B holds A's athanor and person ids: a request held at A is A's alone.
  # B lists none of it and decides none of it, and its opening and end
  # are told on A's attention topic, which B's subscriber does not hear.
  test "a request of A's is listed, decided and told nowhere at B", %{ctx: ctx} do
    b = %Prima.Instance{id: Prima.Instance.new_id(), activation: Prima.Instance.new_activation()}
    at_a = Sanctum.Context.actor(ctx)
    at_b = %{at_a | instance: b}
    :ok = Cyfr.Bus.subscribe(at_b, Cyfr.Bus.attention(at_b, ctx.user_id))
    :ok = Cyfr.Bus.subscribe(at_a, Cyfr.Bus.attention(at_a, ctx.user_id))

    id = Prima.UUID7.request_id()
    :ok = Cyfr.Requests.open(ctx, id, "schedule.update")
    a = ctx.instance
    assert_receive %Cyfr.Bus.Attention{instance: ^a, kind: :grant_request}
    refute_received %Cyfr.Bus.Attention{}

    assert Cyfr.Requests.waiting(b, ctx.athanor_id, ctx.user_id) == []

    for outcome <- [:resolved, :expired, :withdrawn],
        do: assert(Cyfr.Requests.decide(b, id, outcome) == :decided)

    assert Cyfr.Requests.approve(b, id) == :decided
    assert [%{id: ^id}] = Cyfr.Requests.waiting(a, ctx.athanor_id, ctx.user_id)

    assert Cyfr.Requests.approve(a, id) == :ok
    assert Cyfr.Requests.settle(b, id, :resolved) == :decided
    assert Cyfr.Requests.settle(a, id, :resolved) == :ok
    assert_receive %Cyfr.Bus.Attention{instance: ^a, kind: :removed}
    refute_received %Cyfr.Bus.Attention{}
  end

  test "an approved request waits on, listed, until its call settles it, and nothing else ends it",
       %{ctx: ctx} do
    id = Prima.UUID7.request_id()
    :ok = Cyfr.Requests.open(ctx, id, "vault.rebind")
    assert Cyfr.Requests.settle(ctx.instance, id, :resolved) == :decided

    assert Cyfr.Requests.approve(ctx.instance, id) == :ok
    assert Cyfr.Requests.approve(ctx.instance, id) == :decided

    for outcome <- [:resolved, :expired, :withdrawn],
        do: assert(Cyfr.Requests.decide(ctx.instance, id, outcome) == :decided)

    assert [%{id: ^id}] = Cyfr.Requests.waiting(ctx.instance, ctx.athanor_id, ctx.user_id)

    assert Task.await(Task.async(fn -> Cyfr.Requests.settle(ctx.instance, id, :resolved) end)) ==
             :decided

    assert Cyfr.Requests.settle(ctx.instance, id, :expired) == :ok
    assert Cyfr.Requests.waiting(ctx.instance, ctx.athanor_id, ctx.user_id) == []
    assert Cyfr.Requests.settle(ctx.instance, id, :resolved) == :decided
    assert Cyfr.Requests.approve(ctx.instance, id) == :decided
  end

  test "only the process that holds a request decides it", %{ctx: ctx} do
    id = Prima.UUID7.request_id()
    :ok = Cyfr.Requests.open(ctx, id, "feed.remove")

    assert Task.await(Task.async(fn -> Cyfr.Requests.decide(ctx.instance, id, :resolved) end)) ==
             :decided

    assert [%{id: ^id}] = Cyfr.Requests.waiting(ctx.instance, ctx.athanor_id, ctx.user_id)
    assert Cyfr.Requests.decide(ctx.instance, id, :resolved) == :ok
  end

  test "a person's waiting requests are theirs alone, in their athanor", %{ctx: ctx, other: other} do
    mine = Prima.UUID7.request_id()
    theirs = Prima.UUID7.request_id()
    :ok = Cyfr.Requests.open(ctx, mine, "layout.edit")
    :ok = Cyfr.Requests.open(other, theirs, "layout.edit")

    assert [%{id: ^mine}] = Cyfr.Requests.waiting(ctx.instance, ctx.athanor_id, ctx.user_id)

    assert [%{id: ^theirs}] =
             Cyfr.Requests.waiting(other.instance, other.athanor_id, other.user_id)

    assert Cyfr.Requests.waiting(other.instance, other.athanor_id, ctx.user_id) == []
  end
end
