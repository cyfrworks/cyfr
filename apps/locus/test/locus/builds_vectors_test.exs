# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Locus.BuildsVectorsTest do
  @moduledoc """
  The shared vectors of the build wire (`tests/fixtures/locus_builds.json`)
  on the builder's side: the listener's. The service is configured from
  the vectors' key as the `locus` release is, served on a loopback port,
  and met at the vectors' own instant (the service's `:now`), so the bytes
  it verifies and the bytes it answers are the file's. The vectors'
  request is admitted past its header and read; every rejected header is
  refused `unauthorized` with its reason; every invalid body is refused
  with the class its error names, at the vectors' status; the health body
  is answered with a line of the vectors' shape; a refusal the service
  makes is, byte for byte, the vectors' line for it; and the largest lines
  the service can write — a progress line of its log spent through
  `Locus.Diagnostics`, an output line of a whole relay frame under the
  longest path, a result naming the most files under the longest paths —
  are within the vectors' bounds for each, and within what a build is
  granted to hold (`Locus.Builder.held_bytes/0`), while one byte of output
  more is no result at all.
  """

  # Installs the vectors' key as the service's and replaces PATH.
  use ExUnit.Case, async: false

  alias Prima.BuilderProtocol
  alias Locus.Test.Wire

  @vectors Path.expand("../../../../tests/fixtures/locus_builds.json", __DIR__)
           |> File.read!()
           |> Jason.decode!()

  @now @vectors["request"]["ts"]

  setup do
    # The key arrives as the release's environment spells it.
    environment = %{"LOCUS_BUILDS_KEY" => @vectors["key_hex"]}
    {:ok, settings} = Locus.Config.from_env(&Map.get(environment, &1))

    assert Base.encode16(settings[:request_key], case: :lower) == @vectors["request_key_hex"]

    Application.put_env(:locus, :request_key, settings[:request_key])
    on_exit(fn -> Application.delete_env(:locus, :request_key) end)

    # The vectors present one nonce throughout; each test starts with none seen.
    forget_nonces()

    {:ok, clock} = Agent.start_link(fn -> @now end)

    server =
      start_supervised!(
        {Bandit,
         plug: {Locus.BuilderService, now: fn -> Agent.get(clock, & &1) end},
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         http_2_options: [enabled: false]}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    # No toolchain on PATH: a request that reads is answered `unavailable`
    # on every machine, with nothing run.
    path = System.get_env("PATH")
    System.put_env("PATH", "/nonexistent")
    on_exit(fn -> System.put_env("PATH", path) end)

    {:ok, port: port, clock: clock}
  end

  defp post(port, route, body, header \\ nil) do
    headers = if header, do: [{@vectors["auth_header"], header}], else: []
    Wire.post(port, @vectors["routes"][route], body, headers)
  end

  defp key, do: Base.decode16!(@vectors["key_hex"], case: :lower)

  defp forget_nonces, do: :ets.delete_all_objects(Locus.BuilderService.Nonces)

  # The vectors' request with its header, signed afresh over another body.
  defp signed(body) do
    {:ok, header} =
      BuilderProtocol.request_header(
        BuilderProtocol.request_key(key()),
        %{ts: @now, nonce: Wire.nonce()},
        body
      )

    header
  end

  test "the routes and the header are the vectors'" do
    assert BuilderProtocol.routes() ==
             %{build: @vectors["routes"]["build"], health: @vectors["routes"]["health"]}

    assert BuilderProtocol.auth_header() == @vectors["auth_header"]
  end

  test "the vectors' request verifies and reads, and the answer is the vectors' own line", %{
    port: port
  } do
    request = @vectors["request"]
    refusal = Enum.find(@vectors["lines"]["refusals"], &(&1["class"] == "unavailable"))

    assert {status, body} = raw(port, request["body"], request["header"])
    assert status == @vectors["statuses"]["unavailable"]
    assert body == refusal["body"] <> "\n"

    # Presented again it is a replay, in the vectors' line for that.
    replayed = Enum.find(@vectors["lines"]["refusals"], &(&1["reason"] == "replayed"))
    assert {status, body} = raw(port, request["body"], request["header"])
    assert status == @vectors["statuses"]["unauthorized"]
    assert body == replayed["body"] <> "\n"
  end

  test "every rejected header is refused unauthorized with its reason, at its instant", %{
    port: port,
    clock: clock
  } do
    assert @vectors["auth_rejected"] != []

    for vector <- @vectors["auth_rejected"] do
      Agent.update(clock, fn _ -> vector["now"] end)
      forget_nonces()

      assert {status, [{:refusal, {:unauthorized, reason}}]} =
               post(port, "build", vector["body"], vector["header"]),
             vector["name"]

      assert status == @vectors["statuses"]["unauthorized"], vector["name"]
      assert Atom.to_string(reason) == vector["refusal"], vector["name"]
    end
  end

  test "every invalid body is answered with the vectors' refusal, its line byte for byte", %{
    port: port
  } do
    assert @vectors["invalid_requests"] != []

    for vector <- @vectors["invalid_requests"] do
      forget_nonces()
      {status, bytes} = refuse_invalid(port, vector)
      name = vector["name"]
      assert status == vector["status"], name

      case vector do
        %{"answer" => answer} ->
          assert bytes == answer <> "\n", name
          line = Jason.decode!(bytes)
          # Strictly: 3.0 is not 3, so a reason's number is the answer's.
          assert {line["class"], line["reason"]} === {vector["class"], vector["reason"]}, name

        %{"unknown" => unknown} ->
          assert {:ok, {:refusal, {:malformed, sentence}}} =
                   bytes |> String.trim_trailing() |> BuilderProtocol.read_line()

          assert [field] =
                   Enum.filter(unknown, &(sentence == "#{&1} is not a field of this message"))

          assert field in unknown, name
      end
    end
  end

  test "every invalid health body is answered with the vectors' refusal, byte for byte", %{
    port: port
  } do
    for vector <- @vectors["invalid_health_requests"] do
      {status, bytes} = raw(port, vector["body"], nil, "health")
      assert {status, bytes} == {vector["status"], vector["answer"] <> "\n"}, vector["name"]
      line = Jason.decode!(bytes)

      assert {line["class"], line["reason"]} === {vector["class"], vector["reason"]},
             vector["name"]
    end
  end

  test "what a build is granted is the vectors' count, part by part" do
    counted = @vectors["counted"]
    frame = Prima.KeeperProtocol.max_frame_bytes()
    envelope = counted["envelope_bytes"]

    parts = %{
      "frame_bytes" => frame,
      "read_bytes" => 2 * (IO.iodata_length(Prima.KeeperProtocol.end_frame(:stdout)) + frame),
      "log_line_bytes" => BuilderProtocol.max_line_bytes(),
      "progress_bytes" => 2 * (6 * BuilderProtocol.max_line_bytes() + envelope),
      "output_line_bytes" =>
        4 * div(frame + 2, 3) + 2 * BuilderProtocol.max_output_path_bytes() + envelope,
      "sent_bytes" =>
        BuilderProtocol.max_output_files() * (BuilderProtocol.max_output_path_bytes() + envelope),
      "result_line_bytes" => BuilderProtocol.max_result_line_bytes()
    }

    assert Map.drop(counted, ~w(held_bytes envelope_bytes)) == parts
    held = parts |> Map.drop(["frame_bytes"]) |> Map.values() |> Enum.sum()
    assert counted["held_bytes"] == held
    assert Locus.Builder.held_bytes() == held
  end

  test "the health body is answered, without a key, with a line of the vectors' shape", %{
    port: port
  } do
    assert {200, [{:health, health}]} = post(port, "health", @vectors["health_request"]["body"])

    assert [_ | _] = also = @vectors["health_request"]["also_read"]

    for body <- also do
      assert {200, [{:health, ^health}]} = post(port, "health", body)
    end

    vector = @vectors["lines"]["health"]
    assert Map.keys(health) == [:toolchains]

    assert Map.keys(health.toolchains) |> Enum.map(&Atom.to_string/1) |> Enum.sort() ==
             Map.keys(vector["toolchains"]) |> Enum.sort()

    for {language, toolchain} <- vector["toolchains"] do
      ours = health.toolchains[String.to_existing_atom(language)]
      assert ours.command == toolchain["command"]
      assert ours.description == toolchain["description"]
    end
  end

  describe "the largest lines" do
    test "the service's largest lines are within the vectors' bounds and what a build is granted" do
      bounds = @vectors["bounds"]
      progress = spent_log()

      # The log is the vectors' to the last line that fits: what is left of
      # it holds no line of the builder's own.
      assert charged(progress) <= bounds["max_log_bytes"]
      assert bounds["max_log_bytes"] - charged(progress) < byte_size(List.last(progress)) + 1
      largest_progress = progress |> Enum.map(&(byte_size(&1) + 1)) |> Enum.max()
      assert largest_progress <= bounds["max_line_size"]

      # An output line of a whole relay frame under the longest path.
      frame = :binary.copy(<<0xFF>>, Prima.KeeperProtocol.max_frame_bytes())
      [path | _] = Map.keys(largest_outputs(bounds["max_output_files"]))
      {:ok, output} = BuilderProtocol.encode_output(path, 1, frame)
      assert byte_size(output) + 1 <= bounds["max_output_line_bytes"]

      # A result naming the most files, each under the longest path, at the
      # largest sizes.
      named =
        for {path, bytes} <- largest_outputs(bounds["max_output_files"]) do
          %{
            path: path,
            size: div(bounds["max_output_bytes"], bounds["max_output_files"]),
            digest: Prima.Digest.sha256(bytes)
          }
        end

      {:ok, result} =
        BuilderProtocol.encode_result(%{
          language: :javascript,
          target_type: :tincture,
          outputs: named
        })

      assert byte_size(result) + 1 <= bounds["max_result_line_bytes"]

      assert byte_size(result) + 1 >
               bounds["max_result_line_bytes"] - bounds["max_output_files"] * 32

      # What a build is granted to hold covers a read, a progress line, an
      # output line and its result together, with room to spare.
      assert 2 * (byte_size(frame) + 5) + 2 * largest_progress + byte_size(output) +
               byte_size(result) < Locus.Builder.held_bytes()
    end

    test "one byte of output past the bound is no result the service can write" do
      bounds = @vectors["bounds"]
      max = bounds["max_output_bytes"]
      half = div(max, 2) + 1

      assert {:error, {:too_large, :outputs, over, ^max}} =
               BuilderProtocol.encode_result(%{
                 language: :javascript,
                 target_type: :tincture,
                 outputs: [
                   %{path: "a.bin", size: half, digest: Prima.Digest.sha256("")},
                   %{path: "b.bin", size: max + 1 - half, digest: Prima.Digest.sha256("")}
                 ]
               })

      assert over == max + 1
    end
  end

  # The build's log spent as the service spends it: the build's own lines,
  # quoted so every byte of them escapes, until the log is cut, then the
  # builder's until nothing more fits.
  defp spent_log do
    budget = Locus.Diagnostics.budget()
    loud = String.duplicate(~s("), 60_000)

    build =
      Stream.repeatedly(fn -> Locus.Diagnostics.admit(budget, :output, loud) end)
      |> Enum.take_while(&(&1 != []))
      |> Enum.concat()

    builder =
      Stream.repeatedly(fn ->
        Locus.Diagnostics.admit(budget, :validating, "the builder's own")
      end)
      |> Enum.take_while(&(&1 != []))
      |> Enum.concat()

    build ++ builder
  end

  defp charged(lines), do: Enum.reduce(lines, 0, &(byte_size(&1) + 1 + &2))

  # `total` bytes over the vectors' most files, each named at the longest
  # path the wire takes, of quotes, which escape to two bytes each.
  defp largest_outputs(total) do
    files = @vectors["bounds"]["max_output_files"]
    path_bytes = @vectors["bounds"]["max_output_path_bytes"]
    quotes = String.duplicate(~s("), 240)

    for index <- 0..(files - 1), into: %{} do
      stem = Enum.join([quotes, quotes, quotes, quotes, Integer.to_string(index)], "/")
      path = stem <> String.duplicate(~s("), path_bytes - byte_size(stem))
      size = div(total, files) + if(index < rem(total, files), do: 1, else: 0)
      {path, :binary.copy(<<rem(index, 256)>>, size)}
    end
  end

  # A declared size is refused from the header; every other body is sent.
  # Each answers its status and its body's bytes.
  defp refuse_invalid(port, %{"declared_bytes" => bytes}) do
    conn =
      Wire.open_raw(port, [
        "POST #{@vectors["routes"]["build"]} HTTP/1.1\r\nhost: locus\r\n",
        "content-length: #{bytes}\r\n#{@vectors["auth_header"]}: #{signed("")}\r\n\r\n"
      ])

    {status, conn} = Wire.status(conn)
    {:length, length} = conn.framing
    {status, read_exactly(conn, length)}
  end

  # A body past the bound is refused from its declared size, unread, on a
  # connection that closes: it is presented by its head alone, as the
  # service reads it. Sent whole, the service could answer and close while
  # the body still arrives, and the reset of the bytes it never reads would
  # take the answer with it (Prima's encoder sends no such request).
  defp refuse_invalid(port, vector) do
    body = if s = vector["synthesize"], do: Prima.Test.Synthesize.text(s), else: vector["body"]

    if byte_size(body) > BuilderProtocol.max_request_bytes(),
      do: refuse_invalid(port, %{"declared_bytes" => byte_size(body)}),
      else: raw(port, body, signed(body))
  end

  # The answer's status and its body's bytes, unread.
  defp raw(port, body, header, route \\ "build") do
    headers = if header, do: [{@vectors["auth_header"], header}], else: []
    conn = Wire.open(port, @vectors["routes"][route], body, headers)

    {status, conn} = Wire.status(conn)
    {:length, length} = conn.framing
    {status, read_exactly(conn, length)}
  end

  defp read_exactly(conn, length) when byte_size(conn.buffer) >= length do
    Wire.close(conn)
    binary_part(conn.buffer, 0, length)
  end

  defp read_exactly(conn, length) do
    {:ok, bytes} = :gen_tcp.recv(conn.socket, 0, 5_000)
    read_exactly(%{conn | buffer: conn.buffer <> bytes}, length)
  end
end
