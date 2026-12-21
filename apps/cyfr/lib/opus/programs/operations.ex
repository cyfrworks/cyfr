# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.Programs.Operations do
  @moduledoc """
  The `programs` tool: the programs CYFR runs on the backends service —
  create, update, delete, list, get, status, enable, disable, restart, test,
  refresh, open, reset_home, upgrade, sign_in, sign_in_code and, as a
  platform administrator, remove_disk.

  A program is one command and an env map whose credentials are vault
  templates (`Opus.Programs.Definition`), a row of `programs`, with how
  CYFR talks to it (`talk`), set when it is added and written by no
  update: `terminal`, its terminal and nothing more; `mcp`, CYFR speaking
  MCP over its session and offering its tools (`Opus.Programs.Mcp`);
  `brain`, a crew member's brain driving it (`Opus.Brain`); or `browser`,
  Aqua's browser (`Opus.Browser`). Its settings are columns of its row
  (`Opus.Programs.Definition.validate_row/1`): its home (`scratch`, or
  `kept`: the row's own folder, which survives its sessions and is
  retired with the row), a kept home's disk bound and the hosts it may
  reach (none named: every public host). No row names a memory bound: a
  config naming `memory_bytes` is refused. A program is refused when this
  server runs no programs controller (`Opus.Programs`). No operation turns
  a program into a connection (`Opus.ToolServers.Provider`) or a
  connection into a program.

  `open` starts any program's command, followed by the words the person
  typed, on a terminal as a session the server owns for the person
  (`Opus.Programs.start/3`), every later act on which reaches
  `Opus.Programs` directly under the same person's standing; `reset_home`
  empties a kept program's home under the same uid, and is refused
  `conflict` while the program starts in it or an earlier change of it
  has not finished; `upgrade` runs the program's own updater in a brain's
  row's folder, or its vendor's installer when the program is missing
  there (`Opus.Brain.update/3`), for the row the caller's page showed, by
  its id and epoch, and answers what it did and the versions before and
  after, or the driver's own sentence. `status` asks that row's program how
  it stands, its version and its account, by its own documented ways
  (`Opus.Brain.status/3`): it sends the program no message, so it spends
  nothing, and `list` says what the last one answered. `sign_in` starts the program's own login
  there (`Opus.Brain.sign_in/3`) and answers its page, `auth_link`, and
  its way, for a program whose login names one; `sign_in_code`
  hands the login the code the page showed, or none, and answers with what
  the program's own status, asked after the login's end, says of its account
  (`Opus.Brain.code/4`). The page and the code pass through to
  the caller and the login under names every log redacts
  (`Prima.Sanitizer`), and nothing keeps them. Each is a person's act:
  interactive, admin. `test` of a brain's row sends the program one short
  message (`Opus.Brain.check/3`) and answers `ready`, for a person at a
  screen alone: any other caller's is refused, saying so, and `list` and
  `get` say an enabled brain's program as its last check answered
  (`ready`, `check failed`, `not checked`), asking it nothing; `test` and
  `refresh` of an `mcp` program connect it again, and no other is tested
  or refreshed. A test whose program refused or did not answer is a
  refusal, in the program's own words: one signal says a probe failed,
  whoever asked. A `restart` raises the epoch whatever follows, and
  answers the epoch it moved to with its readiness apart: `status` ready,
  or error with the reason.

  `remove_disk` is a platform administrator's (`scope: :platform`): the
  removal of an archived person's disk, every kept folder of theirs and
  their `/work`, decided by `Opus.Programs.remove_disk/2` under the
  administrator's fresh confirmation, and answered in their words here.
  `removed` and `removing` are its results; a `conflict` and a refusal
  before anything was sent change nothing; and an answer that did not
  come is `uncertain`, never done and never failed.

  Every action but `list` is `permission: :admin`, because it reads or
  changes what the backends service runs and which stored credential rides
  along; the listing (names, talk, status and the vault entries a program
  reads) is open to any authenticated caller.

  `create` and `update` are also `consent: :interactive`: a definition
  binds vault entries to a command's env, which the backends service is
  handed whenever the program starts, so defining or changing one is a
  person's act in an interactive session, like `vault.create`. An admin
  API key operates saved programs — get, test, refresh, restart, enable,
  disable, delete — and defines none. No action is reachable from a
  running chain.

  A program's definition is also a sensitive change (`program_definition`
  in `Sanctum.Pairing`'s table), confirmed by the person whatever surface
  asks (`Sanctum.Consent.confirm_program_definition/2`): its add, a change
  that moves its definition (`Sanctum.ToolServerDigest.definition/1`) and
  its delete, which shows what goes (`removal_change/2`). An add's or a
  change's confirmation shows and binds the whole definition and the
  row it changes, its id and epoch (`definition_change/3`), so one given
  for `TOKEN=vault:personal` does not admit `TOKEN=vault:work`, and the
  write carries that id and epoch into the storage transaction, which
  refuses another row or a row written since. A re-save that moves
  nothing asks nothing. Enabling and disabling ask nothing.

  `create` and `update` refuse a definition whose env names no active
  disclosed vault entry, reading the entries' metadata and unsealing
  nothing; the refusal names the variable, never the entry.

  The programs and connections one athanor may hold together is the
  platform setting `max_external_servers_per_athanor` (0 is no ceiling),
  read at each create and handed to `Arca.ProgramStorage.insert/2`, which
  counts both tables and inserts in one transaction under the athanor's
  row lock.

  Every write raises the row's epoch, but an enable of an enabled program
  or a disable of a disabled one, which changes nothing and answers
  `changed: false`. `update` names the epoch it read and is refused when
  the row has moved on; its `hosts`, `tool_patterns` and `home_max_bytes`
  left out keep what stands, and named null are the default; its answer's
  `widened` names what it opened that the row held closed (every tool,
  every public host, no bound). A write that changes what runs — update,
  delete, disable, restart — stops the program's MCP client, which
  releases the program on the backends service; the next use starts it
  again at the new epoch. A disable ends the program's sessions, asking
  its own terminals each within a bound, and answers those it ended and,
  apart, those that did not confirm their end in time. A deleted
  program's sessions end and its kept home is retired, which its
  confirmation lists as what goes, from the row it removes. `update`,
  `delete` and `reset_home` that name the row's id act on that row alone.
  Each write publishes `Cyfr.Bus.ProgramRows` `:changed`, the stream
  `programs.changes`.
  """

  @behaviour Prima.Provider

  require Logger

  alias Cyfr.Instances.Gate
  alias Opus.Programs.{Definition, Mcp}
  alias Prima.VaultRef
  alias Sanctum.Context

  @impl true
  def service, do: "opus"

  @impl true
  def tools, do: [definition()]

  # The one stream MCP `subscriptions/listen` serves for programs: the
  # athanor's programs or their tool lists changed. It carries the change's
  # kind and nothing else, takes no subject, and a grant on it lives no
  # longer than the longest subscription window an operator may set (24
  # hours).
  @impl true
  def streams do
    [
      %Prima.Provider.Stream{
        name: "programs.changes",
        topic: :program_rows,
        projection: ["kind"],
        deadline_bound: 86_400
      }
    ]
  end

  # The gate casts the arguments against `definition/0` first
  # (`Prima.Operation.cast/2`): the action is one this tool declares,
  # every required argument is present and of its declared type, and an
  # enumerated one, a config's talk among them, holds one of its values.
  @impl true
  def handle("programs", %Context{} = ctx, %{"action" => action} = args),
    do: dispatch(action, ctx, args)

  # What goes of an MCP program's tools, which Aqua's list keeps until the
  # person switches them off there (`PrismWeb.AquaLive.Catalog`).
  @tools_left_on "its tools: those switched on in Aqua stay listed there as no longer here " <>
                   "until you switch them off"

  # The names a person reads for the details a program definition's
  # confirmation carries (`definition_change/3`), what a removal takes
  # first.
  @program_labels [
    {"consequences", "What goes"},
    {"changes", "What changes"},
    {"command", "Command"},
    {"environment", "Settings it is given"},
    {"hosts", "Hosts it may reach"},
    {"tool_patterns", "Tools it may offer"},
    {"folder", "Keeps its files in"},
    {"home_max_bytes", "Folder size limit"},
    {"timeout", "Timeout"},
    {"console", "Its tools may be called from the command line"}
  ]

  @name_description "The program's name (required for every action but list; refresh takes it or all)"

  @doc "The tool definition: name, annotations (the gate), and input schema."
  @spec definition() :: map()
  def definition do
    alias Prima.{Arg, Operation}

    name = Arg.new("name", :string, required: true, description: @name_description)

    Operation.tool(
      [
        Operation.new("programs", "create", "Add a program", [name, config_arg()],
          answers: program_answers(~w(ready error), []),
          kind: :write,
          planes: [:external],
          consent: :interactive,
          permission: :admin,
          words: %{
            title: "Add the program",
            sentence: "It runs on this CYFR as listed.",
            labels: @program_labels
          }
        ),
        Operation.new(
          "programs",
          "update",
          "Change a program",
          [
            name,
            config_arg(),
            Arg.new("epoch", :integer,
              required: true,
              description:
                "The epoch the caller read with get (refused when the program has changed since)"
            ),
            shown_id_arg()
          ],
          answers: program_answers(~w(ready error disabled), [widened_field()]),
          kind: :write,
          planes: [:external],
          consent: :interactive,
          permission: :admin,
          words: %{
            title: "Change the program",
            sentence: "It changes to what is listed.",
            labels: @program_labels
          }
        ),
        Operation.new("programs", "delete", "Remove a program", [name, shown_id_arg()],
          answers: [removed_answer()],
          kind: :destructive,
          planes: [:external],
          permission: :admin,
          words: %{
            title: "Remove the program",
            sentence: "It stops, and what goes with it is listed.",
            labels: @program_labels
          }
        ),
        Operation.new("programs", "list", "List programs", [],
          answers: [listed_answer()],
          kind: :read,
          planes: [:external]
        ),
        Operation.new("programs", "get", "Get a program", [name],
          answers: [detail_answer()],
          kind: :read,
          planes: [:external],
          permission: :admin
        ),
        Operation.new("programs", "test", "Test a program", [name],
          answers: tested_answers(),
          kind: :execute,
          planes: [:external],
          permission: :admin
        ),
        Operation.new(
          "programs",
          "refresh",
          "Refresh an mcp program's tools: name one, or all: true for every enabled mcp program",
          [
            Arg.new("name", :string, description: @name_description),
            Arg.new("all", :boolean,
              description: "true refreshes every enabled mcp program; named instead of a name"
            )
          ],
          answers: refreshed_answers(),
          kind: :write,
          planes: [:external],
          permission: :admin
        ),
        Operation.new("programs", "enable", "Turn a program on", [name],
          answers: toggled_answers(true),
          kind: :write,
          planes: [:external],
          permission: :admin
        ),
        Operation.new("programs", "disable", "Turn a program off", [name],
          answers: toggled_answers(false),
          kind: :write,
          planes: [:external],
          permission: :admin
        ),
        Operation.new("programs", "restart", "Restart a program", [name],
          answers: restarted_answers(),
          kind: :write,
          planes: [:external],
          permission: :admin
        ),
        Operation.new(
          "programs",
          "open",
          "Open a program on a terminal",
          [
            Arg.new("name", :string,
              required: true,
              description: "The program's name; its command runs in its own folder"
            ),
            Arg.new("terminal_args", {:array, Arg.new(nil, :string)},
              description:
                "Words to follow the program's command, as a person typed them (at most 64)"
            ),
            Arg.new("rows", :integer, description: "The terminal's rows, 1 to 1000 (default 24)"),
            Arg.new("cols", :integer,
              description: "The terminal's columns, 1 to 1000 (default 80)"
            ),
            Arg.new("reuse", :boolean,
              description:
                "true attaches to the caller's own running session of the program when one runs, and starts one when none does; the answer's attached says which. Refused when the running sessions cannot be read, or while the caller's session is still starting"
            )
          ],
          answers: [opened_answer()],
          kind: :execute,
          planes: [:external],
          consent: :interactive,
          permission: :admin
        ),
        Operation.new(
          "programs",
          "upgrade",
          "Update a program with its own updater, or install it",
          shown_row_args("The program's name; a program a brain drives"),
          answers: upgraded_answers(),
          kind: :execute,
          planes: [:external],
          consent: :interactive,
          permission: :admin
        ),
        Operation.new(
          "programs",
          "status",
          "See how a program stands",
          shown_row_args("The program's name; a program a brain drives"),
          answers: [standing_answer()],
          kind: :read,
          planes: [:external],
          consent: :interactive,
          permission: :admin
        ),
        Operation.new(
          "programs",
          "sign_in",
          "Start a program's sign-in",
          shown_row_args("The program's name; a program a brain drives"),
          answers: [sign_in_answer()],
          kind: :execute,
          planes: [:external],
          consent: :interactive,
          permission: :admin
        ),
        Operation.new(
          "programs",
          "sign_in_code",
          "Finish a program's sign-in",
          shown_row_args("The program's name, whose sign-in this caller started") ++
            [
              Arg.new("code", :string,
                description:
                  "The code the sign-in page showed, for a sign-in that takes one; none for the others"
              )
            ],
          answers: [signed_in_answer()],
          kind: :execute,
          planes: [:external],
          consent: :interactive,
          permission: :admin
        ),
        Operation.new(
          "programs",
          "reset_home",
          "Reset a program's kept home",
          [
            Arg.new("name", :string,
              required: true,
              description: "The program's name; its kept home is emptied, under the same uid"
            ),
            shown_id_arg()
          ],
          answers: [reset_answer()],
          kind: :destructive,
          planes: [:external],
          consent: :interactive,
          permission: :admin,
          destroys: "name",
          describe: {__MODULE__, :described_reset_home},
          words: %{
            title: "Empty the folder of",
            sentence:
              "Its sessions end, and its sign-in and everything it kept in its folder are removed for good.",
            labels: [{"consequences", "What goes"}, {"emptied", "Emptied"}]
          }
        ),
        Operation.new(
          "programs",
          "remove_disk",
          "Remove a person's disk",
          [
            Arg.new("person", :string,
              required: true,
              description:
                "The id (usr_…) of a person whose athanor is archived; their files in /work, " <>
                  "every program's folder and those programs' sign-ins are removed"
            )
          ],
          scope: :platform,
          answers: [disk_answer()],
          kind: :destructive,
          planes: [:external],
          words: %{
            title: "Remove the disk of",
            sentence:
              "Their files, their programs' folders and those programs' sign-ins go, and this cannot be undone.",
            labels: [
              {"name", "Person"},
              {"consequences", "What goes"}
            ]
          }
        )
      ],
      description:
        "Manage the programs CYFR runs on the backends service (npx packages, brains, Aqua's browser), each with how CYFR talks to it: terminal, mcp (CYFR offers its tools), brain or browser. Add, change, remove, enable/disable, restart and test them; see how one stands; open a program on a terminal, reset its home, install or update it and sign it in; and, as a platform administrator, remove an archived person's disk. An mcp program's tools appear in tools/list as program_name:tool_name.",
      title: "Programs"
    )
  end

  # A program's config: its definition and settings, one record for both
  # actions (an argument has one type across a tool's actions). An add names
  # how CYFR talks to it; an update names it not, since no update writes it
  # (`talk_given/2`).
  defp config_arg do
    alias Prima.Arg

    fields = [
      Arg.new("talk", :string,
        description:
          "How CYFR talks to the program: terminal, its terminal alone; mcp, CYFR speaks MCP to it and offers its tools; brain, a crew member's brain drives it; browser, Aqua's browser. Required to add one; an update names none, since it never changes.",
        enum: Definition.talks()
      ),
      Arg.new("command", :string,
        bulk: true,
        description:
          "The program's command, run by a shell on the backends service. It never names a vault entry."
      ),
      Arg.new("env", {:map, Arg.new(nil, :string, bulk: :literal)},
        description:
          "The program's environment. Every value is 'vault:ENTRY' naming a disclosed entry except NODE_ENV, LOG_LEVEL, TZ, LANG, LC_ALL, NO_COLOR and DEBUG, which may be literals."
      ),
      Arg.new("console", :boolean,
        description:
          "Allow an mcp program's tools to be called from the console (external plane). Default false: they are reachable only from inside a chain."
      ),
      Arg.new("timeout_ms", :integer,
        description: "Request timeout in milliseconds (default: 30000)"
      ),
      Arg.new("tool_patterns", {:array, Arg.new(nil, :string)},
        nullable: true,
        description:
          "The tools an mcp program may offer (default: all). An update without it keeps what stands; null is the default."
      ),
      Arg.new("home", :string,
        description:
          "The program's home: scratch (default), scrubbed at retirement, or kept, the program's own folder, kept until the program is deleted.",
        enum: ["scratch", "kept"]
      ),
      Arg.new("home_max_bytes", :integer,
        nullable: true,
        description:
          "A kept home's disk bound in bytes (default: none beyond the homes volume). An update without it keeps what stands; null is the default."
      ),
      Arg.new("hosts", {:array, Arg.new(nil, :string)},
        nullable: true,
        description:
          "The program's network list: the only hosts it reaches beside the deployment's private hosts, at most 32 exact hostnames (no wildcard, scheme or port), resolved each time it starts. A name sharing an address with another admits that other. Default: every public host. An update without it keeps what stands; null is the default."
      )
    ]

    Arg.new("config", {:record, fields},
      required: true,
      description:
        "The program's configuration (update replaces it whole, but hosts, tool_patterns and home_max_bytes: absent keeps what stands, null is the default)"
    )
  end

  # The row a card or a page was drawn for, by its id: a call that names
  # it acts on that row alone, and on none made since under its name.
  defp shown_id_arg do
    Prima.Arg.new("id", :string,
      description:
        "The program's id (prg_…) as the caller read it: another program of the name is refused and nothing is taken"
    )
  end

  defp shown_row_args(name_description) do
    alias Prima.Arg

    [
      Arg.new("name", :string, required: true, description: name_description),
      Arg.new("id", :string,
        required: true,
        description: "The row's id as the caller read it; another row of the name is refused"
      ),
      Arg.new("epoch", :integer,
        required: true,
        description: "The row's epoch as the caller read it; a row changed since is refused"
      )
    ]
  end

  # What each action answers (`Prima.Operation`'s `answers`), as its
  # handler below builds it. What a program or the backends service says
  # of itself (its server info, its tools, its status report) is its own
  # JSON, kept as given.
  defp text_list(name, opts \\ []),
    do: Prima.Arg.new(name, {:array, Prima.Arg.new(nil, :string)}, opts)

  # A stored program as a write that leaves it standing answers it
  # (`summary/2`, `connect/2`), one entry per branch: started with no tools
  # to discover (`ready`), an mcp program connected with its tools
  # (`connected`), one whose start or listing failed (`failed`) and, for a
  # change that leaves it off, `disabled`. Each entry's example is one its
  # branch gives: only an mcp program connects or fails to.
  defp written_entries(statuses) do
    alias Prima.Arg

    row = fn talk, status ->
      [
        Arg.new("id", :string, required: true),
        Arg.new("name", :string, required: true),
        Arg.new("talk", :string, required: true, enum: Definition.talks(), example: talk),
        Arg.new("home", :string, required: true, example: "scratch"),
        Arg.new("epoch", :integer, required: true, min: 1),
        # `connect/2`'s and `summary/2`'s words, written in the handlers.
        Arg.new("status", :string, required: true, example: status)
      ]
    end

    connected = [
      Arg.new("tools_discovered", :integer,
        required: true,
        description: "How many tools the program offered once it started"
      ),
      text_list("tool_names", required: true)
    ]

    failed = [
      Arg.new("error", :string,
        required: true,
        description: "Why the program is not ready, in its own words"
      )
    ]

    entries = [
      {"ready", row.("terminal", "ready"), "Started, with no tools to discover"},
      {"connected", row.("mcp", "ready") ++ connected,
       "An mcp program, started and offering its tools"},
      {"failed", row.("mcp", "error") ++ failed,
       "Saved, but it did not start or did not name its tools"}
    ]

    if "disabled" in statuses,
      do:
        entries ++
          [{"disabled", row.("terminal", "disabled"), "Saved, and off: nothing starts it"}],
      else: entries
  end

  defp program_answers(statuses, extra) do
    for {name, fields, description} <- written_entries(statuses) do
      Prima.Arg.new(
        name,
        {:record,
         fields ++
           [
             text_list("warnings",
               required: true,
               description: "What the definition does that is told"
             )
           ] ++
           extra},
        description: description
      )
    end
  end

  defp widened_field,
    do:
      text_list("widened",
        required: true,
        description: "What the change opened that the program held closed"
      )

  defp restarted_answers do
    for {name, fields, description} <- written_entries(~w(ready error)) do
      Prima.Arg.new(
        name,
        {:record,
         fields ++ [Prima.Arg.new("action", :string, required: true, example: "restarted")]},
        description: description <> ", at its new epoch"
      )
    end
  end

  defp removed_answer do
    alias Prima.Arg

    Arg.new(
      "removed",
      {:record,
       [
         Arg.new("deleted", :string, required: true, description: "The program's name"),
         Arg.new("id", :string, required: true)
       ]},
      description: "The program removed"
    )
  end

  defp listed_answer do
    alias Prima.Arg

    row =
      Arg.new(
        nil,
        {:record,
         [
           Arg.new("name", :string, required: true),
           Arg.new("id", :string, required: true),
           Arg.new("epoch", :integer, required: true, min: 1),
           Arg.new("brain", :boolean, required: true),
           Arg.new("talk", :string, required: true, enum: Definition.talks()),
           Arg.new("home", :string, required: true, example: "scratch"),
           Arg.new("enabled", :boolean, required: true),
           # `live_status/2`'s word: a brain's program says its last check
           # (ready, check failed, not checked), a program on a terminal or
           # the browser whether it runs.
           Arg.new("status", :string, required: true, example: "disconnected"),
           Arg.new("tool_count", :integer, required: true),
           text_list("vault_refs", required: true),
           Arg.new("version", :string,
             nullable: true,
             description: "A brain's version, as last known"
           ),
           Arg.new("account", :string,
             nullable: true,
             enum: Opus.Brain.Wire.accounts(),
             description: "A brain's account, as its program last said it"
           )
         ]}
      )

    Arg.new(
      "programs",
      {:record,
       [
         Arg.new("programs", {:array, row}, required: true),
         Arg.new("count", :integer, required: true)
       ]},
      description: "The athanor's programs"
    )
  end

  defp detail_answer do
    alias Prima.Arg

    config =
      Arg.new(
        "config",
        {:record,
         [
           Arg.new("command", :string, bulk: true),
           Arg.new("env", {:map, Arg.new(nil, :string)}, required: true),
           Arg.new("timeout_ms", :integer, required: true),
           text_list("tool_patterns"),
           Arg.new("console", :boolean),
           Arg.new("talk", :string, required: true, enum: Definition.talks()),
           Arg.new("home", :string, required: true, example: "scratch"),
           Arg.new("home_max_bytes", :integer),
           # The stored list, or its stored text when that does not read
           # (`Opus.Programs.Definition.settings/1`).
           Arg.new("hosts", :json,
             description: "The hosts it may reach, or their stored text when it does not read",
             example: ["example.com"]
           )
         ]},
        required: true,
        # Under its keys' own names, as `readable_config/1` answers it.
        example: %{
          "command" => "gh-server",
          "env" => %{},
          "timeout_ms" => 30_000,
          "talk" => "terminal",
          "home" => "scratch"
        },
        description: "The definition as stored, its settings with it"
      )

    Arg.new(
      "program",
      {:record,
       [
         Arg.new("id", :string, required: true),
         Arg.new("name", :string, required: true),
         Arg.new("talk", :string, required: true, enum: Definition.talks()),
         Arg.new("home", :string, required: true, example: "scratch"),
         Arg.new("epoch", :integer, required: true, min: 1),
         Arg.new("enabled", :boolean, required: true),
         config,
         Arg.new("status", :string, required: true, example: "disconnected"),
         Arg.new("server_info", :json, required: true, nullable: true),
         Arg.new("tools", {:array, Arg.new(nil, :json)},
           required: true,
           description: "The tools an mcp program offers, as it describes them"
         ),
         Arg.new("programs", :json,
           required: true,
           nullable: true,
           description: "What the backends service reports of it, null while nothing runs it"
         ),
         text_list("warnings", required: true)
       ]},
      description: "The program, its definition and what runs of it"
    )
  end

  defp tested_answers do
    alias Prima.Arg

    [
      Arg.new(
        "tested",
        {:record,
         [
           Arg.new("name", :string, required: true),
           Arg.new("status", :string, required: true, example: "ready"),
           Arg.new("tool_count", :integer, required: true),
           Arg.new("server_info", :json, required: true, nullable: true)
         ]},
        description: "An mcp program, started again and asked for its tools"
      ),
      Arg.new(
        "checked",
        {:record,
         [
           Arg.new("name", :string, required: true),
           Arg.new("status", :string, required: true, example: "ready")
         ]},
        description: "A brain's program, answering one short message"
      )
    ]
  end

  defp refreshed_answers do
    alias Prima.Arg

    failure =
      Arg.new(
        nil,
        {:record,
         [Arg.new("name", :string, required: true), Arg.new("error", :string, required: true)]}
      )

    [
      Arg.new("one", {:record, [text_list("refreshed", required: true, example: ["files"])]},
        description: "The one program named"
      ),
      Arg.new(
        "all",
        {:record,
         [
           text_list("refreshed", required: true),
           Arg.new("failed", {:array, failure}, required: true)
         ]},
        description: "Every enabled mcp program, given all"
      )
    ]
  end

  # An enable or a disable of a program already so changes nothing
  # (`unchanged`); one that moves it names the sessions it ended and those
  # that did not confirm their end (`changed`), which an enable never has.
  defp toggled_answers(enabled) do
    alias Prima.Arg

    ended =
      Arg.new(
        nil,
        {:record,
         [Arg.new("session", :string, required: true), Arg.new("by", :string, required: true)]}
      )

    unconfirmed =
      Arg.new(nil, {:record, [Arg.new("session", :string, required: true)]})

    none = if enabled, do: [], else: nil

    row = fn changed ->
      [
        Arg.new("name", :string, required: true),
        Arg.new("enabled", :boolean, required: true, example: enabled),
        Arg.new("epoch", :integer, required: true, min: 1),
        Arg.new("action", :string,
          required: true,
          example: if(enabled, do: "enabled", else: "disabled")
        ),
        Arg.new("changed", :boolean,
          required: true,
          example: changed,
          description: "false when the program already stood so"
        )
      ]
    end

    [
      Arg.new("unchanged", {:record, row.(false)}, description: "The program already stood so"),
      Arg.new(
        "changed",
        {:record,
         row.(true) ++
           [
             Arg.new("ended", {:array, ended},
               required: true,
               example: none,
               description: "The sessions the change ended"
             ),
             Arg.new("unconfirmed", {:array, unconfirmed},
               required: true,
               example: none,
               description: "The sessions that did not confirm their end in time"
             )
           ]},
        description: if(enabled, do: "The program turned on", else: "The program turned off")
      )
    ]
  end

  defp opened_answer do
    alias Prima.Arg

    Arg.new(
      "session",
      {:record,
       [
         Arg.new("session", :string, required: true),
         Arg.new("program", :string, required: true),
         Arg.new("attached", :boolean,
           required: true,
           description: "true when a running session was attached, false when one started"
         )
       ]},
      description: "The terminal session"
    )
  end

  defp upgraded_answers do
    alias Prima.Arg

    before =
      Arg.new("before", :string,
        required: true,
        nullable: true,
        description: "The version before, null when it was not installed"
      )

    name = Arg.new("name", :string, required: true)

    [
      Arg.new(
        "versions",
        {:record,
         [
           name,
           Arg.new("change", :string,
             required: true,
             enum: Opus.Brain.Wire.changes(),
             example: :installed
           ),
           before,
           Arg.new("after", :string, required: true)
         ]},
        description: "What it did, and the versions before and after"
      ),
      Arg.new(
        "unread",
        {:record,
         [
           name,
           Arg.new("change", :string,
             required: true,
             enum: Opus.Brain.Wire.changes(),
             example: :unknown
           ),
           before
         ]},
        description: "It ended well, and left no version CYFR reads"
      )
    ]
  end

  # `Opus.Brain.status/3`'s answer.
  defp standing_answer do
    alias Prima.Arg

    Arg.new(
      "standing",
      {:record,
       [
         Arg.new("name", :string, required: true),
         Arg.new("program", :string,
           required: true,
           enum: Opus.Brain.Wire.programs(),
           example: :available,
           description: "How the program stands; unknown when it names no version CYFR reads"
         ),
         Arg.new("version", :string, required: true, nullable: true),
         Arg.new("account", :string,
           required: true,
           nullable: true,
           enum: Opus.Brain.Wire.accounts(),
           example: :signed_in,
           description:
             "What the program says of its account; unknown when it has no way to say, null when it is not available or did not answer"
         ),
         Arg.new("plan", :string, required: true, nullable: true),
         Arg.new("connections", {:array, Arg.new(nil, :string)},
           required: true,
           description: "What each configured key is for, where the program says"
         ),
         Arg.new("offers", {:array, Arg.new(nil, :string, enum: Opus.Brain.Wire.offers())},
           required: true,
           description: "What CYFR does with the program by a documented way"
         )
       ]},
      description: "How the program stands"
    )
  end

  defp sign_in_answer do
    alias Prima.Arg

    Arg.new(
      "sign_in",
      {:record,
       [
         Arg.new("name", :string, required: true),
         Arg.new("way", :string, required: true, enum: Opus.Brain.Wire.ways()),
         Arg.new("auth_link", :string, required: true, description: "The sign-in's page")
       ]},
      description: "The sign-in started"
    )
  end

  defp signed_in_answer do
    alias Prima.Arg

    Arg.new(
      "signed_in",
      {:record,
       [
         Arg.new("name", :string, required: true),
         # What the program says of its account after its login ended.
         Arg.new("account", :string,
           required: true,
           enum: Opus.Brain.Wire.accounts(),
           example: :signed_in
         ),
         Arg.new("plan", :string, required: true, nullable: true)
       ]},
      description: "The program's sign-in ended"
    )
  end

  defp reset_answer do
    alias Prima.Arg

    Arg.new(
      "reset",
      {:record,
       [
         Arg.new("reset", :string, required: true, description: "The program's name"),
         Arg.new("id", :string, required: true),
         Arg.new("emptied", :string, required: true, description: "The folder emptied")
       ]},
      description: "The program's folder emptied"
    )
  end

  defp disk_answer do
    alias Prima.Arg

    Arg.new(
      "removal",
      {:record,
       [
         Arg.new("person", :string, required: true),
         # `Opus.Programs.remove_disk/2`'s two ends, held by no function.
         Arg.new("disk", :string, required: true),
         Arg.new("message", :string, required: true)
       ]},
      description: "The disk removed, or still being removed"
    )
  end

  defp dispatch("create", ctx, args), do: handle_create(ctx, args)
  defp dispatch("update", ctx, args), do: handle_update(ctx, args)
  defp dispatch("delete", ctx, args), do: handle_delete(ctx, args)
  defp dispatch("list", ctx, _args), do: handle_list(ctx)
  defp dispatch("get", ctx, args), do: handle_get(ctx, args)
  defp dispatch("test", ctx, args), do: handle_test(ctx, args)
  defp dispatch("refresh", ctx, args), do: handle_refresh(ctx, args)
  defp dispatch("enable", ctx, args), do: handle_enable_disable(ctx, args, true)
  defp dispatch("disable", ctx, args), do: handle_enable_disable(ctx, args, false)
  defp dispatch("restart", ctx, args), do: handle_restart(ctx, args)
  defp dispatch("open", ctx, args), do: handle_open(ctx, args)
  defp dispatch("reset_home", ctx, args), do: handle_reset_home(ctx, args)
  defp dispatch("upgrade", ctx, args), do: handle_upgrade(ctx, args)
  defp dispatch("status", ctx, args), do: handle_status(ctx, args)
  defp dispatch("sign_in", ctx, args), do: handle_sign_in(ctx, args)
  defp dispatch("sign_in_code", ctx, args), do: handle_sign_in_code(ctx, args)
  defp dispatch("remove_disk", ctx, args), do: handle_remove_disk(ctx, args)

  # ============================================================================
  # Writes
  # ============================================================================

  # The cap is read at the write and counted in the insert's own
  # transaction. A cap the store cannot answer refuses: the setting refuses
  # a stale value, and no fallback number stands in for it.
  defp handle_create(ctx, args) do
    with :ok <- talk_given(args, :create),
         {:ok, name, attrs} <- program_args(ctx, args),
         {:ok, cap} <- program_cap(ctx),
         :ok <- confirm_change(ctx, name, nil, attrs, shipped?(ctx, args)) do
      case Arca.ProgramStorage.insert(actor(ctx), Map.merge(attrs, %{name: name, cap: cap})) do
        {:ok, row} ->
          {:ok, ctx |> connect(row) |> with_warnings(row)}

        # One name space holds programs and connections: the holder may be
        # either, so the sentence names both.
        {:error, :exists} ->
          {:error,
           {:conflict,
            "'#{name}' is already used by a program or a connection: " <>
              "change that one or choose another name"}}

        {:error, :server_cap} ->
          {:error, {:limit_reached, :max_external_servers_per_athanor, cap}}

        {:error, reason} ->
          Logger.warning(
            "[Opus.Programs.Operations] failed to save a program: #{inspect(reason)}"
          )

          {:error, {:unavailable, "The program store"}}
      end
    end
  end

  # The definition is replaced whole, at the epoch the caller read, but
  # for the settings an update takes as a patch (`patched/2`); whether the
  # program is enabled, and how CYFR talks to it, are kept.
  defp handle_update(ctx, args) do
    with {:ok, epoch} <- epoch_arg(args),
         :ok <- talk_given(args, :update),
         {:ok, name} <- name_arg(args),
         {:ok, stored} <- stored_at(ctx, name, epoch),
         :ok <- still_shown(stored, args),
         {:ok, name, attrs} <- program_args(ctx, patched(args, stored)),
         :ok <- confirm_change(ctx, name, stored, attrs) do
      case Arca.ProgramStorage.update(actor(ctx), name, attrs, %{id: stored.id, epoch: epoch}) do
        {:ok, %{enabled: true} = row} ->
          stop_process(ctx, name)
          after_change(ctx, stored, row)
          {:ok, ctx |> connect(row) |> with_warnings(row) |> with_widened(stored, row)}

        {:ok, row} ->
          stop_process(ctx, name)
          after_change(ctx, stored, row)
          changed(ctx)

          {:ok,
           row
           |> summary(%{status: "disabled"})
           |> with_warnings(row)
           |> with_widened(stored, row)}

        {:error, :not_found} ->
          {:error, {:not_found, "Program", name}}

        {:error, :stale_epoch} ->
          {:error, changed_since(name, epoch)}

        {:error, :driver_fixed} ->
          {:error, {:invalid_argument, driver_fixed(name, stored)}}

        {:error, :folder_kept} ->
          {:error,
           {:invalid_argument,
            "Program '#{name}' keeps the records of its sessions in its folder, so its " <>
              "folder stays. Remove the program to remove them."}}

        {:error, reason} ->
          Logger.warning(
            "[Opus.Programs.Operations] failed to update a program: #{inspect(reason)}"
          )

          {:error, {:unavailable, "The program store"}}
      end
    end
  end

  # The settings an update takes as a patch: one the update leaves out
  # keeps what the row stores, and one it names null is the default (every
  # public host, every tool, no bound beyond the folders' volume). A
  # missing key never widens what a program may reach.
  @patched ~w(hosts tool_patterns home_max_bytes)

  defp patched(%{"config" => config} = args, stored) when is_map(config) do
    standing =
      stored
      |> Definition.settings()
      |> Map.put("tool_patterns", stored.tool_patterns)
      |> Map.take(@patched)

    kept =
      standing
      |> Map.take(Enum.reject(@patched, &Map.has_key?(config, &1)))
      |> unbound(config)

    %{args | "config" => Map.merge(config, kept)}
  end

  defp patched(args, _stored), do: args

  # What an update opened that the row it replaced held closed, as the
  # person reads it: a confirmation's card says the same, and an update
  # that asks none (its tools' filter alone) says it here, as it saves.
  defp with_widened(result, stored, row) do
    was = stored |> Definition.settings() |> Map.put("tool_patterns", stored.tool_patterns)
    now = row |> Definition.settings() |> Map.put("tool_patterns", row.tool_patterns)

    widened =
      for {key, words} <- [
            {"tool_patterns", "every tool"},
            {"hosts", "every public host"},
            {"home_max_bytes", "no bound"}
          ],
          was[key] not in [nil, []] and now[key] == nil,
          not (key == "home_max_bytes" and row.home != "kept"),
          do: words

    Map.put(result, :widened, widened)
  end

  # A bound is a kept home's alone: the row's is not kept for an update
  # that takes the home from kept, which then reads as that change.
  defp unbound(kept, %{"home" => "kept"}), do: kept
  defp unbound(kept, _config), do: Map.delete(kept, "home_max_bytes")

  # A kept program's folder holds the records of the sessions its driver's
  # harness ran, which only that driver removes (`Arca.ProgramStorage.update/4`).
  defp driver_fixed(name, stored) do
    driver = Arca.ProgramStorage.driver(stored)

    "Program '#{name}' keeps the records of the sessions it ran with #{driver}, so its " <>
      "command must still start with #{driver}. Add a new program to run another one."
  end

  # A program whose confirmed definition moved ends its sessions and keeps
  # its folder, so no session runs on under the old definition.
  defp after_change(ctx, stored, row) do
    if same_definition?(stored, row),
      do: :ok,
      else: Opus.Programs.end_mounts(ctx.instance, ctx.athanor_id, stored.id)
  end

  defp changed_since(name, epoch),
    do:
      {:conflict,
       "Program '#{name}' changed since epoch #{epoch} — read it again with get and retry"}

  # The row an update replaces, at the epoch the caller read: what its
  # confirmation is decided against.
  defp stored_at(ctx, name, epoch) do
    case program_row(ctx, name) do
      {:ok, %{epoch: ^epoch} = stored} -> {:ok, stored}
      {:ok, _moved} -> {:error, changed_since(name, epoch)}
      {:error, _reason} = error -> error
    end
  end

  # How CYFR talks to a program is named when it is added, and never again.
  defp talk_given(%{"config" => %{"talk" => _}}, :create), do: :ok

  defp talk_given(_args, :create),
    do:
      {:error,
       {:invalid_argument,
        "config.talk names how CYFR talks to the program: terminal, mcp, brain or browser"}}

  defp talk_given(%{"config" => %{"talk" => _}}, :update),
    do:
      {:error,
       {:invalid_argument,
        "config.talk is set when a program is added and no update changes it: " <>
          "add a new program to talk to it another way"}}

  defp talk_given(_args, :update), do: :ok

  defp epoch_arg(%{"epoch" => epoch}) when is_integer(epoch) and epoch > 0, do: {:ok, epoch}

  defp epoch_arg(_args),
    do: {:error, {:invalid_argument, "Missing required parameter: epoch (read it with get)"}}

  # The columns a program's config writes: its definition, its settings and
  # the keys a connection's config shares, each named (nil when absent) so
  # an update replaces the whole definition.
  defp program_args(ctx, %{"name" => name, "config" => config}) do
    cond do
      name == "" ->
        {:error, {:invalid_argument, "Missing required parameter: name"}}

      String.contains?(name, ":") ->
        {:error,
         {:invalid_argument,
          "A program's name cannot contain ':' (reserved for tool namespacing)"}}

      true ->
        with :ok <- validate_tool_patterns(config["tool_patterns"]),
             :ok <- programs_available(),
             {:ok, definition} <- Definition.validate(config),
             :ok <- env_disclosures(ctx, definition),
             {:ok, columns} <- Definition.validate_row(config) do
          {:ok, name,
           Map.merge(columns, %{
             command: definition["command"],
             env: definition["env"],
             timeout_ms: config["timeout_ms"],
             tool_patterns: config["tool_patterns"],
             console: config["console"] == true
           })}
        end
    end
  end

  defp programs_available do
    if Opus.Programs.running?() do
      :ok
    else
      {:error,
       {:invalid_argument,
        "No backends service is configured — set CYFR_LOCUS_BACKENDS_URL and " <>
          "CYFR_LOCUS_BACKENDS_KEY to run programs"}}
    end
  end

  defp program_cap(ctx) do
    case Arca.PlatformSettings.effective(ctx.instance, "max_external_servers_per_athanor") do
      {:ok, cap} when is_integer(cap) and cap >= 0 -> {:ok, cap}
      {:error, :unavailable} -> {:error, {:unavailable, "The program store"}}
    end
  end

  # A program's environment hands its values to the process it starts, so
  # an env template names only a disclosed entry
  # (`Sanctum.Vault.disclosed?/2`, metadata only). A missing or inactive
  # entry is refused alike, and the refusal names the variable, never the
  # entry.
  defp env_disclosures(ctx, %{"env" => env}) do
    Enum.find_value(env, :ok, fn {var, value} ->
      with {:vault, %{name: entry}} <- VaultRef.classify(value),
           false <- Sanctum.Vault.disclosed?(ctx, entry) do
        {:error,
         {:invalid_argument,
          "#{var} names a key this program cannot be given. On the Vault page, add the key if " <>
            "it is not there. If it is, press Manage, then Replace key where it says “enter it " <>
            "again”, Sign in again where it says “sign in again”, Delete where it says " <>
            "“revoked”, to add it anew, or Change destination to turn on “Let reagents read the " <>
            "value itself”. Then try again."}}
      else
        _literal_or_disclosed -> nil
      end
    end)
  end

  defp validate_tool_patterns(nil), do: :ok

  defp validate_tool_patterns(patterns) when is_list(patterns) do
    case Enum.reject(patterns, &Prima.ToolPattern.valid?/1) do
      [] ->
        :ok

      bad ->
        {:error,
         {:invalid_argument,
          "Invalid tool_patterns #{inspect(bad)} — use \"*\", an exact tool name, " <>
            "or a dot-boundary prefix like \"issues.*\""}}
    end
  end

  # The stored program, connected when CYFR speaks MCP to it, as the
  # answer to a write that leaves it enabled.
  defp connect(ctx, %{talk: "mcp"} = row) do
    changed(ctx)

    case Mcp.started(row, ctx) do
      {:ok, _pid} ->
        case Mcp.get_tools(ctx.instance, row.name, ctx.athanor_id) do
          {:ok, tools} ->
            summary(row, %{
              status: "ready",
              tools_discovered: length(tools),
              tool_names: Enum.map(tools, & &1["name"])
            })

          {:error, reason} ->
            summary(row, %{status: "error", error: error_text(reason)})
        end

      {:error, reason} ->
        summary(row, %{
          status: "error",
          error: "Failed to start the program's MCP client: #{error_text(reason)}"
        })
    end
  end

  defp connect(ctx, row) do
    changed(ctx)
    summary(row, %{status: "ready"})
  end

  # What the stored definition does that its administrator chose and is
  # told of (`Opus.Programs.Definition.warnings/1`): the answer to a create
  # or update and `get` carry it, empty when there is none.
  defp with_warnings(result, row), do: Map.put(result, :warnings, warnings(row))

  defp warnings(row), do: Definition.warnings(Definition.of_row(row))

  defp summary(row, extra) do
    Map.merge(
      %{id: row.id, name: row.name, talk: row.talk, home: row.home, epoch: row.epoch},
      extra
    )
  end

  # What the programs controller refused, in the refusal vocabulary: its
  # own refusal as it is, anything else as the act being unavailable, with
  # the reason's shape in the log and never its value.
  defp programs_refusal(reason, act) do
    if Sanctum.Refusals.known?(reason) do
      reason
    else
      Prima.LoggerContext.unexpected(__MODULE__, reason)
      {:unavailable, act}
    end
  end

  # A program's own sentence as it wrote it; any other reason as the
  # table's sentence — a start failure can carry the row's configuration,
  # and a term is never spelled back.
  defp error_text(reason) when is_binary(reason), do: reason

  # Another party's words get the one treatment wherever they are taken:
  # treated as foreign (`Prima.Sanitizer.foreign/2`) and carried on a line
  # of their own under CYFR's (`Prima.Refusal.said/2`), which a page draws
  # with `said_line` and a command line prints as it is.
  defp error_text(%Prima.Refusal{reason: {:outside_error, _words} = reason}),
    do: error_text(reason)

  defp error_text({:outside_error, words}) when is_binary(words),
    do: Prima.Refusal.said("The program", Prima.Sanitizer.foreign(words))

  defp error_text(reason), do: Sanctum.Refusals.render(reason)

  # The row is deleted first; stopping its client then releases what it
  # ran, its sessions end and its kept home is retired. The delete carries
  # the row read and confirmed, its id and epoch.
  defp handle_delete(ctx, args) do
    with {:ok, name} <- name_arg(args),
         {:ok, stored} <- program_row(ctx, name),
         :ok <- still_shown(stored, args),
         :ok <- confirm_change(ctx, name, stored, nil) do
      case Arca.ProgramStorage.delete(actor(ctx), name, %{id: stored.id, epoch: stored.epoch}) do
        {:ok, row} ->
          stop_process(ctx, name)
          gone(ctx, row)
          changed(ctx)
          {:ok, %{deleted: name, id: row.id}}

        {:error, :not_found} ->
          {:error, {:not_found, "Program", name}}

        {:error, :stale_epoch} ->
          {:error,
           {:conflict, "Program '#{name}' changed since it was read — read it again and retry"}}

        {:error, reason} ->
          Logger.warning(
            "[Opus.Programs.Operations] failed to delete a program: #{inspect(reason)}"
          )

          {:error, {:unavailable, "The program store"}}
      end
    end
  end

  # A call that names the row it was drawn for (`shown_id_arg/0`) acts on
  # that row: another row under the name is no longer the program it was
  # asked for. The act's own statement compares the row's id again, so one
  # made after this read is refused there.
  defp still_shown(%{id: id}, %{"id" => id}), do: :ok

  defp still_shown(%{name: name}, %{"id" => shown}) when is_binary(shown),
    do: {:error, no_longer_shown(name)}

  defp still_shown(_row, _args), do: :ok

  defp no_longer_shown(name),
    do:
      {:conflict,
       "'#{name}' is no longer the program this was asked for, so nothing was taken. " <>
         "Read it again and retry."}

  # A deleted program's terminals and brain sessions end, then its kept
  # home, when it kept one, is retired, in a task so the answer does not
  # wait on the backends service. A retire whose word is lost is the
  # reconciler's sweep's (`Opus.Programs.orphaned_homes/2`).
  defp gone(ctx, row) do
    kept? = row.home == "kept"

    {:ok, _task} =
      Task.Supervisor.start_child(Opus.TaskSupervisor, fn ->
        Gate.held(ctx.instance, fn ->
          Opus.Programs.end_mounts(ctx.instance, ctx.athanor_id, row.id)
          if kept?, do: Opus.Programs.home(ctx.instance, ctx.athanor_id, row.id, :retire)
        end)
      end)

    :ok
  end

  # ============================================================================
  # A program's definition, confirmed
  # ============================================================================

  # A program's definition is a sensitive change (`program_definition`,
  # `Sanctum.Pairing`), decided by what the row is (`stored`, nil for an
  # add) and what it becomes (`attrs`, nil for a delete): its add, a change
  # whose definition moves, and its delete. Whether its definition moved is
  # its digest (`Sanctum.ToolServerDigest.definition/1`), every value of
  # its record and each literal's value with it. Enabling and disabling are
  # the one exception (`handle_enable_disable/3`).
  defp confirm_change(ctx, name, nil, attrs, shipped?) do
    row = Map.merge(%{id: "new", enabled: true}, attrs)

    with {:ok, change} <- definition_change("programs.create", name, row) do
      confirmed(ctx, {:ok, if(shipped?, do: Map.put(change, :known, true), else: change)})
    else
      unrecorded -> confirmed(ctx, unrecorded)
    end
  end

  # An add is a change CYFR ships when its arguments are exactly the
  # program CYFR installs under that name (`Definition.brain_config/1`),
  # nothing more and not a byte otherwise, asked for on Prism's own
  # screen by the person's own press: its record's preview says so
  # (`known`), which that press may confirm in one step. Anything else, a
  # program whose command the person typed, Aqua's turn, a key, another
  # device, or a frame's request the person approved (run under the page's
  # session, through the screen, naming the frame: `PrismWeb.SystemLayer`'s
  # `request_run`), is shown before its proof as every change is.
  defp shipped?(%{via: :screen, frame_ref: nil, frame_thread: nil}, args) do
    case Map.delete(args, "action") do
      %{"name" => name, "config" => config} = asked
      when map_size(asked) == 2 and is_binary(name) ->
        config == Definition.brain_config(name)

      _more ->
        false
    end
  end

  defp shipped?(_ctx, _args), do: false

  defp confirm_change(ctx, name, stored, nil),
    do: confirmed(ctx, {:ok, removal_change(name, stored)})

  defp confirm_change(ctx, name, stored, attrs) do
    row = Map.merge(stored, attrs)

    if same_definition?(stored, row),
      do: :ok,
      else: confirmed(ctx, definition_change("programs.update", name, row, stored))
  end

  defp same_definition?(stored, row) do
    case {Sanctum.ToolServerDigest.definition(stored), Sanctum.ToolServerDigest.definition(row)} do
      {{:ok, digest}, {:ok, digest}} -> true
      _moved_or_unrecorded -> false
    end
  end

  defp confirmed(ctx, {:ok, change}),
    do: Sanctum.Consent.confirm_program_definition(ctx, change)

  defp confirmed(_ctx, {:error, _unrecorded}), do: {:error, unshowable()}

  defp unshowable,
    do:
      {:invalid_argument,
       "This program cannot be shown in full in its confirmation, so it is not asked: its " <>
         "stored settings do not read."}

  @doc """
  The `program_definition` change `operation` (`programs.create` or
  `update`) makes to the program row `row` named `name`, as
  `Sanctum.Consent.confirm_program_definition/2` takes it: what the
  confirmation shows and what it binds, from one definition.

  The row is a stored row, or the row an add or update would store (its
  `id` and `epoch` the stored row's, `"new"` and none for an add). What
  is shown is its record (`Sanctum.ToolServerDigest.recorded/1`): the
  command, and each environment variable by its name with the vault
  entry it names (`TOKEN=vault:personal`), a literal by its name alone,
  and its settings: the folder (a kept program's is the row's own,
  `"new"` until it is made; a scratch program's is `"scratch"`), the
  hosts (every public host when it names none), the disk bound (no bound
  beyond the folders' volume when it names none) and, for a program CYFR
  speaks MCP to, the tools it may offer (every tool when it names none);
  and beside it how CYFR talks to it. The
  arguments are the same definition with the row's stored definition
  beside it, so a literal's value is bound without being shown, and the
  row's id and epoch, so an approval given for one row admits no other
  row made under its name. `{:error, _}` for a row whose record does not
  read.

  An update is given the row as it is `stored` too, and shows which parts
  it moves (`changes`), each by the name a person reads it by: the timeout
  and whether the command line may call its tools, which no record holds,
  are shown when they move, and a literal that moves is named with the
  settings, its value never shown.
  """
  @spec definition_change(String.t(), String.t(), map(), map() | nil) ::
          {:ok, map()} | {:error, term()}
  def definition_change(operation, name, row, stored \\ nil) do
    with {:ok, record} <- Sanctum.ToolServerDigest.recorded(row) do
      kept? = record["folder"] == "kept"

      shown =
        %{
          "command" => record["address"],
          "folder" => folder(kept?, row.id),
          "hosts" => record["hosts"] || "every public host",
          "home_max_bytes" =>
            if(kept?,
              do: bound(record["home_max_bytes"], "no limit of its own"),
              else: "none: its folder is not kept"
            )
        }
        |> put_present("environment", environment(record["env"]))

      shown = shown |> with_tools(row) |> with_changes(row, stored)

      # The arguments bind the exact limit; the card reads it as a size,
      # with the exact figure beside it, so two limits never read alike.
      {:ok,
       %{
         operation: operation,
         arguments:
           shown
           |> Map.merge(%{
             "name" => name,
             "talk" => row.talk,
             "config" => stored_definition(row),
             "row" => row.id
           })
           |> put_present("home_max_bytes", exact(record["home_max_bytes"]))
           |> put_present("epoch", Map.get(row, :epoch)),
         resource: name,
         details: shown
       }}
    end
  end

  # The tools a program CYFR speaks MCP to may offer, beside its hosts and
  # its bound: its filter, or every tool when it names none.
  defp with_tools(shown, %{talk: "mcp"} = row),
    do: Map.put(shown, "tool_patterns", tools_shown(Map.get(row, :tool_patterns)))

  defp with_tools(shown, _row), do: shown

  defp tools_shown([_ | _] = patterns), do: patterns
  defp tools_shown(_none), do: "every tool"

  # What an update moves, beside the definition as it will be.
  defp with_changes(shown, _row, nil), do: shown

  defp with_changes(shown, row, stored) do
    {was, now} = {parts(stored), parts(row)}
    changed = for {part, _label} = named <- @program_labels, was[part] != now[part], do: named
    moved = Enum.map(changed, &elem(&1, 0))

    shown
    |> Map.put("changes", Enum.map(changed, &elem(&1, 1)))
    |> put_present("timeout", if("timeout" in moved, do: "#{now["timeout"]} ms"))
    |> put_present("console", if("console" in moved, do: yes_no(row.console == true)))
    |> then(&if "environment" in moved, do: Map.put_new(&1, "environment", "none"), else: &1)
  end

  defp parts(row) do
    Map.merge(
      %{
        "command" => row.command,
        "environment" => row.env || %{},
        "hosts" => row.hosts,
        "folder" => row.home,
        "home_max_bytes" => row.home_max_bytes
      },
      if(row.talk == "mcp",
        do: %{
          "tool_patterns" => tools_shown(row.tool_patterns),
          "timeout" => row.timeout_ms || Mcp.default_timeout_ms(),
          "console" => row.console == true
        },
        else: %{}
      )
    )
  end

  defp yes_no(true), do: "yes"
  defp yes_no(false), do: "no"

  @doc """
  The `program_definition` change a removal of the program row `row` named
  `name` makes, as `definition_change/3` gives an add's: it shows what
  goes, never the definition over again, so a program of any size can be
  removed, and one whose stored settings do not read too. It binds the
  very row, its id and epoch, which every write of the row raises.
  """
  @spec removal_change(String.t(), map()) :: map()
  def removal_change(name, row) do
    %{
      operation: "programs.delete",
      arguments: %{"name" => name, "row" => row.id, "epoch" => row.epoch},
      resource: name,
      details: %{"consequences" => goes(row)}
    }
  end

  # Its sessions, a kept program's folder with everything kept there, and
  # the tools of one CYFR speaks MCP to.
  defp goes(row) do
    folder = if row.home == "kept", do: ["its folder with everything kept there"], else: []
    tools = if row.talk == "mcp", do: [@tools_left_on], else: []
    Enum.join([Enum.join(["its sessions" | folder], ", and ") | tools], "; ")
  end

  # The definition as the row stores it, every value with it, a literal's
  # included: what the confirmation binds and does not show.
  defp stored_definition(row) do
    %{
      "command" => Map.get(row, :command),
      "env" => Map.get(row, :env),
      "timeout_ms" => Map.get(row, :timeout_ms),
      "tool_patterns" => Map.get(row, :tool_patterns),
      "console" => Map.get(row, :console)
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  # Where a program keeps its files, in a person's words: a kept folder of
  # its own on this CYFR, made with the program when it is added, or none
  # kept at all. The row the folder is bound to is an argument of its own.
  defp folder(true, "new"), do: "a folder of its own on this CYFR, made now"
  defp folder(true, _row_id), do: "its own folder on this CYFR"
  defp folder(false, _row_id), do: "a scratch folder that does not outlive its sessions"

  defp environment([]), do: nil

  defp environment(variables) do
    Enum.map(variables, fn
      %{"name" => name, "entry" => entry} = variable ->
        "#{name}=#{scheme(variable)}vault:#{entry}"

      %{"name" => name} ->
        "#{name} (a literal, not shown)"
    end)
  end

  defp scheme(%{"scheme" => scheme}), do: scheme <> " "
  defp scheme(_variable), do: ""

  defp bound(bytes, _absent) when is_integer(bytes) and rem(bytes, 1_048_576) == 0,
    do: "#{Prima.Bytes.format(bytes)} (#{div(bytes, 1_048_576)} MiB)"

  defp bound(bytes, _absent) when is_integer(bytes),
    do: "#{Prima.Bytes.format(bytes)} (#{bytes} bytes)"

  defp bound(nil, absent), do: absent

  defp exact(bytes) when is_integer(bytes), do: Integer.to_string(bytes)
  defp exact(nil), do: nil

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # ============================================================================
  # Acts on a stored program
  # ============================================================================

  # A program is released and started again at a new epoch.
  defp handle_restart(ctx, args) do
    with {:ok, name} <- name_arg(args),
         {:ok, row} <- program_row(ctx, name),
         :ok <- if(row.enabled, do: :ok, else: {:error, disabled(name)}) do
      case Arca.ProgramStorage.bump_epoch(actor(ctx), row.id, row.epoch) do
        {:ok, restarted} ->
          stop_process(ctx, name)
          {:ok, ctx |> connect(restarted) |> Map.put(:action, "restarted")}

        {:error, :stale_epoch} ->
          {:error, {:conflict, "Program '#{name}' changed while restarting — retry"}}

        {:error, :not_found} ->
          {:error, {:not_found, "Program", name}}

        {:error, :not_owner} = refused ->
          refused

        {:error, _reason} ->
          {:error, {:unavailable, "The program store"}}
      end
    end
  end

  # A person's start of a program on a terminal: the session is the
  # caller's athanor's and person's (`Opus.Programs.start/3`), which every
  # later act on it reaches directly, under the same person's standing.
  # With `reuse`, the person's own oldest running session of the row is
  # attached instead when one runs, so one kept folder never runs two of
  # it from Set up; sessions that cannot be read refuse the open, and so
  # does one still opening, which runs nothing yet to attach to.
  defp handle_open(ctx, args) do
    with {:ok, name} <- name_arg(args),
         {:ok, words} <- open_args(args),
         {:ok, rows} <- open_size(args, "rows", 24),
         {:ok, cols} <- open_size(args, "cols", 80),
         {:ok, row} <- program_row(ctx, name),
         {:ok, running} <- own_running(ctx, row, args["reuse"] == true) do
      case running do
        %{session: session} ->
          {:ok, %{session: session, program: name, attached: true}}

        nil ->
          case Opus.Programs.start(ctx, row.id, %{rows: rows, cols: cols, args: words}) do
            {:ok, session} -> {:ok, %{session: session, program: name, attached: false}}
            {:error, reason} -> {:error, open_refusal(reason, name)}
          end
      end
    end
  end

  defp own_running(_ctx, _row, false), do: {:ok, nil}

  defp own_running(ctx, %{id: row_id}, true) do
    case Opus.Programs.running(ctx) do
      {:ok, sessions} ->
        # A sign-in of the program is no terminal of its own to attach to.
        case Enum.filter(
               sessions,
               &match?(%{by: :person, row_id: ^row_id, sign_in: false}, &1)
             ) do
          [] ->
            {:ok, nil}

          own ->
            case Enum.find(own, &(&1[:opening] != true)) do
              nil -> {:error, still_opening()}
              running -> {:ok, running}
            end
        end

      {:error, reason} ->
        {:error, programs_refusal(reason, "Your running sessions")}
    end
  end

  # A reuse that finds only the person's sessions still opening attaches
  # to none, since none runs yet, and starts none beside them.
  defp still_opening,
    do: {:conflict, "Your session of this program is still starting: try again in a moment."}

  # The words are wrapped as they enter, so nothing that prints this
  # process's state or a message of it prints them.
  defp open_args(%{"terminal_args" => words}) when is_list(words) do
    if Enum.all?(words, &is_binary/1),
      do: {:ok, Opus.Programs.Words.new(words)},
      else: {:error, {:invalid_argument, "terminal_args are words of text"}}
  end

  defp open_args(%{"terminal_args" => nil}), do: {:ok, Opus.Programs.Words.new([])}

  defp open_args(%{"terminal_args" => _}),
    do: {:error, {:invalid_argument, "terminal_args are words of text"}}

  defp open_args(_args), do: {:ok, Opus.Programs.Words.new([])}

  defp open_size(args, key, default) do
    case Map.get(args, key) do
      nil -> {:ok, default}
      n when is_integer(n) -> {:ok, n}
      _ -> {:error, {:invalid_argument, "#{key} is a whole number of characters"}}
    end
  end

  defp open_refusal(:not_found, name), do: {:not_found, "Program", name}
  defp open_refusal(:disabled, name), do: disabled(name)

  defp open_refusal(:invalid_size, _name),
    do: {:invalid_argument, "rows and cols are each 1 to 1000"}

  defp open_refusal(:invalid_args, _name),
    do:
      {:invalid_argument,
       "terminal_args are at most 64 words, each at most 4096 bytes of text with no NUL"}

  defp open_refusal(:not_standing, _name), do: :not_standing
  defp open_refusal(reason, name), do: programs_refusal(reason, "Opening #{name}")

  # Every session in the row's home ends and it is made again empty, under
  # the same uid. A home the service is still making, for a program's start
  # or an earlier change, is `conflict`: busy, told apart from a service
  # that does not answer.
  # A call that names the row it was drawn for resets that row's home
  # alone, the home being the row's by its id. Its answer names the
  # folder it emptied, by the program and the row the reset acted on.
  @doc """
  What emptying a program's folder takes beyond what the sentence says:
  the program itself, for a row whose program runs from that folder
  (`Opus.Programs.Definition.in_folder?/1`), which must be installed
  again. Nothing more for any other row.
  """
  @spec described_reset_home(Context.t(), map()) :: {:ok, map()} | {:error, term()}
  def described_reset_home(%Context{} = ctx, args) do
    with {:ok, name} <- name_arg(args),
         {:ok, row} <- program_row(ctx, name) do
      details =
        if Definition.in_folder?(row),
          do: %{
            "consequences" =>
              "#{program_title(row)} itself, which runs from this folder, and must be installed again"
          },
          else: %{}

      {:ok, %{details: details, takes: %{}}}
    end
  end

  @doc "What a folder reset emptied, read from its answer."
  @spec described_reset_home(Context.t(), map(), map()) :: {:ok, map()}
  def described_reset_home(_ctx, _args, %{emptied: emptied}),
    do: {:ok, %{details: %{"emptied" => emptied}, kept: %{emptied: emptied}}}

  defp program_title(%{name: name}) do
    case Definition.brain(name) do
      %{title: title} -> title
      nil -> name
    end
  end

  defp handle_reset_home(ctx, args) do
    with {:ok, name} <- name_arg(args),
         {:ok, row} <- program_row(ctx, name),
         :ok <- still_shown(row, args),
         :ok <- kept(row) do
      case Opus.Programs.home(ctx.instance, ctx.athanor_id, row.id, :reset) do
        :ok ->
          {:ok, %{reset: name, id: row.id, emptied: "#{name}'s folder (#{row.id})"}}

        {:error, :conflict} ->
          {:error,
           {:conflict,
            "The program is starting or its folder is being changed. " <>
              "Try again when that has finished."}}

        {:error, reason} ->
          {:error, programs_refusal(reason, "The folder reset")}
      end
    end
  end

  # The row is read by name under the caller and must be the one their
  # page showed, by its id and epoch: a press on a page left open while the
  # row was replaced or changed runs nothing. Its answer is the versions
  # before and after, or the driver's own words.
  defp handle_upgrade(ctx, args) do
    with {:ok, name, row} <- shown_program(ctx, args) do
      case Opus.Brain.update(ctx, row.id, row.epoch) do
        {:ok, %{after: nil} = did} ->
          {:ok, did |> Map.delete(:after) |> Map.put(:name, name)}

        {:ok, %{change: _change, before: _before, after: _after} = did} ->
          {:ok, Map.put(did, :name, name)}

        {:error, reason} ->
          {:error, brain_refusal(reason, name, :update)}
      end
    end
  end

  defp handle_status(ctx, args) do
    with {:ok, name, row} <- shown_program(ctx, args) do
      case Opus.Brain.status(ctx, row.id, row.epoch) do
        {:ok, standing} ->
          {:ok, standing |> Map.delete(:unanswered) |> Map.put(:name, name)}

        {:error, reason} ->
          {:error, brain_refusal(reason, name, :status)}
      end
    end
  end

  # A sign-in's page goes to the caller alone, under a key every log and
  # the request's record redact (`auth_link`, `Prima.Sanitizer`), so it is
  # not kept.
  defp handle_sign_in(ctx, args) do
    with {:ok, name, row} <- shown_program(ctx, args) do
      case Opus.Brain.sign_in(ctx, row.id, row.epoch) do
        {:ok, %{way: way, link: link}} ->
          {:ok, %{name: name, way: way, auth_link: link}}

        {:error, reason} ->
          {:error, brain_refusal(reason, name, :sign_in)}
      end
    end
  end

  defp handle_sign_in_code(ctx, args) do
    with {:ok, name, row} <- shown_program(ctx, args),
         {:ok, code} <- code_arg(args) do
      case Opus.Brain.code(ctx, row.id, row.epoch, code) do
        {:ok, %{account: account, plan: plan}} ->
          {:ok, %{name: name, account: account, plan: plan}}

        {:error, reason} ->
          {:error, brain_refusal(reason, name, :sign_in)}
      end
    end
  end

  defp code_arg(%{"code" => code}) when is_binary(code) and code != "", do: {:ok, code}
  defp code_arg(%{"code" => code}) when code in [nil, ""], do: {:ok, nil}
  defp code_arg(%{"code" => _code}), do: {:error, {:invalid_argument, "code must be a string"}}
  defp code_arg(_args), do: {:ok, nil}

  defp shown_program(ctx, args) do
    with {:ok, name} <- name_arg(args),
         {:ok, id, epoch} <- shown_row(args),
         {:ok, row} <- program_row(ctx, name),
         :ok <- shown(row, id, epoch),
         do: {:ok, name, row}
  end

  defp shown_row(%{"id" => id, "epoch" => epoch})
       when is_binary(id) and id != "" and is_integer(epoch),
       do: {:ok, id, epoch}

  defp shown_row(_args),
    do: {:error, {:invalid_argument, "Missing required parameters: id and epoch"}}

  defp shown(%{id: id, epoch: epoch}, id, epoch), do: :ok
  defp shown(%{name: name}, _id, _epoch), do: {:error, changed_since_shown(name)}

  defp changed_since_shown(name),
    do: {:conflict, "#{name} changed since the page showed it; open Programs again."}

  # A brain's act refused, in the act's own words.
  defp brain_refusal({:refused, reason}, _name, _act), do: {:conflict, reason}
  defp brain_refusal(:row_changed, name, _act), do: changed_since_shown(name)
  defp brain_refusal(:row_not_found, name, _act), do: changed_since_shown(name)

  defp brain_refusal(reason, name, act) when reason in [:not_a_brain_row, :no_driver],
    do:
      {:invalid_argument,
       "'#{name}' is not a program a brain drives, so CYFR does not #{act_words(act)}."}

  defp brain_refusal(:disabled, name, act),
    do: {:invalid_argument, "'#{name}' is turned off: turn it on to #{act_words(act)}."}

  defp brain_refusal(:lost, _name, :update),
    do:
      {:timeout,
       "The update's answer did not come, so whether it finished is not known. " <>
         "The version shows again after the program's next start."}

  defp brain_refusal(:lost, name, :sign_in),
    do: {:timeout, "#{name}'s sign-in did not answer in time; sign in again."}

  defp brain_refusal(:lost, name, :check),
    do: {:timeout, "#{name} did not answer CYFR's check in time."}

  defp brain_refusal(:lost, name, :status),
    do: {:timeout, "#{name} did not answer in time."}

  defp brain_refusal(:installing, name, _act),
    do: {:conflict, "#{name} is being installed. Try again once that is over."}

  defp brain_refusal(:not_installed, name, _act),
    do: {:conflict, "#{name} is not installed. Install it first."}

  defp brain_refusal(:not_signed_in, name, _act),
    do: {:conflict, "#{name} says it is not signed in. Sign in again."}

  # A brain's program is checked only for a person at a screen
  # (`Opus.Brain.check/3`), whatever the row's state: turned off, a brain
  # the Aqua page does not list, never checked. The sentence names no
  # control, since none is offered for every such row.
  defp brain_refusal(:not_interactive, name, :check),
    do:
      {:conflict,
       "CYFR checks #{name} only when a person signed in at a screen asks, and this call " <>
         "is not from one."}

  defp brain_refusal(:no_sign_in, name, _act),
    do: {:conflict, "No sign-in of #{name} is under way here; sign in again."}

  defp brain_refusal(:invalid_code, _name, _act),
    do:
      {:invalid_argument,
       "That is not a code CYFR can pass on: paste the page's code on one line."}

  defp brain_refusal(reason, name, act),
    do: programs_refusal(reason, "#{act_doing(act)} #{name}")

  defp act_words(:update), do: "update it"
  defp act_words(:sign_in), do: "sign it in"
  defp act_words(:check), do: "check it"
  defp act_words(:status), do: "ask how it stands"

  defp act_doing(:update), do: "Updating"
  defp act_doing(:sign_in), do: "Signing in"
  defp act_doing(:check), do: "Checking"
  defp act_doing(:status), do: "Asking"

  # An administrator's removal of an archived person's disk. Every answer
  # is said here, once: done, still finishing, refused with nothing
  # changed, or unknown, which is neither done nor failed.
  defp handle_remove_disk(ctx, %{"person" => person}) when is_binary(person) and person != "" do
    case Opus.Programs.remove_disk(ctx, person) do
      {:ok, %{disk: disk, name: name, threads: threads} = removal} ->
        {:ok,
         %{
           person: removal.person,
           disk: Atom.to_string(disk),
           message: disk_words(disk, whose(name)) <> threads_words(threads)
         }}

      {:error, reason} ->
        {:error, disk_refusal(reason)}
    end
  end

  defp handle_remove_disk(_ctx, _args),
    do: {:error, {:invalid_argument, "Missing required parameter: person"}}

  defp disk_words(:removed, whose), do: "#{whose} disk is removed."

  defp disk_words(:removing, whose),
    do:
      "#{whose} disk is being removed and is not finished yet. Nothing of theirs can start " <>
        "meanwhile. CYFR goes on with it, and tries again each time it starts. Ask again to see " <>
        "whether it is done."

  defp threads_words(:forgotten), do: ""

  defp threads_words(:unforgotten),
    do: " CYFR could not check every thread's saved session. Ask again to clear any that remain."

  defp disk_refusal({:not_archived, name}),
    do:
      {:conflict,
       "Only an archived athanor's disk can be removed, and #{whose(name, :mid)} athanor is open."}

  defp disk_refusal({:busy, name}),
    do:
      {:conflict,
       "Nothing was removed: something of #{whose(name, :mid)} is still starting or changing, " <>
         "or their disk is already being removed. Ask again in a minute."}

  defp disk_refusal({:unanswered, name}), do: Opus.Programs.unknown_removal(name)

  # Nothing was sent, so nothing was removed, each with its own reason:
  # no controller here to send it, no answer from the programs' machine to
  # the greeting it waited behind, or the athanor unread just before.
  defp disk_refusal(:backends_not_configured),
    do: not_sent("CYFR could not send the removal")

  defp disk_refusal(:backends_unavailable),
    do: not_sent("the programs' machine could not be reached")

  defp disk_refusal(:athanor_unread), do: not_sent("the athanor could not be read")

  # The gate's, the confirmation's and the stores' own, as they are.
  defp disk_refusal(reason), do: reason

  defp not_sent(why) do
    refusal = Prima.Refusal.classify({:unavailable, "The disk's removal"})
    %{refusal | message: "Nothing was removed: #{why}. Ask again in a minute."}
  end

  # Whose disk, by the person's @name, else as the person.
  defp whose(name), do: whose(name, :start)
  defp whose(name, _at) when is_binary(name), do: name <> "'s"
  defp whose(nil, :start), do: "The person's"
  defp whose(nil, :mid), do: "the person's"

  defp program_row(ctx, name) do
    case Arca.ProgramStorage.get(actor(ctx), name) do
      {:ok, row} -> {:ok, row}
      {:error, :not_found} -> {:error, {:not_found, "Program", name}}
      {:error, _reason} -> {:error, {:unavailable, "The program store"}}
    end
  end

  defp kept(%{home: "kept"}), do: :ok

  defp kept(%{name: name}),
    do: {:error, {:invalid_argument, "'#{name}' keeps no home: only a kept program's resets"}}

  # ============================================================================
  # Reads
  # ============================================================================

  # What is known of a brain's program, as its last status answered it, read
  # without asking it (`Opus.Brain.known/3`): its version
  # and its account, each nil while nothing is known. Any other row has
  # neither.
  defp known(ctx, row) do
    if Opus.Brain.brain_row?(row),
      do: Map.take(Opus.Brain.known(ctx, row.id, row.epoch), [:version, :account]),
      else: %{}
  end

  defp handle_list(ctx) do
    case Arca.ProgramStorage.list(actor(ctx)) do
      {:ok, rows} ->
        programs =
          Enum.map(rows, fn row ->
            # Listing reads; it does not connect. An mcp program never used
            # reports disconnected here; get and a call start it on demand.
            status = live_status(row, ctx)

            %{
              name: row.name,
              # The row as read, which an act on that row names (`upgrade`),
              # and whether a brain runs in it (`Opus.Brain.brain_row?/1`).
              id: row.id,
              epoch: row.epoch,
              brain: Opus.Brain.brain_row?(row),
              talk: row.talk,
              home: row.home,
              enabled: row.enabled,
              status: format_status(status),
              tool_count: format_tool_count(status),
              # The vault entries this program's env draws on, by name only
              # — so an entry can show who consumes it before someone
              # revokes it out from under a program.
              vault_refs: vault_refs(row)
            }
            |> Map.merge(known(ctx, row))
          end)

        {:ok, %{programs: programs, count: length(programs)}}

      {:error, reason} ->
        Logger.warning("[Opus.Programs.Operations] failed to list programs: #{inspect(reason)}")
        {:error, {:unavailable, "The program store"}}
    end
  end

  defp handle_get(ctx, args) do
    with {:ok, name} <- name_arg(args),
         {:ok, row} <- program_row(ctx, name) do
      # An enabled mcp program is started, so its status reflects reality.
      if row.enabled and row.talk == "mcp", do: Mcp.started(row, ctx)

      # Asked once, so the row's status and its programs say the same.
      service = service_status(ctx, row)
      status = live_status(row, ctx, service)

      tools =
        with %{status: :ready} <- status,
             {:ok, tools} <- Mcp.get_tools(ctx.instance, name, ctx.athanor_id) do
          tools
        else
          _ -> []
        end

      {:ok,
       Map.merge(summary(row, %{}), %{
         enabled: row.enabled,
         config: readable_config(row),
         status: format_status(status),
         server_info: format_server_info(status),
         tools: tools,
         programs: reported(service),
         warnings: warnings(row)
       })}
    end
  end

  # What the backends service reports for a program: status, restarts,
  # the last crash, a scratch program's masked stderr tail or a kept one's
  # stderr length alone (a kept home's contents are the person's), its
  # home, the bytes its kept homes hold, whether one is over its cap and
  # its running sessions. Nil for a disabled program, which nothing runs
  # (the box's fence refuses it), or when the service runs nothing for it.
  defp service_status(_ctx, %{enabled: false}), do: {:ok, nil}

  defp service_status(ctx, row),
    do: Opus.Programs.status(ctx.instance, ctx.athanor_id, row.id)

  defp reported({:ok, %{"programs" => programs}}), do: programs
  defp reported(_none_or_unread), do: nil

  defp handle_test(ctx, args) do
    with {:ok, name} <- name_arg(args),
         {:ok, row} <- program_row(ctx, name) do
      cond do
        row.talk == "brain" -> check(ctx, row)
        row.talk != "mcp" -> {:error, untalked(row)}
        not row.enabled -> {:error, disabled(name)}
        true -> reconnected(ctx, row)
      end
    end
  end

  defp reconnected(ctx, %{name: name} = row) do
    with {:ok, _pid} <- Mcp.started(row, ctx),
         {:ok, _status} <- Mcp.reinitialize(ctx.instance, name, ctx.athanor_id) do
      status = Mcp.status(ctx.instance, name, ctx.athanor_id)

      {:ok,
       %{
         name: name,
         status: format_status(status),
         tool_count: format_tool_count(status),
         server_info: format_server_info(status)
       }}
    else
      {:error, reason} -> {:error, error_text(reason)}
    end
  end

  # A brain's program is tested by one short message of its own: ready, or
  # a refusal in the driver's words.
  defp check(ctx, %{name: name} = row) do
    case Opus.Brain.check(ctx, row.id, row.epoch) do
      :ok -> {:ok, %{name: name, status: "ready"}}
      {:error, reason} -> {:error, brain_refusal(reason, name, :check)}
    end
  end

  # One program by name, or every enabled one by all: true, never both;
  # a call that names neither, or a blank name, refreshes nothing.
  defp handle_refresh(ctx, args) do
    case args do
      %{"name" => name} = args when is_binary(name) and not is_map_key(args, "all") ->
        if String.trim(name) == "", do: {:error, unnamed_refresh()}, else: refresh_one(ctx, name)

      %{"all" => true} = args when not is_map_key(args, "name") ->
        refresh_all(ctx)

      _ ->
        {:error, unnamed_refresh()}
    end
  end

  # A name blank after trimming is no name, as an empty one is.
  defp unnamed_refresh,
    do:
      {:invalid_argument,
       "Name one program to refresh, or send all: true for every enabled one, not both"}

  defp refresh_one(ctx, name) do
    with {:ok, row} <- program_row(ctx, name) do
      cond do
        row.talk != "mcp" ->
          {:error, untalked(row)}

        not row.enabled ->
          {:error, disabled(name)}

        true ->
          case refreshed(ctx, row) do
            {:ok, _} ->
              changed(ctx)
              {:ok, %{refreshed: [name]}}

            {:error, reason} ->
              {:error, "Failed to refresh #{name}: #{error_text(reason)}"}
          end
      end
    end
  end

  defp refreshed(ctx, row) do
    case Mcp.started(row, ctx) do
      {:ok, _pid} -> Mcp.reinitialize(ctx.instance, row.name, ctx.athanor_id)
      {:error, reason} -> {:error, reason}
    end
  end

  # Every enabled mcp program, in parallel with a concurrency limit.
  defp refresh_all(ctx) do
    case Arca.ProgramStorage.list(actor(ctx)) do
      {:ok, rows} ->
        results =
          rows
          |> Enum.filter(&(&1.enabled and &1.talk == "mcp"))
          |> Task.async_stream(fn row -> {row.name, refreshed(ctx, row)} end,
            max_concurrency: 10,
            timeout: 60_000,
            on_timeout: :kill_task,
            ordered: false
          )
          |> Enum.map(fn
            {:ok, {name, {:ok, _}}} -> {name, :ok}
            {:ok, {name, {:error, reason}}} -> {name, {:error, reason}}
            {:exit, reason} -> {"unknown", {:error, reason}}
          end)

        refreshed = for {name, :ok} <- results, do: name
        # Client-visible, so it says what failed and not what the refusal
        # was carrying.
        failed =
          for {name, {:error, r}} <- results do
            Logger.warning("[Opus.Programs.Operations] refresh failed for #{name}: #{inspect(r)}")

            %{name: name, error: Sanctum.Refusals.render(r)}
          end

        if refreshed != [], do: changed(ctx)

        {:ok, %{refreshed: refreshed, failed: failed}}

      {:error, reason} ->
        Logger.warning("[Opus.Programs.Operations] failed to list programs: #{inspect(reason)}")
        {:error, {:unavailable, "The program store"}}
    end
  end

  # Only a program CYFR speaks MCP to has tools to test or refresh, and
  # only a brain's is checked by its brain: any other is refused with this,
  # before any word on its being disabled.
  defp untalked(%{name: name, talk: talk}),
    do:
      {:invalid_argument,
       "'#{name}' talks #{talk}: CYFR speaks MCP only to an mcp program, so it has no tools to test or refresh"}

  # A disabled program is started by nothing: enabling it is the one way back.
  defp disabled(name), do: {:invalid_argument, "Program '#{name}' is disabled — enable it first"}

  # Enabling and disabling ask no confirmation, though `enabled` is in the
  # definition's digest: the one stated exception to the rule that a moved
  # digest asks (`confirm_change/4`). Disabling only stops the program;
  # enabling brings back exactly the definition last confirmed, since
  # every change made while it was disabled was confirmed itself.
  # A program already in the state asked for changes nothing: no epoch,
  # no stop, answered `changed: false`. A disable that moves it ends what
  # runs in it, asks nothing more, and answers the sessions it ended, as
  # each answered its end, and apart those that did not confirm it in
  # time (`Opus.Programs.end_sessions/3`).
  defp handle_enable_disable(ctx, args, enabled) do
    action_name = if enabled, do: "enable", else: "disable"

    with {:ok, name} <- name_arg(args) do
      case Arca.ProgramStorage.set_enabled(actor(ctx), name, enabled) do
        {:ok, {row, false}} ->
          {:ok, toggled(row, action_name, false)}

        {:ok, {row, true}} ->
          stop_process(ctx, name)
          {ended, unconfirmed} = if enabled, do: {[], []}, else: ended_sessions(ctx, row)
          changed(ctx)

          {:ok,
           row
           |> toggled(action_name, true)
           |> Map.merge(%{ended: ended, unconfirmed: unconfirmed})}

        {:error, :not_found} ->
          {:error, {:not_found, "Program", name}}

        {:error, reason} ->
          {:error, "Failed to #{action_name} the program: #{error_text(reason)}"}
      end
    end
  end

  defp toggled(row, action_name, changed?),
    do: %{
      name: row.name,
      enabled: row.enabled,
      epoch: row.epoch,
      action: "#{action_name}d",
      changed: changed?
    }

  defp ended_sessions(ctx, row) do
    {ended, unconfirmed} = Opus.Programs.end_sessions(ctx.instance, ctx.athanor_id, row.id)

    {for(session <- ended, do: %{session: session.session, by: Atom.to_string(session.by)}),
     unconfirmed}
  end

  defp name_arg(%{"name" => name}) when is_binary(name) and name != "", do: {:ok, name}
  defp name_arg(_args), do: {:error, {:invalid_argument, "Missing required parameter: name"}}

  defp actor(ctx), do: Sanctum.Context.actor(ctx)

  defp stop_process(ctx, name), do: Mcp.stop(ctx.instance, name, ctx.athanor_id)

  # A program row was written: the athanor's listing of outside tools is
  # read again, and `programs.changes` hears it.
  defp changed(ctx) do
    Mcp.listing_moved(ctx.instance, ctx.athanor_id)
    actor = actor(ctx)

    Cyfr.Bus.broadcast(
      actor,
      Cyfr.Bus.program_rows(actor),
      Cyfr.Bus.ProgramRows.new(actor, :changed)
    )
  end

  # The definition as `get` shows it: its command and env as stored (env
  # values are vault templates or the non-secret literals
  # `Opus.Programs.Definition` allows), the timeout its client waits, the
  # keys a connection's config shares when set, and its settings.
  defp readable_config(row) do
    %{
      "command" => row.command,
      "env" => row.env || %{},
      "timeout_ms" => row.timeout_ms || Mcp.default_timeout_ms(),
      "tool_patterns" => row.tool_patterns,
      "console" => if(row.console, do: true)
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.merge(Definition.settings(row))
  end

  # The vault entry names a program's env templates reference.
  defp vault_refs(row), do: Definition.entry_names(Definition.of_row(row))

  # A disabled row is stopped whatever a client stopping for it last said:
  # nothing starts it again until it is enabled.
  defp live_status(row, ctx, service \\ nil)

  defp live_status(%{enabled: false}, _ctx, _service), do: :stopped

  defp live_status(%{talk: "mcp"} = row, ctx, _service),
    do: Mcp.status(ctx.instance, row.name, ctx.athanor_id)

  # A brain's program stands as its last check answered, read from what is
  # known of it, as the Aqua page's Check says it (`Opus.Brain.known/3`):
  # listing asks the program nothing. CYFR connects to no other program:
  # one on a terminal, or the browser, runs or does not, as the backends
  # service says of it, to a key as to its person.
  # `service` is that answer where the caller has read it.
  defp live_status(row, ctx, service) do
    if Opus.Brain.brain_row?(row),
      do: {:checked, Opus.Brain.known(ctx, row.id, row.epoch).checked},
      else: {:runs, service || service_status(ctx, row)}
  end

  defp format_status(:stopped), do: "stopped"
  defp format_status(%{status: status}), do: to_string(status)
  defp format_status(:disconnected), do: "disconnected"

  defp format_status({:runs, {:ok, %{"programs" => programs}}}) do
    said = Enum.map(programs, & &1["status"])
    Enum.find(["running", "failed"], "not running", &(&1 in said))
  end

  defp format_status({:runs, answer})
       when answer in [{:ok, nil}, {:error, :backends_not_configured}],
       do: "not running"

  defp format_status({:checked, %{ready: true}}), do: "ready"
  defp format_status({:checked, %{ready: false}}), do: "check failed"
  defp format_status({:checked, nil}), do: "not checked"
  defp format_status(_), do: "unknown"

  defp format_tool_count(%{tool_count: count}), do: count
  defp format_tool_count(_), do: 0

  defp format_server_info(%{server_info: info}), do: info
  defp format_server_info(_), do: nil
end
