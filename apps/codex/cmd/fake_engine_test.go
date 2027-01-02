// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"cmp"
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
	"gopkg.in/yaml.v3"
)

// fakeStack is what the package's tests stand in for the access engine
// with: one project's lock, its scripted answers and what the commands
// asked of it. Every engine openEngine opens during a test shares it, so a
// second command meets the first's lock. Its docker runner runs the
// `docker` on PATH (the tests' bash fakes) as the engine's system runner
// does: in a process group of its own, every COMPOSE_* out of the
// environment. It writes each engine call it answers to the fake docker's
// log, as `ENGINE <call>`, so a test reads one order of both.
type fakeStack struct {
	t  *testing.T
	mu sync.Mutex

	holder string

	openErr   error
	resume    []access.Receipt
	resumeErr error
	headErr   error
	// owner, when set, answers whose the project is.
	owner                func() error
	composeErr           error
	checkErr             error
	status               access.Status
	locusWall            string
	locusDown            *access.LocusDown
	locusWaits           []time.Duration
	locusWait            func()
	locusWallErr         error
	cancelErr, forgetErr error
	holdErr, releaseErr  error
	startReceipt         access.Receipt
	startErr             error
	// ended is the service that ended in the last start, and what it said.
	ended struct{ service, why string }
	// stalls is a Docker that lists no container until it is waited for no more.
	stalls bool
	// started, when set, is called once a start has brought the stack up.
	started func()
	// startCtx is the context the last start was given.
	startCtx    context.Context
	stopReceipt access.Receipt
	stopErr     error
	switchErr   error
	// resuming, when set, is called as recovery begins, which then ends
	// with its ctx.
	resuming       func()
	switchReceipt  *access.Receipt
	addressChanges []string
	join           func(ctx context.Context, r access.JoinRequest) (access.Receipt, error)
	joined         map[string]access.Join
	// serveClosed is a tailnet server's Serve closed, which a preview of the
	// head .env holds answers as a reopen; reopenReceipt, when set, is the
	// reopen's answer.
	serveClosed            bool
	reopenReceipt          *access.Receipt
	switches               []access.SwitchRequest
	joins                  []access.JoinRequest
	joinKeys               [][]byte
	locks, starts, cancels int
	// healths are the waits for CYFR's health each start asked for, and
	// under what each found as docker-compose.yml and .env.
	healths []time.Duration
	under   []stackFiles
	// calls are the docker calls the runner ran, as the engine's runner
	// takes them.
	calls []access.Call
}

// stackFiles are what a start is told by: the stack's file, by which the engine
// knows whose release's home it starts, and .env.
type stackFiles struct{ compose, env string }

func readStackFiles(dir string) stackFiles {
	compose, _ := os.ReadFile(filepath.Join(dir, "docker-compose.yml"))
	env, _ := os.ReadFile(filepath.Join(dir, ".env"))
	return stackFiles{string(compose), string(env)}
}

// useFakeEngine stands a fakeStack in for the engine until t ends, and the
// terminal commands ask on for none.
func useFakeEngine(t *testing.T) *fakeStack {
	t.Helper()
	savedOpen, savedTerminal, savedInput := openEngine, askTerminal, askInput
	t.Cleanup(func() {
		openEngine, askTerminal, askInput = savedOpen, savedTerminal, savedInput
	})
	forgetSetup(t)
	return installFakeEngine(t)
}

// installFakeEngine stands a new fakeStack in for the engine, and the
// terminal commands ask on for none; t, when there is one, reports
// what the fake cannot do.
func installFakeEngine(t *testing.T) *fakeStack {
	s := &fakeStack{t: t, joined: map[string]access.Join{}, startReceipt: okReceipt("start"), stopReceipt: okReceipt("stop")}
	openEngine = func(dir string) (stackEngine, error) {
		if err := s.openErr; err != nil {
			return nil, err
		}
		abs, err := filepath.Abs(dir)
		if err != nil {
			return nil, err
		}
		return &fakeEngine{s: s, dir: abs}, nil
	}
	askTerminal = func() bool { return false }
	askInput = strings.NewReader("")
	return s
}

// mismatch is the tailnet_node_mismatch payload of a start that found the
// machine's tailnet node other than the one .env names.
func mismatch() map[string]string {
	return map[string]string{"node": "cyfr-1.tail1234.ts.net", "env": "cyfr.tail1234.ts.net"}
}

// startedLocalReceipt is a start's receipt when it started the home on
// this machine alone, the machine's tailnet node not .env's.
func startedLocalReceipt(op string) access.Receipt {
	return startedLocalFor(op, "tailnet_node_mismatch", mismatch())
}

// startedLocalFor is a start's receipt when it started the home on this
// machine alone for the refusal code with payload.
func startedLocalFor(op, code string, payload map[string]string) access.Receipt {
	return access.Receipt{RequestID: strings.Repeat("0", 32), Op: op, State: "completed", Outcome: outcomeStartedLocal, Code: code, Payload: payload}
}

// httpsOff is the tailnet_https_off payload of a machine joined with its
// tailnet's HTTPS certificates off, and unservedHTTPSOff that of a CYFR that was
// started on one.
func httpsOff() map[string]string { return map[string]string{"name": "cyfr.tail1234.ts.net"} }
func unservedHTTPSOff() map[string]string {
	return map[string]string{"name": "cyfr.tail1234.ts.net", "started": "local"}
}

// receiptAnswered is a receipt as the engine's methods return it: with its
// refusal as the error when it carries a code.
func receiptAnswered(r access.Receipt) (access.Receipt, error) {
	if ref := r.Refusal(); ref != nil {
		return r, ref
	}
	return r, nil
}

// okReceipt is a completed operation's plain success.
func okReceipt(op string) access.Receipt {
	return access.Receipt{RequestID: strings.Repeat("0", 32), Op: op, State: "completed", Outcome: "ok"}
}

// composeKeyInEnv is the first COMPOSE_* name, in byte order, the dotenv
// file at path assigns as the engine reads it, the one the engine's
// Resume, starts, switches and joins refuse.
func composeKeyInEnv(path string) string {
	var keys []string
	for name := range envAssignments(path) {
		if strings.HasPrefix(name, "COMPOSE_") && name != access.ProjectVar {
			keys = append(keys, name)
		}
	}
	slices.Sort(keys)
	if len(keys) == 0 {
		return ""
	}
	return keys[0]
}

// logLine writes an engine call to the fake docker's log, when a scenario
// keeps one.
func (s *fakeStack) logLine(format string, args ...any) {
	dir := os.Getenv("FAKE_DOCKER_DIR")
	if dir == "" {
		return
	}
	f, err := os.OpenFile(filepath.Join(dir, "log"), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0644)
	if err != nil {
		if s.t != nil {
			s.t.Error(err)
		}
		return
	}
	fmt.Fprintf(f, "ENGINE "+format+"\n", args...)
	f.Close()
}

// held is who holds the lock, empty when no one does.
func (s *fakeStack) held() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.holder
}

type fakeEngine struct {
	s   *fakeStack
	dir string
	// locked is whether this engine holds the lock, which ComposeArgs
	// needs.
	locked            bool
	updateRetirements []string
}

func (e *fakeEngine) Lock(holder string) (func(), error) {
	s := e.s
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.holder != "" {
		return nil, &access.ErrBusy{Holder: s.holder}
	}
	s.holder = holder
	e.locked = true
	s.locks++
	s.logLine("lock %s", holder)
	var once sync.Once
	return func() {
		once.Do(func() {
			s.mu.Lock()
			defer s.mu.Unlock()
			s.holder = ""
			e.locked = false
		})
	}, nil
}

// ResumeOwing is Resume, but for the start of a hold, which it leaves owed.
func (e *fakeEngine) ResumeOwing(ctx context.Context) ([]access.Receipt, error) {
	receipts, err := e.Resume(ctx)
	return slices.DeleteFunc(slices.Clone(receipts), func(r access.Receipt) bool { return r.Op == "hold" }), err
}

func (e *fakeEngine) Resume(ctx context.Context) ([]access.Receipt, error) {
	e.s.logLine("resume")
	if e.s.resuming != nil {
		// As the engine's recovery, whose docker calls end with ctx.
		e.s.resuming()
		if err := ctx.Err(); err != nil {
			return nil, err
		}
	}
	if err := e.composeRefusal(); err != nil {
		return nil, err
	}
	return e.s.resume, e.s.resumeErr
}

// composeRefusal is compose_env_refused for the project's .env when it
// names a COMPOSE_* setting, as the engine refuses it before any docker
// call of a resume, a start, a switch or a join.
func (e *fakeEngine) composeRefusal() error {
	if key := composeKeyInEnv(filepath.Join(e.dir, ".env")); key != "" {
		return access.Refuse("compose_env_refused", map[string]string{"key": key})
	}
	return nil
}

// CloseServe writes Serve's empty configuration where the engine keeps
// it, under the lock, as the engine's does.
func (e *fakeEngine) CloseServe(ctx context.Context) error {
	e.s.mu.Lock()
	locked := e.locked
	e.s.mu.Unlock()
	if !locked {
		return errors.New("access: CloseServe without the lock")
	}
	e.s.logLine("close-serve")
	e.s.mu.Lock()
	e.s.serveClosed = true
	e.s.mu.Unlock()
	serve := filepath.Join(e.dir, ".cyfr", "tailscale-serve", "serve.json")
	if err := os.MkdirAll(filepath.Dir(serve), 0755); err != nil {
		return err
	}
	return os.WriteFile(serve, []byte("{}"), 0644)
}

func (e *fakeEngine) Docker() access.Docker { return fakeRunner{e.s} }

// Redactor is the engine's own redaction pass for the project.
func (e *fakeEngine) Redactor() *access.Redactor { return access.NewRedactor(e.dir) }

// ComposeArgs answers the selection the engine documents for h: its
// project, its materialized file, the project directory and its profiles.
// As the engine's, it needs the lock held.
func (e *fakeEngine) ComposeArgs(ctx context.Context, h access.Head, args ...string) ([]string, error) {
	if e.s.composeErr != nil {
		return nil, e.s.composeErr
	}
	e.s.mu.Lock()
	locked := e.locked
	e.s.mu.Unlock()
	if !locked {
		return nil, errors.New("access: ComposeArgs without the lock")
	}
	return append(composePrefixArgs(e.name(), h), args...), nil
}

// DeclaredProfiles answers the profiles the project's docker-compose.yml
// declares, read from the file as compose reads it, none when there is no
// such file; as Head, it is a read the log does not record. As the
// engine's, it needs the lock held.
func (e *fakeEngine) DeclaredProfiles(ctx context.Context) ([]string, error) {
	e.s.mu.Lock()
	locked := e.locked
	e.s.mu.Unlock()
	if !locked {
		return nil, errors.New("access: DeclaredProfiles without the lock")
	}
	data, err := os.ReadFile(filepath.Join(e.dir, "docker-compose.yml"))
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var c struct {
		Services map[string]struct {
			Profiles []string `yaml:"profiles"`
		} `yaml:"services"`
	}
	if err := yaml.Unmarshal(data, &c); err != nil {
		return nil, err
	}
	var profiles []string
	for _, svc := range c.Services {
		for _, p := range svc.Profiles {
			if !slices.Contains(profiles, p) {
				profiles = append(profiles, p)
			}
		}
	}
	slices.Sort(profiles)
	return profiles, nil
}

// name is compose's project of the engine.
func (e *fakeEngine) name() string { return projectName(e.dir) }

func (e *fakeEngine) Project() string { return e.name() }

func (e *fakeEngine) CheckOwner(context.Context) error {
	if e.s.owner != nil {
		return e.s.owner()
	}
	return nil
}

func (e *fakeEngine) SayMoved(*access.Moved) {}

func (e *fakeEngine) Take(context.Context) error { return nil }

func (e *fakeEngine) Reserve(context.Context) error { return nil }

// Volumes asks the scenario's docker as the engine does.
func (e *fakeEngine) Volumes(ctx context.Context) ([]string, error) {
	res, err := e.Docker().Run(ctx, access.Call{Args: []string{"volume", "ls", "-q", "--filter", "label=com.docker.compose.project=" + e.name()}})
	return strings.Fields(string(res.Stdout)), err
}

// projectName is the project of the folder dir as its .env gives it, and a name
// of its own of one with none.
func projectName(dir string) string {
	values, err := access.ReadEnvValues(filepath.Join(dir, ".env"))
	if name := values[access.ProjectVar]; err != nil || name != "" {
		return cmp.Or(name, "cyfr-0123456789ab")
	}
	abs, _ := filepath.Abs(dir)
	return strings.TrimLeft(regexp.MustCompile(`[^a-z0-9_-]`).ReplaceAllString(strings.ToLower(filepath.Base(abs)), ""), "_-")
}

// ofFolder is env as a restore into the folder dir, whose .env stated no name,
// leaves it: of the project the folder is named after.
func ofFolder(dir, env string) string {
	return env + access.ProjectVar + "=" + filepath.Base(dir) + "\n"
}

// composePrefixArgs is the engine's compose selection for head h of the
// compose project named project.
func composePrefixArgs(project string, h access.Head) []string {
	digest := strings.TrimPrefix(h.Digest(), "sha256:")
	full := []string{"compose", "-p", project, "-f", ".cyfr/compose.resolved." + digest + ".yml", "--project-directory", "."}
	for _, p := range h.Profiles {
		full = append(full, "--profile", p)
	}
	return full
}

// Head is ReadHead over .env's own read, as the engine's Head is.
func (e *fakeEngine) Head() (access.Head, error) {
	if e.s.headErr != nil {
		return access.Head{}, e.s.headErr
	}
	path := filepath.Join(e.dir, ".env")
	if e.s.held() == "update" {
		data, err := os.ReadFile(path)
		if err != nil {
			return access.Head{}, err
		}
		if err := access.CheckUpdateEnv(data, e.updateRetirements); err != nil {
			return access.Head{}, err
		}
	}
	return access.ReadHead(envAssignments(path))
}

func (e *fakeEngine) HeadForRestore() (access.Head, error) {
	if e.s.headErr != nil {
		return access.Head{}, e.s.headErr
	}
	eReal, err := access.Open(e.dir, nil)
	if err != nil {
		return access.Head{}, err
	}
	return eReal.HeadForRestore()
}

func (e *fakeEngine) SetUpdateRetirements(names []string) {
	e.updateRetirements = slices.Clone(names)
}

// Words are .env's head's words on the address on this computer, refused as
// the engine's Words are.
func (e *fakeEngine) Words() (access.Words, error) {
	h, err := e.Head()
	if err != nil {
		return access.Words{}, err
	}
	return access.Describe(h, homeAddress(h.Port)), nil
}

// envAssignments are the names and values the dotenv file at path assigns,
// as the engine reads them (access.ReadEnvValues); none when it does not
// read.
func envAssignments(path string) map[string]string {
	env, err := access.ReadEnvValues(path)
	if err != nil {
		return map[string]string{}
	}
	return env
}

func (e *fakeEngine) CheckStack(ctx context.Context) error {
	e.s.logLine("check-stack")
	return e.s.checkErr
}

// Status answers the test's status, its head refused as the engine
// refuses a .env naming a COMPOSE_* setting.
func (e *fakeEngine) Status(ctx context.Context) (access.Status, error) {
	e.s.logLine("status")
	st := e.s.status
	if err := e.composeRefusal(); err != nil {
		st.HeadErr = err
	}
	return st, nil
}

// Containers answers the test's status's containers; a Docker the status says
// did not answer is its error, and one that stalls (stalls) answers with the end
// of the look.
func (e *fakeEngine) Containers(ctx context.Context) ([]access.Container, error) {
	if e.s.stalls {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	return e.s.status.Containers, e.s.status.Unobserved
}

// Runs answers whether the test's status lists a container running; a
// Docker the status says did not answer is its error.
func (e *fakeEngine) Runs(ctx context.Context) (bool, error) {
	e.s.logLine("runs")
	if err := e.s.status.Unobserved; err != nil {
		return false, err
	}
	return slices.ContainsFunc(e.s.status.Containers, access.Container.Running), nil
}

// AwaitLocus answers the test's Locus, up unless it says otherwise, and as the
// engine nothing of it once ctx ends, which locusWait may do meanwhile.
func (e *fakeEngine) AwaitLocus(ctx context.Context, limit time.Duration, _ func()) (*access.LocusDown, error) {
	e.s.locusWaits = append(e.s.locusWaits, limit)
	if e.s.locusWait != nil {
		e.s.locusWait()
	}
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	return e.s.locusDown, nil
}

// LocusWall returns the scripted wall result when set, queries the scripted
// Locus container through the fake docker when status includes one, and
// otherwise defaults to WallGiven for unrelated fake-engine tests.
func (e *fakeEngine) LocusWall(ctx context.Context) (string, error) {
	if e.s.locusWall != "" || e.s.locusWallErr != nil {
		return e.s.locusWall, e.s.locusWallErr
	}
	if slices.ContainsFunc(e.s.status.Containers, func(c access.Container) bool { return c.Service == readerService }) {
		return access.QueryLocusWall(ctx, e.s.status.Containers, e.Docker())
	}
	return access.WallGiven, nil
}

// StartImages answers the images of the services h selects, read as
// compose merges docker-compose.yml and docker-compose.override.yml: a
// service's image and build as the last file gives them. It is a read the
// log does not record.
func (e *fakeEngine) StartImages(ctx context.Context, h access.Head) ([]access.StartImage, error) {
	type service struct {
		Image    string   `yaml:"image"`
		Build    any      `yaml:"build"`
		Profiles []string `yaml:"profiles"`
	}
	merged := map[string]*service{}
	for _, name := range []string{"docker-compose.yml", "docker-compose.override.yml"} {
		data, err := os.ReadFile(filepath.Join(e.dir, name))
		if errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if err != nil {
			return nil, err
		}
		var c struct {
			Services map[string]service `yaml:"services"`
		}
		if err := yaml.Unmarshal(data, &c); err != nil {
			return nil, err
		}
		for svcName, svc := range c.Services {
			m := merged[svcName]
			if m == nil {
				m = &service{}
				merged[svcName] = m
			}
			if svc.Image != "" {
				m.Image = svc.Image
			}
			if svc.Build != nil {
				m.Build = svc.Build
			}
			if svc.Profiles != nil {
				m.Profiles = svc.Profiles
			}
		}
	}
	buildable := map[string]bool{}
	for _, svc := range merged {
		selected := len(svc.Profiles) == 0 || slices.ContainsFunc(svc.Profiles, func(p string) bool { return slices.Contains(h.Profiles, p) })
		if selected && svc.Image != "" {
			buildable[svc.Image] = buildable[svc.Image] || svc.Build != nil
		}
	}
	var images []access.StartImage
	for _, ref := range slices.Sorted(maps.Keys(buildable)) {
		images = append(images, access.StartImage{Ref: ref, Buildable: buildable[ref]})
	}
	return images, nil
}

// Preview derives the target's head with access.Derive from .env's port,
// its proxy publication and whether it states a trust, as the engine
// reads them, and for tailnet from the join joinID completed.
func (e *fakeEngine) Preview(ctx context.Context, t access.Target, joinID string) (access.Preview, error) {
	old, headErr := e.Head()
	d, err := e.derive(t, joinID)
	if err != nil {
		return access.Preview{}, err
	}
	p := access.Preview{New: d.Head, NewDigest: d.Head.Digest(), NewWords: access.Describe(d.Head, homeAddress(d.Head.Port))}
	// As the engine's: a .env whose head does not read has no old head
	// to compare with.
	if headErr != nil {
		p.AddressChanges = e.s.addressChanges
		return p, nil
	}
	p.Old, p.OldDigest, p.OldWords = old, old.Digest(), access.Describe(old, homeAddress(old.Port))
	if p.OldDigest == p.NewDigest {
		e.s.mu.Lock()
		reopen := e.s.serveClosed && t.Browser == access.BrowserTailnet
		e.s.mu.Unlock()
		if !reopen {
			return access.Preview{}, access.Refuse("access_unchanged", map[string]string{"address": p.NewWords.Shared()})
		}
		p.Reopen = true
		return p, nil
	}
	if p.OldWords.Shared() != p.NewWords.Shared() {
		p.AddressChanges = e.s.addressChanges
	}
	return p, nil
}

func (e *fakeEngine) derive(t access.Target, joinID string) (access.Derivation, error) {
	env := envAssignments(filepath.Join(e.dir, ".env"))
	cur := access.Current{Port: 4000}
	if text := env["CYFR_PORT"]; text != "" {
		cur.Port, _ = strconv.Atoi(text)
	}
	if env["CYFR_BROWSER"] == access.BrowserProxy {
		cur.Publish = env["CYFR_PROXY_PUBLISH"]
	}
	cur.Trusted = env["CYFR_TRUSTED_PROXY_HOPS"] == "1"
	cur.Link = env["CYFR_LINK"]
	cur.Head, _ = e.Head()
	var join *access.Join
	if j, ok := e.s.joined[joinID]; ok && t.Browser == access.BrowserTailnet {
		join = &j
	}
	return access.Derive(t, cur, join)
}

// Switch is the switch of a stopped stack.
func (e *fakeEngine) Switch(ctx context.Context, r access.SwitchRequest) (access.Receipt, error) {
	rec, err := e.doSwitch(ctx, r)
	if rec.RequestID == "" {
		rec.RequestID = r.ID
	}
	return rec, err
}

// doSwitch fences the request's digests and commits the head's keys to
// .env as a switch of the stopped stack does.
func (e *fakeEngine) doSwitch(ctx context.Context, r access.SwitchRequest) (access.Receipt, error) {
	s := e.s
	s.logLine("switch %s %s", r.Target.Browser, r.ID)
	s.mu.Lock()
	s.switches = append(s.switches, r)
	s.mu.Unlock()
	if err := e.composeRefusal(); err != nil {
		return access.Receipt{}, err
	}
	if s.switchErr != nil {
		return access.Receipt{}, s.switchErr
	}
	if s.switchReceipt != nil {
		return receiptAnswered(*s.switchReceipt)
	}
	p, err := e.Preview(ctx, r.Target, r.JoinID)
	if err != nil {
		return access.Receipt{}, err
	}
	if p.Reopen && r.OldDigest == p.OldDigest && r.NewDigest == p.NewDigest {
		// .env holds the head already: only the start path runs, which
		// validates the machine again and opens Serve.
		s.logLine("reopen %s", r.ID)
		if s.reopenReceipt != nil {
			return receiptAnswered(*s.reopenReceipt)
		}
		s.mu.Lock()
		s.serveClosed = false
		s.status.Health = []string{"Serve: open"}
		s.mu.Unlock()
		rec := okReceipt("switch")
		rec.RequestID, rec.FinalHead = r.ID, &p.New
		return receiptAnswered(rec)
	}
	if p.OldDigest != r.OldDigest || p.NewDigest != r.NewDigest {
		return receiptAnswered(access.Receipt{RequestID: r.ID, Op: "switch", State: "rejected", Code: "access_stale", Payload: map[string]string{"words": strings.Join(p.OldWords.Sentences(), "; ")}})
	}
	d, _ := e.derive(r.Target, r.JoinID)
	if err := access.EditEnvFile(filepath.Join(e.dir, ".env"), d.Assignments, d.Removals); err != nil {
		return access.Receipt{}, err
	}
	rec := okReceipt("switch")
	rec.RequestID, rec.FinalHead = r.ID, &d.Head
	return receiptAnswered(rec)
}

// fakeJoinImage is the image the fake's join runs.
const fakeJoinImage = "tailscale/tailscale:fake-join"

// Join answers what the test's join answers, a machine joined as
// cyfr.tail1234.ts.net otherwise, its auth key read whole.
func (e *fakeEngine) Join(ctx context.Context, r access.JoinRequest) (access.Receipt, error) {
	s := e.s
	var key []byte
	if r.AuthKey != nil {
		key, _ = io.ReadAll(r.AuthKey)
	}
	if err := e.composeRefusal(); err != nil {
		return access.Receipt{}, err
	}
	// As the engine does, before the attempt is accepted.
	if r.OnImage != nil {
		r.OnImage(fakeJoinImage)
	}
	s.logLine("join %s new_node=%v key=%v", r.Hostname, r.NewNode, key != nil)
	s.mu.Lock()
	s.joins = append(s.joins, r)
	s.joinKeys = append(s.joinKeys, key)
	s.mu.Unlock()
	if s.join != nil {
		rec, err := s.join(ctx, r)
		if err != nil {
			return rec, err
		}
		return receiptAnswered(rec)
	}
	if key == nil {
		r.OnAuthURL("https://login.tailscale.com/a/approve-test")
	}
	s.joined["join-"+r.ID] = access.Join{Name: "cyfr.tail1234.ts.net", NodeID: "nTESTNODE1CNTRL"}
	rec := okReceipt("join")
	rec.RequestID = r.ID
	rec.Payload = map[string]string{"join_id": "join-" + r.ID, "name": "cyfr.tail1234.ts.net", "node_id": "nTESTNODE1CNTRL"}
	return rec, nil
}

func (e *fakeEngine) CancelWaitingJoin(ctx context.Context) error {
	e.s.logLine("cancel-waiting-join")
	e.s.mu.Lock()
	e.s.cancels++
	e.s.mu.Unlock()
	return e.s.cancelErr
}

func (e *fakeEngine) Hold(cause string) error {
	e.s.logLine("hold %s", cause)
	return e.s.holdErr
}

func (e *fakeEngine) Release() error {
	e.s.logLine("release")
	return e.s.releaseErr
}

func (e *fakeEngine) ForgetJoin() error {
	e.s.logLine("forget-join")
	return e.s.forgetErr
}

// Start is StartWithin the engine's own wait for CYFR's health.
func (e *fakeEngine) Start(ctx context.Context, cause string) (access.Receipt, error) {
	return e.StartWithin(ctx, cause, access.HealthDeadline)
}

// StartWithin brings the head up through the fake docker, so its scripted
// answers hold the start, then answers the test's receipt.
func (e *fakeEngine) StartWithin(ctx context.Context, cause string, health time.Duration) (access.Receipt, error) {
	s := e.s
	s.logLine("start %s", cause)
	if err := e.composeRefusal(); err != nil {
		return access.Receipt{}, err
	}
	s.mu.Lock()
	s.starts++
	s.healths = append(s.healths, health)
	s.under = append(s.under, readStackFiles(e.dir))
	s.startCtx = ctx
	s.mu.Unlock()
	if s.startErr != nil {
		return access.Receipt{}, s.startErr
	}
	rc := s.startReceipt
	if os.Getenv("FAKE_DOCKER_DIR") != "" {
		h, err := e.Head()
		if err != nil {
			return access.Receipt{}, err
		}
		res, err := fakeRunner{}.Run(context.WithoutCancel(ctx), access.Call{Args: append(composePrefixArgs(e.name(), h), "up", "-d"), Stdout: io.Discard, Stderr: io.Discard})
		if err := callFailure(e.Redactor(), res, err); err != nil {
			return access.Receipt{Op: "start", State: "completed", Outcome: "failed", FinalHead: &h}, fmt.Errorf("cyfr did not become healthy (docker compose up: %v)", err)
		}
		// A home that opens has its database from then on.
		if err := e.opened(); err != nil {
			return access.Receipt{}, err
		}
		if s.started != nil {
			s.started()
		}
		// The receipt names the head the start brought up, as the
		// engine's does.
		if rc.FinalHead == nil {
			rc.FinalHead = &h
		}
	}
	return receiptAnswered(rc)
}

// EndedSaying is kept in the log, since a stop ends every service.
func (e *fakeEngine) EndedSaying(ctx context.Context) (service, why string) {
	e.s.logLine("ended-saying")
	return e.s.ended.service, e.s.ended.why
}

// opened leaves a new home the database its first opening makes.
func (e *fakeEngine) opened() error {
	at := filepath.Join(e.dir, databaseAt)
	if _, err := os.Stat(at); !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	return errors.Join(os.MkdirAll(filepath.Dir(at), 0o755), os.WriteFile(at, nil, 0o600))
}

func (e *fakeEngine) Stop(ctx context.Context, cause string, all bool) (access.Receipt, error) {
	e.s.logLine("stop %s all=%v", cause, all)
	if e.s.stopErr != nil {
		return access.Receipt{}, e.s.stopErr
	}
	return receiptAnswered(e.s.stopReceipt)
}

// fakeRunner runs the `docker` on PATH as the engine's system runner runs
// docker: under ctx, in a process group of its own, with every COMPOSE_*
// taken out of the environment and DOCKER_* kept. It records each call it
// runs for a stack. A test that set up no fake docker (FAKE_DOCKER_DIR)
// reaches no docker: the call fails, as one to a Docker that does not
// answer.
type fakeRunner struct{ s *fakeStack }

func (r fakeRunner) Run(ctx context.Context, c access.Call) (access.Result, error) {
	if os.Getenv("FAKE_DOCKER_DIR") == "" {
		return access.Result{}, errors.New("this test set up no fake docker")
	}
	if r.s != nil {
		r.s.mu.Lock()
		r.s.calls = append(r.s.calls, c)
		r.s.mu.Unlock()
	}
	// A snapshot's read through the stack is answered as its container
	// would answer it, from the scenario's binds.
	if stackReadCall(c.Args) {
		res, err := standInStackRead(ctx, c)
		// As the engine's, a call whose container must not outlive it
		// removes it when it does not end with status 0.
		if c.RemoveOnEnd != "" && (err != nil || res.ExitCode != 0) {
			if f, ferr := os.OpenFile(filepath.Join(os.Getenv("FAKE_DOCKER_DIR"), "log"), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0644); ferr == nil {
				fmt.Fprintln(f, "rm --force "+c.RemoveOnEnd)
				f.Close()
			}
		}
		return res, err
	}
	if c.Deadline > 0 {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, c.Deadline)
		defer cancel()
	}
	cmd := exec.CommandContext(ctx, "docker", c.Args...)
	cmd.SysProcAttr = ownProcessGroup()
	cmd.WaitDelay = 10 * time.Second
	for _, entry := range os.Environ() {
		if !strings.HasPrefix(entry, "COMPOSE_") {
			cmd.Env = append(cmd.Env, entry)
		}
	}
	var stdout, stderr bytes.Buffer
	cmd.Stdin, cmd.Stdout, cmd.Stderr = c.Stdin, c.Stdout, c.Stderr
	if c.Stdout == nil {
		cmd.Stdout = &stdout
	}
	if c.Stderr == nil {
		cmd.Stderr = &stderr
	}
	err := cmd.Run()
	res := access.Result{Stdout: stdout.Bytes(), Stderr: stderr.Bytes()}
	var exit *exec.ExitError
	if errors.As(err, &exit) && exit.ExitCode() >= 0 {
		res.ExitCode = exit.ExitCode()
		return res, nil
	}
	return res, err
}

// ownProcessGroup answers attributes that start a child in a process group
// of its own, so a terminal's ^C reaches cyfr alone. Set by field name,
// since the field is Setpgid on a Unix and CREATE_NEW_PROCESS_GROUP in
// CreationFlags on Windows.
func ownProcessGroup() *syscall.SysProcAttr {
	attr := &syscall.SysProcAttr{}
	fields := reflect.ValueOf(attr).Elem()
	if field := fields.FieldByName("Setpgid"); field.IsValid() && field.Kind() == reflect.Bool {
		field.SetBool(true)
	}
	if field := fields.FieldByName("CreationFlags"); field.IsValid() && field.Kind() == reflect.Uint32 {
		const createNewProcessGroup = 0x00000200
		field.SetUint(field.Uint() | createNewProcessGroup)
	}
	return attr
}

// stoppedDocker is a docker that answers every call at once with nothing:
// a daemon with no container of the project, which is what the engine's
// switch of a stopped stack observes. It records each call's arguments.
type stoppedDocker struct {
	mu    sync.Mutex
	calls [][]string
}

func (d *stoppedDocker) Run(ctx context.Context, c access.Call) (access.Result, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.calls = append(d.calls, c.Args)
	return access.Result{}, nil
}

// useRealEngine opens the access engine itself, over docker d (the system
// runner when nil), until t ends.
func useRealEngine(t *testing.T, d access.Docker) {
	t.Helper()
	saved, savedTerminal := openEngine, askTerminal
	t.Cleanup(func() { openEngine, askTerminal = saved, savedTerminal })
	askTerminal = func() bool { return false }
	if d == nil {
		// This computer's own Docker keeps no mark of a test's stack.
		t.Cleanup(func() { exec.Command("docker", "volume", "rm", projectName(".")+markSuffix).Run() })
	}
	d = marked(d)
	openEngine = func(dir string) (stackEngine, error) {
		e, err := access.Open(dir, d)
		if err != nil {
			return nil, err
		}
		return e, nil
	}
}

// MakeSetupLink asks the scenario's docker as the engine does.
func (e *fakeEngine) MakeSetupLink(ctx context.Context) (access.Result, error) {
	return fakeRunner{}.Run(ctx, access.Call{Args: append(access.ContainerRun("--rm", "--log-driver", "none", stackImage), access.Ask("setup-link")...)})
}

// PlaceHome writes nothing, and answers that the home is new where the folder
// holds no database, as the engine's does. A new home then makes the setup
// link the test answers with, or one of madeToken.
func (e *fakeEngine) PlaceHome(context.Context) (bool, error) {
	if _, err := os.Stat(filepath.Join(e.dir, databaseAt)); err == nil {
		return false, nil
	}
	made := filepath.Join(os.Getenv("FAKE_DOCKER_DIR"), "setup-link.out")
	if _, err := os.Stat(made); err == nil {
		return true, nil
	}
	return true, os.WriteFile(made, []byte("http://localhost/setup#"+madeToken+"\n"), 0o600)
}
