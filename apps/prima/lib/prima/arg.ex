# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.Arg do
  @moduledoc """
  An operation argument's type, presence and value constraints.

  Records reject unknown keys. Maps explicitly permit arbitrary string
  keys and validate every value; JSON explicitly permits any JSON value.
  Casting normalizes mathematically integral floats to integers only for
  integer declarations, including nested fields. It performs no string or
  boolean coercion and inserts no defaults: omission, null, false, zero and
  empty values remain distinct. Defaults are discovery hints for
  domain-owned behavior.

  Bounds measure numeric value, Unicode code points for strings, array
  items or object properties, matching the generated JSON Schema.

  A string declared `bulk: true` carries content (a file's bytes, a
  binary, a file's text) rather than a value a reader of the call needs,
  or one a secret may stand in anywhere (a server's address, a program's
  command), as an argument and as an answer's field alike:
  `logged/2` is the call as a log records it, each bulk value replaced
  by a mark that holds its length and nothing else of it, so no log
  holds the content itself. No digest either: a short value is found
  again from one. One declared `bulk: :literal` is a value a person may
  write a secret in where a vault reference belongs (`Prima.VaultRef`).
  It is logged as it is only when the whole of it is `vault:NAME` or
  `Bearer vault:NAME`, NAME without whitespace, and anything else by its
  length, whatever the value is called: words before or after a
  reference, and an entry's name that holds a space, which cannot be
  told from them. What stays: a secret written as `vault:<secret>`,
  without whitespace, is logged as written, since it cannot be told from
  a name.

  An answer's field declared `outside: true` holds words from outside CYFR
  (why a run failed, what one answered), or, a boolean, says that what
  stands beside it does: while it is neither null nor false, a model reads
  the whole answer as from outside (`outside?/2`).

  An answer's field the example generator cannot make a value for (a
  string a pattern constrains) carries its own `example`, which the
  examples use in its place and its declaration must accept
  (`Prima.Operation.example_answer/3`).
  """

  @enforce_keys [:name, :type]
  defstruct [
    :name,
    :type,
    :description,
    :enum,
    :min,
    :max,
    :pattern,
    :example,
    required: false,
    nullable: false,
    bulk: false,
    outside: false,
    default: :unset
  ]

  @type value_type ::
          :string
          | :integer
          | :number
          | :boolean
          | :json
          | {:array, t()}
          | {:record, [t()]}
          | {:map, t()}
  @type t :: %__MODULE__{
          name: String.t() | nil,
          type: value_type(),
          description: String.t() | nil,
          required: boolean(),
          nullable: boolean(),
          enum: [term()] | nil,
          min: number() | nil,
          max: number() | nil,
          pattern: String.t() | nil,
          example: term(),
          bulk: boolean() | :literal,
          outside: boolean(),
          default: term()
        }

  @doc "Declare an argument; nil names an array item or map value. Invalid declarations raise."
  @spec new(String.t() | nil, value_type(), keyword()) :: t()
  def new(name, type, opts \\ []) do
    arg = struct!(__MODULE__, Keyword.merge(opts, name: name, type: type))
    validate_declaration!(arg)
    arg
  end

  @doc "Change whether an existing field must be present, preserving its value contract."
  @spec required(t(), boolean()) :: t()
  def required(%__MODULE__{} = arg, required \\ true) when is_boolean(required),
    do: %{arg | required: required}

  @doc """
  `input` as a log records it: every value at a position `args` declares
  `bulk: true` is replaced by `%{"not_kept_bytes" => bytes}` (`unkept/1`),
  nested arrays, records and maps included; one at a position declared
  `bulk: :literal` is too, unless the whole of it is a vault reference to a
  name without whitespace, which is kept. A value whose shape does not
  match a declaration that holds bulk content is measured whole, so a
  malformed call is logged without its content too. Positions that hold
  no bulk content, and keys no declaration names, are kept as they are.
  """
  @spec logged([t()], term()) :: term()
  def logged(args, input) when is_list(args) and is_map(input) and not is_struct(input) do
    Enum.reduce(args, input, fn arg, logged ->
      case Map.fetch(logged, arg.name) do
        {:ok, value} -> Map.put(logged, arg.name, logged_value(arg, value))
        :error -> logged
      end
    end)
  end

  def logged(_args, input), do: input

  @doc """
  `input` as a log records it when no declaration names it, that of an
  undeclared tool, action or argument: nothing says what it holds, so
  nothing of it is kept but its length, as for bulk content. An empty
  object is kept.
  """
  @spec undeclared(term()) :: map()
  def undeclared(input) when input == %{}, do: input
  def undeclared(input), do: measured(input)

  @doc "Whether `arg` is, or holds at any depth, a bulk content position."
  @spec bulk?(t()) :: boolean()
  def bulk?(%__MODULE__{bulk: bulk}) when bulk != false, do: true
  def bulk?(%__MODULE__{type: {:array, item}}), do: bulk?(item)
  def bulk?(%__MODULE__{type: {:map, value}}), do: bulk?(value)
  def bulk?(%__MODULE__{type: {:record, fields}}), do: Enum.any?(fields, &bulk?/1)
  def bulk?(%__MODULE__{}), do: false

  defp logged_value(_arg, nil), do: nil
  defp logged_value(%__MODULE__{bulk: true}, value), do: measured(value)

  defp logged_value(%__MODULE__{bulk: :literal}, value),
    do: if(whole_reference?(value), do: value, else: measured(value))

  defp logged_value(%__MODULE__{type: type} = arg, value) do
    if bulk?(arg), do: logged_nested(type, value), else: value
  end

  # `VaultRef`'s grammar takes any text after `vault:` as the entry's name
  # and any token before it as a scheme, either of which can be a secret.
  defp whole_reference?(value) do
    case Prima.VaultRef.classify(value) do
      {:vault, %{scheme: scheme, name: name}} when scheme in [nil, "Bearer"] ->
        String.valid?(name) and not String.match?(name, ~r/\s/u)

      _other ->
        false
    end
  end

  defp logged_nested({:array, item}, list) when is_list(list),
    do: Enum.map(list, &logged_value(item, &1))

  defp logged_nested({:record, fields}, %{} = record) when not is_struct(record),
    do: logged(fields, record)

  defp logged_nested({:map, value}, %{} = map) when not is_struct(map),
    do: Map.new(map, fn {key, entry} -> {key, logged_value(value, entry)} end)

  defp logged_nested(_type, value), do: measured(value)

  # The mark names itself, since `%{"size" => 1}` may be what a call sent.
  @unkept "not_kept_bytes"

  # A value of another shape is as long as its JSON text.
  defp measured(value) do
    text = if is_binary(value), do: value, else: Prima.Json.safe_encode(value)
    %{@unkept => byte_size(text)}
  end

  @doc """
  What a log did not keep at `logged`, a place in what it holds: the
  length in bytes, with what else stands there (a whole call's lineage),
  or `:error` where it kept what was sent.
  """
  @spec unkept(term()) :: {:ok, non_neg_integer(), map()} | :error
  def unkept(%{@unkept => bytes} = logged) when is_integer(bytes),
    do: {:ok, bytes, Map.delete(logged, @unkept)}

  def unkept(_kept), do: :error

  @doc """
  Whether `answer`, one of `entries` as the wire carries it, holds words
  from outside: anything but null or false at a position declared
  `outside: true`, at any depth. One that no entry accepts may hold
  anything, so it does.
  """
  @spec outside?([t()], term()) :: boolean()
  def outside?(entries, answer) when is_list(entries) do
    with {:ok, json} <- Prima.Json.encode(answer),
         answer = Jason.decode!(json),
         [_ | _] = accepting <- Enum.filter(entries, &is_nil(check(&1, answer))) do
      Enum.any?(accepting, &holds_outside?(&1, answer))
    else
      _of_no_entry -> true
    end
  end

  defp holds_outside?(_arg, none) when none in [nil, false], do: false
  defp holds_outside?(%{outside: true}, _held), do: true

  defp holds_outside?(%{type: {:record, fields}}, record),
    do: Enum.any?(fields, &holds_outside?(&1, record[&1.name]))

  defp holds_outside?(%{type: {:array, item}}, list),
    do: Enum.any?(list, &holds_outside?(item, &1))

  defp holds_outside?(%{type: {:map, item}}, map),
    do: Enum.any?(map, fn {_key, value} -> holds_outside?(item, value) end)

  defp holds_outside?(_arg, _value), do: false

  @doc "Validate a closed object and normalize declared integers, or return a safe error."
  @spec cast([t()], term()) :: {:ok, map()} | {:error, String.t()}
  def cast(args, input) do
    case cast_record(args, input, "") do
      {:ok, values} -> {:ok, normalize_record(args, values)}
      error -> error
    end
  end

  defp normalize_record(args, values) do
    Enum.reduce(args, values, fn arg, values ->
      case Map.fetch(values, arg.name) do
        {:ok, value} -> Map.put(values, arg.name, normalize_value(arg, value))
        :error -> values
      end
    end)
  end

  defp normalize_value(_arg, nil), do: nil
  defp normalize_value(%{type: :integer}, value) when is_float(value), do: trunc(value)
  defp normalize_value(%{type: {:record, fields}}, value), do: normalize_record(fields, value)

  defp normalize_value(%{type: {:array, item}}, value),
    do: Enum.map(value, &normalize_value(item, &1))

  defp normalize_value(%{type: {:map, item}}, value),
    do: Map.new(value, fn {key, value} -> {key, normalize_value(item, value)} end)

  defp normalize_value(_arg, value), do: value

  @doc "The closed object schema derived from these declarations."
  @spec schema([t()]) :: map()
  def schema(args) do
    validate_fields!(args)

    %{
      "type" => "object",
      "properties" => Map.new(args, &{&1.name, value_schema(&1)}),
      "required" => for(arg <- args, arg.required, do: arg.name),
      "additionalProperties" => false
    }
  end

  @doc "The schema of one value, including its recursive constraints."
  @spec value_schema(t()) :: map()
  def value_schema(%__MODULE__{} = arg) do
    schema = type_schema(arg.type)

    schema =
      if arg.nullable and Map.has_key?(schema, "type"),
        do: Map.update!(schema, "type", &[&1, "null"]),
        else: schema

    schema
    |> present("description", arg.description)
    |> present("enum", enum_values(arg))
    |> present("pattern", arg.pattern)
    |> put_bounds(arg)
    |> then(fn schema ->
      if arg.default == :unset, do: schema, else: Map.put(schema, "default", arg.default)
    end)
  end

  defp type_schema(type) when type in [:string, :integer, :number, :boolean],
    do: %{"type" => Atom.to_string(type)}

  defp type_schema(:json), do: %{}
  defp type_schema({:array, item}), do: %{"type" => "array", "items" => value_schema(item)}
  defp type_schema({:record, fields}), do: schema(fields)

  defp type_schema({:map, item}),
    do: %{"type" => "object", "additionalProperties" => value_schema(item)}

  defp enum_values(%{enum: nil}), do: nil
  defp enum_values(%{enum: values, nullable: true}), do: Enum.uniq(values ++ [nil])
  defp enum_values(%{enum: values}), do: values

  defp put_bounds(schema, %{type: type, min: min, max: max}) do
    {low, high} =
      case type do
        :string -> {"minLength", "maxLength"}
        {:array, _} -> {"minItems", "maxItems"}
        {object, _} when object in [:record, :map] -> {"minProperties", "maxProperties"}
        _ -> {"minimum", "maximum"}
      end

    schema |> present(low, min) |> present(high, max)
  end

  defp present(map, _key, nil), do: map
  defp present(map, key, value), do: Map.put(map, key, value)

  @doc """
  Why `value` is not what `arg` declares, or nil when it is: the value
  check the cast runs, its path `answer`. Unlike `cast/2` it holds a value
  of any type, and normalizes nothing.
  """
  @spec check(t(), term()) :: String.t() | nil
  def check(%__MODULE__{} = arg, value), do: value_error(arg, value, "answer")

  defp cast_record(args, input, parent) when is_map(input) do
    names = Enum.map(args, & &1.name)
    unknown = Map.keys(input) -- names

    if unknown != [] do
      {:error, "Unknown field: " <> field(parent, bounded_key(hd(unknown)))}
    else
      Enum.reduce_while(args, {:ok, input}, fn arg, result ->
        path = field(parent, arg.name)

        error =
          case Map.fetch(input, arg.name) do
            :error -> if arg.required, do: "Missing required field: #{path}"
            {:ok, value} -> value_error(arg, value, path)
          end

        if error, do: {:halt, {:error, error}}, else: {:cont, result}
      end)
    end
  end

  defp cast_record(_args, _input, path),
    do: {:error, "Field '#{path_name(path)}' must be an object"}

  defp value_error(arg, value, path) do
    type_error(arg, value, path) || enum_error(arg, value, path) || bounds_error(arg, value, path) ||
      pattern_error(arg, value, path)
  end

  defp type_error(%{nullable: true}, nil, _path), do: nil

  defp type_error(%{type: :string}, value, path),
    do: unless(is_binary(value) and String.valid?(value), do: "Field '#{path}' must be a string")

  defp type_error(%{type: :integer}, value, path),
    do: unless(integer_value?(value), do: "Field '#{path}' must be an integer")

  defp type_error(%{type: :number}, value, path),
    do: unless(is_number(value), do: "Field '#{path}' must be a number")

  defp type_error(%{type: :boolean}, value, path),
    do: unless(is_boolean(value), do: "Field '#{path}' must be a boolean")

  defp type_error(%{type: :json}, value, path),
    do: unless(json?(value), do: "Field '#{path}' must contain JSON values")

  defp type_error(%{type: {:array, item}}, value, path) when is_list(value) do
    value
    |> Enum.with_index()
    |> Enum.find_value(fn {value, index} -> value_error(item, value, "#{path}[#{index}]") end)
  end

  defp type_error(%{type: {:array, _}}, _value, path), do: "Field '#{path}' must be an array"

  defp type_error(%{type: {:record, fields}}, value, path) do
    case cast_record(fields, value, path) do
      {:ok, _} -> nil
      {:error, error} -> error
    end
  end

  defp type_error(%{type: {:map, item}}, value, path) when is_map(value) do
    if Enum.all?(Map.keys(value), &(is_binary(&1) and String.valid?(&1))) do
      Enum.find_value(value, fn {key, value} ->
        value_error(item, value, field(path, bounded_key(key)))
      end)
    else
      "Field '#{path}' must have string keys"
    end
  end

  defp type_error(%{type: {:map, _}}, _value, path), do: "Field '#{path}' must be an object"

  defp enum_error(%{nullable: true}, nil, _path), do: nil
  defp enum_error(%{enum: nil}, _value, _path), do: nil

  defp enum_error(%{enum: values}, value, path),
    do: unless(Enum.any?(values, &(&1 == value)), do: "Field '#{path}' is not an allowed value")

  defp bounds_error(_arg, nil, _path), do: nil

  defp bounds_error(%{min: min, max: max}, value, path) do
    size =
      cond do
        is_number(value) -> value
        is_binary(value) -> length(String.codepoints(value))
        is_list(value) -> length(value)
        is_map(value) -> map_size(value)
        true -> nil
      end

    cond do
      min != nil and size < min -> "Field '#{path}' must be at least #{min}"
      max != nil and size > max -> "Field '#{path}' #{over(value, max)}"
      true -> nil
    end
  end

  defp over(value, max) when is_list(value), do: "has too many items: give at most #{max}"
  defp over(_value, max), do: "must be at most #{max}"

  defp pattern_error(%{pattern: nil}, _value, _path), do: nil

  defp pattern_error(%{pattern: pattern}, value, path) when is_binary(value),
    do:
      unless(Regex.match?(Regex.compile!(pattern), value),
        do: "Field '#{path}' does not match the required pattern"
      )

  defp pattern_error(_arg, _value, _path), do: nil

  defp integer_value?(value) when is_integer(value), do: true
  defp integer_value?(value) when is_float(value), do: value == trunc(value)
  defp integer_value?(_value), do: false

  defp json?(value) when is_nil(value) or is_boolean(value) or is_number(value), do: true
  defp json?(value) when is_binary(value), do: String.valid?(value)
  defp json?(value) when is_list(value), do: Enum.all?(value, &json?/1)

  defp json?(value) when is_map(value),
    do:
      Enum.all?(value, fn {key, value} ->
        is_binary(key) and String.valid?(key) and json?(value)
      end)

  defp json?(_), do: false

  defp field("", name), do: name
  defp field(parent, name), do: parent <> "." <> name
  defp path_name(""), do: "arguments"
  defp path_name(path), do: path
  defp bounded_key(key) when is_binary(key), do: String.slice(key, 0, 128)
  defp bounded_key(_key), do: "<non-string key>"

  defp validate_fields!(fields) when is_list(fields) do
    names =
      Enum.map(fields, fn %__MODULE__{} = arg ->
        validate_declaration!(arg)
        arg.name
      end)

    unless Enum.all?(names, &(is_binary(&1) and &1 != "")) and
             length(names) == length(Enum.uniq(names)),
           do: raise(ArgumentError, "record fields must have unique non-empty names")

    :ok
  end

  defp validate_declaration!(%__MODULE__{} = arg) do
    unless (is_nil(arg.name) or (is_binary(arg.name) and arg.name != "")) and
             is_boolean(arg.required) and is_boolean(arg.nullable) and is_boolean(arg.outside) and
             arg.bulk in [true, false, :literal],
           do: raise(ArgumentError, "invalid argument declaration")

    if arg.bulk != false and arg.type != :string,
      do: raise(ArgumentError, "only a string argument carries bulk content")

    unless is_nil(arg.description) or is_binary(arg.description),
      do: raise(ArgumentError, "description must be a string")

    validate_type!(arg.type)

    if arg.enum != nil and (not is_list(arg.enum) or arg.enum == []),
      do: raise(ArgumentError, "enum must be non-empty")

    if arg.enum != nil and not Enum.all?(arg.enum, &json?/1),
      do: raise(ArgumentError, "enum values must be JSON")

    if arg.default != :unset and not json?(arg.default),
      do: raise(ArgumentError, "default must be JSON")

    for bound <- [arg.min, arg.max], bound != nil do
      unless is_number(bound), do: raise(ArgumentError, "bounds must be numeric")

      if arg.type not in [:integer, :number] and (not is_integer(bound) or bound < 0),
        do: raise(ArgumentError, "size bounds must be non-negative integers")

      if arg.type in [:boolean, :json], do: raise(ArgumentError, "this type has no bounds")
    end

    if arg.min != nil and arg.max != nil and arg.min > arg.max,
      do: raise(ArgumentError, "minimum exceeds maximum")

    if arg.pattern != nil do
      unless arg.type == :string and is_binary(arg.pattern),
        do: raise(ArgumentError, "patterns require a string argument")

      case Regex.compile(arg.pattern) do
        {:ok, _} -> :ok
        {:error, _} -> raise ArgumentError, "invalid argument pattern"
      end
    end

    if arg.enum != nil do
      for value <- arg.enum do
        if value_error(%{arg | enum: nil}, value, arg.name || "value"),
          do: raise(ArgumentError, "enum value violates its argument declaration")
      end
    end

    if arg.default != :unset and value_error(arg, arg.default, arg.name || "value"),
      do: raise(ArgumentError, "default violates its argument declaration")

    if arg.default != :unset and normalize_value(arg, arg.default) !== arg.default,
      do: raise(ArgumentError, "integer defaults must use integer representation")

    :ok
  end

  defp validate_type!(type) when type in [:string, :integer, :number, :boolean, :json], do: :ok

  defp validate_type!({kind, %__MODULE__{} = item}) when kind in [:array, :map],
    do: validate_declaration!(item)

  defp validate_type!({:record, fields}), do: validate_fields!(fields)
  defp validate_type!(_), do: raise(ArgumentError, "unknown argument type")
end
