// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"regexp"
	"strconv"
	"strings"

	"golang.org/x/sys/unix"

	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// What a home's teller keeps goes from one machine to another as that program
// itself seals it there and opens it here, run by its own user as it is when it
// serves. cyfr-hostd carries what it says and reads none of it, nor any file of
// its folder.

const (
	// mostBundle is the longest that a teller's sealed files are, and mostSealed
	// the most it says as it seals them.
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

// Sealed is what a teller keeps, sealed: Generation is the last one it served.
type Sealed struct {
	Generation int64
	Bundle     []byte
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

// keyringExists is what a teller refuses an import by that is done.
const keyringExists = "keyring_exists: "

// errTeller is of what a teller said that is not what it was asked for. It is
// not repeated.
var errTeller = errors.New("its teller answered with what is not what it was asked for")

// custody has the home's teller do one thing for a move, and is the values of
// the lines it answers with, each of which begins as lines has it.
func (h *Host) custody(ctx context.Context, row store.Home, told []byte, what string, more []string, lines ...string) ([][]byte, error) {
	at, by := place(row.Folder), h.owners(row)
	if err := at.check(by); err != nil {
		return nil, err
	}
	hears, tell, err := between(true)
	if err != nil {
		return nil, err
	}
	defer hears.Close()
	answer, says, err := between(false)
	if err != nil {
		return nil, errors.Join(err, tell.Close())
	}
	defer answer.Close()
	defer says.Close()
	cmd := exec.Command(h.CyfrTeller, append([]string{what, "--dir", at.teller(), "--home-uid", strconv.Itoa(by.cyfrd), "--home", row.ID}, more...)...)
	cmd.Stdin, cmd.Stdout = hears, says
	program, err := h.start(row, by.teller, tellerGroup, h.TellerLimits, func() {}, cmd)
	if err != nil {
		return nil, errors.Join(err, tell.Close())
	}
	go func() {
		_, _ = tell.Write(told)
		_ = tell.Close()
	}()
	_ = says.Close()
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
		value, is := strings.CutPrefix(all[i], begins)
		if !is || !json.Valid([]byte(value)) {
			return nil, errTeller
		}
		values[i] = []byte(value)
	}
	return values, nil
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

// ImportKey is the key that what the home's teller keeps is to be sealed to, on
// its way here by the transfer. It is the same each time it is asked for.
func (h *Host) ImportKey(ctx context.Context, row store.Home, transfer string) (to Recipient, err error) {
	said, err := h.custody(ctx, row, nil, "import-key", []string{"--transfer", transfer}, importKeyLine)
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
	said, err := h.custody(ctx, row, key, "export", []string{"--transfer", transfer}, custodyLine, bundleLine)
	if err != nil {
		return Sealed{}, err
	}
	generation, err := generationOf(said[0])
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
	if json.Unmarshal(said[1], &is) != nil || is.Home != row.ID || is.Transfer != transfer || is.KID != to.KID || is.Generation != generation || len(said[1]) > mostBundle {
		return Sealed{}, errTeller
	}
	return Sealed{generation, said[1]}, nil
}

// Import has the home's teller have what is in the bundle, which came by the
// transfer, and is the last generation it served. Where it has that by now, from
// before this process or its last try ended, it is asked what it has.
func (h *Host) Import(ctx context.Context, row store.Home, transfer string, bundle []byte) (int64, error) {
	said, err := h.custody(ctx, row, bundle, "import", []string{"--transfer", transfer}, importedLine)
	if err != nil && strings.Contains(err.Error(), keyringExists) {
		// Nobody has served from the folder, and nothing else gives it a keyring:
		// it is what this transfer brought.
		said, err = h.custody(ctx, row, nil, "custody", nil, custodyLine)
	}
	if err != nil {
		return 0, err
	}
	return generationOf(said[0])
}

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
	if h.Islands == nil {
		return false, nil
	}
	return h.Islands.Keeps(ctx, row, closed)
}
