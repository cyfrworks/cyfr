# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Enterprise.Hosting.Operator do
  @moduledoc """
  The operator's commands, release functions run by `bin/cyfr rpc`: create
  a CYFR, open, close and remove one, and re-issue its setup link. Each
  acts on one CYFR and leaves the others serving and as they were. Each
  answers a value or `{:error, reason}`, a reason an atom or `{atom, term}`
  that holds no secret.

  **The setup link is a credential.** `create/2` and `setup_link/1` each
  mint one token, 32 random bytes as 64 lowercase hexadecimal digits,
  write it to the CYFR's secrets folder before anything else is told of
  it, and answer it once, as the command's value, inside
  `https://<address>/setup#<token>`; no command answers it again, none
  reuses it, and none logs it, puts it in an error or passes it in an
  argument list. The newest token admits once; an older one admits no
  one, across a close and an opening, since every opening reads the
  secrets folder afresh (`Enterprise.Hosting.Layout.description/1`).

  **One command a CYFR at a time, in the hosting tree.** Each command runs
  in the hosting tree and ends with it (`Enterprise.Hosting.Commands`),
  holding its CYFR's command claim while it runs. Every command may also
  answer `{:error, :command_under_way}`, when another command or the
  start's recovery holds the same CYFR (ask again once that one has
  answered), or `{:error, :ended}`, when the command crashed, or the
  hosting tree restarted, or was not running, before it answered. After a
  restart the start's recovery finishes or undoes what the command left;
  after a crash nothing does until the release's next start. Either way
  the command is asked again.
  """

  require Logger

  alias Enterprise.Hosting.{Commands, Index, Layout, Opener, Operations, Row, Step}

  # An opening that read the token before a new one was written is waited
  # out before the new one is handed to the CYFR (`setup_link/1`).
  @openings_wait_ms 60_000

  @doc """
  Create a CYFR at `address`, `https://<host>[:port]` as a browser shows
  it (`Cyfr.RuntimeConfig.proxy_host?/1`), and answer its id and setup
  link. Its row is written `:creating` before any secret or file exists;
  then its secrets (a new keyring of one 32-byte key, and a setup token),
  its file (`Arca.Instance.Offline.create/2`) and its storage root; then
  the row turns `:closed` and, unless `open: false`, it is opened. A
  failure before its file is built deletes its folder and its row; one
  after leaves the row `:creating` for recovery, which finishes it. An
  opening that fails here is logged and still answers the link: the CYFR
  opens at its first request.

  Refused: `:invalid_address`; `{:address_taken, host}` when another CYFR's
  address has the same host, ports apart or not.
  """
  @spec create(%{address: String.t()} | keyword(), keyword()) ::
          {:ok, %{id: Prima.Instance.id(), setup_link: String.t()}} | {:error, term()}
  def create(params, opts \\ []) do
    opts = Keyword.validate!(opts, open: true)
    id = Prima.Instance.new_id()

    Commands.run(id, fn ->
      manifest = Operations.manifest("create", id)

      with {:ok, address} <- address(params[:address]),
           {:ok, _row} <- Index.insert_creating(id, address, manifest) do
        Step.reached(:create_row)
        build(id, address, manifest["places"], opts[:open])
      end
    end)
  end

  defp address(address) when is_binary(address) do
    with %URI{scheme: "https", host: host, port: port, userinfo: nil} = uri
         when is_binary(host) <- URI.parse(address),
         authority = if(port == 443, do: host, else: "#{host}:#{port}"),
         true <- address == "https://" <> authority,
         true <- uri.path == nil and uri.query == nil and uri.fragment == nil,
         true <- Cyfr.RuntimeConfig.proxy_host?(authority) do
      {:ok, address}
    else
      _invalid -> {:error, :invalid_address}
    end
  end

  defp address(_other), do: {:error, :invalid_address}

  defp build(id, address, places, open?) do
    token = new_token()

    with :ok <- undone_unless(id, places, secrets(id, token)),
         :ok <- Step.reached(:create_secrets),
         :ok <- undone_unless(id, places, file(id, places)),
         :ok <- Step.reached(:create_file),
         :ok <- Operations.finish_create(id, places) do
      if open?, do: open_new(id)
      {:ok, %{id: id, setup_link: link(address, token)}}
    end
  end

  defp secrets(id, token) do
    ring = %{primary: "k1", keys: %{"k1" => :crypto.strong_rand_bytes(32)}}

    with :ok <- Layout.write_keyring(id, ring),
         do: Layout.write_setup_token(id, token)
  end

  defp file(id, places), do: Arca.Instance.Offline.create(Operations.target(id, places), id)

  # A step before the file is built undoes the create: its folder and its
  # row. The refusal is the step's, which names no secret.
  defp undone_unless(_id, _places, :ok), do: :ok

  defp undone_unless(id, places, {:error, _reason} = refused) do
    _ = Operations.undo_create(id, places)
    refused
  end

  defp open_new(id) do
    case Opener.open(id) do
      {:ok, _instance} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[Enterprise.Hosting] the new CYFR #{id} did not open (#{inspect(reason)}); " <>
            "it opens at its first request"
        )
    end
  end

  @doc """
  Open the CYFR `id`, joining an opening under way. A `:failed` row is
  turned `:closed` first, so its opening runs its checks again.
  """
  @spec open(Prima.Instance.id()) :: :ok | {:error, term()}
  def open(id) when is_binary(id) do
    Commands.run(id, fn ->
      with {:ok, row} <- fetch(id),
           :ok <- unfail(row),
           {:ok, _instance} <- Opener.open(id) do
        :ok
      end
    end)
  end

  defp unfail(%Row{id: id, state: :failed}) do
    with {:ok, _row} <- Index.transition(id, :closed), do: :ok
  end

  defp unfail(%Row{}), do: :ok

  @doc """
  Close the CYFR `id` as an operator's close (`Cyfr.Instances.close/3`):
  its sockets disconnected, the work that resumes later ended, and the
  rest waited for up to 30 s. Its row turns `:closing` with the wake time
  the close computed, before the lease is released, and `:closed` once
  the opening has ended. A CYFR not open answers `:ok`; one whose work
  does not end answers `{:error, :busy}` and serves on.
  """
  @spec close(Prima.Instance.id()) :: :ok | {:error, term()}
  def close(id) when is_binary(id) do
    Commands.run(id, fn ->
      with {:ok, _row} <- fetch(id) do
        case Cyfr.Instances.close(id, :operator, closing_persist(id)) do
          {:ok, _wake_at} -> :ok
          {:error, :not_open} -> :ok
          {:error, _refused} = refused -> refused
        end
      end
    end)
  end

  defp closing_persist(id) do
    fn %{state: :closing, wake_at: wake_at} ->
      case Index.transition(id, :closing, wake_at: wake_at) do
        {:ok, _row} -> Step.reached(:close_persisted)
        {:error, _refused} = refused -> refused
      end
    end
  end

  @doc """
  Re-issue the setup link of the CYFR `id`: a new token, written to its
  secrets folder before anything else, so every opening from then on
  reads it; then any opening that read the token before waited out; then
  the token handed to the CYFR if it is open
  (`Cyfr.Instances.put_setup_token/2`), from which the older one admits no
  one. Answers the link, once. Refused for a CYFR being made or removed.
  """
  @spec setup_link(Prima.Instance.id()) :: {:ok, String.t()} | {:error, term()}
  def setup_link(id) when is_binary(id) do
    Commands.run(id, fn ->
      with {:ok, row} <- fetch(id),
           :ok <- settled(row),
           token = new_token(),
           :ok <- Layout.write_setup_token(id, token),
           :ok <- Index.await_openings(id, @openings_wait_ms),
           :ok <- hand_over(id, token) do
        {:ok, link(row.address, token)}
      end
    end)
  end

  defp settled(%Row{state: state}) when state in [:creating, :removing],
    do: {:error, {:not_allowed, state}}

  defp settled(%Row{}), do: :ok

  # A CYFR not open reads the token from its secrets folder at its next
  # opening.
  defp hand_over(id, token) do
    case Cyfr.Instances.put_setup_token(id, token) do
      :ok -> :ok
      {:error, :not_open} -> :ok
      {:error, _refused} = refused -> refused
    end
  end

  @doc """
  Remove the CYFR `id` for good: its disks, its places and its row
  (`Enterprise.Hosting.Operations`, "A removal"). Refused
  `{:error, :pending_work}` while its stored wake time is due: the due
  opening finishes that work, and the removal is asked again. The row
  turns `:removing`, with the manifest, before anything is touched, and
  neither a request nor a due time opens it from then on. A row already
  `:removing` goes on from its manifest. `{:error, :busy}` leaves the
  CYFR open and serving.
  """
  @spec remove(Prima.Instance.id()) :: :ok | {:error, term()}
  def remove(id) when is_binary(id) do
    Commands.run(id, fn ->
      with {:ok, row} <- fetch(id),
           {:ok, manifest} <- begin_removal(row) do
        Step.reached(:remove_row)
        Operations.remove(id, manifest)
      end
    end)
  end

  defp begin_removal(%Row{state: :removing, operation: %{"kind" => "remove"} = manifest}),
    do: {:ok, manifest}

  defp begin_removal(%Row{id: id, wake_at: wake_at}) do
    if due?(wake_at) do
      {:error, :pending_work}
    else
      manifest = Operations.manifest("remove", id)
      # The wake time goes: from here the one the row holds is the one the
      # removal's own close stores.
      changes = [operation: manifest, wake_at: nil]

      case Index.transition(id, :removing, changes) do
        {:ok, _row} ->
          {:ok, manifest}

        {:error, :opening} ->
          with :ok <- Index.await_openings(id, @openings_wait_ms),
               {:ok, _row} <- Index.transition(id, :removing, changes),
               do: {:ok, manifest}

        {:error, _refused} = refused ->
          refused
      end
    end
  end

  defp due?(nil), do: false
  defp due?(%DateTime{} = wake_at), do: DateTime.compare(wake_at, DateTime.utc_now()) != :gt

  defp fetch(id) do
    case Index.fetch(id) do
      {:ok, row} -> {:ok, row}
      :error -> {:error, :not_found}
    end
  end

  defp new_token, do: Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

  defp link(address, token), do: address <> "/setup#" <> token
end
