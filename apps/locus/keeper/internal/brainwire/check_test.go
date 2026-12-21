// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

// named makes a stand-in's script answer its version command first, as every
// driver asks before it runs its program.
const named = "case \"$1\" in --version) echo 2.1.337; exit 0 ;; esac\n"

func checking(script string) (Program, string) {
	p := program("standin", "", nil, [3]int{1, 0, 0})
	p.Check = []string{"-p", CheckMessage}
	return p, named + script
}

func TestACheckSendsItsMessageAndIsReadyWhenTheProgramAnswers(t *testing.T) {
	home := scratchHome(t)
	p, script := checking(`printf '%s\n' "$*" > "$HOME/words"; echo OK`)
	putScript(t, home, script)
	d := serveLive(t, p, []string{"standin"}, home)
	if got := d.ask(`{"t":"check","id":"k1"}`); got["t"] != "ready" || got["id"] != "k1" {
		t.Fatalf("ready: %v", got)
	}
	words, _ := os.ReadFile(filepath.Join(home, "words"))
	if string(words) != "-p "+CheckMessage+"\n" {
		t.Fatalf("the check's words followed the row's command: %q", words)
	}
}

// A check of a program that is gone, or cannot be run, says so of the
// program beside its words.
func TestACheckOfAProgramThatIsNotThereSaysHowItStands(t *testing.T) {
	home := scratchHome(t)
	p, script := checking("exit 1")
	if got := serveLive(t, p, []string{"standin"}, home).ask(`{"t":"check","id":"k1"}`); got["program"] != "missing" || got["reason"] != "Stand-in is not installed." {
		t.Fatalf("a missing program: %v", got)
	}
	putScript(t, home, script)
	if err := os.Chmod(filepath.Join(home, ".local", "bin", "standin"), 0o644); err != nil {
		t.Fatal(err)
	}
	if got := serveLive(t, p, []string{"standin"}, home).ask(`{"t":"check","id":"k2"}`); got["program"] != "blocked" || got["reason"] != "Stand-in is in its folder and cannot be run." {
		t.Fatalf("a program that cannot be run: %v", got)
	}
}

// A check the program fails is refused with the program's own words after
// the driver's kind, its standard error's among them.
func TestACheckTheProgramFailsOrOutlivesIsRefused(t *testing.T) {
	home := scratchHome(t)
	p, script := checking("echo 'quota exhausted' >&2; exit 1")
	putScript(t, home, script)
	d := serveLive(t, p, []string{"standin"}, home)
	if got := d.ask(`{"t":"check","id":"k1"}`); got["t"] != "refused" || got["reason"] != "Stand-in did not answer CYFR's check: quota exhausted" {
		t.Fatalf("refused with the program's words: %v", got)
	}
	putScript(t, home, named+lingering)
	d = serveLive(t, p, []string{"standin"}, home, func(c *Conn) { c.CheckWait = 300 * time.Millisecond })
	if got := d.ask(`{"t":"check","id":"k2"}`); got["t"] != "refused" || got["reason"] != "Stand-in did not answer CYFR's check within 300ms: Downloading..." {
		t.Fatalf("refused at its bound: %v", got)
	}
	if alive(t, home) {
		t.Fatal("the check's group was killed at its bound")
	}
}
