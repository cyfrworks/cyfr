// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// The installer's line goes from each shell file that has it, and nothing else
// of any: not its bytes, not its mode, and not that it is a link.
func TestUninstallTakesTheInstallersLineFromTheShellFiles(t *testing.T) {
	s := newUninstallScenario(t)
	t.Setenv("ZDOTDIR", filepath.Join(s.home, "z"))
	t.Setenv("XDG_CONFIG_HOME", filepath.Join(s.home, "xdg"))
	const line = `export PATH="$HOME/.local/bin:$PATH" ` + pathMark
	before := map[string]string{
		".bashrc":                 "first\n" + line + "\nlast without an end",
		".bash_profile":           line + "\r\n",
		".profile":                "mine alone\n" + `export PATH="$HOME/.local/bin:$PATH"` + "\n",
		"z/.zshrc":                line + "\n\n" + line + "\n",
		"xdg/fish/config.fish":    "set -x A b\n" + `set -gx PATH "$HOME/.local/bin" $PATH ` + pathMark + "\n",
		".config/fish/other.fish": line + "\n",
	}
	after := map[string]string{
		".bashrc": "first\nlast without an end", ".bash_profile": "", ".profile": before[".profile"],
		"z/.zshrc": "\n", "xdg/fish/config.fish": "set -x A b\n", ".config/fish/other.fish": before[".config/fish/other.fish"],
	}
	for name, text := range before {
		s.write(filepath.Join(s.home, name), text)
	}
	// The person keeps one among their other files, and it is theirs alone.
	dots := filepath.Join(s.home, "dots", "zshrc")
	s.write(dots, line+"\n# dots\n")
	if err := os.Chmod(dots, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(dots, filepath.Join(s.home, ".zshrc")); err != nil {
		t.Fatal(err)
	}
	out, err := s.run(true)
	if err != nil {
		t.Fatalf("uninstall = %v\n%s", err, out)
	}
	for name, want := range after {
		if got, err := os.ReadFile(filepath.Join(s.home, name)); err != nil || string(got) != want {
			t.Errorf("%s is %q (%v), want %q", name, got, err, want)
		}
	}
	if got, _ := os.ReadFile(dots); string(got) != "# dots\n" {
		t.Errorf("the linked file is %q", got)
	}
	if info, err := os.Lstat(filepath.Join(s.home, ".zshrc")); err != nil || info.Mode()&os.ModeSymlink == 0 {
		t.Errorf("the link .zshrc is none any more (%v)", err)
	}
	if info, err := os.Stat(dots); err != nil || info.Mode().Perm() != 0o600 {
		t.Errorf("the linked file has the mode %v (%v), want 0600", info.Mode(), err)
	}
	if left, _ := filepath.Glob(filepath.Join(s.home, "*", ".cyfr-*")); len(left) != 0 {
		t.Errorf("left beside the files: %q", left)
	}
	if want := "Removed the line in " + filepath.Join(s.home, ".bashrc") + " that adds the cyfr command to your PATH.\n"; !strings.Contains(out, want) {
		t.Errorf("the uninstall does not say %q:\n%s", want, out)
	}
}

// A program that stays keeps its line: here one that a package installed.
func TestUninstallKeepsTheLineOfAProgramThatStays(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("no package of another system's installs cyfr")
	}
	s := newUninstallScenario(t)
	const line = `export PATH="$HOME/.local/bin:$PATH" ` + pathMark + "\n"
	rc := filepath.Join(s.home, ".bashrc")
	s.write(rc, line)
	records := filepath.Join(os.Getenv("PATH"), "dpkg-query")
	s.write(records, "#!/bin/sh\necho 'cyfr: "+s.self+"'\n")
	if err := os.Chmod(records, 0o755); err != nil {
		t.Fatal(err)
	}
	out, err := s.run(true)
	if err != nil || strings.Contains(out, ".bashrc") {
		t.Fatalf("uninstall = %v\n%s", err, out)
	}
	if got, _ := os.ReadFile(rc); string(got) != line {
		t.Errorf("the line of a program that stays is %q", got)
	}
}
