# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Directory.ClientWireTest do
  @moduledoc """
  The directory client against `tests/fixtures/directory_wire.json`, the
  account service's HTTP conformance that cyfr.run and the stand-in answer
  to: each scenario's steps as this client meets them, as the Go client's
  own test meets them (`apps/codex/internal/account/wire_test.go`).

  Every entry names `https://dir.test`, and its signature covers that. An
  append or a read takes the directory URL its caller holds, so those go
  to a scripted listener at `https://dir.test:<port>`, which answers each
  request with the step's `expect`; the client then answers what the
  vector names. A register's destination is derived from the signed bytes
  (`https://dir.test` on port 443, which no test can listen on), so no
  register reaches the wire here: a register the client refuses is
  refused before any lookup, and every other is sent toward the host its
  genesis names, which the address policy then refuses, nothing sent.
  The reads the client never asks (a position past its own walk) are
  server conformance alone, and so are the operator's tombstone steps.

  Every request the listener receives is held to its step's method and
  target, each page of a read included, and an appended entry to the
  vector's own canonical bytes. Every canonical entry of the vector
  decodes and reads back as those bytes.
  """

  # The private-egress configuration, the resolver's observer and this
  # member's rate counters are process-wide.
  use ExUnit.Case, async: false

  alias Sanctum.Directory.Client
  alias Sanctum.Test.DirectoryServer
  alias Sanctum.Test.DirectoryServer.{Resolver, Server}

  @vectors "../../../../../tests/fixtures/directory_wire.json"
           |> Path.expand(__DIR__)
           |> File.read!()
           |> Jason.decode!()

  # Every name answered at loopback, and each asked name told to the test,
  # for the registers that must go nowhere: none is a private egress target.
  defmodule AnyName do
    @moduledoc false
    def getaddr(name, :inet) do
      send(:persistent_term.get({Resolver, :observer}), {:resolved, to_string(name)})
      {:ok, {127, 0, 0, 1}}
    end

    def getaddr(_name, :inet6), do: {:error, :nxdomain}
  end

  setup_all do
    %{tls: DirectoryServer.tls(["dir.test"])}
  end

  setup %{tls: tls} = tags do
    Arca.Test.Sandbox.setup!(tags)
    Prima.Test.RateLimiter.reset!()
    on_exit(&Prima.Test.RateLimiter.reset!/0)

    {:ok, script} = Agent.start_link(fn -> [] end)

    handler = fn _request ->
      Agent.get_and_update(script, fn
        [answer | rest] -> {answer, rest}
        [] -> {{500, [], ~s({"error":"unscripted"})}, []}
      end)
    end

    server = Server.start(tls[:server_config], handler, self())
    on_exit(fn -> Server.stop(server) end)
    %{script: script, url: "https://dir.test:#{server.port}"}
  end

  defp opts(%{tls: tls}, resolver \\ Resolver),
    do: [resolver: resolver, cacerts: tls[:client_config][:cacerts]]

  # The listener's next answers, one per request, as the steps expect them.
  defp script(%{script: script}, steps),
    do: Agent.update(script, fn _ -> Enum.map(steps, &answer/1) end)

  defp answer(%{"expect" => %{"status" => status} = expect}) do
    headers =
      for {name, value} <- Map.get(expect, "headers", %{}), is_binary(value), do: {name, value}

    body = if Map.has_key?(expect, "body"), do: Jason.encode!(expect["body"]), else: ""
    {status, [{"content-type", "application/json"} | headers], body}
  end

  defp requests do
    receive do
      {:request, request} -> [request | requests()]
    after
      0 -> []
    end
  end

  defp resolved do
    receive do
      {:resolved, name} -> [name | resolved()]
    after
      0 -> []
    end
  end

  # What the listener received, as `{method, target}`, oldest first.
  defp received, do: Enum.map(requests(), &{&1.method, &1.target})

  # The target a step's request names: its path, and for a read of a log
  # the position it asks after (`-1`, the default, when it names none).
  defp target(%{"request" => %{"method" => "GET", "path" => path} = request}) do
    if String.contains?(path, "/from/"),
      do: path,
      else: path <> "?after=" <> Map.get(Map.get(request, "query", %{}), "after", "-1")
  end

  defp target(%{"request" => %{"path" => path}}), do: path

  # The vector's canonical bytes for an entry its step carries as an object.
  defp canonical(entry) do
    Enum.find_value(@vectors["entries"], fn {_name, bytes} ->
      if Jason.decode!(bytes) == entry, do: bytes
    end) || flunk("no canonical entry of the vector is #{inspect(entry)}")
  end

  # The identifier a request's path names: `/directory/v1/<identifier>…`.
  defp identifier(%{"request" => %{"path" => path}}),
    do: path |> String.split("/", trim: true) |> Enum.at(2)

  defp kind(%{"request" => %{"method" => "POST", "path" => "/directory/v1/register"}}),
    do: :register

  defp kind(%{"request" => %{"method" => "POST"}}), do: :append

  defp kind(%{"request" => %{"method" => "GET", "path" => path} = request}) do
    cond do
      String.contains?(path, "/from/") -> :from
      Map.get(request, "query", %{}) in [%{}, %{"after" => "-1"}] -> :log
      true -> :unasked
    end
  end

  defp kind(%{"tombstone" => _identifier}), do: :tombstone

  # The refusal the client reads a step's answer as.
  defp refusal(%{"status" => 409, "body" => %{"error" => "stale_head", "head" => head}}),
    do: {:stale_head, head}

  defp refusal(%{"status" => 409, "body" => %{"error" => "duplicate_key"}}), do: :duplicate_key

  defp refusal(%{"status" => 422, "body" => %{"error" => word} = body})
       when word in ["unverified", "invalid"],
       do: {:refused, String.to_existing_atom(word), body["reason"]}

  defp refusal(%{"status" => 422, "body" => %{"error" => "wrong_directory"}}),
    do: {:refused, :wrong_directory, nil}

  defp refusal(%{"status" => 410}), do: :gone
  defp refusal(%{"status" => 404}), do: :not_found
  defp refusal(%{"status" => 413}), do: :body_too_large

  defp refusal(%{"status" => 503, "body" => %{"error" => "capacity"}, "headers" => headers}),
    do: {:capacity, String.to_integer(headers["retry-after"])}

  # Whether the client refuses this write before any request: an entry the
  # vector answers `invalid` is one no signed entry of its kind spells, and
  # the body past the bound is no entry at all.
  defp refused_before?(%{"expect" => %{"status" => 422, "body" => %{"error" => "invalid"}}}),
    do: true

  defp refused_before?(%{"expect" => %{"status" => 413}}), do: true

  defp refused_before?(_step), do: false

  # Walks every scenario, each step as the client meets it; the counts of
  # each kind met, so the walk is seen to reach every kind it claims to.
  defp walk(ctx) do
    for %{"name" => name, "steps" => steps} <- @vectors["scenarios"], reduce: %{} do
      met -> walk(ctx, name, steps, met)
    end
  end

  defp walk(_ctx, _name, [], met), do: met

  defp walk(ctx, name, [step | rest], met) do
    kind = kind(step)
    # Nothing an earlier step left is read as this one's.
    _left = {requests(), resolved()}
    {rest, kind} = meet(ctx, name, kind, step, rest)
    walk(ctx, name, rest, Map.update(met, kind, 1, &(&1 + 1)))
  end

  defp meet(_ctx, _name, :tombstone, _step, rest), do: {rest, :tombstone}
  defp meet(_ctx, _name, :unasked, _step, rest), do: {rest, :unasked}

  defp meet(ctx, name, :register, step, rest) do
    DirectoryServer.listen!([])
    answer = Client.register(step["request"]["body"], opts(ctx, AnyName))
    asked = resolved()

    assert requests() == [], "#{name}: a register reached the listener"

    if refused_before?(step) do
      assert answer == {:error, :invalid_entry}, name
      assert asked == [], "#{name}: a refused genesis looked a name up"
      {rest, :register_refused}
    else
      host = step["request"]["body"]["directory"] |> URI.parse() |> Map.fetch!(:host)
      assert answer == {:error, :egress_refused}, "#{name}: #{inspect(answer)}"
      assert asked == [host], "#{name}: asked #{inspect(asked)}"
      {rest, :register_sent}
    end
  end

  defp meet(ctx, name, :append, step, rest) do
    DirectoryServer.listen!(["dir.test"])
    script(ctx, [step])
    entry = step["request"]["body"]
    answer = Client.append(identifier(step), ctx.url, entry, opts(ctx))
    sent = requests()

    if refused_before?(step) do
      assert answer == {:error, :invalid_entry}, name
      assert sent == [], "#{name}: a refused entry was sent"
      {rest, :append_refused}
    else
      assert [%{method: "POST", target: target, body: body}] = sent, name
      assert target == target(step), "#{name}: sent to #{target}"
      assert body == canonical(entry), "#{name}: the bytes sent are not the vector's entry"

      case step["expect"] do
        %{"status" => 200, "body" => %{"result" => result} = expected} ->
          assert {:ok, written} = answer, "#{name}: #{inspect(answer)}"
          assert Atom.to_string(written.result) == result, name
          assert written.seq == expected["seq"] and written.entry_hash == expected["entry_hash"]
          assert Map.get(written, :head) == if(result == "exists", do: expected["head"])

        refused ->
          assert answer == {:error, refusal(refused)}, "#{name}: #{inspect(answer)}"
      end

      {rest, :append_sent}
    end
  end

  # A whole-log read: its first page and every page its `next` names, each
  # the following step of the scenario.
  defp meet(ctx, name, :log, step, rest) do
    DirectoryServer.listen!(["dir.test"])
    {pages, rest} = pages([step], rest)
    script(ctx, pages)
    answer = Client.log(identifier(step), ctx.url, opts(ctx))
    assert received() == Enum.map(pages, &{"GET", target(&1)}), name

    case List.last(pages)["expect"] do
      %{"status" => 200, "body" => last} ->
        entries = Enum.flat_map(pages, & &1["expect"]["body"]["entries"])

        assert answer == {:ok, %{entries: entries, head: last["head"], length: last["length"]}},
               name

      refused ->
        assert answer == {:error, refusal(refused)}, "#{name}: #{inspect(answer)}"
    end

    {rest, :log}
  end

  defp meet(ctx, name, :from, step, rest) do
    DirectoryServer.listen!(["dir.test"])
    hash = step["request"]["path"] |> String.split("/") |> List.last()
    script(ctx, [step])

    case step["expect"] do
      %{"status" => 200, "body" => page} ->
        answer =
          Client.entries_after(identifier(step), ctx.url, hash, page["from"] - 1, opts(ctx))

        assert answer ==
                 {:ok, %{entries: page["entries"], head: page["head"], length: page["length"]}},
               name

        assert received() == [{"GET", target(step)}], name
        {rest, :from}

      refused ->
        answer = Client.entries_after(identifier(step), ctx.url, hash, 0, opts(ctx))

        if Prima.Identity.Encoding.digest?(hash) do
          assert answer == {:error, refusal(refused)}, "#{name}: #{inspect(answer)}"
          assert received() == [{"GET", target(step)}], name
          {rest, :from}
        else
          assert answer == {:error, :invalid_locator}, name
          assert requests() == []
          {rest, :from_refused}
        end
    end
  end

  # The pages a whole-log read meets: each page that names a `next` is
  # followed by the read after it, which the scenario's next step is.
  defp pages(pages, rest) do
    case List.last(pages)["expect"] do
      %{"status" => 200, "body" => %{"next" => next}} when is_integer(next) ->
        [following | later] = rest
        assert following["request"]["query"] == %{"after" => Integer.to_string(next)}
        pages(pages ++ [following], later)

      _last ->
        {pages, rest}
    end
  end

  test "every canonical entry of the vector reads back as its own bytes" do
    assert map_size(@vectors["entries"]) > 0

    for {name, bytes} <- @vectors["entries"] do
      {:ok, entry} = bytes |> Jason.decode!() |> Prima.Identity.Entry.decode()
      assert Prima.Identity.canonical(entry) == bytes, name
    end
  end

  test "every scenario's steps answer as the vector names them, as this client meets them",
       ctx do
    met = walk(ctx)

    # The walk reaches every kind of step the vector holds.
    for kind <- [
          :register_sent,
          :register_refused,
          :append_sent,
          :append_refused,
          :log,
          :from,
          :from_refused,
          :unasked,
          :tombstone
        ] do
      assert Map.get(met, kind, 0) > 0, "no #{kind} step was met"
    end

    # The capacity a full log answers carries its wait.
    assert Enum.any?(@vectors["scenarios"], fn %{"steps" => steps} ->
             Enum.any?(steps, &match?(%{"expect" => %{"status" => 503}}, &1))
           end)
  end
end
