// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"cmp"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"

	"gopkg.in/yaml.v3"
)

// labelNetwork is on every network compose makes, and workingDirFormat reads
// a container's Compose working directory label alone.
const (
	labelNetwork     = "com.docker.compose.network"
	workingDirFormat = `{{.Label "` + labelWorkingDir + `"}}`
)

// HeldBy answers, for compose, the content of the compose file the first
// run lays down in dir for the project named project, that this computer
// already holds another CYFR's stack, or "" when Docker shows none. The first
// run asks it before it writes anything, so a second CYFR on this computer is
// refused with nothing written, including one whose folder has the same base
// name and therefore the same Compose project name. It asks Docker about the
// machine and needs no folder on disk: dir may not exist yet, and no call runs
// in it. A Docker that cannot be asked is its error, never an answer of none.
// A compose file that does not read fixes nothing, and answers "".
func HeldBy(ctx context.Context, dir, project string, compose []byte) (string, error) {
	var c struct {
		Networks networks `yaml:"networks"`
	}
	if yaml.Unmarshal(compose, &c) != nil {
		return "", nil
	}
	// An engine with no folder: its docker calls run in cyfr's own working
	// directory and hold no lock.
	e := &Engine{project: cmp.Or(project, ProjectName(dir))}
	e.docker = newSystemDocker(e)
	return e.heldBy(ctx, dir, c.Networks, true)
}

// heldBy answers that this computer already holds another CYFR's stack,
// running or stopped, naming its folder and how a cyfr command acts on it
// (CYFR_FOLDER), or another Compose project sharing e's project name in a
// different folder, or "" when Docker shows none. The compose file fixes
// some of its networks' subnets, so one computer holds one CYFR, and cyfr
// down keeps those networks (doStop). Only a CYFR's stack has every one of
// them: a project is taken for one where Docker holds each network c fixes
// a subnet for, by the same compose name and on the same subnets. A project
// with e's own name belongs to e only when its containers name dir (or, after
// setup when firstRun is false, when it has no containers left after a stop);
// containers of e's project name in another folder are always refused so
// Compose cannot act on them. A network that merely holds an address range c
// fixes under another project name is no CYFR. A call that fails is the error,
// with Docker's own words, never an answer of none.
func (e *Engine) heldBy(ctx context.Context, dir string, c networks, firstRun bool) (string, error) {
	fixed := map[string][]string{}
	for name, n := range c {
		for _, p := range n.Ipam.Config {
			if _, s, err := net.ParseCIDR(p.Subnet); err == nil {
				fixed[name] = append(fixed[name], s.String())
			}
		}
	}
	checkedOwnProject := false
	if len(fixed) > 0 {
		res, err := e.docker.Run(ctx, Call{Args: []string{"network", "ls", "-q", "--filter", "label=" + labelNetwork}, Deadline: probeDeadline})
		if err != nil {
			return "", unasked(res, err)
		}
		if ids := strings.Fields(string(res.Stdout)); len(ids) > 0 {
			res, err = e.docker.Run(ctx, Call{Args: append([]string{"network", "inspect", "--format", "{{json .}}"}, ids...), Deadline: probeDeadline})
			if err != nil {
				return "", unasked(res, err)
			}
			// Each project's networks by compose name, with their subnets.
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
				if project == "" || name == "" {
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
			var matches []string
			for project, networks := range held {
				cyfr := true
				for name, subnets := range fixed {
					for _, s := range subnets {
						cyfr = cyfr && slices.Contains(networks[name], s)
					}
				}
				if cyfr {
					matches = append(matches, project)
				}
			}
			slices.Sort(matches)
			for _, project := range matches {
				if project != e.project {
					// A container left names the folder; with none, the project's
					// name is Docker's for the folder, its name lowercased and
					// stripped (ProjectName), which is not the folder's own.
					where, folder := "stopped, which Docker names "+project+" after its folder", "that folder's full path"
					if dirs, err := e.projectWorkingDirs(ctx, project); err == nil && len(dirs) > 0 {
						where, folder = "in "+dirs[0], dirs[0]
					}
					return heldMessage(where, folder), nil
				}
				checkedOwnProject = true
				otherDir, own, err := e.otherWorkingDir(ctx, project, dir)
				if err != nil {
					return "", err
				}
				if otherDir != "" {
					return heldMessage("in "+otherDir, otherDir), nil
				}
				if !own && firstRun {
					return heldMessage("stopped, which Docker names "+project+" after its folder", "that folder's full path"), nil
				}
			}
		}
	}
	if !checkedOwnProject && e.project != "" {
		otherDir, _, err := e.otherWorkingDir(ctx, e.project, dir)
		if err != nil {
			return "", err
		}
		if otherDir != "" {
			return "Docker already holds a Compose project named " + e.project + ", in " + otherDir + ", which shares this folder's project name; use a folder with another name", nil
		}
	}
	return "", nil
}

func heldMessage(where, folder string) string {
	return "this computer already has a CYFR, " + where + ", and one computer holds one CYFR. A cyfr command acts on that CYFR with CYFR_FOLDER set to " + folder
}

// projectWorkingDirs returns the sorted, deduplicated non-empty Compose
// working directories of all containers belonging to project.
func (e *Engine) projectWorkingDirs(ctx context.Context, project string) ([]string, error) {
	res, err := e.docker.Run(ctx, Call{Args: []string{"ps", "-a", "--no-trunc", "--filter", "label=" + labelProject + "=" + project,
		"--format", workingDirFormat}, Deadline: probeDeadline})
	if err != nil {
		return nil, unasked(res, err)
	}
	var dirs []string
	for line := range strings.SplitSeq(string(res.Stdout), "\n") {
		if w := strings.TrimSpace(line); w != "" {
			dirs = append(dirs, w)
		}
	}
	slices.Sort(dirs)
	return slices.Compact(dirs), nil
}

// otherWorkingDir inspects project's containers against dir: otherDir is the
// first working directory that is not dir, and own reports whether any
// container's working directory matches dir.
func (e *Engine) otherWorkingDir(ctx context.Context, project, dir string) (otherDir string, own bool, err error) {
	dirs, err := e.projectWorkingDirs(ctx, project)
	if err != nil {
		return "", false, err
	}
	for _, w := range dirs {
		if sameFolder(w, dir) {
			own = true
		} else if otherDir == "" {
			otherDir = w
		}
	}
	return otherDir, own, nil
}

// sameFolder reports whether a and b refer to the same directory: by
// os.SameFile when both exist on disk, never equal when only one can be
// stated, and by cleaned absolute path when neither exists on disk.
func sameFolder(a, b string) bool {
	if a == "" || b == "" {
		return false
	}
	if abs, err := filepath.Abs(a); err == nil {
		a = abs
	}
	if abs, err := filepath.Abs(b); err == nil {
		b = abs
	}
	ia, errA := os.Stat(a)
	ib, errB := os.Stat(b)
	if errA == nil && errB == nil {
		return os.SameFile(ia, ib)
	}
	if (errA == nil) != (errB == nil) {
		return false
	}
	a, b = filepath.Clean(a), filepath.Clean(b)
	if runtime.GOOS == "windows" {
		return strings.EqualFold(a, b)
	}
	return a == b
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
