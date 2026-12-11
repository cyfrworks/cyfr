# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# Credo's configuration: the warning category and each further check that
# holds a rule of AGENTS.md, run as `mix credo --strict` by the save and
# handoff stages and CI. Any finding fails the run.

%{
  configs: [
    %{
      name: "default",
      files: %{
        included: [
          "lib/",
          "src/",
          "test/",
          "web/",
          "apps/*/lib/",
          "apps/*/src/",
          "apps/*/test/",
          "apps/*/web/"
        ],
        excluded: [~r"/_build/", ~r"/deps/", ~r"/node_modules/"]
      },
      # The project's own checks, under tests/credo with their tests.
      requires: ["tests/credo/sleep_reason.ex"],
      strict: true,
      checks: %{
        enabled: [
          # The warning category, every check of it, the ones Credo leaves
          # off by default among them, except two that would do nothing:
          # LazyLogging runs only on Elixir before 1.7, and ForbiddenModule
          # forbids nothing until it is given modules.
          {Credo.Check.Warning.ApplicationConfigInModuleAttribute, []},
          {Credo.Check.Warning.BoolOperationOnSameValues, []},
          {Credo.Check.Warning.Dbg, []},
          {Credo.Check.Warning.ExpensiveEmptyEnumCheck, []},
          {Credo.Check.Warning.IExPry, []},
          {Credo.Check.Warning.IoInspect, []},
          {Credo.Check.Warning.LeakyEnvironment, []},
          {Credo.Check.Warning.MapGetUnsafePass, []},
          {Credo.Check.Warning.MissedMetadataKeyInLoggerConfig, []},
          {Credo.Check.Warning.MixEnv, []},
          {Credo.Check.Warning.OperationOnSameValues, []},
          {Credo.Check.Warning.OperationWithConstantResult, []},
          {Credo.Check.Warning.RaiseInsideRescue, []},
          {Credo.Check.Warning.SpecWithStruct, []},
          # 36 is the field count of Sanctum.Context, the widest struct:
          # every caller's identity, standing, the frame a call came from and
          # the run a frame's invoke starts.
          {Credo.Check.Warning.StructFieldAmount, [max_fields: 36]},
          {Credo.Check.Warning.UnsafeExec, []},
          {Credo.Check.Warning.UnsafeToAtom, []},
          {Credo.Check.Warning.UnusedEnumOperation, []},
          {Credo.Check.Warning.UnusedFileOperation, []},
          {Credo.Check.Warning.UnusedKeywordOperation, []},
          {Credo.Check.Warning.UnusedListOperation, []},
          {Credo.Check.Warning.UnusedMapOperation, []},
          {Credo.Check.Warning.UnusedPathOperation, []},
          {Credo.Check.Warning.UnusedRegexOperation, []},
          {Credo.Check.Warning.UnusedStringOperation, []},
          {Credo.Check.Warning.UnusedTupleOperation, []},
          {Credo.Check.Warning.WrongTestFileExtension, []},
          {Credo.Check.Warning.WrongTestFilename, []},
          # "An intentional exception carries its reason", and skipped
          # checks are reported precisely: a skipped test says why.
          {Credo.Check.Design.SkipTestWithoutComment, []},
          # "Comments explain non-obvious invariants ... Change history,
          # incident histories, phase IDs and plan references belong in
          # commit messages or separate design material": a TODO or FIXME is
          # a plan note in the source.
          {Credo.Check.Design.TagTODO, []},
          {Credo.Check.Design.TagFIXME, []},
          # "Concurrent tests synchronize on observable events or bounded
          # condition checks": a sleep in a test says why a clock is right.
          {Cyfr.Credo.SleepReason, []}
        ]
      }
    }
  ]
}
