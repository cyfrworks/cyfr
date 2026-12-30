// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package route

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"net/http/httputil"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
)

const host = "home-01.example"

// raw is a home that answers each connection by hand, so that what reaches
// it is seen byte for byte.
type raw struct {
	*testing.T
	socket string
	// entered and left are the connections it has been given a place for.
	entered, left atomic.Int64
	err           error
	// full is why it takes no WebSocket.
	full error
	// over is closed once the home is gone.
	over chan struct{}
	// seen is what its router counted that came for no home.
	seen *Seen
}

func (r *raw) Enter(ctx context.Context, name string, _ netip.Addr) (homes.Visit, error) {
	if r.err != nil {
		return homes.Visit{Home: "abcdefghijklmnop"}, r.err
	}
	if name != host {
		return homes.Visit{}, homes.ErrUnknown
	}
	conn, err := new(net.Dialer).DialContext(ctx, "unix", r.socket)
	if err != nil {
		return homes.Visit{}, err
	}
	r.entered.Add(1)
	return homes.Visit{Home: "abcdefghijklmnop", Conn: conn, Over: r.over, Upgrade: func() error { return r.full }, Leave: func() { r.left.Add(1) }}, nil
}

// lingers is long enough here for what a home says last.
const lingers = 100 * time.Millisecond

// serves is a router before a home that has each connection answered so. It
// answers what the router wrote down, once all is over. One client may have as
// many connections as one may anywhere, or ofAClient.
func serves(t *testing.T, answer func(net.Conn, *bufio.Reader), ofAClient ...int) (home *raw, address string, wrote func() string) {
	t.Helper()
	home = &raw{T: t, socket: filepath.Join(t.TempDir(), "http.sock"), over: make(chan struct{}), seen: new(Seen)}
	listener, err := net.Listen("unix", home.socket)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { listener.Close() })
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go func() {
				defer conn.Close()
				answer(conn, bufio.NewReader(conn))
			}()
		}
	}()
	var log syncBuffer
	server := httptest.NewUnstartedServer(nil)
	written := slog.New(slog.NewJSONHandler(&log, nil))
	server.Config = NewServer(home, written, nil, home.seen)
	server.Config.Handler = newRouter(home, written, lingers, 10*time.Second, home.seen)
	server.Listener = bounds(server.Listener, mostConnections, append(ofAClient, mostOfAClient)[0], false)
	server.Start()
	t.Cleanup(server.Close)
	return home, server.Listener.Addr().String(), func() string {
		t.Helper()
		for deadline := time.Now().Add(5 * time.Second); home.entered.Load() != home.left.Load(); time.Sleep(time.Millisecond) {
			if time.Now().After(deadline) {
				t.Fatal("a place was never given back")
			}
		}
		server.Close()
		return log.String()
	}
}

type syncBuffer struct {
	mu sync.Mutex
	bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.Buffer.Write(p)
}

// says sends the bytes and answers what comes back.
func says(t *testing.T, address, request string) string {
	t.Helper()
	conn, err := net.Dial("tcp", address)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
	if _, err := io.WriteString(conn, request); err != nil {
		t.Fatal(err)
	}
	answer, err := io.ReadAll(conn)
	if err != nil {
		t.Error(err)
	}
	return string(answer)
}

// head reads a request's head.
func head(from *bufio.Reader) string {
	var head strings.Builder
	for {
		line, err := from.ReadString('\n')
		head.WriteString(line)
		if err != nil || line == "\r\n" {
			return head.String()
		}
	}
}

func TestTheHostnameIsTheOneThingThatIsRead(t *testing.T) {
	for given, want := range map[string]string{
		host: host, "HOME-01.Example": host, host + ":443": host, host + ":4001": host,
		host + ":": "", host + ":x": "", host + ":99999": "", host + ":-1": "", "": "", "[::1]:443": "", "::1": "",
		host + ".": host + ".", "x." + host: "x." + host, "127.0.0.1:80": "127.0.0.1",
	} {
		if got := hostname(given); got != want {
			t.Errorf("%q: %q", given, got)
		}
	}
}

func TestTheClientIsWhoTheProxySaysItIs(t *testing.T) {
	for _, one := range []struct {
		why, remote string
		named       []string
		client      string
	}{
		{"the proxy says nothing", "127.0.0.1:9", nil, "127.0.0.1"},
		{"it names one", "127.0.0.1:9", []string{"9.9.9.9"}, "9.9.9.9"},
		{"the client named others first", "127.0.0.1:9", []string{"1.1.1.1, 2.2.2.2, 9.9.9.9"}, "9.9.9.9"},
		{"the client said so by a header of its own", "127.0.0.1:9", []string{"1.1.1.1", "9.9.9.9"}, "9.9.9.9"},
		{"IPv6", "[::1]:9", []string{"2001:db8::1"}, "2001:db8::1"},
		{"IPv4 as IPv6 has it", "127.0.0.1:9", []string{"::ffff:9.9.9.9"}, "9.9.9.9"},
		{"with a zone", "127.0.0.1:9", []string{"fe80::1%eth0"}, "fe80::1"},
		{"the last is no address", "127.0.0.1:9", []string{"9.9.9.9, unknown"}, "127.0.0.1"},
		{"the last is nothing", "127.0.0.1:9", []string{"9.9.9.9,"}, "127.0.0.1"},
		{"it is a header of its own", "127.0.0.1:9", []string{"9.9.9.9\"; host=evil"}, "127.0.0.1"},
		{"the proxy is on a network", "[::ffff:10.0.0.2]:9", nil, "10.0.0.2"},
	} {
		got := client(&http.Request{RemoteAddr: one.remote, Header: http.Header{"X-Forwarded-For": one.named}})
		if got != netip.MustParseAddr(one.client) {
			t.Errorf("%s: %s", one.why, got)
		}
	}
}

// rewritten is the head that leaves for the home of one that came.
func rewritten(t *testing.T, came string) *http.Request {
	t.Helper()
	in, err := http.ReadRequest(bufio.NewReader(strings.NewReader(came)))
	if err != nil {
		t.Fatal(err)
	}
	in.RemoteAddr = "127.0.0.1:9"
	p := &httputil.ProxyRequest{In: in, Out: in.Clone(t.Context())}
	rewrite(p)
	return p.Out
}

func TestWhatAProxySaysIsSaidAnew(t *testing.T) {
	out := rewritten(t, "GET / HTTP/1.1\r\nHost: "+host+":8443\r\nForwarded: for=1.1.1.1;host=evil\r\nX-Forwarded-For: 1.1.1.1, 9.9.9.9\r\n"+
		"x-forwarded-host: evil\r\nX-FORWARDED-PROTO: http\r\nX-Forwarded-Port: 1\r\nX-Forwarded-Prefix: /x\r\nX-Forwarded-Server: evil\r\n"+
		"X-Forwarded-Ssl: off\r\nX-Forwarded-: x\r\nX-Forward: kept\r\nVia: kept\r\nCookie: a=b\r\nX-Real-Ip: kept\r\n\r\n")
	want := http.Header{
		"X-Forwarded-For": {"9.9.9.9"}, "X-Forwarded-Host": {host + ":8443"}, "X-Forwarded-Proto": {"https"},
		"X-Forward": {"kept"}, "Via": {"kept"}, "Cookie": {"a=b"}, "X-Real-Ip": {"kept"},
	}
	if fmt.Sprint(out.Header) != fmt.Sprint(want) || out.Host != host+":8443" {
		t.Errorf("the home is told %v, at %s", out.Header, out.Host)
	}
}

func TestWhatIsAskedForIsAskedForByteByByte(t *testing.T) {
	for _, uri := range []string{
		"/", "/a%2Fb/%41?q=%zz;a&b", "/a//b/../c/./d", "//double", "/a|b^c", "/?", "/a?", "/" + strings.Repeat("x", 5000),
		"/%E2%82%AC/€", "/a?b?c#d", "/hooks/a:b@c;d=e,f", "/?a=1&a=2&a=1",
	} {
		out := rewritten(t, "GET "+uri+" HTTP/1.1\r\nHost: "+host+"\r\n\r\n")
		if got := out.URL.RequestURI(); got != uri {
			t.Errorf("%s: %s", uri, got)
		}
		if out.URL.Host != host {
			t.Errorf("%s: of %s", uri, out.URL.Host)
		}
	}
}

// A request that names a host beside its Host names two, and is nobody's:
// whichever was chosen by, the other would be the way round it.
func TestARequestNamesOneHost(t *testing.T) {
	home, address, wrote := serves(t, func(net.Conn, *bufio.Reader) { t.Error("it reached a home") })
	refused := []string{
		"GET http://" + host + "/secret HTTP/1.1\r\nHost: other.example", "GET http://" + host + "/secret HTTP/1.1\r\nHost: " + host,
		"GET http://other.example/secret HTTP/1.1\r\nHost: " + host, "GET https://" + host + "/ HTTP/1.1\r\nHost: " + host,
		"GET http://user:secret@" + host + "/a?b HTTP/1.1\r\nHost: " + host, "OPTIONS http://" + host + " HTTP/1.1\r\nHost: " + host,
		"CONNECT " + host + ":443 HTTP/1.1\r\nHost: " + host, "GET * HTTP/1.1\r\nHost: " + host,
	}
	for _, request := range refused {
		answer := says(t, address, request+"\r\nConnection: close\r\n\r\n")
		if !strings.HasPrefix(answer, "HTTP/1.1 400 ") {
			t.Errorf("%s was answered %.60q", request, answer)
		}
	}
	if home.entered.Load() != 0 {
		t.Error("a home was woken for one of them")
	}
	if log := wrote(); strings.Contains(log, "secret") || strings.Count(log, `"home":"","status":"4xx"`) != len(refused) {
		t.Errorf("it is written down as %s", log)
	}
}

// net/http has an answer of its own for `OPTIONS *`, which is a request for
// a home as any is.
func TestARequestForAllPathsIsAHomes(t *testing.T) {
	came := make(chan string, 1)
	_, address, wrote := serves(t, func(conn net.Conn, from *bufio.Reader) {
		came <- head(from)
		_, _ = io.WriteString(conn, "HTTP/1.1 204 No Content\r\nAllow: GET\r\n\r\n")
	})
	for name, status := range map[string]string{host: "HTTP/1.1 204 ", "secret.example": "HTTP/1.1 421 "} {
		if answer := says(t, address, "OPTIONS * HTTP/1.1\r\nHost: "+name+"\r\nConnection: close\r\n\r\n"); !strings.HasPrefix(answer, status) {
			t.Errorf("%s was answered %s", name, answer)
		}
	}
	if got := <-came; !strings.HasPrefix(got, "OPTIONS * HTTP/1.1\r\nHost: "+host+"\r\n") {
		t.Errorf("the home was asked\n%s", got)
	}
	if log := wrote(); strings.Contains(log, "secret") || strings.Count(log, `"home":"","status":"4xx"`) != 1 || strings.Count(log, `"status":"2xx"`) != 1 {
		t.Errorf("it is written down as %s", log)
	}
}

func TestARequestAndItsAnswerGoThroughAsTheyAre(t *testing.T) {
	came := make(chan string, 1)
	// Neither a type nor a date: nobody else makes one up.
	const said = "HTTP/1.1 299 Fine\r\nX-Own: 1\r\nSet-Cookie: a=1\r\nSet-Cookie: b=2\r\nContent-Length: 6\r\n\r\n<html>"
	_, address, wrote := serves(t, func(conn net.Conn, from *bufio.Reader) {
		asked := head(from)
		body := make([]byte, 4)
		_, _ = io.ReadFull(from, body)
		came <- asked + string(body)
		_, _ = io.WriteString(conn, said)
	})
	answer := says(t, address, "POST /path-secret?query-secret HTTP/1.1\r\nHost: "+host+"\r\nX-Own: header-secret\r\nContent-Length: 4\r\nConnection: close\r\n\r\nbody")
	if want := "HTTP/1.1 299 status code 299\r\nContent-Length: 6\r\nSet-Cookie: a=1\r\nSet-Cookie: b=2\r\n" +
		"Strict-Transport-Security: max-age=63072000; includeSubDomains\r\nX-Own: 1\r\nConnection: close\r\n\r\n<html>"; answer != want {
		t.Errorf("it was answered\n%s", answer)
	}
	want := "POST /path-secret?query-secret HTTP/1.1\r\nHost: " + host + "\r\nContent-Length: 4\r\nX-Forwarded-For: 127.0.0.1\r\n" +
		"X-Forwarded-Host: " + host + "\r\nX-Forwarded-Proto: https\r\nX-Own: header-secret\r\nConnection: close\r\n\r\nbody"
	if got := <-came; got != want {
		t.Errorf("the home was asked\n%s", got)
	}

	var line map[string]any
	log := wrote()
	if err := json.Unmarshal([]byte(log), &line); err != nil {
		t.Fatalf("%v: %s", err, log)
	}
	if line["home"] != "abcdefghijklmnop" || line["status"] != "2xx" || line["bytes_in"] != float64(len(want)) || line["bytes_out"] != float64(len(said)) {
		t.Errorf("it is written down as %s", log)
	}
	// These and no other: what a request says is nobody's to keep.
	var names []string
	for name := range line {
		names = append(names, name)
	}
	slices.Sort(names)
	if !slices.Equal(names, []string{"bytes_in", "bytes_out", "home", "level", "ms", "msg", "status", "time"}) || strings.Contains(log, "secret") {
		t.Errorf("it is written down as %s", log)
	}
}

// contract is what contracts/vectors/transport_security.json has.
type contract struct {
	Value   string
	Hosts   []string
	Refused []string `json:"hosts_refused"`
}

func transportSecurity(t *testing.T) (c contract) {
	t.Helper()
	text, err := os.ReadFile("../../../contracts/vectors/transport_security.json")
	if err == nil {
		err = json.Unmarshal(text, &c)
	}
	if err != nil || c.Value == "" || len(c.Hosts) == 0 || len(c.Refused) == 0 {
		t.Fatalf("it reads as %v: %v", c, err)
	}
	return c
}

func TestABrowserIsKeptToTLSAtAHomeAndNeverAtThisMachine(t *testing.T) {
	c := transportSecurity(t)
	for _, hosts := range []struct {
		of   []string
		want []string
	}{{c.Refused, nil}, {c.Hosts, []string{c.Value}}} {
		for _, host := range hosts.of {
			for _, host := range []string{host, strings.ToUpper(host)} {
				// Whatever the home said, and however often.
				for _, said := range [][]string{nil, {c.Value}, {"max-age=1", c.Value}} {
					answer := http.Header{"Strict-Transport-Security": slices.Clone(said)}
					if keeps(answer, host); !slices.Equal(answer.Values("Strict-Transport-Security"), hosts.want) {
						t.Errorf("at %s, where the home says %q: %q", host, said, answer)
					}
				}
			}
		}
	}
}

func TestEachAnswerAtAHomesNameKeepsTheBrowserToTLSOnce(t *testing.T) {
	c := transportSecurity(t)
	const field = "Strict-Transport-Security: "
	for _, one := range []struct {
		what, says string
		status     string
	}{
		{"says nothing of it", "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", "200"},
		{"says it too", "HTTP/1.1 200 OK\r\n" + field + c.Value + "\r\nContent-Length: 0\r\n\r\n", "200"},
		{"says another", "HTTP/1.1 404 No\r\nstrict-transport-security: max-age=0\r\nContent-Length: 0\r\n\r\n", "404"},
		{"says two", "HTTP/1.1 200 OK\r\n" + field + "max-age=1\r\n" + field + c.Value + "\r\nContent-Length: 0\r\n\r\n", "200"},
		{"says nothing at all", "", "502"},
	} {
		_, address, _ := serves(t, func(conn net.Conn, from *bufio.Reader) {
			head(from)
			_, _ = io.WriteString(conn, one.says)
		})
		answer := says(t, address, "GET / HTTP/1.1\r\nHost: "+host+"\r\nConnection: close\r\n\r\n")
		once := strings.Count(strings.ToLower(answer), strings.ToLower(field)) == 1
		if !strings.HasPrefix(answer, "HTTP/1.1 "+one.status+" ") || !once || !strings.Contains(answer, field+c.Value+"\r\n") {
			t.Errorf("of a home that %s it was answered\n%s", one.what, answer)
		}
	}
}

// A home that has no such name says nothing for it, and nothing is said in its
// place.
func TestAHomeThatHasNoSuchNameKeepsNoBrowserToTLS(t *testing.T) {
	const field = "Strict-Transport-Security: "
	for _, said := range []string{"", field + transportSecurity(t).Value + "\r\n", field + "max-age=1\r\n" + field + "max-age=2\r\n"} {
		_, address, _ := serves(t, func(conn net.Conn, from *bufio.Reader) {
			head(from)
			_, _ = io.WriteString(conn, "HTTP/1.1 421 Misdirected Request\r\nX-Own: 1\r\n"+said+"Content-Length: 4\r\n\r\nnone")
		})
		answer := says(t, address, "GET / HTTP/1.1\r\nHost: "+host+"\r\nConnection: close\r\n\r\n")
		whole := strings.HasPrefix(answer, "HTTP/1.1 421 ") && strings.Contains(answer, "X-Own: 1\r\n") && strings.HasSuffix(answer, "\r\n\r\nnone")
		if !whole || strings.Contains(strings.ToLower(answer), strings.ToLower(field)) {
			t.Errorf("of a home that says %q it was answered\n%s", said, answer)
		}
	}
}

// Whether net/http makes one up depends on what it has of the body by then.
func TestNoTypeAndNoDateIsMadeUpForAHome(t *testing.T) {
	through := &passage{answer: http.Header{}}
	asked := httptest.NewRequest(http.MethodGet, "/", nil)
	asked = asked.WithContext(context.WithValue(asked.Context(), passageKey{}, through))
	if err := answered(&http.Response{Request: asked, StatusCode: 200, Header: http.Header{"Date": {"now"}}}); err != nil {
		t.Fatal(err)
	}
	if made, held := through.answer["Content-Type"]; !held || made != nil {
		t.Errorf("a type may be made up: %v", through.answer)
	}
	if _, held := through.answer["Date"]; held {
		t.Errorf("the home's own date is taken out: %v", through.answer)
	}
}

func TestNoTrailerIsAWayRoundWhatIsTakenOut(t *testing.T) {
	came := make(chan string, 1)
	_, address, _ := serves(t, func(conn net.Conn, from *bufio.Reader) {
		said := head(from)
		for !strings.HasSuffix(said, "0\r\n\r\n") {
			line, err := from.ReadString('\n')
			if said += line; err != nil {
				break
			}
		}
		came <- said
		_, _ = io.WriteString(conn, "HTTP/1.1 204 No Content\r\n\r\n")
	})
	says(t, address, "POST / HTTP/1.1\r\nHost: "+host+"\r\nTransfer-Encoding: chunked\r\nTrailer: X-Forwarded-Proto\r\nConnection: close, X-Forwarded-Host\r\n\r\n"+
		"4\r\nbody\r\n0\r\nX-Forwarded-Proto: http\r\n\r\n")
	if got := <-came; strings.Contains(got, "Trailer") || strings.Contains(got, "Proto: http\r") || !strings.Contains(got, "X-Forwarded-Host: "+host) {
		t.Errorf("the home was asked\n%s", got)
	}
}

func TestWhatNoHomeAnswersIsRefusedAndLeadsToNoOther(t *testing.T) {
	home, address, wrote := serves(t, func(net.Conn, *bufio.Reader) { t.Error("it reached a home") })
	ask := func(name string) (*http.Response, string) {
		request, err := http.NewRequest(http.MethodGet, "http://"+address+"/path-secret", nil)
		if err != nil {
			t.Fatal(err)
		}
		request.Host = name
		answer, err := http.DefaultClient.Do(request)
		if err != nil {
			t.Fatal(err)
		}
		defer answer.Body.Close()
		text, _ := io.ReadAll(answer.Body)
		return answer, string(text)
	}
	const tls = "Strict-Transport-Security"
	value := transportSecurity(t).Value
	for _, name := range []string{"other.example", "x." + host, host + ".", host + ":x", "127.0.0.1", "[::1]"} {
		if answer, _ := ask(name); answer.StatusCode != http.StatusMisdirectedRequest || answer.Header.Get("Retry-After") != "" || answer.Header.Values(tls) != nil {
			t.Errorf("%s: %d, %v", name, answer.StatusCode, answer.Header)
		}
	}
	// What came for no home is counted, and nothing else of it is kept.
	if unknown := home.seen.Unknown.Load(); unknown != 6 {
		t.Errorf("%d requests for no home are counted", unknown)
	}
	// What is over by itself is asked for again in a moment, and what somebody
	// has to see to first, as a home that is held, later.
	for after, seconds := range map[time.Duration]string{0: "1", time.Millisecond: "1", time.Second: "1", 1001 * time.Millisecond: "2", 59 * time.Second: "59", time.Minute: "60", time.Hour: "3600"} {
		home.err = &homes.Refused{Why: "why-secret", After: after}
		answer, text := ask(host)
		if answer.StatusCode != http.StatusServiceUnavailable || answer.Header.Get("Retry-After") != seconds || !slices.Equal(answer.Header.Values(tls), []string{value}) || strings.Contains(text, "secret") {
			t.Errorf("after %s: %d, %v, %s", after, answer.StatusCode, answer.Header, text)
		}
		when := map[bool]string{true: "Try again later.", false: "Try again in a moment."}[after >= time.Minute]
		if text != "This CYFR cannot be reached right now. "+when+"\n" {
			t.Errorf("after %s it says %q", after, text)
		}
	}
	if unknown := home.seen.Unknown.Load(); unknown != 6 {
		t.Errorf("a home that is not to be reached now is counted as none: %d", unknown)
	}
	home.err = errors.New("something else")
	if answer, _ := ask(host); answer.StatusCode != http.StatusServiceUnavailable {
		t.Errorf("%d", answer.StatusCode)
	}
	if home.entered.Load() != 0 {
		t.Error("a home was given a place for one of them")
	}
	if log := wrote(); strings.Contains(log, "secret") || strings.Count(log, `"home":"","status":"4xx"`) != 6 || strings.Count(log, `"home":"abcdefghijklmnop","status":"5xx"`) != 8 {
		t.Errorf("it is written down as %s", log)
	}
}

func TestWhoeverAskedAHomeThatEndsIsNotToldToAskAgain(t *testing.T) {
	_, address, wrote := serves(t, func(conn net.Conn, from *bufio.Reader) { head(from) })
	answer := says(t, address, "GET / HTTP/1.1\r\nHost: "+host+"\r\nConnection: close\r\n\r\n")
	if !strings.HasPrefix(answer, "HTTP/1.1 502 ") || strings.Contains(answer, "Retry-After") {
		t.Errorf("it was answered %s", answer)
	}
	if log := wrote(); !strings.Contains(log, `"status":"5xx"`) {
		t.Errorf("it is written down as %s", log)
	}
}

func TestAnAnswerWithTooLongAHeadIsNone(t *testing.T) {
	for bytes, status := range map[int]string{maxAnswerHead / 2: "HTTP/1.1 200 ", 2 * maxAnswerHead: "HTTP/1.1 502 "} {
		_, address, _ := serves(t, func(conn net.Conn, from *bufio.Reader) {
			head(from)
			_, _ = io.WriteString(conn, "HTTP/1.1 200 OK\r\nX-Own: "+strings.Repeat("a", bytes)+"\r\nContent-Length: 0\r\n\r\n")
		})
		if answer := says(t, address, "GET / HTTP/1.1\r\nHost: "+host+"\r\nConnection: close\r\n\r\n"); !strings.HasPrefix(answer, status) {
			t.Errorf("a head of %d bytes was answered %.40q", bytes, answer)
		}
	}
}

// What a home answers bit by bit comes bit by bit, and a home that ends in
// the middle does not look as if it were through.
func TestAnAnswerComesAsItIsGivenAndEndsAsItEnds(t *testing.T) {
	more := make(chan struct{})
	_, address, wrote := serves(t, func(conn net.Conn, from *bufio.Reader) {
		head(from)
		_, _ = io.WriteString(conn, "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\none")
		<-more
		_, _ = io.WriteString(conn, "two")
	})
	request, err := http.NewRequest(http.MethodGet, "http://"+address, nil)
	if err != nil {
		t.Fatal(err)
	}
	request.Host = host
	answer, err := (&http.Client{Timeout: 5 * time.Second}).Do(request)
	if err != nil {
		t.Fatal(err)
	}
	defer answer.Body.Close()
	first := make([]byte, 3)
	if _, err := io.ReadFull(answer.Body, first); err != nil || string(first) != "one" {
		t.Errorf("first %q, %v", first, err)
	}
	close(more)
	rest, err := io.ReadAll(answer.Body)
	if string(rest) != "two" || err == nil {
		t.Errorf("then %q, %v", rest, err)
	}
	if log := wrote(); !strings.Contains(log, `"status":"2xx"`) {
		t.Errorf("it is written down as %s", log)
	}
}

const upgrade = "GET /sync HTTP/1.1\r\nHost: " + host + "\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n" +
	"Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"

// upgraded is a connection to a home that answers the upgrade and goes on
// as goes has it.
func upgraded(t *testing.T, goes func(*net.UnixConn, *bufio.Reader)) (home *raw, conn *net.TCPConn, from *bufio.Reader) {
	t.Helper()
	home, address, _ := serves(t, func(conn net.Conn, from *bufio.Reader) {
		said := head(from)
		for _, want := range []string{"Connection: Upgrade\r\n", "Upgrade: websocket\r\n", "Sec-Websocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n", "X-Forwarded-Proto: https\r\n"} {
			if !strings.Contains(said, want) {
				t.Errorf("the home was asked without %q", want)
			}
		}
		_, _ = io.WriteString(conn, "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: x\r\n\r\n")
		goes(conn.(*net.UnixConn), from)
	})
	dialed, err := net.Dial("tcp", address)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { dialed.Close() })
	_ = dialed.SetDeadline(time.Now().Add(5 * time.Second))
	if _, err := io.WriteString(dialed, upgrade); err != nil {
		t.Fatal(err)
	}
	from = bufio.NewReader(dialed)
	if said := head(from); !strings.HasPrefix(said, "HTTP/1.1 101 ") || !strings.Contains(said, "Sec-Websocket-Accept: x\r\n") {
		t.Fatalf("it was answered %s", said)
	}
	return home, dialed.(*net.TCPConn), from
}

func TestAWebSocketGoesBothWaysAndEachWayEndsByItself(t *testing.T) {
	big := strings.Repeat("0123456789abcdef", 1<<16)
	// The client says all it has to say first, and hears the whole answer.
	home, conn, from := upgraded(t, func(conn *net.UnixConn, from *bufio.Reader) {
		said, err := io.ReadAll(from)
		if err != nil || string(said) != big {
			t.Errorf("the home heard %d bytes, %v", len(said), err)
		}
		_, _ = io.WriteString(conn, big+"end")
	})
	if home.left.Load() != 0 {
		t.Error("its place was given back while it goes on")
	}
	if _, err := io.WriteString(conn, big); err != nil {
		t.Fatal(err)
	}
	if err := conn.CloseWrite(); err != nil {
		t.Fatal(err)
	}
	if heard, err := io.ReadAll(from); err != nil || string(heard) != big+"end" {
		t.Errorf("the client heard %d bytes, %v", len(heard), err)
	}

	// The home does.
	heard := make(chan string, 1)
	_, conn, from = upgraded(t, func(conn *net.UnixConn, from *bufio.Reader) {
		_, _ = io.WriteString(conn, big)
		_ = conn.CloseWrite()
		said, _ := io.ReadAll(from)
		heard <- string(said)
	})
	if said, err := io.ReadAll(from); err != nil || string(said) != big {
		t.Errorf("the client heard %d bytes, %v", len(said), err)
	}
	if _, err := io.WriteString(conn, "late"); err != nil {
		t.Error(err)
	}
	_ = conn.CloseWrite()
	if said := <-heard; said != "late" {
		t.Errorf("the home heard %q", said)
	}
}

// A client may not wait for the answer to its upgrade before it goes on.
func TestWhatAClientSaysWithItsUpgradeIsNotLost(t *testing.T) {
	heard := make(chan string, 1)
	_, address, _ := serves(t, func(conn net.Conn, from *bufio.Reader) {
		head(from)
		_, _ = io.WriteString(conn, "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n")
		said, _ := io.ReadAll(from)
		heard <- string(said)
	})
	conn, err := net.Dial("tcp", address)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
	early := strings.Repeat("early ", 500)
	if _, err := io.WriteString(conn, upgrade+early); err != nil {
		t.Fatal(err)
	}
	if said := head(bufio.NewReader(conn)); !strings.HasPrefix(said, "HTTP/1.1 101 ") {
		t.Fatalf("it was answered %s", said)
	}
	if _, err := io.WriteString(conn, "and later"); err != nil {
		t.Fatal(err)
	}
	_ = conn.(*net.TCPConn).CloseWrite()
	if got := <-heard; got != early+"and later" {
		t.Errorf("the home heard %d bytes: %.40q", len(got), got)
	}
}

// A client may hear that the home has gone and go on as if it had not. What
// the home said last it has time to hear.
func TestAWebSocketIsOverAMomentAfterItsHome(t *testing.T) {
	for _, one := range []struct {
		why, last string
		// says no more is a client that has ended its side.
		saysNoMore bool
	}{{"the home says goodbye", "goodbye", false}, {"it says nothing", "", false}, {"nor does the client", "", true}} {
		t.Run(one.why, func(t *testing.T) {
			t.Parallel()
			last := one.last
			ends, ended := make(chan struct{}), make(chan struct{})
			home, conn, from := upgraded(t, func(conn *net.UnixConn, from *bufio.Reader) {
				<-ends
				_, _ = io.WriteString(conn, last)
				if last == "" {
					<-ended // What it left behind has its connection still.
				}
			})
			defer close(ended)
			if one.saysNoMore {
				_ = conn.CloseWrite()
			}
			close(ends)
			close(home.over)
			began := time.Now()
			if said, err := io.ReadAll(from); string(said) != last {
				t.Errorf("the client heard %q, %v", said, err)
			}
			// The client says nothing, and does not go.
			for home.left.Load() != 1 {
				if time.Since(began) > 4*time.Second {
					t.Fatal("its place was not given back")
				}
				time.Sleep(time.Millisecond)
			}
			if took := time.Since(began); took < lingers/2 {
				t.Errorf("it was over after %s", took)
			}
			if one.saysNoMore {
				return
			}
			// And neither side of it is there any more.
			_ = conn.SetDeadline(time.Now().Add(4 * time.Second))
			for {
				if _, err := io.WriteString(conn, "anybody?"); err != nil {
					if errors.Is(err, os.ErrDeadlineExceeded) {
						t.Error("the client may go on")
					}
					return
				}
				time.Sleep(time.Millisecond)
			}
		})
	}
}

func TestAWebSocketThatOneSideDropsIsOverForTheOther(t *testing.T) {
	gone := make(chan error, 1)
	home, conn, _ := upgraded(t, func(conn *net.UnixConn, from *bufio.Reader) {
		_, err := io.ReadAll(from)
		gone <- err
	})
	_ = conn.SetLinger(0) // Dropped, and not closed.
	conn.Close()
	select {
	case <-gone:
	case <-time.After(5 * time.Second):
		t.Error("the home was not told")
	}
	for deadline := time.Now().Add(5 * time.Second); home.left.Load() != 1; time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("its place was not given back")
		}
	}

	_, _, from := upgraded(t, func(*net.UnixConn, *bufio.Reader) {})
	if _, err := io.ReadAll(from); err != nil {
		t.Errorf("the home went, and the client is told %v", err)
	}
}
