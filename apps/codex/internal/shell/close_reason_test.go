// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package shell

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func TestReview_LiveIdleChannelAnswersBothPeersPings(t *testing.T) {
	oldEvery, oldWithin := reportEvery.Get(), heardWithin.Get()
	reportEvery.Set(30 * time.Millisecond)
	heardWithin.Set(300 * time.Millisecond)
	t.Cleanup(func() { reportEvery.Set(oldEvery); heardWithin.Set(oldWithin) })
	home := newFakeHome(t)
	b := newBox(t, home, t.TempDir())
	setUpAndOpen(t, home, b)
	home.mu.Lock()
	peer := home.conns[len(home.conns)-1]
	initial := len(home.capabilities)
	home.mu.Unlock()
	for i := 0; i < 5; i++ {
		ctx, cancel := context.WithTimeout(context.Background(), time.Second)
		err := peer.Ping(ctx)
		cancel()
		if err != nil {
			t.Fatal(err)
		}
	}
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		home.mu.Lock()
		reports := len(home.capabilities) - initial
		home.mu.Unlock()
		if !b.shell.Unlocked() {
			t.Fatalf("a live idle box locked: %s", b.page())
		}
		if reports >= 10 {
			t.Logf("box remains unlocked after %d reports and five server pings", reports)
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("live idle box did not keep reporting")
}

func TestReview_CloseDuringReportPreservesReason(t *testing.T) {
	oldEvery, oldWithin := reportEvery.Get(), heardWithin.Get()
	reportEvery.Set(time.Millisecond)
	heardWithin.Set(time.Second)
	t.Cleanup(func() { reportEvery.Set(oldEvery); heardWithin.Set(oldWithin) })
	for _, tc := range []struct {
		name string
		code websocket.StatusCode
		want error
	}{{"revoked", 4403, ErrRevoked}, {"renew", 4408, ErrRenew}} {
		t.Run(tc.name, func(t *testing.T) {
			home := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				conn, err := websocket.Accept(w, r, nil)
				if err != nil {
					return
				}
				defer conn.CloseNow()
				if _, _, err := conn.Read(r.Context()); err == nil {
					_ = conn.Close(tc.code, tc.name)
				}
			}))
			defer home.Close()
			wrong := 0
			var first error
			for i := 0; i < 500; i++ {
				ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
				conn, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(home.URL, "http"), nil)
				if err != nil {
					cancel()
					t.Fatal(err)
				}
				c := &Channel{conn: conn, report: func() []string { return nil }, waiting: map[string]chan answer{}, done: make(chan struct{})}
				readDone, reportDone := make(chan struct{}), make(chan struct{})
				go func() { defer close(readDone); c.read() }()
				go func() { defer close(reportDone); c.reportLoop() }()
				select {
				case <-c.Done():
				case <-ctx.Done():
					t.Fatal("channel did not end")
				}
				if err := c.Err(); !errors.Is(err, tc.want) {
					wrong++
					if first == nil {
						first = err
					}
				}
				conn.CloseNow()
				<-readDone
				<-reportDone
				cancel()
			}
			if wrong != 0 {
				t.Errorf("%d of 500 closes with code %d lost %v; first error = %v", wrong, tc.code, tc.want, first)
			}
		})
	}
}

// Every close code device.json names is read as what the glass does after
// it: refused, revoked, renew, connect_again (the CYFR's opening closed:
// connect again as after a broken connection) and retry_later, which
// waits the retry_after_s its reason names when it names one; any other
// close is read as retry_later.
func TestCloseReason_EveryCloseCodeOfTheProtocol(t *testing.T) {
	var v struct {
		CloseCodes []struct {
			Name  string `json:"name"`
			Code  int    `json:"code"`
			Glass string `json:"glass"`
		} `json:"close_codes"`
	}
	fixture(t, "device.json", &v)
	read := func(code int, reason string) error {
		return closeReason(fmt.Errorf("read: %w", websocket.CloseError{Code: websocket.StatusCode(code), Reason: reason}))
	}
	unavailable := func(err error) bool {
		var refusing *RefusingError
		return errors.Is(err, ErrUnavailable) && !errors.As(err, &refusing)
	}
	if len(v.CloseCodes) == 0 {
		t.Fatal("device.json names no close code")
	}
	for _, c := range v.CloseCodes {
		got := read(c.Code, c.Name)
		ok := false
		switch c.Glass {
		case "refused":
			ok = errors.Is(got, ErrRefused)
		case "revoked":
			ok = errors.Is(got, ErrRevoked)
		case "renew":
			ok = errors.Is(got, ErrRenew)
		case "connect_again":
			ok = unavailable(got)
		case "retry_later":
			var refusing *RefusingError
			ok = unavailable(got) && errors.As(read(c.Code, "rate_limited; retry_after_s=7"), &refusing) && refusing.Seconds == 7
		default:
			t.Errorf("%s (%d): a glass outcome this test does not know: %q", c.Name, c.Code, c.Glass)
			continue
		}
		if !ok {
			t.Errorf("%s (%d) is read as %v, not %s", c.Name, c.Code, got, c.Glass)
		}
	}
	if got := read(4999, "unnamed"); !unavailable(got) {
		t.Errorf("a close the protocol does not name is read as %v, not retry_later", got)
	}
}
