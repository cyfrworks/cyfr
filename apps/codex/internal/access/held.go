// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"gopkg.in/yaml.v3"
)

// labelNetwork is on every network compose makes.
const labelNetwork = "com.docker.compose.network"

// HeldBy answers, for compose, the content of the compose file the first
// run lays down in dir for the project named project (empty when none is set
// yet), that this computer already holds another CYFR's stack, or "" when
// Docker shows none. The first run asks it before it writes anything, so a
// second CYFR on this computer is refused with nothing written. It asks Docker
// about the machine and needs dir not to exist yet: no call runs in it. A
// Docker that cannot be asked is its error, never an answer of none. A compose
// file that does not read fixes nothing, and answers "".
func HeldBy(ctx context.Context, dir, project string, compose []byte) (string, error) {
	var c struct {
		Networks networks `yaml:"networks"`
	}
	if yaml.Unmarshal(compose, &c) != nil {
		return "", nil
	}
	// An engine with no folder for docker's working directory: its calls run
	// in cyfr's own working directory and hold no lock.
	e := &Engine{project: project}
	e.docker = newSystemDocker(e)
	if held, err := e.heldBy(ctx, c.Networks); err != nil || held != "" {
		return held, err
	}
	if e.project != "" && dir != "" {
		return e.runningElsewhereIn(ctx, dir)
	}
	return "", nil
}

// heldBy answers that this computer already holds another CYFR's stack,
// running or stopped, naming its folder and how a cyfr command acts on it
// (CYFR_FOLDER), or "" when Docker shows none. The compose file fixes
// some of its networks' subnets (and its container names), so one computer
// holds one CYFR, and cyfr down keeps those networks (doStop). Only a
// CYFR's stack has every one of them: a project is taken for one only
// where Docker holds, under a project other than e's, each network c fixes
// a subnet for, by the same compose name and on the same subnets. A
// network that merely holds an address range c fixes is no CYFR. A call
// that fails is the error, with Docker's own words, never an answer of
// none.
func (e *Engine) heldBy(ctx context.Context, c networks) (string, error) {
	fixed := map[string][]string{}
	for name, n := range c {
		for _, p := range n.Ipam.Config {
			if _, s, err := net.ParseCIDR(p.Subnet); err == nil {
				fixed[name] = append(fixed[name], s.String())
			}
		}
	}
	if len(fixed) == 0 {
		return "", nil
	}
	res, err := e.docker.Run(ctx, Call{Args: []string{"network", "ls", "-q", "--filter", "label=" + labelNetwork}, Deadline: probeDeadline})
	if err != nil {
		return "", unasked(res, err)
	}
	ids := strings.Fields(string(res.Stdout))
	if len(ids) == 0 {
		return "", nil
	}
	res, err = e.docker.Run(ctx, Call{Args: append([]string{"network", "inspect", "--format", "{{json .}}"}, ids...), Deadline: probeDeadline})
	if err != nil {
		return "", unasked(res, err)
	}
	// Each other project's networks by compose name, with their subnets.
	held := map[string]map[string][]string{}
	for _, line := range strings.Split(string(res.Stdout), "\n") {
		var n struct {
			Labels map[string]string
			IPAM   struct{ Config []struct{ Subnet string } }
		}
		if json.Unmarshal([]byte(line), &n) != nil {
			continue
		}
		project, name := n.Labels[labelProject], n.Labels[labelNetwork]
		if project == "" || project == e.project || name == "" {
			continue
		}
		if held[project] == nil {
			held[project] = map[string][]string{}
		}
		for _, p := range n.IPAM.Config {
			if _, s, err := net.ParseCIDR(p.Subnet); err == nil {
				held[project][name] = append(held[project][name], s.String())
			}
		}
	}
	var other []string
	for project, networks := range held {
		cyfr := true
		for name, subnets := range fixed {
			for _, s := range subnets {
				cyfr = cyfr && slices.Contains(networks[name], s)
			}
		}
		if cyfr {
			other = append(other, project)
		}
	}
	if len(other) == 0 {
		return "", nil
	}
	slices.Sort(other)
	// A container left names the folder; with none, Docker knows it only by
	// its Compose project name.
	res, err = e.docker.Run(ctx, Call{Args: []string{"ps", "-a", "--no-trunc", "--filter", "label=" + labelProject + "=" + other[0],
		"--format", `{{.Label "` + labelWorkingDir + `"}}`}, Deadline: probeDeadline})
	if dir, _, _ := strings.Cut(strings.TrimSpace(string(res.Stdout)), "\n"); err == nil && dir != "" {
		return heldElsewhere(dir), nil
	}
	return "this computer already has a CYFR, stopped, which Docker names " + other[0] + ", and one computer holds one CYFR. A cyfr command acts on that CYFR with CYFR_FOLDER set to that folder's full path", nil
}

// heldElsewhere is the one-CYFR-per-computer refusal when another CYFR's
// folder is known.
func heldElsewhere(dir string) string {
	return "this computer already has a CYFR, in " + dir + ", and one computer holds one CYFR. A cyfr command acts on that CYFR with CYFR_FOLDER set to " + dir
}

// runningElsewhere reports whether a running container of e.project was
// started from another folder than e.dir (for example, a copy of the folder
// sharing .env's COMPOSE_PROJECT_NAME). Checked on start alone so a moved
// stopped folder starts cleanly and cyfr down always stops its project.
func (e *Engine) runningElsewhere(ctx context.Context) (string, error) {
	return e.runningElsewhereIn(ctx, e.dir)
}

func (e *Engine) runningElsewhereIn(ctx context.Context, dir string) (string, error) {
	cs, err := e.observe(ctx)
	if err != nil {
		return "", err
	}
	for _, c := range cs {
		if running(c.State) && c.workingDir != "" && !sameFolder(dir, c.workingDir) {
			return heldElsewhere(c.workingDir), nil
		}
	}
	return "", nil
}

// sameFolder reports whether a and b refer to the same directory.
func sameFolder(a, b string) bool {
	if a == "" || b == "" {
		return false
	}
	ia, ea := os.Stat(a)
	ib, eb := os.Stat(b)
	if ea == nil && eb == nil {
		return os.SameFile(ia, ib)
	}
	if ra, err := filepath.EvalSymlinks(a); err == nil {
		a = ra
	}
	if rb, err := filepath.EvalSymlinks(b); err == nil {
		b = rb
	}
	return filepath.Clean(a) == filepath.Clean(b)
}

// unasked is a docker call of heldBy's that failed: Docker could not be
// asked, in its own words where it gave some. The calls carry nothing
// secret, so their output is said.
func unasked(res Result, err error) error {
	why := strings.Join(strings.Fields(string(res.Stderr)), " ")
	if why == "" {
		why = err.Error()
	}
	return fmt.Errorf("Docker could not be asked whether this computer holds another CYFR (%s)", why)
}
