// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package locustest is a container engine for a test, which keeps what it is
// asked to make in memory and runs nothing.
package locustest

import (
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
)

// Engine is one that listens at Socket.
type Engine struct {
	Socket string
	// Volumes is the folder that has a folder for each volume, by its name, which a
	// test makes where something is to be in one.
	Volumes string

	mu  sync.Mutex
	did []string
	// networks and volumes are by name, and containers by id.
	networks, volumes map[string]json.RawMessage
	containers        map[string]*Container
	made              int
	// fails is what it does not do, and how often, by its method and path.
	fails map[string]int
	hangs chan struct{}
	// unwell is how often a container says it is starting before it is
	// healthy.
	unwell int
	ends   func(name string)
}

// Container is one that it was asked to make.
type Container struct {
	Name, State string
	As          map[string]any
	asked       int
}

// Profiles is a folder of what this checkout holds a real Locus by, as an
// image's release has it.
func Profiles(t testing.TB) string {
	t.Helper()
	_, here, _, _ := runtime.Caller(0)
	folder := t.TempDir()
	for name, from := range map[string]string{
		"guard.json": "apps/locus/keeper/seccomp/container.json", "keeper.json": "apps/locus/keeper/seccomp/keeper.json",
		"apparmor-profile": "apps/codex/internal/apparmor/name",
	} {
		text, err := os.ReadFile(filepath.Join(filepath.Dir(here), "../../../..", from))
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(folder, name), text, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	return folder
}

// New is an engine that is there as long as the test.
func New(t testing.TB) *Engine {
	t.Helper()
	e := &Engine{
		Socket: filepath.Join(t.TempDir(), "engine.sock"), Volumes: "/var/lib/volumes", networks: map[string]json.RawMessage{}, volumes: map[string]json.RawMessage{},
		containers: map[string]*Container{}, fails: map[string]int{},
	}
	listener, err := net.Listen("unix", e.Socket)
	if err != nil {
		t.Fatal(err)
	}
	server := http.Server{Handler: e}
	go func() { _ = server.Serve(listener) }()
	t.Cleanup(func() {
		e.Hang(false)
		server.Close()
	})
	return e
}

// Fail has it not do so many of what is asked by the method and a path that
// begins so.
func (e *Engine) Fail(what string, times int) {
	e.mu.Lock()
	defer e.mu.Unlock()
	e.fails[what] = times
}

// Hang has it answer nobody, or everybody again.
func (e *Engine) Hang(hangs bool) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.hangs != nil {
		close(e.hangs)
		e.hangs = nil
	}
	if hangs {
		e.hangs = make(chan struct{})
	}
}

// Unwell has every container be unhealthy so many times it is asked.
func (e *Engine) Unwell(times int) {
	e.mu.Lock()
	defer e.mu.Unlock()
	e.unwell = times
}

// Ends has ends be called for each container that is stopped, by its name, before
// it has stopped: as what runs in it does something yet.
func (e *Engine) Ends(ends func(name string)) {
	e.mu.Lock()
	defer e.mu.Unlock()
	e.ends = ends
}

// Exit has every container end.
func (e *Engine) Exit() {
	e.mu.Lock()
	defer e.mu.Unlock()
	for _, one := range e.containers {
		one.State = "exited"
	}
}

// Did is what it has done since it was asked last, but for what it only
// answered.
func (e *Engine) Did() []string {
	e.mu.Lock()
	defer e.mu.Unlock()
	did := e.did
	e.did = nil
	return did
}

// Containers are those there are, by name.
func (e *Engine) Containers() map[string]Container {
	e.mu.Lock()
	defer e.mu.Unlock()
	all := map[string]Container{}
	for id, one := range e.containers {
		one.As["ID"] = id
		all[one.Name] = *one
	}
	return all
}

// Kept is how many networks and volumes there are.
func (e *Engine) Kept() (networks, volumes int) {
	e.mu.Lock()
	defer e.mu.Unlock()
	return len(e.networks), len(e.volumes)
}

func (e *Engine) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	e.mu.Lock()
	if hangs := e.hangs; hangs != nil {
		e.mu.Unlock()
		select {
		case <-hangs:
		case <-r.Context().Done():
			return
		}
		e.mu.Lock()
	}
	defer e.mu.Unlock()
	says := func(status int, body any) {
		w.WriteHeader(status)
		_ = json.NewEncoder(w).Encode(body)
	}
	refuses := func(status int, why string) { says(status, map[string]string{"message": why}) }
	path := strings.TrimPrefix(r.URL.Path, "/v1.48")
	what := r.Method + " " + path
	for begins, times := range e.fails {
		if strings.HasPrefix(what, begins) && times > 0 {
			e.fails[begins]--
			refuses(http.StatusInternalServerError, "it does not work")
			return
		}
	}
	var asked struct{ Name string }
	var body json.RawMessage
	if r.Method == http.MethodPost {
		_ = json.NewDecoder(r.Body).Decode(&body)
		_ = json.Unmarshal(body, &asked)
	}
	kind, rest, _ := strings.Cut(strings.TrimPrefix(path, "/"), "/")
	made := map[string]map[string]json.RawMessage{"networks": e.networks, "volumes": e.volumes}[kind]
	one, does, _ := strings.Cut(rest, "/")
	switch {
	case made != nil && what == "POST /"+kind+"/create":
		if made[asked.Name] != nil && kind == "networks" {
			refuses(http.StatusConflict, asked.Name+" is there already")
			return
		}
		made[asked.Name] = body
		e.did = append(e.did, "make "+asked.Name)
		says(http.StatusCreated, map[string]string{"Name": asked.Name})
	case made != nil && made[one] == nil:
		refuses(http.StatusNotFound, "there is no "+one)
	case made != nil && r.Method == http.MethodDelete:
		delete(made, one)
		e.did = append(e.did, "remove "+one)
		w.WriteHeader(http.StatusNoContent)
	case made != nil:
		says(http.StatusOK, map[string]string{"Mountpoint": filepath.Join(e.Volumes, one)})
	case what == "GET /containers/json":
		var filters struct{ Label []string }
		_ = json.Unmarshal([]byte(r.URL.Query().Get("filters")), &filters)
		all := []any{}
		for id, one := range e.containers {
			for name, value := range one.As["Labels"].(map[string]any) {
				if len(filters.Label) == 1 && filters.Label[0] == name+"="+value.(string) {
					all = append(all, map[string]any{"Id": id, "Names": []string{"/" + one.Name}, "State": one.State, "Image": one.As["Image"]})
				}
			}
		}
		says(http.StatusOK, all)
	case what == "POST /containers/create":
		name := r.URL.Query().Get("name")
		for _, one := range e.containers {
			if one.Name == name {
				refuses(http.StatusConflict, name+" is there already")
				return
			}
		}
		// Who joins another's network finds it healthy, or is started too soon.
		var as struct{ HostConfig struct{ NetworkMode string } }
		_ = json.Unmarshal(body, &as)
		if id, joins := strings.CutPrefix(as.HostConfig.NetworkMode, "container:"); joins {
			if one := e.containers[id]; one == nil || one.State != "running" || one.asked <= e.unwell {
				refuses(http.StatusConflict, id+" is not healthy")
				return
			}
		}
		e.made++
		id := fmt.Sprintf("%s-%d", name, e.made)
		made := &Container{Name: name, State: "created"}
		_ = json.Unmarshal(body, &made.As)
		e.containers[id] = made
		e.did = append(e.did, "make "+name)
		says(http.StatusCreated, map[string]string{"Id": id})
	case kind == "containers" && e.containers[one] == nil:
		refuses(http.StatusNotFound, "there is no "+one)
	case kind == "containers" && does == "start":
		e.containers[one].State = "running"
		e.did = append(e.did, "start "+e.containers[one].Name)
		w.WriteHeader(http.StatusNoContent)
	case kind == "containers" && does == "stop":
		if e.ends != nil && e.containers[one].State == "running" {
			e.ends(e.containers[one].Name)
		}
		e.did = append(e.did, "stop "+e.containers[one].Name+" "+r.URL.Query().Get("t"))
		status := map[bool]int{true: http.StatusNoContent, false: http.StatusNotModified}[e.containers[one].State == "running"]
		e.containers[one].State = "exited"
		w.WriteHeader(status)
	case kind == "containers" && does == "json":
		e.containers[one].asked++
		status := "healthy"
		if e.containers[one].asked <= e.unwell {
			status = "starting"
		}
		says(http.StatusOK, map[string]any{"State": map[string]any{"Running": true, "Health": map[string]string{"Status": status}}})
	case kind == "containers" && r.Method == http.MethodDelete:
		e.did = append(e.did, "remove "+e.containers[one].Name)
		delete(e.containers, one)
		w.WriteHeader(http.StatusNoContent)
	default:
		refuses(http.StatusBadRequest, "nobody asks for "+what)
	}
}
