// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bufio"
	"context"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

// askedChild has this test binary ask one question at the terminal it was
// started on, as a command whose output goes elsewhere does.
const askedChild = "CYFR_TEST_ASKED_CHILD"

// A person whose command's output goes into a file, or through a pipe, whether
// that shows it (`| tee log`) or hides it (`| cat > log`), is at the terminal
// still: the question stands there, last, after the text it is about where
// that is shown too, and their answer is read. A pipe that shows it shows the
// question a second time, before the terminal's own or after it.
func TestAQuestionStandsAtTheTerminalWhereTheOutputGoesElsewhere(t *testing.T) {
	const text, question = "What it changes.\n", "Update this CYFR? (yes/no)"
	if os.Getenv(askedChild) != "" {
		if !personAtTerminal() {
			t.Fatal("no person at the terminal")
		}
		_, _ = io.WriteString(os.Stdout, text)
		answer, err := ask(context.Background(), bufio.NewReader(os.Stdin), os.Stdout, question, "no")
		_ = os.WriteFile(os.Getenv(askedChild), []byte(answer), 0o600)
		if err != nil {
			t.Fatal(err)
		}
		return
	}
	const asked = question + " [no]: "
	for _, c := range []struct{ to, line, shows string }{
		{"a pipe that shows it", `"$0" "$@" 2>&1 | tee "$LOG"`, "What it changes.\r\n"},
		{"a pipe that hides it", `"$0" "$@" 2>&1 | cat > "$LOG"`, ""},
		{"a file", `exec "$0" "$@" > "$LOG" 2>&1`, ""},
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
			stands := func(shown string) bool {
				return strings.Contains(shown, c.shows) && strings.HasSuffix(shown, asked)
			}
			seen := make(chan string, 1)
			go func() {
				shown, buf := "", make([]byte, 4096)
				for !stands(shown) {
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
				if !stands(shown) {
					t.Errorf("the terminal shows %q, want %q and then the question last", shown, c.shows)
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
