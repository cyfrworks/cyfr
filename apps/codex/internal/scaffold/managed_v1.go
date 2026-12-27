// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package scaffold

import (
	"path"
	"strings"
)

// Folders are the folders at a project's root that managed files lie under.
var Folders = []string{"wit", "aqua"}

// The Aqua files the scaffold ships and owns, so `cyfr update` refreshes
// them with each release: the soul at aqua/aqua.md, the rules default at
// aqua/rules.md, and every file of CYFR's own pack of scrolls,
// aqua/scrolls/cyfr/. They are the install's defaults: an athanor copies
// them once, and an edited copy is its own. Every other pack under
// aqua/scrolls/ is a member's own, brought in or made, and is preserved on
// update; so is every crew member, aqua/crew/<name>.md, since none ships.
// TestBundledPromptsMatchSeed binds the set to the seed tree the tarball
// is packed from.
const aquaSoul = "aqua/aqua.md"

// aquaRules is the rules file a new athanor is given, beside the soul.
const aquaRules = "aqua/rules.md"

// cyfrPack is CYFR's own pack of scrolls, which ships whole.
const cyfrPack = "aqua/scrolls/cyfr"

// isManagedAqua reports whether path is one of the Aqua files the scaffold
// ships: the soul, the rules default, or a file inside CYFR's own pack.
func isManagedAqua(path string) bool {
	return path == aquaSoul || path == aquaRules || strings.HasPrefix(path, cyfrPack+"/")
}

// Guides are the guides the scaffold tarball ships at a project's root
// (scripts/scaffold-tarball.sh's items), each managed, so `cyfr update`
// refreshes it. `cyfr up` and `cyfr update` name them from here, and
// TestShippedGuidesAreManaged binds the tarball's list and the repository's
// root guides to this one.
var Guides = []string{
	"configuration-guide.md",
	"reagent-guide.md",
	"tincture-guide.md",
	"integration-guide.md",
	"identity-guide.md",
	"devices-guide.md",
}

// holdsManagedAqua reports whether dir is a folder on the way to a shipped
// Aqua file.
func holdsManagedAqua(dir string) bool {
	return dir == path.Dir(aquaSoul) || dir == path.Dir(cyfrPack) || dir == cyfrPack
}
