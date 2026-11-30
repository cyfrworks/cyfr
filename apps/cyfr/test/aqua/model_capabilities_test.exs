# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.ModelCapabilitiesTest do
  @moduledoc """
  A model's capabilities are its brain's `describe` of that model, called
  as `model:chat/chat@1.0.0#describe`: the window, the output ceiling and
  the input ceiling come from the answer, a malformed ceiling reads as
  absent, a model the brain declines as unknown, any other `declined` and
  a describe whose run broke are errors, an answer with no window is an
  error whatever else it carries, the options it declares are the
  model's (none when it declares none, an error when they break the
  grammar), a describe that outruns its deadline is
  stopped, and only a reading that succeeded is cached, under the key it
  ran with.
  """

  use ExUnit.Case, async: false

  alias Aqua.Models

  @ref "r:local.openai:2.0.0"
  @describe Aqua.ModelChat.functions().describe

  setup do
    Arca.Cache.init()
    {:ok, ctx: Sanctum.TestContext.local()}
  end

  # `describe`'s result in the interface's JSON form: the brain's members
  # over plain ones, and the model asked about's `limits` (nil for none).
  defp described(brain \\ %{}, limits) do
    model =
      limits &&
        Map.merge(%{"id" => "m", "max-output-tokens" => nil, "max-input-tokens" => nil}, limits)

    %{
      "ok" =>
        Map.merge(
          %{
            "provider" => "p",
            "tools" => true,
            "provider-tools" => [],
            "media-types" => [],
            "streaming" => true,
            "default-max-tokens" => nil,
            "options" => nil,
            "model" => model
          },
          brain
        )
    }
  end

  defp declined(kind, message),
    do: %{"err" => %{"kind" => kind, "message" => message, "provider" => nil}}

  defp counted(answer) do
    counter = :counters.new(1, [])

    run = fn %{"function" => @describe, "args" => args} ->
      :counters.add(counter, 1, 1)
      answer.(args)
    end

    {run, fn -> :counters.get(counter, 1) end}
  end

  test "the described model's window and ceiling are its capabilities, cached under the key",
       %{ctx: ctx} do
    {run, runs} =
      counted(fn %{"model" => "claude-x"} ->
        {:ok,
         described(
           %{
             "provider-tools" => ["web_search"],
             "media-types" => ["image/png"],
             "default-max-tokens" => 8192
           },
           %{
             "id" => "claude-x",
             "context-window" => 500_000,
             "max-output-tokens" => 32_000,
             "max-input-tokens" => 400_000
           }
         )}
      end)

    assert {:ok,
            %{
              context_window: 500_000,
              max_output_tokens: 32_000,
              max_input_tokens: 400_000,
              provider_tools: ["web_search"],
              media_types: ["image/png"],
              streaming: true,
              default_max_tokens: 8192,
              options: []
            }} = Models.capabilities(ctx, @ref, "claude-x", "sha256:a", run: run)

    assert {:ok, %{context_window: 500_000}} =
             Models.capabilities(ctx, @ref, "claude-x", "sha256:a", run: run)

    assert runs.() == 1

    assert {:ok, %{context_window: 500_000}} =
             Models.capabilities(ctx, @ref, "claude-x", "sha256:other", run: run)

    assert runs.() == 2
  end

  test "an unknown model, a decline, a missing window, a misfit and a broken run are errors, never cached",
       %{ctx: ctx} do
    unknown = fn _ -> {:ok, declined("unknown-model", "not a model")} end

    assert {:error, {:unknown_model, "gpt-x"}} =
             Models.capabilities(ctx, @ref, "gpt-x", "sha256:u", run: unknown)

    # What the brain declines when CYFR refused its request for no bound key.
    unbound = Prima.Refusal.message(:connection_not_granted)

    {denied, runs} = counted(fn _ -> {:ok, declined("secret-denied", unbound)} end)

    assert {:error, {:model_refused, %{"kind" => "secret-denied", "message" => ^unbound}}} =
             Models.capabilities(ctx, @ref, "m", "sha256:d", run: denied)

    assert {:error, {:model_refused, _}} =
             Models.capabilities(ctx, @ref, "m", "sha256:d", run: denied)

    assert runs.() == 2

    windowless = fn _ -> {:ok, described(nil)} end

    assert {:error, {:no_context_window, "m"}} =
             Models.capabilities(ctx, @ref, "m", "sha256:w", run: windowless)

    # An answer that is no case of describe's result, as an old envelope.
    misfit = fn _ -> {:ok, %{"status" => 200, "data" => %{"context_window" => 8_000}}} end

    assert {:error, {:describe_failed, :misfit}} =
             Models.capabilities(ctx, @ref, "m", "sha256:x", run: misfit)

    # A call the brain's function does not fit is refused at its boundary
    # with the fault's path: the run broke, CYFR's error.
    misfit_call = "the call does not fit model:chat/chat@1.0.0#describe at args.model"

    assert {:error, {:describe_failed, ^misfit_call}} =
             Models.capabilities(ctx, @ref, "m", "sha256:p",
               run: fn _ -> {:error, misfit_call} end
             )
  end

  test "an input ceiling is read only as a positive integer; anything else is absent, not zero",
       %{ctx: ctx} do
    # Each reading runs under its own key so no case reads another's cache.
    for {reported, expected, digest} <- [
          {:absent, nil, "sha256:absent"},
          {400_000, 400_000, "sha256:present"},
          {0, nil, "sha256:zero"},
          {-1, nil, "sha256:negative"},
          {"400000", nil, "sha256:string"},
          {400_000.0, nil, "sha256:float"},
          {nil, nil, "sha256:null"}
        ] do
      limits = %{"context-window" => 500_000}

      limits =
        if reported == :absent, do: limits, else: Map.put(limits, "max-input-tokens", reported)

      run = fn _ -> {:ok, described(limits)} end

      assert {:ok, %{context_window: 500_000, max_input_tokens: ^expected}} =
               Models.capabilities(ctx, @ref, "m", digest, run: run)
    end
  end

  test "the options describe declares are the model's; none declared is none; broken ones refuse",
       %{ctx: ctx} do
    # As the interface declares them, and as the grammar reads them.
    declarations = [
      %{
        "name" => "effort",
        "kind" => %{"enum" => ["low", "high"]},
        "default" => %{"string" => "low"}
      },
      %{"name" => "verbose", "kind" => "boolean", "default" => nil}
    ]

    declared = [
      %{"name" => "effort", "kind" => "enum", "values" => ["low", "high"], "default" => "low"},
      %{"name" => "verbose", "kind" => "boolean"}
    ]

    with_options = fn _ ->
      {:ok, described(%{"options" => declarations}, %{"context-window" => 8_000})}
    end

    assert {:ok, %{options: ^declared}} =
             Models.capabilities(ctx, @ref, "m", "sha256:opts", run: with_options)

    without = fn _ -> {:ok, described(%{"context-window" => 8_000})} end

    assert {:ok, %{options: []}} =
             Models.capabilities(ctx, @ref, "m", "sha256:no-opts", run: without)

    {broken, runs} =
      counted(fn _ ->
        {:ok,
         described(
           %{"options" => [%{"name" => "effort", "kind" => %{"enum" => []}, "default" => nil}]},
           %{"context-window" => 8_000}
         )}
      end)

    assert {:error, {:invalid_options, "m", "options[0].values"}} =
             Models.capabilities(ctx, @ref, "m", "sha256:bad-opts", run: broken)

    # The refusal is not cached: the next reading runs the brain again.
    assert {:error, {:invalid_options, "m", _}} =
             Models.capabilities(ctx, @ref, "m", "sha256:bad-opts", run: broken)

    assert runs.() == 2
  end

  test "an input ceiling never stands in for the window: a model with one and no window refuses",
       %{ctx: ctx} do
    {ceiling_only, runs} =
      counted(fn _ ->
        {:ok, described(%{"context-window" => nil, "max-input-tokens" => 400_000})}
      end)

    assert {:error, {:no_context_window, "m"}} =
             Models.capabilities(ctx, @ref, "m", "sha256:c", run: ceiling_only)

    # The refusal is not cached: the next reading runs the brain again.
    assert {:error, {:no_context_window, "m"}} =
             Models.capabilities(ctx, @ref, "m", "sha256:c", run: ceiling_only)

    assert runs.() == 2
  end

  test "a changed binding digest misses the cache; the same key hits it", %{ctx: ctx} do
    {run, runs} =
      counted(fn _ -> {:ok, described(%{"context-window" => 100_000})} end)

    assert {:ok, %{context_window: 100_000}} =
             Models.capabilities(ctx, @ref, "m", "sha256:bound", run: run)

    assert {:ok, _} = Models.capabilities(ctx, @ref, "m", "sha256:bound", run: run)
    assert runs.() == 1

    # A key bound or rebound since is another binding: the reading it ran
    # with says nothing about the new one, so the brain is asked again.
    assert {:ok, _} = Models.capabilities(ctx, @ref, "m", "sha256:rebound", run: run)
    assert runs.() == 2

    # So is no binding at all, and another release of the brain.
    assert {:ok, _} = Models.capabilities(ctx, @ref, "m", nil, run: run)
    # openai 2.0.1 is deliberately unshipped: only its cache key is read.
    assert {:ok, _} = Models.capabilities(ctx, "r:local.openai:2.0.1", "m", nil, run: run)
    assert runs.() == 4

    # And another athanor never reads this one's entry.
    other = %{ctx | athanor_id: "ath_other_#{System.unique_integer([:positive])}"}
    assert {:ok, _} = Models.capabilities(other, @ref, "m", "sha256:bound", run: run)
    assert runs.() == 5
  end

  test "a describe that outruns its deadline is stopped, refused and not cached", %{ctx: ctx} do
    test = self()

    {slow, runs} =
      counted(fn _ ->
        send(test, {:describing, self()})
        Process.sleep(:infinity)
      end)

    assert {:error, {:describe_failed, :timeout}} =
             Models.capabilities(ctx, @ref, "m", "sha256:slow", run: slow, timeout: 50)

    # The run was stopped, not left behind.
    assert_received {:describing, pid}
    refute Process.alive?(pid)

    assert {:error, {:describe_failed, :timeout}} =
             Models.capabilities(ctx, @ref, "m", "sha256:slow", run: slow, timeout: 50)

    assert runs.() == 2

    # Within the deadline the answer is the brain's, and it is kept.
    fast = fn _ -> {:ok, described(%{"context-window" => 8_000})} end

    assert {:ok, %{context_window: 8_000}} =
             Models.capabilities(ctx, @ref, "m", "sha256:fast", run: fast, timeout: 5_000)

    assert {:ok, %{context_window: 8_000}} =
             Models.capabilities(ctx, @ref, "m", "sha256:fast", run: slow, timeout: 50)
  end
end
