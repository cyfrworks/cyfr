// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bufio"
	"bytes"
	"cmp"
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base32"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"os"
	"os/exec"
	"os/signal"
	"os/user"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/apparmor"
	"github.com/cyfr/codex/internal/config"
	"github.com/cyfr/codex/internal/link"
	"github.com/cyfr/codex/internal/prompt"
	"github.com/cyfr/codex/internal/release"
	"github.com/cyfr/codex/internal/scaffold"
	"github.com/cyfr/codex/internal/version"
	"github.com/spf13/cobra"
	"gopkg.in/yaml.v3"
)

// scaffoldDownloadFailure is the refusal a failed scaffold download of
// release rel ends a first run (or cyfr up --force) with, before anything
// starts: the scaffold carries the compose file naming the images cyfr up
// runs, so no run goes on without it. A release file that fails
// verification (release.ErrUnverified) is refused before a byte is
// extracted, and a folder the scaffold writes in that is a link it does
// not follow (scaffold.ErrLinkNotFollowed) before a file is written; any
// other failure is the fetch's, most often the network's, and the person
// runs again, the command again names. A development build fetches no
// scaffold, so none of this is a source checkout's.
func scaffoldDownloadFailure(rel string, err error, again string) error {
	if errors.Is(err, release.ErrUnverified) {
		return fmt.Errorf("the scaffold of release %s failed verification, so nothing was extracted: %w", rel, err)
	}
	if errors.Is(err, scaffold.ErrLinkNotFollowed) {
		return fmt.Errorf("%w; no scaffold file was written", err)
	}
	return fmt.Errorf("CYFR's files for release %s could not be downloaded (%v), so nothing was started. This is most often the network: check that this computer reaches github.com, then run `%s` again", rel, err, again)
}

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

// generateInstanceID returns a new CYFR_INSTANCE_ID, the CYFR's id as cyfr
// reads it (Prima.Instance.valid_id?/1): 10 random bytes in base32,
// lowercase and unpadded, 16 characters of [a-z2-7]. It names the CYFR
// for good, through every opening and restore, and its database records
// it at the first opening, refusing one under another id.
func generateInstanceID() (string, error) {
	b := make([]byte, 10)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return strings.ToLower(base32.StdEncoding.EncodeToString(b)), nil
}

// instanceIDVar is the setting naming the CYFR this installation serves.
const instanceIDVar = "CYFR_INSTANCE_ID"

// keyringLabel is the label of the key the first run mints: a rotation adds the
// next under a label of its own and keeps this one until every row is
// sealed again.
const keyringLabel = "k1"

// generateHexKey returns 32 cryptographically random bytes as 64
// lowercase hexadecimal digits: the one form of CYFR_LOCUS_BACKENDS_KEY,
// CYFR_LOCUS_RUNTIME_ROOT and CYFR_LOCUS_BUILDS_KEY that cyfr and each service accept,
// and of CYFR_SETUP_TOKEN, which cyfr takes in lowercase alone.
func generateHexKey() (string, error) {
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return hex.EncodeToString(b), nil
}

// The stack's keys and the settings they pair with, as .env names them.
const (
	secretKeyBaseVar = "CYFR_SECRET_KEY_BASE"
	backendsKeyVar   = "CYFR_LOCUS_BACKENDS_KEY"
	setupTokenVar    = "CYFR_SETUP_TOKEN"
	workerRootVar    = "CYFR_LOCUS_RUNTIME_ROOT"
	serviceIDVar     = "LOCUS_RUNTIME_SERVICE_ID"
	serviceKeyVar    = "LOCUS_RUNTIME_KEY"
	buildsKeyVar     = "CYFR_LOCUS_BUILDS_KEY"
	corsOriginsVar   = "CYFR_CORS_ALLOWED_ORIGINS"

	// The runtime role's id when .env names none: docker-compose.yml's
	// default for both LOCUS_RUNTIME_SERVICE_ID and the entry of CYFR_LOCUS_RUNTIME_WORKERS.
	defaultServiceID = "wrk_locus"
)

// serviceIDPattern is the service id grammar the runtime role accepts.
var serviceIDPattern = regexp.MustCompile(`^wrk_[A-Za-z0-9_-]{1,64}$`)

// decodeHexKey is Prima.MacEnvelope.decode_root/1: exactly 64 hexadecimal
// digits, in either case, spelling 32 bytes.
func decodeHexKey(text string) ([]byte, bool) {
	if len(text) != 64 {
		return nil, false
	}
	b, err := hex.DecodeString(text)
	return b, err == nil
}

// workerKey is Prima.WorkerAuth.worker_key/2, the key of the worker service
// `serviceID`: HMAC-SHA256 keyed by the root over its label and the service
// id, one per line.
func workerKey(root []byte, serviceID string) []byte {
	mac := hmac.New(sha256.New, root)
	mac.Write([]byte("cyfr-locus/v1/runtime\n" + serviceID))
	return mac.Sum(nil)
}

// envChange names a setting cyfr up wrote into .env. It never carries
// the value.
type envChange struct {
	key string
}

// refuseEnv is the error for a .env cyfr up will not complete: a sentence
// naming the mismatch and the fix. Nothing is written.
func refuseEnv(format string, args ...any) error {
	return fmt.Errorf(format+" .env is unchanged.", args...)
}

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

// ensureEnvFileKeys adds the stack keys the dotenv file at path lacks
// (stackKeys) through the engine's editor (access.EditEnvFile), which keeps
// the file's mode and every other line, only when something was added. A
// refusal leaves the file as it was.
func ensureEnvFileKeys(path string) ([]envChange, error) {
	values, err := access.ReadEnvValues(path)
	if err != nil {
		return nil, fmt.Errorf("read %s: %w", path, engineFailure(err))
	}
	add, changes, err := stackKeys(values, false)
	if err != nil || len(changes) == 0 {
		return nil, err
	}
	if err := access.EditEnvFile(path, add, nil); err != nil {
		return nil, fmt.Errorf("write %s: %w", path, err)
	}
	return changes, nil
}

// newEnv is the .env the first run writes for a new home from the template at
// path, through the engine's editor (access.EditEnv): the stack's keys
// (stackKeys), the device settings as devices gives them (deviceEdits) and
// the local head's access settings, every other line of the template kept.
// For a hosting machine (hosting) it is CYFR_ENTERPRISE=on with its head
// (localHead), and the template's lines of one CYFR's keys removed.
func newEnv(path string, devices map[string]string, hosting bool) ([]byte, []envChange, access.Derivation, error) {
	tmpl, err := os.ReadFile(path)
	if err != nil {
		return nil, nil, access.Derivation{}, fmt.Errorf("Failed to read %s: %w", path, err)
	}
	values, err := access.ReadEnvValues(path)
	if err != nil {
		return nil, nil, access.Derivation{}, fmt.Errorf("Failed to read %s: %w", path, engineFailure(err))
	}
	set := map[string]string{}
	var removals []string
	if hosting {
		values[release.EnterpriseVar], set[release.EnterpriseVar] = "on", "on"
		removals = append(removals, cyfrKeys...)
	}
	add, changes, err := stackKeys(values, true)
	if err != nil {
		return nil, nil, access.Derivation{}, err
	}
	maps.Copy(set, add)
	maps.Copy(set, deviceEdits(values, devices))
	maps.Copy(values, add)
	d, err := localHead(values)
	if err != nil {
		return nil, nil, access.Derivation{}, err
	}
	maps.Copy(set, d.Assignments)
	text, err := access.EditEnv(tmpl, set, append(removals, d.Removals...))
	if err != nil {
		return nil, nil, access.Derivation{}, engineFailure(err)
	}
	return text, changes, d, nil
}

// writeFileAtomic replaces the file at path (through a symlink, the file it
// names) with data by renaming a complete temporary file over it, so a
// failed write never leaves a .env holding part of its keys.
func writeFileAtomic(path string, data []byte, mode os.FileMode) error {
	target := path
	if resolved, err := filepath.EvalSymlinks(path); err == nil {
		target = resolved
	}
	tmp, err := os.CreateTemp(filepath.Dir(target), "."+filepath.Base(target)+".tmp-*")
	if err != nil {
		return fmt.Errorf("write %s: %w", path, err)
	}
	defer os.Remove(tmp.Name())
	err = errors.Join(tmp.Chmod(mode), writeAll(tmp, data), tmp.Sync(), tmp.Close())
	if err == nil {
		err = access.ReplaceFile(tmp.Name(), target)
	}
	if err != nil {
		return fmt.Errorf("write %s: %w", path, err)
	}
	return nil
}

func writeAll(f *os.File, data []byte) error {
	_, err := f.Write(data)
	return err
}

// describeChanges names the settings cyfr up wrote, without their values.
func describeChanges(changes []envChange) string {
	parts := make([]string, len(changes))
	for i, c := range changes {
		parts[i] = c.key
	}
	return strings.Join(parts, ", ")
}

// forceRefetched names the deploy files `cyfr up --force` removes so the
// scaffold tarball lays them down again: docker-compose.yml, the Caddyfile
// and the seccomp profiles beside them, which `cyfr update` also
// refreshes. On a dev build the tarball is a no-op, so nothing is removed
// that could not be replaced.
func forceRefetched(releaseBuild bool) []string {
	if !releaseBuild {
		return nil
	}
	return append([]string{"docker-compose.yml", "Caddyfile"}, scaffold.SeccompProfiles...)
}

// refetchDeployFiles is cyfr up --force on a CYFR that exists: it removes
// the deploy files (forceRefetched) so the download lays them down again
// from this cyfr's release, and on a hosting machine pins its cyfr and
// link services to the enterprise image again (pinHosting). A file that
// cannot be removed would be kept as it is by the download, which skips
// an existing file, so the run refuses after the download, naming what is
// on disk then.
func refetchDeployFiles(ctx context.Context, hosting bool, errOut io.Writer) error {
	releaseBuild := version.Version != "dev" && version.Version != ""
	var removed, unremoved []string
	for _, name := range forceRefetched(releaseBuild) {
		switch err := os.Remove(name); {
		case err == nil:
			removed = append(removed, name)
		case !errors.Is(err, fs.ErrNotExist):
			unremoved = append(unremoved, fmt.Sprintf("%s (%v)", name, err))
		}
	}
	rel, err := fetchScaffold(version.Version)
	if err == nil {
		err = rel.Write(false)
	}
	if err != nil {
		stop := scaffoldDownloadFailure(version.Version, err, "cyfr up --force")
		// What --force removed is named here too: the refusal extracts
		// nothing, so it is missing until it runs again.
		if state := forceRemovalState(unremoved, removed); state != "" {
			return fmt.Errorf("%w.\n%s Fix the cause and run 'cyfr up --force' again", stop, state)
		}
		return stop
	}
	if len(unremoved) > 0 {
		return forceRemovalRefusal(unremoved, removed)
	}
	if hosting && releaseBuild {
		return pinHosting(ctx, "docker-compose.yml", version.Version)
	}
	return nil
}

// forceRemovalRefusal is up --force's refusal when files it re-fetches
// could not be removed (forceRemovalState).
func forceRemovalRefusal(unremoved, removed []string) error {
	return errors.New(forceRemovalState(unremoved, removed) + " Fix the cause and run 'cyfr up --force' again")
}

// forceRemovalState says what up --force's removals left on disk: the
// files it could not remove, kept as they were, and of the ones it
// removed, which are on disk again and which are missing because the
// download did not lay them down. Empty when it removed nothing and every
// removal held.
func forceRemovalState(unremoved, removed []string) string {
	var back, missing, parts []string
	for _, name := range removed {
		if fileExists(name) {
			back = append(back, name)
		} else {
			missing = append(missing, name)
		}
	}
	if len(unremoved) > 0 {
		parts = append(parts, fmt.Sprintf("cyfr up --force could not remove %s, so %s kept as %s and not fetched again.", joinNames(unremoved), plural(unremoved, "it is", "they are"), plural(unremoved, "it was", "they were")))
	}
	if len(back) > 0 {
		parts = append(parts, fmt.Sprintf("%s %s laid down again.", joinNames(back), plural(back, "was", "were")))
	}
	if len(missing) > 0 {
		parts = append(parts, fmt.Sprintf("%s %s removed and %s missing: the download did not lay %s down again.", joinNames(missing), plural(missing, "was", "were"), plural(missing, "is", "are"), plural(missing, "it", "them")))
	}
	return strings.Join(parts, " ")
}

// joinNames spells names as a list a person reads: "a", "a and b",
// "a, b and c".
func joinNames(names []string) string {
	if len(names) < 2 {
		return strings.Join(names, "")
	}
	return strings.Join(names[:len(names)-1], ", ") + " and " + names[len(names)-1]
}

// plural answers one for a single name and many for several.
func plural(names []string, one, many string) string {
	if len(names) == 1 {
		return one
	}
	return many
}

// refuseUndeclaredRestore refuses a start while .env bars a restore that
// has not been declared.
func refuseUndeclaredRestore() error {
	if snapshot, barred := restoreBarred(".env"); barred {
		return fmt.Errorf("A cyfr restore of %s has not been declared (%s is set in .env), so the stack must not start: the restored database would keep every credential the backup carried. Run 'cyfr restore %s' again, which puts every part back from the start and declares it", snapshot, restoreBarrier, snapshot)
	}
	return nil
}

func init() {
	upCmd.Flags().Bool("no-pull", false, "Do not pull the stack's images: on a first run, every one; on a later start, the ones this machine lacks")
	upCmd.Flags().Bool("enterprise", false, "On a first run, set up a hosting machine instead: many CYFRs, each at an address of its own behind your proxy, run by the enterprise image")
	upCmd.Flags().Bool("force", false, "Where CYFR is set up, lay docker-compose.yml, Caddyfile, keeper.seccomp.json and container.seccomp.json down again from this cyfr's release before the start (never .env or .env.example)")
	rootCmd.AddCommand(upCmd)
	rootCmd.AddCommand(downCmd)
}

// initOptions are cyfr up's flags, as its first run and the CYFR app's
// setup (initProject) take them. continuation is the command as given,
// for the run that continues once the requirements are installed
// (prepareMachine).
type initOptions struct {
	force, noPull bool
	// enterprise sets up a hosting machine (--enterprise): a new folder's
	// alone, or one whose .env says it is one already.
	enterprise   bool
	continuation continuation
	// project is the compose project's name where the caller chose it,
	// setup's work in a folder it entered; otherwise the working
	// directory's name.
	project string
	// dir is CYFR's folder where it does not exist yet: initProject makes
	// it and enters it just before its first write, and removes it again
	// when it fails while the folder is still empty.
	dir string
	// ask is a first run at a terminal, which asks how CYFR is reached
	// (reachAndStart): an ordinary CYFR's .env leaves CYFR_BROWSER to the
	// answer. Without it, a .env that does not say gets this computer
	// only, as nothing is asked.
	ask bool
}

// The steps a first run begins, as initProject's step is told them.
const (
	initStepFiles    = "files"
	initStepSettings = "settings"
	initStepImages   = "images"
)

// firstRun is cyfr up where CYFR's folder, dir, holds no CYFR yet, asking
// on the terminal: the machine's missing requirements first
// (prepareMachine), then, for a new CYFR, whether this machine's screen
// shows CYFR, then its files, keys and images (initProject), unless the
// run continued in a process of its own. Those questions come before
// anything is written, so a run declined, refused or interrupted at one
// leaves the folder as it was, and makes none where there was none. Then
// the start: an ordinary CYFR is first asked, at a terminal, how it is
// reached (reachAndStart); a hosting machine ends on the command that
// makes a CYFR (startHosting). An interrupt after the first write ends the
// run there (firstRunInterrupted). A folder with no compose file, which
// a development build downloads none of, is set up and not started.
func firstRun(ctx context.Context, dir string, o initOptions, out, errOut io.Writer) error {
	switch continued, err := prepareMachine(ctx, o.continuation, out, errOut); {
	case err != nil:
		return err
	case continued:
		return nil
	}
	if _, err := os.Stat(dir); errors.Is(err, fs.ErrNotExist) {
		o.dir = dir
	}
	fresh := o.dir != "" || !fileExists(".env")
	o.ask = askTerminal()
	screen := false
	if fresh && !o.enterprise {
		var err error
		if screen, err = askScreen(ctx, out); err != nil {
			return err
		}
	}
	if err := initProject(ctx, o, nil, out, errOut); err != nil {
		return err
	}
	if !access.HasComposeFile(".") {
		fmt.Fprintln(out, "Next: get docker-compose.yml + Caddyfile (a released CLI or a repo checkout), then 'cyfr up'.")
		return nil
	}
	values, _ := access.ReadEnvValues(".env")
	hosting, _ := release.Enterprise(values)
	var screenErr error
	if screen {
		// The password is asked here, not before the files are written:
		// sudo's login would lapse during the image pulls between them. A
		// refusal here, of the password or of an account that has left the
		// sudo group since the question, comes after the files are
		// written, and says so; CYFR still starts.
		const notSetUp = "so the screen was not set up; CYFR is set up in its folder."
		var refused passwordRefused
		var outside outsideTheGroups
		switch screenErr = screenOn(ctx, false, out); {
		case ctx.Err() != nil:
			return firstRunInterrupted()
		case errors.As(screenErr, &refused):
			screenErr = errors.New("The password was not accepted, " + notSetUp + " Run `cyfr screen on` to set it up")
		case errors.As(screenErr, &outside):
			screenErr = fmt.Errorf("Your account, %s, is not in the sudo or admin group, %s Whoever administers this machine can add your account to the sudo group; then run `cyfr screen on`", outside.account, notSetUp)
		}
	}
	if hosting {
		return errors.Join(startHosting(ctx, out, !o.noPull), screenErr)
	}
	return errors.Join(screenErr, reachAndStart(ctx, out, !o.noPull))
}

// firstRunInterrupted is how a first run interrupted after its first
// write, in CYFR's folder, the working directory, ends: nothing more is
// asked or started, and the setup is not finished (setupNotFinished):
// cyfr up run again takes the files, keys and images that are there and
// asks how CYFR is reached while .env does not say (reachAndStart).
//
// An interrupt after the answer was recorded, and before CYFR began to
// start, leaves CYFR set up and not started, and says that instead.
func firstRunInterrupted() interruption {
	dir, _ := os.Getwd()
	if state, err := folderHolds(dir); err == nil && state == folderSetUp {
		return interruption{errors.New("Interrupted. CYFR is set up in " + dir + " and has not started: run 'cyfr up' to start it.")}
	}
	return interruption{errors.New("Interrupted. " + setupNotFinished(dir) + ".")}
}

// reachAndStart starts the new ordinary CYFR in the working directory,
// first asking how it is reached while .env does not say, which only a
// first run at a terminal leaves it (initOptions.ask). The answer is
// recorded where it is given: this computer only, or a change not made,
// as CYFR_BROWSER=none; any other, as cyfr access browser applies it, its
// closing the start's own (reachClose). So the question is asked until it
// is answered, and never after: a start that fails, or an interrupt after
// the answer, leaves it answered. A join not made leaves CYFR started on
// this computer only, the error naming the command that joins it. With
// pull, the change and the start each pull the images they need and this
// machine lacks (warmPull).
func reachAndStart(ctx context.Context, out io.Writer, pull bool) error {
	values, err := access.ReadEnvValues(".env")
	if err != nil {
		return fmt.Errorf("read .env: %w", engineFailure(err))
	}
	if strings.TrimSpace(values["CYFR_BROWSER"]) != "" {
		return runUp(ctx, out, pull)
	}
	port := existingSelection(".env").port
	way, err := askReach(ctx, bufio.NewReader(askInput), out, func(r reach) error {
		_, err := access.Derive(r.target(), access.Current{Port: port}, nil)
		// The question is asked again on the next line: an input refused
		// is said by its reason alone, with no command to run again.
		var refused *access.Refusal
		if errors.As(err, &refused) && refused.Code == "access_invalid" {
			return refusalError{access.Refuse("access_invalid_asked", refused.Payload)}
		}
		return engineFailure(err)
	})
	if err != nil {
		return firstRunInterrupted()
	}
	var reachErr error
	if way.browser != access.BrowserNone {
		way.o.pull = pull
		reachErr = changeBrowser(ctx, way.browser, way.o, true, reachClose(out), out)
		if ctx.Err() != nil {
			// What the change says of a join it made or could not
			// cancel is true, and said first.
			if reachErr != nil && !errors.Is(reachErr, prompt.ErrAborted) {
				return interruption{errors.Join(reachErr, firstRunInterrupted().err)}
			}
			return firstRunInterrupted()
		}
		// Another command holds the lock: the change made nothing, and
		// the start would meet the same lock, so the run ends on the
		// lock's refusal alone, the question still unanswered.
		var r *access.Refusal
		if errors.As(reachErr, &r) && r.Code == "access_busy" {
			return reachErr
		}
		if reachErr != nil {
			reachErr = fmt.Errorf("%w\nCYFR is reached from this computer only. Run %s %s", reachErr, way.command(), way.purpose())
		}
	}
	if err := recordLocal(); err != nil {
		return errors.Join(reachErr, err)
	}
	if err := runUp(ctx, out, pull); err != nil {
		return errors.Join(err, reachErr)
	}
	return reachErr
}

// recordLocal answers how CYFR is reached with this computer only where
// .env does not say yet: the first run's answer 2, or a change not made.
// The rest of the head is this computer only's already (newEnv).
func recordLocal() error {
	values, err := access.ReadEnvValues(".env")
	if err != nil {
		return fmt.Errorf("read .env: %w", engineFailure(err))
	}
	if strings.TrimSpace(values["CYFR_BROWSER"]) != "" {
		return nil
	}
	if err := access.EditEnvFile(".env", map[string]string{"CYFR_BROWSER": access.BrowserNone}, nil); err != nil {
		return fmt.Errorf("write .env: %w", engineFailure(err))
	}
	return nil
}

// reachClose is how the first run's change of the browser address
// finishes: what the start does not say of it, a proxy's stated limit.
// The change's closing sentence is not said, since CYFR has not started
// yet; the start's ending says how it is reached.
func reachClose(out io.Writer) func(stackEngine, accessChange, bool) {
	return func(_ stackEngine, c accessChange, done bool) {
		if done && c.p.New.Browser == access.BrowserProxy {
			fmt.Fprintln(out, proxyTrustLimit(c.p.New.Publish))
		}
	}
}

// reach is an answer to the first run's question of how CYFR is reached:
// the browser address cyfr access browser applies, and its options.
type reach struct {
	browser string
	o       accessOptions
}

// target is the change r makes.
func (r reach) target() access.Target {
	return access.Target{Browser: r.browser, Domain: r.o.domain, Hops: r.o.proxyHops}
}

// command is the cyfr access browser command that applies r.
func (r reach) command() string {
	words := []string{"cyfr", "access", "browser", r.browser}
	if r.o.domain != "" {
		words = append(words, "--domain", r.o.domain)
	}
	if r.o.proxyHops != "" {
		words = append(words, "--proxy-hops", r.o.proxyHops)
	}
	return "`" + strings.Join(words, " ") + "`"
}

// purpose is what r's command does, as a sentence's end.
func (r reach) purpose() string {
	switch r.browser {
	case access.BrowserTailnet:
		return "to join this computer to your tailnet."
	case access.BrowserDomain:
		return "to reach CYFR at your domain."
	}
	return "to reach CYFR through your proxy."
}

// askReach asks how a new CYFR is reached, the first answer the default:
// a domain answer asks the domain, a proxy answer the domain and how many
// proxies stand in front of CYFR, each asked again, with the change's own
// reason, while check refuses it. An answer that is none of them is asked
// again; the end of the input answers this computer only. An interrupt
// answers ctx's error.
func askReach(ctx context.Context, in *bufio.Reader, out io.Writer, check func(reach) error) (reach, error) {
	local := reach{browser: access.BrowserNone}
	fmt.Fprintln(out, "")
	fmt.Fprintln(out, "Where will you open CYFR?")
	fmt.Fprintln(out, "  1. On your phone and laptop too, through Tailscale, a private network of your own devices. Needs a Tailscale account: you approve this computer with a link CYFR prints. This computer's name on Tailscale becomes public: its HTTPS certificate is listed in logs anyone can search.")
	fmt.Fprintln(out, "  2. On this computer only. Needs nothing more.")
	fmt.Fprintln(out, "  3. Anywhere on the internet, at a domain of yours. Needs the domain's DNS to name this computer, and its ports 80 and 443 open to the internet.")
	fmt.Fprintln(out, "  4. Through a proxy of your own (nginx, a tunnel, a NAS), at the domain it serves. Needs your proxy to forward to "+access.DefaultPublish+" on this computer.")
	fmt.Fprintln(out, "cyfr access browser changes it later.")
	// value asks question until check takes the answer it makes: "" at
	// the end of the input.
	value := func(question, def string, make func(string) reach) (string, error) {
		for {
			answer, more, err := askLine(ctx, in, out, question, def)
			if err != nil || answer == "" && !more {
				return "", err
			}
			if answer == "" {
				continue
			}
			err = check(make(answer))
			if err == nil {
				return answer, nil
			}
			if !more {
				return "", nil
			}
			fmt.Fprintln(out, err.Error())
		}
	}
	for {
		answer, more, err := askLine(ctx, in, out, "Choose 1, 2, 3 or 4", "1")
		if err != nil {
			return reach{}, err
		}
		switch answer {
		case "1":
			return reach{browser: access.BrowserTailnet}, nil
		case "2":
			return local, nil
		case "3":
			domain, err := value("Your domain, such as cyfr.example.com", "", func(d string) reach {
				return reach{browser: access.BrowserDomain, o: accessOptions{domain: d}}
			})
			if err != nil || domain == "" {
				return local, err
			}
			return reach{browser: access.BrowserDomain, o: accessOptions{domain: domain}}, nil
		case "4":
			domain, err := value("Your domain, such as cyfr.example.com", "", func(d string) reach {
				return reach{browser: access.BrowserProxy, o: accessOptions{domain: d, proxyHops: "1"}}
			})
			if err != nil || domain == "" {
				return local, err
			}
			hops, err := value("How many proxies stand in front of CYFR, yours included", "1", func(h string) reach {
				return reach{browser: access.BrowserProxy, o: accessOptions{domain: domain, proxyHops: h}}
			})
			if err != nil || hops == "" {
				return local, err
			}
			return reach{browser: access.BrowserProxy, o: accessOptions{domain: domain, proxyHops: hops}}, nil
		}
		if !more {
			return local, nil
		}
		fmt.Fprintln(out, "Answer 1, 2, 3 or 4.")
	}
}

// hostingCreate is the operator's command that makes a CYFR on a hosting
// machine, in the running cyfr container; its answer holds the CYFR's
// setup link.
const hostingCreate = `docker compose exec cyfr bin/cyfr rpc 'IO.inspect(Enterprise.Hosting.Operator.create(%{address: "https://<its address>"}))'`

// hostingEnding is a hosting machine's last word after each start: the
// next step, which gives no setup link: the machine has none, and each
// CYFR's is its create's answer. The create command is bare docker, which
// cyfr does not carry through the docker group: where the run went
// through it (groupRunning), the terminal is told to log in again first.
func hostingEnding(out io.Writer) {
	if groupRunning {
		fmt.Fprintln(out, "Log in again first: the docker group applies from your next login.")
	}
	fmt.Fprintln(out, "Next: make each CYFR at the address your proxy serves it; the answer is its setup link:")
	fmt.Fprintln(out, "  "+hostingCreate)
}

// sshTunnel is what a machine with no display adds to the setup link: the
// first person is made in a browser, the line that brings this machine's
// loopback port, where a CYFR with no browser address answers, to another
// computer, whose browser then opens the link at the same private
// address, a name under localhost that a browser takes to its own
// loopback, where the tunnel listens, and, for someone with no other
// computer, the tailnet address a phone opens.
func sshTunnel(port int) string {
	account := ""
	if u, err := user.Current(); err == nil {
		account = u.Username
	}
	host, _ := os.Hostname()
	p := strconv.Itoa(port)
	return "The first person is set up in a browser, not from this terminal alone.\n" +
		"From another computer: ssh -L " + p + ":127.0.0.1:" + p + " " + account + "@" + host + ", then open the link there.\n" +
		"With no other computer: run cyfr access browser tailnet (needs a Tailscale account); your phone opens its link."
}

// initProject is a first run's files, keys and images in the working
// directory, or in o.dir, which it makes and enters just before its first
// write; step, when set, is told each step it begins (the initStep*
// names), as the app's setup screen shows them. A run that fails while the
// folder it made is still empty removes it again.
func initProject(ctx context.Context, o initOptions, step func(name string), out, errOut io.Writer) (err error) {
	releaseBuild := version.Version != "dev" && version.Version != ""

	// What the first run cannot complete is refused before anything is
	// written: a folder Docker cannot name the project after, which every
	// start would refuse, and a .env every start refuses (envRefused).
	if o.project == "" {
		named := "."
		if o.dir != "" {
			named = o.dir
		}
		if err := projectNamed(named); err != nil {
			return err
		}
	}
	envExisted := o.dir == "" && fileExists(".env")
	if envExisted {
		if err := envRefused(".env"); err != nil {
			return err
		}
	}
	hosting, err := hostingInit(o.enterprise, envExisted)
	if err != nil {
		return err
	}
	begin := func(name string) {
		if step != nil {
			step(name)
		}
	}

	// The release's files, the guides, wit/, aqua/ and the deploy files
	// (docker-compose.yml, Caddyfile, .env.example and the services' env
	// examples), are fetched and verified before anything is written, none
	// for a dev build (version.Version "dev" or ""). A fetch that fails
	// stops the first run (scaffoldDownloadFailure) with nothing written.
	begin(initStepFiles)
	rel, err := fetchScaffold(version.Version)
	if err != nil {
		return scaffoldDownloadFailure(version.Version, err, "cyfr up")
	}
	// One computer holds one CYFR: where Docker holds another CYFR's
	// stack, by the networks the release's compose file fixes, the first
	// run is refused before anything is written (access HeldBy).
	if compose, ok := rel.File("docker-compose.yml"); ok {
		if err := oneCYFR(ctx, o, compose); err != nil {
			return err
		}
	}

	// The profile the Locus services run under is offered before anything
	// is written, so a person who declines it keeps the folder as it was.
	if err := ensureAppArmor(ctx, out, "cyfr up"); err != nil {
		return err
	}

	// An existing .env gains the keys it lacks before anything else
	// happens, so a .env the first run refuses leaves the folder as it was.
	var envChanges []envChange
	if envExisted {
		changes, err := ensureEnvFileKeys(".env")
		if err != nil {
			return err
		}
		envChanges = changes
	}

	// The folder is made where there is none, just before the first
	// write, and removed again by a failure that leaves it empty.
	if o.dir != "" {
		if err := os.MkdirAll(o.dir, 0o755); err != nil {
			return fmt.Errorf("cyfr cannot make CYFR's folder %s (%v), so nothing was changed", o.dir, err)
		}
		defer func() {
			if err != nil {
				_ = os.Remove(o.dir)
			}
		}()
		if err := enter(o.dir); err != nil {
			return err
		}
	}

	// The release's files are written, each file that exists kept. One
	// that cannot be written stops the first run, the folder it made
	// removed while still empty.
	if err := rel.Write(false); err != nil {
		return scaffoldDownloadFailure(version.Version, err, "cyfr up")
	}

	// A hosting machine's cyfr and link services run the enterprise image,
	// by its digest in this release's signed manifest, before .env is
	// written, so a refusal here leaves a folder up --enterprise takes up
	// again.
	if hosting && releaseBuild {
		if err := pinHosting(ctx, "docker-compose.yml", version.Version); err != nil {
			return err
		}
	}

	// Generate .env from the .env.example template laid down by the
	// scaffold, for this computer only, with the stack's keys minted into
	// it. If .env.example isn't present — a dev build, where the scaffold
	// download is a no-op — skip it; the dev-build notice below tells the
	// user where to get it.
	sel := existingSelection(".env")
	if !envExisted && fileExists(".env.example") {
		// The download takes no interrupt. One that came during it is
		// heeded here, before any key is minted.
		if ctx.Err() != nil {
			return firstRunInterrupted()
		}
		begin(initStepSettings)
		text, _, d, err := newEnv(".env.example", newDevices(ctx, o.project), hosting)
		if err != nil {
			return err
		}
		// Asked how CYFR is reached, an ordinary CYFR's .env says it once
		// it is answered (reachAndStart): till then, the first run is
		// not finished.
		if o.ask && !hosting {
			if text, err = access.EditEnv(text, nil, []string{"CYFR_BROWSER"}); err != nil {
				return engineFailure(err)
			}
		}
		if err := writeFileAtomic(".env", text, 0600); err != nil {
			return fmt.Errorf("Failed to write .env: %w", err)
		}
		sel = selection{profiles: d.Head.Profiles, port: d.Head.Port}
	}

	// Where nothing is asked, a .env an earlier first run left without
	// saying how CYFR is reached is this computer only, as a new one is.
	if !o.ask && fileExists(".env") {
		if err := recordLocal(); err != nil {
			return err
		}
	}

	if err := layFolder(sel.port, errOut); err != nil {
		return err
	}

	if !o.noPull {
		begin(initStepImages)
		images := imagesFromCompose("docker-compose.yml", sel.profiles)
		if len(images) == 0 {
			images = []string{cyfrRepository(hosting) + ":latest"}
		}
		if err := warmPull(ctx, imageRefs(images), false, out, errOut); err != nil {
			// The one error a pull answers is an interrupt.
			return firstRunInterrupted()
		}
	}

	// The files and keys are in the directory and .env; what the run says of
	// them is what it added to an existing .env, the one change a re-run
	// makes.
	if len(envChanges) > 0 {
		fmt.Fprintf(out, "Added to .env: %s.\n", describeChanges(envChanges))
	}
	// Only cyfr update first gives the Locus services the devices, saying
	// what that removes; the run says so where this machine could run them
	// and .env does not pass them.
	if values, err := access.ReadEnvValues(".env"); err == nil && passes(machineDevices()) && !passes(values) {
		fmt.Fprintln(out, devicesUpdateGives)
	}

	if !releaseBuild {
		fmt.Fprintln(out, "")
		fmt.Fprintln(out, "⚠  dev build — docker-compose.yml, Caddyfile, .env.example and the bundled")
		fmt.Fprintln(out, "   scaffold (guides, wit/, aqua/) are only fetched for released")
		fmt.Fprintln(out, "   versions. Copy those files from a repo checkout, or run the server from")
		fmt.Fprintln(out, "   the checkout itself as CONTRIBUTING.md's \"Running from source\" says.")
	}
	return nil
}

// oneCYFR refuses a first run, before it writes anything, where this
// computer already holds another CYFR, naming where, or where Docker
// cannot be asked whether it does (access HeldBy). The project is the one
// the first run would start, named after dir unless o names it.
func oneCYFR(ctx context.Context, o initOptions, compose []byte) error {
	dir := o.dir
	if dir == "" {
		var err error
		if dir, err = os.Getwd(); err != nil {
			return fmt.Errorf("cyfr cannot tell CYFR's folder (%v), so nothing was changed", err)
		}
	}
	held, err := access.HeldBy(ctx, cmp.Or(o.project, access.ProjectName(dir)), compose)
	if err != nil {
		return fmt.Errorf("%v, so nothing was written in %s", err, dir)
	}
	if held == "" {
		return nil
	}
	return fmt.Errorf("Nothing was written in %s: %s", dir, held)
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

// pinHosting writes the cyfr and link services of the compose file at
// path, as release ver's scaffold lays it down, to the enterprise image
// by its digest in ver's verified manifest (pinRelease). A file whose cyfr
// lines do not name the ordinary image at ver, or no file, is left as it
// is: another release's file is cyfr update's to change, never the first run's.
func pinHosting(ctx context.Context, path, ver string) error {
	data, err := os.ReadFile(path)
	switch {
	case errors.Is(err, fs.ErrNotExist):
		return nil
	case err != nil:
		return fmt.Errorf("read %s: %w", path, err)
	case !bytes.Contains(data, []byte("image: "+release.RepoCyfr+":"+ver+"@")):
		return nil
	}
	m, err := fetchManifest(ctx, ver)
	switch {
	case errors.Is(err, release.ErrUnverified):
		return fmt.Errorf("The manifest of release %s did not verify (%v), so %s still runs the ordinary image and .env was not written. Run cyfr up --enterprise again", ver, err, path)
	case err != nil:
		return fmt.Errorf("cyfr up --enterprise needs network access to release %s's manifest (%v); %s still runs the ordinary image and .env was not written. Run it again", ver, err, path)
	case m == nil || m.Version != ver:
		return fmt.Errorf("The manifest of release %s did not verify (it names another version), so %s still runs the ordinary image and .env was not written", ver, path)
	}
	if digest, _ := m.Digest(release.RepoCyfrEnterprise); !manifestDigest.MatchString(digest) {
		return fmt.Errorf("The manifest of release %s did not verify (no sha256 digest for %s), so %s still runs the ordinary image and .env was not written", ver, release.RepoCyfrEnterprise, path)
	}
	pinned, _, err := pinRelease(data, m, ver, true)
	if err != nil {
		return fmt.Errorf("%s: %v", path, err)
	}
	info, err := os.Stat(path)
	if err != nil {
		return fmt.Errorf("read %s: %w", path, err)
	}
	if err := writeFileAtomic(path, pinned, info.Mode().Perm()); err != nil {
		return fmt.Errorf("write %s: %w", path, err)
	}
	return nil
}

// projectNamed refuses a folder whose name leaves docker compose none for
// the project (access.ProjectName).
func projectNamed(dir string) error {
	if access.ProjectName(dir) != "" {
		return nil
	}
	if abs, err := filepath.Abs(dir); err == nil {
		dir = abs
	}
	return fmt.Errorf("CYFR cannot be set up in %s: Docker names it after the folder, whose name needs a letter a to z or a digit. Nothing was changed. Use a folder with another name", dir)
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

// envRefused refuses the existing .env at path where every command that
// runs compose refuses it: one naming a COMPOSE_* setting
// (compose_env_refused), or one that does not read.
func envRefused(path string) error {
	var r *access.Refusal
	if err := access.CheckEnvFile(path); errors.As(err, &r) && r.Code == "compose_env_refused" {
		return refusalError{r}
	}
	if _, err := access.ReadEnvValues(path); err != nil {
		return fmt.Errorf("read %s: %w", path, engineFailure(err))
	}
	return nil
}

// cyfrKeys are the settings of one CYFR's own keys, which a hosting
// machine's .env never holds (stackKeys).
var cyfrKeys = []string{keyringVar, instanceIDVar, setupTokenVar, link.KeyVar, link.PublicVar, link.SecretVar}

// localHead is the head a new server's .env starts from, with no browser
// address and the link on, its port the one values hold. A hosting
// machine's (CYFR_ENTERPRISE=on) is behind the operator's proxy, trusting
// that one hop, published at the default address, with no browser address
// of its own and the link off: each CYFR it hosts has its own.
func localHead(values map[string]string) (access.Derivation, error) {
	cur := access.Current{Port: 4000}
	if text := values["CYFR_PORT"]; text != "" {
		port, err := strconv.Atoi(text)
		if err != nil {
			return access.Derivation{}, refusalError{access.Refuse("access_setting_invalid", map[string]string{"key": "CYFR_PORT", "value": text})}
		}
		cur.Port = port
	}
	target := access.Target{Browser: access.BrowserNone, Link: access.LinkOn}
	if hosting, _ := release.Enterprise(values); hosting {
		cur.Enterprise = true
		target = access.Target{Browser: access.BrowserProxy, Hops: "1", Link: access.LinkOff}
	}
	d, err := access.Derive(target, cur, nil)
	return d, engineFailure(err)
}

// selection is what the first run pulls and points the CLI at: the compose profiles
// a server's browser address selects and its loopback listener's port.
type selection struct {
	profiles []string
	port     int
}

// existingSelection is the selection of the .env at path as it stands, the
// port 4000 where it names none that reads.
func existingSelection(path string) selection {
	sel := selection{port: 4000}
	values, err := access.ReadEnvValues(path)
	if err != nil {
		return sel
	}
	if browser := values["CYFR_BROWSER"]; browser != "" {
		sel.profiles = access.Profiles(browser, values["CYFR_LINK"] == access.LinkOn)
	}
	if text := values["CYFR_PORT"]; text != "" {
		if port, err := strconv.Atoi(text); err == nil && port >= 1 && port <= 65535 {
			sel.port = port
		}
	}
	return sel
}

// projectGitignore is the .gitignore the first run writes into a folder that
// has none: the runtime state under data/, the snapshots `cyfr update`
// takes under backups/ (each holds the keyring and the database), the
// access engine's state under .cyfr/ and the environment files.
const projectGitignore = `# CYFR project — all runtime state (every athanor's data and
# entries, the database, caches) lives under data/.
/data/
# Snapshots cyfr update takes: each holds the keyring and the database.
/backups/
# How CYFR is reached, as cyfr keeps it: the stack's lock, the change
# in flight, its receipts and the tailnet's serve configuration.
/.cyfr/
.env
# .env's replacement while it is written, which only a write the process
# died inside leaves: it holds .env's secrets.
..env.tmp-*
`

// layFolder lays down, each where it is missing, what of CYFR's folder in
// the working directory and of this account's CLI a person can remove
// and CYFR needs: .gitignore, before the engine makes .cyfr/; data/ and
// aqua/, the compose file's bind-mount sources, which Docker would
// otherwise make as root (the entrypoint seeds an empty aqua/); and the
// CLI's local context at the loopback listener on port, the current one
// where the current names none. The first run lays it, and so does every
// start of a CYFR that is set up.
func layFolder(port int, errOut io.Writer) error {
	if _, err := os.Stat(".gitignore"); errors.Is(err, fs.ErrNotExist) {
		if err := os.WriteFile(".gitignore", []byte(projectGitignore), 0644); err != nil {
			return fmt.Errorf("Failed to write .gitignore: %w", err)
		}
	}
	_ = os.MkdirAll("data", 0755)
	_ = scaffold.MakeDir("aqua")
	cfg, err := config.Load()
	if err != nil {
		fmt.Fprintf(errOut, "warning: could not read CLI config: %v\n", err)
		return nil
	}
	url := "http://127.0.0.1:" + strconv.Itoa(port)
	_, current := cfg.Contexts[cfg.CurrentContext]
	if local := cfg.Contexts["local"]; local != nil && local.URL == url && current {
		return nil
	}
	cfg.Contexts["local"] = &config.Context{URL: url}
	if !current {
		cfg.CurrentContext = "local"
	}
	if err := cfg.Save(); err != nil {
		fmt.Fprintf(errOut, "warning: could not save CLI config: %v\n", err)
	}
	return nil
}

// fileExists reports whether path exists (file or directory).
func fileExists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}

// warmPull pulls images: on a first run before its question the ones
// docker-compose.yml starts with the head's profiles, or the published
// cyfr image on a dev build (no compose); on a start or a change of how
// CYFR is reached, the ones the engine's configuration of the head starts,
// its override included (access StartImages). A release's compose names
// each as <repository>:<version>@<digest>, and `docker pull` of such a
// reference pulls by the digest, so the warm pull fetches exactly the
// images the verified scaffold names. The pulls change nothing of the
// stack, so they are no call of the engine. Each is said in one line; at a
// terminal docker draws its progress on it below that line, and elsewhere
// its quiet pull prints only the reference, which the line names already,
// and its failures. An interrupt ends the pulls (errPullInterrupted).
//
// Without missing, the first run's pull before its question, every image
// is pulled and a failed pull is warned of: the machine may have the
// image, and the start pulls what it lacks. With missing, a start's pull,
// an image this machine has is passed over, found by a local look that
// reaches no network, so every start pulls what it lacks, said, before the
// engine's start would pull it inside compose without a word. An image a
// service builds (Buildable) whose pull fails is warned of, Docker's words
// in the warning, since compose builds it; any other ends the pulls with
// pullFailed, Docker's words kept for it alone: cyfr up and the CYFR app's
// Set up and start end there (upWith); a change of how CYFR is reached
// warns and goes on (pullWarned).
// errPullInterrupted is a pull an interrupt ended: nothing of the stack
// has started or changed.
var errPullInterrupted = interruption{errors.New("Interrupted while pulling CYFR's images; nothing was started or changed.")}

func warmPull(ctx context.Context, images []access.StartImage, missing bool, out, errOut io.Writer) error {
	docker := func(stdout, stderr io.Writer, args ...string) error {
		c := exec.CommandContext(ctx, "docker", args...)
		c.Stdout, c.Stderr, c.WaitDelay = stdout, stderr, dockerWaitDelay
		return c.Run()
	}
	for _, image := range images {
		img := image.Ref
		if missing && docker(io.Discard, io.Discard, "image", "inspect", "--format", "{{.Id}}", img) == nil {
			continue
		}
		if ctx.Err() != nil {
			return errPullInterrupted
		}
		fmt.Fprintf(out, "Pulling %s\n", shortDigest(img))
		args, stdout := []string{"pull", "--quiet", img}, io.Writer(io.Discard)
		if terminal := terminalOf(out); terminal != nil {
			args, stdout = []string{"pull", img}, terminal
		}
		var said bytes.Buffer
		stderr := errOut
		if missing {
			stderr = &said
		}
		err := docker(stdout, stderr, args...)
		if ctx.Err() != nil {
			return errPullInterrupted
		}
		if err == nil {
			continue
		}
		if !missing {
			fmt.Fprintf(errOut, "Warning: failed to pull %s: %v (continuing anyway)\n", shortDigest(img), err)
			continue
		}
		words := strings.Join(strings.Fields(said.String()), " ")
		if words == "" {
			words = err.Error()
		}
		failed := pullFailed{image: img, words: words}
		if !image.Buildable {
			return failed
		}
		fmt.Fprintf(out, "Warning: %v; the start builds it\n", failed)
	}
	return nil
}

// imageRefs are references as warmPull takes them, none of them built.
func imageRefs(refs []string) []access.StartImage {
	images := make([]access.StartImage, len(refs))
	for i, ref := range refs {
		images[i] = access.StartImage{Ref: ref}
	}
	return images
}

// pullFailed is a pull of an image this machine lacks that failed, in
// Docker's own words.
type pullFailed struct{ image, words string }

func (p pullFailed) Error() string {
	return "the image " + shortDigest(p.image) + " could not be pulled (" + p.words + "), and this computer does not have it"
}

// pullWarned is a change of how CYFR is reached going on past a pull that
// failed (pullFailed), warned of: the change's own start then fails, and
// the change answers that as it answers any start that fails. Any other
// error, an interrupt, is as it is.
func pullWarned(err error, out io.Writer) error {
	var failed pullFailed
	if !errors.As(err, &failed) {
		return err
	}
	fmt.Fprintf(out, "Warning: %v (continuing anyway)\n", failed)
	return nil
}

// imagesFromCompose returns every `image:` value referenced by the services
// of the compose file at path that start with the given profiles active: a
// service with no `profiles:`, or one naming any of them. Images are in the
// order the services first name them, each once (locus and locus-guard
// run one image). A service with only `build:` is skipped.
// Returns nil if the file can't be read or parsed — callers should fall
// back to a sensible default.
func imagesFromCompose(path string, profiles []string) []string {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	var root yaml.Node
	if err := yaml.Unmarshal(data, &root); err != nil || root.Kind != yaml.DocumentNode || len(root.Content) == 0 {
		return nil
	}
	services := mapValue(root.Content[0], "services")
	if services == nil || services.Kind != yaml.MappingNode {
		return nil
	}
	var images []string
	for i := 0; i+1 < len(services.Content); i += 2 {
		svc := services.Content[i+1]
		if svc.Kind != yaml.MappingNode || !startsWith(svc, profiles) {
			continue
		}
		if img := mapValue(svc, "image"); img != nil && img.Value != "" && !slices.Contains(images, img.Value) {
			images = append(images, img.Value)
		}
	}
	return images
}

// startsWith reports whether a compose service starts when the given
// profiles are active: it names no profile, or one of them.
func startsWith(svc *yaml.Node, profiles []string) bool {
	named := mapValue(svc, "profiles")
	if named == nil {
		return true
	}
	for _, p := range named.Content {
		if slices.Contains(profiles, p.Value) {
			return true
		}
	}
	return false
}

// ask prompts on out and reads a line from r, answering def for an empty
// line and "" for the end of the input (askLine), or ctx's error once ctx
// ends before a line arrives.
func ask(ctx context.Context, r *bufio.Reader, out io.Writer, question, def string) (string, error) {
	answer, _, err := askLine(ctx, r, out, question, def)
	return answer, err
}

// askLine is ask, and whether the input may hold another line: false at
// its end, where asking again reads nothing. The default answers an empty
// line; the end of the input with nothing on its line is no answer, "".
// Main's handler catches Ctrl-C, so a read of the terminal never ends on
// it, nor can it be cancelled: the read runs in a goroutine of its own,
// which the process's exit ends, and the question ends with ctx.
func askLine(ctx context.Context, r *bufio.Reader, out io.Writer, question, def string) (string, bool, error) {
	askQuestion(out, question, def)
	type line struct {
		answer string
		more   bool
	}
	answered := make(chan line, 1)
	go func() {
		answer, more := readAnswer(r, def)
		answered <- line{answer, more}
	}()
	select {
	case l := <-answered:
		return l.answer, l.more, nil
	case <-ctx.Done():
		fmt.Fprintln(out)
		return "", false, ctx.Err()
	}
}

func askQuestion(out io.Writer, question, def string) {
	if def != "" {
		fmt.Fprintf(out, "%s [%s]: ", question, def)
	} else {
		fmt.Fprintf(out, "%s: ", question)
	}
}

// readAnswer reads askLine's answer from r.
func readAnswer(r *bufio.Reader, def string) (string, bool) {
	line, err := r.ReadString('\n')
	line = strings.TrimSpace(line)
	switch {
	case line == "" && err != nil:
		return "", false
	case line == "":
		return def, true
	}
	return line, err == nil
}

var upCmd = &cobra.Command{
	Use:         "up",
	Annotations: map[string]string{dockerAnnotation: "yes", startsAnnotation: "yes", folderAnnotation: folderFirst},
	Short:       "Set CYFR up on this computer the first time, or start it (cyfr, locus, locus-guard; the proxy of a tailnet or domain address)",
	GroupID:     "server",
	Long: `Start CYFR with Docker Compose in detached mode, as .env says CYFR is reached, from its folder, ~/cyfr or the absolute path CYFR_FOLDER names. Where that folder holds no CYFR yet, cyfr up is the first run: it sets CYFR up there, asks how it is reached, and starts it.

THE FIRST RUN. It makes CYFR's folder when it first writes to it, so a first run declined, refused or interrupted at a question leaves no folder behind. One computer holds one CYFR: where Docker holds another CYFR's stack, running or stopped, by the networks the release's docker-compose.yml fixes, the first run is refused before it writes anything or offers the AppArmor profile, naming that CYFR's folder, or where no container is left to name it the name Docker gives that stopped CYFR after its folder, and how a cyfr command acts on that CYFR (CYFR_FOLDER). It downloads docker-compose.yml, Caddyfile, keeper.seccomp.json and container.seccomp.json (the seccomp profiles Locus and every other service run under), .env.example, the services' own env examples and the bundled scaffold (` + strings.Join(scaffold.Guides, ", ") + `, wit/ definitions, the aqua/ soul, roles and scrolls) for this CLI's version; generates .gitignore and the data/aqua directories; writes .env from .env.example; and pulls the images the stack starts (--no-pull skips the pulls).

On Ubuntu 26.04 LTS at a terminal, when this account cannot reach Docker, the first run first shows the commands that install what is missing (docker.io, docker-compose-v2 and apparmor, the running service and this account's membership of the docker group), asks, and runs them through one sudo; answered no, it installs nothing, writes nothing and exits 0. CYFR never asks for, reads or keeps a password: when sudo will ask, it first says it asks for the password you log in to this machine with, and sudo asks in its own prompt before any command runs, so a refused password changes nothing. An account outside the sudo and admin groups is told so before anything is asked, with the commands as one sudo line for whoever administers the machine, and nothing is changed; answered 1 at the screen question, it is told before anything is written, in words alone, that whoever administers the machine can add it to the sudo group. The rest then runs in a process that has the group, and every later cyfr command gets the group the same way. On macOS and Windows at a terminal, while Docker does not answer, it offers to open Docker's installer page for Docker Desktop and says what the system's prompt will be (a Mac's login password or Touch ID; Windows asking to allow the app to make changes), or, with Docker Desktop installed, says to start it; then it waits, writing nothing, until Docker answers, and goes on. Answered no, it opens and writes nothing and exits 0.

On Ubuntu 26.04 with AppArmor on, before it writes anything, it offers the AppArmor profile built into this cyfr where the kernel has not loaded it by its name, which carries its content (cyfr-locus- and 12 hex digits): at a terminal it shows the two commands that install and load it, asks, and runs them through one sudo, giving root the profile from cyfr itself; without one it refuses, naming the one command; declined, nothing is written. .env's CYFR_LOCUS_APPARMOR, which docker-compose.yml's security_opt reads, names it; the keeper proves at its boot that it runs under it. On Ubuntu 26.04 LTS on amd64 or arm64 at a terminal, on a machine with no desktop, it asks before it writes anything whether this machine's screen shows CYFR (1, the default) or keeps its login prompt (2); the first installs what 'cyfr screen on' installs, once .env is written.

.env's CYFR_LOCUS_KVM and CYFR_LOCUS_TUN name the devices a person's computer of their own runs through: the first run writes /dev/kvm and /dev/net/tun where this machine has both (KVM's device read and written by its group, which is not root's, and the tun device read and written by everyone), and both empty where it lacks either or where Docker still holds volumes of the project's name, which an earlier CYFR in this folder left. 'cyfr up', 'cyfr backup' and 'cyfr access' refuse any other value, and a device this machine does not have.

.env gets the stack's keys: CYFR_SECRET_KEY_BASE, CYFR_LOCUS_BACKENDS_KEY, CYFR_SETUP_TOKEN, the runtime root CYFR_LOCUS_RUNTIME_ROOT with the LOCUS_RUNTIME_KEY derived from it for LOCUS_RUNTIME_SERVICE_ID (wrk_locus unless .env names another), CYFR_LOCUS_BUILDS_KEY, so builds are on, CYFR_CRYPTO_KEYRING, the keyring CYFR seals its data at rest with, which cyfr does not start without and nothing derives, CYFR_INSTANCE_ID, the id that names this CYFR and that its database records, and the tunnel key: CYFR_LINK_KEY, its private half and pre-shared key, and CYFR_LINK_PUBLIC, its public half, which names CYFR's private address, http://h-<16 letters and digits>.localhost:<CYFR_PORT>, the address this computer reaches it at whatever its browser address. CYFR_SETUP_TOKEN is the key of the setup link, <CYFR address>/setup#<token>: opened once CYFR is up, it sets up CYFR's first person, who administers it, with their account, and once someone is set up it opens nothing. It also assigns CYFR_CORS_ALLOWED_ORIGINS the empty allowlist, since cyfr serves Prism, the API, /mcp and the tinctures from its own origin and no browser client of this stack is cross-origin.

Then, at a terminal, for a new CYFR, it asks where you will open CYFR: 1, the default, on your phone and laptop too, through Tailscale (it needs a Tailscale account); 2, on this computer only; 3, anywhere on the internet at a domain of yours, which it asks for; 4, through a proxy of your own, asking its domain and how many proxies stand in front of CYFR (1 when not given). The answer is applied as 'cyfr access browser tailnet', 'domain --domain <domain>' or 'proxy --domain <domain> --proxy-hops <count>' applies it, without asking to confirm it: for Tailscale it prints the link that approves this machine on your tailnet, opens it in the default browser on a machine with a display, and waits for the approval. A change that is not made (a join that is declined, fails or expires, or a domain the change refuses) leaves CYFR reached from this computer only: it starts so, and the run ends on why and on the command that makes the change, with the exit status that command gives. A choice that needs one of that command's flags is answered 2 and made with the command afterwards. With no terminal (--no-interactive, CYFR_NO_INTERACTIVE or no tty) nothing is asked, the screen keeps its login prompt, and CYFR is reached from this computer only. An interrupt (Ctrl-C) before CYFR begins to start ends the first run: it says so, and that CYFR's setup in its folder is not finished (or, once the answer is kept, that CYFR is set up there and has not started), asks nothing more, starts nothing and exits 130; cyfr up run again goes on from what is there, keeping the files and keys, and asks how CYFR is reached while it has never started. Once CYFR has begun to start, an interrupt does not stop the start: it runs to its end, and the run ends saying so and exits 1, naming, while no one is set up on CYFR, cyfr up, which prints the setup link again.

The first run then starts CYFR as below, ending on how its first person is set up: the setup link (on a machine with no display and no browser address, with the ssh command that brings the address to another computer), or, with the screen, the reboot that shows setup there; then the link the CYFR app reaches it at, with its QR code.

With --enterprise, the first run sets up a hosting machine instead: many CYFRs, each at an address of its own behind your own proxy, run by the enterprise image ghcr.io/cyfrworks/cyfr-enterprise, the open-source core with the hosting application (Fair Source). .env gets CYFR_ENTERPRISE=on, no browser address of the machine's own (CYFR_BROWSER=proxy, CYFR_HOST=localhost), the proxy listener your proxy forwards to at CYFR_PROXY_PUBLISH (127.0.0.1:4001) trusting that one proxy (CYFR_TRUSTED_PROXY_HOPS=1), the link off, and the machine's keys but none of one CYFR's (no keyring, CYFR id, setup token or tunnel key: each CYFR's are made with it); docker-compose.yml's cyfr and link services run the enterprise image by its digest in the release's signed manifest. Neither the screen nor the way it is reached is asked about. Each start of a hosting machine ends on the command that makes a CYFR, whose answer is its setup link. A CYFR that exists does not become a hosting machine in place: where the folder holds an ordinary CYFR, --enterprise is refused and nothing is written; the refusal names the way that works: cyfr uninstall (to keep the CYFR's data, cyfr backup first, its snapshot moved out of the folder, which is removed), the folder and the volumes it leaves removed by the commands it prints, then the install line with --enterprise ('| sh -s -- --enterprise').

WHERE CYFR IS SET UP. cyfr up first adds to .env the keys it lacks, saying which: a key already there is never rewritten, a service key without the root it derives from, or one that does not derive from the root beside it, is refused with a sentence naming the fix, and nothing is written; an empty or absent CYFR_LOCUS_BUILDS_KEY is builds turned off, and stays off. With --force it first lays docker-compose.yml, Caddyfile, keeper.seccomp.json and container.seccomp.json down again from this cyfr's release (never .env or .env.example). Then it starts the stack; an ordinary CYFR that has never started is first asked, at a terminal, how it is reached, as the first run asks.

The stack is cyfr (the one endpoint: Prism, API, MCP, tinctures), locus (the one Locus: its runtime role runs reagents, its builds role compiles reagents and tinctures, and its backends role runs the stdio/npx MCP servers an athanor adds on Prism's "MCP Servers" page, each backend under a uid and a memory bound of its own; cyfr tells it what to run), locus-guard (Locus's egress guard), and the proxy of its browser address: tailscale for a tailnet address (Tailscale Serve, HTTPS at the machine's tailnet name) and caddy for a domain (TLS on :80/:443); and, while the link is on, the link service (link), which the CYFR app reaches this server through from any network.

cyfr, locus and locus-guard always start; Locus starts its builds role when .env sets CYFR_LOCUS_BUILDS_KEY, which the first run writes. CYFR_BROWSER in .env chooses the proxy: tailscale for tailnet and caddy for domain; none starts with none, where Prism is at the private address alone, nor with proxy, where cyfr's proxy listener is published on this machine's loopback at CYFR_PROXY_PUBLISH for your own proxy. On Linux with AppArmor on, before anything starts, cyfr up on Ubuntu 26.04 with AppArmor on, where the kernel has not loaded the profile built into this cyfr by its name, at a terminal it shows the two commands that install and load it, asks, and runs them through one sudo, giving root the profile from cyfr itself, and without one it refuses, naming the one command to run; elsewhere it leaves that to the keeper, which proves at its boot that it runs under its release's profile. cyfr up then takes the stack's lock and finishes a change an interrupted command left, then refuses a .env whose settings contradict how CYFR is reached, with the sentence the server would refuse it with, before anything starts. Then, every start alike, the first run's among them, it pulls the images the stack starts that this machine lacks, each said as the first run's pulls are, with Docker's progress at a terminal (--no-pull skips this); where every one is there it says nothing more and reaches no network. The images are the ones the stack's configuration starts, docker-compose.override.yml's included. A pull that fails, of an image this machine lacks, ends the start there, before the start, naming the image in Docker's words and saying to check the network and run cyfr up again (in the CYFR app, to press Try again); of an image a service builds (build:), it is warned of, and the start builds it. The first run's own pull, before its question, only warns, since the start pulls what is still lacking. With a tailnet address, CYFR is served on the tailnet only once the machine's tailnet identity is the one .env names. A start that fails says why, with the server's own refusal from its log when it gave one, and exits 1. A start prints Prism's address on this computer, the private address, and its browser address when it has one; when cyfr's log says no one is set up on it yet, cyfr up then says how its first person is set up: with this machine's screen showing CYFR (the cyfr-screen service), by a reboot when the screen has not started yet, or on that screen (Ctrl+Alt+F1); otherwise by opening the setup link, from a phone or laptop with Tailscale on for a tailnet address, and with no browser address on a machine with no display through the ssh command it prints. With the link on (CYFR_LINK=on, as the first run writes it), it then waits up to a minute for the link service to serve, saying so when it is not ready at once (at a terminal, Ctrl-C ends the wait, the stack left running), and prints the link the CYFR app reaches this server at, with its QR code at a terminal: while no one is set up on it, the setup link, the link with /setup#<token>. A link that is not ready by then is said, with 'cyfr access link show' to print it later, and the start still succeeds.

A .env that names, at CYFR_LOCUS_KVM or CYFR_LOCUS_TUN, a device this machine does not have for a person's computer of their own is refused before anything starts, naming 'cyfr update', which writes what this machine has: Docker would refuse to start Locus with it.

Exit status 3: cyfr started, but on this machine only, because the tailnet machine is not ready to serve it (not the one .env names, not joined, or HTTPS off); Serve stays closed, and the message says what to do.`,
	Example: `  cyfr up
  cyfr up --no-interactive --no-pull
  cyfr up --enterprise
  cyfr up --force`,
	RunE: func(cmd *cobra.Command, args []string) error {
		ctx := cmd.Context()
		if ctx == nil {
			ctx = context.Background()
		}
		var o initOptions
		o.force, _ = cmd.Flags().GetBool("force")
		o.noPull, _ = cmd.Flags().GetBool("no-pull")
		o.enterprise, _ = cmd.Flags().GetBool("enterprise")
		o.continuation = continued(cmd, nil)
		dir, err := cyfrFolder()
		if err != nil {
			return err
		}
		state, err := folderHolds(dir)
		if err != nil {
			return err
		}
		if state != folderSetUp {
			return firstRun(ctx, dir, o, cmd.OutOrStdout(), cmd.ErrOrStderr())
		}
		return upSetUp(ctx, o, cmd.OutOrStdout(), cmd.ErrOrStderr())
	},
}

// upSetUp is cyfr up where CYFR is set up, in its folder (folderHolds): a
// .env every start refuses refused (envRefused), and one a restore has
// not declared (refuseUndeclaredRestore), --enterprise refused for an
// ordinary CYFR (hostingInit), the keys .env lacks added
// (ensureEnvFileKeys), with --force the deploy files laid down again
// (refetchDeployFiles), what a person can remove of the folder laid down
// again (layFolder), then the start, which pulls the images it needs and
// this machine lacks unless --no-pull says not to.
func upSetUp(ctx context.Context, o initOptions, out, errOut io.Writer) error {
	// A .env every start refuses is refused before anything is written,
	// and so is a restore not yet declared, whose .env is the snapshot's.
	if err := envRefused(".env"); err != nil {
		return err
	}
	if err := refuseUndeclaredRestore(); err != nil {
		return err
	}
	hosting, err := hostingInit(o.enterprise, true)
	if err != nil {
		return err
	}
	changes, err := ensureEnvFileKeys(".env")
	if err != nil {
		return err
	}
	if len(changes) > 0 {
		fmt.Fprintf(out, "Added to .env: %s.\n", describeChanges(changes))
	}
	if o.force {
		if err := refetchDeployFiles(ctx, hosting, errOut); err != nil {
			return err
		}
	}
	if err := layFolder(existingSelection(".env").port, errOut); err != nil {
		return err
	}
	if hosting {
		return startHosting(ctx, out, !o.noPull)
	}
	return runUp(ctx, out, !o.noPull)
}

// startHosting starts the hosting machine in the working directory and
// ends on its next step, the command that makes each CYFR.
func startHosting(ctx context.Context, out io.Writer, pull bool) error {
	if err := runUp(ctx, out, pull); err != nil {
		return err
	}
	hostingEnding(out)
	return nil
}

// runUp is cyfr up's start of the CYFR in the working directory, with
// pull pulling the images it needs and this machine lacks first.
func runUp(ctx context.Context, out io.Writer, pull bool) error {
	e, err := openEngine(".")
	if err != nil {
		return engineFailure(err)
	}
	return upWith(ctx, e, out, true, pull)
}

// upWith is cyfr up's start of the project e opened; with withLink, as
// cyfr up has it, a start with the link on then waits for the link and
// prints it. The CYFR app's setup prints no link and waits for none. With
// pull, under the lock and before anything starts, it pulls the images
// the head starts and this machine lacks (warmPull), each said, which the
// start would otherwise pull inside compose without a word; with every one
// there it reaches no network, and a pull that fails, of an image no
// service builds, ends it before the start.
func upWith(ctx context.Context, opened stackEngine, out io.Writer, withLink, pull bool) error {
	// Registry auth is per-user: the person mints and stores their push
	// tokens on CYFR's Registry page. There are no static registry
	// credentials to configure.
	if err := refuseUndeclaredRestore(); err != nil {
		return err
	}
	// Before the lock, whose recovery may start the stack.
	if err := ensureAppArmor(ctx, out, "cyfr up"); err != nil {
		return err
	}
	// A hosting machine's start says where its proxy forwards to, and no
	// address or setup link of its own.
	values, _ := access.ReadEnvValues(".env")
	hosting, _ := release.Enterprise(values)
	// The start holds the lock an update, a restore and an access change
	// hold while they stop the stack, so none of them runs inside a start,
	// nor a start inside them. An interrupt is noted, not acted on: the
	// start runs to its end under the lock, and the lock goes with it.
	e, unlock, _, err := lockedEngine(ctx, opened, "up", out)
	if err != nil {
		return err
	}
	interrupts := make(chan os.Signal, 1)
	signal.Notify(interrupts, os.Interrupt, syscall.SIGTERM, syscall.SIGHUP)
	release := sync.OnceFunc(func() {
		signal.Stop(interrupts)
		unlock()
	})
	defer release()
	// Asked again under the lock: a restore raises the bar only while
	// it holds the lock, so the answer now stands until the start ends.
	if err := refuseUndeclaredRestore(); err != nil {
		return err
	}
	// .env's own coherence first, the boot's sentence for what it
	// contradicts, then the stack as compose resolves it: both before
	// anything starts.
	head, err := e.Head()
	if err != nil {
		return engineFailure(err)
	}
	words, err := e.Words()
	if err != nil {
		return engineFailure(err)
	}
	if err := e.CheckStack(ctx); err != nil {
		return engineFailure(err)
	}
	if pull {
		images, err := e.StartImages(ctx, head)
		if err != nil {
			return engineFailure(err)
		}
		// The CYFR app's page offers Try again after a setup that failed;
		// at a terminal cyfr up is run again. A recovery under the lock
		// may have started part of the stack, so the refusal says what is
		// true on every path.
		again := "run cyfr up again"
		if !withLink {
			again = "press Try again"
		}
		if err := warmPull(ctx, images, true, out, out); err != nil {
			var failed pullFailed
			if !errors.As(err, &failed) {
				return err
			}
			return fmt.Errorf("CYFR did not start: %v. Check that this computer reaches the network, then %s", failed, again)
		}
	}
	// A home started on this machine alone runs, and its sentence is the
	// whole answer; any other failed start may be the boot's refusal.
	startErr := answerFailure(e.Start(context.WithoutCancel(ctx), "up"))
	if local := (startedLocally{}); startErr != nil && !errors.As(startErr, &local) {
		startErr = withBootFatal(ctx, e, head, startErr)
	}
	firstStart := startErr == nil && !hosting && readSetUp(ctx, e, head) == setUpNone
	select {
	case <-interrupts:
		release()
		if firstStart {
			// What a person needs next on a CYFR no one is set up on is
			// its setup link, which the interrupt kept from being said.
			return errors.New("cyfr up was interrupted once CYFR had begun to start, so the start ran to its end: CYFR runs, and no one is set up on it yet. Run `cyfr up` again to print its setup link")
		}
		return errors.New("cyfr up was interrupted; the start ran to its end and the lock is released. Run `cyfr access status` to see what runs")
	default:
	}
	if startErr != nil {
		return startErr
	}
	if hosting {
		// The machine has no address of its own: each CYFR is at its own,
		// through the operator's proxy, and its setup link is its
		// create's answer.
		fmt.Fprintln(out, "The hosting machine started: your proxy forwards each CYFR's address to http://"+head.Publish+".")
		return nil
	}
	fmt.Fprintln(out, "CYFR server started.")
	fmt.Fprintln(out, "  Prism on this computer: "+hyperlink(out, words.Private+"/"))
	if words.Browser != "" {
		fmt.Fprintln(out, "  Prism in a browser:     "+hyperlink(out, words.Browser+"/"))
	}
	if firstStart {
		setupNext(out, head, words, true)
	}
	if !withLink || !head.Link() {
		return nil
	}
	// The link, read under the lock from the stack this started: a link
	// that does not get ready within linkWait is said, never a failed
	// start, and an interrupt ends the wait at once, the stack left as
	// started.
	token := ""
	if firstStart {
		token = setupToken()
	}
	l, err := readyLink(ctx, e, head, linkWait, out)
	release()
	sayLink(out, l, err, token)
	return nil
}

// setupNext is how the first person of the CYFR at head, whose words are
// words, which no one is set up on yet, is set up, said after its start:
// on this machine's own screen when the cyfr-screen service shows it, a
// reboot away when it is enabled and has not started or whether it runs
// went unread; otherwise through the setup link at the address it gives
// out, which a CYFR with no browser address on a machine with no display
// reaches through sshTunnel's line. With no setup token in .env there is
// no link to open, so off the screen nothing is said. Apart, what it says
// follows an empty line.
func setupNext(out io.Writer, head access.Head, words access.Words, apart bool) {
	values, _ := access.ReadEnvValues(".env")
	setup, ok := setupLink(words.Shared(), values)
	enabled, active, _ := machine.screenService()
	if !ok && !enabled && !active {
		return
	}
	if apart {
		fmt.Fprintln(out, "")
	}
	opens := hyperlink(out, setup)
	switch {
	case active:
		fmt.Fprintln(out, "Setup is on this screen (Ctrl+Alt+F1).")
	case enabled:
		fmt.Fprintln(out, "Now run sudo reboot. This screen opens setup at power-on.")
	case head.Browser == access.BrowserTailnet:
		fmt.Fprintf(out, "Open %s on your phone or laptop, with Tailscale on, to set up its first person.\n", opens)
	default:
		fmt.Fprintf(out, "Open %s to set up its first person.\n", opens)
		if head.Browser == access.BrowserNone && !hasDisplay() {
			fmt.Fprintln(out, sshTunnel(head.Port))
		}
	}
}

// bootFatalMarker matches the start of the line a refused boot prints,
// whichever service and part refused (`[Cyfr] FATAL:`, `[Arca] FATAL:` for
// a database another schema built, `[Locus] FATAL:`), its sentence after
// it.
var bootFatalMarker = regexp.MustCompile(`\[[A-Z][A-Za-z.]*\] FATAL:`)

// withBootFatal is a failed start with the refusal a boot of the stack
// last logged (bootFatal).
func withBootFatal(ctx context.Context, e stackEngine, head access.Head, startErr error) error {
	if fatal := bootFatal(ctx, e, head); fatal != "" {
		return fmt.Errorf("%w\n%s", startErr, fatal)
	}
	return startErr
}

// bootFatal is the refusal a boot of the stack last logged, said for a
// failed start, read from its services' logs: a setting only the release
// reads, such as a retired name, or a database another schema built is
// refused there, and the start alone sees no more than an unhealthy
// container. It is "" when the log holds none or cannot be read.
func bootFatal(ctx context.Context, e stackEngine, head access.Head) string {
	res, err := stackLog(ctx, e, head)
	if err != nil {
		return ""
	}
	fatal := ""
	for _, line := range strings.Split(string(res.Stdout)+"\n"+string(res.Stderr), "\n") {
		if loc := bootFatalMarker.FindStringIndex(line); loc != nil {
			fatal = strings.TrimSpace(line[loc[0]:])
		}
	}
	if fatal == "" {
		return ""
	}
	return "A service refused to boot, and its log says why:\n  " + e.Redactor().Text(fatal)
}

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

// setUp is what the cyfr service's log since its current start says of
// whether anyone is set up on the CYFR in the working directory.
type setUp int

const (
	// setUpUnknown: cyfr runs, and its log could not be read.
	setUpUnknown setUp = iota
	// setUpStopped: no cyfr runs, so there is no log of this start.
	setUpStopped
	// setUpNone: the boot's not-set-up line, and no set-up line after it.
	setUpNone
	// setUpDone: a set-up line, or a log since the start that holds
	// neither, since the boot logs its line only when no one exists.
	setUpDone
)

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

// errNoCyfrRunning is cyfrLogSinceStart's answer when no cyfr container
// runs.
var errNoCyfrRunning = errors.New("no cyfr container runs")

// cyfrLogSinceStart is the cyfr service's log since its container's
// current start (its StartedAt), so a notice an earlier boot logged is
// never read as this one's.
func cyfrLogSinceStart(ctx context.Context, e stackEngine, head access.Head) (access.Result, error) {
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), composeRunTimeout)
	defer cancel()
	run := func(args []string) (string, error) {
		res, err := e.Docker().Run(ctx, access.Call{Args: args, Deadline: composeRunTimeout})
		if err == nil && res.ExitCode != 0 {
			err = fmt.Errorf("docker %s exited %d", args[0], res.ExitCode)
		}
		return strings.TrimSpace(string(res.Stdout)), err
	}
	args, err := e.ComposeArgs(ctx, head, "ps", "-q", "cyfr")
	if err != nil {
		return access.Result{}, err
	}
	id, err := run(args)
	switch {
	case err == nil && id == "":
		return access.Result{}, errNoCyfrRunning
	case err != nil || strings.ContainsAny(id, " \n"):
		return access.Result{}, errors.New("no one cyfr container to read")
	}
	started, err := run([]string{"inspect", "--format", "{{.State.StartedAt}}", id})
	if err != nil || started == "" {
		return access.Result{}, errors.New("the cyfr container's start is not known")
	}
	if args, err = e.ComposeArgs(ctx, head, "logs", "--no-color", "--no-log-prefix", "--since", started, "cyfr"); err != nil {
		return access.Result{}, err
	}
	return e.Docker().Run(ctx, access.Call{Args: args, Deadline: composeRunTimeout})
}

// stackLog is every service's last 200 log lines, read through the
// engine's compose selection and Docker runner: cyfr refuses a boot with
// `[Cyfr]` or `[Arca] FATAL:`, a Locus service with `[Locus] FATAL:`, each
// in its own container's log.
func stackLog(ctx context.Context, e stackEngine, head access.Head) (access.Result, error) {
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), composeRunTimeout)
	defer cancel()
	args, err := e.ComposeArgs(ctx, head, "logs", "--no-color", "--no-log-prefix", "--tail", "200")
	if err != nil {
		return access.Result{}, err
	}
	return e.Docker().Run(ctx, access.Call{Args: args, Deadline: composeRunTimeout})
}

var downCmd = &cobra.Command{
	Use:         "down",
	Annotations: map[string]string{dockerAnnotation: "yes", folderAnnotation: folderStops},
	Short:       "Stop the CYFR stack",
	GroupID:     "server",
	Long:        "Stop the CYFR stack and remove its containers, keeping its networks. Every service of the project, the proxy of a tailnet or domain address included, whatever .env selects now, is checked stopped before it reports. It takes the stack's lock first, so it never runs inside another cyfr command's start or change, and finishes a change an interrupted command left. The stack is CYFR's folder's, started from its compose file and named after the folder, so a folder that holds no compose file is refused: nothing of a CYFR started elsewhere is stopped from it. Where CYFR's setup is not finished, it stops what that setup started, or says that nothing of CYFR runs, and that cyfr up finishes the setup.",
	Example:     "  cyfr down",
	RunE: func(cmd *cobra.Command, args []string) error {
		ctx := cmd.Context()
		if ctx == nil {
			ctx = context.Background()
		}
		return runDown(ctx, cmd.OutOrStdout())
	},
}

// runDown is `cyfr down` in the working directory: every service of the
// project stopped, removed and checked stopped, under the lock. The
// engine starts the stack from the directory's compose file and names it
// after the directory, and finds nothing of a home started in another,
// so a directory that holds no compose file (access.HasComposeFile) is
// refused before the lock with nothing stopped, rather than a stop of
// nothing reported as "stopped". A home the first run wrote and a source
// checkout `cyfr up` started without it both hold one; a directory that
// holds two, which a start refuses to choose between, is stopped, since
// the stop reaches the project's containers by their label.
//
// It says that it stopped CYFR, or that nothing of CYFR runs, read under
// the lock before the stop (stopStack); where CYFR's setup is not finished
// (folderHolds), it then names the setup not finished.
func runDown(ctx context.Context, out io.Writer) error {
	dir, _ := os.Getwd()
	state, err := folderHolds(dir)
	if err != nil {
		return err
	}
	_, unlock, ran, err := stopStack(ctx, "down", out)
	if err != nil {
		return err
	}
	unlock()
	said := "Nothing of CYFR runs."
	if ran {
		said = "CYFR server stopped."
	}
	if state == folderUnfinished {
		said += " " + setupNotFinished(dir) + "."
	}
	fmt.Fprintln(out, said)
	return nil
}

// stopStack is cyfr down's stop, for command: the stack's lock, its
// recovery, then every service stopped, removed and checked stopped, Serve
// closed first, said before it begins, since a service may take its whole
// grace to stop. It answers the engine, the lock's release, still held,
// and whether a container of the stack ran before the stop, read after
// the recovery, which may start it; true where Docker does not answer,
// which says nothing of what runs.
func stopStack(ctx context.Context, command string, out io.Writer) (stackEngine, func(), bool, error) {
	e, unlock, _, err := openLocked(ctx, command, out)
	if err != nil {
		return nil, nil, false, err
	}
	runs, err := e.Runs(ctx)
	ran := err != nil || runs
	fmt.Fprintln(out, "Stopping the CYFR server...")
	if err := answerFailure(e.Stop(context.WithoutCancel(ctx), command, true)); err != nil {
		unlock()
		return nil, nil, false, err
	}
	return e, unlock, ran, nil
}

// restoreBarred reports whether the dotenv file at path sets
// restoreBarrier non-empty, as compose gives it to the cyfr service's
// entrypoint (its last assignment), and the snapshot it names.
func restoreBarred(path string) (string, bool) {
	values, err := access.ReadEnvValues(path)
	if err != nil {
		return "", false
	}
	snapshot := values[restoreBarrier]
	return snapshot, snapshot != ""
}
