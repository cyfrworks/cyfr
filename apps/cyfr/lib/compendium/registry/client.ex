# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Registry.Client do
  @moduledoc """
  REST client for the cyfr.run registry API.

  Sibling of `Compendium.Registry.Identity` (reads identity from stored push
  tokens) and `Compendium.Registry.CredentialStore` (persists those tokens).
  This module talks the wire protocol; the other two own local state.

  Handles search, discover, entry metadata, namespace, tokens and
  members endpoints (`/v1/*`), and sends every operation a key of the
  person's account signed (`signed/2`, `Prima.RegistryRequest`): no
  identity provider's token is ever sent. No read carries a token (search,
  the entry listing, an entry, a namespace, its policy): the registry
  serves each without one and refuses one whose bearer no longer stands.
  Each namespace-scoped call carries the bearer its caller passes. Push and pull use OCI protocol
  through the gateway (`registry.cyfr.run/v2/`) via
  `Compendium.OCI.Client`.

  Works against both the apex cyfr.run and a self-hosted cyfr.run — the
  REST host is sourced from `:cyfr, :registry_url` and is build-agnostic.
  """

  require Logger

  alias Compendium.OCI.Errors
  alias Compendium.Registry.CredentialStore
  alias Compendium.Registry.Transport

  # -- Public API --

  @doc """
  Search for entries on the cyfr.run registry.

  Sends GET /v1/entries with query parameters (q, kind, category, license,
  limit, offset, tags), under no token: the search is public, and the
  registry refuses one whose bearer no longer stands (HTTP 401).
  """
  @spec search(map()) :: {:ok, map()} | {:error, Errors.t()}
  def search(params) when is_map(params) do
    case Transport.request(:get, url("/v1/entries" <> build_search_query(params)), [], nil) do
      {:ok, 200, _headers, body} ->
        case listing(body) do
          {:ok, entries, total} -> {:ok, %{entries: entries, total: total}}
          {:error, reason} -> {:error, Errors.parse_error("search", reason)}
        end

      {:ok, status, _headers, body} ->
        {:error, refused(status, body, "search", [])}

      {:error, %Errors{} = err} ->
        {:error, err}
    end
  end

  @doc """
  Discover entries on the cyfr.run registry.

  Sends GET /v1/entries, filtered by `namespace` and `kind` when given,
  under no token, as `search/1` does.
  """
  @spec discover(map()) :: {:ok, map()} | {:error, Errors.t()}
  def discover(params) when is_map(params) do
    case Transport.request(:get, url("/v1/entries" <> build_discover_query(params)), [], nil) do
      {:ok, 200, _headers, body} ->
        case listing(body) do
          {:ok, entries, total} ->
            {:ok,
             %{
               registry: Compendium.RegistryHost.canonical_host(),
               entries: entries,
               total: total
             }}

          {:error, reason} ->
            {:error, Errors.parse_error("discover", reason)}
        end

      {:ok, status, _headers, body} ->
        {:error, refused(status, body, "discover", [])}

      {:error, %Errors{} = err} ->
        {:error, err}
    end
  end

  @doc """
  Get an entry's metadata from the cyfr.run index, by its kind's letter,
  namespace, name and version.

  Sends GET /v1/entries/:namespace/:kind/:name/:version, under no token.
  """
  @spec get_entry(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, Errors.t()}
  def get_entry(kind, namespace, name, version) do
    entry_at(entry_path(namespace, kind, name) <> "/" <> seg(version))
  end

  @doc """
  The newest release the registry holds eligible for a pull that names no
  version: GET /v1/entries/:namespace/:kind/:name. The registry decides
  eligibility (active or deprecated, never yanked or taken down) and
  answers 404 when no release is eligible. Sent under no token.
  """
  @spec get_latest_entry(String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, Errors.t()}
  def get_latest_entry(kind, namespace, name) do
    entry_at(entry_path(namespace, kind, name))
  end

  # An entry's route: one segment order for reads and moderation alike,
  # the namespace first and the kind as its letter.
  defp entry_path(namespace, kind, name),
    do: "/v1/entries/#{seg(namespace)}/#{seg(kind)}/#{seg(name)}"

  defp entry_at(path) do
    case Transport.request(:get, url(path), [], nil) do
      {:ok, 200, _headers, body} ->
        case Jason.decode(body) do
          {:ok, entry} when is_map(entry) ->
            {:ok, one_line_reason(entry)}

          {:ok, unexpected} ->
            {:error, Errors.parse_error("get_entry", unexpected)}

          {:error, reason} ->
            {:error, Errors.parse_error("get_entry", reason)}
        end

      {:ok, status, _headers, body} ->
        {:error, refused(status, body, "get_entry", [])}

      {:error, %Errors{} = err} ->
        {:error, err}
    end
  end

  # Each operation a person signs, and the route the registry takes it at.
  @routes %{
    "handle.claim" => "/v1/namespaces/personal/claim",
    "tokens.mint" => "/v1/tokens/mint",
    "policy.accept" => "/v1/legal/accept",
    "appeal.file" => "/v1/appeals",
    "publisher.claim" => "/v1/namespaces/publisher/claim",
    "publisher.verify" => "/v1/namespaces/publisher/verify"
  }

  # The operations whose answer carries a push token: their log line is
  # redacted.
  @token_answers ["tokens.mint", "publisher.verify"]

  @typedoc """
  Why a signed operation did not complete: the registry's refusals
  (`Prima.RegistryRequest.refusals/0`, `policy_required` carrying the
  version the registry requires; `unknown_identity` among them for an
  account the registry's directory no longer serves), `:registry_unavailable`
  for no usable answer, and `:malformed_answer` for an answer that cannot
  be read.
  """
  @type signed_refusal ::
          Prima.RegistryRequest.refusal()
          | {:policy_required, String.t() | nil}
          | :registry_unavailable
          | :malformed_answer

  @doc """
  Send `bytes`, a registry request for `operation` that a key of the
  person's account signed (`Prima.RegistryRequest`; this CYFR holds no
  key of anyone's, `Sanctum.SignIn` takes the signature), to the route the
  registry takes it at. Answers the registry's decoded answer, or a
  refusal (`t:signed_refusal/0`). Nothing is written here: what the
  answer means is the caller's.

  The request runs in the calling process, so it stops with it; a
  registry that cannot be reached, or answers 5xx, is
  `:registry_unavailable`, and a `POST` is never replayed after the
  registry may have acted on it (`Compendium.Registry.Transport`).
  """
  @spec signed(String.t(), binary()) :: {:ok, map()} | {:error, signed_refusal()}
  def signed(operation, bytes) when is_map_key(@routes, operation) and is_binary(bytes) do
    result =
      :post
      |> Transport.request(url(Map.fetch!(@routes, operation)), json_headers(), bytes)
      |> signed_answer()

    log_signed(operation, result)
    result
  end

  defp signed_answer({:ok, status, _headers, body}) when status in 200..299 do
    case Jason.decode(body) do
      {:ok, %{} = answer} -> {:ok, answer}
      _unreadable -> {:error, :malformed_answer}
    end
  end

  defp signed_answer({:ok, status, _headers, body}) do
    case Prima.RegistryRequest.refusal(body) do
      {:ok, :policy_required} -> {:error, {:policy_required, required_version(body)}}
      {:ok, refusal} -> {:error, refusal}
      {:error, :malformed_answer} when status >= 500 -> {:error, :registry_unavailable}
      {:error, :malformed_answer} -> {:error, :malformed_answer}
    end
  end

  defp signed_answer({:error, %Errors{}}), do: {:error, :registry_unavailable}

  # The version a `POLICY_ACCEPTANCE_REQUIRED` envelope carries beside its
  # errors, when it is text.
  defp required_version(body) do
    case Jason.decode(body) do
      {:ok, %{"required_version" => version}} when is_binary(version) -> version
      _none -> nil
    end
  end

  defp log_signed(operation, {:ok, answer}) when operation in @token_answers,
    do: log_token_returning_result(operation, {:ok, answer})

  defp log_signed(_operation, {:ok, _answer}), do: :ok

  defp log_signed(operation, {:error, reason}),
    do: Logger.warning("[Compendium.Registry.Client] #{operation} refused — #{inspect(reason)}")

  @doc """
  Call `GET /v1/namespaces/{slug}`. Public endpoint, no auth required.
  """
  @spec get_namespace(String.t()) :: {:ok, map()} | {:error, Errors.t()}
  def get_namespace(slug) do
    url = url("/v1/namespaces/#{seg(slug)}")
    Transport.request(:get, url, [], nil) |> interpret_response("get_namespace", [])
  end

  @doc """
  Call `GET /v1/namespaces/{slug}/tokens`. Lists push tokens for the namespace.

  Auth: Bearer for `{slug}`. The server only lists tokens for the namespace
  the bearer authorizes (403 otherwise). The response lists each token's id
  and metadata only — no raw secrets — so
  there is no log-redaction wrapper around this call.
  """
  @spec list_tokens(String.t(), String.t()) :: {:ok, map()} | {:error, Errors.t()}
  def list_tokens(slug, bearer_token) do
    headers = bearer(bearer_token)
    url = url("/v1/namespaces/#{seg(slug)}/tokens")
    Transport.request(:get, url, headers, nil) |> interpret_response("list_tokens", headers)
  end

  @doc """
  Call `POST /v1/namespaces/{slug}/tokens`. Issues an additional push token.
  """
  @spec issue_additional_token(Prima.Instance.t(), String.t(), String.t(), String.t() | nil) ::
          {:ok, map()} | {:error, Errors.t()}
  def issue_additional_token(%Prima.Instance{} = instance, slug, bearer_token, label \\ nil) do
    label = label || CredentialStore.device_label(instance)
    body = Jason.encode!(%{label: label})

    headers = json_headers() ++ bearer(bearer_token)

    url = url("/v1/namespaces/#{seg(slug)}/tokens")

    Transport.request(:post, url, headers, body)
    |> interpret_response("issue_additional_token", headers)
    |> tap(&log_token_returning_result("issue_additional_token", &1))
  end

  @doc """
  Call `DELETE /v1/namespaces/{slug}/tokens/{id}`.
  """
  @spec revoke_token(String.t(), String.t(), String.t()) :: :ok | {:error, Errors.t()}
  def revoke_token(slug, token_id, bearer_token) do
    headers = bearer(bearer_token)
    url = url("/v1/namespaces/#{seg(slug)}/tokens/#{seg(token_id)}")

    case Transport.request(:delete, url, headers, nil) do
      {:ok, status, _h, _body} when status in 200..299 -> :ok
      {:ok, status, _h, body} -> {:error, refused(status, body, "revoke_token", headers)}
      {:error, %Errors{} = err} -> {:error, err}
    end
  end

  @doc """
  Call `POST /v1/namespaces/{slug}/members`. Admin-only.
  """
  @spec add_member(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, Errors.t()}
  def add_member(slug, target_personal_slug, role, bearer_token) do
    body = Jason.encode!(%{target_personal_slug: target_personal_slug, role: role})

    headers = json_headers() ++ bearer(bearer_token)

    url = url("/v1/namespaces/#{seg(slug)}/members")
    Transport.request(:post, url, headers, body) |> interpret_response("add_member", headers)
  end

  @doc """
  Call `PATCH /v1/namespaces/{slug}/members/{target}`. Admin-only.
  """
  @spec update_member(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, Errors.t()}
  def update_member(slug, target_personal_slug, role, bearer_token) do
    body = Jason.encode!(%{role: role})

    headers = json_headers() ++ bearer(bearer_token)

    url = url("/v1/namespaces/#{seg(slug)}/members/#{seg(target_personal_slug)}")

    Transport.request(:patch, url, headers, body) |> interpret_response("update_member", headers)
  end

  @doc """
  Call `DELETE /v1/namespaces/{slug}/members/{target}`. Admin-only.

  Server atomically revokes the removed user's tokens for the namespace.
  """
  @spec remove_member(String.t(), String.t(), String.t()) :: :ok | {:error, Errors.t()}
  def remove_member(slug, target_personal_slug, bearer_token) do
    headers = bearer(bearer_token)

    url = url("/v1/namespaces/#{seg(slug)}/members/#{seg(target_personal_slug)}")

    case Transport.request(:delete, url, headers, nil) do
      {:ok, status, _h, _body} when status in 200..299 -> :ok
      {:ok, status, _h, body} -> {:error, refused(status, body, "remove_member", headers)}
      {:error, %Errors{} = err} -> {:error, err}
    end
  end

  @doc """
  Call `GET /v1/namespaces/{slug}/members`. Requires a valid bearer for the
  namespace (admin or member).
  """
  @spec list_members(String.t(), String.t()) :: {:ok, map()} | {:error, Errors.t()}
  def list_members(slug, bearer_token) do
    headers = bearer(bearer_token)
    url = url("/v1/namespaces/#{seg(slug)}/members")
    Transport.request(:get, url, headers, nil) |> interpret_response("list_members", headers)
  end

  # -- Entry status moderation (deprecate / yank) --

  @doc """
  Call `POST /v1/entries/{namespace}/{kind}/{name}/{version}/deprecate`.

  Marks an entry's version as deprecated. Pulls still succeed, and
  `entry.pull`'s answer warns of it with the reason, which is required.

  Auth: push token for `{namespace}` (the entry's owning namespace). Token
  namespace must match the URL's or server returns 403 NAMESPACE_MISMATCH.

  Errors: `:taken_down_locked` (409) when the entry is already taken down,
  `:not_found` (404) when the version doesn't exist, `:invalid_reason` (400).
  """
  @spec deprecate_entry(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t()
        ) ::
          {:ok, map()} | {:error, Errors.t()}
  def deprecate_entry(namespace, kind, name, version, reason, bearer_token) do
    transition_status(namespace, kind, name, version, "deprecate", reason, bearer_token)
  end

  @doc """
  Call `POST /v1/entries/{namespace}/{kind}/{name}/{version}/yank`.

  Marks an entry's version as yanked — stronger signal than deprecate.
  Yanked versions are excluded from search and non-pinned resolution; pinned
  pulls still succeed (reproducibility). Reason optional (empty string allowed).

  Auth: push token for `{namespace}`, the entry's owning namespace.
  """
  @spec yank_entry(String.t(), String.t(), String.t(), String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, Errors.t()}
  def yank_entry(namespace, kind, name, version, reason, bearer_token) do
    transition_status(namespace, kind, name, version, "yank", reason, bearer_token)
  end

  defp transition_status(namespace, kind, name, version, action, reason, bearer_token) do
    body = Jason.encode!(%{reason: reason})

    headers = json_headers() ++ bearer(bearer_token)

    url = url(entry_path(namespace, kind, name) <> "/#{seg(version)}/#{action}")

    Transport.request(:post, url, headers, body)
    |> interpret_response("#{action}_entry", headers)
  end

  # -- Abuse reports --

  @doc """
  Call `POST /v1/abuse-reports`. Auth: any valid push token (user must hold
  at least one — verified server-side). Body carries category + target +
  details, and `attestations_signed`, whether the person made the
  statement a copyright claim carries.

  At least one of `target_namespace` or `target_entry_id` must be set.
  """
  @spec create_abuse_report(
          String.t(),
          String.t() | nil,
          String.t() | nil,
          String.t(),
          boolean(),
          String.t()
        ) :: {:ok, map()} | {:error, Errors.t()}
  def create_abuse_report(
        category,
        target_namespace,
        target_entry_id,
        details,
        attestations_signed,
        bearer_token
      )
      when is_boolean(attestations_signed) do
    body =
      Jason.encode!(%{
        category: category,
        target_namespace: target_namespace,
        target_entry_id: target_entry_id,
        details: details,
        attestations_signed: attestations_signed
      })

    headers = json_headers() ++ bearer(bearer_token)

    url = url("/v1/abuse-reports")

    Transport.request(:post, url, headers, body)
    |> interpret_response("create_abuse_report", headers)
  end

  @doc """
  Call `GET /v1/abuse-reports/mine`. Auth: any valid push token. Returns
  the caller's own abuse reports (scoped server-side by the token's
  identity tuple), newest-first, paginated.

  Options:
    * `:limit` — page size, default 50, max 200.
    * `:offset` — starting row, default 0.
  """
  @spec list_my_reports(String.t(), keyword()) :: {:ok, map()} | {:error, Errors.t()}
  def list_my_reports(bearer_token, opts \\ []) do
    limit = Keyword.get(opts, :limit, 50)
    offset = Keyword.get(opts, :offset, 0)

    query =
      URI.encode_query(%{
        "limit" => Integer.to_string(limit),
        "offset" => Integer.to_string(offset)
      })

    headers = bearer(bearer_token)

    url = url("/v1/abuse-reports/mine?" <> query)
    Transport.request(:get, url, headers, "") |> interpret_response("list_my_reports", headers)
  end

  @doc """
  Call `GET /v1/legal/{name}`. Auth: optional (the endpoint sits inside
  the /v1/* router with optional auth). Returns the legal page as
  `{name, title, content_markdown}`. The cyfr client renders the
  markdown locally; cyfr.run hosts no /legal/* HTML pages under the
  closed-platform posture.
  """
  @spec get_legal_page(String.t()) :: {:ok, map()} | {:error, Errors.t()}
  def get_legal_page(name) when is_binary(name) do
    url = url("/v1/legal/" <> seg(name))
    Transport.request(:get, url, [], "") |> interpret_response("get_legal_page", [])
  end

  @doc """
  Call `GET /v1/legal/version`. Answers the registry's body: `policy_version`,
  the version of its terms in force; `updated_at`, when that version was
  published (RFC 3339, absent from a registry that does not say); and
  `policies`, each `{name, title, sha256}` of the current set.
  """
  @spec get_legal_version() :: {:ok, map()} | {:error, Errors.t()}
  def get_legal_version do
    url = url("/v1/legal/version")
    Transport.request(:get, url, [], "") |> interpret_response("get_legal_version", [])
  end

  # -- Transport --

  defp seg(value), do: Transport.path_segment(value)

  # The three shapes every endpoint builds. Spelled once so a new endpoint
  # cannot reach a different host, or send a bearer the log redaction does
  # not know about.
  defp url(path), do: api_base_url() <> path
  defp bearer(token), do: [{"authorization", "Bearer #{token}"}]
  defp json_headers, do: [{"content-type", "application/json"}]

  defp interpret_response({:ok, status, _h, body}, op, _headers) when status in 200..299 do
    parse_json_body(body, op)
  end

  defp interpret_response({:ok, status, _h, body}, op, headers) do
    {:error, refused(status, body, op, headers)}
  end

  defp interpret_response({:error, %Errors{} = err}, _op, _headers), do: {:error, err}

  # The registry's refusal, naming the key of the push token the request
  # carried (`headers`), which decides its advice
  # (`Compendium.OCI.Errors.actionable_hint/1`): a read carries none.
  defp refused(status, body, op, headers),
    do: %{
      Errors.from_api_response(status, body, op)
      | credential: Compendium.OCI.Auth.credential_key(headers)
    }

  defp parse_json_body("", _op), do: {:ok, %{}}

  defp parse_json_body(body, op) do
    case Jason.decode(body) do
      {:ok, value} -> {:ok, value}
      {:error, reason} -> {:error, Errors.parse_error(op, reason)}
    end
  end

  # Wraps calls to token-returning endpoints so we never log raw tokens.
  # Phoenix's :filter_parameters only covers inbound request params; outbound
  # response bodies are redacted here, by the same vocabulary.
  defp log_token_returning_result(op, {:ok, body}) do
    Logger.info(
      "[Compendium.Registry.Client] #{op} succeeded — body=#{inspect(Prima.Sanitizer.sanitize(body))}"
    )

    {:ok, body}
  end

  defp log_token_returning_result(op, {:error, err}) do
    Logger.warning("[Compendium.Registry.Client] #{op} failed — err=#{inspect(err)}")
    {:error, err}
  end

  # The REST API host (`Compendium.RegistryHost.canonical_rest_host/0`, the
  # one source Identity reads too), under the scheme its host takes.
  defp api_base_url,
    do: Compendium.RegistryHost.base_url(Compendium.RegistryHost.canonical_rest_host())

  defp build_search_query(params) do
    pairs =
      [
        {"q", params[:query]},
        {"kind", params[:kind]},
        {"category", params[:category]},
        {"license", params[:license]},
        {"limit", params[:limit]},
        {"offset", params[:offset]}
      ]
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)

    pairs =
      case params[:tags] do
        tags when is_list(tags) and tags != [] ->
          pairs ++ Enum.map(tags, fn tag -> {"tags", tag} end)

        _ ->
          pairs
      end

    if pairs == [] do
      ""
    else
      "?" <> URI.encode_query(pairs)
    end
  end

  defp build_discover_query(params) do
    pairs =
      [
        {"namespace", params[:namespace]},
        {"kind", params[:kind]},
        {"limit", params[:limit]}
      ]
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)

    if pairs == [] do
      ""
    else
      "?" <> URI.encode_query(pairs)
    end
  end

  # A cyfr.run entry as the atom-keyed row a tool result carries
  # (`PrismWeb.Ops`' contract): the fields named here, and nothing else of
  # the entry. The wire names the owning slug `namespace_slug`; the row
  # carries it under that name and as `publisher`, the name every local
  # row uses, so a merged listing reads one field for both.
  @entry_fields ~w(id name version kind namespace_slug description digest
                   size tags category license status status_reason)a

  @doc "The fields a registry's entry row may carry, `publisher` among them."
  @spec row_fields() :: [String.t()]
  def row_fields, do: Enum.map(@entry_fields, &Atom.to_string/1) ++ ["publisher"]

  # A `/v1/entries` answer: its entries, each an object, and its total.
  defp listing(body) do
    case Jason.decode(body) do
      {:ok, %{"entries" => entries, "total" => total} = answer}
      when is_list(entries) and is_integer(total) ->
        if Enum.all?(entries, &is_map/1),
          do: {:ok, Enum.map(entries, &entry_row/1), total},
          else: {:error, answer}

      {:ok, unexpected} ->
        {:error, unexpected}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A publisher's reason as every answer carries it: another party's words
  # (`Prima.Sanitizer.foreign/2`) on one line, no longer than the registry
  # takes one.
  @reason_max 256
  defp one_line_reason(%{"status_reason" => reason} = entry) when is_binary(reason) do
    line =
      reason
      |> Prima.Sanitizer.foreign()
      |> String.replace(~r/[\s\p{Cc}\p{Cf}\p{Zl}\p{Zp}]+/u, " ")
      |> String.trim()
      |> String.slice(0, @reason_max)

    %{entry | "status_reason" => line}
  end

  defp one_line_reason(entry), do: entry

  defp entry_row(entry) do
    entry = one_line_reason(entry)

    row =
      for field <- @entry_fields, Map.has_key?(entry, Atom.to_string(field)), into: %{} do
        {field, Map.fetch!(entry, Atom.to_string(field))}
      end

    case row do
      %{namespace_slug: slug} -> Map.put(row, :publisher, slug)
      row -> row
    end
  end
end
