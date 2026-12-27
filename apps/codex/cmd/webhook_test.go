// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/ops"
)

func TestParseArgsTemplate_Inline(t *testing.T) {
	got, err := parseArgsTemplate(`{"channel":"alerts"}`, "")
	if err != nil {
		t.Fatalf("unexpected err: %v", err)
	}
	if v, _ := got["channel"].(string); v != "alerts" {
		t.Errorf("want channel=alerts, got %v", got)
	}
}

func TestParseArgsTemplate_File(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "tmpl.json")
	if err := os.WriteFile(path, []byte(`{"v":9007199254740993}`), 0644); err != nil {
		t.Fatalf("write: %v", err)
	}

	got, err := parseArgsTemplate("", path)
	if err != nil {
		t.Fatalf("unexpected err: %v", err)
	}
	if v := got["v"]; v != json.Number("9007199254740993") {
		t.Errorf("want v=9007199254740993 exactly, got %v (%T)", v, v)
	}
}

func TestParseArgsTemplate_BothMutuallyExclusive(t *testing.T) {
	_, err := parseArgsTemplate(`{}`, "/tmp/x.json")
	if err == nil || !strings.Contains(err.Error(), "mutually exclusive") {
		t.Errorf("want mutually-exclusive error, got %v", err)
	}
}

func TestParseArgsTemplate_RefusesWhatIsNoObject(t *testing.T) {
	for _, text := range []string{`[1,2,3]`, `"just a string"`, `{not json`, `{"a":1,"a":2}`} {
		if _, err := parseArgsTemplate(text, ""); err == nil {
			t.Errorf("%q was taken as a webhook's arguments", text)
		}
	}
}

// A template never names webhook: a delivery fills that parameter.
func TestParseArgsTemplate_RefusesTheWebhookParameter(t *testing.T) {
	_, err := parseArgsTemplate(`{"webhook":{"x":1}}`, "")
	if err == nil || !strings.Contains(err.Error(), "webhook is the parameter a delivery fills") {
		t.Errorf("want the webhook parameter refused, got %v", err)
	}
}

func TestParseArgsTemplate_EmptyReturnsNil(t *testing.T) {
	got, err := parseArgsTemplate("", "")
	if err != nil {
		t.Fatalf("unexpected err: %v", err)
	}
	if got != nil {
		t.Errorf("want nil for empty, got %v", got)
	}
}

func TestParseArgsTemplate_EmptyObjectIsValid(t *testing.T) {
	got, err := parseArgsTemplate(`{}`, "")
	if err != nil {
		t.Fatalf("unexpected err: %v", err)
	}
	if got == nil || len(got) != 0 {
		t.Errorf("want empty map, got %v", got)
	}
}

// `cyfr webhook update` sends the function and the arguments by their
// names, and refuses a template that names webhook before any call.
func TestWebhookUpdate_SendsFunctionAndArgsTemplate(t *testing.T) {
	srv := newCLIServer(t, "", `{"name":"github-push"}`)
	if _, err := runCLI(t, srv, "webhook", "update", "github-push", "--target", "r:local.on-push",
		"--function", "api#on-push", "--args", `{"channel":"alerts"}`); err != nil {
		t.Fatalf("cyfr webhook update: %v", err)
	}
	want := map[string]any{"action": "update", "name": "github-push", "target_ref": "r:local.on-push",
		"function": "api#on-push", "args_template": map[string]any{"channel": "alerts"}}
	if name, args := srv.call(0); name != "webhook" || !reflect.DeepEqual(args, want) {
		t.Errorf("asked %s %v, want webhook %v", name, args, want)
	}

	refused := newCLIServer(t, "")
	if _, err := runCLI(t, refused, "webhook", "update", "github-push", "--args", `{"webhook":{}}`); err == nil || refused.count() != 0 {
		t.Errorf("a template naming webhook was sent (%d requests, %v)", refused.count(), err)
	}
}

// The server constructs the URL using CYFR_PUBLIC_URL on the server side
// (which is the only side that knows the real public URL when the CLI is
// pointed at a remote install). The CLI just renders whatever url/slug the
// server returns.

// A rotation says until when the old secret keeps working, the time the
// answer carries and the span from now to it, and how to end it now; a time
// it cannot read claims none.
func TestRenderWebhookRotated(t *testing.T) {
	saved := webhookNow
	t.Cleanup(func() { webhookNow = saved })
	webhookNow = func() time.Time { return time.Date(2026, 11, 14, 6, 0, 0, 0, time.UTC) }
	rotated := ops.WebhookRotateAnswer{
		Name:              "github-push",
		Slug:              "wh_abc",
		Url:               "https://cyfr.example.com/hooks/wh_abc",
		Secret:            "whsec_newvalue",
		PreviousExpiresAt: "2026-11-15T06:00:00.123456Z",
	}

	out := captureStdout(t, func() { renderWebhookRotated(rotated) })

	head := "Webhook 'github-push' rotated.\n\n" +
		"  URL:    https://cyfr.example.com/hooks/wh_abc\n" +
		"\n  New secret: whsec_newvalue\n\n" +
		"  Copy this secret now. It will not be shown again.\n"
	want := head + "  The old secret keeps working until 2026-11-15 06:00:00 UTC, 24 hours from now. To end it now, revoke the webhook: cyfr webhook revoke github-push\n"
	if out != want {
		t.Errorf("rotate printed:\n%s\nwant:\n%s", out, want)
	}

	rotated.PreviousExpiresAt = "soon"
	if out := captureStdout(t, func() { renderWebhookRotated(rotated) }); out != head {
		t.Errorf("rotate with no end time it reads printed:\n%s\nwant:\n%s", out, head)
	}
}

// A rotation is done, and its secret is shown this once whatever its answer
// looks like: an answer carrying only what its entry requires shows the
// secret and the webhook's address.
func TestWebhookRotate_ShowsTheSecretOfItsLeastAnswer(t *testing.T) {
	answer := contractAnswer(t, "webhook.rotate", "rotated", "least",
		map[string]any{"name": "ci", "url": "https://cyfr.example/hooks/wh_ci", "secret": "whsec_least"})
	out, err := runCLI(t, newCLIServer(t, "", answer), "webhook", "rotate", "ci")
	if err != nil || strings.Count(out, "whsec_least") != 1 || !strings.Contains(out, "New secret: whsec_least") ||
		!strings.Contains(out, "URL:    https://cyfr.example/hooks/wh_ci") {
		t.Errorf("printed %q, err = %v; want the secret once and the address", out, err)
	}
}

// An answer to a rotation this command line cannot read is printed whole,
// once, its secret included, with one line saying so, and the command
// exits 0: the secret it was given is never lost, nor shown twice.
func TestWebhookRotate_AnAnswerItCannotReadIsShownWholeOnce(t *testing.T) {
	answer := `{"name":"ci","slug":"wh_ci","url":null,"signing_secret":"whsec_renamed",` +
		`"rotated_at":"2026-11-14T06:00:00Z","previous_expires_at":"2026-11-15T06:00:00Z"}`
	for _, args := range [][]string{{"webhook", "rotate", "ci"}, {"webhook", "rotate", "ci", "--json"}} {
		// What the command printed, stdout and stderr together.
		out, err := runCLI(t, newCLIServer(t, "", answer), args...)
		if err != nil {
			t.Fatalf("cyfr %v: a completed rotation failed the command: %v", args, err)
		}
		if strings.Count(out, "whsec_renamed") != 1 {
			t.Errorf("cyfr %v: the secret is not shown exactly once: %q", args, out)
		}
		if want := "cyfr: CYFR's answer to webhook.rotate is not the shape this command line reads; shown as given."; !strings.Contains(out, want) {
			t.Errorf("cyfr %v printed %q, want %q in it", args, out, want)
		}
	}
}

// A webhook and the list are read as their entries declare them: the least
// answers show the webhook, and an answer that is not one is the command's
// error.
func TestWebhookGetAndList_ReadTheirAnswers(t *testing.T) {
	hook := contractAnswer(t, "webhook.get", "webhook", "least",
		map[string]any{"name": "ci", "url": "https://cyfr.example/hooks/wh_ci", "target_ref": "r:local.on-push", "function": "api#on-push"})
	out, err := runCLI(t, newCLIServer(t, "", hook), "webhook", "get", "ci")
	if err != nil || !strings.Contains(out, "Webhook: ci") || !strings.Contains(out, "URL:    https://cyfr.example/hooks/wh_ci") ||
		!strings.Contains(out, "Target:           r:local.on-push") {
		t.Errorf("get printed %q, err = %v", out, err)
	}

	out, err = runCLI(t, newCLIServer(t, "", webhookList(t, "ci")), "webhook", "list")
	if err != nil || !strings.Contains(out, "ci") || strings.Contains(out, "No webhooks") {
		t.Errorf("list printed %q, err = %v", out, err)
	}

	// In both output modes.
	for _, args := range [][]string{
		{"webhook", "get", "ci"}, {"webhook", "list"}, {"webhook", "get", "ci", "--json"}, {"webhook", "list", "--json"},
		{"key", "get", "ci"}, {"key", "list"}, {"key", "get", "ci", "--json"}, {"key", "list", "--json"},
	} {
		if _, err := runCLI(t, newCLIServer(t, "", `{"webhooks":[{"name":"ci"}],"keys":[{"name":"ci"}],"name":"ci"}`), args...); err == nil ||
			!strings.Contains(err.Error(), "is not the shape this command line reads") {
			t.Errorf("cyfr %v read an answer it cannot read: err = %v", args, err)
		}
	}
}

// webhookList is the declaration's least webhook list holding one least
// webhook for each name, as a server answers it.
func webhookList(t *testing.T, names ...string) string {
	t.Helper()
	var item map[string]any
	if err := json.Unmarshal([]byte(contractAnswer(t, "webhook.get", "webhook", "least", nil)), &item); err != nil {
		t.Fatal(err)
	}
	hooks := make([]any, 0, len(names))
	for _, name := range names {
		hook := map[string]any{}
		for key, value := range item {
			hook[key] = value
		}
		hook["name"] = name
		hooks = append(hooks, hook)
	}
	return contractAnswer(t, "webhook.list", "webhooks", "least",
		map[string]any{"webhooks": hooks, "count": len(hooks)})
}

// A span reads to the nearest minute, in hours and minutes.
func TestHoursAndMinutes(t *testing.T) {
	for d, want := range map[time.Duration]string{
		24*time.Hour + 20*time.Second: "24 hours",
		time.Hour:                     "1 hour",
		23*time.Hour + 59*time.Minute: "23 hours 59 minutes",
		61 * time.Minute:              "1 hour 1 minute",
		90 * time.Second:              "2 minutes",
		-time.Minute:                  "0 minutes",
	} {
		if got := hoursAndMinutes(d); got != want {
			t.Errorf("%v reads %q, want %q", d, got, want)
		}
	}
}

// The help says the old secret keeps working for a while after a rotation,
// that the answer says until when, and that revoking ends it now; and that
// a webhook answers before its run ends.
func TestWebhookHelpSaysWhenTheOldSecretEnds(t *testing.T) {
	for _, c := range []struct{ got, want string }{
		{webhookRotateCmd.Long, "Generate a new HMAC secret. The old secret keeps working for a while after a rotation, so the sender's configuration can move to the new one; the answer says until when. 'cyfr webhook revoke' ends the webhook now. Run without arguments for interactive selection."},
		{webhookRevokeCmd.Long, "Revoke a webhook for good: its URL stops accepting POSTs now, whichever secret signs them, so revoking ends an old secret before the time a rotation leaves it is up. It is no longer listed, and a revoked webhook is never turned on again: create a new one, under another name, since the revoked one keeps its name and its audit trail. Run without arguments for interactive selection."},
		{webhookCmd.Long, "Manage inbound webhook receivers.\n\nEach webhook is a stable URL at /hooks/<slug> that verifies an HMAC-SHA256\nsignature against a stored secret, answers as soon as it accepts the\ndelivery, and then calls one function of a reagent: the answer does not say\nhow the run ends. The webhook can carry arguments every delivery passes\n(args_template, a JSON object by parameter name); a function with a\nparameter named webhook receives the delivery there: its headers, body and\nmetadata."},
	} {
		if c.got != c.want {
			t.Errorf("the help says:\n%s\nwant:\n%s", c.got, c.want)
		}
	}
}

func TestRenderWebhookList_Empty(t *testing.T) {
	out := captureStdout(t, func() { renderWebhookList(nil) })

	if !strings.Contains(out, "No webhooks") {
		t.Errorf("expected empty-state message, got:\n%s", out)
	}
}

func TestRenderWebhookList_TableFormat(t *testing.T) {
	hooks := []ops.WebhookListAnswerWebhooksItem{
		{
			Name:      "github-push",
			TargetRef: "r:local.gh",
			Url:       "https://cyfr.example.com/hooks/wh_a",
			CreatedAt: "2026-05-04T10:00:00Z",
		},
		{
			Name:      "stripe",
			TargetRef: "r:local.stripe",
			Url:       "https://cyfr.example.com/hooks/wh_b",
			CreatedAt: "2026-05-04T11:00:00Z",
		},
	}

	out := captureStdout(t, func() { renderWebhookList(hooks) })

	for _, want := range []string{"NAME", "TARGET", "URL", "github-push", "r:local.gh", "stripe"} {
		if !strings.Contains(out, want) {
			t.Errorf("expected %q in table output, got:\n%s", want, out)
		}
	}
}

// get prints every header the webhook reads: the signature's, and the
// timestamp and idempotency headers when set.
func TestRenderWebhookDetail(t *testing.T) {
	text := func(value string) *string { return &value }
	hook := ops.WebhookGetAnswer{
		Name:                 "with-template",
		Url:                  "https://cyfr.example.com/hooks/wh_x",
		TargetRef:            "r:local.h",
		Function:             "api#on-push",
		SignatureHeader:      "x-cyfr-signature",
		TimestampHeader:      text("x-cyfr-timestamp"),
		IdempotencyKeyHeader: text("x-github-delivery"),
		RateLimit:            text("100/1m"),
		CreatedAt:            "2026-05-04T10:00:00Z",
		ArgsTemplate:         map[string]json.RawMessage{"channel": json.RawMessage(`"alerts"`)},
	}

	out := captureStdout(t, func() { renderWebhookDetail(hook) })

	want := "Webhook: with-template\n\n" +
		"  URL:    https://cyfr.example.com/hooks/wh_x\n" +
		"  Target:           r:local.h\n" +
		"  Function:         api#on-push\n" +
		"  Signature header: x-cyfr-signature\n" +
		"  Timestamp header: x-cyfr-timestamp\n" +
		"  Idempotency key:  x-github-delivery\n" +
		"  Rate limit:       100/1m\n" +
		"  Created:          2026-05-04T10:00:00Z\n" +
		"  Arguments:\n    {\n      \"channel\": \"alerts\"\n    }\n"
	if out != want {
		t.Errorf("get printed:\n%s\nwant:\n%s", out, want)
	}

	hook.TimestampHeader, hook.IdempotencyKeyHeader = nil, nil
	out = captureStdout(t, func() { renderWebhookDetail(hook) })
	if strings.Contains(out, "Timestamp header") || strings.Contains(out, "Idempotency key") {
		t.Errorf("get printed headers the webhook does not read:\n%s", out)
	}
}

// cyfr webhook revoke asks nothing of its own: at a terminal the catalog's
// ask shows the owner's sentence and wants the webhook's name typed, a
// name given on the command line included; a wrong one reaches nothing.
func TestWebhookRevoke_AtATerminalAsksForTheNameTyped(t *testing.T) {
	mark, ok := ops.Destroys["webhook.revoke"]
	if !ok || mark.Arg != "name" {
		t.Fatalf("webhook.revoke is not marked as destroying its name: %+v", mark)
	}
	term := onDestroyTerminal(t, true)
	srv := newCLIServer(t, "", `{"revoked":true,"name":"gh","message":"The webhook gh is revoked."}`)

	term.lines <- []byte("hg")
	out, err := runCLI(t, srv, "webhook", "revoke", "gh")
	if err == nil || !strings.Contains(err.Error(), "Nothing was destroyed") {
		t.Fatalf("a wrong name: err = %v", err)
	}
	if !strings.Contains(out, mark.Sentence) || srv.count() != 0 {
		t.Fatalf("a wrong name: %d calls, printed %q", srv.count(), out)
	}

	term.lines <- []byte("gh")
	out, err = runCLI(t, srv, "webhook", "revoke", "gh")
	if err != nil || srv.count() != 1 {
		t.Fatalf("the right name: %d calls, err = %v", srv.count(), err)
	}
	if !strings.Contains(out, "The webhook gh is revoked.") {
		t.Errorf("the owner's answer is not shown: %q", out)
	}
}

// With no terminal cyfr webhook revoke runs unasked and prints what went.
func TestWebhookRevoke_WithNoTerminalPrintsWhatWent(t *testing.T) {
	onDestroyTerminal(t, false)
	srv := newCLIServer(t, "", `{"revoked":true,"name":"gh","message":"The webhook gh is revoked."}`)

	out, err := runCLI(t, srv, "webhook", "revoke", "gh")
	if err != nil || srv.count() != 1 {
		t.Fatalf("%d calls, err = %v", srv.count(), err)
	}
	for _, want := range []string{"webhook.revoke name gh: " + ops.Destroys["webhook.revoke"].Sentence, "The webhook gh is revoked."} {
		if !strings.Contains(out, want) {
			t.Errorf("printed %q, want %q in it", out, want)
		}
	}
}
