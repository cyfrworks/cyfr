# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.Web.TinctureController do
  @moduledoc """
  Tincture HTTP serving, Emissary's adapter for tinctures' served files.

  A tincture version's files are served only under an asset credential in
  their path (`Prima.TinctureUrl`), which `Sanctum.TinctureAuth` mints for
  a person and verifies on every request. A credential that names a
  shared thread serves that thread's page from the thread's copy, while
  its person holds a seat there and its digest is the page's
  (`shared_page/3`); a failed seat or digest answers the structured 404
  `not_found`, never `not_member`'s 403. No other credential opens a
  tincture's files: the credential names the person, the version and its
  window, so the path is the whole of the authority a frame carries. A
  tincture opens for a person signed in to this CYFR; its `/t/` address
  serves nothing.

  GET  /_s/:credential/:publisher/:name/:version/*file — a tincture version's files

  The bytes and their headers are `Emissary.Web.TinctureAssets`'. A
  tincture's data — its invocations, actions and streams — is
  `Emissary.Web.TinctureDataController`'s.
  """

  use Emissary.Web, :controller

  alias Emissary.Web.TinctureAssets

  # -------------------------------------------------------------------
  # A tincture version's files, under an asset credential
  # -------------------------------------------------------------------

  # The credential is verified on every request, against the rows it
  # names as they are now: a retired source, a person or athanor that
  # changed standing, or a window that ended refuses the next fetch. The
  # version is read in the credential's athanor and served only when its
  # release digest (`Compendium.ReleaseDigest`: its bytes bound to its
  # manifest) is the one the credential names; the bytes are read through the
  # context the credential narrows, and cached for no longer than it has
  # left.
  def served(conn, %{"path" => segments}) do
    with {:ok, %{credential: credential, path: [publisher, name, version | file]}}
         when file != [] <-
           Prima.TinctureUrl.parse_asset_path([Prima.TinctureUrl.asset_prefix() | segments]),
         client_ip = Sanctum.ClientIp.resolve(conn),
         entry = Sanctum.ClientIp.ingress(conn),
         instance = CyfrWeb.Ingress.instance!(conn),
         {:ok, authority} <-
           Sanctum.TinctureAuth.verify_asset_credential(instance, credential,
             client_ip: client_ip,
             entry: entry
           ),
         {:ok, ctx, tincture} <-
           served_version(instance, authority, [publisher, name, version], client_ip, entry) do
      TinctureAssets.serve(conn, ctx, tincture, file,
        cache: {:private, authority.remaining_s},
        base: Prima.TinctureUrl.asset_path(credential, [publisher, name, version]) <> "/"
      )
    else
      {:error, reason}
      when reason in [:invalid_credential, :expired_credential] ->
        CyfrWeb.ApiError.send(conn, 401, reason, nil)

      {:error, reason} when reason in [:not_member, :not_standing, :ip_not_allowed] ->
        CyfrWeb.ApiError.send(conn, 403, reason, nil)

      {:error, :unavailable} ->
        unavailable(conn)

      # A remote person whose identity could not be confirmed fresh: their
      # files wait with their session, retryable, and are not gone.
      {:error, :identity_stale} ->
        conn
        |> put_resp_header("retry-after", "5")
        |> CyfrWeb.ApiError.send(503, :identity_stale, nil)

      _not_found ->
        CyfrWeb.ApiError.send(conn, 404, :not_found, nil)
    end
  end

  # The version the path names: a shared thread's page from the thread's
  # copy (`shared_page/3`), any other from the credential's athanor.
  defp served_version(instance, %{thread: thread} = authority, reference, _client_ip, _entry)
       when is_binary(thread) do
    shared_page(instance, authority, reference)
  end

  defp served_version(instance, authority, [publisher, name, version], client_ip, entry) do
    ctx = asset_context(instance, authority, client_ip, entry)

    with {:ok, tincture} <- version(ctx, publisher, name, version, authority.version_digest),
         do: {:ok, ctx, tincture}
  end

  @doc """
  The page of the shared thread an asset credential names, for every
  route that serves under one: served only while the credential's person
  holds a seat in the thread now and the credential's digest is the
  thread's page now, and only for the version `reference` names
  (`[publisher, name, version]`, nil for the page's own), read from the
  thread's copy (`Sanctum.SharedThreads.page/3`), whatever the person
  installed. Answers the context the copy is read under, the copy's
  segments and its manifest. A seat or a digest that fails is
  `:not_found`, as no thread is, so neither says which check failed; a
  store that could not say is `:unavailable`.

  The copy lies in the server's global storage, which the system actor
  alone opens, so it is read under the server's own context
  (`Sanctum.Context.internal/1`), at the segments the thread's row names
  and nothing else of the path.
  """
  @spec shared_page(Prima.Instance.t(), map(), [String.t()] | nil) ::
          {:ok, Sanctum.Context.t(), %{segments: [String.t()], manifest: map()}}
          | {:error, :not_found | :unavailable}
  def shared_page(
        %Prima.Instance{} = instance,
        %{user_id: user_id, thread: thread} = authority,
        wanted
      )
      when is_binary(thread) do
    digest = authority.version_digest

    case Sanctum.SharedThreads.page(instance, user_id, thread) do
      {:ok, %{version_digest: ^digest, reference: reference} = page} ->
        if is_nil(wanted) or wanted == [reference.publisher, reference.name, reference.version],
          do:
            {:ok, Sanctum.Context.internal(instance),
             %{segments: page.segments, manifest: page.manifest, reference: reference}},
          else: {:error, :not_found}

      {:error, {:unavailable, _}} ->
        {:error, :unavailable}

      _not_seated_or_another_page ->
        {:error, :not_found}
    end
  end

  @doc """
  What an asset credential opens, as a context, for every route that
  serves under one (a tincture's files here, a canvas's page in
  `Emissary.Web.CanvasController`): reads in the person's athanor of the
  CYFR the route admitted and the credential was verified in, bound to
  the credential's source and deadline, at the entry the request came in
  by. It is not an authenticated
  caller — only `Sanctum.Caller.establish/3` builds one — and carries no
  permission: it names whose rows and bytes are read, and nothing runs
  under it.
  """
  @spec asset_context(Prima.Instance.t(), map(), String.t() | nil, Sanctum.entry() | nil) ::
          Sanctum.Context.t()
  def asset_context(%Prima.Instance{} = instance, authority, client_ip, entry) do
    Sanctum.Context.build(
      instance: instance,
      user_id: authority.user_id,
      athanor_id: authority.athanor_id,
      scope: :athanor,
      authenticated: false,
      credential_binding: authority.credential_binding,
      credential_deadline: authority.expires_at,
      client_ip: client_ip,
      entry: entry
    )
  end

  # The version the path names, in the credential's athanor, when its
  # release digest is the credential's; any other version, absent or not, is not
  # found.
  defp version(ctx, publisher, name, version, digest) do
    with :ok <- Prima.EntryRef.validate_ref_parts(publisher, name),
         :ok <- Prima.EntryRef.validate_version(version) do
      reference = Prima.EntryRef.build("t", publisher, name, version)

      case Compendium.inspect_entry(ctx, reference) do
        {:ok, %{"release_digest" => ^digest} = row} ->
          with {:ok, manifest} <- decode_manifest(row["manifest"]) do
            {:ok,
             %{
               segments: Prima.EntryPath.version_dir("t", publisher, name, version),
               manifest: manifest
             }}
          end

        {:ok, _another_version} ->
          {:error, :not_found}

        {:error, {:not_found, _reference}} ->
          {:error, :not_found}

        # A stored manifest that does not decode declares no pages.
        {:error, {:corrupt, {:manifest, _reference}}} ->
          {:error, :not_found}

        # The reference was held to its grammar above, so any other refusal
        # is the store's: it could not say, and nothing is served.
        {:error, _unanswered} ->
          {:error, :unavailable}
      end
    else
      _malformed -> {:error, :not_found}
    end
  end

  # A version with no manifest declares no pages and is not found.
  defp decode_manifest(manifest) when is_map(manifest), do: {:ok, manifest}

  defp decode_manifest(_manifest), do: {:error, :not_found}

  # A store that could not say whether the credential stands: retryable,
  # and nothing is served — never read as "not found" or as allowed.
  defp unavailable(conn) do
    conn
    |> put_resp_header("retry-after", "5")
    |> CyfrWeb.ApiError.send(503, :unavailable, nil)
  end
end
