// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"errors"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// The lives a teller may have.

// serves ends as it is told to.
func serves(p *fake) {
	<-p.told
	p.ends(0)
}

// idles ends by itself after a while, for being idle.
func idles(wait time.Duration, code int) func(*fake) {
	return func(p *fake) {
		select {
		case <-time.After(wait):
			p.ends(code)
		case <-p.told:
			p.ends(0)
		}
	}
}

// clings has to be killed.
func clings(p *fake) {
	<-p.killed
	p.ends(0)
}

// refuses says why, and ends with 78.
func refuses(p *fake) {
	p.said = "the floor is newer than the keyring"
	p.ends(78)
}

func TestAHomesTellerIsThereFromBeforeItUntilAfterIt(t *testing.T) {
	on(t, func(b bench) {
		b.machine.tells = []func(*fake){serves}
		b.enter().Leave()
		b.did("row waking", "teller", "start", "row open act")
		time.Sleep(Quiet)
		b.is(store.Closed)
		b.did("row draining", "terminate", "teller terminate", "row closed 7, not due")
	}, lives)
	// One that does not end is killed, and its home is not closed before.
	on(t, func(b bench) {
		b.machine.tells = []func(*fake){clings}
		b.enter().Leave()
		b.take()
		began := time.Now()
		if err := b.node.Close(b.Context(), "one"); err != nil {
			b.Error(err)
		}
		if took := time.Since(began); took != tellerStopsWithin {
			b.Errorf("it took %s", took)
		}
		b.did("row draining", "terminate", "teller terminate", "teller kill", "row closed 7, not due")
	}, lives)
}

func TestATellerThatEndsIsStartedAgainWhileItsHomeIsOpen(t *testing.T) {
	on(t, func(b bench) {
		b.machine.tells = []func(*fake){idles(10*time.Minute, 0), idles(time.Millisecond, 0), idles(time.Hour, 70), serves}
		visit := b.enter()
		b.take()
		// Idle, it is there again at once.
		time.Sleep(10 * time.Minute)
		b.did("teller")
		// One that has hardly begun was not idle.
		time.Sleep(tellerAgainAfter)
		b.did()
		time.Sleep(time.Millisecond)
		b.did("teller")
		// Nor was one that failed.
		time.Sleep(time.Hour)
		b.did()
		time.Sleep(tellerAgainAfter)
		b.did("teller")
		b.is(store.Open)
		visit.Leave()
	}, lives)
	// None is started for a home that is gone meanwhile.
	on(t, func(b bench) {
		b.machine.tells = []func(*fake){idles(time.Hour, 70)}
		visit := b.enter()
		time.Sleep(time.Hour)
		synctest.Wait()
		b.take()
		visit.Leave()
		if err := b.node.Close(b.Context(), "one"); err != nil {
			b.Error(err)
		}
		time.Sleep(time.Hour)
		b.did("row draining", "terminate", "row closed 7, not due")
	}, lives)
}

// What a teller refuses is its operator's to see to, and no opening of the
// home does without one.
func TestATellerThatRefusesClosesItsHomeUntilItsOperatorOpensIt(t *testing.T) {
	on(t, func(b bench) {
		b.machine.tells = []func(*fake){refuses, serves}
		if after := b.refused(); after != time.Minute {
			b.Errorf("told to come back after %s", after)
		}
		b.did("row waking", "teller", "start", "terminate", "row closed 0, reported")
		if !strings.Contains(b.log.String(), "the floor is newer than the keyring") {
			b.Errorf("its operator is told\n%s", b.log)
		}
		time.Sleep(24 * time.Hour)
		b.refused()
		b.did()
		if err := b.node.Open(b.Context(), "one"); err != nil {
			b.Error(err)
		}
		b.is(store.Open)
	}, silent, lives)
	// So is one that is started again beside a home that is open.
	on(t, func(b bench) {
		b.machine.tells = []func(*fake){idles(time.Hour, 0), refuses}
		visit := b.enter()
		b.take()
		time.Sleep(time.Hour)
		b.did("teller", "row draining", "terminate", "row closed 7, not due, reported")
		visit.Leave()
	}, lives)
}

// It may have refused before its home could hear of it, or as that ended, and
// is its operator's to see to all the same.
func TestATellerThatRefusesIsHeardHoweverItsHomeEnds(t *testing.T) {
	// Its cyfrd does not start, and takes a while to.
	on(t, func(b bench) {
		b.machine.tells = []func(*fake){refuses, serves}
		b.machine.slow, b.machine.fails = 100*time.Millisecond, errors.New("no such program")
		if after := b.refused(); after != time.Minute {
			b.Errorf("told to come back after %s", after)
		}
		b.did("row waking", "teller", "start", "row closed 0, reported")
		if log := b.log.String(); !strings.Contains(log, "the floor is newer than the keyring") || !strings.Contains(log, "no such program") {
			b.Errorf("its operator is told\n%s", log)
		}
		b.machine.slow, b.machine.fails = 0, nil
	}, lives)
	// It refuses as it is told to end, by its home's end or by its operator.
	for what, does := range map[string]func(bench){
		"by itself":       func(b bench) { time.Sleep(Quiet) },
		"by its operator": func(b bench) { _ = b.node.Close(b.Context(), "one") },
	} {
		on(t, func(b bench) {
			b.machine.tells = []func(*fake){func(p *fake) {
				<-p.told
				refuses(p)
			}}
			b.enter().Leave()
			b.take()
			does(b)
			b.did("row draining", "terminate", "teller terminate", "row closed 7, not due, reported")
			if !strings.Contains(b.log.String(), "the floor is newer") {
				b.Errorf("%s: its operator is told\n%s", what, b.log)
			}
		}, lives)
	}
}

// What a program started may be there after it: then the home has not ended
// well, and that is said.
func TestWhatIsLeftOfAHomeIsAFault(t *testing.T) {
	left := errors.New("its group is not empty")
	on(t, func(b bench) {
		b.enter().Leave()
		if err := b.node.Close(b.Context(), "one"); !errors.Is(err, left) {
			b.Errorf("it closed with %v", err)
		}
		if after := b.refused(); after != time.Second {
			b.Errorf("told to come back after %s", after)
		}
	}, func(p *fake) {
		p.left = left
		lives(p)
	})
	on(t, func(b bench) {
		b.machine.tells = []func(*fake){func(p *fake) {
			p.left = left
			serves(p)
		}}
		b.enter().Leave()
		if err := b.node.Close(b.Context(), "one"); !errors.Is(err, left) {
			b.Errorf("its teller closed with %v", err)
		}
	}, lives)
}

func TestAHomeWhoseTellerDoesNotStartBacksOff(t *testing.T) {
	on(t, func(b bench) {
		b.machine.tells = []func(*fake){nil, serves}
		if after := b.refused(); after != time.Second {
			b.Errorf("told to come back after %s", after)
		}
		b.did("row waking", "teller", "row closed 0")
		time.Sleep(time.Second)
		b.enter().Leave()
	}, lives)
	// One that does not start again has its home drained, which backs off.
	on(t, func(b bench) {
		b.machine.tells = []func(*fake){idles(time.Hour, 0), nil, serves}
		visit := b.enter()
		b.take()
		time.Sleep(time.Hour)
		b.did("teller", "row draining", "terminate", "row closed 7, not due")
		if after := b.refused(); after != time.Second {
			b.Errorf("told to come back after %s", after)
		}
		visit.Leave()
	}, lives)
}

// A home that does not open for want of a teller cannot say why, and its
// teller can.
func TestATellerThatFailsIsQuotedWhereItsHomeDoesNotOpen(t *testing.T) {
	fails := func(p *fake) {
		p.said = "policy.json is not its own to read"
		p.ends(1)
	}
	on(t, func(b bench) {
		b.machine.tells = []func(*fake){fails}
		if after := b.refused(); after != time.Second {
			b.Errorf("told to come back after %s", after)
		}
		if err := b.node.Open(b.Context(), "one"); err == nil || !strings.Contains(err.Error(), "ended with 75") || !strings.Contains(err.Error(), "policy.json") {
			b.Errorf("its operator is told %v", err)
		}
	}, func(p *fake) {
		time.Sleep(5 * time.Second)
		p.ends(75)
	})
	// Beside one that was open it is a fault of its own, and not the home's.
	on(t, func(b bench) {
		b.machine.tells = []func(*fake){func(p *fake) {
			time.Sleep(time.Hour)
			fails(p)
		}, serves}
		visit := b.enter()
		time.Sleep(2 * time.Hour)
		visit.Leave()
		if err := b.node.Close(b.Context(), "one"); err != nil {
			b.Error(err)
		}
		if log := b.log.String(); strings.Contains(log, "policy.json") || !strings.Contains(log, "a teller is started again") {
			b.Errorf("the log says\n%s", log)
		}
	}, lives)
}

// The last a program wrote of itself may be of who was in it, once anybody
// could be.
func TestOnlyAHomeThatNeverOpenedIsQuoted(t *testing.T) {
	for quoted, start := range map[bool]func(*fake){
		true: func(p *fake) {
			p.said = "its words"
			p.ends(70)
		},
		false: func(p *fake) {
			p.said = "its words"
			p.opens()
			time.Sleep(time.Second)
			p.ends(70)
		},
	} {
		on(t, func(b bench) {
			visit, err := b.node.Enter(b.Context(), host, someone)
			if err == nil {
				visit.Leave()
			}
			time.Sleep(time.Minute)
			synctest.Wait()
			if log := b.log.String(); strings.Contains(log, "its words") != quoted || !strings.Contains(log, "with 70") {
				b.Errorf("the log says\n%s", log)
			}
		}, start)
	}
}
