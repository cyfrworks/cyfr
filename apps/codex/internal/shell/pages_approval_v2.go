// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package shell

// approvalPages are what a drawn confirmation's form carries back beside
// its ref, what binds it to the card shown (PendingConfirm.Bound), and the
// pages of a device that waits to be let in: what
// its window says once the request ended, what a plain read says while one
// is drawn, and the device by the name it gave and the code this device
// derived from its key's id.
const approvalPages = `{{define "confirmation shown"}}<input type="hidden" name="card" value="{{.Confirm.Bound}}">{{end}}` +
	`{{define "approval ended"}}<h1>Let a device in</h1>{{end}}` +
	`{{define "approval open"}}<h1>A device asks to be let in</h1>
<p>It is shown in the window that asked for it.</p>{{end}}` +
	`{{define "approval"}}<h1>Let {{.Passkey.Name}} in?</h1>
<p>Let it in only if it is yours. The code of its key:</p>
<p class="code">{{.Passkey.Code}}</p>
<form class="decide" method="post" action="/passkey/decide">{{template "proof"}}
<input type="hidden" name="ref" value="{{.Passkey.Ref}}">
<input type="hidden" name="key" value="{{.Passkey.Digest}}">
{{if not .Store}}{{template "again" .}}{{end}}
<button name="decision" value="approve"{{if .Store}} autofocus{{end}}>Let it in</button>
<button name="decision" value="cancel" class="quiet" formnovalidate>Cancel</button>
</form>{{end}}`
