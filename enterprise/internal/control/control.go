// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package control is how cyfr-hostd starts a home and hears it: the
// description it writes, the lines it reads, and what it does once the home
// has ended. contracts/vectors/host_control.json pins all of it for both
// sides, and this package's tests hold it to every section of that file.
package control

import (
	"fmt"
	"syscall"
)

// The descriptors a home is handed its description, its listener and its
// status pipe as.
const (
	DescriptionFD = 3
	ListenerFD    = 4
	StatusFD      = 5
)

const (
	// Version is the one version of the description there is.
	Version = 1
	// MaxDescription is the most bytes a description may have.
	MaxDescription = 262_144
	// MaxLine is the most bytes a status line may have, its end among them.
	MaxLine = 4_096
	// MaxSocketPath is the most bytes the path of a socket may have.
	MaxSocketPath = 107
	// MaxConnections is how many connections a home's listener takes at
	// once where its description says nothing of it. The rest wait.
	MaxConnections = 1_024
	// MaxPeerConnections is how many of them may be one peer's, which
	// cyfr-hostd is whoever it forwards for. The home closes any more.
	MaxPeerConnections = 512
)

// Command is what a home's program is started with.
func Command() []string {
	return []string{"serve", "--description", fmt.Sprintf("fd:%d", DescriptionFD)}
}

// Exit is how a home's process ended.
type Exit struct {
	// Code is its exit code, and means nothing when a signal ended it.
	Code int
	// Signal is what ended it, or 0.
	Signal syscall.Signal
}

func (e Exit) String() string {
	if e.Signal != 0 {
		return "by signal: " + e.Signal.String()
	}
	return fmt.Sprintf("with %d", e.Code)
}

// Then is what becomes of a home that has ended.
type Then string

const (
	// Wait leaves it closed until it is asked for.
	Wait Then = "wait"
	// BackOff starts it when it is asked for, later each time.
	BackOff Then = "back_off"
	// Retry starts it again by itself.
	Retry Then = "retry"
	// Report tells the operator, and never starts it by itself.
	Report Then = "report"
)

// Then is what the contract has for the exit: a code it does not list, and a
// signal, are faults of the home's as 70 is.
func (e Exit) Then() Then {
	if e.Signal != 0 {
		return BackOff
	}
	switch e.Code {
	case 0:
		return Wait
	case 75:
		return Retry
	case 76, 78:
		return Report
	default:
		return BackOff
	}
}
