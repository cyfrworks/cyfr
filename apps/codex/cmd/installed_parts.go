// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"path/filepath"
)

// installedPart is something of CYFR's on this computer that cyfr uninstall
// leaves, being neither the stack's nor this program's own: what it is, where
// it is, what stops working without it, "" where that is the thing itself,
// and how a person removes it: by command, or as by says where no command
// does.
type installedPart struct{ what, without, command, by string }

// ending is the part as the uninstall's ending names it, with its removal.
func (i installedPart) ending() string {
	how := ", " + i.by
	switch {
	case i.without != "":
		how = ". Without it, " + i.without + ". This command removes it:\n    " + i.command
	case i.command != "":
		how = ", which this command removes:\n    " + i.command
	}
	return "  " + i.what + how + "\n"
}

// Where the CYFR app is installed and keeps what is its own: appData is the
// app's name to every system (apps/prism/shell/tauri.conf.json).
const (
	appPackage    = "cyfr"
	appBundle     = "/Applications/CYFR.app"
	appExecutable = "CYFR/prism.exe"
	appData       = "works.cyfr.prism"
	keyringItem   = "CYFR: the key of this device"
)

// brewPrefixes are Homebrew's own prefixes, on Apple silicon and on Intel
// Macs.
var brewPrefixes = []string{"/opt/homebrew", "/usr/local"}

// installedParts are the parts this computer holds: the CYFR app, and what it
// keeps for this account. there is whether a path is.
func installedParts(system string, there func(path string) bool) []installedPart {
	var parts []installedPart
	switch system {
	case "linux":
		if machine.installed(appPackage) {
			parts = append(parts, installedPart{what: "the CYFR app, the package " + appPackage, command: "sudo apt-get remove " + appPackage})
		}
		if machine.installedByRPM(appPackage) {
			parts = append(parts, installedPart{what: "the CYFR app, the package " + appPackage, command: "sudo dnf remove " + appPackage})
		}
	case "darwin":
		casks := 0
		for _, prefix := range brewPrefixes {
			if there(prefix + "/Caskroom/cyfr") {
				casks++
				parts = append(parts, installedPart{what: "the CYFR app, which Homebrew in " + prefix + " installed", command: prefix + "/bin/brew uninstall --cask cyfr"})
			}
		}
		if casks == 0 && there(appBundle) {
			parts = append(parts, installedPart{what: "the CYFR app, " + appBundle, command: removal(appBundle, false)})
		}
	case "windows":
		if local, err := machine.localData(); err == nil {
			if app := filepath.Join(local, filepath.FromSlash(appExecutable)); there(app) {
				parts = append(parts, installedPart{what: "the CYFR app, " + app, by: "which you remove in Windows' Settings, under Apps, Installed apps"})
			}
		}
	}
	var data string
	if local, err := machine.localData(); err == nil {
		if data = filepath.Join(local, appData); there(data) {
			const lost = "this computer is a new device for your account, and must be let in again at each CYFR (for one reached only by a private link, you need a link from another device or an administrator first)"
			if system == "linux" {
				own := installedPart{what: "the CYFR app's own data, in " + data, command: removal(data, false)}
				// The key is in the desktop's keyring, and this file of the
				// app's says which one it is: without either there is none.
				if there(filepath.Join(data, "device.pub")) {
					own.without = lost
					parts = append(parts, installedPart{what: "the CYFR app's key, \"" + keyringItem + "\" in this desktop's keyring", by: "which you remove in the desktop's own app for passwords and keys. Without it, " + lost + "."})
				}
				parts = append(parts, own)
			} else {
				parts = append(parts, installedPart{what: "the CYFR app's own data and its key, in " + data, without: lost, command: removal(data, false)})
			}
		}
	}
	if cache, err := machine.localCache(); err == nil {
		// Where the two are one folder, it is named once.
		if kept := filepath.Join(cache, appData); kept != data && there(kept) {
			parts = append(parts, installedPart{what: "the CYFR app's cache, in " + kept, command: removal(kept, false)})
		}
	}
	return parts
}
