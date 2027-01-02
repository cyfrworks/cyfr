// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package logx writes cyfr-locus's log lines to stderr: plain text, or one
// JSON object per line where the operator has asked for it (FormatEnv), in the
// shape each role's own are (package role). Lines carry no backend output, and no
// environment value but the egress guard's own configuration, which its
// lines name (package guard): cyfr's fixed addresses and the private hosts.
package logx

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Logger writes leveled lines for one component.
type Logger struct {
	mu        sync.Mutex
	out       io.Writer
	json      bool
	component string
}

// FormatEnv is the operator's setting of every line's format, `json` for an
// object and text for anything else: a value that is neither is refused by the
// roles, which read it too.
const FormatEnv = "LOCUS_LOG_FORMAT"

// New returns a logger for component writing to stderr, in the format
// FormatEnv selects.
func New(component string) *Logger {
	return NewWriter(os.Stderr, component, isJSON())
}

func isJSON() bool { return strings.TrimSpace(os.Getenv(FormatEnv)) == "json" }

// NewWriter returns a logger writing to out.
func NewWriter(out io.Writer, component string, asJSON bool) *Logger {
	return &Logger{out: out, json: asJSON, component: component}
}

// Info logs an informational line.
func (l *Logger) Info(format string, args ...any) { l.write("info", format, args...) }

// Warn logs a warning.
func (l *Logger) Warn(format string, args ...any) { l.write("warning", format, args...) }

// Error logs an error.
func (l *Logger) Error(format string, args ...any) { l.write("error", format, args...) }

func (l *Logger) write(level, format string, args ...any) {
	message := fmt.Sprintf(format, args...)
	var line []byte
	if l.json {
		line, _ = json.Marshal(map[string]string{
			"timestamp": time.Now().UTC().Format(time.RFC3339Nano),
			"level":     level,
			"message":   message,
			"service":   l.component,
		})
		line = append(line, '\n')
	} else {
		line = []byte(fmt.Sprintf("[%s] %s: %s\n", l.component, level, message))
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	_, _ = l.out.Write(line)
}

// UntrustedMax is the most bytes of an untrusted word a line carries
// (Untrusted).
const UntrustedMax = 64

// Untrusted is a word a line carries from a party the keeper does not
// trust, a person's guest: quoted, so no byte of it ends the line or makes
// another, and cut to UntrustedMax bytes, its cut said.
func Untrusted(word string) string {
	if len(word) > UntrustedMax {
		return strconv.Quote(word[:UntrustedMax]) + " (cut at " + strconv.Itoa(UntrustedMax) + " bytes)"
	}
	return strconv.Quote(word)
}
