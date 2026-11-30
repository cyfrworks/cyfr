# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.LocusBackendsTest do
  @moduledoc """
  The backends wire reproduces every shared vector
  (`tests/fixtures/locus_backends.json`): the protocol's data and bounds,
  the keys derived over the service label, each control message's and the
  each session message's canonical string, MAC and header, every control
  and session body and answer read to its members and written back to its
  bytes, the sealed
  environment, every accepted and malformed header, every valid and invalid
  field, every invalid message refused with its error and answered with its
  refusal, every packs answer read as its vector says, held naming its
  digest, every rejected header refused at its instant, every fence
  vector's messages signed and its refusal of the roster, the refusal roster
  and the masking rule. Beyond the vectors: header-first verification
  refuses exactly what the one-step verifier refuses, the bounds on a
  control body and a status answer hold, and a body at another version is
  refused before its type is read.
  """
  use ExUnit.Case, async: true

  alias Prima.{KeeperProtocol, LocusBackends, MacEnvelope}

  @vectors Path.expand("../../../../tests/fixtures/locus_backends.json", __DIR__)
           |> File.read!()
           |> Jason.decode!()

  @control_types ~w(hello reconcile sync renew release status home homes remove_disk)
  # Each signed session vector and the type of its message.
  @session_vectors [
    {"open", :open},
    {"send", :send},
    {"recv", :recv},
    {"open_terminal", :open},
    {"input", :input},
    {"output", :output},
    {"resize", :resize},
    {"open_packs", :open},
    {"packs_hold", :packs_hold},
    {"packs_put", :packs_put}
  ]

  defp hex(bytes), do: Base.encode16(bytes, case: :lower)
  defp unhex(text), do: Base.decode16!(text, case: :lower)
  defp key, do: unhex(@vectors["key_hex"])
  defp tag(error) when is_tuple(error), do: elem(error, 0)
  defp tag(error) when is_atom(error), do: error

  # The field names are atoms of `Prima.LocusBackends`, which exist only
  # once that module is loaded: an island's VM loads it on first use, so a
  # test that reads the vectors before calling it must load it first.
  defp atom_keys(map) do
    Code.ensure_loaded!(LocusBackends)
    Map.new(map, fn {key, value} -> {String.to_existing_atom(key), value} end)
  end

  defp owner, do: atom_keys(@vectors["owner"])

  # A session body by its type, read by the session reader; every other body
  # by the control reader.
  defp read_message(body) do
    case Jason.decode(body) do
      {:ok, %{"type" => type}} when type in ~w(open send recv input output resize) ->
        LocusBackends.read_session(body)

      _ ->
        LocusBackends.read_control(body)
    end
  end

  describe "the shared vectors" do
    test "the protocol's data is what the vectors say" do
      v = @vectors

      assert LocusBackends.version() == v["version"]
      assert LocusBackends.domain() == v["domain"]
      assert LocusBackends.service() == v["service"]
      assert LocusBackends.label() == v["label"]
      assert v["label"] == v["domain"] <> "/" <> v["service"]
      assert LocusBackends.domain() == Prima.BuilderProtocol.domain()
      assert LocusBackends.auth_header() == v["auth_header"]
      assert LocusBackends.auth_header() == Prima.BuilderProtocol.auth_header()
      assert LocusBackends.boot_header() == v["boot_header"]
      assert LocusBackends.window_ms() == v["window_ms"]
      assert LocusBackends.window_ms() == Prima.BuilderProtocol.window_ms()

      assert LocusBackends.routes() == atom_keys(v["routes"])

      for {operation, route} <- LocusBackends.routes() do
        assert LocusBackends.route(operation) == route
        assert LocusBackends.operation(route) == {:ok, operation}
      end

      assert LocusBackends.operation("/locus/v1/builds/build") == :error

      assert Map.new(LocusBackends.classes(), &{Atom.to_string(&1), LocusBackends.status(&1)}) ==
               v["statuses"]
    end

    test "every bound is what the vectors say, each through its own accessor" do
      v = @vectors
      bounds = Map.put(v["bounds"], "literal_env_names", v["literal_env_names"])

      assert LocusBackends.bounds() == atom_keys(bounds)

      for {name, bound} <- bounds do
        assert apply(LocusBackends, String.to_existing_atom(name), []) == bound, name
      end

      assert LocusBackends.nonce_window_ms() == LocusBackends.window_ms()
      assert LocusBackends.max_status_answer_bytes() == LocusBackends.max_control_bytes()
    end

    test "the reserved variables are the keeper's, and the vectors name them" do
      assert LocusBackends.reserved_env_names() == KeeperProtocol.reserved_env_names()
      assert LocusBackends.reserved_env_prefixes() == KeeperProtocol.reserved_env_prefixes()
      assert LocusBackends.reserved_env_prefixes() == @vectors["reserved_env_prefixes"]
      assert LocusBackends.terminal_type() == @vectors["terminal_type"]
    end

    test "the health probe's body is the version alone, and another version is refused" do
      assert LocusBackends.health_body() == ~s({"version":#{@vectors["version"]}})
      assert :ok = LocusBackends.read_health(LocusBackends.health_body())
      assert {:error, {:version, 1}} = LocusBackends.read_health(~s({"version":1}))
      assert {:error, {:version, nil}} = LocusBackends.read_health("{}")
      assert {:error, {:unknown_field, "x"}} = LocusBackends.read_health(~s({"version":9,"x":1}))
      assert {:error, :not_json} = LocusBackends.read_health("[]")
    end

    test "the keys derive from the service key over the label, and the key text decodes" do
      v = @vectors

      assert hex(LocusBackends.control_key(key())) == v["control_key_hex"]
      assert hex(LocusBackends.seal_key(key())) == v["seal_key_hex"]
      assert {:ok, owner_key} = LocusBackends.owner_key(key(), owner())
      assert hex(owner_key) == v["owner_key_hex"]

      assert LocusBackends.control_key(key()) ==
               MacEnvelope.derive(key(), v["label"] <> "/control")

      for text <- v["key_text"]["valid"] do
        assert {:ok, decoded} = MacEnvelope.decode_root(text)
        assert decoded == key()
      end

      for text <- v["key_text"]["invalid"],
          do: assert(:error = MacEnvelope.decode_root(text), inspect(text))

      assert :error = MacEnvelope.decode_root(nil)
    end

    test "each control message signs, reads and writes back as the vectors say" do
      control_key = LocusBackends.control_key(key())

      for type <- @control_types do
        v = @vectors[type]
        fields = atom_keys(v["fields"])
        answer_type = String.to_existing_atom(type)

        assert fields.ts == v["ts"], type
        assert {:ok, v["canonical"]} == LocusBackends.canonical(:control, fields, v["body"]), type

        assert {:ok, v["header"]} == LocusBackends.control_header(control_key, fields, v["body"]),
               type

        [_signed, mac] = String.split(v["header"], " mac=")
        assert mac == v["mac"], type

        assert Base.url_encode64(:crypto.mac(:hmac, :sha256, control_key, v["canonical"]),
                 padding: false
               ) == mac

        assert v["canonical"] |> String.split("\n") |> List.first() ==
                 @vectors["label"] <> "/control"

        assert {:ok, ^fields} =
                 LocusBackends.verify(:control, key(), v["header"], v["body"], v["ts"])

        assert {:ok, message} = LocusBackends.read_control(v["body"]), type
        assert message.type == answer_type
        assert {:ok, v["body"]} == LocusBackends.encode_control(message), type

        assert {:ok, answer} = LocusBackends.read_answer(answer_type, v["answer"]), type
        assert {:ok, v["answer"]} == LocusBackends.encode_answer(answer_type, answer), type
      end
    end

    test "a packs hold, a put's part and an open naming its generation name one digest and one lifetime" do
      {:ok, hold} = LocusBackends.read_session(@vectors["packs_hold"]["body"])
      {:ok, put} = LocusBackends.read_session(@vectors["packs_put"]["body"])
      {:ok, open} = LocusBackends.read_session(@vectors["open_packs"]["body"])

      assert {put.part, put.seq, put.last} == {"hello", 0, true}
      assert hold.digest == put.digest and open.packs == hold.digest
      assert hold.lifetime == put.lifetime and open.lifetime == hold.lifetime
      assert byte_size(put.part) <= LocusBackends.max_pack_part_bytes()

      # A part past the bound, and one that is not base64, do not read.
      wire = Jason.decode!(@vectors["packs_put"]["body"])
      past = Base.encode64(:binary.copy("x", LocusBackends.max_pack_part_bytes() + 1))

      assert {:error, {:too_large, :part, _, _}} =
               LocusBackends.read_session(Jason.encode!(%{wire | "part" => past}))

      assert {:error, {:invalid_field, "part"}} =
               LocusBackends.read_session(Jason.encode!(%{wire | "part" => "not base64!"}))

      assert {:error, {:invalid_field, "digest"}} =
               LocusBackends.read_session(Jason.encode!(%{wire | "digest" => "sha256:AB"}))
    end

    test "a held answer names the generation held, and no other packs answer names one" do
      hold = @vectors["packs_hold"]
      digest = Jason.decode!(hold["body"])["digest"]

      read = %{
        hold: LocusBackends.read_session_answer(:packs_hold, hold["answer"]),
        held: LocusBackends.read_session_answer(:packs_hold, hold["answer_held"]),
        put: LocusBackends.read_session_answer(:packs_put, @vectors["packs_put"]["answer"]),
        refused:
          for %{"name" => name, "answer" => answer} <- hold["invalid_answers"] do
            {:error, error} = LocusBackends.read_session_answer(:packs_hold, answer)
            {name, Atom.to_string(tag(error))}
          end
      }

      assert read == %{
               hold: {:ok, %{state: :missing}},
               held: {:ok, %{state: :held, digest: digest}},
               put: {:ok, %{state: :held, digest: digest}},
               refused: for(v <- hold["invalid_answers"], do: {v["name"], v["error"]})
             }

      assert Enum.map(hold["invalid_answers"], & &1["name"]) ==
               ~w(held_without_digest missing_with_digest)

      {:ok, held} = LocusBackends.read_session_answer(:packs_hold, hold["answer_held"])
      assert {:ok, hold["answer_held"]} == LocusBackends.encode_session_answer(:packs_hold, held)

      # The encoder refuses what the reader refuses.
      assert {:error, {:missing_field, "digest"}} =
               LocusBackends.encode_session_answer(:packs_hold, %{state: :held})

      assert {:error, {:unknown_field, "digest"}} =
               LocusBackends.encode_session_answer(:packs_put, %{state: :taken, digest: digest})
    end

    test "a hello names no lifetime yet, and a sync carries the sealed environment" do
      assert @vectors["hello"]["fields"]["boot"] == "-"

      assert {:ok, %{type: :sync, sealed: sealed, owner: owner_ref, e: e}} =
               LocusBackends.read_control(@vectors["sync"]["body"])

      assert sealed == @vectors["seal"]["sealed"]
      assert %{athanor: owner().athanor, server: owner().server} == owner_ref
      assert e == owner().epoch
    end

    test "each session message signs under the owner's key, reads and writes back as the vectors say" do
      {:ok, owner_key} = LocusBackends.owner_key(key(), owner())

      for {type, session_type} <- @session_vectors do
        v = @vectors[type]
        fields = atom_keys(v["fields"])

        assert Map.take(fields, Map.keys(owner())) == owner(), type
        assert {:ok, v["canonical"]} == LocusBackends.canonical(:invoke, fields, v["body"]), type

        assert {:ok, v["header"]} == LocusBackends.invoke_header(owner_key, fields, v["body"]),
               type

        [_signed, mac] = String.split(v["header"], " mac=")
        assert mac == v["mac"], type
        assert v["header"] =~ " gen=#{owner().generation} "

        assert {:ok, ^fields} =
                 LocusBackends.verify(:invoke, key(), v["header"], v["body"], fields.ts)

        assert {:ok, message} = LocusBackends.read_session(v["body"]), type
        assert message.type == session_type
        assert message.owner == %{athanor: owner().athanor, server: owner().server}
        assert message.e == owner().epoch
        assert {:ok, v["body"]} == LocusBackends.encode_session(message), type

        assert {:ok, answer} = LocusBackends.read_session_answer(session_type, v["answer"]), type

        assert {:ok, v["answer"]} == LocusBackends.encode_session_answer(session_type, answer),
               type
      end

      # A control body is no session message, nor a session body a control one.
      assert {:error, {:unknown_type, "sync"}} =
               LocusBackends.read_session(@vectors["sync"]["body"])

      assert {:error, {:unknown_type, "open"}} =
               LocusBackends.read_control(@vectors["open"]["body"])
    end

    test "a close signs under the opening owner's key, and reads and writes back as its vector says" do
      v = @vectors["close"]
      fields = atom_keys(v["fields"])
      {:ok, owner_key} = LocusBackends.owner_key(key(), owner())

      assert {:ok, v["canonical"]} == LocusBackends.canonical(:invoke, fields, v["body"])
      assert {:ok, v["header"]} == LocusBackends.invoke_header(owner_key, fields, v["body"])

      assert {:ok, ^fields} =
               LocusBackends.verify(:invoke, key(), v["header"], v["body"], fields.ts)

      assert {:ok, close} = LocusBackends.read_close(v["body"])

      assert Map.keys(close) |> Enum.sort() ==
               [:e, :home_id, :key, :lifetime, :mode, :owner, :program]

      assert {close.program, close.home_id, close.key, close.mode} == {"fetch", nil, "mcp", :run}
      assert close.owner == %{athanor: owner().athanor, server: owner().server}
      assert close.e == owner().epoch
      assert {:ok, v["body"]} == LocusBackends.encode_close(close)

      assert {:ok, %{status: :closed} = answer} = LocusBackends.read_close_answer(v["answer"])
      assert {:ok, v["answer"]} == LocusBackends.encode_close_answer(answer)

      # A close is no session message, and a session message no close.
      assert {:error, {:missing_field, "type"}} = LocusBackends.read_session(v["body"])
      assert :close not in LocusBackends.session_types()

      assert {:error, {:unknown_field, "type"}} =
               LocusBackends.encode_close(Map.put(close, :type, :close))

      assert {:error, {:invalid_field, "status"}} =
               LocusBackends.encode_close_answer(%{status: :running})
    end

    test "a recv answers lines in rising sequence, each within the line bound" do
      {:ok, answer} = LocusBackends.read_session_answer(:recv, @vectors["recv"]["answer"])
      [line] = answer.lines

      assert {:error, {:invalid_field, "lines[1].seq"}} =
               LocusBackends.encode_session_answer(:recv, %{answer | lines: [line, line]})

      long = %{line | text: :binary.copy("x", LocusBackends.max_line_bytes() + 1)}

      assert {:error, {:invalid_field, "lines[0].text"}} =
               LocusBackends.encode_session_answer(:recv, %{answer | lines: [long]})
    end

    test "an ended session's recv names its exit status, and a running one never does" do
      body = @vectors["recv"]["answer_ended"]

      assert {:ok, %{running: false, exit_code: 0} = ended} =
               LocusBackends.read_session_answer(:recv, body)

      assert {:ok, ^body} = LocusBackends.encode_session_answer(:recv, ended)

      assert {:error, {:invalid_field, "exit_code"}} =
               LocusBackends.encode_session_answer(:recv, %{ended | running: true})

      {:ok, running} = LocusBackends.read_session_answer(:recv, @vectors["recv"]["answer"])
      assert running.exit_code == nil
      refute @vectors["recv"]["answer"] =~ "exit_code"
    end

    test "an answer that says a session ended carries what ended it for memory, and no other does" do
      for %{"type" => type, "body" => body, "ended_by" => cause} <- @vectors["ended_by"]["valid"] do
        type = String.to_existing_atom(type)
        expected = if cause, do: String.to_existing_atom(cause)

        assert {:ok, %{ended_by: ^expected} = answer} =
                 LocusBackends.read_session_answer(type, body),
               body

        assert {:ok, ^body} = LocusBackends.encode_session_answer(type, answer)
      end

      for %{"name" => name, "type" => type, "body" => body} <- @vectors["ended_by"]["invalid"] do
        assert {:error, {:invalid_field, "ended_by"}} =
                 LocusBackends.read_session_answer(String.to_existing_atom(type), body),
               name
      end

      assert {:ok, %{ended_by: :machine, running: false}} =
               LocusBackends.read_session_answer(:recv, @vectors["recv"]["answer_memory"])

      assert {:ok, %{ended_by: :cap, running: false}} =
               LocusBackends.read_session_answer(:output, @vectors["output"]["answer_memory"])

      assert {:ok, %{ended_by: :either, status: :ended}} =
               LocusBackends.read_session_answer(:send, @vectors["send"]["answer_memory"])

      # One that ended for no memory carries none, and a running one never does.
      assert {:ok, %{ended_by: nil}} =
               LocusBackends.read_session_answer(:recv, @vectors["recv"]["answer_ended"])

      assert {:error, {:invalid_field, "ended_by"}} =
               LocusBackends.encode_session_answer(:send, %{status: :running, ended_by: :cap})
    end

    test "a session body is bounded before it is parsed" do
      max = LocusBackends.max_session_bytes()

      assert {:error, {:too_large, :session, _bytes, ^max}} =
               LocusBackends.read_session(:binary.copy(" ", max + 1))

      assert :too_large = LocusBackends.refusal_for({:too_large, :session, max + 1, max})
    end

    test "the sealed environment matches, and opens for its owner and lifetime only" do
      v = @vectors["seal"]
      key = LocusBackends.seal_key(key())
      iv = unhex(v["iv_hex"])

      assert {:ok, v["sealed"]} == LocusBackends.seal(key, owner(), v["boot"], v["plaintext"], iv)
      assert {:ok, v["plaintext"]} == LocusBackends.open(key, owner(), v["boot"], v["sealed"])
      assert {:error, :unsealable} = LocusBackends.open(key, owner(), "bb_other", v["sealed"])

      assert {:error, :unsealable} =
               LocusBackends.open(key, %{owner() | epoch: 8}, v["boot"], v["sealed"])

      assert {:error, :unsealable} =
               LocusBackends.open(
                 LocusBackends.control_key(key()),
                 owner(),
                 v["boot"],
                 v["sealed"]
               )

      assert {:error, :unsealable} = LocusBackends.open(key, owner(), v["boot"], "not-sealed")
    end

    test "every accepted header verifies as its kind to its fields and body hash" do
      for %{"kind" => kind, "header" => header, "fields" => fields, "body_hash" => hash} <-
            @vectors["header_parse"]["accepted"] do
        expected = atom_keys(fields)

        assert {:ok, ^expected, ^hash} =
                 LocusBackends.verify_header(
                   String.to_existing_atom(kind),
                   key(),
                   header,
                   fields["ts"]
                 ),
               header
      end
    end

    test "every malformed header is refused as its kind" do
      for %{"kind" => kind, "header" => header} <- @vectors["header_parse"]["malformed"] do
        assert {:error, :malformed} =
                 LocusBackends.verify_header(
                   String.to_existing_atom(kind),
                   key(),
                   header,
                   0
                 ),
               inspect(header)
      end
    end

    test "every header at another version is refused as unknown_version before it is read" do
      assert @vectors["header_parse"]["unknown_version"] != []

      for %{"kind" => kind, "header" => header} <- @vectors["header_parse"]["unknown_version"] do
        assert {:error, :unknown_version} =
                 LocusBackends.verify_header(
                   String.to_existing_atom(kind),
                   :binary.copy(<<7>>, 32),
                   header,
                   0
                 )
      end
    end

    test "every valid field is accepted and every invalid field is refused" do
      invoke = Map.merge(owner(), %{boot: "bb", ts: 1, nonce: "n"})

      for %{"field" => field, "value" => value} <- @vectors["valid_fields"] do
        name = String.to_existing_atom(field)

        assert {:ok, _canonical} =
                 LocusBackends.canonical(:invoke, Map.put(invoke, name, value), "{}")
      end

      for %{"field" => field, "value" => value} <- @vectors["invalid_fields"] do
        name = String.to_existing_atom(field)

        assert {:error, {:invalid_field, ^name}} =
                 LocusBackends.canonical(:invoke, Map.put(invoke, name, value), "{}")
      end
    end

    test "every invalid message is refused with its error, answered with its refusal, and described" do
      for %{"name" => name, "body" => body, "error" => error, "refusal" => refusal} <-
            @vectors["invalid_messages"] do
        assert {:error, err} = read_message(body), name
        assert Atom.to_string(tag(err)) == error, "#{name}: #{inspect(err)}"
        assert Atom.to_string(LocusBackends.code(LocusBackends.refusal_for(err))) == refusal, name
        assert is_binary(LocusBackends.describe(err))
      end

      names = Enum.map(@vectors["invalid_messages"], & &1["name"])

      for name <- ~w(wrong_version no_version unknown_type bad_owner_ref too_many_owners
                     oversize_lease oversize_idle bad_program_definition vault_command
                     env_name_form reserved_env_name scratch_disk_bound open_sign_in_mode
                     program_login_command open_run_with_size open_terminal_without_cols
                     input_not_base64 input_unpadded input_too_large resize_zero_rows
                     open_bad_home_id open_bad_lifetime open_without_lifetime recv_wait_too_long send_line_with_newline
                     home_without_id remove_disk_without_athanor remove_disk_naming_home) do
        assert name in names, name
      end
    end

    test "every rejected header is refused at its instant, one-step and header-first" do
      for %{
            "name" => name,
            "kind" => kind,
            "header" => header,
            "body" => body,
            "now" => now,
            "refusal" => refusal
          } <- @vectors["auth_rejected"] do
        # The names are spelled here, so no atom is made from the vector. The
        # module exposes no roster of these kinds or auth refusals (its `kind`
        # and `auth_refusal` types), and an unknown name raises.
        kind =
          case kind do
            "control" -> :control
            "invoke" -> :invoke
          end

        expected =
          case refusal do
            "unknown_version" -> :unknown_version
            "malformed" -> :malformed
            "outside_window" -> :outside_window
            "bad_mac" -> :bad_mac
          end

        assert {:error, ^expected} = LocusBackends.verify(kind, key(), header, body, now), name

        case LocusBackends.verify_header(kind, key(), header, now) do
          {:ok, _fields, hash} ->
            assert name == "tampered_body"
            assert {:error, :bad_mac} = LocusBackends.verify_body(kind, hash, body)

          {:error, why} ->
            assert why == expected, name
        end
      end

      names = Enum.map(@vectors["auth_rejected"], & &1["name"])
      assert "builds_label" in names and "builds_key" in names
    end

    test "every fence vector is a sequence of signed messages refused with a code of the roster" do
      fences = @vectors["fence_rejected"]
      refusals = Map.new(@vectors["refusals"], &{&1["code"], &1})

      for code <- ~w(stale_boot stale_control stale_epoch epoch_ahead conflict lapsed
                     unknown_owner replay capacity unavailable too_many_owners
                     status_too_large nonce_cache_full) do
        assert code in Enum.map(fences, & &1["refusal"]), code
      end

      for %{"name" => name, "sequence" => sequence, "refusal" => refusal} = vector <- fences do
        assert vector |> Map.keys() |> Kernel.--(["given"]) |> Enum.sort() ==
                 ~w(name refusal sequence),
               name

        # The refusal is the roster's, at its status, as its body. It is found among the module's
        # classes by name, so no atom is made from the vector.
        code = Enum.find(LocusBackends.classes(), &(Atom.to_string(&1) == refusal))
        assert code, name
        assert LocusBackends.status(code) == refusals[refusal]["status"], name
        given = vector["given"] || %{}

        # A session the pool found no room for is refused carrying what holds it.
        expected =
          case given do
            %{"room" => held} ->
              {:ok, held} = Prima.LocusPool.read_held(held)
              {:capacity, held}

            _ ->
              code
          end

        assert LocusBackends.encode_refusal(expected) ==
                 if(given["room"],
                   do: @vectors["capacity_held"]["body"],
                   else: refusals[refusal]["body"]
                 ),
               name

        messages = Enum.filter(sequence, &Map.has_key?(&1, "route"))
        refused = Enum.find(messages, & &1["hold"]) || List.last(messages)
        assert is_boolean(refused["read_body"]), name

        for step <- sequence -- messages do
          assert [{"advance_ms", ms}] = Map.to_list(step), name
          assert ms > 0, name
        end

        # Each message is signed as its route's kind, at its instant, over
        # its body.
        for message <- messages do
          {kind, route} =
            case message["route"] do
              "control" -> {:control, LocusBackends.route(:control)}
              "session" -> {:invoke, LocusBackends.route(:session)}
              "close" -> {:invoke, LocusBackends.route(:close)}
            end

          assert @vectors["routes"][message["route"]] == route

          assert {:ok, fields, body_hash} =
                   LocusBackends.verify_header(kind, key(), message["header"], message["now"]),
                 name

          assert fields.ts == message["now"], name
          assert body_hash == Prima.Digest.sha256_hex(message["body"]), name

          # Every body but a refused one is a message of its route's, read
          # strictly.
          if message != refused do
            assert {:ok, _message} =
                     (case message["route"] do
                        "control" -> LocusBackends.read_control(message["body"])
                        "session" -> LocusBackends.read_session(message["body"])
                        "close" -> LocusBackends.read_close(message["body"])
                      end),
                   name
          end

          if message != refused,
            do: assert(message["status"] in [200, LocusBackends.status(:lapsed)], name)
        end
      end
    end

    test "every refusal is answered at its status as its body, and reads back" do
      assert Enum.map(@vectors["refusals"], & &1["code"]) ==
               Enum.map(LocusBackends.classes(), &Atom.to_string/1)

      for %{"code" => code, "status" => status, "body" => body} <- @vectors["refusals"] do
        code = String.to_existing_atom(code)
        assert LocusBackends.status(code) == status
        assert LocusBackends.encode_refusal(code) == body
        assert {:ok, ^code} = LocusBackends.read_refusal(body)
      end
    end

    test "a capacity for room carries what holds the pool, read strictly, and no other code carries it" do
      v = @vectors["capacity_held"]
      {:ok, held} = Prima.LocusPool.read_held(v["held"])

      assert LocusBackends.encode_refusal({:capacity, held}) == v["body"]
      assert LocusBackends.read_refusal(v["body"]) == {:ok, {:capacity, held}}
      assert LocusBackends.status({:capacity, held}) == 409
      assert LocusBackends.code({:capacity, held}) == :capacity

      for %{"body" => body, "error" => error} <- v["invalid"] do
        assert {:error, {kind, "held"}} = LocusBackends.read_refusal(body), body
        assert Atom.to_string(kind) == error, body
      end

      for code <- ~w(stale_boot stale_control stale_epoch epoch_ahead replay) do
        assert code in Enum.map(@vectors["refusals"], & &1["code"])
      end
    end

    test "the masking rule turns the input into the output" do
      m = @vectors["masking"]
      assert LocusBackends.mask(m["input"], m["secrets"]) == m["output"]
    end

    test "a terminal's output is masked as a stream: each chunk releases what the vectors say" do
      m = @vectors["masking_stream"]

      {released, masker} =
        Enum.map_reduce(m["chunks"], LocusBackends.masker(m["secrets"]), fn chunk, masker ->
          LocusBackends.mask_chunk(masker, chunk)
        end)

      assert released == m["released"]
      assert LocusBackends.mask_end(masker) == m["end"]
    end

    test "an output answers chunks in rising sequence, each within the chunk bound, as base64" do
      {:ok, answer} = LocusBackends.read_session_answer(:output, @vectors["output"]["answer"])
      [first, second] = answer.chunks

      # Raw bytes, not text: what a terminal writes need not be UTF-8.
      refute String.valid?(second.bytes)

      assert {:error, {:invalid_field, "chunks[1].seq"}} =
               LocusBackends.encode_session_answer(:output, %{answer | chunks: [second, first]})

      long = %{first | bytes: :binary.copy("x", LocusBackends.max_chunk_bytes() + 1)}

      assert {:error, {:invalid_field, "chunks[0].bytes"}} =
               LocusBackends.encode_session_answer(:output, %{answer | chunks: [long]})

      assert {:error, {:invalid_field, "chunks[0].bytes"}} =
               LocusBackends.encode_session_answer(:output, %{
                 answer
                 | chunks: [%{first | bytes: ""}]
               })

      body = @vectors["output"]["answer_ended"]

      assert {:ok, %{running: false, exit_code: 0, chunks: []} = ended} =
               LocusBackends.read_session_answer(:output, body)

      assert {:ok, ^body} = LocusBackends.encode_session_answer(:output, ended)

      assert {:error, {:invalid_field, "exit_code"}} =
               LocusBackends.encode_session_answer(:output, %{ended | running: true})
    end

    test "a lifetime carries its boot's tag, and is of that boot alone" do
      %{"boot" => boot, "random_hex" => random, "text" => text} = @vectors["lifetime"]

      assert LocusBackends.new_lifetime(boot, Base.decode16!(random, case: :lower)) == text
      assert LocusBackends.lifetime?(text)
      assert LocusBackends.lifetime_of?(text, boot)
      refute LocusBackends.lifetime_of?(text, boot <> "0")
      refute LocusBackends.lifetime_of?(text, nil)
      refute LocusBackends.new_lifetime(boot, <<2::128>>) == text

      dated = "lt_1789305279602_" <> random

      for bad <- [nil, "lt_soon", dated, String.upcase(text), text <> "\n"],
          do: refute(LocusBackends.lifetime?(bad), inspect(bad))
    end

    test "each mode takes its own messages beside open" do
      assert LocusBackends.modes() == [:run, :terminal]
      assert LocusBackends.mode_types(:run) == [:send, :recv]
      assert LocusBackends.mode_types(:terminal) == [:input, :output, :resize]
    end
  end

  describe "beyond the vectors" do
    test "header-first verification refuses exactly what one-step verification refuses" do
      v = @vectors["status"]
      hash = Prima.Digest.sha256_hex(v["body"])
      fields = atom_keys(v["fields"])

      assert {:ok, ^fields, ^hash} =
               LocusBackends.verify_header(:control, key(), v["header"], v["ts"])

      assert :ok = LocusBackends.verify_body(:control, hash, v["body"])
      assert {:error, :bad_mac} = LocusBackends.verify_body(:control, hash, v["body"] <> " ")

      i = @vectors["open"]

      {:ok, _fields, ihash} =
        LocusBackends.verify_header(:invoke, key(), i["header"], i["fields"]["ts"])

      assert :ok = LocusBackends.verify_body(:invoke, ihash, i["body"])
    end

    test "neither kind verifies as the other, nor under the builds key" do
      c = @vectors["status"]
      i = @vectors["open"]
      builds_key = unhex(@vectors["builds_key_hex"])

      assert {:error, :malformed} =
               LocusBackends.verify(:invoke, key(), c["header"], c["body"], c["ts"])

      assert {:error, :bad_mac} =
               LocusBackends.verify(:control, builds_key, c["header"], c["body"], c["ts"])

      assert {:error, :bad_mac} =
               LocusBackends.verify(
                 :invoke,
                 builds_key,
                 i["header"],
                 i["body"],
                 i["fields"]["ts"]
               )
    end

    test "a control body and a status answer are bounded before they are parsed" do
      max = LocusBackends.max_control_bytes()
      big = :binary.copy(" ", max + 1)

      assert {:error, {:too_large, :control, bytes, ^max}} = LocusBackends.read_control(big)
      assert bytes == max + 1
      assert :too_large = LocusBackends.refusal_for({:too_large, :control, bytes, max})
      assert LocusBackends.status(:too_large) == 413

      status_max = LocusBackends.max_status_answer_bytes()

      assert {:error, {:too_large, :status_answer, _bytes, ^status_max}} =
               LocusBackends.read_answer(:status, :binary.copy(" ", status_max + 1))

      assert :status_too_large =
               LocusBackends.refusal_for({:too_large, :status_answer, status_max + 1, status_max})
    end

    test "a status answer the encoder would send past its bound is refused whole" do
      {:ok, answer} = LocusBackends.read_answer(:status, @vectors["status"]["answer"])
      [owner] = answer.owners
      [program] = owner.programs
      tail = String.duplicate("x", LocusBackends.stderr_tail_bytes())

      programs =
        for i <- 1..LocusBackends.max_programs(),
            do: %{program | name: "b#{i}", stderr_tail: tail}

      owner = %{owner | programs: programs}

      assert {:error, {:too_large, :status_answer, _bytes, _max}} =
               LocusBackends.encode_answer(:status, %{owners: [owner]})
    end

    test "a body at another version is refused before its type is read, and maps to the version refusal" do
      assert {:error, {:version, 1}} = LocusBackends.read_control(~s({"version":1,"type":"nope"}))
      assert {:error, {:version, nil}} = LocusBackends.read_control(~s({"type":"hello"}))
      assert {:error, {:version, 1}} = LocusBackends.read_session(~s({"version":1,"type":"open"}))
      assert {:protocol_mismatch, 9, 2} = LocusBackends.refusal_for({:version, 2})
      assert {:protocol_mismatch, 9, nil} = LocusBackends.refusal_for({:version, "9"})

      assert LocusBackends.encode_refusal({:protocol_mismatch, 9, 2}) ==
               ~s({"error":"version","version":9})

      assert LocusBackends.status({:protocol_mismatch, 5, nil}) == 409

      assert {:error, {:version, 1}} =
               LocusBackends.read_answer(
                 :hello,
                 ~s({"version":1,"boot":"bb","pool":{"size":1,"free":1}})
               )
    end

    test "an answer that is not of its type's shape is refused" do
      assert {:error, {:unknown_field, "released"}} =
               LocusBackends.read_answer(:sync, @vectors["release"]["answer"])

      assert {:error, {:invalid_field, "owners[0].state"}} =
               @vectors["status"]["answer"]
               |> Jason.decode!()
               |> put_in(["owners", Access.at(0), "state"], "gone")
               |> Jason.encode!()
               |> then(&LocusBackends.read_answer(:status, &1))
    end

    test "the encoder refuses what the reader refuses" do
      {:ok, message} = LocusBackends.read_control(@vectors["sync"]["body"])

      assert {:error, {:out_of_range, "lease_ms", _, _}} =
               LocusBackends.encode_control(%{
                 message
                 | lease_ms: LocusBackends.max_lease_ms() + 1
               })

      assert {:error, {:unknown_field, "extra"}} =
               LocusBackends.encode_control(Map.put(message, :extra, 1))
    end

    test "a kept program's report names its stderr's length and never its text" do
      body = @vectors["status"]["answer_kept"]

      assert {:ok, %{owners: [%{programs: [kept]}]} = answer} =
               LocusBackends.read_answer(:status, body)

      assert %{home: :kept, stderr_bytes: 26, stderr_tail: nil} = kept
      assert {:ok, ^body} = LocusBackends.encode_answer(:status, answer)

      [owner] = answer.owners
      with_tail = %{owner | programs: [%{kept | stderr_tail: "a secret line"}]}

      assert {:error, {:unknown_field, "owners[0].programs[0].stderr_tail"}} =
               LocusBackends.encode_answer(:status, %{owners: [with_tail]})

      {:ok, %{owners: [%{programs: [scratch]} = scratch_owner]}} =
        LocusBackends.read_answer(:status, @vectors["status"]["answer"])

      assert %{home: :scratch, stderr_bytes: nil} = scratch
      counted = %{scratch_owner | programs: [%{scratch | stderr_bytes: 3}]}

      assert {:error, {:unknown_field, "owners[0].programs[0].stderr_bytes"}} =
               LocusBackends.encode_answer(:status, %{owners: [counted]})
    end

    test "a hello and a status carry no memory: the pool alone admits a session" do
      for {type, body} <- [
            {:hello, @vectors["hello"]["answer"]},
            {:status, @vectors["status"]["answer"]}
          ] do
        assert {:ok, answer} = LocusBackends.read_answer(type, body)
        refute Map.has_key?(answer, :memory)

        memory = %{"budget_bytes" => 1, "used_bytes" => 0}

        assert {:error, {:unknown_field, "memory"}} =
                 body
                 |> Jason.decode!()
                 |> Map.put("memory", memory)
                 |> Jason.encode!()
                 |> then(&LocusBackends.read_answer(type, &1))

        assert {:error, {:unknown_field, "memory"}} =
                 LocusBackends.encode_answer(type, Map.put(answer, :memory, memory))
      end
    end

    test "a sync may name its athanor's ceiling, a positive count of bytes, and omits it when it has none" do
      {:ok, sync} = LocusBackends.read_control(@vectors["sync"]["body"])
      assert sync.athanor_memory_bytes == 1_073_741_824

      assert {:ok, body} = LocusBackends.encode_control(%{sync | athanor_memory_bytes: nil})
      refute body =~ "athanor_memory_bytes"
      assert {:ok, %{athanor_memory_bytes: nil}} = LocusBackends.read_control(body)

      for value <- [0, -1, "1G", 1.5] do
        assert {:error, {:invalid_field, "athanor_memory_bytes"}} =
                 LocusBackends.encode_control(%{sync | athanor_memory_bytes: value})
      end
    end

    test "a sync's program names no memory bound: one that does is refused, written or read" do
      {:ok, %{programs: [program]} = sync} = LocusBackends.read_control(@vectors["sync"]["body"])
      refute Map.has_key?(program, :memory_bytes)

      named = %{sync | programs: [Map.put(program, :memory_bytes, 268_435_456)]}

      assert {:error, {:unknown_field, "programs[0].memory_bytes"}} =
               LocusBackends.encode_control(named)

      body =
        @vectors["sync"]["body"]
        |> Jason.decode!()
        |> update_in(["programs", Access.at(0)], &Map.put(&1, "memory_bytes", 268_435_456))
        |> Jason.encode!()

      assert {:error, {:unknown_field, "programs[0].memory_bytes"}} =
               LocusBackends.read_control(body)
    end

    test "the buffer is bounded by lines as well as bytes, each line charged its framing" do
      assert LocusBackends.max_buffer_lines() == @vectors["bounds"]["max_buffer_lines"]
      assert LocusBackends.line_charge_bytes() == @vectors["bounds"]["line_charge_bytes"]
      assert LocusBackends.line_charge_bytes() > 0
    end

    test "a terminal open names its size and a run open none, and a disk bound is a kept home's alone" do
      {:ok, open} = LocusBackends.read_session(@vectors["open"]["body"])
      {:ok, terminal} = LocusBackends.read_session(@vectors["open_terminal"]["body"])

      assert %{mode: :terminal, rows: 40, cols: 120, argv: ["auth", "login"]} = terminal

      # A resize names the size alone, under the same bound.
      assert {:ok, %{type: :resize, rows: 50, cols: 132}} =
               LocusBackends.read_session(@vectors["resize"]["body"])

      assert %{mode: :run, rows: nil, cols: nil} = open

      assert {:error, {:unknown_field, "rows"}} =
               LocusBackends.encode_session(%{open | rows: 40, cols: 120})

      assert {:error, {:missing_field, "rows"}} =
               LocusBackends.encode_session(%{terminal | rows: nil})

      max = LocusBackends.max_pty_size()

      assert {:ok, _body} = LocusBackends.encode_session(%{terminal | rows: max, cols: 1})

      assert {:error, {:invalid_field, "cols"}} =
               LocusBackends.encode_session(%{terminal | cols: max + 1})

      {:ok, sync} = LocusBackends.read_control(@vectors["sync"]["body"])
      [program] = sync.programs

      assert {:ok, _body} =
               LocusBackends.encode_control(%{
                 sync
                 | programs: [%{program | home: :kept, home_max_bytes: 1_048_576}]
               })

      assert {:error, {:invalid_field, "programs[0].home_max_bytes"}} =
               LocusBackends.encode_control(%{
                 sync
                 | programs: [%{program | home_max_bytes: 1_048_576}]
               })
    end

    test "a program's hosts are carried under the keeper's rule, and a refusal for them reads back" do
      # The accepted sync names them, and writes back to its own bytes.
      {:ok, sync} = LocusBackends.read_control(@vectors["sync"]["body"])
      [program] = sync.programs
      assert program.hosts == ["api.example.com", "registry.npmjs.org"]
      assert {:ok, @vectors["sync"]["body"]} == LocusBackends.encode_control(sync)

      unlisted = %{sync | programs: [%{program | hosts: nil}]}
      assert {:ok, body} = LocusBackends.encode_control(unlisted)
      refute body =~ "hosts"

      for hosts <- [[], ["*.example.com"], ["api.example.com:443"], ["a.example", "a.example"]] do
        refute Prima.KeeperProtocol.valid_hosts?(hosts)

        assert {:error, {:invalid_field, "programs[0].hosts"}} =
                 LocusBackends.encode_control(%{sync | programs: [%{program | hosts: hosts}]})
      end

      for code <- [:hosts_unresolved, :guard_unavailable] do
        assert {:ok, ^code} =
                 code |> LocusBackends.encode_refusal() |> LocusBackends.read_refusal()
      end
    end

    test "a credential split anywhere across two chunks of a terminal's output never passes" do
      secret = "ghp_0123456789abcdefghij"
      text = "before " <> secret <> " after, and Bearer " <> secret <> "\r\n"

      for cut <- 0..byte_size(text), cut2 <- [cut, div(cut + byte_size(text), 2)] do
        between = cut2 - cut
        <<a::binary-size(^cut), rest::binary>> = text
        <<b::binary-size(^between), c::binary>> = rest

        {released, masker} =
          Enum.map_reduce([a, b, c], LocusBackends.masker(["Bearer " <> secret]), fn chunk, m ->
            LocusBackends.mask_chunk(m, chunk)
          end)

        output = IO.iodata_to_binary([released, LocusBackends.mask_end(masker)])
        assert output == "before [REDACTED] after, and [REDACTED]\r\n", "cut at #{cut}, #{cut2}"
      end

      # Nothing to mask: every byte passes at once, none held.
      assert {"sk-", masker} = LocusBackends.mask_chunk(LocusBackends.masker([]), "sk-")
      assert LocusBackends.mask_end(masker) == ""

      # A value's beginning held when the output ends is never released in part.
      {"key: ", masker} = LocusBackends.mask_chunk(LocusBackends.masker([secret]), "key: ghp_01")
      assert LocusBackends.mask_end(masker) == "[REDACTED]"
    end

    test "masking leaves every value alone when there is nothing to mask" do
      value = %{"a" => ["short", 1, nil]}
      assert LocusBackends.mask(value, []) == value
      assert LocusBackends.mask(value, ["short"]) == value
    end
  end
end
