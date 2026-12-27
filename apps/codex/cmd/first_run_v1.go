// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/apparmor"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/release"
)

// schemaRefused and schemaWanted read the two schemas Arca names when a boot
// refuses a database (Arca.SchemaFingerprint), in the words of every release.
var (
	schemaRefused = regexp.MustCompile(`^\[Arca\] FATAL: .*was built from a different schema \(([^)]*)\)`)
	schemaWanted  = regexp.MustCompile(`this release's schema is ([0-9A-Za-z]+)`)
)

// notSetUpMarker begins the line the boot of a CYFR with no person yet
// logs (Cyfr.Application.not_set_up_marker/0), unless its setup link is
// spent, whose line begins otherwise; setUpMarker begins the line
// CYFR logs once it gains its first person
// (Arca.InstallationClaims.set_up_marker/0), after which the boot's line no
// longer stands.
const (
	notSetUpMarker = "[Cyfr] Not set up:"
	setUpMarker    = "[Cyfr] Set up:"
)

// generateSecretKey returns a 64-byte cryptographically random key, base64url-encoded.
func generateSecretKey() (string, error) {
	b := make([]byte, 64)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return base64.URLEncoding.EncodeToString(b), nil
}

// generateKeyring returns a new CYFR_CRYPTO_KEYRING, the CYFR's own key
// to its data at rest, as cyfr reads it (Cyfr.RuntimeConfig.crypto_keyring/2):
// JSON naming one key of 32 random bytes, base64, under its own label,
// which is the primary.
func generateKeyring() (string, error) {
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	ring, err := json.Marshal(map[string]any{
		"primary": keyringLabel,
		"keys":    map[string]string{keyringLabel: base64.StdEncoding.EncodeToString(b)},
	})
	return string(ring), err
}

// keyringLabel is the label of the key the first run mints: a rotation adds the
// next under a label of its own and keeps this one until every row is
// sealed again.
const keyringLabel = "k1"

// stackKeys answers the assignments that give a .env whose values are
// values the keys the stack needs and it lacks, and nothing else; the
// caller writes them through the engine's editor (access.EditEnv). A key that is
// present is never rewritten, but the AppArmor profile's name, cyfr's own; a malformed root or service id, and a
// service key that does not derive from the root beside it, are refused,
// since writing around them would leave cyfr and Locus's runtime role
// unable to authenticate each other. Each key reads as its last
// assignment, as compose, the engine and every read of the CLI read it,
// and the editor writes over that one.
//
// The keyring, CYFR_CRYPTO_KEYRING, and the CYFR's id, CYFR_INSTANCE_ID,
// are minted for a fresh .env alone.
// The runtime root and the runtime role's key are one pair: with neither, both
// are minted; with the root alone, the key is derived from it for
// LOCUS_RUNTIME_SERVICE_ID (wrk_locus when .env names none). The builds
// key is minted for a fresh .env alone, so a new home builds; in a .env
// that exists, an empty or absent builds key is builds turned off, and is
// left so. The tunnel key is minted for a fresh .env alone too: a server
// keeps its private address for good, and a .env from an earlier build is
// not carried across.
func stackKeys(values map[string]string, fresh bool) (map[string]string, []envChange, error) {
	add := map[string]string{}
	var changes []envChange
	set := func(key, value string) {
		add[key] = value
		changes = append(changes, envChange{key})
	}
	mint := func(key string, generate func() (string, error)) error {
		v, err := generate()
		if err != nil {
			return fmt.Errorf("generate %s: %w", key, err)
		}
		set(key, v)
		return nil
	}

	// A hosting machine's .env holds the machine's keys and none of one
	// CYFR's: each CYFR's keyring, id, setup token and tunnel key are made
	// by its create (Enterprise.Hosting.Operator.create/1).
	hosting, err := release.Enterprise(values)
	if err != nil {
		return nil, nil, err
	}

	if values[secretKeyBaseVar] == "" {
		if err := mint(secretKeyBaseVar, generateSecretKey); err != nil {
			return nil, nil, err
		}
	}
	if values[backendsKeyVar] == "" {
		if err := mint(backendsKeyVar, generateHexKey); err != nil {
			return nil, nil, err
		}
	}
	if !hosting && values[setupTokenVar] == "" {
		if err := mint(setupTokenVar, generateHexKey); err != nil {
			return nil, nil, err
		}
	}

	serviceID := values[serviceIDVar]
	if serviceID == "" {
		serviceID = defaultServiceID
	} else if !serviceIDPattern.MatchString(serviceID) {
		return nil, nil, refuseEnv("%s in .env is %q, which is not `wrk_` followed by 1 to 64 letters, digits, `_` or `-`, so no key can be derived for it: fix the id (and the matching entry of CYFR_LOCUS_RUNTIME_WORKERS) and run cyfr up again.", serviceIDVar, serviceID)
	}
	rootText, serviceKeyText := values[workerRootVar], values[serviceKeyVar]
	root, rootOK := decodeHexKey(rootText)
	switch {
	case rootText != "" && !rootOK:
		return nil, nil, refuseEnv("%s in .env is not 64 hexadecimal digits, so no service key can be derived from it: replace it with `openssl rand -hex 32` and remove %s, or remove both, and run cyfr up again.", workerRootVar, serviceKeyVar)
	case rootText == "" && serviceKeyText != "":
		return nil, nil, refuseEnv("%s is set in .env but %s, the root it is derived from, is not: set %s to the root that key was derived from, or remove %s so cyfr up mints both.", serviceKeyVar, workerRootVar, workerRootVar, serviceKeyVar)
	case rootText == "":
		minted, err := generateHexKey()
		if err != nil {
			return nil, nil, fmt.Errorf("generate %s: %w", workerRootVar, err)
		}
		set(workerRootVar, minted)
		root, _ = decodeHexKey(minted)
		fallthrough
	case serviceKeyText == "":
		set(serviceKeyVar, hex.EncodeToString(workerKey(root, serviceID)))
	default:
		key, keyOK := decodeHexKey(serviceKeyText)
		if !keyOK || !hmac.Equal(key, workerKey(root, serviceID)) {
			return nil, nil, refuseEnv("%s in .env is not the key %s derives for %s %s, so cyfr and Locus's runtime role could not authenticate each other: remove %s and run cyfr up again to derive it, or set %s to the root it was derived from.", serviceKeyVar, workerRootVar, serviceIDVar, serviceID, serviceKeyVar, workerRootVar)
		}
	}

	// The browser CORS allowlist: assigned, whatever it says stands, and
	// assigned empty it is the empty allowlist. Unassigned, the list the
	// application's own configuration sets stands, so cyfr up assigns the
	// empty allowlist itself — cyfr serves Prism, the API, /mcp and the
	// tinctures from its own origin, and behind the proxy of a browser
	// address they are still that one origin, so no browser client of
	// this stack is cross-origin. Never a wildcard.
	if _, assigned := values[corsOriginsVar]; !assigned {
		set(corsOriginsVar, "")
	}

	// The AppArmor profile the Locus services run under is cyfr's to name,
	// so a new .env, or one that names none, names the one built into this
	// cyfr. A name a .env holds is cyfr update's to change, with the
	// images it names: a start under another release's profile, by cyfr
	// up after the program alone was updated, would leave the keeper
	// refusing its boot.
	if (fresh && values[appArmorEnv] != apparmor.ProfileName) || values[appArmorEnv] == "" {
		set(appArmorEnv, apparmor.ProfileName)
	}

	// The keyring, minted once for a new .env: the one key to the CYFR's
	// data, which nothing derives. A .env from an earlier build is not
	// given one, since its data was sealed under another key; the boot
	// refuses it, naming the setting.
	if fresh && !hosting && values[keyringVar] == "" {
		if err := mint(keyringVar, generateKeyring); err != nil {
			return nil, nil, err
		}
	}

	// The CYFR's id, minted once, when the CYFR is made: with a new .env.
	// A .env from an earlier build is not given one; the boot refuses it,
	// naming the setting.
	if fresh && !hosting && values[instanceIDVar] == "" {
		if err := mint(instanceIDVar, generateInstanceID); err != nil {
			return nil, nil, err
		}
	}

	if fresh && values[buildsKeyVar] == "" {
		if err := mint(buildsKeyVar, generateHexKey); err != nil {
			return nil, nil, err
		}
	}

	// The tunnel key, minted once for a new .env: its private half and
	// pre-shared key, which only the link service reads, and its public
	// half, which names the server's private address.
	if fresh && !hosting && values[link.KeyVar] == "" && values[link.PublicVar] == "" {
		key, public, err := link.Mint()
		if err != nil {
			return nil, nil, fmt.Errorf("generate %s: %w", link.KeyVar, err)
		}
		set(link.KeyVar, key)
		set(link.PublicVar, public.String())
	}
	// The link service's key to cyfr's control channel, which the two
	// alone read.
	if fresh && !hosting && values[link.SecretVar] == "" {
		if err := mint(link.SecretVar, generateHexKey); err != nil {
			return nil, nil, err
		}
	}

	return add, changes, nil
}

// cyfrKeys are the settings of one CYFR's own keys, which a hosting
// machine's .env never holds (stackKeys).
var cyfrKeys = []string{keyringVar, instanceIDVar, setupTokenVar, link.KeyVar, link.PublicVar, link.SecretVar}

// hostingCreate is the operator's command that makes a CYFR on a hosting
// machine whose folder is dir, in the running cyfr container; its answer
// holds the CYFR's setup link. Docker Compose finds the stack from the
// folder it runs in, so the command enters dir first and runs as printed
// from wherever the person stands, a new login's home included.
func hostingCreate(dir string) string {
	return "cd " + shellWord(dir) + ` && docker compose exec cyfr bin/cyfr rpc 'IO.inspect(Enterprise.Hosting.Operator.create(%{address: "https://<its address>"}))'`
}

// enterpriseInPlace is --enterprise's refusal where CYFR's folder dir
// holds an ordinary CYFR, and the way that works: uninstall takes the
// stack, its networks (which one computer's one CYFR is told by, oneCYFR)
// and this program off, and prints the commands that remove what it
// leaves; with the folder and the volumes removed too (a snapshot of
// cyfr backup is in the folder, so one kept is moved out first), the install line
// with --enterprise sets a hosting machine up on a clean machine, which
// meets nothing of the old CYFR and whose commands need no CYFR_FOLDER.
func enterpriseInPlace(dir string) string {
	return "CYFR's folder " + dir + " holds an ordinary CYFR, and a CYFR does not become a hosting machine in place, so nothing was changed. To make a hosting machine of this computer, take this CYFR off with cyfr uninstall (to keep its data, run cyfr backup first and move the snapshot it writes in " + filepath.Join(dir, "backups") + " out of that folder), remove what it leaves, its folder " + dir + " and its volumes, by the commands it prints, then install again with --enterprise: " + installScript + " | sh -s -- --enterprise"
}

// hostingInit is whether cyfr up sets up a hosting machine: asked, in a new
// folder; or a folder whose .env says it is one (CYFR_ENTERPRISE=on). A
// CYFR that exists does not become one in place, so asked over an ordinary
// CYFR's .env it is refused before anything is written.
func hostingInit(asked, envExisted bool) (bool, error) {
	if !envExisted {
		return asked, nil
	}
	values, err := access.ReadEnvValues(".env")
	if err != nil {
		return false, fmt.Errorf("read .env: %w", engineFailure(err))
	}
	hosting, err := release.Enterprise(values)
	if err != nil {
		return false, err
	}
	if asked && !hosting {
		dir, _ := os.Getwd()
		return false, errors.New(enterpriseInPlace(dir))
	}
	return hosting, nil
}

// setupLink is the link that sets up the first person of the CYFR at
// address with the setup token .env's values hold: its setup page, the
// token in the fragment, which no request carries and so no server log
// records. With no token in .env there is no such link, and ok is false.
func setupLink(address string, values map[string]string) (link string, ok bool) {
	token := strings.TrimSpace(values[setupTokenVar])
	if token == "" {
		return "", false
	}
	return address + "/setup#" + token, true
}

// bootFatalMarker matches the start of the line a refused boot prints,
// whichever service and part refused (`[Cyfr] FATAL:`, `[Arca] FATAL:` for
// a database another schema built, `[Locus] FATAL:`), its sentence after
// it.
var bootFatalMarker = regexp.MustCompile(`\[[A-Z][A-Za-z.]*\] FATAL:`)

// schemaFatal is a boot's refusal of a database its release's schema did not
// build, in this cyfr's own words, "" for any other line: an older release's
// tells the person to delete the database. The way back is the cyfr that made
// it, whose release no line names. A database that records no schema is
// promised to none.
func schemaFatal(fatal string) string {
	rel, over := "the release docker-compose.yml names", ""
	if _, tag, _ := splitImageReference(composeCyfrImage("docker-compose.yml")); release.IsVersion(tag) {
		rel, over = "release "+tag, "\n"+startOver(tag)
	}
	if strings.HasPrefix(fatal, "[Arca] FATAL:") && strings.Contains(fatal, "records no schema fingerprint") {
		return "[Arca] FATAL: This CYFR's database records no schema, so " + rel + " cannot tell which version of CYFR made it and does not open it. Nothing in it was changed." + over
	}
	built, wants := schemaRefused.FindStringSubmatch(fatal), schemaWanted.FindStringSubmatch(fatal)
	if built == nil || wants == nil {
		return ""
	}
	return "[Arca] FATAL: " + schemasDiffer(built[1], rel, wants[1]) + ". Nothing in it was changed.\nTo keep it, put the cyfr that made it back: run 'cyfr update --version' with the release it ran, then 'cyfr up --force'." + over
}

// readSetUp reads setUp for the CYFR at head from the cyfr service's log
// since its current start, under the lock.
func readSetUp(ctx context.Context, e stackEngine, head access.Head) setUp {
	res, err := cyfrLogSinceStart(ctx, e, head)
	switch {
	case errors.Is(err, errNoCyfrRunning):
		return setUpStopped
	case err != nil || res.ExitCode != 0:
		return setUpUnknown
	}
	return setUpIn(res)
}

// setUpIn is what a cyfr log since its start, res, says of setup.
func setUpIn(res access.Result) setUp {
	log := string(res.Stdout) + "\n" + string(res.Stderr)
	if notSet := strings.LastIndex(log, notSetUpMarker); notSet >= 0 && !strings.Contains(log[notSet:], setUpMarker) {
		return setUpNone
	}
	return setUpDone
}

// upThenSetup is the next step of a CYFR that never booted: cyfr up, then
// its first person set up at the setup link link.
func upThenSetup(link string) string {
	return "Next: cyfr up. Then open " + link + " to set up its first person."
}

// neverBooted reports whether the CYFR in the working directory has never
// booted: .env leaves its database where the compose file puts it, the
// SQLite file data/cyfr.db (CYFR_DATA_PATH and CYFR_DATABASE_PATH
// unassigned), and its first boot has not made that file. A container is no witness, since cyfr down removes them all.
func neverBooted() bool {
	values, err := access.ReadEnvValues(".env")
	if err != nil {
		return false
	}
	for _, name := range []string{"CYFR_DATA_PATH", "CYFR_DATABASE_PATH"} {
		if _, assigned := values[name]; assigned {
			return false
		}
	}
	_, err = os.Lstat(filepath.Join("data", "cyfr.db"))
	return errors.Is(err, fs.ErrNotExist)
}
