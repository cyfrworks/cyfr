// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package desktop

import (
	"cmp"
	"context"
	"crypto/subtle"
	_ "embed"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"net/http"
	"os"
	"reflect"
	"strings"
	"time"

	"github.com/cyfr/codex/internal/shell"
	"github.com/cyfr/codex/internal/version"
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

// ClosingApp is the line an app's update says as it closes the app: the
// control says Restarting from there.
const ClosingApp = "Closing the CYFR app..."

// RunningOn begins the last line of an update that left a CYFR running, the
// release and a full stop after it.
const RunningOn = "CYFR is running on release "

// UpdatePlan answers a press (Service.Offer) with one of: a run to start at
// once (StepApp), a question whose yes starts the run (StepStack), a command
// to run in a terminal instead (Terminal), or a refusal (Refused). With none
// of them there is nothing to update, and Says says so.
type UpdatePlan struct {
	Step string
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
// to run in a terminal, and what failed.
const (
	cardLine     = "line"
	cardQuestion = "question"
	cardTerminal = "terminal"
	cardFailed   = "failed"
)

// UpdateCard is the card as its page draws it. Offer numbers a question,
// whose yes names it. Step is what a failed card's Try again presses, ""
// for none.
type UpdateCard struct {
	Kind    string   `json:"kind"`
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

// The app looks for a newer release as it opens and once in each lookEvery
// it stays open. It asks the clock each lookTick, since a timer of a day
// does not count the hours a computer sleeps, and a look that failed is made
// again at the next one. runsPoll is how often a run's record and an
// update's locks are read. Variables so tests shorten them.
var (
	lookEvery = 24 * time.Hour
	lookTick  = time.Hour
	runsPoll  = time.Second
	clock     = time.Now
)

// updating is the updates' state, under s.mu.
type updating struct {
	// begun is whether main heard ready (BeginUpdates): nothing shows
	// before. reopened is whether an update this app started opened it
	// again and how that went is still to be said.
	begun, reopened bool
	// newest is the release newer than this app the last look found, and
	// behind the folder of this computer's own CYFR while it is the one
	// open and has an update.
	newest, behind string
	// working is the step of a press being worked out, and run the step of
	// the run this cyfr started and waits for, each "" for none. closing is
	// whether that run said ClosingApp.
	working, run string
	closing      bool
	// card is the card shown, and plan what a question's yes starts;
	// questions numbers them. generation counts the CYFRs opened and the
	// locks, either of which drops a question and its working out.
	card       *UpdateCard
	plan       *UpdatePlan
	questions  uint64
	generation uint64
	// shown is what the pages are given, and told whether main was last
	// told a card shows.
	shown updateRead
	told  bool
}

// BeginUpdates is main's ready queued: from now on the control and the card
// show, and the app looks for a newer release. reopened is whether an update
// this app started opened it again.
func (s *Service) BeginUpdates(reopened bool) {
	s.mu.Lock()
	s.update.begun, s.update.reopened = true, reopened
	s.showUpdate()
	s.mu.Unlock()
	if reopened {
		go s.sayHowItWent()
	}
	if s.LooksItself {
		go s.looks()
	}
}

// looks looks for a newer release until the service ends. It finds and
// shows, and installs nothing: every install begins with a press.
func (s *Service) looks() {
	var next time.Time
	for {
		// Round drops the monotonic reading, which stands still while the
		// computer sleeps.
		if now := clock().Round(0); !now.Before(next) {
			next = now.Add(lookEvery)
			if _, err := s.look(context.Background()); err != nil {
				next = now.Add(lookTick)
			}
		}
		s.mu.Lock()
		ended, woken := s.ended, s.waitWoken()
		s.mu.Unlock()
		if ended {
			return
		}
		select {
		case <-woken:
		case <-time.After(lookTick):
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

// updateControl is the control now, under s.mu: what runs, then what
// failed, then the app's own update, and only with none of these this
// computer's own CYFR's.
func (s *Service) updateControl() *UpdateControl {
	u := &s.update
	switch {
	case u.run == StepStack:
		return &UpdateControl{Step: StepStack, Label: "Updating", Busy: true}
	case u.reopened, u.run == StepApp && u.closing:
		return &UpdateControl{Step: StepApp, Label: "Restarting", Busy: true}
	case u.run == StepApp, u.working == StepApp:
		return &UpdateControl{Step: StepApp, Label: "Downloading", Busy: true}
	case u.working != "":
		return &UpdateControl{Step: u.working, Label: "Checking", Busy: true}
	case u.card != nil && u.card.Kind == cardFailed && u.card.Step != "":
		return &UpdateControl{Step: u.card.Step, Label: "Not updated", Failed: true}
	case u.newest != "":
		return &UpdateControl{Step: StepApp, Label: "Update app", Title: "Update the app to " + u.newest}
	case u.behind != "":
		return &UpdateControl{Step: StepStack, Label: "Update CYFR", Title: "Update CYFR to " + version.Version}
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
		now.Control, now.Card = s.updateControl(), s.update.card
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

// readBehind reads anew whether this computer's own CYFR, where it is the
// one open, is behind the app, under s.mu.
func (s *Service) readBehind() {
	s.update.behind = ""
	s.showUpdate()
	home, generation := s.ownOpen(), s.update.generation
	if home == "" || s.Behind == nil {
		return
	}
	go func() {
		project := s.project(home)
		behind := project != "" && s.Behind(project)
		s.mu.Lock()
		defer s.mu.Unlock()
		if behind && s.update.generation == generation {
			s.update.behind = project
			s.showUpdate()
		}
	}()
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
	s.showCard(nil, nil)
	generation, target, home := u.generation, u.newest, s.ownOpen()
	go func() {
		card, plan := s.answerPress(step, target, home)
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
	}()
}

// answerPress works out a press: the card it shows, a question's with its
// plan; or, with no card, the plan to start at once; or neither, where the
// control says it all.
func (s *Service) answerPress(step, target, home string) (*UpdateCard, *UpdatePlan) {
	ctx := context.Background()
	if step == StepCheck || step == StepApp && target == "" {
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
		return lineCard("The app is up to date."), nil
	case step == StepStack && project == "":
		return lineCard("Open the CYFR on this computer to update it."), nil
	}
	plan := s.Offer(ctx, step, target, project)
	switch {
	case plan.Refused != "":
		return &UpdateCard{Kind: cardFailed, Says: []string{plan.Refused}, Details: plan.Details, Step: step}, nil
	case plan.Terminal != "":
		return &UpdateCard{Kind: cardTerminal, Says: plan.Says, Command: plan.Terminal}, nil
	case plan.Step == StepApp:
		return nil, &plan
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if plan.Step == StepStack {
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
	s.update.run, s.update.closing = plan.Step, false
	s.showCard(nil, nil)
	ended := make(chan struct{})
	go func() {
		_ = wait()
		close(ended)
	}()
	go s.follow(plan.Step, ended)
}

// follow shows how far the run of step is, by its record, until it ended,
// and then how it went.
func (s *Service) follow(step string, ended <-chan struct{}) {
	for {
		select {
		case <-time.After(runsPoll):
			closing := strings.Contains(readRecord(s.UpdateRecord), ClosingApp+"\n")
			s.mu.Lock()
			s.update.closing = closing
			s.showUpdate()
			s.mu.Unlock()
			continue
		case <-ended:
		}
		card := howItWent(step, readRecord(s.UpdateRecord))
		s.mu.Lock()
		defer s.mu.Unlock()
		s.update.run = ""
		s.showCard(card, nil)
		if step == StepStack {
			s.readBehind()
		}
		return
	}
}

// sayHowItWent says once how the update that opened this app again went, as
// soon as it holds no lock.
func (s *Service) sayHowItWent() {
	for s.UpdateRuns("") {
		time.Sleep(runsPoll)
	}
	record := readRecord(s.UpdateRecord)
	card := lineCard("The app is now " + version.Version + ".")
	if refusalOf(record) != "" {
		card = appFailed(record)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.update.reopened = false
	s.showCard(card, nil)
}

// howItWent is the card for a run of step that ended with record while this
// app stayed open. The app's went wrong, since one that works closes the
// app. The CYFR's worked where it says the CYFR runs, and a refusal beside
// that says where it is reached.
func howItWent(step, record string) *UpdateCard {
	if step == StepApp {
		return appFailed(record)
	}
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

// refusalMark begins the line cyfr says a command's refusal on.
const refusalMark = "Error: "

// refusalOf is the one sentence an app's run was refused in, its record's
// last line (cmd's windowRefusal), "" for one that was not: a line before
// that begins so is a tool's own.
func refusalOf(record string) string {
	record = strings.TrimSpace(record)
	said, refused := strings.CutPrefix(record[strings.LastIndex(record, "\n")+1:], refusalMark)
	if !refused {
		return ""
	}
	return said
}

func appFailed(record string) *UpdateCard {
	return &UpdateCard{Kind: cardFailed, Says: []string{cmp.Or(refusalOf(record), "The update did not finish.")}, Details: record, Step: StepApp}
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
	wait, err := s.BeginUpdate(p, f)
	if err != nil && lastErr == nil && lastInfo != nil {
		if os.WriteFile(s.UpdateRecord, last, 0o600) == nil {
			_ = os.Chtimes(s.UpdateRecord, lastInfo.ModTime(), lastInfo.ModTime())
		}
	}
	return wait, err
}
