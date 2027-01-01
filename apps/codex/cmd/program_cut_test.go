// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"testing"
	"time"
)

// replacesItselfBy has this binary, run as a cyfr of its own, put the file it names
// in its place, as cyfr update does, or with the word "says" do nothing and end.
const replacesItselfBy = "CYFR_TEST_REPLACES_ITSELF_BY"

func runReplacesItself() int {
	by := os.Getenv(replacesItselfBy)
	if by == "says" {
		return 0
	}
	self, err := os.Executable()
	if err != nil {
		return 3
	}
	binary, err := os.ReadFile(by)
	if err != nil {
		return 4
	}
	fmt.Println("begins")
	if err := replaceExecutable(self, binary); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 5
	}
	return 0
}

// A cyfr that is killed while it replaces itself, at any moment, is the old one or
// the new one, whole, and starts. What it leaves beside goes with the next update.
func TestAProgramThatIsCutOffAsItReplacesItselfStillStarts(t *testing.T) {
	dir := t.TempDir()
	it, err := os.ReadFile(os.Args[0])
	if err != nil {
		t.Fatal(err)
	}
	// Two that run alike and differ in their last byte.
	both := [2][]byte{append(bytes.Clone(it), 1), append(bytes.Clone(it), 2)}
	var next [2]string
	for n, binary := range both {
		next[n] = filepath.Join(dir, fmt.Sprintf("next-%d", n))
		if err := os.WriteFile(next[n], binary, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	folder := filepath.Join(dir, "bin")
	self := filepath.Join(folder, "cyfr")
	if runtime.GOOS == "windows" {
		self += ".exe"
	}
	if err := os.Mkdir(folder, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(self, both[0], 0o755); err != nil {
		t.Fatal(err)
	}
	// which is the one that is there, where it is whole.
	which := func() int {
		t.Helper()
		there, err := os.ReadFile(self)
		if err != nil {
			t.Fatalf("there is no program any more: %v", err)
		}
		for n, binary := range both {
			if bytes.Equal(there, binary) {
				return n
			}
		}
		t.Fatalf("what is there is neither the one nor the other: %d bytes", len(there))
		return 0
	}
	replaces := func(by string) *exec.Cmd {
		run := exec.Command(self)
		run.Env = append(os.Environ(), replacesItselfBy+"="+by)
		return run
	}
	begin := func(by string) *exec.Cmd {
		t.Helper()
		run := replaces(by)
		run.Stderr = os.Stderr
		said, err := run.StdoutPipe()
		if err == nil {
			err = run.Start()
		}
		if err != nil {
			t.Fatal(err)
		}
		if _, err := said.Read(make([]byte, 6)); err != nil {
			t.Fatalf("it did not begin: %v", err)
		}
		return run
	}

	// How long one takes that is let be.
	began := time.Now()
	if err := begin(next[1]).Wait(); err != nil {
		t.Fatal(err)
	}
	took := time.Since(began)
	if which() != 1 {
		t.Fatal("it did not replace itself")
	}
	seen := [2]int{}
	const cuts = 30
	// Every second cut is somewhere in all of that. The others look for the moment
	// when it takes its place, however slow this machine is: later after one that
	// was too early and earlier after one that was too late, by half as much where
	// the last two fell on both sides of it, and by more where they did not.
	seeks, by, last := took/2, took/4, 0
	for cut := range cuts {
		was := which()
		run := begin(next[1-was])
		wait := took * time.Duration(cut) / cuts
		if cut%2 == 1 {
			wait = seeks
		}
		time.Sleep(wait)
		run.Process.Kill()
		run.Wait()
		side := 1
		if which() == was {
			side = 0
		}
		seen[side]++
		if cut%2 == 1 {
			if by /= 2; side == last {
				by *= 3
			}
			if last = side; side == 0 {
				seeks += by
			} else {
				seeks = max(0, seeks-by)
			}
		}
		if out, err := replaces("says").CombinedOutput(); err != nil {
			t.Fatalf("after cut %d it does not start: %v\n%s", cut, err, out)
		}
	}
	t.Logf("of %d cuts within %v, %d left the old one and %d the new one", cuts, took, seen[0], seen[1])
	if seen[0] == 0 || seen[1] == 0 {
		t.Errorf("the cuts fell on one side alone: %v", seen)
	}
	if err := begin(next[1-which()]).Wait(); err != nil {
		t.Fatal(err)
	}
	want := 1
	if runtime.GOOS == "windows" {
		// The one that ran has its second name until the next update.
		want = 2
	}
	if left, _ := os.ReadDir(folder); len(left) != want {
		t.Errorf("beside the program is more than there was to be: %v", left)
	}
}

// Somebody reads the program that is there, or the one that was just written, as a virus
// scanner does both: it is replaced once they are done. Windows refuses it until then.
func TestAProgramThatIsReadIsReplacedOnceItIsFree(t *testing.T) {
	for _, which := range []string{"the one that is there", "the one that was written"} {
		t.Run(which, func(t *testing.T) {
			folder := t.TempDir()
			self := filepath.Join(folder, "cyfr.exe")
			if err := os.WriteFile(self, []byte("old"), 0o755); err != nil {
				t.Fatal(err)
			}
			// Long enough to write that it is seen before it takes its place.
			binary := bytes.Repeat([]byte("new"), 20<<20)
			of := func() string { return self }
			if which != "the one that is there" {
				of = func() string {
					if written, _ := filepath.Glob(filepath.Join(folder, ".cyfr.exe.update-*")); len(written) > 0 {
						return written[0]
					}
					return ""
				}
			}
			const long = time.Second
			began := time.Now()
			read := make(chan bool)
			go func() {
				var reads *os.File
				for ; reads == nil && time.Since(began) < time.Minute; time.Sleep(time.Millisecond) {
					reads, _ = os.Open(of())
				}
				time.Sleep(long)
				read <- reads.Close() == nil
			}()
			if err := replaceExecutable(self, binary); err != nil {
				t.Error(err)
			}
			took := time.Since(began)
			if !<-read {
				t.Fatal("nobody read it")
			}
			if runtime.GOOS == "windows" && took < long {
				t.Errorf("Windows replaced it after %v, while it was read", took)
			}
			if there, err := os.ReadFile(self); err != nil || !bytes.Equal(there, binary) {
				t.Errorf("there are %d bytes (%v)", len(there), err)
			}
		})
	}
}
