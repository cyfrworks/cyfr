// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package fakehome

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/replica"
)

// admin does one thing that a home's operator asks of it while nobody has it
// open, and answers on its output:
//
//	admin setup-link       a link that sets the home up, and no other does
//	admin restore-declare  that the home was restored, and the restore's id
//
// A restore that is declared takes away what is made before the home has
// opened once, so it makes no link until then, as cyfrd does not. None is declared of
// a home of which there is no file, as cyfrd declares none: a link makes one.
//
// It is told of the home as serve is, by the one descriptor. A file `fault`
// in the home's folder has it misbehave: `says WORDS` answers that, `denies
// WORDS` says so and refuses, and `stuck` never ends.
func (h *home) admin() (why string, err error) {
	is := h.contract.Descriptors
	if len(os.Args) != 5 || !slices.Equal(os.Args[3:], h.contract.Command[1:]) {
		return "usage", fmt.Errorf("it was started with %q", os.Args[1:])
	}
	if _, err := pipeEnd(is.Description, os.O_RDONLY); err != nil {
		return "description_refused", err
	}
	if err := nothingAfter(is.Description); err != nil {
		return "description_refused", err
	}
	if len(os.Environ()) != 0 {
		return "description_refused", fmt.Errorf("its environment is %q", os.Environ())
	}
	pipe, err := os.Open(fmt.Sprintf("/proc/self/fd/%d", is.Description))
	if err != nil {
		return "description_refused", err
	}
	if err := h.reads(pipe); err != nil {
		return "description_refused", err
	}
	held, err := locks(h.told.Folder)
	if err != nil {
		return "held", err
	}
	defer held.Close()
	switch does, words, _ := strings.Cut(planted(filepath.Join(h.told.Folder, "fault")), " "); does {
	case "says":
		fmt.Println(words)
		return "drained", nil
	case "denies":
		return "denied", errors.New(words)
	case "stuck":
		if err := os.WriteFile(filepath.Join(h.told.Folder, "stuck"), []byte(strconv.Itoa(os.Getpid())), 0o600); err != nil {
			return "corrupt", err
		}
		select {}
	}
	file := filepath.Join(h.told.Folder, generationFile)
	_, there := numberAt(file)
	if !there && os.Args[2] == "restore-declare" {
		return "unrestorable", errors.New("there is no home in the folder")
	}
	declared := filepath.Join(h.told.Folder, declaredFile)
	if _, err := os.Stat(declared); err == nil && os.Args[2] == "setup-link" {
		return "denied", errors.New("a restore of this home is declared, and takes away what is made before the home has opened once")
	}
	// What is made in a home that is kept in object storage as well is of a home
	// that is claimed, once its teller and its witness have said whether it is old. A restore is
	// declared of its files as they are here.
	if h.told.Replica != nil && os.Args[2] != "restore-declare" {
		patience := time.Now().Add(answeredWithin)
		if _, err := asks(h.told.Teller, 0, time.Until(patience)); err != nil {
			return "teller_absent", err
		}
		if h.known, err = h.witnessedBy(patience, nil); err != nil {
			return unwitnessed(err), err
		}
		claim, why, err := h.claims()
		if err != nil {
			return why, err
		}
		if err := claim.writes(func(claim *replica.Claim) { claim.Open = false }); err != nil {
			return "unshipped", err
		}
	}
	made, err := counts(filepath.Join(h.told.Folder, os.Args[2]))
	if err != nil {
		return "corrupt", err
	}
	switch os.Args[2] {
	case "setup-link":
		// A home that has no file yet has one by this, of no opening.
		if !there && h.told.Replica == nil {
			if err := writesNumber(file, 0); err != nil {
				return "corrupt", err
			}
		}
		fmt.Printf("https://%s/setup#%s-%d\n", h.told.Host, h.told.HomeID, made)
	case "restore-declare":
		if err := os.WriteFile(declared, nil, 0o600); err != nil {
			return "corrupt", err
		}
		fmt.Printf("opened and closed again\nCYFR_RESTORE_ID=%s:rst_%d\nCYFR_RESTORE_DECLARED=1\n", h.told.HomeID, made)
	default:
		return "usage", fmt.Errorf("there is no `admin %s`", os.Args[2])
	}
	return "drained", nil
}
