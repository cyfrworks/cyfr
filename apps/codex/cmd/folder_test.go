// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
	"github.com/spf13/cobra"
	"github.com/spf13/pflag"
)

// CYFR's folder is the absolute path CYFR_FOLDER names, else cyfr under
// the account's own folder; a CYFR_FOLDER that is not absolute is refused.
func TestCYFRFolderIsTheSettingOrCyfrInTheAccountsOwnFolder(t *testing.T) {
	own := t.TempDir()
	t.Setenv("HOME", own)
	t.Setenv("USERPROFILE", own)
	t.Setenv(folderVar, "")
	if got, err := cyfrFolder(); err != nil || got != filepath.Join(own, "cyfr") {
		t.Errorf("with CYFR_FOLDER unset the folder is %q (%v), want %q", got, err, filepath.Join(own, "cyfr"))
	}
	named := filepath.Join(t.TempDir(), "elsewhere")
	t.Setenv(folderVar, named+string(filepath.Separator))
	if got, err := cyfrFolder(); err != nil || got != named {
		t.Errorf("with CYFR_FOLDER=%s the folder is %q (%v)", named, got, err)
	}
	t.Setenv(folderVar, "cyfr")
	if got, err := cyfrFolder(); err == nil || !strings.Contains(err.Error(), `CYFR_FOLDER is "cyfr", which is not a full path, so nothing was changed`) {
		t.Errorf("a relative CYFR_FOLDER answered %q, %v", got, err)
	}
}

// openedDirs records each folder the engine is opened in, as the system
// names it.
func openedDirs(t *testing.T) *[]string {
	t.Helper()
	var dirs []string
	opened := openEngine
	openEngine = func(dir string) (stackEngine, error) {
		abs, _ := filepath.Abs(dir)
		real, _ := filepath.EvalSymlinks(abs)
		dirs = append(dirs, real)
		return opened(dir)
	}
	return &dirs
}

// realPath is p as the system names it, through any link.
func realPath(t *testing.T, p string) string {
	t.Helper()
	real, err := filepath.EvalSymlinks(p)
	if err != nil {
		t.Fatal(err)
	}
	return real
}

// cyfr access status, started in another directory, reports the CYFR in
// the folder CYFR_FOLDER names.
func TestAccessStatusReportsTheFoldersCYFRFromAnyDirectory(t *testing.T) {
	s := newAccessProject(t)
	folder, _ := os.Getwd()
	head := access.Head{Browser: "none", Host: "localhost", Port: 4000, Profiles: []string{}}
	s.status = access.Status{Head: head, Words: access.Describe(head, testPrivate), Containers: []access.Container{{Service: "cyfr", Name: "p-cyfr-1", State: "running"}}}
	dirs := openedDirs(t)
	t.Setenv(folderVar, folder)
	t.Chdir(t.TempDir())
	out, err := runCommand(t, t.Context(), "access", "status")
	if err != nil {
		t.Fatalf("access status answered %v", err)
	}
	if !strings.Contains(out, "  cyfr (p-cyfr-1): running\n") {
		t.Errorf("access status printed:\n%s", out)
	}
	if want := []string{realPath(t, folder)}; !slices.Equal(*dirs, want) {
		t.Errorf("access status read the CYFR in %q, want %q", *dirs, want)
	}
}

// Started in one CYFR's folder, with CYFR_FOLDER naming a folder that is
// not there, a command refuses with the one sentence of no CYFR set up in
// that folder, which says no more than it looked at: a CYFR in another
// folder may run. It touches neither folder.
func TestACommandRefusesWhereTheFolderHoldsNoCYFR(t *testing.T) {
	newAccessProject(t)
	here, _ := os.Getwd()
	before := folderFiles(t, here)
	dirs := openedDirs(t)
	absent := filepath.Join(t.TempDir(), "absent")
	t.Setenv(folderVar, absent)
	for _, args := range [][]string{{"access", "status"}, {"down"}, {"backup"}, {"uninstall", "--yes"}, {"access", "browser", "none", "--yes"}} {
		_, err := runCommand(t, t.Context(), args...)
		if want := "No CYFR is set up in the folder " + absent + ": run 'cyfr up' to set one up"; err == nil || err.Error() != want {
			t.Errorf("%s answered %v, want %q", strings.Join(args, " "), err, want)
		}
	}
	if len(*dirs) != 0 {
		t.Errorf("the engine was opened in %q", *dirs)
	}
	if _, err := os.Lstat(absent); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("the folder CYFR_FOLDER names was made (%v)", err)
	}
	if after := folderFiles(t, here); !slices.Equal(after, before) {
		t.Errorf("the folder the commands started in changed:\n%q\nwas\n%q", after, before)
	}
}

// A command line a command refuses, or a machine it cannot run on, is refused
// before CYFR's folder is looked for: a wrong word, an option of another
// kind, two flags that exclude each other, a missing subcommand, a machine
// whose screen cannot show CYFR; a bare cyfr access browser answers with
// its help there.
func TestACommandLineIsRefusedBeforeTheFolderIsLookedFor(t *testing.T) {
	dirs := openedDirs(t)
	absent := filepath.Join(t.TempDir(), "absent")
	t.Setenv(folderVar, absent)
	for _, c := range []struct {
		args []string
		want string
	}{
		{[]string{"access"}, "name what to do: cyfr access browser none, tailnet, domain or proxy"},
		{[]string{"access", "browser", "tls"}, `cyfr access browser takes none, tailnet, domain or proxy; "tls" is none of them`},
		{[]string{"access", "browser", "domain", "--domain", "cyfr.example.com", "--new-node"}, "`--new-node` is for joining a tailnet, and this command chooses `domain`"},
		{[]string{"access", "browser", "domain", "--tailscale-auth-key-file", "key"}, "`--tailscale-auth-key-file` is for joining a tailnet, and this command chooses `domain`"},
		{[]string{"access", "browser", "proxy", "--domain", "cyfr.example.com", "--proxy-hops", "1", "--proxy-cidrs", "10.0.0.0/8"}, "are set none of the others can be"},
		{[]string{"access", "link", "sideways"}, `cyfr access link takes on, off, show or rotate; "sideways" is none of them`},
		{[]string{"restore"}, "accepts 1 arg(s), received 0"},
		{[]string{"access", "screen", "on"}, "`cyfr access screen on` runs at a terminal on Ubuntu 26.04 LTS on amd64 or arm64"},
		{[]string{"access", "screen", "sideways"}, `cyfr access screen takes on or off; "sideways" is neither`},
	} {
		err := runCommandLine(t, c.args...)
		if err == nil || !strings.Contains(err.Error(), c.want) {
			t.Errorf("%s answered %v, want %q", strings.Join(c.args, " "), err, c.want)
		}
	}
	// Typed bare or with more than one word, a command that takes one word
	// answers with these words alone.
	for _, c := range []struct {
		args []string
		want string
	}{
		{[]string{"access", "link"}, "cyfr access link takes on, off, show or rotate"},
		{[]string{"access", "screen"}, "cyfr access screen takes on or off"},
		{[]string{"access", "browser", "none", "tailnet"}, `cyfr access browser takes none, tailnet, domain or proxy; "none tailnet" is more than one word`},
		{[]string{"access", "link", "show", "rotate"}, `cyfr access link takes on, off, show or rotate; "show rotate" is more than one word`},
		{[]string{"access", "screen", "on", "off"}, `cyfr access screen takes on or off; "on off" is more than one word`},
	} {
		if err := runCommandLine(t, c.args...); err == nil || err.Error() != c.want {
			t.Errorf("%s answered %v, want %q", strings.Join(c.args, " "), err, c.want)
		}
	}
	// Typed bare, cyfr access browser, which cyfr up's ending names,
	// answers with its help, as --help does, and exits 0.
	if out, err := runCommand(t, t.Context(), "access", "browser"); err != nil || !strings.HasPrefix(out, "Choose CYFR's browser address") || !strings.Contains(out, "\n  tailnet  ") {
		t.Errorf("cyfr access browser answered %v, printing\n%s\nwant its help", err, out)
	}
	if len(*dirs) != 0 {
		t.Errorf("the engine was opened in %q", *dirs)
	}
	if _, err := os.Lstat(absent); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("the folder CYFR_FOLDER names was made (%v)", err)
	}
}

// folderFiles is every file under dir with its bytes, in order.
func folderFiles(t *testing.T, dir string) []string {
	t.Helper()
	var files []string
	err := filepath.WalkDir(dir, func(p string, d os.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return err
		}
		data, err := os.ReadFile(p)
		files = append(files, p+"\n"+string(data))
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	return files
}

// A relative path a person gives names what it named where they typed it:
// cyfr restore reads the snapshot beside the directory it was started in,
// and cyfr access browser the auth key file there, while each acts on the
// CYFR in the folder CYFR_FOLDER names.
func TestARelativePathNamesWhatItNamedWhereItWasTyped(t *testing.T) {
	newAccessProject(t)
	folder, _ := os.Getwd()
	t.Setenv(folderVar, folder)
	started := t.TempDir()
	t.Chdir(started)
	for _, made := range []string{filepath.Join(started, "snap"), filepath.Join(folder, "snap")} {
		if err := os.Mkdir(made, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(folder, "snap", "snapshot.json"), []byte("{}"), 0o600); err != nil {
		t.Fatal(err)
	}
	err := runCommandLine(t, "restore", "snap")
	want := filepath.Join(started, "snap") + " cannot be restored: it has no snapshot.json, so it is an incomplete snapshot (update writes snapshot.json last); nothing was changed"
	if err == nil || err.Error() != want {
		t.Errorf("restore snap answered %v, want %q", err, want)
	}

	for _, key := range []string{filepath.Join(started, "key"), filepath.Join(folder, "key")} {
		if err := os.WriteFile(key, nil, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(folder, "key"), []byte("tskey-auth-folder\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	// The restore entered CYFR's folder, as a process does once.
	t.Chdir(started)
	err = runCommandLine(t, "access", "browser", "tailnet", "--tailscale-auth-key-file", "key", "--yes")
	want = filepath.Join(started, "key") + " holds no Tailscale auth key: it must hold one key on one line. Nothing was changed"
	if err == nil || err.Error() != want {
		t.Errorf("access browser tailnet --tailscale-auth-key-file key answered %v, want %q", err, want)
	}
}

// cyfrHere starts t in a folder that holds a CYFR, named CYFR's folder,
// and answers it: a compose file and a .env that says how CYFR is reached
// (folderHolds).
func cyfrHere(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "docker-compose.yml"), []byte("services: {}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, ".env"), []byte("CYFR_BROWSER=none\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Chdir(dir)
	t.Setenv(folderVar, dir)
	return dir
}

// inFolder is words with each one that begins ./ a path in dir, as a
// command made it absolute (enterFolder).
func inFolder(dir string, words []string) []string {
	out := slices.Clone(words)
	for i, w := range out {
		if rest, ok := strings.CutPrefix(w, "./"); ok {
			out[i] = filepath.Join(dir, rest)
		}
	}
	return out
}

// runCommandLine runs the cyfr command line with args as a process of
// its own would, under t's context, and answers its error.
func runCommandLine(t *testing.T, args ...string) error {
	t.Helper()
	var forget func(c *cobra.Command)
	forget = func(c *cobra.Command) {
		c.SetContext(nil)
		c.Flags().Visit(func(f *pflag.Flag) { _ = f.Value.Set(f.DefValue); f.Changed = false })
		for _, sub := range c.Commands() {
			forget(sub)
		}
	}
	forget(rootCmd)
	t.Cleanup(func() { forget(rootCmd); rootCmd.SetArgs(nil) })
	rootCmd.SetArgs(args)
	return Execute(t.Context())
}
