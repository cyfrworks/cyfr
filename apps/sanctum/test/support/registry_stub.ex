# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Test.RegistryStub do
  @moduledoc """
  A scripted registry for the suites: plain HTTP on loopback, one request
  per connection, answering `handler.(request)` with `{status, body}`,
  `:hang` (answer nothing) or `:close` (close without answering). Every
  request is told to the test that started it as
  `{:registry_request, %{method:, path:, body:, headers:}}`, the headers
  as their raw lines. Each stub adds its loopback address to the
  operator's private egress targets while it serves.

  `start!/1` points both applications' copies of the registry
  (`:sanctum, :registry_url` and `:cyfr, :registry_url`) at it, so the
  canonical host a request is signed for is `127.0.0.1`, and restores
  them and stops the listener on exit; `handles!/1` is one that answers
  handles alone.

  `person!/0` makes a person and `account!/1` gives them an account,
  answering its verified head and the keys that may sign for it;
  `verify/2` checks a request as the registry does
  (`Prima.RegistryRequest.verify/4`); `refusal/2` and `answer/1` are the
  registry's envelope and an answer's bytes, by the protocol's own table.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Prima.Identity
  alias Prima.Identity.Entry

  @host "127.0.0.1"
  @directory "https://cyfr.run"

  @doc "The canonical host a request to the stub is signed for."
  def host, do: @host

  @doc "The directory every account `account!/1` makes names."
  def directory, do: @directory

  @doc "Serve `handler` and point the registry at it (the module doc)."
  def start!(handler) when is_function(handler, 1) do
    %{port: port} = serve!(handler)

    previous =
      for {app, key} <- [{:sanctum, :registry_url}, {:cyfr, :registry_url}],
          do: {app, key, Application.fetch_env(app, key)}

    on_exit(fn ->
      for {app, key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(app, key, value)
          :error -> Application.delete_env(app, key)
        end
      end
    end)

    for {app, key, _} <- previous, do: Application.put_env(app, key, "#{@host}:#{port}")
    %{port: port}
  end

  @doc """
  A registry that answers handles alone (`start!/1`): each handle of
  `handles` with the answer naming its identifier, the directory
  `directory` (`directory/0` by default) and no address, `:close` for one
  whose connection drops unanswered, and every other handle as one no one
  holds.
  """
  def handles!(handles, directory \\ @directory) when is_map(handles) do
    start!(fn
      %{method: "GET", path: "/v1/handles/" <> handle} ->
        case Map.get(handles, handle) do
          nil -> refusal(:handle_not_found)
          :close -> :close
          identifier -> {200, handle_answer(handle, identifier, directory)}
        end

      # The reverse: the one name an identifier holds, as cyfr.run answers it.
      %{method: "GET", path: "/v1/identities/" <> rest} ->
        identifier = String.replace_suffix(rest, "/handle", "")

        case Enum.find(handles, fn {_handle, held} -> held == identifier end) do
          nil -> refusal(:handle_not_found)
          {handle, ^identifier} -> {200, handle_answer(handle, identifier, directory)}
        end
    end)
  end

  defp handle_answer(handle, identifier, directory) do
    answer(%{
      "protocol" => Prima.HandleAnswer.protocol(),
      "registry" => @host,
      "handle" => handle,
      "identifier" => identifier,
      "directory" => directory
    })
  end

  @doc """
  Serve `handler` on a loopback port, stopped on exit, pointing nothing at
  it: for a test that names the host itself, as the OCI gateway's.
  """
  def serve!(handler) when is_function(handler, 1) do
    observer = self()
    loopback!()

    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])

    {:ok, port} = :inet.port(listen)
    pid = spawn(fn -> accept(listen, handler, observer) end)
    :ok = :gen_tcp.controlling_process(listen, pid)

    on_exit(fn ->
      Process.exit(pid, :kill)
      :gen_tcp.close(listen)
    end)

    %{port: port}
  end

  # The stub's own permission to be reached: its loopback address added to
  # the operator's private egress targets, restored on exit, registered
  # before the change so a test killed at its timeout restores it too. An
  # application's suite that loads no umbrella configuration (the Sanctum
  # island) has no other.
  defp loopback! do
    previous = Application.fetch_env(:sanctum, :private_egress_targets)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:sanctum, :private_egress_targets, value)
        :error -> Application.delete_env(:sanctum, :private_egress_targets)
      end
    end)

    targets =
      case previous do
        {:ok, list} when is_list(list) -> list
        _none -> []
      end

    Application.put_env(:sanctum, :private_egress_targets, Enum.uniq(targets ++ [@host]))
  end

  defp accept(listen, handler, observer) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        serve(socket, handler, observer)
        accept(listen, handler, observer)

      {:error, _closed} ->
        :ok
    end
  end

  defp serve(socket, handler, observer) do
    with {:ok, request} <- read(socket, "") do
      send(observer, {:registry_request, request})

      case handler.(request) do
        {status, body} when is_integer(status) and is_binary(body) ->
          :gen_tcp.send(
            socket,
            "HTTP/1.1 #{status} Answer\r\ncontent-type: application/json\r\n" <>
              "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n" <> body
          )

        :hang ->
          Process.sleep(:infinity)

        :close ->
          :ok
      end
    end

    :gen_tcp.close(socket)
  end

  defp read(socket, acc) do
    case String.split(acc, "\r\n\r\n", parts: 2) do
      [head, rest] ->
        [line | headers] = String.split(head, "\r\n")
        [method, path | _] = String.split(line, " ")

        length =
          Enum.find_value(headers, 0, fn header ->
            case String.split(header, ":", parts: 2) do
              [name, value] ->
                if String.downcase(name) == "content-length",
                  do: String.to_integer(String.trim(value))

              _ ->
                nil
            end
          end)

        with {:ok, body} <- body(socket, rest, length),
             do: {:ok, %{method: method, path: path, body: body, headers: headers}}

      [_partial] ->
        with {:ok, data} <- :gen_tcp.recv(socket, 0, 5_000), do: read(socket, acc <> data)
    end
  end

  defp body(_socket, acc, length) when byte_size(acc) >= length, do: {:ok, acc}

  defp body(socket, acc, length) do
    with {:ok, data} <- :gen_tcp.recv(socket, 0, 5_000), do: body(socket, acc <> data, length)
  end

  # ---- the person ----------------------------------------------------------------

  @doc "A person with their key set, as an admission mints it (`Sanctum.Test.People.linked/1`)."
  def person! do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|registry#{n}",
        provider: "github",
        email: "registry#{n}@example.com",
        verified: true
      })

    user
  end

  @doc """
  Give `user_id` an account at `directory/0`: a genesis signed by a fresh
  recovery key and one device key added, the person's identity row naming
  it, as an admission by that account leaves it. Answers `%{state,
  recovery, device}`: the verified head as the registry reads it, and the
  recovery and device key pairs `{public, private}` that may sign for it.
  """
  def account!(user_id) do
    {recovery_pub, recovery_priv} = recovery = :crypto.generate_key(:eddsa, :ed25519)
    {device_pub, _} = device = :crypto.generate_key(:eddsa, :ed25519)
    signer = Identity.recovery_signer(recovery_pub)
    at = System.os_time(:millisecond)

    {:ok, genesis} =
      Entry.new(
        kind: :genesis,
        seq: 0,
        at: at,
        signer: signer,
        directory: @directory,
        recovery: [recovery_pub]
      )

    genesis = Identity.sign(genesis, recovery_priv)
    {:ok, key} = Prima.Identity.Key.new(alg: :ed25519, kind: :device, pub: device_pub)

    {:ok, added} =
      Entry.new(
        kind: :add_key,
        prev: Identity.hash(genesis),
        seq: 1,
        at: at,
        signer: signer,
        key: key
      )

    {:ok, state} = Identity.verify_chain([genesis, Identity.sign(added, recovery_priv)])

    {:ok, _row} =
      Arca.PersonIdentities.create(Prima.Actor.system(Arca.Test.SuiteBoot.instance()), %{
        user_id: user_id,
        identifier: state.identifier,
        directory_url: @directory,
        head_hash: state.head
      })

    %{state: state, recovery: recovery, device: device}
  end

  # ---- the wire ------------------------------------------------------------------

  @doc "Check a request's bytes as the registry at `host/0` does, under `state`."
  def verify(bytes, %Identity.State{} = state) do
    Prima.RegistryRequest.verify(
      bytes,
      state,
      %{host: @host, directory: @directory},
      System.os_time(:millisecond)
    )
  end

  @doc """
  The registry's refusal `name` as it answers it: its status and the
  envelope with its code (`Prima.RegistryRequest.refusals/0`), beside any
  `extra` top-level field.
  """
  def refusal(name, extra \\ %{}) do
    {code, status} = Keyword.fetch!(Prima.RegistryRequest.refusals(), name)
    {status, answer(Map.put(extra, "errors", [%{"code" => code, "message" => "refused"}]))}
  end

  @doc "An answer's bytes: JCS, so it carries no null."
  def answer(map), do: Prima.Identity.Encoding.jcs!(map)
end
