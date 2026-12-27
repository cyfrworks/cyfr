// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package shell

// approvalPages are what a drawn confirmation's form carries back beside
// its ref, nothing, and the pages of a passkey a browser asks to add to the
// account: what its window says once the request ended, what a plain read
// says while one is drawn, and the request with the code this device
// derived.
const approvalPages = `{{define "confirmation shown"}}{{end}}` +
	`{{define "approval ended"}}<h1>Add a passkey to your account</h1>{{end}}` +
	`{{define "approval open"}}<h1>A passkey request is open</h1>
<p>It is shown in the window that asked for it.</p>{{end}}` +
	`{{define "approval"}}<h1>Add a passkey to your account</h1>
<p>Approve it only if the browser that asks shows this same code:</p>
<p class="code">{{.Passkey.Code}}</p>
<form class="decide" method="post" action="/passkey/decide">{{template "proof"}}
<input type="hidden" name="ref" value="{{.Passkey.Ref}}">
<input type="hidden" name="key" value="{{.Passkey.Digest}}">
{{if not .Store}}{{template "again" .}}{{end}}
<button name="decision" value="approve"{{if .Store}} autofocus{{end}}>Approve</button>
<button name="decision" value="cancel" class="quiet" formnovalidate>Cancel</button>
</form>{{end}}`
