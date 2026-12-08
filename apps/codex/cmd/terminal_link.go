// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

// The steps Set up and start says on macOS around the link that puts the
// app's cyfr in Terminal (linkForTerminal): the one before macOS's
// administrator dialog, and the one where no link was made.
const (
	setupStepTerminal   = "terminal"
	setupStepNoTerminal = "noterminal"
)

// terminalLinkPrompt is what macOS's administrator dialog says the
// password is for.
const terminalLinkPrompt = "CYFR links its cyfr command as /usr/local/bin/cyfr, so cyfr up, cyfr down and the rest work in Terminal."

// linkForTerminal is Set up and start's one step on macOS that puts cyfr
// in Terminal, run by the installed app's own cyfr alone: where nothing is
// at usrLocalLink and no cyfr answers in a new terminal (the script's or
// Homebrew's), it says so (setupStepTerminal), then links the installed
// app's cyfr there as root through macOS's administrator dialog, once. It
// never replaces a file: ln without -f refuses one that is there. A
// dialog cancelled or a link that fails says setupStepNoTerminal, and the
// setup goes on without it. Elsewhere, and from any other program, it
// does nothing: Linux's and Windows' installers put cyfr on PATH.
func linkForTerminal(step func(string)) {
	if machine.system() != "darwin" {
		return
	}
	target, err := appCyfr()
	if err != nil {
		return
	}
	if self, err := selfExecutable(); err != nil || !samePath(self, target) {
		return
	}
	if _, err := os.Lstat(usrLocalLink); err == nil || machine.cyfrInTerminal() {
		return
	}
	step(setupStepTerminal)
	if machine.asAdministrator(terminalLinkScript(target)) != nil {
		step(setupStepNoTerminal)
	}
}

// terminalLinkScript is the AppleScript that links target as
// usrLocalLink as root, asking for the password in macOS's own dialog
// with terminalLinkPrompt: fixed text, made of this program's own paths
// and nothing a page, a link or the environment gives.
func terminalLinkScript(target string) string {
	return "do shell script " + appleString(terminalLinkCommand(target)) + " with prompt " + appleString(terminalLinkPrompt) + " with administrator privileges"
}

// terminalLinkCommand is the shell command the script runs as root: it
// makes usrLocalLink's folder where there is none and links target there,
// failing where anything is at usrLocalLink already. -n (BSD ln's -h)
// takes a link there as the place itself, never the folder it leads to:
// one to a folder that appears while the dialog waits is refused, and root
// writes nothing into that folder.
func terminalLinkCommand(target string) string {
	return "/bin/mkdir -p " + shellQuote([]string{filepath.Dir(usrLocalLink)}) + " && /bin/ln -s -n " + shellQuote([]string{target, usrLocalLink})
}

// appleString is s as an AppleScript string literal.
func appleString(s string) string {
	return `"` + strings.NewReplacer(`\`, `\\`, `"`, `\"`).Replace(s) + `"`
}

// osascriptProgram runs AppleScript, by its path in macOS.
const osascriptProgram = "/usr/bin/osascript"

// cyfrInTerminal is whether a cyfr answers in a new terminal: whether the
// account's login shell, as Terminal starts it, finds one, within 10 s,
// its input none. A shell that does not answer finds none.
func cyfrInTerminal() bool {
	shell := os.Getenv("SHELL")
	if !filepath.IsAbs(shell) {
		shell = "/bin/zsh"
	}
	var said strings.Builder
	probe := exec.Command(shell, "-l", "-i", "-c", "command -v cyfr")
	probe.Stdout = &said
	_ = runWithin(10*time.Second, probe)
	for _, line := range strings.Split(said.String(), "\n") {
		line = strings.TrimSpace(line)
		if filepath.IsAbs(line) && filepath.Base(line) == "cyfr" {
			return true
		}
	}
	return false
}
