// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locusbackends

import (
	"encoding/json"
	"errors"
	"slices"
	"sort"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
)

// typedAnswer is answer decoded into the writer's typed value.
func typedAnswer[T any](t *testing.T, answer string) T {
	t.Helper()
	var a T
	if err := json.Unmarshal([]byte(answer), &a); err != nil {
		t.Fatalf("%s: %v", answer, err)
	}
	return a
}

// writesAs is whether answer, decoded into its typed value, is written
// back to its bytes.
func writesAs[T any](t *testing.T, answer string, write func(T) ([]byte, error)) {
	t.Helper()
	got, err := write(typedAnswer[T](t, answer))
	if err != nil {
		t.Fatalf("%s: %v", answer, err)
	}
	if string(got) != answer {
		t.Errorf("written as\n%s\nnot\n%s", got, answer)
	}
}

func TestEveryControlAnswerIsWrittenAsItsBytes(t *testing.T) {
	v := loadCodec(t)
	writesAs(t, v.Hello.Answer, WriteHello)
	writesAs(t, v.Reconcile.Answer, WriteReleased)
	writesAs(t, v.Sync.Answer, WriteSync)
	writesAs(t, v.Renew.Answer, WriteRenew)
	writesAs(t, v.Release.Answer, WriteReleased)
	writesAs(t, v.Status.Answer, WriteStatus)
	writesAs(t, v.Status.AnswerKept, WriteStatus)
	writesAs(t, v.Status.AnswerVM, WriteStatus)
	writesAs(t, v.Home.Answer, WriteHome)
	writesAs(t, v.Homes.Answer, WriteHomes)
	writesAs(t, v.RemoveDisk.Answer, WriteRemoveDisk)
}

func TestEverySessionAnswerIsWrittenAsItsBytes(t *testing.T) {
	v := loadCodec(t)
	for _, answer := range []string{v.Open.Answer, v.Open.AnswerVM, v.Open.AnswerEnded, v.OpenTerminal.Answer, v.OpenApart.Answer, v.OpenPacks.Answer} {
		writesAs(t, answer, WriteOpen)
	}
	for _, answer := range []string{v.Send.Answer, v.Send.AnswerMemory, v.Input.Answer, v.Resize.Answer} {
		writesAs(t, answer, WriteSessionStatus)
	}
	for _, answer := range []string{v.Recv.Answer, v.Recv.AnswerEnded, v.Recv.AnswerErrors, v.Recv.AnswerErrorsKept, v.Recv.AnswerMemory} {
		writesAs(t, answer, WriteRecv)
	}
	for _, answer := range []string{v.Output.Answer, v.Output.AnswerEnded, v.Output.AnswerMemory} {
		writesAs(t, answer, WriteOutput)
	}
	writesAs(t, v.PacksHold.Answer, WritePacksHold)
	writesAs(t, v.PacksHold.AnswerHeld, WritePacksHold)
	writesAs(t, v.PacksPut.Answer, WritePacksPut)

	// What a terminal writes need not be UTF-8: a chunk is its bytes.
	output := typedAnswer[OutputAnswer](t, v.Output.Answer)
	if second := output.Chunks[1].Bytes; second[0] != 0xff {
		t.Errorf("the second chunk is %q", second)
	}
}

func TestTheCloseAnswerIsClosed(t *testing.T) {
	v := loadCodec(t)
	if got := WriteClosed(); string(got) != v.Close.Answer {
		t.Errorf("%s, not %s", got, v.Close.Answer)
	}
}

func TestEveryAnswerThatSaysASessionEndedIsWrittenWithWhatEndedIt(t *testing.T) {
	v := loadCodec(t)
	if len(v.EndedBy.Valid) == 0 {
		t.Fatal("no answers")
	}
	for _, c := range v.EndedBy.Valid {
		want := ""
		if c.EndedBy != nil {
			want = *c.EndedBy
		}
		var cause string
		switch c.Type {
		case "recv":
			cause = typedAnswer[RecvAnswer](t, c.Body).EndedBy
			writesAs(t, c.Body, WriteRecv)
		case "output":
			cause = typedAnswer[OutputAnswer](t, c.Body).EndedBy
			writesAs(t, c.Body, WriteOutput)
		case "send", "input", "resize":
			cause = typedAnswer[SessionStatus](t, c.Body).EndedBy
			writesAs(t, c.Body, WriteSessionStatus)
		default:
			t.Fatalf("an answer of %s", c.Type)
		}
		if cause != want {
			t.Errorf("%s ended by %q, not %q", c.Body, cause, want)
		}
	}
}

func TestAnAnswerSaysTheHostsItsProcessWasRefused(t *testing.T) {
	v := loadCodec(t)
	if len(v.RefusedHosts.Valid) == 0 || len(v.RefusedHosts.Invalid) == 0 {
		t.Fatal("no answers")
	}
	for _, c := range v.RefusedHosts.Valid {
		var hosts []protocol.RefusedHost
		if c.Type == "recv" {
			hosts = typedAnswer[RecvAnswer](t, c.Body).RefusedHosts
			writesAs(t, c.Body, WriteRecv)
		} else {
			hosts = typedAnswer[OutputAnswer](t, c.Body).RefusedHosts
			writesAs(t, c.Body, WriteOutput)
		}
		if !slices.Equal(hosts, c.Hosts) {
			t.Errorf("%s says %v, not %v", c.Body, hosts, c.Hosts)
		}
	}
	for _, c := range v.RefusedHosts.Invalid {
		switch c.Name {
		case "none", "null", "text", "more": // which the writer cannot write
			continue
		}
		_, err := WriteRecv(RecvAnswer{Running: true, RefusedHosts: typedAnswer[RecvAnswer](t, c.Body).RefusedHosts})
		if read := new(ReadError); !errors.As(err, &read) || read.Kind != c.Error {
			t.Errorf("%s is written: %v", c.Name, err)
		}
	}
}

func TestEveryRefusalIsAnsweredAtItsStatusAsItsBody(t *testing.T) {
	v := loadCodec(t)
	codes := make([]string, 0, len(v.Refusals))
	for _, c := range v.Refusals {
		codes = append(codes, c.Code)
		if status, ok := Status(c.Code); !ok || status != c.Status {
			t.Errorf("%s is answered at %d (%v), not %d", c.Code, status, ok, c.Status)
		}
		if got := WriteRefusal(c.Code); string(got) != c.Body {
			t.Errorf("%s is written %s, not %s", c.Code, got, c.Body)
		}
	}
	roster := make([]string, 0, len(statuses))
	for code := range statuses {
		roster = append(roster, code)
	}
	sort.Strings(roster)
	if strings.Join(codes, " ") != strings.Join(roster, " ") {
		t.Errorf("the vectors refuse %v; the roster is %v", codes, roster)
	}
}

func TestARefusalOfNoCodeIsNotWritten(t *testing.T) {
	defer func() {
		if recover() == nil {
			t.Error("a code of no refusal is written")
		}
	}()
	WriteRefusal("nope")
}

func TestACapacityForRoomCarriesWhatHoldsThePool(t *testing.T) {
	v := loadCodec(t)
	got, err := WriteCapacity(v.CapacityHeld.Held)
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != v.CapacityHeld.Body {
		t.Errorf("written as\n%s\nnot\n%s", got, v.CapacityHeld.Body)
	}

	// A holding of no subject carries none, and a pool of none of the
	// athanor's holdings an empty list.
	none, err := WriteCapacity(protocol.Held{Need: 2, Free: 1, Mine: []protocol.Holding{{Kind: "program", Bytes: 1}}})
	if err != nil {
		t.Fatal(err)
	}
	empty, err := WriteCapacity(protocol.Held{Need: 2, Free: 1, Others: 3})
	if err != nil {
		t.Fatal(err)
	}
	if string(none) != `{"error":"capacity","held":{"free":1,"mine":[{"bytes":1,"kind":"program"}],"need":2,"others_bytes":0},"version":14}` ||
		string(empty) != `{"error":"capacity","held":{"free":1,"mine":[],"need":2,"others_bytes":3},"version":14}` {
		t.Errorf("written as %s and %s", none, empty)
	}
}

func TestTheHealthAnswerIsTheVersionAlone(t *testing.T) {
	v := loadCodec(t)
	if got, want := string(WriteHealth()), `{"version":`+wireInt(v.Version)+`}`; got != want {
		t.Errorf("%s, not %s", got, want)
	}
	if err := ReadHealth(WriteHealth()); err != nil {
		t.Error(err)
	}
}

func TestEachWriterRefusesWhatPrimasReaderRefusesWhereItRefusesIt(t *testing.T) {
	v := loadCodec(t)
	status := typedAnswer[StatusAnswer](t, v.Status.Answer)
	kept := typedAnswer[StatusAnswer](t, v.Status.AnswerKept)
	recv := typedAnswer[RecvAnswer](t, v.Recv.Answer)
	ended := typedAnswer[RecvAnswer](t, v.Recv.AnswerEnded)
	output := typedAnswer[OutputAnswer](t, v.Output.Answer)
	digest := typedAnswer[PacksAnswer](t, v.PacksHold.AnswerHeld).Digest
	tail, three := "a secret line", uint64(3)

	reportOf := func(base StatusAnswer, change func(*ProgramReport)) StatusAnswer {
		o := base.Owners[0]
		p := o.Programs[0]
		change(&p)
		o.Programs = []ProgramReport{p}
		return StatusAnswer{Owners: []OwnerReport{o}}
	}
	owners := make([]OwnerReport, MaxStatusOwners+1)
	for i := range owners {
		owners[i] = status.Owners[0]
	}
	summaries := make([]ProgramSummary, MaxPrograms+1)
	for i := range summaries {
		summaries[i] = ProgramSummary{Name: "p" + wireInt(i), Status: "idle"}
	}
	backwards := output
	backwards.Chunks = []Chunk{output.Chunks[1], output.Chunks[0]}
	twice := recv
	twice.Lines = []Line{recv.Lines[0], recv.Lines[0]}
	long := recv
	long.Lines = []Line{{Seq: 1, Text: strings.Repeat("x", MaxLineBytes+1)}}
	runningExit := ended
	runningExit.Running = true
	runningCause := recv
	runningCause.EndedBy = "cap"
	emptyChunk := output
	emptyChunk.Chunks = []Chunk{{Seq: 1}}
	bigChunk := output
	bigChunk.Chunks = []Chunk{{Seq: 1, Bytes: make([]byte, MaxChunkBytes+1)}}

	for _, c := range []struct {
		name  string
		write func() ([]byte, error)
		want  ReadError
	}{
		{"a running send's cause", func() ([]byte, error) { return WriteSessionStatus(SessionStatus{Status: "running", EndedBy: "cap"}) },
			ReadError{Kind: "invalid_field", Name: "ended_by"}},
		{"a cause of none of the three", func() ([]byte, error) { return WriteSessionStatus(SessionStatus{Status: "ended", EndedBy: "oom"}) },
			ReadError{Kind: "invalid_field", Name: "ended_by"}},
		{"a status of no session", func() ([]byte, error) { return WriteSessionStatus(SessionStatus{Status: "gone"}) },
			ReadError{Kind: "invalid_field", Name: "status"}},
		{"a running recv's cause", func() ([]byte, error) { return WriteRecv(runningCause) },
			ReadError{Kind: "invalid_field", Name: "ended_by"}},
		{"a running recv's exit status", func() ([]byte, error) { return WriteRecv(runningExit) },
			ReadError{Kind: "invalid_field", Name: "exit_code"}},
		{"a line given twice", func() ([]byte, error) { return WriteRecv(twice) },
			ReadError{Kind: "invalid_field", Name: "lines[1].seq"}},
		{"a line past its bound", func() ([]byte, error) { return WriteRecv(long) },
			ReadError{Kind: "invalid_field", Name: "lines[0].text"}},
		{"chunks out of order", func() ([]byte, error) { return WriteOutput(backwards) },
			ReadError{Kind: "invalid_field", Name: "chunks[1].seq"}},
		{"an empty chunk", func() ([]byte, error) { return WriteOutput(emptyChunk) },
			ReadError{Kind: "invalid_field", Name: "chunks[0].bytes"}},
		{"a chunk past its bound", func() ([]byte, error) { return WriteOutput(bigChunk) },
			ReadError{Kind: "invalid_field", Name: "chunks[0].bytes"}},
		{"held naming no digest", func() ([]byte, error) { return WritePacksHold(PacksAnswer{State: "held"}) },
			ReadError{Kind: "missing_field", Name: "digest"}},
		{"held naming no set digest", func() ([]byte, error) { return WritePacksHold(PacksAnswer{State: "held", Digest: "sha256:AB"}) },
			ReadError{Kind: "invalid_field", Name: "digest"}},
		{"taken naming a digest", func() ([]byte, error) { return WritePacksPut(PacksAnswer{State: "taken", Digest: digest}) },
			ReadError{Kind: "unknown_field", Name: "digest"}},
		{"a hold answered as a put", func() ([]byte, error) { return WritePacksHold(PacksAnswer{State: "taken"}) },
			ReadError{Kind: "invalid_field", Name: "state"}},
		{"a kept program's stderr text", func() ([]byte, error) {
			return WriteStatus(reportOf(kept, func(p *ProgramReport) { p.StderrTail = &tail }))
		}, ReadError{Kind: "unknown_field", Name: "owners[0].programs[0].stderr_tail"}},
		{"a scratch program's stderr count", func() ([]byte, error) {
			return WriteStatus(reportOf(status, func(p *ProgramReport) { p.StderrBytes = &three }))
		}, ReadError{Kind: "unknown_field", Name: "owners[0].programs[0].stderr_bytes"}},
		{"a scratch program with no stderr tail", func() ([]byte, error) {
			return WriteStatus(reportOf(status, func(p *ProgramReport) { p.StderrTail = nil }))
		}, ReadError{Kind: "invalid_field", Name: "owners[0].programs[0].stderr_tail"}},
		{"a program of no status", func() ([]byte, error) {
			return WriteStatus(reportOf(status, func(p *ProgramReport) { p.Status, p.Home = "gone", "nowhere" }))
		}, ReadError{Kind: "invalid_field", Name: "owners[0].programs[0].status"}},
		{"too many owners", func() ([]byte, error) { return WriteStatus(StatusAnswer{Owners: owners}) },
			ReadError{Kind: "too_many", What: "owners"}},
		{"too many programs", func() ([]byte, error) { return WriteSync(SyncAnswer{Status: "running", Programs: summaries}) },
			ReadError{Kind: "too_many", What: "programs"}},
		{"an owner state of none", func() ([]byte, error) { return WriteSync(SyncAnswer{Status: "gone"}) },
			ReadError{Kind: "invalid_field", Name: "status"}},
		{"a boot of no field text", func() ([]byte, error) { return WriteHello(HelloAnswer{Boot: "a b"}) },
			ReadError{Kind: "invalid_field", Name: "boot"}},
		{"a pool past 2^53 − 1", func() ([]byte, error) {
			return WriteHello(HelloAnswer{Boot: "bb", Pool: PoolStat{Size: 1 << 53}})
		}, ReadError{Kind: "invalid_field", Name: "pool.size"}},
		{"a recipient of no key", func() ([]byte, error) {
			return WriteHello(HelloAnswer{Boot: "bb", Recipient: Recipient{Service: "loc_a", PublicKey: "AA"}})
		}, ReadError{Kind: "invalid_field", Name: "recipient.public_key"}},
		{"a recipient nobody vouches for", func() ([]byte, error) {
			a := typedAnswer[HelloAnswer](t, v.Hello.Answer)
			a.Recipient.Signature = ""
			return WriteHello(a)
		}, ReadError{Kind: "invalid_field", Name: "recipient.signature"}},
		{"a released owner at generation zero", func() ([]byte, error) {
			return WriteReleased(ReleasedAnswer{Released: []OwnerVersion{{Athanor: "a", Server: "s", E: 1}}})
		}, ReadError{Kind: "invalid_field", Name: "released[0].g"}},
		{"a renewed owner of no state", func() ([]byte, error) {
			return WriteRenew(RenewAnswer{Renewed: []RenewedOwner{{Athanor: "a", Server: "s", E: 1}}})
		}, ReadError{Kind: "invalid_field", Name: "renewed[0].state"}},
		{"a home of no state", func() ([]byte, error) { return WriteHome(HomeAnswer{HomeID: "h", State: "made"}) },
			ReadError{Kind: "invalid_field", Name: "state"}},
		{"a home id that is a path", func() ([]byte, error) {
			return WriteHomes(HomesAnswer{Homes: []KeptHome{{Athanor: "a", HomeID: "h"}, {Athanor: "a", HomeID: "../x"}}})
		}, ReadError{Kind: "invalid_field", Name: "homes[1].home_id"}},
		{"a home of no athanor", func() ([]byte, error) { return WriteHomes(HomesAnswer{Homes: []KeptHome{{HomeID: "h"}}}) },
			ReadError{Kind: "invalid_field", Name: "homes[0].athanor"}},
		{"a home of an athanor with a space", func() ([]byte, error) {
			return WriteHomes(HomesAnswer{Homes: []KeptHome{{Athanor: "ath a", HomeID: "h"}}})
		}, ReadError{Kind: "invalid_field", Name: "homes[0].athanor"}},
		{"a disk of no state", func() ([]byte, error) { return WriteRemoveDisk(RemoveDiskAnswer{Athanor: "a", State: "gone"}) },
			ReadError{Kind: "invalid_field", Name: "state"}},
		{"a VM of a disk of another form", func() ([]byte, error) {
			a := typedAnswer[OpenAnswer](t, v.Open.AnswerVM)
			a.VM.Incarnation = "disk"
			return WriteOpen(a)
		}, ReadError{Kind: "invalid_field", Name: "vm.disk_incarnation"}},
		{"a VM of another form", func() ([]byte, error) {
			a := typedAnswer[OpenAnswer](t, v.Open.AnswerVM)
			a.VM.ID = "vm"
			return WriteOpen(a)
		}, ReadError{Kind: "invalid_field", Name: "vm.vm_id"}},
		{"a VM of a process that ended first", func() ([]byte, error) {
			a := typedAnswer[OpenAnswer](t, v.Open.AnswerVM)
			a.Status = "ended"
			return WriteOpen(a)
		}, ReadError{Kind: "invalid_field", Name: "vm"}},
		{"a VM past what JSON counts", func() ([]byte, error) {
			a := typedAnswer[OpenAnswer](t, v.Open.AnswerVM)
			a.VM.Checkpoint = 1 << 53
			return WriteOpen(a)
		}, ReadError{Kind: "invalid_field", Name: "vm.checkpoint_seq"}},
		{"a VM nobody signed for", func() ([]byte, error) {
			a := typedAnswer[StatusAnswer](t, v.Status.AnswerVM)
			a.Owners[0].VM.Signature = ""
			return WriteStatus(a)
		}, ReadError{Kind: "invalid_field", Name: "owners[0].vm.signature"}},
		{"a session of no id", func() ([]byte, error) { return WriteOpen(OpenAnswer{Status: "running", Session: "ss_short"}) },
			ReadError{Kind: "invalid_field", Name: "session"}},
	} {
		got, err := c.write()
		var read *ReadError
		if !errors.As(err, &read) || *read != c.want || got != nil {
			t.Errorf("%s: %v, not %v", c.name, err, &c.want)
		}
	}
}

func TestAStatusAnswerPastItsBoundIsRefusedWholeAsStatusTooLarge(t *testing.T) {
	v := loadCodec(t)
	status := typedAnswer[StatusAnswer](t, v.Status.Answer)
	tail := strings.Repeat("x", StderrTailBytes)
	owner := status.Owners[0]
	program := owner.Programs[0]
	owner.Programs = nil
	for i := 1; i <= MaxPrograms; i++ {
		p := program
		p.Name, p.StderrTail = "b"+wireInt(i), &tail
		owner.Programs = append(owner.Programs, p)
	}
	got, err := WriteStatus(StatusAnswer{Owners: []OwnerReport{owner}})
	var read *ReadError
	if !errors.As(err, &read) || *read != (ReadError{Kind: "too_large", What: "status_answer"}) ||
		read.Refusal() != "status_too_large" || got != nil {
		t.Errorf("%v", err)
	}
}

func TestTextThatIsNoUTF8IsNotWritten(t *testing.T) {
	got, err := WriteRecv(RecvAnswer{Lines: []Line{{Seq: 1, Text: "\xff"}}, Running: true})
	if !errors.Is(err, wirejson.ErrUnwritable) || got != nil {
		t.Errorf("%q, %v", got, err)
	}
}
