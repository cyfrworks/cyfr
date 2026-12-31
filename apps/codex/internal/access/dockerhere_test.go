// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"context"
	"errors"
	"testing"
)

// answering is a docker that answers each command its one text.
type answering struct {
	answers map[string]string
	calls   [][]string
}

func (d *answering) Run(_ context.Context, c Call) (Result, error) {
	d.calls = append(d.calls, c.Args)
	return Result{Stdout: []byte(d.answers[c.Args[0]])}, nil
}

// failing is a docker whose every command ends as res and err say.
type failing struct {
	res Result
	err error
}

func (d failing) Run(context.Context, Call) (Result, error) { return d.res, d.err }

// A failure says what was seen of it: that Docker answered nothing only
// where it did not.
func TestADockerFailureSaysWhatWasSeen(t *testing.T) {
	ended, end := context.WithCancel(t.Context())
	end()
	for _, tc := range []struct {
		name string
		ctx  context.Context
		d    failing
		says string
	}{
		{"an exit", t.Context(), failing{Result{ExitCode: 1}, &CallError{ExitCode: 1}}, "failed with exit status 1"},
		{"an exit and no error", t.Context(), failing{Result{ExitCode: 1}, nil}, "failed with exit status 1"},
		{"its deadline", t.Context(), failing{Result{ExitCode: 124}, &CallError{ExitCode: 124, Deadline: true}}, "was ended before it answered"},
		{"the caller's end", ended, failing{Result{ExitCode: -1}, &CallError{ExitCode: -1}}, "was ended before it answered"},
		{"not run", t.Context(), failing{Result{ExitCode: -1}, errors.New("no docker here")}, "gave no answer: no docker here"},
	} {
		if _, err := DockerIsHere(tc.ctx, tc.d); err == nil || err.Error() != "docker context "+tc.says {
			t.Errorf("%s: context said %v", tc.name, err)
		}
	}
}

// Only a Docker reached through a socket or a pipe runs its containers on
// this computer.
func TestDockerIsHereOnlyThroughASocketOrAPipe(t *testing.T) {
	for endpoint, want := range map[string]bool{
		"unix:///var/run/docker.sock":               true,
		"npipe:////./pipe/dockerDesktopLinuxEngine": true,
		"tcp://192.0.2.1:2375":                      false,
		"tcp://127.0.0.1:2375":                      false,
		"ssh://ada@box":                             false,
		"":                                          false,
	} {
		got, err := DockerIsHere(t.Context(), &answering{answers: map[string]string{"context": endpoint + "\n"}})
		if err != nil || got != want {
			t.Errorf("%q: %v, %v", endpoint, got, err)
		}
	}
}

// Docker's own list of what it confines containers by says whether SELinux is
// among them.
func TestConfinesBySELinuxIsDockersOwnWord(t *testing.T) {
	for options, want := range map[string]bool{
		`["name=seccomp,profile=builtin","name=selinux","name=cgroupns"]`: true,
		`["name=selinux,x=y"]`: true,
		`["name=apparmor","name=seccomp,profile=builtin","name=cgroupns"]`: false,
		`["name=selinuxless"]`: false,
		`null`:                 false,
	} {
		got, err := ConfinesBySELinux(t.Context(), &answering{answers: map[string]string{"info": options + "\n"}})
		if err != nil || got != want {
			t.Errorf("%s: %v, %v", options, got, err)
		}
	}
	if _, err := ConfinesBySELinux(t.Context(), &answering{answers: map[string]string{"info": "WARNING: none"}}); err == nil {
		t.Error("an answer that is not its JSON was read")
	}
	if _, err := ConfinesBySELinux(t.Context(), failing{Result{ExitCode: 1}, &CallError{ExitCode: 1}}); err == nil {
		t.Error("a docker that failed answered")
	}
}
