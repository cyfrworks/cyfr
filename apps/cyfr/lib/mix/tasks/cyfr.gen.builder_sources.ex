# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Mix.Tasks.Cyfr.Gen.BuilderSources do
  @shortdoc "Write the Go builder's Cargo.toml template and WIT files from Prima"

  @moduledoc """
  Writes what a Rust component build is given beside its own sources into
  the Go builds role, `apps/locus/keeper/internal/builds/sources_gen.go`:
  the Cargo.toml a build writes where its sources carry none
  (`Prima.CargoToml.template/0`, one for every type, as `Locus.Builder`
  takes it) and the WIT files each Rust component type compiles against,
  each by its path under `wit/`. Go's `go:embed` reaches nothing outside
  the keeper's module, so the bytes are written into it here; the
  definitions stay Prima's and `wit/`.

      mix cyfr.gen.builder_sources
      mix cyfr.gen.builder_sources --check

  The WIT files are read from `wit/` as it is on disk when the task runs,
  `wit/<type>/**/*.wit` as `Prima.WIT` embeds them, so `--check` compares
  the file with the tree whether or not anything was compiled since it
  moved. Both forms then fail, saying to recompile, when `Prima.WIT`'s
  embedded copy is not that tree: the release would build from a stale
  embed; with the file behind too, `--check` says both steps, the recompile
  first. `--check` fails when the file is not the render.
  """

  use Boundary, classify_to: Cyfr

  use Mix.Task

  @target "apps/locus/keeper/internal/builds/sources_gen.go"

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("compile")

    result =
      case args do
        ["--check"] -> check(root())
        [] -> write(root())
        _other -> Mix.raise("usage: mix cyfr.gen.builder_sources [--check]")
      end

    case result do
      {:ok, said} -> Mix.shell().info(said)
      {:error, said} -> Mix.raise(said)
    end
  end

  @doc """
  Whether the file under `root` is the render of `root`'s `wit/`, and
  `Prima.WIT`'s embed is that `wit/`.
  """
  @spec check(Path.t()) :: {:ok, String.t()} | {:error, String.t()}
  def check(root) do
    # arca:bypass-ok=E — the render's home is a tracked file of the repository.
    current? = File.read(Path.join(root, @target)) == {:ok, render(root)}

    case {current?, embedded(root, "#{@target} is current")} do
      {true, answer} ->
        answer

      {false, {:ok, _}} ->
        {:error, "#{@target} is stale — run `mix cyfr.gen.builder_sources`"}

      # Both behind: the generator would write the file and then refuse the
      # embed, so the one answer says both steps in the order that works.
      {false, {:error, _}} ->
        {:error,
         "#{@target} and Prima.WIT's embedded WIT are both behind wit/ on disk — " <>
           "recompile (`mix compile --force`), then run `mix cyfr.gen.builder_sources`"}
    end
  end

  @doc "Writes the render of `root`'s `wit/` to the file under `root`."
  @spec write(Path.t()) :: {:ok, String.t()} | {:error, String.t()}
  def write(root) do
    path = Path.join(root, @target)
    # arca:bypass-ok=E
    File.mkdir_p!(Path.dirname(path))
    # arca:bypass-ok=E
    File.write!(path, render(root))
    embedded(root, "wrote #{@target}")
  end

  # Prima.WIT embeds wit/ when it compiles, and a file added under it is
  # no resource of the module until then: a release built now would carry
  # the embed, so a difference is the Elixir side's to recompile.
  defp embedded(root, said) do
    if Enum.all?(types(), &(Enum.sort(Prima.WIT.files(&1)) == wit_files(root, &1))) do
      {:ok, said}
    else
      {:error,
       "Prima.WIT's embedded WIT is not wit/ as it is on disk — recompile it " <>
         "(`mix compile --force`) and run `mix cyfr.gen.builder_sources` again"}
    end
  end

  @doc "The file's absolute path."
  @spec path() :: Path.t()
  def path, do: Path.join(root(), @target)

  @doc "The Rust component types, in the order the file writes them."
  @spec types() :: [String.t()]
  def types, do: Enum.sort(Prima.ComponentRef.executable_types())

  # A type's WIT files under root's wit/ as they are on disk, as
  # Prima.WIT.files/1 gives its embed: each by its path's segments under
  # the type's folder, in byte order.
  defp wit_files(root, type) do
    dir = Path.join([root, "wit", type])

    # arca:bypass-ok=E — the tracked wit/ tree the render is made from.
    Path.join([dir, "**", "*.wit"])
    |> Path.wildcard()
    |> Enum.map(fn file ->
      # arca:bypass-ok=E — the tracked wit/ tree the render is made from.
      {Path.split(Path.relative_to(file, dir)), File.read!(file)}
    end)
    |> Enum.sort()
  end

  @doc "The file's text, from `root`'s `wit/` as it is on disk."
  @spec render(Path.t()) :: String.t()
  def render(root) do
    wit =
      Enum.map_join(types(), "", fn type ->
        files =
          root
          |> wit_files(type)
          |> Enum.map(fn {segments, content} -> {Path.join(["wit" | segments]), content} end)
          |> Enum.sort()
          |> Enum.map_join("", fn {path, content} ->
            "\t\t{Path: #{go_string(path)}, Text: #{go_text(content, 3)}},\n"
          end)

        "\t#{go_string(type)}: {\n#{files}\t},\n"
      end)

    """
    // SPDX-License-Identifier: Apache-2.0
    // Copyright 2026 CYFR Works Inc.

    // Code generated by `mix cyfr.gen.builder_sources` from Prima.CargoToml.template/0 and wit/. DO NOT EDIT.

    package builds

    // Source is one file a build is given beside its own sources: its path
    // in the build's project and its bytes.
    type Source struct {
    \tPath string
    \tText string
    }

    // Template is the Cargo.toml a Rust build writes where its sources
    // carry none, the same for every type.
    const Template = #{go_text(Prima.CargoToml.template(), 1)}

    // wit are the WIT files each Rust component type compiles against, by
    // path in the build's project, in byte order. It is unexported, so no
    // other package can change what a build compiles against.
    var wit = map[string][]Source{
    #{wit}}
    """
  end

  # A text as Go string literals, one a line joined by +, each continuation
  # indented `depth` tabs as gofmt leaves it.
  defp go_text("", _depth), do: ~s("")

  defp go_text(text, depth) do
    text
    |> String.split(~r/(?<=\n)/)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&go_string/1)
    |> Enum.join(" +\n" <> String.duplicate("\t", depth))
  end

  # A Go interpreted string literal of `text`'s bytes: the quote, the
  # backslash and every control byte escaped, UTF-8 kept as it is.
  defp go_string(text) do
    escaped =
      for <<byte <- text>>, into: "" do
        case byte do
          ?" -> ~S(\")
          ?\\ -> ~S(\\)
          ?\n -> ~S(\n)
          ?\t -> ~S(\t)
          byte when byte < 0x20 or byte == 0x7F -> "\\x" <> Base.encode16(<<byte>>, case: :lower)
          byte -> <<byte>>
        end
      end

    ~s(") <> escaped <> ~s(")
  end

  defp root, do: Path.expand("../../../../..", __DIR__)
end
