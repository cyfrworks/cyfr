# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
defmodule Aqua.ReachRosterTest do
  # Everything that sends Aqua a turn states the turn's reach
  # (`Aqua.Runner.send_message/5`, `Aqua.Runner.nudge/4`): the chat the
  # work was asked beside, read from its stored cause (`Aqua.Tape.reach/2`),
  # or beside no chat where that is true. The roster below is exact: each
  # send of a turn the source holds, found by reading it, and each kind of
  # outbox record, names the test that runs one example of it with a
  # shared thread asked beside and the person's private pair standing, and
  # holds that the turn it starts reads the one and not the other. A
  # sender added with no row fails here.
  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)

  # {file, enclosing function, the outbox kind its head names} => the
  # example: {test file, the start of the test's name}.
  @senders %{
    {"apps/cyfr/lib/aqua/crew.ex", "deliver_request", nil} =>
      {"apps/cyfr/test/aqua/crew_test.exs",
       "a planner asked from a question beside a chat, and the turn its answer returns to"},
    {"apps/cyfr/lib/aqua/crew.ex", "work", "crew_reply"} =>
      {"apps/cyfr/test/aqua/crew_test.exs",
       "a planner asked from a question beside a chat, and the turn its answer returns to"},
    {"apps/cyfr/lib/aqua/crew.ex", "failed", nil} =>
      {"apps/cyfr/test/aqua/crew_test.exs",
       "a failed delegation's reply returns to the asking chat"},
    {"apps/cyfr/lib/aqua/crew.ex", "work", "workspace_open"} =>
      {"apps/cyfr/test/aqua/providers/workspace_test.exs",
       "a workspace opened from a question beside a chat, and the turn its report lands in"},
    {"apps/cyfr/lib/aqua/crew.ex", "report", nil} =>
      {"apps/cyfr/test/aqua/crew_test.exs",
       "a refused workspace opening's report returns to the asking chat"},
    {"apps/cyfr/lib/aqua/crew.ex", "work", "canvas_send"} =>
      {"apps/cyfr/test/aqua/crew_test.exs",
       "a workspace thread's state notice is bound to the chat its work was asked beside"},
    {"apps/cyfr/lib/aqua/crew.ex", "work", "seat"} =>
      {"apps/cyfr/test/aqua/crew_test.exs",
       "a shared thread's state notice is bound to that thread"},
    {"apps/cyfr/lib/aqua/crew.ex", "tell", nil} =>
      {"apps/cyfr/test/aqua/crew_test.exs",
       "a person's canvas acts in a workspace thread are sent beside the chat"},
    {"apps/cyfr/lib/aqua/nudge.ex", "nudges", nil} =>
      {"apps/cyfr/test/aqua/nudge_test.exs",
       "a quiet workspace's nudge is bound to the chat its opening was asked beside"},
    {"apps/cyfr/lib/aqua/nudge.ex", "posted", nil} =>
      {"apps/cyfr/test/aqua/nudge_test.exs",
       "a waiting workspace's reminder is bound to the chat its opening was asked beside"},
    {"apps/cyfr/lib/aqua/schedule_turns.ex", "work", nil} =>
      {"apps/cyfr/test/aqua/schedule_turns_test.exs",
       "a schedule made beside a chat fires its turn beside that chat"},
    {"apps/cyfr/lib/aqua/providers/thread.ex", "act", nil} =>
      {"apps/cyfr/test/prism_web/live/aqua_panel_live_test.exs",
       "Aqua asked about a chat is today's daily thread, the pane told the chat only then"}
  }

  # Each kind of outbox record: the sender whose work delivers it, or none
  # for one whose consumer sends no turn.
  @kinds %{
    "crew_request" => {"apps/cyfr/lib/aqua/crew.ex", "deliver_request", nil},
    "crew_reply" => {"apps/cyfr/lib/aqua/crew.ex", "work", "crew_reply"},
    "workspace_open" => {"apps/cyfr/lib/aqua/crew.ex", "work", "workspace_open"},
    "workspace_report" => {"apps/cyfr/lib/aqua/crew.ex", "report", nil},
    "canvas_send" => {"apps/cyfr/lib/aqua/crew.ex", "work", "canvas_send"},
    "card_send" => {"apps/cyfr/lib/aqua/crew.ex", "tell", nil},
    "schedule_outcome" => :sends_no_turn,
    "brain_forget" => :sends_no_turn
  }

  test "every send of a turn in the source is a row, and each row's example test stands" do
    assert Enum.sort(sends()) == Enum.sort(Map.keys(@senders))

    for {sender, {file, name}} <- @senders do
      assert File.read!(Path.join(@root, file)) =~ ~s(test "#{name}),
             "#{inspect(sender)}: no test in #{file} begins #{inspect(name)}"
    end
  end

  test "every outbox kind is a row's, or one whose consumer sends no turn" do
    assert Enum.sort(Map.keys(@kinds)) == Enum.sort(Prima.OutboxRecord.kinds())

    for {kind, sender} <- @kinds, sender != :sends_no_turn do
      assert Map.has_key?(@senders, sender), kind
    end
  end

  # Each call of `Runner.send_message(` or `Runner.nudge(` in the
  # applications' source, by its file, the function it stands in and the
  # outbox kind that function's head names, as the source reads.
  defp sends do
    for path <- Path.wildcard(Path.join(@root, "apps/*/lib/**/*.ex")),
        source = File.read!(path),
        {at, _} <-
          Regex.scan(~r/Runner\.(?:send_message|nudge)\(/, source, return: :index)
          |> List.flatten() do
      head =
        ~r/^\s*defp? ([a-z_?!]+)\(.*$/m
        |> Regex.scan(binary_part(source, 0, at))
        |> List.last()

      [line, name] = head
      kind = with [_, kind] <- Regex.run(~r/kind: "([a-z_]+)"/, line), do: kind
      {Path.relative_to(path, @root), name, kind}
    end
  end
end
