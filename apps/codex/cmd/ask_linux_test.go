// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
)

// askedChild has this test binary ask one question at the terminal it was
// started on, as a command whose output goes elsewhere does.
const askedChild = "CYFR_TEST_ASKED_CHILD"

// A person whose command's output goes into a file, or through a pipe, whether
// that shows it (`| tee log`) or hides it (`| cat > log`), is at the terminal
// still: what is asked stands there, last, under what it is about, and their
// answer is read. A pipe that shows it shows both a second time, before the
// terminal's own or after them, and never between.
func TestAQuestionStandsAtTheTerminalWhereTheOutputGoesElsewhere(t *testing.T) {
	const text, question = "What it changes.\nAnd what it keeps.\n", "Update your CYFR? (yes/no)"
	if os.Getenv(askedChild) != "" {
		if !personAt(os.Stdout) {
			t.Fatal("no person at the terminal")
		}
		at, done := askedAt(os.Stdout, true)
		defer done()
		for line := range strings.Lines(text) {
			_, _ = io.WriteString(at, line)
			time.Sleep(50 * time.Millisecond) // sleep-ok: whoever reads the pipe would show this line by now, were it written
		}
		answer, err := ask(context.Background(), bufio.NewReader(os.Stdin), at, question, "no")
		_ = os.WriteFile(os.Getenv(askedChild), []byte(answer), 0o600)
		if err != nil {
			t.Fatal(err)
		}
		return
	}
	const asked = question + " [no]: "
	stands := strings.ReplaceAll(text, "\n", "\r\n") + asked
	for _, c := range []struct {
		to, line string
		times    int
	}{
		{"a pipe that shows it", `"$0" "$@" 2>&1 | tee "$LOG"`, 2},
		{"a pipe that hides it", `"$0" "$@" 2>&1 | cat > "$LOG"`, 1},
		{"a file", `exec "$0" "$@" > "$LOG" 2>&1`, 1},
	} {
		t.Run(c.to, func(t *testing.T) {
			ptmx, pts := openTerminal(t)
			dir := t.TempDir()
			answered, log := filepath.Join(dir, "answered"), filepath.Join(dir, "log")
			command := exec.Command("/bin/sh", "-c", c.line, os.Args[0], "-test.run=^TestAQuestionStandsAtTheTerminalWhereTheOutputGoesElsewhere$")
			command.Env = append(os.Environ(), askedChild+"="+answered, "LOG="+log, "CYFR_NO_INTERACTIVE=")
			command.Stdin, command.Stdout, command.Stderr = pts, pts, pts
			command.SysProcAttr = &syscall.SysProcAttr{Setsid: true, Setctty: true}
			if err := command.Start(); err != nil {
				t.Fatal(err)
			}
			seen := make(chan string, 1)
			go func() {
				shown, buf := "", make([]byte, 4096)
				for len(shown) < c.times*len(stands) {
					n, err := ptmx.Read(buf)
					if shown += string(buf[:n]); err != nil {
						break
					}
				}
				seen <- shown
				_, _ = io.Copy(io.Discard, ptmx)
			}()
			select {
			case shown := <-seen:
				if want := strings.Repeat(stands, c.times); shown != want {
					t.Errorf("the terminal shows %q, want %q", shown, want)
				}
			case <-time.After(10 * time.Second):
				t.Errorf("no question last at the terminal within 10 s")
			}
			if _, err := io.WriteString(ptmx, "yes\n"); err != nil {
				t.Fatal(err)
			}
			if err := command.Wait(); err != nil {
				t.Errorf("the command answered %v: %s", err, read(t, log))
			}
			if got := read(t, answered); got != "yes" || !strings.HasPrefix(read(t, log), text+asked) {
				t.Errorf("the answer read is %q, and the output elsewhere %q", got, read(t, log))
			}
		})
	}
}

// unseenChild has this test binary say whether it would ask, or ask for a domain.
const unseenChild = "CYFR_TEST_UNSEEN_CHILD"

// Nobody is asked what they would not see, and everybody what they do: each
// question goes by the stream it is written to, or by a terminal of the process's
// own where that leads elsewhere.
func TestNothingIsAskedWhereNobodySeesIt(t *testing.T) {
	if to := os.Getenv(unseenChild); to != "" {
		_ = os.WriteFile(to, fmt.Append(nil, personAt(os.Stdout), personAt(os.Stderr)), 0o600)
		return
	}
	for _, c := range []struct {
		own, out, err bool // whether the process has a terminal of its own, and whether each stream is at one
		asks          string
	}{
		{true, false, false, "true true"},
		{false, false, false, "false false"},
		{false, true, false, "true false"},
		{false, false, true, "false true"},
	} {
		_, pts := openTerminal(t)
		to := filepath.Join(t.TempDir(), "asks")
		log, err := os.Create(to + ".log")
		if err != nil {
			t.Fatal(err)
		}
		at := map[bool]*os.File{true: pts, false: log}
		command := exec.Command(os.Args[0], "-test.run=^TestNothingIsAskedWhereNobodySeesIt$")
		command.Env = append(os.Environ(), unseenChild+"="+to, "CYFR_NO_INTERACTIVE=")
		command.Stdin, command.Stdout, command.Stderr = pts, at[c.out], at[c.err]
		command.SysProcAttr = &syscall.SysProcAttr{Setsid: true, Setctty: c.own}
		if err := errors.Join(command.Run(), log.Close()); err != nil {
			t.Fatal(err)
		}
		if got := read(t, to); got != c.asks {
			t.Errorf("%+v: it asks there %s", c, got)
		}
	}
}

// What is wrong with an answer stands with the question that is asked again, and
// so does what the question is about.
func TestWhyItIsAskedAgainStandsWithTheQuestion(t *testing.T) {
	if to := os.Getenv(unseenChild); to != "" {
		domain, err := askDomain(context.Background(), bufio.NewReader(os.Stdin), os.Stdout, "What it is for.\n", "Your domain", "", access.PublicDomain)
		_ = os.WriteFile(to, fmt.Append(nil, domain, err), 0o600)
		return
	}
	ptmx, pts := openTerminal(t)
	to := filepath.Join(t.TempDir(), "answered")
	log, err := os.Create(to + ".log")
	if err != nil {
		t.Fatal(err)
	}
	defer log.Close()
	command := exec.Command(os.Args[0], "-test.run=^TestWhyItIsAskedAgainStandsWithTheQuestion$")
	command.Env = append(os.Environ(), unseenChild+"="+to)
	command.Stdin, command.Stdout, command.Stderr = pts, log, log
	command.SysProcAttr = &syscall.SysProcAttr{Setsid: true, Setctty: true}
	if err := command.Start(); err != nil {
		t.Fatal(err)
	}
	// With the child's alone, the terminal ends as the child does.
	pts.Close()
	stuck := time.AfterFunc(10*time.Second, func() { command.Process.Kill() })
	defer stuck.Stop()
	shown, buf := "", make([]byte, 4096)
	shows := func(last string) {
		t.Helper()
		for !strings.HasSuffix(shown, last) {
			n, err := ptmx.Read(buf)
			if shown += string(buf[:n]); err != nil {
				t.Fatalf("the terminal shows %q, want %q last", shown, last)
			}
		}
	}
	shows("What it is for.\r\nYour domain: ")
	_, _ = io.WriteString(ptmx, "localhost\n")
	shows("CYFR cannot be reached at localhost: it is not a public domain name.\r\nYour domain: ")
	_, _ = io.WriteString(ptmx, "cyfr.example.com\n")
	if err := command.Wait(); err != nil {
		t.Fatal(err)
	}
	if got := read(t, to); got != "cyfr.example.com<nil>" {
		t.Errorf("it answers %q", got)
	}
}
