# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum do
  @moduledoc """
  Identity and authorization layer for CYFR.

  Sanctum is the gatekeeper for all CYFR operations. It manages:
  - **Authentication**: Who is making the request (OAuth, API keys)
  - **Authorization**: What they're allowed to do (permissions)
  - **Context**: The execution context that flows through all services

  ## People and signing in

  A person signs in with their account: this CYFR mints a request, a key
  of the account signs it (a passkey at the account pages, or a device
  over its channel) and the answer is verified against the account's log
  (`Sanctum.SignIn`). A person is made only by an admission of an account
  by its identifier (`Sanctum.Newcomer`): setup, an invitation
  (`Sanctum.Invitations`) or the door. Every session is minted by
  `Sanctum.Session`, on one of these paths:

  - a sign-in's answer (`Sanctum.SignIn`), which asks the door about the
    person (`Sanctum.Door`) or admits a new one;
  - a protected device's unlock (`Sanctum.DeviceUnlock`), redeemed by its
    browser.
  """

  use Boundary,
    deps: [Arca],
    exports: [
      Annotations,
      ApiKey,
      Attach,
      Authority,
      Authority.BudgetCounter,
      BearerToken,
      Caller,
      Catalog,
      Catalog.NotLoadedError,
      Cipher,
      Cipher.Rotation,
      ClientIp,
      Consent,
      Consent.Accounts,
      Consent.Entries,
      Consent.Loader,
      Consent.Proof,
      Consent.RegistrationBinding,
      Consent.ShapeDerivation,
      Consent.ShapeDiff,
      Context,
      Decisions,
      DeviceCerts,
      DeviceUnlock,
      Directory.Client,
      Door,
      Door.Store,
      Egress,
      ExecutionStanding,
      Gate,
      Gate.Supervisor,
      IdentityFreshness,
      Invitations,
      Link,
      Mount,
      Namespace,
      Network,
      Newcomer,
      Notify,
      Pairing,
      Policy.Enforcement,
      PolicyLog,
      Provisioning,
      Proxy,
      Questions,
      Refusals,
      RegistryCredentials,
      RequestLog,
      Resources,
      RunningTasks,
      Session,
      SharedThreads,
      Shares,
      SignIn,
      Tenancy,
      Tenancy.Athanors,
      Tenancy.Caps,
      Tenancy.Users,
      TinctureAccess,
      TinctureAuth,
      ToolServerDigest,
      Unauthorized,
      UnauthorizedError,
      Vault,
      Vault.OAuthGrant,
      VaultReader,
      VirtualTools,
      Visibility,
      Webhook
    ],
    # Sanctum holds no Ecto: these applications are checked and none is in
    # `deps`, so the boundary check of a dev or release compile refuses any
    # reference to Ecto, a driver or an adapter, and every row Sanctum reads
    # or writes goes through Arca.
    check: [aliases: true, apps: [:ecto, :ecto_sql, :exqlite, :ecto_sqlite3]]

  alias Sanctum.Context

  @typedoc """
  The listener that accepted a request (`Sanctum.ClientIp.ingress/1`):
  the machine's own loopback listener, the proxy listener a browser
  address forwards to, or the tunnel listener the link service carries an
  admitted installation's requests to. The entry decides the request's
  address; nothing the caller sends does.
  """
  @type entry :: :loopback | :proxy | :tunnel

  @doc """
  Hand Sanctum the values of a CYFR its owner is opening: its addresses
  (`%{private: origin | nil, browser: {kind, origin} | nil}`, at least
  one), its exposure (`:public` or `:private`), its keyring (the parsed
  ring, `%{primary: label, keys: %{label => master}}`) and its setup token
  (64 lowercase hexadecimal characters, or `nil` for none). Held for that
  activation alone (`Sanctum.Values`) until `close/1`; a new activation of
  the same CYFR replaces them. A malformed value is refused naming its
  field and never the value: a keyring and a token are secrets.
  """
  @spec open(Prima.Instance.t(), map()) :: :ok | {:error, {atom(), String.t()}}
  def open(%Prima.Instance{} = instance, values) when is_map(values) do
    with {:ok, addresses} <- opened_addresses(Map.get(values, :addresses)),
         {:ok, exposure} <- opened_exposure(Map.get(values, :exposure)),
         {:ok, keyring} <- opened_keyring(Map.get(values, :keyring)),
         {:ok, token} <- opened_setup_token(Map.get(values, :setup_token)) do
      # An offline command opens a CYFR with no application started
      # (`Cyfr.Release`): the tables are then its own process's.
      Sanctum.Values.ensure_tables()

      Sanctum.Values.put(instance, %{
        addresses: addresses,
        exposure: exposure,
        keyring: keyring,
        setup_token: token
      })
    end
  end

  @doc """
  Take back what `open/2` handed over for `instance`'s activation, and every
  cipher key derived from its keyring. A later activation's values stay.
  """
  @spec close(Prima.Instance.t()) :: :ok
  def close(%Prima.Instance{} = instance), do: Sanctum.Values.drop(instance)

  defp opened_addresses(%{private: private, browser: browser} = addresses)
       when map_size(addresses) == 2 do
    private_ok = is_nil(private) or origin?(private)

    browser_ok =
      case browser do
        nil -> true
        {kind, origin} when kind in [:tailnet, :domain, :proxy] -> origin?(origin)
        _other -> false
      end

    if private_ok and browser_ok and not (is_nil(private) and is_nil(browser)),
      do: {:ok, addresses},
      else: {:error, {:addresses, "names no private or browser address, or a malformed one"}}
  end

  defp opened_addresses(_other),
    do: {:error, {:addresses, "is not a map of a private and a browser address"}}

  defp origin?(origin) when is_binary(origin) do
    match?(
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and is_binary(host) and host != "",
      URI.parse(origin)
    )
  end

  defp origin?(_other), do: false

  defp opened_exposure(exposure) when exposure in [:public, :private], do: {:ok, exposure}
  defp opened_exposure(_other), do: {:error, {:exposure, "is neither public nor private"}}

  defp opened_keyring(%{primary: primary, keys: keys} = ring)
       when is_binary(primary) and is_map(keys) do
    if is_map_key(keys, primary) and
         Enum.all?(keys, fn {label, master} -> is_binary(label) and is_binary(master) end),
       do: {:ok, ring},
       else: {:error, {:keyring, "has no key under its primary label, or a malformed key"}}
  end

  defp opened_keyring(_other), do: {:error, {:keyring, "is not a parsed keyring"}}

  defp opened_setup_token(nil), do: {:ok, nil}

  defp opened_setup_token(token) do
    if Prima.Device.setup_token?(token),
      do: {:ok, token},
      else: {:error, {:setup_token, "must be exactly 64 lowercase hexadecimal characters"}}
  end

  @doc """
  The CYFR's private address, `http://<private name>.localhost:<port>`:
  the address of its loopback entry, or `nil` for a CYFR with none, as
  its opening handed it over (`open/2`).
  """
  @spec private_address(Prima.Instance.t()) :: String.t() | nil
  def private_address(%Prima.Instance{} = instance),
    do: Sanctum.Values.fetch!(instance).addresses.private

  @doc """
  The CYFR's browser address, `https://<host>`, or `nil` for a CYFR with
  none: the address of its proxy entry.
  """
  @spec browser_address(Prima.Instance.t()) :: String.t() | nil
  def browser_address(%Prima.Instance{} = instance) do
    case Sanctum.Values.fetch!(instance).addresses.browser do
      {_kind, origin} -> origin
      nil -> nil
    end
  end

  @doc """
  The kind of the CYFR's browser address: `:none` with no browser
  address, `:tailnet`, `:domain` through Caddy, or `:proxy`, a domain the
  person's own proxy serves.
  """
  @spec browser(Prima.Instance.t()) :: :none | :tailnet | :domain | :proxy
  def browser(%Prima.Instance{} = instance) do
    case Sanctum.Values.fetch!(instance).addresses.browser do
      {kind, _origin} -> kind
      nil -> :none
    end
  end

  @doc """
  The address of an entry of `instance`: the private address for the
  loopback and the tunnel entries, two entries of one address, the browser
  address for the proxy entry, and `nil` for no entry, an entry the CYFR
  has no address for, or a CYFR whose opening handed over nothing, which
  every caller refuses. A sign-in request, a session and a device
  certificate are bound to the address they were made at, and good at no
  other.
  """
  @spec address(Prima.Instance.t(), entry() | nil) :: String.t() | nil
  def address(%Prima.Instance{} = instance, entry) do
    case Sanctum.Values.fetch(instance) do
      {:ok, %{addresses: addresses}} -> entry_address(addresses, entry)
      :error -> nil
    end
  end

  defp entry_address(%{private: private}, entry) when entry in [:loopback, :tunnel], do: private
  defp entry_address(%{browser: {_kind, origin}}, :proxy), do: origin
  defp entry_address(_addresses, _none), do: nil

  @doc """
  Every address the CYFR has: its private address and its browser
  address, each when it has one.
  """
  @spec addresses(Prima.Instance.t()) :: [String.t()]
  def addresses(%Prima.Instance{} = instance),
    do: Enum.reject([private_address(instance), browser_address(instance)], &is_nil/1)

  @doc """
  The one address a value that is not tied to a request names: the
  browser address when the CYFR has one, otherwise the private address,
  and `nil` for a CYFR with neither. A webhook's address, an address a
  person copies, a browser invitation and the setup link read it.
  """
  @spec shared_address(Prima.Instance.t()) :: String.t() | nil
  def shared_address(%Prima.Instance{} = instance) do
    case browser_address(instance) do
      nil -> private_address(instance)
      browser -> browser
    end
  end

  @doc """
  The address an OAuth provider returns a connect to: the browser
  address when the CYFR has one; otherwise `http://localhost:<port>` on
  the private address's port, which a provider accepts over plain HTTP
  and the private name likely not. It is the one use of the bare name
  left: the callback needs only its single-use state, and the server
  signs nothing for this address (`Sanctum.Vault.OAuthGrant`).
  """
  @spec oauth_return_address(Prima.Instance.t()) :: String.t()
  def oauth_return_address(%Prima.Instance{} = instance) do
    case browser_address(instance) do
      nil -> "http://localhost:#{URI.parse(private_address(instance)).port}"
      browser -> browser
    end
  end

  @doc """
  How far the CYFR reaches, `:public` or `:private`, as its opening handed
  it over: public with a browser address at a domain, through Caddy or
  the person's own proxy, private with none or a tailnet one. It decides
  what freshness answers while a directory cannot be read
  (`Sanctum.IdentityFreshness`).
  """
  @spec exposure(Prima.Instance.t()) :: :public | :private
  def exposure(%Prima.Instance{} = instance), do: Sanctum.Values.fetch!(instance).exposure

  @doc """
  The setup token `instance`'s opening handed over, or `nil` for none
  (`Sanctum.Newcomer`). A secret: never printed.
  """
  @spec setup_token(Prima.Instance.t()) :: String.t() | nil
  def setup_token(%Prima.Instance{} = instance) do
    case Sanctum.Values.fetch(instance) do
      {:ok, %{setup_token: token}} -> token
      :error -> nil
    end
  end

  @doc """
  Every module of Sanctum that holds work or state of a CYFR's opening in
  its own memory (`Prima.InstanceParticipant`): the link's memo and
  pending requests, the tasks running for a request, and a provisioning
  attempt's keeper, which renews its athanor's claim past the request
  that took it. What Sanctum
  keeps in `Arca.Cache` is keyed by the CYFR's id and is Arca's to drop;
  the values `open/2` handed over are taken back by `close/1`, after the
  participants close.
  """
  @spec participants() :: [module()]
  def participants, do: [Sanctum.Link, Sanctum.Provisioning, Sanctum.RunningTasks]

  @doc """
  The directory this deployment enrolls its local people at
  (`:sanctum, :directory_url`, from `CYFR_DIRECTORY_URL`; unset, it is
  `https://cyfr.run` in every build). Every CYFR names one, cyfr.run or
  a registry its operator runs, and serves none itself. No operation takes
  a directory URL. `Sanctum.Supervisor`
  refuses the boot on a value `enrollment_directory?/1` refuses, and on
  none.
  """
  @spec directory_url() :: String.t()
  def directory_url, do: Application.fetch_env!(:sanctum, :directory_url)

  @doc """
  The registry this deployment speaks to (`:sanctum, :registry_url`, from
  the one parse of `CYFR_REGISTRY_URL` that sets Compendium's too): a host
  with an optional port (`registry_url?/1`). Every CYFR names one, cyfr.run
  or its own; `config/runtime.exs` refuses a boot that names none.
  """
  @spec registry_url() :: String.t()
  def registry_url, do: Application.fetch_env!(:sanctum, :registry_url)

  @doc """
  The registry's canonical host, the name a signed registry request binds
  (`Prima.RegistryRequest`): `registry_url/0` lowercased without its port.
  """
  @spec registry_host() :: String.t()
  def registry_host do
    {:ok, host} = registry_authority(registry_url())
    host
  end

  @doc """
  Whether `value` names a registry: a host name or an IPv4 address, in any
  case, an optional port from 1 to 65535 (empty, the scheme's own), and an
  optional path a proxy serves it under: segments, none empty, with no
  trailing `/`, query, fragment, space or control character.
  An IPv6 literal is not one: a signed registry request and a handle's
  answer bind the registry by a host name's grammar
  (`Prima.RegistryRequest`, `Prima.HandleAnswer`), which cannot spell one.
  """
  @spec registry_url?(term()) :: boolean()
  def registry_url?(value), do: match?({:ok, _host}, registry_authority(value))

  # The registry's host and port, before the path a proxy may add, which
  # its base URL carries and nothing signed names.
  defp registry_authority(value) when is_binary(value) do
    case String.split(value, "/", parts: 2) do
      [authority] ->
        parse_registry(authority)

      # One or more segments, none empty: a path that begins `/` is a
      # scheme's `//` (`https://host`), and an empty segment or a trailing
      # `/` puts `//` in every request, which a CYFR's router forgives and
      # cyfr.run answers 404.
      [authority, path] ->
        if path =~ ~r/\A[^\/?#\x00-\x20\x7f]+(?:\/[^\/?#\x00-\x20\x7f]+)*\z/,
          do: parse_registry(authority),
          else: :error
    end
  end

  defp registry_authority(_value), do: :error

  defp parse_registry(value) when is_binary(value) do
    {host, port} =
      case String.split(value, ":", parts: 2) do
        [host] -> {host, nil}
        [host, port] -> {host, port}
      end

    host = String.downcase(host)

    if Prima.Identity.Encoding.host?(host) and registry_port?(port),
      do: {:ok, host},
      else: :error
  end

  # An empty port is the scheme's own, as a URL reads it.
  defp registry_port?(nil), do: true
  defp registry_port?(""), do: true

  # Digits as a URL reads them, leading zeros among them.
  defp registry_port?(port),
    do: port =~ ~r/\A[0-9]+\z/ and String.to_integer(port) in 1..65_535

  @doc """
  Whether `value` names an OCI registry, which entries are pulled from
  (`CYFR_OCI_REGISTRY_URL`): a host name, an IPv4 address or a bracketed
  IPv6 address, each with an optional port from 1 to 65535 (empty, the
  scheme's own), and no path,
  since the host begins every entry reference pulled from it. The
  OCI transport reaches an IPv6 registry by its bracketed URL authority,
  and nothing signed names this host.
  """
  @spec oci_registry_url?(term()) :: boolean()
  def oci_registry_url?(value) when is_binary(value) do
    case Regex.run(~r/\A\[([0-9A-Fa-f:.]+)\](?::([^:]*))?\z/, value, capture: :all_but_first) do
      [address | port] ->
        match?({:ok, _}, :inet.parse_ipv6strict_address(String.to_charlist(address))) and
          Enum.all?(port, &registry_port?/1)

      nil ->
        match?({:ok, _host}, parse_registry(value))
    end
  end

  def oci_registry_url?(_value), do: false

  @doc """
  The base URL of a registry host (a name or address with an optional
  port): `http://` for a registry on this machine, at `localhost` or a
  loopback address (`127.0.0.0/8` or `::1`), and `https://` for every
  other. A registry is another service, never this server, so `localhost`
  names this machine's loopback here, and this server's own private name
  is no registry's.
  """
  @spec registry_base_url(String.t()) :: String.t()
  def registry_base_url(host) when is_binary(host) do
    local? = match?(%URI{host: "localhost"}, URI.parse("//" <> host))
    if local? or loopback_host?(host, nil), do: "http://" <> host, else: "https://" <> host
  end

  @doc """
  Whether `host` (a name or address with an optional port) is this
  machine's loopback as this server names it: its own private name
  (`own`'s host, a CYFR's `private_address/1`; none when `own` is
  `nil`), an address in `127.0.0.0/8`, or `::1`. No other name is: not
  `localhost`, which is no longer a server's address, and not another
  server's private name. A name that only begins like one, such as
  `127.0.0.1.example`, is not. An invitation's address asks it
  (`Sanctum.Providers.Invitation`); an account service's and a registry's
  never take the private name, since this server serves neither.
  """
  @spec loopback_host?(String.t(), String.t() | nil) :: boolean()
  def loopback_host?(host, own) when is_binary(host) do
    case URI.parse("//" <> host) do
      %URI{host: name} when is_binary(name) -> loopback_name?(name, own)
      _ -> false
    end
  end

  # A host as a URI holds it: no port, an IPv6 address without brackets.
  defp loopback_name?(name, own) do
    own_name =
      case is_binary(own) and URI.parse(own) do
        %URI{host: host} when is_binary(host) -> host
        _none -> nil
      end

    case :inet.parse_address(String.to_charlist(name)) do
      {:ok, {127, _, _, _}} -> true
      {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
      {:ok, _other} -> false
      {:error, _name} -> own_name != nil and String.downcase(name) == own_name
    end
  end

  @doc """
  Whether `value` is a directory this deployment may pin for registering
  its people: a directory URL (`Prima.Identity.Encoding.directory_url?/1`)
  served over `https`, or over `http` on a loopback address (`127.0.0.0/8`
  or `::1`), no longer than a confirmation preview's text
  (`Prima.Confirmation.Preview.max_text/0`, 1,024 bytes).

  Plain HTTP is allowed on loopback alone because TLS protects a network
  path and loopback has none, and because a directory is trusted only for
  ordering: its writes carry signatures and its reads are verified chains
  (`Sanctum.Directory.Client`). The pinned egress still refuses the
  address unless the operator lists it in `CYFR_PRIVATE_EGRESS_TARGETS`.
  An identity whose genesis names a loopback directory cannot be resolved
  by any other CYFR, which then fails closed.
  """
  @spec enrollment_directory?(term()) :: boolean()
  def enrollment_directory?(value) do
    Prima.Identity.Encoding.directory_url?(value) and directory_transport?(value) and
      byte_size(value) <= Prima.Confirmation.Preview.max_text()
  end

  @doc """
  Whether a directory URL is spoken to over a transport this deployment
  accepts: `https`, or `http` on a loopback address
  (`enrollment_directory?/1` says why).
  """
  @spec directory_transport?(String.t()) :: boolean()
  def directory_transport?(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host} when is_binary(host) and host != "" -> true
      %URI{scheme: "http", host: host} when is_binary(host) -> loopback_name?(host, nil)
      _other -> false
    end
  end

  @doc """
  Server-internal context for background/system operations — sweepers, health
  checks, retention, cache sweep, audit fan-out, secret-store bootstrap,
  execution-record write-back.

  Returns a `scope: :platform`, `auth_method: :system` context with
  `user_id: "system"`, acting in `instance`. Platform scope bypasses
  tenant boundary checks (`Sanctum.TenantPolicy.verify/2`) within that
  CYFR alone, correctly modeling system tasks that cross tenant
  boundaries. Distinct from cron, which uses
  `Sanctum.Context.for_scheduled/3` (`auth_method: :scheduled`).

  Thin facade over the single builder `Sanctum.Context.internal/2`.
  """
  @spec system_context(Prima.Instance.t()) :: Context.t()
  def system_context(%Prima.Instance{} = instance), do: Context.internal(instance, [])

  # Namespace for public (unauthenticated) tincture execution. A leading
  # underscore cannot be a real claimed namespace (claimed slugs match
  # ^[a-z0-9]+(-[a-z0-9]+)*$), so this is collision-proof by construction —
  # the same guarantee `"_system"` relies on — while keeping public-tincture
  # execution in its own isolated, audit-distinct namespace (not conflated
  # with system tasks).
  @public_tincture_namespace "_tincture"

  @doc """
  Build the scoped execution context for a tincture invocation.

  This is the *invoke* path (the reagent a tincture calls runs with `:execute`). For
  serving a tincture's static assets / looking it up without executing anything,
  use `Sanctum.TinctureAccess.public_context/2` instead.

  Uses `:tincture` authentication through the shared authorization path.
  The invocation acts in the caller's CYFR: its instance is the caller
  context's, the one source of it.

  For an authenticated request, the caller's real `user_id` and `namespace`
  are carried through for the audit trail (namespace is identity-only and may
  be nil); a public request falls back to the tincture identity and the
  dedicated public-tincture namespace tag. The athanor is inherited from the
  caller and the context stays athanor-scoped (NOT platform-scoped) so tenant
  isolation still applies to the invocation.

  An invocation an API key stands behind (`Sanctum.Context.key_bound?/1`)
  carries the key's id and binding into the run, so the run is still the
  key's and works in the athanor the key was minted in alone
  (`Sanctum.Context.focus/2`) rather than in every athanor the key's
  creator sits in. Any other caller's binding stays behind: a run is not a
  sign-in and issues nothing on one.
  """
  @spec build_tincture_context(Context.t(), map()) :: Context.t()
  def build_tincture_context(%Context{} = caller_ctx, tincture) do
    # A public run's identity is the tincture as its caller, in the one
    # spelling `Prima.Question.Caller` stores (`tincture:<publisher>.<name>`),
    # not the entry's reference.
    tincture_id =
      Prima.Question.Caller.encode({:tincture, tincture.publisher <> "." <> tincture.name})

    # Key on `authenticated` (the real signal), NOT on namespace presence — an
    # authenticated user may legitimately have a nil namespace (identity-only,
    # not required). Their namespace passes through for attribution; only a
    # genuinely public caller falls back to the public-tincture identity.
    #
    # An authenticated caller's invocation runs with the caller's OWN
    # permissions — no stronger, no weaker. A public caller gets exactly
    # [:execute] and is marked `anonymous`, which the credential plane
    # (Sanctum.VaultReader) denies: an anonymous internet request must never be
    # silently upgraded into a credential-bearing executor.
    {user_id, namespace, permissions, anonymous} =
      if caller_ctx.authenticated and is_binary(caller_ctx.user_id) do
        {caller_ctx.user_id, caller_ctx.namespace, caller_ctx.permissions, false}
      else
        {tincture_id, @public_tincture_namespace, [:execute], true}
      end

    {api_key_id, binding} =
      if not anonymous and Context.key_bound?(caller_ctx),
        do: {caller_ctx.api_key_id, caller_ctx.credential_binding},
        else: {nil, nil}

    Context.build(
      instance: caller_ctx.instance,
      user_id: user_id,
      namespace: namespace,
      permissions: permissions,
      # Carries the caller's resolved athanor; a nil here flows through and the
      # tenant gate rejects downstream (a tincture cannot widen tenant scope).
      athanor_id: caller_ctx.athanor_id,
      scope: :athanor,
      auth_method: :tincture,
      api_key_id: api_key_id,
      credential_binding: binding,
      authenticated: true,
      anonymous: anonymous
    )
  end
end
