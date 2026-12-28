// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/url"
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

// mostAnswered is the most that is read of what the directory answers.
const mostAnswered = 1 << 20

// answers is nil where the directory answers, and why it does not: nothing
// came back whole in time, or what came is a fault of its own. Why is said
// without the address that was asked, which is said beside it.
func (d *directory) answers(ctx context.Context) error {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, d.url+directoryPage, nil)
	if err != nil {
		return errors.New("its address is none to ask")
	}
	answer, err := d.client.Do(request)
	if err != nil {
		return cause(err)
	}
	defer answer.Body.Close()
	// An answer that ends before its end, or not in time, is none.
	if _, err := io.Copy(io.Discard, io.LimitReader(answer.Body, mostAnswered)); err != nil {
		return fmt.Errorf("its answer did not come whole: %w", cause(err))
	}
	if answer.StatusCode >= http.StatusInternalServerError {
		return fmt.Errorf("it answered %s", answer.Status)
	}
	return nil
}

// cause is why asking failed, without what was asked: net/http says the
// address again with every failure.
func cause(err error) error {
	if asked := new(url.Error); errors.As(err, &asked) {
		return asked.Err
	}
	return err
}

// said is what is known of it now.
func (d *directory) said() operator.Directory {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.is
}
