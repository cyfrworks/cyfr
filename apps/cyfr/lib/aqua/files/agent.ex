# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Files.Agent do
  @moduledoc """
  The Aqua agent file format and the tree's roster: the soul at
  `aqua/aqua.md` and one frontmatter-markdown file per crew member under
  `aqua/crew/`, served through the seed overlay like every other aqua
  path, so an unedited file tracks the shipped seed and an edited one
  shadows only itself.

  The format is deliberately portable — the shape Claude Code speaks for
  its subagents (`.claude/agents/*.md`): YAML frontmatter carrying the
  metadata, and on the soul alone its prompt as the markdown body. A crew
  member has no prompt: CYFR briefs every member (`Aqua.Prompt`), the
  job it is handed says what to do, and how a kind of job is done is a
  scroll, so a crew file is its frontmatter and nothing else. Which file
  is the soul and which is a crew member is the tree's to say
  (`Aqua.Files.Path`), never the frontmatter's; the wire `type` is
  `"soul"` or `"crew"` accordingly.

      ---
      title: Explorer
      description: Deep web research — several searches, cross-checked
      avoid: Changing the athanor's files or entries
      brain_ref: r:local.openrouter
      model: google/gemini-2.5-pro
      options:
        effort: high
      avatar:
        palette: "#a7a6a3"
        hat: "mine:crown"
      ---

  A crew member's keys: `title`; `description`, what the member is good
  at, which the soul reads when it hands a job; `avoid`, what to hand it
  never; the brain its turns run on, named once, as a reagent at its name
  (`brain_ref`) or as a program (`program`, the name of the athanor's
  program it runs in, one whose talk is brain, unique in the athanor, so
  a shipped file names the same row in every athanor), and `model`, the
  model it asks for (for a program, one its harness lists); `options`,
  the brain options its every request sets (a flat map of strings, integers and
  booleans, which the brain's `describe` declares; for a program, its
  `effort`, one of those its model takes, and its `access`, one of the
  access choices the program's driver lists,
  `Aqua.Models.program_listing/2`); `avatar`, what it wears where it is
  shown (`Aqua.Avatar`), a flat map of text that no turn reads, so one
  that cannot be read is none and refuses nothing; and `disabled: true`,
  how a shipped member is taken out of the crew (shipped files revert,
  they don't delete).

  The soul is a seat, not a brain: its file holds its `title`, its
  prompt, `tools`, the tools it and every crew member are offered (each
  `tool.action`, `native_search` or `server:tool`, one action an entry:
  there is no wildcard, every action of a tool is listed by name; an
  absent list offers nothing), `tools_mode` (`automatic`, the default
  when absent, or `manual`, where every tool call asks its person first,
  `Aqua.Loop.Policy`; read as each call runs, `tools_mode/1`, where an edit
  of `tools` holds from the next turn), `disabled`, and `member`, the name of the
  crew member that holds it, whose brain, model and options the soul
  runs with (`resolve/4`, `seated/2`), but in a thread given a
  member of its own, which holds it there. A soul file that names a brain, a
  model or options of its own is refused
  (`:seat_has_brain`), with the sentence `Prima.AgentRef.seat_has_brain/0`
  says, and so is a `member` that is not text (`{:member_invalid,
  value}`). A seat that names no member, a name no crew member can have
  (`member_name?/1`), or a member that is gone, disabled or refused,
  still resolves, with no brain and its holder's state, which a turn
  refuses with its sentence and the Aqua page says (`Prima.Refusal`).
  The member that holds the seat is still a crew member under its own
  name, in threads of its own, and gains no power to hand out work
  (`Aqua.Runner.Admission.request/4`); on a program row, the soul's
  threads and the member's each keep their own session in that row's
  one folder.

  A crew member is offered the soul's tools (`under_soul/2`) on every
  job, under the soul's `tools_mode`, so a `tools` list in a crew file refuses the file, and so does anything below a crew file's frontmatter
  (`:crew_has_no_prompt`), with the sentence `prompt_refused/1` says:
  nothing runs a prompt CYFR no longer shows. A file that still holds the
  retired `tool_policy` is refused, soul or crew (`:tool_policy_retired`),
  with the sentence `Prima.AgentRef.tool_policy_retired/0` says.

  The frontmatter grammar is restricted on purpose: string and boolean
  scalars, one list of strings (`tools`) and one flat map (`options`) —
  enough for portability, small enough that `serialize/1` can emit it
  byte-stably. The list's grammar is the one rule the file parser and the
  `aqua` tool door both apply (`check_tools/1`), so an entry the runtime
  would otherwise have to reinterpret never lands.
  `parse_frontmatter/1` is shared with the scrolls (`SKILL.md` files of the
  packs under `aqua/scrolls/` follow the open Agent Skills convention: `name` +
  `description` frontmatter, instructions as the body).
  """

  alias Aqua.Files.Path, as: AquaPath
  alias Sanctum.Context

  @type option_value :: String.t() | integer() | boolean()

  @type t :: %{
          name: String.t(),
          title: String.t(),
          description: String.t(),
          avoid: String.t(),
          disabled: boolean(),
          brain_ref: String.t() | nil,
          program: String.t() | nil,
          model: String.t() | nil,
          options: %{String.t() => option_value()},
          avatar: Aqua.Avatar.avatar() | nil,
          tools: [String.t()],
          tools_mode: :automatic | :manual,
          prompt: String.t() | nil,
          member: String.t() | nil,
          of_thread: boolean(),
          holder: holder() | nil
        }

  @typedoc """
  Who a resolved soul runs on (`seated/2`): the crew member its file, or
  its thread (`of_thread`), names, by name and title, and how that member stands — `:held` when it
  supplies the soul's brain, `:none` when the file names no one,
  `:invalid` when the name is one no crew member can have
  (`member_name?/1`), `:missing` when no crew file has that name,
  `:disabled` when the member is out of the crew, `:refused` when its
  file does not parse. Nil on a crew member and on a soul as it is parsed.
  """
  @type holder :: %{
          name: String.t() | nil,
          title: String.t() | nil,
          state: :held | :none | :invalid | :missing | :disabled | :refused
        }

  # What a member's file says of its brain, which the soul's never does:
  # the soul runs on the brain of the member it names.
  @brain_keys ~w(brain_ref program model options)

  # ---------------------------------------------------------------------------
  # Format
  # ---------------------------------------------------------------------------

  @doc """
  Parse one agent file as it is written. The name comes from the filename
  (`<name>.md`), never from the frontmatter — the tree is the roster. A
  `tool_policy` in any file (`:tool_policy_retired`), a brain, model or
  options in the soul's file (`:seat_has_brain`), a soul's `member` that
  is not text (`{:member_invalid, value}`), a `tools`
  list outside the grammar (`check_tools/1`), a soul's `tools_mode` that
  is neither `automatic` nor `manual` (`{:tools_mode_invalid, value}`), a `tools` list in a crew
  member's file (`:crew_has_no_tools`), anything below a crew member's
  frontmatter (`:crew_has_no_prompt`), `options` that are not a flat map
  of strings, integers and booleans (`:options_invalid`), or a brain
  named both as a reagent and as a program (`:reagent_and_program`,
  `check_brain/1`) refuse the whole file with its typed reason rather
  than parsing to something the runtime would have to guess at.

  A crew member parsed here is offered nothing; what it is offered is the
  soul's list (`resolve/4`, `under_soul/2`); a soul parsed here has no
  brain and no holder, which `resolve/4` gives it (`seated/2`). The list
  is kept sorted and without repeats, so a file's tools have one form.
  The soul's body is its prompt; a crew member's `prompt` is nil.
  """
  @spec parse(String.t(), binary()) :: {:ok, t()} | {:error, term()}
  def parse(name, binary) when is_binary(name) and is_binary(binary) do
    with {:ok, meta, body} <- parse_frontmatter(binary),
         :ok <- not_retired(meta),
         :ok <- no_seat_brain(name, meta),
         {:ok, member} <- member_of(name, meta),
         {:ok, tools} <- tools_of(name, meta),
         {:ok, tools_mode} <- tools_mode_of(name, meta),
         {:ok, options} <- options_of(meta["options"]),
         {:ok, prompt} <- prompt_of(name, body),
         agent = %{
           name: name,
           title: string_or(meta["title"], name),
           description: string_or(meta["description"], ""),
           avoid: string_or(meta["avoid"], ""),
           disabled: meta["disabled"] == true,
           brain_ref: blank_to_nil(meta["brain_ref"]),
           program: blank_to_nil(meta["program"]),
           model: blank_to_nil(meta["model"]),
           options: options,
           avatar: avatar_of(name, meta["avatar"]),
           tools: tools,
           tools_mode: tools_mode,
           prompt: prompt,
           member: member,
           of_thread: false,
           holder: nil
         },
         :ok <- check_brain(agent) do
      {:ok, agent}
    end
  end

  @doc """
  Whether `agent` names its brain at most once: a reagent
  (`brain_ref`) or a program (`program`), never both. The one rule the
  file parser and the `aqua` tool door both apply, so no write lands a
  file that would not parse back.
  """
  @spec check_brain(map()) :: :ok | {:error, :reagent_and_program}
  def check_brain(agent) when is_map(agent) do
    if named?(Map.get(agent, :brain_ref)) and named?(Map.get(agent, :program)),
      do: {:error, :reagent_and_program},
      else: :ok
  end

  defp named?(value), do: is_binary(value) and value != ""

  @doc """
  An agent file as it runs: parsed (`parse/2`), a crew member put under
  the soul the tree holds now (`under_soul/2`), and the soul seated on
  the crew member its bytes name, read from the tree now (`seated/2`).
  The one read every runtime view of an agent's bytes goes through — the
  roster, the index's capability digest and a turn's pinned revision
  alike — so a crew member's capability always names the tools it is
  offered, and the soul's the brain it runs on. A turn pins the soul's
  bytes, so the member they name is the one it runs on, in recovery too,
  and a member chosen later runs the next turn; that member's file is
  read as it stands, as the soul's tools are for a crew member, and a
  brain or options moved since the turn started moves the digest the
  turn checks.

  `member` is the crew member the soul's thread names
  (`Aqua.Tape.thread_member/2`, and from a turn's start the one its
  options pin), which holds the soul there in place of the one its bytes
  name; nil for a thread that names none.
  """
  @spec resolve(Context.t(), String.t(), binary(), String.t() | nil) ::
          {:ok, t()} | {:error, term()}
  def resolve(%Context{} = ctx, name, binary, member \\ nil)
      when is_binary(name) and is_binary(binary) do
    with {:ok, agent} <- parse(name, binary) do
      if AquaPath.soul?(name) do
        agent = if member, do: %{agent | member: member, of_thread: true}, else: agent

        with {:ok, holder} <- holder_read(ctx, agent.member), do: {:ok, seated(agent, holder)}
      else
        with {:ok, tools} <- soul_tools(ctx), do: {:ok, under_soul(agent, tools)}
      end
    end
  end

  @doc """
  The soul seated on its member, as `holder` read it: `{:ok, member}`, the
  member's file parsed, or `:none`, `:invalid`, `:missing` or
  `{:refused, reason}`. A
  member in the crew gives the soul its brain (a reagent or a program),
  model and options. Anything else leaves the soul with no brain, and
  says why in its `holder` (`t:holder/0`). The soul keeps its own title, prompt and tools.
  Pure, so the seed's soul and an athanor's resolve alike.
  """
  @spec seated(t(), {:ok, t()} | :none | :invalid | :missing | {:refused, term()}) :: t()
  def seated(%{name: name} = soul, holder) do
    true = AquaPath.soul?(name)
    unheld = %{soul | brain_ref: nil, program: nil, model: nil, options: %{}}

    case holder do
      {:ok, %{disabled: false} = member} ->
        %{
          soul
          | brain_ref: member.brain_ref,
            program: member.program,
            model: member.model,
            options: member.options,
            holder: %{name: member.name, title: member.title, state: :held}
        }

      {:ok, %{disabled: true} = member} ->
        %{unheld | holder: %{name: member.name, title: member.title, state: :disabled}}

      :none ->
        %{unheld | holder: %{name: nil, title: nil, state: :none}}

      :invalid ->
        %{unheld | holder: %{name: soul.member, title: nil, state: :invalid}}

      :missing ->
        %{unheld | holder: %{name: soul.member, title: nil, state: :missing}}

      {:refused, _reason} ->
        %{unheld | holder: %{name: soul.member, title: nil, state: :refused}}
    end
  end

  @doc """
  Whether `name` can be the crew member the soul runs on: a crew file's
  name, never the soul's own.
  """
  @spec member_name?(term()) :: boolean()
  def member_name?(name), do: AquaPath.valid_name?(name) and not AquaPath.soul?(name)

  # The member a soul names, as the tree holds it now: a name no crew
  # member can have is never read as a path, and a store that cannot
  # answer is the soul's refusal, never a seat with no holder.
  defp holder_read(_ctx, nil), do: {:ok, :none}

  defp holder_read(ctx, member) do
    if member_name?(member), do: member_read(ctx, member), else: {:ok, :invalid}
  end

  @doc """
  The crew member `member` (`member_name?/1`) as the tree holds it now:
  its file parsed, `:missing`, or `{:refused, reason}` for one whose file
  is refused; an error only where the store cannot answer.
  """
  @spec member_read(Context.t(), String.t()) ::
          {:ok, {:ok, t()} | :missing | {:refused, term()}} | {:error, term()}
  def member_read(%Context{} = ctx, member) do
    case Arca.get(Sanctum.Context.actor(ctx), AquaPath.agent_file(member)) do
      {:ok, bytes} ->
        case parse(member, bytes) do
          {:ok, parsed} -> {:ok, {:ok, parsed}}
          {:error, reason} -> {:ok, {:refused, reason}}
        end

      {:error, :not_found} ->
        {:ok, :missing}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  A crew member under the soul's tools: every member is offered the
  soul's whole list on every job. The soul itself is answered as it is.
  """
  @spec under_soul(t(), [String.t()]) :: t()
  def under_soul(%{name: name} = agent, soul_tools) when is_list(soul_tools) do
    if AquaPath.soul?(name), do: agent, else: %{agent | tools: soul_tools}
  end

  @doc """
  The soul's `tools_mode` as the tree holds it now, for every turn, Aqua's
  or a crew member's: the read a call's decision makes as it runs
  (`Aqua.Loop`). A soul that is not there, does not parse or cannot be read
  is `:manual`, so a call then asks and never runs unasked.
  """
  @spec tools_mode(Context.t()) :: :automatic | :manual
  def tools_mode(%Context{} = ctx) do
    with {:ok, bytes} <- Arca.get(Sanctum.Context.actor(ctx), AquaPath.soul_file()),
         {:ok, soul} <- parse(AquaPath.soul_name(), bytes) do
      soul.tools_mode
    else
      _unread -> :manual
    end
  end

  # The soul's tools as the tree holds them now; an athanor
  # with no soul, a soul set aside or one that does not parse offers its
  # crew none, as `list/1` does. A store that cannot answer is its refusal.
  defp soul_tools(ctx) do
    case Arca.get(Sanctum.Context.actor(ctx), AquaPath.soul_file()) do
      {:ok, bytes} ->
        case parse(AquaPath.soul_name(), bytes) do
          {:ok, %{disabled: false} = soul} -> {:ok, soul.tools}
          _set_aside_or_unparsed -> {:ok, []}
        end

      {:error, :not_found} ->
        {:ok, []}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Serialize an agent back to its file — the inverse of `parse/2`. A crew
  member's file carries no tools, no member and no body, whatever the
  agent map holds; the soul's carries its title, its member, its tools,
  their mode when it is `manual`, and its prompt, and no brain of its own.
  """
  @spec serialize(t()) :: binary()
  def serialize(%{name: name} = agent) do
    soul? = AquaPath.soul?(name)

    fields =
      if soul? do
        [
          {"title", agent.title},
          {"description", blank_to_nil(agent.description)},
          {"member", Map.get(agent, :member)},
          {"tools_mode", if(Map.get(agent, :tools_mode) == :manual, do: "manual")},
          {"disabled", if(agent.disabled, do: true)}
        ]
      else
        [
          {"title", agent.title},
          {"description", blank_to_nil(agent.description)},
          {"avoid", blank_to_nil(Map.get(agent, :avoid))},
          {"brain_ref", agent.brain_ref},
          {"program", Map.get(agent, :program)},
          {"model", agent.model},
          {"disabled", if(agent.disabled, do: true)}
        ]
      end
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Enum.map(fn {k, v} -> "#{k}: #{scalar(v)}\n" end)

    options = if soul?, do: [], else: pairs("options", Map.get(agent, :options))
    avatar = if soul?, do: [], else: pairs("avatar", Map.get(agent, :avatar))

    tools =
      case if(AquaPath.soul?(name), do: canonical(Map.get(agent, :tools) || []), else: []) do
        [] -> []
        names -> ["tools:\n" | Enum.map(names, &"  - #{key(&1)}\n")]
      end

    body =
      if AquaPath.soul?(name),
        do: ["\n", String.trim_trailing(agent.prompt || ""), "\n"],
        else: []

    IO.iodata_to_binary(["---\n", fields, options, avatar, tools, "---\n", body])
  end

  @doc """
  A crew member's file with `avatar` in place of the one it holds and every
  other byte as it was, nil taking it out: an edit of the face alone,
  which moves nothing a turn reads. The file must parse, and does after.
  A file whose own `avatar` stands in a form this does not find is written
  whole instead (`serialize/1`).
  """
  @spec with_avatar(t(), binary(), Aqua.Avatar.avatar() | nil) :: binary()
  def with_avatar(%{name: name} = agent, bytes, avatar) do
    whole = %{agent | avatar: avatar}
    "---\n" <> rest = bytes
    [yaml, body] = String.split(rest, "\n---\n", parts: 2)

    # The key's own line and the lines under it, to the next key's.
    kept = Regex.replace(~r/^avatar[ \t]*:.*\n(?:[ \t]+.*\n|[ \t]*\n)*/m, yaml <> "\n", "")
    edited = IO.iodata_to_binary(["---\n", kept, pairs("avatar", avatar), "---\n", body])

    if parse(name, edited) == {:ok, whole}, do: edited, else: serialize(whole)
  end

  @doc """
  The sentence a person reads where a crew member's file is refused for
  holding instructions below its frontmatter (`:crew_has_no_prompt`): on
  the Aqua page in place of the member's card, and where the `aqua` tool
  reads or edits that member. It names the file and says how to keep the
  instructions: as a scroll, which any member is handed by name.
  """
  @spec prompt_refused(String.t()) :: String.t()
  def prompt_refused(name) when is_binary(name),
    do:
      "#{name} can't take a job: aqua/crew/#{name}.md still holds instructions below its " <>
        "header, and a crew member has none now. Keep what you want of them as a new " <>
        "scroll under Scrolls, in Tool Permissions on Aqua's page, which Aqua names in the jobs it hands out, " <>
        "then in Files delete everything after the header's closing `---`. Nothing else " <>
        "in the file needs to change."

  @doc """
  Split a frontmatter-markdown binary into `{:ok, meta, body}`. Shared by
  agent files and `SKILL.md` — any file that opens with a `---` fence.
  """
  @spec parse_frontmatter(binary()) :: {:ok, map(), String.t()} | {:error, term()}
  def parse_frontmatter("---\n" <> rest) do
    case String.split(rest, "\n---\n", parts: 2) do
      [yaml, body] ->
        # Leading/trailing newlines are framing, not content — normalizing
        # them keeps parse/serialize a stable round-trip.
        body = body |> String.trim_leading("\n") |> String.trim_trailing("\n")

        case YamlElixir.read_from_string(yaml) do
          {:ok, meta} when is_map(meta) -> {:ok, meta, body}
          {:ok, nil} -> {:ok, %{}, body}
          {:ok, _other} -> {:error, :frontmatter_not_a_map}
          {:error, reason} -> {:error, {:frontmatter_invalid, reason}}
        end

      _ ->
        {:error, :frontmatter_unterminated}
    end
  end

  def parse_frontmatter(_binary), do: {:error, :frontmatter_missing}

  # ---------------------------------------------------------------------------
  # Roster
  # ---------------------------------------------------------------------------

  @doc """
  The soul and every crew member under `aqua/` — the overlay union, so
  shipped and athanor-made members list alike, each crew member under the
  soul's tools (`under_soul/2`). Disabled agents are included (flagged);
  the callers that build a surface drop them. A file that fails to parse
  is skipped with its error in the second element — one broken member
  must not take the roster down; a soul that fails to parse offers the
  crew nothing. The soul comes first when the tree has one, then the
  crew by name.
  """
  @spec list(Context.t()) :: {:ok, [t()], [{String.t(), term()}]} | {:error, term()}
  def list(%Context{} = ctx) do
    case Arca.list_typed(Sanctum.Context.actor(ctx), AquaPath.crew_root()) do
      {:ok, entries} ->
        {soul, errors} =
          case get(ctx, AquaPath.soul_name()) do
            {:ok, agent} -> {[agent], []}
            {:error, :not_found} -> {[], []}
            {:error, reason} -> {[], [{AquaPath.soul_name(), reason}]}
          end

        tools =
          case soul do
            [%{disabled: false, tools: tools}] -> tools
            _none_or_disabled -> []
          end

        {crew, errors} =
          entries
          |> Enum.filter(fn {file, kind} -> kind == :file and String.ends_with?(file, ".md") end)
          |> Enum.map(fn {file, _kind} -> String.trim_trailing(file, ".md") end)
          # The tree's grammar is the roster: a file whose name the path
          # grammar refuses is plain storage, never a crew member.
          |> Enum.filter(&AquaPath.valid_name?/1)
          |> Enum.reject(&AquaPath.soul?/1)
          |> Enum.reduce({[], errors}, fn name, {ok, errs} ->
            case read(ctx, name) do
              {:ok, member} -> {[under_soul(member, tools) | ok], errs}
              {:error, reason} -> {ok, [{name, reason} | errs]}
            end
          end)

        {:ok, soul ++ Enum.sort_by(crew, & &1.name), Enum.reverse(errors)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @soul_type "soul"
  @crew_type "crew"

  @doc """
  The `type` a soul carries on the wire — what the `aqua` tool's `list` and
  `get` answer and what every surface filters on. Spelled here once, so a
  reader that compares against the literal cannot drift from the writer.
  """
  @spec soul_type() :: String.t()
  def soul_type, do: @soul_type

  @doc "The `type` a crew member carries on the wire — see `soul_type/0`."
  @spec crew_type() :: String.t()
  def crew_type, do: @crew_type

  @doc """
  An agent's wire `type`, decided by the tree: the reserved name is the
  soul (`Aqua.Files.Path.soul?/1`), every other name a crew member.
  """
  @spec type_of(t()) :: String.t()
  def type_of(%{name: name}), do: type_of_name(name)

  defp type_of_name(name), do: if(AquaPath.soul?(name), do: @soul_type, else: @crew_type)

  @doc """
  The security-relevant subset of an agent, as a manifest: what it is
  (soul or crew), which brain (a reagent or a program row) and model run
  it with which options, its access among them, whether it is disabled
  and the tools it is offered (a crew member's are the soul's; the
  soul's brain and options are those of the crew member it runs on,
  `seated/2`,
  so they move its capability as the member's own move). The program is the
  name the file declares, never the row found by it now. Nothing else —
  not the prompt, the title, the description, what to avoid, the avatar or
  the name
  of the member the soul runs on, which change what the agent says or
  whose file it reads,
  and never what it may do, and not whether a call asks first, which is
  read as each call runs (`tools_mode/1`). Pure: the same agent projects to the same map, so
  a digest of it is the agent's capability revision.
  """
  @spec to_manifest(t()) :: map()
  def to_manifest(%{name: name} = agent) do
    # An unset brain or model, and no options, are absent, never a null:
    # the projection names what the agent declares, and its digest is
    # canonical JSON.
    options = Map.get(agent, :options) || %{}

    %{
      "name" => name,
      "type" => type_of(agent),
      "disabled" => agent.disabled == true,
      "tools" => Map.get(agent, :tools) || []
    }
    |> Prima.MapUtil.put_present("brain_ref", agent.brain_ref)
    |> Prima.MapUtil.put_present("program", Map.get(agent, :program))
    |> Prima.MapUtil.put_present("model", agent.model)
    |> Prima.MapUtil.put_present("options", if(options == %{}, do: nil, else: options))
  end

  @doc "The digest of `to_manifest/1`: the agent's capability revision."
  @spec capability_digest(t()) :: {:ok, String.t()} | {:error, term()}
  def capability_digest(agent), do: Prima.JCS.hash(to_manifest(agent))

  @doc """
  One agent by name — the soul or a crew member, whichever the name is —
  through the overlay union, as it runs (`resolve/4`).
  """
  @spec get(Context.t(), String.t()) :: {:ok, t()} | {:error, term()}
  def get(%Context{} = ctx, name) when is_binary(name) do
    with {:ok, binary} <- Arca.get(Sanctum.Context.actor(ctx), AquaPath.agent_file(name)) do
      resolve(ctx, name, binary)
    end
  end

  # One file as it is written, for a list that composes the crew itself.
  defp read(ctx, name) do
    with {:ok, binary} <- Arca.get(Sanctum.Context.actor(ctx), AquaPath.agent_file(name)) do
      parse(name, binary)
    end
  end

  # ---------------------------------------------------------------------------
  # Internals
  # ---------------------------------------------------------------------------

  # A file that still names the retired `tool_policy` is refused whole,
  # soul or crew: no reader of the old key remains to say what it meant.
  defp not_retired(meta) do
    if Map.has_key?(meta, "tool_policy"), do: {:error, :tool_policy_retired}, else: :ok
  end

  # The soul runs on its member's brain and names none of its own: a soul
  # file that still names one is refused whole, never read in part.
  defp no_seat_brain(name, meta) do
    if AquaPath.soul?(name) and Enum.any?(@brain_keys, &Map.has_key?(meta, &1)),
      do: {:error, :seat_has_brain},
      else: :ok
  end

  # The crew member the soul runs on, by its file's name, kept as written:
  # a name no crew member can have seats the soul on no one, said as
  # the Aqua page says it (`seated/2`), so the row that puts it right still
  # shows. A blank line names no one. Read on the soul alone.
  defp member_of(name, meta) do
    case {AquaPath.soul?(name), meta["member"]} do
      {false, _any} ->
        {:ok, nil}

      {true, blank} when blank in [nil, ""] ->
        {:ok, nil}

      {true, member} when is_binary(member) ->
        {:ok, member}

      {true, other} ->
        {:error, {:member_invalid, other}}
    end
  end

  # The soul's body is its prompt. A crew file is its frontmatter alone:
  # instructions left below it are refused, never run unseen.
  defp prompt_of(name, body) do
    cond do
      AquaPath.soul?(name) -> {:ok, body}
      String.trim(body) == "" -> {:ok, nil}
      true -> {:error, :crew_has_no_prompt}
    end
  end

  # The soul's tools ask first only when its file says `manual`; absent,
  # they run as the loop decides. Read on the soul alone: a crew member
  # runs under the soul's (`resolve/3`).
  defp tools_mode_of(name, meta) do
    case {AquaPath.soul?(name), meta["tools_mode"]} do
      {false, _any} -> {:ok, :automatic}
      {true, absent} when absent in [nil, "automatic"] -> {:ok, :automatic}
      {true, "manual"} -> {:ok, :manual}
      {true, other} -> {:error, {:tools_mode_invalid, other}}
    end
  end

  # The soul's tools are checked as written, an absent list offering
  # nothing; a crew member's file holds none.
  defp tools_of(name, meta) do
    case {AquaPath.soul?(name), Map.fetch(meta, "tools")} do
      {_soul?, :error} -> {:ok, []}
      {true, {:ok, nil}} -> {:ok, []}
      {true, {:ok, tools}} -> with :ok <- check_tools(tools), do: {:ok, canonical(tools)}
      {false, {:ok, _tools}} -> {:error, :crew_has_no_tools}
    end
  end

  @typedoc """
  Why a `tools` list is refused: not a list of strings, or an entry that
  is neither `tool.action`, `native_search` nor `server:tool` (a `*` in
  either name is no entry, and neither is a null).
  """
  @type tools_error :: :tools_not_a_list | {:tools_invalid_entry, term()}

  @doc """
  A `tools` list against the grammar the runtime reads: a list, every
  entry a string naming one action, `tool.action`, the bare
  `native_search` or an outside server's `server:tool`. The one rule the
  file parser and the `aqua` tool door both apply, so no write lands a
  list that would not parse back.
  """
  @spec check_tools(term()) :: :ok | {:error, tools_error()}
  def check_tools(tools) when is_list(tools) do
    case Enum.reject(tools, &valid_tool?/1) do
      [] -> :ok
      [entry | _rest] -> {:error, {:tools_invalid_entry, entry}}
    end
  end

  def check_tools(_tools), do: {:error, :tools_not_a_list}

  @doc "A `tools` list in its one form: sorted, without repeats."
  @spec canonical([String.t()]) :: [String.t()]
  def canonical(tools) when is_list(tools), do: tools |> Enum.uniq() |> Enum.sort()

  # A brain's options as the file holds them: a flat map of non-empty
  # names to strings, integers and booleans, the kinds `Prima.Model`
  # declares. Which names and values the brain takes is the brain's to
  # say, checked when a turn opens on it.
  defp options_of(nil), do: {:ok, %{}}

  defp options_of(options) when is_map(options) do
    if Enum.all?(options, fn {name, value} ->
         is_binary(name) and name != "" and
           (is_binary(value) or is_integer(value) or is_boolean(value))
       end),
       do: {:ok, options},
       else: {:error, :options_invalid}
  end

  defp options_of(_options), do: {:error, :options_invalid}

  # A crew member's avatar, by the rule its writer meets. The soul has
  # none: Aqua is drawn as herself.
  defp avatar_of(name, avatar) do
    with false <- AquaPath.soul?(name),
         {:ok, avatar} <- Aqua.Avatar.check(avatar) do
      avatar
    else
      _none -> nil
    end
  end

  defp string_or(value, _fallback) when is_binary(value) and value != "", do: value
  defp string_or(_value, fallback), do: fallback

  defp blank_to_nil(value) when is_binary(value) and value != "", do: value
  defp blank_to_nil(_), do: nil

  defp valid_tool?("native_search"), do: true

  # One action an entry: a `*` names none (the list has no wildcard).
  defp valid_tool?(name) when is_binary(name) do
    case {String.contains?(name, "*"), String.split(name, ":")} do
      {true, _colons} ->
        false

      {false, [server, tool]} ->
        server != "" and tool != "" and not String.contains?(server, ".")

      {false, [_no_server]} ->
        Prima.OperationName.parse(name) != :error

      _ ->
        false
    end
  end

  defp valid_tool?(_name), do: false

  # The restricted emission grammar: booleans bare; strings plain when a
  # YAML parser reads them back as themselves (`123` and `true` are not),
  # double-quoted (JSON-escaped, which YAML accepts) otherwise.
  defp scalar(true), do: "true"
  defp scalar(false), do: "false"

  defp scalar(value) when is_binary(value) do
    if value =~ ~r/\A[A-Za-z0-9][A-Za-z0-9 _.,:\/\-()]*\z/ and
         not String.contains?(value, ": ") and
         not String.ends_with?(value, " ") and itself?(value) do
      value
    else
      inspect(value)
    end
  end

  # A flat map under `name`, in key order; nothing for an empty one.
  defp pairs(name, map) do
    case Enum.sort(map || %{}) do
      [] -> []
      pairs -> [name, ":\n" | Enum.map(pairs, fn {k, v} -> "  #{key(k)}: #{option(v)}\n" end)]
    end
  end

  # An option's value keeps its kind through the round trip: an integer
  # or a boolean bare, a string always JSON-quoted, so "true" or "8"
  # written as a string is read back as one.
  defp option(value) when is_boolean(value) or is_integer(value), do: to_string(value)
  defp option(value) when is_binary(value), do: Jason.encode!(value)

  defp key(k) do
    if k =~ ~r/\A[A-Za-z0-9_.\-]+(\.\*)?\z/ and itself?(k), do: k, else: inspect(k)
  end

  defp itself?(plain), do: YamlElixir.read_from_string(plain) == {:ok, plain}
end
