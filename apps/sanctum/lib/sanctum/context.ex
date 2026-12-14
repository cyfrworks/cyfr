# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Context do
  @moduledoc """
  Execution context that flows through all CYFR service calls.

  Context represents whoever is using the server — a user, an API key,
  a webhook receiver, a scheduled job, or the system itself — in one
  CYFR. It carries the opening of the CYFR it acts in (`instance`,
  `Prima.Instance`), the persistent identity (user_id, email, provider, permissions,
  athanor_id) plus per-request decoration (request_id, api_key_id, scope,
  auth_method, authenticated).

  `request_id` is the ingress request and the only correlation key. It
  survives into a WASM closure unchanged, so every call a running reagent
  makes is attributable to the request that started it — which is what lets
  `Arca.CallLog` show a chain as one group.

  `call_id` is the admission this context is inside: the gate call (or the
  entry's own admission) that is running now, `call_<uuid7>`. The entry
  that decides sets it, the gate sets it on the context it hands a
  handler, and an execution admitted under the context records it
  (`Opus.Record`). It identifies one decision in `Arca.DecisionLog`,
  authorizes nothing, is not projected onto the actor and survives
  `enter_guest/1` unchanged. It is nil outside any admission.

  `instance` is set by every constructor (`build/1`, `internal/2`,
  `for_scheduled/3`, `Sanctum.system_context/1` and
  `Sanctum.build_tincture_context/2`), from the route a request arrived by
  or the opening a process works under, and never changes for the life of
  a context: `scope: :platform` reads every athanor of that CYFR and no
  other's, and `actor/1` projects it onto the actor Arca binds by.

  `via` is the door the context's call came in by (`Prima.Via`). Every
  constructor ends in `build/1`, which refuses a missing or unknown door
  and has no default, so no context exists without one: the adapter that
  received a request passes its door, CYFR's own tasks pass `system`, and
  a context derived from another carries the door it was derived from.

  Tests construct permissive single-user contexts via
  `Sanctum.TestContext.local/0`, which lives in test support and so is
  compiled only in `:test`.

  ## Usage

  Every service function takes the context as its first argument, and the
  persistence layer takes the actor it projects (`actor/1`):

      Sanctum.Context.authorize(ctx, :storage_read, path)
      Arca.get(Sanctum.Context.actor(ctx), path)

  Context carries the tenant coordinate `athanor_id` and its `scope`. Every
  request context is `:athanor` — it works inside one athanor, the one its
  session or `focus/2` named. `:platform` is the server itself: the internal
  contexts `internal/2` builds for sweepers, retention, health probes and
  seeding, which cross athanors by nature. A platform admin (the operator)
  is a person like any other, focused on their own athanor only; the
  capability rides on the context as `platform_admin: true`, is re-derived
  from the mark on their person row (`users.platform_admin_at`) whenever
  the context is established (behind `Sanctum.Caller`'s short memo, which
  revocation invalidates), and is what the platform-scope operations check
  — never a widened scope.
  Only *how* a context is constructed varies by deployment configuration —
  never the functions that consume it.
  """

  require Logger

  # The vocabulary is `Prima.TenancyScope`'s, where the actor and the
  # stored athanor row read it too.
  @type scope :: Prima.TenancyScope.t()
  @type auth_method ::
          :session
          | :device
          | :api_key
          | :scheduled
          | :webhook
          | :tincture
          | :system
          | nil
  @type plane :: :external | :guest

  @typedoc """
  What a credential this context holds was issued against, read when the
  context was established: which credential (`source_kind`, `source_id`),
  and the person's and the focused athanor's standing generations. The
  focus needs nothing more: an athanor is its owner's, and every check
  holds the athanor's `owner_user_id` to the person. A freshly
  admitted sign-in, which holds no credential yet, carries
  `source_kind: :identity` and no `source_id`: the issuance stands on the
  person and the athanor alone.

  A paired device's context carries `source_kind: :device`, its paired
  client's id as `source_id`, the `kid` of the account key the client is,
  and `head`, the account head its certificate was issued under (nil for
  the renewal exchange's context, which stands under no certificate).
  Only `Sanctum.Caller.establish_device/3` sets it, and `build/1` refuses
  it on any context but that device's own (`auth_method: :device`, its
  `client_id` the binding's `source_id`).

  Issuing a credential from this context locks those rows and refuses
  unless they still stand at these generations
  (`Arca.SecurityTransitions.Issuance`), so a context read before a
  retirement cannot issue after the restore. A device's issuance also
  locks its paired client after them and refuses unless the client and
  its certificate's row still stand (`Sanctum.Issuance`).
  """
  @type credential_binding :: %{
          required(:source_kind) => :identity | :session | :api_key | :device,
          required(:source_id) => String.t() | nil,
          required(:user_generation) => pos_integer(),
          required(:athanor_generation) => pos_integer() | nil,
          optional(:kid) => String.t(),
          optional(:head) => String.t() | nil
        }

  @typedoc """
  What a launch bound for the root it dispatches: the ids of the threads
  the turn read, which it seeds (`read_threads`), the root's pre-minted id
  (`execution_id`) and the name of the agent whose turn launched it
  (`agent`), which the root records as its caller
  (`Prima.Question.Caller`).
  """
  @type launch :: %{
          read_threads: [String.t()],
          execution_id: String.t(),
          agent: String.t()
        }

  @typedoc """
  The frame a context acts for, when a frame credential established it
  (`Sanctum.Caller.establish(instance, {:frame_credential, bearer}, …)`): the
  credential row's `id`, the shell's `frame_id`, the tincture version the
  frame opened (`reference`) and its release digest (`version_digest`),
  and its `mode`:
  `:live` for a frame that shows its tincture, `:validation` for a
  candidate version's hidden trial. `share_id` is the share a visit's frame
  opened its tincture through (`Sanctum.Shares`), read from the credential
  row; nil, or absent, for a frame of the person's own tincture, so a
  reader takes it with `Map.get/2`.
  """
  @type frame :: %{
          required(:id) => String.t(),
          required(:frame_id) => String.t(),
          required(:reference) => %{publisher: String.t(), name: String.t(), version: String.t()},
          required(:version_digest) => String.t(),
          required(:mode) => :live | :validation,
          optional(:share_id) => String.t() | nil
        }

  @typedoc """
  The thread a call's frame opening is bound to: nil for a call that came
  from no frame, `:unbound` for a call from a frame bound to no thread, or
  the thread, a thread's id or `daily`. It is read from the frame
  credential's row (`Arca.FrameCredentials`), never from the frame.
  """
  @type frame_thread :: String.t() | :unbound | nil

  @typedoc """
  The pinned reference of the tincture whose frame a call came from, or
  nil for a call that came from no frame.
  """
  @type frame_ref :: %{publisher: String.t(), name: String.t(), version: String.t()} | nil

  @type t :: %__MODULE__{
          instance: Prima.Instance.t(),
          user_id: String.t() | nil,
          email: String.t() | nil,
          provider: String.t() | nil,
          namespace: String.t() | nil,
          athanor_id: String.t() | nil,
          permissions: MapSet.t(atom()),
          scope: scope(),
          auth_method: auth_method(),
          request_id: String.t() | nil,
          call_id: String.t() | nil,
          execution_id: String.t() | nil,
          api_key_id: String.t() | nil,
          session_token_hash: binary() | nil,
          session_address: String.t() | nil,
          session_via: String.t() | nil,
          peer: String.t() | nil,
          credential_binding: credential_binding() | nil,
          credential_deadline: DateTime.t() | nil,
          validated_at: DateTime.t() | nil,
          frame: frame() | nil,
          frame_thread: frame_thread(),
          frame_ref: frame_ref(),
          frame_credential: String.t() | nil,
          frame_socket: boolean(),
          entry: Sanctum.entry() | nil,
          client_id: String.t() | nil,
          confirmation_id: String.t() | nil,
          launch: launch() | nil,
          origin: Prima.Origin.t() | nil,
          via: Prima.Via.t(),
          authenticated: boolean(),
          platform_admin: boolean(),
          plane: plane()
        }

  @derive {Inspect, except: [:confirmation_id]}
  @enforce_keys [:instance, :via]
  defstruct [
    # The opening of the CYFR this context acts in (`Prima.Instance`). Set
    # by every constructor and never changed afterwards.
    :instance,
    :user_id,
    :email,
    :provider,
    :namespace,
    :athanor_id,
    :permissions,
    :scope,
    :auth_method,
    :request_id,
    :call_id,
    # The id of the run a frame's invoke starts (`exec_<uuid7>`), minted
    # by the tincture endpoint before it calls the gate, so the frame's
    # stream hears that run alone; nil on every other context. Only
    # `CyfrWeb.Plugs.CallIdentity.stamp/2` sets it, from the endpoint's
    # assign: no argument a caller sends carries it.
    :execution_id,
    :api_key_id,
    # The session row's key, when a Sanctum session token authenticated the
    # request. It is the SHA-256 of the token, so it addresses the row
    # without being usable to authenticate as it — the same class of
    # identifier as :api_key_id, and what `session.logout` needs to retire
    # exactly the session that called it.
    :session_token_hash,
    # The address the session behind this context was made at
    # (`sessions.address`), or nil when no session backs it. Only
    # `Sanctum.Session`'s assembly sets it, from the row: `Sanctum.Caller`
    # refuses the context at an entry of any other address.
    :session_address,
    # The install row whose tunnel key carried the sign-in that made the
    # session behind this context (`sessions.via`), or nil for a session
    # made on another entry or no session. Only `Sanctum.Session`'s
    # assembly sets it, from the row: `Sanctum.Caller` refuses the context
    # through any other installation, and a session that names one off the
    # tunnel.
    :session_via,
    # What this context's credential was issued against and the
    # generations it read (`t:credential_binding/0`). Stamped together
    # with `:session_token_hash` or `:api_key_id` by the one assembly path
    # of each credential (`Sanctum.Session`, `Sanctum.ApiKey`), with
    # `:client_id` by `Sanctum.Caller.establish_device/3`, and by
    # `Sanctum.Tenancy.resolve_status/2` for an admitted sign-in.
    :credential_binding,
    # The absolute instant this context's authority ends when a parent
    # credential bounds it, or nil when only its own source does.
    :credential_deadline,
    # When this context's credential and standing were last read from the
    # store (`Sanctum.Caller.establish/3`, `revalidate_session/1`), or nil
    # for a context no one validated. A holder that keeps a context past
    # the freshness bound (`Sanctum.Caller.fresh?/1`) revalidates before
    # acting on it; reusing a context never moves this instant.
    :validated_at,
    # The frame this context acts for (`t:frame/0`), or nil. Only
    # `Sanctum.Caller`'s frame-credential clause sets it: it names the one
    # tincture version whose declaration bounds what the context may reach.
    :frame,
    # The thread of the frame opening a call came from
    # (`t:frame_thread/0`) and the pinned reference of the tincture whose
    # frame it is (`t:frame_ref/0`), each nil for a call that came from no
    # frame. Only CYFR's own code sets them, from the frame credential's
    # row: `Sanctum.Caller`'s frame-credential clause, and the shell for a
    # call it makes for a frame. No argument a caller sends carries either.
    :frame_thread,
    :frame_ref,
    # The id of the frame credential's row of the frame a call came from
    # (`Arca.FrameCredentials`), nil for a call that came from no frame:
    # `Sanctum.Caller`'s frame-credential clause sets it from the row, and
    # the shell for a call it makes for a frame. A card's act and a put
    # read that row again in their own transaction.
    :frame_credential,
    # The caller's resolved address, where the ingress knew one
    # (`Sanctum.ClientIp`). It is not identity and authorizes nothing — it
    # is what an anonymous, per-action budget can be charged to.
    :client_ip,
    # The listener that accepted the request this context acts for
    # (`Sanctum.ClientIp.ingress/1`), `:loopback`, `:proxy` or `:tunnel`, or nil for a
    # context no request carried. Only the establishing caller sets it,
    # from the listener's own tag (`Sanctum.Caller`): it decides the
    # address a sign-in request, a confirmation's record and a device
    # certificate made on the context's behalf name (`Sanctum.address/1`).
    :entry,
    # The tunnel peer, an installation's tunnel public key in hex, the
    # request this context acts for came through on the tunnel entry
    # (`Sanctum.ClientIp.peer/1`), or nil on every other entry. Only the
    # establishing caller sets it, with `:entry`: a session made through
    # an installation stands only through it (`Sanctum.Caller`).
    :peer,
    # The paired client the device channel authenticated this request
    # through (`auth_method: :device`), or nil for every other ingress.
    # Only that channel sets it; nothing a caller sends can name one.
    :client_id,
    # The secret of the pending confirmation a surface repeats a sensitive
    # change under (`Sanctum.Consent.Authz.confirm/3`), or nil: the asking
    # client's own, which the signal answered to it alone. It proves
    # nothing by itself: the record its ref names is checked, with its
    # opener and its person's standing, where the change is decided. It is
    # never inspected (the derived `Inspect` leaves it out), so a crash
    # report carrying the context does not carry it.
    :confirmation_id,
    # What a launch bound for its root (`t:launch/0`), or
    # nil. Set through `stamp_launch/2` alone, which `Aqua.Launch` alone
    # calls, on the turn's person's context for the one `execution.run` it
    # dispatches; nothing a caller sends can name one and `build/1` never
    # sets it. The
    # root's admission (`Opus.Admission`) seeds the root from it and clears
    # it from the context the run carries on.
    :launch,
    # How the run this context starts began (`Prima.Origin`): set by the
    # admission entry that builds the context, never from a caller's
    # argument, or nil where no entry named one.
    :origin,
    # The door this context's call came in by (`Prima.Via`), set by its
    # constructor and never by a caller's argument: every call row names
    # it, so no context is built without one.
    :via,
    authenticated: false,
    # The server's operator: the mark on their person row grants it. It is
    # a capability, not a scope — the context still works inside one
    # athanor, the person's own.
    platform_admin: false,
    # True only on a frame's `put` the frame socket admitted
    # (`Emissary.Web.FrameSocket`), which alone sets it: `state.put`'s
    # provider refuses every context without it.
    frame_socket: false,
    # Which authorization plane this context is on. :external is every real
    # ingress; :guest is stamped one-way by enter_guest/1 when a context
    # enters a WASM closure (an execution's attempt for its guest's calls, the thread
    # runner before a decided in-chain call), and require_permission/2 fails closed on it — a
    # context that has entered a guest closure can never authorize an
    # external-plane call.
    plane: :external
  ]

  @doc """
  Context for scheduled (cron) executions.

  Grants execute and storage permissions inside the schedule's athanor of
  `instance`, attributed to the originating user, with the origin
  `schedule`. `:athanor_id` is required.
  """
  @spec for_scheduled(Prima.Instance.t(), String.t() | nil, keyword()) :: t()
  def for_scheduled(%Prima.Instance{} = instance, user_id, opts \\ []) do
    # Delegates to the single builder; cron's divergences from the
    # `:system` default are the `:scheduled` provenance tag and the
    # `schedule` origin. namespace is pure identity (not path-bearing), so
    # an absent one is fine — the schedule's athanor determines where its
    # files land.
    #
    # Permissions are stated explicitly rather than inherited from
    # internal/2's defaults, so what a schedule runs with is visible here
    # and can't silently widen if the internal default ever changes.
    internal(instance,
      user_id: user_id,
      namespace: Keyword.get(opts, :namespace),
      athanor_id: Keyword.fetch!(opts, :athanor_id),
      scope: :athanor,
      auth_method: :scheduled,
      # A schedule's fire is the admission path that starts the run, and
      # the door its calls come in by.
      origin: :schedule,
      via: :schedule,
      permissions: [:execute, :storage_read, :storage_write]
    )
  end

  @doc """
  Centralized context constructor for all entry points.

  Builds a properly structured context from a keyword list or map of attributes.
  All entry points (auth providers, API keys, LiveView hooks) should use this
  to ensure consistent field population.

  ## Options

  - `:instance` - the opening of the CYFR the context acts in
    (`Prima.Instance`), required: a missing or malformed one raises
  - `:user_id` - User ID (required for authenticated contexts)
  - `:athanor_id` - The athanor the context works in. Taken as given, never
    coerced: `""` is rejected; `nil` is the transient state before the
    caller's athanor is resolved (or a platform context working in none) and
    is refused downstream by the tenant gate
  - `:permissions` - List or MapSet of permission atoms
  - `:scope` - Scope atom (`:athanor` default; `:platform` only through `internal/2`)
  - `:platform_admin` - Boolean (default: false); the operator capability
  - `:auth_method` - Authentication method atom
  - `:api_key_id` - API key identifier
  - `:session_token_hash` - session row key (SHA-256 of the session token)
  - `:request_id` - the ingress request's ID
  - `:call_id` - the admission the context is inside (`call_<uuid7>`)
  - `:client_id` - the paired client the device channel authenticated
  - `:entry` - the listener the context's request came in by (`:loopback`
    or `:proxy`)
  - `:confirmation_id` - the pending confirmation a repeated change names
  - `:origin` - how the run began (`Prima.Origin`), set by the admission entry
  - `:via` - the door the call came in by (`Prima.Via.values/0`), required:
    a missing or unknown one raises, and there is no default
  - `:authenticated` - Boolean (default: false)

  ## Examples

      iex> instance = %Prima.Instance{id: "aaaaaaaaaaaaaaaa", activation: "aaaaaaaaaaaaaaaaaaaaaaaaaa"}
      iex> ctx = Sanctum.Context.build(instance: instance, user_id: "user_1", permissions: [:execute], auth_method: :session, via: :screen, authenticated: true)
      iex> {ctx.instance, ctx.user_id, ctx.permissions, ctx.auth_method, ctx.via, ctx.authenticated}
      {instance, "user_1", MapSet.new([:execute]), :session, :screen, true}
  """
  @spec build(keyword() | map()) :: t()
  def build(attrs) when is_list(attrs) do
    attrs |> Map.new() |> build()
  end

  @valid_scopes Prima.TenancyScope.atoms()

  # Validate auth_method against its declared vocabulary at context construction.
  @valid_auth_methods [
    :session,
    :device,
    :api_key,
    :scheduled,
    :webhook,
    :tincture,
    :system,
    nil
  ]

  # Mirrors the `plane()` type, guarded for the same reason.
  @valid_planes [:external, :guest]

  def build(attrs) when is_map(attrs) do
    instance = instance!(Map.get(attrs, :instance))
    via = via!(Map.get(attrs, :via))
    scope = Map.get(attrs, :scope, :athanor)

    unless scope in @valid_scopes do
      raise ArgumentError,
            "invalid scope #{Prima.LoggerContext.shape(scope)}, must be one of #{inspect(@valid_scopes)}"
    end

    auth_method = Map.get(attrs, :auth_method)

    unless auth_method in @valid_auth_methods do
      raise ArgumentError,
            "invalid auth_method #{Prima.LoggerContext.shape(auth_method)}, must be one of " <>
              "#{inspect(@valid_auth_methods)}"
    end

    plane = Map.get(attrs, :plane, :external)

    unless plane in @valid_planes do
      raise ArgumentError,
            "invalid plane #{Prima.LoggerContext.shape(plane)}, must be one of #{inspect(@valid_planes)}"
    end

    for field <- [
          :user_id,
          :email,
          :provider,
          :namespace,
          :athanor_id,
          :request_id,
          :call_id,
          :api_key_id,
          :session_address,
          :session_via,
          :client_ip,
          :client_id,
          :confirmation_id
        ] do
      val = Map.get(attrs, field)

      unless is_nil(val) or is_binary(val) do
        raise ArgumentError,
              "#{field} must be a string or nil, got: #{Prima.LoggerContext.shape(val)}"
      end
    end

    authenticated = Map.get(attrs, :authenticated, false)

    # An authenticated context must name its principal — every real producer
    # sets user_id (system tasks use "system"). A nil here is a construction
    # bug; catch it before it reaches authz/storage. namespace is NOT required:
    # it is a pure identity field (attribution/tincture tokens), not a storage
    # primitive — an absent namespace is valid (e.g. a user with no claimed
    # cyfr.run slug).
    if authenticated and is_nil(Map.get(attrs, :user_id)) do
      raise ArgumentError,
            "Sanctum.Context.build/1: authenticated contexts require :user_id " <>
              "(scope=#{Prima.LoggerContext.shape(scope)} auth_method=#{Prima.LoggerContext.shape(auth_method)})."
    end

    permissions =
      case Map.get(attrs, :permissions, MapSet.new()) do
        %MapSet{} = ms -> ms
        list when is_list(list) -> MapSet.new(list)
        _ -> MapSet.new()
      end

    # The athanor is taken as given. There is no sentinel to coerce into:
    # `""` is an invalid value, not a tenant, and is rejected here; `nil` is
    # the transient state before the caller's athanor is resolved (auth paths
    # start there and `Sanctum.Tenancy.resolve_status/2` fills it) or a
    # platform context working in no athanor — the tenant gate refuses it
    # wherever an athanor is required.
    athanor_id =
      case Map.get(attrs, :athanor_id) do
        "" ->
          raise ArgumentError,
                "Sanctum.Context.build/1: athanor_id must be a resolved id or nil, got \"\""

        other ->
          other
      end

    ctx = %__MODULE__{
      instance: instance,
      user_id: Map.get(attrs, :user_id),
      email: Map.get(attrs, :email),
      provider: Map.get(attrs, :provider),
      namespace: Map.get(attrs, :namespace),
      athanor_id: athanor_id,
      permissions: permissions,
      scope: scope,
      auth_method: Map.get(attrs, :auth_method),
      request_id: Map.get(attrs, :request_id),
      call_id: Map.get(attrs, :call_id),
      api_key_id: Map.get(attrs, :api_key_id),
      session_token_hash: Map.get(attrs, :session_token_hash),
      session_address: Map.get(attrs, :session_address),
      session_via: Map.get(attrs, :session_via),
      credential_binding: binding!(Map.get(attrs, :credential_binding), attrs),
      credential_deadline: deadline!(Map.get(attrs, :credential_deadline)),
      validated_at: validated_at!(Map.get(attrs, :validated_at)),
      frame: frame!(Map.get(attrs, :frame)),
      frame_thread: frame_thread!(Map.get(attrs, :frame_thread)),
      frame_ref: frame_ref!(Map.get(attrs, :frame_ref)),
      frame_credential: frame_credential!(Map.get(attrs, :frame_credential)),
      client_ip: Map.get(attrs, :client_ip),
      entry: entry!(Map.get(attrs, :entry)),
      peer: Map.get(attrs, :peer),
      client_id: Map.get(attrs, :client_id),
      confirmation_id: Map.get(attrs, :confirmation_id),
      origin: origin!(Map.get(attrs, :origin)),
      via: via,
      authenticated: Map.get(attrs, :authenticated, false),
      platform_admin: Map.get(attrs, :platform_admin, false) == true,
      plane: plane
    }

    # Gate every platform-scope construction. `:platform` bypasses ALL tenant
    # checks, so it has exactly one construction path: `internal/2` (and its
    # `system_context/1` facade), which sets the private `__platform_ok__`
    # marker. A direct `Context.build(scope: :platform, ...)` is refused —
    # a log line is not a gate. Telemetry still records every construction.
    # Test fixtures use `Sanctum.TestContext.platform/1`.
    audit_platform!(ctx, Map.get(attrs, :__platform_ok__, false) == true)
    ctx
  end

  @binding_sources [:identity, :session, :api_key, :device]

  # Every context acts in one CYFR: one built without its opening is a
  # construction bug, caught here rather than as a query on no file.
  defp instance!(%Prima.Instance{id: id, activation: activation} = instance)
       when is_binary(id) and is_binary(activation),
       do: instance

  defp instance!(other) do
    raise ArgumentError,
          "Sanctum.Context.build/1: :instance must be a %Prima.Instance{}, got " <>
            Prima.LoggerContext.shape(other)
  end

  # A binding is data the issuance check trusts, so a malformed one is a
  # construction bug caught here rather than a refusal found later.
  defp binding!(nil, _attrs), do: nil

  defp binding!(
         %{
           source_kind: kind,
           source_id: source_id,
           user_generation: user_generation,
           athanor_generation: athanor_generation
         } = binding,
         attrs
       )
       when kind in @binding_sources and (is_binary(source_id) or is_nil(source_id)) and
              is_integer(user_generation) and
              user_generation > 0 and
              (is_nil(athanor_generation) or
                 (is_integer(athanor_generation) and athanor_generation > 0)) do
    if held_by?(binding, attrs), do: binding, else: malformed_binding!(binding)
  end

  defp binding!(other, _attrs), do: malformed_binding!(other)

  # A device's binding is only that device context's own: it names the
  # paired client the context was established through, and the issuance
  # locks that client. On any other context it would name a client the
  # context never proved. It names the client's key and the head its
  # certificate was issued under, if any; no other kind carries either.
  defp held_by?(%{source_kind: :device, source_id: client_id} = binding, attrs)
       when is_binary(client_id) and client_id != "" do
    Map.get(attrs, :auth_method) == :device and Map.get(attrs, :client_id) == client_id and
      Prima.Identity.Encoding.digest?(Map.get(binding, :kid)) and
      (is_nil(Map.get(binding, :head)) or Prima.Identity.Encoding.digest?(binding.head))
  end

  defp held_by?(%{source_kind: :device}, _attrs), do: false

  defp held_by?(binding, _attrs),
    do: is_nil(Map.get(binding, :kid)) and is_nil(Map.get(binding, :head))

  @spec malformed_binding!(term()) :: no_return()
  defp malformed_binding!(other),
    do:
      raise(ArgumentError, "credential_binding is malformed: #{Prima.LoggerContext.shape(other)}")

  defp deadline!(nil), do: nil
  defp deadline!(%DateTime{} = deadline), do: deadline

  defp deadline!(other),
    do:
      raise(
        ArgumentError,
        "credential_deadline must be a DateTime or nil, got: #{Prima.LoggerContext.shape(other)}"
      )

  defp frame!(nil), do: nil

  defp frame!(
         %{
           id: id,
           frame_id: frame_id,
           reference: %{publisher: publisher, name: name, version: version},
           version_digest: digest,
           mode: mode
         } = frame
       )
       when is_binary(id) and is_binary(frame_id) and is_binary(publisher) and is_binary(name) and
              is_binary(version) and is_binary(digest) and mode in [:live, :validation] do
    share_id = Map.get(frame, :share_id)

    if is_nil(share_id) or Prima.UUID7.id?(share_id, "shr"),
      do: frame,
      else: raise(ArgumentError, "frame is malformed: #{Prima.LoggerContext.shape(frame)}")
  end

  defp frame!(other),
    do: raise(ArgumentError, "frame is malformed: #{Prima.LoggerContext.shape(other)}")

  defp frame_thread!(thread) when is_nil(thread) or thread == :unbound, do: thread
  defp frame_thread!(thread) when is_binary(thread) and thread != "", do: thread

  defp frame_thread!(other),
    do: raise(ArgumentError, "frame_thread is malformed: #{Prima.LoggerContext.shape(other)}")

  defp frame_credential!(nil), do: nil
  defp frame_credential!(id) when is_binary(id) and id != "", do: id

  defp frame_credential!(other),
    do: raise(ArgumentError, "frame_credential is malformed: #{Prima.LoggerContext.shape(other)}")

  defp frame_ref!(nil), do: nil

  defp frame_ref!(%{publisher: publisher, name: name, version: version} = ref)
       when is_binary(publisher) and is_binary(name) and is_binary(version) and map_size(ref) == 3,
       do: ref

  defp frame_ref!(other),
    do: raise(ArgumentError, "frame_ref is malformed: #{Prima.LoggerContext.shape(other)}")

  defp entry!(entry) when entry in [nil, :loopback, :proxy, :tunnel], do: entry

  defp entry!(entry),
    do:
      raise(
        ArgumentError,
        "entry must be :loopback, :proxy, :tunnel or nil, got: #{Prima.LoggerContext.shape(entry)}"
      )

  @doc """
  `via` when it is a door a context may carry (`Prima.Via.values/0`);
  anything else, an absent door included, raises. There is no default to
  fall back on: `build/1` and `Sanctum.Caller` check a door here before
  they build or establish a context with it.
  """
  @spec via!(term()) :: Prima.Via.t()
  def via!(via) do
    if via in Prima.Via.values(),
      do: via,
      else:
        raise(
          ArgumentError,
          ":via must be one of #{inspect(Prima.Via.values())}, got " <>
            Prima.LoggerContext.shape(via)
        )
  end

  defp origin!(nil), do: nil

  defp origin!(origin) do
    if Prima.Origin.origin?(origin),
      do: origin,
      else:
        raise(
          ArgumentError,
          "origin must be a Prima.Origin or nil, got: #{Prima.LoggerContext.shape(origin)}"
        )
  end

  defp validated_at!(nil), do: nil
  defp validated_at!(%DateTime{} = at), do: at

  defp validated_at!(other),
    do:
      raise(
        ArgumentError,
        "validated_at must be a DateTime or nil, got: #{Prima.LoggerContext.shape(other)}"
      )

  @doc """
  The single builder for server-constructed, no-external-credential contexts.

  Every non-interactive context — secret-store bootstrap, execution-record
  write-back, filesystem scans, sweepers, health checks, retention, audit
  fan-out, and cron (via `for_scheduled/3`) — flows through here so there is
  exactly one construction path. `auth_method` records provenance only (audit/
  telemetry); it does not grant access.

  `instance` is the opening of the CYFR the task works in. `:via` is
  required, as `build/1` requires it: `system` for CYFR's own work,
  `schedule` for cron (via `for_scheduled/3`). The other options are
  optional:

    * `:user_id`        — default `"system"`
    * `:namespace`      — default `nil`
    * `:athanor_id`     — default `nil`; a task that touches one athanor's
      rows or files passes it, together with `scope: :athanor`
    * `:permissions`    — default `[:execute, :storage_read, :storage_write]`
    * `:scope`          — default `:platform`
    * `:auth_method`    — default `:system`; cron passes `:scheduled`
    * `:origin`         — default `nil`; cron passes `:schedule`

  `authenticated:` is always `true`.

  ## Examples

      iex> instance = %Prima.Instance{id: "aaaaaaaaaaaaaaaa", activation: "aaaaaaaaaaaaaaaaaaaaaaaaaa"}
      iex> ctx = Sanctum.Context.internal(instance, via: :system)
      iex> {ctx.auth_method, ctx.scope, ctx.user_id, ctx.athanor_id, ctx.via}
      {:system, :platform, "system", nil, :system}
  """
  @spec internal(Prima.Instance.t(), keyword()) :: t()
  def internal(%Prima.Instance{} = instance, opts) when is_list(opts) do
    build(
      instance: instance,
      user_id: Keyword.get(opts, :user_id, "system"),
      namespace: Keyword.get(opts, :namespace),
      athanor_id: Keyword.get(opts, :athanor_id),
      permissions:
        Keyword.get(opts, :permissions, [
          :execute,
          :storage_read,
          :storage_write
        ]),
      scope: Keyword.get(opts, :scope, :platform),
      auth_method: Keyword.get(opts, :auth_method, :system),
      origin: Keyword.get(opts, :origin),
      via: Keyword.get(opts, :via),
      authenticated: true,
      # Marks this as the single sanctioned platform-construction path so the
      # audit in build/1 records it as sanctioned (no warning).
      __platform_ok__: true
    )
  end

  @doc """
  Check if context has a specific permission.

  The wildcard permission `:*` grants all permissions; no sign-in path
  mints it — a person holds the explicit `person_permissions/0`.

  This is the raw identity-membership predicate and deliberately ignores
  `plane` — in-chain authorization needs it as its identity conjunct
  (identity permission AND Authority resource). It is never sufficient
  authorization on its own; gates use `require_permission/2`, which fails
  closed on the guest plane.

  ## Examples

      iex> ctx = Sanctum.TestContext.local()
      iex> Sanctum.Context.has_permission?(ctx, :execute)
      true
      iex> Sanctum.Context.has_permission?(ctx, :any_permission)
      true
  """
  def has_permission?(%__MODULE__{permissions: perms}, permission) do
    MapSet.member?(perms, :*) or MapSet.member?(perms, permission)
  end

  @doc "The permissions a signed-in person holds; see `Sanctum.Atoms.person_permissions/0`."
  @spec person_permissions() :: [atom()]
  defdelegate person_permissions(), to: Sanctum.Atoms

  @doc """
  One-way transition onto the guest plane, taken when a context is closed
  into a WASM execution.

  Deliberately a struct update, not `build/1` — a rebuild would re-run
  defaulting and could launder the field back to `:external`. There is no
  inverse: once a context has entered a guest closure, nothing turns it
  back into an external-plane context.
  """
  @spec enter_guest(t()) :: t()
  def enter_guest(%__MODULE__{} = ctx), do: %{ctx | plane: :guest}

  @doc """
  `ctx` carrying a launch's stamp (`t:launch/0`): the one writer
  of the field, whose root admission seeds the launched root from it
  (`Opus.Admission`). It mints a host-trusted seed and the agent the
  root names as its caller, so it is
  called from `Aqua.Launch` alone, a roster holds
  (`Sanctum.LaunchStampBoundaryTest`). A stamp of
  another shape raises.
  """
  @spec stamp_launch(t(), launch()) :: t()
  def stamp_launch(
        %__MODULE__{} = ctx,
        %{
          read_threads: threads,
          execution_id: id,
          agent: agent
        } = launch
      )
      when is_list(threads) and is_binary(id) and is_binary(agent) and agent != "" do
    unless Enum.all?(threads, &is_binary/1),
      do: raise(ArgumentError, "a launch stamp names thread ids")

    %{ctx | launch: Map.take(launch, [:read_threads, :execution_id, :agent])}
  end

  @doc """
  The actor this context projects: a `Prima.Actor` with `instance`,
  `athanor_id`, `plane`, `user_id`, `request_id`,
  `authenticated` and `client_ip` copied one field each, with the meanings they carry here. The
  context stays the owner of those fields and stores no duplicate `:actor`;
  the actor is the projection every Arca facade and bus topic takes, and
  this is the only construction path for that use — a facade accepts no
  actor assembled by hand.

  Two of the actor's fields are read off this context rather than copied
  from a field of the same name, because they are what the layers below
  authorize on. `scope` travels as it stands — a `:platform` context reads
  rows across every athanor, an `:athanor` one reads its own. `system` is
  `auth_method == :system`, the provenance that lets the server's own work
  mutate seed, global and tenant-reserved paths; every other
  `auth_method` records where a caller came from and grants nothing, so it
  projects `system: false`. `platform_admin` is the context's operator
  capability, copied as it stands: it widens no scope, and it is what the
  global audit reads require. None of the three crosses the wire
  (`Prima.Actor`).

  A context whose athanor is unresolved projects `athanor_id: nil`, never a
  sentinel: the facade refuses it before any query.
  """
  @spec actor(t()) :: Prima.Actor.t()
  def actor(%__MODULE__{} = ctx) do
    %Prima.Actor{
      instance: ctx.instance,
      athanor_id: ctx.athanor_id,
      plane: ctx.plane,
      user_id: ctx.user_id,
      request_id: ctx.request_id,
      authenticated: ctx.authenticated,
      client_ip: ctx.client_ip,
      scope: ctx.scope,
      system: ctx.auth_method == :system,
      platform_admin: ctx.platform_admin == true
    }
  end

  @doc """
  The one permission gate, which takes the plane the CALL is on.

  Used by operation handlers in `with` chains.

  An `:external` call (the default) never authorizes from inside a WASM
  closure — a guest-planed context is refused regardless of permissions,
  even a `:*` wildcard. An `:in_chain` call is authorized by the caller's
  identity, and a chain's call by the chain's authority as well: that
  conjunct is applied at the dispatch chokepoint before any provider
  runs, and a turn's call carries none. Here only the identity conjunct
  is checked, for a guest-planed context and an external one alike.

  ## Examples

      iex> ctx = Sanctum.TestContext.local()
      iex> Sanctum.Context.require_permission(ctx, :execute)
      :ok
  """
  @spec require_permission(t(), atom(), :external | :in_chain) ::
          :ok | {:error, Sanctum.Unauthorized.reason()}
  def require_permission(ctx, permission, plane \\ :external)

  def require_permission(%__MODULE__{plane: :guest}, permission, :external) do
    {:error, {:guest_plane, permission}}
  end

  def require_permission(%__MODULE__{} = ctx, permission, plane)
      when plane in [:external, :in_chain] do
    if has_permission?(ctx, permission) do
      :ok
    else
      {:error, {:missing_permission, permission}}
    end
  end

  @doc """
  Enforce that a tenant-scoped operation has a resolved tenant.

  Delegates to `Sanctum.TenantPolicy.require_athanor/1` and raises
  `Sanctum.UnauthorizedError` when it reports no resolved athanor — so an
  athanor-less context can never reach a tenant-scoped store. `:platform`
  scope is exempt; otherwise a non-empty resolved athanor_id is required.

  Returns the context unchanged on success (chainable).
  """
  @spec require_tenant!(t()) :: t()
  def require_tenant!(%__MODULE__{} = ctx) do
    case tenant_gate(ctx) do
      :ok -> ctx
      {:error, _} -> raise Sanctum.UnauthorizedError, reason: :missing_tenant
    end
  end

  @doc """
  The athanor this context works in.

  Raises `Sanctum.UnauthorizedError` when unresolved — platform scope
  included. `require_tenant!/1` exempts platform contexts because a system
  task may legitimately cross athanors; a tenant-bearing *store* never runs
  without one, so its verbs read the athanor through here.
  """
  @spec athanor!(t()) :: String.t()
  def athanor!(%__MODULE__{athanor_id: athanor_id})
      when is_binary(athanor_id) and athanor_id != "",
      do: athanor_id

  def athanor!(%__MODULE__{}), do: raise(Sanctum.UnauthorizedError, reason: :missing_tenant)

  @doc """
  Focus the context on an athanor: the one narrowing entry every LiveView
  mount runs through.

  The athanor's person may focus it, and no one else. Anyone who is not
  its owner is answered `{:error, :not_found}`, whether the
  athanor is open, archived or does not exist: the refusal is the same for
  all three, so an outsider learns nothing of which athanors exist or
  what became of them. A platform admin is answered so like anyone else,
  since the capability is over the instance. An archived athanor cannot be
  focused by anyone, and only its person is told that it is archived
  (`:archived`): the owner is read before the standing.

  The athanor is named by its id, or by a map carrying it (`:id`), and
  only the id is read: its row, its standing and its owner are read again
  here, so a caller's stale copy of a row cannot focus an athanor that has
  since been archived or bind the context to a generation it no longer
  has. A store that cannot answer either read is `{:error, :unavailable}`,
  never an absence.

  A context an API key stands behind (`key_bound?/1`: the key's own, or a
  credential derived from it) works in the athanor the key was minted in
  and no other: it focuses that athanor, and any other is answered
  `{:error, :not_found}` before any row is read. Its athanor is archived
  to it as to its person.
  """
  @spec focus(t(), String.t() | %{required(:id) => String.t(), optional(atom()) => term()}) ::
          {:ok, t()} | {:error, :not_found | :archived | :unavailable}
  def focus(%__MODULE__{} = ctx, %{id: athanor_id}) when is_binary(athanor_id),
    do: focus(ctx, athanor_id)

  def focus(%__MODULE__{athanor_id: home} = ctx, athanor_id) when is_binary(athanor_id) do
    cond do
      not key_bound?(ctx) -> read_and_focus(ctx, athanor_id, &owned/2)
      athanor_id == home -> read_and_focus(ctx, athanor_id, &keyed/2)
      true -> {:error, :not_found}
    end
  end

  defp read_and_focus(ctx, athanor_id, admit) do
    case Sanctum.Tenancy.Athanors.get(ctx.instance, athanor_id) do
      {:ok, %{id: ^athanor_id} = athanor} -> admit.(ctx, athanor)
      {:error, :not_found} -> {:error, :not_found}
      {:error, _unreadable} -> {:error, :unavailable}
    end
  end

  @doc """
  Whether an API key stands behind the context: the key's own context
  (`auth_method: :api_key`), or a credential derived from one (its binding's
  source is the key). Such a context belongs to the athanor the key was
  minted in, which `Sanctum.ApiKey.context_from_metadata/3` reads from the
  key's row into `athanor_id`, and `focus/2` never moves it from there.
  """
  @spec key_bound?(t()) :: boolean()
  def key_bound?(%__MODULE__{auth_method: :api_key}), do: true
  def key_bound?(%__MODULE__{credential_binding: %{source_kind: :api_key}}), do: true
  def key_bound?(%__MODULE__{}), do: false

  # A key's own athanor: its standing is the key's (`Sanctum.ApiKey`
  # re-checks the channel on every use), so no owner is read; the athanor's
  # row and standing are, as for anyone.
  defp keyed(_ctx, %{status: "archived"}), do: {:error, :archived}
  defp keyed(ctx, athanor), do: {:ok, refocused(ctx, athanor)}

  # The owner first, the standing second: whether an athanor is archived is
  # its person's to hear, and anyone else is told what a missing athanor
  # tells them.
  defp owned(%__MODULE__{user_id: user_id} = ctx, %{owner_user_id: user_id} = athanor)
       when is_binary(user_id) do
    if athanor.status == "archived",
      do: {:error, :archived},
      else: {:ok, refocused(ctx, athanor)}
  end

  defp owned(_ctx, _athanor), do: {:error, :not_found}

  # A new focus is a new standing read: the binding follows it, naming the
  # athanor's generation as read now.
  defp refocused(%__MODULE__{credential_binding: nil} = ctx, %{id: id}),
    do: %{ctx | athanor_id: id, scope: :athanor}

  defp refocused(%__MODULE__{credential_binding: binding} = ctx, athanor) do
    ctx = %{ctx | athanor_id: athanor.id, scope: :athanor}
    %{ctx | credential_binding: %{binding | athanor_generation: athanor.security_generation}}
  end

  @doc """
  Focuses the caller on another athanor for domain reads or writes after
  checking its owner and archive status. Archived-athanor management uses
  `Sanctum.Providers.Athanor`'s resolution, which permits get and unarchive.

  A user context goes through `focus/2` whole: its owner, and an archived
  athanor refused. A **system** context
  (`auth_method: :system`) crosses tenants by design — recovery resolving
  a stored agent from its owner's tree has no member to speak as — but an
  archived athanor is still refused; the platform plane gets no door into
  a closed furnace either.
  """
  @spec refocus(t(), String.t()) ::
          {:ok, t()} | {:error, :not_found | :archived | :unavailable}
  def refocus(%__MODULE__{auth_method: :system} = ctx, athanor_id)
      when is_binary(athanor_id) do
    case Sanctum.Tenancy.Athanors.get(ctx.instance, athanor_id) do
      {:ok, %{status: "archived"}} -> {:error, :archived}
      {:ok, _} -> {:ok, %{ctx | athanor_id: athanor_id, scope: :athanor}}
      {:error, :not_found} -> {:error, :not_found}
      {:error, _unreadable} -> {:error, :unavailable}
    end
  end

  # No athanor is nothing to open — the spec's `:not_found`, not a clause
  # error from a caller that read an id off a record that had none.
  def refocus(%__MODULE__{}, nil), do: {:error, :not_found}

  def refocus(%__MODULE__{} = ctx, athanor_id), do: focus(ctx, athanor_id)

  @doc """
  Tuple form of the tenant presence-gate: `:ok | {:error, :missing_tenant}`.

  Use this at boundary entry points (plugs, controllers, API-key auth) that
  need to map an unresolved tenant to an HTTP response rather than raise.
  Same gate as `require_tenant!/1` — never let the two drift.
  """
  @spec tenant_ok(t()) :: :ok | {:error, :missing_tenant}
  def tenant_ok(%__MODULE__{} = ctx) do
    case tenant_gate(ctx) do
      :ok -> :ok
      {:error, _} -> {:error, :missing_tenant}
    end
  end

  # The single tenant presence-gate. `:platform` scope is exempt — system
  # tasks legitimately cross tenant boundaries (retention, audit fan-out, the
  # users row that backs `Sanctum.Namespace.lookup/1`),
  # symmetric with `verify_tenant/2`. Otherwise requires a resolved athanor_id.
  defp tenant_gate(%__MODULE__{scope: :platform}), do: :ok
  defp tenant_gate(%__MODULE__{} = ctx), do: Sanctum.TenantPolicy.require_athanor(ctx)

  # ============================================================================
  # Unified Authorization API
  # ============================================================================

  @doc """
  Unified authorization check for action + resource combinations.

  Returns `:ok` if authorized, `{:error, reason}` if not.

  This is the **authoritative** tenant + permission check. A resource that
  carries a tenant identity must be passed as one of the recognized tuples so
  its tenant is verified here, via `Sanctum.TenantPolicy`:

  - `{:execution, record}` — permission + per-record
    `verify_tenant`; the record must carry `:user_id` (attribution) and
    `:athanor_id`. There is no per-person gate: the athanor is one person's.
  - `{:tenant, record}` — permission + per-record `verify_tenant`.
  - `nil` / a shape with no tenant identity — permission + tenant *presence*
    only. The storage primitive (`Arca.QueryHelpers.where_tenant/2`,
    `Arca.Storage.tenant_segments/1`) is a fail-closed **backstop** for these,
    not the primary control — so a tenant-bearing record must use a tuple
    above rather than rely on storage scoping.

  ## Authorization Modes

  - **Permission-only**: `authorize(ctx, :execute, nil)` — checks permission
  - **Tenant-bearing record**: `authorize(ctx, :storage_read, {:execution, record})` —
    checks permission and that the record's athanor is the context's

  The permission argument is a `Sanctum.Atoms` permission atom, not an
  action verb — there is no alias mapping.

  ## Examples

      iex> ctx = Sanctum.TestContext.local()
      iex> Sanctum.Context.authorize(ctx, :execute, nil)
      :ok

      iex> ctx = Sanctum.Context.build(instance: instance, user_id: "u1", athanor_id: "ath_1", permissions: [:storage_read], via: :screen, authenticated: true)
      iex> record = %{user_id: "u1", athanor_id: "ath_1"}
      iex> Sanctum.Context.authorize(ctx, :storage_read, {:execution, record})
      :ok
  """
  @spec authorize(t(), atom(), term()) :: :ok | {:error, Sanctum.Unauthorized.reason()}
  def authorize(%__MODULE__{} = ctx, action), do: authorize(ctx, action, nil)

  # Unauthenticated contexts are never authorized. This MUST precede the
  # generic clause so an unauthenticated context is never authorized.
  def authorize(%__MODULE__{authenticated: false}, _action, _resource) do
    {:error, :unauthenticated}
  end

  def authorize(%__MODULE__{} = ctx, action, resource) when is_atom(action) do
    do_authorize(ctx, action, resource)
  end

  # Permission-only check (no resource whose tenant to verify). Also
  # enforce the tenant scope (via `Sanctum.TenantPolicy`) so an athanor-less
  # context is rejected centrally rather than relying on storage-layer scoping.
  defp do_authorize(%__MODULE__{} = ctx, action, nil) do
    with :ok <- require_permission(ctx, action),
         :ok <- tenant_ok(ctx) do
      :ok
    else
      {:error, _} = err ->
        log_denial(ctx, action, nil)
        err
    end
  end

  # Tenant-bearing resources authorize identically: permission + per-record
  # athanor equality via verify_tenant. The athanor is one person's, so
  # there is NO per-person gate; user_id stays on records for
  # attribution only. :execution still requires a :user_id key so a tag
  # that promises an owner but carries none fails closed in the malformed
  # clause below (rather than passing on tenant presence alone).
  defp do_authorize(%__MODULE__{} = ctx, action, {:execution, %{user_id: _} = record}) do
    verify_tenant_resource(ctx, action, record)
  end

  defp do_authorize(%__MODULE__{} = ctx, action, {:tenant, %{} = record}) do
    verify_tenant_resource(ctx, action, record)
  end

  # A tagged owner/tenant resource that did not structurally match the typed
  # clauses above — e.g. `{:execution, record}` with no `:user_id`, or a
  # `{:tenant, non_map}` — is caller misuse. Fail closed rather than fall
  # through to the permission + tenant-presence-only path below, which would
  # silently skip the per-record tenant check the tag implies.
  defp do_authorize(%__MODULE__{} = ctx, action, {tag, _})
       when tag in [:execution, :tenant] do
    log_denial(ctx, action, {tag, :malformed_resource})
    {:error, {:malformed_resource, tag}}
  end

  # An UNTAGGED value that visibly carries a tenant identity is the same
  # misuse, mechanically refused: the contract below says a tenant-bearing
  # record must arrive tagged so its athanor is checked authoritatively —
  # falling through would silently skip exactly that check.
  defp do_authorize(%__MODULE__{} = ctx, action, %{athanor_id: _}) do
    log_denial(ctx, action, {:untagged_tenant_resource, :refused})
    {:error, :untagged_tenant_resource}
  end

  defp do_authorize(%__MODULE__{} = ctx, action, %{"athanor_id" => _}) do
    log_denial(ctx, action, {:untagged_tenant_resource, :refused})
    {:error, :untagged_tenant_resource}
  end

  # For resources without tenant identity, enforce permission and tenant
  # presence. Pass tenant-owned records as {:execution | :tenant, record}
  # for the per-record tenant check. Storage queries also enforce the
  # context's athanor.
  defp do_authorize(%__MODULE__{} = ctx, action, _resource) do
    do_authorize(ctx, action, nil)
  end

  # Shared body for tenant-bearing resources: permission + per-record
  # athanor equality. The single authorization path for
  # {:execution|:tenant}. verify_tenant (Sanctum.TenantPolicy) logs any
  # tenant mismatch, so this does not re-log.
  defp verify_tenant_resource(%__MODULE__{} = ctx, action, record) do
    with :ok <- require_permission(ctx, action),
         :ok <- verify_tenant(ctx, record) do
      :ok
    end
  end

  # Tenant boundary check for resource access. Platform scope bypasses;
  # otherwise `Sanctum.TenantPolicy` rejects a nil/"" athanor and requires
  # the record's athanor to equal the context's.
  defp verify_tenant(%__MODULE__{} = ctx, record) do
    Sanctum.TenantPolicy.verify(ctx, record)
  end

  # user_id and auth_method ride the rostered Logger metadata — the
  # message carries only what the roster does not.
  defp log_denial(%__MODULE__{} = ctx, action, resource) do
    Logger.warning(
      "[Sanctum.Context] Authorization denied: " <>
        "action=#{action} resource=#{inspect(resource)} scope=#{ctx.scope}"
    )
  end

  # Audit/telemetry + gate for platform-scope construction (see build/1).
  defp audit_platform!(%__MODULE__{scope: :platform} = ctx, sanctioned?) do
    caller = platform_caller()

    Sanctum.Telemetry.platform_context_event(%{
      user_id: ctx.user_id,
      auth_method: ctx.auth_method,
      namespace: ctx.namespace,
      sanctioned: sanctioned?,
      caller: caller
    })

    unless sanctioned? do
      raise ArgumentError,
            "Sanctum.Context.build/1: a platform-scope context is built only by " <>
              "Sanctum.Context.internal/2 / Sanctum.system_context/1 " <>
              "(tests: Sanctum.TestContext.platform/1); " <>
              "caller=#{caller} user=#{ctx.user_id} auth_method=#{ctx.auth_method}"
    end

    :ok
  end

  defp audit_platform!(_ctx, _sanctioned?), do: :ok

  # First stacktrace frame outside this module — cheap; the platform path is
  # low-frequency (system / cron / bootstrap), not per-request.
  defp platform_caller do
    case Process.info(self(), :current_stacktrace) do
      {:current_stacktrace, frames} ->
        frames
        |> Enum.drop_while(fn {mod, _f, _a, _l} -> mod in [__MODULE__, Process, :erlang] end)
        |> List.first()
        |> format_frame()

      _ ->
        "unknown"
    end
  end

  defp format_frame({mod, fun, arity, loc}) do
    "#{inspect(mod)}.#{fun}/#{arity} (#{Keyword.get(loc, :file, "?")}:#{Keyword.get(loc, :line, 0)})"
  end

  defp format_frame(_), do: "unknown"
end
