# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.AccountPages do
  @moduledoc """
  What the account pages of this deployment's directory read in a request
  beyond what every version of them reads, as they say it themselves at
  `/account/reads.json`: `{"protocol": "cyfr-account-pages/v1", "confirm":
  [field, …]}`, the optional fields of a `confirm` request
  (`Prima.SignIn`) they take. A request carries such a field only to pages
  that read it, since a version of the pages that does not refuses a
  request with a field it does not know; so the account service and every
  CYFR are updated in either order, and a CYFR whose pages say nothing,
  answer late or answer what no version says sends what every version
  reads.

  The answer is kept for ten minutes per directory, a refusal as an answer
  that reads nothing, so a request waits on the directory at most once in
  that time, and then at most a second.
  """

  require Prima.TestSeam

  @path "/account/reads.json"
  @protocol "cyfr-account-pages/v1"
  @kept_ms 600_000
  @request_ms 1_000
  @response_bytes 4_096

  @doc "Whether this deployment's account pages read the optional `field` of a `confirm` request."
  @spec reads_confirm?(String.t()) :: boolean()
  def reads_confirm?(field) when is_binary(field), do: field in confirm_reads()

  defp confirm_reads do
    Prima.TestSeam.value(nil, fn -> Application.get_env(:sanctum, :account_pages_confirm) end)
    |> case do
      reads when is_list(reads) -> reads
      nil -> kept(origin())
    end
  end

  defp origin do
    {origin, _host} = Prima.Identity.Encoding.directory_origin(Sanctum.directory_url())
    origin
  end

  defp kept(origin) do
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get({__MODULE__, origin}, nil) do
      {reads, until} when until > now ->
        reads

      _stale ->
        reads = origin |> fetch() |> confirm_answer()
        :persistent_term.put({__MODULE__, origin}, {reads, now + @kept_ms})
        reads
    end
  end

  @doc """
  The `confirm` fields an answer of `/account/reads.json` names: its body,
  `{"protocol": "cyfr-account-pages/v1", "confirm": [field, …]}`, the
  fields each a lowercase name; none for any other answer.
  """
  @spec confirm_answer(term()) :: [String.t()]
  def confirm_answer({:ok, 200, _headers, body}) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"protocol" => @protocol, "confirm" => reads}} when is_list(reads) ->
        if Enum.all?(reads, &(is_binary(&1) and Regex.match?(~r/\A[a-z][a-z_]{0,31}\z/, &1))),
          do: reads,
          else: []

      _other ->
        []
    end
  end

  def confirm_answer(_answer), do: []

  defp fetch(origin) do
    task =
      Task.Supervisor.async_nolink(Sanctum.TaskSupervisor, fn ->
        try do
          Sanctum.Egress.pinned_request(
            :get,
            origin <> @path,
            [{"accept", "application/json"}, {"user-agent", "CYFR/" <> Prima.Version.current()}],
            nil,
            private_policy: :operator,
            receive_timeout: @request_ms,
            max_response_bytes: @response_bytes
          )
        rescue
          exception -> {:error, {:raised, exception.__struct__}}
        end
      end)

    case Task.yield(task, @request_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, answer} -> answer
      _late -> {:error, :timeout}
    end
  end
end
