// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"sync"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/operator"
)

const (
	// directoryEach is how often the account directory is asked whether it
	// answers, and directoryWithin how long it has to.
	directoryEach   = time.Minute
	directoryWithin = 10 * time.Second
	// directoryPage is what it is asked for: its own configuration, which is
	// of no person and of no home.
	directoryPage = "/account/config.json"
)

// directory is whether the account directory answers, which every home of
// the node asks who a person is: while it does not, no home learns anything
// new of an account, and none says so to its operator. It is asked as the
// node begins to serve and now and then after, with nothing of any home, and
// of what it answers nothing is kept but that it did.
type directory struct {
	url    string
	log    *slog.Logger
	client *http.Client

	mu sync.Mutex
	is operator.Directory
}

func newDirectory(url string, log *slog.Logger) *directory {
	return &directory{url: url, log: log, is: operator.Directory{URL: url}, client: &http.Client{
		Timeout: directoryWithin,
		// Where it sends whoever asks is no answer of its own to follow.
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}}
}

// watch asks at once, and again each while until ctx is over.
func (d *directory) watch(ctx context.Context) {
	for {
		d.ask(ctx)
		select {
		case <-ctx.Done():
			return
		case <-time.After(directoryEach):
		}
	}
}

// ask asks once, and writes down that it answers or does not where that is
// news: the first time, and each time it changes.
func (d *directory) ask(ctx context.Context) {
	why := d.answers(ctx)
	if ctx.Err() != nil {
		return // The node ends, which says nothing of the directory.
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.is.Asked && d.is.Answers == (why == nil) {
		// It is as it was, and why is what it is now.
		if why != nil {
			d.is.Why = why.Error()
		}
		return
	}
	d.is = operator.Directory{URL: d.url, Asked: true, Answers: why == nil, Since: time.Now()}
	if why == nil {
		d.log.Info("the account directory answers", "directory", d.url)
		return
	}
	d.is.Why = why.Error()
	d.log.Warn("the account directory does not answer", "directory", d.url, "why", d.is.Why)
}

// mostAnswered is the most bytes the directory may answer with.
const mostAnswered = 1 << 20

// Why the directory does not answer, in this program's own words and no
// others: what a server says of itself, and what Go says of what a server
// sent, may have in it whatever that server chose, which is written to the
// log and shown to whoever asks how the node stands.
var (
	errNotAsked   = errors.New("its address is none to ask")
	errLate       = errors.New("it did not answer in time")
	errSecured    = errors.New("its certificate or its TLS is not as it is to be")
	errUnnamed    = errors.New("its name leads to no address")
	errUnreached  = errors.New("no connection to it was made")
	errNoAnswer   = errors.New("what it sent is no answer")
	errTooLarge   = errors.New("its answer is larger than one is")
	errIncomplete = errors.New("its answer did not come whole")
)

// answers is nil where the directory answers, and why it does not: nothing
// came back whole in time, or what came is a fault of its own. Why is one of
// the sentences above, or the number of the status it answered with.
func (d *directory) answers(ctx context.Context) error {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, d.url+directoryPage, nil)
	if err != nil {
		return errNotAsked
	}
	answer, err := d.client.Do(request)
	if err != nil {
		return unasked(err)
	}
	defer answer.Body.Close()
	// One byte past the most, so that an answer of more is not read as one
	// that ended there.
	read, err := io.Copy(io.Discard, io.LimitReader(answer.Body, mostAnswered+1))
	switch {
	case read > mostAnswered:
		return errTooLarge
	case err != nil && unasked(err) == errLate:
		return errLate
	case err != nil || answer.ContentLength >= 0 && read != answer.ContentLength:
		return errIncomplete
	case answer.StatusCode >= http.StatusInternalServerError:
		return fmt.Errorf("it answered HTTP %d", answer.StatusCode)
	}
	return nil
}

// unasked is why asking failed, as one of the sentences this program has for
// it: what the failure itself says is not repeated.
func unasked(err error) error {
	var (
		late       interface{ Timeout() bool }
		unverified *tls.CertificateVerificationError
		header     tls.RecordHeaderError
		alert      tls.AlertError
		unnamed    *net.DNSError
		unreached  *net.OpError
	)
	switch {
	case errors.Is(err, context.DeadlineExceeded) || errors.As(err, &late) && late.Timeout():
		return errLate
	case errors.As(err, &unverified) || errors.As(err, &header) || errors.As(err, &alert):
		return errSecured
	case errors.As(err, &unnamed):
		return errUnnamed
	case errors.As(err, &unreached):
		return errUnreached
	}
	return errNoAnswer
}

// said is what is known of it now.
func (d *directory) said() operator.Directory {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.is
}
