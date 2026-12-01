# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.LocusService do
  @moduledoc """
  The builds role of the test boot, reached as CYFR reaches it: the test
  build of `cyfr-locus role builds`, a child process of this VM
  (`Cyfr.Test.LocusRole`), over the build wire (`Prima.BuilderProtocol`)
  on a loopback port of the system's choosing. Its builds run through the
  test build's direct launcher: plain children of the role, as this
  machine's user, with no uid or memory bound of their own, each with a
  home in this VM's temp folder, and the toolchains on this VM's `PATH`.

  `serve!/0`, run once by `test_helper.exs`, starts the role with the
  suite's builds key and the settings' defaults; its standard input is the
  test build's keeper channel, so `stop!/0`, run when the suite ends, and
  this VM's own end, end the role and every build it runs. Every line the
  role logs is logged here at its level, and an end of the role that
  nobody asked for is logged as an error with its last lines, after which
  every call refuses. `toolchain_available?/1` asks the role's health,
  which answers whether a build of that language can run here: the check
  the builder itself makes before each build.

  Builds stay disabled on this server until a test asks for them:
  `configure!/0`, from a test's `setup`, points
  `config :cyfr, :locus_builds_url` and `:locus_builds_key` at the role
  until the test ends, and every build that test starts is a real build,
  sent, signed and answered over the wire.
  """

  use GenServer

  alias Cyfr.Test.LocusRole
  alias Prima.BuilderProtocol

  # The suite's builds key: 32 bytes, as the role and this server each
  # hold it. Test-only; no deployment holds it.
  @key :binary.copy(<<0x4C>>, 32)

  @doc """
  Start the builds role, once its ready line names its port. Answers its
  base URL.
  """
  @spec serve!() :: String.t()
  def serve! do
    settings = %{
      "LOCUS_BUILDS_KEY" => Base.encode16(@key, case: :lower),
      "LOCUS_BUILDS_BIND" => "127.0.0.1",
      "LOCUS_LOG_LEVEL" => "warning",
      "LOCUS_LOG_FORMAT" => "json",
      # Each build's home is made in the role's temp folder: this VM's own,
      # which the harness that ran it sweeps.
      "TMPDIR" => System.tmp_dir!()
    }

    # What a build reads of the role's environment beside them: its
    # toolchains on PATH, rustup's home (under HOME where RUSTUP_HOME is
    # unset) and the locale.
    settings =
      for name <- ~w(PATH HOME RUSTUP_HOME LANG LC_ALL),
          value = System.get_env(name),
          value not in [nil, ""],
          into: settings,
          do: {name, value}

    case GenServer.start(__MODULE__, settings, name: __MODULE__) do
      {:ok, _pid} -> url()
      {:error, {:already_started, _pid}} -> url()
      {:error, why} -> raise "the builds role did not start: #{inspect(why)}"
    end
  end

  @doc """
  Stop serving: the role's standard input closed, which ends it and every
  build it runs.
  """
  @spec stop!() :: :ok
  def stop! do
    case GenServer.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.stop(pid)
    end
  end

  @doc "The base URL the role answers on."
  @spec url() :: String.t()
  def url do
    case GenServer.call(__MODULE__, :port, LocusRole.end_ms()) do
      {:ok, port} -> "http://127.0.0.1:#{port}"
      {:error, ended} -> raise ended
    end
  end

  @doc """
  Whether a build of `language` can run here, as the role's health answers
  it.
  """
  @spec toolchain_available?(BuilderProtocol.language()) :: boolean()
  def toolchain_available?(language) do
    request =
      Finch.build(
        :post,
        url() <> BuilderProtocol.route(:health),
        [],
        BuilderProtocol.encode_health_request()
      )

    {:ok, %Finch.Response{status: 200, body: line}} =
      Finch.request(request, Req.Finch, receive_timeout: LocusRole.end_ms())

    {:ok, {:health, %{toolchains: toolchains}}} =
      BuilderProtocol.read_line(String.trim_trailing(line, "\n"))

    Map.fetch!(toolchains, language).available
  end

  @doc """
  Point this server's builds at the role until the calling test ends,
  restoring what the two keys held before.
  """
  @spec configure!() :: :ok
  def configure! do
    previous = for name <- [:locus_builds_url, :locus_builds_key], do: {name, get(name)}

    ExUnit.Callbacks.on_exit(fn ->
      Enum.each(previous, fn {name, value} -> put(name, value) end)
    end)

    put(:locus_builds_url, url())
    put(:locus_builds_key, @key)
  end

  defp get(name), do: Application.get_env(:cyfr, name)
  defp put(name, nil), do: Application.delete_env(:cyfr, name)
  defp put(name, value), do: Application.put_env(:cyfr, name, value)

  # ---------------------------------------------------------------------------
  # The owner of the role's process (Cyfr.Test.LocusRole)

  @impl true
  def init(settings) do
    case LocusRole.start("builds", fn _runner -> [] end, settings, "0") do
      {:ok, state} -> {:ok, state}
      {:error, why} -> {:stop, why}
    end
  end

  @impl true
  def handle_call(:port, _from, state), do: {:reply, LocusRole.port(state), state}

  @impl true
  def handle_info({os, {:data, data}}, %{os: os} = state),
    do: {:noreply, LocusRole.read(state, data)}

  def handle_info({os, {:exit_status, code}}, %{os: os} = state),
    do: {:noreply, LocusRole.ended(state, code)}

  def handle_info(_message, state), do: {:noreply, state}

  # Closing the Port ends the role's standard input, its keeper channel:
  # the role ends every build it runs, each with its process group, and
  # exits.
  @impl true
  def terminate(_reason, %{os: os}) when is_port(os), do: Port.close(os)
  def terminate(_reason, _state), do: :ok
end
