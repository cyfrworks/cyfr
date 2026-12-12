# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.GuideProtocolDriftTest do
  @moduledoc """
  The guides are not just documentation — `integration-guide.md`,
  `reagent-guide.md` and `tincture-guide.md` are compiled into
  `Compendium.Guides` as `@external_resource` and served to the Aqua agent
  as its reference material.

  Validate guide samples against the server protocol so copied requests are accepted.

  Rejects unsupported methods and headers in protocol samples.
  """
  use ExUnit.Case, async: true

  alias Prima.MCP.Protocol

  @project_root Path.expand("../../../..", __DIR__)
  @guides ~w(integration-guide.md reagent-guide.md tincture-guide.md)

  # Methods this protocol revision does not define: a sample calling one
  # is answered with a protocol error.
  @undefined_methods ~w(
    initialize
    notifications/initialized
    resources/subscribe
    resources/unsubscribe
    logging/setLevel
    tasks/result
    tasks/list
  )

  # Headers this protocol revision does not define. Last-Event-ID is
  # defined (/api/executions/:id/events) and may appear in guides.
  @undefined_headers ~w(Mcp-Session-Id)

  # Version strings only ever appear in a `…protocol…version…` context in the
  # guides (headers, `_meta` keys, client constants). Anchoring on that context
  # catches any revision the server does not support, without a hand-kept
  # list, while ignoring unrelated dates (timestamps, provider api_version
  # fields).
  @version_site_re ~r/protocol[-_\/]?version[^\d]{0,10}(\d{4}-\d{2}-\d{2})/i

  defp guide(name), do: File.read!(Path.join(@project_root, name))

  # Check fenced code samples; split on fences and retain odd-indexed chunks.
  defp samples(name) do
    name
    |> guide()
    |> String.split("```")
    |> Enum.drop_every(2)
    |> Enum.join("\n")
  end

  for name <- @guides do
    test "#{name} shows only supported protocol versions" do
      text = guide(unquote(name))

      versions =
        @version_site_re
        |> Regex.scan(text, capture: :all_but_first)
        |> List.flatten()
        |> Enum.uniq()

      for version <- versions do
        assert version in Protocol.supported(),
               """
               #{unquote(name)} shows protocol version #{version}, which the server does not support.

               This file is compiled into Compendium.Guides, so the agent
               reads it as authoritative. Use #{Protocol.version()}.
               """
      end
    end

    test "#{name} shows only methods the protocol defines in a sample" do
      text = samples(unquote(name))

      for method <- @undefined_methods do
        refute String.contains?(text, "\"#{method}\""),
               """
               #{unquote(name)} shows a `#{method}` call, which this protocol revision does not define.

               A sample that cannot succeed is worse than no sample: the agent
               will follow it and receive a protocol error it has no way to
               interpret.
               """
      end
    end

    test "#{name} shows only headers the protocol defines in a sample" do
      text = samples(unquote(name))

      for header <- @undefined_headers do
        refute String.contains?(text, header),
               "#{unquote(name)} documents the `#{header}` header, which this protocol revision does not define."
      end
    end
  end

  test "the integration guide documents every header the server requires" do
    text = guide("integration-guide.md")

    for header <- Protocol.request_headers() do
      # Documented in the guide's own casing, so compare case-insensitively.
      assert String.contains?(String.downcase(text), header),
             """
             integration-guide.md never mentions the `#{header}` header, which
             Emissary.Web.Plugs.MCPRequestMetadata requires on every request. A reader
             following this guide would build a client that is refused.
             """
    end
  end

  test "the integration guide shows the required _meta keys" do
    text = guide("integration-guide.md")

    for key <- [Protocol.meta_protocol_version_key(), Protocol.meta_client_capabilities_key()] do
      assert String.contains?(text, key),
             "integration-guide.md does not show the required `#{key}` field."
    end
  end

  # The invoke refusal-kind table is the same class of authority: the
  # agent writes reagents that branch on these, so a kind the guide names
  # and no code produces, or one it omits, leaves generated error handling
  # matching nothing.
  # A reagent's invoke refusals are named in two places: the runner's
  # invoke import, each kind one of its words (`words::<NAME>_KIND`,
  # spelled once in `words.rs`), and CYFR's answer to a child or catalog
  # tool call it refuses (`Opus.Host.Children`), which the runner hands
  # on. The guide's table is the vectors' kinds, and exactly what the two
  # produce: no kind documented that nothing produces.
  # What admission does with a run's `connection` (`Opus.Admission.connection/2`)
  # and what a credential line does with a name whose entry is gone
  # (`Sanctum.Questions`): a revoked entry's name passes and its line asks,
  # each time, and an always covers only a run that uses the entry chosen.
  test "reagent-guide says what a named entry that is gone does, at admission and at its line" do
    guide = guide("reagent-guide.md")

    paragraph = fn start ->
      Enum.find(String.split(guide, "\n"), &String.starts_with?(&1, start))
    end

    card = paragraph.("**The card.**")
    assert card =~ "on a credential line a call that uses the entry chosen there"

    which = paragraph.("**Which entry a credential line uses.**")

    assert which =~
             "a name that is none of the person's own entries is refused before anything runs"

    unless_denied = "unless the person's standing \"don't allow\" for that caller refuses it"

    assert which =~
             "a revoked entry is still one of them, so its name passes and its line asks, " <>
               unless_denied

    assert which =~
             "A named entry that is gone by the line (revoked, deleted after the run began, " <>
               "or waiting to be authorized again) raises the card as for a first use, " <>
               unless_denied <>
               ": no entry allowed before answers in its place, and an unwatched run stops there. " <>
               "A revoked entry's name, or the name of one waiting to be authorized again, " <>
               "passes the start of each run, and its line asks each time; a deleted entry's " <>
               "name asks only in a run already started, and the next start refuses it, " <>
               "`connection_not_granted`, with no card."

    refute which =~ "again at each run until"

    row = paragraph.("| `connection_not_granted` |")
    assert row =~ "none of the person's own vault entries; no other entry is used in its place"
    assert row =~ "A revoked entry's name passes, and its credential line asks, " <> unless_denied
    refute guide =~ "own live vault entries"
  end

  test "reagent-guide's invoke refusal table matches the invoke refusal vocabulary" do
    handler = File.read!(Path.join(@project_root, "apps/cyfr/lib/opus/host/children.ex"))
    runner_src = Path.join(@project_root, "apps/locus/runner/src")
    words = File.read!(Path.join(runner_src, "words.rs"))

    spelled =
      ~r/^pub const ([A-Z_]+_KIND): &str = "(\w+)";$/m
      |> Regex.scan(words)
      |> Map.new(fn [_, name, kind] -> {name, kind} end)

    runner =
      ~r/words::([A-Z_]+_KIND)/
      |> Regex.scan(File.read!(Path.join(runner_src, "imports/invoke.rs")))
      |> Enum.map(fn [_, name] -> Map.fetch!(spelled, name) end)

    produced =
      [
        ~r/(?:encode_error(?:_with_remediation)?|guest_error)\(:(\w+)/,
        ~r/"type" => "(\w+)"/,
        ~r/\{:guest_error, "(\w+)"/,
        ~r/\{:error, :(\w+),\s+"/
      ]
      |> Enum.flat_map(&Regex.scan(&1, handler))
      |> Enum.map(fn [_, t] -> t end)
      |> Enum.uniq()
      |> Enum.sort()

    guide = guide("reagent-guide.md")

    [_, table] = String.split(guide, "#### Invoke Refusal Kinds", parts: 2)
    [table, _] = String.split(table, "\n\n| Case |", parts: 2)
    # The rows under the header's rule: the header names the field.
    [_header, rows] = String.split(table, ~r/^\|-+\|-+\|$/m, parts: 2)

    documented =
      Regex.scan(~r/^\| `(\w+)` \|/m, rows)
      |> Enum.map(fn [_, t] -> t end)
      |> Enum.sort()

    vectors =
      Path.join(@project_root, "tests/fixtures/guest_error.json")
      |> File.read!()
      |> Jason.decode!()

    assert documented == Enum.sort(vectors["invoke_types"]),
           "reagent-guide.md's invoke refusal table drifted from guest_error.json's invoke_types"

    refute produced == [], "no invoke refusal found in CYFR's answer: the scan has drifted"

    refute runner == [],
           "no invoke refusal found in the runner's invoke import: the scan has drifted"

    assert documented == Enum.sort(Enum.uniq(produced ++ runner)),
           "reagent-guide.md's invoke refusal table drifted from what CYFR and the runner " <>
             "produce: documented #{inspect(documented)}, produced " <>
             inspect(Enum.sort(Enum.uniq(produced ++ runner)))
  end
end
