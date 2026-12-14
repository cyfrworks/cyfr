# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Builds.Provider do
  @moduledoc """
  The `build` tool (`Prima.Provider`), under the `compendium` service label:

  - `compile` — build an entry by reference on the builds service,
    publish its output and register it (`Compendium.Builds.compile/3`);
    with `async`, answer a build id at once and carry the outcome on the
    build's row (`Compendium.Builds.start/3`)
  - `validate` — validate WASM bytes the caller supplies
  - `toolchains` — the toolchains the builds service reports
  - `status` — a started build's row

  A build's progress leaves from here: each step is a `Cyfr.Bus.Progress`
  on the build's topic and, when the build runs for an MCP request, on that
  request's (`Cyfr.Bus.broadcast_progress/2`), where the transport streams
  it to the caller.
  """

  @behaviour Prima.Provider

  alias Compendium.Builds
  alias Sanctum.Context

  @impl true
  def service, do: "compendium"

  @impl true
  def tools do
    alias Prima.{Arg, Operation}

    [
      Operation.tool(
        [
          Operation.new(
            "build",
            "compile",
            "Compile build",
            [
              Arg.new("reference", :string,
                required: true,
                description:
                  "The reference of the entry to build, a reagent or a built tincture, e.g. 'r:local.my-api:0.1.0'"
              ),
              Arg.new("async", :boolean,
                description:
                  "Answer a build_id at once and run the build in the background: its row then carries the outcome, and the build:<id> topic its progress"
              ),
              Arg.new("build_id", :string, description: "Build identifier, minted when absent"),
              Arg.new("resolve", :boolean,
                description:
                  "For a reagent: resolve the crates afresh and keep the new Cargo.lock — needed after a dependency changes; otherwise a reagent with a Cargo.lock builds locked to it"
              )
            ],
            kind: :execute,
            planes: [:external, :in_chain],
            permission: :execute,
            answers: [compiled_answer(), started_answer()]
          ),
          Operation.new(
            "build",
            "validate",
            "Validate build",
            [
              Arg.new("wasm_base64", :string,
                required: true,
                bulk: true,
                description: "Base64-encoded WASM binary"
              )
            ],
            kind: :read,
            planes: [:external, :in_chain],
            answers: [valid_answer(), invalid_answer()]
          ),
          Operation.new("build", "toolchains", "Toolchains build", [],
            kind: :read,
            planes: [:external, :in_chain],
            answers: [toolchains_answer()]
          ),
          Operation.new(
            "build",
            "status",
            "Status build",
            [
              Arg.new("build_id", :string, required: true, description: "Build identifier")
            ],
            kind: :read,
            planes: [:external, :in_chain],
            permission: :execute,
            answers: [row_answer()]
          )
        ],
        description: "Compile entries by reference and manage build toolchains",
        title: "Build"
      )
    ]
  end

  # What build's actions answer: a build's result as `Compendium.Builds`
  # builds it, a started build's id, a validation either way, the
  # toolchains and a build's row (`Arca.BuildRecords`). No word of an
  # entry names an action: a view of the tool shows these to a caller
  # shown only some of its actions.

  # One top-level field keeps one declaration across an action's entries,
  # so a result's status and a started build's list both values.
  @build_statuses ["compiled", "started"]

  defp compiled_answer do
    text = fn name, opts -> Prima.Arg.new(name, :string, [required: true] ++ opts) end
    names = fn name, opts -> Prima.Arg.new(name, {:array, Prima.Arg.new(nil, :string)}, opts) end

    Prima.Arg.new(
      "compiled",
      {:record,
       [
         text.("status", enum: @build_statuses, description: "compiled"),
         text.("reference", []),
         text.("digest", []),
         Prima.Arg.new("size", :integer, required: true, description: "In bytes"),
         names.("files",
           required: true,
           description: "A tincture's built files below its dist/; none for a reagent"
         ),
         names.("exports",
           required: true,
           description: "A reagent's exports; none for a tincture"
         ),
         text.("language",
           enum: Enum.map(Prima.BuilderProtocol.languages(), &Atom.to_string/1)
         ),
         text.("target_type", description: "The entry's kind: reagent or tincture"),
         text.("registration",
           enum: ["registered", "unchanged"],
           description: "How the entry's registration stood after the build"
         )
       ]},
      description: "Without async: the build's verified result, published and registered"
    )
  end

  defp started_answer do
    Prima.Arg.new(
      "started",
      {:record,
       [
         Prima.Arg.new("status", :string,
           required: true,
           enum: @build_statuses,
           description: "started"
         ),
         Prima.Arg.new("build_id", :string, required: true),
         Prima.Arg.new("reference", :string, required: true)
       ]},
      description: "A build begun in the background, with async: its row carries the outcome"
    )
  end

  defp valid_answer do
    Prima.Arg.new(
      "valid",
      {:record,
       [
         Prima.Arg.new("valid", :boolean, required: true, description: "true"),
         Prima.Arg.new("digest", :string, required: true),
         Prima.Arg.new("size", :integer, required: true, description: "In bytes"),
         Prima.Arg.new("exports", {:array, Prima.Arg.new(nil, :string)}, required: true)
       ]},
      description: "The bytes are a component a reagent may be"
    )
  end

  defp invalid_answer do
    Prima.Arg.new(
      "invalid",
      {:record,
       [
         Prima.Arg.new("valid", :boolean, required: true, description: "false"),
         Prima.Arg.new("reason", :string, required: true, description: "The refusal's tag"),
         Prima.Arg.new("message", :string,
           description: "The refusal's sentence, as registration refuses the same bytes"
         )
       ]},
      description: "The bytes are no component a reagent may be, and why"
    )
  end

  defp toolchains_answer do
    toolchain =
      {:record,
       [
         Prima.Arg.new("available", :boolean, required: true),
         Prima.Arg.new("command", :string, required: true, nullable: true),
         Prima.Arg.new("description", :string, required: true, nullable: true)
       ]}

    by_language =
      for language <- Prima.BuilderProtocol.languages(),
          do: Prima.Arg.new(Atom.to_string(language), toolchain, required: true)

    Prima.Arg.new(
      "toolchains",
      {:record, [Prima.Arg.new("toolchains", {:record, by_language}, required: true)]},
      description:
        "The toolchains builds run with, by language; each unavailable on a server with no " <>
          "builds service"
    )
  end

  defp row_answer do
    Prima.Arg.new(
      "build",
      {:record,
       [
         Prima.Arg.new("build_id", :string, required: true),
         Prima.Arg.new("reference", :string, required: true),
         Prima.Arg.new("status", :string,
           required: true,
           enum: ["started", "compiled", "failed"]
         ),
         Prima.Arg.new("started_at", :string, required: true, description: "ISO 8601"),
         Prima.Arg.new("finished_at", :string, description: "ISO 8601, once it ended"),
         Prima.Arg.new("error", :string, description: "Why it failed"),
         Prima.Arg.new("result", :json,
           description: "The build's result as it was stored, once it was compiled"
         )
       ]},
      description: "A build's row"
    )
  end

  # Public (no permission): read-only introspection of the toolchains
  # builds run with. No user data and no side effect.
  @impl true
  def handle("build", %Context{} = _ctx, %{"action" => "toolchains"}), do: Builds.toolchains()

  # Public (no permission): stateless validation of bytes the caller
  # supplies; no server-side data is exposed. The base64 input is bounded
  # by the shared memory ceiling's spelling
  # (`Prima.Limits.default_max_memory_bytes/0`), so the two cannot drift
  # apart, and since decoding and walking the bytes is real CPU no build
  # accounts for, each caller identity has a rate, the anonymous public
  # sharing one.
  @max_base64_size Prima.Limits.default_max_memory_bytes()
  @validate_per_minute 10

  def handle("build", %Context{} = ctx, %{"action" => "validate", "wasm_base64" => wasm_base64})
      when is_binary(wasm_base64) do
    with :ok <- check_validate_rate(ctx) do
      validate(wasm_base64)
    end
  end

  def handle("build", %Context{} = ctx, %{"action" => "compile", "reference" => reference} = args)
      when is_binary(reference) do
    opts = [
      build_id: args["build_id"],
      resolve: args["resolve"] == true,
      on_progress: &send_progress(ctx, &1)
    ]

    if args["async"] == true,
      do: Builds.start(ctx, reference, opts),
      else: Builds.compile(ctx, reference, opts)
  end

  def handle("build", %Context{} = ctx, %{"action" => "status", "build_id" => build_id})
      when is_binary(build_id),
      do: Builds.status(ctx, build_id)

  defp validate(wasm_base64) do
    if byte_size(wasm_base64) > @max_base64_size do
      {:error,
       {:invalid_argument,
        "Input too large: #{byte_size(wasm_base64)} bytes exceeds #{@max_base64_size} byte limit"}}
    else
      case Base.decode64(wasm_base64) do
        {:ok, bytes} ->
          case Prima.Wasm.validate(bytes) do
            {:ok, meta} ->
              {:ok,
               %{
                 valid: true,
                 digest: meta.digest,
                 size: meta.size,
                 exports: meta.exports
               }}

            {:error, reason} ->
              {:ok, failure(reason)}
          end

        :error ->
          {:error, {:invalid_argument, "Invalid base64 encoding"}}
      end
    end
  end

  # An invalid answer: the refusal's tag and, for a reason the refusal
  # table reads (`Prima.Refusal`), its sentence, as registration refuses
  # the same bytes.
  defp failure(reason) do
    failure = %{valid: false, reason: validation_failure(reason)}

    if Prima.Refusal.reason?(reason),
      do: Map.put(failure, :message, Sanctum.Refusals.render(reason)),
      else: failure
  end

  # A refusal's tag, as the builder names it: a tuple reason carries the
  # binary's own bytes or sizes after its tag, and only the tag is the
  # answer.
  defp validation_failure(reason) when is_atom(reason), do: Atom.to_string(reason)

  defp validation_failure(reason) when is_tuple(reason) and is_atom(elem(reason, 0)),
    do: Atom.to_string(elem(reason, 0))

  defp check_validate_rate(ctx) do
    who = ctx.user_id || ctx.athanor_id || "public"

    case Prima.RateLimiter.check("build:validate:#{who}", @validate_per_minute, 60_000) do
      :ok -> :ok
      {:deny, retry_s} -> {:error, "Validation rate limit reached — retry in #{retry_s}s"}
    end
  end

  # The console follows the build's topic; an MCP caller that asked for
  # progress follows its request's. Neither failing fails the build.
  defp send_progress(ctx, %{build_id: build_id, phase: phase, message: message}) do
    actor = Context.actor(ctx)

    step =
      Cyfr.Bus.Progress.new(actor, {:build, build_id},
        request_id: ctx.request_id,
        phase: phase,
        message: message
      )

    _ = Cyfr.Bus.broadcast_progress(actor, step)
    :ok
  end
end
