# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.JsonForm do
  @moduledoc """
  How a reagent's typed functions meet JSON: CYFR's description of the
  functions a reagent exports, its functions document, and the JSON Schema
  (draft 2020-12) of each function's arguments and result, derived from
  their types. Nothing else in CYFR derives a schema. The shared vectors
  are `tests/fixtures/json_form.json`, which the runner, the SDK and the
  CLI read too.

  ## The functions document

  A list, sorted by name in byte order, of one map per exported function
  (`t:entry/0`):

    * `"name"` — the canonical name: the exported interface's name as the
      component gives it, `#`, and the function, as `api#read-text` for a
      plain-named export or `model:chat/chat@1.0.0#chat` for a qualified
      one. A function the world exports itself is named by its own name.
    * `"docs"` — its WIT doc comment, `""` when it has none.
    * `"params"` — `[%{"name" => name, "type" => type}]`, in order.
    * `"result"` — its result's type, `nil` when it returns nothing.
    * `"json"` — whether every parameter and the result have a JSON form.
      A function with a resource, a handle, a stream, a future or an
      error context anywhere in its types is listed and has no schema.

  A type is written inline (`t:type/0`), never by index: one of the
  primitive names, or an object of one key, `list`, `option`, `tuple`,
  `result` (`ok` and `err`, each a type or `nil`), `record` (`name`,
  `docs`, `fields` of `name`, `type`, `docs`), `variant` (`name`, `docs`,
  `cases` of `name`, `type` or `nil`, `docs`), `enum` (`name`, `docs`,
  `cases` of `name`, `docs`), `flags` (`name`, `docs`, `flags` of `name`,
  `docs`), `resource`, `own` and `borrow` (the resource's name), and
  `stream` and `future` (a type or `nil`). A type alias is its target.
  Names are as WIT spells them, and docs are `""` where there are none.

  ## Where the document comes from

  `functions/2` reads two outputs of `wasm-tools component wit --json`:
  the version's WIT folder and its binary. The binary decides which
  functions exist, the exports of its one world. The folder supplies the
  docs: its world whose exports have the binary's names is compared
  function by function, parameters and result, docs ignored, and the first
  difference by canonical name is a mismatch (`t:mismatch/0`). A world of
  `cyfr:host`'s own package is never the reagent's: it exports nothing, so
  a component that exports nothing beside a folder of no world of its own
  is a mismatch, not an empty document.

  ## The JSON form of a type

  `type_schema/1` writes each type's form, and `schema/1` a function's
  arguments (an object keyed by parameter name, an `option` parameter not
  required, described by the function's docs) and result. A record's,
  variant's, enum's and flags' docs, a field's and a variant case's
  become its schema's `description`.
  """

  @typedoc "A type in the functions document's notation."
  @type type :: String.t() | %{String.t() => term()}

  @typedoc "One exported function, as the functions document lists it."
  @type entry :: %{String.t() => String.t() | [map()] | type() | nil | boolean()}

  @typedoc "A JSON Schema, as a decoded JSON object."
  @type json_schema :: %{String.t() => term()}

  @typedoc """
  The first difference between a WIT folder and its binary, as a path: a
  function's canonical name, then `: ` and `not in the WIT folder`, `not
  in the binary`, `params[i]: not in …`, `params[i].name`,
  `params[i].type` or `result`; or `exports: no world of the WIT folder
  exports exactly <names>` (`nothing` for none) when no world but
  `cyfr:host`'s has the binary's exports; or `exports: the binary holds
  <n> worlds, not one component's` for a binary whose answer is not one
  world, as a WIT package encoded as WebAssembly's is.
  """
  @type mismatch :: {:wit_mismatch, String.t()}

  @integers %{
    "s8" => {-128, 127},
    "s16" => {-32_768, 32_767},
    "s32" => {-2_147_483_648, 2_147_483_647},
    "s64" => {-9_223_372_036_854_775_808, 9_223_372_036_854_775_807},
    "u8" => {0, 255},
    "u16" => {0, 65_535},
    "u32" => {0, 4_294_967_295},
    "u64" => {0, 18_446_744_073_709_551_615}
  }

  @doc """
  The functions document of a reagent version, from its WIT folder's and
  its binary's `wasm-tools component wit --json`, each decoded; or the
  first place the two differ.
  """
  @spec functions(map(), map()) :: {:ok, [entry()]} | {:error, mismatch()}
  def functions(folder, %{"worlds" => [world]} = binary) do
    shipped = exported(world, binary)
    names = shipped |> Map.keys() |> Enum.sort()

    folder["worlds"]
    |> Enum.reject(&host_world?(&1, folder))
    |> Enum.map(&exported(&1, folder))
    |> Enum.find(&(&1 |> Map.keys() |> Enum.sort() == names))
    |> case do
      nil ->
        {:error,
         {:wit_mismatch,
          "exports: no world of the WIT folder exports exactly " <>
            if(names == [], do: "nothing", else: Enum.join(names, ", "))}}

      described ->
        described = Enum.reduce(Map.values(described), %{}, &Map.merge/2)
        shipped = Enum.reduce(Map.values(shipped), %{}, &Map.merge/2)

        case first_difference(described, shipped) do
          nil -> {:ok, shipped |> Map.keys() |> Enum.sort() |> Enum.map(&described[&1])}
          detail -> {:error, {:wit_mismatch, detail}}
        end
    end
  end

  # A component's answer is its one world; a WIT package encoded as
  # WebAssembly validates as well and answers its package's worlds, any
  # number of them.
  def functions(_folder, binary) do
    worlds = if is_list(binary["worlds"]), do: length(binary["worlds"]), else: 0
    {:error, {:wit_mismatch, "exports: the binary holds #{worlds} worlds, not one component's"}}
  end

  # A world of CYFR's own host package, `cyfr:host`, at any version.
  defp host_world?(%{"package" => index}, %{"packages" => packages}) when is_integer(index) do
    case Enum.at(packages, index) do
      %{"name" => name} when is_binary(name) -> hd(String.split(name, "@")) == "cyfr:host"
      _ -> false
    end
  end

  defp host_world?(_world, _folder), do: false

  @doc """
  The JSON Schemas of one function's arguments and result (`nil` when it
  returns nothing), or `:no_json_form` for a function whose types include
  one without a JSON form.
  """
  @spec schema(entry()) :: {:ok, %{String.t() => json_schema() | nil}} | {:error, :no_json_form}
  def schema(%{"params" => params, "result" => result} = function) do
    args =
      %{
        "type" => "object",
        "properties" => Map.new(params, &{&1["name"], form(&1["type"])}),
        "required" =>
          for(%{"name" => name, "type" => type} <- params, not option?(type), do: name),
        "additionalProperties" => false
      }
      |> described(function["docs"])

    {:ok, %{"args" => args, "result" => result && form(result)}}
  catch
    :no_json_form -> {:error, :no_json_form}
  end

  @doc """
  Which case a function's answer in its JSON form holds: `:err` for an
  object of the one key `err`, which is how a `result`'s error case is
  written, and `:ok` for any other answer. The value alone cannot tell a
  `result`'s error from a record whose one field is named `err`: such a
  record reads as `:err` too.
  """
  @spec answer_case(term()) :: :ok | :err
  def answer_case(%{"err" => _} = answer) when map_size(answer) == 1, do: :err
  def answer_case(_answer), do: :ok

  @doc "The JSON Schema of one type, or `:no_json_form` for a type without one."
  @spec type_schema(type()) :: {:ok, json_schema()} | {:error, :no_json_form}
  def type_schema(type) do
    {:ok, form(type)}
  catch
    :no_json_form -> {:error, :no_json_form}
  end

  # The world's exports, each export's canonical name to its functions by
  # canonical name. A world-level function is its own export.
  defp exported(world, json) do
    types = List.to_tuple(json["types"])

    Map.new(world["exports"], fn
      {name, %{"function" => function}} ->
        {name, %{name => entry(name, function, types)}}

      {key, %{"interface" => %{"id" => id}}} ->
        interface = Enum.at(json["interfaces"], id)
        export = export_name(key, interface, json["packages"])

        functions =
          for {name, function} <- interface["functions"],
              function["kind"] in ["freestanding", "async-freestanding"],
              into: %{},
              do: {export <> "#" <> name, entry(export <> "#" <> name, function, types)}

        {export, functions}
    end)
  end

  # A plain-named export has no interface name: the export's key is its
  # name. A qualified one is `namespace:package/interface@version`.
  defp export_name(key, %{"name" => nil}, _packages), do: key

  defp export_name(_key, %{"name" => name, "package" => package}, packages) do
    case String.split(Enum.at(packages, package)["name"], "@", parts: 2) do
      [path, version] -> path <> "/" <> name <> "@" <> version
      [path] -> path <> "/" <> name
    end
  end

  defp entry(name, function, types) do
    params =
      for p <- function["params"],
          do: %{"name" => p["name"], "type" => notation(p["type"], types)}

    result = function["result"] && notation(function["result"], types)

    entry = %{"name" => name, "docs" => docs(function), "params" => params, "result" => result}
    Map.put(entry, "json", match?({:ok, _}, schema(entry)))
  end

  defp notation(primitive, _types) when is_binary(primitive), do: primitive

  defp notation(index, types) when is_integer(index) do
    definition = elem(types, index)
    defined(definition["kind"], definition, types)
  end

  defp maybe(nil, _types), do: nil
  defp maybe(ref, types), do: notation(ref, types)

  defp defined("resource", definition, _types), do: %{"resource" => definition["name"]}
  defp defined(%{"type" => target}, _definition, types), do: notation(target, types)

  defp defined(%{"handle" => %{"own" => id}}, _definition, types),
    do: %{"own" => resource(id, types)}

  defp defined(%{"handle" => %{"borrow" => id}}, _definition, types),
    do: %{"borrow" => resource(id, types)}

  defp defined(%{"list" => element}, _definition, types),
    do: %{"list" => notation(element, types)}

  defp defined(%{"option" => inner}, _definition, types),
    do: %{"option" => notation(inner, types)}

  defp defined(%{"stream" => element}, _definition, types),
    do: %{"stream" => maybe(element, types)}

  defp defined(%{"future" => element}, _definition, types),
    do: %{"future" => maybe(element, types)}

  defp defined(%{"tuple" => %{"types" => elements}}, _definition, types),
    do: %{"tuple" => Enum.map(elements, &notation(&1, types))}

  defp defined(%{"result" => cases}, _definition, types),
    do: %{"result" => %{"ok" => maybe(cases["ok"], types), "err" => maybe(cases["err"], types)}}

  defp defined(%{"record" => %{"fields" => fields}}, definition, types) do
    fields =
      for f <- fields,
          do: %{"name" => f["name"], "type" => notation(f["type"], types), "docs" => docs(f)}

    %{"record" => named(definition, "fields", fields)}
  end

  defp defined(%{"variant" => %{"cases" => cases}}, definition, types) do
    cases =
      for c <- cases,
          do: %{"name" => c["name"], "type" => maybe(c["type"], types), "docs" => docs(c)}

    %{"variant" => named(definition, "cases", cases)}
  end

  defp defined(%{"enum" => %{"cases" => cases}}, definition, _types),
    do: %{"enum" => named(definition, "cases", Enum.map(cases, &labelled/1))}

  defp defined(%{"flags" => %{"flags" => flags}}, definition, _types),
    do: %{"flags" => named(definition, "flags", Enum.map(flags, &labelled/1))}

  # A handle names the resource it holds, through any alias of it.
  defp resource(id, types) do
    case elem(types, id) do
      %{"kind" => "resource", "name" => name} -> name
      %{"kind" => %{"type" => target}} -> resource(target, types)
    end
  end

  defp named(definition, key, members),
    do: %{"name" => definition["name"], "docs" => docs(definition), key => members}

  defp labelled(member), do: %{"name" => member["name"], "docs" => docs(member)}

  # A binary carries no docs: the key is absent or null.
  defp docs(%{"docs" => %{"contents" => contents}}) when is_binary(contents), do: contents
  defp docs(_), do: ""

  # The first difference, by canonical name and then within the function;
  # docs are not compared.
  defp first_difference(described, shipped) do
    (Map.keys(described) ++ Map.keys(shipped))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.find_value(fn name ->
      case {described[name], shipped[name]} do
        {nil, _} -> name <> ": not in the WIT folder"
        {_, nil} -> name <> ": not in the binary"
        {d, s} -> with detail when is_binary(detail) <- differs(d, s), do: name <> ": " <> detail
      end
    end)
  end

  defp differs(described, shipped) do
    count = max(length(described["params"]), length(shipped["params"]))

    Enum.find_value(0..(count - 1)//1, fn i ->
      case {Enum.at(described["params"], i), Enum.at(shipped["params"], i)} do
        {nil, _} -> "params[#{i}]: not in the WIT folder"
        {_, nil} -> "params[#{i}]: not in the binary"
        {%{"name" => a}, %{"name" => b}} when a != b -> "params[#{i}].name"
        {d, s} -> undocumented(d["type"]) != undocumented(s["type"]) && "params[#{i}].type"
      end
    end) || (undocumented(described["result"]) != undocumented(shipped["result"]) && "result")
  end

  # The notation's keys are its own vocabulary, never a WIT name, so every
  # "docs" key is a doc comment.
  defp undocumented(map) when is_map(map),
    do:
      Map.new(map, fn {key, value} ->
        {key, if(key == "docs", do: "", else: undocumented(value))}
      end)

  defp undocumented(list) when is_list(list), do: Enum.map(list, &undocumented/1)
  defp undocumented(other), do: other

  defp option?(%{"option" => _}), do: true
  defp option?(_), do: false

  defp form("bool"), do: %{"type" => "boolean"}

  defp form(integer) when is_map_key(@integers, integer) do
    {minimum, maximum} = @integers[integer]
    %{"type" => "integer", "minimum" => minimum, "maximum" => maximum}
  end

  defp form(float) when float in ["f32", "f64"],
    do: %{"anyOf" => [%{"type" => "number"}, %{"enum" => ["NaN", "Infinity", "-Infinity"]}]}

  defp form("char"), do: %{"type" => "string", "minLength" => 1, "maxLength" => 1}
  defp form("string"), do: %{"type" => "string"}
  defp form(%{"list" => "u8"}), do: %{"type" => "string", "contentEncoding" => "base64"}
  defp form(%{"list" => element}), do: %{"type" => "array", "items" => form(element)}

  defp form(%{"tuple" => elements}) do
    count = length(elements)

    %{
      "type" => "array",
      "prefixItems" => Enum.map(elements, &form/1),
      "items" => false,
      "minItems" => count,
      "maxItems" => count
    }
  end

  defp form(%{"record" => %{"fields" => fields, "docs" => docs}}) do
    fields
    |> Map.new(&{&1["name"], &1["type"] |> form() |> described(&1["docs"])})
    |> object(for(%{"name" => name, "type" => type} <- fields, not option?(type), do: name))
    |> described(docs)
  end

  defp form(%{"variant" => %{"cases" => cases, "docs" => docs}}),
    do: described(%{"oneOf" => Enum.map(cases, &case_form/1)}, docs)

  defp form(%{"result" => %{"ok" => ok, "err" => err}}),
    do: %{
      "oneOf" => [
        case_form(%{"name" => "ok", "type" => ok}),
        case_form(%{"name" => "err", "type" => err})
      ]
    }

  defp form(%{"enum" => %{"cases" => cases, "docs" => docs}}),
    do: described(%{"enum" => Enum.map(cases, & &1["name"])}, docs)

  defp form(%{"flags" => %{"flags" => flags, "docs" => docs}}) do
    described(
      %{
        "type" => "array",
        "items" => %{"enum" => Enum.map(flags, & &1["name"])},
        "uniqueItems" => true
      },
      docs
    )
  end

  # An option directly inside an option writes its some as `{"some": inner}`,
  # so that null stays the outer none.
  defp form(%{"option" => %{"option" => _} = inner}),
    do: %{"anyOf" => [%{"type" => "null"}, object(%{"some" => form(inner)}, ["some"])]}

  defp form(%{"option" => inner}), do: %{"anyOf" => [%{"type" => "null"}, form(inner)]}

  # No JSON form: a function with one is refused from JSON and callable by
  # composition.
  defp form("error-context"), do: throw(:no_json_form)
  defp form(%{"resource" => _}), do: throw(:no_json_form)
  defp form(%{"own" => _}), do: throw(:no_json_form)
  defp form(%{"borrow" => _}), do: throw(:no_json_form)
  defp form(%{"stream" => _}), do: throw(:no_json_form)
  defp form(%{"future" => _}), do: throw(:no_json_form)

  defp case_form(%{"name" => name, "type" => nil} = c),
    do: described(%{"const" => name}, c["docs"])

  defp case_form(%{"name" => name, "type" => type} = c),
    do: described(object(%{name => form(type)}, [name]), c["docs"])

  defp object(properties, required),
    do: %{
      "type" => "object",
      "properties" => properties,
      "required" => required,
      "additionalProperties" => false
    }

  defp described(schema, docs) when docs in [nil, ""], do: schema
  defp described(schema, docs), do: Map.put(schema, "description", docs)
end
