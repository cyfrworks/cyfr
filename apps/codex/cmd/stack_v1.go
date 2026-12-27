// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"strings"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/release"
)

// stopOrder is the order the stop step stops services in: the proxies
// first, then cyfr, then locus before the guard whose network namespace it
// shares. A running service it does not name is stopped with the rest
// after them, so a stack of other names stops whole.
var stopOrder = []string{"caddy", "tailscale", "cyfr", "locus", "locus-guard"}

// deletesCallDetail is whether the new release's first opening of the
// database deletes the stored detail of earlier calls (callsDetailDeleted).
func (u *updater) deletesCallDetail() bool { return release.IsNewer(callsDetailDeleted, u.leaving) }

// noDatabase is whether CYFR's folder, the working directory, is seen to hold
// no database: none where its first boot makes one (neverBooted), nor a
// hosting machine's CYFRs. It is false where the compose files may put it
// elsewhere, or it cannot be looked for.
func noDatabase() bool {
	_, override, err := access.DefaultFiles(".")
	compose, _ := os.ReadFile("docker-compose.yml")
	if err != nil || override != "" || !dataMount.Match(compose) ||
		bytes.Contains(compose, []byte("CYFR_DATA_PATH")) || bytes.Contains(compose, []byte("CYFR_DATABASE_PATH")) {
		return false
	}
	_, err = os.Lstat(filepath.Join("data", cyfrsPart))
	return errors.Is(err, fs.ErrNotExist) && neverBooted()
}

// dataMount is the shipped compose file's mount of data/, the whole entry on
// a line of its own: ../data is another folder.
var dataMount = regexp.MustCompile(`(?m)^ *- \./data:/app/data$`)

// readRunningSchema answers schemaExpr's output from this directory's
// cyfr: through its running container, found by the compose project's
// labels, or, with none running, offline from image, the image its compose
// file names, unless it is own, this cyfr's release's, there is none, or there
// is no database (errNothingToAsk). An own cyfr that runs and does not answer
// has nothing to say against its release either.
func readRunningSchema(ctx context.Context, image string, own bool) (string, error) {
	project := access.ProjectName(".")
	ids, err := schemaDocker(ctx, nil, "ps", "-q", "--filter", "label=com.docker.compose.project="+project, "--filter", "label=com.docker.compose.service=cyfr", "--filter", "status=running")
	if err != nil {
		return "", err
	}
	var output string
	switch running := strings.Fields(ids); {
	case len(running) > 1:
		return "", fmt.Errorf("%d cyfr containers of CYFR's folder run", len(running))
	case len(running) == 1:
		output, err = schemaDocker(ctx, nil, "exec", running[0], "bin/cyfr", "rpc", schemaExpr)
		if err != nil && own && ctx.Err() == nil {
			err = errNothingToAsk
		}
	case own || image == "" || noDatabase():
		return "", errNothingToAsk
	default:
		// The release's runtime configuration needs a browser address, a
		// key base, a keyring and a tunnel key's public half to load; the
		// key base and the keyring are throwaways, given through the
		// environment so they are on no argv, and the public half one too,
		// which names no address this read serves. The read opens no data.
		key := make([]byte, 48+32)
		if _, err := rand.Read(key); err != nil {
			return "", err
		}
		ring, keyErr := generateKeyring()
		if keyErr != nil {
			return "", keyErr
		}
		// The container is named, so it is removed by its name however the
		// read ends: a cancelled or timed-out docker client leaves the
		// container running. Its own timeout bounds it when cyfr dies
		// before it can remove it.
		name := schemaContainerName()
		defer removeSchemaContainer(name)
		output, err = schemaDocker(ctx, []string{"CYFR_SECRET_KEY_BASE=" + hex.EncodeToString(key[:48]), keyringVar + "=" + ring, "CYFR_LINK_PUBLIC=" + hex.EncodeToString(key[48:])},
			access.ContainerRun("--rm", "--name", name, "--pull", "never", "--network", "none", "--read-only", "--user", "app",
				"--entrypoint", "/usr/bin/timeout", "-e", "CYFR_BROWSER=none", "-e", "CYFR_SECRET_KEY_BASE", "-e", keyringVar, "-e", "CYFR_LINK_PUBLIC",
				image, schemaReadLife, "/app/bin/cyfr", "eval", schemaExpr)...)
	}
	return output, err
}

// schemaReadLife bounds the offline read's container from inside, in
// seconds, within composeRunTimeout, the read's own bound.
const schemaReadLife = "90"

// readConfig reads cyfr's effective environment and mounts from compose and
// derives what the snapshot copies, refusing a setting it cannot snapshot
// and, for an update, one without the CYFR's id, which the release it
// starts refuses.
func (u *updater) readConfig() error {
	ctx, cancel := context.WithTimeout(u.ctx, composeRunTimeout)
	defer cancel()
	args, err := u.composeArgs(ctx, "config", "--format", "json")
	if err != nil {
		return fmt.Errorf("docker compose could not read the stack's configuration (%v); %s", err, u.unchanged(nothingWasChanged))
	}
	raw, err := u.configOutput(ctx, args...)
	if err != nil {
		return fmt.Errorf("docker compose could not read the stack's configuration (%v); %s", err, u.unchanged(nothingWasChanged))
	}
	var config composeConfig
	if err := json.Unmarshal([]byte(raw), &config); err != nil {
		return fmt.Errorf("docker compose's configuration did not read as JSON; %s", u.unchanged(nothingWasChanged))
	}
	cyfr, ok := config.Services["cyfr"]
	if !ok {
		return fmt.Errorf("the stack's configuration has no cyfr service; %s", u.unchanged(nothingWasChanged))
	}
	if len(cyfr.VolumesFrom) > 0 {
		return fmt.Errorf("the cyfr service mounts the volumes of %s (volumes_from), which cyfr %s cannot place, so it cannot snapshot the storage root; %s", strings.Join(cyfr.VolumesFrom, ", "), u.command, u.unchanged(nothingWasChanged))
	}
	mounts, err := cyfr.mounts()
	if err != nil {
		return fmt.Errorf("%v; %s", err, u.unchanged(nothingWasChanged))
	}
	env := func(name string) string { return serviceSetting(cyfr.Environment, name) }
	if snapshot := env(restoreBarrier); snapshot != "" {
		return fmt.Errorf("A cyfr restore of %s has not finished (%s is set in .env), so CYFR may hold the snapshot's data undeclared; run 'cyfr restore %s' again before cyfr %s; %s", snapshot, restoreBarrier, snapshot, u.command, u.unchanged(nothingWasChanged))
	}
	containerToHost := func(p string) (string, bool) { return mountedHost(mounts, p) }
	c := &stackConfig{image: cyfr.Image, mounts: config.resolve(mounts)}
	kept, problem := keptIn(config)
	if problem != "" {
		return fmt.Errorf("%s, so cyfr %s cannot snapshot them; %s", strings.ToUpper(problem[:1])+problem[1:], u.command, u.unchanged(nothingWasChanged))
	}
	c.kept = kept
	// nestedMounts answers every mount whose target lies strictly under the
	// container path root, shallower first, refusing one that is not a bind:
	// its bytes are no host directory the snapshot can copy.
	nestedMounts := func(root string) ([]storageMount, error) {
		var nested []storageMount
		for _, n := range mountsUnder(mounts, root) {
			v, target := n.mount, path.Clean(n.mount.Target)
			if v.Type != "bind" || v.Source == "" {
				return nil, fmt.Errorf("The storage root %s has a %s mount at %s, which cyfr %s cannot snapshot; %s", root, v.Type, target, u.command, u.unchanged(nothingWasChanged))
			}
			nested = append(nested, storageMount{rel: n.rel, host: resolvedOr(v.Source)})
		}
		sortByDepth(nested)
		return nested, nil
	}
	settingPath := func(name, fallback string) (string, error) {
		value, ok := settingPathIn(cyfr.Environment, name, fallback)
		if !ok {
			return "", fmt.Errorf("%s is set but blank; %s", name, u.unchanged(nothingWasChanged))
		}
		return value, nil
	}

	dataPath, err := settingPath("CYFR_DATA_PATH", "data")
	if err != nil {
		return err
	}
	if c.enterprise, err = enterpriseMachine(".env", u.unchanged(nothingWasChanged)); err != nil {
		return err
	}
	if !c.enterprise {
		dbPath, err := settingPath("CYFR_DATABASE_PATH", path.Join(dataPath, "cyfr.db"))
		if err != nil {
			return err
		}
		if _, ok := containerToHost(dbPath); !ok {
			return fmt.Errorf("The SQLite database %s is on no bind mount of the cyfr service, so cyfr %s cannot snapshot it; %s", dbPath, u.command, u.unchanged(nothingWasChanged))
		}
		c.dbPath = dbPath
	}
	switch storage := strings.ToLower(env("CYFR_STORAGE")); storage {
	case "", "local":
		c.storage = "local"
		host, ok := containerToHost(dataPath)
		if !ok {
			return fmt.Errorf("The storage root %s is on no bind mount of the cyfr service, so cyfr %s cannot snapshot it; %s", dataPath, u.command, u.unchanged(nothingWasChanged))
		}
		c.dataPath = dataPath
		nested, err := nestedMounts(dataPath)
		if err != nil {
			return err
		}
		fmt.Fprintf(u.out, "Storage root %s is %s on the host.\n", dataPath, resolvedOr(host))
		for _, n := range nested {
			fmt.Fprintf(u.out, "  %s is %s on the host.\n", path.Join(dataPath, n.rel), n.host)
		}
	case "s3":
		c.storage, c.hostState = "s3", path.Join(dataPath, hostPart)
		if _, ok := containerToHost(c.hostState); !ok {
			return fmt.Errorf("The host's state %s is on no bind mount of the cyfr service, so cyfr %s cannot snapshot it; %s", c.hostState, u.command, u.unchanged(nothingWasChanged))
		}
		if c.enterprise {
			c.cyfrs = path.Join(dataPath, cyfrsPart)
			if _, ok := containerToHost(c.cyfrs); !ok {
				return fmt.Errorf("The CYFRs' folder %s is on no bind mount of the cyfr service, so cyfr %s cannot snapshot it; %s", c.cyfrs, u.command, u.unchanged(nothingWasChanged))
			}
		}
	default:
		return fmt.Errorf("CYFR_STORAGE=%s is neither local nor s3; %s", storage, u.unchanged(nothingWasChanged))
	}

	// The keyring file is a dotenv file written by the engine's editor, so
	// access.ReadEnvValues reads the value back exactly. The keyring is
	// the one key to a CYFR's data: nothing derives it, and no other
	// setting stands in for it.
	// An enterprise machine's CYFRs each keep their keyring in their own
	// secrets folder, under the storage root, and have their own ids.
	if !c.enterprise {
		ring := cyfr.Environment[keyringVar]
		if ring == nil || strings.TrimSpace(*ring) == "" {
			return fmt.Errorf("%s is not set for cyfr, so a snapshot would hold no key to its data, and this release does not start without it; %s. Set %s to the keyring this CYFR's data was sealed with and run 'cyfr %s' again: a new keyring cannot read that data", keyringVar, u.unchanged(nothingWasChanged), keyringVar, u.command)
		}
		keyringText, err := access.EditEnv(nil, map[string]string{keyringVar: *ring}, nil)
		if err != nil {
			return engineFailure(err)
		}
		c.keyring = string(keyringText)
	}
	// The CYFR's id, which init mints into a new .env alone: the release
	// an update starts refuses its boot without it, so the update refuses
	// before anything stops. A backup starts no other release.
	if u.command == "update" && !c.enterprise && env(instanceIDVar) == "" {
		return fmt.Errorf("%s is not set for cyfr, and release %s does not start without it; %s. Set %s to this CYFR's id, the one its database records, or a new one (`openssl rand 10 | base32 | tr A-Z a-z`) where it records none, and run 'cyfr update' again", instanceIDVar, u.version, u.unchanged(nothingWasChanged), instanceIDVar)
	}
	if f, err := os.Open(".env"); err != nil {
		return fmt.Errorf("cyfr %s cannot read .env (%v), which the snapshot copies; %s", u.command, err, u.unchanged(nothingWasChanged))
	} else {
		f.Close()
	}
	if c.image == "" {
		return fmt.Errorf("the cyfr service names no image, through which cyfr %s reads its storage; %s", u.command, u.unchanged(nothingWasChanged))
	}
	if project, err := os.Getwd(); err == nil {
		c.state = stateIn(c.mounts, resolvedOr(filepath.Join(project, ".cyfr")))
	}
	u.config = c
	return nil
}

// cyfrsPart is an enterprise machine's CYFRs' folder under the storage
// root, cyfrs/<id>/ each, and on S3 storage the snapshot's part that
// copies it (stackConfig.cyfrs).
const cyfrsPart = "cyfrs"

// raisedMessage is the message of the first raise `bin/cyfr eval` printed
// in streams, the rest of its line "** (<kind>) <message>"; "" for none.
func raisedMessage(streams ...[]byte) string {
	for _, stream := range streams {
		for _, line := range strings.Split(string(stream), "\n") {
			if rest, ok := strings.CutPrefix(strings.TrimRight(line, "\r"), "** ("); ok {
				if _, message, ok := strings.Cut(rest, ") "); ok && strings.TrimSpace(message) != "" {
					return strings.TrimSpace(message)
				}
			}
		}
	}
	return ""
}

const (
	// rosterExpr reads who holds each file's lease through the running
	// cyfr (Cyfr.Release.holders/0), beside the activations of the CYFRs it
	// has open, so a holder that is none of them is a server outside this
	// stack, a successor that took an opening's own row over included.
	rosterExpr = `IO.puts("CYFR_ROSTER=" <> JSON.encode!(%{owners: Enum.map(Cyfr.Instances.open_instances(), & &1.activation), release: Prima.Version.current(), slots: Cyfr.Release.holders()}))`
	// liveSlotsExpr reads the same offline, in a container of the old image
	// with nothing of the stack running; Cyfr.Release.holders/0 raises on
	// any error, so an answer is a read.
	liveSlotsExpr = `IO.puts("CYFR_LIVE_SLOTS=" <> JSON.encode!(%{release: Prima.Version.current(), slots: Cyfr.Release.holders()}))`
	// schemaExpr reads the schema fingerprint of the cyfr code that runs
	// this CYFR's database, through the running node or offline in a
	// container of its image, and that code's release; a cyfr boots only on
	// a database its own fingerprint built, so the code's answer is the
	// database's.
	schemaExpr = `IO.puts("CYFR_SCHEMA=" <> Arca.SchemaFingerprint.current()); IO.puts("CYFR_RELEASE=" <> Prima.Version.current())`

	// markRestoreExpr declares the restore in every CYFR the restored
	// machine holds (Cyfr.Release.mark_restore/0), printing its lines.
	markRestoreExpr = `Cyfr.Release.mark_restore()`

	// callsDetailDeleted is the release whose first opening of a database
	// deletes every call stored before it and rebuilds the file
	// (Arca.CallLog.retire/1), so an update of a CYFR on an older one says
	// so before it asks.
	callsDetailDeleted = "0.6.0-alpha.23"

	// appWorkdir is the cyfr image's WORKDIR, against which the server
	// expands a relative path setting.
	appWorkdir = "/app"
)

// offlineCommand is the service and the command that answer expr with
// nothing of the stack running, as compose's run takes them.
func offlineCommand(expr string) []string {
	return []string{access.CyfrService, "bin/cyfr", "eval", expr}
}

// runningCommand is the service and the command that answer expr through the
// running CYFR, as compose's exec takes them.
func runningCommand(expr string) []string {
	return []string{access.CyfrService, "bin/cyfr", "rpc", expr}
}

// requiredServices are the services of the bundled stack by their names.
var requiredServices = []string{access.CyfrService}

// serviceSecrets are the settings of CYFR's service that hold a key to its
// data, which no compose output is said with.
var serviceSecrets = []string{keyringVar, "CYFR_SECRET_KEY_BASE"}

// What declares a restore: declareWords names it in a sentence, and
// declareByHand is the service and the command a person runs it by.
const (
	declareWords  = "Cyfr.Release.mark_restore/0"
	declareByHand = access.CyfrService + " bin/cyfr eval '" + markRestoreExpr + "'"
)

// What a declared restore takes away at the next start, and what its people
// do then.
const (
	restoreTakesAway = "the first start of each signs everyone out and turns off the API keys and webhooks the snapshot holds"
	restoreNext      = "Once CYFR runs, everyone signs in again. Where the snapshot held API keys, webhooks or saved credentials of theirs, their pages say which to re-enable and which to enter again."
)

// settingPathIn answers the container path a path setting names, fallback
// when it is unset, a relative one against the image's WORKDIR; ok is false
// for a setting that is set but blank.
func settingPathIn(environment map[string]*string, name, fallback string) (string, bool) {
	value := fallback
	if raw := environment[name]; raw != nil {
		if value = strings.TrimSpace(*raw); value == "" {
			return "", false
		}
	}
	if !path.IsAbs(value) {
		value = path.Join(appWorkdir, value)
	}
	return path.Clean(value), true
}

// homeEngine is what the engine does for this build's CYFR alone: nothing.
type homeEngine interface{}
