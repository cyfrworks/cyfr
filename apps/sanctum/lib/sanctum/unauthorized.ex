# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Unauthorized do
  @moduledoc """
  The authorization-refusal vocabulary: each reason's refusal class and
  its public sentence.

  Authorization gates return typed `{:error, reason}` values. `class/1`
  places each reason in `Prima.Refusal`'s classes, which decide status and
  code at every surface; `message/2` is the sentence a person reads. This
  vocabulary classifies its own reasons — `Sanctum.Refusals.classify/1`
  tries it before `Prima.Refusal`'s table, which does not know it.

  It also carries the consent loader's refusals that reach a surface
  (`Sanctum.Consent.Loader`): a source's own head, or a profile it borrows
  a key from, that the store could not answer (class `unavailable`) or
  that is stored outside the closed vocabulary (class `corrupt`).
  """

  @type reason ::
          :unauthenticated
          | :missing_tenant
          | :tenant_mismatch
          | :malformed_record
          | :untagged_tenant_resource
          | :platform_admin_required
          | {:missing_tenant, :no_athanor}
          | {:missing_permission, atom()}
          | {:guest_plane, atom()}
          | {:guest_plane_call, String.t()}
          | {:tool_auth_required, String.t()}
          | {:malformed_resource, :execution | :tenant}
          | {:consent_class_required, term()}
          | {:authorization_required, String.t()}
          | {:head_unavailable, String.t()}
          | {:head_corrupt, String.t()}
          | {:lender_unavailable, String.t()}
          | {:lender_corrupt, String.t(), String.t()}

  @doc """
  Whether a term is a refusal from this vocabulary. Dispatchers use it to
  tell an authorization refusal apart from a tool's own error value.
  """
  @spec reason?(term()) :: boolean()
  def reason?(reason)

  def reason?(atom)
      when atom in [
             :unauthenticated,
             :missing_tenant,
             :tenant_mismatch,
             :malformed_record,
             :untagged_tenant_resource,
             :platform_admin_required
           ],
      do: true

  def reason?({:missing_tenant, :no_athanor}), do: true
  def reason?({:missing_permission, p}) when is_atom(p), do: true
  def reason?({:guest_plane, p}) when is_atom(p), do: true
  def reason?({:guest_plane_call, n}) when is_binary(n), do: true
  def reason?({:tool_auth_required, n}) when is_binary(n), do: true
  def reason?({:malformed_resource, tag}) when tag in [:execution, :tenant], do: true
  def reason?({:consent_class_required, _refusal}), do: true
  def reason?({:authorization_required, detail}) when is_binary(detail), do: true
  def reason?({:head_unavailable, profile_id}) when is_binary(profile_id), do: true
  def reason?({:head_corrupt, profile_id}) when is_binary(profile_id), do: true
  def reason?({:lender_unavailable, target}) when is_binary(target), do: true

  def reason?({:lender_corrupt, target, profile_id})
      when is_binary(target) and is_binary(profile_id),
      do: true

  def reason?(_), do: false

  @doc "The refusal class a reason belongs to (`Prima.Refusal.classes/0`)."
  @spec class(reason()) :: Prima.Refusal.class()
  def class(:unauthenticated), do: :unauthenticated
  def class({:tool_auth_required, _name}), do: :unauthenticated
  def class({:consent_class_required, :not_authenticated}), do: :unauthenticated

  # A standing lookup that could not reach the store is no verdict on the
  # caller: retryable, never a denial.
  def class({:consent_class_required, :unavailable}), do: :unavailable
  def class({:authorization_required, _detail}), do: :setup_required

  # A consent the store could not answer is retryable; one stored outside
  # the closed vocabulary is damage, never "not granted".
  def class({:head_unavailable, _profile_id}), do: :unavailable
  def class({:lender_unavailable, _target}), do: :unavailable
  def class({:head_corrupt, _profile_id}), do: :corrupt
  def class({:lender_corrupt, _target, _profile_id}), do: :corrupt

  # A record or resource that cannot be attributed is a fault of the
  # caller's code, not something the person can change.
  def class(reason)
      when reason in [:malformed_record, :untagged_tenant_resource],
      do: :internal

  def class({:malformed_resource, _tag}), do: :internal

  def class(reason)
      when reason in [:missing_tenant, :tenant_mismatch, :platform_admin_required],
      do: :forbidden

  def class({:missing_tenant, :no_athanor}), do: :forbidden
  def class({:missing_permission, _permission}), do: :forbidden
  def class({:guest_plane, _permission}), do: :forbidden
  def class({:guest_plane_call, _name}), do: :forbidden
  def class({:consent_class_required, _refusal}), do: :forbidden

  @doc """
  The JSON-RPC code name a reason answers with in place of its class's
  code, or `nil`: a connection to re-authorize is an identity answer
  and carries `auth_required`; every other reason answers with its
  class's code.
  """
  @spec code_override(reason()) :: atom() | nil
  def code_override({:authorization_required, _detail}), do: :auth_required
  def code_override(_reason), do: nil

  @doc """
  Render a refusal as the sentence a person reads. No internal field
  name, no term syntax.

  `auth_method` is the caller's — an API key's missing permission carries
  the recreate-with-scope hint, since the key's scopes are the one thing
  its holder can change.
  """
  @spec message(reason(), atom() | nil) :: String.t()
  def message(reason, auth_method \\ nil)

  def message(:unauthenticated, _), do: "Unauthorized: authentication required"

  def message(:missing_tenant, _),
    do: "Unauthorized: this request needs an athanor, and none is resolved"

  # An authenticated person with no athanor of their own needs operator assistance.
  def message({:missing_tenant, :no_athanor}, _),
    do: "Unauthorized: your account has no athanor — contact your administrator"

  def message(:tenant_mismatch, _), do: "Unauthorized: this belongs to another athanor"

  def message(:malformed_record, _),
    do: "Unauthorized: the record could not be attributed to an athanor"

  def message(:untagged_tenant_resource, _),
    do: "Unauthorized: the resource could not be attributed to an athanor"

  def message(:platform_admin_required, _), do: "Unauthorized: platform admin required"

  def message({:missing_permission, permission}, :api_key) do
    "Unauthorized: missing required permission '#{permission}' " <>
      "(#{form_label(permission)}API key does not include this scope — " <>
      "recreate with --scope #{permission})"
  end

  def message({:missing_permission, permission}, _) do
    "Unauthorized: missing required permission '#{permission}'"
  end

  def message({:guest_plane, permission}, _) do
    "Unauthorized: a call from inside a running reagent cannot use '#{permission}'"
  end

  def message({:guest_plane_call, name}, _) do
    "Unauthorized: a call from inside a running reagent cannot call '#{name}'"
  end

  def message({:tool_auth_required, name}, _) do
    "Unauthorized: tool '#{name}' requires authentication"
  end

  def message({:malformed_resource, _tag}, _),
    do: "Unauthorized: the resource could not be attributed to its owner"

  # The consent-class refusal renders through the vocabulary's owner —
  # one spelling whichever layer refused (the dispatch gate here, the
  # profile tool's domain arms there).
  def message({:consent_class_required, refusal}, _) do
    Sanctum.Consent.Authz.message(refusal)
  end

  # A stored OAuth credential that requires reauthorization, with the
  # producer's own description of why.
  def message({:authorization_required, detail}, _) do
    "Unauthorized: this connection must be re-authorized (#{detail})"
  end

  # A damaged consent is not repaired by approving it again: the walk
  # refuses the head it cannot decode and never sees a profile row it
  # cannot decode. Revoking the profile by its id takes it off the active
  # profiles, so a new grant takes its place.
  def message({:head_unavailable, _profile_id}, _),
    do: "This consent cannot be read right now — try again."

  def message({:head_corrupt, profile_id}, _),
    do:
      "This consent is damaged and cannot be used — " <>
        "revoke profile #{profile_id} and grant it again."

  def message({:lender_unavailable, _target}, _),
    do: "A profile that lends a key here cannot be read right now — try again."

  def message({:lender_corrupt, _target, profile_id}, _),
    do:
      "A profile that lends a key here is damaged and cannot lend its key — " <>
        "revoke profile #{profile_id} and grant it again."

  # The name the API Keys form gives a key's permission
  # (`Sanctum.ApiKey.permissions/0`), beside the scope word the command
  # line takes; a permission no key may hold has none.
  defp form_label(permission) do
    case List.keyfind(Sanctum.ApiKey.permissions(), to_string(permission), 0) do
      {_name, label} -> "\"#{label}\" on the API Keys form; "
      nil -> ""
    end
  end
end
