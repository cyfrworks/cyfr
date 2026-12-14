# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule CyfrWeb.Plugs.Authenticate do
  @moduledoc """
  Resolves the caller's `%Sanctum.Context{}` and assigns it as `:context`.

  Every request carries its own credential, read against the store on each
  call through `Sanctum.Caller`, so a revoked key stops working on the next
  one.

  1. `Authorization: Bearer …` — an API key. Any other bearer, a person's
     session token among them, is refused with 401 exactly as a wrong key
     is, never served as an anonymous caller: a person acts on the screen.
  2. None — an unauthenticated context. This is not an error: the surface
     behind this plug gates per action and some are deliberately public.

  A store that cannot judge the key is distinguished from a refused one
  and fails closed with 503; it never degrades to unauthenticated.

  Every context this plug assigns carries the origin `programmatic`
  (`Prima.Origin`): the HTTP API and MCP are programmatic surfaces. It
  carries the door its pipeline names (`Prima.Via`), whatever the request
  says.

  ## Options

  - `:via` — the door the pipeline is, `:mcp` or `:api`. Required.
  - `:errors` — rejection renderer, defaulting to `CyfrWeb.ApiError`. A
    JSON-RPC route passes its own renderer.

  This plug carries no protocol knowledge. The MCP endpoint's own conformance
  rules — the per-request `_meta`, the mirrored headers — live in
  `Emissary.Web.Plugs.MCPRequestMetadata`, which runs after it.
  """

  import Plug.Conn

  alias Sanctum.Context

  @default_errors CyfrWeb.ApiError

  def init(opts) do
    via = Keyword.fetch!(opts, :via)

    unless via in [:mcp, :api],
      do:
        raise(
          ArgumentError,
          "Authenticate's :via is :mcp or :api, got " <> Prima.LoggerContext.shape(via)
        )

    Keyword.put_new(opts, :errors, @default_errors)
  end

  def call(conn, opts) do
    errors = Keyword.fetch!(opts, :errors)
    via = Keyword.fetch!(opts, :via)

    case resolve_bearer_credential(conn, via) do
      {:ok, context} ->
        Prima.LoggerContext.set_from_context(context)
        assign(conn, :context, established(conn, context))

      # No credential at all: the public surface is reachable that way, and
      # the router gates per action.
      :no_key ->
        context = established(conn, unauthenticated_context(conn, via))
        Prima.LoggerContext.set_from_context(context)
        assign(conn, :context, context)

      {:error, :missing_tenant} ->
        # A key that stands, whose athanor is gone.
        missing_tenant_error_response(conn, errors)

      {:error, :auth_provider_error} ->
        # The store could not answer: a 503, never a 401 — the key was
        # not judged.
        auth_provider_error_response(conn, errors)

      {:error, reason} ->
        # A key presented and refused.
        error_response(conn, reason, errors)
    end
  end

  defp missing_tenant_error_response(conn, errors) do
    reason = {:missing_tenant, :no_athanor}
    errors.halt(conn, 403, reason, Sanctum.Unauthorized.message(reason))
  end

  # The store could not judge the key: unavailable, never a verdict on it.
  defp auth_provider_error_response(conn, errors) do
    errors.halt(conn, 503, :auth_provider_error, "Authentication service unavailable")
  end

  # The caller's address, carried on the context so an ANONYMOUS action can
  # charge a per-address budget without a conn. `Sanctum.Providers.Session`'s
  # device flows are the case: they are `auth: :anonymous` and reached only
  # over `/mcp`, where the transport meters all methods together — so
  # several addresses could still exhaust the global sign-in ceiling
  # between them while none tripped the shared bucket.
  #
  # Not identity, and it authorizes nothing. `Sanctum.ClientIp.resolve/1`
  # is the same trust boundary every limiter uses.
  defp stamp_client_ip(conn, %Context{} = context) do
    %{context | client_ip: Sanctum.ClientIp.resolve(conn)}
  end

  # The context as the surface hands it on: the caller's address, the
  # request's identity the pipeline minted (`CyfrWeb.Plugs.CallIdentity`)
  # — its request id and the admission's call id, which the gate takes as
  # its own — and the origin of this admission path. A call over the HTTP
  # API or MCP is `programmatic`: a key or none proves who is calling,
  # never that a person is present.
  defp established(conn, %Context{} = context) do
    stamped = CyfrWeb.Plugs.CallIdentity.stamp(conn, stamp_client_ip(conn, context))
    %{stamped | origin: :programmatic}
  end

  defp unauthenticated_context(conn, via) do
    Context.build(
      instance: CyfrWeb.Ingress.instance!(conn),
      user_id: nil,
      athanor_id: nil,
      permissions: [],
      scope: :athanor,
      auth_method: nil,
      via: via,
      authenticated: false
    )
  end

  # ============================================================================
  # The bearer: an API key
  # ============================================================================

  # Every bearer is judged as a key, whatever it looks like, so a session
  # token is refused in a wrong key's words and timing
  # (`Sanctum.ApiKey.validate/3` equalizes a malformed key's path with the
  # store's). Returns {:ok, context}, :no_key when no bearer is present, or
  # {:error, reason}.
  defp resolve_bearer_credential(conn, via) do
    case Sanctum.BearerToken.read(conn) do
      nil -> :no_key
      key -> validate_api_key(conn, key, via)
    end
  end

  # Validate an API key and build an athanor-scoped context from the key row.
  #
  # API keys are ATHANOR credentials: the athanor comes from the stored key
  # (Sanctum.ApiKey.context_from_metadata/3) — never from the request or the
  # creating user's *current* standing. Revocation is the control. An athanor-less key is
  # rejected by the tenant gate (`Sanctum.Caller`'s).
  # The one recipe establishes the key; this surface maps its refusals to
  # the wire. An archived athanor or a denied creator answers exactly like
  # a revoked key, so nothing about either leaks.
  defp validate_api_key(conn, key, via) do
    case Sanctum.Caller.establish(CyfrWeb.Ingress.instance!(conn), {:api_key, key},
           client_ip: Sanctum.ClientIp.resolve(conn),
           entry: Sanctum.ClientIp.ingress(conn),
           via: via
         ) do
      {:ok, ctx} -> {:ok, ctx}
      {:error, :no_athanor} -> {:error, :missing_tenant}
      {:error, :invalid_credential} -> {:error, :invalid_api_key}
      {:error, :revoked} -> {:error, :api_key_revoked}
      {:error, :ip_not_allowed} -> {:error, :ip_not_allowed}
      {:error, :unavailable} -> {:error, :auth_provider_error}
    end
  end

  # Each refusal renders with its own sentence (`Prima.Refusal`).
  defp error_response(conn, :invalid_api_key, errors),
    do: errors.halt(conn, 401, :invalid_api_key, nil)

  defp error_response(conn, :api_key_revoked, errors),
    do: errors.halt(conn, 401, :api_key_revoked, nil)

  defp error_response(conn, :ip_not_allowed, errors),
    do: errors.halt(conn, 403, :ip_not_allowed, nil)
end
