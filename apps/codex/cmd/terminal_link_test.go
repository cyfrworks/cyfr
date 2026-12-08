// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"testing"
)

// macAppStandIn is macOS run by the installed app's own cyfr, here, with
// nothing at the link's place, a stand-in for it, and no cyfr in a new
// terminal; scripts records what each administrator dialog was asked to
// run, refused what it answers.
type macAppStandIn struct {
	link, cyfr string
	inTerminal bool
	scripts    []string
	refused    error
}

func standInMacApp(t *testing.T) *macAppStandIn {
	t.Helper()
	m := &macAppStandIn{link: filepath.Join(t.TempDir(), "bin", "cyfr"), cyfr: filepath.Join(t.TempDir(), "cyfr")}
	if err := os.WriteFile(m.cyfr, []byte("the app's cyfr"), 0o755); err != nil {
		t.Fatal(err)
	}
	saved, savedLink, savedSelf, savedCyfr := machine, usrLocalLink, selfExecutable, appCyfr
	t.Cleanup(func() { machine, usrLocalLink, selfExecutable, appCyfr = saved, savedLink, savedSelf, savedCyfr })
	usrLocalLink = m.link
	selfExecutable = func() (string, error) { return m.cyfr, nil }
	appCyfr = func() (string, error) { return m.cyfr, nil }
	machine.system = func() string { return "darwin" }
	machine.cyfrInTerminal = func() bool { return m.inTerminal }
	machine.asAdministrator = func(script string) error {
		m.scripts = append(m.scripts, script)
		return m.refused
	}
	return m
}

func linkSteps() []string {
	var steps []string
	linkForTerminal(func(s string) { steps = append(steps, s) })
	return steps
}

// Set up and start on macOS, by the app's own cyfr, where no cyfr is in
// Terminal: it says what it is about to do, then asks macOS's
// administrator dialog once to link the app's cyfr, with the fixed script
// alone. A dialog cancelled says cyfr is not in Terminal.
func TestTheMacAppLinksItsCyfrForTerminalOnce(t *testing.T) {
	for name, c := range map[string]struct {
		refused error
		steps   []string
	}{
		"allowed":   {nil, []string{setupStepTerminal}},
		"cancelled": {errors.New("exit status 1"), []string{setupStepTerminal, setupStepNoTerminal}},
	} {
		t.Run(name, func(t *testing.T) {
			m := standInMacApp(t)
			m.refused = c.refused
			if got := linkSteps(); !slices.Equal(got, c.steps) {
				t.Errorf("said %q, want %q", got, c.steps)
			}
			if want := []string{terminalLinkScript(m.cyfr)}; !slices.Equal(m.scripts, want) {
				t.Errorf("the dialog was asked %q, want %q", m.scripts, want)
			}
		})
	}
}

// Nothing is asked or linked where cyfr is in Terminal already, by any
// file at the link's place or a cyfr a new terminal finds; where this
// program is not the installed app's cyfr; and on Linux and Windows.
func TestTheMacAppLinksNothingWhereItNeedNot(t *testing.T) {
	for name, set := range map[string]func(t *testing.T, m *macAppStandIn){
		"a file at the link's place": func(t *testing.T, m *macAppStandIn) {
			if err := os.MkdirAll(filepath.Dir(m.link), 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(filepath.Join(t.TempDir(), "gone"), m.link); err != nil {
				t.Fatal(err)
			}
		},
		"a cyfr in a new terminal": func(_ *testing.T, m *macAppStandIn) { m.inTerminal = true },
		"another program": func(t *testing.T, _ *macAppStandIn) {
			selfExecutable = func() (string, error) { return filepath.Join(t.TempDir(), "cyfr"), nil }
		},
		"Linux":   func(*testing.T, *macAppStandIn) { machine.system = func() string { return "linux" } },
		"Windows": func(*testing.T, *macAppStandIn) { machine.system = func() string { return "windows" } },
	} {
		t.Run(name, func(t *testing.T) {
			m := standInMacApp(t)
			set(t, m)
			if got := linkSteps(); got != nil || m.scripts != nil {
				t.Errorf("said %q and asked the dialog %q", got, m.scripts)
			}
		})
	}
}

// The script is fixed text: the app's own paths, quoted, under macOS's
// dialog with CYFR's sentence.
func TestTheLinkScriptIsFixedText(t *testing.T) {
	saved := usrLocalLink
	t.Cleanup(func() { usrLocalLink = saved })
	usrLocalLink = "/usr/local/bin/cyfr"
	want := `do shell script "/bin/mkdir -p '/usr/local/bin' && /bin/ln -s -n '/Applications/CYFR.app/Contents/Resources/cyfr' '/usr/local/bin/cyfr'" with prompt "CYFR links its cyfr command as /usr/local/bin/cyfr, so cyfr up, cyfr down and the rest work in Terminal." with administrator privileges`
	if got := terminalLinkScript("/Applications/CYFR.app/Contents/Resources/cyfr"); got != want {
		t.Errorf("the script is\n%s\nwant\n%s", got, want)
	}
}

// The command root runs makes the folder and the link, and never replaces
// a file: run where a file is, it fails and leaves it as it was; run where
// a link to a folder is, as one may appear while the dialog waits, it
// fails and writes nothing into that folder.
func TestTheLinkCommandNeverReplacesAFile(t *testing.T) {
	m := standInMacApp(t)
	run := func() error { return exec.Command("/bin/sh", "-c", terminalLinkCommand(m.cyfr)).Run() }
	if err := run(); err != nil {
		t.Fatalf("the link was not made: %v", err)
	}
	if to, err := os.Readlink(m.link); err != nil || to != m.cyfr {
		t.Fatalf("the link leads to %q (%v), want %q", to, err, m.cyfr)
	}
	if err := os.Remove(m.link); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(m.link, []byte("someone's cyfr"), 0o755); err != nil {
		t.Fatal(err)
	}
	if run() == nil {
		t.Errorf("the command succeeded over a file that was there")
	}
	if held, err := os.ReadFile(m.link); err != nil || string(held) != "someone's cyfr" {
		t.Errorf("the file there holds %q (%v)", held, err)
	}
	if err := os.Remove(m.link); err != nil {
		t.Fatal(err)
	}
	folder := t.TempDir()
	if err := os.Symlink(folder, m.link); err != nil {
		t.Fatal(err)
	}
	if run() == nil {
		t.Errorf("the command succeeded over a link to a folder")
	}
	if to, err := os.Readlink(m.link); err != nil || to != folder {
		t.Errorf("the link there leads to %q (%v), want %q", to, err, folder)
	}
	if entries, err := os.ReadDir(folder); err != nil || len(entries) != 0 {
		t.Errorf("root wrote %v into the folder the link leads to (%v)", entries, err)
	}
}
