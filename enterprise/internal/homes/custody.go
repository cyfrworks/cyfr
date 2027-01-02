// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"regexp"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// What a home's teller keeps goes from one machine to another as that program
// itself seals it there and opens it here, run by its own user as it is when it
// serves. cyfr-hostd carries what it says and reads none of it, nor any file of
// its folder.

const (
	// mostBundle is the longest that a teller's sealed files are
	// (contracts/vectors/teller_transfer.json), and mostSealed the most it says as it
	// seals them.
	mostBundle = 3 << 20
	mostSealed = mostBundle + 4096
)

// Recipient is the key that what a teller keeps is sealed to on its way: the
// public half of one that only the new teller has.
type Recipient struct {
	KID    string `json:"kid"`
	Public string `json:"public_key"`
}

// isKeyText is what each half of it is written in.
var isKeyText = regexp.MustCompile(`^[A-Za-z0-9_-]{1,128}$`)

// Whole is whether it is written as such a key is. Whether it is one the teller
// says that is to seal to it.
func (r Recipient) Whole() bool {
	return isKeyText.MatchString(r.KID) && isKeyText.MatchString(r.Public)
}

// Sealed is what a teller keeps, sealed, and which that is.
type Sealed struct {
	store.Custody
	Bundle []byte
}

// Format has no verb print what is sealed.
func (s Sealed) Format(to fmt.State, _ rune) { fmt.Fprintf(to, "[%d bytes]", len(s.Bundle)) }

// The lines a teller says these by.
const (
	importKeyLine = "CYFR_IMPORT_KEY="
	custodyLine   = "CYFR_CUSTODY="
	bundleLine    = "CYFR_BUNDLE="
	importedLine  = "CYFR_IMPORTED="
)

const (
	// keyringExists is what a teller refuses an import by that is done, neverServed what it says of
	// a folder in which nothing opens a home yet, and importPending of one whose import was cut off
	// once the keyring was there: it is to be done again, and nobody is served by it before.
	keyringExists = "keyring_exists: "
	neverServed   = "never_served: "
	importPending = "import_pending: "
)

// ErrKeyless is of a home whose teller keeps nothing here, though the home was open elsewhere: a
// teller that is started so makes keys of its own, which open nothing that the home has.
var ErrKeyless = errors.New("nothing that opens the home is here: what its teller keeps has not come")

// errNothing is ErrKeyless of a home of whose teller there is no folder: no key was ever made there that
// something may have been sealed to.
var errNothing = fmt.Errorf("%w", ErrKeyless)

// CutOff is ErrKeyless of a home whose keyring is here all the same, and may be the last that opens it: its
// import was cut off, and no teller serves by it before that is done to its end. The keyring is in its place by
// then, or is sealed yet in what came, which opens by the key that the teller's folder waits with. It says so to
// an operator, wherever a home is told as one that nothing here opens.
type CutOff struct {
	// Why is why it is not done again by itself (Host.Finishes).
	Why string
}

func (c *CutOff) Error() string {
	return "the keyring of the home is here, and may be the last that opens it. No teller serves by it before its import is done to the end, which was cut off, and is not done again by itself: " + c.Why + ". `cyfr-hostd node unbar` with this home does it again once what it came by is here, which a whole backup of this node has. `cyfr-hostd home remove` would delete that keyring for good"
}

func (c *CutOff) Is(target error) bool { return target == ErrKeyless }

// errUnfinished is of a home whose import was cut off, and is once more as it is done again, as where the disk
// is full. It is no ErrKeyless: it may be done the next time.
var errUnfinished = errors.New("the keyring of the home is here, and may be the last that opens it: its import was cut off, is done again, and has not come to its end yet")

// isCutOff is whether the error is of a home that is CutOff.
func isCutOff(err error) bool { return errors.As(err, new(*CutOff)) }

// The groups that a home's teller is asked in, beside the one it serves in: one
// for a question, of which there is one at a time, and one for whoever follows it.
const (
	custodyGroup = "custody"
	followGroup  = "follow"
)

// errTeller is of what a teller said that is not what it was asked for. It is
// not repeated.
var errTeller = errors.New("its teller answered with what is not what it was asked for")

// told is how the home's teller is asked for what it keeps in the folder: by its
// own program and its own user, in the group of that name. It hears what is told,
// and answers by what is returned.
func (h *Host) told(row store.Home, folder, group string, told []byte, what string, more []string) (program *program, tell, answer *os.File, err error) {
	at, by := place(row.Folder), h.owners(row)
	if err := errors.Join(at.check(by), tellers(folder, by).check()); err != nil {
		return nil, nil, nil, err
	}
	hears, tell, err := between(true)
	if err != nil {
		return nil, nil, nil, err
	}
	defer hears.Close()
	answer, says, err := between(false)
	if err != nil {
		return nil, nil, nil, errors.Join(err, tell.Close())
	}
	defer says.Close()
	cmd := exec.Command(h.CyfrTeller, append([]string{what, "--dir", folder, "--home-uid", strconv.Itoa(by.cyfrd), "--home", row.ID}, more...)...)
	cmd.Stdin, cmd.Stdout = hears, says
	program, err = h.start(row, by.teller, group, h.TellerLimits, func() {}, cmd)
	if err != nil {
		return nil, nil, nil, errors.Join(err, tell.Close(), answer.Close())
	}
	go func() {
		_, _ = tell.Write(told)
		_ = tell.Close()
	}()
	return program, tell, answer, nil
}

// custody has the home's teller do one thing with what it keeps in the folder, and
// is the values of the lines it answers with, each of which begins as lines has it.
func (h *Host) custody(ctx context.Context, row store.Home, folder string, told []byte, what string, more []string, lines ...string) ([][]byte, error) {
	program, tell, answer, err := h.told(row, folder, custodyGroup, told, what, more)
	if err != nil {
		return nil, err
	}
	defer answer.Close()
	said, err := answered(ctx, "`cyfr-teller "+what+"`", program, tell, answer, mostSealed)
	if err != nil {
		return nil, err
	}
	all := strings.Split(strings.TrimSuffix(string(said), "\n"), "\n")
	if len(all) != len(lines) {
		return nil, errTeller
	}
	values := make([][]byte, len(lines))
	for i, begins := range lines {
		if values[i], err = valueOf(all[i], begins); err != nil {
			return nil, err
		}
	}
	return values, nil
}

// valueOf is what a teller says by a line that begins so.
func valueOf(line, begins string) ([]byte, error) {
	value, is := strings.CutPrefix(line, begins)
	if !is || !json.Valid([]byte(value)) {
		return nil, errTeller
	}
	return []byte(value), nil
}

// between is a pipe between this process and a teller, which is handed its end
// of it and need not open that anew: the end that is read, and the one that is
// written to. This process's, which is that one if it writes, has deadlines.
func between(writing bool) (reads, writes *os.File, err error) {
	var fds [2]int
	if err := unix.Pipe2(fds[:], unix.O_CLOEXEC); err != nil {
		return nil, nil, fmt.Errorf("a pipe: %w", err)
	}
	own := fds[0]
	if writing {
		own = fds[1]
	}
	if err := unix.SetNonblock(own, true); err != nil {
		return nil, nil, errors.Join(err, unix.Close(fds[0]), unix.Close(fds[1]))
	}
	return os.NewFile(uintptr(fds[0]), "a teller's pipe"), os.NewFile(uintptr(fds[1]), "a teller's pipe"), nil
}

// generationOf is the generation that a value names.
func generationOf(value []byte) (int64, error) {
	var is struct {
		Generation int64 `json:"generation"`
	}
	if json.Unmarshal(value, &is) != nil || is.Generation < 1 {
		return 0, errTeller
	}
	return is.Generation, nil
}

// isRevision is what a teller knows what it keeps by.
var isRevision = regexp.MustCompile(`^[0-9a-f]{32}$`)

// IsRevision is whether the text is written as one is.
func IsRevision(text string) bool { return isRevision.MatchString(text) }

// custodyOf is what a value says that a teller keeps.
func custodyOf(value []byte) (is store.Custody, err error) {
	var said struct {
		Revision string `json:"revision"`
	}
	if is.Generation, err = generationOf(value); err != nil {
		return is, err
	}
	if json.Unmarshal(value, &said) != nil || !IsRevision(said.Revision) {
		return store.Custody{}, errTeller
	}
	is.Revision = said.Revision
	return is, nil
}

// Custody is which files the home's teller keeps, of a home whose teller serves
// too. It is ErrKeyless where that has nothing to serve by, or no folder yet, and
// *CutOff where it has what it does not serve by. The teller knows its own folder
// alone, and writes the keyring last: one that has none yet, and beside which lies
// what came for it, has all that opens the home.
func (h *Host) Custody(ctx context.Context, row store.Home) (store.Custody, error) {
	at := place(row.Folder)
	if _, err := os.Lstat(at.teller()); errors.Is(err, fs.ErrNotExist) {
		return store.Custody{}, errNothing
	}
	is, err := h.keeps(ctx, row, at.teller())
	if !errors.Is(err, ErrKeyless) || isCutOff(err) {
		return is, err
	}
	switch _, none := os.Lstat(at.bundle()); {
	case none == nil:
		return is, &CutOff{err.Error()}
	case !errors.Is(none, fs.ErrNotExist):
		return is, fmt.Errorf("whether something came for the home's teller is not known: %w", none)
	}
	return is, err
}

// Finishes does the import again that was cut off, by what it was of, and is Custody then. It is *CutOff
// still where that is not here, or is not what the teller takes, and errUnfinished where it fails for now.
func (h *Host) Finishes(ctx context.Context, row store.Home) (is store.Custody, err error) {
	at := place(row.Folder)
	bundle, err := os.ReadFile(at.bundle())
	if errors.Is(err, fs.ErrNotExist) {
		return is, &CutOff{"what it came by is not here, at " + at.bundle()}
	}
	if err != nil {
		return is, err
	}
	// By which transfer it came it says itself, in the clear.
	var of struct {
		Transfer string `json:"transfer"`
	}
	if json.Unmarshal(bundle, &of) != nil || !isKeyText.MatchString(of.Transfer) {
		return is, &CutOff{at.bundle() + " is not what it came by"}
	}
	is, err = h.takes(ctx, row, of.Transfer, bundle)
	if refused := new(ended); errors.As(err, &refused) && refused.exit.Then() == control.Report {
		return is, &CutOff{fmt.Sprintf("%s is not taken, %v", at.bundle(), refused)}
	}
	if err != nil {
		return is, fmt.Errorf("%w: %w", errUnfinished, err)
	}
	return is, nil
}

func (h *Host) keeps(ctx context.Context, row store.Home, folder string) (is store.Custody, err error) {
	said, err := h.custody(ctx, row, folder, nil, "custody", nil, custodyLine)
	if refused := new(ended); errors.As(err, &refused) {
		switch {
		case strings.Contains(refused.said, neverServed):
			return is, fmt.Errorf("%w (%w)", ErrKeyless, refused)
		case strings.Contains(refused.said, importPending):
			return is, &CutOff{refused.Error()}
		}
	}
	if err != nil {
		return is, err
	}
	return custodyOf(said[0])
}

const (
	// servesWithin is how long the teller of a home that is open has to be there,
	// between two of its lives too, and looksForIt how often it is looked for.
	servesWithin = 5 * time.Second
	looksForIt   = 20 * time.Millisecond
	// mostFollowed is the longest line that whoever follows a teller is told.
	mostFollowed = 4096
)

// Follow has heard be told which files the teller keeps that serves the home, and
// again each time that is another, until the teller ends or ctx does. It waits for
// one that is about to serve: whoever asks before it does would hold the folder in
// its place.
func (h *Host) Follow(ctx context.Context, row store.Home, heard func(store.Custody)) error {
	for until := time.Now().Add(servesWithin); ; {
		_, err := os.Lstat(place(row.Folder).tellerSocket())
		if err == nil {
			break
		}
		if time.Now().After(until) {
			return fmt.Errorf("no teller of the home serves: %w", err)
		}
		select {
		case <-time.After(looksForIt):
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	program, _, answer, err := h.told(row, place(row.Folder).teller(), followGroup, nil, "follow", nil)
	if err != nil {
		return err
	}
	defer answer.Close()
	defer context.AfterFunc(ctx, program.Kill)()
	go func() {
		<-program.Ended()
		_ = answer.SetReadDeadline(time.Now().Add(lastSaidWithin))
	}()
	lines := bufio.NewScanner(answer)
	lines.Buffer(nil, mostFollowed)
	for err == nil && lines.Scan() {
		var value []byte
		var is store.Custody
		if value, err = valueOf(lines.Text(), custodyLine); err == nil {
			is, err = custodyOf(value)
		}
		if err == nil {
			heard(is)
		}
	}
	if err = errors.Join(err, lines.Err()); err != nil {
		program.Kill()
	}
	<-program.Ended()
	switch exit := program.Exit(); {
	case ctx.Err() != nil:
		return ctx.Err()
	case err != nil:
		return err
	case exit != (control.Exit{}):
		return &ended{"`cyfr-teller follow`", exit, program.Said()}
	}
	return program.Left()
}

// ImportKey is the key that what the home's teller keeps is to be sealed to, on
// its way here by the transfer. It is the same each time it is asked for.
func (h *Host) ImportKey(ctx context.Context, row store.Home, transfer string) (Recipient, error) {
	return h.importKey(ctx, row, place(row.Folder).teller(), transfer)
}

func (h *Host) importKey(ctx context.Context, row store.Home, folder, transfer string) (to Recipient, err error) {
	said, err := h.custody(ctx, row, folder, nil, "import-key", []string{"--transfer", transfer}, importKeyLine)
	if err != nil {
		return to, err
	}
	if json.Unmarshal(said[0], &to) != nil || !to.Whole() {
		return Recipient{}, errTeller
	}
	return to, nil
}

// Export is what the home's teller keeps, sealed to the key for the transfer.
// Nothing here is changed by it.
func (h *Host) Export(ctx context.Context, row store.Home, transfer string, to Recipient) (Sealed, error) {
	key, err := json.Marshal(to)
	if err != nil {
		return Sealed{}, err
	}
	said, err := h.custody(ctx, row, place(row.Folder).teller(), key, "export", []string{"--transfer", transfer}, custodyLine, bundleLine)
	if err != nil {
		return Sealed{}, err
	}
	custody, err := custodyOf(said[0])
	if err != nil {
		return Sealed{}, err
	}
	// What the bundle says of itself in the clear is what was asked for.
	var is struct {
		Home       string `json:"home"`
		Transfer   string `json:"transfer"`
		KID        string `json:"kid"`
		Generation int64  `json:"generation"`
	}
	if json.Unmarshal(said[1], &is) != nil || is.Home != row.ID || is.Transfer != transfer || is.KID != to.KID || is.Generation != custody.Generation || len(said[1]) > mostBundle {
		return Sealed{}, errTeller
	}
	return Sealed{custody, said[1]}, nil
}

// Import has the home's teller have what is in the bundle, which came by the
// transfer, and is the last generation it served. Where it has that by now, from
// before this process or its last try ended, it is asked what it has.
func (h *Host) Import(ctx context.Context, row store.Home, transfer string, bundle []byte) (int64, error) {
	// It is here before the teller is handed it, and for as long as that has not said that all of it is there.
	if err := writes(place(row.Folder).bundle(), bundle); err != nil {
		return 0, fmt.Errorf("what the home's teller keeps came, and is not written down here: %w", err)
	}
	is, err := h.takes(ctx, row, transfer, bundle)
	return is.Generation, err
}

// takes has the teller's own folder hold what is in the bundle, which is beside it until then.
func (h *Host) takes(ctx context.Context, row store.Home, transfer string, bundle []byte) (store.Custody, error) {
	at := place(row.Folder)
	is, err := h.imports(ctx, row, at.teller(), transfer, bundle)
	if err != nil {
		return is, err
	}
	if err := os.Remove(at.bundle()); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return is, err
	}
	return is, syncFolder(row.Folder)
}

// imports has the folder hold what is in the bundle, and is what it holds then.
// Nobody has served from it, and nothing else gives it a keyring: one that is there
// is what the transfer brought.
func (h *Host) imports(ctx context.Context, row store.Home, folder, transfer string, bundle []byte) (is store.Custody, err error) {
	_, err = h.custody(ctx, row, folder, bundle, "import", []string{"--transfer", transfer}, importedLine)
	if err != nil && !strings.Contains(err.Error(), keyringExists) {
		return is, err
	}
	return h.keeps(ctx, row, folder)
}

// Awaits is the key that what the home's teller keeps next is to be sealed to, on
// its way to this node, which stands by for the home and has what it was sent
// before all the while. anew makes another key, in the place of whatever is left of
// the last. Else it is the same as then.
func (h *Host) Awaits(ctx context.Context, row store.Home, standby string, anew bool) (Recipient, error) {
	at := place(row.Folder).incoming()
	if anew {
		if err := os.RemoveAll(at); err != nil {
			return Recipient{}, err
		}
		if err := os.Mkdir(at, 0o700); err != nil {
			return Recipient{}, err
		}
		by := h.owners(row)
		if err := errors.Join(tellers(at, by).give(by.machine), syncFolder(row.Folder)); err != nil {
			return Recipient{}, err
		}
	}
	return h.importKey(ctx, row, at, standby)
}

// ErrBundle is of a bundle that a teller does not take, however often it is asked.
var ErrBundle = errors.New("what the home's teller keeps came as nothing that the one here takes")

// Receives has the home's teller here have what is in the bundle, which is what is
// says. It takes the place of what was there in one step, once all of it is there:
// so what is there is always whole. It may be asked again after either was cut off.
func (h *Host) Receives(ctx context.Context, row store.Home, standby string, bundle []byte, is store.Custody) error {
	at := place(row.Folder)
	has, err := h.imports(ctx, row, at.incoming(), standby, bundle)
	refused := new(ended)
	if err != nil && !(errors.As(err, &refused) && refused.exit.Then() == control.Report) {
		return err
	}
	if err != nil || has != is {
		// It may have taken its place before this was asked again: what is waited for
		// by is what was there before that then, or nothing.
		if now, unread := h.keeps(ctx, row, at.teller()); unread == nil && now == is {
			return nil
		}
		return errors.Join(ErrBundle, err)
	}
	// Each comes to an empty folder, whose teller has no floor to hold it to: the one
	// that is there does. One that has nothing whole to say holds it to nothing.
	now, err := h.keeps(ctx, row, at.teller())
	if err != nil && !(errors.As(err, &refused) && refused.exit.Then() == control.Report) {
		return err
	}
	if err == nil && now.Generation > is.Generation {
		return fmt.Errorf("%w: it is of opening %d, and what is here is of %d", ErrBundle, is.Generation, now.Generation)
	}
	if err := unix.Renameat2(unix.AT_FDCWD, at.incoming(), unix.AT_FDCWD, at.teller(), unix.RENAME_EXCHANGE); err != nil {
		return fmt.Errorf("having the teller's folder be the one that came: %w", err)
	}
	return syncFolder(row.Folder)
}

// Settles takes away what a home that is this node's has no use for any more: what
// it was waited for by.
func (h *Host) Settles(row store.Home) error { return os.RemoveAll(place(row.Folder).incoming()) }

// Free is how many bytes anybody may yet write at root.
func (h *Host) Free(root string) (int64, error) {
	var is unix.Statfs_t
	if err := unix.Statfs(root, &is); err != nil {
		return 0, fmt.Errorf("how much room there is at %s: %w", root, err)
	}
	return int64(is.Bavail) * is.Bsize, nil
}

// Programs is whether the home's programs keep something on this machine. Of a
// home that is closed, nothing of its Locus is left that could keep more.
func (h *Host) Programs(ctx context.Context, row store.Home, closed bool) (bool, error) {
	if h.Locus == nil {
		return false, nil
	}
	return h.Locus.Keeps(ctx, row, closed)
}
