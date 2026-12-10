# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.RuntimeConfig do
  @moduledoc """
  Pure resolvers that turn deployment environment variables into validated
  configuration, used by `config/runtime.exs`.

  The contract is **set-or-default, never silent fallback**: an unset variable
  takes the documented default, but a *set* variable that is incomplete or
  unrecognized returns `{:error, message}` so the caller can fail the boot
  loudly. This avoids footguns like `CYFR_STORAGE=s3` with a missing
  bucket quietly degrading to local storage.

  Every function takes a `getenv` reader — `(String.t() -> String.t() | nil)` —
  so it is exercised directly in tests without touching the real environment.
  `config/runtime.exs` passes a reader backed by `Dotenvy.env!/3`.

  This module holds two jobs, deliberately:

  1. **Boot-time parsers** take environment values and return validated
     configuration, evaluated once by `runtime.exs`.
  2. **Runtime accessors**, such as `cookie_secure?/0`,
     provide shared defaults for settings read by multiple modules.
  """

  @type getenv :: (String.t() -> String.t() | nil)

  # The worker vocabulary `CYFR_LOCUS_RUNTIME_WORKERS` and the host API listener take
  # their defaults from: a local runtime service, reached and reaching back
  # over loopback.
  @default_workers "wrk_local=http://127.0.0.1:4200"
  @default_host_api_bind {127, 0, 0, 1}
  @default_host_api_port 4300
  @service_id ~r/\Awrk_[A-Za-z0-9_-]{1,64}\z/

  # The fewest bytes a key base holds: what Plug's cookie store requires
  # of the endpoint's, held for every use of it (`check_secret_key_base/1`).
  @secret_key_base_bytes 64

  # The storage reserve's default and ceiling: 64 MiB holds a revocation's
  # rows and the WAL growth it causes, and 1 TiB
  # is past any reserve a home would keep.
  @default_storage_reserve_bytes 64 * 1024 * 1024
  @max_storage_reserve_bytes 1024 * 1024 * 1024 * 1024

  @doc """
  Whether the server reads the release channel (`Cyfr.ReleaseChannel`):
  false once `CYFR_NO_UPDATE_CHECK` holds any value, the rule the
  terminal's own check applies (`apps/codex/cmd/version_check.go`), so
  one name turns the release check off for both.
  """
  @spec release_check?(getenv) :: boolean()
  def release_check?(getenv) when is_function(getenv, 1),
    do: getenv.("CYFR_NO_UPDATE_CHECK") in [nil, ""]

  @doc """
  Browser cross-origin allowlist: `config/config.exs` configures the empty
  one, which admits no cross-origin browser caller, and
  `CYFR_CORS_ALLOWED_ORIGINS` replaces it. Read by both the CORS plug
  (enforcement) and the boot guard (which refuses a wildcard), so the two
  never disagree about what it holds.
  """
  @spec cors_allowed_origins() :: [String.t()]
  def cors_allowed_origins, do: Application.fetch_env!(:cyfr, :cors_allowed_origins)

  @doc """
  Whether cookies carry the `Secure` attribute.

  `config/runtime.exs` sets it true under `:prod`; everywhere else it is
  false so a plain-HTTP dev host still receives its session. One reader,
  because a security default spelled out at four call sites is four
  chances to spell it differently.
  """
  @spec cookie_secure?() :: boolean()
  def cookie_secure?, do: Application.get_env(:cyfr, :cookie_secure, false)

  @doc """
  The most bytes of a webhook's body read (`:webhook_max_body_bytes`):
  `{:ok, bytes}`, the shared 1 MiB default
  (`Prima.Limits.default_max_request_size/0`) when unset, or
  `{:error, message}` for a value that is not an integer from 1 to a host
  call's body (`Prima.HostAPI.max_body_bytes/0`): a webhook's sender is
  not authenticated before its body is read, so no larger cap holds.
  `Cyfr.Application` refuses the boot on the error, and
  `CyfrWeb.Plugs.RawBodyReader` refuses the read.
  """
  @spec webhook_max_body_bytes() :: {:ok, pos_integer()} | {:error, String.t()}
  def webhook_max_body_bytes do
    max = Prima.HostAPI.max_body_bytes()

    case Application.get_env(
           :cyfr,
           :webhook_max_body_bytes,
           Prima.Limits.default_max_request_size()
         ) do
      bytes when is_integer(bytes) and bytes in 1..max//1 ->
        {:ok, bytes}

      other ->
        got =
          if is_integer(other),
            do: Integer.to_string(other),
            else: Prima.LoggerContext.shape(other)

        {:error,
         ":webhook_max_body_bytes must be an integer from 1 to #{max} bytes " <>
           "(a host call's body), got #{got}"}
    end
  end

  @doc "Whether this node runs as an OTP release (RELEASE_ROOT is set)."
  @spec release?() :: boolean()
  def release?, do: System.get_env("RELEASE_ROOT") != nil

  @doc """
  Whether this server builds reagents: it does exactly when Locus's
  builds role is configured, its URL and its key both (`locus_builds_url/0`,
  `locus_builds_key/0`). A server without one refuses every build and
  runs no toolchain of its own.
  """
  @spec builds_enabled?() :: boolean()
  def builds_enabled?, do: is_binary(locus_builds_url()) and is_binary(locus_builds_key())

  @doc """
  The base URL of Locus's builds role, beside its backends role, as
  `resolve_locus_builds/1` answers it, or nil when none is configured.
  """
  @spec locus_builds_url() :: String.t() | nil
  def locus_builds_url do
    case Application.get_env(:cyfr, :locus_builds_url) do
      url when is_binary(url) and url != "" -> url
      _ -> nil
    end
  end

  @doc """
  The builds service key (`CYFR_LOCUS_BUILDS_KEY`), its 32 bytes as
  `resolve_locus_builds/1` answers them, or nil when none is configured.
  `Compendium.Builds.Client` derives the key it signs requests with from
  it; nothing else reads it, and it is never logged.
  """
  @spec locus_builds_key() :: <<_::256>> | nil
  def locus_builds_key do
    case Application.get_env(:cyfr, :locus_builds_key) do
      <<_::256>> = key -> key
      _ -> nil
    end
  end

  @doc "Whether the Prometheus /metrics endpoint is enabled."
  @spec prometheus_metrics_enabled?() :: boolean()
  def prometheus_metrics_enabled?,
    do: Application.fetch_env!(:cyfr, :prometheus_metrics_enabled)

  @doc """
  Whether unsigned OCI entries are refused. Read at both ends of an
  entry's life — `Compendium.OCI.Client` refuses the pull, and
  `Opus.Admission` refuses to run a row that carries no verified
  signature (an entry pulled before the knob was set).
  """
  @spec require_signed_pulls?() :: boolean()
  def require_signed_pulls?, do: Application.get_env(:cyfr, :require_signed_pulls, false)

  @doc """
  `instance`'s shared address (`Sanctum.shared_address/1`), as the
  console reads it: its surface names no root `Sanctum` module
  (`Cyfr.Boundaries`), so the host's glue carries this one value to it.
  """
  @spec shared_address(Prima.Instance.t()) :: String.t() | nil
  defdelegate shared_address(instance), to: Sanctum

  @doc """
  The MCP Origin check's extras (DNS-rebinding guard), read by the Origin
  plug beside the address of the request's entry: the
  `CYFR_MCP_ALLOWED_ORIGINS` origins (`:mcp_extra_origins`,
  `config/runtime.exs`).
  """
  @spec mcp_extra_origins() :: [String.t()]
  def mcp_extra_origins, do: Application.fetch_env!(:cyfr, :mcp_extra_origins)

  @doc "The default per-window tincture invocation budget, per client address."
  @spec tincture_default_invoke_max() :: pos_integer()
  def tincture_default_invoke_max, do: 120

  @doc "The rate window (ms) both tincture ingress surfaces share."
  @spec tincture_rate_window_ms() :: pos_integer()
  def tincture_rate_window_ms, do: 60_000

  # ---------------------------------------------------------------------------
  # The machine's settings: the operator's, read from the machine's
  # environment at boot (`Cyfr.Platform.Settings.Roster.machine/0`), each
  # its roster default where the environment does not set it.
  # ---------------------------------------------------------------------------

  @doc """
  The execution slots' caps (`Opus.Slots`), `{max, key_max}`: the total
  (`CYFR_OPUS_MAX_CONCURRENT`) and the roots one athanor may hold
  (`CYFR_OPUS_MAX_CONCURRENT_PER_TENANT`).
  """
  @spec execution_slots() :: {pos_integer(), pos_integer()}
  def execution_slots do
    {Application.get_env(:cyfr, :opus_max_concurrent) || default(:opus_max_concurrent),
     Application.get_env(:cyfr, :opus_max_concurrent_per_tenant) ||
       default(:opus_max_concurrent_per_tenant)}
  end

  @doc "How often the worker watch asks each worker service for its status (`CYFR_LOCUS_RUNTIME_WATCH_POLL_MS`)."
  @spec worker_watch_poll_ms() :: pos_integer()
  def worker_watch_poll_ms do
    Application.get_env(:cyfr, :locus_runtime_watch_poll_ms) ||
      default(:locus_runtime_watch_poll_ms)
  end

  @doc "The polls a worker service may miss in a row (`CYFR_LOCUS_RUNTIME_WATCH_MISSES`)."
  @spec worker_watch_misses() :: pos_integer()
  def worker_watch_misses do
    Application.get_env(:cyfr, :locus_runtime_watch_misses) ||
      default(:locus_runtime_watch_misses)
  end

  @doc "How long the backends service runs a program's backends unrenewed (`CYFR_LOCUS_BACKENDS_LEASE_MS`)."
  @spec backends_lease_ms() :: pos_integer()
  def backends_lease_ms do
    Application.get_env(:cyfr, :locus_backends_lease_ms) || default(:locus_backends_lease_ms)
  end

  @doc "How long a stdio backend runs without a tool call (`CYFR_LOCUS_BACKENDS_IDLE_MS`)."
  @spec backends_idle_ms() :: pos_integer()
  def backends_idle_ms do
    Application.get_env(:cyfr, :locus_backends_idle_ms) || default(:locus_backends_idle_ms)
  end

  @doc """
  The bytes the program sessions of one athanor may hold together, one
  value for every owner (`CYFR_ATHANOR_PROGRAM_MEMORY_BYTES`); `nil`, none.
  """
  @spec athanor_program_memory_bytes() :: pos_integer() | nil
  def athanor_program_memory_bytes do
    Application.get_env(:cyfr, :athanor_program_memory_bytes) ||
      default(:athanor_program_memory_bytes)
  end

  @doc """
  A bucket keyed by a client address, `{max, window_ms}`: `:mcp`'s
  (`CYFR_MCP_RATE_LIMIT_MAX`, `CYFR_MCP_RATE_LIMIT_WINDOW_MS`), or
  `:api`'s (`CYFR_API_RATE_LIMIT_MAX`, `CYFR_API_RATE_LIMIT_WINDOW_MS`),
  each of whose pair, unset, is the MCP pair's value.
  """
  @spec rate_limit(:mcp | :api) :: {pos_integer(), pos_integer()}
  def rate_limit(:mcp) do
    {Application.get_env(:cyfr, :mcp_rate_limit_max) || default(:mcp_rate_limit_max),
     Application.get_env(:cyfr, :mcp_rate_limit_window_ms) || default(:mcp_rate_limit_window_ms)}
  end

  def rate_limit(:api) do
    {mcp_max, mcp_window} = rate_limit(:mcp)

    {Application.get_env(:cyfr, :api_rate_limit_max) || mcp_max,
     Application.get_env(:cyfr, :api_rate_limit_window_ms) || mcp_window}
  end

  @doc "Webhook deliveries one client address may make per minute across every slug (`CYFR_WEBHOOK_PER_IP_RATE_LIMIT_MAX`)."
  @spec webhook_per_ip_rate_limit_max() :: pos_integer()
  def webhook_per_ip_rate_limit_max do
    Application.get_env(:cyfr, :webhook_per_ip_rate_limit_max) ||
      default(:webhook_per_ip_rate_limit_max)
  end

  # A machine setting's default where the environment does not set it:
  # the roster's, its one declaration.
  defp default(key), do: Cyfr.Platform.Settings.Roster.machine(:cyfr, key).default

  @doc """
  Check a key base: `CYFR_SECRET_KEY_BASE` as `config/runtime.exs` reads
  it, which signs sessions and credentials and is no key to data at rest.
  Refused when blank
  after trimming, or shorter than #{@secret_key_base_bytes} bytes,
  the least Plug's cookie store accepts. The length is `byte_size` of the
  value as given, never trimmed: the salts hash its exact bytes. The
  message names the variable and the reason, never the value.
  """
  @spec check_secret_key_base(String.t()) :: :ok | {:error, String.t()}
  def check_secret_key_base(key_base) when is_binary(key_base) do
    cond do
      String.trim(key_base) == "" ->
        {:error, secret_key_base_refusal("is blank")}

      byte_size(key_base) < @secret_key_base_bytes ->
        {:error, secret_key_base_refusal("is shorter than #{@secret_key_base_bytes} bytes")}

      true ->
        :ok
    end
  end

  defp secret_key_base_refusal(reason),
    do: "CYFR_SECRET_KEY_BASE #{reason}; generate one with `openssl rand -base64 48`"

  # The setting a refused field of the description comes from.
  @description_settings %{
    id: "CYFR_INSTANCE_ID",
    database: "CYFR_DATABASE_PATH",
    storage: "CYFR_DATA_PATH, or CYFR_STORAGE and the CYFR_S3_ settings",
    keyring: "CYFR_CRYPTO_KEYRING",
    addresses: "CYFR_BROWSER with CYFR_PUBLIC_URL, and CYFR_LINK_PUBLIC",
    link: "CYFR_LINK with CYFR_LINK_PUBLIC",
    setup_token: "CYFR_SETUP_TOKEN"
  }

  # The CYFR's own settings, which `config/runtime.exs` hands over as
  # written and the description alone reads and refuses.
  @instance_settings ~w(
    CYFR_CRYPTO_KEYRING CYFR_CRYPTO_KEYRING_FINGERPRINT_ACCEPT CYFR_LINK_PUBLIC
    CYFR_SETUP_TOKEN CYFR_STORAGE CYFR_S3_BUCKET CYFR_S3_REGION CYFR_S3_ACCESS_KEY_ID
    CYFR_S3_SECRET_ACCESS_KEY CYFR_S3_ENDPOINT CYFR_S3_PREFIX CYFR_S3_PATH_STYLE
    CYFR_S3_RECEIVE_TIMEOUT_MS
  )

  @doc """
  The CYFR's own settings `getenv` sets, as written, for
  `config/runtime.exs` to keep under `:cyfr, :instance_settings`: its
  keyring and the fingerprint it accepts, its link's public key, its setup
  token and its storage. The boot parses none of them, so a host whose
  environment names no CYFR boots; `instance_description/0` parses and
  refuses them by name. The map holds the keyring, the setup token and the
  S3 secret as written: nothing logs or inspects it, and a refusal names a
  setting, never its value.
  """
  @spec instance_settings(getenv) :: %{String.t() => String.t()}
  def instance_settings(getenv) when is_function(getenv, 1) do
    @instance_settings
    |> Enum.map(&{&1, getenv.(&1)})
    |> Enum.reject(fn {_name, value} -> value in [nil, ""] end)
    |> Map.new()
  end

  @doc """
  The description of the CYFR this environment configures
  (`Cyfr.Instances.Description`). Its own settings (`instance_settings/1`,
  kept by `config/runtime.exs`) are parsed here and nowhere earlier: its
  keyring (`crypto_keyring/2`, required of a release; unset elsewhere, the
  config file's `:sanctum, :crypto_keyring`) and the fingerprint it
  accepts, its private address (`resolve_link/3` on the loopback
  listener's port), its link's public key when the host's link is on
  (`:cyfr, :link`), its setup token, and its storage (`resolve_storage/1`,
  local under `:cyfr, :data_path`). Its id, its database file and its
  browser address are the application environment's (`CYFR_INSTANCE_ID`,
  the paths and the access settings). It starts nothing. A description the
  environment cannot make raises, naming the setting and never a value.
  """
  @spec instance_description() :: Cyfr.Instances.Description.t()
  def instance_description do
    settings = Application.get_env(:cyfr, :instance_settings, %{})
    getenv = &Map.get(settings, &1)

    fields = %{
      id: Application.get_env(:cyfr, :instance_id),
      database: Application.get_env(:cyfr, :database),
      storage: instance_storage!(getenv),
      keyring: %{
        ring: instance_keyring!(getenv),
        accept: getenv.("CYFR_CRYPTO_KEYRING_FINGERPRINT_ACCEPT")
      },
      addresses: instance_addresses!(getenv),
      link:
        if(Application.get_env(:cyfr, :link, :off) == :on,
          do: {:on, link_public(getenv.("CYFR_LINK_PUBLIC"))},
          else: :off
        ),
      setup_token: instance_setup_token!(getenv)
    }

    case Cyfr.Instances.Description.new(fields) do
      {:ok, description} ->
        description

      {:error, {field, sentence}} ->
        raise "[Cyfr] FATAL: #{sentence} Its setting is " <>
                Map.get(@description_settings, field, "unknown") <> "."
    end
  end

  defp instance_storage!(getenv) do
    case resolve_storage(getenv) do
      {:ok, :local} -> {:local, Application.get_env(:cyfr, :data_path)}
      {:ok, s3} -> s3
      {:error, message} -> raise "[Cyfr] FATAL: " <> message
    end
  end

  defp instance_keyring!(getenv) do
    case crypto_keyring(getenv, release?()) do
      {:ok, nil} -> Application.get_env(:sanctum, :crypto_keyring)
      {:ok, ring} -> ring
      {:error, message} -> raise "[Cyfr] FATAL: " <> message
    end
  end

  # The setup token `cyfr up` writes, optional: it admits the CYFR's
  # first person (`Sanctum.Newcomer`), and unset, setup opens nothing.
  defp instance_setup_token!(getenv) do
    token = getenv.("CYFR_SETUP_TOKEN")

    if is_nil(token) or Prima.Device.setup_token?(token),
      do: token,
      else:
        raise(
          "[Cyfr] FATAL: CYFR_SETUP_TOKEN must be exactly 64 lowercase hexadecimal " <>
            "characters (32 random bytes)."
        )
  end

  defp instance_addresses!(getenv) do
    case instance_addresses(
           Application.get_env(:sanctum, :browser, :none),
           Application.get_env(:sanctum, :browser_address),
           getenv.("CYFR_LINK_PUBLIC"),
           Application.fetch_env!(:cyfr, :loopback_port),
           release?()
         ) do
      {:ok, addresses} ->
        addresses

      {:error, %{code: code, payload: payload}} ->
        raise "[Cyfr] FATAL: " <> Prima.Refusal.message({code, payload})
    end
  end

  @doc """
  The two addresses of the CYFR this environment configures, as its
  description holds them: its private address, from its link's public
  key as the boot read it (`resolve_link/3` on the loopback listener's
  `port`), and its browser address, `{kind, address}`, or `nil` with
  `none`, from the boot's resolved access (`resolve_access/1`'s browser
  and browser address). `proxy` with no browser address of the machine's
  own is a hosting machine's, whose release reads no CYFR from its
  environment: a CYFR refuses it, before its link key, with the sentence
  that names `cyfr access browser proxy --domain <your domain>`, as the
  access engine refuses an ordinary machine's `.env` holding it
  (`tests/fixtures/access.json`'s `heads`). A refusal is
  `resolve_access/1`'s shape.
  """
  @spec instance_addresses(
          :none | :tailnet | :domain | :proxy,
          String.t() | nil,
          String.t() | nil,
          pos_integer(),
          boolean()
        ) ::
          {:ok, %{private: String.t(), browser: {atom(), String.t()} | nil}}
          | {:error, access_refusal()}
  def instance_addresses(:proxy, nil, _link, _port, _release?) do
    reason = {:access_domain_host_invalid, %{browser: "proxy", host: "localhost"}}

    {:error,
     %{
       code: elem(reason, 0),
       class: Prima.Refusal.classify(reason).class,
       payload: elem(reason, 1)
     }}
  end

  def instance_addresses(browser, address, link, port, release?)
      when browser in [:none, :tailnet, :domain, :proxy] do
    with {:ok, private} <- resolve_link(link, port, release?) do
      {:ok, %{private: private, browser: if(browser == :none, do: nil, else: {browser, address})}}
    end
  end

  @keyring_form ~s({"primary":"label","keys":{"label":"<base64, at least 32 bytes>"}})

  @doc """
  The at-rest keyring `CYFR_CRYPTO_KEYRING` names, as JSON
  `{"primary": label, "keys": {label: base64 of at least 32 bytes}}`:
  labels an envelope can carry, no two keys alike, and a primary that is
  one of the keys. A CYFR's keyring is its own configuration and nothing
  derives one, so unset it is refused when `required?` (a production
  boot), and otherwise `{:ok, nil}`: a development boot keeps its config
  file's keyring. A refusal names what is wrong by its place in the ring
  and the rule it breaks; it shows no value, label or fragment of the
  ring, since an operator's slip (a key where its label belongs) would
  otherwise put the key in the boot's log.
  """
  @spec crypto_keyring(getenv, boolean()) ::
          {:ok, %{primary: String.t(), keys: %{String.t() => binary()}} | nil}
          | {:error, String.t()}
  def crypto_keyring(getenv, required?) when is_function(getenv, 1) and is_boolean(required?) do
    case getenv.("CYFR_CRYPTO_KEYRING") do
      unset when unset in [nil, ""] and required? ->
        {:error,
         "CYFR_CRYPTO_KEYRING is not set. It is the keyring this CYFR seals its " <>
           "secrets with, and nothing derives it: `cyfr up` writes one into each " <>
           "new .env, and a CYFR that holds data needs the keyring that data was " <>
           "sealed with, as JSON #{@keyring_form}."}

      unset when unset in [nil, ""] ->
        {:ok, nil}

      json ->
        crypto_keyring_json(json)
    end
  end

  @doc """
  The keyring a JSON text holds, in `CYFR_CRYPTO_KEYRING`'s form and
  under its rules (`crypto_keyring/2`): the one reader of a keyring, which
  the ordinary release's description and a hosted CYFR's secrets folder
  share. A refusal shows no value, label or fragment of the text.
  """
  @spec crypto_keyring_json(String.t()) ::
          {:ok, %{primary: String.t(), keys: %{String.t() => binary()}}} | {:error, String.t()}
  def crypto_keyring_json(json) when is_binary(json) do
    with {:ok, %{"primary" => primary, "keys" => keys}}
         when is_binary(primary) and primary != "" and is_map(keys) and map_size(keys) > 0 <-
           Jason.decode(json),
         {:ok, decoded} <- decode_keys(keys),
         :ok <- primary_among(primary, decoded),
         :ok <- distinct_key_material(decoded) do
      {:ok, %{primary: primary, keys: decoded}}
    else
      {:error, message} when is_binary(message) -> {:error, message}
      _ -> {:error, "CYFR_CRYPTO_KEYRING must be JSON of the form #{@keyring_form}"}
    end
  end

  defp decode_keys(keys) do
    Enum.reduce_while(keys, {:ok, %{}}, fn {label, b64}, {:ok, acc} ->
      with :ok <- key_label(label),
           {:ok, bin} when byte_size(bin) >= 32 <- decode64(b64) do
        {:cont, {:ok, Map.put(acc, label, bin)}}
      else
        {:error, message} when is_binary(message) ->
          {:halt, {:error, message}}

        _ ->
          {:halt,
           {:error, "every key in CYFR_CRYPTO_KEYRING's keys must be base64 of at least 32 bytes"}}
      end
    end)
  end

  defp decode64(b64) when is_binary(b64), do: Base.decode64(b64)
  defp decode64(_other), do: :error

  # The envelope stores the label as `byte_size(label)::8`, so a label of 256
  # bytes or more writes a length byte that does not describe it and produces
  # ciphertext nothing can ever parse back. An empty label is refused for the
  # matching reason at the other end: `Sanctum.Cipher.envelope/1` requires
  # `llen > 0`, so a zero-length label decrypts fine but reads as `unknown` to
  # the rotation audit and aborts a rotation run.
  defp key_label(""), do: {:error, "a label in CYFR_CRYPTO_KEYRING's keys is empty"}

  defp key_label(label) when is_binary(label) and byte_size(label) > 255 do
    {:error,
     "a label in CYFR_CRYPTO_KEYRING's keys is longer than 255 bytes; the envelope " <>
       "stores the length in one byte, so labels must be 1..255 bytes"}
  end

  defp key_label(label) when is_binary(label), do: :ok

  defp primary_among(primary, decoded) do
    if Map.has_key?(decoded, primary),
      do: :ok,
      else: {:error, "CYFR_CRYPTO_KEYRING's primary must name an entry in its keys"}
  end

  # Two labels over the same bytes are not two keys. The derived key is a
  # function of the master material and the purpose — not the label (the label
  # is bound in the AAD, which is what stops a row from being read under
  # another label, but it does not change the key). So "rotating" by adding a
  # new label over the same material re-encrypts every row under the key it
  # already had, while `Sanctum.Cipher.Rotation.audit/0` — which reports label
  # distribution — calls the run a success. Refuse the shape at boot rather
  # than let an operator believe they rotated.
  defp distinct_key_material(decoded) do
    materials = Map.values(decoded)

    if length(Enum.uniq(materials)) == length(materials) do
      :ok
    else
      {:error,
       """
       CYFR_CRYPTO_KEYRING reuses the same key material under \
       more than one label.

       The derived key depends on the material and the purpose, not on the \
       label, so these labels are one key wearing several names. Re-encrypting \
       onto one of them would report a completed rotation while leaving every \
       row under the key it already had. Give the new label fresh material \
       (32+ random bytes), or drop it.
       """}
    end
  end

  @doc """
  Resolve the filesystem roots from the environment (release runtime):

    * `CYFR_DATA_PATH` — the one runtime storage root (default `"data"`)
    * `CYFR_SEED_PATH` — the seed tree every athanor is provisioned from:
      the shipped entries under `entries/` and the Aqua template under
      `aqua/`
      (default `"seed"`)
    * `CYFR_DATABASE_PATH` — the SQLite file (default `cyfr.db` under the
      data root)

  Every path comes back expanded. Set-or-default, never silent fallback: an
  unset variable takes its default, a set-but-blank one fails the boot.
  Returns `{:ok, %{base_path: _, seed_path: _, database_path: _}}` or
  `{:error, message}`.
  """
  @spec resolve_paths(getenv) :: {:ok, map()} | {:error, String.t()}
  def resolve_paths(getenv) when is_function(getenv, 1) do
    with {:ok, base} <- path_var(getenv, "CYFR_DATA_PATH", "data"),
         {:ok, seed} <- path_var(getenv, "CYFR_SEED_PATH", "seed"),
         {:ok, db} <- path_var(getenv, "CYFR_DATABASE_PATH", Path.join(base, "cyfr.db")) do
      {:ok, %{base_path: base, seed_path: seed, database_path: db}}
    end
  end

  defp path_var(getenv, var, default) do
    case getenv.(var) do
      nil ->
        {:ok, Path.expand(default)}

      value ->
        case String.trim(value) do
          "" -> {:error, "#{var} is set but blank; unset it or give it a path."}
          path -> {:ok, Path.expand(path)}
        end
    end
  end

  @doc """
  Resolve the storage reserve (`Cyfr.StorageReserve`) for a deployment
  whose SQLite file is `database_path`:

    * `CYFR_STORAGE_RESERVE_BYTES` — the mark and the reserve file's size,
      a whole number of bytes from 1 to 1 TiB (default 64 MiB). 0 is
      refused: a home with no reserve has no room left to revoke in, a
      security bound rather than a capacity ceiling.
    * `CYFR_STORAGE_RESERVE_PATH` — the directory holding the reserve file,
      whose filesystem the reserve guards (default the database's
      directory).

  Whether the path exists, is writable and reports its free space is the
  boot's check on the host it runs on (`Cyfr.StorageReserve`). Returns
  `{:ok, %{bytes: _, path: path}}` or `{:error, message}`.
  """
  @spec resolve_storage_reserve(getenv, Path.t()) ::
          {:ok, %{bytes: pos_integer(), path: Path.t()}} | {:error, String.t()}
  def resolve_storage_reserve(getenv, database_path)
      when is_function(getenv, 1) and is_binary(database_path) do
    with {:ok, bytes} <-
           Prima.EnvValue.bytes(
             getenv,
             "CYFR_STORAGE_RESERVE_BYTES",
             1..@max_storage_reserve_bytes
           ),
         {:ok, path} <- storage_reserve_path(getenv, database_path) do
      {:ok, %{bytes: bytes || @default_storage_reserve_bytes, path: path}}
    end
  end

  defp storage_reserve_path(getenv, database_path) do
    case getenv.("CYFR_STORAGE_RESERVE_PATH") do
      nil -> {:ok, Path.dirname(Path.expand(database_path))}
      _set -> path_var(getenv, "CYFR_STORAGE_RESERVE_PATH", nil)
    end
  end

  @doc """
  Resolve `CYFR_DB_POOL_SIZE`: a positive integer, or `default` where it is
  unset (20, the ordinary release's; the hosting release passes its own,
  `Enterprise.Hosting.ConfigProvider`).
  """
  @spec resolve_pool_size(getenv, pos_integer()) :: {:ok, pos_integer()} | {:error, String.t()}
  def resolve_pool_size(getenv, default \\ 20)
      when is_function(getenv, 1) and is_integer(default) and default > 0,
      do: parse_pool_size(getenv.("CYFR_DB_POOL_SIZE"), default)

  @doc """
  Resolve the storage backend from `CYFR_STORAGE` (`local` default | `s3`).

  Returns `{:ok, :local}`, `{:ok, {:s3, opts}}` (the options of the CYFR's
  `{:s3, options}` storage, `Cyfr.Instances.Description`), or `{:error, _}`.
  """
  @spec resolve_storage(getenv) ::
          {:ok, :local} | {:ok, {:s3, keyword()}} | {:error, String.t()}
  def resolve_storage(getenv) when is_function(getenv, 1) do
    case (getenv.("CYFR_STORAGE") || "local") |> String.trim() |> String.downcase() do
      "" -> {:ok, :local}
      "local" -> {:ok, :local}
      "s3" -> s3_config(getenv)
      other -> {:error, ~s(Unknown CYFR_STORAGE="#{other}"; expected "local" or "s3".)}
    end
  end

  @doc """
  Resolve and validate the S3 adapter options.

  Required: bucket, region, access key id, secret access key. Optional:
  endpoint, key prefix, path-style addressing. Keys match what
  `Arca.Adapters.S3` reads from a CYFR's `{:s3, options}` storage.

  > #### Secret handling {: .warning}
  >
  > The returned opts carry `:secret_access_key`. Never `inspect/1`, log, or
  > echo these opts (the error path here names only missing env *vars*, never
  > values). Callers must keep them out of telemetry and crash reports.
  """
  @spec s3_config(getenv) :: {:ok, {:s3, keyword()}} | {:error, String.t()}
  def s3_config(getenv) when is_function(getenv, 1) do
    required = [
      {"CYFR_S3_BUCKET", :bucket},
      {"CYFR_S3_REGION", :region},
      {"CYFR_S3_ACCESS_KEY_ID", :access_key_id},
      {"CYFR_S3_SECRET_ACCESS_KEY", :secret_access_key}
    ]

    resolved = for {var, key} <- required, into: %{}, do: {key, blank_to_nil(getenv.(var))}
    missing = for {var, key} <- required, is_nil(resolved[key]), do: var

    with [] <- missing,
         # Use the configured receive timeout for object-store requests.
         {:ok, receive_timeout_ms} <-
           positive_int(getenv.("CYFR_S3_RECEIVE_TIMEOUT_MS"), "CYFR_S3_RECEIVE_TIMEOUT_MS"),
         {:ok, path_style} <- Prima.EnvValue.switch(getenv, "CYFR_S3_PATH_STYLE", false) do
      opts =
        [
          bucket: resolved.bucket,
          region: resolved.region,
          access_key_id: resolved.access_key_id,
          secret_access_key: resolved.secret_access_key,
          endpoint: blank_to_nil(getenv.("CYFR_S3_ENDPOINT")),
          prefix: blank_to_nil(getenv.("CYFR_S3_PREFIX")),
          path_style: path_style,
          receive_timeout_ms: receive_timeout_ms
        ]
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)

      {:ok, {:s3, opts}}
    else
      {:error, message} -> {:error, message}
      _missing -> {:error, "CYFR_STORAGE=s3 requires #{Enum.join(missing, ", ")}."}
    end
  end

  @doc """
  Resolve the worker services runs are dispatched to from `CYFR_LOCUS_RUNTIME_WORKERS`:
  comma-separated `<service_id>=<url>` entries, default
  `wrk_local=http://127.0.0.1:4200`. A service id is `wrk_` followed by 1
  to 64 letters, digits, `_` or `-`, the id its key derives over
  (`Prima.WorkerAuth.worker_key/2`), and a URL is the base URL of its
  listener (`Prima.WorkerWire.base_url/1`). Answers the
  `t:Prima.WorkerAPI.endpoint/0` entries in order, each running any
  reagent; a malformed entry or a repeated id is an error naming it.
  """
  @spec resolve_workers(getenv) :: {:ok, [Prima.WorkerAPI.endpoint()]} | {:error, String.t()}
  def resolve_workers(getenv) when is_function(getenv, 1) do
    entries =
      (blank_to_nil(getenv.("CYFR_LOCUS_RUNTIME_WORKERS")) || @default_workers)
      |> String.split(",")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, acc} ->
      case worker_entry(entry) do
        {:ok, %{id: id} = endpoint} ->
          if Enum.any?(acc, &(&1.id == id)),
            do:
              {:halt,
               {:error, "CYFR_LOCUS_RUNTIME_WORKERS names the service #{inspect(id)} twice."}},
            else: {:cont, {:ok, acc ++ [endpoint]}}

        :error ->
          {:halt,
           {:error,
            "CYFR_LOCUS_RUNTIME_WORKERS entry #{inspect(entry)} is not <service_id>=<url>: a service id " <>
              "is `wrk_` followed by 1 to 64 letters, digits, `_` or `-`, and a URL is " <>
              "http or https with a host name, an IPv4 address or an IPv6 address in " <>
              "brackets, and no path."}}
      end
    end)
  end

  defp worker_entry(entry) do
    with [id, url] <- String.split(entry, "=", parts: 2),
         id = String.trim(id),
         true <- Regex.match?(@service_id, id),
         {:ok, base} <- Prima.WorkerWire.base_url(String.trim(url)) do
      {:ok, %{id: id, url: base, reagents: nil}}
    else
      _ -> :error
    end
  end

  @doc """
  Resolve where CYFR's host API listener binds (`Opus.HostListener`)
  and the address this member is reached at: `CYFR_HOST_API_BIND`, an IPv4
  or IPv6 address (default `127.0.0.1`), `CYFR_HOST_API_PORT`, a port from
  1 to 65535 (default 4300), and `CYFR_HOST_API_URL`, the base URL a
  worker service reaches this member's host API at, read as
  `Prima.WorkerWire.host_url/1` reads it: a worker calls CYFR over IPv4
  alone, so its host is a name or an IPv4 address, never an IPv6 literal.
  Set-or-default: a set value that is none of those is an error naming it.

  `CYFR_HOST_API_URL` has no default, because a member cannot discover the
  name a worker reaches it by: a bind address says which interfaces it
  answers on, never which address anything else routes to. Unset, the
  assignments this member issues carry no address and a worker posts their
  host calls to the address it is configured with (`LOCUS_RUNTIME_HOST_API_URL`).
  """
  @spec resolve_host_api(getenv) ::
          {:ok, %{bind: :inet.ip_address(), port: :inet.port_number(), url: String.t() | nil}}
          | {:error, String.t()}
  def resolve_host_api(getenv) when is_function(getenv, 1) do
    with {:ok, bind} <- host_api_bind(blank_to_nil(getenv.("CYFR_HOST_API_BIND"))),
         {:ok, port} <- host_api_port(blank_to_nil(getenv.("CYFR_HOST_API_PORT"))),
         {:ok, url} <- host_api_url(blank_to_nil(getenv.("CYFR_HOST_API_URL"))) do
      {:ok, %{bind: bind, port: port, url: url}}
    end
  end

  defp host_api_url(nil), do: {:ok, nil}

  defp host_api_url(text) do
    case Prima.WorkerWire.host_url(text) do
      {:ok, url} ->
        {:ok, url}

      :error ->
        {:error,
         "CYFR_HOST_API_URL=#{inspect(text)} is not an http or https URL with a host name or " <>
           "IPv4 address and no path (the address a worker service reaches this server's " <>
           "host API at, such as http://cyfr:4300)."}
    end
  end

  defp host_api_bind(nil), do: {:ok, @default_host_api_bind}

  defp host_api_bind(text) do
    case :inet.parse_address(String.to_charlist(text)) do
      {:ok, ip} ->
        {:ok, ip}

      {:error, _} ->
        {:error, "CYFR_HOST_API_BIND=#{inspect(text)} is not an IPv4 or IPv6 address."}
    end
  end

  defp host_api_port(nil), do: {:ok, @default_host_api_port}

  defp host_api_port(text) do
    case Integer.parse(text) do
      {port, ""} when port in 1..65_535 -> {:ok, port}
      _ -> {:error, "CYFR_HOST_API_PORT=#{inspect(text)} is not a port from 1 to 65535."}
    end
  end

  @doc """
  Resolve Locus's builds role, which this server sends its builds to
  (`Compendium.Builds.Client`), from `CYFR_LOCUS_BUILDS_KEY`, the builds
  key as 64 hexadecimal digits, the same key as `LOCUS_BUILDS_KEY` in
  Locus. Builds run in the Locus that serves the backends role: the role
  listens at the host of `CYFR_LOCUS_BACKENDS_URL`, on the builds role's
  port (`Prima.LocusRoles`). Answers `{:ok, nil}` when the key is unset —
  this server builds nothing — and `{:ok, %{url: url, key: key}}`, the
  values `config :cyfr, :locus_builds_url` and `:locus_builds_key` take,
  when it is set beside the backends URL. The key without that URL, or a
  value of another form, is an error naming the variable and never the
  key's text.
  """
  @spec resolve_locus_builds(getenv) ::
          {:ok, %{url: String.t(), key: <<_::256>>} | nil} | {:error, String.t()}
  def resolve_locus_builds(getenv) when is_function(getenv, 1) do
    with {:ok, key} <- Prima.EnvValue.hex_key(getenv, "CYFR_LOCUS_BUILDS_KEY"),
         {:ok, backends} <- Prima.EnvValue.url(getenv, "CYFR_LOCUS_BACKENDS_URL") do
      case {key, backends} do
        {nil, _backends} ->
          {:ok, nil}

        {_key, nil} ->
          {:error,
           "CYFR_LOCUS_BUILDS_KEY is set but CYFR_LOCUS_BACKENDS_URL is not; builds run in " <>
             "the Locus that serves the backends, at its host. Set it, or leave the key " <>
             "empty to build nothing."}

        {key, backends} ->
          builds = %{URI.parse(backends) | port: Prima.LocusRoles.role!(:builds).port}
          {:ok, %{url: URI.to_string(builds), key: key}}
      end
    end
  end

  @doc "The address the host API listener binds (`CYFR_HOST_API_BIND`, default loopback)."
  @spec host_api_bind() :: :inet.ip_address()
  def host_api_bind, do: Application.get_env(:cyfr, :host_api_bind, @default_host_api_bind)

  @doc """
  The port the host API listener binds (`CYFR_HOST_API_PORT`, default 4300).
  The suite binds 0 and asks the listener which port it was given.
  """
  @spec host_api_port() :: :inet.port_number()
  def host_api_port, do: Application.get_env(:cyfr, :host_api_port, @default_host_api_port)

  @doc """
  The base URL a worker service reaches this member's host API at
  (`CYFR_HOST_API_URL`), which every assignment this member issues names,
  or `nil` when the deployment has not been told one.
  """
  @spec host_api_url() :: String.t() | nil
  def host_api_url, do: Application.get_env(:cyfr, :host_api_url)

  # ── access ─────────────────────────────────────────────────────────────────

  @typedoc """
  What the boot read, for `resolve_access/1`: the names and values the
  release read from `.env` itself (`Cyfr.EnvFiles.source!/2` with
  `side_effect: false`), or `nil` when it read none, as in the compose
  container, where `.env` arrives through `env_file`; the environment as
  `config/runtime.exs` merges it; and whether this is a release, or a dev
  or test run, where an unset kind is `none`.
  """
  @type access_input :: %{
          file: %{optional(String.t()) => String.t()} | nil,
          process: %{optional(String.t()) => String.t()},
          release?: boolean()
        }

  @type access_head :: %{optional(String.t()) => String.t() | pos_integer() | [String.t()]}

  @type access :: %{
          browser: :none | :tailnet | :domain | :proxy,
          exposure: :public | :private,
          head: access_head(),
          canonical: String.t(),
          digest: String.t(),
          browser_address: String.t() | nil,
          listeners: %{
            loopback: {String.t(), pos_integer()},
            proxy: {String.t(), pos_integer()} | :none,
            published: {String.t(), pos_integer()} | :none,
            tunnel: String.t() | :none
          },
          trust: :none | {:cidrs, [String.t()]} | {:hops, 0..16},
          hsts: :none | :endpoint_on_proxy | :caddy,
          assertion: :absent | :process
        }

  @type access_refusal :: %{code: atom(), class: Prima.Refusal.class(), payload: map()}

  # Every name the resolver reads. A name `.env` and the merged environment
  # assign differently is a source conflict; the compose file's assertion
  # has its own rule.
  @access_keys ~w(CADDY_ACME_EMAIL CYFR_BIND_ADDRESS CYFR_BROWSER CYFR_HOST CYFR_LINK
                 CYFR_LINK_SOCKET CYFR_PORT CYFR_PROXY_BIND_ADDRESS CYFR_PROXY_PORT CYFR_PROXY_PUBLISH CYFR_PUBLIC_URL
                 CYFR_TAILNET_NODE_ID CYFR_TRUSTED_PROXY_CIDRS CYFR_TRUSTED_PROXY_HOPS)
  @assertion "CYFR_LOCAL_INGRESS_ASSERTED"

  @default_port 4000
  @default_bind "127.0.0.1"
  @default_proxy_port 4001
  @default_proxy_hops 1
  @default_publish "127.0.0.1:4001"
  @default_socket "/run/cyfr-link/endpoint.sock"
  # The longest path a Unix socket's address holds before its terminating
  # NUL: a longer one fails to listen with a bare `einval`.
  @socket_max 107
  @browsers ~w(none tailnet domain proxy)

  @dns_label ~r/\A[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\z/
  @node_id ~r/\A[A-Za-z0-9._-]{1,128}\z/
  @digits ~r/\A[0-9]{1,5}\z/

  @doc """
  Resolve how this server is reached from what the boot read
  (`t:access_input/0`): `{:ok, access}`, or `{:error, %{code, class,
  payload}}`, a `Prima.Refusal` row whose sentence
  (`Prima.Refusal.message({code, payload})`) the boot prints after
  `[Cyfr] FATAL:`. Blank values count as unset.

  A value that is not UTF-8, in `.env` or the merged environment, is
  refused first, by the first such name in byte order and without its
  value, since no other rule can read it. Then, when several refusals
  apply, the first in this order is answered: a source conflict (the
  first such name in byte order), the assertion assigned in `.env`, the
  kind, `CYFR_BROWSER` (unset in a release, then unknown), the host, the
  node id, the public URL, a key outside its kind (the email, the node
  id, then where the proxy listener is published), a malformed port,
  the link (`CYFR_LINK`, `on` or `off`, unset is `off`), a malformed
  address, assertion or proxy trust, with `proxy` where the proxy
  listener is published and then a trust left unstated, a proxy listener
  on the loopback listener's port at an address it overlaps, with the
  link on a tunnel listener's socket that is not a clean absolute path of
  at most 107 bytes (`CYFR_LINK_SOCKET`, default
  `/run/cyfr-link/endpoint.sock`), and the loopback listener's bind. `tests/fixtures/access.json` holds the
  answers; the access engine reads the same file.

  Exposure is `:public` for `domain` and `proxy`, `:private` for `none`
  and `tailnet`. The browser address is `CYFR_PUBLIC_URL`, and `nil` for
  `none`; the private address every server has is `resolve_link/3`'s.
  `proxy` with `CYFR_HOST` `localhost` and no `CYFR_PUBLIC_URL` has no
  browser address of the machine's own: a hosting machine's, where each
  request's host chooses among its CYFRs. Both releases boot it; a CYFR's
  description refuses it (`instance_addresses/5`).
  """
  @spec resolve_access(access_input()) :: {:ok, access()} | {:error, access_refusal()}
  def resolve_access(%{file: file, process: process, release?: release?})
      when (is_map(file) or is_nil(file)) and is_map(process) and is_boolean(release?) do
    get = fn key -> blank_to_nil(Map.get(process, key)) end

    result =
      with :ok <- access_encoding(file || %{}, process),
           :ok <- access_sources(file || %{}, process),
           {:ok, browser} <- access_browser(get.("CYFR_BROWSER"), release?),
           {:ok, head} <- access_head(browser, get),
           {:ok, settings} <- access_settings(head, get),
           :ok <- access_bind(settings) do
        %{canonical: canonical, digest: digest} = access_digest(head)

        {:ok,
         %{
           browser:
             Map.fetch!(
               %{"none" => :none, "tailnet" => :tailnet, "domain" => :domain, "proxy" => :proxy},
               browser
             ),
           exposure: if(browser in ["domain", "proxy"], do: :public, else: :private),
           head: head,
           canonical: canonical,
           digest: digest,
           browser_address: head["public_url"],
           listeners: %{
             loopback: settings.bind,
             proxy: settings.proxy,
             published: settings.published,
             tunnel: settings.tunnel
           },
           trust: settings.trust,
           hsts:
             Map.fetch!(
               %{
                 "none" => :none,
                 "tailnet" => :endpoint_on_proxy,
                 "domain" => :caddy,
                 "proxy" => :endpoint_on_proxy
               },
               browser
             ),
           assertion: settings.assertion
         }}
      end

    case result do
      {:error, {code, payload}} ->
        {:error,
         %{code: code, class: Prima.Refusal.classify({code, payload}).class, payload: payload}}

      ok ->
        ok
    end
  end

  @doc """
  A head's complete compose selection: the profile of the proxy the stack
  runs for the kind, `tailnet` or `domain`, none for `none` and for
  `proxy`, whose proxy is the person's own; then `link`, the link
  service's, while the link is on.
  """
  @spec access_profiles(String.t(), boolean()) :: [String.t()]
  def access_profiles(browser, link?) when browser in @browsers and is_boolean(link?) do
    proxy = if browser in ["tailnet", "domain"], do: [browser], else: []
    if link?, do: proxy ++ ["link"], else: proxy
  end

  @doc """
  An access head's canonical JSON (`Prima.JCS`) and its digest,
  `Prima.JCS.hash/1`'s form. A head carries only the keys that hold a value.
  """
  @spec access_digest(access_head()) :: %{canonical: String.t(), digest: String.t()}
  def access_digest(head) when is_map(head) do
    {:ok, canonical} = Prima.JCS.encode(head)
    %{canonical: canonical, digest: Prima.Digest.sha256(canonical)}
  end

  @doc "Whether `name` is a tailnet machine name, `<machine>.<tailnet>.ts.net`, in lowercase."
  @spec tailnet_name?(String.t()) :: boolean()
  def tailnet_name?(name) when is_binary(name) do
    case String.split(name, ".") do
      [machine, tailnet, "ts", "net"] -> dns_label?(machine) and dns_label?(tailnet)
      _ -> false
    end
  end

  @doc """
  Whether `id` is a node id this server stores: 1 to 128 bytes of
  `[A-Za-z0-9._-]`, compared byte for byte. Tailscale's stable node id has
  no format of its own, so the grammar is CYFR's.
  """
  @spec tailnet_node_id?(String.t()) :: boolean()
  def tailnet_node_id?(id) when is_binary(id), do: Regex.match?(@node_id, id)

  @doc """
  Whether `host` is a public domain name: at most 253 bytes of two or more
  lowercase DNS labels, the last not all digits, and neither localhost,
  a `.localhost` name nor a `ts.net` name.
  """
  @spec public_domain?(String.t()) :: boolean()
  def public_domain?(host) when is_binary(host) do
    labels = String.split(host, ".")
    last = List.last(labels)

    byte_size(host) <= 253 and length(labels) >= 2 and Enum.all?(labels, &dns_label?/1) and
      not Regex.match?(~r/\A[0-9]+\z/, last) and last != "localhost" and
      not String.ends_with?("." <> host, ".ts.net")
  end

  @doc """
  Whether `host` is a proxy's host as the browser's address shows it: a
  public domain name (`public_domain?/1`), and the port after it when the
  proxy serves another port than 443, with no leading zero and none past
  65535. A browser leaves out 443, so that port is never written: the
  browser address, `https://<host>`, is then the `Origin` a page there
  sends.
  """
  @spec proxy_host?(String.t()) :: boolean()
  def proxy_host?(host) when is_binary(host) do
    case String.split(host, ":") do
      [name] ->
        public_domain?(name)

      [name, port] ->
        public_domain?(name) and Regex.match?(~r/\A[1-9][0-9]{0,4}\z/, port) and
          String.to_integer(port) <= 65_535 and port != "443"

      _ ->
        false
    end
  end

  defp dns_label?(label), do: Regex.match?(@dns_label, label)

  # ── the private address ────────────────────────────────────────────────────

  @doc """
  The private name a tunnel public key gives a server: `h-` and the first
  16 characters of the lowercase, unpadded base32 (RFC 4648) of the
  SHA-256 of the key's 32 bytes, 80 bits in 18 characters.
  `tests/fixtures/link.json` holds the vectors the access engine
  (`apps/codex/internal/link`) derives alike.
  """
  @spec private_name(<<_::256>>) :: String.t()
  def private_name(<<_::256>> = public) do
    digest = Base.encode32(:crypto.hash(:sha256, public), case: :lower, padding: false)
    "h-" <> binary_part(digest, 0, 16)
  end

  # The public half of the development tunnel key, tests/fixtures/link.json's
  # first: the private address of a development or test boot that names
  # none, as one that names no browser address is `none`. A release never
  # takes it.
  @development_link_public "6b6b937aca103230d149eb148efbcfb59e6d1f05bb04dc648ac3e92339eae74a"

  @doc """
  The server's private address, `http://<private name>.localhost:<port>`
  (with no port on port 80, as a browser serialises that origin), from
  `CYFR_LINK_PUBLIC` as the boot read it (`nil` when unset or blank),
  the server's port and whether this is a release: `{:ok, address}`, or a
  `Prima.Refusal` row as `resolve_access/1` answers one. The key is the
  64 lowercase hexadecimal digits of the public half of the tunnel key
  `cyfr up` mints. A release without it is refused, since no address
  then names the server on its own machine; a development or test boot
  without it takes the development key's.
  """
  @spec resolve_link(String.t() | nil, pos_integer(), boolean()) ::
          {:ok, String.t()} | {:error, access_refusal()}
  def resolve_link(text, port, release?)
      when is_integer(port) and port in 1..65_535 and is_boolean(release?) do
    result =
      case {blank_to_nil(text), release?} do
        {nil, true} ->
          {:error, {:access_link_missing, %{}}}

        {nil, false} ->
          {:ok, private_address(@development_link_public, port)}

        {text, _release?} ->
          if Regex.match?(~r/\A[0-9a-f]{64}\z/, text),
            do: {:ok, private_address(text, port)},
            else: {:error, {:access_link_invalid, %{}}}
      end

    case result do
      {:error, {code, payload}} ->
        {:error,
         %{code: code, class: Prima.Refusal.classify({code, payload}).class, payload: payload}}

      ok ->
        ok
    end
  end

  @doc """
  The tunnel key's public half `resolve_link/3` derives the private
  address from: `CYFR_LINK_PUBLIC` as the boot read it, or the development
  key's when it is unset, which only a development or test boot reaches.
  """
  @spec link_public(String.t() | nil) :: String.t()
  def link_public(text) do
    case blank_to_nil(text) do
      public when is_binary(public) -> public
      nil -> @development_link_public
    end
  end

  @doc """
  The link service's key to the control channel, `CYFR_LINK_SECRET` as
  the boot read it (`nil` when unset), which a boot with the link on
  requires: `{:ok, secret}` for 64 lowercase hexadecimal digits and
  nothing else, as `cyfr up` mints it and the link service takes it, or
  `{:error, sentence}`, which never quotes the value. A space beside the
  digits is refused, not trimmed, since the link service would refuse it.
  """
  @spec resolve_link_secret(String.t() | nil) :: {:ok, String.t()} | {:error, String.t()}
  def resolve_link_secret(secret) do
    if is_binary(secret) and Regex.match?(~r/\A[0-9a-f]{64}\z/, secret),
      do: {:ok, secret},
      else:
        {:error,
         "CYFR_LINK is on, and CYFR_LINK_SECRET in .env is not 64 lowercase hexadecimal " <>
           "digits, so the link service could not open its control channel. Nothing started. " <>
           "`cyfr up` mints it for a new CYFR; set it with `openssl rand -hex 32`, or run " <>
           "`cyfr access link off`."}
  end

  # The origin as a browser serialises it: http's default port is left out.
  defp private_address(public, port) do
    name = private_name(Base.decode16!(public, case: :lower))
    if port == 80, do: "http://#{name}.localhost", else: "http://#{name}.localhost:#{port}"
  end

  # Every value either map holds for a name the resolver reads is UTF-8,
  # or the first name in byte order that holds one that is not is refused.
  defp access_encoding(file, process) do
    unreadable =
      Enum.find(Enum.sort([@assertion | @access_keys]), fn key ->
        Enum.any?([file[key], process[key]], &(is_binary(&1) and not String.valid?(&1)))
      end)

    if unreadable,
      do: {:error, {:access_setting_invalid, %{key: unreadable}}},
      else: :ok
  end

  # `.env` against the merged environment: a name `.env` assigns that the
  # merged read holds otherwise was overridden by the process, and the
  # compose file's assertion never comes from `.env`.
  defp access_sources(file, process) do
    conflict =
      Enum.find(@access_keys, fn key ->
        assigned = blank_to_nil(file[key])
        assigned != nil and assigned != blank_to_nil(process[key])
      end)

    cond do
      conflict ->
        {:error,
         {:access_source_conflict,
          %{
            key: conflict,
            file_value: blank_to_nil(file[conflict]),
            process_value: blank_to_nil(process[conflict]) || ""
          }}}

      Map.has_key?(file, @assertion) ->
        {:error, {:access_assertion_from_file, %{}}}

      true ->
        :ok
    end
  end

  defp access_browser(nil, true), do: {:error, {:access_missing, %{}}}
  defp access_browser(nil, false), do: {:ok, "none"}
  defp access_browser(browser, _) when browser in @browsers, do: {:ok, browser}
  defp access_browser(other, _), do: {:error, {:access_unknown_browser, %{value: other}}}

  # The head the kind's settings make, once each is the one the kind allows.
  defp access_head(browser, get) do
    host = get.("CYFR_HOST")
    node_id = get.("CYFR_TAILNET_NODE_ID")
    url = get.("CYFR_PUBLIC_URL")
    email = get.("CADDY_ACME_EMAIL")
    publish = get.("CYFR_PROXY_PUBLISH")

    with :ok <- access_host(browser, host, url),
         :ok <- access_node_id(browser, node_id),
         :ok <- access_url(browser, host, url),
         :ok <- access_outside(browser, "CADDY_ACME_EMAIL", email, "domain"),
         :ok <- access_outside(browser, "CYFR_TAILNET_NODE_ID", node_id, "tailnet"),
         :ok <- access_outside(browser, "CYFR_PROXY_PUBLISH", publish, "proxy"),
         {:ok, port} <- access_port(get, "CYFR_PORT", @default_port),
         {:ok, link?} <- access_link(get.("CYFR_LINK")) do
      head =
        %{
          "browser" => browser,
          "host" => host || "localhost",
          "port" => port,
          "node_id" => node_id,
          "public_url" => url,
          "acme_email" => email,
          "publish" => if(browser == "proxy", do: publish || @default_publish),
          "profiles" => access_profiles(browser, link?)
        }
        |> reject_nil()

      {:ok, head}
    end
  end

  defp access_link(nil), do: {:ok, false}
  defp access_link("off"), do: {:ok, false}
  defp access_link("on"), do: {:ok, true}

  defp access_link(other),
    do: {:error, {:access_setting_invalid, %{key: "CYFR_LINK", value: other}}}

  # `proxy` with no browser address of the machine's own (a hosting
  # machine's): `localhost` and no `CYFR_PUBLIC_URL`.
  defp access_host("proxy", "localhost", nil), do: :ok
  defp access_host(browser, host, _url), do: access_host(browser, host)

  defp access_host("none", host) when host in [nil, "localhost"], do: :ok

  defp access_host("none", host),
    do: {:error, {:access_none_mismatch, %{key: "CYFR_HOST", value: host}}}

  defp access_host("tailnet", host) do
    if is_binary(host) and tailnet_name?(host),
      do: :ok,
      else: {:error, {:access_tailnet_host_invalid, reject_nil(%{host: host})}}
  end

  defp access_host(browser, host) when browser in ["domain", "proxy"] do
    valid? = if browser == "proxy", do: &proxy_host?/1, else: &public_domain?/1

    cond do
      is_binary(host) and valid?.(host) ->
        :ok

      # The one fault is the default port written out.
      browser == "proxy" and is_binary(host) and String.ends_with?(host, ":443") and
          public_domain?(String.replace_suffix(host, ":443", "")) ->
        {:error, {:access_domain_host_invalid, %{browser: browser, host: host, port: "443"}}}

      true ->
        {:error, {:access_domain_host_invalid, reject_nil(%{browser: browser, host: host})}}
    end
  end

  defp access_node_id("tailnet", id) do
    if is_binary(id) and tailnet_node_id?(id),
      do: :ok,
      else: {:error, {:access_tailnet_node_invalid, reject_nil(%{value: id})}}
  end

  defp access_node_id(_browser, _id), do: :ok

  defp access_url("none", _host, nil), do: :ok
  defp access_url("proxy", "localhost", nil), do: :ok

  defp access_url("none", _host, url),
    do: {:error, {:access_none_mismatch, %{key: "CYFR_PUBLIC_URL", value: url}}}

  defp access_url(browser, host, url) do
    expected = "https://" <> host

    if url == expected,
      do: :ok,
      else:
        {:error,
         {:access_public_url_mismatch,
          reject_nil(%{browser: browser, expected: expected, value: url})}}
  end

  defp access_outside(browser, _key, _value, browser), do: :ok
  defp access_outside(_browser, _key, nil, _needs), do: :ok

  defp access_outside(browser, key, _value, needs),
    do: {:error, {:access_key_outside_browser, %{key: key, browser: browser, needs: needs}}}

  # The listeners, the assertion and the proxy trust, each strictly read;
  # with `proxy`, where the proxy listener is published and a trust the
  # settings state, since no default may stand in for it.
  defp access_settings(%{"browser" => browser, "port" => port} = head, get) do
    proxied? = browser != "none"

    with {:ok, bind} <- access_address(get, "CYFR_BIND_ADDRESS", @default_bind),
         {:ok, assertion} <- access_assertion(get.(@assertion)),
         {:ok, proxy_bind} <- access_address(get, "CYFR_PROXY_BIND_ADDRESS", @default_bind),
         {:ok, proxy_port} <- access_port(get, "CYFR_PROXY_PORT", @default_proxy_port),
         {:ok, trust} <- access_trust(get),
         {:ok, published} <- access_published(browser, head["publish"], port),
         {:ok, trust} <- access_stated_trust(browser, trust),
         :ok <- access_listeners_apart(proxied?, {bind, port}, {proxy_bind, proxy_port}),
         {:ok, tunnel} <- access_tunnel("link" in head["profiles"], get.("CYFR_LINK_SOCKET")) do
      {:ok,
       %{
         bind: {bind, port},
         assertion: assertion,
         proxy: if(proxied?, do: {proxy_bind, proxy_port}, else: :none),
         published: published,
         trust: if(proxied?, do: trust, else: :none),
         tunnel: tunnel
       }}
    end
  end

  # The tunnel listener's socket while the link is on: a clean absolute
  # path a socket's address holds.
  defp access_tunnel(false, _path), do: {:ok, :none}

  defp access_tunnel(true, path) do
    path = path || @default_socket

    if String.starts_with?(path, "/") and Path.expand(path) == path and
         byte_size(path) <= @socket_max,
       do: {:ok, path},
       else: {:error, {:access_setting_invalid, %{key: "CYFR_LINK_SOCKET", value: path}}}
  end

  defp access_published("proxy", publish, port), do: access_publish(publish, port)
  defp access_published(_browser, _publish, _port), do: {:ok, :none}

  # Where the proxy listener is published: an IPv4 loopback address and a
  # port, apart from the loopback listener's own publication at 127.0.0.1
  # on `port`. IPv4 alone: the listener binds the container's IPv4
  # address, which Docker's IPv6 publication of [::1] does not reach.
  defp access_publish(text, port) do
    with [_, address, digits] <- Regex.run(~r/\A([^:]+):([0-9]{1,5})\z/, text),
         {127, _, _, _} <- ip_literal(address),
         published when published in 1..65_535 <- String.to_integer(digits) do
      if published == port and ip_literal(address) == {127, 0, 0, 1},
        do:
          {:error,
           {:access_setting_invalid,
            %{key: "CYFR_PROXY_PUBLISH", value: text, port: Integer.to_string(port)}}},
        else: {:ok, {address, published}}
    else
      _ -> {:error, {:access_setting_invalid, %{key: "CYFR_PROXY_PUBLISH", value: text}}}
    end
  end

  # `proxy` takes only a trust the settings state; every other kind with a
  # proxy listener takes the default hops when they state none.
  defp access_stated_trust("proxy", :unstated),
    do: {:error, {:access_proxy_trust_missing, %{}}}

  defp access_stated_trust(_browser, :unstated), do: {:ok, {:hops, @default_proxy_hops}}
  defp access_stated_trust(_browser, trust), do: {:ok, trust}

  # The proxy listener cannot take the loopback listener's port on an
  # address the loopback listener's overlaps: the same address (an
  # IPv4-mapped IPv6 address is the IPv4 address it maps), or an
  # unspecified one that takes it too (0.0.0.0 every IPv4 address, :: every
  # address), where the second listener would fail to bind.
  defp access_listeners_apart(false, _loopback, _proxy), do: :ok

  defp access_listeners_apart(true, {bind, port}, {proxy_bind, proxy_port}) do
    if port == proxy_port and
         overlapping?(unmapped(ip_literal(bind)), unmapped(ip_literal(proxy_bind))),
       do:
         {:error,
          {:access_setting_invalid,
           %{
             key: "CYFR_PROXY_PORT",
             value: Integer.to_string(proxy_port),
             address: proxy_bind,
             bind: bind,
             port: Integer.to_string(port)
           }}},
       else: :ok
  end

  defp unmapped({0, 0, 0, 0, 0, 0xFFFF, high, low}),
    do: {div(high, 256), rem(high, 256), div(low, 256), rem(low, 256)}

  defp unmapped(ip), do: ip

  defp overlapping?(same, same), do: true
  defp overlapping?({0, 0, 0, 0, 0, 0, 0, 0}, _other), do: true
  defp overlapping?(_other, {0, 0, 0, 0, 0, 0, 0, 0}), do: true
  defp overlapping?({0, 0, 0, 0}, {_, _, _, _}), do: true
  defp overlapping?({_, _, _, _}, {0, 0, 0, 0}), do: true
  defp overlapping?(_a, _b), do: false

  defp access_bind(%{bind: {address, _port}, assertion: assertion}) do
    if assertion == :process or loopback?(address),
      do: :ok,
      else: {:error, {:access_bind_not_loopback, %{address: address}}}
  end

  # Only the compose file asserts its address local, and it asserts true.
  defp access_assertion(nil), do: {:ok, :absent}
  defp access_assertion("true"), do: {:ok, :process}

  defp access_assertion(other),
    do: {:error, {:access_setting_invalid, %{key: @assertion, value: other}}}

  defp access_port(get, key, default) do
    case get.(key) do
      nil ->
        {:ok, default}

      text ->
        if Regex.match?(@digits, text) and String.to_integer(text) in 1..65_535,
          do: {:ok, String.to_integer(text)},
          else: {:error, {:access_setting_invalid, %{key: key, value: text}}}
    end
  end

  defp access_address(get, key, default) do
    text = get.(key) || default

    if ip_literal(text),
      do: {:ok, text},
      else: {:error, {:access_setting_invalid, %{key: key, value: text}}}
  end

  # The proxies whose forwarded headers are trusted: the listed addresses
  # and CIDRs when there are any, otherwise a count of hops, `:unstated`
  # when the settings state neither.
  defp access_trust(get) do
    case get.("CYFR_TRUSTED_PROXY_CIDRS") do
      nil ->
        case get.("CYFR_TRUSTED_PROXY_HOPS") do
          nil ->
            {:ok, :unstated}

          text ->
            if Regex.match?(@digits, text) and String.to_integer(text) in 0..16,
              do: {:ok, {:hops, String.to_integer(text)}},
              else:
                {:error,
                 {:access_setting_invalid, %{key: "CYFR_TRUSTED_PROXY_HOPS", value: text}}}
        end

      text ->
        entries =
          text |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

        if entries != [] and Enum.all?(entries, &cidr?/1),
          do: {:ok, {:cidrs, entries}},
          else:
            {:error, {:access_setting_invalid, %{key: "CYFR_TRUSTED_PROXY_CIDRS", value: text}}}
    end
  end

  defp cidr?(entry) do
    case String.split(entry, "/") do
      [address] ->
        ip_literal(address) != nil

      [address, prefix] ->
        case ip_literal(address) do
          nil ->
            false

          ip ->
            max = if tuple_size(ip) == 4, do: 32, else: 128
            Regex.match?(~r/\A[0-9]{1,3}\z/, prefix) and String.to_integer(prefix) <= max
        end

      _ ->
        false
    end
  end

  # An IP literal, strictly: dotted quads in full, no zone. `nil` otherwise.
  defp ip_literal(text) do
    with false <- String.contains?(text, "%"),
         {:ok, ip} <- :inet.parse_strict_address(String.to_charlist(text)) do
      ip
    else
      _ -> nil
    end
  end

  defp loopback?(text) do
    case ip_literal(text) do
      {127, _, _, _} -> true
      {0, 0, 0, 0, 0, 0, 0, 1} -> true
      _ -> false
    end
  end

  defp reject_nil(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)

  # ── helpers ────────────────────────────────────────────────────────────────

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  # Optional positive integer: unset means "the reader's own default", but a
  # value the operator set and got wrong fails the boot rather than silently
  # reverting to it.
  defp positive_int(raw, var) do
    case blank_to_nil(raw) do
      nil ->
        {:ok, nil}

      trimmed ->
        case Integer.parse(trimmed) do
          {n, ""} when n > 0 -> {:ok, n}
          _ -> {:error, "#{var} must be a positive integer, got #{inspect(trimmed)}."}
        end
    end
  end

  # Set-or-default, never silent fallback: an unset variable takes the
  # default, but a variable the operator set and got wrong fails the boot.
  # Quietly serving the default to someone who asked for 200 is a
  # capacity incident discovered under load.
  defp parse_pool_size(nil, default), do: {:ok, default}

  defp parse_pool_size(raw, _default) do
    case Integer.parse(String.trim(raw)) do
      {n, ""} when n > 0 ->
        {:ok, n}

      _ ->
        {:error, "CYFR_DB_POOL_SIZE must be a positive integer, got #{inspect(raw)}."}
    end
  end
end
