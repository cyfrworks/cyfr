# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Providers.Canvas do
  @moduledoc """
  The `canvas` tool: the canvases installed in an athanor, each a
  tincture of any publisher that declares the `tincture.canvas` block,
  named by its versionless reference (`t:alice.garden`), read and written
  through `Compendium.Canvas`; `write` writes the person's own.

    * `catalog` answers what a canvas may read: every canvas-readable
      stream with its subject grammar, shape, filter and whether it
      refreshes. Shapes, never values.
    * `versions` answers a canvas's versions document (which version a
      frame opens, which one is kept, which validation last failed) and
      its revision.
    * `write` writes a new canvas version whole, its page's files on the
      vanilla or the React template and the parts of its canvas block it
      uses (what it reads, its preferences and its chrome),
      built first
      when it is React, after allocating its version number, and
      registers it. It never edits a version, opens no stream and
      activates nothing.
    * `activate` reports a frame's trial of a version under its
      validation credential, which it spends; only `ready` activates, and
      only under the canvas's current grant. Prism calls it, from outside
      any chain.
    * `restore` makes the kept version the working one again, while it
      is still installed and under today's grant. Outside any chain, as
      the fallback's notice offers it.

  Every action runs under the caller's context, in the athanor in focus.
  """

  @behaviour Prima.Provider

  alias Sanctum.Context

  @impl true
  def service, do: "compendium"

  @impl true
  def tools, do: [definition()]

  @doc false
  def definition do
    alias Prima.{Arg, Operation}

    Operation.tool(
      [
        Operation.new(
          "canvas",
          "catalog",
          "What a canvas may read",
          [],
          kind: :read,
          planes: [:external, :in_chain],
          answers: [catalog_answer()]
        ),
        Operation.new(
          "canvas",
          "versions",
          "A canvas's versions",
          [
            Arg.new("canvas", :string,
              required: true,
              description:
                "versions: the canvas, its tincture's reference with no version (t:local.garden)"
            )
          ],
          kind: :read,
          planes: [:external, :in_chain],
          answers: [
            document_answer(
              "document",
              "The canvas's document and the revision it was read at, 0 before any",
              0
            )
          ]
        ),
        Operation.new(
          "canvas",
          "write",
          "Write a new canvas version",
          [
            Arg.new("name", :string,
              required: true,
              description: "write: the canvas's name, an entry's name; a new name is a new canvas"
            ),
            Arg.new("template", :string,
              required: true,
              enum: Compendium.Canvas.templates(),
              description:
                "write: the page's template: vanilla (index.html and its own files) or " <>
                  "react (built with Vite from index.html, src/ and public/)"
            ),
            Arg.new("files", {:map, Arg.new(nil, :string, bulk: true)},
              required: true,
              description:
                "write: the page's files, each relative path to its UTF-8 text, " <>
                  "index.html among them (at most #{Compendium.Canvas.max_files()} files and " <>
                  "#{Compendium.Canvas.max_bytes()} bytes together); a react page's files are " <>
                  "index.html and files under src/ and public/, which may also be " <>
                  Enum.join(Compendium.Canvas.build_source_extensions(), ", ") <> " sources"
            ),
            Arg.new("data", :json,
              description:
                "write: the canvas block's data, the canvas-readable streams the page " <>
                  "opens, by name from catalog's streams; omit when it opens none"
            ),
            Arg.new("feeds", :json,
              description:
                "write: the canvas block's feeds, the names of the bound feeds the page " <>
                  "reads; omit when it reads none"
            ),
            Arg.new("prefs", :json,
              description:
                "write: the canvas block's prefs, the schema of its preferences " <>
                  "{widgets, canvas}; omit when it keeps none"
            ),
            Arg.new("chrome", :string,
              description:
                "write: the canvas block's chrome, the path among files of its chrome.css; " <>
                  "omit for the default chrome"
            ),
            Arg.new("params", :json,
              description:
                "write: the canvas block's params, the shape of what the page reads of a " <>
                  "card's params, as a stream's shape is written; omit when it reads none"
            ),
            Arg.new("acts", :json,
              description:
                "write: the canvas block's acts, the acts on a card the page sends, each once, " <>
                  "of " <>
                  Enum.join(Prima.Manifest.Tincture.card_acts(), ", ") <>
                  "; omit when it sends none"
            ),
            Arg.new("playground", :json,
              description:
                "write: the canvas block's playground, where the thread's playground window " <>
                  "first opens over the canvas, {x, y, w, h} in hundredths of a percent; " <>
                  "omit for no playground window"
            )
          ],
          kind: :write,
          planes: [:external, :in_chain],
          permission: :execute,
          answers: [version_answer()]
        ),
        Operation.new(
          "canvas",
          "activate",
          "Report a canvas version's validation",
          [
            Arg.new("canvas", :string,
              required: true,
              description:
                "activate: the canvas, its tincture's reference with no version (t:local.garden)"
            ),
            Arg.new("version", :string,
              required: true,
              description: "activate: the version the device trialled, as the registry spells it"
            ),
            Arg.new("frame", :string,
              required: true,
              description: "activate: the id of the frame the version was trialled in"
            ),
            Arg.new("outcome", :string,
              required: true,
              enum: Compendium.Canvas.outcomes(),
              description: "activate: what the trial answered; only ready activates"
            )
          ],
          kind: :write,
          planes: [:external],
          answers: [trial_answer()]
        ),
        Operation.new(
          "canvas",
          "restore",
          "Restore a canvas's kept version",
          [
            Arg.new("canvas", :string,
              required: true,
              description:
                "restore: the canvas, its tincture's reference with no version (t:local.garden)"
            )
          ],
          kind: :write,
          planes: [:external],
          answers: [
            document_answer("restored", "The canvas's document as it now stands", 1, ["working"])
          ]
        )
      ],
      description:
        "Your canvases: what a canvas may read, each canvas's versions, writing a new " <>
          "version, and the validation that activates one or the way back to the kept one.",
      title: "Canvas"
    )
  end

  # What canvas's actions answer, as `Compendium.Canvas` builds each
  # success. No word of an entry names an action: a view of the tool
  # shows these to a caller shown only some of its actions.
  defp catalog_answer do
    text = fn name, opts -> Prima.Arg.new(name, :string, [required: true] ++ opts) end

    stream =
      Prima.Arg.new(
        nil,
        {:record,
         [
           text.("name", []),
           text.("subject",
             nullable: true,
             description: "The subject grammar, an anchored expression's source; null for none"
           ),
           Prima.Arg.new("shape", {:record, shape_fields()}, required: true),
           text.("filter", nullable: true),
           Prima.Arg.new("refresh", :boolean, required: true),
           text.("key", nullable: true, description: "The field an item is keyed by"),
           text.("removal", nullable: true, description: "The kind an item leaves as"),
           Prima.Arg.new("reread", {:array, Prima.Arg.new(nil, :string)},
             required: true,
             description: "The kinds answered with a fresh picture"
           ),
           Prima.Arg.new("stale_after", :integer,
             required: true,
             min: 1,
             description: "The seconds a picture stands"
           )
         ]}
      )

    Prima.Arg.new(
      "catalog",
      {:record, [Prima.Arg.new("streams", {:array, stream}, required: true)]},
      description: "Every canvas-readable stream, by name: shapes, never values"
    )
  end

  # A stream's shape (`Prima.Canvas.Shape`, normalized) to its first
  # level; what it nests is the shape grammar's own, below.
  defp shape_fields do
    [
      Prima.Arg.new("type", :string, required: true, enum: Prima.Canvas.Shape.types()),
      Prima.Arg.new("nullable", :boolean, required: true),
      Prima.Arg.new("max", :integer),
      Prima.Arg.new("values", {:array, Prima.Arg.new(nil, :string)}),
      Prima.Arg.new("labels", {:map, Prima.Arg.new(nil, :string)}),
      Prima.Arg.new("of", :json, description: "The shape of a list's items"),
      Prima.Arg.new("fields", {:map, Prima.Arg.new(nil, :json)},
        description: "An object's fields, each by name to its shape"
      ),
      Prima.Arg.new("required", {:array, Prima.Arg.new(nil, :string)})
    ]
  end

  # A document read before any publish is at revision 0; one published is
  # at 1 or later.
  defp document_answer(name, description, least_revision, held \\ []) do
    Prima.Arg.new(
      name,
      {:record,
       [
         Prima.Arg.new("canvas", :string, required: true),
         document_field(held),
         Prima.Arg.new("revision", :integer, required: true, min: least_revision)
       ]},
      description: description
    )
  end

  defp version_answer do
    Prima.Arg.new(
      "version",
      {:record,
       [
         Prima.Arg.new("canvas", :string, required: true, description: "The canvas's name"),
         Prima.Arg.new("version", :string, required: true),
         Prima.Arg.new("reference", :string,
           required: true,
           description: "The canvas's reference, pinned to the version"
         )
       ]},
      description: "The version allocated and registered, activated by nothing yet"
    )
  end

  defp trial_answer do
    Prima.Arg.new(
      "trial",
      {:record,
       [
         Prima.Arg.new("canvas", :string, required: true),
         Prima.Arg.new("version", :string, required: true),
         Prima.Arg.new("activated", :boolean,
           required: true,
           description: "True only when the trial was ready and the version is the working one"
         ),
         Prima.Arg.new("revision", :integer, required: true, min: 1),
         document_field()
       ]},
      description: "The trial recorded, and the canvas's document as it now stands"
    )
  end

  # The canvas's document (`Arca.CanvasVersions`): which version a frame
  # opens, which one is kept and which validation last failed. `held`
  # names the versions an answer always has: a restore always a working one.
  defp document_field(held \\ []) do
    version = fn name ->
      Prima.Arg.new(name, :string, required: true, nullable: name not in held)
    end

    failed =
      Prima.Arg.new(
        "failed",
        {:record,
         [
           Prima.Arg.new("version", :string, required: true),
           Prima.Arg.new("outcome", :string,
             required: true,
             enum: Compendium.Canvas.outcomes() -- ["ready"]
           ),
           Prima.Arg.new("at", :string, required: true, description: "ISO 8601")
         ]},
        required: true,
        nullable: true,
        description: "The last validation that failed, null for none"
      )

    Prima.Arg.new(
      "document",
      {:record,
       [
         Prima.Arg.new("version", :integer,
           required: true,
           min: 1,
           description: "The document's format, 1"
         ),
         version.("allocated"),
         version.("working"),
         version.("kept"),
         failed
       ]},
      required: true,
      description: "Which version a frame opens, which one is kept, which validation last failed"
    )
  end

  @impl true
  def handle("canvas", %Context{} = ctx, %{"action" => "catalog"}),
    do: Compendium.Canvas.catalog(ctx)

  def handle("canvas", %Context{} = ctx, %{"action" => "versions"} = args),
    do: Compendium.Canvas.versions(ctx, Map.get(args, "canvas"))

  def handle("canvas", %Context{} = ctx, %{"action" => "write"} = args),
    do: Compendium.Canvas.write(ctx, args)

  def handle("canvas", %Context{} = ctx, %{"action" => "activate"} = args),
    do: Compendium.Canvas.activate(ctx, args)

  def handle("canvas", %Context{} = ctx, %{"action" => "restore"} = args),
    do: Compendium.Canvas.restore(ctx, Map.get(args, "canvas"))

  def handle(_name, _ctx, _args), do: {:error, :unknown_tool}
end
