// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// The deadlines of the engine's own docker calls. The watchdog kills a call
// at its deadline, so an orphaned call holds the lock no longer than this.
const (
	StopDeadline   = 60 * time.Second
	StartDeadline  = 120 * time.Second
	HealthDeadline = 180 * time.Second
)

// ReadsApart is the time between two reads of the stack that must agree
// before the engine takes what they show as settled (a stop verified, a
// tailscale status, a joined machine), and between the tries of a wait
// for health or a join. A variable so the cyfr command's tests can wait
// it out briefly; the engine never changes it.
var ReadsApart = time.Second

// Call is one docker command: its arguments after `docker`, the deadline
// the watchdog holds it to, and its standard streams. A nil Stdout or
// Stderr is captured into the Result. RemoveOnEnd names a container the
// call runs that must not outlive it: when the call does not end with
// status 0 (killed at its deadline, cancelled, or its client gone with the
// cyfr reading it), the container is ended and removed, by the watchdog
// when the call has one, so also after cyfr's death. No other container is
// ever removed for a call: a detached run's is meant to outlive it.
type Call struct {
	Args        []string
	Deadline    time.Duration
	Stdin       io.Reader
	Stdout      io.Writer
	Stderr      io.Writer
	RemoveOnEnd string
}

// Result is a finished call: its exit status and whatever it wrote to a
// stream the Call left nil.
type Result struct {
	ExitCode int
	Stdout   []byte
	Stderr   []byte
}

// Docker is every docker call the engine and the commands holding its lock
// make. The system implementation runs each call with every COMPOSE_*
// variable, the proxy trust and the two device settings removed from the
// environment (environFiltered) and DOCKER_* kept, in a process
// group of its own, and, while the lock is held, passes the lock's
// descriptor to a watchdog re-exec of cyfr (`cyfr internal docker-run`)
// that kills the call at its deadline (Unix), or starts it in the
// kill-on-close Job Object (Windows). Tests substitute a fake that injects
// a failure at any step.
type Docker interface {
	Run(ctx context.Context, c Call) (Result, error)
}

// ContainerRun is the arguments of a `docker run` of args, under the core
// limit of 1, soft and hard, every container cyfr starts outside compose
// holds, as docker-compose.yml gives every service it ships: a limit of 0
// stops a core file but not a piped core_pattern, which would hand a
// crashing process's memory (an auth key, the database and the storage it
// reads) to the host's collector; at exactly 1 the kernel
// pipes nothing.
func ContainerRun(args ...string) []string {
	return append([]string{"run", "--ulimit", "core=1:1"}, args...)
}

// Engine owns how one project's home is reached: the access settings of its
// .env, the stack's access services, and the state under .cyfr/. What an
// exported method answers, and every receipt and journal it writes,
// passes the redactor (redact.go) last.
type Engine struct {
	dir    string
	docker Docker
	lock   *os.File
	// locked is the lock's file as it was locked, nil without the lock (still).
	locked atomic.Pointer[os.FileInfo]

	// project is the name of the folder's Compose project, as the folder gives it
	// (namingOf), "" with projectErr where it gives none. settled is whether it
	// is known to be this folder's (look), fresh whether nothing in Docker has it
	// yet, and taken whether this engine made it the folder's (take).
	project               string
	projectErr            error
	settled, fresh, taken bool
	// minted is the name this engine made for a folder that says none.
	minted string
	// moved is what a person has said was moved to this folder (SayMoved).
	moved *Moved
	// began is when its last start did (EndedSaying).
	began time.Time
	// mu guards lock, holder, files and updateRetirements.
	mu     sync.Mutex
	holder holderRecord
	// watchdogs are the running docker children's watchdogs and their
	// deadlines, which the holder record names.
	watchdogs map[int]time.Time
	// files are the materialized configurations this engine wrote and
	// has not removed, relative to the project directory, each with what
	// it was made from.
	files map[string]materialized
	// updateRetirements are names the update removes at the switch, still
	// allowed in .env while the engine operates the old release.
	updateRetirements []string

	// Test seams: the clock, a write's failure at one of its steps, and a
	// named point of an operation.
	clock     clock
	failWrite func(name, step string) error
	hook      func(point string)
}

// Open opens the engine of the project at projectDir, running docker
// through d, or through the system implementation when d is nil. A .env that
// does not read does not keep it from opening: Lock refuses it, since whose
// the stack is cannot be told from it (look). One that sets a
// COMPOSE_* key beside the project's name does not keep recovery from stopping
// the stack; Start, Switch and Join refuse it (compose_env_refused, naming
// the key) before any docker call, and Resume stops and verifies without
// compose, then refuses it.
func Open(projectDir string, d Docker) (*Engine, error) {
	dir, err := filepath.Abs(projectDir)
	if err != nil {
		return nil, fmt.Errorf("access: %w", err)
	}
	e := &Engine{dir: dir, files: map[string]materialized{}}
	n, err := namingOf(dir)
	e.project, e.projectErr = n.name, err
	e.docker = d
	if d == nil {
		e.docker = newSystemDocker(e)
	}
	return e, nil
}

// ErrBusy is the lock's refusal while another holder has it: the holder
// record it wrote (command, host or container, start time) and the
// holder's pid in its namespace, PID; while a docker child runs, the
// watchdog's pid that holds the lock for it, even past a dead holder,
// and the time that child's deadline ends. Its Refusal is access_busy.
type ErrBusy struct {
	Holder      string
	PID         int
	WatchdogPID int
	Until       time.Time
}

func (e *ErrBusy) Error() string { return "access: " + e.Refusal().Error() }

// Refusal is the lock's refusal as the CLI prints it.
func (e *ErrBusy) Refusal() *Refusal { return e.refusal() }

// Lock takes the folder's kernel lock on .cyfr/lock without waiting and
// durably writes the holder record, naming holder (the command), then settles
// that the project is this folder's own (look), and refuses it where it is not.
// It takes nothing yet: the first operation that changes the stack does (take),
// so a command that goes no further has changed nothing. It answers the function that releases the lock, or *ErrBusy. Every
// method below but Status, Preview and Receipt requires the lock held by this
// engine.
func (e *Engine) Lock(holder string) (unlock func(), err error) {
	unlock, err = e.lockFolder(holder)
	if err == nil {
		if err = e.look(context.Background()); err != nil {
			unlock()
			unlock = nil
		}
	}
	return unlock, e.redactor().err(err)
}

// Project is the name of the folder's Compose project, settled once the lock is
// held.
func (e *Engine) Project() string { return e.project }

// Take makes the project the folder's (take) under the lock, for a command that
// changes something of the stack, or of what .env holds, before the engine's
// first operation does.
func (e *Engine) Take(ctx context.Context) error { return e.redactor().err(e.take(ctx, true)) }

// Reserve is Take, but leaves .env as it is, for a command that writes the name
// there itself with what else it writes, or gives .env back as it was.
func (e *Engine) Reserve(ctx context.Context) error { return e.redactor().err(e.take(ctx, false)) }

// SayMoved has the person's word that the CYFR of m was moved to this folder, for
// the Take that follows: it goes for that project, that path and the folder that was
// refused with m, and ends with this engine.
func (e *Engine) SayMoved(m *Moved) { e.moved = m }

// CheckOwner refuses the folder where its project is another's, or may be
// (look), changing nothing: for a command that reads the stack, or writes into
// the folder, before it takes the lock, and once more for one that has taken the
// project and is about to replace what it holds.
func (e *Engine) CheckOwner(ctx context.Context) error {
	if e.taken {
		return e.redactor().err(e.stillOwn(ctx))
	}
	return e.redactor().err(e.look(ctx))
}

// Volumes are the names of the volumes Docker holds of the folder's project, its
// mark among them.
func (e *Engine) Volumes(ctx context.Context) ([]string, error) {
	if err := e.look(ctx); err != nil {
		return nil, e.redactor().err(err)
	}
	if e.fresh {
		return nil, nil
	}
	res, err := e.docker.Run(ctx, Call{Args: []string{"volume", "ls", "-q", "--filter", "label=" + labelProject + "=" + e.project}, Deadline: StopDeadline})
	if err != nil {
		return nil, e.redactor().err(errors.New(e.callFailed("docker volume ls", err, res.Stderr)))
	}
	return strings.Fields(string(res.Stdout)), nil
}

// Docker is the engine's docker runner, for a command that holds the lock
// and makes docker calls of its own (update's snapshot and pulls,
// restore's copies): each call keeps the lock as the engine's own do.
// What such a call writes, and what the command says of it, passes the
// engine's redaction (Redactor) before the command prints or returns it.
func (e *Engine) Docker() Docker { return e.docker }

// ComposeArgs answers the arguments, after `docker`, of a compose command
// for head h: `compose -p <project> -f .cyfr/compose.resolved.<digest>.yml
// --project-directory . --profile <each of h.Profiles>`, then args. The
// configuration of h is materialized and validated on first use within
// the operation (`docker compose config` over the default file set, with
// the sanitized environment and h's selection), and every later call runs
// on that file. h may name, beside its kind's profiles, profiles of the
// stack's own that no kind selects (DeclaredProfiles); the
// configuration's check holds .env's head to h without them.
func (e *Engine) ComposeArgs(ctx context.Context, h Head, args ...string) ([]string, error) {
	if err := e.requireLock(); err != nil {
		return nil, err
	}
	out, err := e.composeArgsFor(ctx, h, args...)
	return out, e.redactor().err(err)
}

// DeclaredProfiles answers the profiles the stack's compose file set
// declares, each service's whichever selection runs it (`docker compose
// config --profiles` over the default file set): what a command operating
// a stack the head .env holds does not wholly select, as one with a service
// the person added is, learns that stack's own profiles from.
func (e *Engine) DeclaredProfiles(ctx context.Context) ([]string, error) {
	if err := e.requireLock(); err != nil {
		return nil, err
	}
	out, err := e.declaredProfiles(ctx)
	return out, e.redactor().err(err)
}

// Head is the head .env holds now, or the boot refusal that says why it
// holds none (headOf).
func (e *Engine) Head() (Head, error) {
	h, err := e.envHead()
	return h, e.redactor().err(err)
}

// HeadForRestore reads the live head a restore stops. It accepts unknown
// names in the live .env, which the restore replaces before starting. A .env
// that says no way CYFR is reached, or none at all, has no head, the empty one:
// the restore puts one there.
func (e *Engine) HeadForRestore() (Head, error) {
	d, err := e.readEnv()
	r := e.redactor()
	if err != nil {
		return Head{}, r.err(err)
	}
	values := map[string]string{}
	if d != nil {
		values = d.values()
	}
	var unknown *UnknownSettingsError
	if err := checkSettings(values, nil); err != nil && !errors.As(err, &unknown) {
		return Head{}, r.err(err)
	}
	if strings.TrimSpace(values["CYFR_BROWSER"]) == "" {
		return Head{}, nil
	}
	h, err := ReadHead(values)
	return h, r.err(err)
}

// SetUpdateRetirements permits only the old release's verified retired
// settings during an update. The updater clears it before starting the new
// release. Every other command opens an engine with no retirements.
func (e *Engine) SetUpdateRetirements(names []string) {
	e.mu.Lock()
	defer e.mu.Unlock()
	e.updateRetirements = slices.Clone(names)
}

// Words are how .env's head reads on this server, its private address
// among them, refused as Head refuses.
func (e *Engine) Words() (Words, error) {
	st, err := e.readState()
	if err == nil {
		err = st.headErr
	}
	if err != nil {
		return Words{}, e.redactor().err(err)
	}
	return st.describe(st.head), nil
}

// CheckStack checks what `docker compose config` resolves for the stack
// before anything starts: in any file of the source set (the main file,
// its override, every include: and extends:) no service's environment:
// names a variable with `$` (compose_override_refused, the name as
// written) and no access setting is assigned in CYFR's own service's, and
// what CYFR would start with is .env's head, published where it says
// (checkEffective).
func (e *Engine) CheckStack(ctx context.Context) error { return e.redactor().err(e.checkStack(ctx)) }

// Receipt is an operation's answer: rejected (Code says why, nothing
// changed), accepted in Phase (in progress; "uncertain" is still unfinished
// and resumable with `cyfr access --resume`), completed with Outcome (ok,
// rolled_back, not_applied, failed, or started_local: cyfr running and
// healthy with Serve closed, Code saying why, tailnet_node_mismatch for
// a machine that is not the head's), or unknown (no journal and no
// receipt holds the id). A join's Payload names its join_id.
type Receipt struct {
	RequestID     string            `json:"request_id"`
	RequestDigest string            `json:"request_digest"`
	Op            string            `json:"op"`
	State         string            `json:"state"`
	Phase         string            `json:"phase,omitempty"`
	Outcome       string            `json:"outcome,omitempty"`
	Code          string            `json:"code,omitempty"`
	Payload       map[string]string `json:"payload,omitempty"`
	FinalHead     *Head             `json:"final_head,omitempty"`
	Observed      []string          `json:"observed,omitempty"`
	// Cause is a hold's command (Hold).
	Cause string    `json:"cause,omitempty"`
	At    time.Time `json:"at"`
}

// Refusal is the code a receipt answers with, nil for a plain success. A
// join's join_id names the attempt, not a part of its sentence.
func (r Receipt) Refusal() *Refusal {
	if r.Code == "" {
		return nil
	}
	payload := maps.Clone(r.Payload)
	delete(payload, "join_id")
	return Refuse(r.Code, payload)
}

// Resume runs recovery under the lock: an unfinished operation in
// journal.json is stopped and verified, then finished by comparing .env's
// head with its two heads; a join container past its deadline is removed
// and its attempt expired; an accepted cancel is completed. It answers the
// receipts recovery wrote, none when nothing was unfinished.
func (e *Engine) Resume(ctx context.Context) ([]Receipt, error) {
	return e.resumeRedacted(ctx, false)
}

// ResumeOwing is Resume for a command that is about to stop the stack
// itself: a start that a hold owes (Hold) is left owed, for that command to
// make or to release, and nothing is started for it.
func (e *Engine) ResumeOwing(ctx context.Context) ([]Receipt, error) {
	return e.resumeRedacted(ctx, true)
}

func (e *Engine) resumeRedacted(ctx context.Context, owing bool) ([]Receipt, error) {
	before := e.redactor()
	out, err := e.resume(ctx, owing)
	r := before.with(e.redactor())
	return r.receipts(out), r.err(err)
}

// Container is one container of the project, as docker reports it by the
// project's compose label.
type Container struct {
	Service string
	Name    string
	State   string
}

// Running reports whether c runs, as the engine reads a container's state:
// any but created, exited and dead.
func (c Container) Running() bool { return running(c.State) }

// Status is what `cyfr access status` shows: .env's head or why it has
// none, its words, the project's containers, an unfinished operation, the
// latest receipt, and the health of the mode's proxy.
type Status struct {
	Head    Head
	HeadErr error
	Words   Words
	// Containers are the stack's containers Docker listed; Unobserved is
	// why Docker did not list them, when it did not answer, which leaves
	// Containers saying nothing of what runs.
	Containers []Container
	Unobserved error
	Unfinished *Receipt
	Last       *Receipt
	Health     []string
}

// Status reads without the lock and changes nothing.
func (e *Engine) Status(ctx context.Context) (Status, error) {
	s, err := e.status(ctx)
	r := e.redactor()
	return r.status(s), r.err(err)
}

// Containers are the project's containers, the cheapest look the engine has:
// one docker ps of the project, without the lock. A Docker that does not
// answer is its error.
func (e *Engine) Containers(ctx context.Context) ([]Container, error) {
	err := e.look(ctx)
	var cs []Container
	if err == nil {
		cs, err = e.observe(ctx)
	}
	return cs, e.redactor().err(err)
}

// Runs is whether one of the project's containers (Containers) runs.
func (e *Engine) Runs(ctx context.Context) (bool, error) {
	cs, err := e.Containers(ctx)
	return slices.ContainsFunc(cs, Container.Running), err
}

// StartImage is an image a start of a head runs; Buildable where a
// service that runs it says how to build it (build:), which compose does
// when the image cannot be pulled.
type StartImage struct {
	Ref       string
	Buildable bool
}

// StartImages are the images a start of h runs, each once, by reference:
// every image of a service in compose's configuration of h's selection, the
// default file set's override included, so an image an override names is the
// one, and the base file's is not. What a start of h adds to it (overlay)
// names no image, and is made of .env's values. So this reads without it: a
// change of how CYFR is reached pulls before it writes .env, which holds the
// head it leaves until then. It reads without the lock.
func (e *Engine) StartImages(ctx context.Context, h Head) ([]StartImage, error) {
	content, err := e.readConfig(ctx, h, nil, "config")
	if err != nil {
		return nil, e.redactor().err(err)
	}
	c, err := parseConfig(content)
	if err != nil {
		return nil, err
	}
	buildable := map[string]bool{}
	for _, svc := range c.Services {
		if svc.Image != "" {
			buildable[svc.Image] = buildable[svc.Image] || svc.Build != nil
		}
	}
	var images []StartImage
	for _, ref := range slices.Sorted(maps.Keys(buildable)) {
		images = append(images, StartImage{Ref: ref, Buildable: buildable[ref]})
	}
	return images, nil
}

// Preview is a change shown before it is made: both complete heads, their
// digests and words, and what stops working when the address changes.
type Preview struct {
	Old, New             Head
	OldDigest, NewDigest string
	OldWords, NewWords   Words
	AddressChanges       []string
	// Trust is the trust in a proxy's forwarded headers before and after,
	// when the change states another than .env holds; TrustHeld, for a
	// proxy target that states none or the one .env holds, is .env's, which
	// the change keeps. A proxy target's preview carries one of the two.
	Trust     [2]string
	TrustHeld string
	// Reopen is a tailnet head that is .env's already, its Serve closed
	// (the machine was not ready when it started): Old and New are one
	// head, and the switch validates the machine again and opens Serve.
	Reopen bool
}

// Preview derives the head target t makes, for tailnet from the machine
// the join joinID froze, or with no join id from the machine this home
// has (the running tailscale service's, else the latest completed join's;
// tailnet_not_joined when it has none), and shows it against .env's. It
// reads without the lock. It refuses as Derive does, with access_unchanged
// when both heads are the same, and with tailnet_active when t asks for
// tailnet while the head's node is serving, unless t changes the link
// alone (Kept).
func (e *Engine) Preview(ctx context.Context, t Target, joinID string) (Preview, error) {
	err := e.look(ctx)
	var p Preview
	if err == nil {
		p, err = e.preview(ctx, t, joinID)
	}
	return p, e.redactor().err(err)
}

// SwitchRequest is a switch: its request id, the target, the join whose
// frozen name and id a tailnet head takes (none: the machine this home
// has, as Preview), and both digests the preview showed, which the fence
// recomputes (access_stale, tailnet_name_changed).
type SwitchRequest struct {
	ID        string
	Target    Target
	JoinID    string
	OldDigest string
	NewDigest string
}

// authKeyFingerprint is an auth key's fingerprint as a join's digest binds it:
// sha256: and the hex of the key's bytes, surrounding space removed; ""
// for no key. The key itself is never stored.
func authKeyFingerprint(key []byte) string {
	key = bytes.TrimSpace(key)
	if len(key) == 0 {
		return ""
	}
	return "sha256:" + sha256Hex(key)
}

// Switch moves the home to the request's head: stop and verify, commit
// .env, start what was running with node validation and health, roll back
// on a failed start. The receipt is its outcome.
// A reopen (Preview.Reopen) is ok only if, once Serve is open, cyfr runs
// and Serve's configuration is the head's: a home that stopped before the
// switch was accepted is access_stale, and one that stopped, or whose
// Serve changed, after Serve opened has Serve closed again and is
// not_applied with access_stale; neither starts anything more.
func (e *Engine) Switch(ctx context.Context, r SwitchRequest) (Receipt, error) {
	before := e.redactor()
	rc, err := e.doSwitch(ctx, r)
	return e.leaving(before, rc, err)
}

// JoinRequest is a tailnet join: its request id, the machine name asked
// for (cyfr when empty), whether the machine's tailnet identity is
// replaced first (--new-node), the auth key when one was given (the CLI
// alone holds one; only its SHA-256 fingerprint enters the request
// digest), where the approval link is reported while the join waits, and
// what is done with the image the join's container runs before the join
// is accepted (OnImage, when set): the CLI pulls it there where this
// machine lacks it, so the join's deadline begins once the image is here.
type JoinRequest struct {
	ID        string
	Hostname  string
	NewNode   bool
	AuthKey   io.Reader
	OnAuthURL func(url string)
	OnImage   func(image string)
}

// Join enrolls this machine in a tailnet through a join container that
// ends at its own deadline, and blocks until the attempt ends: joined (the
// receipt's payload names the frozen name, node id and join id),
// tailnet_https_off, tailnet_join_expired or tailnet_join_cancelled.
func (e *Engine) Join(ctx context.Context, r JoinRequest) (Receipt, error) {
	before := e.redactor()
	rc, err := e.doJoin(ctx, r)
	return e.leaving(before, rc, err)
}

// CancelRequest cancels the waiting join JoinID.
type CancelRequest struct {
	ID     string
	JoinID string
}

// CancelWaitingJoin cancels whatever join waits, for update and restore
// before they stop the stack.
func (e *Engine) CancelWaitingJoin(ctx context.Context) error {
	return e.redactor().err(e.cancelWaitingJoin(ctx))
}

// ForgetJoin removes join.json, for restore after its recovery: the
// snapshot's head names its own node.
func (e *Engine) ForgetJoin() error { return e.redactor().err(e.forgetJoin()) }

// Start is the one start path (up, update, restore; cause names it): it
// checks the stack (CheckStack), writes Serve's empty configuration,
// removes, verified, any running access service the head does not select,
// starts cyfr and the head's access services, waits HealthDeadline for
// CYFR's health, and validates a tailnet node against the head before
// Serve opens: a node that cannot serve the head (tailnet_node_mismatch,
// tailnet_not_joined, tailnet_https_off) leaves Serve closed and cyfr
// running, Outcome started_local. While a join waits for its approval it
// refuses with access_busy; update and restore cancel the join first
// (CancelWaitingJoin).
func (e *Engine) Start(ctx context.Context, cause string) (Receipt, error) {
	return e.StartWithin(ctx, cause, HealthDeadline)
}

// ErrWaitStopped is the answer of a start whose wait for CYFR's health ended
// with its ctx: everything of h is started, and what follows its health (a
// tailnet's Serve) is not done.
var ErrWaitStopped = errors.New("waiting for CYFR was stopped")

// StartWithin is Start with its own wait for CYFR's health, for a start
// that may take longer, as an update's migrations do. An end of ctx ends that
// wait alone (ErrWaitStopped): what is started before it runs to its end.
func (e *Engine) StartWithin(ctx context.Context, cause string, health time.Duration) (Receipt, error) {
	before := e.redactor()
	rc, err := e.doStart(ctx, cause, health)
	return e.leaving(before, rc, err)
}

// Stop cancels a waiting join, then stops and verifies cyfr and every
// service of every kind's profile, whatever .env's head or an
// unfinished operation says, writing Serve's empty configuration first;
// with all, it takes every service of the project down (`cyfr down`). A
// stop that cannot be verified answers access_uncertain with what was
// observed.
func (e *Engine) Stop(ctx context.Context, cause string, all bool) (Receipt, error) {
	before := e.redactor()
	rc, err := e.doStop(ctx, cause, all)
	return e.leaving(before, rc, err)
}

// CloseServe writes Serve's empty configuration durably, as every stop
// path does first, for a command that stops the stack itself (update's
// and restore's own stops). It requires the lock.
func (e *Engine) CloseServe(ctx context.Context) error {
	if err := e.requireLock(); err != nil {
		return err
	}
	return e.redactor().err(e.closeServe())
}

// Hold records durably, before a command stops the running stack itself
// (update's and backup's own stops), that cause stops it and owes it a
// start. The command's own Start or StartWithin closes the hold, whatever
// the start answers; Release closes it with nothing started. A command
// that dies holding it leaves the start to the next command's Resume,
// which starts .env's head as Start does and answers a completed receipt
// of op hold naming cause. It requires the lock, and refuses while the
// journal holds another operation.
func (e *Engine) Hold(cause string) error { return e.redactor().err(e.hold(cause)) }

// Release closes the hold without starting anything, for a command past
// the point where the stack it stopped may start again (an update from
// its switch on, a restore from its bar on), and forgets every start that a
// hold owed and that failed. It requires the lock; with no hold it closes
// nothing.
func (e *Engine) Release() error {
	if err := e.closeHold(); err != nil {
		return e.redactor().err(err)
	}
	e.forgetFailedHolds()
	return nil
}

// Receipt answers the receipt or the unfinished journal entry of request
// id, reading without the lock.
func (e *Engine) Receipt(id string) (Receipt, bool, error) {
	rc, ok, err := e.receiptOf(id)
	r := e.redactor()
	return r.receipt(rc), ok, r.err(err)
}

// leaving is an operation's answer as it leaves the engine, redacted
// (redactor) with what .env held before the operation and holds after
// it, so a value an operation wrote, or one it replaced, is redacted
// alike.
func (e *Engine) leaving(before *redactor, rc Receipt, err error) (Receipt, error) {
	r := before.with(e.redactor())
	return r.receipt(rc), r.err(err)
}

// WatchdogMain is `cyfr internal docker-run`: it runs the docker command
// its arguments name, holding the lock descriptor it inherited, and kills
// it at the deadline its arguments name, removing the container its
// arguments ask for (Call.RemoveOnEnd) when the call does not end with
// status 0. It answers the process's exit status.
func WatchdogMain(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	return watchdogMain(args, stdin, stdout, stderr)
}

// lockFile is the lock's descriptor while this engine holds it.
func (e *Engine) lockFile() *os.File {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.lock
}
