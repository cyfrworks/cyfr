// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package role is `cyfr-locus role NAME`: a role's process, which the
// keeper starts in a space of its own (package serve) with its channel on
// fd 3 and its own LOCUS_<NAME>_ environment, and which holds the role's
// key, its listener on its port and its client of the keeper (package
// keeperclient). Only the runtime role is served here, its service the
// runtime package's; no deployment starts a role this way yet.
//
// The test build (the directlaunch tag) boots `cyfr-locus role runtime
// --runner PATH` without the keeper's channel: its keeper is the direct
// launcher (runtime.DirectLauncher), which runs the runner program at PATH
// as plain children of the role (D13), and its standard input stands for
// the keeper's channel: the role ends when it ends, so the role and its
// runners end with whatever started them. The shipped binary has neither
// the flag nor the launcher, and never reads its standard input.
//
// A role's boot reads its settings (Runtime), checks that fd 3 is the
// keeper's channel, opens its keeper client and attach socket, listens,
// and prints its ready line (ReadyLine) on its standard output, whatever
// its log's level. A refused boot prints one line beginning FatalPrefix,
// which Codex reads, and ends: ExitConfig for a setting or a channel that
// is not the keeper's, ExitStart for an attach socket or a listener that
// cannot be opened.
//
// Once ready the role ends at the first failure of what holds its state,
// with ExitLost: its keeper channel lost, or its listener failing. The
// keeper then retires every spawn the role held and starts it again alone,
// so the keeper's restart is the only restart and a role always starts with
// nothing to reconcile. A handler's panic is recovered by net/http, which
// fails that request alone and closes its connection, logged as one error
// line; a panic anywhere else, the keeper client and the owners a service
// runs among them, is not recovered, and ends the process.
package role

import (
	"context"
	"fmt"
	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/listener"
	"io"
	stdlog "log"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/cyfr/locus/keeper/internal/runtime"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
)

// Exit codes of a role's process.
const (
	// ExitUsage: no role named, or one this binary does not serve.
	ExitUsage = 64
	// ExitLost: the keeper's channel was lost, or the role's listener
	// failed, once the role was ready.
	ExitLost = 70
	// ExitStart: the role's attach socket, listener or service could not
	// be opened.
	ExitStart = 71
	// ExitConfig: a setting was refused, or fd 3 is not the keeper's
	// channel.
	ExitConfig = 78
)

// FatalPrefix begins the one line a refused boot prints on standard error.
const FatalPrefix = "[Locus] FATAL: "

// ReadyLine is the line a role prints on its standard output once its
// listener listens: the role's name and the address it took, its port
// last.
func ReadyLine(name string, addr net.Addr) string {
	return "[Locus] " + name + " ready on " + addr.String()
}

// A Service is a role's own work: given the role's context, which lasts as
// long as the role, its settings, its keeper and its log, the handler its
// listener serves. It runs the owners it needs on goroutines of its own;
// none of them is recovered.
type Service func(context.Context, Settings, runtime.Keeper, *Log) (http.Handler, error)

// services are the roles this binary serves: the runtime alone.
var services = map[string]Service{"runtime": runtimeService}

// keeperOf is a role's keeper as its process holds it: what its service
// asks of it, the channel whose loss ends the role and why it was lost,
// and what ends with the role.
type keeperOf struct {
	keeper runtime.Keeper
	lost   <-chan struct{}
	cause  func() error
	close  func()
}

// Main is `cyfr-locus role NAME`, and in the test build `cyfr-locus role
// runtime --runner PATH`.
func Main(args []string) int {
	if len(args) < 1 || services[args[0]] == nil || !keeperArgs(args[1:]) {
		fmt.Fprintln(os.Stderr, "usage: "+Usage)
		return ExitUsage
	}
	return run(args[0], args[1:], os.Environ(), os.Stdin, os.Stdout, os.Stderr, services[args[0]])
}

// run boots the role name with the service its work is, from environ and
// what follows its name, and serves until what holds its state fails,
// answering its exit code. Only the test build's keeper reads stdin.
func run(name string, args, environ []string, stdin io.Reader, stdout, stderr io.Writer, service Service) int {
	fatal := func(code int, message string) int {
		fmt.Fprintln(stderr, FatalPrefix+message)
		return code
	}
	settings, err := Runtime(environ)
	if err != nil {
		return fatal(ExitConfig, err.Error())
	}
	log := NewLog(stderr, settings.LogLevel, settings.LogFormat)
	k, code, message := openKeeper(name, args, settings, log, stdin)
	if code != 0 {
		return fatal(code, message)
	}
	defer k.close()
	address := net.JoinHostPort(settings.Bind, strconv.Itoa(settings.Port))
	ln, err := net.Listen("tcp", address)
	if err != nil {
		return fatal(ExitStart, fmt.Sprintf("the %s role cannot listen on %s: %v", name, address, err))
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	handler, err := service(ctx, settings, k.keeper, log)
	if err != nil {
		_ = ln.Close()
		return fatal(ExitStart, "the "+name+" role's service: "+err.Error())
	}
	fmt.Fprintln(stdout, ReadyLine(name, ln.Addr()))
	return serveUntil(name, ln, handler, k, log)
}

// serveUntil serves handler on ln until the role's keeper channel is lost
// or its listener fails, says which, and answers ExitLost.
func serveUntil(name string, ln net.Listener, handler http.Handler, k keeperOf, log *Log) int {
	served := make(chan error, 1)
	go func() { served <- Serve(ln, handler, log) }()
	select {
	case <-k.lost:
		log.Error("the keeper's channel is lost (%v); the %s role ends, and every spawn it held with it", k.cause(), name)
	case err := <-served:
		log.Error("the %s role's listener failed (%v); the role ends", name, err)
	}
	return ExitLost
}

// Serve serves handler on ln until ln fails, and answers why, as the
// runtime's listener is served (runtime.NewServer). A handler's panic
// fails its own request, its connection closed, recovered by net/http and
// logged as one error line of log's.
func Serve(ln net.Listener, handler http.Handler, log *Log) error {
	return listener.NewServer(handler, stdlog.New(errorLines{log}, "", 0)).Serve(ln)
}

// runtimeService is the runtime role's service (package runtime): its
// credentials from its settings, a boot of its own, its pool's runners in
// the keeper's runner pool, and the answering count's bound.
func runtimeService(ctx context.Context, s Settings, k runtime.Keeper, log *Log) (http.Handler, error) {
	c, err := runtime.NewCredentials(s.ServiceID, s.ServiceKey, s.HostURL)
	if err != nil {
		return nil, err
	}
	ms := func(n int) time.Duration { return time.Duration(n) * time.Millisecond }
	svc, err := runtime.StartService(ctx, runtime.ServiceOptions{
		Credentials: c, Boot: runtime.NewBoot(), Keeper: k, Host: runtime.NewHostClient(),
		Count:   count.New(int64(locusroles.Runtime.Memory.Answering)),
		IdleTTL: ms(s.IdleTTLMs), WatchdogGrace: ms(s.WatchdogGraceMs), ReleaseGraceMs: int64(s.ReleaseGraceMs),
		Nonces: NewNonces(workerauth.WindowMs), Log: log,
	})
	if err != nil {
		return nil, err
	}
	return svc.Handler(), nil
}

// errorLines writes net/http's lines to the role's log, each one line.
type errorLines struct{ log *Log }

func (e errorLines) Write(p []byte) (int, error) {
	e.log.Error("%s", strings.TrimSuffix(string(p), "\n"))
	return len(p), nil
}
