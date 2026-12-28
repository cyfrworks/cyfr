// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"net/http"
	"sync"
)

// setUpLook is what a run of setup answers of the folder dir beside its end,
// done or failed: the token of the setup link it had the home make, with the
// home it is of. It goes to the program that asked, in the one line on the
// pipe between them, and there it stays in memory (keepSetup). A run that made
// none answers nothing of it.
func setUpLook(dir string) *folderLook {
	if setupMinted == "" {
		return nil
	}
	read, err := readFolder(dir)
	if err != nil {
		return nil
	}
	return &folderLook{Bound: read, Token: setupMinted}
}

// made is the setup token the last run of setup here had a home make, until
// this program ends or another run makes one.
var made struct {
	sync.Mutex
	home, token string
	// to is the opened folder it was offered by first, and the one alone that
	// it is offered by: whoever that opened it for may have been let in by it,
	// and it opens nothing twice.
	to *localFolder
}

// keepSetup keeps the token a run of setup answered.
func keepSetup(m workMessage) {
	if m.Look == nil || m.Look.Token == "" {
		return
	}
	made.Lock()
	defer made.Unlock()
	made.home, made.token, made.to = m.Look.Bound.Home, m.Look.Token, nil
}

// setupToken is the setup token for a first hello and the one transport it may
// be sent by, or "": the one a run of setup here had this very home make, and
// only while the folder still names that home and the container serving was
// made for it (look). The transport connects to that container alone, by its
// id and start, so the token reaches no other.
func (f *localFolder) setupToken(ctx context.Context) (string, http.RoundTripper) {
	made.Lock()
	defer made.Unlock()
	if made.token == "" || made.home != f.opened.Home || made.to != nil && made.to != f {
		return "", nil
	}
	ctx, cancel := context.WithTimeout(ctx, localDialWithin)
	defer cancel()
	look, err := f.look(ctx, workLook, f.dir)
	if err != nil {
		return "", nil
	}
	made.to = f
	return made.token, f.transport(&look.Container)
}
