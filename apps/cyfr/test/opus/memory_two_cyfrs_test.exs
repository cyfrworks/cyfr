# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.MemoryTwoCyfrsTest do
  @moduledoc """
  With two CYFRs open in one BEAM (`Cyfr.Test.Instances`), whose files
  hold the same athanor id, one report of the machine's use is kept per
  CYFR: each file stores the counters whose athanor names its CYFR
  (`Prima.Instance.Wire`) and none of the other's, and each file's cursor
  moves past the whole report. One poll asks an endpoint once for the
  CYFRs at one cursor, each file keeping its own counters of that one
  answer, each endpoint asked for its own and after each cursor the
  CYFRs are at, page by page, and asks nothing for a CYFR that is closing. A's final read (`Opus.Memory.read_now/2`)
  reads every report to its end at A's cursor and stores it whole, a
  counter the keeper evicted before it simply absent, or stores nothing
  and moves no cursor of A's.
  """

  use ExUnit.Case, async: false

  alias Arca.JobClaims
  alias Cyfr.Test.Instances
  alias Prima.Instance.Wire

  @athanor "ath_test"
  @endpoint "wrk_two_cyfrs"
  @cut "wrk_cut"

  setup_all do
    {:ok, b: Instances.open_b!()}
  end

  setup %{b: b} do
    _owners = Instances.checkout!()
    {:ok, a: Instances.a(), b: b}
  end

  test "each CYFR's file keeps its own counters of one report", %{a: a, b: b} do
    report = %{
      boot: String.duplicate("c", 32),
      budget: 8_000_000,
      work: 6_000_000,
      floor: 40,
      used: 2_000,
      wall: :given,
      counters: [counter(1, a, 40), counter(2, b, 900)],
      next: nil
    }

    endpoint = %{name: @endpoint, service: :runtime, ask: fn _after -> {:ok, report} end}

    for instance <- [a, b] do
      {:ok, claim} =
        JobClaims.claim(instance, "memory", JobClaims.instance_key(), "boot_test", 60_000)

      assert %{@endpoint => {:ok, 2}} = Opus.Memory.poll(instance, [endpoint], claim, :none)
    end

    assert [%{athanor_id: @athanor, bytes: 40}] = stored(a)
    assert [%{athanor_id: @athanor, bytes: 900}] = stored(b)
  end

  test "A's final read stores what the keeper still counts, a counter it evicted absent",
       %{a: a, b: b} do
    keeper = keeper([counter(1, a, 40), counter(2, b, 900)])
    _poller = poller([endpoint(@endpoint, keeper)])
    assert [%{rev: 1}] = stored(a)

    # A's counter at rev 3 went at the keeper's capacity before the read.
    counted = [counter(4, a, 70, "build"), counter(5, b, 950)]
    Agent.update(keeper, fn _pages -> pages(counted) end)

    assert :ok = Opus.Memory.read_now(a, 30_000)
    assert [%{kind: "build", rev: 4, bytes: 70}, %{kind: "run", rev: 1, bytes: 40}] = stored(a)
    assert %{@endpoint => 5} = cursors(a)
  end

  test "a final read that cannot read a report to its end stores nothing and moves no cursor",
       %{a: a, b: b} do
    whole = keeper([counter(1, a, 40), counter(2, b, 900)])
    cut = keeper([counter(1, a, 10), counter(2, b, 20)])
    _poller = poller([endpoint(@endpoint, whole), endpoint(@cut, cut)])
    before = cursors(a)
    assert %{@endpoint => 2, @cut => 2} = before

    Agent.update(whole, fn _pages -> pages([counter(3, a, 50)]) end)

    # Its first page is answered, more follow, and the next ask fails.
    Agent.update(cut, fn _pages ->
      fn
        2 -> {:ok, %{report([counter(3, a, 30)]) | next: 3}}
        _after -> {:error, :unreachable}
      end
    end)

    assert {:error, {:unasked, @cut, :unreachable}} = Opus.Memory.read_now(a, 30_000)
    assert cursors(a) == before
    assert Enum.all?(stored(a) ++ stored(a, @cut), &(&1.rev == 1))
  end

  # The close waits for its final read no longer than its deadline. The
  # read the poller had begun goes on to its end and stores the report
  # whole, so nothing is left half moved.
  test "a final read the poller has not answered within its deadline is unanswered within it",
       %{a: a, b: b} do
    keeper = keeper([counter(1, a, 40), counter(2, b, 900)])
    _poller = poller([endpoint(@endpoint, keeper)])
    assert %{@endpoint => 2} = cursors(a)
    test = self()
    counted = [counter(3, a, 50)]

    # The next ask is answered only once the test says so.
    Agent.update(keeper, fn _pages ->
      fn after_rev ->
        send(test, {:asked, self()})

        receive do
          :answer -> pages(counted).(after_rev)
        end
      end
    end)

    began = System.monotonic_time(:millisecond)
    assert {:error, :unanswered} = Opus.Memory.read_now(a, 500)
    waited = System.monotonic_time(:millisecond) - began
    assert waited >= 500 and waited < 1_500
    assert_received {:asked, asking}
    assert %{@endpoint => 2} = cursors(a)

    Agent.update(keeper, fn _blocked -> pages(counted) end)
    send(asking, :answer)

    Prima.Test.Wait.wait_until(
      fn -> cursors(a) == %{@endpoint => 3} end,
      5_000,
      "the read under way to store its report whole"
    )

    assert [%{rev: 3, bytes: 50}] = stored(a)
  end

  test "one poll asks an endpoint once for both CYFRs, and each file keeps its own counters",
       %{a: a, b: b} do
    name = "wrk_once_#{System.unique_integer([:positive])}"
    keeper = keeper([counter(1, a, 40), counter(2, b, 900), counter(3, a, 60, "build")])
    asked = counted(keeper)
    poller = poller([%{name: name, service: :runtime, ask: asked.ask}])

    # Both files at one cursor, from 0: one ask after it, read by both.
    assert asked.revs.() == [0]

    assert [%{rev: 3, kind: "build", bytes: 60}, %{rev: 1, kind: "run", bytes: 40}] =
             stored(a, name)

    assert [%{rev: 2, kind: "run", bytes: 900}] = stored(b, name)
    assert {cursors(a)[name], cursors(b)[name]} == {3, 3}

    # The answer lives one poll: each next poll asks again, once, after the
    # cursor both files moved to, and hears what the keeper counted since.
    send(poller, :poll)
    _state = :sys.get_state(poller)
    Agent.update(keeper, fn _pages -> pages([counter(4, a, 80, "build")]) end)
    send(poller, :poll)
    _state = :sys.get_state(poller)

    assert asked.revs.() == [0, 3, 3]
    assert [%{rev: 4, kind: "build", bytes: 80}, %{rev: 1}] = stored(a, name)
    assert {cursors(a)[name], cursors(b)[name]} == {4, 4}
  end

  test "an endpoint that does not answer is asked once a poll for both CYFRs" do
    asked = counted(fn _after -> {:error, :unreachable} end)
    poller = poller([%{name: "wrk_down", service: :runtime, ask: asked.ask}])
    send(poller, :poll)
    _state = :sys.get_state(poller)

    assert asked.revs.() == [0, 0]
  end

  test "a closing CYFR is not asked for and its file is not written", %{a: a, b: b} do
    {description, folder} = Instances.description(:c)
    on_exit(fn -> Instances.close!(description.id, folder) end)
    {:ok, c} = Cyfr.Instances.open(description)
    assert {:ok, _tickets} = Cyfr.Instances.Gate.begin_close(c)
    assert c.id in Enum.map(Cyfr.Instances.open_instances(), & &1.id)

    name = "wrk_closing_#{System.unique_integer([:positive])}"
    asked = counted(keeper([counter(1, a, 40), counter(2, b, 900), counter(3, c, 70)]))
    _poller = poller([%{name: name, service: :runtime, ask: asked.ask}])

    assert asked.revs.() == [0]
    assert [%{rev: 1, bytes: 40}] = stored(a, name)
    assert [%{rev: 2, bytes: 900}] = stored(b, name)

    :ok = Instances.close!(c.id)
    assert Instances.sql!(description.database, "SELECT count(*) FROM memory_endpoints") == [[0]]
    assert Instances.sql!(description.database, "SELECT count(*) FROM memory_counters") == [[0]]
  end

  test "one poll asks each endpoint once, and each file stores each answer under its endpoint",
       %{a: a, b: b} do
    [first, second] = for _n <- 1..2, do: "wrk_each_#{System.unique_integer([:positive])}"
    one = counted(keeper([counter(1, a, 40), counter(2, b, 900)]))
    other = counted(keeper([counter(1, a, 10), counter(2, b, 20)]))

    _poller =
      poller([
        %{name: first, service: :runtime, ask: one.ask},
        %{name: second, service: :runtime, ask: other.ask}
      ])

    assert {one.revs.(), other.revs.()} == {[0], [0]}
    assert {stored(a, first), stored(a, second)} |> bytes() == {[40], [10]}
    assert {stored(b, first), stored(b, second)} |> bytes() == {[900], [20]}
  end

  # A's file already past rev 2, B's at 0: each is asked after its own
  # cursor and keeps what it would have heard alone.
  test "one poll asks once after each cursor its CYFRs are at", %{a: a, b: b} do
    name = "wrk_cursors_#{System.unique_integer([:positive])}"
    keeper = keeper([counter(1, a, 40), counter(2, b, 900)])

    {:ok, claim} = JobClaims.claim(a, "memory", JobClaims.instance_key(), "boot_test", 60_000)
    assert %{^name => {:ok, 2}} = Opus.Memory.poll(a, [endpoint(name, keeper)], claim, :none)
    :ok = JobClaims.release(a, claim)

    Agent.update(keeper, fn _pages ->
      pages([
        counter(1, a, 40),
        counter(2, b, 900),
        counter(3, b, 950, "build"),
        counter(4, a, 70, "build")
      ])
    end)

    asked = counted(keeper)
    _poller = poller([%{name: name, service: :runtime, ask: asked.ask}])

    assert Enum.sort(asked.revs.()) == [0, 2]

    assert [%{rev: 4, kind: "build", bytes: 70}, %{rev: 1, kind: "run", bytes: 40}] =
             stored(a, name)

    assert [%{rev: 3, kind: "build", bytes: 950}, %{rev: 2, kind: "run", bytes: 900}] =
             stored(b, name)

    assert {cursors(a)[name], cursors(b)[name]} == {4, 4}
  end

  test "an answer of several pages is asked once a page for both CYFRs", %{a: a, b: b} do
    name = "wrk_pages_#{System.unique_integer([:positive])}"

    counters = [
      counter(1, a, 40),
      counter(2, b, 900),
      counter(3, a, 60, "build"),
      counter(4, b, 950, "build")
    ]

    keeper =
      start_supervised!(
        Supervisor.child_spec({Agent, fn -> paged(counters, 2) end}, id: {:paged, name})
      )

    asked = counted(keeper)
    _poller = poller([%{name: name, service: :runtime, ask: asked.ask}])

    assert asked.revs.() == [0, 2]
    assert [%{rev: 3, kind: "build"}, %{rev: 1, kind: "run"}] = stored(a, name)
    assert [%{rev: 4, kind: "build"}, %{rev: 2, kind: "run"}] = stored(b, name)
    assert {cursors(a)[name], cursors(b)[name]} == {4, 4}
  end

  defp bytes({one, other}), do: {Enum.map(one, & &1.bytes), Enum.map(other, & &1.bytes)}

  # A keeper answering at most `size` counters after the rev asked, saying
  # more follow while they do.
  defp paged(counters, size) do
    fn after_rev ->
      {page, rest} = counters |> Enum.filter(&(&1.rev > after_rev)) |> Enum.split(size)
      {:ok, %{report(page) | next: if(rest == [], do: nil, else: List.last(page).rev)}}
    end
  end

  # An endpoint asking `keeper` (or answering as a function does) that
  # records each rev it was asked after.
  defp counted(keeper) do
    id = {:counted, System.unique_integer([:positive])}
    revs = start_supervised!(Supervisor.child_spec({Agent, fn -> [] end}, id: id))

    answer =
      if is_function(keeper, 1), do: keeper, else: &Agent.get(keeper, fn pages -> pages end).(&1)

    %{
      ask: fn after_rev ->
        Agent.update(revs, &[after_rev | &1])
        answer.(after_rev)
      end,
      revs: fn -> revs |> Agent.get(& &1) |> Enum.reverse() end
    }
  end

  # A keeper's counters, answering each ask with those after the rev
  # asked: a function the test may swap.
  defp keeper(counters) do
    id = {:keeper, System.unique_integer([:positive])}
    start_supervised!(Supervisor.child_spec({Agent, fn -> pages(counters) end}, id: id))
  end

  defp pages(counters),
    do: fn after_rev -> {:ok, report(Enum.filter(counters, &(&1.rev > after_rev)))} end

  defp endpoint(name, keeper),
    do: %{
      name: name,
      service: :runtime,
      ask: fn after_rev -> Agent.get(keeper, & &1).(after_rev) end
    }

  # The poller under its own name, which `Opus.Memory.read_now/2` asks, once
  # its first poll, sent at its start, has stored what each keeper counts.
  defp poller(endpoints) do
    poller = start_supervised!({Opus.Memory, endpoints: endpoints})
    _state = :sys.get_state(poller)
    poller
  end

  defp report(counters) do
    %{
      boot: String.duplicate("c", 32),
      budget: 8_000_000,
      work: 6_000_000,
      floor: 40,
      used: 2_000,
      wall: :given,
      counters: counters,
      next: nil
    }
  end

  defp cursors(instance) do
    {:ok, rows} = Arca.MemoryRecord.endpoints(Prima.Actor.system(instance), 60_000)
    Map.new(rows, &{&1.endpoint, &1.after})
  end

  # A counter of `instance`'s athanor as the keeper reports it.
  defp counter(rev, instance, bytes, kind \\ "run") do
    %{
      rev: rev,
      day: Date.utc_today(),
      athanor: Wire.encode(instance, @athanor),
      kind: kind,
      subject: nil,
      bytes: bytes,
      mib_ms: 0,
      measured_ms: 0,
      cpu_ms: 0,
      peak_bytes: 0,
      cap: 0,
      machine: 0,
      either: 0
    }
  end

  defp stored(instance, endpoint \\ @endpoint) do
    {:ok, counters} = Arca.MemoryRecord.counters(Prima.Actor.system(instance))

    counters
    |> Enum.filter(&(&1.endpoint == endpoint))
    |> Enum.sort_by(&{&1.kind, &1.rev})
  end
end
