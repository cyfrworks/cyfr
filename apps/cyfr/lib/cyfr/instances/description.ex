# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Instances.Description do
  @moduledoc """
  Everything that is one CYFR's own, validated: what an opening is made
  from (`Cyfr.Instances.open/1`). Built only by `new/1`, which refuses a
  missing or malformed field by name and quotes no value.

    * `id` — the CYFR's id (`Prima.Instance`).
    * `database` — the absolute path of its SQLite file.
    * `storage` — `{:local, root}`, the absolute root of its whole mutable
      tree, or `{:s3, options}`, whose options name its bucket and may
      name a prefix. Install media stay the host's.
    * `keyring` — `%{ring: %{primary: label, keys: %{label => key}}, accept:
      fingerprint | nil}`: the ring its secrets are sealed with, each key
      at least 32 bytes and the primary one of them, and the keyring
      fingerprint an operator accepts for one boot (`Cyfr.KeyringFingerprint`).
    * `addresses` — `%{private: origin | nil, browser: {kind, origin} |
      nil}`, at least one: the private address the machine's own listener
      serves, and the browser address with its kind, `:tailnet`, `:domain`
      or `:proxy`. Its exposure follows the browser kind (`exposure/1`).
    * `link` — `{:on, public_key}` while the link is on, the tunnel key's
      public half as 64 lowercase hexadecimal digits, and `:off` otherwise,
      even when a key exists.
    * `setup_token` — the CYFR's setup token, which makes the account that
      opens it an administrator once, 64 lowercase hexadecimal digits, or
      `nil`, which leaves it none. Its opening writes the token's digest to
      the file (`Sanctum.Newcomer.put_setup_token/2`).

  The host's configuration is no CYFR's: listeners, proxy trust, the
  endpoint's secret and salts, the workers, the host API, the storage
  reserve, metrics and the machine's policies are not here.

  A description holds secrets (the keyring, an S3 secret key, the setup
  token), so it inspects as its id, its database and its addresses alone.
  """

  @derive {Inspect, only: [:id, :database, :addresses]}
  @enforce_keys [:id, :database, :storage, :keyring, :addresses, :link]
  defstruct [:id, :database, :storage, :keyring, :addresses, :link, setup_token: nil]

  @typedoc "A browser address's kind."
  @type browser_kind :: :tailnet | :domain | :proxy

  @typedoc "An origin: `scheme://host`, with a port when it is not the scheme's own."
  @type origin :: String.t()

  @type storage :: {:local, Path.t()} | {:s3, keyword()}

  @type keyring :: %{
          ring: %{primary: String.t(), keys: %{String.t() => binary()}},
          accept: String.t() | nil
        }

  @type addresses :: %{private: origin() | nil, browser: {browser_kind(), origin()} | nil}

  @type link :: {:on, String.t()} | :off

  @typedoc "A field of the description, as a refusal names it."
  @type field :: :id | :database | :storage | :keyring | :addresses | :link | :setup_token

  @type t :: %__MODULE__{
          id: Prima.Instance.id(),
          database: Path.t(),
          storage: storage(),
          keyring: keyring(),
          addresses: addresses(),
          link: link(),
          setup_token: String.t() | nil
        }

  @required [:id, :database, :storage, :keyring, :addresses, :link]
  @fields @required ++ [:setup_token]
  @browser_kinds [:tailnet, :domain, :proxy]
  @hex64 ~r/\A[0-9a-f]{64}\z/

  @what %{
    id: "the CYFR's id, 16 characters of a to z and 2 to 7",
    database: "the absolute path of the CYFR's SQLite file",
    storage:
      "{:local, the absolute root of the CYFR's storage}, or {:s3, options naming " <>
        "its bucket and, if any, its prefix}",
    keyring:
      "%{ring: %{primary: label, keys: %{label => key}}, accept: fingerprint or nil}, " <>
        "every key at least 32 bytes and the primary one of the labels",
    addresses:
      "%{private: origin or nil, browser: {:tailnet, :domain or :proxy, origin} or nil}, " <>
        "at least one of them an origin such as https://cyfr.example.com",
    link: ":off, or {:on, the tunnel key's public half as 64 lowercase hexadecimal digits}",
    setup_token: "nil, or the setup token as 64 lowercase hexadecimal digits"
  }

  @doc """
  Build a description from `fields`, a map or keyword list of the struct's
  keys. `{:error, {field, sentence}}` names the first field in the
  struct's order that is missing, malformed or unknown; the sentence
  never quotes a value, since several are secrets.
  """
  @spec new(map() | keyword()) :: {:ok, t()} | {:error, {field() | atom(), String.t()}}
  def new(fields) when is_list(fields), do: new(Map.new(fields))

  def new(fields) when is_map(fields) do
    with :ok <- known(fields),
         :ok <- each(@fields, fields) do
      {:ok, struct!(__MODULE__, Map.take(fields, @fields))}
    end
  end

  @doc """
  The routing key of the description's browser address, the host name
  `Cyfr.Instances.Route.routing_host/1` makes of it, or `nil` without one.
  """
  @spec browser_host(t()) :: String.t() | nil
  def browser_host(%__MODULE__{addresses: %{browser: nil}}), do: nil

  def browser_host(%__MODULE__{addresses: %{browser: {_kind, origin}}}),
    do: Cyfr.Instances.Route.routing_host(URI.parse(origin).host)

  @doc "Where Arca opens this CYFR's data: its file and its storage (`Arca.Instance.Target`)."
  @spec target(t()) :: Arca.Instance.Target.t()
  def target(%__MODULE__{database: database, storage: storage}),
    do: %Arca.Instance.Target{database: database, storage: storage}

  @doc """
  The CYFR's own values its opening hands Sanctum for the activation
  (`Sanctum.open/2`): its addresses, exposure and keyring.
  """
  @spec values(t()) :: %{
          addresses: addresses(),
          exposure: :public | :private,
          keyring: %{primary: String.t(), keys: %{String.t() => binary()}}
        }
  def values(%__MODULE__{} = description) do
    %{
      addresses: description.addresses,
      exposure: exposure(description),
      keyring: description.keyring.ring
    }
  end

  @doc "`:public` for a `:domain` or `:proxy` browser address, `:private` otherwise."
  @spec exposure(t()) :: :public | :private
  def exposure(%__MODULE__{addresses: %{browser: {kind, _origin}}})
      when kind in [:domain, :proxy],
      do: :public

  def exposure(%__MODULE__{}), do: :private

  # ── validation ────────────────────────────────────────────────────────

  defp known(fields) do
    case Enum.sort(Map.keys(fields) -- @fields) do
      [] ->
        :ok

      [key | _] ->
        {:error,
         {if(is_atom(key), do: key, else: :unknown),
          "The CYFR's description has a field it does not know; its fields are " <>
            Enum.map_join(@fields, ", ", &Atom.to_string/1) <> "."}}
    end
  end

  defp each([], _fields), do: :ok

  defp each([field | rest], fields) do
    case check(field, Map.get(fields, field)) do
      :ok -> each(rest, fields)
      :missing -> refuse(field, "has no #{field}: it is #{@what[field]}")
      :malformed -> refuse(field, "has a malformed #{field}: it must be #{@what[field]}")
    end
  end

  defp refuse(field, clause), do: {:error, {field, "The CYFR's description #{clause}."}}

  defp check(:setup_token, nil), do: :ok
  defp check(_field, nil), do: :missing

  defp check(:id, id), do: ok_if(Prima.Instance.valid_id?(id))
  defp check(:database, path), do: ok_if(absolute?(path))
  defp check(:storage, {:local, root}), do: ok_if(absolute?(root))
  defp check(:storage, {:s3, options}), do: ok_if(s3?(options))
  defp check(:keyring, keyring), do: ok_if(keyring?(keyring))
  defp check(:addresses, addresses), do: ok_if(addresses?(addresses))
  defp check(:link, :off), do: :ok
  defp check(:link, {:on, public}), do: ok_if(is_binary(public) and Regex.match?(@hex64, public))
  defp check(:setup_token, token), do: ok_if(is_binary(token) and Regex.match?(@hex64, token))
  defp check(_field, _other), do: :malformed

  defp ok_if(true), do: :ok
  defp ok_if(false), do: :malformed

  defp absolute?(path),
    do:
      is_binary(path) and String.valid?(path) and Path.type(path) == :absolute and
        not String.contains?(path, <<0>>)

  defp s3?(options) do
    Keyword.keyword?(options) and nonblank?(Keyword.get(options, :bucket)) and
      (not Keyword.has_key?(options, :prefix) or nonblank?(Keyword.get(options, :prefix)))
  end

  defp keyring?(%{ring: %{primary: primary, keys: keys}, accept: accept} = keyring)
       when map_size(keyring) == 2 and is_map(keys) and map_size(keys) > 0 do
    nonblank?(primary) and Map.has_key?(keys, primary) and
      Enum.all?(keys, fn {label, key} ->
        nonblank?(label) and is_binary(key) and byte_size(key) >= 32
      end) and
      (is_nil(accept) or nonblank?(accept))
  end

  defp keyring?(_other), do: false

  defp addresses?(%{private: private, browser: browser} = addresses)
       when map_size(addresses) == 2 do
    (private != nil or browser != nil) and (is_nil(private) or origin?(private)) and
      browser?(browser)
  end

  defp addresses?(_other), do: false

  defp browser?(nil), do: true
  defp browser?({kind, origin}) when kind in @browser_kinds, do: origin?(origin)
  defp browser?(_other), do: false

  # `scheme://host` with an optional port, and nothing else: no user, path,
  # query or fragment. Its host has a routing key, so a request can reach it.
  defp origin?(origin) when is_binary(origin) do
    case URI.new(origin) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil} = uri}
      when scheme in ["http", "https"] and is_binary(host) ->
        uri.path in [nil, ""] and Cyfr.Instances.Route.routing_host(host) != ""

      _other ->
        false
    end
  end

  defp origin?(_other), do: false

  defp nonblank?(value), do: is_binary(value) and String.trim(value) != ""
end
