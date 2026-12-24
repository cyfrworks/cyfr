// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package desktop

import (
	"bytes"
	"context"
	"crypto/subtle"
	_ "embed"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"time"

	"github.com/cyfr/codex/internal/shell"
)

// The app's updates. There are two, each its own press and never both under
// one: the app's own, offered while a release newer than this app is known,
// and, once none is, the update of this computer's own CYFR where it is the
// one open and behind the app. The rail draws the control (UpdateControl)
// and a card beside it says what the control has no room for (UpdateCard).
// This file decides both, words and all; the pages draw them. A press is a
// navigation main alone answers (states.js ACTS), which sends cyfr the step
// it named (Press) or the question's number (Yes), so neither page holds a
// credential that starts anything.
//
// The card's one page, style and script are each allowed by its hash alone,
// as the rail's are. Main shows it in a view of its own while there is a
// card (TypeUpdateShown). Both pages read /update/read.
var (
	//go:embed assets/update.css
	updateStyle string
	//go:embed assets/update.js
	updateScript string
	//go:embed assets/update.html
	updateMarkup string

	updateStyleText  = style(updateStyle)
	updateScriptText = strings.TrimSuffix(updateScript, "\n")
)

var updatePolicy = "default-src 'none'; script-src " + hash(updateScriptText) + "; style-src " + hash(updateStyleText) +
	"; connect-src 'self'; form-action 'none'; frame-ancestors 'none'; base-uri 'none'"

var updatePage = `<!doctype html>
<html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>Update</title><style>` + updateStyleText + `</style>
` + strings.TrimSuffix(updateMarkup, "\n") + `<script>` + updateScriptText + `</script></html>`

// UpdateURL is the card's address main loads, the read token in its
// fragment, which the rail reads the control with too.
func (s *Service) UpdateURL() string { return shell.Origin + "/update/#read=" + s.ReadToken }

// The steps a press names: the app's own update, this computer's own
// CYFR's, and the look for a newer release a person asks for.
const (
	StepApp   = "app"
	StepStack = "stack"
	StepCheck = "check"
)

// InstallingApp begins the line an app's update says as it installs the app
// it fetched, and ClosingApp is the line it says as it closes the one open:
// the control says Installing and Restarting from there (stageOf).
const (
	InstallingApp = "Installing the CYFR app"
	ClosingApp    = "Closing the CYFR app..."
)

// ClosingSeen is how long the app stays open once its update has said
// ClosingApp: the read of the record that finds it, one more where the
// control had not said Installing yet (stageOn), and one in which Restarting
// stands.
const ClosingSeen = 3 * recordPoll

// recordPoll is how often a run's record is read (runsPoll).
const recordPoll = time.Second

// AppIs ends the record of an app's update that installed release and closed
// and opened the app again.
func AppIs(release string) string { return "The CYFR app is release " + release + "." }

// RunningOn begins the last line of an update that left a CYFR running, the
// release and a full stop after it.
const RunningOn = "CYFR is running on release "

// UpdatePlan answers a press (Service.Offer) with one of: a run to start at
// once (StepApp), a question whose yes starts the run (Title), a command
// to run in a terminal instead (Terminal), or a refusal (Refused). With none
// of them there is nothing to update, and Says says so.
type UpdatePlan struct {
	Step string
	// Target is the release the app's own update goes to.
	Target string
	// Title and Says are the question's; Says alone stands above Terminal.
	// Details is shown only once the person opens it.
	Title   string
	Says    []string
	Details string
	// Terminal is one line as this system's shell reads it.
	Terminal string
	Refused  string
	// The run is the app's own cyfr with Args, for the CYFR in the folder
	// Dir, "" for the app's own update.
	Dir  string
	Args []string
}

// UpdateControl is the control as the rail draws it. Busy has a spinner and
// takes no press; Failed stands while the card says what failed.
type UpdateControl struct {
	Step   string `json:"step"`
	Label  string `json:"label"`
	Title  string `json:"title,omitempty"`
	Busy   bool   `json:"busy,omitempty"`
	Failed bool   `json:"failed,omitempty"`
}

// The kinds of card: a line that leaves by itself, the question, a command
// to run in a terminal, a restart still wanted, and what failed.
const (
	cardLine     = "line"
	cardQuestion = "question"
	cardTerminal = "terminal"
	cardRestart  = "restart"
	cardFailed   = "failed"
)

// UpdateCard is the card as its page draws it. Offer numbers a question,
// whose yes names it. Step is what a failed card's Try again presses, "" for
// none, or a restart's Restart.
type UpdateCard struct {
	Kind string `json:"kind"`
	// Stays is a line that does not leave yet, since nobody is at the app
	// to read it (cardNow).
	Stays   bool     `json:"stays,omitempty"`
	Title   string   `json:"title,omitempty"`
	Says    []string `json:"says"`
	Command string   `json:"command,omitempty"`
	Details string   `json:"details,omitempty"`
	Offer   uint64   `json:"offer,omitempty"`
	Step    string   `json:"step,omitempty"`
}

// updateRead is both pages' read. Seq is the change it shows, as the rail's
// list's is.
type updateRead struct {
	Control *UpdateControl `json:"control,omitempty"`
	Card    *UpdateCard    `json:"card,omitempty"`
	Seq     uint64         `json:"seq"`
}

// maxRecordShown bounds what of the record is read: its end, where the
// outcome is.
const maxRecordShown = 64 << 10

// The app looks for a newer release as it opens and at each lookTick it
// stays open. runsPoll is how often a run's record and an update's locks are
// read. Variables so tests shorten them.
var (
	lookTick = time.Hour
	runsPoll = recordPoll
)

// updating is the updates' state, under s.mu.
type updating struct {
	// begun is whether main heard ready (BeginUpdates): nothing shows
	// before. untold is whether how the app's own update went, which a run
	// of this app's before started, is still to be said.
	begun, untold bool
	// ctx ends as the service does (stop), and works counts what goes on
	// under it (work), which End waits for.
	ctx   context.Context
	stop  context.CancelFunc
	works sync.WaitGroup
	// newest is the release newer than this app the last look found, and
	// behind the folder of this computer's own CYFR while it is the one
	// open and has an update.
	newest, behind string
	// installed is the release an update of the app installed while this
	// app, the one before it, runs, "" for none: a restart is all it wants.
	installed string
	// working is the step of a press being worked out, and run the step of
	// the run this cyfr started and waits for, each "" for none. stage is
	// how far the control says the app's own update is, one of stages.
	working, run string
	stage        int
	// card is the card shown, and plan what a question's yes starts;
	// questions numbers them. generation counts the CYFRs opened and the
	// locks, either of which drops a question and its working out.
	card *UpdateCard
	plan *UpdatePlan
	// went is how the last CYFR's update went, and whose the account that
	// started it, which alone reads it (cardNow): neither outlives its Sign
	// out.
	went       *UpdateCard
	whose      string
	questions  uint64
	generation uint64
	// shown is what the pages are given, and told whether main was last
	// told a card shows.
	shown updateRead
	told  bool
}

// BeginUpdates is main's ready queued: from now on the control and the card
// show, the app says how its own update went where that is still to be said,
// and it looks for a newer release.
func (s *Service) BeginUpdates() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.ended {
		return
	}
	_, untold := s.askedFor()
	s.update.ctx, s.update.stop = context.WithCancel(context.Background())
	s.update.begun, s.update.untold = true, untold
	s.update.stage = stageOf(s.UpdateRecord)
	s.showUpdate()
	if untold {
		s.work(s.sayHowItWent)
	}
	if s.LooksItself {
		s.work(s.looks)
	}
}

// work does what beside the service, under s.mu, once updates have begun and
// until the service ends: End stops it and waits for it, so it does nothing
// past that.
func (s *Service) work(what func(ctx context.Context)) {
	if !s.update.begun || s.ended {
		return
	}
	ctx := s.update.ctx
	s.update.works.Go(func() { what(ctx) })
}

// endUpdates stops what goes on beside the service (work) and waits for it.
// An update's run goes on to its end, apart from this app.
func (s *Service) endUpdates() {
	if s.update.stop != nil {
		s.update.stop()
	}
	s.update.works.Wait()
}

// pause waits for d, and is false where ctx ended first.
func pause(ctx context.Context, d time.Duration) bool {
	select {
	case <-ctx.Done():
		return false
	case <-time.After(d):
		return true
	}
}

// looks looks for a newer release until the service ends. It finds and
// shows, and installs nothing: every install begins with a press.
func (s *Service) looks(ctx context.Context) {
	for {
		_, _ = s.look(ctx)
		if !pause(ctx, lookTick) {
			return
		}
	}
}

// look asks for a release newer than this app and keeps the answer, "" for
// none.
func (s *Service) look(ctx context.Context) (string, error) {
	newest, err := s.Look(ctx)
	if err != nil {
		return "", err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.update.newest = newest
	s.showUpdate()
	return newest, nil
}

// readsWent is whether how the last CYFR's update went is for whoever is at
// the app now, under s.mu: a box's person, or the account that started it
// while its key is open, so a lock hides it and the unlock shows it.
func (s *Service) readsWent() bool {
	return s.Box != "" || s.who != nil && s.who.rec.Identifier == s.update.whose
}

// cardNow is the card shown now, under s.mu. A line stays while nobody is
// signed in, as at the app's opening after its update, so whoever then
// unlocks the app reads it.
func (s *Service) cardNow() *UpdateCard {
	card := s.update.card
	if card == nil && s.readsWent() {
		card = s.update.went
	}
	if card != nil && card.Kind == cardLine && s.Box == "" && s.who == nil {
		stays := *card
		stays.Stays = true
		return &stays
	}
	return card
}

// stages are what the control says of the app's own update, in their order.
var stages = [...]string{"Downloading", "Installing", "Restarting"}

// stageOf is the furthest of stages the update whose record is at path has
// reached, by every line of it. An installer that closes the app first says
// so before it says that it installs.
func stageOf(path string) int {
	record, _ := os.ReadFile(path)
	switch {
	case bytes.Contains(record, []byte(ClosingApp+"\n")):
		return 2
	case bytes.Contains(record, []byte(InstallingApp)):
		return 1
	}
	return 0
}

// stageOn moves the control one stage on where the update's record is
// further, under s.mu, so it says each in turn and none twice.
func (s *Service) stageOn(reached int) {
	if s.update.stage < reached {
		s.update.stage++
	}
	s.showUpdate()
}

// updateControl is the control now, under s.mu: what runs, then what
// failed, then the app's own update, or the restart it still wants, and only
// with none of these this computer's own CYFR's.
func (s *Service) updateControl() *UpdateControl {
	u, card := &s.update, s.cardNow()
	switch {
	case u.run == StepStack:
		return &UpdateControl{Step: StepStack, Label: "Updating", Busy: true}
	case u.installed != "" && (u.run == StepApp || u.working == StepApp):
		return &UpdateControl{Step: StepApp, Label: "Restarting", Busy: true}
	case u.untold, u.run == StepApp:
		return &UpdateControl{Step: StepApp, Label: stages[u.stage], Busy: true}
	case u.working == StepApp:
		return &UpdateControl{Step: StepApp, Label: "Downloading", Busy: true}
	case u.working != "":
		return &UpdateControl{Step: u.working, Label: "Checking", Busy: true}
	case card != nil && card.Kind == cardFailed && card.Step != "":
		return &UpdateControl{Step: card.Step, Label: "Not updated", Failed: true}
	case u.installed != "":
		return &UpdateControl{Step: StepApp, Label: "Restart app", Title: "Restart the app to finish the update to " + u.installed}
	case u.newest != "":
		return &UpdateControl{Step: StepApp, Label: "Update app", Title: "Update the app to " + u.newest}
	case u.behind != "":
		return &UpdateControl{Step: StepStack, Label: "Update CYFR", Title: "Update CYFR to " + s.Release}
	}
	return nil
}

// showUpdate gives the pages what stands now where it changed, and tells
// main where whether a card shows did, under s.mu. Nothing stands before
// main's ready, nor on a box's screen while it is locked.
func (s *Service) showUpdate() {
	if !s.update.begun || s.ended {
		return
	}
	now := updateRead{Seq: s.update.shown.Seq}
	if !s.boxHeld() {
		now.Control, now.Card = s.updateControl(), s.cardNow()
	}
	if now.Seq > 0 && reflect.DeepEqual(now, s.update.shown) {
		return
	}
	now.Seq++
	s.update.shown = now
	s.wake()
	if card := now.Card != nil; card != s.update.told {
		s.update.told = card
		typ := TypeUpdateHidden
		if card {
			typ = TypeUpdateShown
		}
		s.Tell(Message{Type: typ})
	}
}

// showCard shows card in place of the one shown, with the plan a question's
// yes starts, under s.mu.
func (s *Service) showCard(card *UpdateCard, plan *UpdatePlan) {
	s.update.card, s.update.plan = card, plan
	s.showUpdate()
}

func lineCard(text string) *UpdateCard { return &UpdateCard{Kind: cardLine, Says: []string{text}} }

// anotherCYFR says another CYFR opened, or a lock came, under s.mu: what
// was asked or being worked out about the CYFR open before is dropped. The
// app's own update is no CYFR's, and goes on, and so does the word of a
// CYFR's update that failed, which starts that CYFR again.
func (s *Service) anotherCYFR() {
	u := &s.update
	u.generation++
	if u.working != StepApp {
		u.working = ""
	}
	if u.card != nil && u.card.Kind == cardQuestion {
		u.card, u.plan = nil, nil
	}
	s.readBehind()
}

// forgetCYFRs drops how a CYFR's update went as its account signs out, and
// what one still running will say, under s.mu.
func (s *Service) forgetCYFRs() { s.update.went, s.update.whose = nil, "" }

// readBehind reads anew whether this computer's own CYFR, where it is the
// one open, is behind the app, under s.mu.
func (s *Service) readBehind() {
	s.update.behind = ""
	s.showUpdate()
	home, generation := s.ownOpen(), s.update.generation
	if home == "" {
		return
	}
	s.work(func(ctx context.Context) {
		project := s.project(home)
		behind := project != "" && s.Behind(ctx, project)
		s.mu.Lock()
		defer s.mu.Unlock()
		if behind && s.update.generation == generation {
			s.update.behind = project
			s.showUpdate()
		}
	})
}

// ownOpen is the address of this computer's own CYFR where it is the one
// open, its pages serving a CYFR read from its folder (here), else "",
// under s.mu.
func (s *Service) ownOpen() string {
	if s.here != nil && s.pages != nil {
		return s.committed.Home
	}
	return ""
}

// project is the folder of this computer's own CYFR at home, as the list
// names it: "" for none.
func (s *Service) project(home string) string {
	list, err := s.homes().Load()
	if err != nil {
		return ""
	}
	return list.Homes[home].Project
}

// Press is main's press: the person's, on the control, on Try again or on
// Check for updates, by the step it named. A step the control does not
// offer now starts nothing, so a press meant for the app's update never
// makes the CYFR's, nor the other way.
func (s *Service) Press(step string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	u, stands := &s.update, s.update.shown.Control
	if s.ended || !u.begun || s.boxHeld() || stands != nil && stands.Busy ||
		step != StepCheck && (stands == nil || stands.Step != step) {
		return
	}
	u.working = step
	s.closeCards()
	generation, home := u.generation, s.ownOpen()
	s.work(func(ctx context.Context) {
		card, plan := s.answerPress(ctx, step, home)
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.ended || step != StepApp && u.generation != generation {
			return
		}
		u.working = ""
		if card == nil && plan != nil && !s.boxHeld() {
			s.startUpdate(*plan)
			return
		}
		s.showCard(card, plan)
	})
}

// answerPress works out a press: the card it shows, a question's with its
// plan; or, with no card, the plan to start at once; or neither, where the
// control says it all. A press on the app's update looks first, since the
// release the control shows may be an hour old, and goes to the newest; one on
// the restart an installed update wants goes to that release, looking for none.
func (s *Service) answerPress(ctx context.Context, step, home string) (*UpdateCard, *UpdatePlan) {
	target := ""
	if step == StepApp {
		s.mu.Lock()
		target = s.update.installed
		s.mu.Unlock()
	}
	if step != StepStack && target == "" {
		var err error
		if target, err = s.look(ctx); err != nil {
			return &UpdateCard{Kind: cardFailed, Says: []string{"The newest release could not be read. Try again later."}, Details: err.Error()}, nil
		}
	}
	project := ""
	if home != "" {
		project = s.project(home)
	}
	switch {
	case step == StepCheck && target != "":
		return nil, nil
	case step == StepCheck && project != "" && s.Offer(ctx, StepStack, "", project).Step == StepStack:
		s.mu.Lock()
		s.update.behind = project
		s.mu.Unlock()
		return nil, nil
	case step != StepStack && target == "":
		return lineCard("The app is up to date at " + s.Release + "."), nil
	case step == StepStack && project == "":
		return lineCard("Open the CYFR on this computer to update it."), nil
	}
	plan := s.Offer(ctx, step, target, project)
	switch {
	case plan.Refused != "":
		return &UpdateCard{Kind: cardFailed, Says: []string{plan.Refused}, Details: plan.Details, Step: step}, nil
	case plan.Terminal != "":
		return &UpdateCard{Kind: cardTerminal, Says: plan.Says, Command: plan.Terminal}, nil
	case plan.Step == StepApp && plan.Title == "":
		return nil, &plan
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if plan.Title != "" {
		s.update.questions++
		return &UpdateCard{Kind: cardQuestion, Title: plan.Title, Says: plan.Says, Details: plan.Details, Offer: s.update.questions}, &plan
	}
	s.update.behind = ""
	return &UpdateCard{Kind: cardLine, Says: plan.Says}, nil
}

// Yes is main's update: the person's yes to the question numbered n. Only
// the question shown now starts what it asked, and only once.
func (s *Service) Yes(n uint64) {
	s.mu.Lock()
	defer s.mu.Unlock()
	u := &s.update
	if u.card == nil || u.card.Offer != n || u.plan == nil || s.ended || s.boxHeld() {
		return
	}
	plan := *u.plan
	u.card, u.plan = nil, nil
	s.startUpdate(plan)
}

// CloseCard is main's update-closed: the person closed the card, or its line
// has stood its while.
func (s *Service) CloseCard() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.closeCards()
}

// closeCards closes the card shown, under s.mu: what is hidden while the app
// is locked stays for its unlock.
func (s *Service) closeCards() {
	if s.readsWent() {
		s.update.went = nil
	}
	s.showCard(nil, nil)
}

// startUpdate starts plan's run, under s.mu, its output the record, made anew. One
// while another update runs, by its locks, is refused before the record is
// touched. The control says how far the run is until it ends; an app's run
// that works closes this app before that.
func (s *Service) startUpdate(plan UpdatePlan) {
	folder := ""
	if plan.Step == StepStack {
		folder = plan.Dir
	}
	if s.UpdateRuns(folder) {
		s.showCard(&UpdateCard{Kind: cardFailed, Says: []string{"Another update is changing CYFR on this computer. Nothing was started."}, Step: plan.Step}, nil)
		return
	}
	wait, err := s.beginRun(plan)
	if err != nil {
		s.showCard(&UpdateCard{Kind: cardFailed, Says: []string{"The update could not be started. Nothing was changed."}, Details: err.Error(), Step: plan.Step}, nil)
		return
	}
	s.update.run, s.update.stage = plan.Step, 0
	if plan.Step == StepStack {
		s.forgetCYFRs()
		if s.who != nil {
			s.update.whose = s.who.rec.Identifier
		}
	}
	s.showCard(nil, nil)
	ended := make(chan struct{})
	// The run outlives this app, and with it the wait for its end.
	go func() {
		_ = wait()
		close(ended)
	}()
	s.work(func(ctx context.Context) { s.follow(ctx, plan.Step, ended) })
}

// follow shows how far the run of step is, by its record, until it ended,
// and then how it went.
func (s *Service) follow(ctx context.Context, step string, ended <-chan struct{}) {
	for {
		select {
		case <-ctx.Done():
			return
		case <-time.After(runsPoll):
			reached := stageOf(s.UpdateRecord)
			s.mu.Lock()
			s.stageOn(reached)
			s.mu.Unlock()
			continue
		case <-ended:
		}
		record := readRecord(s.UpdateRecord)
		s.mu.Lock()
		defer s.mu.Unlock()
		s.update.run = ""
		if step == StepApp {
			s.sayWent(record)
			return
		}
		s.update.went = cyfrWent(record)
		s.readBehind()
		return
	}
}

// asked is what the app writes beside the record as it starts its own
// update: the release it was and the one it asked for, by which the app
// opened next tells how that went from the release it is. Said is what it
// said of it, "" until it did, so it says it once.
type asked struct {
	From string `json:"from"`
	To   string `json:"to"`
	Said string `json:"said,omitempty"`
}

func (s *Service) askedPath() string {
	return filepath.Join(filepath.Dir(s.UpdateRecord), "update.json")
}

// askedFor is the app's own update started last, and whether how it went is
// still to be said. One that cannot be read is, as one that did not finish.
func (s *Service) askedFor() (a asked, untold bool) {
	data, err := os.ReadFile(s.askedPath())
	if errors.Is(err, fs.ErrNotExist) {
		return a, false
	}
	if err != nil || json.Unmarshal(data, &a) != nil {
		return asked{}, true
	}
	return a, a.Said == ""
}

func (s *Service) keepAsked(a asked) error {
	data, err := json.Marshal(a)
	if err != nil {
		return err
	}
	return replaceFile(s.askedPath(), string(data)+"\n")
}

// sayHowItWent says how the app's own update went, which a run of this app's
// before started, once that holds no lock and, on a box, the screen is
// unlocked to read it.
func (s *Service) sayHowItWent(ctx context.Context) {
	for held := true; held; {
		runs, reached := s.UpdateRuns(""), stageOf(s.UpdateRecord)
		s.mu.Lock()
		held = runs || s.boxHeld()
		s.stageOn(reached)
		s.mu.Unlock()
		if held && !pause(ctx, runsPoll) {
			return
		}
	}
	record := readRecord(s.UpdateRecord)
	s.mu.Lock()
	defer s.mu.Unlock()
	s.update.untold = false
	s.sayWent(record)
}

// sayWent says, once, how the app's own update went, under s.mu. With a
// restart still wanted it is still to be said, by the app opened next, as it
// is where this one has ended.
func (s *Service) sayWent(record string) {
	if s.ended {
		return
	}
	a, _ := s.askedFor()
	card := s.appWent(a, record)
	if card != nil && card.Kind == cardRestart {
		s.update.installed = a.To
		s.showCard(card, nil)
		return
	}
	a.Said = "nothing: another release was installed since"
	if card != nil {
		a.Said = strings.Join(card.Says, " ")
	}
	_ = s.keepAsked(a)
	s.showCard(card, nil)
}

// appWent is the card for the app's own update a, whose run left record, by
// what is so: this app is the release asked for; or it is the one it was, and
// the card says why, with the command where the person has to run it, or,
// where the record ends on the release asked for, that a restart is wanted:
// this app was opened while that was being installed. With neither, another
// release was installed since, and there is nothing to say.
func (s *Service) appWent(a asked, record string) *UpdateCard {
	if s.Release == a.To {
		return lineCard("The app is now " + s.Release + ".")
	}
	if a.From != "" && s.Release != a.From {
		return nil
	}
	if a.To != "" && strings.HasSuffix("\n"+strings.TrimRight(record, "\r\n"), "\n"+AppIs(a.To)) {
		return &UpdateCard{Kind: cardRestart, Says: []string{"Restart the app to finish the update to " + a.To + "."}, Step: StepApp}
	}
	why, command := refusalOf(record)
	if command != "" {
		return &UpdateCard{Kind: cardTerminal, Says: []string{why}, Command: command}
	}
	if why == "" {
		why = "The update did not finish. The app is still " + s.Release + "."
	}
	return &UpdateCard{Kind: cardFailed, Says: []string{why}, Details: record, Step: StepApp}
}

// refusalMark begins the line cyfr says a refusal on, and commandMark, on the
// line after it, the command the person has to run instead.
const (
	refusalMark = "Error: "
	commandMark = "  "
)

// RefusalLines is how the app's own run ends its record where it was
// refused: why, in one sentence for the person, and, where they have to run
// it themselves, the command.
func RefusalLines(why, command string) string {
	lines := refusalMark + why + "\n"
	if command != "" {
		lines += commandMark + command + "\n"
	}
	return lines
}

// refusalOf reads the end of record as RefusalLines wrote it, "" for a record
// that ends any other way: a line before that begins so is a tool's own.
func refusalOf(record string) (why, command string) {
	lines := strings.Split(strings.TrimRight(record, "\r\n"), "\n")
	if last := strings.TrimRight(lines[len(lines)-1], "\r"); len(lines) > 1 && strings.HasPrefix(last, commandMark) {
		command, lines = strings.TrimPrefix(last, commandMark), lines[:len(lines)-1]
	}
	why, refused := strings.CutPrefix(strings.TrimSpace(lines[len(lines)-1]), refusalMark)
	if !refused {
		return "", ""
	}
	return why, command
}

// cyfrWent is the card for how the CYFR's own update went, whose run left
// record: it worked where the record says the CYFR runs, and a refusal beside
// that says where it is reached.
func cyfrWent(record string) *UpdateCard {
	refusal, running := "", ""
	for _, l := range strings.Split(record, "\n") {
		if said, ok := strings.CutPrefix(l, refusalMark); ok {
			refusal = said
		}
		if strings.HasPrefix(l, RunningOn) {
			running = l
		}
	}
	switch {
	case running == "":
		return &UpdateCard{Kind: cardFailed, Says: []string{"CYFR was not updated. Details says why, and what to do."}, Details: record, Step: StepStack}
	case refusal == "":
		return lineCard(running)
	}
	return &UpdateCard{Kind: cardFailed, Says: []string{running, refusal}, Details: record}
}

// boxHeld is a box's screen while it is locked, under s.mu: no update shows
// or starts then.
func (s *Service) boxHeld() bool { return s.Box != "" && s.boxLocked() }

// updatePage serves the card's page, and the one read it and the rail make,
// by the read token alone, as the rail's list is: a read whose seen is the
// change shown now waits for the next, within chooserBound.
func (s *Service) updatePage(w http.ResponseWriter, r *http.Request) {
	h := w.Header()
	h.Set("Cache-Control", "no-store")
	h.Set("Referrer-Policy", "no-referrer")
	h.Set("X-Content-Type-Options", "nosniff")
	h.Set("X-Frame-Options", "DENY")
	h.Set("Content-Security-Policy", updatePolicy)
	if r.Host != shell.Listen {
		http.Error(w, "not this app's address", http.StatusMisdirectedRequest)
		return
	}
	if r.Method == http.MethodGet && r.URL.Path == "/update/" {
		h.Set("Content-Type", "text/html; charset=utf-8")
		_, _ = io.WriteString(w, updatePage)
		return
	}
	if r.URL.Path != "/update/read" || r.Method != http.MethodPost {
		http.NotFound(w, r)
		return
	}
	if r.Header.Get("Origin") != shell.Origin {
		http.Error(w, "not from this app's pages", http.StatusForbidden)
		return
	}
	if r.Header.Get("Content-Type") != "application/json" {
		http.Error(w, "JSON is expected", http.StatusUnsupportedMediaType)
		return
	}
	var req struct {
		Token string `json:"token"`
		Seen  uint64 `json:"seen,omitempty"`
	}
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<10))
	dec.DisallowUnknownFields()
	if dec.Decode(&req) != nil || dec.More() {
		http.Error(w, "JSON is expected", http.StatusBadRequest)
		return
	}
	if s.ReadToken == "" || subtle.ConstantTimeCompare([]byte(req.Token), []byte(s.ReadToken)) != 1 {
		http.Error(w, "not this app's page", http.StatusForbidden)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), chooserBound)
	defer cancel()
	for {
		s.mu.Lock()
		now, ended, woken := s.update.shown, s.ended, s.waitWoken()
		s.mu.Unlock()
		if ended {
			http.Error(w, "This CYFR app has ended.", http.StatusServiceUnavailable)
			return
		}
		if now.Seq != req.Seen {
			h.Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(now)
			return
		}
		select {
		case <-woken:
		case <-ctx.Done():
			return
		}
	}
}

// readRecord is the end of the record at path, "" where there is none.
func readRecord(path string) string {
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	if info, err := f.Stat(); err == nil && info.Size() > maxRecordShown {
		_, _ = f.Seek(-maxRecordShown, io.SeekEnd)
	}
	data, _ := io.ReadAll(io.LimitReader(f, maxRecordShown))
	return string(data)
}

// beginRun makes the record anew and starts plan's run with it as its
// output; a run that does not start leaves the last update's record as it
// was, its time too.
func (s *Service) beginRun(p UpdatePlan) (func() error, error) {
	last, lastErr := os.ReadFile(s.UpdateRecord)
	lastInfo, _ := os.Stat(s.UpdateRecord)
	if err := os.Remove(s.UpdateRecord); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return nil, errors.New("The record of the last update could not be replaced (" + err.Error() + "); nothing was changed.")
	}
	f, err := os.OpenFile(s.UpdateRecord, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return nil, errors.New("The update's record could not be made (" + err.Error() + "); nothing was changed.")
	}
	defer f.Close()
	if p.Step == StepApp {
		if err := s.keepAsked(asked{From: s.Release, To: p.Target}); err != nil {
			return nil, errors.New("The update could not be noted (" + err.Error() + "); nothing was changed.")
		}
	}
	wait, err := s.BeginUpdate(p, f)
	if err != nil && p.Step == StepApp {
		_ = os.Remove(s.askedPath())
	}
	if err != nil && lastErr == nil && lastInfo != nil {
		if os.WriteFile(s.UpdateRecord, last, 0o600) == nil {
			_ = os.Chtimes(s.UpdateRecord, lastInfo.ModTime(), lastInfo.ModTime())
		}
	}
	return wait, err
}
