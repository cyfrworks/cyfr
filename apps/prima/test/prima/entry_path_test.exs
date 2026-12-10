# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Prima.EntryPathTest do
  use ExUnit.Case, async: true

  alias Prima.EntryPath

  doctest Prima.EntryPath

  describe "publisher/1" do
    test "reads back the publisher version_dir/4 lays out, at and below the version" do
      for publisher <- ["local", "acme", "stripe.com", nil] do
        dir = EntryPath.version_dir("r", publisher, "tool", "1.0.0")
        expected = EntryPath.normalize_publisher(publisher)

        assert EntryPath.publisher(dir) == {:ok, expected}
        assert EntryPath.publisher(dir ++ ["src", "lib.rs"]) == {:ok, expected}
      end
    end

    test "reads a publisher directory and anything under it, whatever the domain grammar says" do
      # Positions only: a unit's validity is the Compendium's
      # grammar, and a caller holds a unit that grammar located.
      assert EntryPath.publisher(["entries", "acme"]) == {:ok, "acme"}
      assert EntryPath.publisher(["entries", "acme", "r", "tool"]) == {:ok, "acme"}
    end

    test "a path outside the tree, or above a publisher directory, has none" do
      for segments <- [
            [],
            ["entries"],
            ["reagents", "r", "acme"],
            ["data", "acme", "r", "tool", "1.0.0"],
            ["aqua", "roles", "writer.md"],
            ["aqua", "skills", "tidy", "SKILL.md"]
          ] do
        assert EntryPath.publisher(segments) == :error, inspect(segments)
      end
    end
  end

  describe "path_granted?/2" do
    test "a prefix grant admits what it prefixes and its bare directory, and nothing beside it" do
      grants = ["data/notes/"]

      for path <- ["data/notes/today.md", "data/notes/2026/09/a.md", "data/notes/", "data/notes"] do
        assert EntryPath.path_granted?(path, grants), path
      end

      for path <- ["data/notesheet.md", "data/note", "data", "data/", "data/other/notes/a.md"] do
        refute EntryPath.path_granted?(path, grants), path
      end
    end

    test "any other grant admits exactly the path it spells" do
      grants = ["data/report.md"]

      assert EntryPath.path_granted?("data/report.md", grants)

      for path <- ["data/report.md/", "data/report.md/x", "data/report", "data/report.mdx"] do
        refute EntryPath.path_granted?(path, grants), path
      end
    end

    test "the wildcard admits every path, and no grant admits nothing" do
      for path <- ["", "data/a", "entries/local/r/x/1.0.0/src/lib.rs"] do
        assert EntryPath.path_granted?(path, ["*"]), path
        refute EntryPath.path_granted?(path, []), path
      end

      # A pattern is never read as a glob: only the bare wildcard is one.
      refute EntryPath.path_granted?("data/a", ["data/*"])
      refute EntryPath.path_granted?("data/a", ["*/"])
    end

    test "any grant of several admits, and each side compares as spelled" do
      assert EntryPath.path_granted?("data/b/x", ["data/a/", "data/b/"])

      # Nothing is trimmed or resolved here: the caller refuses an unsafe
      # path first, and a spelling with an empty segment is its own path.
      refute EntryPath.path_granted?("data//notes/a.md", ["data/notes/"])
      refute EntryPath.path_granted?("/data/notes/a.md", ["data/notes/"])
      assert EntryPath.path_granted?("data/notes/../../etc", ["data/notes/"])
    end

    test "a value that is no path or no grant list admits nothing" do
      refute EntryPath.path_granted?(nil, ["*"])
      refute EntryPath.path_granted?("data/a", nil)
      refute EntryPath.path_granted?("data/a", [nil, 7])
    end
  end

  describe "covering_grant/2" do
    test "the exact entry, else the longest folder, else the wildcard" do
      grants = ["*", "data/", "data/notes/", "data/notes/today.md"]

      assert EntryPath.covering_grant("data/notes/today.md", grants) ==
               {:ok, "data/notes/today.md"}

      assert EntryPath.covering_grant("data/notes/tomorrow.md", grants) == {:ok, "data/notes/"}
      assert EntryPath.covering_grant("data/notes", grants) == {:ok, "data/notes/"}
      assert EntryPath.covering_grant("data/other.md", grants) == {:ok, "data/"}
      assert EntryPath.covering_grant("logs/today.txt", grants) == {:ok, "*"}
    end

    test "it answers only an entry path_granted?/2 reads as admitting" do
      grants = ["data/notes/", "data/report.md"]

      for path <- ["data/notesheet.md", "data/report.md/x", "data/", "logs/a"] do
        refute EntryPath.path_granted?(path, grants), path
        assert EntryPath.covering_grant(path, grants) == :none, path
      end

      assert EntryPath.covering_grant("data/a", []) == :none
      assert EntryPath.covering_grant("data/a", ["data/*"]) == :none
      assert EntryPath.covering_grant(nil, ["*"]) == :none
      assert EntryPath.covering_grant("data/a", nil) == :none
    end
  end

  describe "door_path/1" do
    test "a folder keeps its trailing slash" do
      assert EntryPath.door_path("data/notes/") == "data/notes/"
      assert EntryPath.door_path("data/") == "data/"
    end

    test "a file is spelled as it is" do
      assert EntryPath.door_path("data/notes/today.md") == "data/notes/today.md"
    end

    test "an empty path names nothing" do
      for empty <- ["", "/", "//", "///"] do
        assert EntryPath.door_path(empty) == nil, inspect(empty)
      end
    end

    test "an absolute path is not the door's" do
      assert EntryPath.door_path("/data/notes/") == nil
      assert EntryPath.door_path("/etc/passwd") == nil
    end

    test "a path the door's check refuses is none" do
      for unsafe <- ["data/../secrets", "../data", "data/./notes", "data/\0/x"] do
        assert EntryPath.door_path(unsafe) == nil, inspect(unsafe)
      end
    end

    test "doubled slashes are trimmed, so a picked path matches the call it covers" do
      assert EntryPath.door_path("data//notes/today.md") == "data/notes/today.md"
      assert EntryPath.door_path("data//notes//") == "data/notes/"
      assert EntryPath.door_path("data///reports") == "data/reports"
    end

    test "anything but a string is none" do
      assert EntryPath.door_path(nil) == nil
      assert EntryPath.door_path(["data"]) == nil
    end
  end
end
