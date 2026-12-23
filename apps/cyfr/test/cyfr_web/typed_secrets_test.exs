# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.TypedSecretsTest do
  @moduledoc """
  The holder of typed secrets and the serializer that fills it: who opens
  a value and who does not, that it opens once, how long it is held and
  how much, what a crash with one open says, and what a frame is rewritten
  to.
  """

  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias CyfrWeb.LiveSerializer
  alias CyfrWeb.TypedSecrets
  alias Phoenix.LiveView.Socket

  @topic "lv:phx-a"

  defp page(transport \\ self(), id \\ "phx-a"),
    do: %Socket{transport_pid: transport, id: id}

  defp sent(tokens), do: %{"typed_secret" => tokens}
  defp opened(page, params), do: TypedSecrets.open(page, params, &{:opened, &1})

  # A socket of its own, another session's or person's: it lives until the
  # test ends.
  defp another_socket do
    pid = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  describe "a held value" do
    test "opens for the page it was sent to, once" do
      params = sent(%{"value" => TypedSecrets.hold(self(), @topic, "sk-once")})

      assert opened(page(), params) == {:opened, %{"value" => "sk-once"}}
      assert opened(page(), params) == {:error, {:not_arrived, "value"}}
    end

    test "opens nothing for another page of the socket or for another socket, and stays held" do
      params = sent(%{"value" => TypedSecrets.hold(self(), @topic, "sk-mine")})

      assert opened(page(self(), "phx-b"), params) == {:error, {:not_arrived, "value"}}
      assert opened(page(another_socket()), params) == {:error, {:not_arrived, "value"}}
      assert opened(page(), params) == {:opened, %{"value" => "sk-mine"}}
    end

    test "opens off the page's process, for the page named" do
      params = sent(%{"value" => TypedSecrets.hold(self(), @topic, "sk-task")})
      at = TypedSecrets.page(page())

      assert Task.await(Task.async(fn -> opened(at, params) end)) ==
               {:opened, %{"value" => "sk-task"}}
    end

    test "is gone once its time is past" do
      token = TypedSecrets.hold(self(), @topic, "sk-late", 100)

      wait_until(
        fn -> :ets.lookup(TypedSecrets, {self(), @topic, token}) == [] end,
        2_000,
        "the value let go"
      )

      assert opened(page(), sent(%{"value" => token})) == {:error, {:not_arrived, "value"}}
    end

    test "is gone once the holder restarted, and values are held again after" do
      params = sent(%{"value" => TypedSecrets.hold(self(), @topic, "sk-before")})

      :ok = Supervisor.terminate_child(Cyfr.WebSupervisor, TypedSecrets)
      on_exit(fn -> Supervisor.restart_child(Cyfr.WebSupervisor, TypedSecrets) end)

      # With no holder a value is not held, and neither side crashes.
      between = sent(%{"value" => TypedSecrets.hold(self(), @topic, "sk-between")})
      assert opened(page(), between) == {:error, {:not_arrived, "value"}}

      {:ok, _} = Supervisor.restart_child(Cyfr.WebSupervisor, TypedSecrets)
      assert opened(page(), params) == {:error, {:not_arrived, "value"}}

      after_it = sent(%{"value" => TypedSecrets.hold(self(), @topic, "sk-after")})
      assert opened(page(), after_it) == {:opened, %{"value" => "sk-after"}}
    end

    test "past what one socket may hold is not held, and leaves every other socket's room" do
      full = another_socket()
      for n <- 1..16, do: TypedSecrets.hold(full, @topic, "v#{n}")
      over = sent(%{"value" => TypedSecrets.hold(full, @topic, "one more")})
      assert opened(page(full), over) == {:error, {:not_arrived, "value"}}

      large = another_socket()
      big = sent(%{"value" => TypedSecrets.hold(large, @topic, String.duplicate("a", 1_048_577))})
      assert opened(page(large), big) == {:error, {:not_arrived, "value"}}

      mine = sent(%{"value" => TypedSecrets.hold(self(), @topic, "sk-room")})
      assert opened(page(), mine) == {:opened, %{"value" => "sk-room"}}
    end

    test "is in no state, message or status of the process that owns the table" do
      token = TypedSecrets.hold(self(), @topic, "sk-owner")
      owner = Process.whereis(TypedSecrets)
      status = :sys.get_status(owner)

      refute inspect({status, Process.info(owner, [:messages, :dictionary])}, limit: :infinity) =~
               "sk-owner"

      assert opened(page(), sent(%{"value" => token})) == {:opened, %{"value" => "sk-owner"}}
    end
  end

  describe "open/3" do
    test "answers an empty field as empty, and a form with no secret as none" do
      assert opened(page(), sent(%{"value" => ""})) == {:opened, %{"value" => ""}}
      assert opened(page(), %{"name" => "a"}) == {:opened, %{}}
    end

    test "opens no value sent raw, in any shape" do
      for raw <- ["sk-raw", %{"a" => "b"}, ["sk-raw"], nil, 1] do
        assert opened(page(), sent(%{"value" => raw})) == {:error, {:not_arrived, "value"}}
      end

      assert {:error, {:not_arrived, _field}} = opened(page(), sent("sk-raw"))
    end

    test "a crash inside names its kind and its place, and nothing it held" do
      secret = "sk-crash-canary"

      crashes = [
        {"FunctionClauseError", fn %{"value" => v} -> Function.identity(&no_clause/1).(v) end},
        {"MatchError", fn %{"value" => v} -> {:ok, _} = Function.identity({:error, v}) end},
        {"ArgumentError", fn %{"value" => v} -> :erlang.binary_to_integer(v) end},
        {"BadArityError", fn %{"value" => v} -> Function.identity(fn -> :ok end).(v) end},
        {"RuntimeError", fn %{"value" => v} -> raise "no #{v}" end},
        {"throw", fn %{"value" => v} -> throw({:thrown, v}) end},
        {"exit", fn %{"value" => v} -> exit({:left, v}) end}
      ]

      for {was, fun} <- crashes do
        params = sent(%{"value" => TypedSecrets.hold(self(), @topic, secret)})

        {error, stacktrace} =
          try do
            TypedSecrets.open(page(), params, fun)
          catch
            :error, %TypedSecrets.Crash{} = error -> {error, __STACKTRACE__}
          end

        assert Exception.message(error) == "#{was} while a typed secret was open"
        assert [_ | _] = stacktrace

        assert Enum.all?(stacktrace, fn frame ->
                 is_integer(elem(frame, tuple_size(frame) - 2))
               end)

        refute :erlang.term_to_binary({error, stacktrace}) =~ secret
      end
    end
  end

  defp no_clause(:never), do: :ok

  # A socket as anyone has one, signed in or not: connected under the
  # options the endpoint mounts it with, its process the test's, and no
  # page joined.
  describe "a socket nobody signed in on, with no page joined" do
    setup do
      {"/live", module, opts} = List.keyfind(CyfrWeb.Endpoint.__sockets__(), "/live", 0)
      address = Sanctum.private_address(Arca.Test.SuiteBoot.instance())

      {:ok, state} =
        module.connect(%{
          endpoint: CyfrWeb.Endpoint,
          transport: :websocket,
          options: opts[:websocket],
          params: %{"vsn" => "2.0.0"},
          connect_info: %{
            peer_data: %{address: {127, 0, 0, 1}, port: 50_000, ssl_cert: nil},
            x_headers: [{"x-cyfr-ingress", "loopback"}],
            uri: URI.parse(address <> "/live/websocket"),
            session: %{}
          }
        })

      {:ok, state} = module.init(state)

      %{
        send: fn topic, value ->
          payload = form("typed_secret[value]=" <> value)
          frame = Jason.encode!(["1", "2", topic, "event", payload])
          module.handle_in({frame, opcode: :text}, state)
        end
      }
    end

    # What the holder came to keep while `fun` ran, for whatever process:
    # every byte its rows hold in memory, a frame they point into among them.
    defp kept(fun) do
      before = MapSet.new(:ets.tab2list(TypedSecrets))
      fun.()

      for {{_pid, topic, token}, value, _counted} = row <- :ets.tab2list(TypedSecrets),
          row not in before,
          part <- [topic, token, value],
          reduce: 0,
          do: (sum -> sum + :binary.referenced_byte_size(part))
    end

    # Phoenix decodes a frame this large in a process of its own.
    @large 300_000
    @bound 1_048_576

    @tag :capture_log
    test "keeps no more than its bound, however long the topics it names", %{send: send} do
      flood = fn bytes ->
        fn -> for n <- 1..16, do: send.(String.duplicate("t", bytes), "v#{n}") end
      end

      assert kept(flood.(6_000_000)) == 0
      # What a row adds beside the topic and the value is its token.
      assert kept(flood.(@large)) in @large..(@bound + 16 * 43)
      assert kept(flood.(1_000)) in 0..@bound
    end

    @tag :capture_log
    test "keeps no more than its bound, however many large values it sends", %{send: send} do
      assert kept(fn -> for _ <- 1..16, do: send.(@topic, String.duplicate("a", @large)) end) in @large..(@bound +
                                                                                                            16 *
                                                                                                              43)
    end

    @tag :capture_log
    test "keeps a value and not the frame it came in", %{send: send} do
      frame = String.duplicate("a", 100) <> "&pad=" <> String.duplicate("b", 3_000_000)
      assert kept(fn -> send.("lv:phx-a" <> String.duplicate("-", 80), frame) end) in 100..1_000
    end

    test "sends a value too large to be decoded in place, and its page opens it", %{send: send} do
      before = MapSet.new(:ets.tab2list(TypedSecrets))
      value = String.duplicate("a", @large)
      ExUnit.CaptureLog.capture_log(fn -> send.(@topic, value) end)

      assert [{{_pid, @topic, token}, _value, _bytes}] =
               Enum.reject(:ets.tab2list(TypedSecrets), &(&1 in before))

      assert opened(page(), sent(%{"value" => token})) == {:opened, %{"value" => value}}
    end
  end

  describe "a frame" do
    defp decoded(payload, event \\ "event") do
      frame = Jason.encode!(["1", "2", @topic, event, payload])
      LiveSerializer.decode!(frame, opcode: :text)
    end

    defp form(value, meta \\ %{}),
      do: %{"type" => "form", "event" => "create", "value" => value, "meta" => meta}

    test "of a submit carries a token for a marked field, and every other pair as it came" do
      value = "name=a+b%26c&typed_secret%5Bvalue%5D=sk%2Bone%20two&hosts[]=x&hosts[]=y&blank="

      %{payload: %{"value" => rewritten} = payload} = decoded(form(value))

      assert Map.delete(payload, "value") == Map.delete(form(value), "value")
      # The value whole: a token is random text, and may hold any two letters.
      refute rewritten =~ "sk%2Bone%20two"
      refute rewritten =~ "sk+one two"

      assert [
               "name=a+b%26c",
               "typed_secret%5Bvalue%5D=" <> token,
               "hosts[]=x",
               "hosts[]=y",
               "blank="
             ] =
               String.split(rewritten, "&")

      assert %{"typed_secret" => %{"value" => ^token}} =
               params = Plug.Conn.Query.decode(rewritten)

      assert opened(page(), params) == {:opened, %{"value" => "sk+one two"}}
    end

    test "of a submit with a marked field left empty carries it empty" do
      value = "typed_secret%5Bvalue%5D=&typed_secret%5Bfields%5D="
      assert decoded(form(value)).payload["value"] == value
    end

    test "of a change, a form's recovery among them, carries no marked value and holds none" do
      held = fn -> :ets.select_count(TypedSecrets, [{{{self(), :_, :_}, :_, :_}, [], [true]}]) end
      before = held.()
      value = "name=a&typed_secret%5Bvalue%5D=sk-changed"

      for target <- ["name", ["typed_secret", "value"], "typed_secret[value]", "undefined"] do
        assert decoded(form(value, %{"_target" => target})).payload["value"] ==
                 "name=a&typed_secret%5Bvalue%5D="
      end

      assert held.() == before
    end

    test "marks a name however it is encoded, and no name that only starts alike" do
      for name <- [
            "typed_secret[value]",
            "typed%5Fsecret%5Bvalue%5D",
            "typed_secret",
            "typed_secret[a][b]"
          ] do
        refute decoded(form(name <> "=sk-any")).payload["value"] =~ "sk-any", name
      end

      for name <- ["typed_secrets", "my_typed_secret", "typed_secret_hint"] do
        assert decoded(form(name <> "=plain")).payload["value"] == name <> "=plain"
      end
    end

    test "of a hook's event carries a token for each marked field, and the rest as it came" do
      hook = &%{"type" => "hook", "event" => "say", "value" => &1}
      typed = "BAEAAAAAAGE="
      value = %{"screen" => "a1", "taken" => 3, "typed_secret" => %{"screen" => typed}}

      assert %{"screen" => "a1", "taken" => 3, "typed_secret" => %{"screen" => token}} =
               decoded(hook.(value)).payload["value"]

      assert token != typed
      assert opened(page(), sent(%{"screen" => token})) == {:opened, %{"screen" => typed}}

      # What is no text is dropped, never handed on.
      for marked <- [
            %{"screen" => %{"b" => "sk-raw"}},
            %{"screen" => ["sk-raw"]},
            "sk-raw",
            ["sk-raw"]
          ] do
        refute inspect(decoded(hook.(%{value | "typed_secret" => marked}))) =~ "sk-raw"
      end
    end

    test "that does not decode is held as it stands, and the socket does not crash" do
      refute decoded(form("typed_secret%5Bvalue%5D=sk-%zz")).payload["value"] =~ "sk-%zz"
    end

    test "of any other message is Phoenix's own" do
      for {event, payload} <- [
            {"event", %{"type" => "click", "event" => "go", "value" => %{"id" => "1"}}},
            {"phx_join", %{"session" => "s"}},
            {"heartbeat", %{}}
          ] do
        frame = Jason.encode!(["1", "2", @topic, event, payload])

        assert LiveSerializer.decode!(frame, opcode: :text) ==
                 Phoenix.Socket.V2.JSONSerializer.decode!(frame, opcode: :text)
      end
    end
  end

  test "the console's socket speaks through this serializer and no other" do
    {"/live", CyfrWeb.LiveSocket, opts} =
      List.keyfind(CyfrWeb.Endpoint.__sockets__(), "/live", 0)

    assert [{LiveSerializer, _version}] = opts[:websocket][:serializer]
    assert opts[:longpoll] == false
  end
end
