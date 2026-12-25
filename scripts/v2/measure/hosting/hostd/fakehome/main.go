// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// fakehome stands in for both programs of a home, so that what starts them
// is tested without them. It holds its caller to the hand-off:
//
//	cyfrd serve --description fd:3
//	cyfr-teller --dir DIR --socket SOCKET --home-uid UID
//
// As cyfrd it exits 78 unless its environment is empty, its description
// closed and whole, its folder its own and private, its descriptor 4
// /dev/null and no pipe or socket beside them given it. It answers every request with
// what it is and what it was sent, as JSON; /hold answers after a while, and
// an upgrade is taken and echoed. A file named `fault` in its folder has it
// misbehave: silent (it is never ready), crash (it exits 70 as it says it is
// ready, reached by nobody), deaf (it does not drain), garbled (it says what
// is no status), mute (it closes its status pipe once ready, and stays), heir
// (a child it leaves behind, whose pid is in the file `heir`, holds the
// status pipe open) or orphan (the same, and it exits 70 before it is ready).
//
// As the teller it exits 78 unless its folder is its own and private, and
// takes connections from the home's user alone. A file named `idle` in its
// folder has it end, once, as one that was idle does.
package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

const (
	refused = 78
	retry   = 75
	fault   = 70
	// How long the teller is waited for.
	tellerWithin = 5 * time.Second
	// How long /hold takes.
	hold = 300 * time.Millisecond
	// How long what a home left behind stays, if nobody ends it.
	linger = 30 * time.Second
)

type description struct {
	Version   int    `json:"version"`
	HomeID    string `json:"home_id"`
	Folder    string `json:"folder"`
	Teller    string `json:"teller"`
	Directory string `json:"directory"`
	Prism     string `json:"prism"`
	StatusFD  int    `json:"status_fd"`
	Listeners struct {
		Home struct {
			Socket string   `json:"socket"`
			Hosts  []string `json:"hosts"`
		} `json:"home"`
	} `json:"listeners"`
}

func exit(code int, why ...any) {
	fmt.Fprintln(os.Stderr, append([]any{"fakehome:"}, why...)...)
	os.Exit(code)
}

// own refuses a folder that is another user's or that another could read.
func own(folder string) {
	var stat syscall.Stat_t
	if err := syscall.Lstat(folder, &stat); err != nil {
		exit(refused, folder, err)
	}
	if stat.Uid != uint32(os.Geteuid()) || stat.Mode != syscall.S_IFDIR|0o700 {
		exit(refused, folder, "is not its own and private")
	}
}

// listen makes the socket, for its user and its group.
func listen(path string) net.Listener {
	syscall.Umask(0o117)
	listener, err := net.Listen("unix", path)
	if err != nil {
		exit(fault, err)
	}
	return listener
}

// given refuses a pipe or a socket beside descriptors 3 to 5, which would be
// another home's, a 4 that is not /dev/null, and a pipe that is another
// user's, which cyfrd could not open. What else is open by now is Go's own.
func given() {
	for fd := 6; fd < 256; fd++ {
		to, err := os.Readlink(fmt.Sprintf("/proc/self/fd/%d", fd))
		if err == nil && (strings.HasPrefix(to, "pipe:") || strings.HasPrefix(to, "socket:")) {
			exit(refused, "descriptor", fd, "is not its to hold:", to)
		}
	}
	var stat, null syscall.Stat_t
	if syscall.Fstat(4, &stat) != nil || syscall.Stat(os.DevNull, &null) != nil || stat.Rdev != null.Rdev || stat.Mode&syscall.S_IFMT != syscall.S_IFCHR {
		exit(refused, "descriptor 4 is not", os.DevNull)
	}
	for _, fd := range []int{3, 5} {
		var pipe syscall.Stat_t
		if syscall.Fstat(fd, &pipe) != nil || pipe.Uid != uint32(os.Geteuid()) {
			exit(refused, "descriptor", fd, "is another user's")
		}
	}
}

func described() description {
	var d description
	pipe := os.NewFile(3, "description")
	text, err := io.ReadAll(pipe)
	pipe.Close()
	if err != nil {
		exit(refused, err)
	}
	read := json.NewDecoder(bytes.NewReader(text))
	read.DisallowUnknownFields()
	if err := read.Decode(&d); err != nil {
		exit(refused, "the description:", err)
	}
	if read.More() || d.Version != 1 || len(d.HomeID) != 16 || !strings.HasPrefix(d.Directory, "https://") || d.StatusFD != 5 || len(d.Listeners.Home.Hosts) != 1 {
		exit(refused, "the description is not one:", string(text))
	}
	return d
}

// unread closes gone once nobody reads the pipe any more.
func unread(pipe *os.File, gone chan<- struct{}) {
	type pollfd struct {
		fd              int32
		events, revents int16
	}
	fds := [1]pollfd{{fd: int32(pipe.Fd())}}
	for {
		n, _, _ := syscall.Syscall6(syscall.SYS_PPOLL, uintptr(unsafe.Pointer(&fds)), 1, 0, 0, 0, 0)
		if n == 1 {
			close(gone)
			return
		}
	}
}

func home() {
	if len(os.Environ()) > 0 {
		exit(refused, "its environment is not empty")
	}
	given()
	d := described()
	own(d.Folder)
	status := os.NewFile(uintptr(d.StatusFD), "status")
	say := func(line any) {
		text, _ := json.Marshal(line)
		_, _ = status.Write(append(text, '\n'))
	}
	planted, _ := os.ReadFile(filepath.Join(d.Folder, "fault"))

	for began := time.Now(); ; time.Sleep(time.Millisecond) {
		teller, err := net.Dial("unix", d.Teller)
		if err == nil {
			teller.Close()
			break
		}
		if time.Since(began) > tellerWithin {
			exit(retry, "no teller:", err)
		}
	}
	// Its generation, one more than the last opening's.
	counter := filepath.Join(d.Folder, "generation")
	last, _ := os.ReadFile(counter)
	generation, _ := strconv.Atoi(string(last))
	generation++
	if err := os.WriteFile(counter, []byte(strconv.Itoa(generation)), 0o600); err != nil {
		exit(fault, err)
	}
	activation := "act_" + rand.Text()

	listener := listen(d.Listeners.Home.Socket)
	server := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Upgrade") != "" {
			w.Header().Set("Connection", "Upgrade")
			w.Header().Set("Upgrade", r.Header.Get("Upgrade"))
			w.WriteHeader(http.StatusSwitchingProtocols)
			if conn, buffered, err := http.NewResponseController(w).Hijack(); err == nil {
				defer conn.Close()
				_, _ = io.Copy(conn, buffered)
			}
			return
		}
		if r.URL.Path == "/hold" {
			time.Sleep(hold)
		}
		body, _ := io.ReadAll(r.Body)
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"home_id": d.HomeID, "activation": activation, "generation": generation, "uid": os.Getuid(),
			"host": r.Host, "uri": r.RequestURI, "header": r.Header, "body": string(body),
		})
	})}

	stop, gone := make(chan os.Signal, 1), make(chan struct{})
	signal.Notify(stop, syscall.SIGTERM)
	// The kernel keeps what is polled open, whoever closes it: a pipe that is
	// to be closed is not polled.
	if string(planted) != "mute" {
		go unread(status, gone)
	}
	go func() { _ = server.Serve(listener) }()
	ready := func() { say(map[string]string{"t": "ready", "activation": activation}) }
	switch string(planted) {
	case "silent":
	case "garbled":
		_, _ = status.WriteString("ready\n")
	case "crash":
		listener.Close()
		ready()
		os.Exit(fault)
	case "mute":
		ready()
		status.Close()
	case "heir", "orphan":
		heir := exec.Command("/proc/self/exe", "linger")
		heir.ExtraFiles = []*os.File{status}
		if err := heir.Start(); err != nil {
			exit(fault, err)
		}
		if err := os.WriteFile(filepath.Join(d.Folder, "heir"), []byte(strconv.Itoa(heir.Process.Pid)), 0o600); err != nil {
			exit(fault, err)
		}
		if string(planted) == "orphan" {
			os.Exit(fault)
		}
		ready()
	default:
		ready()
	}
	switch string(planted) {
	case "deaf":
		<-gone
	case "mute":
		<-stop
	default:
		select {
		case <-stop:
		case <-gone:
		}
	}
	if err := server.Shutdown(context.Background()); err != nil {
		exit(fault, err)
	}
	say(map[string]any{"t": "exit", "generation": generation})
}

func teller(args []string) {
	if len(args) != 6 || args[0] != "--dir" || args[2] != "--socket" || args[4] != "--home-uid" || len(os.Environ()) > 0 {
		exit(refused, "it was not started as a teller is")
	}
	own(args[1])
	// One an earlier teller left, that was killed.
	if err := os.Remove(args[3]); err != nil && !errors.Is(err, os.ErrNotExist) {
		exit(fault, err)
	}
	listener := listen(args[3])
	if os.Remove(filepath.Join(args[1], "idle")) == nil {
		listener.Close()
		return
	}
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGTERM)
	go func() {
		<-stop
		listener.Close()
	}()
	for {
		conn, err := listener.Accept()
		if err != nil {
			return
		}
		raw, _ := conn.(*net.UnixConn).SyscallConn()
		_ = raw.Control(func(fd uintptr) {
			peer, err := syscall.GetsockoptUcred(int(fd), syscall.SOL_SOCKET, syscall.SO_PEERCRED)
			if err != nil || strconv.Itoa(int(peer.Uid)) != args[5] {
				fmt.Fprintln(os.Stderr, "fakehome: a stranger asked the teller:", peer, err)
			}
		})
		conn.Close()
	}
}

func main() {
	args := os.Args[1:]
	if len(args) == 3 && args[0] == "serve" && args[1] == "--description" && args[2] == "fd:3" {
		home()
		return
	}
	if len(args) == 1 && args[0] == "linger" {
		time.Sleep(linger)
		return
	}
	teller(args)
}
