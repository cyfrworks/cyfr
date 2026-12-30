// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"os"
	"path/filepath"
	"strings"
)

// installedPart is something of CYFR's on this computer that is neither the
// stack's nor this program's, so cyfr uninstall leaves it: what it is, and
// how a person removes it, as the end of a sentence that began with it.
type installedPart struct{ what, removes string }

// removedBy is how a person removes a part that one command removes.
func removedBy(command string) string { return "which this command removes:\n    " + command }

// Where the CYFR app and what shows CYFR on a machine's own screen are
// installed.
const (
	screenUnit    = "/etc/systemd/system/cyfr-screen.service"
	appPackage    = "cyfr-desktop"
	appBundle     = "/Applications/CYFR.app"
	appCask       = "/opt/homebrew/Caskroom/cyfr"
	appExecutable = "Programs/" + appPackage + "/CYFR.exe"
)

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
			parts = append(parts, installedPart{"this machine's screen service, cyfr-screen", removedBy(screenRemoval)})
		}
		if machine.installed(appPackage) {
			parts = append(parts, installedPart{"the CYFR app, the package " + appPackage, removedBy("sudo apt-get remove " + appPackage)})
		}
	case "darwin":
		switch {
		case there(appCask):
			parts = append(parts, installedPart{"the CYFR app, " + appBundle, removedBy("brew uninstall --cask cyfr")})
		case there(appBundle):
			parts = append(parts, installedPart{"the CYFR app, " + appBundle, removedBy(removal(appBundle, false))})
		}
	case "windows":
		if app := filepath.Join(os.Getenv("LOCALAPPDATA"), filepath.FromSlash(appExecutable)); there(app) {
			parts = append(parts, installedPart{"the CYFR app, " + app, "which you remove in Windows' Settings, under Apps, Installed apps"})
		}
	}
	if configs, err := os.UserConfigDir(); err == nil {
		if data := filepath.Join(configs, "CYFR"); there(data) {
			parts = append(parts, installedPart{"the CYFR app's own data, in " + data, removedBy(removal(data, false))})
		}
	}
	return parts
}
