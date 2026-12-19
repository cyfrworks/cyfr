// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package shell

import (
	"html/template"
	"regexp"
	"strings"
)

// style is the pages' style on a box's screen (Config.Style), allowed by its
// hash: large touch targets for a seven-inch screen and its on-screen
// keyboard.
const style = `body{background:#0b1418;color:#e8f1f2;font:1.25rem system-ui,sans-serif;margin:0;display:grid;grid-template-columns:minmax(0,1fr);place-items:center;min-height:90vh}
main{max-width:37rem;width:100%;box-sizing:border-box;padding:1.5rem}h1{font-size:1.6rem;color:#7fd6d0}
label{display:block;margin:.75rem 0}input{font-size:1.5rem;padding:.5rem;width:100%;box-sizing:border-box;margin:.25rem 0}details{margin:.75rem 0}.box input{width:auto;margin:0 .5rem 0 0}
.terms{font-size:1rem;white-space:pre-wrap;max-height:40vh;overflow:auto;background:#162229;padding:.6rem}
button,a.button{font-size:1.3rem;padding:.7rem 1.4rem;margin:.3rem .3rem .3rem 0;border-radius:.4rem;border:0;background:#2a9d8f;color:#fff}
a.button{display:inline-block;text-decoration:none}button.quiet,a.quiet{background:#33444a}.at{display:flex;align-items:baseline;gap:.4rem;font-size:1.5rem}.notice{background:#3b2a12;padding:.6rem;border-radius:.4rem}
.warn{color:#ffb4a2}.code{font:1.1rem monospace;word-break:break-all;background:#162229;padding:.6rem}
.qr svg{width:16rem;height:16rem}dl{display:grid;grid-template-columns:minmax(5rem,auto) minmax(0,1fr);gap:.3rem 1rem;font-size:1.05rem}dt{color:#9fb3b8}dd{margin:0;overflow-wrap:anywhere}
a{color:#7fd6d0}.decide{position:sticky;bottom:0;background:#0b1418;padding:.3rem 0}.handle{white-space:nowrap}
@media print{body{background:#fff;color:#000}button,form,.notice,.warn{display:none}}`

// handleText is an @name as a sentence holds one.
var handleText = regexp.MustCompile(`@[a-z0-9]+(?:-[a-z0-9]+)*`)

// handles is text with each @name in it kept on one line (.handle), the
// rest as text: no @name breaks at its hyphen.
func handles(text string) template.HTML {
	var b strings.Builder
	last := 0
	for _, m := range handleText.FindAllStringIndex(text, -1) {
		b.WriteString(template.HTMLEscapeString(text[last:m[0]]))
		b.WriteString(`<span class="handle">` + template.HTMLEscapeString(text[m[0]:m[1]]) + `</span>`)
		last = m[1]
	}
	b.WriteString(template.HTMLEscapeString(text[last:]))
	return template.HTML(b.String()) //nolint:gosec // every part is escaped above
}

// The field for a passphrase takes the keyboard by itself but on a box's
// screen that shows one to write down, which its on-screen keyboard would
// cover.
//
// Every required field carries an empty title: a browser shows a required
// field's own refusal, "Please fill out this field.", as the tooltip of
// one without a title wherever the pointer rests on it empty, as it does
// on a page answering a refused PIN or passphrase typed with Return.
//
// Every refresh names the page it goes to: a page may be the answer to a
// POST, whose own address answers no GET.
var pages = template.Must(template.New("page").Funcs(template.FuncMap{"handles": handles}).Parse(`<!doctype html>
<html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width">
{{if or .Waiting .Unwatched .Unreached .Signing}}<meta http-equiv="refresh" content="{{if .Silent}}15{{else}}2{{end}};url=/">{{end}}
{{if .Reread}}<meta http-equiv="refresh" content="{{.Reread}}">{{end}}
<title>{{if .One}}CYFR one step{{else}}CYFR{{end}}</title><style>{{.Style}}</style>
<main{{if .Proof}} data-proof="{{.Proof}}"{{end}}{{if .To}} data-to="{{.To}}"{{end}}>
{{if and .Notice (not .Marked)}}<p class="notice" role="status">{{handles .Notice}}</p>{{end}}
{{if .Unwatched}}
<h1>CYFR cannot be unlocked now</h1>
<p id="unwatched" role="alert">{{.Unwatched}}</p>
{{else if .Lasting}}
<h1>CYFR cannot be reached from here</h1>
<p>{{.Lasting}}</p>
{{else if .Unreached}}
<h1>CYFR could not be reached</h1>
<p>Check that it is running.</p>
{{if .Silent}}<h1>If it is running, let this computer in again</h1>
<p>A CYFR restored from a backup answers only the computers it has let in since. On a device already in that CYFR, open <b>Settings</b>, then <b>Devices</b>, and scan this code, paste the request or type the code.</p>
<div class="qr">{{.QR}}</div>
<p class="code" id="request">{{.Request}}</p>
<button id="copy" type="button" class="quiet">Copy</button><script>{{.Copy}}</script>
<dl><dt>Code</dt><dd>{{.RequestCode}}</dd><dt>Check</dt><dd>{{.RequestCheck}}</dd></dl>
<p>Allow it there only if that device shows the same check.</p>{{end}}
{{else if .Waiting}}
<h1>CYFR is starting</h1>
<p>If it does not start, run <code>cyfr up</code>. Ctrl+Alt+F2 opens a terminal.</p>
{{else if eq .Answer "confirmed"}}
<h1>Confirmed</h1><script>{{.Now}}</script>
{{else if eq .Answer "answered"}}
<h1>Done</h1><script>{{.Close}}</script>
{{else if eq .Answer "ended"}}
<h1>Add a passkey to your account</h1>
{{else if .Signing}}{{template "signing" .}}
{{else if and .SignIn (eq .Page "enroll") (eq .Way "")}}{{template "ways" .}}
{{else if and .SignIn (eq .Page "setup") (eq .Way "signin") .Store}}{{template "ways" .}}
{{else if and (eq .Page "enroll") (ne .Way "new")}}{{template "enroll" .}}
{{else if .Way}}{{template "way in" .}}
{{else if and .SignIn (eq .Page "setup")}}{{template "signin" .}}
{{else if and (eq .Page "setup") .KeyElsewhere}}
<h1>This device has no key yet</h1>
<p>{{.KeyElsewhere}}</p>
{{else if eq .Page "setup"}}
<h1>Set up CYFR</h1>
{{range .Warn}}<p class="warn">{{.}}</p>{{end}}
<p><a class="button" href="/?way=new" autofocus>Get your @name</a></p>
<h1>Already have an @name?</h1>
<p>You approve this device on another one of yours.</p>
<p><a class="button quiet" href="/?way=phone">Add this device to my account</a></p>
{{else if eq .Page "recovery"}}
<h1>Your recovery code</h1>
<p>If you lose your devices, this is the only way back to <span class="handle">@{{.Name}}</span>. Keep it off this {{if .SignIn}}computer{{else}}device{{end}}: scan it, or print it.</p>
{{if .RecoveryCode}}<div class="qr">{{.QR}}</div>
<p class="code">{{.RecoveryCode}}</p>
<button id="print" type="button" class="quiet">Print</button><script>{{.Print}}</script>
{{else}}<p>The code shows only on the page the {{if .Digits}}PIN{{else}}passphrase{{end}} was typed on.</p>
{{if .Reveal}}<form id="reveal" method="post" action="/recovery">{{template "proof"}}</form>{{end}}{{end}}
<form method="post" action="/saved"{{if .SignIn}} data-signing{{end}}>{{template "proof"}}<button autofocus>I saved it</button></form>
{{else if eq .Page "account"}}
<h1>Finish getting your @name</h1>
<form method="post" action="/saved"{{if .SignIn}} data-signing{{end}}>{{template "proof"}}{{if .Accept}}{{template "terms" .}}{{end}}<button autofocus>Try again</button></form>
{{else if eq .Page "resume"}}
<h1>Finish getting your @name</h1>
<p>Type the recovery code you saved to finish getting <span class="handle">@{{.Name}}</span>.</p>
<form method="post" action="/resume"{{if .SignIn}} data-signing{{end}}>{{template "proof"}}<label>Recovery code<input name="code" type="password" autocomplete="off" autofocus required title=""></label><button>Finish</button></form>
{{else if eq .Page "locked"}}
<h1>{{if .SignIn}}Unlock CYFR{{if .Name}} as <span class="handle">@{{.Name}}</span>{{end}}{{else}}CYFR is locked{{end}}</h1>
<form id="unlock" method="post" action="/unlock">{{template "proof"}}
{{if not .Store}}{{template "typed" .}}{{end}}
<button{{if .Store}} autofocus{{end}}>Unlock</button></form>
{{if .Store}}{{else if .SignIn}}<p>Lost the {{if .Digits}}PIN{{else}}passphrase{{end}}? {{if .SignIn.Leave}}Sign out{{else}}Sign in another way{{end}}, then use your recovery code.</p>
{{else}}<p>Lost the {{if .Digits}}PIN{{else}}passphrase{{end}}? Remove this device's key from your account at {{.Service}}/account/devices, or with your recovery code at {{.Service}}/account/recover.</p>
{{range .Warn}}<p class="warn">{{.}}</p>{{end}}{{end}}<script>{{.Unlocking}}</script>
{{else if eq .Page "name"}}
<h1>What should we call you?</h1>
<form method="post" action="/name"{{if .SignIn}} data-signing{{end}}>{{template "proof"}}{{template "call me" .}}
<button>That's me</button></form>
{{else if and (eq .Page "confirm") (not .Confirm)}}
<h1>A confirmation is open</h1>
<p>It is shown in the window that asked for it.</p>
{{else if and (eq .Page "confirm") .One}}
<form id="one" method="post" action="/confirm/decide">{{template "proof"}}
<input type="hidden" name="ref" value="{{.Confirm.Ref}}"><input type="hidden" name="one" value="1">
<input type="hidden" name="decision" value="confirm"></form><script>{{.OneScript}}</script>
{{else if eq .Page "confirm"}}
<h1>{{.Confirm.Question}}</h1>
{{with .Confirm.Words}}{{if .Sentence}}<p>{{.Sentence}}</p>{{end}}{{end}}
<dl>{{range .Fields}}<dt>{{.Label}}</dt><dd>{{range .Lines}}<div>{{.}}</div>{{end}}</dd>{{end}}{{with .Confirm.Asked}}<dt>Asked by</dt><dd>{{.}}</dd>{{end}}</dl>
<form class="decide" method="post" action="/confirm/decide">{{template "proof"}}
<input type="hidden" name="ref" value="{{.Confirm.Ref}}">
{{if not .Store}}{{template "again" .}}{{end}}
<button name="decision" value="confirm"{{if .Store}} autofocus{{end}}>Confirm</button>
<button name="decision" value="cancel" class="quiet" formnovalidate>Cancel</button>
</form>
{{else if and (eq .Page "passkey") (not .Passkey)}}
<h1>A passkey request is open</h1>
<p>It is shown in the window that asked for it.</p>
{{else if eq .Page "passkey"}}
<h1>Add a passkey to your account</h1>
<p>Approve it only if the browser that asks shows this same code:</p>
<p class="code">{{.Passkey.Code}}</p>
<form class="decide" method="post" action="/passkey/decide">{{template "proof"}}
<input type="hidden" name="ref" value="{{.Passkey.Ref}}">
<input type="hidden" name="key" value="{{.Passkey.Digest}}">
{{if not .Store}}{{template "again" .}}{{end}}
<button name="decision" value="approve"{{if .Store}} autofocus{{end}}>Approve</button>
<button name="decision" value="cancel" class="quiet" formnovalidate>Cancel</button>
</form>
{{else}}
<h1>CYFR is unlocked</h1>
<form method="post" action="/open">{{template "proof"}}<button autofocus>Open CYFR</button></form>
<form method="post" action="/lock">{{template "proof"}}<button class="quiet">Lock</button></form>
{{end}}
{{if .SignIn}}{{if .SignIn.Leave}}<form method="post" action="/signout">{{template "proof"}}<button class="quiet">Sign out</button></form>
{{else}}{{template "back" .}}{{end}}
<template id="signing">{{template "signing" .}}</template>{{else if .Way}}<p><a href="/">Go back</a></p>{{end}}
</main><script>{{.Keep}}</script>{{if .SignIn}}<script>{{.SigningScript}}</script>{{end}}</html>
{{define "passphrase"}}{{if .Store}}
{{else if .Passphrase}}<p>Write it down now. It is not shown again.</p>
<p class="code">{{.Passphrase}}</p>
{{else if not .Digits}}{{if .Drawn}}<p>Type the passphrase shown last, or show a new one in its place.</p>
{{else}}<p>Have something to write it down on.</p>{{end}}
<form method="post" action="/passphrase">{{template "proof"}}{{template "way" .}}<button{{if .Drawn}} class="quiet"{{else}} autofocus{{end}}>Show {{if .Drawn}}a new{{else}}the{{end}} passphrase</button></form>
{{end}}{{end}}
{{define "way"}}{{if .Way}}<input type="hidden" name="way" value="{{.Way}}">{{end}}{{if .Named}}<input type="hidden" name="name" value="{{.Name}}">{{if .Accepted}}<input type="hidden" name="accept" value="yes">{{end}}{{end}}{{end}}
{{define "way in"}}{{template "mark" .}}{{if and (eq .Way "new") (not .Named)}}
<h1>What should we call you?</h1>{{template "said" .}}
<form method="post" action="{{if eq .Page "enroll"}}/create{{else}}/setup{{end}}"{{if .SignIn}} data-signing{{end}}>{{template "proof"}}{{template "way" .}}
{{template "call me" .}}
{{template "terms" .}}
<button>That's me</button></form>
{{else if eq .Way "new"}}
{{if eq .Page "enroll"}}<h1>Get <span class="handle">@{{.Name}}</span></h1>{{template "said" .}}
<form method="post" action="/create"{{if .SignIn}} data-signing{{end}}>{{template "proof"}}{{template "way" .}}
{{template "typed" .}}
<button>Go on</button></form>
{{else}}<h1>{{if .Digits}}Choose a PIN{{else}}Your passphrase{{end}}</h1>{{template "said" .}}
<p>{{template "asked when" .}}</p>
{{template "passphrase" .}}
{{if or .Digits .Drawn}}<form method="post" action="/setup"{{if .SignIn}} data-signing{{end}}>{{template "proof"}}{{template "way" .}}
{{template "secret" .}}
<button>Go on</button></form>{{end}}{{end}}
{{else if eq .Way "return"}}
<h1>Sign in as <span class="handle">@{{.Name}}</span></h1>{{template "said" .}}
<form method="post" action="/return" data-signing>{{template "proof"}}<input type="hidden" name="name" value="{{.Name}}">
{{if not .Store}}{{template "typed" .}}{{end}}
<button{{if .Store}} autofocus{{end}}>Sign in</button></form>
{{else}}
<h1>{{if .SignIn}}Sign in to CYFR{{else}}Add this device to your account{{end}}</h1>{{template "said" .}}
<p>First, a new {{if .Digits}}PIN{{else}}passphrase{{end}} for this {{if .SignIn}}computer{{else}}device{{end}}. {{template "asked when" .}}</p>
{{template "passphrase" .}}
{{if or .Digits .Drawn}}<form method="post" action="/make"{{if .SignIn}} data-signing{{end}}>{{template "proof"}}{{template "way" .}}
{{template "secret" .}}
<button>Go on</button>
</form>{{end}}
{{end}}{{end}}
{{define "signin"}}{{template "mark" .}}
<h1>Welcome to CYFR</h1>{{template "said" .}}
{{if call .SignIn.Kept}}<div class="way"><form method="post" action="/return" data-signing>{{template "proof"}}
<label>Your @name<span class="at">@{{template "name" .Name}}</span></label>
<button>Sign in</button></form></div>
<div class="choices"><form method="post" action="/ways"><button class="quiet">Sign in another way</button></form>
<a class="button quiet" href="/?way=new">Get your @name</a></div>
{{else}}<p>Do you have an @name?</p>
<div class="choices"><form method="post" action="/ways"><button autofocus>Yes, sign in</button></form>
<a class="button quiet" href="/?way=new">No, get your @name</a></div>{{end}}
{{end}}
{{define "ways"}}{{template "mark" .}}
<h1>Sign in to CYFR</h1>{{template "said" .}}
{{if .Unused}}{{template "by code" .}}{{template "first way" .}}{{else}}{{template "first way" .}}{{template "by code" .}}{{end}}
{{end}}
{{define "first way"}}<div class="way">{{if .SignIn.Passkeys}}{{if not .Unused}}<p>With a passkey saved on this computer or in your password manager:</p>{{end}}
<form method="post" action="/window" data-signing>{{template "proof"}}<input type="hidden" name="way" value="signin"><button{{if .Unused}} class="quiet"{{else}} autofocus{{end}}>{{if .Unused}}Try the passkey again{{else}}Use your passkey{{end}}</button></form>
{{else}}<p>With your phone, or another device you signed in on:</p>
<form method="post" action="/phone">{{template "proof"}}<button autofocus>Approve on your phone</button></form>{{end}}</div>{{end}}
{{define "by code"}}<div class="way">{{if not .Unused}}<p>{{if .SignIn.Passkeys}}No passkey saved?{{else}}No device at hand?{{end}} Use your recovery code:</p>{{end}}
<form method="post" action="/code" data-signing>{{template "proof"}}<input type="hidden" name="way" value="signin">
<input name="code" type="password" placeholder="CYFR-…" aria-label="Recovery code" autocomplete="off" spellcheck="false" required title=""{{if .Unused}} autofocus{{end}}>
<button{{if not .Unused}} class="quiet"{{end}}>Sign in with the code</button></form></div>{{end}}
{{define "signing"}}<img class="mark" src="{{.SignIn.Mark}}" alt="" width="56" height="56">
<h1>Signing you in…</h1><div class="spinner" role="progressbar" aria-label="Signing you in"></div>{{template "back" .}}{{end}}
{{define "back"}}{{if .Back}}<form method="post" action="/back">{{template "proof"}}{{if ne .Back "post"}}<input type="hidden" name="way" value="{{.Back}}">{{end}}<button class="link">Back</button></form>{{end}}{{end}}
{{define "enroll"}}{{template "mark" .}}
<h1>{{if .SignIn}}Approve on your phone{{else}}Add this device to your account{{end}}</h1>{{template "said" .}}
<p>On another device of yours, scan this code or open the address below. Approve only if that device shows <b>{{.Code}}</b> at the account service <b>{{.Service}}</b>.</p>
<div class="qr">{{.QR}}</div>
<p class="code">{{.AddURL}}</p>
<form method="post" action="/enroll"{{if .SignIn}} data-signing{{end}}>{{template "proof"}}{{if .SignIn}}<input type="hidden" name="way" value="phone">{{end}}<label>Your @name<span class="at">@<input name="name" value="{{.Name}}" autocomplete="off" autocapitalize="none" spellcheck="false" required title=""></span></label><button>I approved it</button></form>
{{if not .SignIn}}<h1>No @name yet?</h1>
<p><a class="button quiet" href="/?way=new">Get your @name</a></p>{{end}}
{{end}}
{{define "mark"}}{{if .Marked}}<img class="mark" src="{{.SignIn.Mark}}" alt="" width="56" height="56">{{end}}{{end}}
{{define "said"}}{{if and .Notice .Marked}}<p class="notice" role="status">{{handles .Notice}}</p>{{end}}{{end}}
{{define "asked when"}}{{if .SignIn}}CYFR asks for it each time it starts.{{else}}It unlocks this device.{{end}}{{end}}
{{define "secret"}}{{if .Digits}}
<label>Six digits<input name="secret" type="password" inputmode="numeric" pattern="[0-9]{6}" maxlength="6" autocomplete="off" autofocus required title=""></label>
<label>Again<input name="again" type="password" inputmode="numeric" pattern="[0-9]{6}" maxlength="6" autocomplete="off" required title=""></label>
<p>After eight wrong tries it takes one every ten minutes.</p>
{{else}}
<label>Passphrase<input name="secret" type="password" autocomplete="off"{{if or .SignIn (not .Passphrase)}} autofocus{{end}} required title=""></label>
<label>Again<input name="again" type="password" autocomplete="off" required title=""></label>
{{end}}{{end}}
{{define "again"}}<label>{{if .Digits}}PIN{{else}}Passphrase{{end}}, again<input name="secret" type="password" {{if .Digits}}inputmode="numeric" maxlength="6"{{end}} autocomplete="off" autofocus></label>{{end}}
{{define "name"}}<input name="name" value="{{.}}" aria-label="Your @name" autocomplete="off" autocapitalize="none" spellcheck="false" autofocus required title="">{{end}}
{{define "call me"}}<label><span class="at">@{{template "name" .Name}}</span>One name for every CYFR. It's yours for life.</label>{{end}}
{{define "proof"}}<input type="hidden" name="proof">{{end}}
{{define "typed"}}<label>{{if .Digits}}PIN{{else}}Passphrase{{end}}<input name="secret" type="password" {{if .Digits}}inputmode="numeric" maxlength="6"{{end}} autocomplete="off" autofocus required title=""></label>{{end}}
{{define "terms"}}{{if .Terms}}<label class="box"><input type="checkbox" name="accept" value="yes" required title="">I accept the terms</label>
{{if .TermsText}}<details><summary>{{.TermsTitle}}</summary><p class="terms">{{.TermsText}}</p></details>{{else}}<p>The terms are at <span class="code">{{if .Links}}<a href="{{.Terms}}" target="_blank" rel="noopener">{{.Terms}}</a>{{else}}{{.Terms}}{{end}}</span></p>{{end}}{{end}}{{end}}`))
