// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package fakehome

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
)

// admin does one thing that a home's operator asks of it while nobody has it
// open, and answers on its output:
//
//	admin setup-link       a link that sets the home up, and no other does
//	admin restore-declare  that the home was restored, and the restore's id
//
// It is told of the home as serve is, by the one descriptor. A file `fault`
// in the home's folder has it misbehave: `mumbles` answers what is neither,
// `denies WORDS` says so and refuses, and `stuck` never ends.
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
	switch fault := planted(filepath.Join(h.told.Folder, "fault")); {
	case fault == "mumbles":
		fmt.Println("something else")
		return "drained", nil
	case fault == "stuck":
		select {}
	case len(fault) > len("denies ") && fault[:len("denies ")] == "denies ":
		return "denied", errors.New(fault[len("denies "):])
	}
	made, err := counts(filepath.Join(h.told.Folder, os.Args[2]))
	if err != nil {
		return "corrupt", err
	}
	switch os.Args[2] {
	case "setup-link":
		fmt.Printf("https://%s/setup#%s-%d\n", h.told.Host, h.told.HomeID, made)
	case "restore-declare":
		fmt.Printf("opened and closed again\nCYFR_RESTORE_ID=%s:rst_%d\nCYFR_RESTORE_DECLARED=1\n", h.told.HomeID, made)
	default:
		return "usage", fmt.Errorf("there is no `admin %s`", os.Args[2])
	}
	return "drained", nil
}
