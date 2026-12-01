# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Locus.Backends.AuthTest do
  @moduledoc """
  The backends service, under its own key, refuses the builds wire's
  signatures, from the shared vectors: every header the backends vectors
  reject (among them the builds key and the builds label, either way
  round) is refused `unauthorized` at its instant, and a build request is
  no header of the backends service's on either route.
  """

  # Empties the node's backends nonce table and serves the backends service.
  use ExUnit.Case, async: false

  alias Locus.Backends.{Owners, Service}
  alias Prima.LocusBackends, as: LB

  @fixtures Path.expand("../../../../../tests/fixtures", __DIR__)
  @backends @fixtures |> Path.join("locus_backends.json") |> File.read!() |> Jason.decode!()
  @builds @fixtures |> Path.join("locus_builds.json") |> File.read!() |> Jason.decode!()

  setup do
    backends_key = Base.decode16!(@backends["key_hex"], case: :lower)
    :ets.delete_all_objects(Service.Nonces)

    {:ok, now} = Agent.start_link(fn -> 0 end)
    clock = fn -> Agent.get(now, & &1) end
    supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})

    owners =
      start_supervised!(
        {Owners,
         boot: @backends["sync"]["fields"]["boot"],
         launcher: Locus.DirectLauncher,
         launcher_server: [],
         supervisor: supervisor}
      )

    backends =
      start_supervised!(
        Locus.Backends.listener(
          plug: {Service, owners: owners, key: backends_key, now: clock},
          ip: {127, 0, 0, 1},
          port: 0,
          startup_log: false
        ),
        id: :backends
      )

    {:ok, {_ip, backends_port}} = ThousandIsland.listener_info(backends)
    {:ok, now: now, backends: backends_port}
  end

  defp at(%{now: now}, ts), do: Agent.update(now, fn _ -> ts end)

  # The status and body of a backends answer.
  defp post(port, path, body, headers) do
    {:ok, socket} =
      :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false, packet: :raw], 5_000)

    head = [
      "POST #{path} HTTP/1.1\r\nhost: 127.0.0.1\r\ncontent-length: #{byte_size(body)}\r\n",
      Enum.map(headers, fn {name, value} -> [name, ": ", value, "\r\n"] end),
      "\r\n"
    ]

    :ok = :gen_tcp.send(socket, [head, body])
    answer = read(socket, "")
    :gen_tcp.close(socket)
    answer
  end

  defp read(socket, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        [status_line | lines] = String.split(head, "\r\n")
        [_version, code | _reason] = String.split(status_line, " ")

        length =
          Enum.find_value(lines, "0", fn line ->
            case String.split(line, ":", parts: 2) do
              [name, value] -> String.downcase(name) == "content-length" && String.trim(value)
              _ -> false
            end
          end)

        {String.to_integer(code), body(socket, rest, String.to_integer(length))}

      [_partial] ->
        {:ok, more} = :gen_tcp.recv(socket, 0, 10_000)
        read(socket, buffer <> more)
    end
  end

  defp body(_socket, buffer, length) when byte_size(buffer) >= length,
    do: binary_part(buffer, 0, length)

  defp body(socket, buffer, length) do
    {:ok, more} = :gen_tcp.recv(socket, 0, 10_000)
    body(socket, buffer <> more, length)
  end

  # Either route refuses an unauthenticated message alike.
  defp assert_backends_unauthorized({status, body}, _kind, name) do
    assert status == 401, name
    assert body == LB.encode_refusal(:unauthorized), name
  end

  test "the backends service refuses every header its vectors reject, the builds ones among them",
       ctx do
    names = Enum.map(@backends["auth_rejected"], & &1["name"])

    for name <- ~w(builds_label builds_key builds_key_backends_label builds_header
                   invoke_builds_owner_key),
        do: assert(name in names, name)

    for %{"name" => name, "kind" => kind, "header" => header, "body" => body} = vector <-
          @backends["auth_rejected"] do
      at(ctx, vector["now"])
      route = if kind == "control", do: "control", else: "session"

      ctx.backends
      |> post(@backends["routes"][route], body, [{@backends["auth_header"], header}])
      |> assert_backends_unauthorized(kind, name)
    end
  end

  test "a build request is no header of the backends service's, on either route", ctx do
    request = @builds["request"]
    at(ctx, request["ts"])

    for {route, kind} <- [{"control", "control"}, {"session", "invoke"}] do
      ctx.backends
      |> post(@backends["routes"][route], request["body"], [{"x-cyfr-auth", request["header"]}])
      |> assert_backends_unauthorized(kind, route)
    end
  end
end
