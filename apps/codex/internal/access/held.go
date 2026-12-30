// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"path/filepath"
	"slices"
	"strings"

	"gopkg.in/yaml.v3"
)

// labelNetwork is on every network compose makes.
const labelNetwork = "com.docker.compose.network"

// HeldBy answers, for compose, the content of the compose file that the
// folder dir is to have, that this computer already holds another CYFR's
// stack, or "" when Docker shows none; and refuses a folder that is a copy of
// another's (look). The first run, and a restore into a folder that holds no
// CYFR, ask it before they write anything, so a second CYFR on this computer
// is refused with nothing written. It asks Docker about the machine and changes
// nothing: the folder may not exist yet, and no call runs in it. A Docker that
// cannot be asked is its error, never an answer of none. A compose file that
// does not read fixes nothing, and answers "".
func HeldBy(ctx context.Context, dir string, compose []byte) (string, error) {
	var c struct {
		Networks networks `yaml:"networks"`
	}
	if yaml.Unmarshal(compose, &c) != nil {
		return "", nil
	}
	dir, err := filepath.Abs(dir)
	if err != nil {
		return "", err
	}
	// Its docker calls run in cyfr's own working directory and hold no lock.
	e := &Engine{dir: dir}
	e.docker = newSystemDocker(&Engine{})
	if err := e.look(ctx); err != nil {
		return "", NewRedactor(dir).Err(err)
	}
	return e.heldBy(ctx, c.Networks)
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
	// Its mark names the folder, or a container left where it has none yet.
	where, folder := "stopped, which Docker names "+other[0], "its folder's full path"
	of := "label=" + labelProject + "=" + other[0]
	at := ""
	if marks, err := e.marks(ctx, other[0]); err == nil && len(marks) > 0 {
		at = marks[0].folder
	} else if rows, err := e.labels(ctx, []string{labelWorkingDir}, "ps", "-a", "--no-trunc", "--filter", of); err == nil && len(rows) > 0 {
		at = rows[0][0]
	}
	if at != "" && e.isOwn(at) {
		return "Docker still holds a CYFR that was in this folder, as " + other[0] + ", and one computer holds one CYFR. If you moved that folder, a cyfr command acts on it with CYFR_FOLDER set to its new path. If you removed it, `docker compose -p " + other[0] + " down` takes away its containers and networks, and leaves its volumes", nil
	}
	if at != "" {
		where, folder = "in "+at, at
	}
	return "this computer already has a CYFR, " + where + ", and one computer holds one CYFR. A cyfr command acts on that CYFR with CYFR_FOLDER set to " + folder, nil
}

// unasked is a docker call of heldBy's that failed: Docker could not be
// asked, in its own words where it gave some. The calls carry nothing
// secret, so their output is said.
func unasked(res Result, err error) error {
	return fmt.Errorf("Docker could not be asked whether this computer holds another CYFR (%s)", dockerSaid(res, err))
}

// dockerSaid is why a docker call that carries nothing secret failed, in
// Docker's own words where it gave some.
func dockerSaid(res Result, err error) string {
	if said := strings.Join(strings.Fields(string(res.Stderr)), " "); said != "" {
		return said
	}
	return err.Error()
}
