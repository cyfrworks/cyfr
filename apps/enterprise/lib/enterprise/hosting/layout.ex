# SPDX-License-Identifier: FSL-1.1-Apache-2.0
# Copyright 2026 CYFR Works Inc.

# arca:bypass-ok=D — entire module: a hosted CYFR's places and secrets
# folder are the hosting application's own, made before any file of the
# CYFR exists and read before any opening of it.
defmodule Enterprise.Hosting.Layout do
  @moduledoc """
  Where a hosted CYFR lies, and the one function that builds its
  description from its row.

  A CYFR's places are siblings under its id and nothing else, under the
  data root (`data_root/0`, the release's `CYFR_DATA_PATH`), so the index
  stores none of them and no CYFR's place lies inside another's:

    * `<data root>/cyfrs/<id>/`, its folder;
    * `…/cyfr.db`, its database;
    * `…/storage`, its storage root, or, when the host's storage is S3
      (`:enterprise, :storage`), the host's bucket under the prefix
      `<prefix>/<id>`;
    * `…/secrets`, mode 0700, holding two files of mode 0600:
      `keyring.json`, the keyring in `CYFR_CRYPTO_KEYRING`'s JSON form
      `{"primary": label, "keys": {label: base64}}`, read by the same
      reader (`Cyfr.RuntimeConfig.crypto_keyring/2`); and `setup_token`,
      the newest setup token, 64 lowercase hexadecimal digits and nothing
      else.

  Each secret is written durably: a temporary file of mode 0600 beside
  it, synced and renamed over it, then the folders up to the data root
  synced, so a crash leaves the old content or the new. No key or token
  is ever put in an answer's error or in a log line.
  """

  alias Cyfr.Instances.Description
  alias Enterprise.Hosting.Row

  @keyring_file "keyring.json"
  @token_file "setup_token"
  @hex64 ~r/\A[0-9a-f]{64}\z/

  @type places :: %{
          folder: Path.t(),
          database: Path.t(),
          storage: Path.t() | {:s3, keyword()},
          secrets: Path.t()
        }

  @type ring :: %{primary: String.t(), keys: %{String.t() => binary()}}

  @doc "The data root, `:enterprise, :data_root`."
  @spec data_root() :: Path.t()
  def data_root, do: Application.fetch_env!(:enterprise, :data_root)

  @doc "The places of the CYFR `id`, none of them made."
  @spec places(Prima.Instance.id()) :: places()
  def places(id) when is_binary(id) do
    unless Prima.Instance.valid_id?(id), do: raise(ArgumentError, "not a CYFR's id")
    folder = Path.join([data_root(), "cyfrs", id])

    %{
      folder: folder,
      database: Path.join(folder, "cyfr.db"),
      storage: storage(id, folder),
      secrets: Path.join(folder, "secrets")
    }
  end

  defp storage(id, folder) do
    case Application.get_env(:enterprise, :storage, :local) do
      :local ->
        Path.join(folder, "storage")

      {:s3, options} ->
        prefix =
          case String.trim(options[:prefix] || "", "/") do
            "" -> id
            base -> base <> "/" <> id
          end

        {:s3, Keyword.merge(options, prefix: prefix)}
    end
  end

  @doc "Write the CYFR `id`'s keyring, `ring`, durably to its secrets folder."
  @spec write_keyring(Prima.Instance.id(), ring()) :: :ok | {:error, File.posix()}
  def write_keyring(id, %{primary: primary, keys: keys})
      when is_binary(primary) and is_map(keys) do
    json =
      Jason.encode!(%{
        "primary" => primary,
        "keys" => Map.new(keys, fn {label, key} -> {label, Base.encode64(key)} end)
      })

    write_secret(id, @keyring_file, json)
  end

  @doc """
  Write `token` as the CYFR `id`'s setup token, durably, in place of the
  one before. `{:error, :invalid_token}` names no value.
  """
  @spec write_setup_token(Prima.Instance.id(), String.t()) ::
          :ok | {:error, :invalid_token | File.posix()}
  def write_setup_token(id, token) when is_binary(token) do
    if Regex.match?(@hex64, token),
      do: write_secret(id, @token_file, token),
      else: {:error, :invalid_token}
  end

  @doc """
  The CYFR `id`'s keyring and setup token (`nil` when none is written),
  read from its secrets folder. A refusal names the field and the file,
  never a value.
  """
  @spec read_secrets(Prima.Instance.id()) ::
          {:ok, %{keyring: ring(), setup_token: String.t() | nil}}
          | {:error, {:keyring | :setup_token, String.t()}}
  def read_secrets(id) when is_binary(id) do
    secrets = places(id).secrets

    with {:ok, keyring} <- read_keyring(Path.join(secrets, @keyring_file)),
         {:ok, token} <- read_token(Path.join(secrets, @token_file)) do
      {:ok, %{keyring: keyring, setup_token: token}}
    end
  end

  defp read_keyring(file) do
    case File.read(file) do
      {:ok, json} ->
        getenv = fn
          "CYFR_CRYPTO_KEYRING" -> json
          _other -> nil
        end

        case Cyfr.RuntimeConfig.crypto_keyring(getenv, true) do
          {:ok, ring} ->
            {:ok, ring}

          {:error, sentence} ->
            {:error,
             {:keyring, "The CYFR's secrets/#{@keyring_file} holds no keyring: #{sentence}"}}
        end

      {:error, reason} ->
        {:error, {:keyring, "The CYFR's secrets/#{@keyring_file} cannot be read (#{reason})."}}
    end
  end

  defp read_token(file) do
    case File.read(file) do
      {:ok, token} ->
        if Regex.match?(@hex64, token),
          do: {:ok, token},
          else:
            {:error,
             {:setup_token,
              "The CYFR's secrets/#{@token_file} is not 64 lowercase hexadecimal digits."}}

      {:error, :enoent} ->
        {:ok, nil}

      {:error, reason} ->
        {:error, {:setup_token, "The CYFR's secrets/#{@token_file} cannot be read (#{reason})."}}
    end
  end

  @doc """
  The description of `row`'s CYFR (`Cyfr.Instances.Description`): its id;
  its database and storage from `places/1`; its keyring from its secrets
  folder, with no fingerprint accepted; its address as the proxy's
  browser address and no private one; its link off; and its setup token
  from its secrets folder, `nil` when none is written. The files are read
  at each call, so every opening gets the newest token. A refusal is
  `{field, sentence}` and holds no secret.
  """
  @spec description(Row.t()) :: {:ok, Description.t()} | {:error, {atom(), String.t()}}
  def description(%Row{id: id, address: address}) do
    places = places(id)

    with {:ok, secrets} <- read_secrets(id) do
      Description.new(%{
        id: id,
        database: places.database,
        storage: description_storage(places.storage),
        keyring: %{ring: secrets.keyring, accept: nil},
        addresses: %{private: nil, browser: {:proxy, address}},
        link: :off,
        setup_token: secrets.setup_token
      })
    end
  end

  defp description_storage({:s3, options}), do: {:s3, options}
  defp description_storage(root), do: {:local, root}

  # ── durable writes ───────────────────────────────────────────────────

  defp write_secret(id, name, content) do
    secrets = places(id).secrets
    file = Path.join(secrets, name)
    temporary = "#{file}.#{System.unique_integer([:positive])}.tmp"

    with :ok <- File.mkdir_p(secrets),
         :ok <- File.chmod(secrets, 0o700),
         :ok <- write_synced(temporary, content),
         :ok <- File.rename(temporary, file) do
      sync_up(secrets, data_root())
    else
      {:error, _reason} = refused ->
        _ = File.rm(temporary)
        refused
    end
  end

  # The file made empty and exclusive, its mode 0600 before any byte of
  # the secret is in it, then written and synced.
  defp write_synced(file, content) do
    with {:ok, fd} <- :file.open(file, [:write, :exclusive, :raw, :binary]) do
      try do
        with :ok <- File.chmod(file, 0o600),
             :ok <- :file.write(fd, content),
             do: :file.sync(fd)
      after
        :file.close(fd)
      end
    end
  end

  # Every folder from `folder` up to `stop` synced, so the rename and any
  # folder made for it stay made.
  defp sync_up(folder, stop) do
    with :ok <- sync_folder(folder) do
      if folder == stop or Path.dirname(folder) == folder,
        do: :ok,
        else: sync_up(Path.dirname(folder), stop)
    end
  end

  defp sync_folder(folder) do
    with {:ok, fd} <- :file.open(folder, [:read, :raw, :directory]) do
      try do
        :file.sync(fd)
      after
        :file.close(fd)
      end
    end
  end
end
