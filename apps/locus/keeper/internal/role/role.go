// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package role is `cyfr-locus role NAME`: a role's process, which the
// keeper starts in a space of its own (package serve) with its channel on
// fd 3 and its own LOCUS_<NAME>_ environment, and which holds the role's
// key, its listener on its port and its client of the keeper (package
// keeperclient). Only the runtime role is served here yet, and it answers
// nothing on its listener: no deployment starts a role this way.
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
	"fmt"
	"io"
	stdlog "log"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"

	"github.com/cyfr/locus/keeper/internal/keeperclient"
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

// Usage is the role subcommand's usage line.
const Usage = "cyfr-locus role runtime"

// ReadyLine is the line a role prints on its standard output once its
// listener listens: the role's name and the address it took, its port
// last.
func ReadyLine(name string, addr net.Addr) string {
	return "[Locus] " + name + " ready on " + addr.String()
}

// A Service is a role's own work: given its settings, its keeper client
// and its log, the handler its listener serves. It runs the owners it needs
// on goroutines of its own; none of them is recovered.
type Service func(Settings, *keeperclient.Client, *Log) (http.Handler, error)

// services are the roles this binary serves: the runtime alone, which
// answers nothing yet.
var services = map[string]Service{
	"runtime": func(Settings, *keeperclient.Client, *Log) (http.Handler, error) {
		return http.NotFoundHandler(), nil
	},
}

// Main is `cyfr-locus role NAME`.
func Main(args []string) int {
	if len(args) != 1 || services[args[0]] == nil {
		fmt.Fprintln(os.Stderr, "usage: "+Usage)
		return ExitUsage
	}
	return run(args[0], os.Environ(), os.Stdout, os.Stderr, services[args[0]])
}

// run boots the role name with the service its work is, from environ, and
// serves until what holds its state fails, answering its exit code.
func run(name string, environ []string, stdout, stderr io.Writer, service Service) int {
	fatal := func(code int, message string) int {
		fmt.Fprintln(stderr, FatalPrefix+message)
		return code
	}
	settings, err := Runtime(environ)
	if err != nil {
		return fatal(ExitConfig, err.Error())
	}
	log := NewLog(stderr, settings.LogLevel, settings.LogFormat)
	if !keeperclient.Inherited() {
		return fatal(ExitConfig, "a Locus role runs only under cyfr-locus, which starts it with its channel on fd 3 (KEEPER_CHANNEL); fd 3 is not that channel. Start it through `cyfr-locus serve`.")
	}
	client, err := keeperclient.Open(settings.AttachDir, log)
	if err != nil {
		return fatal(ExitStart, "the "+name+" role's keeper client: "+err.Error())
	}
	address := net.JoinHostPort(settings.Bind, strconv.Itoa(settings.Port))
	ln, err := net.Listen("tcp", address)
	if err != nil {
		return fatal(ExitStart, fmt.Sprintf("the %s role cannot listen on %s: %v", name, address, err))
	}
	handler, err := service(settings, client, log)
	if err != nil {
		_ = ln.Close()
		return fatal(ExitStart, "the "+name+" role's service: "+err.Error())
	}
	fmt.Fprintln(stdout, ReadyLine(name, ln.Addr()))
	return serveUntil(name, ln, handler, client, log)
}

// serveUntil serves handler on ln until the role's keeper channel is lost
// or its listener fails, says which, and answers ExitLost.
func serveUntil(name string, ln net.Listener, handler http.Handler, client *keeperclient.Client, log *Log) int {
	served := make(chan error, 1)
	go func() { served <- Serve(ln, handler, log) }()
	select {
	case <-client.Lost():
		log.Error("the keeper's channel is lost (%v); the %s role ends, and every spawn it held with it", client.Cause(), name)
	case err := <-served:
		log.Error("the %s role's listener failed (%v); the role ends", name, err)
	}
	return ExitLost
}

// Serve serves handler on ln until ln fails, and answers why. A handler's
// panic fails its own request, its connection closed, recovered by
// net/http and logged as one error line of log's.
func Serve(ln net.Listener, handler http.Handler, log *Log) error {
	srv := &http.Server{Handler: handler, ErrorLog: stdlog.New(errorLines{log}, "", 0)}
	return srv.Serve(ln)
}

// errorLines writes net/http's lines to the role's log, each one line.
type errorLines struct{ log *Log }

func (e errorLines) Write(p []byte) (int, error) {
	e.log.Error("%s", strings.TrimSuffix(string(p), "\n"))
	return len(p), nil
}
