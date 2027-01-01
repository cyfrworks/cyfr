// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/tailscale/tailcat"
	"tailscale.com/tailcfg"
	"tailscale.com/types/key"

	"github.com/cyfr/codex/internal/link"
)

type closing struct{ io.Writer }

func (closing) Close() error { return nil }

func runs(args []string, env map[string]string, in string) (code int, out, said string) {
	var o, e bytes.Buffer
	code = run(args, func(name string) string { return env[name] }, io.NopCloser(strings.NewReader(in)), closing{&o}, &e)
	return code, o.String(), e.String()
}

// It takes no argument, starts where tailcat would print the link's address
// not at all, and is over with an input that says nothing.
func TestHowItStarts(t *testing.T) {
	if code, out, said := runs([]string{"cyfr://link/1/x"}, nil, ""); code != 2 || out != "" || !strings.Contains(said, "takes no argument") || strings.Contains(said, "link/1") {
		t.Errorf("with an argument: %d, %q, %q", code, out, said)
	}
	if code, out, said := runs(nil, map[string]string{"TS_DEBUG_ADDR": "true"}, "{}\n"); code != 2 || out != "" || !strings.Contains(said, "TS_DEBUG_ADDR is set") {
		t.Errorf("with the address printed: %d, %q, %q", code, out, said)
	}
	if code, out, said := runs(nil, nil, "{}\n"); code != 2 || out != `{"refused":"link"}`+"\n" || said == "" {
		t.Errorf("told nothing: %d, %q, %q", code, out, said)
	}
	if code, out, said := runs(nil, nil, ""); code != 0 || out+said != "" {
		t.Errorf("with no input: %d, %q, %q", code, out, said)
	}
}

// built is the program as a package has it.
func built(t *testing.T) string {
	t.Helper()
	folder, err := exec.Command("go", "list", "-m", "-f", "{{.Dir}}", "github.com/tailscale/tailcat").Output()
	if err != nil {
		t.Fatal(err)
	}
	tags, err := os.ReadFile(filepath.Join(strings.TrimSpace(string(folder)), "build-tags.txt"))
	if err != nil {
		t.Fatal(err)
	}
	program := filepath.Join(t.TempDir(), "cyfr-dial")
	if out, err := exec.Command("go", "build", "-tags", strings.TrimSpace(string(tags)), "-o", program, ".").CombinedOutput(); err != nil {
		t.Fatalf("%v: %s", err, out)
	}
	// What a package has of tailscale.com neither asks a router for a port nor
	// looks for a network's sign-in page, and has no code that sends a log.
	has, err := exec.Command("go", "version", "-m", program).Output()
	if err != nil || !strings.Contains(string(has), "ts_omit_logtail") {
		t.Fatalf("it is not built with tailcat's tags: %v", err)
	}
	list, err := exec.Command("go", "list", "-deps", "-tags", strings.TrimSpace(string(tags)), ".").Output()
	if err != nil {
		t.Fatal(err)
	}
	for _, not := range []string{"tailscale.com/net/portmapper", "tailscale.com/net/captivedetection", "tailscale.com/clientupdate"} {
		if slices.Contains(strings.Fields(string(list)), not) {
			t.Errorf("it has %s", not)
		}
	}
	return program
}

// The program says where the link leads, goes nowhere before it is asked to,
// and is over with its input.
func TestTheProgram(t *testing.T) {
	server := key.NewNode()
	ci := tailcat.ConnInfo{
		ServerPublic: tailcat.NodePublic{NodePublic: server.Public()}, ServerDiscoPublic: tailcat.DiscoPublicForNode(server),
		PresharedKey: tailcat.NewPresharedKey(),
		Region: []*tailcfg.DERPRegion{{RegionID: 1, Nodes: []*tailcfg.DERPNode{{
			Name: "a", RegionID: 1, HostName: "relay.example", IPv4: "192.0.2.1",
		}}}},
	}
	l := link.Link{Port: 4000, Tailcat: ci.Addr(), Home: link.HomeKey{7}}
	it := exec.Command(built(t))
	it.Env = []string{}
	var said bytes.Buffer
	it.Stderr = &said
	in, err := it.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	out, err := it.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := it.Start(); err != nil {
		t.Fatal(err)
	}
	defer it.Process.Kill()
	line, _ := json.Marshal(map[string]string{"key": strings.Repeat("5e", 32), "link": l.String()})
	in.Write(append(line, '\n'))
	told, err := bufio.NewReader(out).ReadBytes('\n')
	if err != nil {
		t.Fatalf("%v: %s", err, said.String())
	}
	var leads struct{ Home, Server string }
	if err := json.Unmarshal(told, &leads); err != nil || leads.Home != l.Home.Address(4000) || leads.Server != l.Public().String() {
		t.Errorf("it said %s, %v", told, err)
	}
	ended := make(chan error, 1)
	in.Close()
	go func() { ended <- it.Wait() }()
	select {
	case err := <-ended:
		if err != nil || said.Len() != 0 {
			t.Errorf("it ended with %v and said %q", err, said.String())
		}
	case <-time.After(10 * time.Second):
		t.Error("it outlived its input")
	}
}
