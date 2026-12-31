// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package hostapi

import (
	"encoding/hex"
	"encoding/json"
	"fmt"
	"reflect"
	"sort"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/wire/assignment"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// hostSections are the sections of contracts/vectors/host_api.json this test reads.
type hostSections struct {
	Version         int               `json:"version"`
	Retries         map[string]string `json:"retries"`
	TimeoutsMs      map[string]int    `json:"timeouts_ms"`
	MaxBodyBytes    int               `json:"max_body_bytes"`
	MaxBodyValues   int               `json:"max_body_values"`
	MaxAnswerBytes  int               `json:"max_answer_bytes"`
	MaxReportEvents int               `json:"max_report_events"`
	UncertainOps    []string          `json:"uncertain_ops"`
	Keys            map[string]string `json:"keys"`
	// A call's members this test reads are its fields; the rest are
	// Prima's and the relay's.
	Calls          []map[string]json.RawMessage `json:"calls"`
	AnswerOutcomes json.RawMessage              `json:"answer_outcomes"`
	AnswerBounds   json.RawMessage              `json:"answer_bounds"`
	GuardedCases   map[string][]guardedCase     `json:"guarded_cases"`
}

// guardedCase is one call of the vectors' guarded_cases: its callback, the
// body a runner writes and the answer CYFR writes it, none for an attached
// fetch answered by frames. Its header and sealing, under its own
// attempt's keys, are the calls' cases' to hold.
type guardedCase struct {
	Name         string          `json:"name"`
	Why          string          `json:"why"`
	Callback     string          `json:"callback"`
	Fields       json.RawMessage `json:"fields"`
	Body         string          `json:"body"`
	BodyIVHex    string          `json:"body_iv_hex"`
	BodySealed   string          `json:"body_sealed"`
	Header       string          `json:"header"`
	Answer       *string         `json:"answer"`
	AnswerIVHex  *string         `json:"answer_iv_hex"`
	AnswerSealed *string         `json:"answer_sealed"`
	// Disclosed is the value its answer carries, as it was sealed to the
	// runner's own key: the runner's and the teller's to hold (vectors.rs,
	// hybrid.rs).
	Disclosed json.RawMessage `json:"disclosed" wire:"optional"`
}

func hostVectors(t *testing.T) hostSections {
	t.Helper()
	var s hostSections
	wiretest.Load(t, "host_api.json", &s)
	return s
}

func load(t *testing.T) hostSections {
	t.Helper()
	top := hostVectors(t)
	if top.Version != 5 {
		t.Fatalf("the vector file's version: %d", top.Version)
	}
	return top
}

func TestEveryCallbacksRetryAndTimeoutAreTheVectors(t *testing.T) {
	top := load(t)
	retries, timeouts := top.Retries, top.TimeoutsMs
	maxBody, maxAnswer := top.MaxBodyBytes, top.MaxAnswerBytes
	if len(retries) == 0 || !reflect.DeepEqual(retries, Retries()) || len(timeouts) != len(retries) {
		t.Fatalf("the vector's retries %v, the package's %v", retries, Retries())
	}
	for callback := range retries {
		if !Known(callback) || timeouts[callback] != TimeoutMs {
			t.Errorf("%s: known %v, timeout %d", callback, Known(callback), timeouts[callback])
		}
	}
	if maxBody != MaxBodyBytes || top.MaxBodyValues != MaxBodyValues || maxAnswer != MaxAnswerBytes || top.MaxReportEvents != MaxReportEvents {
		t.Errorf("bounds %d, %d and %d", maxBody, maxAnswer, top.MaxReportEvents)
	}
	Retries()["renew"] = "never"
	if Retries()["renew"] != retries["renew"] {
		t.Error("a caller changed the retry classes")
	}
}

// What a close may name uncertain is a fetch, then each operation a
// runner can post as a host call and never asks again: each of the
// relay's ops (runner_relay.json) in its order, of the never class, that
// is none of the relay's close codes (take_rate, the service's own). Each
// complete's and fail's body carries the member, naming only those.
func TestTheUncertainOpsAreTheNeverCallsARunnerCanPost(t *testing.T) {
	top := load(t)
	type code struct {
		Code string `json:"code"`
		Why  string `json:"why"`
	}
	var relay struct {
		Ops   []string `json:"ops"`
		Codes struct {
			FetchEnd []code `json:"fetch_end"`
			Close    []code `json:"close"`
		} `json:"codes"`
	}
	wiretest.Load(t, "runner_relay.json", &relay)
	closes := map[string]bool{}
	for _, c := range relay.Codes.Close {
		closes[c.Code] = true
	}
	want := []string{"fetch"}
	for _, op := range relay.Ops {
		if Retries()[op] == "never" && !closes[op] {
			want = append(want, op)
		}
	}
	if !reflect.DeepEqual(top.UncertainOps, want) {
		t.Fatalf("the vector's uncertain_ops %v, the never calls a runner can post %v", top.UncertainOps, want)
	}
	roster := map[string]bool{}
	for _, op := range want {
		roster[op] = true
	}
	closesRead := 0
	for _, raw := range top.Calls {
		var callback, body string
		wiretest.Value(t, raw["callback"], &callback)
		if callback != "complete" && callback != "fail" {
			continue
		}
		wiretest.Value(t, raw["body"], &body)
		var call struct {
			Args struct {
				Outcome struct {
					Uncertain *[]map[string]string `json:"uncertain"`
				} `json:"outcome"`
			} `json:"args"`
		}
		if err := json.Unmarshal([]byte(body), &call); err != nil || call.Args.Outcome.Uncertain == nil {
			t.Fatalf("%s's outcome carries no uncertain: %v", callback, err)
		}
		for _, post := range *call.Args.Outcome.Uncertain {
			if len(post) != 2 || !roster[post["op"]] || post["key"] == "" {
				t.Errorf("%s names %v", callback, post)
			}
		}
		closesRead++
	}
	if closesRead != 2 {
		t.Errorf("read %d closes, not complete's and fail's", closesRead)
	}
}

// A callback the host API has not is never tried, as Prima refuses its
// name; and a Result no call made says nothing came of it.
func TestAnUnknownCallbackIsNeverTriedAndNoResultIsAnAnswer(t *testing.T) {
	for _, callback := range []string{"no_such_callback", "storagee", "", "Renew"} {
		if Known(callback) {
			t.Errorf("%q is known", callback)
		}
		tries := 0
		r, err := Call(callback, macenvelope.Key{}, func() (macenvelope.Message, Sent) {
			tries++
			return nil, Sent{}
		})
		if err != ErrUnknownCallback || tries != 0 || r.Outcome == Answered || r.Posted != 0 {
			t.Errorf("%q: %+v, %v, tried %d times", callback, r, err, tries)
		}
	}
	var zero Result
	for _, o := range []Outcome{Answered, Lost, Uncertain, TooLarge} {
		if zero.Outcome == o {
			t.Errorf("the zero Result's outcome is %d, a real one", o)
		}
	}
}

func message(t *testing.T, raw map[string]json.RawMessage) macenvelope.Message {
	t.Helper()
	m := macenvelope.Message{}
	for _, f := range workerauth.Call.Fields {
		if f.Type == macenvelope.Integer {
			var n uint64
			wiretest.Value(t, raw[f.Name], &n)
			m[f.Name] = n
		} else {
			var s string
			wiretest.Value(t, raw[f.Name], &s)
			m[f.Name] = s
		}
	}
	return m
}

func written(t *testing.T, v any) string {
	t.Helper()
	b, err := wirejson.Write(v)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

// The reading as the vectors write one.
func readingOf(t *testing.T, r Reading) map[string]any {
	switch r.Kind {
	case "ok":
		return map[string]any{"ok": r.Value}
	case "refused":
		return map[string]any{"refused": r.Name}
	case "guest_error":
		e := map[string]any{"type": r.Type, "message": r.Message}
		if r.Remediation != nil {
			e["remediation"] = r.Remediation
		}
		return map[string]any{"guest_error": e}
	case "failed":
		return map[string]any{"failed": r.Message}
	}
	t.Fatalf("no reading %q", r.Kind)
	return nil
}

// Every answer outcome of the vectors: what a call makes of what each try
// met, each try's answer sealed to that try's own header fields.
func TestEveryAnswerOutcomeIsTheCallersAsTheVectorsSay(t *testing.T) {
	top := load(t)
	var fields map[string]json.RawMessage
	wiretest.Value(t, top.Calls[0]["fields"], &fields)
	seal, _ := macenvelope.DecodeRoot(top.Keys["attempt_seal_hex"])
	base := message(t, fields)
	names := map[Outcome]string{Answered: "answer", Lost: "lost", Uncertain: "uncertain", TooLarge: "too_large"}
	for _, raw := range wiretest.Cases(t, top.AnswerOutcomes, 47) {
		var c struct {
			Why      string                     `json:"why"`
			Callback string                     `json:"callback"`
			Answers  []json.RawMessage          `json:"answers"`
			Outcome  string                     `json:"outcome"`
			Posted   int                        `json:"posted"`
			Reading  map[string]json.RawMessage `json:"reading"`
		}
		wiretest.Decode(t, raw, &c, []string{"why", "callback", "answers", "outcome", "posted"})
		type answer struct {
			Status *int   `json:"status"`
			Answer string `json:"answer"`
			Plain  string `json:"plain"`
		}
		answers := make([]answer, len(c.Answers))
		for i, a := range c.Answers {
			wiretest.Decode(t, a, &answers[i], []string{"status"}, "status")
		}
		if (c.Outcome == "answer") != (c.Reading != nil) {
			t.Fatalf("%s: an answer and its reading go together", c.Why)
		}
		tries := 0
		r, err := Call(c.Callback, seal, func() (macenvelope.Message, Sent) {
			call := macenvelope.Message{}
			for k, val := range base {
				call[k] = val
			}
			call["nonce"] = fmt.Sprintf("n_try_%d", tries)
			if tries >= len(answers) {
				t.Fatalf("%s: posted past its answers", c.Why)
			}
			a := answers[tries]
			tries++
			switch {
			case a.Status == nil:
				return call, Sent{}
			case *a.Status == 200:
				sealed, err := workerauth.SealCall(seal, workerauth.Answer, call, []byte(a.Answer))
				if err != nil {
					t.Fatal(err)
				}
				return call, Sent{Arrived: true, Status: 200, Body: []byte(sealed)}
			default:
				return call, Sent{Arrived: true, Status: *a.Status, Body: []byte(a.Plain)}
			}
		})
		if err != nil || names[r.Outcome] != c.Outcome || r.Posted != c.Posted {
			t.Errorf("%s: %s posted %d, %v; want %s posted %d", c.Why, names[r.Outcome], r.Posted, err, c.Outcome, c.Posted)
			continue
		}
		// The try the call ended on says the host speaks another version,
		// or it does not.
		last := answers[tries-1]
		if other := strings.Contains(last.Answer+last.Plain, `"unknown_version"`); r.OtherVersion != other {
			t.Errorf("%s: another version %v; want %v", c.Why, r.OtherVersion, other)
		}
		if r.Outcome != Answered {
			continue
		}
		want := map[string]any{}
		for k, raw := range c.Reading {
			val, err := wirejson.Read(raw)
			if err != nil {
				t.Fatal(err)
			}
			if k == "ok_json" {
				if val, err = wirejson.Read([]byte(val.(string))); err != nil {
					t.Fatal(err)
				}
				k = "ok"
			}
			want[k] = val
		}
		if got := written(t, readingOf(t, r.Reading)); got != written(t, want) {
			t.Errorf("%s: read as %.200s; want %.200s", c.Why, got, written(t, want))
		}
	}
}

// Every refusal the vectors' calls are answered with is the caller's
// answer, read on its one try and never asked again, by the name CYFR gave
// it: ended among them, the answer that another's write already ended the
// attempt's row. unknown_version alone is no answer: a host at another
// version, lost and never asked again.
func TestEveryRefusalTheVectorsCallsAreAnsweredWithIsAnAnswer(t *testing.T) {
	top := load(t)
	var fields map[string]json.RawMessage
	wiretest.Value(t, top.Calls[0]["fields"], &fields)
	seal, _ := macenvelope.DecodeRoot(top.Keys["attempt_seal_hex"])
	base := message(t, fields)
	named := map[string]bool{}
	for _, c := range top.Calls {
		var text string
		wiretest.Value(t, c["body"], &text)
		var body struct {
			Op string `json:"op"`
		}
		if err := json.Unmarshal([]byte(text), &body); err != nil {
			t.Fatal(err)
		}
		var refusals []struct {
			Answer string `json:"answer"`
		}
		if raw, given := c["refusals"]; given {
			if err := json.Unmarshal(raw, &refusals); err != nil {
				t.Fatal(err)
			}
		}
		for _, refusal := range refusals {
			var answer struct {
				Error string `json:"error"`
			}
			if err := json.Unmarshal([]byte(refusal.Answer), &answer); err != nil || answer.Error == "" {
				t.Fatalf("%s: a refusal %q", body.Op, refusal.Answer)
			}
			r, err := Call(body.Op, seal, func() (macenvelope.Message, Sent) {
				sealed, err := workerauth.SealCall(seal, workerauth.Answer, base, []byte(refusal.Answer))
				if err != nil {
					t.Fatal(err)
				}
				return base, Sent{Arrived: true, Status: 200, Body: []byte(sealed)}
			})
			want := "refused " + answer.Error
			switch answer.Error {
			case "unknown_version":
				want = "lost"
			case "guest_error", "failed":
				want = answer.Error
			}
			got := ""
			switch {
			case r.Outcome == Lost && r.OtherVersion:
				got = "lost"
			case r.Outcome == Answered && r.Reading.Kind == "refused":
				got = "refused " + r.Reading.Name
			case r.Outcome == Answered:
				got = r.Reading.Kind
			}
			if err != nil || r.Posted != 1 || got != want {
				t.Errorf("%s answered %s: %v, posted %d, read as %q; want %q", body.Op, refusal.Answer, err, r.Posted, got, want)
			}
			named[answer.Error] = true
		}
	}
	if !named["ended"] {
		t.Error("no call of the vectors is refused ended")
	}
}

// Every call of the vectors' guarded_cases, each sequence one attempt's
// calls in order: its body is the one written of its callback and args,
// under one number for every decision of one call (a secret's each get its
// own), and its answer reads as what it carries: its ok value, a guest
// error, or a refusal by the number, which names the call's own number.
// The same refusal naming no number is no answer, as the runner reads it.
func TestEveryGuardedCaseReadsAsTheVectorsWriteIt(t *testing.T) {
	top := load(t)
	sequences := []string{}
	for name := range top.GuardedCases {
		sequences = append(sequences, name)
	}
	sort.Strings(sequences)
	if got := strings.Join(sequences, " "); got != "attached pin pin_denied secret storage" {
		t.Fatalf("the guarded cases are %s", got)
	}
	read := 0
	for _, seq := range sequences {
		numbers := map[string]bool{}
		for _, c := range top.GuardedCases[seq] {
			name := seq + " " + c.Name
			if c.Why == "" {
				t.Errorf("%s says not why", name)
			}
			body, err := wirejson.Object([]byte(c.Body))
			args, isObject := body["args"].(map[string]any)
			if err != nil || !isObject {
				t.Fatalf("%s: a body %s", name, c.Body)
			}
			if got := written(t, workerwire.RequestBody(c.Callback, args)); got != c.Body {
				t.Errorf("%s: wrote %s; want %s", name, got, c.Body)
			}
			number, ok := wirejson.Uint(args["ask_no"], wirejson.MaxSafeInteger)
			if !ok || number < 1 {
				t.Fatalf("%s: no number in %s", name, c.Body)
			}
			numbers[string(args["ask_no"].(wirejson.Number))] = true
			if c.Answer == nil {
				if c.Callback != "attached_fetch" {
					t.Errorf("%s: no answer", name)
				}
				continue
			}
			answer, err := wirejson.Object([]byte(*c.Answer))
			if err != nil {
				t.Fatalf("%s: an answer %s", name, *c.Answer)
			}
			reading, ok, _ := readAnswer(c.Callback, *c.Answer)
			if !ok {
				t.Errorf("%s: %s is no answer", name, *c.Answer)
				continue
			}
			want := map[string]any{}
			switch refusal, _ := answer["error"].(string); {
			case refusal == "":
				want["ok"] = answer["ok"]
			case refusal == "guest_error":
				want["guest_error"] = map[string]any{"type": answer["type"], "message": answer["message"]}
			default:
				want["refused"] = refusal
				if !reflect.DeepEqual(answer["ask_no"], args["ask_no"]) {
					t.Errorf("%s: %s names another number than %v", name, *c.Answer, args["ask_no"])
				}
				delete(answer, "ask_no")
				if _, ok, _ := readAnswer(c.Callback, written(t, answer)); ok {
					t.Errorf("%s: %s naming no number is an answer", name, *c.Answer)
				}
			}
			if got := written(t, readingOf(t, reading)); got != written(t, want) {
				t.Errorf("%s: read as %s; want %s", name, got, written(t, want))
			}
			read++
		}
		if want := 1; seq == "secret" {
			if len(numbers) != len(top.GuardedCases[seq]) {
				t.Errorf("secret: %d numbers for %d gets", len(numbers), len(top.GuardedCases[seq]))
			}
		} else if len(numbers) != want {
			t.Errorf("%s: numbers %v", seq, numbers)
		}
	}
	if read < 20 {
		t.Fatalf("read %d answers", read)
	}
}

// readAnswer is what an opened answer's text reads as for callback.
func readAnswer(callback, text string) (Reading, bool, bool) {
	return read(callback, []byte(text))
}

// A worker service's reports meet what each try met by the same rule, their
// answers plain: every idempotent vector played as runner_exited and every
// never-retried one as report_events.
func TestEveryAnswerOutcomeIsAReportsAsTheVectorsSay(t *testing.T) {
	names := map[Outcome]string{Answered: "answer", Lost: "lost", Uncertain: "uncertain", TooLarge: "too_large"}
	as := map[string]string{"renew": "runner_exited", "take_rate": "report_events"}
	played := 0
	for _, raw := range wiretest.Cases(t, load(t).AnswerOutcomes, 47) {
		var c struct {
			Why      string            `json:"why"`
			Callback string            `json:"callback"`
			Answers  []json.RawMessage `json:"answers"`
			Outcome  string            `json:"outcome"`
			Posted   int               `json:"posted"`
			Reading  json.RawMessage   `json:"reading"`
		}
		wiretest.Decode(t, raw, &c, []string{"why", "callback", "answers", "outcome", "posted"})
		report, ok := as[c.Callback]
		if !ok {
			continue
		}
		played++
		tries := 0
		r, err := Report(report, func() (macenvelope.Message, Sent) {
			var a struct {
				Status *int   `json:"status"`
				Answer string `json:"answer"`
				Plain  string `json:"plain"`
			}
			if tries >= len(c.Answers) {
				t.Fatalf("%s: posted past its answers", c.Why)
			}
			wiretest.Decode(t, c.Answers[tries], &a, []string{"status"}, "status")
			tries++
			switch {
			case a.Status == nil:
				return nil, Sent{}
			case *a.Status == 200:
				return nil, Sent{Arrived: true, Status: 200, Body: []byte(a.Answer)}
			default:
				return nil, Sent{Arrived: true, Status: *a.Status, Body: []byte(a.Plain)}
			}
		})
		if err != nil || names[r.Outcome] != c.Outcome || r.Posted != c.Posted {
			t.Errorf("%s, as %s: %s posted %d, %v; want %s posted %d", c.Why, report, names[r.Outcome], r.Posted, err, c.Outcome, c.Posted)
		}
	}
	if played < 38 {
		t.Fatalf("played %d vectors as reports", played)
	}
}

// A batch of events a member that does not hold the control plane refuses
// 503 unavailable is answered so and posted once: its forwarder keeps it.
// An exit report so refused is lost, asked once more as its class allows.
func TestAnUnavailableRefusalAnswersABatchAndLosesAnExitReport(t *testing.T) {
	refusal := []byte(`{"v":5,"error":"unavailable"}`)
	for _, c := range []struct {
		report  string
		outcome Outcome
		posted  int
	}{{"report_events", Answered, 1}, {"runner_exited", Lost, 2}} {
		r, err := Report(c.report, func() (macenvelope.Message, Sent) {
			return nil, Sent{Arrived: true, Status: 503, Body: refusal}
		})
		if err != nil || r.Outcome != c.outcome || r.Posted != c.posted {
			t.Errorf("%s: %+v, %v", c.report, r, err)
		}
		if c.outcome == Answered && (r.Reading.Kind != "refused" || r.Reading.Name != "unavailable") {
			t.Errorf("%s read as %+v", c.report, r.Reading)
		}
	}
	// Another refusal of a batch is no answer, and is never asked again.
	r, _ := Report("report_events", func() (macenvelope.Message, Sent) {
		return nil, Sent{Arrived: true, Status: 400, Body: []byte(`{"v":5,"error":"malformed"}`)}
	})
	if r.Outcome != Uncertain || r.Posted != 1 {
		t.Errorf("a batch refused 400: %+v", r)
	}
}

// An answer past the answer bound: a 200 is no answer at all, and any other
// status keeps its status with no body; what is kept is compared whatever
// arrived.
func TestAnAnswerIsKeptToItsBound(t *testing.T) {
	for _, raw := range wiretest.Cases(t, load(t).AnswerBounds, 6) {
		var c struct {
			Why       string `json:"why"`
			Status    int    `json:"status"`
			BodyBytes int    `json:"body_bytes"`
			Arrived   bool   `json:"arrived"`
			KeptBytes int    `json:"kept_bytes"`
		}
		wiretest.Decode(t, raw, &c, []string{"why", "status", "body_bytes", "arrived", "kept_bytes"})
		s := Bounded(c.Status, make([]byte, c.BodyBytes), MaxAnswerBytes)
		status := c.Status
		if !c.Arrived {
			status = 0
		}
		if s.Arrived != c.Arrived || s.Status != status || len(s.Body) != c.KeptBytes {
			t.Errorf("%s: %v %d %d", c.Why, s.Arrived, s.Status, len(s.Body))
		}
	}
}

// What admits a child is sealed apart from the answer beside it, and opens as itself
// alone: each names the one attempt.
func TestWhatAdmitsAChildOpensApart(t *testing.T) {
	var v struct {
		Keys        map[string]string            `json:"keys"`
		Calls       []map[string]json.RawMessage `json:"calls"`
		Connections []map[string]json.RawMessage `json:"connection_cases"`
	}
	wiretest.Load(t, "host_api.json", &v)
	raw, err := hex.DecodeString(v.Keys["attempt_seal_hex"])
	if err != nil {
		t.Fatal(err)
	}
	seal, _ := macenvelope.KeyFromBytes(raw)
	admitted := 0
	for _, c := range append(v.Calls, v.Connections...) {
		if c["admits_sealed"] == nil {
			continue
		}
		admitted++
		var raw map[string]json.RawMessage
		var admitsSealed, answerSealed string
		for name, into := range map[string]any{"fields": &raw, "admits_sealed": &admitsSealed, "answer_sealed": &answerSealed} {
			if err := json.Unmarshal(c[name], into); err != nil {
				t.Fatal(err)
			}
		}
		fields := message(t, raw)
		open := func(half workerauth.Direction, sealed string) map[string]any {
			plain, err := workerauth.OpenCall(seal, half, fields, sealed)
			if err != nil {
				t.Fatalf("%s: %v", half, err)
			}
			decoded, err := wirejson.Read(plain)
			if err != nil {
				t.Fatal(err)
			}
			_, value, _, _ := workerwire.ReadAnswer(decoded)
			members, _ := value.(map[string]any)
			return members
		}
		admits, answer := open(workerauth.Admits, admitsSealed), open(workerauth.Answer, answerSealed)
		token, _ := admits["assignment"].(string)
		sealed, _ := admits["attempt_keys"].(string)
		child, err := assignment.Read(token)
		if err != nil {
			t.Fatal(err)
		}
		if child.Attempt != answer["attempt"] || sealed == "" || len(admits) != 2 || len(answer) != 2 {
			t.Errorf("what admits %v is beside an answer of %v", child.Attempt, answer["attempt"])
		}
		for half, other := range map[workerauth.Direction]string{workerauth.Answer: admitsSealed, workerauth.Admits: answerSealed} {
			if _, err := workerauth.OpenCall(seal, half, fields, other); err == nil {
				t.Errorf("the other of the two opens as the %s", half)
			}
		}
	}
	if admitted != 2 {
		t.Fatalf("%d children are admitted", admitted)
	}
}
