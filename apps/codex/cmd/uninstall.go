// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strings"
	"time"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/apparmor"
	"github.com/cyfr/codex/internal/config"
	"github.com/cyfr/codex/internal/shell"
	"github.com/spf13/cobra"
)

func init() {
	uninstallCmd.Flags().Bool("yes", false, "Uninstall without asking to confirm it")
	rootCmd.AddCommand(uninstallCmd)
}

var uninstallCmd = &cobra.Command{
	Use:         "uninstall",
	Annotations: map[string]string{dockerAnnotation: "yes", folderAnnotation: folderOff},
	Short:       "Take CYFR's stack and this program off this machine: it stops CYFR as cyfr down does and removes nothing else from your folder",
	GroupID:     "server",
	Long: `Take CYFR off this machine, with this program. It stops CYFR as cyfr down does and removes nothing else from your folder.

cyfr uninstall shows what it removes and what it leaves, then asks once (--yes answers; with no terminal and no --yes it removes nothing; answered no, it removes nothing and exits 0). It closes the CYFR app this account runs, stops the stack as cyfr down does, then removes:
- the stack's networks, the tailnet join's among them, and the images its compose file names (one another container still uses stays, and is said);
- this machine's screen service, when 'cyfr access screen on' installed it, giving the screen back to its login prompt, the CYFR app (the package cyfr-desktop), wherever the system's package records hold it and this program is not the app's own, and the link to this program in /usr/local/bin, each as root through sudo;
- this program, by the path it runs from, and its record of the newest release in ~/.cyfr, with ~/.cyfr itself where that record is all it holds. A Homebrew install is left to 'brew uninstall --cask cyfr', and a cyfr a package of the system's installed, the CYFR app's among them, to the system's package tool.
The program or its link stays when CYFR's folder holds it, or holds what it resolves to.

Where CYFR's folder holds no CYFR, or was never made, it says so and removes this program and its link in /usr/local/bin alone. The CYFR app, the screen service, ~/.cyfr and any stack stay then, as a CYFR set up in another folder may use them: that one is taken off, with all of the above, by CYFR_FOLDER naming its folder.

CYFR never asks for, reads or keeps a password. When the screen service, the app or the link is to go, an account outside the sudo and admin groups is refused before anything is shown or asked, with those commands as one sudo line for whoever administers the machine. Otherwise, after the question and before the stack stops, CYFR says whose password sudo will ask for, when it will ask, and sudo asks in its own prompt; a refused password changes nothing, and so does a sudo that needs a password with no terminal to ask at.

It leaves every file in CYFR's folder as cyfr down leaves it (` + folderKeeps + `), the stack's volumes, ~/.cyfr with this program's settings and this account's device key, the CYFR app's own data folder, and the AppArmor profile .env names, which every CYFR on the machine may share. It ends by naming each by its path, with the command that removes it.

Each step is said as it is done; when one fails, the command says what is already gone and what is still here.`,
	Example: "  cyfr uninstall\n  cyfr uninstall --yes",
	Args:    cobra.NoArgs,
	RunE: func(cmd *cobra.Command, args []string) error {
		ctx := cmd.Context()
		if ctx == nil {
			ctx = context.Background()
		}
		yes, _ := cmd.Flags().GetBool("yes")
		dir, err := cyfrFolder()
		if err != nil {
			return err
		}
		switch none, err := holdsNothing(dir); {
		case err != nil:
			return err
		case none:
			return uninstallAlone(ctx, dir, cmd.OutOrStdout(), yes)
		}
		return runUninstall(ctx, cmd.OutOrStdout(), yes)
	},
}

// usrLocalLink is the link install.sh makes onto PATH, and screenInstalled
// whether `cyfr access screen on` installed the screen service; tests stand in
// for both.
var (
	usrLocalLink    = "/usr/local/bin/cyfr"
	screenInstalled = func() bool { return fileExists(screenUnit) }
)

// uninstallPlan is what cyfr uninstall removes and leaves, read before
// anything is removed.
type uninstallPlan struct {
	dir string
	// alone is whether dir holds no CYFR (holdsNothing), so that this program
	// and its link onto PATH alone go, and nothing else is stopped or removed.
	alone   bool
	project string
	images  []string
	screen  bool
	cask    bool
	// app is whether the CYFR app's package goes: dpkg holds it, and the
	// package records say this program is none of a package's, so the
	// removal never takes this program with it.
	app bool
	// packaged is the program's path where a package installed it, owner
	// that package, or where the package records cannot tell (doubt, why),
	// and then it stays (packageOf).
	packaged, owner, doubt string
	// bundle is the installed app's bundle on macOS, which the uninstall
	// removes whole once the app is closed, the cyfr it carries with it;
	// a cask's is Homebrew's. msi is whether Windows Installer installed
	// the app, which the uninstall names the removal of. bundled is this
	// program where it is the cyfr inside an app (appBundleOf), which
	// goes only with its app, never alone: removed alone, it breaks the
	// app's signature.
	bundle, bundled string
	msi             bool
	// self and link are the program and its link onto PATH, which the
	// uninstall removes; inFolder are those of them the project folder
	// holds, or holds what they resolve to, which stay.
	self     string
	link     bool
	inFolder []string
	// cache is this program's record of the newest release, which goes;
	// "" when there is none or the folder holds it.
	cache string
	// own is this program's folder for this account, ~/.cyfr, where it
	// holds anything besides the cache: it stays, and is named with its
	// removal. owns says what of this program's it holds, its settings and
	// this account's device key, the key and the CYFR it connects to. ""
	// when there is none or the folder holds it, as one that resolves into
	// the folder is the folder's.
	own  string
	owns []string
	// ownGone is that folder where the cache is all it holds, or it holds
	// nothing: it goes with the cache. ownLink is where it links, where it
	// is a link, which alone goes. "" otherwise.
	ownGone, ownLink string
	// appData is the folder the CYFR app's engine keeps for this account,
	// with the key that this account's device keys are encrypted under on
	// macOS and Windows (desktop/src/app.js wrappingKey): it stays. ""
	// when there is none or the folder holds it.
	appData string
	// appArmor is the AppArmor profile this CYFR runs under, as .env names
	// it, else this cyfr's, when this machine has it loaded: every CYFR on
	// the machine may share it, so it stays. "" when there is none.
	appArmor string
	// volumes are the stack's volumes, which stay: none where the stack
	// never started (stackVolumes).
	volumes []string
}

// readUninstallPlan reads what an uninstall of the CYFR in the working
// directory removes and leaves; it changes nothing.
func readUninstallPlan() (*uninstallPlan, error) {
	dir, err := os.Getwd()
	if err != nil {
		return nil, err
	}
	return readUninstallPlanOf(dir, false)
}

// readUninstallPlanOf is readUninstallPlan for CYFR's folder dir, which with
// alone holds no CYFR, and may not be there. Of what is installed then, this
// program and its link go where neither is a package's, a cask's or the app's.
func readUninstallPlanOf(dir string, alone bool) (*uninstallPlan, error) {
	realDir, err := filepath.EvalSymlinks(dir)
	if alone && errors.Is(err, fs.ErrNotExist) {
		realDir, err = dir, nil
	}
	if err != nil {
		return nil, err
	}
	p := &uninstallPlan{dir: dir, alone: alone, project: access.ProjectName(dir), screen: !alone && screenInstalled(), cask: caskInstalled()}
	// removable is the one rule every removal passes: what the project
	// folder holds, or holds the target of, stays, and is named.
	removable := func(path string) bool {
		if resolvesInto(realDir, path) {
			p.inFolder = append(p.inFolder, path)
			return false
		}
		return true
	}
	for _, name := range access.ComposeMainFiles {
		if !alone && fileExists(name) {
			p.images = imagesFromCompose(name, access.HeadProfiles())
			break
		}
	}
	if !p.cask {
		if self, err := selfExecutable(); err == nil {
			// Run through the app's own link onto PATH, which macOS names
			// this program by, this program is the app's cyfr, and the
			// link is the link to it.
			if self == usrLocalLink && isInstalledAppCyfr(self) {
				if carried, err := appCyfr(); err == nil {
					self = carried
				}
			}
			owner, perr := packageOf(self)
			real, rerr := filepath.EvalSymlinks(self)
			inApp := rerr == nil && (appBundleOf(real) != "" || isInstalledAppCyfr(self))
			if removable(self) {
				// A doubt never removes.
				switch {
				case perr != nil:
					p.packaged, p.doubt = self, perr.Error()
				case owner != "":
					p.packaged, p.owner = self, owner
				case inApp:
					p.bundled = self
				default:
					p.self = self
				}
			}
			// A program that is a package's, or may be, never removes the
			// app's package, which may be its own: that is the system's
			// package tool's to do, as this program is.
			p.app = !alone && perr == nil && owner == "" && machine.installed(appPackage)
			carried, cerr := appCyfr()
			switch {
			case alone || cerr != nil || !machine.appPresent():
			case runtime.GOOS == "darwin":
				if bundle := appBundleOf(carried); bundle != "" && removable(bundle) {
					p.bundle = bundle
				}
			case runtime.GOOS == "windows":
				p.msi = true
			}
			// The link onto PATH goes with what it links: this program, or
			// the app's own cyfr where the app goes.
			if target, lerr := filepath.EvalSymlinks(usrLocalLink); rerr == nil && lerr == nil && usrLocalLink != self &&
				(!alone || p.self != "") && (target == real || (p.bundle != "" && samePath(target, carried))) {
				p.link = removable(usrLocalLink)
			}
		}
	}
	if own, err := config.DefaultConfigDir(); err == nil && !resolvesInto(realDir, own) {
		p.readOwn(own)
	}
	// The engine's own place for an app of this name (app.getPath userData).
	if configs, err := os.UserConfigDir(); err == nil {
		if data := filepath.Join(configs, "CYFR"); !resolvesInto(realDir, data) {
			p.appData = data
		}
	}
	name := apparmor.ProfileName
	if values, err := access.ReadEnvValues(filepath.Join(p.dir, ".env")); err == nil && values[appArmorEnv] != "" {
		name = values[appArmorEnv]
	}
	if loaded, _ := machine.appArmorLoaded(name); loaded && machine.system() == "linux" {
		p.appArmor = name
	}
	return p, nil
}

// readOwn reads this program's folder for this account, own, which the
// project folder does not hold: the cache in it goes, and the folder goes
// with it where the cache is all it holds; where it holds anything else, it
// stays and is named. A folder that cannot be read stays unnamed.
func (p *uninstallPlan) readOwn(own string) {
	cache, err := versionCheckPath()
	if err != nil {
		return
	}
	if _, err := os.Lstat(cache); err == nil && !p.alone {
		p.cache = cache
	}
	info, err := os.Lstat(own)
	if err != nil {
		return
	}
	entries, err := os.ReadDir(own)
	if err != nil {
		return
	}
	if !p.alone && !slices.ContainsFunc(entries, func(e os.DirEntry) bool { return filepath.Join(own, e.Name()) != cache }) {
		p.ownGone = own
		if info.Mode()&fs.ModeSymlink != 0 {
			p.ownLink, _ = os.Readlink(own)
		}
		return
	}
	p.own = own
	if settings, err := config.DefaultConfigPath(); err == nil {
		if _, err := os.Lstat(settings); err == nil {
			p.owns = append(p.owns, "this program's settings")
		}
	}
	for _, keys := range []func() (string, error){shell.DeviceFolder, shell.AppFolder} {
		if folder, err := keys(); err == nil {
			if _, err := os.Lstat(folder); err == nil {
				p.owns = append(p.owns, "this account's device key")
				break
			}
		}
	}
}

// ownWords say what this program's folder for this account holds.
func (p *uninstallPlan) ownWords() string {
	if len(p.owns) == 0 {
		return "this program's files, in " + p.own
	}
	return strings.Join(p.owns, " and ") + ", in " + p.own
}

// ownGoneWords name this program's folder for this account as it goes:
// a link as a link, with where it links, which stays.
func (p *uninstallPlan) ownGoneWords() string {
	if p.ownLink != "" {
		return "this program's link " + p.ownGone + ", to " + p.ownLink
	}
	return "this program's folder for this account, " + p.ownGone
}

// removal is the command, in this system's own shell, that removes path
// and everything under it, as root through sudo where root says.
func removal(path string, root bool) string {
	if machine.system() == "windows" {
		return "Remove-Item -LiteralPath " + powerShellQuote(path) + " -Recurse -Force"
	}
	command := "rm -rf -- " + shellQuote([]string{path})
	if root {
		command = "sudo " + command
	}
	return command
}

// powerShellPlain is a word PowerShell hands a program as it is.
var powerShellPlain = regexp.MustCompile(`^[A-Za-z0-9:\\/._-]+$`)

// powerShellWord is s as one PowerShell word, quoted where it needs it.
func powerShellWord(s string) string {
	if powerShellPlain.MatchString(s) {
		return s
	}
	return powerShellQuote(s)
}

// powerShellQuote is s as one PowerShell word: in single quotes, where
// PowerShell takes each of the typographic single quotes as one too, so
// every one of them inside is doubled.
func powerShellQuote(s string) string {
	var b strings.Builder
	b.WriteByte('\'')
	for _, r := range s {
		if strings.ContainsRune("'\u2018\u2019\u201a\u201b", r) {
			b.WriteRune(r)
		}
		b.WriteRune(r)
	}
	b.WriteByte('\'')
	return b.String()
}

// folderRemoval is the command that removes CYFR's folder dir: on Linux
// as root, since its data is the containers' user's, which this account
// cannot remove.
func folderRemoval(dir string) string { return removal(dir, machine.system() == "linux") }

// resolvesInto reports whether realDir, itself resolved, holds path (its
// parent resolved, then its name) or what path resolves to through every
// link. A path that does not resolve counts as held, so a doubt never
// removes.
func resolvesInto(realDir, path string) bool {
	parent, err := filepath.EvalSymlinks(filepath.Dir(path))
	if err != nil || within(filepath.Join(parent, filepath.Base(path)), realDir) {
		return true
	}
	real, err := filepath.EvalSymlinks(path)
	return err != nil || within(real, realDir)
}

// show says what the uninstall removes and what it leaves.
func (p *uninstallPlan) show(out io.Writer) {
	if p.alone {
		fmt.Fprintf(out, "No CYFR is set up in the folder %s, so there is no stack to stop.\n", p.dir)
	}
	if p.removes() {
		fmt.Fprintln(out, "cyfr uninstall removes:")
	} else {
		fmt.Fprintln(out, "cyfr uninstall finds nothing here to remove.")
	}
	if !p.alone {
		stack := "  the CYFR stack of " + p.dir + ": its containers and networks"
		if len(p.images) > 0 {
			stack += ", and the images " + strings.Join(p.images, ", ")
		}
		fmt.Fprintln(out, stack)
	}
	if p.screen {
		fmt.Fprintln(out, "  this machine's screen service, which gives the screen back to its login prompt")
	}
	if p.app {
		fmt.Fprintln(out, "  the CYFR app, the package "+appPackage)
	}
	if p.bundle != "" {
		if p.bundled != "" && appBundleOf(p.bundled) == p.bundle {
			fmt.Fprintf(out, "  the CYFR app, %s, once it is closed, and this program inside it\n", p.bundle)
		} else {
			fmt.Fprintf(out, "  the CYFR app, %s, once it is closed\n", p.bundle)
		}
	}
	if p.self != "" {
		program := "  this program, " + p.self
		if p.link {
			program += ", and its link " + usrLocalLink
		}
		fmt.Fprintln(out, program)
	} else if p.packaged != "" && p.link {
		fmt.Fprintln(out, "  this program's link "+usrLocalLink)
	} else if p.bundle != "" && p.link {
		fmt.Fprintln(out, "  the CYFR app's link "+usrLocalLink)
	}
	switch {
	case p.ownGone != "" && p.cache != "":
		fmt.Fprintf(out, "  %s, and this program's record of the newest release in it, %s, which is all it holds\n", p.ownGoneWords(), p.cache)
	case p.ownGone != "":
		fmt.Fprintf(out, "  %s, which holds nothing\n", p.ownGoneWords())
	case p.cache != "":
		fmt.Fprintln(out, "  this program's record of the newest release, "+p.cache)
	}
	fmt.Fprintln(out, "It leaves, as they are:")
	if p.alone {
		fmt.Fprintf(out, "  a CYFR set up in another folder, the CYFR app and this machine's screen service: %s=<that folder> cyfr uninstall takes them off\n", folderVar)
	} else {
		fmt.Fprintf(out, "  every file in %s, CYFR's data among them, as cyfr down leaves it\n", p.dir)
	}
	if len(p.inFolder) > 0 {
		fmt.Fprintf(out, "  %s, which resolve into that folder\n", strings.Join(p.inFolder, ", "))
	}
	if len(p.volumes) > 0 {
		fmt.Fprintln(out, "  the stack's volumes")
	}
	if p.own != "" {
		fmt.Fprintln(out, "  "+p.ownWords())
	}
	if p.appData != "" {
		fmt.Fprintln(out, "  the CYFR app's own data, in "+p.appData)
	}
	if p.appArmor != "" {
		fmt.Fprintf(out, "  this machine's AppArmor profile %s, which every CYFR on it may share\n", p.appArmor)
	}
	if p.cask {
		fmt.Fprintln(out, "  this program, which Homebrew installed: remove it with 'brew uninstall --cask cyfr'")
	}
	if p.msi {
		fmt.Fprintln(out, "  the CYFR app, which Windows Installer installed, and the cyfr inside it: remove CYFR in Windows' Settings, Apps, Installed apps")
	} else if p.bundled != "" && p.bundle == "" {
		fmt.Fprintf(out, "  this program, %s, inside the CYFR app at %s, which goes with the app alone\n", p.bundled, appBundleOf(p.bundled))
	}
	if p.owner != "" {
		fmt.Fprintf(out, "  this program, %s, which the package %s installed: remove it with the system's package tool ('sudo apt remove %s')\n", p.packaged, p.owner, p.owner)
	} else if p.packaged != "" {
		fmt.Fprintf(out, "  this program, %s, since this system's package records could not tell whether a package installed it (%s)\n", p.packaged, p.doubt)
	}
	fmt.Fprintln(out, "  Docker, and every package other software uses")
}

// removes is whether the uninstall has anything to remove.
func (p *uninstallPlan) removes() bool {
	return !p.alone || p.self != ""
}

// holdsNothing is whether CYFR's folder dir holds no CYFR and nothing Docker
// would start: one that holds another compose file is the person's own, and
// may be a CYFR's that lost some of its files, so no uninstall goes on there.
func holdsNothing(dir string) (bool, error) {
	state, err := folderHolds(dir)
	return err == nil && state == folderNone && !access.HasComposeFile(dir), err
}

// uninstallAlone is `cyfr uninstall` where CYFR's folder dir holds nothing
// (holdsNothing): this program and its link onto PATH, and nothing else.
func uninstallAlone(ctx context.Context, dir string, out io.Writer, yes bool) error {
	p, err := readUninstallPlanOf(dir, true)
	if err != nil {
		return fmt.Errorf("cyfr uninstall could not read what is installed here (%v); nothing was removed", err)
	}
	if !p.removes() {
		p.show(out)
		return nil
	}
	return p.carryOut(ctx, out, yes)
}

// runUninstall is `cyfr uninstall` in the working directory, whose CYFR it
// takes off with this program.
func runUninstall(ctx context.Context, out io.Writer, yes bool) error {
	dir, _ := os.Getwd()
	switch state, err := folderHolds(dir); {
	case err != nil:
		return err
	case state == folderNone:
		return noCYFR(dir)
	}
	p, err := readUninstallPlan()
	if err != nil {
		return fmt.Errorf("cyfr uninstall could not read CYFR's folder (%v); nothing was removed", err)
	}
	if p.volumes, err = stackVolumes(ctx, p.project); err != nil {
		return fmt.Errorf("cyfr uninstall could not list the stack's volumes (%v); nothing was removed", err)
	}
	return p.carryOut(ctx, out, yes)
}

// carryOut is the uninstall p plans: the plan shown, one question, then each
// removal in turn, and what is left named.
func (p *uninstallPlan) carryOut(ctx context.Context, out io.Writer, yes bool) error {
	root := p.rootCommands()
	if len(root) > 0 {
		if err := mayAdminister(rootLine(root, false), out, "cyfr uninstall"); err != nil {
			return err
		}
	}
	p.show(out)
	if !yes {
		if !askTerminal() {
			return errors.New("Nothing was removed: there is no terminal to confirm the uninstall on. Run it again with --yes to uninstall, or at a terminal")
		}
		a, err := ask(ctx, bufio.NewReader(askInput), out, "Uninstall CYFR? (yes/no)", "no")
		if a = strings.ToLower(a); err != nil || (a != "yes" && a != "y") {
			fmt.Fprintln(out, "Nothing was removed.")
			return nil
		}
	}
	r := &uninstallRun{p: p, out: out}
	defer machine.forget()
	// sudo has the login before the stack stops, so a refused password
	// leaves CYFR as it was.
	if len(root) > 0 {
		if err := unlockSudo(out, "cyfr uninstall"); err != nil {
			return err
		}
	}
	if err := r.run(ctx); err != nil {
		return err
	}
	for _, image := range r.keptImages {
		fmt.Fprintf(out, "The image %s stays: another container uses it.\n", image)
	}
	fmt.Fprint(out, p.left(r.volumes))
	return nil
}

// stackVolumes are the volumes Docker holds of the stack named project,
// read for the plan before it is shown, without the lock; the ending
// looks again, under it.
func stackVolumes(ctx context.Context, project string) ([]string, error) {
	e, err := openEngine(".")
	if err != nil {
		return nil, engineFailure(err)
	}
	ctx, cancel := context.WithTimeout(ctx, uninstallTimeout)
	defer cancel()
	res, err := e.Docker().Run(ctx, access.Call{Args: []string{"volume", "ls", "-q", "--filter", "label=com.docker.compose.project=" + project}, Deadline: uninstallTimeout})
	if err == nil && res.ExitCode != 0 {
		err = fmt.Errorf("docker volume ls exited %d: %s", res.ExitCode, strings.TrimSpace(string(res.Stderr)))
	}
	return strings.Fields(string(res.Stdout)), err
}

// rootCommands are the uninstall's commands as root, in the order it runs
// them: the screen service's, the app's, then the link's removal.
func (p *uninstallPlan) rootCommands() []string {
	var commands []string
	if p.screen {
		commands = append(commands, screenOffCommands...)
	}
	if p.app {
		commands = append(commands, appRemoval)
	}
	if p.link {
		commands = append(commands, linkRemoval())
	}
	return commands
}

// appRemoval is the root command that removes the CYFR app's package.
const appRemoval = "apt-get remove -y " + appPackage

// linkRemoval is the root command that removes the link onto PATH.
func linkRemoval() string { return shellQuote([]string{"rm", "-f", "--", usrLocalLink}) }

// left names what the uninstall left, each by its path, with the one
// command that removes it where no package tool or installer does: CYFR's
// folder, the stack's volumes, this program's folder for this account, the
// CYFR app's own and the AppArmor profile, each of which holds the person's data or may serve
// another CYFR, so this command removes none of them itself. In a run
// through the docker group (groupRunning) the volumes' command is said to
// need a new login, since this terminal's docker is refused until then.
func (p *uninstallPlan) left(volumes []string) string {
	var b strings.Builder
	if p.alone {
		b.WriteString("Done. Left as they were:\n")
		fmt.Fprintf(&b, "  Docker, the CYFR app, this machine's screen service, and a CYFR set up in another folder than %s\n", p.dir)
	} else {
		b.WriteString("CYFR is uninstalled. Left as they were:\n")
		fmt.Fprintf(&b, "  every file in %s, CYFR's data among them, which this command removes:\n    %s\n", p.dir, folderRemoval(p.dir))
	}
	if len(p.inFolder) > 0 {
		fmt.Fprintf(&b, "  %s, which resolve into that folder\n", strings.Join(p.inFolder, ", "))
	}
	if p.own != "" {
		fmt.Fprintf(&b, "  %s, which this command removes:\n    %s\n", p.ownWords(), removal(p.own, false))
	}
	if p.appData != "" {
		fmt.Fprintf(&b, "  the CYFR app's own data, in %s, which this command removes:\n    %s\n", p.appData, removal(p.appData, false))
	}
	if p.msi {
		b.WriteString("  the CYFR app and the cyfr inside it, which Windows Installer removes: CYFR in Windows' Settings, Apps, Installed apps\n")
	} else if p.bundled != "" && p.bundle == "" {
		fmt.Fprintf(&b, "  this program, %s, inside the CYFR app at %s\n", p.bundled, appBundleOf(p.bundled))
	}
	if p.owner != "" {
		fmt.Fprintf(&b, "  this program, %s, with the package %s\n", p.packaged, p.owner)
	} else if p.packaged != "" {
		fmt.Fprintf(&b, "  this program, %s\n", p.packaged)
	}
	if len(volumes) > 0 {
		removes := "which this command removes"
		if groupRunning {
			removes += " once you log in again (" + groupLogin + ")"
		}
		fmt.Fprintf(&b, "  the stack's volumes, %s:\n    docker volume rm %s\n", removes, shellQuote(volumes))
	}
	if p.appArmor != "" {
		fmt.Fprintf(&b, "  this machine's AppArmor profile %s, which every CYFR on it may share and this command removes:\n    %s\n", p.appArmor, appArmorRemoval(p.appArmor))
	}
	return b.String()
}

// uninstallTimeout bounds each docker call of the uninstall.
const uninstallTimeout = 5 * time.Minute

// uninstallRun is one uninstall's progress: each removal said as it is
// done, so a failure says what is gone and what is still here.
type uninstallRun struct {
	p          *uninstallPlan
	out        io.Writer
	gone       []string
	keptImages []string
	volumes    []string
}

func (r *uninstallRun) done(what string) {
	r.gone = append(r.gone, what)
	fmt.Fprintf(r.out, "Removed %s.\n", what)
}

// failed is a step's failure as the person reads it: what failed, what is
// already gone, and what is still here.
func (r *uninstallRun) failed(step string, err error) error {
	var b strings.Builder
	fmt.Fprintf(&b, "cyfr uninstall stopped: %s failed (%v).", step, err)
	if len(r.gone) == 0 {
		b.WriteString(" Nothing was removed.")
	} else {
		fmt.Fprintf(&b, " Already removed: %s.", strings.Join(r.gone, "; "))
	}
	if !r.p.alone {
		fmt.Fprintf(&b, " Every file in %s is still here, so 'cyfr up' starts the stack again.", r.p.dir)
	}
	b.WriteString(" Run 'cyfr uninstall' again to finish.")
	return errors.New(b.String())
}

// run closes the CYFR app this account runs, before anything stops or goes,
// then removes, in order: the stack's containers, stopped as cyfr down
// stops them, under the lock it keeps; the screen service, the app's
// package and the link onto PATH as root; on macOS the app's bundle; the
// networks and images; and the program. The plan holds nothing the project
// folder holds or holds the target of. A plan of this program alone goes its
// own way (alone).
func (r *uninstallRun) run(ctx context.Context) error {
	p := r.p
	if p.alone {
		return r.alone()
	}
	// An app left open writes its folder again once that is removed, however
	// the app itself goes.
	if ran, err := quitApp(); err != nil {
		return fmt.Errorf("cyfr uninstall stopped: the CYFR app did not close (%w). Nothing was stopped or removed. Close the app, then run 'cyfr uninstall' again.", err)
	} else if ran {
		fmt.Fprintln(r.out, "Closed the CYFR app.")
	}
	e, unlock, _, err := stopStack(ctx, "uninstall", r.out)
	if err != nil {
		return r.failed("stopping the stack as cyfr down does", err)
	}
	defer unlock()
	r.done("the stack's containers")
	if p.screen {
		for _, c := range screenOffCommands {
			if err := machine.apply(r.out, []string{c}); err != nil {
				return r.failed("giving the screen back ("+c+")", err)
			}
		}
		r.done("the screen service")
	}
	if p.app {
		if err := machine.apply(r.out, []string{appRemoval}); err != nil {
			return r.failed("removing the CYFR app ("+appRemoval+")", err)
		}
		r.done("the CYFR app")
	}
	if err := r.link(); err != nil {
		return err
	}
	if p.bundle != "" {
		if err := os.RemoveAll(p.bundle); err != nil {
			return r.failed("removing the CYFR app "+p.bundle, err)
		}
		r.done("the CYFR app")
	}
	if err := r.stack(ctx, e); err != nil {
		return err
	}
	return r.program()
}

// alone removes this program and its link onto PATH, and nothing else: no app
// is closed, and Docker is asked nothing.
func (r *uninstallRun) alone() error {
	if err := r.link(); err != nil {
		return err
	}
	return r.program()
}

// link removes the link onto PATH, as root.
func (r *uninstallRun) link() error {
	if !r.p.link {
		return nil
	}
	if err := machine.apply(r.out, []string{linkRemoval()}); err != nil {
		return r.failed("removing the link "+usrLocalLink, err)
	}
	r.done("the link " + usrLocalLink)
	return nil
}

// stack removes what e's stack leaves in Docker once its containers are gone:
// its networks and images. Its volumes stay, and are listed to be named.
func (r *uninstallRun) stack(ctx context.Context, e stackEngine) error {
	p := r.p
	docker := func(args ...string) (access.Result, error) {
		ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), uninstallTimeout)
		defer cancel()
		res, err := e.Docker().Run(ctx, access.Call{Args: args, Deadline: uninstallTimeout})
		if err == nil && res.ExitCode != 0 {
			err = fmt.Errorf("docker %s %s exited %d: %s", args[0], args[1], res.ExitCode, strings.TrimSpace(string(res.Stderr)))
		}
		return res, err
	}
	label := "label=com.docker.compose.project=" + p.project
	listed := func(kind string) ([]string, error) {
		res, err := docker(kind, "ls", "-q", "--filter", label)
		return strings.Fields(string(res.Stdout)), err
	}
	networks, err := listed("network")
	if err == nil {
		// The tailnet join's network is no compose network: it carries the
		// join's label alone.
		var joins access.Result
		joins, err = docker("network", "ls", "-q", "--filter", access.JoinFilter(p.project))
		networks = append(networks, strings.Fields(string(joins.Stdout))...)
	}
	if err == nil && len(networks) > 0 {
		_, err = docker(append([]string{"network", "rm"}, networks...)...)
	}
	if err != nil {
		return r.failed("removing the stack's networks", err)
	}
	r.done("the stack's networks")
	for _, image := range p.images {
		res, err := docker("image", "rm", image)
		stderr := string(res.Stderr)
		switch {
		case err == nil, strings.Contains(stderr, "No such image"):
		case strings.Contains(stderr, "conflict"), strings.Contains(stderr, "is being used by"):
			r.keptImages = append(r.keptImages, image)
		default:
			return r.failed("removing the image "+image, err)
		}
	}
	r.done("the stack's images")
	if r.volumes, err = listed("volume"); err != nil {
		return r.failed("listing the stack's volumes", err)
	}
	return nil
}

// program removes this program, its record of the newest release, and its
// folder for this account where that record is all it held.
func (r *uninstallRun) program() error {
	p := r.p
	if p.self != "" {
		if err := os.Remove(p.self); err != nil {
			return r.failed("removing this program "+p.self, err)
		}
		r.done("this program")
	}
	if p.cache != "" {
		if err := os.Remove(p.cache); err != nil && !errors.Is(err, fs.ErrNotExist) {
			return r.failed("removing "+p.cache, err)
		}
		r.done("this program's record of the newest release")
	}
	if p.ownGone != "" {
		// os.Remove takes a link, not what it links, and an empty folder
		// alone: anything written there since the plan keeps it.
		if err := os.Remove(p.ownGone); err != nil && !errors.Is(err, fs.ErrNotExist) {
			return r.failed("removing "+p.ownGone, err)
		}
		r.done(p.ownGoneWords())
	}
	return nil
}
