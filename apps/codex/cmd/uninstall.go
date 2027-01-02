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
	"slices"
	"strings"
	"time"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/apparmor"
	"github.com/spf13/cobra"
)

func init() {
	uninstallCmd.Flags().Bool("yes", false, "Uninstall without asking")
	rootCmd.AddCommand(uninstallCmd)
}

var uninstallCmd = &cobra.Command{
	Use:         "uninstall",
	Annotations: map[string]string{dockerAnnotation: "yes", folderAnnotation: folderOff},
	Short:       "Remove CYFR and the cyfr command from this computer. CYFR's folder stays, with your data",
	GroupID:     "server",
	Long: `Remove CYFR and the cyfr command from this computer. CYFR's folder stays, with all your data.

It shows what it removes and what it leaves, then asks once; --yes does not ask, and without a terminal and without --yes nothing is removed. Then it removes:
- CYFR's containers and networks, and its images if no other container uses them;
- the cyfr command, with its link in /usr/local/bin, the line that the installer added to your shell's own file, and its note of the newest release in ~/.cyfr. A cyfr command that a system package installed stays: remove it with your system's package manager.
If CYFR's folder holds the cyfr command, the command stays.

If the folder holds no CYFR, only the cyfr command is removed. For a CYFR in another folder, name that folder in CYFR_FOLDER.

To remove the link, sudo may ask for a password, in its own prompt. cyfr never asks for a password, reads it or saves it. If this account cannot use sudo, nothing is removed, and cyfr prints the command for an administrator of the machine.

It leaves everything in CYFR's folder (` + folderKeeps + `), CYFR's Docker volumes, everything else in ~/.cyfr, and the AppArmor profile, which another CYFR on this machine may use. It also leaves the CYFR app and its data. For each thing it leaves it says where it is and how to remove it.

It says each step as it does it. If one fails, it says what is already removed and what is still here.`,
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

// usrLocalLink is where a person may have linked this program for everybody on
// the computer, and it goes with what it links; tests stand in for it.
var usrLocalLink = "/usr/local/bin/cyfr"

// uninstallPlan is what cyfr uninstall removes and leaves, read before
// anything is removed.
type uninstallPlan struct {
	dir string
	// real is the folder itself where dir is a link to it, "" where it is none.
	real string
	// alone is whether dir holds no CYFR (holdsNothing), so that this program
	// and its link onto PATH alone go, and nothing else is stopped or removed.
	alone  bool
	images []string
	// packaged is the program's path where a package installed it, owner
	// that package, or where the package records cannot tell (doubt, why),
	// and then it stays (packageOf).
	packaged, owner, doubt string
	// self and link are the program and its link onto PATH, which the
	// uninstall removes; inFolder are those of them the project folder
	// holds, or holds what they resolve to, which stay.
	self string
	link bool
	// lines are the person's own shell files that have the installer's line
	// (pathLines), which goes with this program. Nothing else of them does.
	lines    []string
	inFolder []string
	// cache is this program's record of the newest release, which goes;
	// "" when there is none or the folder holds it.
	cache string
	// own is this program's folder for this account, ~/.cyfr, where it
	// holds anything besides the cache: it stays. "" when there is none or the
	// folder holds it, as one that resolves into the folder is the folder's.
	own string
	// ownGone is that folder where the cache is all it holds, or it holds
	// nothing: it goes with the cache. ownLink is where it links, where it
	// is a link, which alone goes. "" otherwise.
	ownGone, ownLink string
	// parts are what else of CYFR's this computer holds (installedParts),
	// which stay, but for one the folder holds.
	parts []installedPart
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
// program and its link go where neither is a package's.
func readUninstallPlanOf(dir string, alone bool) (*uninstallPlan, error) {
	realDir, err := filepath.EvalSymlinks(dir)
	if alone && errors.Is(err, fs.ErrNotExist) {
		realDir, err = dir, nil
	}
	if err != nil {
		return nil, err
	}
	p := &uninstallPlan{dir: dir, alone: alone}
	if info, err := os.Lstat(dir); err == nil && info.Mode()&fs.ModeSymlink != 0 {
		p.real = realDir
	}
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
	if self, err := selfExecutable(); err == nil {
		owner, perr := packageOf(self)
		if removable(self) {
			// A doubt never removes.
			switch {
			case perr != nil:
				p.packaged, p.doubt = self, perr.Error()
			case owner != "":
				p.packaged, p.owner = self, owner
			default:
				p.self = self
			}
		}
		if p.self != "" {
			for _, file := range pathLines() {
				if removable(file) {
					p.lines = append(p.lines, file)
				}
			}
		}
		// The link onto PATH goes with what it links, this program.
		if (!alone || p.self != "") && usrLocalLink != self && samePath(usrLocalLink, self) {
			p.link = removable(usrLocalLink)
		}
	}
	there := func(path string) bool { return machine.there(path) && !resolvesInto(realDir, path) }
	p.parts = installedParts(machine.system(), there)
	if own, err := accountFolder(); err == nil && !resolvesInto(realDir, own) {
		p.readOwn(own)
	}
	name := apparmor.ProfileName
	if values, err := access.ReadEnvValues(filepath.Join(p.dir, ".env")); err == nil && apparmor.IsName(values[appArmorEnv]) {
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
}

// ownWords say what of this program's folder for this account stays.
func (p *uninstallPlan) ownWords() string { return "whatever else is in " + p.own }

// ownGoneWords name this program's folder for this account as it goes:
// a link as a link, with where it links, which stays.
func (p *uninstallPlan) ownGoneWords() string {
	if p.ownLink != "" {
		return "the cyfr command's link " + p.ownGone + ", to " + p.ownLink
	}
	return "the cyfr command's own folder, " + p.ownGone
}

// removal is the command, in this system's own shell, that removes paths
// and everything under each, as root through sudo where root says. Of a link it
// removes the link alone.
func removal(root bool, paths ...string) string {
	if machine.system() == "windows" {
		words := make([]string, len(paths))
		for i, path := range paths {
			words[i] = powerShellQuote(path)
		}
		return "Remove-Item -LiteralPath " + strings.Join(words, ", ") + " -Recurse -Force"
	}
	command := "rm -rf -- " + shellQuote(paths)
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

// folderRemoval is the command that removes CYFR's folder, with the link to it
// before it where there is one: on Linux as root, since its data is the
// containers' user's, which this account cannot remove.
func (p *uninstallPlan) folderRemoval() string {
	paths := []string{p.dir}
	if p.real != "" {
		paths = append(paths, p.real)
	}
	return removal(machine.system() == "linux", paths...)
}

// folderWords are what of CYFR's folder stays: its files, by where they are, and
// the link to it where there is one.
func (p *uninstallPlan) folderWords() string {
	if p.real != "" {
		return "every file in " + p.real + " (including CYFR's data) and the link " + p.dir
	}
	return "every file in " + p.dir + ", with CYFR's data"
}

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
		fmt.Fprintf(out, "No CYFR is set up in the folder %s, so there is nothing to stop.\n", p.dir)
	}
	if p.removes() {
		fmt.Fprintln(out, "cyfr uninstall removes:")
	} else {
		fmt.Fprintln(out, "cyfr uninstall finds nothing here to remove.")
	}
	if !p.alone {
		stack := "  the CYFR of " + p.dir + ": its containers and networks"
		if len(p.images) > 0 {
			stack += ", and the images " + strings.Join(p.images, ", ")
		}
		fmt.Fprintln(out, stack)
	}
	if p.self != "" {
		program := "  the cyfr command, " + p.self
		if p.link {
			program += ", and its link " + usrLocalLink
		}
		fmt.Fprintln(out, program)
	} else if p.packaged != "" && p.link {
		fmt.Fprintln(out, "  the cyfr command's link "+usrLocalLink)
	}
	for _, file := range p.lines {
		fmt.Fprintln(out, "  "+lineWords(file))
	}
	switch {
	case p.ownGone != "" && p.cache != "":
		fmt.Fprintf(out, "  %s, with the cyfr command's note of the newest release, %s, which is all it holds\n", p.ownGoneWords(), p.cache)
	case p.ownGone != "":
		fmt.Fprintf(out, "  %s, which holds nothing\n", p.ownGoneWords())
	case p.cache != "":
		fmt.Fprintln(out, "  the cyfr command's note of the newest release, "+p.cache)
	}
	if !p.removes() {
		return
	}
	fmt.Fprintln(out, "It leaves these as they are:")
	if p.alone {
		fmt.Fprintf(out, "  a CYFR in another folder: %s=<that folder> cyfr uninstall removes it\n", folderVar)
	} else {
		fmt.Fprintln(out, "  "+p.folderWords())
	}
	if len(p.inFolder) > 0 {
		fmt.Fprintf(out, "  %s, which lead into that folder\n", strings.Join(p.inFolder, ", "))
	}
	if len(p.volumes) > 0 {
		fmt.Fprintln(out, "  CYFR's Docker volumes")
	}
	if p.own != "" {
		fmt.Fprintln(out, "  "+p.ownWords())
	}
	for _, part := range p.parts {
		fmt.Fprintln(out, "  "+part.what)
	}
	if p.appArmor != "" {
		fmt.Fprintf(out, "  the AppArmor profile %s, which another CYFR on this machine may use\n", p.appArmor)
	}
	if p.owner != "" {
		fmt.Fprintf(out, "  the cyfr command, %s, which the package %s installed. Remove it with 'sudo apt remove %s'\n", p.packaged, p.owner, p.owner)
	} else if p.packaged != "" {
		fmt.Fprintf(out, "  the cyfr command, %s, because cyfr could not tell whether a package installed it (%s)\n", p.packaged, p.doubt)
	}
	fmt.Fprintln(out, "  Docker and everything else")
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
		fmt.Fprint(out, p.left(nil))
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
	if p.volumes, err = stackVolumes(ctx); err != nil {
		return fmt.Errorf("cyfr uninstall could not list CYFR's Docker volumes (%v); nothing was removed", err)
	}
	return p.carryOut(ctx, out, yes)
}

// carryOut is the uninstall p plans: the plan shown, one question, then each
// removal in turn, and what is left named.
func (p *uninstallPlan) carryOut(ctx context.Context, out io.Writer, yes bool) error {
	root := p.rootCommands()
	if len(root) > 0 {
		if err := mayAdminister(root, false, out, "cyfr uninstall"); err != nil {
			return err
		}
	}
	at, done := askedAt(out, !yes && personAtTerminal())
	defer done()
	p.show(at)
	if !yes {
		if !personAtTerminal() {
			return errors.New("Nothing was removed: there is no terminal to ask at. Run it again at a terminal, or with --yes to uninstall without asking")
		}
		a, err := ask(ctx, bufio.NewReader(askInput), at, "Uninstall CYFR? (yes/no)", "no")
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
		if len(p.parts) > 0 {
			fmt.Fprint(out, "cyfr uninstall leaves these parts of CYFR on this computer:\n"+p.partsLeft())
		}
		return err
	}
	for _, image := range r.keptImages {
		fmt.Fprintf(out, "The image %s stays: another container uses it.\n", image)
	}
	fmt.Fprint(out, p.left(r.volumes))
	if r.selfHeld {
		fmt.Fprintf(out, "Windows cannot delete a program while it runs, so %s is still there. After this command has ended, delete it with:\n    %s\n", p.self, removal(false, p.self))
	}
	return nil
}

// stackVolumes are the volumes Docker holds of the folder's stack, read for the
// plan before it is shown, without the lock; the ending looks again, under it.
func stackVolumes(ctx context.Context) ([]string, error) {
	e, err := openEngine(".")
	if err != nil {
		return nil, engineFailure(err)
	}
	ctx, cancel := context.WithTimeout(ctx, uninstallTimeout)
	defer cancel()
	volumes, err := e.Volumes(ctx)
	return volumes, engineFailure(err)
}

// rootCommands are the uninstall's commands as root: the link's removal,
// where it goes.
func (p *uninstallPlan) rootCommands() []string {
	if p.link {
		return []string{linkRemoval()}
	}
	return nil
}

// linkRemoval is the root command that removes the link onto PATH.
func linkRemoval() string { return shellQuote([]string{"rm", "-f", "--", usrLocalLink}) }

// left names what the uninstall left, each by its path, with the one
// command that removes it where no package tool or installer does: CYFR's
// folder, the stack's volumes, what else of CYFR's this computer holds and
// the AppArmor profile, each of which
// holds the person's data or may serve another CYFR, so this command removes
// none of them itself. In a run through the docker group (groupRunning) the
// volumes' command is said to need a new login, since this terminal's docker
// is refused until then.
func (p *uninstallPlan) left(volumes []string) string {
	var b strings.Builder
	if p.alone {
		if p.removes() {
			b.WriteString("Done. ")
		}
		b.WriteString("These stay as they were:\n")
		fmt.Fprintf(&b, "  Docker, and any CYFR in another folder than %s\n", p.dir)
	} else {
		b.WriteString("CYFR is uninstalled. These stay as they were:\n")
		fmt.Fprintf(&b, "  %s. This command deletes all of it:\n    %s\n", p.folderWords(), p.folderRemoval())
	}
	if len(p.inFolder) > 0 {
		fmt.Fprintf(&b, "  %s, which lead into that folder\n", strings.Join(p.inFolder, ", "))
	}
	if p.own != "" {
		fmt.Fprintln(&b, "  "+p.ownWords())
	}
	b.WriteString(p.partsLeft())
	switch {
	case p.owner != "":
		fmt.Fprintf(&b, "  the cyfr command, %s. Remove it with its package, %s:\n    sudo apt remove %s\n", p.packaged, p.owner, p.owner)
	case p.packaged != "":
		fmt.Fprintf(&b, "  the cyfr command, %s, because cyfr could not tell whether a package installed it (%s)\n", p.packaged, p.doubt)
	}
	if len(volumes) > 0 {
		removes := "which this command removes"
		if groupRunning {
			removes += " once you log in again (" + groupLogin + ")"
		}
		fmt.Fprintf(&b, "  CYFR's Docker volumes, %s:\n    docker volume rm %s\n", removes, shellQuote(volumes))
	}
	if p.appArmor != "" {
		fmt.Fprintf(&b, "  the AppArmor profile %s, which another CYFR on this machine may use and this command removes:\n    %s\n", p.appArmor, appArmorRemoval(p.appArmor))
	}
	return b.String()
}

// partsLeft names what else of CYFR's this computer holds, a part a line,
// each with its removal. It stands whatever became of the uninstall.
func (p *uninstallPlan) partsLeft() string {
	var b strings.Builder
	for _, part := range p.parts {
		b.WriteString(part.ending())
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
	// selfHeld is this program still there because it runs, as Windows
	// keeps one.
	selfHeld bool
}

func (r *uninstallRun) done(what string) {
	r.gone = append(r.gone, what)
	fmt.Fprintf(r.out, "Removed %s.\n", what)
}

// doneImages is done for the images that Docker removed, by their names: the folder
// may be of other images by now than the ones the plan showed, and those stay.
func (r *uninstallRun) doneImages(removed []string) {
	if len(removed) > 0 {
		r.done(plural(removed, "the image ", "the images ") + joinNames(removed))
	}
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
		fmt.Fprintf(&b, " Every file in %s is still here, so 'cyfr up' starts CYFR again.", r.p.dir)
	}
	b.WriteString(" Run 'cyfr uninstall' again to finish.")
	return errors.New(b.String())
}

// run removes, in order: the stack's containers, stopped as cyfr down stops
// them, under the lock it keeps; the link onto PATH as root; the networks and
// images; and the program. The plan holds nothing the project folder holds or
// holds the target of. A plan of this program alone goes its own way (alone).
func (r *uninstallRun) run(ctx context.Context) error {
	p := r.p
	if p.alone {
		return r.alone()
	}
	e, unlock, _, err := stopStack(ctx, "uninstall", r.out)
	if err != nil {
		return r.failed("stopping CYFR", err)
	}
	defer unlock()
	r.done("CYFR's containers")
	if err := r.link(); err != nil {
		return err
	}
	if err := r.stack(ctx, e); err != nil {
		return err
	}
	return r.program()
}

// alone removes this program and its link onto PATH, and nothing else: Docker
// is asked nothing.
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
	label := "label=com.docker.compose.project=" + e.Project()
	listed := func(kind string) ([]string, error) {
		res, err := docker(kind, "ls", "-q", "--filter", label)
		return strings.Fields(string(res.Stdout)), err
	}
	networks, err := listed("network")
	if err == nil {
		// The tailnet join's network is no compose network: it carries the
		// join's label alone.
		var joins access.Result
		joins, err = docker("network", "ls", "-q", "--filter", access.JoinFilter(e.Project()))
		networks = append(networks, strings.Fields(string(joins.Stdout))...)
	}
	if err == nil && len(networks) > 0 {
		_, err = docker(append([]string{"network", "rm"}, networks...)...)
	}
	if err != nil {
		return r.failed("removing CYFR's networks", err)
	}
	r.done("CYFR's networks")
	var removed []string
	for _, image := range p.images {
		res, err := docker("image", "rm", image)
		stderr := string(res.Stderr)
		switch {
		case err == nil:
			removed = append(removed, image)
		case strings.Contains(stderr, "No such image"):
		case strings.Contains(stderr, "conflict"), strings.Contains(stderr, "is being used by"):
			r.keptImages = append(r.keptImages, image)
		default:
			r.doneImages(removed)
			return r.failed("removing the image "+image, err)
		}
	}
	r.doneImages(removed)
	if r.volumes, err = listed("volume"); err != nil {
		return r.failed("listing CYFR's volumes", err)
	}
	return nil
}

// removeProgram removes the program at path; tests stand in for a system that
// keeps a program that runs.
var removeProgram = os.Remove

// program removes this program with the line by which terminals find it, its
// record of the newest release, and its folder for this account where that record is all it held.
func (r *uninstallRun) program() error {
	p := r.p
	for _, file := range p.lines {
		if err := removePathLine(file); err != nil {
			return r.failed("removing "+lineWords(file), err)
		}
		r.done(lineWords(file))
	}
	if p.self != "" {
		switch err := removeProgram(p.self); {
		case err == nil:
			r.done("the cyfr command")
		case machine.system() == "windows" && errors.Is(err, fs.ErrPermission):
			r.selfHeld = true
		default:
			return r.failed("removing the cyfr command "+p.self, err)
		}
	}
	if p.cache != "" {
		if err := os.Remove(p.cache); err != nil && !errors.Is(err, fs.ErrNotExist) {
			return r.failed("removing "+p.cache, err)
		}
		r.done("the cyfr command's note of the newest release")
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
