# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Providers.SharedRefusalTest do
  @moduledoc """
  A registry's own error becomes the gate's refusal at the provider's
  edge: classed by the registry's HTTP answer, reason `{:registry, _}`,
  never the Compendium struct.
  """

  use ExUnit.Case, async: true

  alias Compendium.OCI.Errors
  alias Compendium.Providers.Shared

  defp error(status, reason) do
    %Errors{reason: reason, message: "Upstream said no", registry: "cyfr.run", status: status}
  end

  test "each registry answer maps to its class" do
    for {status, reason, class} <- [
          {401, :unauthorized, :unauthenticated},
          {403, :unauthorized, :forbidden},
          {404, :not_found, :not_found},
          {429, :rate_limited, :rate_limited},
          {409, :conflict, :unavailable},
          {503, :registry_unavailable, :unavailable},
          {nil, :registry_unavailable, :unavailable}
        ] do
      assert %Prima.Refusal{class: ^class, reason: {:registry, ^reason}, message: message} =
               Shared.refusal(error(status, reason))

      assert message =~ "Upstream said no"
    end
  end

  # The sync mends a token the refused request carried; a read carries none.
  test "the sentence carries the actionable hint where it can help" do
    carried = %{error(401, :unauthorized) | credential: Compendium.OCI.Auth.push_token_key("t")}
    assert Shared.refusal(carried).message =~ "Get a push token on the Registry page."

    for credential <- [Compendium.OCI.Auth.credential_key([]), nil] do
      assert Shared.refusal(%{error(401, :unauthorized) | credential: credential}).message ==
               "Upstream said no (HTTP 401, unauthorized)"
    end
  end

  test "anything else, a signed request's refusal among them, is left to the gate" do
    assert Shared.refusal(:handle_taken) == :handle_taken
    assert Shared.refusal({:policy_required, "v3"}) == {:policy_required, "v3"}
    assert Shared.refusal({:invalid_argument, "x"}) == {:invalid_argument, "x"}
    assert Shared.refusal("a sentence") == "a sentence"
  end
end
