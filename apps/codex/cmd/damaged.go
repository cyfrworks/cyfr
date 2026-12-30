// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bufio"
	"cmp"
	"context"
	"errors"
	"fmt"
	"path"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/cyfr/codex/internal/access"
)

func init() {
	restoreCmd.Flags().BoolVar(&restoreForce, "force", false, "Where CYFR's database is damaged, go on though it cannot be read from it whether another server has it open. No other refusal gives way to it")
}

// The statuses cyfrd ends with that a restore reads (contracts/vectors/host_control.json).
const (
	exitFaulted = 70
	exitHeld    = 75
	exitRefused = 78
)

// checkExpr has cyfrd find a home whole, with nobody serving it: it takes the
// home's lock before it reads anything, so it says that somebody has the home
// whether or not the database reads.
const checkExpr = "check"

// homeCheckTimeout bounds a check of the home, which reads all of it.
const homeCheckTimeout = time.Hour

// unreadIn is whether err is of a database that does not read, as cyfrd says it
// or a start does.
func unreadIn(err error) bool { return access.TellsUnread(err.Error()) }

// askHome asks cyfrd what offline, in a container that ends with the call, and
// answers the status it ended with and what it ended with last. Its error is a
// call that did not come to an end.
func (u *updater) askHome(ctx context.Context, what string) (status int, said string, err error) {
	name := schemaContainerName()
	args := []string{"run", "--rm", "--no-deps", "-T", "--name", name}
	for _, setting := range u.offlineEnv {
		args = append(args, "-e", setting)
	}
	full, err := u.composeArgs(ctx, append(args, offlineCommand(what)...)...)
	if err != nil {
		return 0, "", err
	}
	res, err := u.engine.Docker().Run(ctx, access.Call{Args: full, Deadline: callDeadline(ctx), RemoveOnEnd: name})
	if ctx.Err() != nil {
		return 0, "", ctx.Err()
	}
	if err != nil && res.ExitCode == 0 {
		return 0, "", u.redactor().Err(err)
	}
	return res.ExitCode, raisedMessage(res.Stderr, res.Stdout), nil
}

// strangeMigration is how cyfrd names a migration of a database's that its release
// has not, or has another by the number of.
var strangeMigration = regexp.MustCompile(`^(?:this release does not know [a-z_]+'s migration (\d+)|the home had another [a-z_]+ migration (\d+) than this release has)$`)

// otherSchema is whether said, with exitRefused, is how cyfrd refuses a database
// that a release of another schema had last, which it says once it has found the
// home nobody's else: one that a restore after an update that failed replaces. The
// migration's number is written as cyfrd writes one, in four digits or as many more
// as it has.
func otherSchema(said string) bool {
	named := strangeMigration.FindStringSubmatch(said)
	if named == nil {
		return false
	}
	number := named[1] + named[2]
	n, err := strconv.ParseInt(number, 10, 64)
	return err == nil && fmt.Sprintf("%04d", n) == number
}

// noHome is how cyfrd refuses a database that holds nothing, an empty file among
// them, and leftHalf how it refuses a home whose files are not all there, or not
// all given to its user yet.
const noHome = "there is no home in the folder"

var leftHalf = []string{
	"the description at " + access.HomeDescription + " cannot be read",
	"the description: folder is another user's, or is not shut to every other",
	"the machine does not let this user write the home's files",
}

// halfWritten is whether said, with exitRefused, is how cyfrd refuses a home that a
// restore cut short may have left.
func halfWritten(said string) bool { return said == noHome || slices.Contains(leftHalf, said) }

// checkHome has the home that the restore replaces checked, with the stack
// stopped, and answers what is wrong with it where it may be replaced all the
// same, and is kept: its database does not read or holds nothing, or, under this
// restore's own bar, it is one this restore cut short may have left
// (halfWritten). It answers "" for one that is whole or of another schema. Who
// has it open is asked after (refuseLiveMembers).
// A home that another process has is refused, one it had when it was first
// asked and that does not read since among them, and so is any other answer:
// what is not known of the home that is there is no reason to replace it.
func (r *restorer) checkHome() (damage string, err error) {
	fmt.Fprintln(r.out, "Checking the database that is there...")
	ctx, cancel := context.WithTimeout(r.ctx, homeCheckTimeout)
	defer cancel()
	held := false
	for deadline := time.Now().Add(liveSlotsWindow); ; time.Sleep(liveSlotsPoll) {
		status, said, err := r.askHome(ctx, checkExpr)
		switch {
		case err != nil && r.ctx.Err() != nil:
			return "", errors.New("cyfr restore was interrupted")
		case err != nil:
			return "", fmt.Errorf("The database that is there could not be checked (%v), and nothing is put back over it unchecked", err)
		case status == 0, status == exitRefused && otherSchema(said):
			return "", nil
		case held && status != exitHeld:
			return "", fmt.Errorf("After the stop another process still had CYFR's database, and it does not read now (cyfrd ended with status %d: %s), so nothing is put back over it. Once nothing has it, run 'cyfr restore %s' again", status, cmp.Or(said, "it said nothing"), r.snap.dir)
		case status == exitFaulted && access.SaysUnread(said), status == exitRefused && said == noHome:
			return said, nil
		case status == exitRefused && r.barredBy != "" && halfWritten(said):
			return said, nil
		case status != exitHeld:
			return "", fmt.Errorf("The database that is there could not be checked (cyfrd ended with status %d: %s), and nothing is put back over it unchecked", status, cmp.Or(said, "it said nothing"))
		case !time.Now().Add(liveSlotsPoll).Before(deadline):
			return "", fmt.Errorf("Another process still has CYFR's database %s after the stop (cyfrd: %s), and nothing is put back under it. Stop it where it runs, then run 'cyfr restore %s' again", liveSlotsWindow, said, r.snap.dir)
		}
		held = true
	}
}

// refuseLiveHome is refuseLiveMembers for a home whose database may not read.
// One that is damaged is set aside and not written over (writeOwned). Where it
// does not even say who has it open, the restore goes on only for whoever takes
// that on themselves (acceptUnread), but for one that this same restore cut
// short may have left so, whose bar has kept every server off it.
func (r *restorer) refuseLiveHome() error {
	if !r.sqliteLive {
		return r.refuseLiveMembers()
	}
	damage, err := r.checkHome()
	if err != nil {
		return err
	}
	if damage == "" {
		return r.refuseLiveMembers()
	}
	r.damage, r.aside = damage, access.HomeFolder+".damaged-"+updateNow().UTC().Format("20060102T150405Z")
	if r.barredBy != "" {
		return r.refuseLiveMembers()
	}
	ctx, cancel := r.detached(composeRunTimeout)
	defer cancel()
	status, said, err := r.askHome(ctx, liveSlotsExpr)
	if err != nil || status != exitFaulted || !r.saysNoHolder(said) {
		return r.refuseLiveMembers()
	}
	return r.acceptUnread(damage)
}

// saysNoHolder is whether said, what cyfrd failed with where it was asked who has
// the damaged home, is that its database does not say: it does not read, or it
// holds nothing, so there is no table to read it from.
func (r *restorer) saysNoHolder(said string) bool {
	return access.SaysUnread(said) || r.damage == noHome && said == "the transaction failed"
}

// acceptUnread has a person at a terminal, or --force, take it on themselves
// that no other server has the home whose database is damaged as damage says.
func (r *restorer) acceptUnread(damage string) error {
	fmt.Fprintf(r.errOut, `CYFR's database, %s, is damaged (cyfrd: %s).
It says who has it open, and that cannot be read from it now. CYFR is stopped, and no other process on this machine has it. A server on another machine that shares this folder would not be seen, and would write over what is put back.
The damaged files are not deleted: they are moved to %s.
`, databaseFile, damage, r.asideSaid())
	if r.force {
		fmt.Fprintln(r.errOut, "Going on, as --force says.")
		return nil
	}
	if !personAtTerminal() {
		return errors.New("Whether another server has the damaged database cannot be told, and there is no terminal to ask at. Where none has, run it again with --force")
	}
	typed, err := ask(r.ctx, bufio.NewReader(askInput), r.errOut, "Go on, though it cannot be told whether another server has it? (yes/no)", "no")
	if err != nil {
		return errors.New("cyfr restore was interrupted")
	}
	if typed = strings.ToLower(typed); typed != "yes" && typed != "y" {
		return errors.New("Whether another server has the damaged database cannot be told, and the restore was not to go on without that")
	}
	return nil
}

// unansweredHolders is whether err, of a read of who has the home, is of what
// this restore cut short left in its place, which is set aside: any other read
// that failed is a refusal, under the restore's own bar too.
func (r *restorer) unansweredHolders(err error) bool {
	var failed offlineFailure
	if r.barredBy == "" || r.aside == "" || !errors.As(err, &failed) {
		return false
	}
	return failed.status == exitFaulted && r.saysNoHolder(failed.said) || failed.status == exitRefused && halfWritten(failed.said)
}

// asideSaid is where the damaged home is set aside, by its path in CYFR's
// folder.
func (r *restorer) asideSaid() string { return "data/" + path.Base(r.aside) }

// saySetAside says where the damaged files are, once the restore is through.
func (r *restorer) saySetAside() {
	if r.aside == "" {
		return
	}
	fmt.Fprintf(r.out, "The damaged database, and all that was beside it, is in %s. Once you need it no more, remove it with:\n  %s\n", r.asideSaid(), removal(r.asideSaid(), true))
}

// startsAgain is what a person does after a restore that put nothing back.
func (r *restorer) startsAgain() string {
	if r.barredBy != "" {
		return "CYFR stays barred from starting until 'cyfr restore " + r.barredBy + "' has put its snapshot back"
	}
	if r.headless {
		return "This folder holds no CYFR, as before"
	}
	if r.aside != "" {
		return "CYFR does not start on its damaged database: run 'cyfr restore " + r.snap.dir + "' again to put the snapshot back"
	}
	return "Start the stack again with 'cyfr up'"
}

// databaseReads is whether the database of the CYFR in the working directory
// reads, as its container's log has it: not where CYFR is stopped, or is started
// over and over, on one that does not; well where it runs and has said no such
// thing; and unsaid with no container, and where the log does not read.
func databaseReads(ctx context.Context, e stackEngine) reading {
	cs, err := e.Containers(ctx)
	i := slices.IndexFunc(cs, func(c access.Container) bool { return c.Service == access.CyfrService })
	if err != nil || i < 0 {
		return readsUnsaid
	}
	res, err := e.Docker().Run(ctx, access.Call{Args: []string{"logs", "--tail", "20", cs[i].Name}, Deadline: composeRunTimeout})
	if err != nil || res.ExitCode != 0 {
		return readsUnsaid
	}
	runs, unread := cs[i].State == "running", access.SaysUnread(raisedMessage(res.Stderr, res.Stdout))
	switch {
	case unread && !runs:
		return readsNot
	case runs && !unread:
		return readsWell
	}
	return readsUnsaid
}
