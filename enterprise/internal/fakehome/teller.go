// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package fakehome

import (
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"os/signal"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfrworks/cyfr/enterprise/internal/homesock"
)

// Teller is what the fake teller says it is to a home that connects.
type Teller struct {
	PID, UID, GID int
	// Starts is how often there was one of this home's.
	Starts int64
	// Keyring is what its one secret is known by, and Floor the last generation
	// that asked it for anything.
	Keyring string
	Floor   int64
	// Identities is where it was told to read who the home's Locus is.
	Identities string
	// Status is its /proc/self/status, by name.
	Status map[string]string
}

// The exits cyfr-teller has: a configuration somebody has to change, and
// anything else.
const (
	tellerRefused = 78
	tellerFailed  = 1
)

// aloneFor is how long it is there, about, once whoever started it is gone:
// it is idle then, as its home is.
const aloneFor = 500 * time.Millisecond

// teller is the fake teller from its start to its end. A file `fault` in its
// folder has it misbehave, each time, or once where the text begins with
// `once `:
//
//	end CODE WORDS  it says so, and ends before it listens
//	stays MS CODE   it ends after so long by itself
//	deaf            it does not end when it is told to
//	cold            nor by itself, as one that has read no key
func teller() (code int, err error) {
	args, identities := os.Args[1:], ""
	if len(args) == 8 && args[6] == "--locus-identities" && filepath.IsAbs(args[7]) {
		args, identities = args[:6], args[7]
	}
	if len(args) != 6 || !slices.Equal([]string{args[0], args[2], args[4]}, []string{"--dir", "--socket", "--home-uid"}) {
		return tellerRefused, fmt.Errorf("it was started with %q", os.Args[1:])
	}
	folder, socket := args[1], args[3]
	home, err := strconv.Atoi(args[5])
	if err != nil {
		return tellerRefused, err
	}
	if len(os.Environ()) != 0 {
		return tellerRefused, fmt.Errorf("its environment is %q", os.Environ())
	}
	if err := errors.Join(nothingAfter(2), ownFolder(folder)); err != nil {
		return tellerRefused, err
	}
	// Where every home is of one user there is nobody to tell apart.
	if home == os.Geteuid() && home >= 20_000 {
		return tellerRefused, errors.New("it is of its home's own user")
	}
	held, err := locks(folder)
	if err != nil {
		return tellerFailed, err
	}
	defer held.Close()
	if err := serves(folder); err != nil {
		return tellerRefused, err
	}
	starts, err := counts(filepath.Join(folder, "starts"))
	if err != nil {
		return tellerFailed, err
	}
	if err := os.WriteFile(filepath.Join(folder, "pid"), []byte(strconv.Itoa(os.Getpid())), 0o600); err != nil {
		return tellerFailed, err
	}
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, unix.SIGTERM)
	alone := make(chan struct{})
	go func(alone chan struct{}) {
		for by := os.Getppid(); os.Getppid() == by; {
			time.Sleep(aloneFor)
		}
		close(alone)
	}(alone)
	ends := make(<-chan time.Time)
	switch words := strings.SplitN(planted(filepath.Join(folder, "fault")), " ", 3); words[0] {
	case "end":
		code, _ := strconv.Atoi(words[1])
		return code, errors.New(strings.Join(words[2:], ""))
	case "stays":
		wait, _ := strconv.Atoi(words[1])
		code, _ = strconv.Atoi(words[2])
		ends = time.After(time.Duration(wait) * time.Millisecond)
	case "deaf":
		signal.Ignore(unix.SIGTERM)
	case "cold":
		alone = nil
	}
	if err := os.Remove(socket); err != nil && !os.IsNotExist(err) {
		return tellerFailed, err
	}
	// Its home's group may connect.
	syscall.Umask(0o117)
	listener, err := net.Listen("unix", socket)
	if err != nil {
		return tellerFailed, err
	}
	defer listener.Close()
	is := Teller{PID: os.Getpid(), UID: os.Getuid(), GID: os.Getgid(), Starts: starts, Keyring: Keyring(folder), Identities: identities, Status: status()}
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			if user, err := homesock.Peer(conn); err == nil && user == home {
				var generation int64
				_ = conn.SetReadDeadline(time.Now().Add(saysWithin))
				if json.NewDecoder(conn).Decode(&generation) == nil {
					_ = raises(folder, generation)
				}
				is.Floor = floorOf(folder)
				_ = json.NewEncoder(conn).Encode(is)
			}
			_ = conn.Close()
		}
	}()
	select {
	case <-stop:
		return 0, nil
	case <-alone:
		return 0, nil
	case <-ends:
		return code, nil
	}
}

// saysWithin is how long whoever connects has to say which generation it is of.
const saysWithin = 5 * time.Second

// asks is what the teller at the socket says it is, once it is there, to a home of
// the generation, or 0 for one that only asks.
func asks(socket string, generation int64, within time.Duration) (is *Teller, err error) {
	for until := time.Now().Add(within); ; time.Sleep(5 * time.Millisecond) {
		conn, dialed := net.Dial("unix", socket)
		if err = dialed; err == nil {
			if err = json.NewEncoder(conn).Encode(generation); err == nil {
				err = json.NewDecoder(conn).Decode(&is)
			}
			_ = conn.Close()
		}
		if err == nil || time.Now().After(until) {
			return is, err
		}
	}
}
