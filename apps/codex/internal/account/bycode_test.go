// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package account_test

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/account/accounttest"
)

// signInAnswers is app_sign_in.json's answers: what the account lists, the
// key offered and the keys known, and the kid that answers.
type signInAnswers struct {
	Answers []struct {
		Name    string   `json:"name"`
		Offered string   `json:"offered"`
		Known   []string `json:"known"`
		Listed  []string `json:"listed"`
		Kid     string   `json:"kid"`
		Added   bool     `json:"added"`
	} `json:"answers"`
}

// deviceKeys is identity.json's device keys, by kid.
func deviceKeys(t *testing.T) map[string]account.Key {
	t.Helper()
	var v struct {
		Keys map[string]map[string]string `json:"keys"`
	}
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "tests", "fixtures", "identity.json"))
	if err != nil || json.Unmarshal(raw, &v) != nil {
		t.Fatal("identity.json does not read")
	}
	keys := map[string]account.Key{}
	for _, k := range v.Keys {
		if pub, ok := account.UnB64(k["public"], 32, 32); ok && k["alg"] == "ed25519" {
			keys[k["kid"]] = account.DeviceKey(pub)
		}
	}
	return keys
}

// recovered is an account at svc made by a recovery code, listing the device
// keys listed, added by that code: answers its identifier and the code.
func recovered(t *testing.T, svc *accounttest.Service, listed ...account.Key) (string, string) {
	t.Helper()
	secret := account.NewRecoverySecret()
	rk := account.RecoveryKey(secret)
	pub := rk.Public().(ed25519.PublicKey)
	d := account.Directory{URL: svc.URL(), Client: svc.Client()}
	genesis, err := account.Sign(account.Genesis(svc.URL(), [][]byte{pub}, 1_700_000_000_000, account.RecoverySigner(pub)), rk)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := d.Register(context.Background(), genesis); err != nil {
		t.Fatal(err)
	}
	identifier, _ := account.Identifier(genesis)
	for i, key := range listed {
		entry, err := account.Sign(account.Next(svc.State(t, identifier), "add_key", map[string]any{"key": key.Map()},
			1_700_000_000_001+int64(i), account.RecoverySigner(pub)), rk)
		if err != nil {
			t.Fatal(err)
		}
		svc.Append(t, identifier, entry)
	}
	code, err := account.EncodeRecoveryCode(identifier, secret)
	if err != nil {
		t.Fatal(err)
	}
	return identifier, code
}

// addBy adds key to the account the recovery code names, read from code.
func addBy(t *testing.T, d account.Directory, code []byte, key account.Key, known []string, now int64) (string, string, error) {
	t.Helper()
	r, err := account.ReadRecovery(code)
	if err != nil {
		return "", "", err
	}
	return account.AddByRecovery(context.Background(), d, r, key, known, now)
}

// The code typed is erased as it is read, whatever it is: a code, one with
// a typo, or none.
func TestReadRecovery_ErasesTheCodeTyped(t *testing.T) {
	svc := accounttest.New(t)
	_, code := recovered(t, svc)
	typo := []byte(code)
	typo[10] = map[bool]byte{true: '2', false: '3'}[typo[10] == '3']
	for name, typed := range map[string][]byte{"a code": []byte(code), "a typo": typo, "none": []byte("CYFR-ZZ")} {
		r, _ := account.ReadRecovery(typed)
		if !bytes.Equal(typed, make([]byte, len(typed))) {
			t.Errorf("%s: the bytes typed are %q after the reading", name, typed)
		}
		r.Erase()
	}
}

func TestAddByRecovery_AnswersAsTheFixtureSays(t *testing.T) {
	var v signInAnswers
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "tests", "fixtures", "app_sign_in.json"))
	if err != nil || json.Unmarshal(raw, &v) != nil || len(v.Answers) == 0 {
		t.Fatal("app_sign_in.json's answers do not read")
	}
	keys := deviceKeys(t)
	for _, a := range v.Answers {
		svc := accounttest.New(t)
		var listed []account.Key
		for _, kid := range a.Listed {
			listed = append(listed, keys[kid])
		}
		identifier, code := recovered(t, svc, listed...)
		before := len(svc.Log(identifier))
		typed := []byte(code)
		got, kid, err := addBy(t, account.Directory{URL: svc.URL(), Client: svc.Client()},
			typed, keys[a.Offered], a.Known, 1_800_000_000_000)
		if err != nil || got != identifier || kid != a.Kid {
			t.Fatalf("%s: answered %q %q %v, want %q %q", a.Name, got, kid, err, identifier, a.Kid)
		}
		if added := len(svc.Log(identifier)) - before; added != map[bool]int{true: 1, false: 0}[a.Added] {
			t.Fatalf("%s: %d entries added", a.Name, added)
		}
		if a.Added {
			if listed, ok := svc.State(t, identifier).Key(a.Offered); !ok || listed.Kind != "device" {
				t.Fatalf("%s: the offered key is not listed", a.Name)
			}
		}
	}
}

func TestAddByRecovery_RefusesWithNothingAdded(t *testing.T) {
	keys := deviceKeys(t)
	offered := keys["sha256:96aad24ea69f89ca7c75682731165eae5043b7395109b6246f21c3a4a72d1fb4"]
	svc := accounttest.New(t)
	identifier, code := recovered(t, svc)
	d := account.Directory{URL: svc.URL(), Client: svc.Client()}
	other, _ := account.EncodeRecoveryCode(identifier, account.NewRecoverySecret())
	typo := []byte(code)
	typo[10] = map[bool]byte{true: '2', false: '3'}[typo[10] == '3']
	for name, c := range map[string]struct {
		code string
		want error
	}{
		"not a code":                   {"hello", account.ErrNotACode},
		"a typo":                       {string(typo), account.ErrTypo},
		"a code the account lists not": {other, account.ErrCodeReplaced},
	} {
		if _, _, err := addBy(t, d, []byte(c.code), offered, nil, 1_800_000_000_000); !errors.Is(err, c.want) {
			t.Fatalf("%s: %v, want %v", name, err, c.want)
		}
	}
	if n := len(svc.Log(identifier)); n != 1 {
		t.Fatalf("the log holds %d entries, want its genesis alone", n)
	}
	svc.Down = true
	if _, _, err := addBy(t, d, []byte(code), offered, nil, 1_800_000_000_000); !errors.Is(err, account.ErrUnreachable) || errors.Is(err, account.ErrUnanswered) {
		t.Fatalf("an account service down before anything was sent: %v", err)
	}
}

func TestAddByRecovery_ALostAnswerIsSentAgainAndAnUnsettledOneSaysSo(t *testing.T) {
	keys := deviceKeys(t)
	offered := keys["sha256:96aad24ea69f89ca7c75682731165eae5043b7395109b6246f21c3a4a72d1fb4"]
	svc := accounttest.New(t)
	identifier, code := recovered(t, svc)
	d := account.Directory{URL: svc.URL(), Client: svc.Client()}
	svc.Lose = 1
	if _, kid, err := addBy(t, d, []byte(code), offered, nil, 1_800_000_000_000); err != nil || kid != offered.Kid {
		t.Fatalf("one answer lost: %q %v", kid, err)
	}
	// Every answer of an append lost on its way back: each send is kept, and
	// nothing settles whether the key is on the account.
	lost := &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
		resp, err := svc.Client().Transport.RoundTrip(r)
		if err == nil && strings.HasSuffix(r.URL.Path, "/append") {
			resp.Body.Close()
			return nil, errors.New("the answer was lost")
		}
		return resp, err
	})}
	other := keys["sha256:8e6ac8dc3d02066adc11da0e127a3d279c0b08bf0502607c1b7527ef575b96e4"]
	d = account.Directory{URL: svc.URL(), Client: lost}
	if _, _, err := addBy(t, d, []byte(code), other, nil, 1_800_000_000_001); !errors.Is(err, account.ErrUnanswered) {
		t.Fatalf("every answer lost: %v, want ErrUnanswered", err)
	}
	if _, ok := svc.State(t, identifier).Key(other.Kid); !ok {
		t.Fatal("the entry whose answers were lost is not on the log, as the stand-in keeps each")
	}
}

func TestAddByRecovery_ALogThatMovedAfterItsReadAddsNothing(t *testing.T) {
	keys := deviceKeys(t)
	svc := accounttest.New(t)
	identifier, code := recovered(t, svc)
	// Another device's entry lands between the read and the append: the
	// entry signed after that read is refused stale.
	_, secret, err := account.DecodeRecoveryCode(code)
	if err != nil {
		t.Fatal(err)
	}
	rk := account.RecoveryKey(secret)
	moved := false
	client := &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
		if strings.HasSuffix(r.URL.Path, "/append") && !moved {
			moved = true
			pub := rk.Public().(ed25519.PublicKey)
			entry, err := account.Sign(account.Next(svc.State(t, identifier), "add_key",
				map[string]any{"key": keys["sha256:c0b457972c5e2d262fe3f8a8ea495800ae605955b6710523d210262b47f5b48d"].Map()},
				1_750_000_000_000, account.RecoverySigner(pub)), rk)
			if err != nil {
				t.Error(err)
			}
			svc.Append(t, identifier, entry)
		}
		return svc.Client().Transport.RoundTrip(r)
	})}
	d := account.Directory{URL: svc.URL(), Client: client}
	offered := keys["sha256:96aad24ea69f89ca7c75682731165eae5043b7395109b6246f21c3a4a72d1fb4"]
	if _, _, err := addBy(t, d, []byte(code), offered, nil, 1_800_000_000_000); !errors.Is(err, account.ErrMoved) {
		t.Fatalf("%v, want ErrMoved", err)
	}
	if _, ok := svc.State(t, identifier).Key(offered.Kid); ok {
		t.Fatal("the offered key was added after all")
	}
}

type roundTrip func(*http.Request) (*http.Response, error)

func (f roundTrip) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }
