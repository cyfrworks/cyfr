// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package shell

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/cyfr/codex/internal/account"
	"github.com/cyfr/codex/internal/account/accounttest"
)

// fakeHome is a CYFR as the shell meets it, beside the directory and
// registry its people's accounts live at (accounts): the device channel,
// which admits a device by its hello (a sign_in request answered by a key
// the account's log lists, under the setup token or its door) and
// connects one under the certificate it issued, verifying every proof
// against the challenge it holds.
// It records every byte it receives, so a test can show no PIN or
// passphrase reached it.
type fakeHome struct {
	t        *testing.T
	srv      *httptest.Server
	accounts *accounttest.Service

	mu         sync.Mutex
	received   bytes.Buffer
	setupToken string
	setupUsed  bool
	// invitation is the code of an invitation this CYFR admits one new
	// person by, once.
	invitation     string
	invitationUsed bool
	// redeemedBy is the account that spent the invitation, whose
	// installation that redemption listed.
	redeemedBy string
	// invitationPause answers an invitation's hello with a pause.
	invitationPause      bool
	invitationForAnother bool
	// lostBefore closes the next hello's connection once its answer is
	// read, before anything is written; lostAfter once its admission is
	// written, before it is answered: a connection lost either side of
	// the commit.
	lostBefore, lostAfter bool
	// doorTells tells a hello the door refuses its refusal before the
	// close, as the CYFR's door does (Prima.Refusal's {:door, :denied}).
	doorTells bool
	// openDoor admits anyone.
	openDoor  bool
	members   map[string]bool
	clients   map[string]*fakeClient // by client id
	held      map[string]map[string]any
	requests  map[string]map[string]any // a hello's sign_in request by challenge
	hellos    []map[string]any
	ops       []string
	locked    []string
	confirmed []map[string]any
	pending   map[string]map[string]any // ref -> record
	waiting   map[string]map[string]any // ref -> a passkey a browser asks to add
	settled   []string                  // the refs a device said were decided
	// ticket, when set, is what an unlock's proof is answered in place of
	// the ticket for the session it reserved.
	ticket func(session string) map[string]any
	// onWaiting runs once a pairing.waiting read has taken its answer,
	// under the home's lock, as a change the CYFR makes right after it.
	onWaiting    func(ref string)
	asked        map[string]map[string]any // challenge -> the confirm request answered
	capabilities [][]string
	unlockSeq    int
	conns        []*websocket.Conn
	closeWith    websocket.StatusCode
	stalled      chan struct{}
	shapes       []string
	// stale is a certificate this CYFR will not take any more (4408).
	stale func(cert map[string]any) bool
	// refuseProofs refuses every connect's proof (4401), made as it is.
	refuseProofs bool
	// answering runs as an intent's answer is to be sent, holding nothing.
	answering func(op string, args map[string]any)
	// standing is how many channels stand: a session lives only on one.
	standing int
	// down drops every request but the channel's unanswered, as a CYFR
	// that stopped does, and downAsked counts the requests it dropped.
	down      atomic.Bool
	downAsked atomic.Int32
}

// fakeClient is one device admitted here: its key and the certificate it
// connects under now.
type fakeClient struct {
	id, athanor, identifier string
	pub                     []byte
	cert                    map[string]any
	revoked                 bool
}

// doorRefusal is the sentence the CYFR's door refuses one it has not let
// in with (apps/prima/lib/prima/refusal.ex).
const doorRefusal = "This CYFR has not let you in. Whoever runs it can let you in."

func newFakeHome(t *testing.T) *fakeHome {
	h := &fakeHome{t: t, accounts: accounttest.New(t), setupToken: strings.Repeat("ab", 32), members: map[string]bool{},
		clients: map[string]*fakeClient{}, held: map[string]map[string]any{}, requests: map[string]map[string]any{},
		pending: map[string]map[string]any{}, waiting: map[string]map[string]any{}}
	mux := http.NewServeMux()
	mux.HandleFunc("/device/websocket", h.channel)
	mux.HandleFunc("/", func(w http.ResponseWriter, _ *http.Request) {
		if !h.down.Load() {
			http.NotFound(w, nil)
			return
		}
		h.downAsked.Add(1)
		if conn, _, err := http.NewResponseController(w).Hijack(); err == nil {
			conn.Close()
		}
	})
	h.srv = httptest.NewServer(mux)
	t.Cleanup(h.srv.Close)
	t.Cleanup(func() {
		h.mu.Lock()
		defer h.mu.Unlock()
		for _, s := range h.shapes {
			t.Errorf("an entry's fields are not the fixture's: %s", s)
		}
	})
	return h
}

func (h *fakeHome) address() string { return h.srv.URL }

// setupOpen is whether no one is set up here yet, as a box's screen reads
// it: no setup was spent and no one is a member.
func (h *fakeHome) setupOpen(context.Context) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return !h.setupUsed && len(h.members) == 0
}

func reply(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func randomB64(n int) string {
	b := make([]byte, n)
	_, _ = rand.Read(b)
	return b64(b)
}

func (h *fakeHome) issue(m map[string]any) map[string]any {
	nonce := randomB64(32)
	c := map[string]any{"protocol": ProofProtocol, "home": h.address(), "nonce": nonce,
		"expires_at": json.Number(strconv.FormatInt(time.Now().Add(time.Minute).UnixMilli(), 10))}
	for k, v := range m {
		c[k] = v
	}
	h.held[nonce] = c
	return c
}

// verify holds proof to the challenge held under its nonce, once: the same
// fields, and a signature by the key it names.
func (h *fakeHome) verify(proof map[string]any, purpose string) (map[string]any, bool) {
	var held map[string]any
	if purpose == "lock" {
		held = without(proof, "sig")
	} else {
		nonce, _ := proof["nonce"].(string)
		held = h.held[nonce]
		delete(h.held, nonce)
	}
	if held == nil || held["purpose"] != purpose {
		return nil, false
	}
	a, _ := account.JCS(held)
	b, _ := account.JCS(without(proof, "sig"))
	key, _ := unb64(stringOf(proof, "device_key"))
	sig, _ := unb64(stringOf(proof, "sig"))
	if !bytes.Equal(a, b) || len(key) != 32 || !ed25519.Verify(key, b, sig) {
		return nil, false
	}
	return held, true
}

// certify issues c a new certificate, for a minute.
func (h *fakeHome) certify(c *fakeClient) map[string]any {
	now := time.Now().UnixMilli()
	c.cert = map[string]any{"protocol": CertificateProtocol, "kid": account.Kid(c.pub), "client_id": c.id,
		"identifier": c.identifier, "head": "sha256:" + strings.Repeat("0", 64), "athanor": c.athanor,
		"audience": h.address(), "not_before": json.Number(strconv.FormatInt(now, 10)),
		"expires_at": json.Number(strconv.FormatInt(now+60_000, 10)), "sig": randomB64(64)}
	return c.cert
}

// channel is the device channel: a hello, its sign_in request and the
// device's answer, then the admission; or a connect (or a renewal) under a
// certificate issued here; then its challenge and proof, the standing, and
// the intents the shell sends.
func (h *fakeHome) channel(w http.ResponseWriter, r *http.Request) {
	conn, err := websocket.Accept(w, r, nil)
	if err != nil {
		return
	}
	h.mu.Lock()
	h.conns = append(h.conns, conn)
	h.mu.Unlock()
	ctx := context.Background()
	read := func() map[string]any {
		_, raw, err := conn.Read(ctx)
		if err != nil {
			return nil
		}
		h.mu.Lock()
		h.received.Write(raw)
		h.mu.Unlock()
		var m map[string]any
		dec := json.NewDecoder(bytes.NewReader(raw))
		dec.UseNumber()
		_ = dec.Decode(&m)
		return m
	}
	send := func(m map[string]any) {
		m["protocol"] = DeviceProtocol
		raw, _ := json.Marshal(m)
		_ = conn.Write(ctx, websocket.MessageText, raw)
	}
	m := read()
	if m != nil && m["type"] == "hello" {
		code := h.hello(m, read, send)
		if code != 0 {
			conn.Close(code, "refused")
			return
		}
		m = read()
	}
	if m == nil || (m["type"] != "connect" && m["type"] != "renew") {
		conn.Close(4400, "unauthenticated")
		return
	}
	purpose := m["type"].(string)
	cert, _ := m["certificate"].(map[string]any)
	h.mu.Lock()
	c := h.clients[stringOf(m, "client_id")]
	code := h.closeWith
	switch {
	case c == nil:
		// As the CYFR answers a client it holds no row for: it has no key
		// to challenge (unchallengeable).
		code = 4401
	case c.revoked:
		code = 4403
	case purpose == "connect" && jcsString(cert) != jcsString(c.cert):
		code = 4408
	case purpose == "connect" && h.stale != nil && h.stale(cert):
		code = 4408
	}
	var challenge map[string]any
	if code == 0 {
		// As the CYFR binds it: to the home the certificate names.
		challenge = h.issue(map[string]any{"purpose": purpose, "home": stringOf(cert, "audience"), "athanor": c.athanor,
			"client_id": c.id, "device_key": b64(c.pub)})
	}
	h.mu.Unlock()
	if code != 0 {
		conn.Close(code, "refused")
		return
	}
	send(map[string]any{"type": "challenge", "challenge": challenge})
	m = read()
	h.mu.Lock()
	proof, _ := m["proof"].(map[string]any)
	_, ok := h.verify(proof, purpose)
	ok = ok && !h.refuseProofs
	var renewed map[string]any
	if ok && purpose == "renew" {
		renewed = h.certify(c)
	}
	h.mu.Unlock()
	if !ok {
		conn.Close(4401, "unauthenticated")
		return
	}
	if renewed != nil {
		send(map[string]any{"type": "certificate", "certificate": renewed})
	}
	binding := map[string]any{"athanor": c.athanor, "client_id": c.id, "device_key": b64(c.pub)}
	send(map[string]any{"type": "standing", "client_id": c.id, "athanor": c.athanor, "expires_at": c.cert["expires_at"]})
	// As the CYFR's channel: closed 4408 at the instant the certificate
	// it stands under expires unrenewed, and the standing read again at
	// each report and each intent, a client whose standing ended told its
	// pairing is revoked and closed 4403.
	done := make(chan struct{})
	defer close(done)
	h.mu.Lock()
	h.standing++
	h.mu.Unlock()
	defer func() {
		h.mu.Lock()
		h.standing--
		h.mu.Unlock()
	}()
	go h.closeAtExpiry(conn, c, done)
	end := func(code websocket.StatusCode) {
		if code == 4403 {
			send(map[string]any{"type": "revoke", "client_id": c.id})
			conn.Close(code, "forbidden")
			return
		}
		conn.Close(code, "unauthenticated")
	}
	for {
		h.mu.Lock()
		stalled := h.stalled
		h.mu.Unlock()
		if stalled != nil {
			// A link the network silently drops: the connection stays open
			// and nothing is read, so no pong answers the shell's ping.
			<-stalled
			return
		}
		m := read()
		if m == nil {
			return
		}
		switch m["type"] {
		case "capabilities":
			if code := h.stands(c); code != 0 {
				end(code)
				return
			}
			var caps []string
			for _, c := range m["capabilities"].([]any) {
				caps = append(caps, c.(string))
			}
			h.mu.Lock()
			h.capabilities = append(h.capabilities, caps)
			h.mu.Unlock()
		case "intent":
			if code := h.stands(c); code != 0 {
				send(map[string]any{"type": "answer", "id": m["id"], "error": standingRefusal(code)})
				end(code)
				return
			}
			result, refusal := h.intent(stringOf(m, "operation"), m["args"].(map[string]any), binding)
			h.mu.Lock()
			answering := h.answering
			h.mu.Unlock()
			if answering != nil {
				answering(stringOf(m, "operation"), m["args"].(map[string]any))
			}
			answer := map[string]any{"type": "answer", "id": m["id"]}
			if refusal != nil {
				answer["error"] = refusal
			} else {
				answer["result"] = result
			}
			send(answer)
		case "renew":
			h.mu.Lock()
			challenge := h.issue(map[string]any{"purpose": "renew", "athanor": c.athanor, "client_id": c.id, "device_key": b64(c.pub)})
			h.mu.Unlock()
			send(map[string]any{"type": "challenge", "challenge": challenge})
		case "proof":
			h.mu.Lock()
			proof, _ := m["proof"].(map[string]any)
			_, ok := h.verify(proof, "renew")
			var cert map[string]any
			if ok {
				cert = h.certify(c)
			}
			h.mu.Unlock()
			if !ok {
				conn.Close(4401, "unauthenticated")
				return
			}
			send(map[string]any{"type": "certificate", "certificate": cert})
		}
	}
}

// stands reads c's standing again, as the CYFR does at each report and
// intent: 4403 for a client whose standing ended, 4408 for a certificate
// expired unrenewed, 0 for one that stands.
func (h *fakeHome) stands(c *fakeClient) websocket.StatusCode {
	h.mu.Lock()
	defer h.mu.Unlock()
	switch {
	case c.revoked:
		return 4403
	case !time.Now().Before(expiresAt(c.cert)):
		return 4408
	}
	return 0
}

// standingRefusal is the error an intent is answered with before the
// close code: the class and the CYFR's sentence for it.
func standingRefusal(code websocket.StatusCode) map[string]any {
	if code == 4403 {
		return map[string]any{"class": "forbidden", "message": "This device's pairing was revoked"}
	}
	return map[string]any{"class": "unauthenticated", "message": "The device's certificate has expired; renew it"}
}

// closeAtExpiry closes conn 4408 when the certificate c stands under
// expires unrenewed, until done; a renewal moves the instant.
func (h *fakeHome) closeAtExpiry(conn *websocket.Conn, c *fakeClient, done <-chan struct{}) {
	for {
		h.mu.Lock()
		at := expiresAt(c.cert)
		h.mu.Unlock()
		t := time.NewTimer(time.Until(at))
		select {
		case <-done:
			t.Stop()
			return
		case <-t.C:
		}
		if h.stands(c) == 4408 {
			conn.Close(4408, "unauthenticated")
			return
		}
	}
}

func expiresAt(cert map[string]any) time.Time {
	ms, _ := cert["expires_at"].(json.Number).Int64()
	return time.UnixMilli(ms)
}

// hello answers a hello: a sign_in request held for the key it names,
// which the account's log must list, then the device's answer verified
// over the request's digest, the person admitted (the setup token once, a
// member, or the open door), and the client
// paired or certified again. It answers the close code of a refusal.
func (h *fakeHome) hello(m map[string]any, read func() map[string]any, send func(map[string]any)) websocket.StatusCode {
	h.mu.Lock()
	h.hellos = append(h.hellos, m)
	h.mu.Unlock()
	identifier, kid := stringOf(m, "identifier"), stringOf(m, "kid")
	allowed := []string{"type", "protocol", "kid", "identifier", "holder_kind", "display_name", "admission"}
	for k := range m {
		if !contains(allowed, k) {
			return 4400
		}
	}
	if holder := stringOf(m, "holder_kind"); holder != "chip" && holder != "software" {
		return 4400
	}
	log := h.accounts.Log(identifier)
	state, err := account.Walk(log)
	if err != nil {
		return 4401
	}
	key, listed := state.Key(kid)
	if !listed || key.Alg != "ed25519" {
		return 4401
	}
	challenge := randomB64(32)
	request := map[string]any{"protocol": account.SignInProtocol, "purpose": "sign_in", "audience": h.address(),
		"challenge": challenge, "expires_at": time.Now().Add(5 * time.Minute).UnixMilli(), "return": h.address() + "/login"}
	send(map[string]any{"type": "sign_in_request", "request": request})
	answer := read()
	a, _ := answer["answer"].(map[string]any)
	r, _ := account.ReadRequest(request)
	digest, _ := r.Digest()
	sig, _ := unb64(stringOf(a, "sig"))
	if answer["type"] != "sign_in_answer" || a["challenge"] != challenge || a["kid"] != kid || !ed25519.Verify(key.Pub, digest, sig) {
		return 4401
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.lostBefore {
		h.lostBefore = false
		return websocket.StatusGoingAway
	}
	admission, _ := m["admission"].(map[string]any)
	switch {
	case admission["setup"] != nil:
		if admission["setup"] != h.setupToken || h.setupUsed {
			// As the CYFR tells a refused hello its sentence before the
			// close (device.json's refused vector).
			send(map[string]any{"type": "refused", "error": map[string]any{"class": "unauthenticated",
				"message": "This setup link no longer works. Ask whoever gave it to you for a new one. If this CYFR has let you in already, sign in with your passkey, a device you connected, or a sign-in method you linked."}})
			return 4403
		}
		h.setupUsed = true
	case admission["invitation"] != nil:
		if h.invitationForAnother {
			send(map[string]any{"type": "refused", "error": map[string]any{"class": "forbidden",
				"message": "This invitation is only for @ada, and you signed in with another account."}})
			return 4403
		}
		if h.invitationPause {
			send(map[string]any{"type": "refused", "error": map[string]any{"class": "unavailable",
				"message": "CYFR could not answer just now. Try again."}})
			return 1013
		}
		// The spent code brought again by the account that spent it, through
		// the installation that redemption listed, is the door's to decide,
		// as the CYFR does: a redemption whose answer was lost.
		if h.invitationUsed && admission["invitation"] == h.invitation && h.redeemedBy == identifier {
			break
		}
		if admission["invitation"] != h.invitation || h.invitationUsed {
			send(map[string]any{"type": "refused", "error": map[string]any{"class": "unauthenticated",
				"message": "This invitation can no longer be used. Ask whoever invited you for a new one."}})
			return 4401
		}
		h.invitationUsed, h.redeemedBy = true, identifier
	case !h.members[identifier] && !h.openDoor:
		if h.doorTells {
			send(map[string]any{"type": "refused", "error": map[string]any{"class": "forbidden", "message": doorRefusal}})
		}
		return 4403
	}
	h.members[identifier] = true
	var c *fakeClient
	for _, existing := range h.clients {
		if existing.identifier == identifier && bytes.Equal(existing.pub, key.Pub) && !existing.revoked {
			c = existing
		}
	}
	if c == nil {
		c = &fakeClient{id: fmt.Sprintf("pcl_%d", len(h.clients)+1), athanor: "ath_" + identifier[4:12], identifier: identifier, pub: key.Pub}
		h.clients[c.id] = c
	}
	cert := h.certify(c)
	if h.lostAfter {
		h.lostAfter = false
		return websocket.StatusGoingAway
	}
	send(map[string]any{"type": "admitted", "client_id": c.id, "certificate": cert,
		"standing": map[string]any{"client_id": c.id, "athanor": c.athanor, "expires_at": cert["expires_at"]}})
	return 0
}

func contains(list []string, s string) bool {
	for _, v := range list {
		if v == s {
			return true
		}
	}
	return false
}

func jcsString(v any) string {
	raw, _ := json.Marshal(v)
	d, _ := account.Decode(raw)
	out, _ := account.JCS(d)
	return string(out)
}

func (h *fakeHome) intent(op string, args, binding map[string]any) (any, any) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.ops = append(h.ops, op)
	bound := func(purpose string, extra map[string]any) map[string]any {
		m := map[string]any{"purpose": purpose}
		for k, v := range binding {
			m[k] = v
		}
		for k, v := range extra {
			m[k] = v
		}
		return h.issue(m)
	}
	switch op {
	case "session.unlock":
		if proof, ok := args["proof"].(map[string]any); ok {
			held, ok := h.verify(proof, "unlock")
			if !ok {
				return nil, map[string]any{"class": "unauthenticated"}
			}
			if h.ticket != nil {
				return h.ticket(stringOf(held, "session_id")), nil
			}
			return map[string]any{"ticket": "TICKET-" + stringOf(held, "session_id"), "session_id": held["session_id"], "expires_at": 1}, nil
		}
		h.unlockSeq++
		return map[string]any{"challenge": bound("unlock", map[string]any{"session_id": "ses_" + strconv.Itoa(h.unlockSeq)})}, nil
	case "session.lock":
		proof, _ := args["proof"].(map[string]any)
		if held, ok := h.verify(proof, "lock"); ok && held["client_id"] == binding["client_id"] {
			h.locked = append(h.locked, stringOf(held, "session_id"))
			return map[string]any{"locked": true}, nil
		}
		return nil, map[string]any{"class": "unauthenticated"}
	case "confirmation.pending":
		ref, _ := args["request"].(string)
		rec := h.pending[ref]
		if rec == nil {
			return map[string]any{"confirmations": []any{}}, nil
		}
		asker := rec["asker"]
		if asker == nil {
			asker = map[string]any{"name": "Prism"}
		}
		entry := map[string]any{"ref": ref, "operation": rec["operation"], "action": rec["operation"],
			"preview": rec["preview"], "asker": asker, "state": "pending",
			"expires_at": "2026-12-15T12:00:00Z", "methods": []any{"device"}, "words": rec["words"]}
		if one, ok := rec["one_step"]; ok {
			entry["one_step"] = one
		}
		return map[string]any{"confirmations": []any{entry}}, nil
	case "pairing.waiting":
		ref, _ := args["ref"].(string)
		rec := h.waiting[ref]
		if h.onWaiting != nil {
			h.onWaiting(ref)
		}
		if rec != nil {
			return map[string]any{"waiting": []any{rec}}, nil
		}
		return map[string]any{"waiting": []any{}}, nil
	case "pairing.settle":
		h.settled = append(h.settled, stringOf(args, "ref"))
		return map[string]any{"ref": args["ref"]}, nil
	case "confirmation.request":
		ref, _ := args["ref"].(string)
		rec := h.pending[ref]
		if rec == nil {
			return nil, map[string]any{"class": "not_found"}
		}
		raw, _ := account.JCS(rec)
		sum := sha256.Sum256(raw)
		challenge := b64([]byte(fmt.Sprintf("%032d", len(h.asked)+1)))
		request := map[string]any{"protocol": account.SignInProtocol, "purpose": "confirm",
			"audience": h.srv.URL, "challenge": challenge, "expires_at": time.Now().Add(time.Minute).UnixMilli(),
			"return": h.srv.URL + "/login", "subject": "sha256:" + hex.EncodeToString(sum[:])}
		if h.asked == nil {
			h.asked = map[string]map[string]any{}
		}
		h.asked[challenge] = map[string]any{"ref": ref, "request": request}
		return map[string]any{"request": request}, nil
	case "confirmation.confirm":
		answer, _ := args["answer"].(map[string]any)
		challenge, _ := answer["challenge"].(string)
		held := h.asked[challenge]
		delete(h.asked, challenge)
		if held == nil || held["ref"] != args["ref"] || !h.answered(held["request"].(map[string]any), answer, binding) {
			return nil, map[string]any{"class": "unauthenticated", "message": "That answer does not confirm this change"}
		}
		h.confirmed = append(h.confirmed, map[string]any{"ref": args["ref"]})
		return map[string]any{"ref": args["ref"], "state": "confirmed"}, nil
	}
	return nil, map[string]any{"class": "unknown"}
}

// decided is the refs a device said were decided.
func (h *fakeHome) decided() []string {
	h.mu.Lock()
	defer h.mu.Unlock()
	return slices.Clone(h.settled)
}

// answered is whether answer is the device's signature, by the key the
// channel's binding names, over request's digest (Prima.SignIn).
func (h *fakeHome) answered(request, answer, binding map[string]any) bool {
	r, err := account.ReadRequest(request)
	if err != nil {
		return false
	}
	digest, _ := r.Digest()
	key, err := unb64(stringOf(binding, "device_key"))
	if err != nil || len(key) != ed25519.PublicKeySize {
		return false
	}
	sig, err := unb64(stringOf(answer, "sig"))
	if err != nil {
		return false
	}
	return answer["kid"] == account.Kid(key) && ed25519.Verify(ed25519.PublicKey(key), digest, sig)
}

// stall makes every open channel stop reading without closing, as a link
// the network drops does; the handlers return when the test ends.
func (h *fakeHome) stall(t *testing.T) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.stalled == nil {
		h.stalled = make(chan struct{})
		stalled := h.stalled
		t.Cleanup(func() { close(stalled) })
	}
}

// closeChannels closes every open channel with code, as the CYFR ends a
// client's standing.
func (h *fakeHome) closeChannels(code websocket.StatusCode) {
	h.mu.Lock()
	conns := h.conns
	h.conns = nil
	h.mu.Unlock()
	for _, c := range conns {
		c.Close(code, "standing ended")
	}
}

// endStanding ends every client's standing here with no announcement to
// the open channels, which hear it when they read the standing again.
func (h *fakeHome) endStanding() {
	h.mu.Lock()
	for _, c := range h.clients {
		c.revoked = true
	}
	h.mu.Unlock()
}

// revoke ends every client's standing here, as a revocation does.
func (h *fakeHome) revoke() {
	h.mu.Lock()
	for _, c := range h.clients {
		c.revoked = true
	}
	h.mu.Unlock()
	h.closeChannels(4403)
}

// restoreWithout is this CYFR restored from a copy made before any of its
// devices was added: it holds none of them, and no channel stands.
func (h *fakeHome) restoreWithout() {
	h.mu.Lock()
	h.clients = map[string]*fakeClient{"pcl_restored": {id: "pcl_restored", revoked: true}}
	h.mu.Unlock()
	h.closeChannels(websocket.StatusGoingAway)
}

// heard is whether the CYFR received s anywhere: a body, a header it
// reads, or a frame.
func (h *fakeHome) heard(s string) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return strings.Contains(h.received.String(), s)
}

func (h *fakeHome) opsSeen() []string {
	h.mu.Lock()
	defer h.mu.Unlock()
	return append([]string(nil), h.ops...)
}

func (h *fakeHome) hellosSeen() []map[string]any {
	h.mu.Lock()
	defer h.mu.Unlock()
	return append([]map[string]any(nil), h.hellos...)
}

// account makes an account at the CYFR's directory with one device key
// of its own, named name, and answers its identifier, that device's
// private key and the recovery key.
func (h *fakeHome) account(t *testing.T, name string) (string, ed25519.PrivateKey, ed25519.PrivateKey) {
	t.Helper()
	_, dev, _ := ed25519.GenerateKey(nil)
	c, err := account.Directory{URL: h.accounts.URL()}.Config(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	a, _, key, err := account.Begin(c, name, "", dev.Public().(ed25519.PublicKey), time.Now().UnixMilli())
	if err != nil {
		t.Fatal(err)
	}
	if err := account.Submit(context.Background(), &a, key, func() int64 { return time.Now().UnixMilli() }, nil,
		func(account.Attempt) error { return nil }); err != nil {
		t.Fatal(err)
	}
	return a.Identifier, dev, key
}

// approve adds pub to identifier's account, signed by dev, a device the
// account lists, as another device of the person's does.
func (h *fakeHome) approve(t *testing.T, identifier string, dev ed25519.PrivateKey, pub []byte) {
	t.Helper()
	err := account.Approve(context.Background(), account.Directory{URL: h.accounts.URL()}, identifier,
		dev.Public().(ed25519.PublicKey), func(m []byte) []byte { return ed25519.Sign(dev, m) }, account.DeviceKey(pub), time.Now().UnixMilli())
	if err != nil {
		t.Fatal(err)
	}
}
