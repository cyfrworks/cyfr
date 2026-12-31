// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package role is `cyfr-locus role NAME`: a role's process, which the
// keeper starts in a space of its own (package serve) with its channel on
// fd 3 and its own LOCUS_<NAME>_ environment, and which holds its listener on
// its port and its client of the keeper (package keeperclient). Whoever
// asks it is one of the homes, each by a key the keeper has for the role of that
// home (package homekeys). It proves who it is by what the keeper gives it as it
// starts: the runtime by the Locus's own key, and the builds and backends roles
// each by a key it draws, which the keeper certifies (package certified). The
// runtime, builds and backends
// roles are served here, their services the runtime, builds and backends
// packages'; each is a role entry of its own (roles): its settings' reader, its
// keeper and its service.
//
// The test build (the directlaunch tag) boots `cyfr-locus role runtime
// --runner PATH --locus DIR` and `cyfr-locus role builds --locus DIR` without
// the keeper's channel: its keeper is the role's direct launcher
// (runtime.DirectLauncher, which runs the runner program at PATH as plain
// children of the role, and builds.DirectLauncher, which runs each build as
// one, its home under the role's TMPDIR; each knows the homes by the Locus
// folder DIR; D13), and its standard input stands for the keeper's
// channel: the role ends when it ends, so the role ends with whatever
// started it. The shipped binary has neither the flag nor the launchers,
// and never reads its standard input.
//
// A role's boot reads its settings (Runtime, Builds, Backends), checks that fd 3 is the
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
// nothing to reconcile. A handler's panic is recovered, by net/http or by the
// runtime's homes, which fails that request alone, logged as one error line,
// but for the backends role's, whose handlers change its owners'
// state and end the role instead (package backends); a panic anywhere
// else, the keeper client and the owners a service runs among them, is not
// recovered, and ends the process, but for a backends session's own.
package role

import (
	"context"
	"fmt"
	"io"
	stdlog "log"
	"maps"
	"net"
	"net/http"
	"os"
	"regexp"
	"runtime/debug"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/cyfr/locus/keeper/internal/backends"
	"github.com/cyfr/locus/keeper/internal/builds"
	"github.com/cyfr/locus/keeper/internal/certified"
	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/homekeys"
	"github.com/cyfr/locus/keeper/internal/listener"
	"github.com/cyfr/locus/keeper/internal/runtime"
	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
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

// A role is one role this binary serves: the reader of its settings, and
// its service, which given the role's context, lasting as long as the
// role, its settings, its keeper and its log, answers what serves its
// listener until that fails. A service runs the owners it needs on
// goroutines of its own; none of them is recovered.
type role struct {
	settings func(environ []string) (roleSettings, error)
	service  func(context.Context, roleSettings, keeperOf, *Log) (serving, error)
}

// serving serves a listener until it fails, and answers why.
type serving func(net.Listener) error

// overTLS serves handler to whoever takes the role by the certificate that keeper
// makes of a key drawn here, which is renewed until ctx is over.
func overTLS(ctx context.Context, keeper certified.Keeper, handler http.Handler, log *Log) (serving, error) {
	own, err := certified.Draw(ctx, keeper, log)
	if err != nil {
		return nil, err
	}
	go own.Keep(ctx)
	return func(ln net.Listener) error { return server(handler, log).ServeTLS(ln, own.Config()) }, nil
}

// roleSettings are what every role's boot reads of its settings: its
// listener's address, its keeper's attach directory and its log's level
// and format.
type roleSettings interface {
	listen() (bind string, port int)
	attach() string
	logs() (level, format string)
}

func (s Settings) listen() (string, int)          { return s.Bind, s.Port }
func (s Settings) attach() string                 { return s.AttachDir }
func (s Settings) logs() (string, string)         { return s.LogLevel, s.LogFormat }
func (s BuildsSettings) listen() (string, int)    { return s.Bind, s.Port }
func (s BuildsSettings) attach() string           { return s.AttachDir }
func (s BuildsSettings) logs() (string, string)   { return s.LogLevel, s.LogFormat }
func (s BackendsSettings) listen() (string, int)  { return s.Bind, s.Port }
func (s BackendsSettings) attach() string         { return s.AttachDir }
func (s BackendsSettings) logs() (string, string) { return s.LogLevel, s.LogFormat }

// runtimeWork is the runtime role's service on its own settings and keeper.
type runtimeWork func(context.Context, Settings, runtime.Keeper, *Log) (serving, error)

// runtimeRole is the runtime role, its service work.
func runtimeRole(work runtimeWork) role {
	return role{
		settings: func(environ []string) (roleSettings, error) { return Runtime(environ) },
		service: func(ctx context.Context, s roleSettings, k keeperOf, log *Log) (serving, error) {
			return work(ctx, s.(Settings), k.runtime, log)
		},
	}
}

// roles are the roles this binary serves.
var roles = map[string]role{
	"runtime": runtimeRole(runtimeService),
	"builds": {
		settings: func(environ []string) (roleSettings, error) { return Builds(environ) },
		service:  buildsService,
	},
	"backends": {
		settings: func(environ []string) (roleSettings, error) { return Backends(environ) },
		service:  backendsService,
	},
}

// keeperOf is a role's keeper as its process holds it: what its service
// asks of it, as the runtime asks it or as builds do, the channel whose
// loss ends the role and why it was lost, and what ends with the role.
type keeperOf struct {
	runtime  runtime.Keeper
	builds   builds.Keeper
	backends backends.Keeper
	lost     <-chan struct{}
	cause    func() error
	close    func()
}

// Main is `cyfr-locus role NAME`, and in the test build `cyfr-locus role
// runtime --runner PATH --locus DIR` or `cyfr-locus role builds --locus DIR`.
func Main(args []string) int {
	var r role
	ok := len(args) >= 1
	if ok {
		r, ok = roles[args[0]]
	}
	if !ok || !keeperArgs(args[0], args[1:]) {
		fmt.Fprintln(os.Stderr, "usage: "+Usage)
		return ExitUsage
	}
	return run(args[0], args[1:], os.Environ(), os.Stdin, os.Stdout, os.Stderr, r)
}

// run boots the role name, r, from environ and what follows its name, and
// serves until what holds its state fails, answering its exit code. Only
// the test build's keeper reads stdin.
func run(name string, args, environ []string, stdin io.Reader, stdout, stderr io.Writer, r role) int {
	fatal := func(code int, message string) int {
		fmt.Fprintln(stderr, FatalPrefix+message)
		return code
	}
	settings, err := r.settings(environ)
	if err != nil {
		return fatal(ExitConfig, err.Error())
	}
	level, format := settings.logs()
	log := NewLog(stderr, level, format)
	k, code, message := openKeeper(name, args, settings, log, stdin)
	if code != 0 {
		return fatal(code, message)
	}
	defer k.close()
	bind, port := settings.listen()
	address := net.JoinHostPort(bind, strconv.Itoa(port))
	ln, err := net.Listen("tcp", address)
	if err != nil {
		return fatal(ExitStart, fmt.Sprintf("the %s role cannot listen on %s: %v", name, address, err))
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	serves, err := r.service(ctx, settings, k, log)
	if err != nil {
		_ = ln.Close()
		return fatal(ExitStart, "the "+name+" role's service: "+err.Error())
	}
	fmt.Fprintln(stdout, ReadyLine(name, ln.Addr()))
	return serveUntil(name, ln, serves, k, log)
}

// serveUntil serves ln until the role's keeper channel is lost or its
// listener fails, says which, and answers ExitLost.
func serveUntil(name string, ln net.Listener, serves serving, k keeperOf, log *Log) int {
	served := make(chan error, 1)
	go func() { served <- serves(ln) }()
	select {
	case <-k.lost:
		log.Error("the keeper's channel is lost (%v); the %s role ends, and every spawn it held with it", k.cause(), name)
	case err := <-served:
		log.Error("the %s role's listener failed (%v); the role ends", name, err)
	}
	return ExitLost
}

// server is what serves handler (listener.NewServer). A handler's panic
// fails its own request, its connection closed, recovered by net/http and
// logged as one error line of log's.
func server(handler http.Handler, log *Log) *listener.Server {
	return listener.NewServer(handler, stdlog.New(&errorLines{log: log, untaken: map[string]time.Time{}}, "", 0))
}

// runtimeService is the runtime role's service (package runtime): a boot of
// its own, its pool's runners in the keeper's runner pool, and the homes the keeper
// knows, each over the one stream it makes.
func runtimeService(ctx context.Context, s Settings, k runtime.Keeper, log *Log) (serving, error) {
	// All that the service can hold at once fits this (tests/locus-runtime-image's
	// service_bound adds it up), so the heap does not grow to twice that.
	debug.SetMemoryLimit(int64(*locusroles.Runtime.Memory.GoBytes))
	ms := func(n int) time.Duration { return time.Duration(n) * time.Millisecond }
	svc, err := runtime.StartService(ctx, runtime.ServiceOptions{
		ServiceID: s.ServiceID, Boot: runtime.NewBoot(), Keeper: k,
		IdleTTL: ms(s.IdleTTLMs), WatchdogGrace: ms(s.WatchdogGraceMs), ReleaseGraceMs: int64(s.ReleaseGraceMs),
		Log: log,
	})
	if err != nil {
		return nil, err
	}
	homes, err := runtime.NewHomes(ctx, svc, k, log)
	if err != nil {
		return nil, err
	}
	return homes.Serve, nil
}

// buildsService is the builds role's service (package builds): its limits from
// its settings, its builds on its keeper for the homes the keeper knows, the
// answering count's bound, and a table of the nonces its listener saw.
func buildsService(ctx context.Context, s roleSettings, k keeperOf, log *Log) (serving, error) {
	b := s.(BuildsSettings)
	svc, err := builds.NewService(ctx, builds.ServiceOptions{
		Keys: homekeys.New(k.builds, ""), TimeoutMs: uint64(b.TimeoutMs), Cap: b.MaxConcurrent, CargoSeed: b.CargoSeed,
		Keeper: k.builds, Count: count.New(int64(*locusroles.Builds.Memory.Answering)),
		Nonces: NewNonces(builderprotocol.WindowMs), Log: log,
	})
	if err != nil {
		return nil, err
	}
	return overTLS(ctx, k.builds, svc.Handler(), log)
}

// backendsService is the backends role's service (package backends): a boot of
// its own, the key it draws for it with the keeper's word for that, its sessions on
// its keeper for the homes the keeper knows, and its answering and unread counts'
// bounds, one home's answers within its share. Its jobs and sessions run on the
// role's context.
func backendsService(ctx context.Context, _ roleSettings, k keeperOf, log *Log) (serving, error) {
	boot := backends.NewBoot()
	reads, err := backends.Reads(ctx, k.backends, boot)
	if err != nil {
		return nil, err
	}
	return overTLS(ctx, k.backends, backends.New(ctx, backends.Options{
		Keys: homekeys.New(k.backends, ""), Boot: boot, Reads: reads, Keeper: k.backends,
		Count:  count.Shared(int64(*locusroles.Backends.Memory.Answering), int64(*locusroles.Backends.Memory.AnsweringShare)),
		Unread: *locusroles.Backends.Memory.Unread,
		Log:    log,
	}).Handler(), log)
}

// What the log is told of connections that TLS did not come about on. Anybody who
// reaches the port can make one, again and again: each kind of reason is told once in
// untakenKept, and no more than maxUntaken of them, which is more than TLS has alerts
// and Go words of its own for one.
const (
	untakenKept = time.Hour
	maxUntaken  = 128
)

// untakenLine is net/http's line of such a connection, and the reason in it.
var untakenLine = regexp.MustCompile(`^http: TLS handshake error from \S+: (?:(?:read|write) tcp \S+: )?(.*)$`)

// untakenKind is what a reason says before the first that the other end may have
// worded: a number, a version, or what follows in parentheses or after a colon.
var untakenKind = regexp.MustCompile(`^(?:remote error: )?(?:tls: )?(?:[^(:0-9]*? version|[^(:0-9]*)`)

// errorLines writes net/http's lines to the role's log, each one error line, but
// for a stranger's connection, which is a warning.
type errorLines struct {
	log *Log

	mu      sync.Mutex
	untaken map[string]time.Time
}

func (e *errorLines) Write(p []byte) (int, error) {
	line := strings.TrimSuffix(string(p), "\n")
	switch untaken := untakenLine.FindStringSubmatch(line); {
	case untaken == nil:
		e.log.Error("%s", line)
	case e.isNews(untakenKind.FindString(untaken[1]), time.Now()):
		e.log.Warn("a connection was not taken, and no other for a reason of the kind is named here for %v: %s", untakenKept, untaken[1])
	}
	return len(p), nil
}

// isNews is whether the log is to be told of a reason of the kind why now.
func (e *errorLines) isNews(why string, now time.Time) bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	maps.DeleteFunc(e.untaken, func(_ string, told time.Time) bool { return now.Sub(told) >= untakenKept })
	if _, told := e.untaken[why]; told || len(e.untaken) >= maxUntaken {
		return false
	}
	e.untaken[why] = now
	return true
}
