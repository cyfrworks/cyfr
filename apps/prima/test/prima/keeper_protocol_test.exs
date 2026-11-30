# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.KeeperProtocolTest do
  @moduledoc """
  The keeper codec reproduces every category of the shared vectors
  (`tests/fixtures/keeper_protocol.json`, which the keeper's Go suite
  reads too), and the file carries no category this test
  does not read and none empty: every frame and control frame encodes to
  its bytes and parses back; the attach frame presents its token; every
  valid request encodes to the line its clients have always written, name
  order and all; every invalid request is refused, naming the member its
  `why` is about; a spawn names no bound of its own; every reserved prefix is
  refused in a spawn's env; every home request (a kept spawn, a pty spawn
  and the three home requests) encodes to its line; every reply, the home replies among them,
  decodes to its typed shape; and every line of `invalid_replies` is refused,
  as the keeper's Go reader of replies refuses it. Beyond the vectors: an
  oversized or unknown frame header, an attach frame of the wrong shape, a
  line past the bound, and a reply of another version, type, member or
  exit shape are refused.
  """

  use ExUnit.Case, async: true

  alias Prima.{KeeperProtocol, RunnerControl}

  # Read as this module compiles, so a checkout without the file fails
  # here, naming it, rather than running without the vectors.
  @vectors Path.expand("../../../../tests/fixtures/keeper_protocol.json", __DIR__)
           |> File.read!()
           |> Jason.decode!()

  @categories ~w(reserved_env_prefixes reserved_env signals bounds request_bounds rlimits kept_unbounded_rlimits frames control_frames relay_frames relay_streams valid_requests invalid_requests replies home_requests home_replies home_elsewhere packs_requests packs_replies invalid_replies pack_bounds pack_waits pack_archive pack_paths athanor_ids)

  @request_types %{
    "place" => :place,
    "drop" => :drop,
    "assign" => :assign,
    "spawn" => :spawn,
    "signal" => :signal,
    "resize" => :resize,
    "release" => :release,
    "pool" => :pool,
    "measure" => :measure,
    "home_make" => :home_make,
    "home_measure" => :home_measure,
    "home_reset" => :home_reset,
    "home_retire" => :home_retire,
    "home_list" => :home_list,
    "disk_remove" => :disk_remove,
    "packs_hold" => :packs_hold,
    "packs_put" => :packs_put,
    "report" => :report
  }

  # The member each invalid vector's refusal names.
  @refused_member %{
    "wrong version" => "v",
    "unknown type" => "type",
    "unknown field" => "extra",
    "field of another type" => "sig",
    "empty argv" => "argv",
    "reserved env name" => "env",
    "reserved env prefix" => "env",
    "the keeper's channel variable" => "env",
    "malformed env name" => "env",
    "NUL in argv" => "argv",
    "rlimit above its ceiling" => "rlimits.nofile",
    "core dumps asked for" => "rlimits.core",
    "no attach" => "attach",
    "relative attach path" => "attach.path",
    "short token" => "attach.token",
    "signal outside the allowed set" => "sig",
    "malformed spawn id" => "spawn_id",
    "release without grace" => "grace_ms",
    "grace above the maximum" => "grace_ms",
    "control that is not a boolean" => "control",
    "control on a request that is not a spawn" => "control",
    "runner spawn naming a reserved variable" => "env",
    "runner spawn without attach" => "attach",
    "memory bound inside rlimits" => "rlimits.memory_bytes",
    "a spawn carrying isolation, which no request has" => "isolation",
    "isolation on a request that is not a spawn" => "isolation",
    "kept spawn without a home" => "home",
    "kept spawn naming a home path" => "home_path",
    "home without a kept home" => "home",
    "home that is a path" => "home",
    "kept spawn naming a home uid" => "home_uid",
    "home of a leading hyphen" => "home",
    "home past 64 characters" => "home",
    "home bound of zero" => "home_max_bytes",
    "home mode other than scratch or kept" => "home_mode",
    "pty that is not an object" => "pty",
    "pty that is true" => "pty",
    "pty that is false" => "pty",
    "pty without cols" => "pty",
    "pty with an extra member" => "pty",
    "pty of zero rows" => "pty",
    "pty of cols above the maximum" => "pty",
    "pty of fractional rows" => "pty",
    "measure without a place" => "place",
    "measure without an id" => "id",
    "measure naming a spawn, not a place" => "spawn_id",
    "measure of a malformed place" => "place",
    "report without an after" => "after",
    "report without an id" => "id",
    "report after a text" => "after",
    "report after a negative rev" => "after",
    "report after a rev past 2^53 - 1" => "after",
    "report naming a place" => "place",
    "place without a kind" => "kind",
    "place of an unknown kind" => "kind",
    "place without an id" => "id",
    "place of a malformed athanor" => "athanor",
    "place of an empty subject" => "subject",
    "place of a null athanor" => "athanor",
    "place carrying a pool" => "pool",
    "drop without a place" => "place",
    "drop carrying an id" => "id",
    "assign without a kind" => "kind",
    "assign of an unknown kind" => "kind",
    "assign without a place" => "place",
    "assign without an id" => "id",
    "place of an athanor past 256 characters" => "athanor",
    "spawn without a place" => "place",
    "spawn of a malformed place" => "place",
    "resize without rows" => "rows",
    "resize carrying an id" => "id",
    "resize of zero rows" => "rows",
    "resize of cols above the maximum" => "cols",
    "resize of a malformed spawn id" => "spawn_id",
    "home mode that is empty" => "home_mode",
    "pty that is null" => "pty",
    "spawn member on a pool request" => "home_mode",
    "control false on a request that is not a spawn" => "control",
    "home_make with an unknown field" => "extra",
    "home_make naming a path" => "home",
    "home_make without its athanor" => "athanor",
    "home_make of a malformed athanor" => "athanor",
    "home_make of a null athanor" => "athanor",
    "home_reset naming an athanor" => "athanor",
    "home_reset naming a uid" => "uid",
    "home_list naming a home" => "home",
    "home_list after a path" => "after",
    "home_list after a rev" => "after",
    "home_measure without a home" => "home",
    "disk_remove without an athanor" => "athanor",
    "disk_remove naming a home" => "home",
    "disk_remove naming a path" => "path",
    "disk_remove naming an athanor of a space" => "athanor",
    "hosts that is empty" => "hosts",
    "hosts with a wildcard" => "hosts",
    "hosts with a scheme" => "hosts",
    "hosts with a port" => "hosts",
    "hosts with a capital letter" => "hosts",
    "hosts with a trailing dot" => "hosts",
    "hosts naming one twice" => "hosts",
    "hosts beyond the maximum" => "hosts",
    "hosts that is not a list" => "hosts",
    "hosts that is null" => "hosts",
    "hosts on a request that is not a spawn" => "hosts",
    "hosts naming an IPv4 address" => "hosts",
    "hosts naming an IPv4 address beside a hostname" => "hosts",
    "hosts naming an IPv6 address" => "hosts",
    "hosts naming a bracketed IPv6 address" => "hosts",
    "a packs_hold without a digest" => "digest",
    "a packs_hold whose digest is not sha256 and 64 lowercase hex digits" => "digest",
    "a packs_hold without a lifetime" => "lifetime",
    "a packs_hold carrying a put's seq" => "seq",
    "a packs_put without its seq" => "seq",
    "a packs_put without last" => "last",
    "a packs_put without data" => "data",
    "a packs_put whose data is not base64" => "data",
    "a packs_put whose seq is past max_pack_seq" => "seq",
    "a packs_put whose part is past max_pack_part_bytes" => "data",
    "a spawn whose packs name no digest" => "packs",
    "a spawn naming its memory bound, which the keeper sets by its kind" => "memory_bytes",
    "a spawn naming its CPU quota, which the keeper sets by its kind" => "cpu_quota",
    "a place whose athanor ceiling is zero" => "athanor_max_bytes",
    "a place whose athanor ceiling is above the maximum" => "athanor_max_bytes",
    "a place whose athanor ceiling is not a number" => "athanor_max_bytes",
    "a place whose athanor ceiling is negative" => "athanor_max_bytes",
    "a place whose athanor ceiling is fractional" => "athanor_max_bytes",
    "an athanor ceiling on a place that is not a session's" => "athanor_max_bytes",
    "an athanor ceiling on a place that names no athanor" => "athanor_max_bytes",
    "an athanor ceiling on an assign" => "athanor_max_bytes"
  }

  # Every member name the vectors' requests carry, at every depth, as the
  # atom `encode/1` takes: a closed table, so a vector names no atom it
  # makes.
  @members Map.new(
             ~w(after argv athanor athanor_max_bytes attach cols control core cpu_quota data digest env extra fsize
                grace_ms home home_max_bytes home_mode home_path home_uid hosts id isolation kind
                last lifetime memory_bytes nofile nproc packs path place pool pty rlimits rows seq
                sig spawn_id subject token type uid v xpixel)a,
             &{Atom.to_string(&1), &1}
           )

  @token "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
  @spawn_id "00112233445566778899aabbccddeeff"

  # A vector's request as `encode/1` takes it: atom keys but for env's
  # names, a known type as its atom, and `v` left out when it is the
  # codec's own, since the codec writes it.
  defp request(vector) do
    version = KeeperProtocol.version()

    vector
    |> Enum.reject(fn {name, value} -> name == "v" and value == version end)
    |> Map.new(fn
      {"type", type} ->
        {:type, Map.get(@request_types, type, type)}

      {"env", env} ->
        {:env, env}

      {"attach", %{} = attach} ->
        {:attach, atom_keys(attach)}

      {"rlimits", %{} = rlimits} ->
        {:rlimits, atom_keys(rlimits)}

      {"pty", %{} = pty} ->
        {:pty, atom_keys(pty)}

      {"packs", %{} = packs} ->
        {:packs, atom_keys(packs)}

      # A put's part is bytes, which the codec writes in base64; a vector's
      # that is not base64 is no bytes the codec takes.
      {"data", data} ->
        case Base.decode64(data) do
          {:ok, bytes} -> {:data, bytes}
          :error -> {:data, :not_bytes}
        end

      {name, value} ->
        {Map.fetch!(@members, name), value}
    end)
  end

  defp atom_keys(map),
    do: Map.new(map, fn {name, value} -> {Map.fetch!(@members, name), value} end)

  defp spawn_request(fields) do
    Map.merge(
      %{
        type: :spawn,
        id: "1",
        place: "pl-1",
        pool: "build",
        argv: ["true"],
        attach: %{path: "/run/a.sock", token: @token}
      },
      fields
    )
  end

  defp line(request), do: request |> KeeperProtocol.encode() |> IO.iodata_to_binary()

  defp refused(request) do
    error = assert_raise(ArgumentError, fn -> KeeperProtocol.encode(request) end)
    error.message
  end

  defp hex(frame, key), do: Base.decode16!(frame[key], case: :lower)

  defp stream(byte) do
    {name, ^byte} = List.keyfind(KeeperProtocol.streams(), byte, 1)
    name
  end

  defp encoded_line(message), do: Jason.encode!(message)

  describe "the vectors" do
    test "carry exactly the categories this test reads, none empty" do
      assert @vectors |> Map.keys() |> Enum.sort() == Enum.sort(["comment" | @categories])

      for category <- @categories do
        assert @vectors[category] not in [nil, []], "#{category} is empty"
      end
    end

    test "hold the athanor id's grammar to Prima.RunnerControl's, which the keeper and the cyfr command hold too" do
      ids = @vectors["athanor_ids"]

      for {list, want} <- [{ids["valid"], true}, {ids["invalid"], false}], id <- list do
        raw = Base.decode16!(id["hex"], case: :lower)

        assert Regex.match?(RunnerControl.athanor_id_pattern(), raw) == want,
               "athanor_id_pattern/0 on #{id["why"]} (#{inspect(raw)}): want #{want}"
      end
    end

    test "pin the reserved names, the signals, the request ceilings and the rlimits this side spells" do
      assert @vectors["reserved_env"] == KeeperProtocol.reserved_env_names()
      assert @vectors["reserved_env_prefixes"] == KeeperProtocol.reserved_env_prefixes()
      assert @vectors["signals"] == KeeperProtocol.signals()

      assert @vectors["request_bounds"] ==
               Map.new(KeeperProtocol.request_bounds(), fn {k, v} -> {to_string(k), v} end)

      assert @vectors["rlimits"] ==
               Map.new(KeeperProtocol.rlimits(), fn {k, {least, most}} ->
                 {to_string(k), %{"least" => least, "most" => most}}
               end)

      assert @vectors["kept_unbounded_rlimits"] ==
               Enum.map(KeeperProtocol.kept_unbounded_rlimits(), &to_string/1)

      assert Enum.all?(
               KeeperProtocol.kept_unbounded_rlimits(),
               &Keyword.has_key?(KeeperProtocol.rlimits(), &1)
             )

      # What the codec does with them, not only what it names.
      for name <- @vectors["reserved_env"] do
        assert refused(spawn_request(%{env: %{name => "t"}})) =~ ~r/\Aenv /
      end

      for sig <- @vectors["signals"] do
        assert %{"sig" => ^sig} =
                 Jason.decode!(line(%{type: :signal, spawn_id: @spawn_id, sig: sig}))
      end

      bounds = @vectors["request_bounds"]

      assert refused(spawn_request(%{argv: List.duplicate("a", bounds["max_args"] + 1)})) =~
               ~r/\Aargv /

      assert line(spawn_request(%{argv: List.duplicate("a", bounds["max_args"])}))

      env = Map.new(1..(bounds["max_env"] + 1), &{"V#{&1}", "v"})
      assert refused(spawn_request(%{env: env})) =~ ~r/\Aenv /

      for {limit, %{"least" => least, "most" => most}} <- @vectors["rlimits"] do
        key = Map.fetch!(@members, limit)
        assert line(spawn_request(%{rlimits: %{key => most}}))
        assert refused(spawn_request(%{rlimits: %{key => most + 1}})) =~ ~r/\Arlimits\./

        if least > 0,
          do: assert(refused(spawn_request(%{rlimits: %{key => least - 1}})) =~ ~r/\Arlimits\./)
      end
    end

    test "pin the frame and line bounds this side spells" do
      assert @vectors["bounds"] == %{
               "max_frame_payload_bytes" => KeeperProtocol.max_frame_bytes(),
               "max_line_bytes" => KeeperProtocol.max_line_bytes()
             }
    end

    test "every frame encodes to its bytes and parses back" do
      for frame <- @vectors["frames"] ++ @vectors["control_frames"] ++ @vectors["relay_frames"] do
        stream = stream(frame["stream"])
        payload = hex(frame, "payload_hex")
        encoded = hex(frame, "encoded_hex")

        assert IO.iodata_to_binary(KeeperProtocol.frame(stream, payload)) == encoded
        assert KeeperProtocol.parse_frames(encoded) == {:ok, [{stream, payload}], ""}

        if payload == "",
          do: assert(IO.iodata_to_binary(KeeperProtocol.end_frame(stream)) == encoded),
          else: assert(IO.iodata_to_binary(KeeperProtocol.frames(stream, payload)) == encoded)
      end

      # Every stream the vectors name, back to back, and one cut short.
      all = @vectors["frames"] ++ @vectors["control_frames"] ++ @vectors["relay_frames"]
      bytes = Enum.map_join(all, &hex(&1, "encoded_hex"))
      expected = Enum.map(all, &{stream(&1["stream"]), hex(&1, "payload_hex")})
      assert KeeperProtocol.parse_frames(bytes) == {:ok, expected, ""}

      cut = binary_part(bytes, 0, byte_size(bytes) - 1)
      assert {:ok, parsed, rest} = KeeperProtocol.parse_frames(cut)
      assert parsed == Enum.drop(expected, -1)
      assert rest == binary_part(cut, byte_size(cut) - 4, 4)
    end

    test "the attach frame presents a spawn's token" do
      [frame] = Enum.filter(@vectors["frames"], &(&1["stream"] == 3))
      token = hex(frame, "payload_hex")
      encoded = hex(frame, "encoded_hex")

      assert byte_size(token) == KeeperProtocol.token_hex_bytes()
      assert IO.iodata_to_binary(KeeperProtocol.attach_frame(token)) == encoded
      assert KeeperProtocol.decode_attach(encoded) == {:ok, token}
    end

    test "a control frame carries a runner control line verbatim" do
      [line_frame, end_frame] = @vectors["control_frames"]
      assert {:ok, %{type: :cancel_child}} = RunnerControl.decode(hex(line_frame, "payload_hex"))
      assert hex(end_frame, "payload_hex") == ""
    end

    test "a relay frame carries runner relay frames verbatim, and an unopened relay is silent" do
      [open, carried, close] = @vectors["relay_frames"]
      assert hex(open, "payload_hex") == "" and hex(close, "payload_hex") == ""
      assert Enum.all?(@vectors["relay_frames"], &(stream(&1["stream"]) == :relay))

      # The carried payload is a whole Prima.RunnerRelay frame a runner's
      # channel reads from its service.
      runner = Prima.RunnerRelay.new(:runner, "att_01a09fee-0a31-7a2b-8f0c-3d1e5b7c9a42")

      {:ok, _bytes, runner} =
        Prima.RunnerRelay.encode(runner, %{
          kind: :host_call,
          attempt: "att_01a09fee-0a31-7a2b-8f0c-3d1e5b7c9a42",
          op: :egress_pin,
          header: "v1.eyJhdHRlbXB0IjoiYXR0XzAxYTA5ZmVlIn0.3q2-7wCZ0mVjbGxhYmVs",
          body:
            Base.decode16!("00112233445566778899aabbccddeeff0f1e2d3c4b5a69788796a5b4c3d2e1f0",
              case: :lower
            )
        })

      assert {:ok, [%{kind: :host_answer}], "", _runner} =
               Prima.RunnerRelay.decode(runner, hex(carried, "payload_hex"))

      %{"unused" => unused, "opened" => opened} = @vectors["relay_streams"]
      relay = Keyword.fetch!(KeeperProtocol.streams(), :relay)
      refute relay in unused["ended_streams"] or unused["client_opens"]
      assert unused["relay_payload_hex"] == ""
      assert relay in opened["ended_streams"] and opened["client_opens"]
      assert opened["relay_payload_hex"] == opened["backend_writes_hex"]
      service = Prima.RunnerRelay.new(:service, "att_01a09fee-0a31-7a2b-8f0c-3d1e5b7c9a42")

      assert {:ok, [%{kind: :host_call}], "", _service} =
               Prima.RunnerRelay.decode(service, hex(opened, "backend_writes_hex"))
    end

    test "every valid request encodes to its line, name order and all" do
      for vector <- @vectors["valid_requests"] do
        assert vector["v"] == KeeperProtocol.version()
        line = line(request(vector))

        # The line the islands wrote before the codec: Jason's name order.
        assert line == encoded_line(vector) <> "\n"
        assert Jason.decode!(line) == vector
      end
    end

    test "every home request encodes to its line" do
      for vector <- @vectors["home_requests"] do
        line = line(request(vector))
        assert line == encoded_line(vector) <> "\n"
        assert Jason.decode!(line) == vector
      end

      assert @vectors["home_requests"] |> Enum.map(& &1["type"]) |> Enum.sort() ==
               ~w(disk_remove home_list home_list home_make home_measure home_reset home_retire spawn spawn)

      spawns = for %{"type" => "spawn"} = spawn <- @vectors["home_requests"], do: spawn

      assert Enum.any?(
               spawns,
               &(&1["home_mode"] == "kept" and KeeperProtocol.home_id?(&1["home"]) and
                   &1["home_max_bytes"])
             )

      assert Enum.any?(spawns, &(&1["pty"] == %{"rows" => 40, "cols" => 120}))

      # A spawn naming scratch and no pty is today's, among the valid ones.
      assert Enum.any?(
               @vectors["valid_requests"],
               &(&1["home_mode"] == "scratch" and not Map.has_key?(&1, "pty"))
             )

      # A terminal's size is set again by a resize of its spawn.
      assert Enum.any?(@vectors["valid_requests"], &(&1["type"] == "resize"))
    end

    test "every packs request encodes to its line, a put's part in base64" do
      for vector <- @vectors["packs_requests"] do
        assert Jason.decode!(line(request(vector))) == vector
      end

      assert @vectors["packs_requests"] |> Enum.map(& &1["type"]) |> Enum.sort() ==
               ~w(packs_hold packs_put packs_put spawn)

      # The largest part fits one line.
      big = %{
        type: :packs_put,
        id: String.duplicate("i", 64),
        athanor: String.duplicate("a", 256),
        lifetime: String.duplicate("l", 128),
        digest: "sha256:" <> String.duplicate("0", 64),
        seq: KeeperProtocol.request_bounds().max_pack_seq,
        last: true,
        data: :binary.copy(<<0>>, KeeperProtocol.request_bounds().max_pack_part_bytes)
      }

      assert byte_size(line(big)) <= KeeperProtocol.max_line_bytes()
    end

    test "every packs reply decodes to its typed shape" do
      for vector <- @vectors["packs_replies"] do
        assert KeeperProtocol.decode_reply(Jason.encode!(vector) <> "\n") ==
                 {:ok, expected_reply(vector)}
      end

      assert KeeperProtocol.decode_reply(~s({"v":10,"type":"packs","id":"1","state":"gone"})) ==
               {:error, {:invalid_field, "state"}}
    end

    test "every invalid request is refused, naming the member its why is about" do
      for %{"why" => why, "code" => code, "request" => vector} <- @vectors["invalid_requests"] do
        assert code == "bad_request"
        member = Map.get(@refused_member, why) || flunk("no refused member for #{inspect(why)}")
        message = refused(request(vector))

        assert String.starts_with?(message, member <> " "),
               "#{why}: #{inspect(message)} does not name #{member}"
      end

      assert Enum.sort(Map.keys(@refused_member)) ==
               Enum.sort(Enum.map(@vectors["invalid_requests"], & &1["why"]))
    end

    test "a spawn names no bound, and a session's place its athanor's ceiling, within its bound" do
      for member <- [:memory_bytes, :cpu_quota],
          do: assert(refused(spawn_request(%{member => 1_073_741_824})) =~ ~r/\A#{member} /)

      max = KeeperProtocol.request_bounds().max_athanor_bytes
      assert max == 1_125_899_906_842_624
      session = %{type: :place, id: "pl-1", kind: "terminal", athanor: "ath_one"}

      for bytes <- [1, max],
          do:
            assert(
              %{"athanor_max_bytes" => ^bytes} =
                Jason.decode!(line(Map.put(session, :athanor_max_bytes, bytes)))
            )

      for bytes <- [0, max + 1, -1, 1.5, "1G"],
          do:
            assert(
              refused(Map.put(session, :athanor_max_bytes, bytes)) =~ ~r/\Aathanor_max_bytes /
            )

      for place <- [%{session | kind: "build"}, Map.delete(session, :athanor)],
          do: assert(refused(Map.put(place, :athanor_max_bytes, 1)) =~ ~r/\Aathanor_max_bytes /)
    end

    test "every reserved prefix is refused in a spawn's env, and a name without one is carried" do
      for prefix <- @vectors["reserved_env_prefixes"] do
        assert refused(spawn_request(%{env: %{(prefix <> "ANY") => "t"}})) =~ ~r/\Aenv /
      end

      assert %{"env" => %{"LANG" => "C.UTF-8"}} =
               Jason.decode!(line(spawn_request(%{env: %{"LANG" => "C.UTF-8"}})))
    end

    test "every reply decodes to its typed shape, with or without its newline" do
      for vector <- @vectors["replies"] do
        expected = expected_reply(vector)
        assert KeeperProtocol.decode_reply(Jason.encode!(vector)) == {:ok, expected}
        assert KeeperProtocol.decode_reply(Jason.encode!(vector) <> "\n") == {:ok, expected}
      end

      assert @vectors["replies"] |> Enum.map(& &1["type"]) |> Enum.uniq() |> Enum.sort() ==
               ~w(assigned error exited give_way measured placed pool released reported spawned)
    end

    test "every home reply decodes to its typed shape, and the over-cap refusal as an error" do
      for vector <- @vectors["home_replies"] do
        assert KeeperProtocol.decode_reply(Jason.encode!(vector) <> "\n") ==
                 {:ok, expected_reply(vector)}
      end

      assert @vectors["home_replies"] |> Enum.map(& &1["type"]) |> Enum.sort() ==
               ~w(disk disk error error error error error home_made home_made home_measured home_measured home_retired homes homes)

      assert @vectors["home_replies"]
             |> Enum.filter(&(&1["type"] == "error"))
             |> Enum.map(& &1["code"]) ==
               ~w(home_over_cap uid_busy home_absent unavailable internal)
    end

    test "a home made on one athanor's disk and asked again for another is refused bad_request" do
      %{"made" => made, "again" => again, "reply" => reply} = @vectors["home_elsewhere"]

      for vector <- [made, again] do
        assert line(request(vector)) == encoded_line(vector) <> "\n"
      end

      assert made["home"] == again["home"] and made["athanor"] != again["athanor"]

      assert KeeperProtocol.decode_reply(Jason.encode!(reply) <> "\n") ==
               {:ok, {:error, again["id"], nil, "bad_request"}}
    end
  end

  defp expected_reply(%{"type" => "spawned"} = r),
    do: {:spawned, r["id"], r["spawn_id"], r["uid"], r["pid"]}

  defp expected_reply(%{"type" => "error", "code" => "no_memory", "held" => held} = r) do
    {:no_memory, r["id"],
     %{
       need: held["need"],
       free: held["free"],
       mine:
         Enum.map(held["mine"], &%{kind: &1["kind"], subject: &1["subject"], bytes: &1["bytes"]}),
       others_bytes: held["others_bytes"]
     }}
  end

  defp expected_reply(%{"type" => "error"} = r), do: {:error, r["id"], r["spawn_id"], r["code"]}
  defp expected_reply(%{"type" => "give_way"} = r), do: {:give_way, r["place"]}

  defp expected_reply(%{"type" => "exited", "signal" => nil} = r),
    do: {:exited, r["spawn_id"], {:status, r["code"]}, memory(r["memory"])}

  defp expected_reply(%{"type" => "exited"} = r),
    do: {:exited, r["spawn_id"], {:signal, r["signal"]}, memory(r["memory"])}

  defp expected_reply(%{"type" => "placed"} = r), do: {:placed, r["id"], r["memory_bytes"]}
  defp expected_reply(%{"type" => "assigned"} = r), do: {:assigned, r["id"]}

  defp expected_reply(%{"type" => "measured"} = r) do
    {:measured, r["id"],
     %{
       kind: r["kind"],
       athanor: r["athanor"],
       subject: r["subject"],
       bytes: r["bytes"],
       lesser: r["lesser"],
       age_ms: r["age_ms"]
     }}
  end

  defp expected_reply(%{"type" => "released"} = r), do: {:released, r["spawn_id"]}

  defp expected_reply(%{"type" => "pool"} = r),
    do: {:pool, r["id"], r["pool"], r["size"], r["free"], r["quarantined"]}

  defp expected_reply(%{"type" => "home_made"} = r), do: {:home_made, r["id"], r["uid"]}
  defp expected_reply(%{"type" => "home_measured"} = r), do: {:home_measured, r["id"], r["bytes"]}
  defp expected_reply(%{"type" => "home_retired"} = r), do: {:home_retired, r["id"]}

  defp expected_reply(%{"type" => "homes"} = r),
    do: {:homes, r["id"], r["ids"], r["next"]}

  defp expected_reply(%{"type" => "disk", "state" => state} = r),
    do: {:disk, r["id"], %{"removed" => :removed, "removing" => :removing}[state]}

  defp expected_reply(%{"type" => "reported", "report" => report} = r) do
    {:reported, r["id"],
     %{
       boot: report["boot"],
       budget: report["budget"],
       work: report["work"],
       floor: report["floor"],
       used: report["used"],
       wall: %{"given" => :given, "no_room" => :no_room, "lacking" => :lacking}[report["wall"]],
       next: report["next"],
       counters:
         Enum.map(report["counters"], fn c ->
           %{
             rev: c["rev"],
             day: Date.from_iso8601!(c["day"]),
             athanor: c["athanor"],
             kind: c["kind"],
             subject: c["subject"],
             bytes: c["bytes"],
             mib_ms: c["mib_ms"],
             measured_ms: c["measured_ms"],
             peak_bytes: c["peak_bytes"],
             cap: c["cap"],
             machine: c["machine"],
             either: c["either"]
           }
         end)
     }}
  end

  defp expected_reply(%{"type" => "packs"} = r),
    do: {:packs, r["id"], String.to_existing_atom(r["state"])}

  defp memory(nil), do: nil
  defp memory("cap"), do: :cap
  defp memory("machine"), do: :machine
  defp memory("either"), do: :either

  describe "frames" do
    test "a header over the bound or on an unknown stream is refused as soon as it is in" do
      max = KeeperProtocol.max_frame_bytes()
      assert KeeperProtocol.parse_frames(<<1, max + 1::32>>) == {:error, :oversized}
      assert KeeperProtocol.parse_frames(<<6, 0::32>>) == {:error, :unknown_stream}

      assert KeeperProtocol.parse_frames(<<1, 1::32, "x", 255, 0::32>>) ==
               {:error, :unknown_stream}

      payload = :binary.copy("x", max)

      assert {:ok, [{:stdout, ^payload}], ""} =
               KeeperProtocol.parse_frames(<<1, max::32>> <> payload)
    end

    test "a header or payload not yet in waits" do
      assert KeeperProtocol.parse_frames(<<1, 0, 0>>) == {:ok, [], <<1, 0, 0>>}
      assert KeeperProtocol.parse_frames(<<1, 5::32, "abc">>) == {:ok, [], <<1, 5::32, "abc">>}
      assert KeeperProtocol.parse_frames("") == {:ok, [], ""}
    end

    test "data is chunked at the frame bound, and a frame past it is refused" do
      max = KeeperProtocol.max_frame_bytes()
      data = :binary.copy("y", 2 * max + 3)
      frames = KeeperProtocol.frames(:stdin, data)

      assert Enum.map(frames, &IO.iodata_length/1) == [max + 5, max + 5, 3 + 5]
      assert {:ok, parsed, ""} = KeeperProtocol.parse_frames(IO.iodata_to_binary(frames))
      assert Enum.map_join(parsed, fn {:stdin, payload} -> payload end) == data
      assert KeeperProtocol.frames(:stdin, "") == []

      assert_raise ArgumentError, fn ->
        KeeperProtocol.frame(:stdout, :binary.copy("z", max + 1))
      end

      assert_raise ArgumentError, fn -> KeeperProtocol.frame(:video, "") end
      assert_raise ArgumentError, fn -> KeeperProtocol.end_frame(:video) end
    end

    test "the streams are the six bytes the relay carries" do
      assert KeeperProtocol.streams() == [
               stdin: 0,
               stdout: 1,
               stderr: 2,
               attach: 3,
               control: 4,
               relay: 5
             ]
    end
  end

  describe "the attach frame" do
    test "presents only a token of 64 lowercase hex digits" do
      for token <- ["0123", String.upcase(@token), String.duplicate("g", 64), @token <> "0"] do
        assert_raise ArgumentError, ~r/\Aattach\.token /, fn ->
          KeeperProtocol.attach_frame(token)
        end
      end
    end

    test "decodes only as a whole frame on the attach stream with a hex token" do
      assert KeeperProtocol.decode_attach(<<3, 64::32>> <> @token) == {:ok, @token}

      for bytes <- [
            <<1, 64::32>> <> @token,
            <<3, 63::32>> <> binary_part(@token, 0, 63),
            <<3, 64::32>> <> binary_part(@token, 0, 63),
            <<3, 64::32>> <> String.upcase(@token),
            <<3, 64::32>> <> @token <> "0",
            <<3, 4::32, "0123">>
          ] do
        assert KeeperProtocol.decode_attach(bytes) == {:error, :malformed}
      end
    end
  end

  describe "lines" do
    test "split at their newlines, the partial one kept" do
      assert KeeperProtocol.split_lines("", "") == {[], ""}
      assert KeeperProtocol.split_lines("ab", "c\nd\n\nef") == {["abc", "d", ""], "ef"}
      assert KeeperProtocol.split_lines("", "x\n") == {["x"], ""}
    end

    test "past the bound, complete or not, end the channel" do
      max = KeeperProtocol.max_line_bytes()
      assert max == 1_048_576
      at_bound = :binary.copy("a", max)

      assert KeeperProtocol.split_lines("", at_bound) == {[], at_bound}
      assert KeeperProtocol.split_lines(at_bound, "\n") == {[at_bound], ""}
      assert KeeperProtocol.split_lines(at_bound, "a") == {:error, :line_too_long}
      assert KeeperProtocol.split_lines("", at_bound <> "a\nb") == {:error, :line_too_long}
    end
  end

  describe "requests" do
    test "are refused past their bounds, and carried at them" do
      assert %{"grace_ms" => 60_000} =
               Jason.decode!(line(%{type: :release, spawn_id: @spawn_id, grace_ms: 60_000}))

      rlimits = %{nofile: 1024, nproc: 1024, core: 0, fsize: 268_435_456}
      assert %{"rlimits" => _} = Jason.decode!(line(spawn_request(%{rlimits: rlimits})))

      assert refused(spawn_request(%{rlimits: %{"nofile" => 16}})) =~ ~r/\Arlimits\.nofile /
      assert refused(spawn_request(%{argv: List.duplicate("x", 257)})) =~ ~r/\Aargv /
      assert refused(spawn_request(%{argv: [""]})) =~ ~r/\Aargv /
      assert refused(spawn_request(%{argv: [<<255>>]})) =~ ~r/\Aargv /
      assert refused(spawn_request(%{env: %{"A" => <<255>>}})) =~ ~r/\Aenv /

      assert refused(spawn_request(%{env: %{"A" => :binary.copy("v", 32 * 1024 + 1)}})) =~
               ~r/\Aenv /

      assert refused(spawn_request(%{attach: %{path: "/run//a.sock", token: @token}})) =~
               ~r/\Aattach\.path /

      assert refused(spawn_request(%{attach: %{path: "/run/../a.sock", token: @token}})) =~
               ~r/\Aattach\.path /

      assert refused(spawn_request(%{attach: %{path: "/run/a/", token: @token}})) =~
               ~r/\Aattach\.path /

      long = "/" <> String.duplicate("a", 107)

      assert refused(spawn_request(%{attach: %{path: long, token: @token}})) =~
               ~r/\Aattach\.path /

      assert refused(spawn_request(%{id: String.duplicate("i", 65)})) =~ ~r/\Aid /
      assert refused(spawn_request(%{pool: "Build"})) =~ ~r/\Apool /
      assert refused(%{type: :signal, spawn_id: @spawn_id}) =~ ~r/\Asig /
      assert refused(%{id: "1", pool: "p"}) =~ ~r/\Atype /
    end

    test "a kept home's members hold their bounds, and only a kept spawn carries them" do
      bounds = KeeperProtocol.request_bounds()
      longest = String.duplicate("a", 64)
      kept = %{home_mode: "kept", home: "vlt_a-1"}

      assert %{"home_mode" => "kept", "home" => "vlt_a-1", "home_max_bytes" => max} =
               Jason.decode!(
                 line(spawn_request(Map.put(kept, :home_max_bytes, bounds.max_home_bytes)))
               )

      assert max == 1_125_899_906_842_624
      assert line(spawn_request(%{kept | home: longest}))
      assert line(spawn_request(%{home_mode: "scratch", pty: %{rows: 24, cols: 80}}))
      max_pty = KeeperProtocol.max_pty_size()
      assert line(spawn_request(%{pty: %{rows: max_pty, cols: max_pty}}))

      for pty <- [true, false, %{rows: 24}, %{rows: max_pty + 1, cols: 1}, %{rows: 1, cols: 0}] do
        assert refused(spawn_request(%{pty: pty})) =~ ~r/\Apty /
      end

      resize = %{type: :resize, spawn_id: @spawn_id, rows: 50, cols: 132}

      assert line(resize) ==
               ~s({"cols":132,"rows":50,"spawn_id":"#{@spawn_id}","type":"resize","v":10}\n)

      for {member, value} <- [
            home_max_bytes: bounds.max_home_bytes + 1,
            home: longest <> "a",
            home: "_a",
            home: "a.b",
            home: "/var/lib/locus/kept/k",
            home: "",
            home: nil,
            home_mode: nil
          ] do
        assert refused(spawn_request(Map.put(kept, member, value))) =~
                 ~r/\A#{member} /
      end

      assert refused(spawn_request(%{home_mode: "kept"})) =~ ~r/\Ahome /

      for member <- [:home, :home_max_bytes] do
        scratch = spawn_request(%{member => Map.get(kept, member, 1), :home_mode => "scratch"})
        assert refused(scratch) =~ ~r/\A#{member} /
      end

      home = %{type: :home_retire, id: "h", home: "vlt_a"}

      assert line(home) == ~s({"home":"vlt_a","id":"h","type":"home_retire","v":10}\n)
      assert line(%{home | type: :home_reset})
      assert refused(%{home | home: "../k"}) =~ ~r/\Ahome /
      assert refused(Map.delete(home, :home)) =~ ~r/\Ahome /
      assert refused(Map.put(home, :uid, 1)) =~ ~r/\Auid /
      assert refused(Map.put(home, :path, "/var/lib/locus/kept/vlt_a")) =~ ~r/\Apath /
      assert refused(Map.put(home, :pool, "backends")) =~ ~r/\Apool /
      assert refused(Map.put(home, :home_mode, "kept")) =~ ~r/\Ahome_mode /
      assert refused(Map.put(home, :athanor, "ath_a")) =~ ~r/\Aathanor /

      make = %{type: :home_make, id: "m", home: "vlt_a", athanor: "family@example/a"}

      assert line(make) ==
               ~s({"athanor":"family@example/a","home":"vlt_a","id":"m","type":"home_make","v":10}\n)

      assert refused(Map.delete(make, :athanor)) =~ ~r/\Aathanor /
      assert refused(%{make | athanor: "ath one"}) =~ ~r/\Aathanor /

      assert line(%{type: :home_list, id: "l"}) == ~s({"id":"l","type":"home_list","v":10}\n)

      assert line(%{type: :home_list, id: "l", after: "vlt_a"}) ==
               ~s({"after":"vlt_a","id":"l","type":"home_list","v":10}\n)

      assert refused(%{type: :home_list, id: "l", after: "../k"}) =~ ~r/\Aafter /
      assert refused(%{type: :home_list, id: "l", home: "vlt_a"}) =~ ~r/\Ahome /
      assert refused(%{type: :pool, id: "1", pool: "p", pty: %{rows: 1, cols: 1}}) =~ ~r/\Apty /
    end

    test "are refused when argv and env together pass the keeper's bound" do
      env = Map.new(1..9, &{"V#{&1}", :binary.copy("v", 30_000)})
      assert refused(spawn_request(%{env: env})) =~ ~r/\Aargv /

      env = Map.new(1..8, &{"V#{&1}", :binary.copy("v", 30_000)})
      assert %{"env" => ^env} = Jason.decode!(line(spawn_request(%{env: env})))
    end

    test "write every member in name order, env's names sorted" do
      env = %{"ZED" => "z", "ALPHA" => "a"}

      assert line(spawn_request(%{env: env, control: true})) ==
               ~s({"argv":["true"],"attach":{"path":"/run/a.sock","token":"#{@token}"},) <>
                 ~s("control":true,"env":{"ALPHA":"a","ZED":"z"},"id":"1",) <>
                 ~s("place":"pl-1","pool":"build","type":"spawn","v":10}\n)

      assert line(spawn_request(%{pool: "runner", control: true})) ==
               ~s({"argv":["true"],"attach":{"path":"/run/a.sock","token":"#{@token}"},) <>
                 ~s("control":true,"id":"1",) <>
                 ~s("place":"pl-1",) <>
                 ~s("pool":"runner","type":"spawn","v":10}\n)

      # No spawn carries an isolation: a space's reach is its pool's.
      assert Enum.all?(@vectors["valid_requests"], &(not Map.has_key?(&1, "isolation")))

      assert_raise ArgumentError, fn -> line(spawn_request(%{isolation: "netns"})) end

      assert line(%{type: :pool, id: "pool-1", pool: "runner"}) ==
               ~s({"id":"pool-1","pool":"runner","type":"pool","v":10}\n)
    end
  end

  describe "replies" do
    test "every line the shared vectors' invalid_replies hold is refused, as every reader of a reply refuses it" do
      assert length(@vectors["invalid_replies"]) >= 60

      for %{"line" => line, "why" => why} <- @vectors["invalid_replies"] do
        assert {:error, _reason} = KeeperProtocol.decode_reply(line), why
      end
    end

    test "of another version, type or member, or not one object, are refused" do
      base = %{"v" => 10, "type" => "released", "spawn_id" => @spawn_id}
      decode = &KeeperProtocol.decode_reply(Jason.encode!(&1))

      assert decode.(%{base | "v" => 1}) == {:error, :bad_version}
      assert decode.(Map.delete(base, "v")) == {:error, :bad_version}
      assert decode.(%{base | "type" => "spawn"}) == {:error, :unknown_type}
      assert decode.(Map.put(base, "extra", 1)) == {:error, {:unknown_field, "extra"}}
      assert decode.(Map.delete(base, "spawn_id")) == {:error, {:missing_field, "spawn_id"}}
      assert decode.(%{base | "spawn_id" => "../x"}) == {:error, {:invalid_field, "spawn_id"}}
      assert decode.(%{base | "spawn_id" => 7}) == {:error, {:wrong_type, "spawn_id"}}
      assert KeeperProtocol.decode_reply("not json") == {:error, :malformed}
      assert KeeperProtocol.decode_reply("[]") == {:error, :malformed}
      assert KeeperProtocol.decode_reply(:line) == {:error, :malformed}

      oversize = :binary.copy(" ", KeeperProtocol.max_line_bytes() + 1)
      assert KeeperProtocol.decode_reply(oversize) == {:error, :oversize_line}
    end

    test "a home_measured's bytes is a whole number JSON carries exactly" do
      measured = %{"v" => 10, "type" => "home_measured", "id" => "h"}
      decode = &KeeperProtocol.decode_reply(Jason.encode!(Map.merge(measured, &1)))
      most = 9_007_199_254_740_991

      assert decode.(%{"bytes" => 0}) == {:ok, {:home_measured, "h", 0}}
      assert decode.(%{"bytes" => most}) == {:ok, {:home_measured, "h", most}}
      assert decode.(%{"bytes" => most + 1}) == {:error, {:invalid_field, "bytes"}}
      assert decode.(%{"bytes" => -1}) == {:error, {:invalid_field, "bytes"}}
      assert decode.(%{"bytes" => "1"}) == {:error, {:wrong_type, "bytes"}}
      assert decode.(%{}) == {:error, {:missing_field, "bytes"}}

      assert KeeperProtocol.decode_reply(~s({"v":10,"type":"home_made","id":"h","bytes":1})) ==
               {:error, {:unknown_field, "bytes"}}
    end

    test "a home_made carries its uid, and a homes page its ids, with next only while more follow" do
      decode =
        &KeeperProtocol.decode_reply(Jason.encode!(Map.put(&1, "v", KeeperProtocol.version())))

      assert decode.(%{"type" => "home_made", "id" => "h", "uid" => 40_001}) ==
               {:ok, {:home_made, "h", 40_001}}

      assert decode.(%{"type" => "home_made", "id" => "h"}) == {:error, {:missing_field, "uid"}}

      assert decode.(%{"type" => "home_made", "id" => "h", "uid" => -1}) ==
               {:error, {:invalid_field, "uid"}}

      page = %{"type" => "homes", "id" => "l", "ids" => ["vlt_a", "vlt_b"]}
      assert decode.(page) == {:ok, {:homes, "l", ["vlt_a", "vlt_b"], nil}}

      assert decode.(Map.put(page, "next", "vlt_b")) ==
               {:ok, {:homes, "l", ["vlt_a", "vlt_b"], "vlt_b"}}

      assert decode.(%{page | "ids" => []}) == {:ok, {:homes, "l", [], nil}}
      assert decode.(%{page | "ids" => ["../x"]}) == {:error, {:invalid_field, "ids"}}
      assert decode.(%{page | "ids" => [1]}) == {:error, {:invalid_field, "ids"}}
      assert decode.(%{page | "ids" => "vlt_a"}) == {:error, {:wrong_type, "ids"}}
      assert decode.(Map.delete(page, "ids")) == {:error, {:missing_field, "ids"}}
      assert decode.(Map.put(page, "next", "../x")) == {:error, {:invalid_field, "next"}}
    end

    test "a spawned without its uid or pid is refused" do
      spawned = %{"v" => 10, "type" => "spawned", "id" => "7", "spawn_id" => @spawn_id}
      decode = &KeeperProtocol.decode_reply(Jason.encode!(&1))

      assert decode.(Map.put(spawned, "pid", 1)) == {:error, {:missing_field, "uid"}}
      assert decode.(Map.put(spawned, "uid", 1)) == {:error, {:missing_field, "pid"}}

      assert decode.(Map.merge(spawned, %{"uid" => -1, "pid" => 1})) ==
               {:error, {:invalid_field, "uid"}}
    end

    test "an exited with both a code and a signal, neither, or no memory reason is refused" do
      exited = %{
        "v" => 10,
        "type" => "exited",
        "spawn_id" => @spawn_id,
        "code" => nil,
        "signal" => nil,
        "memory" => nil
      }

      decode = &KeeperProtocol.decode_reply(Jason.encode!(&1))

      assert decode.(exited) == {:error, :ambiguous_exit}
      assert decode.(%{exited | "code" => 1, "signal" => "SIGKILL"}) == {:error, :ambiguous_exit}
      assert decode.(Map.delete(exited, "code")) == {:error, {:missing_field, "code"}}

      for not_text <- [true, false, 1] do
        assert decode.(%{exited | "code" => 0, "memory" => not_text}) ==
                 {:error, {:wrong_type, "memory"}}
      end

      for unknown <- ["", "true", "Cap"] do
        assert decode.(%{exited | "code" => 0, "memory" => unknown}) ==
                 {:error, {:invalid_field, "memory"}}
      end

      assert decode.(Map.delete(%{exited | "code" => 0}, "memory")) ==
               {:error, {:missing_field, "memory"}}

      assert decode.(%{exited | "code" => 0}) == {:ok, {:exited, @spawn_id, {:status, 0}, nil}}
    end

    test "a measured's bytes is a whole number, and a reading not made is never one" do
      measured = %{
        "v" => 10,
        "type" => "measured",
        "id" => "25",
        "kind" => "run",
        "lesser" => false,
        "age_ms" => 7
      }

      decode = &KeeperProtocol.decode_reply(Jason.encode!(Map.merge(measured, &1)))
      reading = %{kind: "run", athanor: nil, subject: nil, bytes: 1, lesser: false, age_ms: 7}

      assert decode.(%{"bytes" => 1}) == {:ok, {:measured, "25", reading}}

      assert decode.(%{"bytes" => 1, "lesser" => true}) ==
               {:ok, {:measured, "25", %{reading | lesser: true}}}

      assert decode.(%{"bytes" => 1, "athanor" => "ath_a", "subject" => "mcp_b"}) ==
               {:ok, {:measured, "25", %{reading | athanor: "ath_a", subject: "mcp_b"}}}

      assert decode.(%{"bytes" => 1, "lesser" => "true"}) == {:error, {:wrong_type, "lesser"}}
      assert decode.(%{"bytes" => 1, "lesser" => nil}) == {:error, {:wrong_type, "lesser"}}
      assert decode.(%{"bytes" => 1, "kind" => "idle"}) == {:error, {:invalid_field, "kind"}}
      assert decode.(%{"bytes" => 1, "athanor" => "a b"}) == {:error, {:invalid_field, "athanor"}}
      assert decode.(%{"bytes" => 1, "age_ms" => -1}) == {:error, {:invalid_field, "age_ms"}}

      for member <- ~w(kind lesser age_ms) do
        without = measured |> Map.put("bytes", 1) |> Map.delete(member)

        assert KeeperProtocol.decode_reply(Jason.encode!(without)) ==
                 {:error, {:missing_field, member}}
      end

      assert decode.(%{"bytes" => 0}) == {:error, {:invalid_field, "bytes"}}
      assert decode.(%{"bytes" => -1}) == {:error, {:invalid_field, "bytes"}}
      assert decode.(%{"bytes" => nil}) == {:error, {:wrong_type, "bytes"}}
      assert decode.(%{}) == {:error, {:missing_field, "bytes"}}
    end

    test "an athanor is of the grammar every Locus wire gives an athanor's id, and a subject of the id grammar" do
      measured = fn athanor ->
        %{"v" => 10, "type" => "measured", "id" => "25", "kind" => "build"}
        |> Map.merge(%{"athanor" => athanor, "bytes" => 1, "lesser" => false, "age_ms" => 3})
        |> Jason.encode!()
        |> KeeperProtocol.decode_reply()
      end

      requests = fn athanor ->
        [
          %{type: :place, id: "pl-1", kind: "build", athanor: athanor},
          %{type: :assign, id: "as-1", place: "pl-1", kind: "run", athanor: athanor}
        ]
      end

      for athanor <- ["family@example", String.duplicate("a", 256)] do
        assert Regex.match?(RunnerControl.athanor_id_pattern(), athanor)
        assert {:ok, {:measured, "25", %{athanor: ^athanor}}} = measured.(athanor)

        for request <- requests.(athanor),
            do: assert(Jason.decode!(line(request))["athanor"] == athanor)
      end

      for athanor <- ["family of mine", "famille-é", String.duplicate("a", 257)] do
        refute Regex.match?(RunnerControl.athanor_id_pattern(), athanor)
        assert measured.(athanor) == {:error, {:invalid_field, "athanor"}}

        for request <- requests.(athanor),
            do: assert(String.starts_with?(refused(request), "athanor "))
      end

      assert String.starts_with?(
               refused(%{type: :place, id: "pl-1", kind: "program", subject: "family@example"}),
               "subject "
             )
    end

    test "an error names its request by id, spawn id, both or neither" do
      decode =
        &KeeperProtocol.decode_reply(
          Jason.encode!(Map.merge(%{"v" => 10, "type" => "error"}, &1))
        )

      assert decode.(%{"code" => "bad_request"}) == {:ok, {:error, nil, nil, "bad_request"}}

      assert decode.(%{"id" => "1", "spawn_id" => @spawn_id, "code" => "bad_request"}) ==
               {:ok, {:error, "1", @spawn_id, "bad_request"}}

      assert decode.(%{"id" => "1"}) == {:error, {:missing_field, "code"}}

      assert decode.(%{"id" => "1", "code" => "Bad Request"}) ==
               {:error, {:invalid_field, "code"}}
    end

    test "a refusal for room, and only it, carries what holds the pool, whole and well formed" do
      decode =
        &KeeperProtocol.decode_reply(
          Jason.encode!(Map.merge(%{"v" => 10, "type" => "error"}, &1))
        )

      held = %{"need" => 1, "free" => 0, "mine" => [], "others_bytes" => 0}

      assert {:ok, {:no_memory, "p", _}} =
               decode.(%{"id" => "p", "code" => "no_memory", "held" => held})

      assert decode.(%{"id" => "p", "code" => "no_memory"}) == {:error, {:missing_field, "held"}}

      assert decode.(%{"id" => "p", "code" => "capacity", "held" => held}) ==
               {:error, {:unknown_field, "held"}}

      for bad <- [
            Map.delete(held, "free"),
            Map.put(held, "extra", 1),
            %{held | "need" => -1},
            %{held | "mine" => [%{"kind" => "browser", "bytes" => 1}]},
            %{held | "mine" => [%{"kind" => "run", "bytes" => 1, "athanor" => "ath_two"}]},
            %{held | "mine" => [%{"kind" => "run", "bytes" => 1, "subject" => "a b"}]}
          ],
          do:
            assert(
              decode.(%{"id" => "p", "code" => "no_memory", "held" => bad}) ==
                {:error, {:invalid_field, "held"}}
            )
    end
  end
end
