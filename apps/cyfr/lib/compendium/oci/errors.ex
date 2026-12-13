# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.OCI.Errors do
  @moduledoc """
  Structured error types for OCI Distribution operations.
  """

  @type error_reason ::
          :unauthorized
          | :not_found
          | :conflict
          | :manifest_invalid
          | :invalid_request
          | :blob_upload_failed
          | :registry_unavailable
          | :digest_mismatch
          | :rate_limited
          | :unsupported_media_type
          | :parse_error
          | :ssrf_blocked
          | :policy_acceptance_required
          | :admin_required
          | :taken_down
          | :registry_host_mismatch

  @typedoc """
  `credential` is set on a 401 or 403 by whoever sent the request (the OCI
  transport, the registry's REST client): the key of the push token that
  request carried (`Compendium.OCI.Auth.credential_key/1` of its
  authorization header, `"anonymous"` when it carried none), never the
  token. A read carries none.
  """
  @type t :: %__MODULE__{
          reason: error_reason(),
          message: String.t(),
          registry: String.t() | nil,
          status: integer() | nil,
          detail: term(),
          credential: String.t() | nil
        }

  defstruct [:reason, :message, :registry, :status, :detail, :credential]

  @doc "Build an error from an HTTP response status and body."
  @spec from_response(integer(), binary(), String.t()) :: t()
  # 400: the registry refused what was sent and says why in its first
  # error's message, which the person reads after CYFR's naming of the
  # registry (`registry_words/3`), treated as another party's words.
  def from_response(400, body, registry) do
    parsed = parse_errors(body)

    %__MODULE__{
      reason: :invalid_request,
      message: registry_words(parsed, registry, "Request refused by #{registry}"),
      registry: registry,
      status: 400,
      detail: parsed
    }
  end

  def from_response(401, body, registry) do
    %__MODULE__{
      reason: :unauthorized,
      message: "Authentication required for #{registry}",
      registry: registry,
      status: 401,
      detail: parse_errors(body)
    }
  end

  def from_response(403, body, registry) do
    %__MODULE__{
      reason: :unauthorized,
      message: "Access denied for #{registry}",
      registry: registry,
      status: 403,
      detail: parse_errors(body)
    }
  end

  # 404: what the registry says it does not hold, in its first error's
  # message, masked as a 400's is; a body with no message is a bare
  # "not found".
  def from_response(404, body, registry) do
    parsed = parse_errors(body)

    %__MODULE__{
      reason: :not_found,
      message: registry_words(parsed, registry, "Resource not found on #{registry}"),
      registry: registry,
      status: 404,
      detail: parsed
    }
  end

  def from_response(429, body, registry) do
    %__MODULE__{
      reason: :rate_limited,
      message: "Rate limited by #{registry}",
      registry: registry,
      status: 429,
      detail: parse_errors(body)
    }
  end

  def from_response(409, body, registry) do
    parsed = parse_errors(body)

    %__MODULE__{
      reason: :conflict,
      message: registry_words(parsed, registry, "Resource conflict on #{registry}"),
      registry: registry,
      status: 409,
      detail: parsed
    }
  end

  # 412 Precondition Failed: the identity has not accepted the registry's
  # current policy version. The body's `required_version` field is lifted
  # into `detail`, which the logged error (`to_log_string/1`) prints.
  def from_response(412, body, registry) do
    parsed = parse_errors(body)

    # A 412 whose body is not the `errors` array shape (a proxy page, a
    # bare string) is still a 412 — read what code there is, never crash on
    # the shape.
    code =
      case parsed do
        [%{"code" => c} | _] when is_binary(c) -> c
        _ -> ""
      end

    reason =
      case code do
        "POLICY_ACCEPTANCE_REQUIRED" -> :policy_acceptance_required
        _ -> :manifest_invalid
      end

    required_version =
      with {:ok, decoded} <- Jason.decode(body),
           ver when is_binary(ver) <- decoded["required_version"] do
        ver
      else
        _ -> nil
      end

    %__MODULE__{
      reason: reason,
      message: "Policy acceptance required on #{registry}",
      registry: registry,
      status: 412,
      detail: %{errors: parsed, required_version: required_version}
    }
  end

  # 410 Gone — a registry signals taken-down entries on REST detail handlers
  # and on OCI gateway `/v2/*` manifest pulls. The status code is
  # authoritative; the `X-Cyfr-Entry-Status: taken_down` header beside it
  # is not read.
  def from_response(410, body, registry) do
    %__MODULE__{
      reason: :taken_down,
      message: "Entry taken down on #{registry}",
      registry: registry,
      status: 410,
      detail: parse_errors(body)
    }
  end

  def from_response(status, body, registry) when status >= 500 do
    %__MODULE__{
      reason: :registry_unavailable,
      message: "Registry #{registry} returned server error #{status}",
      registry: registry,
      status: status,
      detail: parse_errors(body)
    }
  end

  def from_response(status, body, registry) do
    %__MODULE__{
      reason: :manifest_invalid,
      message: "Unexpected response #{status} from #{registry}",
      registry: registry,
      status: status,
      detail: parse_errors(body)
    }
  end

  # The registry's own words, its first error's message, as `parse_errors/1`
  # treated them, carried after CYFR's sentence on a line of their own
  # (`Prima.Refusal.said/2`), so neither a page nor a command line draws
  # them as CYFR's; `otherwise` when it gave none.
  defp registry_words([%{"message" => msg} | _], registry, _otherwise)
       when is_binary(msg) and msg != "",
       do: Prima.Refusal.said(registry, msg)

  defp registry_words(_parsed, _registry, otherwise), do: otherwise

  @doc "Build an error for a connection failure."
  @spec connection_error(String.t(), term()) :: t()
  def connection_error(registry, reason) do
    %__MODULE__{
      reason: :registry_unavailable,
      # `message` is the user-facing half and `detail` already holds the raw
      # term, so the transport's own shape does not belong in both. It read
      # `inspect(reason)` here, which put a Mint or File tuple in front of
      # whoever ran the command; `to_log_string/1` still prints the detail.
      message: "Failed to connect to #{registry}",
      registry: registry,
      status: nil,
      detail: reason
    }
  end

  @doc """
  Build an error from a response of the registry's REST API, named by the
  host this deployment configures for it
  (`Compendium.RegistryHost.canonical_rest_host/0`).
  """
  @spec from_api_response(integer(), binary(), String.t()) :: t()
  def from_api_response(status, body, operation)

  # A member change goes under the namespace's own push token
  # (`Compendium.Providers.Shared.namespace_bearer/2`), so the registry's
  # 403 to one is the caller's role in the namespace: only its
  # administrators change its members, and no sync grants that.
  def from_api_response(403, body, operation)
      when operation in ~w(add_member update_member remove_member) do
    %__MODULE__{
      reason: :admin_required,
      message: "Only an administrator of this namespace can add, change or remove its members.",
      registry: Compendium.RegistryHost.canonical_rest_host(),
      status: 403,
      detail: %{operation: operation, original_detail: parse_errors(body)}
    }
  end

  def from_api_response(status, body, operation) do
    err = from_response(status, body, Compendium.RegistryHost.canonical_rest_host())
    %{err | detail: %{operation: operation, original_detail: err.detail}}
  end

  @doc "Build a connection error for the registry's REST API, named as `from_api_response/3` names it."
  @spec api_connection_error(term()) :: t()
  def api_connection_error(reason) do
    connection_error(Compendium.RegistryHost.canonical_rest_host(), reason)
  end

  @doc "The refusal for an OCI host other than this deployment's canonical one."
  @spec host_not_canonical(String.t(), String.t()) :: t()
  def host_not_canonical(host, canonical) when is_binary(host) and is_binary(canonical) do
    %__MODULE__{
      reason: :registry_host_mismatch,
      message: "This deployment only supports #{canonical}, got: #{host}.",
      registry: host,
      status: nil,
      detail: nil
    }
  end

  @doc """
  Build a parse error for an unexpected response format from the
  registry's REST API, named as `from_api_response/3` names it.
  """
  @spec parse_error(String.t(), term()) :: t()
  def parse_error(operation, detail) do
    registry = Compendium.RegistryHost.canonical_rest_host()

    %__MODULE__{
      reason: :parse_error,
      message: "Unexpected response format from #{registry} during #{operation}",
      registry: registry,
      status: nil,
      detail: detail
    }
  end

  @doc "Build a digest mismatch error."
  @spec digest_mismatch(String.t(), String.t()) :: t()
  def digest_mismatch(expected, actual) do
    %__MODULE__{
      reason: :digest_mismatch,
      message: "Digest mismatch: expected #{expected}, got #{actual}",
      registry: nil,
      status: nil,
      detail: %{expected: expected, actual: actual}
    }
  end

  @doc """
  Format error for display — includes HTTP status and reason when present,
  as CYFR's note (`Prima.Refusal.noted/2`): in CYFR's naming of the
  registry, never after the registry's own words.
  """
  @spec to_string(t()) :: String.t()
  def to_string(%__MODULE__{message: message, status: nil, reason: nil}), do: message
  def to_string(%__MODULE__{message: message, status: nil}), do: message

  def to_string(%__MODULE__{message: message, status: status, reason: reason}) do
    suffix =
      [if(status, do: "HTTP #{status}"), if(reason, do: "#{reason}")]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(", ")

    if suffix == "", do: message, else: Prima.Refusal.noted(message, " (#{suffix})")
  end

  @doc """
  The sentence a person reads of `err`: `to_string/1` with its
  `actionable_hint/1` as CYFR's advice (`Prima.Refusal.advised/2`), before
  the registry's own words when it carries them, never after.
  """
  @spec advised(t()) :: String.t()
  def advised(%__MODULE__{} = err),
    do: Prima.Refusal.advised(__MODULE__.to_string(err), actionable_hint(err))

  @doc "Verbose format for Logger output — includes detail field."
  @spec to_log_string(t()) :: String.t()
  def to_log_string(%__MODULE__{detail: nil} = err), do: __MODULE__.to_string(err)

  def to_log_string(%__MODULE__{detail: detail} = err) do
    "#{__MODULE__.to_string(err)} — detail: #{inspect(detail)}"
  end

  @doc "Returns user-facing guidance based on error reason."
  @spec actionable_hint(t()) :: String.t()
  # A sync mends only a push token the refused request carried. A read
  # carries none, so its refusal is the registry's own, with no advice.
  def actionable_hint(%__MODULE__{reason: :unauthorized, credential: credential}) do
    if carried_token?(credential), do: "Sync your push tokens on the Registry page.", else: ""
  end

  # The local credential store could not answer (`Compendium.OCI.Auth`):
  # nothing reached the registry, so no network advice; its message says
  # the store could not be read.
  def actionable_hint(%__MODULE__{detail: %{credential_store: _}}), do: ""

  def actionable_hint(%__MODULE__{reason: :registry_unavailable}),
    do: "Check your network connection and verify the registry is reachable."

  def actionable_hint(%__MODULE__{reason: :rate_limited}),
    do: "Wait and retry — the registry is rate-limiting requests."

  # A not-found names an entry only where the request named one: an OCI
  # fetch, or a registry API operation on an entry. A page, namespace or
  # search the registry does not serve has no entry reference to verify.
  def actionable_hint(%__MODULE__{reason: :not_found, detail: %{operation: operation}}),
    do: if(String.ends_with?(operation, "_entry"), do: entry_not_found_hint(), else: "")

  def actionable_hint(%__MODULE__{reason: :not_found}), do: entry_not_found_hint()

  def actionable_hint(%__MODULE__{reason: :digest_mismatch}),
    do: "Pull the entry again — the cached content may be corrupted."

  def actionable_hint(%__MODULE__{reason: :conflict}),
    do: "Publish with a new version number instead."

  def actionable_hint(%__MODULE__{reason: :parse_error}),
    do: "This may indicate a registry API version mismatch. Check for updates."

  def actionable_hint(%__MODULE__{reason: :ssrf_blocked}),
    do:
      "The registry returned a redirect to a blocked address. This may indicate a misconfigured or malicious registry."

  def actionable_hint(%__MODULE__{reason: :taken_down, registry: registry}),
    do:
      "The entry was removed by #{registry || "the registry"}'s moderators. If you believe this was in error, appeal the takedown on the Registry page."

  def actionable_hint(%__MODULE__{}), do: ""

  defp carried_token?(credential),
    do: is_binary(credential) and credential != Compendium.OCI.Auth.credential_key([])

  defp entry_not_found_hint, do: "Verify the entry's reference is correct."

  # The registry's words are another party's: treated once, here, where
  # they are taken (`Prima.Sanitizer.foreign/2`: masked, control
  # characters out, bounded), so no message, detail or log line downstream
  # holds the raw form.
  defp parse_errors(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"errors" => errors}} when is_list(errors) -> Enum.map(errors, &treated/1)
      _ -> Prima.Sanitizer.foreign(body)
    end
  end

  defp parse_errors(other), do: other

  defp treated(%{} = error),
    do:
      Map.new(error, fn
        {key, value} when is_binary(value) -> {key, Prima.Sanitizer.foreign(value)}
        pair -> pair
      end)

  defp treated(value) when is_binary(value), do: Prima.Sanitizer.foreign(value)
  defp treated(_other), do: nil
end
