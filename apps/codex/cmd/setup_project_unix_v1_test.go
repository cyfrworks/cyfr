// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build unix && !cyfr_v2

package cmd

import (
	"context"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/account/accounttest"
)

// Where this process cannot reach Docker itself, older than the docker
// group or without Docker Desktop's docker on its PATH, a folder is still
// set up, opened by the app and its first person sent with the setup
// token of that folder: every reading of Docker is setup's work's.
func TestAFirstPersonWhereOnlySetupsWorkReachesDocker(t *testing.T) {
	for name, only := range map[string]func(p workProject){
		"older than the docker group": func(p workProject) {
			machine.groups = func(_ context.Context, account string) []string {
				if account == "" {
					return nil
				}
				return []string{dockerGroup}
			}
			// Docker is on sg's PATH alone.
			p.t.Setenv("PATH", p.tools)
			sgProgram = p.sgStandIn("PATH='" + p.fake + "':\"$PATH\"\nexport PATH\n" + sgBecomes)
		},
		"without Docker Desktop's docker on PATH": func(p workProject) {
			machine.system = func() string { return "darwin" }
			p.t.Setenv("PATH", p.tools)
			dockerDesktop = func(string) (string, string) { return "", p.fake }
		},
	} {
		t.Run(name, func(t *testing.T) {
			p := newWorkProject(t)
			cyfr, accounts := newListening(t, http.NotFoundHandler()), accounttest.NewTLS(t)
			home := testPrivateAt + strconv.Itoa(cyfr.port)
			var lines []string
			for _, line := range strings.Split(readShippedTemplate(t), "\n") {
				if !strings.HasPrefix(line, "CYFR_PORT=") && !strings.HasPrefix(line, directoryVar+"=") && !strings.HasPrefix(line, "CYFR_LINK_") {
					lines = append(lines, line)
				}
			}
			// The tunnel key the template carries is kept, so the CYFR set
			// up here is at the private address home names.
			lines = append(lines, "CYFR_PORT="+strconv.Itoa(cyfr.port), directoryVar+"="+accounts.URL(), "CYFR_LINK_KEY="+testLinkKey, strings.TrimSuffix(testLinkLine, "\n"), "")
			if err := os.WriteFile(filepath.Join(p.project, ".env.example"), []byte(strings.Join(lines, "\n")), 0o644); err != nil {
				t.Fatal(err)
			}
			only(p)
			if found, err := exec.LookPath("docker"); err == nil {
				t.Fatalf("this process reaches docker at %s itself", found)
			}
			if _, err := p.run(t.Context(), p.project); err != nil {
				t.Fatal(err)
			}
			p.publishing(p.project, cyfr.port, logNotSetUp)
			cyfr.admitting, cyfr.holds = home, accounts
			a := newLocalApp(t, p.project, accounts)
			token, _ := parseEnvFile(readEnv(t, p.project)).value(setupTokenVar)
			a.opens(home, home)
			admission, _ := helloOf(t, cyfr)["admission"].(map[string]any)
			if token == "" || admission["setup"] != token {
				t.Fatalf("the first hello carries no token of that folder's")
			}
		})
	}
}

// saysOpen has the docker of setup's work answer for the CYFR it started.
func (p workProject) saysOpen() {}
