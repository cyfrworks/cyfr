// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"fmt"
	"path/filepath"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/release"
	"github.com/spf13/cobra"
)

// hostingFolder is whether CYFR's folder is a hosting machine's: its .env
// sets CYFR_ENTERPRISE=on (release.Enterprise, as cyfr update and cyfr
// access read it).
func hostingFolder() bool {
	dir, err := cyfrFolder()
	if err != nil {
		return false
	}
	values, err := access.ReadEnvValues(filepath.Join(dir, ".env"))
	if err != nil {
		return false
	}
	hosting, _ := release.Enterprise(values)
	return hosting
}

// hostingAnnotation marks a command that changes or prints how this
// machine's own CYFR is reached or shown, which a hosting machine has none
// of: the root's first step refuses it there (refuseOnHosting), before it
// asks, writes or starts anything.
const hostingAnnotation = "cyfr.hosting-refused"

// refuseOnHosting refuses c where CYFR's folder is a hosting machine's
// and c is a command it has no use for (hostingAnnotation): each CYFR it
// holds is reached at the address its proxy serves.
func refuseOnHosting(c *cobra.Command) error {
	if c.Annotations[hostingAnnotation] == "" || !hostingFolder() {
		return nil
	}
	return fmt.Errorf("A hosting machine has no CYFR of its own for %s to act on: each CYFR it holds is reached at the address its proxy serves.", c.CommandPath())
}
