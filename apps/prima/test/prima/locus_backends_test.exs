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
      {:ok, %{"type" => type}}
      when type in ~w(open send recv input output resize packs_hold packs_put) ->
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

  describe "the service run from outside, as the sequence sections give it" do
    # The cases of the three sections a service run from outside is given
    # in, each read by name.
    @sequence_cases @vectors["listener"] ++
                      @vectors["control_sequences"] ++ @vectors["session_sequences"]
    @step_kinds ~w(advance_ms process keeper_answers answer_of keeper_saw answer_room)

    # The refusals an owner or the service decides before a body is read,
    # and those the codec alone decides.
    @before_body_by_owner ~w(stale_boot stale_control unknown_owner stale_epoch epoch_ahead lapsed replay nonce_cache_full)a
    @codec_only ~w(version too_large too_many_owners unauthorized)a
    @given_keys ~w(boot session_ids keyless nonces_held keeper answer_room)

    # The text of a body as a step gives it: its text, or a character
    # repeated.
    defp body_text(%{"repeat" => char, "bytes" => n}), do: String.duplicate(char, n)
    defp body_text(text) when is_binary(text), do: text

    defp route_kind("control"), do: :control
    defp route_kind(route) when route in ["session", "close"], do: :invoke
    defp route_kind(_route), do: nil

    defp message_type(body) do
      case Jason.decode(body) do
        {:ok, %{"type" => type}} when is_binary(type) -> type
        _ -> nil
      end
    end

    test "every case names its steps, and its requests rise in time with the service's clock" do
      for c <- @sequence_cases do
        assert c |> Map.keys() |> Kernel.--(~w(given keeper_saw)) |> Enum.sort() ==
                 ~w(name steps why),
               c["name"]

        assert Map.keys(c["given"] || %{}) -- @given_keys == [], c["name"]

        # An answer awaited is one sent, not answered yet, and answered later.
        {_clock, _ids, answered, awaited} =
          Enum.reduce(c["steps"], {0, MapSet.new(), MapSet.new(), MapSet.new()}, fn step,
                                                                                    {clock, ids,
                                                                                     answered,
                                                                                     awaited} ->
            case step do
              %{"route" => _, "now" => now} ->
                assert now >= clock, "#{c["name"]}: a request before the service's clock"
                assert step["method"] in [nil, "POST", "GET"], c["name"]
                {now, if(id = step["id"], do: MapSet.put(ids, id), else: ids), answered, awaited}

              %{"advance_ms" => ms} ->
                assert ms > 0, c["name"]
                {clock + ms, ids, answered, awaited}

              %{"answer_of" => id} ->
                assert id in ids, "#{c["name"]}: the answer of #{id}, which was not sent"
                {clock, ids, MapSet.put(answered, id), awaited}

              %{"awaiting" => id} ->
                assert id in ids and id not in answered,
                       "#{c["name"]}: awaiting #{id}, which was not sent or is answered"

                {clock, ids, answered, MapSet.put(awaited, id)}

              other ->
                assert [kind] = Map.keys(other) -- ["session", "answer"], c["name"]
                assert kind in @step_kinds, c["name"]
                assert is_map_key(other, "answer") == (kind == "keeper_answers"), c["name"]
                {clock, ids, answered, awaited}
            end
          end)

        assert MapSet.subset?(awaited, answered), "#{c["name"]}: an awaited answer never comes"
      end

      names = for c <- @sequence_cases, do: c["name"]
      assert names == Enum.uniq(names)
    end

    test "every request is signed at its now as its route's kind, and its body and answer are the codec's" do
      requests =
        for c <- @sequence_cases,
            step <- c["steps"],
            is_map_key(step, "route"),
            do: {c, step}

      answers =
        for c <- @sequence_cases,
            step <- c["steps"],
            is_map_key(step, "answer_of"),
            into: %{},
            do: {{c["name"], step["answer_of"]}, step}

      assert length(requests) > 150

      for {c, step} <- requests do
        name = c["name"]
        answer = step["answer"] || answers[{name, step["id"]}]["answer"]
        status = step["status"] || answers[{name, step["id"]}]["status"]
        body = body_text(step["body"])

        code =
          if status == 200, do: :ok, else: code_of(elem(LocusBackends.read_refusal(answer), 1))

        # What the codec alone decides of this request: its route, its one
        # header, its bound, its body's hash and its body; nil where an owner
        # or the keeper decides, which K2 runs.
        case codec_decides(c, step, body, code) do
          nil ->
            :ok

          :read ->
            refute code in @codec_only, "#{name}: a body the codec reads is answered #{code}"

          decided ->
            assert decided == code, "#{name}: the codec decides #{decided}, the step #{code}"
        end

        if status == 200 do
          read =
            case step["route"] do
              "control" -> LocusBackends.read_control(body)
              "session" -> LocusBackends.read_session(body)
              "close" -> LocusBackends.read_close(body)
              "health" -> LocusBackends.read_health(body)
            end

          assert match?({:ok, _}, read) or read == :ok, name
          assert answer_reads(step["route"], body, answer), "#{name}: #{answer}"
        else
          {:ok, code} = LocusBackends.read_refusal(answer)
          assert LocusBackends.status(code) == status, name
          assert answer == LocusBackends.encode_refusal(refusal_of(code, answer)), name
        end
      end
    end

    defp code_of({:capacity, _held}), do: :capacity
    defp code_of(code), do: code

    # What the codec alone decides of a request: :ok for health it reads, a
    # refusal for its route, its one header, its bound, its body's hash or
    # its body, :read for a body it reads and leaves to an owner or the
    # keeper, and nil where the step's answer is one an owner decides
    # before the body is read.
    defp codec_decides(c, step, body, code) do
      route = step["route"]
      auth = for [h, value] <- step["headers"], String.downcase(h) == "x-cyfr-auth", do: value
      bytes = Map.get(step, "declared", byte_size(body))

      verified =
        length(auth) == 1 &&
          LocusBackends.verify_header(route_kind(route), key(), hd(auth), step["now"])

      cond do
        (step["method"] || "POST") != "POST" or route == nil ->
          :bad_request

        length(auth) > 1 ->
          :unauthorized

        route == "health" and bytes > 4_096 ->
          :too_large

        route == "health" ->
          with({:error, _} = r <- LocusBackends.read_health(body), do: refused_read(r))

        (c["given"] || %{})["keyless"] == true or not match?({:ok, _, _}, verified) ->
          :unauthorized

        code in @before_body_by_owner ->
          nil

        bytes >
            if(route == "session",
              do: LocusBackends.max_session_bytes(),
              else: LocusBackends.max_control_bytes()
            ) ->
          :too_large

        elem(verified, 2) != Prima.Digest.sha256_hex(body) ->
          :unauthorized

        true ->
          read_body(route, body)
      end
    end

    defp read_body(route, body) do
      read =
        case route do
          "control" -> LocusBackends.read_control(body)
          "session" -> LocusBackends.read_session(body)
          "close" -> LocusBackends.read_close(body)
        end

      case read do
        {:error, _} = refused -> refused_read(refused)
        {:ok, _} -> :read
      end
    end

    defp refused_read({:error, err}), do: LocusBackends.code(LocusBackends.refusal_for(err))

    test "an owner a session message reaches past its owner's check is live at that instant, and a lapsed one is not" do
      for c <- @sequence_cases, !(c["given"] || %{})["keyless"] do
        Enum.reduce(c["steps"], %{}, fn step, deadlines ->
          case step do
            %{"route" => "control", "status" => 200, "body" => body} = s ->
              {:ok, fields, _} =
                LocusBackends.verify_header(
                  :control,
                  key(),
                  hd(for [_, v] <- s["headers"], do: v),
                  s["now"]
                )

              leases(deadlines, LocusBackends.read_control(body), s, fields.generation)

            %{"route" => "session"} = s ->
              owner_live(c, s, deadlines)
              deadlines

            _other ->
              deadlines
          end
        end)
      end
    end

    defp leases(deadlines, {:ok, %{type: :sync} = m}, s, g),
      do: Map.put(deadlines, {m.owner.athanor, m.owner.server, g, m.e}, s["now"] + m.lease_ms)

    defp leases(deadlines, {:ok, %{type: :renew, lease_ms: ms}}, s, g) do
      {:ok, %{renewed: renewed}} = LocusBackends.read_answer(:renew, s["answer"])

      Enum.reduce(
        renewed,
        deadlines,
        &Map.put(&2, {&1.athanor, &1.server, g, &1.e}, s["now"] + ms)
      )
    end

    defp leases(deadlines, _other, _s, _g), do: deadlines

    defp owner_live(c, s, deadlines) do
      code =
        if s["status"] in [nil, 200],
          do: :ok,
          else: code_of(elem(LocusBackends.read_refusal(s["answer"]), 1))

      with [header] <- for([h, v] <- s["headers"], String.downcase(h) == "x-cyfr-auth", do: v),
           {:ok, f, _} <- LocusBackends.verify_header(:invoke, key(), header, s["now"]),
           false <- code in ~w(unauthorized stale_boot unknown_owner stale_epoch epoch_ahead)a do
        deadline = deadlines[{f.athanor, f.server, f.generation, f.epoch}]
        assert deadline, "#{c["name"]}: a session message of an owner no sync admitted"

        if code == :lapsed,
          do:
            assert(
              s["now"] >= deadline,
              "#{c["name"]}: lapsed at #{s["now"]}, its lease ends #{deadline}"
            ),
          else:
            assert(
              s["now"] < deadline,
              "#{c["name"]}: answered #{code} at #{s["now"]}, its lease ended #{deadline}"
            )
      end
    end

    defp refusal_of(:capacity, answer) do
      case Jason.decode!(answer) do
        %{"held" => held} -> {:capacity, elem(Prima.LocusPool.read_held(held), 1)}
        _ -> :capacity
      end
    end

    defp refusal_of({:capacity, held}, _answer), do: {:capacity, held}
    defp refusal_of(code, _answer), do: code

    # An answer of 200 is its message type's, read strictly and written
    # back to its own bytes.
    defp answer_reads("health", _body, answer), do: answer == LocusBackends.health_body()

    defp answer_reads("close", _body, answer),
      do:
        {:ok, answer} ==
          LocusBackends.encode_close_answer(elem(LocusBackends.read_close_answer(answer), 1))

    defp answer_reads("control", body, answer) do
      type = String.to_existing_atom(message_type(body))
      {:ok, read} = LocusBackends.read_answer(type, answer)
      {:ok, answer} == LocusBackends.encode_answer(type, read)
    end

    defp answer_reads("session", body, answer) do
      type = String.to_existing_atom(message_type(body))
      {:ok, read} = LocusBackends.read_session_answer(type, answer)
      {:ok, answer} == LocusBackends.encode_session_answer(type, read)
    end

    test "the sequences hold the outcomes the backends role keeps" do
      names =
        for c <- @sequence_cases,
            into: MapSet.new(),
            do: c["name"]

      for name <- ~w(a_disk_removal_retires_its_athanors_owners
                     a_disk_removal_answered_unavailable_still_retires_the_owners
                     a_removal_or_a_home_change_while_an_open_prepares_is_conflict
                     a_status_reports_up_to_its_bound_of_owners
                     a_lost_open_retried_resumes_and_starts_nothing
                     a_close_past_its_wait_keeps_the_place_and_a_retry_closes
                     a_keys_next_lifetime_waits_for_the_last_process
                     a_held_open_waits_one_bound_from_its_arrival
                     five_crashes_of_a_key_fail_it_until_a_new_version
                     refused_spawns_are_no_crash
                     a_relay_lost_is_the_services_ending_and_no_crash
                     a_measure_not_taken_leaves_the_last_standing
                     a_nonce_is_kept_through_its_windows_last_millisecond
                     a_nonce_is_recorded_only_once_its_body_was_the_one_signed) do
        assert name in names, name
      end
    end
  end

  describe "the function sections" do
    defp text_of(%{"repeat" => c, "bytes" => n} = t),
      do: Map.get(t, "text", "") <> String.duplicate(c, n) <> Map.get(t, "last", "")

    defp text_of(%{"repeat_byte" => b, "bytes" => n} = t),
      do: Map.get(t, "text", "") <> :binary.copy(<<b>>, n)

    defp text_of(%{"base64" => b}), do: Base.decode64!(b)
    defp text_of(text) when is_binary(text), do: text

    test "a session's lines are its stdout split, its carriage returns dropped, made text and masked" do
      cases = for c <- @vectors["buffer"], c["kind"] == "lines", do: c
      assert length(cases) >= 10

      for c <- cases do
        written = Enum.map_join(c["writes"], &text_of/1)
        [partial | complete] = written |> String.split("\n") |> Enum.reverse()
        raw = Enum.reverse(complete) ++ if(c["flush"] and partial != "", do: [partial], else: [])
        max = LocusBackends.max_line_bytes()

        # Each line as answered, and whether it is within its bound as
        # written and as answered.
        answered =
          Enum.map(raw, fn line ->
            text =
              line
              |> String.trim_trailing("\r")
              |> String.replace_invalid()
              |> LocusBackends.mask(c["secrets"])

            {text, byte_size(line) <= max and byte_size(text) <= max}
          end)

        {kept, over} = Enum.split_while(answered, &elem(&1, 1))
        killed = over != [] or byte_size(partial) > max
        lines = kept |> Enum.map(&elem(&1, 0)) |> Enum.with_index(1)

        # Every line the buffer keeps is one an answer carries.
        if lines != [] and length(lines) < 64 do
          assert {:ok, _} =
                   LocusBackends.encode_session_answer(:recv, %{
                     lines: Enum.map(lines, fn {text, seq} -> %{seq: seq, text: text} end),
                     dropped: 0,
                     running: true
                   }),
                 c["name"]
        end

        assert c["expect"]["killed"] == killed, c["name"]

        case c["expect"] do
          %{"lines" => want} ->
            assert Enum.map(want, &{text_of(&1["text"]), &1["seq"]}) == lines, c["name"]

          %{"count" => count, "first_seq" => first, "dropped" => dropped, "held" => held} ->
            charges =
              Enum.map(lines, fn {text, _} ->
                byte_size(text) + LocusBackends.line_charge_bytes()
              end)

            {kept_charges, _} = within(Enum.reverse(charges), 0, 0, [])
            assert length(kept_charges) == count, c["name"]
            assert Enum.sum(kept_charges) == held, c["name"]
            assert first == length(lines) - count + 1 and dropped == first - 1, c["name"]
        end
      end
    end

    # The newest charges within both bounds of a buffer, the oldest dropped.
    defp within([], _bytes, _count, kept), do: {kept, nil}

    defp within([charge | rest], bytes, count, kept) do
      if bytes + charge > LocusBackends.max_buffer_bytes() or
           count + 1 > LocusBackends.max_buffer_lines(),
         do: {kept, nil},
         else: within(rest, bytes + charge, count + 1, [charge | kept])
    end

    test "a terminal's bytes are masked as a stream and buffered in chunks of their bound" do
      for c <- @vectors["buffer"], c["kind"] == "chunks" do
        {released, masker} =
          Enum.map_reduce(c["writes"], LocusBackends.masker(c["secrets"]), fn w, m ->
            LocusBackends.mask_chunk(m, text_of(w))
          end)

        released = if c["end"], do: released ++ [LocusBackends.mask_end(masker)], else: released

        chunks =
          released
          |> Enum.flat_map(&chunked/1)
          |> Enum.with_index(1)

        assert Enum.map(c["expect"]["chunks"], &{text_of(&1["bytes"]), &1["seq"]}) == chunks,
               c["name"]
      end
    end

    defp chunked(""), do: []

    defp chunked(bytes) do
      max = LocusBackends.max_chunk_bytes()

      case bytes do
        <<chunk::binary-size(^max), rest::binary>> -> [chunk | chunked(rest)]
        _short -> [bytes]
      end
    end

    # A session's entries as the text frames and bounds them: each line as
    # answered, or each chunk, with its number, its charge and its cost.
    defp entries_of(c) do
      written = Enum.map_join(c["writes"], &text_of/1)

      entries =
        if c["mode"] == "terminal" do
          for chunk <- chunked(written), do: {chunk, byte_size(Base.encode64(chunk)) + 32}
        else
          written
          |> String.split("\n")
          |> Enum.drop(-1)
          |> Enum.map(&(&1 |> String.trim_trailing("\r") |> String.replace_invalid()))
          |> Enum.map(&{&1, byte_size(Jason.encode!(&1)) + 32})
        end

      numbered = Enum.with_index(entries, 1)

      charges =
        Enum.map(numbered, fn {{data, _}, _} ->
          byte_size(data) + LocusBackends.line_charge_bytes()
        end)

      {kept, _} = within(Enum.reverse(charges), 0, 0, [])
      {Enum.take(numbered, -length(kept)), length(numbered) + 1}
    end

    # An answer past after within bound, as the text takes it: the first
    # whatever it costs, then each next whose cost fits with those before.
    defp take_of({entries, next}, after_seq, bound) do
      past = Enum.filter(entries, fn {_, seq} -> seq > after_seq end)

      {taken, cost} =
        Enum.reduce_while(past, {[], 0}, fn {{data, cost}, seq}, {taken, total} ->
          if taken != [] and total + cost > bound,
            do: {:halt, {taken, total}},
            else: {:cont, {taken ++ [{data, seq}], total + cost}}
        end)

      first =
        case past do
          [{_, seq} | _] -> seq
          [] -> next
        end

      {taken, cost, max(first - after_seq - 1, 0)}
    end

    test "an answer takes the first entry past its after whatever it costs, then what fits, as the text says" do
      cases = for c <- @vectors["buffer"], c["kind"] == "take", do: c
      assert length(cases) >= 4

      for c <- cases do
        entries = entries_of(c)

        # The cases' afters never fall, so the entries an after lets go of
        # are those at or below it.
        for t <- c["takes"] do
          {taken, cost, dropped} = take_of(entries, t["after"], t["bound"])
          want = t["lines"] || t["chunks"]

          assert Enum.map(want, &{text_of(&1["text"] || &1["bytes"]), &1["seq"]}) == taken,
                 c["name"]

          assert {cost, dropped} == {t["cost"], t["dropped"]}, c["name"]

          type = if c["mode"] == "terminal", do: :output, else: :recv
          member = if type == :output, do: :chunks, else: :lines

          items =
            Enum.map(taken, fn {data, seq} ->
              if type == :output, do: %{seq: seq, bytes: data}, else: %{seq: seq, text: data}
            end)

          assert {:ok, _} =
                   LocusBackends.encode_session_answer(type, %{
                     member => items,
                     dropped: dropped,
                     running: true
                   }),
                 c["name"]
        end
      end
    end

    test "past the unread bound a buffer drops its oldest entries, then the stderr it keeps whole" do
      cases = for c <- @vectors["buffer"], c["kind"] == "drop", do: c
      assert length(cases) >= 2

      for c <- cases do
        charges = Enum.map(c["lines"], &(byte_size(&1) + LocusBackends.line_charge_bytes()))
        stderr = byte_size(c["stderr"])

        {left, dropped} =
          Enum.reduce_while(charges, {charges, 0}, fn _, {left, dropped} ->
            if Enum.sum(left) + stderr > c["drop_to"],
              do: {:cont, {tl(left), dropped + 1}},
              else: {:halt, {left, dropped}}
          end)

        kept = if Enum.sum(left) + stderr > c["drop_to"], do: 0, else: stderr
        tail = if kept == 0, do: "", else: LocusBackends.mask(c["stderr"], c["secrets"])
        want = c["expect"]

        assert {length(left), dropped, Enum.sum(left) + kept, kept, tail} ==
                 {want["count"], want["dropped"], want["held"], want["kept_bytes"],
                  want["stderr_tail"]},
               c["name"]
      end
    end

    test "values are masked longest first by their bytes, those of equal length in the order given" do
      assert @vectors["masking_order"] != []

      for c <- @vectors["masking_order"],
          do: assert(LocusBackends.mask(c["input"], c["secrets"]) == c["output"], c["name"])
    end

    test "a stderr tail is masked whole, its cut front left out, then cut to its bound and made text" do
      for c <- @vectors["buffer"], c["kind"] == "tail" do
        # What is kept is what was written since the kept stderr was last
        # dropped, to the two bounds.
        {since, written} =
          Enum.reduce(c["writes"], {"", 0}, fn
            %{"drop_stderr" => true}, {_since, n} -> {"", n}
            w, {since, n} -> {since <> text_of(w), n + byte_size(text_of(w))}
          end)

        keep = LocusBackends.stderr_tail_bytes() + LocusBackends.stderr_tail_slack_bytes()
        kept = binary_part(since, max(byte_size(since) - keep, 0), min(byte_size(since), keep))
        masked = LocusBackends.mask(kept, c["secrets"])

        longest =
          c["secrets"]
          |> Enum.flat_map(&[&1, &1 |> String.split(" ") |> List.last()])
          |> Enum.map(&byte_size/1)
          |> Enum.max(fn -> 0 end)

        # A part of a credential grows by at most ten over eight as masked:
        # every value masked is at least 8 bytes, its marker 10.
        left_out = max(LocusBackends.stderr_tail_slack_bytes(), div(longest * 10 + 7, 8))

        masked =
          if written > byte_size(kept),
            do:
              binary_part(
                masked,
                min(left_out, byte_size(masked)),
                max(byte_size(masked) - left_out, 0)
              ),
            else: masked

        tail_bytes = LocusBackends.stderr_tail_bytes()

        cut =
          binary_part(
            masked,
            max(byte_size(masked) - tail_bytes, 0),
            min(byte_size(masked), tail_bytes)
          )

        want = c["expect"]["stderr_tail"]

        assert String.replace_invalid(cut) ==
                 text_of(want["text"]) <> text_of(want["then"] || "") <> (want["last"] || ""),
               c["name"]

        assert {c["expect"]["stderr_bytes"], c["expect"]["kept_bytes"]} ==
                 {written, byte_size(kept)},
               c["name"]
      end
    end

    test "past the unread bound the holder holding most drops its holding less the excess" do
      for c <- @vectors["buffer"], c["kind"] == "over" do
        holdings = c["holdings"]
        excess = Enum.sum_by(holdings, & &1["bytes"]) - c["bound"]

        want =
          if excess > 0 do
            most = holdings |> Enum.max_by(&{&1["bytes"], &1["holder"] == c["passed_by"]})
            %{"holder" => most["holder"], "to" => max(most["bytes"] - excess, 0)}
          end

        assert c["expect"] == want, c["name"]
      end
    end

    test "a keeper's refusal of a spawn or a place is a backends code, and none is a crash" do
      %{"spawn" => spawn, "place" => place} = @vectors["keeper_refusals"]
      passed = ~w(home_over_cap capacity hosts_unresolved guard_unavailable)

      for %{"keeper_code" => k, "code" => code} <- spawn do
        assert code == if(k in passed, do: k, else: "unavailable"), k
        assert Enum.find(LocusBackends.classes(), &(Atom.to_string(&1) == code)), k
      end

      for %{"keeper_code" => k, "code" => code, "held" => held} <- place do
        assert {code, held} ==
                 if(k == "no_memory", do: {"capacity", true}, else: {"unavailable", false}),
               k
      end

      assert Enum.map(spawn, & &1["keeper_code"]) == Enum.map(place, & &1["keeper_code"])
    end

    test "an open's spawn runs its program's command with its arguments, as the keeper's grammar takes it" do
      for c <- @vectors["spawns"] do
        p = c["program"]
        o = c["open"]
        r = c["request"]

        assert r["argv"] == ["/bin/sh", "-c", p["command"] <> " \"$@\"", "sh" | o["argv"]],
               c["name"]

        assert r["pool"] == "backends" and r["place"] == c["place"], c["name"]

        term =
          if o["mode"] == "terminal" and not is_map_key(c["env"], "TERM"),
            do: %{"TERM" => LocusBackends.terminal_type()},
            else: %{}

        assert r["env"] == Map.merge(c["env"], term), c["name"]

        assert r["pty"] ==
                 ((o["mode"] == "terminal" && %{"rows" => o["rows"], "cols" => o["cols"]}) || nil),
               c["name"]

        assert r["home"] == o["home_id"] and r["home_max_bytes"] == p["home_max_bytes"], c["name"]
        assert r["hosts"] == p["hosts"], c["name"]

        assert r["packs"] == (o["packs"] && %{"athanor" => c["athanor"], "digest" => o["packs"]}),
               c["name"]

        # The keeper's own grammar takes it, its id and attach added.
        request =
          r
          |> Map.merge(%{
            "id" => "1",
            "attach" => %{
              "path" => "/run/locus/attach.sock",
              "token" => String.duplicate("ab", 32)
            }
          })
          |> Map.new(fn {k, v} -> {String.to_existing_atom(k), atomized(k, v)} end)
          |> Map.put(:type, :spawn)

        line = request |> KeeperProtocol.encode() |> IO.iodata_to_binary()

        assert Jason.decode!(line) ==
                 Map.merge(r, %{
                   "v" => KeeperProtocol.version(),
                   "type" => "spawn",
                   "id" => "1",
                   "attach" => request.attach |> Map.new(fn {k, v} -> {to_string(k), v} end)
                 }),
               c["name"]
      end
    end

    defp atomized(k, v) when k in ["attach", "pty", "packs"],
      do: Map.new(v, fn {kk, vv} -> {String.to_existing_atom(kk), vv} end)

    defp atomized(_k, v), do: v

    test "an opened environment names exactly the sync's programs and their variables, and masks every credential" do
      for c <- @vectors["environments"] do
        programs = c["programs"]

        ok =
          case Jason.decode(c["plaintext"]) do
            {:ok, %{} = env} ->
              Enum.sort(Map.keys(env)) == Enum.sort(Enum.map(programs, & &1["name"])) and
                Enum.all?(programs, fn p ->
                  match?(%{}, env[p["name"]]) and
                    Enum.sort(Map.keys(env[p["name"]])) == Enum.sort(p["env_names"]) and
                    Enum.all?(Map.values(env[p["name"]]), &is_binary/1)
                end)

            _ ->
              false
          end

        assert ok == c["ok"], c["name"]

        if ok do
          env = Jason.decode!(c["plaintext"])

          secrets =
            for {_p, block} <- env,
                {name, value} <- block,
                name not in LocusBackends.literal_env_names(),
                do: value

          assert Enum.sort(secrets) == Enum.sort(c["secrets"]), c["name"]
        end
      end
    end

    test "every invalid close is refused with its error and answered with its refusal" do
      assert length(@vectors["invalid_closes"]) >= 8

      for %{"name" => name, "body" => body, "error" => error, "refusal" => refusal} <-
            @vectors["invalid_closes"] do
        assert {:error, err} = LocusBackends.read_close(body), name
        assert Atom.to_string(tag(err)) == error, "#{name}: #{inspect(err)}"
        assert Atom.to_string(LocusBackends.code(LocusBackends.refusal_for(err))) == refusal, name
      end
    end
  end
end
