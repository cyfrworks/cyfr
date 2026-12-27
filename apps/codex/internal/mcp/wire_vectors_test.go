// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package mcp

import (
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"testing"

	"github.com/cyfr/codex/internal/refusal"
)

// The shared vectors bind this client to Prima's MCP codec, which reads the
// same file: the revision and _meta keys a request declares, the routing
// headers it carries, the header sentinel, the consent errors a server
// answers, and the class a tool's error carries.
type wireVectors struct {
	ProtocolVersion string            `json:"protocol_version"`
	Supported       []string          `json:"supported"`
	Meta            map[string]string `json:"meta"`
	HeaderValues    []struct {
		Why    string `json:"why"`
		Value  string `json:"value"`
		Header string `json:"header"`
	} `json:"header_values"`
	NamedSubject []struct {
		Why     string `json:"why"`
		Request struct {
			Method string         `json:"method"`
			Params map[string]any `json:"params"`
		} `json:"request"`
		Headers map[string]*string `json:"headers"`
	} `json:"named_subject"`
	ErrorCodes struct {
		JSONRPC map[string]int `json:"jsonrpc"`
		CYFR    map[string]int `json:"cyfr"`
	} `json:"error_codes"`
	ConsentTags   []string `json:"consent_tags"`
	ConsentErrors []struct {
		Why          string          `json:"why"`
		Tag          string          `json:"tag"`
		DataStripped bool            `json:"data_stripped"`
		Response     json.RawMessage `json:"response"`
	} `json:"consent_errors"`
	ToolErrors []struct {
		Why         string          `json:"why"`
		Class       string          `json:"class"`
		ExecutionID string          `json:"execution_id"`
		Response    json.RawMessage `json:"response"`
	} `json:"tool_errors"`
	ProtocolErrors []struct {
		Why      string          `json:"why"`
		Class    string          `json:"class"`
		Response json.RawMessage `json:"response"`
	} `json:"protocol_errors"`
}

func readWireVectors(t *testing.T) wireVectors {
	t.Helper()

	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "tests", "fixtures", "mcp_wire.json"))
	if err != nil {
		t.Fatalf("read shared fixture: %v", err)
	}

	var vectors wireVectors
	if err := json.Unmarshal(raw, &vectors); err != nil {
		t.Fatalf("decode shared fixture: %v", err)
	}
	if vectors.ProtocolVersion == "" || len(vectors.HeaderValues) == 0 || len(vectors.NamedSubject) == 0 ||
		len(vectors.ConsentErrors) == 0 || len(vectors.ToolErrors) == 0 || len(vectors.ProtocolErrors) == 0 {
		t.Fatalf("the fixture carries no MCP wire vectors: %+v", vectors)
	}
	return vectors
}

func TestWireVectors_RevisionAndMeta(t *testing.T) {
	vectors := readWireVectors(t)

	if protocolVersion != vectors.ProtocolVersion {
		t.Errorf("protocol version: Go %q, the vector says %q", protocolVersion, vectors.ProtocolVersion)
	}
	if !slices.Contains(vectors.Supported, protocolVersion) {
		t.Errorf("the vectors' server supports %v, not the client's %q", vectors.Supported, protocolVersion)
	}

	meta, ok := withMeta(map[string]any{"name": "weather.get"}, "", "", false)["_meta"].(map[string]any)
	if !ok {
		t.Fatal("a request carries no _meta object")
	}

	want := []string{vectors.Meta["protocol_version"], vectors.Meta["client_info"], vectors.Meta["client_capabilities"]}
	got := make([]string, 0, len(meta))
	for key := range meta {
		got = append(got, key)
	}
	slices.Sort(want)
	slices.Sort(got)
	if !slices.Equal(got, want) {
		t.Errorf("_meta keys: Go %v, the vectors say %v", got, want)
	}
	if meta[vectors.Meta["protocol_version"]] != vectors.ProtocolVersion {
		t.Errorf("_meta declares %v, the vector says %q", meta[vectors.Meta["protocol_version"]], vectors.ProtocolVersion)
	}

	// A confirmation's own keys: its secret on a repeat, and the
	// withdrawal true beside it, which a withdrawal's two answers name by
	// their codes.
	if ConfirmationIDKey != vectors.Meta["confirmation_id"] || ConfirmationWithdrawKey != vectors.Meta["confirmation_withdraw"] {
		t.Errorf("confirmation keys: Go %q and %q, the vectors say %q and %q", ConfirmationIDKey, ConfirmationWithdrawKey,
			vectors.Meta["confirmation_id"], vectors.Meta["confirmation_withdraw"])
	}
	withdrawal := withMeta(map[string]any{"name": "vault"}, "", "cnf_secret", true)["_meta"].(map[string]any)
	if withdrawal[vectors.Meta["confirmation_id"]] != "cnf_secret" || withdrawal[vectors.Meta["confirmation_withdraw"]] != true {
		t.Errorf("a withdrawal's _meta: %v", withdrawal)
	}
	if repeat := withMeta(map[string]any{"name": "vault"}, "", "cnf_secret", false)["_meta"].(map[string]any); repeat[vectors.Meta["confirmation_withdraw"]] != nil {
		t.Errorf("a repeat carries the withdrawal: %v", repeat)
	}
	if RefusalClassKey != vectors.Meta["refusal_class"] {
		t.Errorf("refusal class key: Go %q, the vectors say %q", RefusalClassKey, vectors.Meta["refusal_class"])
	}
	if ExecutionIDKey != vectors.Meta["execution_id"] {
		t.Errorf("execution id key: Go %q, the vectors say %q", ExecutionIDKey, vectors.Meta["execution_id"])
	}
	if codeConflict != vectors.ErrorCodes.CYFR["conflict"] || codeInvalidParams != vectors.ErrorCodes.JSONRPC["invalid_params"] {
		t.Errorf("a withdrawal's codes: Go %d and %d, the vectors say %d and %d", codeConflict, codeInvalidParams,
			vectors.ErrorCodes.CYFR["conflict"], vectors.ErrorCodes.JSONRPC["invalid_params"])
	}
}

func TestWireVectors_HeaderValues(t *testing.T) {
	for _, c := range readWireVectors(t).HeaderValues {
		if got := encodeHeaderValue(c.Value); got != c.Header {
			t.Errorf("%s: encodeHeaderValue(%q) = %q, the vector says %q", c.Why, c.Value, got, c.Header)
		}
	}
}

func TestWireVectors_RoutingHeaders(t *testing.T) {
	for _, c := range readWireVectors(t).NamedSubject {
		req, err := http.NewRequest(http.MethodPost, "http://cyfr.test/mcp", nil)
		if err != nil {
			t.Fatal(err)
		}
		routingHeaders(req, c.Request.Method, c.Request.Params)

		for _, name := range []string{"Mcp-Method", "Mcp-Name"} {
			want, ok := c.Headers[name]
			if !ok {
				t.Fatalf("%s: the vector names no %s", c.Why, name)
			}
			got := req.Header.Values(name)

			switch {
			case want == nil && len(got) != 0:
				t.Errorf("%s: %s = %q, the vector says none", c.Why, name, got)
			case want != nil && !slices.Equal(got, []string{*want}):
				t.Errorf("%s: %s = %q, the vector says %q", c.Why, name, got, *want)
			}
		}
	}
}

func TestWireVectors_ConsentAndAuthCodes(t *testing.T) {
	vectors := readWireVectors(t)

	if len(consentTagByCode) != len(vectors.ConsentTags) {
		t.Errorf("Go knows %d consent codes, the vectors %d", len(consentTagByCode), len(vectors.ConsentTags))
	}
	for _, tag := range vectors.ConsentTags {
		code, ok := vectors.ErrorCodes.CYFR[tag]
		if !ok {
			t.Fatalf("the vectors give %s no code", tag)
		}
		if consentTagByCode[code] != tag {
			t.Errorf("code %d: Go reads tag %q, the vector says %q", code, consentTagByCode[code], tag)
		}
	}

	auth := rpcError(&JSONRPCError{Code: vectors.ErrorCodes.CYFR["auth_required"], Message: "sign in"})
	if !errors.Is(auth, ErrAuthRequired) {
		t.Errorf("code %d reads as %v, not ErrAuthRequired", vectors.ErrorCodes.CYFR["auth_required"], auth)
	}
}

func TestWireVectors_ConsentErrors(t *testing.T) {
	for _, c := range readWireVectors(t).ConsentErrors {
		var want struct {
			ID    any `json:"id"`
			Error struct {
				Message string `json:"message"`
				Data    *struct {
					Tag     string         `json:"tag"`
					Payload map[string]any `json:"payload"`
				} `json:"data"`
			} `json:"error"`
		}
		if err := json.Unmarshal(c.Response, &want); err != nil {
			t.Fatalf("%s: decode the vector's response: %v", c.Why, err)
		}

		var resp JSONRPCResponse
		if err := json.Unmarshal(c.Response, &resp); err != nil {
			t.Fatalf("%s: the client cannot read the response: %v", c.Why, err)
		}
		if resp.Error == nil || resp.Result != nil {
			t.Fatalf("%s: read as %+v, not an error response", c.Why, resp)
		}
		if !reflect.DeepEqual(resp.ID, want.ID) {
			t.Errorf("%s: id %v, the vector says %v", c.Why, resp.ID, want.ID)
		}

		var consent *ConfirmationError
		if !errors.As(rpcError(resp.Error), &consent) {
			t.Fatalf("%s: read as %v, not a consent error", c.Why, rpcError(resp.Error))
		}
		if consent.Tag != c.Tag {
			t.Errorf("%s: tag %q, the vector says %q", c.Why, consent.Tag, c.Tag)
		}
		if consent.Message != want.Error.Message {
			t.Errorf("%s: message %q, the vector says %q", c.Why, consent.Message, want.Error.Message)
		}

		switch {
		case c.DataStripped && (want.Error.Data != nil || consent.Payload != nil):
			t.Errorf("%s: a stripped error reads a payload %v", c.Why, consent.Payload)
		case !c.DataStripped && want.Error.Data == nil:
			t.Fatalf("%s: the vector carries no data", c.Why)
		case !c.DataStripped && !reflect.DeepEqual(consent.Payload, want.Error.Data.Payload):
			t.Errorf("%s: payload %v, the vector says %v", c.Why, consent.Payload, want.Error.Data.Payload)
		}
	}
}

// A tool's error reaches its caller as refusal.Error: the class its _meta
// names, "" when it names none, and its text as the sentence.
func TestWireVectors_ToolErrors(t *testing.T) {
	for _, c := range readWireVectors(t).ToolErrors {
		var want struct {
			Result struct {
				Content []ContentBlock `json:"content"`
			} `json:"result"`
		}
		if err := json.Unmarshal(c.Response, &want); err != nil || len(want.Result.Content) != 1 {
			t.Fatalf("%s: the vector's response carries no one text block: %v", c.Why, err)
		}

		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write(c.Response)
		}))
		_, err := NewClient(srv.URL).CallTool(t.Context(), "weather.get", nil)
		srv.Close()

		var refused *refusal.Error
		if !errors.As(err, &refused) {
			t.Fatalf("%s: read as %v, not a refusal", c.Why, err)
		}
		if refused.Class != c.Class {
			t.Errorf("%s: class %q, the vector says %q", c.Why, refused.Class, c.Class)
		}
		if refused.ExecutionID != c.ExecutionID {
			t.Errorf("%s: execution id %q, the vector says %q", c.Why, refused.ExecutionID, c.ExecutionID)
		}
		if refused.Message != want.Result.Content[0].Text {
			t.Errorf("%s: sentence %q, the vector says %q", c.Why, refused.Message, want.Result.Content[0].Text)
		}
	}
}

// A JSON-RPC error reaches its caller as refusal.Error when its data names
// its class under CYFR's own key, its message the sentence and the error
// itself, and the auth code's sentinel, reachable inside it; with no class
// there it is the JSON-RPC error alone.
func TestWireVectors_ProtocolErrors(t *testing.T) {
	for _, c := range readWireVectors(t).ProtocolErrors {
		var want struct {
			Error JSONRPCError `json:"error"`
		}
		if err := json.Unmarshal(c.Response, &want); err != nil {
			t.Fatalf("%s: the vector's response carries no error: %v", c.Why, err)
		}

		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusBadRequest)
			_, _ = w.Write(c.Response)
		}))
		_, err := NewClient(srv.URL).CallTool(t.Context(), "weather.get", nil)
		srv.Close()

		var refused *refusal.Error
		classified := errors.As(err, &refused)
		switch {
		case c.Class == "" && classified:
			t.Errorf("%s: read as refusal %+v, though its data names no class", c.Why, refused)
		case c.Class == "":
		case !classified:
			t.Errorf("%s: read as %v, not a refusal", c.Why, err)
		case refused.Class != c.Class || refused.Message != want.Error.Message:
			t.Errorf("%s: refusal %q %q, the vector says %q %q", c.Why, refused.Class, refused.Message, c.Class, want.Error.Message)
		}
		var rpc *JSONRPCError
		if want.Error.Code != -33001 && (!errors.As(err, &rpc) || rpc.Code != want.Error.Code) {
			t.Errorf("%s: the JSON-RPC error %d is not reachable in %v", c.Why, want.Error.Code, err)
		}
		if want.Error.Code == -33001 && !errors.Is(err, ErrAuthRequired) {
			t.Errorf("%s: %v does not hold ErrAuthRequired", c.Why, err)
		}
	}
}
