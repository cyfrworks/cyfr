// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builds

import (
	"strconv"
	"strings"

	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
)

// A build's log as the builds wire carries it (Locus.Diagnostics): the
// progress lines a build's answer streams, which the client keeps as the
// build's diagnostics, each "stage: message". No terminal line carries
// them again, and the builder keeps none of them once it has handed them
// on.
//
// The build writes the log, so nothing about it is trusted: its standard
// error is cut into lines as it arrives (logLines), bytes that are not
// UTF-8 are replaced, a line longer than the wire's line bound goes out in
// pieces cut between characters, and the whole is held to the wire's log
// bound by a budget charged where the lines are made, in the build's own
// run. A line is charged as the bytes that leave the service for it: its
// whole encoded progress line, envelope, stage, escaped message and
// newline, which is what a client keeping the log holds it to. Past the
// budget a build's own lines are dropped whole behind one line saying so;
// the few lines the builder writes itself (the stages, why an output was
// refused) keep a reserve, so a failure is still explained at the end of a
// loud build.

const (
	// stageOutput is the stage a build's own log lines are said at.
	stageOutput = "output"
	// prefixBytes is the longest "stage: " a line is said with:
	// "validating: ".
	prefixBytes = len("validating") + 2
	// pieceBytes is the most of a message one line carries.
	pieceBytes = builderprotocol.MaxLineBytes - prefixBytes
	// reserveBytes is what a build's own lines leave of the log: room for
	// the line saying the log was cut, itself charged as its encoded line,
	// and for the builder's few lines after it.
	reserveBytes = 16_384
	// outputShare is what a build's own lines may take of the log.
	outputShare = builderprotocol.MaxLogBytes - reserveBytes
	// maxLogLineBytes is the longest unended line of a build's standard
	// error kept before it goes out as a line of its own (Locus.Executor.Log).
	maxLogLineBytes = 65_536
)

// cutMessage is said once, from the reserve, when the first of a build's
// own lines is dropped.
var cutMessage = "the build's log passed " + strconv.Itoa(outputShare) + " bytes; the rest of it is not kept"

// budget is one build's log: the bytes admitted, and whether the build's
// own lines were cut. Its build's run alone uses it.
type budget struct {
	admitted int
	cut      bool
}

// admit is the lines message makes at stage within what is left of the
// budget, each an encoded progress line without its newline and charged
// with it: none for an empty message or a spent budget, several for a long
// one (Locus.Diagnostics.admit/3).
func (b *budget) admit(stage, message string) [][]byte {
	var lines [][]byte
	rest := builderprotocol.ReplaceInvalid(message)
	for rest != "" {
		var piece string
		piece, rest = builderprotocol.Head(rest, pieceBytes)
		lines = append(lines, b.charge(stage, piece)...)
	}
	return lines
}

func (b *budget) charge(stage, piece string) [][]byte {
	// Once the build's log is cut it stays cut: a short line that would fit
	// again never follows the line saying the rest is not kept.
	if stage == stageOutput && b.cut {
		return nil
	}
	limit := builderprotocol.MaxLogBytes
	if stage == stageOutput {
		limit = outputShare
	}
	line := progress(stage, piece)
	switch {
	case b.within(line, limit):
		return [][]byte{line}
	case stage == stageOutput:
		b.cut = true
		// A budget already spent past the reserve says nothing, so the
		// log's bound holds whatever was admitted before.
		if said := progress(stageOutput, cutMessage); b.within(said, builderprotocol.MaxLogBytes) {
			return [][]byte{said}
		}
	}
	return nil
}

// within charges line with its newline when it fits under limit.
func (b *budget) within(line []byte, limit int) bool {
	cost := len(line) + 1
	if b.admitted+cost > limit {
		return false
	}
	b.admitted += cost
	return true
}

// progress is a piece's progress line: valid UTF-8 within the line bound
// at a stage of the wire's, so it encodes.
func progress(stage, piece string) []byte {
	line, err := builderprotocol.EncodeProgress(stage, piece)
	if err != nil {
		panic("builds: a log piece did not encode: " + err.Sentence())
	}
	return line
}

// logLines cuts a build's standard error into lines as it arrives
// (Locus.Executor.Log): each whole line is handed on as it forms, an
// unended one longer than maxLogLineBytes goes out as it is, and an empty
// one is no line. Nothing is kept but the line not yet ended.
type logLines struct {
	partial string
}

// add hands each line chunk ends to emit, in order; an error of emit stops
// the lines after it, and is answered.
func (l *logLines) add(chunk []byte, emit func(line string) error) error {
	data := l.partial + string(chunk)
	l.partial = ""
	lines := strings.Split(data, "\n")
	last := lines[len(lines)-1]
	if len(last) > maxLogLineBytes {
		last = ""
	} else {
		lines = lines[:len(lines)-1]
	}
	for _, line := range lines {
		if line == "" {
			continue
		}
		if err := emit(line); err != nil {
			return err
		}
	}
	l.partial = last
	return nil
}

// finish hands the line not yet ended, if any.
func (l *logLines) finish(emit func(line string) error) error {
	line := l.partial
	l.partial = ""
	if line == "" {
		return nil
	}
	return emit(line)
}
