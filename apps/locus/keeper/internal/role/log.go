// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package role

import (
	"io"
	"slices"

	"github.com/cyfr/locus/keeper/internal/logx"
)

// LogComponent names a role's lines: `[Locus] <level>: …` as text, and the
// `service` of each JSON line.
const LogComponent = "Locus"

// severity ranks LogLevels from the most severe: a role keeps a line whose
// level ranks at or above LOCUS_LOG_LEVEL's.
var severity = []string{"emergency", "alert", "critical", "error", "warning", "notice", "info", "debug"}

// Log is a role's log on its standard error: logx's lines, as JSON where
// LOCUS_LOG_FORMAT is json, of the levels LOCUS_LOG_LEVEL keeps.
type Log struct {
	out  *logx.Logger
	keep int
}

// NewLog is the log of level and format, LogLevels' and LogFormats' names,
// written to w.
func NewLog(w io.Writer, level, format string) *Log {
	return &Log{out: logx.NewWriter(w, LogComponent, format == "json"), keep: slices.Index(severity, level)}
}

func (l *Log) keeps(level string) bool { return slices.Index(severity, level) <= l.keep }

// Error logs an error line.
func (l *Log) Error(format string, args ...any) {
	if l.keeps("error") {
		l.out.Error(format, args...)
	}
}

// Warn logs a warning line.
func (l *Log) Warn(format string, args ...any) {
	if l.keeps("warning") {
		l.out.Warn(format, args...)
	}
}

// Info logs an informational line.
func (l *Log) Info(format string, args ...any) {
	if l.keeps("info") {
		l.out.Info(format, args...)
	}
}
