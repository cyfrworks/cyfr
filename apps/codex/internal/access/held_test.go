// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// A start that fails while this computer already holds another CYFR's
// stack, running or stopped, says so, naming that CYFR's folder when its
// containers name it and else its project: Docker is asked what holds the
// networks the compose file fixes the subnets of, whatever words its error
// had. Only a project holding every one of them, by the same compose name
// on the same subnets, is a CYFR's: another project on one of those
// ranges (a photo service), one holding part of them, and this stack's
// own networks are none, and the start keeps its own sentence.
func TestAStartBesideAnotherCYFRSaysThisComputerHasOne(t *testing.T) {
	network := func(project, name, subnet string) string {
		return fmt.Sprintf(`{"Labels":{%q:%q,%q:%q},"IPAM":{"Config":[{"Subnet":%q}]}}`, labelProject, project, labelNetwork, name, subnet)
	}
	stack := func(project string) []string {
		var all []string
		for _, n := range fixedNetworks {
			all = append(all, network(project, n[0], n[1]))
		}
		return all
	}
	start := func(t *testing.T, networks []string, folders map[string]string) string {
		h := newHome(t)
		h.fake.hook = func(_ context.Context, c *fakeCall) *fakeAnswer {
			a := c.Args
			switch {
			case a[0] == "compose" && slices.Contains(a, "up"):
				return &fakeAnswer{Code: 1, Stderr: "Error response from daemon: it did not go\n"}
			case a[0] == "network" && a[1] == "ls":
				ids := ""
				for i := range networks {
					ids += fmt.Sprintf("n%d\n", i)
				}
				return &fakeAnswer{Stdout: ids}
			case a[0] == "network" && a[1] == "inspect":
				out := ""
				for _, n := range networks {
					out += strings.ReplaceAll(n, "OWN", h.fake.st.Project) + "\n"
				}
				return &fakeAnswer{Stdout: out}
			case a[0] == "ps" && slices.Contains(a, workingDirFormat):
				for project, folder := range folders {
					project = strings.ReplaceAll(project, "OWN", h.fake.st.Project)
					folder = strings.ReplaceAll(folder, "SELF", h.dir)
					if slices.Contains(a, "label="+labelProject+"="+project) {
						return &fakeAnswer{Stdout: folder + "\n"}
					}
				}
			}
			return nil
		}
		_, err := h.e.Start(bg, "up")
		if err == nil {
			t.Fatal("the start beside it succeeded")
		}
		return err.Error()
	}
	alone := start(t, nil, nil)
	if strings.Contains(alone, "already") || !strings.HasPrefix(alone, "cyfr up: the stack did not start: ") {
		t.Fatalf("with no other CYFR the start says %q", alone)
	}
	photos := map[string]string{"photos": "/home/ada/photos"}
	for _, c := range []struct {
		name, want string
		networks   []string
		folders    map[string]string
	}{
		{"a CYFR running, its folder named", "cyfr up: the stack did not start: this computer already has a CYFR, in /home/ada/cyfr, and one computer holds one CYFR. A cyfr command acts on that CYFR with CYFR_FOLDER set to /home/ada/cyfr",
			append(stack("OWN"), stack("cyfr-old")...), map[string]string{"cyfr-old": "/home/ada/cyfr"}},
		{"a CYFR running after OWN in sort order", "cyfr up: the stack did not start: this computer already has a CYFR, in /home/ada/old, and one computer holds one CYFR. A cyfr command acts on that CYFR with CYFR_FOLDER set to /home/ada/old",
			append(stack("OWN"), stack("zz-old")...), map[string]string{"OWN": "SELF", "zz-old": "/home/ada/old"}},
		{"another CYFR with the same project name", "cyfr up: the stack did not start: this computer already has a CYFR, in /home/ada/home, and one computer holds one CYFR. A cyfr command acts on that CYFR with CYFR_FOLDER set to /home/ada/home",
			stack("OWN"), map[string]string{"OWN": "/home/ada/home"}},
		{"a CYFR stopped, Docker's name for it said", "cyfr up: the stack did not start: this computer already has a CYFR, stopped, which Docker names cyfr-old after its folder, and one computer holds one CYFR. A cyfr command acts on that CYFR with CYFR_FOLDER set to that folder's full path",
			stack("cyfr-old"), nil},
		{"a photo service on one of its ranges", alone, []string{network("photos", "default", fixedNetworks[1][1])}, photos},
		{"a project holding part of them", alone, []string{network("photos", fixedNetworks[0][0], fixedNetworks[0][1])}, photos},
		{"this stack's own networks", alone, stack("OWN"), nil},
	} {
		t.Run(c.name, func(t *testing.T) {
			if got := start(t, c.networks, c.folders); got != c.want {
				t.Errorf("the start says %q, want %q", got, c.want)
			}
		})
	}
}

// A second folder with the same Compose project name must be refused before
// compose up or unselected-container removal touches the first folder's stack,
// even though compose up itself would succeed by taking over its containers.
func TestStartRefusesSameProjectNameInAnotherFolderBeforeTouchingContainers(t *testing.T) {
	network := func(project, name, subnet string) string {
		return fmt.Sprintf(`{"Labels":{%q:%q,%q:%q},"IPAM":{"Config":[{"Subnet":%q}]}}`, labelProject, project, labelNetwork, name, subnet)
	}
	stack := func(project string) []string {
		var all []string
		for _, n := range fixedNetworks {
			all = append(all, network(project, n[0], n[1]))
		}
		return all
	}
	t.Run("another CYFR with the same project name", func(t *testing.T) {
		h := newHome(t)
		h.fake.st.Containers["home-caddy-1"] = &fakeContainer{Name: "home-caddy-1", Service: "caddy", State: "running", Dir: "/home/ada/home"}
		nets := stack(h.fake.st.Project)
		h.fake.hook = func(_ context.Context, c *fakeCall) *fakeAnswer {
			switch a := c.Args; {
			case a[0] == "network" && a[1] == "ls":
				return &fakeAnswer{Stdout: "n0\nn1\n"}
			case a[0] == "network" && a[1] == "inspect":
				return &fakeAnswer{Stdout: strings.Join(nets, "\n") + "\n"}
			case a[0] == "ps" && slices.Contains(a, workingDirFormat):
				return &fakeAnswer{Stdout: "\n/home/ada/home\n"}
			}
			return nil
		}
		_, err := h.e.Start(bg, "up")
		want := "cyfr up: the stack did not start: this computer already has a CYFR, in /home/ada/home, and one computer holds one CYFR. A cyfr command acts on that CYFR with CYFR_FOLDER set to /home/ada/home"
		if err == nil || err.Error() != want {
			t.Fatalf("Start answered %v, want %q", err, want)
		}
		for _, c := range h.fake.calls() {
			if c.Args[0] == "stop" || c.Args[0] == "rm" || (c.Args[0] == "compose" && slices.Contains(c.Args, "up")) {
				t.Errorf("a refused start ran %s", c)
			}
		}
		if h.fake.st.Containers["home-caddy-1"] == nil || h.fake.st.Containers["home-caddy-1"].State != "running" {
			t.Errorf("the other CYFR's container was touched: %+v", h.fake.st.Containers["home-caddy-1"])
		}
	})

	t.Run("another Compose project of the same name without CYFR subnets", func(t *testing.T) {
		h := newHome(t)
		h.fake.st.Containers["home-web-1"] = &fakeContainer{Name: "home-web-1", Service: "web", State: "running", Dir: "/opt/home"}
		_, err := h.e.Start(bg, "up")
		want := "cyfr up: the stack did not start: Docker already holds a Compose project named home, in /opt/home, which shares this folder's project name; use a folder with another name"
		if err == nil || err.Error() != want {
			t.Fatalf("Start answered %v, want %q", err, want)
		}
		for _, c := range h.fake.calls() {
			if c.Args[0] == "stop" || c.Args[0] == "rm" || (c.Args[0] == "compose" && slices.Contains(c.Args, "up")) {
				t.Errorf("a refused start ran %s", c)
			}
		}
	})

	t.Run("Docker fails when asked which folder owns the project", func(t *testing.T) {
		h := newHome(t)
		nets := stack(h.fake.st.Project)
		h.fake.hook = func(_ context.Context, c *fakeCall) *fakeAnswer {
			switch a := c.Args; {
			case a[0] == "network" && a[1] == "ls":
				return &fakeAnswer{Stdout: "n0\nn1\n"}
			case a[0] == "network" && a[1] == "inspect":
				return &fakeAnswer{Stdout: strings.Join(nets, "\n") + "\n"}
			case a[0] == "ps" && slices.Contains(a, workingDirFormat):
				return &fakeAnswer{Code: 1, Stderr: "permission denied\n"}
			}
			return nil
		}
		_, err := h.e.Start(bg, "up")
		want := "cyfr up: the stack did not start: Docker could not be asked whether this computer holds another CYFR (permission denied)"
		if err == nil || err.Error() != want {
			t.Fatalf("Start answered %v, want %q", err, want)
		}
		for _, c := range h.fake.calls() {
			if c.Args[0] == "compose" && slices.Contains(c.Args, "up") {
				t.Errorf("a failed check still ran %s", c)
			}
		}
	})

	t.Run("this folder's own running CYFR, including through a symlink", func(t *testing.T) {
		h := newHome(t)
		linked := filepath.Join(t.TempDir(), "home")
		if err := os.Symlink(h.dir, linked); err != nil {
			linked = h.dir
		}
		nets := stack(h.fake.st.Project)
		for _, workingDir := range []string{h.dir, linked} {
			h.fake.hook = func(_ context.Context, c *fakeCall) *fakeAnswer {
				switch a := c.Args; {
				case a[0] == "network" && a[1] == "ls":
					return &fakeAnswer{Stdout: "n0\nn1\n"}
				case a[0] == "network" && a[1] == "inspect":
					return &fakeAnswer{Stdout: strings.Join(nets, "\n") + "\n"}
				case a[0] == "ps" && slices.Contains(a, workingDirFormat):
					return &fakeAnswer{Stdout: workingDir + "\n"}
				}
				return nil
			}
			if rc, err := h.e.Start(bg, "up"); err != nil || rc.Outcome != "ok" {
				t.Fatalf("Start with working_dir %q answered %+v, %v", workingDir, rc, err)
			}
		}
	})
}

// Containers whose working directory is another folder with the same Compose
// project name are neither reported as this folder's nor stopped by cyfr down.
func TestObserveAndStopIgnoreAnotherFoldersContainersOfTheSameProject(t *testing.T) {
	h := newHome(t)
	h.fake.st.Containers["home-cyfrd-1"] = &fakeContainer{Name: "home-cyfrd-1", Service: CyfrService, State: "running", Dir: "/home/ada/home"}
	cs, err := h.e.Containers(bg)
	if err != nil || len(cs) != 0 {
		t.Fatalf("Containers answered %+v, %v; want none", cs, err)
	}
	mark := len(h.fake.calls())
	if rc, err := h.e.Stop(bg, "down", true); err != nil || rc.Outcome != "ok" {
		t.Fatalf("Stop answered %+v, %v", rc, err)
	}
	for _, c := range h.fake.calls()[mark:] {
		if c.Args[0] == "stop" || c.Args[0] == "rm" || (c.Args[0] == "compose" && slices.Contains(c.Args, "stop")) {
			t.Errorf("Stop touched another folder's container: %s", c)
		}
	}
	if ct := h.fake.st.Containers["home-cyfrd-1"]; ct == nil || ct.State != "running" {
		t.Errorf("the other folder's container changed: %+v", ct)
	}
}
