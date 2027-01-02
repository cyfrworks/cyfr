// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"strings"

	"github.com/cyfr/codex/internal/access"
)

// What cyfr asks a release: `cyfrd admin`'s own commands, each answered by
// the lines the shared code reads (CYFR_ROSTER=, CYFR_LIVE_SLOTS=,
// CYFR_SCHEMA= and CYFR_RELEASE=, CYFR_RESTORE_ID= and
// CYFR_RESTORE_DECLARED=).
const (
	// rosterExpr asks the home that is open which opening it is, beside
	// whoever holds its file.
	rosterExpr = "roster"
	// liveSlotsExpr asks who holds the home's file, with nobody serving it.
	liveSlotsExpr = "holders"
	// schemaExpr asks a program which schema it was built with, and which
	// release it is. It needs no home.
	schemaExpr = "schema"
	// markRestoreExpr declares the restore of the home.
	markRestoreExpr = "restore-declare"
)

// offlineCommand is the service and the command that answer ask with nothing
// of the stack running, as compose's run takes them: the image starts cyfrd.
func offlineCommand(ask string) []string {
	return append([]string{access.CyfrService}, access.Ask(ask)...)
}

// runningCommand is the service and the command that answer ask through the
// running CYFR, as compose's exec takes them.
func runningCommand(ask string) []string {
	return append([]string{access.CyfrService, access.Cyfrd}, access.Ask(ask)...)
}

// What declares a restore: declareWords names it in a sentence, and
// declareByHand is the service and the command a person runs it by.
const (
	declareWords  = "cyfrd admin " + markRestoreExpr
	declareByHand = access.CyfrService + " admin " + markRestoreExpr + " --description " + access.HomeDescription
)

// What a declared restore ends at the next start, what it suspends, whom it lets in
// again, and what its people do then (architecture/modules/sanctum.md §4.13).
const (
	restoreTakesAway = "next start signs everyone out, and ends shared credentials and Always allow answers from the backup"
	restoreSuspends  = "credentials, connected chats and scripts, schedules, webhooks and feeds are suspended until each person presses Use again for their own, under Settings → Security"
	restoreLoses     = "Afterwards everyone signs in again. Shared credentials and Always allow answers are gone, and " + restoreSuspends + "."
	restoreAdmits    = "Someone you removed after the backup was made can sign in again"
	restoreNext      = "Once CYFR runs, everyone signs in again. While it cannot reach the account service, nobody can from another computer. Each device waits until its person confirms it with their passkey. " +
		"The " + restoreSuspends + ". " + restoreAdmits + ": remove them again."
)

// raisedMessage is the last line cyfrd ended with in streams, "cyfrd: " and
// why, without its name; "" for none.
func raisedMessage(streams ...[]byte) string {
	for _, stream := range streams {
		lines := strings.Split(string(stream), "\n")
		for i := len(lines) - 1; i >= 0; i-- {
			if why, ok := strings.CutPrefix(strings.TrimSpace(lines[i]), "cyfrd: "); ok {
				return why
			}
		}
	}
	return ""
}

// requiredServices are the services of the bundled stack by their names.
var requiredServices = []string{access.CyfrService, "teller"}

// stopOrder is the order the stop step stops services in: whoever is in
// front of CYFR first, then CYFR, then the teller it still asks while it
// closes, then locus before the guard whose network namespace it shares. A
// running service it does not name is stopped with the rest after them.
var stopOrder = []string{"caddy", "tailscale", linkService, access.CyfrService, "teller", "locus", "locus-guard"}

// databaseFile is the home's database at its place in CYFR's folder.
var databaseFile = filepath.Join("data", "home", "home.db")

// neverBooted reports whether the CYFR in the working directory has never
// booted: it has no database. The home's folder is CYFR's own user's, so one
// that is there and shut to this person is a home that was made.
func neverBooted() bool {
	_, err := os.Lstat(databaseFile)
	return errors.Is(err, fs.ErrNotExist)
}

// readRunningSchema answers `cyfrd admin schema` from this directory's cyfrd:
// through its running container, found by the compose project's labels, or,
// with none running, from image, the image its compose file names, in a
// container that mounts nothing and has no network, unless it is own, this
// cyfr's release's, there is none, or there is no database
// (errNothingToAsk). An own cyfrd that runs and does not answer has nothing
// to say against its release either. No other folder's cyfrd is asked
// (access.Engine.CheckOwner).
func readRunningSchema(ctx context.Context, image string, own bool) (string, error) {
	e, err := openEngine(".")
	if err == nil {
		err = e.CheckOwner(ctx)
	}
	if err != nil {
		return "", engineFailure(err)
	}
	ids, err := schemaDocker(ctx, nil, "ps", "-q", "--filter", "label=com.docker.compose.project="+e.Project(), "--filter", "label=com.docker.compose.service="+access.CyfrService, "--filter", "label=com.docker.compose.oneoff=False", "--filter", "status=running")
	if err != nil {
		return "", err
	}
	switch running := strings.Fields(ids); {
	case len(running) > 1:
		return "", fmt.Errorf("%d %s containers of CYFR's folder run", len(running), access.CyfrService)
	case len(running) == 1:
		output, err := schemaDocker(ctx, nil, "exec", running[0], access.Cyfrd, "admin", schemaExpr)
		if err != nil && own && ctx.Err() == nil {
			err = errNothingToAsk
		}
		return output, err
	case own || image == "" || neverBooted():
		return "", errNothingToAsk
	}
	// Named, so it is removed by its name however the read ends: a docker
	// client that is cancelled leaves its container running.
	name := schemaContainerName()
	defer removeSchemaContainer(name)
	return schemaDocker(ctx, nil, access.ContainerRun("--rm", "--name", name, "--pull", "never", "--network", "none", "--read-only",
		"--cap-drop", "ALL", "--security-opt", "no-new-privileges", "--entrypoint", access.Cyfrd, image, "admin", schemaExpr)...)
}

// placeRoot is where a container that reads or writes the home's folders has
// data/ whole: the folder cyfrd's and the teller's own containers have theirs
// in.
var placeRoot = path.Dir(access.HomeFolder)

// readConfig reads the stack's configuration and derives what the snapshot
// copies, refusing a stack it cannot snapshot: the home's folders are read
// through Locus's image, which has the programs that read, since CYFR's own
// has none.
func (u *updater) readConfig() error {
	ctx, cancel := context.WithTimeout(u.ctx, composeRunTimeout)
	defer cancel()
	args, err := u.composeArgs(ctx, "config", "--format", "json")
	if err != nil {
		return fmt.Errorf("docker compose could not read CYFR's configuration (%v); %s", err, u.unchanged(nothingWasChanged))
	}
	raw, err := u.dockerOutput(ctx, args...)
	if err != nil {
		return fmt.Errorf("docker compose could not read CYFR's configuration (%v); %s", err, u.unchanged(nothingWasChanged))
	}
	c, _, err := readStack(raw)
	if err != nil {
		return fmt.Errorf("%v, so cyfr %s cannot back it up; %s", err, u.command, u.unchanged(nothingWasChanged))
	}
	if barredBy, in := standingBar(".env"); barredBy != "" {
		return fmt.Errorf("A cyfr restore of %s has not finished (%s is set in %s), so CYFR may be half restored. Run `%s` again before cyfr %s; %s", barredBy, restoreBarrier, in, restoreCommand(barredBy), u.command, u.unchanged(nothingWasChanged))
	} else if in != "" {
		return errUnreadBar
	}
	if f, err := os.Open(".env"); err != nil {
		return fmt.Errorf("cyfr %s cannot read .env (%v), which belongs in the backup; %s", u.command, err, u.unchanged(nothingWasChanged))
	} else {
		f.Close()
	}
	u.config = c
	return nil
}

// readStack is the stack `docker compose config --format json` wrote as raw:
// what a snapshot reads of it and a restore writes, and the snapshot whose
// bar its CYFR's service is given, "" for none.
func readStack(raw string) (*stackConfig, string, error) {
	var config composeConfig
	if err := json.Unmarshal([]byte(raw), &config); err != nil {
		return nil, "", errors.New("docker compose's configuration is not valid JSON")
	}
	project, err := os.Getwd()
	if err != nil {
		return nil, "", fmt.Errorf("CYFR's folder could not be read (%v)", err)
	}
	for _, at := range []struct{ service, target, folder string }{
		{access.CyfrService, access.HomeFolder, "home"},
		{"teller", access.TellerFolder, "teller"},
	} {
		service, ok := config.Services[at.service]
		if !ok {
			return nil, "", fmt.Errorf("docker-compose.yml has no %s service", at.service)
		}
		mounts, err := service.mounts()
		if err != nil {
			return nil, "", err
		}
		// Its folder is where a start makes it (access.PlaceHome), or cyfr
		// would keep one folder while CYFR lives in another.
		source, ok := mountedHost(mounts, at.target)
		if own := filepath.Join(project, "data", at.folder); !ok || resolvedOr(source) != resolvedOr(own) {
			return nil, "", fmt.Errorf("the %s service has a folder other than data/%[3]s at %[2]s", at.service, at.target, at.folder)
		}
	}
	kept, problem := keptIn(config)
	if problem != "" {
		return nil, "", errors.New(strings.TrimSuffix(problem, "; nothing was changed"))
	}
	c := &stackConfig{
		image:    config.Services["locus"].Image,
		mounts:   []composeMount{{Type: "bind", Source: filepath.Join(project, "data"), Target: placeRoot}},
		dataPath: placeRoot, dbPath: access.HomeFolder + "/home.db",
		kept: kept,
	}
	if c.image == "" {
		return nil, "", errors.New("docker-compose.yml has no locus service with an image, which cyfr needs to read and write CYFR's folders")
	}
	return c, serviceSetting(config.Services[access.CyfrService].Environment, restoreBarrier), nil
}

// homeEngine is what the engine does of the home itself: it writes what CYFR
// is started with, and has it make its setup link.
type homeEngine interface {
	PlaceHome(ctx context.Context) (fresh bool, err error)
	MakeSetupLink(ctx context.Context) (access.Result, error)
}
