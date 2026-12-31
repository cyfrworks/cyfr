// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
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

// Where the CYFR app and what shows CYFR on a machine's own screen are
// installed.
const (
	screenUnit    = "/etc/systemd/system/cyfr-screen.service"
	appPackage    = "cyfr"
	appBundle     = "/Applications/CYFR.app"
	appExecutable = "CYFR/prism.exe"
	appData       = "run.cyfr.app"
	keyringItem   = "CYFR: this device's key"
)

// brewPrefixes are Homebrew's own prefixes, on Apple silicon and on Intel
// Macs.
var brewPrefixes = []string{"/opt/homebrew", "/usr/local"}

// screenRemoval gives a machine's screen back to its login prompt, as root.
var screenRemoval = "sudo sh -c " + shellQuote([]string{strings.Join([]string{
	"systemctl disable --now cyfr-screen",
	"rm -f " + screenUnit,
	"systemctl daemon-reload",
	"systemctl enable --now getty@tty1",
}, "; ")})

// installedParts are the parts this computer holds: the screen service, the
// CYFR app, and the folder the app keeps for this account. there is whether a
// path is.
func installedParts(system string, there func(path string) bool) []installedPart {
	var parts []installedPart
	switch system {
	case "linux":
		if there(screenUnit) {
			parts = append(parts, installedPart{what: "this machine's screen service, cyfr-screen", command: screenRemoval})
		}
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
	if local, err := machine.localData(); err == nil {
		if data := filepath.Join(local, appData); there(data) {
			lost := fmt.Sprintf(newDevice, "the account signed in to the app")
			if system == "linux" {
				// The app keeps its key's public half beside its data for as
				// long as the desktop's keyring holds the key.
				if there(filepath.Join(data, "device.pub")) {
					parts = append(parts, installedPart{what: "the CYFR app's key, \"" + keyringItem + "\" in this desktop's keyring", by: "which you remove in the desktop's own app for passwords and keys. Without it, " + lost + "."})
				}
				parts = append(parts, installedPart{what: "the CYFR app's own data, in " + data, command: removal(data, false)})
			} else {
				parts = append(parts, installedPart{what: "the CYFR app's own data and its key, in " + data, without: lost, command: removal(data, false)})
			}
		}
	}
	return parts
}

// newDevice is what becomes of this computer without a key it was let in by.
const newDevice = "this computer is a new device to %s, and to each CYFR that let it in by that key, where somebody has to let it in again"

// keyRecord is the file that holds a key, in a folder of its own. What is beside
// it is not the key's: the list of the CYFRs opened there, which outlives a key
// that was taken off its account.
const keyRecord = "holder.json"

// accountKeys are the keys that this account's folder own, ~/.cyfr, holds,
// each by its record: this machine's CYFR screen's, the CYFR app's for each
// account that has one there, and the one of an account it was adding. there
// is whether a path is.
func accountKeys(own string, there func(path string) bool) []installedPart {
	var keys []installedPart
	key := func(folder, whose, without string) {
		record := filepath.Join(folder, keyRecord)
		if info, err := os.Lstat(record); err == nil && !info.IsDir() && there(record) {
			keys = append(keys, installedPart{what: whose + ", " + record, without: without, command: fileRemoval(record)})
		}
	}
	key(filepath.Join(own, "device"), "the key of this machine's CYFR screen", fmt.Sprintf(newDevice, "the account signed in on that screen"))
	accounts := filepath.Join(own, "app", "accounts")
	entries, _ := os.ReadDir(accounts)
	for _, e := range entries {
		key(filepath.Join(accounts, e.Name()), "the CYFR app's key of the account "+e.Name(), fmt.Sprintf(newDevice, "that account"))
	}
	key(filepath.Join(own, "app", "new"), "the CYFR app's key of an account it was making or adding", "an account that has no other key yet cannot be signed in to")
	return keys
}

// appHolding is the folder of the CYFR app that holds the file at path, its
// links resolved, wherever the app lies: a Mac's bundle, or the folder with
// the app's own program beside the resources folder path is in. "" for a file
// no app holds. A cyfr there is the app's, which its own installer alone
// changes and removes: without it, or with another, the app is broken.
func appHolding(path string) string {
	real, err := filepath.EvalSymlinks(path)
	if err != nil {
		return ""
	}
	if i := strings.Index(filepath.ToSlash(real), ".app/Contents/"); i >= 0 {
		return real[:i+len(".app")]
	}
	resources := filepath.Dir(real)
	if !strings.EqualFold(filepath.Base(resources), "resources") {
		return ""
	}
	app := filepath.Dir(resources)
	for _, program := range []string{"CYFR", "CYFR.exe"} {
		if info, err := os.Stat(filepath.Join(app, program)); err == nil && info.Mode().IsRegular() {
			return app
		}
	}
	return ""
}
