// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os/exec"
	"regexp"

	"github.com/cyfr/codex/internal/access"
)

// stackKeys answers the assignments that give a .env whose values are values
// the keys the stack needs and it lacks, and nothing else; the caller writes
// them through the engine's editor (access.EditEnv). A key that is present is
// never rewritten, but the AppArmor profile's name, cyfr's own; a malformed
// one is refused (envKeys.runtime). Each key reads as its
// last assignment, as compose and every read of the CLI read it.
//
// The CYFR's id is made for a new .env alone, as its tunnel key is: a home
// opens under the id it was made with and no other. No keyring is ever among
// them: the teller makes CYFR's, in a folder that it alone reads.
func stackKeys(values map[string]string, fresh bool) (map[string]string, []envChange, error) {
	keys := newKeys()
	if err := keys.runtime(values); err != nil {
		return nil, nil, err
	}
	keys.profile(values, fresh)
	if fresh {
		if err := keys.newHome(values); err != nil {
			return nil, nil, err
		}
	}
	return keys.add, keys.changes, nil
}

// newProject is the name a new .env gives the folder's stack in Docker, taken for
// the folder in the same step (access.Engine.Reserve): the one the folder has
// taken before, whose .env is gone, and otherwise a new one, which no other
// folder's stack has. A Docker not installed holds none; one that does not say
// whose what it holds is ends the first run.
func newProject(ctx context.Context) (string, error) {
	e, err := openEngine(".")
	if err != nil {
		return "", engineFailure(err)
	}
	unlock, err := e.Lock("up")
	if err == nil {
		defer unlock()
		err = e.Reserve(ctx)
	}
	switch {
	case errors.Is(err, exec.ErrNotFound):
		return access.NewProject()
	case err != nil:
		return "", fmt.Errorf("%w. CYFR was not set up", engineFailure(err))
	}
	return e.Project(), nil
}

// refuseEnterprise refuses --enterprise: a machine that hosts many CYFRs
// runs cyfr-hostd, a service of the machine's own, and no stack of cyfr's.
func refuseEnterprise(asked bool) error {
	if !asked {
		return nil
	}
	return errors.New("cyfr up sets up one CYFR, and nothing was changed. A machine that hosts many runs cyfr-hostd as a service of its own, from the image ghcr.io/cyfrworks/cyfr-enterprise (cyfr-hostd serve --help says how). There, each CYFR is made at the address your proxy serves it, and the answer is its setup link:\n  cyfr-hostd home create --address https://<its address>")
}

// devBuildNotice is what a first run of a development build ends on.
const devBuildNotice = `
⚠  dev build — docker-compose.yml, Caddyfile, .env.example and the seccomp
   profiles are only fetched for released versions. Lay a release's scaffold
   down here (scripts/release/scaffold.sh makes one of a checkout).
`

// setupMinted is the token of the setup link this run made, for a CYFR that
// it starts for the first time: it is told once, and kept nowhere.
var setupMinted string

// setupLinkAt is a setup link as `cyfrd admin setup-link` prints it, the
// token its fragment.
var setupLinkAt = regexp.MustCompile(`(?m)^https?://\S+/setup#([0-9a-f]{64})\s*$`)

// mintSetupToken has the home make a token that makes whoever opens it an
// administrator, and its first person where there is none, with nobody
// serving the home. The one before is none any more.
func mintSetupToken(ctx context.Context, e stackEngine) (string, error) {
	res, err := e.MakeSetupLink(context.WithoutCancel(ctx))
	if failed := callFailure(e.Redactor(), res, err); failed != nil {
		if said := raisedMessage(res.Stderr); said != "" {
			return "", errors.New(e.Redactor().Text(said))
		}
		return "", failed
	}
	link := setupLinkAt.FindSubmatch(res.Stdout)
	if link == nil {
		return "", errors.New("CYFR answered with no setup link")
	}
	return string(link[1]), nil
}

// beforeStart writes what CYFR is started with (access.PlaceHome) and, for
// one that has never been started, has it make its setup link, which it does
// only while nobody serves it.
func beforeStart(ctx context.Context, e stackEngine) error {
	setupMinted = ""
	fresh, err := e.PlaceHome(context.WithoutCancel(ctx))
	if err != nil {
		return fmt.Errorf("CYFR did not start: %w", engineFailure(err))
	}
	if !fresh {
		return nil
	}
	if setupMinted, err = mintSetupToken(ctx, e); err != nil {
		return fmt.Errorf("CYFR did not start: its setup link could not be made (%w)", err)
	}
	return nil
}

// setupLink is the link that sets up the CYFR at address with the token this
// run made: its setup page, the token in the fragment, which no request
// carries and so no server log records. With none made here there is no such
// link, and ok is false.
func setupLink(address string) (link string, ok bool) {
	if setupMinted == "" {
		return "", false
	}
	return address + "/setup#" + setupMinted, true
}

// sayUnusedSetup says on out what becomes of the setup link this run made,
// where its start ended with failed: the link is told once, and the start that
// follows makes none. A CYFR that started on this machine alone is set up on
// this machine, at the address it answers at here, and never at the tailnet's,
// where nothing answers yet, and before that in the CYFR app by its private
// link, as app says (setupInApp; "" where that is off). Whoever has a CYFR that does not run is told how
// to make another.
func sayUnusedSetup(out io.Writer, words access.Words, app string, failed error) {
	if setupMinted == "" {
		return
	}
	if local := (startedLocally{}); errors.As(failed, &local) {
		fmt.Fprintln(out, "\n"+setupHereAlone(out, words, app))
		return
	}
	fmt.Fprintln(out, "\nNo one is set up on this CYFR yet. Once it runs and you can reach it, `cyfr setup-link` makes its setup link.")
}

// bootFatalMarker matches the start of the line a program of the stack ends
// with when it refuses to start: cyfrd's and the teller's own names, and
// Locus's `[Locus] FATAL:`.
var bootFatalMarker = regexp.MustCompile(`\[Locus\] FATAL:|^cyfrd: |^cyfr-teller: `)
